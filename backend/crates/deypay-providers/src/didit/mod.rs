//! Didit identity verification (Batch 3, DEC-042).
//!
//! Only the KYC worker holds `DIDIT_API_KEY`. It creates hosted verification
//! sessions (`POST /v3/session/`) and fetches decisions
//! (`GET /v3/session/{id}/decision/`), both with the `x-api-key` header. The
//! workflow (ID document, liveness and face match only) is chosen by
//! `DIDIT_WORKFLOW_ID`; nothing here names a workflow.
//!
//! Webhooks are authenticated with `DIDIT_WEBHOOK_SECRET` (HMAC-SHA256,
//! hex) and an `X-Timestamp` within five minutes. Didit documents two
//! signatures that cover the body: `X-Signature` over the exact bytes sent
//! and `X-Signature-V2` over the canonical JSON (sorted keys, compact,
//! unescaped Unicode, whole floats as integers). Either is accepted. A webhook
//! only marks the session due: the decision is always fetched again.
use hmac::{Hmac, Mac};
use reqwest::{Client, StatusCode, Url};
use serde_json::{Value, json};
use sha2::Sha256;
use std::time::Duration;
use uuid::Uuid;
use zeroize::Zeroizing;

const BASE: &str = "https://verification.didit.me";
const MAX_BODY: usize = 1 << 20;
pub const FRESHNESS_SECONDS: i64 = 300;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Environment {
    Sandbox,
    Production,
}

impl Environment {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Sandbox => "sandbox",
            Self::Production => "production",
        }
    }
}

/// What a failed call means for the caller.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DiditError {
    /// Retry later: network, rate limit, server error, credits or credentials.
    Transient(u64),
    /// Didit refused the request itself.
    Permanent,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Session {
    pub session_id: Uuid,
    pub url: String,
    /// RFC 3339 as Didit returned it; validated by the database.
    pub expires_at: Option<String>,
}

/// The parts of a decision DeyPay keeps or evaluates. Names are only held
/// in memory for the comparison with the customer's profile.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Decision {
    pub status: String,
    pub workflow_id: Option<Uuid>,
    pub vendor_data: Option<String>,
    pub id_document: Option<String>,
    pub liveness: Option<String>,
    pub face_match: Option<String>,
    pub document_names: Vec<String>,
}

pub struct Didit {
    client: Client,
    key: reqwest::header::HeaderValue,
    base: Url,
    workflow: Uuid,
    callback: Url,
    environment: Environment,
}

