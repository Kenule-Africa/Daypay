//! Customer HTTP and ordinary verification email jobs. All credential verification runs in Auth.
use deypay_api::{login::CustomerAuth, runtime};
use deypay_common::{
    config::{Settings, listen_bind},
    email::number,
    runtime::{init_logging, shutdown_signal},
    scheduler,
};
use deypay_infrastructure::{
    database::{self, DatabasePool, WorkloadAccess},
    email_verification::VerificationWorker,
};
use std::{error::Error, time::Duration};
use tokio::{net::TcpListener, sync::watch, task::JoinSet};

const EMAIL_POOL: u32 = 3;

#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    runtime::core_plan(|name| std::env::var(name).ok())?;
    let environment = settings.environment;
    let address = listen_bind(
        std::env::var("API_BIND_ADDR").ok().as_deref(),
        std::env::var("PORT").ok().as_deref(),
    )?;
    let idle = Duration::from_millis(number("WORKER_POLL_MS", 1000, 100, 60000)? as u64);

    // Customer surface: the restricted application login only.
    let app_pool = database::pool(&settings)?;
    if !database::customer_login_ready(&app_pool).await {
        return Err("Restricted application database login unavailable".into());
    }
    let customer_auth = CustomerAuth::from_env(environment, app_pool.clone())?;
    if let Some(auth) = &customer_auth
        && !auth.ready().await
    {
        return Err("Authentication database is unready".into());
    }

    let verification = VerificationWorker::from_env(environment)?;
    let mail_pool = if verification.is_some() {
        Some(
            restricted_pool(
                &settings,
                "EMAIL_DATABASE_URL",
                "EMAIL_DB_MAX_CONNECTIONS",
                EMAIL_POOL,
                WorkloadAccess::Email {
                    verification: true,
                    recovery: false,
                },
            )
            .await?,
        )
    } else {
        None
    };
    let ready_pool = app_pool.clone();
    let reader = customer_auth.clone();
    let app = runtime::customer_routes(environment, app_pool.clone(), customer_auth.as_ref())?
        .merge(deypay_api::login::routes(customer_auth.as_ref()))
        .merge(deypay_common::http::probes(move || {
            let pool = ready_pool.clone();
            let reader = reader.clone();
            async move {
                database::customer_login_ready(&pool).await
                    && match reader {
                        Some(reader) => reader.ready().await,
                        None => true,
                    }
            }
        }));

    let listener = TcpListener::bind(address).await?;
    let shutdown = shutdown_signal()?;
    let (stop, stopping) = watch::channel(false);
    let mut tasks = JoinSet::new();
    {
        let mut stopping = stopping.clone();
        let grace = settings.shutdown_grace;
        tasks.spawn(async move {
            let drained = deypay_common::http::serve(
                listener,
                app,
                async move {
                    let _ = stopping.changed().await;
                },
                grace,
            )
            .await;
            if drained.is_err() {
                tracing::error!(
                    "Core listener stopped unexpectedly or exceeded its drain deadline"
                );
            }
        });
    }
    let mut lanes = 0;
    if let (Some(worker), Some(pool)) = (verification, mail_pool.clone()) {
        let stop = stopping.clone();
        lanes += 1;
        tasks.spawn(async move {
            scheduler::run("verification", stop, idle, || worker.tick(&pool)).await
        });
    }
    tracing::info!(%address, lanes, "DeyPay core listening");
    let result = scheduler::supervise(tasks, stop, shutdown, settings.shutdown_grace).await;
    app_pool.close().await;
    if let Some(pool) = mail_pool {
        pool.close().await;
    }
    result?;
    tracing::info!("DeyPay core stopped");
    Ok(())
}

/// A pool under its own login, verified against the workload's exact
/// membership and executable interface before it is used.
async fn restricted_pool(
    settings: &Settings,
    url_key: &'static str,
    max_key: &'static str,
    default_max: u32,
    access: WorkloadAccess,
) -> Result<DatabasePool, Box<dyn Error>> {
    let workload = settings
        .workload(url_key, max_key, default_max)?
        .ok_or(url_key)?;
    let pool = database::pool(&workload)?;
    if !access.ready(&pool).await || !database::mail_flow_isolated(&pool, true).await {
        tracing::error!(login = url_key, "Workload database check failed");
        return Err("Workload database permissions or connectivity unavailable".into());
    }
    Ok(pool)
}
