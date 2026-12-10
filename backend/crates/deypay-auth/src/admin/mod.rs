//! Administrative authentication (IMP-P16-001, DEC-044/045).
//!
//! Administrators are not customers: they sign in on the admin origin with a
//! password and a mandatory TOTP factor, hold a separate `__Host-deypay_admin`
//! cookie (SameSite=Strict, no persistent lifetime), and act only through the
//! `admin.*` interface of PostgreSQL. Every administrative statement runs in
//! a transaction that first calls `admin.bind`, which derives the operator
//! from the session token digest; the operator is never taken from the
//! request body, a header or a frontend identifier.
use crate::sessions::postgres::SessionToken;
use axum::{
    http::{HeaderMap, HeaderValue, StatusCode, header},
    response::Response,
};
use deypay_shared::errors::error;
use serde_json::{Value, json};
use sqlx::{PgConnection, PgPool, Row};
use uuid::Uuid;

pub mod recovery_codes;
pub mod routes;
pub mod sealing;
pub mod totp;

pub const COOKIE: &str = "__Host-deypay_admin";
const COOKIE_ATTRIBUTES: &str = "Path=/; Secure; HttpOnly; SameSite=Strict";

/// SHA-256 of a session token: the only form PostgreSQL ever receives.
pub type TokenDigest = [u8; 32];

pub fn token_digest(token: &SessionToken) -> TokenDigest {
    let mut digest = [0u8; 32];
    hex::decode_to_slice(token.digest(), &mut digest).expect("SHA-256 hex is 64 characters");
    digest
}

/// A repeated, empty or malformed admin cookie.
#[derive(Debug)]
pub struct AmbiguousCookie;

/// The admin cookie, refusing ambiguity (a repeated or malformed cookie)
/// even across separate Cookie fields. The customer cookie is ignored.
pub fn request_token(headers: &HeaderMap) -> Result<Option<SessionToken>, AmbiguousCookie> {
    let mut token = None;
    for field in headers.get_all(header::COOKIE) {
        for item in field.to_str().map_err(|_| AmbiguousCookie)?.split(';') {
            let item = item.trim();
            if item == COOKIE {
                return Err(AmbiguousCookie);
            }
            if let Some((COOKIE, value)) = item.split_once('=') {
                if token.is_some() {
                    return Err(AmbiguousCookie);
                }
                token = Some(SessionToken::from_cookie(value).ok_or(AmbiguousCookie)?);
            }
        }
    }
    Ok(token)
}

pub fn request_digest(headers: &HeaderMap) -> Option<TokenDigest> {
    request_token(headers)
        .ok()
        .flatten()
        .map(|t| token_digest(&t))
}

pub fn session_cookie(token: &SessionToken) -> HeaderValue {
    let mut value = HeaderValue::from_str(&format!(
        "{COOKIE}={}; {COOKIE_ATTRIBUTES}",
        token.cookie_value().as_str()
    ))
    .expect("session token uses lowercase hex");
    value.set_sensitive(true);
    value
}

pub fn expired_cookie() -> HeaderValue {
    let mut value = HeaderValue::from_str(&format!("{COOKIE}=; {COOKIE_ATTRIBUTES}; Max-Age=0"))
        .expect("static cookie attributes");
    value.set_sensitive(true);
    value
}

pub struct Operator {
    pub id: Uuid,
    pub session: Uuid,
    pub step_up: bool,
}

/// Establishes the operator for the current transaction. With `step_up`,
/// PostgreSQL refuses (AD428) unless MFA was completed within the step-up
/// window; sensitive functions check the same window themselves.
pub async fn bind(
    conn: &mut PgConnection,
    digest: &TokenDigest,
    step_up: bool,
) -> Result<Operator, sqlx::Error> {
    sqlx::query("SELECT set_config('statement_timeout', '15s', true)")
        .execute(&mut *conn)
        .await?;
    let row = sqlx::query("SELECT operator_id, session_id, step_up FROM admin.bind($1, $2)")
        .bind(&digest[..])
        .bind(step_up)
        .fetch_one(&mut *conn)
        .await?;
    Ok(Operator {
        id: row.try_get(0)?,
        session: row.try_get(1)?,
        step_up: row.try_get(2)?,
    })
}

/// A typed argument for an administrative function call.
pub enum Arg {
    Text(Option<String>),
    Uuid(Option<Uuid>),
    Bool(Option<bool>),
    Int(Option<i32>),
    BigInt(Option<i64>),
    Json(Option<Value>),
    Bytes(Option<Vec<u8>>),
}

/// Runs one `admin.*` statement returning a single jsonb value inside a
/// transaction bound to the cookie's operator.
pub async fn call(
    pool: &PgPool,
    digest: &TokenDigest,
    step_up: bool,
    sql: &str,
    args: Vec<Arg>,
) -> Result<Value, sqlx::Error> {
    let mut tx = pool.begin().await?;
    bind(&mut tx, digest, step_up).await?;
    let mut query = sqlx::query_scalar::<_, Value>(sql);
    for arg in args {
        query = match arg {
            Arg::Text(v) => query.bind(v),
            Arg::Uuid(v) => query.bind(v),
            Arg::Bool(v) => query.bind(v),
            Arg::Int(v) => query.bind(v),
            Arg::BigInt(v) => query.bind(v),
            Arg::Json(v) => query.bind(v),
            Arg::Bytes(v) => query.bind(v),
        };
    }
    let value = query.fetch_one(&mut *tx).await?;
    tx.commit().await?;
    Ok(value)
}

