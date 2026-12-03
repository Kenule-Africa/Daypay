//! Dedicated credential and session-control listener with its own deployment identity.
//! Route POST login, refresh, logout, forgot-password and reset-password, GET sessions
//! and DELETE sessions/{session_id} under /api/v1/auth directly here at the trusted
//! HTTPS ingress.
use deypay_api::login::VerifierAuth;
use deypay_common::{
    config::{Settings, api_bind},
    runtime::{init_logging, shutdown_signal},
};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    let auth = VerifierAuth::from_env(&settings).await?;
    let recovery = deypay_api::login::recovery::RecoverySettings::from_env()?;
    let addr = api_bind(std::env::var("API_BIND_ADDR").ok().as_deref())?;
    let routes =
        auth.routes()
            .merge(auth.recovery_routes(recovery))
            .merge(deypay_common::http::probes(move || {
                let auth = auth.clone();
                async move { auth.ready().await }
            }));
    let listener = tokio::net::TcpListener::bind(addr).await?;
    let shutdown = shutdown_signal()?;
    tracing::info!(address=%listener.local_addr()?, "Verifier listening");
    deypay_common::http::serve(listener, routes, shutdown, settings.shutdown_grace).await?;
    Ok(())
}
