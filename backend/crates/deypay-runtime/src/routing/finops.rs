//! Dedicated provider webhook listener with its own deployment identity
//! (API §36, IMP-P8-008). It is the only process that holds a provider's
//! webhook verification key, and its database login holds only
//! deypay_provider_webhooks. Route POST /api/v1/webhooks/{provider} here at the
//! trusted HTTPS ingress, never to the customer API.
use deypay_finops::execution::provider_jobs::PgWebhookInbox;
use deypay_finops::webhooks::routes as provider_webhooks;
use deypay_providers::contracts::operations::{WebhookAuthenticator, WebhookIntake};
use deypay_providers::onswitch::{OnSwitchConfig, OnSwitchWebhooks};
use deypay_shared::config::{Settings, api_bind};
use deypay_shared::database;
use deypay_shared::telemetry::{init_logging, shutdown_signal};
use std::sync::Arc;

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    if std::env::var("DEYPAY_BOUNDARY_DISABLED").as_deref() == Ok("1") {
        deypay_shared::telemetry::http::closed().await?;
        return Ok(());
    }
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    let config = OnSwitchConfig::from_env(settings.environment)?
        .ok_or("ONSWITCH_ENABLED must be true for the provider webhook listener")?;
    let pool = database::pool(&settings)?;
    let access = database::WorkloadAccess::Webhooks;
    if !access.ready(&pool).await {
        return Err("Webhook database permissions or connectivity unavailable".into());
    }
    let inbox = PgWebhookInbox::new(pool.clone(), config.environment());
    let authenticators: Vec<Arc<dyn WebhookAuthenticator>> =
        vec![Arc::new(OnSwitchWebhooks::new(config))];
    let intake = Arc::new(WebhookIntake::new(authenticators, inbox));
    let ready = pool.clone();
    let app = provider_webhooks::routes(intake).merge(deypay_shared::telemetry::http::probes(
        move || {
            let pool = ready.clone();
            async move { access.ready(&pool).await }
        },
    ));
    let address = api_bind(std::env::var("API_BIND_ADDR").ok().as_deref())?;
    let shutdown = shutdown_signal()?;
    deypay_shared::telemetry::http::listen(address, app, shutdown, settings.shutdown_grace).await?;
    pool.close().await;
    tracing::info!("Provider webhook listener stopped");
    Ok(())
}
