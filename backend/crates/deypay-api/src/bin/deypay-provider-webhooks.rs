//! Dedicated provider webhook listener of the self-hosted release, with its own
//! deployment identity (API §36, IMP-P8-008). On Render, `deypay-core` serves
//! the same route through the same login. It holds the provider's webhook
//! verification key, and its database login holds only
//! deypay_provider_webhooks. Route POST /api/v1/webhooks/{provider} here at the
//! trusted HTTPS ingress, never to the customer API.
use deypay_api::runtime::webhook_routes;
use deypay_common::{
    config::{Settings, api_bind},
    runtime::{init_logging, shutdown_signal},
};
use deypay_infrastructure::{database, onswitch::OnSwitchConfig};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    let config = OnSwitchConfig::from_env(settings.environment)?
        .ok_or("ONSWITCH_ENABLED must be true for the provider webhook listener")?;
    let pool = database::pool(&settings)?;
    let access = database::WorkloadAccess::Webhooks;
    if !access.ready(&pool).await {
        return Err("Webhook database permissions or connectivity unavailable".into());
    }
    let ready = pool.clone();
    let app = webhook_routes(config, pool.clone()).merge(deypay_common::http::probes(move || {
        let pool = ready.clone();
        async move { access.ready(&pool).await }
    }));
    let address = api_bind(std::env::var("API_BIND_ADDR").ok().as_deref())?;
    let listener = tokio::net::TcpListener::bind(address).await?;
    let shutdown = shutdown_signal()?;
    tracing::info!(address = %listener.local_addr()?, "Provider webhook listener ready");
    deypay_common::http::serve(listener, app, shutdown, settings.shutdown_grace).await?;
    pool.close().await;
    tracing::info!("Provider webhook listener stopped");
    Ok(())
}
