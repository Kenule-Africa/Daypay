//! Provider webhook listener HTTP tests (API §36, IMP-P8-008/009; SEC-TST-004,
//! SEC-WHK-001–006). The listener's database calls run as
//! deypay_provider_webhooks. Signatures use OnSwitch's documented scheme
//! (HMAC-SHA256 hex of the raw body, keyed with the service key).
use super::profile_http::role_pool;
use axum::{
    Router,
    body::Body,
    http::{Method, Request, StatusCode},
};
use deypay_finops::execution::provider_jobs::PgWebhookInbox;
use deypay_finops::webhooks::routes as provider_webhooks;
use deypay_providers::contracts::operations::{WebhookAuthenticator, WebhookIntake};
use deypay_providers::onswitch::{OnSwitchConfig, OnSwitchWebhooks, ServiceKey, webhook_signature};
use deypay_shared::config::Environment;
use deypay_shared::database::MIGRATOR;
use sqlx::PgPool;
use std::sync::Arc;
use tower::ServiceExt;

const KEY: &str = "sk_test_webhook_key";
const PATH: &str = "/api/v1/webhooks/onswitch";
const SCRIPTS: [&str; 2] = [
    include_str!("../../../../infrastructure/postgres/provider-roles.psql"),
    include_str!("../../../../infrastructure/postgres/provider-grants.psql"),
];
const PAYMENT: &str = r#"{"success":true,"message":"Payment updated","timestamp":"2026-04-18T14:22:08.631Z","data":{"status":"PROCESSING","type":"OFFRAMP","reference":"064b519b-5087-d200-0000-00000000000e","beneficiary":{"holder_name":"Ada Customer","account_number":"0123456789"},"updated_at":"2026-04-18T14:22:08.000Z"}}"#;

/// The listener as `deypay-provider-webhooks` assembles it, against a sandbox
/// database that has (or has not yet) declared its environment.
async fn listener(pool: &PgPool, declared: bool) -> Router {
    for script in SCRIPTS {
        sqlx::raw_sql(script).execute(pool).await.unwrap();
    }
    if declared {
        sqlx::query(
            "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox')",
        )
        .execute(pool)
        .await
        .unwrap();
    }
    let config = OnSwitchConfig::read(Environment::Test, |name| match name {
        "ONSWITCH_ENABLED" => Some(String::from("true")),
        "ONSWITCH_ENVIRONMENT" => Some(String::from("sandbox")),
        "ONSWITCH_SERVICE_KEY" => Some(String::from(KEY)),
        _ => None,
    })
    .unwrap()
    .unwrap();
    let inbox = PgWebhookInbox::new(
        role_pool(pool, "SET ROLE deypay_provider_webhooks")
            .await
            .unwrap(),
        config.environment(),
    );
    let authenticators: Vec<Arc<dyn WebhookAuthenticator>> =
        vec![Arc::new(OnSwitchWebhooks::new(config))];
    provider_webhooks::routes(Arc::new(WebhookIntake::new(authenticators, inbox)))
}

fn signed(body: &[u8]) -> String {
    webhook_signature(&ServiceKey::new(String::from(KEY)).unwrap(), body)
}

async fn deliver(app: &Router, path: &str, signature: Option<&str>, body: Vec<u8>) -> StatusCode {
    let mut request = Request::builder()
        .method(Method::POST)
        .uri(path)
        .header("content-type", "application/json");
    if let Some(signature) = signature {
        request = request.header("x-switch-signature", signature);
    }
    app.clone()
        .oneshot(request.body(Body::from(body)).unwrap())
        .await
        .unwrap()
        .status()
}

