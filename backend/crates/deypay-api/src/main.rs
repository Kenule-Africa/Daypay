//! HTTP entry point for the DEYPAY API.

use axum::Router;
use deypay_common::{
    config::{Environment, Settings, api_bind},
    runtime::{init_logging, shutdown_signal},
};
use deypay_infrastructure::database;
use std::error::Error;
use tokio::net::TcpListener;

#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    let address = api_bind(std::env::var("API_BIND_ADDR").ok().as_deref())?;
    let pool = database::pool(&settings)?;
    let hosted = matches!(
        settings.environment,
        Environment::Staging | Environment::Production
    );
    if hosted && !database::customer_login_ready(&pool).await {
        return Err("Restricted application database login unavailable".into());
    }
    let auth = deypay_api::login::CustomerAuth::from_env(settings.environment, pool.clone())?;
    if let Some(auth) = &auth
        && !auth.ready().await
    {
        return Err("Authentication database is unready".into());
    }
    let readiness_auth = auth.clone();
    let readiness_pool = pool.clone();
    // Customer profile, wallet, transfer, deposit and withdrawal routes exist only behind the customer session guard.
    let profiles = deypay_api::profile::routes(deypay_api::profile::ProfileApi::new(pool.clone()));
    let wallets = deypay_api::wallets::routes(deypay_api::wallets::WalletApi::new(pool.clone()));
    let transfers =
        deypay_api::transfers::routes(deypay_api::transfers::TransferApi::new(pool.clone()));
    let deposits =
        deypay_api::deposits::routes(deypay_api::deposits::DepositApi::new(pool.clone()));
    let withdrawals =
        deypay_api::withdrawals::routes(deypay_api::withdrawals::WithdrawalApi::new(pool.clone()));
    let customer_routes = match &auth {
        Some(auth) => auth.protect(
            profiles
                .merge(wallets)
                .merge(transfers)
                .merge(deposits)
                .merge(withdrawals),
        ),
        None => deypay_api::profile::unavailable()
            .merge(deypay_api::wallets::unavailable())
            .merge(deypay_api::transfers::unavailable())
            .merge(deypay_api::deposits::unavailable())
            .merge(deypay_api::withdrawals::unavailable()),
    };
    let app = Router::new()
        .merge(deypay_api::email_verification::routes(
            deypay_api::email_verification::Policy::from_env(settings.environment)?,
        ))
        .merge(deypay_api::registration::routes(
            settings.environment,
            deypay_api::registration::RegistrationSettings::from_env(settings.environment)?,
        ))
        .merge(deypay_api::usernames::routes())
        .with_state(pool.clone())
        .merge(deypay_api::login::routes(auth.as_ref()))
        .merge(deypay_api::password_recovery::page_routes())
        .merge(customer_routes)
        .merge(deypay_common::http::probes(move || {
            let auth = readiness_auth.clone();
            let pool = readiness_pool.clone();
            async move {
                match auth {
                    Some(auth) if hosted => {
                        database::customer_login_ready(&pool).await && auth.ready().await
                    }
                    Some(auth) => auth.ready().await,
                    None if hosted => database::customer_login_ready(&pool).await,
                    None => database::ready(&pool).await,
                }
            }
        }));
    let listener = TcpListener::bind(address).await?;
    let shutdown = shutdown_signal()?;
    tracing::info!(address = %listener.local_addr()?, "API listening");
    deypay_common::http::serve(listener, app, shutdown, settings.shutdown_grace).await?;
    pool.close().await;
    tracing::info!("API stopped");
    Ok(())
}
