//! Dedicated credential and session-control listener with its own deployment identity.
//! Route POST login, refresh, logout, forgot-password, reset-password and password,
//! GET sessions and activity, and DELETE sessions/{session_id} under /api/v1/auth,
//! and the transaction PIN under /api/v1/auth/transaction-pin (DEC-055),
//! directly here at the trusted HTTPS ingress.
use deypay_auth::authorization::browser::VerifierAuth;
use deypay_core::{payments::withdrawals, transfers::routes as transfers};
use deypay_shared::config::{Settings, api_bind};
use deypay_shared::telemetry::{init_logging, shutdown_signal};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    if std::env::var("DEYPAY_BOUNDARY_DISABLED").as_deref() == Ok("1") {
        deypay_shared::telemetry::http::closed().await?;
        return Ok(());
    }
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    let pool = deypay_shared::database::pool(&settings)?;
    let auth = VerifierAuth::from_env(&settings, pool.clone()).await?;
    let confirmations = auth.confirmation_routes(
        transfers::confirmation(transfers::TransferApi::new(pool.clone())),
        withdrawals::confirmation(withdrawals::WithdrawalApi::new(pool)),
    );
    let recovery = deypay_auth::authorization::browser::recovery::RecoverySettings::from_env(
        settings.environment,
    )?;
    let security = deypay_auth::authorization::browser::security::SecuritySettings::from_env(
        settings.environment,
    )?;
    // Transaction PIN reset codes are emailed by the password-recovery worker.
    let pin_reset = deypay_auth::recovery::delivery::recovery_enabled()?;
    let addr = api_bind(std::env::var("API_BIND_ADDR").ok().as_deref())?;
    let routes = auth
        .routes()
        .merge(auth.recovery_routes(recovery))
        .merge(auth.security_routes(security))
        .merge(auth.pin_routes(pin_reset))
        .merge(confirmations)
        .merge(deypay_shared::telemetry::http::probes(move || {
            let auth = auth.clone();
            async move { auth.ready().await }
        }));
    let shutdown = shutdown_signal()?;
    deypay_shared::telemetry::http::listen(addr, routes, shutdown, settings.shutdown_grace).await?;
    Ok(())
}
