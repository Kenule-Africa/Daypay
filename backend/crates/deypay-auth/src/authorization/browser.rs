//! Mount customer handlers through `auth.protect(routes)` and extract `AuthenticatedCustomer`.
//! The principal contains an authoritative identity and account status at request admission.
//! Recheck action-specific authorization in the transaction performing the protected operation.
use crate::credentials::hashing::Argon2idHasher;
use crate::credentials::passwords::{CredentialError, CredentialVerifier, MAX_PASSWORD_BYTES};
use crate::identity::registration::valid_email;
use crate::sessions::cookies::{
    BrowserOrigin, device_label, persistent_session_cookie, request_token, session_cookie,
};
use crate::sessions::postgres::{PgSessionReader, PgSessions, SessionToken, environment_name};
use crate::sessions::service::{LoginStore, SessionIdentity, SessionStore, login};
use axum::{
    Router,
    body::to_bytes,
    extract::{FromRequestParts, Request, State},
    http::{StatusCode, header, request::Parts},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::post,
};
use deypay_shared::config::Environment;
use deypay_shared::database as sqlx_pool;
use serde::Deserialize;
use std::sync::Arc;
use uuid::Uuid;

mod controls;
pub mod pin;
pub mod recovery;
pub mod security;

/// Handlers may extract this type only after the session middleware validates
/// the cookie against the store. It provides identity, without KYC or financial authorization.
#[derive(Clone)]
pub struct AuthenticatedCustomer(SessionIdentity);

impl AuthenticatedCustomer {
    pub fn id(&self) -> Uuid {
        self.0.customer_id
    }
    pub fn account_status(&self) -> &str {
        &self.0.account_status
    }
}

impl<S: Send + Sync> FromRequestParts<S> for AuthenticatedCustomer {
    type Rejection = Response;
    async fn from_request_parts(parts: &mut Parts, _: &S) -> Result<Self, Response> {
        parts
            .extensions
            .get::<Self>()
            .cloned()
            .ok_or_else(|| reply(StatusCode::UNAUTHORIZED))
    }
}

pub struct BrowserAuth<R, V> {
    guard: Arc<SessionGuard<R>>,
    verifier: V,
    /// The release's remember-me window (DEC-040); None keeps it off.
    remember_seconds: Option<i32>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LoginRequest {
    identifier: String,
    password: String,
    #[serde(default)]
    remember: bool,
}

impl Drop for LoginRequest {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        self.password.zeroize();
    }
}
pub struct SessionGuard<R> {
    store: Arc<R>,
    origin: BrowserOrigin,
}
pub type CustomerAuth = SessionGuard<PgSessionReader>;
pub type VerifierAuth = BrowserAuth<PgSessions, Argon2idHasher>;

impl CustomerAuth {
    pub fn from_env(
        environment: Environment,
        pool: sqlx_pool::DatabasePool,
    ) -> Result<Option<Arc<Self>>, &'static str> {
        if std::env::var_os("DEYPAY_AUTH_SIGNING_KEY_FILE").is_some()
            || std::env::var_os("DEYPAY_AUTH_DATABASE_URL").is_some()
        {
            return Err("Verifier secrets must be isolated from the general API");
        }
        match std::env::var("DEYPAY_LOGIN_MODE").as_deref() {
            Err(std::env::VarError::NotPresent) | Ok("off") => return Ok(None),
            Ok("enabled") => {}
            Ok("sandbox") if matches!(environment, Environment::Local | Environment::Test) => {}
            Ok("sandbox") => return Ok(None),
            _ => return Err("Invalid authentication mode"),
        }
        let release = std::env::var("DEYPAY_AUTH_RELEASE")
            .ok()
            .and_then(|v| v.parse().ok())
            .ok_or("Missing authentication release")?;
        let origin = std::env::var("DEYPAY_LOGIN_ORIGIN").map_err(|_| "Missing browser origin")?;
        let browser = BrowserOrigin::parse(&origin).ok_or("Invalid browser origin")?;
        Ok(Some(Arc::new(Self {
            store: Arc::new(PgSessionReader {
                pool,
                release,
                environment: environment_name(environment),
                origin,
            }),
            origin: browser,
        })))
    }
    pub async fn ready(&self) -> bool {
        self.store.ready().await
    }
}
impl VerifierAuth {
    /// Only the verifier receives these handlers and its database login.
    /// Auth validates the origin, session and transaction PIN before a handler can issue a proof.
    pub fn confirmation_routes(
        self: &Arc<Self>,
        transfer: axum::routing::MethodRouter,
        withdrawal: axum::routing::MethodRouter,
    ) -> Router {
        // The session check runs first, then the transaction PIN (DEC-055).
        self.protect(
            Router::new()
                .route(
                    "/api/v1/transaction-authorizations/{challenge_id}/confirm",
                    transfer,
                )
                .route(
                    "/api/v1/withdrawals/authorizations/{challenge_id}/confirm",
                    withdrawal,
                )
                .route_layer(middleware::from_fn_with_state(
                    self.clone(),
                    Self::require_pin,
                )),
        )
    }

