//! The consolidated `deypay-core` router (DECISIONS.md 2026-12-05): every
//! surface answers on its own paths through its own guard, and the closed
//! credential routes return when the verifier is absent. The pools point at
//! an unreachable server: each asserted response is decided before any store
//! is touched, which also proves the guards run first.
use axum::{
    Router,
    body::Body,
    http::{Method, Request, StatusCode, header},
};
use deypay_api::{
    login::{BrowserAuth, CustomerAuth},
    runtime,
    sessions::BrowserOrigin,
};
use deypay_common::config::{Environment, Settings};
use deypay_infrastructure::{
    database, onswitch::OnSwitchConfig, password_hashing::Argon2idHasher, sessions::PgSessions,
};
use std::{collections::HashMap, time::Duration};
use tower::ServiceExt;

const ORIGIN: &str = "https://pay.example.test";
const RELEASE: &str = "00000000-0000-4000-8000-000000000001";

fn unreachable_pool() -> database::DatabasePool {
    database::pool(&Settings {
        environment: Environment::Test,
        database_url: "postgres://nobody:nothing@127.0.0.1:9/none".into(),
        max_connections: 1,
        log_level: "info".into(),
        shutdown_grace: Duration::from_secs(1),
    })
    .unwrap()
}

fn customer() -> Router {
    let auth = CustomerAuth::reader(
        Environment::Test,
        unreachable_pool(),
        RELEASE.parse().unwrap(),
        ORIGIN.into(),
    )
    .unwrap();
    runtime::customer_routes(Environment::Test, unreachable_pool(), Some(&auth)).unwrap()
}

fn verifier() -> Router {
    let auth = BrowserAuth::new(
        PgSessions::new(
            unreachable_pool(),
            RELEASE.parse().unwrap(),
            [0x37; 32].into(),
        ),
        Argon2idHasher::new(32, 2, 1, 1).unwrap(),
        BrowserOrigin::parse(ORIGIN).unwrap(),
    );
    runtime::verifier_routes(&auth, None)
}

fn webhooks() -> Router {
    let values = HashMap::from([
        ("ONSWITCH_ENABLED", "true"),
        ("ONSWITCH_ENVIRONMENT", "sandbox"),
        ("ONSWITCH_SERVICE_KEY", "disposable-test-only"),
    ]);
    let config = OnSwitchConfig::read(Environment::Test, |name| {
        values.get(name).map(|v| v.to_string())
    })
    .unwrap()
    .unwrap();
    runtime::webhook_routes(config, unreachable_pool())
}

async fn status(app: &Router, method: Method, path: &str, origin: Option<&str>) -> StatusCode {
    let mut request = Request::builder().method(method).uri(path);
    if let Some(origin) = origin {
        request = request.header(header::ORIGIN, origin);
    }
    let request = request
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from("{}"))
        .unwrap();
    app.clone().oneshot(request).await.unwrap().status()
}

#[tokio::test]
async fn one_listener_routes_each_surface_through_its_own_guard() {
    let app = runtime::core_routes(customer(), Some(verifier()), Some(webhooks()));
    // The verifier, not the closed stub, owns the credential routes.
    assert_eq!(
        status(
            &app,
            Method::POST,
            "/api/v1/auth/login",
            Some("https://evil.example")
        )
        .await,
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        status(
            &app,
            Method::POST,
            "/api/v1/auth/logout",
            Some("https://evil.example")
        )
        .await,
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        status(&app, Method::GET, "/api/v1/auth/sessions", None).await,
        StatusCode::UNAUTHORIZED
    );
    // Recovery is not configured: both routes stay closed.
    for path in [
        "/api/v1/auth/forgot-password",
        "/api/v1/auth/reset-password",
    ] {
        assert_eq!(
            status(&app, Method::POST, path, Some(ORIGIN)).await,
            StatusCode::SERVICE_UNAVAILABLE
        );
    }
    // Unsigned provider deliveries are refused before anything is recorded.
    assert_eq!(
        status(&app, Method::POST, "/api/v1/webhooks/onswitch", None).await,
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(
        status(&app, Method::POST, "/api/v1/webhooks/unknown", None).await,
        StatusCode::NOT_FOUND
    );
    // Customer routes need a session cookie; cross-origin writes are refused.
    for path in ["/api/v1/deposits", "/api/v1/withdrawals", "/api/v1/wallets"] {
        assert_eq!(
            status(&app, Method::GET, path, None).await,
            StatusCode::UNAUTHORIZED,
            "{path}"
        );
    }
    assert_eq!(
        status(
            &app,
            Method::POST,
            "/api/v1/transfers/internal",
            Some("https://evil.example")
        )
        .await,
        StatusCode::FORBIDDEN
    );
    // Public registration stays closed outside its approved release.
    assert_eq!(
        status(&app, Method::POST, "/api/v1/auth/register", Some(ORIGIN)).await,
        StatusCode::SERVICE_UNAVAILABLE
    );
}

#[tokio::test]
async fn without_the_verifier_and_webhooks_their_routes_stay_closed() {
    let app = runtime::core_routes(customer(), None, None);
    for path in [
        "/api/v1/auth/login",
        "/api/v1/auth/refresh",
        "/api/v1/auth/forgot-password",
        "/api/v1/auth/reset-password",
    ] {
        assert_eq!(
            status(&app, Method::POST, path, Some(ORIGIN)).await,
            StatusCode::SERVICE_UNAVAILABLE,
            "{path}"
        );
    }
    assert_eq!(
        status(&app, Method::GET, "/api/v1/auth/sessions", None).await,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        status(&app, Method::POST, "/api/v1/webhooks/onswitch", None).await,
        StatusCode::NOT_FOUND
    );
}
