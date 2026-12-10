//! Didit contract with fixtures and a local mock server. Nothing reaches Didit.
use super::*;
use std::io::{Read, Write};
use std::net::TcpListener;

const WORKFLOW: &str = "9ff0bbcd-3a0b-4cdc-92c8-c0657ed265d5";

fn decision(status: &str, doc: &str, live: &str, face: &str) -> Value {
    json!({
        "session_id": "11111111-1111-4111-8111-111111111111",
        "status": status,
        "workflow_id": WORKFLOW,
        "vendor_data": "22222222-2222-4222-8222-222222222222",
        "id_verifications": [{"node_id": "a", "status": doc, "first_name": "Adaeze", "last_name": "Okafor-Bello"}],
        "liveness_checks": [{"node_id": "b", "status": live}],
        "face_matches": [{"node_id": "c", "status": face}],
        "aml_screenings": []
    })
}

#[test]
fn decisions_read_the_three_checks_from_v3_arrays() {
    let d = parse_decision(&decision("Approved", "Approved", "Approved", "Approved")).unwrap();
    assert_eq!(d.status, "Approved");
    assert_eq!(d.workflow_id, Some(Uuid::parse_str(WORKFLOW).unwrap()));
    assert_eq!(
        d.vendor_data.as_deref(),
        Some("22222222-2222-4222-8222-222222222222")
    );
    assert_eq!(
        (
            d.id_document.as_deref(),
            d.liveness.as_deref(),
            d.face_match.as_deref()
        ),
        (Some("Approved"), Some("Approved"), Some("Approved"))
    );
    let d = parse_decision(&decision("Approved", "Approved", "Declined", "Approved")).unwrap();
    assert_eq!(d.liveness.as_deref(), Some("Declined"));
    let mut missing = decision("Approved", "Approved", "Approved", "Approved");
    missing.as_object_mut().unwrap().remove("face_matches");
    assert_eq!(parse_decision(&missing).unwrap().face_match, None);
    let mut two = decision("In Review", "Approved", "Approved", "Approved");
    two["id_verifications"]
        .as_array_mut()
        .unwrap()
        .push(json!({"status": "In Review"}));
    assert_eq!(
        parse_decision(&two).unwrap().id_document.as_deref(),
        Some("In Review")
    );
    assert!(parse_decision(&json!({"session_id": "x"})).is_none());
}

#[test]
fn names_must_match_the_profile() {
    let d = parse_decision(&decision("Approved", "Approved", "Approved", "Approved")).unwrap();
    assert_eq!(
        names_match(&d.document_names, "Adaeze", "Okafor-Bello"),
        Some(true)
    );
    assert_eq!(
        names_match(&d.document_names, "adaeze", "okafor bello"),
        Some(true)
    );
    assert_eq!(
        names_match(&d.document_names, "Chioma", "Okafor-Bello"),
        Some(false)
    );
    assert_eq!(names_match(&d.document_names, "", "Okafor"), Some(false));
    assert_eq!(names_match(&[], "Adaeze", "Okafor"), None);
}

#[test]
fn canonical_json_matches_didit_v2() {
    let value: Value =
        serde_json::from_str(r#"{"b":1.0,"a":{"z":"é","y":[2.5,3]},"c":null}"#).unwrap();
    assert_eq!(
        canonical(&value),
        r#"{"a":{"y":[2.5,3],"z":"é"},"b":1,"c":null}"#
    );
}

fn sign(secret: &str, bytes: &[u8]) -> String {
    let mut mac = Hmac::<Sha256>::new_from_slice(secret.as_bytes()).unwrap();
    mac.update(bytes);
    hex::encode(mac.finalize().into_bytes())
}

#[test]
fn webhooks_need_a_fresh_valid_signature() {
    let secret = "whsec_0123456789abcdef";
    let hooks = DiditWebhooks::new(secret).unwrap();
    assert!(DiditWebhooks::new("short").is_err());
    let body = br#"{"session_id":"11111111-1111-4111-8111-111111111111","status":"Approved","webhook_type":"status.updated","event_id":"evt_1","timestamp":1700000000}"#;
    let now = 1_700_000_100;
    let headers = |sig: Option<String>, v2: Option<String>, ts: &str| {
        let ts = ts.to_owned();
        move |name: &str| match name {
            "x-signature" => sig.clone(),
            "x-signature-v2" => v2.clone(),
            "x-timestamp" => Some(ts.clone()),
            _ => None,
        }
    };
    let raw = sign(secret, body);
    let notice = hooks
        .read(headers(Some(raw.clone()), None, "1700000000"), body, now)
        .unwrap();
    assert_eq!(notice.event_id, "evt_1");
    assert_eq!(notice.status.as_deref(), Some("Approved"));
    let value: Value = serde_json::from_slice(body).unwrap();
    let v2 = sign(secret, canonical(&value).as_bytes());
    assert!(
        hooks
            .read(headers(None, Some(v2), "1700000000"), body, now)
            .is_ok()
    );
    assert_eq!(
        hooks.read(
            headers(Some(sign("other-secret-value", body)), None, "1700000000"),
            body,
            now
        ),
        Err(NoticeRejection::Unauthenticated)
    );
    assert_eq!(
        hooks.read(headers(None, None, "1700000000"), body, now),
        Err(NoticeRejection::Unauthenticated)
    );
    assert_eq!(
        hooks.read(headers(Some(raw.clone()), None, "1699999000"), body, now),
        Err(NoticeRejection::Stale)
    );
    let tampered = br#"{"session_id":"11111111-1111-4111-8111-111111111111","status":"Declined","webhook_type":"status.updated","event_id":"evt_1","timestamp":1700000000}"#;
    assert_eq!(
        hooks.read(headers(Some(raw), None, "1700000000"), tampered, now),
        Err(NoticeRejection::Unauthenticated)
    );
}

fn serve(answer: String) -> (std::net::SocketAddr, std::thread::JoinHandle<String>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut request = Vec::new();
        let mut buf = [0u8; 4096];
        let split = loop {
            let n = stream.read(&mut buf).unwrap();
            assert!(n > 0);
            request.extend_from_slice(&buf[..n]);
            if let Some(end) = request.windows(4).position(|p| p == b"\r\n\r\n") {
                break end + 4;
            }
        };
        let head = String::from_utf8_lossy(&request[..split]).to_string();
        let size: usize = head
            .to_ascii_lowercase()
            .lines()
            .find_map(|s| {
                s.strip_prefix("content-length: ")
                    .map(|v| v.trim().parse().unwrap())
            })
            .unwrap_or(0);
        while request.len() < split + size {
            let n = stream.read(&mut buf).unwrap();
            request.extend_from_slice(&buf[..n]);
        }
        stream.write_all(answer.as_bytes()).unwrap();
        String::from_utf8_lossy(&request).to_string()
    });
    (address, server)
}

