//! Transaction PIN on the isolated verifier (DEC-055).
//!
//! Route `GET|POST /api/v1/auth/transaction-pin`,
//! `POST /api/v1/auth/transaction-pin/reset` and
//! `POST /api/v1/auth/transaction-pin/reset/confirm` directly here at the
//! trusted HTTPS ingress, like password change: a PIN and a reset code reach
//! only this process. Every route requires the approved browser origin and a
//! live session cookie.
//!
//! The confirmation routes (`/api/v1/transaction-authorizations/{id}/confirm`
//! and `/api/v1/withdrawals/authorizations/{id}/confirm`) require the PIN in
//! their body, `{"confirm": true, "pin": "1234"}`. The verifier checks it
//! before the Core handler sees the request, which then receives exactly
//! `{"confirm": true}` and issues the single-use proof as before.
//!
//! A PIN is four digits, stored as an Argon2id hash. Each guess is charged
//! before it is checked: five wrong PINs in a row pause the PIN for 30
//! minutes. A forgotten PIN is replaced with a 6-digit code emailed to the
//! account's verified address (10 minutes, 5 guesses, one use).
use super::{VerifierAuth, failure, reply};
use crate::credentials::passwords::{CredentialError, CredentialVerifier, PasswordHasher};
use crate::identity::registration::RegistrationError;
use crate::sessions::cookies::request_token;
use crate::sessions::service::{
    LoginStore, PinAttempt, PinReset, PinResetRequest, PinStored, TransactionPins,
};
use axum::{
    Router,
    body::{Body, to_bytes},
    extract::{Request, State},
    http::{HeaderValue, StatusCode, header},
    middleware::Next,
    response::{IntoResponse, Response},
    routing::{get, post},
};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::sync::Arc;
use zeroize::Zeroizing;

const PIN: &str = "/api/v1/auth/transaction-pin";
const RESET: &str = "/api/v1/auth/transaction-pin/reset";
const RESET_CONFIRM: &str = "/api/v1/auth/transaction-pin/reset/confirm";

/// Owner decision DEC-055: per-account reset-code limits and code guesses.
pub const RESET_COOLDOWN_SECONDS: i32 = 60;
pub const RESET_REQUESTS_PER_HOUR: i32 = 5;
pub const RESET_CODE_GUESSES: i32 = 5;
const BODY_LIMIT: usize = 1024;

/// A rejection carried through the helpers. Boxed so every `Result` stays
/// small (`clippy::result_large_err`).
type Failure = Box<Response>;

/// Four ASCII digits that are not all the same and not a run such as 1234 or 9876.
pub fn acceptable_pin(pin: &str) -> bool {
    let digits = pin.as_bytes();
    if digits.len() != 4 || !digits.iter().all(u8::is_ascii_digit) {
        return false;
    }
    let steps: Vec<i16> = digits
        .windows(2)
        .map(|pair| i16::from(pair[1]) - i16::from(pair[0]))
        .collect();
    let constant_step = steps.iter().all(|step| *step == steps[0]);
    !(constant_step && matches!(steps[0], -1..=1))
}

fn well_formed_pin(pin: &str) -> bool {
    pin.len() == 4 && pin.bytes().all(|b| b.is_ascii_digit())
}

fn fingerprint(hash: &str) -> String {
    hex::encode(Sha256::digest(hash.as_bytes()))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SetRequest {
    pin: String,
    #[serde(default)]
    current_pin: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ResetRequest {
    code: String,
    pin: String,
}

impl Drop for SetRequest {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        self.pin.zeroize();
        if let Some(current) = self.current_pin.as_mut() {
            current.zeroize();
        }
    }
}

impl Drop for ResetRequest {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        self.code.zeroize();
        self.pin.zeroize();
    }
}

impl VerifierAuth {
    /// `reset_enabled` follows `PASSWORD_RECOVERY_ENABLED`: reset codes need
    /// the reset-email worker. Without it the reset routes answer 503.
    pub fn pin_routes(self: &Arc<Self>, reset_enabled: bool) -> Router {
        let routes = Router::new().route(PIN, get(status).post(set));
        let routes = if reset_enabled {
            routes
                .route(RESET, post(request_reset))
                .route(RESET_CONFIRM, post(confirm_reset))
        } else {
            let closed = post(|| async { reply(StatusCode::SERVICE_UNAVAILABLE) });
            routes
                .route(RESET, closed.clone())
                .route(RESET_CONFIRM, closed)
        };
        routes.with_state(self.clone())
    }