    pub async fn ready(&self) -> bool {
        self.guard.store.ready().await
    }
    pub async fn from_env(
        settings: &deypay_shared::config::Settings,
        pool: sqlx_pool::DatabasePool,
    ) -> Result<Arc<Self>, &'static str> {
        if std::env::var("DEYPAY_LOGIN_MODE").as_deref() != Ok("enabled") {
            return Err("Authentication verifier requires explicit enablement");
        }
        let (store, policy) = PgSessions::from_env(settings, pool).await?;
        let browser =
            BrowserOrigin::parse(&policy.origin).ok_or("Invalid approved browser origin")?;
        let [memory, iterations, lanes, slots] = policy.hash_costs;
        let hasher = Argon2idHasher::new(memory, iterations, lanes, slots as usize)
            .map_err(|_| "Invalid verifier hash budget")?;
        Ok(Self::with_remember(
            store,
            hasher,
            browser,
            policy.remember_seconds,
        ))
    }
}

/// Credential traffic must be routed directly to the isolated verifier listener.
/// That includes password recovery, which carries reset tokens and new passwords.
pub fn routes(_: Option<&Arc<CustomerAuth>>) -> Router {
    let closed = post(|| async { reply(StatusCode::SERVICE_UNAVAILABLE) });
    Router::new()
        .route("/api/v1/auth/login", closed.clone())
        .route("/api/v1/auth/refresh", closed.clone())
        .route("/api/v1/auth/forgot-password", closed.clone())
        .route("/api/v1/auth/reset-password", closed)
}

impl<R: SessionStore + 'static> SessionGuard<R> {
    pub fn protect(self: &Arc<Self>, routes: Router) -> Router {
        routes.route_layer(middleware::from_fn_with_state(
            self.clone(),
            Self::authenticate,
        ))
    }
    async fn authenticate(State(auth): State<Arc<Self>>, mut req: Request, next: Next) -> Response {
        if !auth.origin.permits(req.method(), req.headers()) {
            return reply(StatusCode::FORBIDDEN);
        }
        let Ok(Some(token)) = request_token(req.headers()) else {
            return reply(StatusCode::UNAUTHORIZED);
        };
        match auth.store.validate(&token.digest(), None).await {
            Ok(Some(id)) => {
                req.extensions_mut().insert(AuthenticatedCustomer(id));
                next.run(req).await
            }
            Ok(None) => reply(StatusCode::UNAUTHORIZED),
            Err(e) => failure(e),
        }
    }
}
impl<R, V> BrowserAuth<R, V>
where
    R: LoginStore + SessionStore + 'static,
    V: CredentialVerifier + Send + 'static,
{
    pub fn new(store: R, verifier: V, origin: BrowserOrigin) -> Arc<Self> {
        Self::with_remember(store, verifier, origin, None)
    }

    /// As [`BrowserAuth::new`], with the release's remember-me window.
    pub fn with_remember(
        store: R,
        verifier: V,
        origin: BrowserOrigin,
        remember_seconds: Option<i32>,
    ) -> Arc<Self> {
        Arc::new(Self {
            guard: Arc::new(SessionGuard {
                store: Arc::new(store),
                origin,
            }),
            verifier,
            remember_seconds,
        })
    }
    pub fn routes(self: &Arc<Self>) -> Router
    where
        R: crate::sessions::service::SessionControls,
    {
        Router::new()
            .route("/api/v1/auth/login", post(Self::submit))
            .route("/api/v1/auth/refresh", post(Self::refresh))
            .merge(Self::control_routes())
            .with_state(self.clone())
    }

    /// Apply after registering customer routes. Extracting AuthenticatedCustomer
    /// on a route without this layer fails closed.
    pub fn protect(self: &Arc<Self>, routes: Router) -> Router {
        self.guard.protect(routes)
    }

    async fn submit(State(auth): State<Arc<Self>>, req: Request) -> Response {
        if !auth.guard.origin.permits(req.method(), req.headers()) {
            return reply(StatusCode::FORBIDDEN);
        }
        if let Err(e) = auth.guard.store.admit(None).await {
            return failure(e);
        }
        if !req
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| {
                v.split(';')
                    .next()
                    .is_some_and(|m| m.trim().eq_ignore_ascii_case("application/json"))
            })
        {
            return reply(StatusCode::BAD_REQUEST);
        }
        let Ok(previous) = request_token(req.headers()) else {
            return reply(StatusCode::UNAUTHORIZED);
        };
        let device = device_label(req.headers());
        let Ok(body) = to_bytes(req.into_body(), MAX_PASSWORD_BYTES).await else {
            return reply(StatusCode::BAD_REQUEST);
        };
        let Ok(input) = serde_json::from_slice::<LoginRequest>(&body) else {
            return reply(StatusCode::BAD_REQUEST);
        };
        drop(body);
        let email = input.identifier.trim();
        if !valid_email(email) || input.password.is_empty() {
            return reply(StatusCode::BAD_REQUEST);
        };
        if let Err(e) = auth.guard.store.admit(Some(email)).await {
            return failure(e);
        }
        let Ok(token) = SessionToken::generate() else {
            return reply(StatusCode::SERVICE_UNAVAILABLE);
        };
        match login(
            &*auth.guard.store,
            &auth.verifier,
            email,
            &input.password,
            &token.digest(),
            previous.map(|t| t.digest()).as_deref(),
            input.remember && auth.remember_seconds.is_some(),
            device.as_deref(),
        )
        .await
        {
            Ok(()) => match auth.remember_seconds.filter(|_| input.remember) {
                Some(seconds) => success_for(&token, true, Some(i64::from(seconds))),
                None => success(&token),
            },
            Err(CredentialError::Rejected) => (
                StatusCode::UNAUTHORIZED, [(header::CONTENT_TYPE, "application/json"),(header::CACHE_CONTROL, "no-store")],
                r#"{"error":{"code":"INVALID_CREDENTIALS","message":"Invalid credentials","details":{}}}"#,
            ).into_response(),
            Err(e) => failure(e),
        }
    }

    async fn refresh(State(auth): State<Arc<Self>>, req: Request) -> Response {
        if !auth.guard.origin.permits(req.method(), req.headers()) {
            return reply(StatusCode::FORBIDDEN);
        }
        let Ok(Some(current)) = request_token(req.headers()) else {
            return reply(StatusCode::UNAUTHORIZED);
        };
        let Ok(next) = SessionToken::generate() else {
            return reply(StatusCode::SERVICE_UNAVAILABLE);
        };
        match auth
            .guard
            .store
            .validate(&current.digest(), Some(&next.digest()))
            .await
        {
            Ok(Some(identity)) => {
                success_for(&next, identity.persistent, identity.remaining_seconds)
            }
            Ok(None) => reply(StatusCode::UNAUTHORIZED),
            Err(e) => failure(e),
        }
    }
}

