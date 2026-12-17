//! Dedicated provider webhook listener with its own deployment identity
//! (API §36, IMP-P8-008). It is the only process that holds a provider's
//! webhook verification key, and its database login holds only
//! deypay_provider_webhooks. Route POST /api/v1/webhooks/{provider} here at the
//! trusted HTTPS ingress, never to the customer API.
use axum::Router;
use deypay_finops::execution::provider_jobs::PgWebhookInbox;
use deypay_finops::webhooks::didit as verification_notices;
use deypay_finops::webhooks::email as email_reports;
use deypay_finops::webhooks::evidence::EvidenceKeyring;
use deypay_finops::webhooks::routes as provider_webhooks;
use deypay_providers::brevo::BrevoWebhooks;
use deypay_providers::contracts::operations::{WebhookAuthenticator, WebhookIntake};
use deypay_providers::didit::DiditWebhooks;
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
    // Each provider's webhook secret is optional on its own; the listener
    // serves only the providers configured here and refuses to start with none.
    let config = OnSwitchConfig::from_env(settings.environment)?;
    let brevo = BrevoWebhooks::from_env()?;
    let didit = DiditWebhooks::from_env()?;
    if config.is_none() && brevo.is_none() && didit.is_none() {
        return Err("No provider webhook is configured for the webhook listener".into());
    }
    // DEC-061: with an evidence key installed, every authenticated provider
    // body is kept sealed, or refused. A key file that is present but unusable
    // stops the listener; nothing is ever kept in plaintext.
    let evidence = EvidenceKeyring::from_env()?;
    match &evidence {
        Some(keys) => tracing::info!(
            key_version = keys.active_version(),
            "Webhook evidence is kept encrypted"
        ),
        None => {
            tracing::warn!("No webhook evidence key is installed; raw webhook evidence is not kept")
        }
    }
    let pool = database::pool(&settings)?;
    let access = database::WorkloadAccess::Webhooks;
    if !access.ready(&pool).await {
        return Err("Webhook database permissions or connectivity unavailable".into());
    }
    let mut app = Router::new();
    if let Some(config) = config {
        let inbox = PgWebhookInbox::new(pool.clone(), config.environment());
        let authenticators: Vec<Arc<dyn WebhookAuthenticator>> =
            vec![Arc::new(OnSwitchWebhooks::new(config))];
        let mut intake = WebhookIntake::new(authenticators, inbox);
        if let Some(keys) = evidence {
            intake = intake.with_evidence(Arc::new(keys));
        }
        let intake = Arc::new(intake);
        app = app.merge(provider_webhooks::routes(intake));
    }
    if let Some(brevo) = brevo {
        app = app.merge(email_reports::routes(brevo, pool.clone()));
    }
    if let Some(didit) = didit {
        app = app.merge(verification_notices::routes(didit, pool.clone()));
    }
    let ready = pool.clone();
    let app = app.merge(deypay_shared::telemetry::http::probes(move || {
        let pool = ready.clone();
        async move { access.ready(&pool).await }
    }));
    let address = api_bind(std::env::var("API_BIND_ADDR").ok().as_deref())?;
    let shutdown = shutdown_signal()?;
    deypay_shared::telemetry::http::listen(address, app, shutdown, settings.shutdown_grace).await?;
    pool.close().await;
    tracing::info!("Provider webhook listener stopped");
    Ok(())
}