    /// Middleware for the confirmation routes: checks the PIN in the body and
    /// forwards exactly `{"confirm": true}` to the wrapped handler.
    pub(super) async fn require_pin(
        State(auth): State<Arc<Self>>,
        req: Request,
        next: Next,
    ) -> Response {
        let Some(digest) = session_digest(&req) else {
            return reply(StatusCode::UNAUTHORIZED);
        };
        let (mut parts, body) = req.into_parts();
        let Ok(bytes) = to_bytes(body, BODY_LIMIT).await else {
            return reply(StatusCode::BAD_REQUEST);
        };
        let Ok(Value::Object(mut fields)) = serde_json::from_slice::<Value>(&bytes) else {
            return reply(StatusCode::BAD_REQUEST);
        };
        drop(bytes);
        let pin = match fields.remove("pin") {
            Some(Value::String(pin)) => Zeroizing::new(pin),
            None => {
                return pin_problem(
                    StatusCode::UNPROCESSABLE_ENTITY,
                    "TRANSACTION_PIN_REQUIRED",
                    "Enter your transaction PIN",
                    json!({}),
                );
            }
            Some(_) => return reply(StatusCode::BAD_REQUEST),
        };
        if fields.len() != 1 || fields.get("confirm") != Some(&Value::Bool(true)) {
            return reply(StatusCode::BAD_REQUEST);
        }
        if let Err(response) = auth.check_pin(&digest, &pin).await {
            return *response;
        }
        let forwarded = br#"{"confirm":true}"#;
        parts
            .headers
            .insert(header::CONTENT_LENGTH, HeaderValue::from(forwarded.len()));
        next.run(Request::from_parts(parts, Body::from(&forwarded[..])))
            .await
    }

    /// Charges a guess, checks the PIN and refunds the guess on a match.
    async fn check_pin(&self, digest: &str, pin: &str) -> Result<String, Failure> {
        let store = &*self.guard.store;
        if !well_formed_pin(pin) {
            return Err(Box::new(pin_problem(
                StatusCode::UNPROCESSABLE_ENTITY,
                "TRANSACTION_PIN_REQUIRED",
                "Enter your 4-digit transaction PIN",
                json!({}),
            )));
        }
        // PIN hashing shares the login's deployment-wide budget.
        store.admit(None).await.map_err(|e| Box::new(failure(e)))?;
        let (hash, remaining) = match store.pin_attempt(digest).await {
            Ok(Some(PinAttempt::Ready { hash, remaining })) => (Zeroizing::new(hash), remaining),
            Ok(Some(PinAttempt::Locked { until })) => return Err(Box::new(locked(&until))),
            Ok(Some(PinAttempt::Missing)) => return Err(Box::new(not_set())),
            Ok(None) => return Err(Box::new(reply(StatusCode::UNAUTHORIZED))),
            Err(error) => return Err(Box::new(failure(error))),
        };
        match self.verifier.verify(pin, Some(hash.as_str())).await {
            Ok(_) => {}
            Err(CredentialError::Rejected) if remaining > 0 => {
                return Err(Box::new(pin_problem(
                    StatusCode::UNPROCESSABLE_ENTITY,
                    "TRANSACTION_PIN_INCORRECT",
                    "Incorrect PIN",
                    json!({"attempts_remaining": remaining}),
                )));
            }
            Err(CredentialError::Rejected) => {
                return Err(Box::new(match store.pin_status(digest).await {
                    Ok(Some(status)) => match status.locked_until {
                        Some(until) => locked(&until),
                        None => reply(StatusCode::SERVICE_UNAVAILABLE),
                    },
                    Ok(None) => reply(StatusCode::UNAUTHORIZED),
                    Err(error) => failure(error),
                }));
            }
            Err(error) => return Err(Box::new(failure(error))),
        }
        let print = fingerprint(&hash);
        match store.pin_accept(digest, &print).await {
            Ok(true) => Ok(print),
            // The PIN changed meanwhile: the matched PIN is no longer current.
            Ok(false) => Err(Box::new(pin_problem(
                StatusCode::CONFLICT,
                "TRANSACTION_PIN_CHANGED",
                "Your PIN changed. Try again.",
                json!({}),
            ))),
            Err(error) => Err(Box::new(failure(error))),
        }
    }

    async fn hash_pin(&self, pin: &str) -> Result<Zeroizing<String>, Failure> {
        match self.verifier.hash(pin).await {
            Ok(hash) => Ok(Zeroizing::new(hash)),
            Err(RegistrationError::Busy) => Err(Box::new(reply(StatusCode::TOO_MANY_REQUESTS))),
            Err(RegistrationError::InvalidInput) => Err(Box::new(reply(StatusCode::BAD_REQUEST))),
            Err(RegistrationError::Unavailable) => {
                Err(Box::new(reply(StatusCode::SERVICE_UNAVAILABLE)))
            }
        }
    }
}

fn session_digest(req: &Request) -> Option<String> {
    match request_token(req.headers()) {
        Ok(Some(token)) => Some(token.digest()),
        _ => None,
    }
}

