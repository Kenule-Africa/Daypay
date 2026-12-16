//! Secure HTTP transport for provider adapters (IMP-P8-004).
//!
//! One client per adapter, bound to the provider's fixed HTTPS origin. TLS is
//! always verified, redirects are refused, every request has connect and total
//! timeouts, answers are size-bounded, and credentials travel only in headers
//! marked sensitive. Paths come from the adapter, never from callers, and may
//! not leave the origin. A failure is classified by whether the request may
//! have reached the provider. Nothing here retries; business rules stay in the
//! adapters and the application layer.
use crate::contracts::operations::{Delivery, ProviderError, ProviderErrorKind};
use reqwest::header::{ACCEPT, HeaderMap, RETRY_AFTER};
use reqwest::{Client, Method, StatusCode, Url};
use sha2::{Digest, Sha256};
use std::time::Duration;

/// Provider answers are small JSON documents.
const MAX_RESPONSE_BYTES: usize = 256 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RequestKind {
    /// Changes nothing at the provider: a failure only means no answer.
    Read,
    /// May change provider state: an unclear failure means the effect is unknown.
    StateChanging,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Timeouts {
    pub connect: Duration,
    pub total: Duration,
}

/// A provider answer that was read completely and within bounds.
#[derive(Debug, Clone)]
pub struct ProviderResponse {
    pub status: StatusCode,
    pub body: Vec<u8>,
    /// SHA-256 of the body, kept as evidence.
    pub sha256: [u8; 32],
    pub retry_after_seconds: Option<u32>,
}

impl ProviderResponse {
    /// The canonical error for a non-success answer.
    pub fn failure(&self, kind: RequestKind) -> Option<ProviderError> {
        let mut error = classify(self.status, kind)?;
        if matches!(kind, RequestKind::Read)
            && self.status == StatusCode::BAD_REQUEST
            && let Ok(body) = serde_json::from_slice::<serde_json::Value>(&self.body)
            && body["success"] == false
            && body["message"] == "API access is unavailable on the Free plan"
        {
            error.kind = ProviderErrorKind::SubscriptionRestricted;
        }
        error.retry_after_seconds = self.retry_after_seconds;
        Some(error)
    }
}

/// The canonical error for an HTTP status, or None for success. For a
/// state-changing request only an explicit refusal (400, 401, 403, 404, 422)
/// proves that nothing was executed; any other failure leaves the effect
/// unknown, so the operation must be reconciled rather than repeated.
pub fn classify(status: StatusCode, kind: RequestKind) -> Option<ProviderError> {
    if status.is_success() {
        return None;
    }
    let code = status.as_u16();
    let error = match code {
        400 | 422 => ProviderErrorKind::InvalidRequest,
        401 => ProviderErrorKind::Authentication,
        403 => ProviderErrorKind::Authorization,
        404 => ProviderErrorKind::NotFound,
        408 => ProviderErrorKind::Timeout,
        429 => ProviderErrorKind::RateLimited,
        300..=399 => ProviderErrorKind::InvalidResponse,
        500..=599 => ProviderErrorKind::Unavailable,
        _ => ProviderErrorKind::Rejected,
    };
    let refused = matches!(code, 400 | 401 | 403 | 404 | 422);
    let delivery = match kind {
        RequestKind::Read => Delivery::Answered,
        RequestKind::StateChanging if refused => Delivery::Answered,
        RequestKind::StateChanging => Delivery::Uncertain,
    };
    Some(ProviderError::new(error, delivery).with_status(code))
}

#[derive(Clone)]
pub struct ProviderHttp {
    // Clones of the same authenticated client share one read cooldown.
    paused_until: std::sync::Arc<std::sync::Mutex<Option<std::time::Instant>>>,
    client: Client,
    origin: Url,
}

impl ProviderHttp {
    /// `origin` must be an `https` URL with a host and nothing else. `headers`
    /// carry the adapter's credentials; mark them sensitive.
    pub fn new(origin: &str, timeouts: Timeouts, headers: HeaderMap) -> Result<Self, &'static str> {
        let origin = Url::parse(origin).map_err(|_| "Invalid provider origin")?;
        if origin.scheme() != "https"
            || origin.host_str().is_none()
            || origin.path() != "/"
            || origin.query().is_some()
            || origin.fragment().is_some()
            || !origin.username().is_empty()
            || origin.password().is_some()
        {
            return Err("Invalid provider origin");
        }
        Self::build(origin, timeouts, headers, true)
    }

    /// Local test servers only: plain HTTP on the loopback interface.
    #[cfg(test)]
    pub(crate) fn loopback(origin: Url, timeouts: Timeouts, headers: HeaderMap) -> Self {
        assert_eq!(origin.host_str(), Some("127.0.0.1"));
        Self::build(origin, timeouts, headers, false).expect("loopback transport")
    }

    fn build(
        origin: Url,
        timeouts: Timeouts,
        headers: HeaderMap,
        https_only: bool,
    ) -> Result<Self, &'static str> {
        let client = Client::builder()
            .https_only(https_only)
            .connect_timeout(timeouts.connect)
            .timeout(timeouts.total)
            .redirect(reqwest::redirect::Policy::none())
            .pool_max_idle_per_host(4)
            .pool_idle_timeout(Duration::from_secs(60))
            .user_agent(concat!(
                "deypay-provider-client/",
                env!("CARGO_PKG_VERSION")
            ))
            .default_headers(headers)
            .build()
            .map_err(|_| "Cannot configure the provider transport")?;
        Ok(Self {
            paused_until: Default::default(),
            client,
            origin,
        })
    }

    pub fn read_pause(&self) -> Option<Duration> {
        let until = *self.paused_until.lock().unwrap_or_else(|e| e.into_inner());
        until
            .and_then(|deadline| deadline.checked_duration_since(std::time::Instant::now()))
            .filter(|left| !left.is_zero())
    }

    fn throttle_reads(&self, seconds: Option<u32>) {
        let delay = Duration::from_secs(u64::from(seconds.unwrap_or(10).max(1)));
        let deadline = std::time::Instant::now() + delay;
        let mut until = self.paused_until.lock().unwrap_or_else(|e| e.into_inner());
        if until.is_none_or(|current| deadline > current) {
            *until = Some(deadline);
        }
    }

    pub async fn get(
        &self,
        path: &str,
        query: &[(&str, &str)],
    ) -> Result<ProviderResponse, ProviderError> {
        self.send(Method::GET, path, query, None, RequestKind::Read)
            .await
    }

    /// Sends one request and reads the whole answer. Never retries.
    pub async fn send(
        &self,
        method: Method,
        path: &str,
        query: &[(&str, &str)],
        body: Option<&serde_json::Value>,
        kind: RequestKind,
    ) -> Result<ProviderResponse, ProviderError> {
        let text = body
            .map(serde_json::to_string)
            .transpose()
            .map_err(|_| ProviderError::new(ProviderErrorKind::Configuration, Delivery::NotSent))?;
        self.send_text(method, path, query, text, kind).await
    }

    /// [`ProviderHttp::send`] with a JSON body the adapter wrote exactly
    /// (for example a decimal amount that must not pass through a float).
    pub async fn send_text(
        &self,
        method: Method,
        path: &str,
        query: &[(&str, &str)],
        body: Option<String>,
        kind: RequestKind,
    ) -> Result<ProviderResponse, ProviderError> {
        let url = self.url(path, query)?;
        if kind == RequestKind::Read
            && let Some(left) = self.read_pause()
        {
            let mut error = ProviderError::new(ProviderErrorKind::RateLimited, Delivery::NotSent);
            error.retry_after_seconds =
                Some(u32::try_from(left.as_millis().div_ceil(1000)).unwrap_or(u32::MAX));
            return Err(error);
        }
        let mut request = self
            .client
            .request(method, url)
            .header(ACCEPT, "application/json");
        if let Some(body) = body {
            request = request
                .header(reqwest::header::CONTENT_TYPE, "application/json")
                .body(body);
        }
        let response = request
            .send()
            .await
            .map_err(|error| transport_failure(&error))?;
        let status = response.status();
        let retry_after_seconds = response
            .headers()
            .get(RETRY_AFTER)
            .and_then(|value| value.to_str().ok())
            .and_then(|value| {
                let value = value.trim();
                value.parse().ok().or_else(|| {
                    let date = httpdate::parse_http_date(value).ok()?;
                    let delay = date.duration_since(std::time::SystemTime::now()).ok()?;
                    u32::try_from(delay.as_secs().saturating_add(1)).ok()
                })
            });
        if status == StatusCode::TOO_MANY_REQUESTS {
            self.throttle_reads(retry_after_seconds);
        }
        let unread = match kind {
            RequestKind::Read => Delivery::Answered,
            RequestKind::StateChanging => Delivery::Uncertain,
        };
        let body = read_bounded(response).await.ok_or(
            ProviderError::new(ProviderErrorKind::InvalidResponse, unread)
                .with_status(status.as_u16()),
        )?;
        let sha256 = Sha256::digest(&body).into();
        Ok(ProviderResponse {
            status,
            body,
            sha256,
            retry_after_seconds,
        })
    }

    fn url(&self, path: &str, query: &[(&str, &str)]) -> Result<Url, ProviderError> {
        let invalid = ProviderError::new(ProviderErrorKind::Configuration, Delivery::NotSent);
        let unsafe_path = !path.starts_with('/')
            || path.starts_with("//")
            || path.contains(|c: char| {
                matches!(c, '?' | '#' | '\\' | '%') || c.is_control() || c.is_whitespace()
            })
            || path
                .split('/')
                .any(|segment| segment == "." || segment == "..");
        if unsafe_path {
            return Err(invalid);
        }
        let mut url = self.origin.join(path).map_err(|_| invalid)?;
        if url.origin() != self.origin.origin() {
            return Err(invalid);
        }
        if !query.is_empty() {
            url.query_pairs_mut().extend_pairs(query);
        }
        Ok(url)
    }
}

