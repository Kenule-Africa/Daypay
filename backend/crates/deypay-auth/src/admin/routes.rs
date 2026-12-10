//! `/api/v1/admin/auth/*`: sign-in, MFA, invitations, enrollment, step-up,
//! password change and the administrator's own sessions.
use super::{
    Arg, TokenDigest, call, expired_cookie, failure, invalid_request, recovery_codes,
    request_token, sealing::MfaSealer, session_cookie, token_digest, totp, unauthenticated,
    unavailable,
};
use crate::credentials::hashing::Argon2idHasher;
use crate::credentials::passwords::{
    CredentialError, CredentialVerifier, MAX_PASSWORD_BYTES, PasswordHasher, PasswordPolicy,
};
use crate::identity::registration::valid_email;
use crate::sessions::cookies::{BrowserOrigin, device_label};
use crate::sessions::postgres::SessionToken;
use axum::{
    Router,
    body::to_bytes,
    extract::{Path, Request, State},
    http::{HeaderMap, StatusCode, header},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{delete, get, post},
};
use deypay_shared::errors::{error, json_response};
use serde::{Deserialize, de::DeserializeOwned};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use sqlx::{PgPool, Row};
use std::sync::Arc;
use uuid::Uuid;
use zeroize::Zeroize;

const MAX_BODY: usize = 8 * 1024;
const ISSUER: &str = "DeyPay Admin";

/// Administrators choose longer passwords than customers (DEC-045).
pub const ADMIN_PASSWORD: PasswordPolicy = PasswordPolicy {
    minimum_characters: 12,
    ..PasswordPolicy::ENROLLMENT
};

pub struct AdminAuth {
    pool: PgPool,
    origin: BrowserOrigin,
    public_origin: String,
    sealer: MfaSealer,
    hasher: Argon2idHasher,
}

impl AdminAuth {
    pub fn new(
        pool: PgPool,
        origin: &str,
        sealer: MfaSealer,
        hasher: Argon2idHasher,
    ) -> Result<Self, &'static str> {
        let parsed = BrowserOrigin::parse(origin).ok_or("Invalid administrative origin")?;
        Ok(Self {
            pool,
            origin: parsed,
            public_origin: origin.to_owned(),
            sealer,
            hasher,
        })
    }

    /// `ADMIN_ORIGIN` names the exact HTTPS origin of the admin console; the
    /// MFA key comes from the protected file `DEYPAY_ADMIN_MFA_KEY_FILE`.
    pub fn from_env(pool: PgPool) -> Result<Self, &'static str> {
        let origin = std::env::var("ADMIN_ORIGIN").map_err(|_| "Missing ADMIN_ORIGIN")?;
        // OWASP Argon2id baseline (19 MiB, two passes), at most two at once.
        let hasher = Argon2idHasher::new(19_456, 2, 1, 2).map_err(|_| "Invalid hashing costs")?;
        Self::new(pool, &origin, MfaSealer::from_env()?, hasher)
    }

    pub fn pool(&self) -> &PgPool {
        &self.pool
    }

    pub fn public_origin(&self) -> &str {
        &self.public_origin
    }

    /// The one-time link an approver hands to a new or reset administrator.
    /// The token travels in the fragment, which browsers never send to a
    /// server or write to access logs.
    pub fn invitation_link(&self, token: &SessionToken) -> String {
        format!(
            "{}/admin/invitation#{}",
            self.public_origin,
            token.cookie_value().as_str()
        )
    }

    /// Applies the exact-origin check to every state-changing request of the
    /// administrative API, authentication and operations alike.
    pub fn protect(self: &Arc<Self>, routes: Router) -> Router {
        routes.layer(middleware::from_fn_with_state(self.clone(), admit_origin))
    }
}

async fn admit_origin(State(auth): State<Arc<AdminAuth>>, req: Request, next: Next) -> Response {
    if !auth.origin.permits(req.method(), req.headers()) {
        return error(
            StatusCode::FORBIDDEN,
            "ORIGIN_REFUSED",
            "The request origin is not permitted.",
            json!({}),
        );
    }
    next.run(req).await
}