pub fn invalid_request() -> Response {
    error(
        StatusCode::UNPROCESSABLE_ENTITY,
        "INVALID_REQUEST",
        "The request is not valid.",
        json!({}),
    )
}

pub fn unauthenticated() -> Response {
    let mut response = error(
        StatusCode::UNAUTHORIZED,
        "ADMIN_UNAUTHENTICATED",
        "Sign in to continue.",
        json!({}),
    );
    response
        .headers_mut()
        .insert(header::SET_COOKIE, expired_cookie());
    response
}

pub fn unavailable() -> Response {
    error(
        StatusCode::SERVICE_UNAVAILABLE,
        "SERVICE_UNAVAILABLE",
        "The service is temporarily unavailable.",
        json!({}),
    )
}

fn domain_code(code: &str) -> bool {
    let bytes = code.as_bytes();
    bytes.len() == 5
        && bytes[..2].iter().all(u8::is_ascii_uppercase)
        && bytes[2..].iter().all(u8::is_ascii_digit)
        && !matches!(&code[..2], "XX" | "HV")
}

/// Maps a PostgreSQL refusal to an HTTP response. Messages written by the
/// DeyPay functions themselves (custom SQLSTATE classes) are shown to the
/// administrator; any other database error stays generic.
pub fn failure(e: &sqlx::Error) -> Response {
    let Some(db) = e.as_database_error() else {
        tracing::error!(error = %e, "administrative database call failed");
        return unavailable();
    };
    let code = db.code().map(|c| c.into_owned()).unwrap_or_default();
    let (status, kind) = match code.as_str() {
        "AD401" | "LE016" => return unauthenticated(),
        "AD403" | "LE013" => (StatusCode::FORBIDDEN, "ADMIN_FORBIDDEN"),
        "AD428" => (StatusCode::PRECONDITION_REQUIRED, "STEP_UP_REQUIRED"),
        "AD423" => (StatusCode::LOCKED, "ADMIN_LOCKED"),
        "AD429" => (StatusCode::TOO_MANY_REQUESTS, "RATE_LIMITED"),
        "55000" | "40001" | "40P01" => (StatusCode::CONFLICT, "CONFLICT"),
        "57014" => (StatusCode::SERVICE_UNAVAILABLE, "TIMEOUT"),
        c if domain_code(c) && c.ends_with("404") => (StatusCode::NOT_FOUND, "NOT_FOUND"),
        c if domain_code(c) && c.ends_with("409") => (StatusCode::CONFLICT, "CONFLICT"),
        c if domain_code(c) => (StatusCode::UNPROCESSABLE_ENTITY, "REFUSED"),
        c if c.starts_with("22") || c.starts_with("23") => return invalid_request(),
        _ => {
            tracing::error!(sqlstate = %code, "administrative database call failed");
            return unavailable();
        }
    };
    let message = if domain_code(&code) || status == StatusCode::CONFLICT {
        db.message()
    } else {
        "The request was refused."
    };
    error(status, kind, message, json!({ "sqlstate": code }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_one_well_formed_admin_cookie_is_accepted() {
        let token = SessionToken::generate().unwrap();
        let set_cookie = session_cookie(&token);
        assert!(set_cookie.is_sensitive());
        let (pair, attrs) = set_cookie.to_str().unwrap().split_once("; ").unwrap();
        assert_eq!(attrs, "Path=/; Secure; HttpOnly; SameSite=Strict");
        assert!(
            !attrs.contains("Max-Age"),
            "administrators get no persistent cookie"
        );
        let mut headers = HeaderMap::new();
        assert!(request_token(&headers).unwrap().is_none());
        headers.append(
            header::COOKIE,
            HeaderValue::from_static("__Host-deypay_session=00"),
        );
        assert!(
            request_token(&headers).unwrap().is_none(),
            "the customer cookie never authenticates an administrator"
        );
        headers.append(header::COOKIE, HeaderValue::from_str(pair).unwrap());
        assert_eq!(request_digest(&headers), Some(token_digest(&token)));
        headers.append(header::COOKIE, HeaderValue::from_str(pair).unwrap());
        assert!(request_token(&headers).is_err());
        headers.insert(
            header::COOKIE,
            HeaderValue::from_static("__Host-deypay_admin=zz"),
        );
        assert!(request_token(&headers).is_err());
    }

    #[test]
    fn only_deypay_classes_are_domain_refusals() {
        for code in ["AD409", "LE013", "KY424", "WD020"] {
            assert!(domain_code(code));
        }
        for code in ["XX000", "HV000", "P0001", "23505", "42501", "AD40"] {
            assert!(!domain_code(code));
        }
    }
}