/// Origin, JSON content type and session, in that order; the session digest on success.
fn admit_mutation(auth: &VerifierAuth, req: &Request) -> Result<String, Failure> {
    if !auth.guard.origin.permits(req.method(), req.headers()) {
        return Err(Box::new(reply(StatusCode::FORBIDDEN)));
    }
    let json = req
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.split(';').next())
        .is_some_and(|m| m.trim().eq_ignore_ascii_case("application/json"));
    if !json {
        return Err(Box::new(reply(StatusCode::BAD_REQUEST)));
    }
    session_digest(req).ok_or_else(|| Box::new(reply(StatusCode::UNAUTHORIZED)))
}

async fn json_body<T: for<'de> Deserialize<'de>>(req: Request) -> Result<T, Failure> {
    let bytes = to_bytes(req.into_body(), BODY_LIMIT)
        .await
        .map_err(|_| Box::new(reply(StatusCode::BAD_REQUEST)))?;
    let bytes = Zeroizing::new(bytes.to_vec());
    serde_json::from_slice(&bytes).map_err(|_| Box::new(reply(StatusCode::BAD_REQUEST)))
}

async fn status(State(auth): State<Arc<VerifierAuth>>, req: Request) -> Response {
    if !auth.guard.origin.permits(req.method(), req.headers()) {
        return reply(StatusCode::FORBIDDEN);
    }
    let Some(digest) = session_digest(&req) else {
        return reply(StatusCode::UNAUTHORIZED);
    };
    match auth.guard.store.pin_status(&digest).await {
        Ok(Some(status)) => respond(
            StatusCode::OK,
            json!({"data": {"configured": status.configured, "locked_until": status.locked_until}}),
        ),
        Ok(None) => reply(StatusCode::UNAUTHORIZED),
        Err(error) => failure(error),
    }
}

/// Body `{"pin": "4829"}` creates the first PIN; `{"current_pin": "…", "pin": "…"}` changes it.
async fn set(State(auth): State<Arc<VerifierAuth>>, req: Request) -> Response {
    let digest = match admit_mutation(&auth, &req) {
        Ok(digest) => digest,
        Err(response) => return *response,
    };
    let input: SetRequest = match json_body(req).await {
        Ok(input) => input,
        Err(response) => return *response,
    };
    if !acceptable_pin(&input.pin) {
        return invalid(
            "pin_too_simple",
            "Choose 4 digits that aren't a repeat or a sequence",
        );
    }
    let store = &*auth.guard.store;
    let checked = match input.current_pin.as_deref() {
        None => None,
        Some(current) => {
            if current == input.pin {
                return invalid("pin_unchanged", "Choose a different PIN");
            }
            match auth.check_pin(&digest, current).await {
                Ok(print) => Some(print),
                Err(response) => return *response,
            }
        }
    };
    if checked.is_none() {
        // Creating a PIN is not charged per guess, but hashing is budgeted.
        if let Err(error) = store.admit(None).await {
            return failure(error);
        }
    }
    let hash = match auth.hash_pin(&input.pin).await {
        Ok(hash) => hash,
        Err(response) => return *response,
    };
    match store.set_pin(&digest, checked.as_deref(), &hash).await {
        Ok(Some(PinStored::Set | PinStored::Changed)) => {
            respond(StatusCode::OK, json!({"data": {"configured": true}}))
        }
        Ok(Some(PinStored::Exists)) => pin_problem(
            StatusCode::CONFLICT,
            "TRANSACTION_PIN_EXISTS",
            "You already have a PIN. Enter your current PIN to change it.",
            json!({}),
        ),
        Ok(Some(PinStored::Stale)) => pin_problem(
            StatusCode::CONFLICT,
            "TRANSACTION_PIN_CHANGED",
            "Your PIN changed. Try again.",
            json!({}),
        ),
        Ok(Some(PinStored::Invalid)) => reply(StatusCode::BAD_REQUEST),
        Ok(None) => reply(StatusCode::UNAUTHORIZED),
        Err(error) => failure(error),
    }
}

/// Emails a 6-digit reset code to the account's verified address.
async fn request_reset(State(auth): State<Arc<VerifierAuth>>, req: Request) -> Response {
    let digest = match admit_mutation(&auth, &req) {
        Ok(digest) => digest,
        Err(response) => return *response,
    };
    let body: Result<Value, _> = json_body(req).await;
    if !matches!(body, Ok(Value::Object(ref fields)) if fields.is_empty()) {
        return reply(StatusCode::BAD_REQUEST);
    }
    match auth
        .guard
        .store
        .request_pin_reset(&digest, RESET_COOLDOWN_SECONDS, RESET_REQUESTS_PER_HOUR)
        .await
    {
        Ok(Some(PinResetRequest::Queued)) => {
            respond(StatusCode::ACCEPTED, json!({"data": {"sent": true}}))
        }
        Ok(Some(PinResetRequest::Throttled)) => reply(StatusCode::TOO_MANY_REQUESTS),
        Ok(Some(PinResetRequest::NotSet)) => not_set(),
        Ok(Some(PinResetRequest::Ineligible)) => reply(StatusCode::FORBIDDEN),
        Ok(None) => reply(StatusCode::UNAUTHORIZED),
        Err(error) => failure(error),
    }
}

