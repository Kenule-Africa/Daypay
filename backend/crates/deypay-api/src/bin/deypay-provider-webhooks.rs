//! Dedicated provider webhook listener with its own deployment identity
//! (API §36, IMP-P8-008). It is the only process that holds a provider's
//! webhook verification key, and its database login holds only
//! deypay_provider_webhooks. Route POST /api/v1/webhooks/{provider} here at the
//! trusted HTTPS ingress, never to the customer API.
use axum::{Router, http::StatusCode, routing::get};
use deypay_api::provider_webhooks;
use deypay_application::providers::{WebhookAuthenticator, WebhookIntake};
use deypay_common::{
    config::{Settings, api_bind},
    runtime::{init_logging, shutdown_signal},
};
use deypay_infrastructure::{
    database,
    onswitch::{OnSwitchConfig, OnSwitchWebhooks},
    providers::PgWebhookInbox,
};
use std::sync::Arc;

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    let config = OnSwitchConfig::from_env(settings.environment)?
        .ok_or("ONSWITCH_ENABLED must be true for the provider webhook listener")?;
    let pool = database::pool(&settings)?;
    let inbox = PgWebhookInbox::new(pool.clone(), config.environment());
    let authenticators: Vec<Arc<dyn WebhookAuthenticator>> =
        vec![Arc::new(OnSwitchWebhooks::new(config))];
    let intake = Arc::new(WebhookIntake::new(authenticators, inbox));
    let ready = pool.clone();
    let app = provider_webhooks::routes(intake).merge(
        Router::new()
            .route("/health/live", get(|| async { StatusCode::OK }))
            .route(
                "/health/ready",
                get(move || {
                    let pool = ready.clone();
                    async move {
                        if database::ready(&pool).await {
                            StatusCode::OK
                        } else {
                            StatusCode::SERVICE_UNAVAILABLE
                        }
                    }
                }),
            ),
    );
    let address = api_bind(std::env::var("API_BIND_ADDR").ok().as_deref())?;
    let listener = tokio::net::TcpListener::bind(address).await?;
    let shutdown = shutdown_signal()?;
    tracing::info!(address = %listener.local_addr()?, "Provider webhook listener ready");
    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown)
        .await?;
    pool.close().await;
    tracing::info!("Provider webhook listener stopped");
    Ok(())
}