fn success(token: &SessionToken) -> Response {
    success_for(token, false, None)
}

/// A remembered session keeps a persistent cookie for its remaining window.
fn success_for(token: &SessionToken, persistent: bool, remaining: Option<i64>) -> Response {
    let mut response = reply(StatusCode::OK);
    let cookie = match remaining.filter(|_| persistent) {
        Some(seconds) => persistent_session_cookie(token, seconds),
        None => session_cookie(token),
    };
    response.headers_mut().insert(header::SET_COOKIE, cookie);
    response
}

fn failure(error: CredentialError) -> Response {
    reply(match error {
        CredentialError::Busy => StatusCode::TOO_MANY_REQUESTS,
        CredentialError::Unavailable => {
            tracing::warn!(
                event = "auth_dependency_unavailable",
                "Authentication unavailable"
            );
            StatusCode::SERVICE_UNAVAILABLE
        }
        CredentialError::Rejected => StatusCode::UNAUTHORIZED,
    })
}

fn reply(status: StatusCode) -> Response {
    let body = match status {
        StatusCode::OK => r#"{"data":{}}"#,
        StatusCode::BAD_REQUEST => {
            r#"{"error":{"code":"VALIDATION_ERROR","message":"Invalid request","details":{}}}"#
        }
        StatusCode::FORBIDDEN => {
            r#"{"error":{"code":"VALIDATION_ERROR","message":"Request denied","details":{}}}"#
        }
        StatusCode::NOT_FOUND => {
            r#"{"error":{"code":"NOT_FOUND","message":"Session unavailable","details":{}}}"#
        }
        StatusCode::TOO_MANY_REQUESTS => {
            r#"{"error":{"code":"RATE_LIMITED","message":"Try again later","details":{}}}"#
        }
        StatusCode::SERVICE_UNAVAILABLE => {
            r#"{"error":{"code":"SERVICE_UNAVAILABLE","message":"Authentication unavailable","details":{}}}"#
        }
        _ => {
            r#"{"error":{"code":"AUTHENTICATION_REQUIRED","message":"Authentication required","details":{}}}"#
        }
    };
    (
        status,
        [
            (header::CONTENT_TYPE, "application/json"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        body,
    )
        .into_response()
}