impl Didit {
    pub fn new(
        key: &str,
        workflow: Uuid,
        callback: &str,
        environment: Environment,
        timeout: Duration,
    ) -> Result<Self, &'static str> {
        if key.is_empty()
            || key.len() > 512
            || key.chars().any(|c| c.is_whitespace() || c.is_control())
        {
            return Err("Invalid DIDIT_API_KEY");
        }
        let callback = Url::parse(callback).map_err(|_| "Invalid DIDIT_CALLBACK_URL")?;
        if callback.scheme() != "https"
            && !(environment == Environment::Sandbox
                && matches!(callback.host_str(), Some("localhost" | "127.0.0.1")))
            || callback.host().is_none()
            || !callback.username().is_empty()
            || callback.password().is_some()
            || callback.fragment().is_some()
        {
            return Err("Invalid DIDIT_CALLBACK_URL");
        }
        let mut header =
            reqwest::header::HeaderValue::from_str(key).map_err(|_| "Invalid DIDIT_API_KEY")?;
        header.set_sensitive(true);
        let client = Client::builder()
            .timeout(timeout)
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(|_| "Cannot configure Didit transport")?;
        Ok(Self {
            client,
            key: header,
            base: Url::parse(BASE).expect("fixed Didit URL"),
            workflow,
            callback,
            environment,
        })
    }

    /// `DIDIT_API_KEY`, `DIDIT_WORKFLOW_ID`, `DIDIT_ENVIRONMENT`
    /// (`sandbox` or `production`) and `DIDIT_CALLBACK_URL`. `None` when no
    /// key is configured: the KYC lane then stays off.
    pub fn from_env(timeout: Duration) -> Result<Option<Self>, &'static str> {
        let Ok(key) = std::env::var("DIDIT_API_KEY").map(Zeroizing::new) else {
            return Ok(None);
        };
        let workflow = std::env::var("DIDIT_WORKFLOW_ID")
            .ok()
            .and_then(|v| Uuid::parse_str(v.trim()).ok())
            .ok_or("Invalid DIDIT_WORKFLOW_ID")?;
        let environment = match std::env::var("DIDIT_ENVIRONMENT").as_deref() {
            Ok("sandbox") => Environment::Sandbox,
            Ok("production") => Environment::Production,
            _ => return Err("DIDIT_ENVIRONMENT must be sandbox or production"),
        };
        let callback =
            std::env::var("DIDIT_CALLBACK_URL").map_err(|_| "Missing DIDIT_CALLBACK_URL")?;
        Self::new(&key, workflow, &callback, environment, timeout).map(Some)
    }

    pub fn environment(&self) -> Environment {
        self.environment
    }

    pub fn workflow(&self) -> Uuid {
        self.workflow
    }

    async fn read(response: reqwest::Response) -> Result<(StatusCode, Value), DiditError> {
        let status = response.status();
        if status == StatusCode::TOO_MANY_REQUESTS {
            let delay = response
                .headers()
                .get("retry-after")
                .and_then(|h| h.to_str().ok())
                .and_then(|s| s.trim().parse::<u64>().ok())
                .unwrap_or(60);
            return Err(DiditError::Transient(delay.clamp(1, 3600)));
        }
        if status.is_server_error()
            || matches!(
                status,
                StatusCode::REQUEST_TIMEOUT | StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN
            )
        {
            return Err(DiditError::Transient(60));
        }
        let mut response = response;
        let mut bytes = Vec::new();
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|_| DiditError::Transient(30))?
        {
            if bytes.len() + chunk.len() > MAX_BODY {
                return Err(DiditError::Transient(60));
            }
            bytes.extend_from_slice(&chunk);
        }
        let body = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
        Ok((status, body))
    }

    /// Creates a hosted session for one verification. `vendor_data` is our
    /// verification ID, which Didit echoes in every decision and webhook.
    pub async fn create_session(&self, verification: Uuid) -> Result<Session, DiditError> {
        let url = self.base.join("/v3/session/").expect("fixed path");
        let mut callback = self.callback.clone();
        callback
            .query_pairs_mut()
            .append_pair("verification", &verification.to_string());
        let response = self
            .client
            .post(url)
            .header("x-api-key", self.key.clone())
            .header(reqwest::header::ACCEPT, "application/json")
            .json(&json!({
                "workflow_id": self.workflow.to_string(),
                "vendor_data": verification.to_string(),
                "callback": callback.as_str(),
            }))
            .send()
            .await
            .map_err(|_| DiditError::Transient(30))?;
        let (status, body) = Self::read(response).await?;
        if status == StatusCode::BAD_REQUEST
            && body.to_string().to_ascii_lowercase().contains("credit")
        {
            return Err(DiditError::Transient(3600));
        }
        if !status.is_success() {
            return Err(DiditError::Permanent);
        }
        let session_id = body["session_id"]
            .as_str()
            .and_then(|s| Uuid::parse_str(s).ok());
        let url = body["url"]
            .as_str()
            .filter(|u| u.len() <= 500 && Url::parse(u).is_ok_and(|p| p.scheme() == "https"));
        match (session_id, url) {
            (Some(session_id), Some(url)) => Ok(Session {
                session_id,
                url: url.to_owned(),
                expires_at: body["expires_at"].as_str().map(str::to_owned),
            }),
            // Created but unreadable: retry; the same vendor_data returns
            // the existing unfinished session.
            _ => Err(DiditError::Transient(60)),
        }
    }

    pub async fn decision(&self, session: Uuid) -> Result<Decision, DiditError> {
        let url = self
            .base
            .join(&format!("/v3/session/{session}/decision/"))
            .expect("fixed path");
        let response = self
            .client
            .get(url)
            .header("x-api-key", self.key.clone())
            .header(reqwest::header::ACCEPT, "application/json")
            .send()
            .await
            .map_err(|_| DiditError::Transient(30))?;
        let (status, body) = Self::read(response).await?;
        if !status.is_success() {
            // A 404 for a session we created is not a decision: look again.
            return Err(if status == StatusCode::NOT_FOUND {
                DiditError::Transient(900)
            } else {
                DiditError::Permanent
            });
        }
        parse_decision(&body).ok_or(DiditError::Transient(300))
    }
}

/// The overall status of a feature array: Approved only when every item is
/// Approved; otherwise the first other status. None when the array is absent
/// or empty.
fn feature(body: &Value, key: &str) -> Option<String> {
    let items = body.get(key)?.as_array()?;
    let statuses: Vec<&str> = items
        .iter()
        .map(|item| item["status"].as_str().unwrap_or("Unknown"))
        .collect();
    if statuses.is_empty() {
        return None;
    }
    Some(
        statuses
            .iter()
            .find(|s| !s.eq_ignore_ascii_case("approved"))
            .copied()
            .unwrap_or("Approved")
            .to_owned(),
    )
}

pub fn parse_decision(body: &Value) -> Option<Decision> {
    let status = body["status"].as_str()?.to_owned();
    let mut names = Vec::new();
    if let Some(items) = body["id_verifications"].as_array() {
        for item in items {
            for key in ["full_name", "first_name", "last_name"] {
                if let Some(value) = item[key].as_str().filter(|v| !v.trim().is_empty()) {
                    names.push(value.to_owned());
                }
            }
        }
    }
    Some(Decision {
        status,
        workflow_id: body["workflow_id"]
            .as_str()
            .and_then(|s| Uuid::parse_str(s).ok()),
        vendor_data: body["vendor_data"].as_str().map(str::to_owned),
        id_document: feature(body, "id_verifications"),
        liveness: feature(body, "liveness_checks"),
        face_match: feature(body, "face_matches"),
        document_names: names,
    })
}