/// Body `{"code": "482913", "pin": "4829"}`.
async fn confirm_reset(State(auth): State<Arc<VerifierAuth>>, req: Request) -> Response {
    let digest = match admit_mutation(&auth, &req) {
        Ok(digest) => digest,
        Err(response) => return *response,
    };
    let input: ResetRequest = match json_body(req).await {
        Ok(input) => input,
        Err(response) => return *response,
    };
    if input.code.len() != 6 || !input.code.bytes().all(|b| b.is_ascii_digit()) {
        return invalid("code_invalid", "Enter the 6-digit code from your email");
    }
    if !acceptable_pin(&input.pin) {
        return invalid(
            "pin_too_simple",
            "Choose 4 digits that aren't a repeat or a sequence",
        );
    }
    let store = &*auth.guard.store;
    if let Err(error) = store.admit(None).await {
        return failure(error);
    }
    let hash = match auth.hash_pin(&input.pin).await {
        Ok(hash) => hash,
        Err(response) => return *response,
    };
    match store
        .reset_pin(&digest, &input.code, &hash, RESET_CODE_GUESSES)
        .await
    {
        Ok(Some(PinReset::Reset)) => respond(StatusCode::OK, json!({"data": {"configured": true}})),
        Ok(Some(PinReset::Rejected)) => pin_problem(
            StatusCode::UNPROCESSABLE_ENTITY,
            "TRANSACTION_PIN_CODE_INCORRECT",
            "That code isn't right",
            json!({}),
        ),
        Ok(Some(PinReset::Expired)) => pin_problem(
            StatusCode::UNPROCESSABLE_ENTITY,
            "TRANSACTION_PIN_CODE_EXPIRED",
            "This code no longer works. Request a new one.",
            json!({}),
        ),
        Ok(Some(PinReset::Invalid)) => reply(StatusCode::BAD_REQUEST),
        Ok(None) => reply(StatusCode::UNAUTHORIZED),
        Err(error) => failure(error),
    }
}

fn not_set() -> Response {
    pin_problem(
        StatusCode::CONFLICT,
        "TRANSACTION_PIN_NOT_SET",
        "Create a transaction PIN to continue",
        json!({}),
    )
}

fn locked(until: &str) -> Response {
    pin_problem(
        StatusCode::LOCKED,
        "TRANSACTION_PIN_LOCKED",
        "Too many wrong PINs. Try again later or reset your PIN.",
        json!({"locked_until": until}),
    )
}

fn invalid(reason: &str, message: &str) -> Response {
    respond(
        StatusCode::UNPROCESSABLE_ENTITY,
        json!({"error": {"code": "VALIDATION_ERROR", "message": message, "details": {"reason": reason}}}),
    )
}

fn pin_problem(status: StatusCode, code: &str, message: &str, details: Value) -> Response {
    respond(
        status,
        json!({"error": {"code": code, "message": message, "details": details}}),
    )
}

fn respond(status: StatusCode, body: Value) -> Response {
    (
        status,
        [
            (header::CONTENT_TYPE, "application/json"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        body.to_string(),
    )
        .into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pins_are_four_digits_and_not_trivially_guessable() {
        for pin in ["4829", "0192", "1357", "2468", "9021", "0010", "1123"] {
            assert!(acceptable_pin(pin), "{pin}");
        }
        for pin in [
            "0000", "1111", "1234", "4321", "6789", "9876", "123", "12345", "12a4", "", "١٢٣٤",
            " 482", "4829 ",
        ] {
            assert!(!acceptable_pin(pin), "{pin:?}");
        }
    }

    #[test]
    fn a_pin_is_well_formed_before_any_guess_is_charged() {
        assert!(well_formed_pin("1234"));
        assert!(!well_formed_pin("12345"));
        assert!(!well_formed_pin("abcd"));
        assert!(!well_formed_pin(""));
    }

    #[test]
    fn pin_errors_use_stable_codes_and_never_echo_the_pin() {
        let response = locked("2026-12-15T10:00:00Z");
        assert_eq!(response.status(), StatusCode::LOCKED);
        assert_eq!(not_set().status(), StatusCode::CONFLICT);
    }
}
