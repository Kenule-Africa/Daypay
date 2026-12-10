//! Brevo transactional email (Batch 3).
//!
//! Sends through `POST https://api.brevo.com/v3/smtp/email` with the `api-key`
//! header. A `201` answer carries `messageId`, the reference later delivery
//! reports name. Acceptance is not delivery.
//!
//! Every request carries the delivery's stable UUID as Brevo's idempotency key
//! (`"headers": {"idempotencyKey": "<uuid>"}` in the JSON body). Brevo keeps a
//! key for 15 minutes by one page of its documentation and 30 by another;
//! DeyPay relies on [`IDEMPOTENCY_SECONDS`] (12 minutes) counted from the first
//! attempt. A request repeating a key Brevo has already processed is refused
//! with `400` and code `duplicate_parameter` (`duplicate_request` and "already
//! processed" are read the same way): that is [`Delivery::Duplicate`], which
//! proves an earlier attempt reached Brevo but not that it was accepted or
//! delivered, so it is never recorded as acceptance.
//!
//! A request whose answer was lost (timeout, a dropped connection after
//! sending, a `500` or `504`, an answer without `messageId`) is
//! [`Delivery::Uncertain`]: the caller may resend it with the same key inside
//! the window and must decide outside it whether a second copy is acceptable.
//! A request refused before it could reach Brevo (connection refused, `502`,
//! `503`) is [`Delivery::Transient`]. Missing credits or a refused credential
//! are operational faults that an operator can fix, so they are retried within
//! the bounded attempts rather than recorded as a permanent refusal.
//!
//! Delivery reports arrive as webhooks authenticated by a shared token in the
//! `X-DeyPay-Webhook-Token` header (the public proxy removes `Authorization`).
use crate::resend::{Delivery, EmailDelivery, Message, SendResult, Stream};
use reqwest::{Client, StatusCode, Url};
use serde_json::{Value, json};
use std::time::Duration;
use uuid::Uuid;
use zeroize::Zeroizing;

pub const WEBHOOK_TOKEN_HEADER: &str = "x-deypay-webhook-token";
const ENDPOINT: &str = "https://api.brevo.com/v3/smtp/email";
const MAX_BODY: usize = 16_384;
/// The idempotency window DeyPay relies on: well inside the shorter of the
/// two retention periods Brevo documents (15 minutes), leaving room for a
/// request sent at the end of the window to reach Brevo.
pub const IDEMPOTENCY_SECONDS: i32 = 720;
const _: () = assert!(IDEMPOTENCY_SECONDS > 0 && IDEMPOTENCY_SECONDS < 15 * 60);

pub struct Brevo {
    client: Client,
    key: reqwest::header::HeaderValue,
    endpoint: Url,
    name: String,
    security: String,
    transaction: String,
}

/// A plain mailbox `local@domain` with no display name or whitespace.
pub fn valid_sender(address: &str) -> bool {
    let Some((local, domain)) = address.split_once('@') else {
        return false;
    };
    address.len() <= 254
        && !local.is_empty()
        && local.len() <= 64
        && domain.contains('.')
        && !domain.starts_with(['.', '-'])
        && !domain.ends_with(['.', '-'])
        && local
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._+-".contains(&b))
        && domain
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b".-".contains(&b))
}