/// Lower-case alphabetic words, accents kept as letters.
fn words(value: &str) -> Vec<String> {
    value
        .split(|c: char| !c.is_alphabetic())
        .filter(|w| !w.is_empty())
        .map(str::to_lowercase)
        .collect()
}

/// Whether the profile's first and last names both appear on the document.
/// `None` when the document gave no name: that is not evidence either way.
pub fn names_match(document: &[String], first: &str, last: &str) -> Option<bool> {
    let found: Vec<String> = document.iter().flat_map(|n| words(n)).collect();
    if found.is_empty() {
        return None;
    }
    let (first, last) = (words(first), words(last));
    if first.is_empty() || last.is_empty() {
        return Some(false);
    }
    Some(first.iter().chain(&last).all(|w| found.contains(w)))
}

/// An authenticated webhook: which session to look at again.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Notice {
    pub session_id: Uuid,
    pub event_id: String,
    pub status: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NoticeRejection {
    Unauthenticated,
    Stale,
    Malformed,
}

pub struct DiditWebhooks {
    secret: Zeroizing<Vec<u8>>,
}

/// Didit's V2 canonical form: sorted keys, compact separators, Unicode
/// unescaped and whole floats written as integers.
pub fn canonical(value: &Value) -> String {
    let mut out = String::new();
    write_canonical(value, &mut out);
    out
}

fn write_canonical(value: &Value, out: &mut String) {
    match value {
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            out.push('{');
            for (index, key) in keys.into_iter().enumerate() {
                if index > 0 {
                    out.push(',');
                }
                out.push_str(&serde_json::to_string(key).expect("string"));
                out.push(':');
                write_canonical(&map[key], out);
            }
            out.push('}');
        }
        Value::Array(items) => {
            out.push('[');
            for (index, item) in items.iter().enumerate() {
                if index > 0 {
                    out.push(',');
                }
                write_canonical(item, out);
            }
            out.push(']');
        }
        Value::Number(n) => match n.as_f64() {
            Some(f) if n.is_f64() && f.fract() == 0.0 && f.abs() < 9.0e15 => {
                out.push_str(&(f as i64).to_string())
            }
            _ => out.push_str(&n.to_string()),
        },
        other => out.push_str(&serde_json::to_string(other).expect("json")),
    }
}

impl DiditWebhooks {
    pub fn new(secret: &str) -> Result<Self, &'static str> {
        if secret.len() < 16
            || secret.len() > 512
            || secret.chars().any(|c| c.is_whitespace() || c.is_control())
        {
            return Err("Invalid DIDIT_WEBHOOK_SECRET");
        }
        Ok(Self {
            secret: Zeroizing::new(secret.as_bytes().to_vec()),
        })
    }

    pub fn from_env() -> Result<Option<Self>, &'static str> {
        match std::env::var("DIDIT_WEBHOOK_SECRET") {
            Ok(secret) => Self::new(&secret).map(Some),
            Err(_) => Ok(None),
        }
    }

    fn signed(&self, bytes: &[u8], signature: Option<&str>) -> bool {
        let Some(given) = signature.and_then(|s| hex::decode(s.trim()).ok()) else {
            return false;
        };
        let mut mac = Hmac::<Sha256>::new_from_slice(&self.secret).expect("any key length");
        mac.update(bytes);
        mac.verify_slice(&given).is_ok()
    }

    /// `header` returns a single header value; `now` is Unix seconds.
    pub fn read(
        &self,
        header: impl Fn(&str) -> Option<String>,
        body: &[u8],
        now: i64,
    ) -> Result<Notice, NoticeRejection> {
        let value: Value = serde_json::from_slice(body).map_err(|_| NoticeRejection::Malformed)?;
        let raw = self.signed(body, header("x-signature").as_deref());
        let v2 = !raw
            && self.signed(
                canonical(&value).as_bytes(),
                header("x-signature-v2").as_deref(),
            );
        if !raw && !v2 {
            return Err(NoticeRejection::Unauthenticated);
        }
        let timestamp = header("x-timestamp")
            .and_then(|t| t.trim().parse::<i64>().ok())
            .ok_or(NoticeRejection::Unauthenticated)?;
        if (now - timestamp).abs() > FRESHNESS_SECONDS {
            return Err(NoticeRejection::Stale);
        }
        let session_id = value["session_id"]
            .as_str()
            .and_then(|s| Uuid::parse_str(s).ok())
            .ok_or(NoticeRejection::Malformed)?;
        let status = value["status"].as_str().map(str::to_owned);
        let event_id = match value["event_id"].as_str() {
            Some(id)
                if (1..=128).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_graphic()) =>
            {
                id.to_owned()
            }
            Some(_) => return Err(NoticeRejection::Malformed),
            None => format!(
                "{}:{}:{timestamp}",
                value["webhook_type"].as_str().unwrap_or("status.updated"),
                status.as_deref().unwrap_or("unknown")
            )
            .chars()
            .filter(char::is_ascii_graphic)
            .take(128)
            .collect(),
        };
        Ok(Notice {
            session_id,
            event_id,
            status,
        })
    }
}

#[cfg(test)]
mod tests;
