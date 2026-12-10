//! Brevo wire contract against a local mock server. Nothing reaches Brevo.
use super::*;
use std::io::{Read, Write};
use std::net::TcpListener;

fn message(stream: Stream) -> Message {
    Message {
        kind: "notification",
        stream,
        from: crate::resend::SENDER,
        to: ["customer@example.test".into()],
        subject: "Payment received · DeyPay".into(),
        text: "Plain body".into(),
        html: "<p>Html body</p>".into(),
    }
}

fn adapter(address: std::net::SocketAddr) -> Brevo {
    let mut brevo = Brevo::new(
        "xkeysib-test",
        "DeyPay",
        "security@deypay.test",
        "notifications@deypay.test",
        Duration::from_secs(5),
    )
    .unwrap();
    brevo.endpoint = Url::parse(&format!("http://{address}/v3/smtp/email")).unwrap();
    brevo
}

/// Serves one canned answer and returns the request's headers and JSON body.
fn serve(
    answer: &'static str,
) -> (
    std::net::SocketAddr,
    std::thread::JoinHandle<(String, Value)>,
) {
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
        let headers = String::from_utf8_lossy(&request[..split]).to_ascii_lowercase();
        let size: usize = headers
            .lines()
            .find_map(|s| s.strip_prefix("content-length: "))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        while request.len() < split + size {
            let n = stream.read(&mut buf).unwrap();
            request.extend_from_slice(&buf[..n]);
        }
        let body = serde_json::from_slice(&request[split..]).unwrap();
        stream.write_all(answer.as_bytes()).unwrap();
        (headers, body)
    });
    (address, server)
}

#[tokio::test]
async fn brevo_wire_contract_and_outcomes() {
    for (answer, outcome) in [
        (
            "HTTP/1.1 201 Created\r\nContent-Length: 49\r\nConnection: close\r\n\r\n{\"messageId\":\"<201798300811.5787683@relay.test>\"}",
            Delivery::Accepted(Some("<201798300811.5787683@relay.test>".into())),
        ),
        (
            "HTTP/1.1 201 Created\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
            Delivery::Uncertain,
        ),
        (
            "HTTP/1.1 429 Too Many Requests\r\nx-sib-ratelimit-reset: 45\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
            Delivery::RateLimited(45),
        ),
        (
            "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
            Delivery::Transient,
        ),
        (
            "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
            Delivery::Uncertain,
        ),
        (
            "HTTP/1.1 400 Bad Request\r\nContent-Length: 50\r\nConnection: close\r\n\r\n{\"code\":\"invalid_parameter\",\"message\":\"bad email\"}",
            Delivery::Permanent,
        ),
        (
            "HTTP/1.1 400 Bad Request\r\nContent-Length: 29\r\nConnection: close\r\n\r\n{\"code\":\"not_enough_credits\"}",
            Delivery::Transient,
        ),
        (
            "HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
            Delivery::Transient,
        ),
        (
            "HTTP/1.1 302 Found\r\nLocation: http://elsewhere.test/\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
            Delivery::Permanent,
        ),
        (
            "HTTP/1.1 400 Bad Request\r\nContent-Length: 68\r\nConnection: close\r\n\r\n{\"code\":\"duplicate_parameter\",\"message\":\"duplicate idempotency key\"}",
            Delivery::Duplicate,
        ),
        (
            "HTTP/1.1 400 Bad Request\r\nContent-Length: 28\r\nConnection: close\r\n\r\n{\"code\":\"duplicate_request\"}",
            Delivery::Duplicate,
        ),
        (
            "HTTP/1.1 400 Bad Request\r\nContent-Length: 66\r\nConnection: close\r\n\r\n{\"code\":\"invalid_parameter\",\"message\":\"Request already processed\"}",
            Delivery::Duplicate,
        ),
    ] {
        let (address, server) = serve(answer);
        let result = adapter(address)
            .send(Uuid::from_u128(7), &message(Stream::Transaction))
            .await;
        assert_eq!(result, outcome, "{answer}");
        let (headers, body) = server.join().unwrap();
        assert!(headers.starts_with("post /v3/smtp/email http/1.1"));
        assert!(headers.contains("api-key: xkeysib-test"));
        assert!(!headers.contains("authorization"));
        assert_eq!(body["sender"]["email"], "notifications@deypay.test");
        assert_eq!(body["sender"]["name"], "DeyPay");
        assert_eq!(body["to"][0]["email"], "customer@example.test");
        assert_eq!(body["subject"], "Payment received · DeyPay");
        assert_eq!(body["textContent"], "Plain body");
        assert_eq!(body["htmlContent"], "<p>Html body</p>");
        assert_eq!(
            body["headers"]["X-Deypay-Message"],
            "notification/00000000-0000-0000-0000-000000000007"
        );
        assert_eq!(
            body["headers"]["idempotencyKey"],
            "00000000-0000-0000-0000-000000000007"
        );
    }
}