/// Before a connection exists, nothing was sent. Once it exists, a failure may
/// have reached the provider.
fn transport_failure(error: &reqwest::Error) -> ProviderError {
    let kind = if error.is_builder() {
        ProviderErrorKind::Configuration
    } else if error.is_timeout() {
        ProviderErrorKind::Timeout
    } else {
        ProviderErrorKind::Transport
    };
    let delivery = if error.is_builder() || error.is_connect() {
        Delivery::NotSent
    } else {
        Delivery::Uncertain
    };
    ProviderError::new(kind, delivery)
}

async fn read_bounded(mut response: reqwest::Response) -> Option<Vec<u8>> {
    if response
        .content_length()
        .is_some_and(|length| length > MAX_RESPONSE_BYTES as u64)
    {
        return None;
    }
    let mut body = Vec::new();
    loop {
        match response.chunk().await {
            Ok(Some(chunk)) if body.len() + chunk.len() <= MAX_RESPONSE_BYTES => {
                body.extend_from_slice(&chunk)
            }
            Ok(None) => return Some(body),
            _ => return None,
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;

    pub(crate) const TIMEOUTS: Timeouts = Timeouts {
        connect: Duration::from_secs(2),
        total: Duration::from_secs(5),
    };

    /// Serves one canned HTTP answer, or closes without answering, and
    /// returns the raw request it received.
    pub(crate) fn serve_once(answer: Option<String>) -> (Url, std::thread::JoinHandle<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let origin = Url::parse(&format!("http://{}/", listener.local_addr().unwrap())).unwrap();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let mut request = Vec::new();
            let mut buffer = [0u8; 4096];
            let head_end = loop {
                let read = stream.read(&mut buffer).unwrap();
                assert!(read > 0, "the client closed the connection early");
                request.extend_from_slice(&buffer[..read]);
                if let Some(end) = request.windows(4).position(|window| window == b"\r\n\r\n") {
                    break end + 4;
                }
            };
            let head = String::from_utf8_lossy(&request[..head_end]).to_ascii_lowercase();
            let length = head
                .lines()
                .find_map(|line| line.strip_prefix("content-length: "))
                .map_or(0, |value| value.trim().parse::<usize>().unwrap());
            while request.len() < head_end + length {
                let read = stream.read(&mut buffer).unwrap();
                assert!(read > 0, "the client closed the connection early");
                request.extend_from_slice(&buffer[..read]);
            }
            if let Some(answer) = answer {
                // A client that refuses an oversized answer hangs up mid-write.
                let _ = stream.write_all(answer.as_bytes());
            }
            String::from_utf8_lossy(&request).into_owned()
        });
        (origin, server)
    }

    pub(crate) fn answer(status: &str, body: &str) -> String {
        format!(
            "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        )
    }

    fn client(origin: Url) -> ProviderHttp {
        let mut headers = HeaderMap::new();
        let mut key = reqwest::header::HeaderValue::from_static("secret-value");
        key.set_sensitive(true);
        headers.insert("x-test-key", key);
        ProviderHttp::loopback(origin, TIMEOUTS, headers)
    }

    #[test]
    fn only_explicit_refusals_prove_a_state_change_did_not_happen() {
        for (status, kind, read_delivery, write_delivery) in [
            (
                400,
                ProviderErrorKind::InvalidRequest,
                Delivery::Answered,
                Delivery::Answered,
            ),
            (
                401,
                ProviderErrorKind::Authentication,
                Delivery::Answered,
                Delivery::Answered,
            ),
            (
                403,
                ProviderErrorKind::Authorization,
                Delivery::Answered,
                Delivery::Answered,
            ),
            (
                404,
                ProviderErrorKind::NotFound,
                Delivery::Answered,
                Delivery::Answered,
            ),
            (
                409,
                ProviderErrorKind::Rejected,
                Delivery::Answered,
                Delivery::Uncertain,
            ),
            (
                408,
                ProviderErrorKind::Timeout,
                Delivery::Answered,
                Delivery::Uncertain,
            ),
            (
                429,
                ProviderErrorKind::RateLimited,
                Delivery::Answered,
                Delivery::Uncertain,
            ),
            (
                302,
                ProviderErrorKind::InvalidResponse,
                Delivery::Answered,
                Delivery::Uncertain,
            ),
            (
                500,
                ProviderErrorKind::Unavailable,
                Delivery::Answered,
                Delivery::Uncertain,
            ),
            (
                504,
                ProviderErrorKind::Unavailable,
                Delivery::Answered,
                Delivery::Uncertain,
            ),
        ] {
            let code = StatusCode::from_u16(status).unwrap();
            let read = classify(code, RequestKind::Read).unwrap();
            let write = classify(code, RequestKind::StateChanging).unwrap();
            assert_eq!(
                (read.kind, read.delivery, read.http_status),
                (kind, read_delivery, Some(status))
            );
            assert_eq!(
                (write.kind, write.delivery),
                (kind, write_delivery),
                "{status}"
            );
        }
        assert_eq!(classify(StatusCode::OK, RequestKind::StateChanging), None);
    }

    #[test]
    fn requests_never_leave_the_provider_origin() {
        assert!(ProviderHttp::new("http://api.example.test", TIMEOUTS, HeaderMap::new()).is_err());
        assert!(
            ProviderHttp::new("https://api.example.test/v1", TIMEOUTS, HeaderMap::new()).is_err()
        );
        assert!(
            ProviderHttp::new(
                "https://user:pass@api.example.test",
                TIMEOUTS,
                HeaderMap::new()
            )
            .is_err()
        );
        let http =
            ProviderHttp::new("https://api.example.test", TIMEOUTS, HeaderMap::new()).unwrap();
        for path in [
            "//evil.example/x",
            "/../x",
            "/a/./b",
            "x",
            "/a?b=c",
            "/a#b",
            "/a b",
            "/a%2fb",
            "/a\\b",
        ] {
            assert_eq!(
                http.url(path, &[])
                    .err()
                    .map(|error| (error.kind, error.delivery)),
                Some((ProviderErrorKind::Configuration, Delivery::NotSent)),
                "{path}"
            );
        }
        let url = http
            .url("/payment/status", &[("reference", "a b&c")])
            .unwrap();
        assert_eq!(
            url.as_str(),
            "https://api.example.test/payment/status?reference=a+b%26c"
        );
    }

    #[tokio::test]
    async fn answers_are_read_whole_bounded_and_hashed() {
        let (origin, server) = serve_once(Some(answer("200 OK", r#"{"ok":true}"#)));
        let response = client(origin).get("/status", &[("id", "7")]).await.unwrap();
        let request = server.join().unwrap().to_ascii_lowercase();
        assert!(
            request.starts_with("get /status?id=7 http/1.1"),
            "{request}"
        );
        assert!(request.contains("x-test-key: secret-value"));
        assert!(request.contains("accept: application/json"));
        assert_eq!(response.body, br#"{"ok":true}"#);
        assert_eq!(
            response.sha256,
            <[u8; 32]>::from(Sha256::digest(br#"{"ok":true}"#))
        );

        let huge = "x".repeat(MAX_RESPONSE_BYTES + 1);
        let (origin, server) = serve_once(Some(answer("200 OK", &huge)));
        let error = client(origin).get("/status", &[]).await.unwrap_err();
        server.join().unwrap();
        assert_eq!(
            (error.kind, error.delivery),
            (ProviderErrorKind::InvalidResponse, Delivery::Answered)
        );

        let (origin, server) = serve_once(Some(String::from(
            "HTTP/1.1 302 Found\r\nLocation: https://elsewhere.example/\r\nContent-Length: 0\r\nRetry-After: 9\r\nConnection: close\r\n\r\n",
        )));
        let response = client(origin).get("/status", &[]).await.unwrap();
        server.join().unwrap();
        let error = response.failure(RequestKind::Read).unwrap();
        assert_eq!(
            (error.kind, error.http_status),
            (ProviderErrorKind::InvalidResponse, Some(302))
        );
    }

    #[tokio::test]
    async fn transport_failures_say_whether_the_request_may_have_arrived() {
        // Nothing listens on a port that was just released: certainly not sent.
        let closed = TcpListener::bind("127.0.0.1:0").unwrap();
        let origin = Url::parse(&format!("http://{}/", closed.local_addr().unwrap())).unwrap();
        drop(closed);
        let error = client(origin).get("/status", &[]).await.unwrap_err();
        assert_eq!(
            (error.kind, error.delivery),
            (ProviderErrorKind::Transport, Delivery::NotSent)
        );

        // The provider read the whole request and hung up: it may have acted.
        let (origin, server) = serve_once(None);
        let error = client(origin)
            .send(
                Method::POST,
                "/transfer",
                &[],
                Some(&serde_json::json!({"amount": 1})),
                RequestKind::StateChanging,
            )
            .await
            .unwrap_err();
        assert!(server.join().unwrap().contains(r#"{"amount":1}"#));
        assert_eq!(error.delivery, Delivery::Uncertain);
        assert!(!error.safe_to_resend());
    }
}