async fn count(pool: &PgPool, sql: &str) -> i64 {
    sqlx::query_scalar(sql).fetch_one(pool).await.unwrap()
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn signed_webhooks_are_recorded_once_and_acknowledged(pool: PgPool) {
    let app = listener(&pool, true).await;
    let body = PAYMENT.as_bytes().to_vec();
    let signature = signed(&body);
    assert_eq!(
        deliver(&app, PATH, Some(&signature), body.clone()).await,
        StatusCode::OK
    );
    // OnSwitch redelivers until acknowledged: a repeat is acknowledged and stored once.
    assert_eq!(
        deliver(&app, PATH, Some(&signature), body).await,
        StatusCode::OK
    );
    assert_eq!(
        count(&pool, "SELECT count(*) FROM integrations.webhook_events").await,
        1
    );
    assert_eq!(
        count(
            &pool,
            "SELECT count(*) FROM integrations.jobs WHERE job_type = 'PROVIDER_WEBHOOK'"
        )
        .await,
        1
    );
    let stored: (String, String, String, String) = sqlx::query_as(
        "SELECT event_type, operation_reference, observed_status, event_data::text FROM integrations.webhook_events",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(
        (stored.0.as_str(), stored.1.as_str(), stored.2.as_str()),
        (
            "PAYMENT_STATUS",
            "064b519b-5087-d200-0000-00000000000e",
            "PROCESSING"
        )
    );
    // The beneficiary's personal data is never stored.
    assert!(
        !stored.3.contains("Ada") && !stored.3.contains("0123456789"),
        "{}",
        stored.3
    );

    // An authentic but undocumented body is kept for review, not lost.
    let unexpected = br#"{"event":"unexpected"}"#.to_vec();
    assert_eq!(
        deliver(&app, PATH, Some(&signed(&unexpected)), unexpected).await,
        StatusCode::OK
    );
    assert_eq!(
        count(
            &pool,
            "SELECT count(*) FROM integrations.webhook_events WHERE event_type = 'UNRECOGNIZED'"
        )
        .await,
        1
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn forged_oversized_and_misrouted_webhooks_are_refused_unrecorded(pool: PgPool) {
    let app = listener(&pool, true).await;
    let body = PAYMENT.as_bytes().to_vec();
    let forged = webhook_signature(
        &ServiceKey::new(String::from("another-key")).unwrap(),
        &body,
    );
    let tampered = PAYMENT.replace("PROCESSING", "COMPLETED").into_bytes();
    for (signature, payload) in [
        (None, body.clone()),
        (Some(String::from("not-hex")), body.clone()),
        (Some(forged), body.clone()),
        (Some(signed(&body)), tampered),
    ] {
        assert_eq!(
            deliver(&app, PATH, signature.as_deref(), payload).await,
            StatusCode::UNAUTHORIZED
        );
    }
    let huge = vec![b' '; provider_webhooks::MAX_WEBHOOK_BYTES + 1];
    assert_eq!(
        deliver(&app, PATH, Some(&signed(&huge)), huge).await,
        StatusCode::PAYLOAD_TOO_LARGE
    );
    assert_eq!(
        deliver(
            &app,
            "/api/v1/webhooks/nuvion",
            Some(&signed(&body)),
            body.clone()
        )
        .await,
        StatusCode::NOT_FOUND
    );
    let get = app
        .clone()
        .oneshot(
            Request::builder()
                .method(Method::GET)
                .uri(PATH)
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(get.status(), StatusCode::METHOD_NOT_ALLOWED);
    assert_eq!(
        count(&pool, "SELECT count(*) FROM integrations.webhook_events").await,
        0
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn webhooks_that_cannot_be_recorded_are_not_acknowledged(pool: PgPool) {
    // The database has not declared its environment, so nothing can be stored
    // and the provider must deliver again.
    let app = listener(&pool, false).await;
    let body = PAYMENT.as_bytes().to_vec();
    assert_eq!(
        deliver(&app, PATH, Some(&signed(&body)), body).await,
        StatusCode::SERVICE_UNAVAILABLE
    );
    assert_eq!(
        count(&pool, "SELECT count(*) FROM integrations.webhook_events").await,
        0
    );
}
