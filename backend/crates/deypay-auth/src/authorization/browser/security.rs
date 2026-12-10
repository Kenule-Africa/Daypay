//! Account security on the isolated verifier (DEC-040).
//!
//! Route `POST /api/v1/auth/password` and `GET /api/v1/auth/activity` directly
//! here at the trusted HTTPS ingress, like login and recovery: the current and
//! new passwords reach only this process. Both require the approved browser
//! origin and a live session cookie.
//!
//! A password change verifies the current password against the session
//! owner's stored Argon2id hash, applies the enrollment policy and
//! compromised-password screening to the new one, and commits only if the
//! checked hash is still current. Every other session ends; this browser's
//! session continues under a new token. Wrong current passwords are counted
//! in PostgreSQL: after five within 15 minutes, changes pause for the account.
use super::{VerifierAuth, failure, reply, success_for};
use crate::credentials::hashing::Argon2idHasher;
use crate::credentials::passwords::{
    CompromisedPasswords, CredentialError, CredentialVerifier, MAX_PASSWORD_BYTES, PasswordPolicy,
    ScreenedPasswords,
};
use crate::identity::registration::{PasswordEnrollment, RegistrationError};
use crate::sessions::cookies::request_token;
use crate::sessions::postgres::SessionToken;
use crate::sessions::service::{
    AccountSecurity, LoginStore, PasswordChange, SecurityActivity, SessionStore,
};
use axum::{
    Router,
    body::to_bytes,
    extract::{Request, State},
    http::{StatusCode, header},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use deypay_shared::config::Environment;
use serde::Deserialize;
use serde_json::json;
use sha2::{Digest, Sha256};
use std::sync::Arc;

const PASSWORD: &str = "/api/v1/auth/password";
const ACTIVITY: &str = "/api/v1/auth/activity";

type Screening = Arc<dyn CompromisedPasswords + Send>;

/// Password changes need the compromised-password dataset. Without it the
/// change route answers 503 and nothing else is affected.
pub struct SecuritySettings {
    screening: Option<Screening>,
}

impl SecuritySettings {
    pub fn new(screening: Option<Screening>) -> Self {
        Self { screening }
    }

    /// Uses the registration screening dataset when `DEYPAY_SCREENING_FILE`
    /// is configured; an invalid configuration is an error.
    pub fn from_env(environment: Environment) -> Result<Self, &'static str> {
        if std::env::var_os("DEYPAY_SCREENING_FILE").is_none() {
            return Ok(Self { screening: None });
        }
        let dataset = crate::identity::config::screening_from_env(environment)?;
        Ok(Self {
            screening: Some(Arc::new(dataset)),
        })
    }
}

struct Security {
    auth: Arc<VerifierAuth>,
    passwords: Option<ScreenedPasswords<Screening, Argon2idHasher>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ChangeRequest {
    current_password: String,
    new_password: String,
}

impl Drop for ChangeRequest {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        self.current_password.zeroize();
        self.new_password.zeroize();
    }
}

impl VerifierAuth {
    pub fn security_routes(self: &Arc<Self>, settings: SecuritySettings) -> Router {
        let security = Arc::new(Security {
            passwords: settings.screening.map(|screening| ScreenedPasswords {
                policy: PasswordPolicy::ENROLLMENT,
                screening,
                // Shares the login verifier's Argon2id slots and cost profile.
                hasher: self.verifier.clone(),
            }),
            auth: self.clone(),
        });
        Router::new()
            .route(PASSWORD, post(change))
            .route(ACTIVITY, get(activity))
            .with_state(security)
    }
}