pub fn routes(auth: Arc<AdminAuth>) -> Router {
    Router::new()
        .route("/api/v1/admin/auth/sign-in", post(sign_in))
        .route("/api/v1/admin/auth/mfa", post(verify_code))
        .route("/api/v1/admin/auth/step-up", post(verify_code))
        .route("/api/v1/admin/auth/recovery", post(redeem_recovery))
        .route("/api/v1/admin/auth/invitation", post(accept_invitation))
        .route("/api/v1/admin/auth/enrollment", post(begin_enrollment))
        .route(
            "/api/v1/admin/auth/enrollment/confirm",
            post(confirm_enrollment),
        )
        .route("/api/v1/admin/auth/session", get(session))
        .route("/api/v1/admin/auth/sign-out", post(sign_out))
        .route("/api/v1/admin/auth/password", post(change_password))
        .route("/api/v1/admin/auth/security", get(security))
        .route(
            "/api/v1/admin/auth/sessions/{session_id}",
            delete(end_session),
        )
        .route("/api/v1/admin/me", get(me))
        .with_state(auth)
}

async fn body<T: DeserializeOwned>(req: Request) -> Option<T> {
    let mut types = req.headers().get_all(header::CONTENT_TYPE).iter();
    let json = types
        .next()
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.split(';').next())
        .is_some_and(|v| v.trim().eq_ignore_ascii_case("application/json"));
    if !json || types.next().is_some() {
        return None;
    }
    let bytes = to_bytes(req.into_body(), MAX_BODY).await.ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn with_cookie(mut response: Response, token: &SessionToken) -> Response {
    response
        .headers_mut()
        .insert(header::SET_COOKIE, session_cookie(token));
    response
}

fn without_cookie(mut response: Response) -> Response {
    response
        .headers_mut()
        .insert(header::SET_COOKIE, expired_cookie());
    response
}

fn refused() -> Response {
    error(
        StatusCode::UNAUTHORIZED,
        "SIGN_IN_REFUSED",
        "The email address or password is not correct, or the account cannot sign in.",
        json!({}),
    )
}

fn credential_failure(e: CredentialError) -> Response {
    match e {
        CredentialError::Busy => error(
            StatusCode::SERVICE_UNAVAILABLE,
            "BUSY",
            "Try again in a moment.",
            json!({}),
        ),
        CredentialError::Rejected => refused(),
        CredentialError::Unavailable => unavailable(),
    }
}

fn now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn cookie_digest(headers: &HeaderMap) -> Result<TokenDigest, Response> {
    match request_token(headers) {
        Ok(Some(token)) => Ok(token_digest(&token)),
        _ => Err(unauthenticated()),
    }
}