fn client(address: std::net::SocketAddr) -> Didit {
    let mut didit = Didit::new(
        "test-didit-key",
        Uuid::parse_str(WORKFLOW).unwrap(),
        "https://deypay.test/app/verification",
        Environment::Sandbox,
        Duration::from_secs(5),
    )
    .unwrap();
    didit.base = Url::parse(&format!("http://{address}")).unwrap();
    didit
}

fn http(status: &str, body: &str) -> String {
    format!(
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
}

#[tokio::test]
async fn sessions_are_created_with_our_reference() {
    let body = r#"{"session_id":"11111111-1111-4111-8111-111111111111","url":"https://verify.didit.me/session/abc","status":"Not Started","expires_at":"2026-12-17T00:00:00Z"}"#;
    let (address, server) = serve(http("201 Created", body));
    let verification = Uuid::from_u128(5);
    let session = client(address).create_session(verification).await.unwrap();
    assert_eq!(session.url, "https://verify.didit.me/session/abc");
    assert_eq!(session.expires_at.as_deref(), Some("2026-12-17T00:00:00Z"));
    let request = server.join().unwrap();
    let lower = request.to_ascii_lowercase();
    assert!(lower.starts_with("post /v3/session/ http/1.1"));
    assert!(lower.contains("x-api-key: test-didit-key"));
    let json: Value =
        serde_json::from_str(&request[request.find("\r\n\r\n").unwrap() + 4..]).unwrap();
    assert_eq!(json["workflow_id"], WORKFLOW);
    assert_eq!(json["vendor_data"], verification.to_string());
    assert_eq!(
        json["callback"],
        format!("https://deypay.test/app/verification?verification={verification}")
    );
}

#[tokio::test]
async fn provider_failures_are_classified() {
    for (answer, expected) in [
        (
            http("429 Too Many Requests", "{}")
                .replace("Content-Length", "Retry-After: 7\r\nContent-Length"),
            DiditError::Transient(7),
        ),
        (
            http("503 Service Unavailable", "{}"),
            DiditError::Transient(60),
        ),
        (http("401 Unauthorized", "{}"), DiditError::Transient(60)),
        (
            http("400 Bad Request", r#"{"detail":"Insufficient credits"}"#),
            DiditError::Transient(3600),
        ),
        (
            http("400 Bad Request", r#"{"workflow_id":["invalid"]}"#),
            DiditError::Permanent,
        ),
        (
            http("201 Created", r#"{"status":"Not Started"}"#),
            DiditError::Transient(60),
        ),
    ] {
        let (address, server) = serve(answer);
        assert_eq!(
            client(address).create_session(Uuid::from_u128(1)).await,
            Err(expected)
        );
        server.join().unwrap();
    }
    let (address, server) = serve(http(
        "200 OK",
        &decision("Declined", "Declined", "Approved", "Approved").to_string(),
    ));
    let d = client(address)
        .decision(Uuid::parse_str("11111111-1111-4111-8111-111111111111").unwrap())
        .await
        .unwrap();
    assert_eq!(d.status, "Declined");
    assert!(
        server
            .join()
            .unwrap()
            .to_ascii_lowercase()
            .starts_with("get /v3/session/11111111-1111-4111-8111-111111111111/decision/ http/1.1")
    );
    let (address, server) = serve(http("404 Not Found", r#"{"detail":"Not found."}"#));
    assert_eq!(
        client(address).decision(Uuid::from_u128(9)).await,
        Err(DiditError::Transient(900))
    );
    server.join().unwrap();
}

#[test]
fn configuration_is_validated() {
    let w = Uuid::parse_str(WORKFLOW).unwrap();
    let t = Duration::from_secs(5);
    assert!(
        Didit::new(
            "",
            w,
            "https://deypay.app/app/verification",
            Environment::Production,
            t
        )
        .is_err()
    );
    assert!(
        Didit::new(
            "k",
            w,
            "http://deypay.app/app/verification",
            Environment::Production,
            t
        )
        .is_err()
    );
    assert!(
        Didit::new(
            "k",
            w,
            "http://localhost:3000/app/verification",
            Environment::Sandbox,
            t
        )
        .is_ok()
    );
    assert!(
        Didit::new(
            "k",
            w,
            "https://deypay.app/app/verification",
            Environment::Production,
            t
        )
        .is_ok()
    );
}