impl Brevo {
    pub fn new(
        key: &str,
        name: &str,
        security: &str,
        transaction: &str,
        timeout: Duration,
    ) -> Result<Self, &'static str> {
        if key.is_empty()
            || key.len() > 512
            || key.chars().any(|c| c.is_whitespace() || c.is_control())
        {
            return Err("Invalid BREVO_API_KEY");
        }
        if !valid_sender(security) {
            return Err("Invalid BREVO_SECURITY_SENDER");
        }
        if !valid_sender(transaction) {
            return Err("Invalid BREVO_TRANSACTION_SENDER");
        }
        let name = name.trim();
        if name.is_empty() || name.len() > 70 || name.chars().any(char::is_control) {
            return Err("Invalid BREVO_SENDER_NAME");
        }
        let mut header =
            reqwest::header::HeaderValue::from_str(key).map_err(|_| "Invalid BREVO_API_KEY")?;
        header.set_sensitive(true);
        let client = Client::builder()
            .timeout(timeout)
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(|_| "Cannot configure Brevo transport")?;
        Ok(Self {
            client,
            key: header,
            endpoint: Url::parse(ENDPOINT).expect("fixed Brevo URL"),
            name: name.to_owned(),
            security: security.to_owned(),
            transaction: transaction.to_owned(),
        })
    }

    /// Reads the settings named in RUNTIME.md. The key stays zeroized.
    pub fn from_env(timeout: Duration) -> Result<Self, &'static str> {
        let key =
            Zeroizing::new(std::env::var("BREVO_API_KEY").map_err(|_| "Missing BREVO_API_KEY")?);
        let var =
            |name: &'static str, missing: &'static str| std::env::var(name).map_err(|_| missing);
        Self::new(
            &key,
            &std::env::var("BREVO_SENDER_NAME").unwrap_or_else(|_| "DeyPay".into()),
            &var("BREVO_SECURITY_SENDER", "Missing BREVO_SECURITY_SENDER")?,
            &var(
                "BREVO_TRANSACTION_SENDER",
                "Missing BREVO_TRANSACTION_SENDER",
            )?,
            timeout,
        )
    }

    fn body(&self, id: Uuid, message: &Message) -> Value {
        let sender = match message.stream {
            Stream::Security => &self.security,
            Stream::Transaction => &self.transaction,
        };
        json!({
            "sender": {"name": self.name, "email": sender},
            "to": [{"email": message.to[0]}],
            "subject": message.subject,
            "htmlContent": message.html,
            "textContent": message.text,
            "tags": [message.kind],
            "headers": {
                "idempotencyKey": id.to_string(),
                "X-Deypay-Message": format!("{}/{id}", message.kind),
            },
        })
    }

    async fn deliver(&self, id: Uuid, message: &Message) -> Delivery {
        let response = self
            .client
            .post(self.endpoint.clone())
            .header("api-key", self.key.clone())
            .header(reqwest::header::ACCEPT, "application/json")
            .json(&self.body(id, message))
            .send()
            .await;
        let mut response = match response {
            Ok(response) => response,
            Err(error) if error.is_connect() || error.is_builder() => return Delivery::Transient,
            Err(_) => return Delivery::Uncertain,
        };
        let status = response.status();
        if status == StatusCode::TOO_MANY_REQUESTS {
            let delay = response
                .headers()
                .get("x-sib-ratelimit-reset")
                .and_then(|h| h.to_str().ok())
                .and_then(|s| s.trim().parse::<u64>().ok())
                .unwrap_or(0);
            return Delivery::RateLimited(delay);
        }
        match status {
            StatusCode::BAD_GATEWAY | StatusCode::SERVICE_UNAVAILABLE => {
                return Delivery::Transient;
            }
            StatusCode::UNAUTHORIZED | StatusCode::PAYMENT_REQUIRED | StatusCode::FORBIDDEN => {
                return Delivery::Transient;
            }
            s if s.is_server_error() || s == StatusCode::REQUEST_TIMEOUT => {
                return Delivery::Uncertain;
            }
            _ => {}
        }
        let mut bytes = Vec::new();
        loop {
            match response.chunk().await {
                Ok(Some(chunk)) if bytes.len() + chunk.len() <= MAX_BODY => {
                    bytes.extend_from_slice(&chunk)
                }
                Ok(None) => break,
                _ if status.is_success() => return Delivery::Uncertain,
                _ => break,
            }
        }
        let body = serde_json::from_slice::<Value>(&bytes).unwrap_or_default();
        if status.is_success() {
            return match body["messageId"].as_str().filter(|r| valid_reference(r)) {
                Some(reference) => Delivery::Accepted(Some(reference.to_owned())),
                None => Delivery::Uncertain,
            };
        }
        if status == StatusCode::BAD_REQUEST {
            let already_processed = body["message"]
                .as_str()
                .is_some_and(|m| m.to_ascii_lowercase().contains("already processed"));
            return match body["code"].as_str().unwrap_or("") {
                "unauthorized" | "permission_denied" | "not_enough_credits" => Delivery::Transient,
                "duplicate_parameter" | "duplicate_request" => Delivery::Duplicate,
                _ if already_processed => Delivery::Duplicate,
                _ => Delivery::Permanent,
            };
        }
        Delivery::Permanent
    }
}