async fn change(State(security): State<Arc<Security>>, req: Request) -> Response {
    let auth = &security.auth;
    if !auth.guard.origin.permits(req.method(), req.headers()) {
        return reply(StatusCode::FORBIDDEN);
    }
    let Some(passwords) = &security.passwords else {
        return reply(StatusCode::SERVICE_UNAVAILABLE);
    };
    // Password hashing shares the login's deployment-wide budget.
    if let Err(error) = auth.guard.store.admit(None).await {
        return failure(error);
    }
    let json = req
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.split(';').next())
        .is_some_and(|m| m.trim().eq_ignore_ascii_case("application/json"));
    if !json {
        return reply(StatusCode::BAD_REQUEST);
    }
    let token = match request_token(req.headers()) {
        Ok(Some(token)) => token,
        _ => return reply(StatusCode::UNAUTHORIZED),
    };
    let Ok(body) = to_bytes(req.into_body(), 2 * MAX_PASSWORD_BYTES + 1024).await else {
        return reply(StatusCode::BAD_REQUEST);
    };
    let Ok(input) = serde_json::from_slice::<ChangeRequest>(&body) else {
        return reply(StatusCode::BAD_REQUEST);
    };
    drop(body);
    if input.current_password.is_empty() || input.new_password.is_empty() {
        return reply(StatusCode::BAD_REQUEST);
    }
    let digest = token.digest();
    let store = &*auth.guard.store;
    let credential = match store.session_credential(&digest).await {
        Ok(Some(credential)) => credential,
        Ok(None) => return reply(StatusCode::UNAUTHORIZED),
        Err(error) => return failure(error),
    };
    let Ok(next) = SessionToken::generate() else {
        return reply(StatusCode::SERVICE_UNAVAILABLE);
    };
    match auth
        .verifier
        .verify(&input.current_password, Some(&credential.password_hash))
        .await
    {
        Ok(_) => {}
        Err(CredentialError::Rejected) => {
            return match store.change_password(&digest, &next.digest(), None).await {
                Ok(Some(result)) if result.outcome == PasswordChange::Limited => {
                    reply(StatusCode::TOO_MANY_REQUESTS)
                }
                Ok(Some(_)) => invalid("current_password_incorrect"),
                Ok(None) => reply(StatusCode::UNAUTHORIZED),
                Err(error) => failure(error),
            };
        }
        Err(error) => return failure(error),
    }
    if input.new_password == input.current_password {
        return invalid("password_unchanged");
    }
    let hash = match passwords.enroll(&input.new_password).await {
        Ok(hash) => zeroize::Zeroizing::new(hash),
        Err(RegistrationError::InvalidInput) => return invalid("password_rejected"),
        Err(RegistrationError::Busy) => return reply(StatusCode::TOO_MANY_REQUESTS),
        Err(RegistrationError::Unavailable) => return reply(StatusCode::SERVICE_UNAVAILABLE),
    };
    let fingerprint = hex::encode(Sha256::digest(credential.password_hash.as_bytes()));
    match store
        .change_password(
            &digest,
            &next.digest(),
            Some((fingerprint.as_str(), hash.as_str())),
        )
        .await
    {
        Ok(Some(result)) => match result.outcome {
            PasswordChange::Changed => {
                success_for(&next, result.persistent, result.remaining_seconds)
            }
            PasswordChange::Limited => reply(StatusCode::TOO_MANY_REQUESTS),
            PasswordChange::Stale => respond(
                StatusCode::CONFLICT,
                json!({"error": {"code": "PASSWORD_CHANGED", "message": "Your password changed meanwhile. Sign in again.", "details": {}}}),
            ),
            PasswordChange::Rejected => invalid("current_password_incorrect"),
            PasswordChange::Invalid => reply(StatusCode::BAD_REQUEST),
        },
        Ok(None) => reply(StatusCode::UNAUTHORIZED),
        Err(error) => failure(error),
    }
}

async fn activity(State(security): State<Arc<Security>>, req: Request) -> Response {
    let auth = &security.auth;
    if !auth.guard.origin.permits(req.method(), req.headers()) {
        return reply(StatusCode::FORBIDDEN);
    }
    let token = match request_token(req.headers()) {
        Ok(Some(token)) => token,
        _ => return reply(StatusCode::UNAUTHORIZED),
    };
    let digest = token.digest();
    let store = &*auth.guard.store;
    match store.validate(&digest, None).await {
        Ok(Some(_)) => {}
        Ok(None) => return reply(StatusCode::UNAUTHORIZED),
        Err(error) => return failure(error),
    }
    match store.security_activity(&digest).await {
        Ok(Some(rows)) => {
            let records: Vec<_> = rows.iter().map(record).collect();
            respond(StatusCode::OK, json!({"data": records}))
        }
        Ok(None) => reply(StatusCode::UNAUTHORIZED),
        Err(error) => failure(error),
    }
}

/// Stable, lower-case API values for the stored audit actions and reasons.
fn record(row: &SecurityActivity) -> serde_json::Value {
    let kind = match row.activity.as_str() {
        "LOGIN_SUCCEEDED" => "sign_in",
        "LOGIN_REJECTED" => "sign_in_failed",
        "PASSWORD_CHANGED" => "password_changed",
        "PASSWORD_CHANGE_REJECTED" => "password_change_failed",
        "PASSWORD_RESET_COMPLETED" => "password_reset",
        "SESSION_REVOKED" => "session_ended",
        _ => "other",
    };
    let detail = row.detail.as_deref().map(|reason| match reason {
        "CUSTOMER_LOGOUT" => "signed_out",
        "CUSTOMER_REVOKED" => "revoked",
        "PASSWORD_CHANGED" => "password_changed",
        "PASSWORD_RESET" => "password_reset",
        "IDENTITY_CHANGED" => "account_changed",
        _ => "ended",
    });
    json!({
        "occurred_at": row.occurred_at,
        "activity": kind,
        "detail": detail,
        "device": row.device,
        "is_current": row.is_current,
    })
}

fn invalid(reason: &str) -> Response {
    respond(
        StatusCode::UNPROCESSABLE_ENTITY,
        json!({"error": {"code": "VALIDATION_ERROR", "message": "The password could not be changed", "details": {"reason": reason}}}),
    )
}

fn respond(status: StatusCode, body: serde_json::Value) -> Response {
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
    fn activity_records_use_stable_values_and_carry_no_secrets() {
        let row = SecurityActivity {
            occurred_at: "2026-12-10T10:00:00.000000Z".into(),
            activity: "SESSION_REVOKED".into(),
            detail: Some("CUSTOMER_REVOKED".into()),
            device: Some("Chrome on Windows".into()),
            is_current: false,
        };
        let value = record(&row);
        assert_eq!(value["activity"], "session_ended");
        assert_eq!(value["detail"], "revoked");
        assert_eq!(value.as_object().unwrap().len(), 5);
        let unknown = SecurityActivity {
            activity: "SOMETHING_NEW".into(),
            detail: None,
            ..row
        };
        assert_eq!(record(&unknown)["activity"], "other");
        assert!(record(&unknown)["detail"].is_null());
    }
}
