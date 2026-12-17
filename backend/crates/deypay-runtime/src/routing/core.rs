//! HTTP entry point for the DEYPAY API.

use axum::Router;
use deypay_shared::config::{Environment, Settings, api_bind};
use deypay_shared::database;
use deypay_shared::telemetry::{init_logging, shutdown_signal};
use std::error::Error;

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
    let require_role = hosted || std::env::var_os("DEYPAY_REQUIRE_RESTRICTED_ROLE").is_some();
    if require_role && !database::customer_login_ready(&pool).await {
        return Err("Restricted application database login unavailable".into());
    }
    let auth = deypay_auth::authorization::browser::CustomerAuth::from_env(
        settings.environment,
        pool.clone(),
    )?;
    if let Some(auth) = &auth
        && !auth.ready().await
    {
        return Err("Authentication database is unready".into());
    }
    let readiness_auth = auth.clone();
    let readiness_pool = pool.clone();
    // Customer profile, wallet, transfer, deposit and withdrawal routes exist only behind the customer session guard.
    let profiles = deypay_core::customers::routes::routes(
        deypay_core::customers::routes::ProfileApi::new(pool.clone()),
    );
    let wallets = deypay_core::wallets::routes::routes(
        deypay_core::wallets::routes::WalletApi::new(pool.clone()),
    );
    let transfers = deypay_core::transfers::routes::routes(
        deypay_core::transfers::routes::TransferApi::new(pool.clone()),
    );
    let deposits = deypay_core::wallets::deposits::routes(
        deypay_core::wallets::deposits::DepositApi::new(pool.clone()),
    );
    let withdrawals = deypay_core::payments::withdrawals::routes(
        deypay_core::payments::withdrawals::WithdrawalApi::new(pool.clone()),
    );
    let payments = deypay_core::payments::orders::routes(
        deypay_core::payments::orders::PaymentApi::new(pool.clone()),
    );
    let experience = deypay_core::experience::ExperienceApi::new(pool.clone());
    let public_experience = deypay_core::experience::public_routes(experience.clone());
    let experience = deypay_core::experience::routes(experience);
    // DEC-061: committed changes reach the customer's open app as they happen.
    let sync = deypay_core::experience::sync::routes(
        deypay_core::experience::sync::SyncHub::start(pool.clone()),
    );
    let verification = deypay_core::compliance::verification::routes(
        deypay_core::compliance::verification::VerificationApi::new(pool.clone()),
    );
    let customer_routes = match &auth {
        Some(auth) => auth.protect(
            profiles
                .merge(wallets)
                .merge(transfers)
                .merge(deposits)
                .merge(withdrawals)
                .merge(payments)
                .merge(experience)
                .merge(sync)
                .merge(verification),
        ),
        None => deypay_core::customers::routes::unavailable()
            .merge(deypay_core::wallets::routes::unavailable())
            .merge(deypay_core::transfers::routes::unavailable())
            .merge(deypay_core::wallets::deposits::unavailable())
            .merge(deypay_core::payments::withdrawals::unavailable())
            .merge(deypay_core::payments::orders::unavailable())
            .merge(deypay_core::experience::unavailable())
            .merge(deypay_core::experience::sync::unavailable())
            .merge(deypay_core::compliance::verification::unavailable()),
    };
    let app = Router::new()
        .merge(deypay_auth::verification::routes::routes(
            deypay_auth::verification::routes::Policy::from_env(settings.environment)?,
        ))
        .merge(deypay_auth::identity::routes::routes(
            settings.environment,
            deypay_auth::identity::routes::RegistrationSettings::from_env(settings.environment)?,
        ))
        .merge(deypay_auth::identity::availability::routes())
        .with_state(pool.clone())
        .merge(deypay_auth::authorization::browser::routes(auth.as_ref()))
        .merge(deypay_auth::recovery::pages::page_routes())
        .merge(customer_routes)
        .merge(public_experience)
        .merge(deypay_shared::telemetry::http::probes(move || {
            let auth = readiness_auth.clone();
            let pool = readiness_pool.clone();
            async move {
                match auth {
                    Some(auth) if require_role => {
                        database::customer_login_ready(&pool).await && auth.ready().await
                    }
                    Some(auth) => auth.ready().await,
                    None if require_role => database::customer_login_ready(&pool).await,
                    None => database::ready(&pool).await,
                }
            }
        }));
    let shutdown = shutdown_signal()?;
    deypay_shared::telemetry::http::listen(address, app, shutdown, settings.shutdown_grace).await?;
    pool.close().await;
    tracing::info!("API stopped");
    Ok(())
}