impl EmailDelivery for Brevo {
    fn send<'a>(&'a self, id: Uuid, message: &'a Message) -> SendResult<'a> {
        Box::pin(self.deliver(id, message))
    }

    fn idempotency_seconds(&self) -> i32 {
        IDEMPOTENCY_SECONDS
    }
}

/// A provider reference as the database stores it: printable ASCII, 1–200.
pub fn valid_reference(value: &str) -> bool {
    (1..=200).contains(&value.len()) && value.bytes().all(|b| (b'!'..=b'~').contains(&b))
}

/// What a delivery report says about one accepted email.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EmailEvent {
    /// Brevo's `message-id`, as returned at acceptance.
    pub reference: String,
    /// DELIVERED, HARD_BOUNCE, BLOCKED, INVALID_ADDRESS or COMPLAINT.
    pub outcome: &'static str,
    /// `ts_event`, seconds since the epoch (UTC), when Brevo gave it.
    pub occurred_at: Option<i64>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum ReportRejection {
    Unauthenticated,
    Malformed,
}

/// Authenticates Brevo's delivery reports with a shared token.
pub struct BrevoWebhooks {
    token: Zeroizing<String>,
}

impl BrevoWebhooks {
    pub fn new(token: &str) -> Result<Self, &'static str> {
        if token.len() < 32 || token.len() > 256 || !token.bytes().all(|b| b.is_ascii_graphic()) {
            return Err("BREVO_WEBHOOK_TOKEN must be 32 to 256 printable characters");
        }
        Ok(Self {
            token: Zeroizing::new(token.to_owned()),
        })
    }

    pub fn from_env() -> Result<Option<Self>, &'static str> {
        match std::env::var("BREVO_WEBHOOK_TOKEN") {
            Ok(token) => Self::new(&token).map(Some),
            Err(_) => Ok(None),
        }
    }

    /// Checks the token (in constant time) and reads the reports. Events that
    /// say nothing final (sent, deferred, soft bounces, opens, clicks) are
    /// dropped: Brevo keeps trying after a soft bounce or deferral.
    pub fn read(
        &self,
        token: Option<&[u8]>,
        body: &[u8],
    ) -> Result<Vec<EmailEvent>, ReportRejection> {
        let given = token.ok_or(ReportRejection::Unauthenticated)?;
        let expected = self.token.as_bytes();
        let mut diff =
            (given.len() ^ expected.len()) as u8 | u8::from(given.len() != expected.len());
        for (index, byte) in expected.iter().enumerate() {
            diff |= byte ^ given.get(index).copied().unwrap_or(0);
        }
        if diff != 0 {
            return Err(ReportRejection::Unauthenticated);
        }
        if body.len() > 262_144 {
            return Err(ReportRejection::Malformed);
        }
        let value: Value = serde_json::from_slice(body).map_err(|_| ReportRejection::Malformed)?;
        let items = match value {
            Value::Array(items) if items.len() <= 500 => items,
            Value::Object(_) => vec![value],
            _ => return Err(ReportRejection::Malformed),
        };
        let mut events = Vec::new();
        for item in &items {
            let outcome = match item["event"].as_str() {
                Some("delivered") => "DELIVERED",
                Some("hard_bounce" | "hardBounce") => "HARD_BOUNCE",
                Some("blocked") => "BLOCKED",
                Some("invalid_email" | "invalid" | "error") => "INVALID_ADDRESS",
                Some("spam") => "COMPLAINT",
                Some(_) => continue,
                None => return Err(ReportRejection::Malformed),
            };
            let Some(reference) = item["message-id"].as_str().filter(|r| valid_reference(r)) else {
                return Err(ReportRejection::Malformed);
            };
            events.push(EmailEvent {
                reference: reference.to_owned(),
                outcome,
                occurred_at: item["ts_event"].as_i64(),
            });
        }
        Ok(events)
    }
}

#[cfg(test)]
mod tests;
