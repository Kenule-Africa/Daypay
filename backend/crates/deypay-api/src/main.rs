//! HTTP entry point for the DEYPAY API.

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
    let app =
        deypay_api::runtime::customer_routes(settings.environment, pool.clone(), auth.as_ref())?
            .merge(deypay_api::login::routes(auth.as_ref()))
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