fn new_token() -> Result<(SessionToken, TokenDigest), Response> {
    let token = SessionToken::generate().map_err(|_| unavailable())?;
    let digest = token_digest(&token);
    Ok((token, digest))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SignIn {
    email: String,
    password: String,
}

impl Drop for SignIn {
    fn drop(&mut self) {
        self.password.zeroize();
    }
}

async fn sign_in(State(auth): State<Arc<AdminAuth>>, req: Request) -> Response {
    let device = device_label(req.headers());
    let Some(input) = body::<SignIn>(req).await else {
        return invalid_request();
    };
    let email = input.email.trim().to_lowercase();
    if !valid_email(&email)
        || input.password.is_empty()
        || input.password.len() > MAX_PASSWORD_BYTES
    {
        return refused();
    }
    let subject: [u8; 32] = Sha256::new()
        .chain_update(b"deypay.admin.login\n")
        .chain_update(email.as_bytes())
        .finalize()
        .into();
    match sqlx::query_scalar::<_, bool>("SELECT admin.admit_login($1)")
        .bind(&subject[..])
        .fetch_one(&auth.pool)
        .await
    {
        Ok(true) => {}
        Ok(false) => {
            return error(
                StatusCode::TOO_MANY_REQUESTS,
                "RATE_LIMITED",
                "Too many sign-in attempts. Wait a few minutes and try again.",
                json!({}),
            );
        }
        Err(e) => return failure(&e),
    }
    let material = match sqlx::query(
        "SELECT user_id, password_hash, status, locked FROM admin.login_material($1)",
    )
    .bind(&email)
    .fetch_optional(&auth.pool)
    .await
    {
        Ok(row) => row,
        Err(e) => return failure(&e),
    };
    let material = match material
        .map(|r| -> Result<(Uuid, String, String, bool), sqlx::Error> {
            Ok((r.try_get(0)?, r.try_get(1)?, r.try_get(2)?, r.try_get(3)?))
        })
        .transpose()
    {
        Ok(m) => m,
        Err(e) => return failure(&e),
    };
    // Unknown addresses spend the same hashing work as known ones.
    let verified = auth
        .hasher
        .verify(&input.password, material.as_ref().map(|m| m.1.as_str()))
        .await;
    let Some((user, phc, status, locked)) = material else {
        return refused();
    };
    match verified {
        Ok(_) => {}
        Err(CredentialError::Rejected) => {
            if let Err(e) = sqlx::query("SELECT admin.record_login_failure($1, 'PASSWORD')")
                .bind(user)
                .execute(&auth.pool)
                .await
            {
                return failure(&e);
            }
            return refused();
        }
        Err(other) => return credential_failure(other),
    }
    // A locked or inactive account gets the same answer as a wrong password.
    if locked || status != "ACTIVE" {
        return refused();
    }
    let (token, digest) = match new_token() {
        Ok(t) => t,
        Err(r) => return r,
    };
    match sqlx::query_scalar::<_, Uuid>("SELECT admin.open_session($1, $2, $3, $4)")
        .bind(user)
        .bind(&phc)
        .bind(&digest[..])
        .bind(device)
        .fetch_one(&auth.pool)
        .await
    {
        Ok(_) => with_cookie(
            json_response(StatusCode::OK, json!({ "stage": "MFA_REQUIRED" })),
            &token,
        ),
        Err(e) => match e.as_database_error().and_then(|d| d.code()) {
            Some(code) if code == "AD401" => refused(),
            _ => failure(&e),
        },
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Code {
    code: String,
}

impl Drop for Code {
    fn drop(&mut self) {
        self.code.zeroize();
    }
}

/// A wrong code: counted, and the fifth in a session ends it and locks the account.
async fn code_refused(pool: &PgPool, digest: &TokenDigest) -> Response {
    match sqlx::query_scalar::<_, bool>("SELECT admin.record_mfa_failure($1)")
        .bind(&digest[..])
        .fetch_one(pool)
        .await
    {
        Ok(true) => error(
            StatusCode::UNAUTHORIZED,
            "CODE_INVALID",
            "That code is not valid. Check your authenticator and try again.",
            json!({}),
        ),
        Ok(false) => without_cookie(error(
            StatusCode::LOCKED,
            "ADMIN_LOCKED",
            "Too many incorrect codes. The account is locked for a while.",
            json!({}),
        )),
        Err(e) => failure(&e),
    }
}

/// Completes sign-in (PASSWORD stage) or confirms a sensitive action
/// (step-up of an ACTIVE session) with a TOTP code. The token rotates.
async fn verify_code(State(auth): State<Arc<AdminAuth>>, req: Request) -> Response {
    let digest = match cookie_digest(req.headers()) {
        Ok(d) => d,
        Err(r) => return r,
    };
    let Some(input) = body::<Code>(req).await else {
        return invalid_request();
    };
    let row = match sqlx::query(
        "SELECT factor_id, secret_ciphertext, key_reference, last_step FROM admin.mfa_material($1)",
    )
    .bind(&digest[..])
    .fetch_optional(&auth.pool)
    .await
    {
        Ok(Some(row)) => row,
        Ok(None) => return unauthenticated(),
        Err(e) => return failure(&e),
    };
    let (factor, sealed, reference, last_step): (Uuid, Vec<u8>, String, i64) = match (|| {
        Ok::<_, sqlx::Error>((
            row.try_get(0)?,
            row.try_get(1)?,
            row.try_get(2)?,
            row.try_get(3)?,
        ))
    })() {
        Ok(v) => v,
        Err(e) => return failure(&e),
    };
    let Some(secret) = auth.sealer.open(&reference, &sealed) else {
        tracing::error!("an administrator's MFA secret cannot be opened with the configured key");
        return unavailable();
    };
    let step = match totp::matching_step(&secret, &input.code, now()) {
        Some(step) if step > last_step => step,
        _ => return code_refused(&auth.pool, &digest).await,
    };
    let (token, next) = match new_token() {
        Ok(t) => t,
        Err(r) => return r,
    };
    match sqlx::query("SELECT absolute_expires_at::text FROM admin.complete_mfa($1, $2, $3, $4)")
        .bind(&digest[..])
        .bind(&next[..])
        .bind(factor)
        .bind(step)
        .fetch_one(&auth.pool)
        .await
    {
        Ok(row) => with_cookie(
            json_response(
                StatusCode::OK,
                json!({
                    "stage": "ACTIVE",
                    "absolute_expires_at": row.try_get::<String, _>(0).ok(),
                }),
            ),
            &token,
        ),
        Err(e) if e.as_database_error().and_then(|d| d.code()).as_deref() == Some("AD409") => {
            code_refused(&auth.pool, &digest).await
        }
        Err(e) => failure(&e),
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RecoveryInput {
    recovery_code: String,
}

impl Drop for RecoveryInput {
    fn drop(&mut self) {
        self.recovery_code.zeroize();
    }
}

async fn redeem_recovery(State(auth): State<Arc<AdminAuth>>, req: Request) -> Response {
    let digest = match cookie_digest(req.headers()) {
        Ok(d) => d,
        Err(r) => return r,
    };
    let Some(input) = body::<RecoveryInput>(req).await else {
        return invalid_request();
    };
    let Some(code) = recovery_codes::digest(&input.recovery_code) else {
        return code_refused(&auth.pool, &digest).await;
    };
    let (token, next) = match new_token() {
        Ok(t) => t,
        Err(r) => return r,
    };
    match sqlx::query("SELECT remaining FROM admin.redeem_recovery_code($1, $2, $3)")
        .bind(&digest[..])
        .bind(&next[..])
        .bind(&code[..])
        .fetch_optional(&auth.pool)
        .await
    {
        Ok(Some(row)) => with_cookie(
            json_response(
                StatusCode::OK,
                json!({
                    "stage": "ACTIVE",
                    "recovery_codes_remaining": row.try_get::<i32, _>(0).ok(),
                }),
            ),
            &token,
        ),
        Ok(None) => code_refused(&auth.pool, &digest).await,
        Err(e) => failure(&e),
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct InvitationInput {
    token: String,
    password: String,
}

impl Drop for InvitationInput {
    fn drop(&mut self) {
        self.token.zeroize();
        self.password.zeroize();
    }
}

fn password_rejected() -> Response {
    error(
        StatusCode::UNPROCESSABLE_ENTITY,
        "PASSWORD_POLICY",
        "Use at least 12 characters with upper- and lower-case letters, a digit and a symbol.",
        json!({}),
    )
}

/// Accepts a one-time invitation, sets the password and opens a short
/// session in which only authenticator enrollment is possible.
async fn accept_invitation(State(auth): State<Arc<AdminAuth>>, req: Request) -> Response {
    let device = device_label(req.headers());
    let Some(input) = body::<InvitationInput>(req).await else {
        return invalid_request();
    };
    let Some(invitation) = SessionToken::from_cookie(input.token.trim()) else {
        return unauthenticated();
    };
    if !ADMIN_PASSWORD.accepts(&input.password) {
        return password_rejected();
    }
    let phc = match auth.hasher.hash(&input.password).await {
        Ok(phc) => phc,
        Err(_) => return credential_failure(CredentialError::Busy),
    };
    let (token, digest) = match new_token() {
        Ok(t) => t,
        Err(r) => return r,
    };
    match sqlx::query_scalar::<_, Uuid>("SELECT admin.accept_invitation($1, $2, $3, $4)")
        .bind(&token_digest(&invitation)[..])
        .bind(&phc)
        .bind(&digest[..])
        .bind(device)
        .fetch_one(&auth.pool)
        .await
    {
        Ok(_) => with_cookie(
            json_response(StatusCode::OK, json!({ "stage": "ENROLLING" })),
            &token,
        ),
        Err(e) => failure(&e),
    }
}

/// Starts enrolling an authenticator. The secret, its URI and QR code are
/// returned to this browser once; PostgreSQL stores only the sealed secret.
async fn begin_enrollment(State(auth): State<Arc<AdminAuth>>, headers: HeaderMap) -> Response {
    let digest = match cookie_digest(&headers) {
        Ok(d) => d,
        Err(r) => return r,
    };
    let Ok(secret) = totp::new_secret() else {
        return unavailable();
    };
    let Ok(sealed) = auth.sealer.seal(&secret) else {
        return unavailable();
    };
    let email = match sqlx::query_scalar::<_, String>("SELECT admin.begin_enrollment($1, $2, $3)")
        .bind(&digest[..])
        .bind(&sealed)
        .bind(auth.sealer.reference())
        .fetch_one(&auth.pool)
        .await
    {
        Ok(email) => email,
        Err(e) => return failure(&e),
    };
    let (Some(encoded), Some(uri)) = (
        totp::base32(&secret),
        totp::provisioning_uri(ISSUER, &email, &secret),
    ) else {
        return unavailable();
    };
    let Some(svg) = totp::qr_svg(&uri) else {
        return unavailable();
    };
    json_response(
        StatusCode::OK,
        json!({
            "issuer": ISSUER,
            "account": email,
            "secret": encoded.as_str(),
            "otpauth_uri": uri.as_str(),
            "qr_svg": svg.as_str(),
            "digits": totp::DIGITS,
            "period": totp::STEP_SECONDS,
        }),
    )
}

/// Confirms the pending authenticator with a code from it, activates it
/// with ten new recovery codes (shown once) and ends every other session.
async fn confirm_enrollment(State(auth): State<Arc<AdminAuth>>, req: Request) -> Response {
    let digest = match cookie_digest(req.headers()) {
        Ok(d) => d,
        Err(r) => return r,
    };
    let Some(input) = body::<Code>(req).await else {
        return invalid_request();
    };
    let row = match sqlx::query(
        "SELECT factor_id, secret_ciphertext, key_reference FROM admin.pending_factor($1)",
    )
    .bind(&digest[..])
    .fetch_optional(&auth.pool)
    .await
    {
        Ok(Some(row)) => row,
        Ok(None) => {
            return error(
                StatusCode::CONFLICT,
                "NO_ENROLLMENT",
                "Start enrollment again.",
                json!({}),
            );
        }
        Err(e) => return failure(&e),
    };
    let (factor, sealed, reference): (Uuid, Vec<u8>, String) =
        match (|| Ok::<_, sqlx::Error>((row.try_get(0)?, row.try_get(1)?, row.try_get(2)?)))() {
            Ok(v) => v,
            Err(e) => return failure(&e),
        };
    let Some(secret) = auth.sealer.open(&reference, &sealed) else {
        return unavailable();
    };
    let Some(step) = totp::matching_step(&secret, &input.code, now()) else {
        return code_refused(&auth.pool, &digest).await;
    };
    let Ok(codes) = recovery_codes::generate() else {
        return unavailable();
    };
    let digests: Vec<Vec<u8>> = codes
        .iter()
        .filter_map(|c| recovery_codes::digest(c).map(|d| d.to_vec()))
        .collect();
    if digests.len() != recovery_codes::COUNT {
        return unavailable();
    }
    let (token, next) = match new_token() {
        Ok(t) => t,
        Err(r) => return r,
    };
    match sqlx::query_scalar::<_, Uuid>("SELECT admin.confirm_enrollment($1, $2, $3, $4, $5)")
        .bind(&digest[..])
        .bind(&next[..])
        .bind(factor)
        .bind(step)
        .bind(&digests)
        .fetch_one(&auth.pool)
        .await
    {
        Ok(_) => {
            let shown: Vec<&str> = codes.iter().map(|c| c.as_str()).collect();
            with_cookie(
                json_response(
                    StatusCode::OK,
                    json!({ "stage": "ACTIVE", "recovery_codes": shown }),
                ),
                &token,
            )
        }
        Err(e) => failure(&e),
    }
}

async fn session(State(auth): State<Arc<AdminAuth>>, headers: HeaderMap) -> Response {
    let none = || json_response(StatusCode::OK, json!({ "stage": "NONE" }));
    let Ok(Some(token)) = request_token(&headers) else {
        return none();
    };
    match sqlx::query_scalar::<_, Value>("SELECT admin.session_state($1)")
        .bind(&token_digest(&token)[..])
        .fetch_one(&auth.pool)
        .await
    {
        Ok(state) => json_response(StatusCode::OK, state),
        Err(e) if e.as_database_error().and_then(|d| d.code()).as_deref() == Some("AD401") => {
            without_cookie(none())
        }
        Err(e) => failure(&e),
    }
}

async fn sign_out(State(auth): State<Arc<AdminAuth>>, headers: HeaderMap) -> Response {
    if let Ok(Some(token)) = request_token(&headers) {
        if let Err(e) = sqlx::query("SELECT admin.sign_out($1)")
            .bind(&token_digest(&token)[..])
            .execute(&auth.pool)
            .await
        {
            tracing::warn!(error = %e, "administrative sign-out did not complete");
        }
    }
    without_cookie(StatusCode::NO_CONTENT.into_response())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PasswordChange {
    current_password: String,
    new_password: String,
}

impl Drop for PasswordChange {
    fn drop(&mut self) {
        self.current_password.zeroize();
        self.new_password.zeroize();
    }
}

/// Requires a recent MFA confirmation. The verified hash must still be the
/// current one when the change is written, so concurrent changes cannot race.
async fn change_password(State(auth): State<Arc<AdminAuth>>, req: Request) -> Response {
    let digest = match cookie_digest(req.headers()) {
        Ok(d) => d,
        Err(r) => return r,
    };
    let Some(input) = body::<PasswordChange>(req).await else {
        return invalid_request();
    };
    if !ADMIN_PASSWORD.accepts(&input.new_password) || input.new_password == input.current_password
    {
        return password_rejected();
    }
    let current = match call(
        &auth.pool,
        &digest,
        true,
        "SELECT to_jsonb(admin.current_password_hash())",
        vec![],
    )
    .await
    {
        Ok(Value::String(phc)) => phc,
        Ok(_) => return unavailable(),
        Err(e) => return failure(&e),
    };
    match auth
        .hasher
        .verify(&input.current_password, Some(&current))
        .await
    {
        Ok(_) => {}
        Err(CredentialError::Rejected) => {
            return error(
                StatusCode::UNPROCESSABLE_ENTITY,
                "CURRENT_PASSWORD_INVALID",
                "The current password is not correct.",
                json!({}),
            );
        }
        Err(other) => return credential_failure(other),
    }
    let replacement = match auth.hasher.hash(&input.new_password).await {
        Ok(phc) => phc,
        Err(_) => return credential_failure(CredentialError::Busy),
    };
    match call(
        &auth.pool,
        &digest,
        true,
        "SELECT jsonb_build_object('changed', true) FROM (SELECT admin.change_password($1, $2)) AS done",
        vec![Arg::Text(Some(current)), Arg::Text(Some(replacement))],
    )
    .await
    {
        Ok(_) => StatusCode::NO_CONTENT.into_response(),
        Err(e) => failure(&e),
    }
}

async fn security(State(auth): State<Arc<AdminAuth>>, headers: HeaderMap) -> Response {
    let digest = match cookie_digest(&headers) {
        Ok(d) => d,
        Err(r) => return r,
    };
    match call(
        &auth.pool,
        &digest,
        false,
        "SELECT admin.my_security()",
        vec![],
    )
    .await
    {
        Ok(v) => json_response(StatusCode::OK, v),
        Err(e) => failure(&e),
    }
}

async fn end_session(
    State(auth): State<Arc<AdminAuth>>,
    headers: HeaderMap,
    Path(session_id): Path<String>,
) -> Response {
    let digest = match cookie_digest(&headers) {
        Ok(d) => d,
        Err(r) => return r,
    };
    let Ok(session_id) = Uuid::parse_str(&session_id) else {
        return invalid_request();
    };
    match call(
        &auth.pool,
        &digest,
        false,
        "SELECT to_jsonb(admin.end_my_session($1))",
        vec![Arg::Uuid(Some(session_id))],
    )
    .await
    {
        Ok(Value::Bool(true)) => StatusCode::NO_CONTENT.into_response(),
        Ok(_) => error(
            StatusCode::NOT_FOUND,
            "NOT_FOUND",
            "No such session.",
            json!({}),
        ),
        Err(e) => failure(&e),
    }
}

async fn me(State(auth): State<Arc<AdminAuth>>, headers: HeaderMap) -> Response {
    let digest = match cookie_digest(&headers) {
        Ok(d) => d,
        Err(r) => return r,
    };
    match call(&auth.pool, &digest, false, "SELECT admin.me()", vec![]).await {
        Ok(v) => json_response(StatusCode::OK, v),
        Err(e) => failure(&e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn administrator_passwords_are_longer_than_customer_passwords() {
        assert!(!ADMIN_PASSWORD.accepts("Sh0rt!pass"));
        assert!(ADMIN_PASSWORD.accepts("Longer!Pass2026"));
        assert!(!ADMIN_PASSWORD.accepts("longer!pass2026"));
    }
}