/// A retry after a lost answer repeats the delivery's key, so Brevo can refuse
/// it as a duplicate; that answer is never read as acceptance. A different
/// delivery carries a different key.
#[tokio::test]
async fn a_retry_repeats_the_key_and_a_duplicate_answer_is_not_acceptance() {
    let brevo_key = |body: &Value| {
        body["headers"]["idempotencyKey"]
            .as_str()
            .unwrap()
            .to_owned()
    };
    let mut keys = Vec::new();
    for (id, answer, outcome) in [
        (
            9,
            "HTTP/1.1 504 Gateway Timeout\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
            Delivery::Uncertain,
        ),
        (
            9,
            "HTTP/1.1 400 Bad Request\r\nContent-Length: 68\r\nConnection: close\r\n\r\n{\"code\":\"duplicate_parameter\",\"message\":\"Request already processed\"}",
            Delivery::Duplicate,
        ),
        (
            10,
            "HTTP/1.1 201 Created\r\nContent-Length: 21\r\nConnection: close\r\n\r\n{\"messageId\":\"<c@d>\"}",
            Delivery::Accepted(Some("<c@d>".into())),
        ),
    ] {
        let (address, server) = serve(answer);
        let result = adapter(address)
            .send(Uuid::from_u128(id), &message(Stream::Security))
            .await;
        assert_eq!(result, outcome);
        keys.push(brevo_key(&server.join().unwrap().1));
    }
    assert_eq!(keys[0], Uuid::from_u128(9).to_string());
    assert_eq!(keys[0], keys[1]);
    assert_ne!(keys[1], keys[2]);
    let brevo = adapter("127.0.0.1:9".parse().unwrap());
    assert_eq!(brevo.idempotency_seconds(), IDEMPOTENCY_SECONDS);
}

#[tokio::test]
async fn security_email_uses_the_security_sender() {
    let (address, server) = serve(
        "HTTP/1.1 201 Created\r\nContent-Length: 21\r\nConnection: close\r\n\r\n{\"messageId\":\"<a@b>\"}",
    );
    let result = adapter(address)
        .send(Uuid::from_u128(1), &message(Stream::Security))
        .await;
    assert_eq!(result, Delivery::Accepted(Some("<a@b>".into())));
    assert_eq!(
        server.join().unwrap().1["sender"]["email"],
        "security@deypay.test"
    );
}

#[tokio::test]
async fn an_unreachable_provider_is_transient() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    drop(listener);
    let result = adapter(address)
        .send(Uuid::from_u128(1), &message(Stream::Security))
        .await;
    assert_eq!(result, Delivery::Transient);
}

#[test]
fn configuration_is_validated() {
    let t = Duration::from_secs(5);
    assert!(Brevo::new("", "DeyPay", "a@b.test", "c@d.test", t).is_err());
    assert!(Brevo::new("key with space", "DeyPay", "a@b.test", "c@d.test", t).is_err());
    assert!(Brevo::new("k", "DeyPay", "DeyPay <a@b.test>", "c@d.test", t).is_err());
    assert!(Brevo::new("k", "DeyPay", "a@b.test", "not-an-address", t).is_err());
    assert!(Brevo::new("k", "", "a@b.test", "c@d.test", t).is_err());
    assert!(
        Brevo::new(
            "k",
            "DeyPay",
            "security@deypay.app",
            "notifications@deypay.app",
            t
        )
        .is_ok()
    );
}

#[test]
fn reports_need_the_token_and_keep_only_final_events() {
    let token = "t".repeat(40);
    let hooks = BrevoWebhooks::new(&token).unwrap();
    assert!(BrevoWebhooks::new("short").is_err());
    let body = br#"[{"event":"delivered","message-id":"<m1@relay>","ts_event":1700000000},
        {"event":"soft_bounce","message-id":"<m2@relay>"},
        {"event":"hard_bounce","message-id":"<m3@relay>"},
        {"event":"spam","message-id":"<m4@relay>"},
        {"event":"opened","message-id":"<m5@relay>"}]"#;
    assert_eq!(
        hooks.read(None, body),
        Err(ReportRejection::Unauthenticated)
    );
    assert_eq!(
        hooks.read(Some(&b"t".repeat(39)), body),
        Err(ReportRejection::Unauthenticated)
    );
    assert_eq!(
        hooks.read(Some(&b"u".repeat(40)), body),
        Err(ReportRejection::Unauthenticated)
    );
    let events = hooks.read(Some(token.as_bytes()), body).unwrap();
    assert_eq!(
        events
            .iter()
            .map(|e| (e.reference.as_str(), e.outcome))
            .collect::<Vec<_>>(),
        [
            ("<m1@relay>", "DELIVERED"),
            ("<m3@relay>", "HARD_BOUNCE"),
            ("<m4@relay>", "COMPLAINT")
        ]
    );
    assert_eq!(events[0].occurred_at, Some(1_700_000_000));
    let single = br#"{"event":"blocked","message-id":"<m6@relay>"}"#;
    assert_eq!(
        hooks.read(Some(token.as_bytes()), single).unwrap()[0].outcome,
        "BLOCKED"
    );
    for bad in [
        &b"not json"[..],
        br#"{"message-id":"<x>"}"#,
        br#"{"event":"delivered"}"#,
        b"42",
    ] {
        assert_eq!(
            hooks.read(Some(token.as_bytes()), bad),
            Err(ReportRejection::Malformed)
        );
    }
}
