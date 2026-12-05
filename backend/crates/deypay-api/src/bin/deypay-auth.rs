//! Credential verification, session issuance and password recovery.
use deypay_api::{
    login::{self, VerifierAuth, recovery::RecoverySettings},
    runtime,
};
use deypay_common::{
    config::{Environment, Settings, listen_bind},
    email::number,
    runtime::{init_logging, shutdown_signal},
    scheduler,
};
use deypay_infrastructure::{
    database::{self, WorkloadAccess},
    password_recovery::RecoveryWorker,
};
use std::{error::Error, time::Duration};
use tokio::{net::TcpListener, sync::watch, task::JoinSet};

#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    if runtime::FINANCIAL_OPERATIONS_ONLY
        .iter()
        .chain(&[
            "ONSWITCH_SERVICE_KEY",
            "PROVIDER_DATABASE_URL",
            "WEBHOOKS_DATABASE_URL",
            "EMAIL_DATABASE_URL",
            "EMAIL_VERIFY_TOKEN_KEY",
        ])
        .any(|key| std::env::var_os(key).is_some())
    {
        return Err("Foreign workload credentials refused by Auth".into());
    }
    let recovery = RecoverySettings::from_env()?;
    let integrated_mail = std::env::var("DEYPAY_AUTH_DELIVERS_RECOVERY").as_deref() == Ok("true");
    let mut mail = None;
    if integrated_mail {
        let worker = RecoveryWorker::from_env(settings.environment)?;
        let mail_settings = settings.workload(
            "RECOVERY_EMAIL_DATABASE_URL",
            "RECOVERY_EMAIL_DB_MAX_CONNECTIONS",
            2,
        )?;
        match (worker, mail_settings) {
            (Some(worker), Some(settings)) => {
                let pool = database::pool(&settings)?;
                if !(WorkloadAccess::Email {
                    verification: false,
                    recovery: true,
                })
                .ready(&pool)
                .await
                    || !database::mail_flow_isolated(&pool, false).await
                {
                    return Err("Recovery email database permissions unavailable".into());
                }
                mail = Some((worker, pool));
            }
            (None, None) => {}
            _ => return Err("Recovery mail requires its own database login".into()),
        }
    }
    // A fresh local database can run the closed verifier before a release exists.
    let closed = matches!(settings.environment, Environment::Local)
        && std::env::var("DEYPAY_LOGIN_MODE").as_deref() == Ok("off");
    let routes = if closed {
        if recovery.is_some()
            || (std::env::var_os("DEYPAY_AUTH_SIGNING_KEY_FILE").is_some()
                || std::env::var_os("DEYPAY_AUTH_SIGNING_KEY").is_some())
        {
            return Err(
                "Disabled verifier cannot accept release secrets or password recovery".into(),
            );
        }
        let pool = database::pool(&settings)?;
        if !database::verifier_login_ready(&pool).await {
            return Err("Restricted verifier login unavailable".into());
        }
        login::routes(None).merge(deypay_common::http::probes(move || {
            let pool = pool.clone();
            async move { database::verifier_login_ready(&pool).await }
        }))
    } else {
        let auth = VerifierAuth::from_env(&settings).await?;
        runtime::verifier_routes(&auth, recovery).merge(deypay_common::http::probes(move || {
            let auth = auth.clone();
            async move { auth.ready().await }
        }))
    };
    let addr = listen_bind(
        std::env::var("API_BIND_ADDR").ok().as_deref(),
        std::env::var("PORT").ok().as_deref(),
    )?;
    let listener = TcpListener::bind(addr).await?;
    let shutdown = shutdown_signal()?;
    let grace = settings.shutdown_grace;
    tracing::info!(address=%listener.local_addr()?, "Verifier listening");
    let Some((worker, pool)) = mail else {
        deypay_common::http::serve(listener, routes, shutdown, grace).await?;
        return Ok(());
    };
    let idle = Duration::from_millis(number("WORKER_POLL_MS", 1000, 100, 60000)? as u64);
    let (stop, mut stopping) = watch::channel(false);
    let mut tasks = JoinSet::new();
    let mail_stop = stopping.clone();
    tasks.spawn(
        async move { scheduler::run("recovery", mail_stop, idle, || worker.tick(&pool)).await },
    );
    tasks.spawn(async move {
        if deypay_common::http::serve(
            listener,
            routes,
            async move {
                let _ = stopping.changed().await;
            },
            grace,
        )
        .await
        .is_err()
        {
            tracing::error!("Verifier listener failed to drain");
        }
    });
    scheduler::supervise(tasks, stop, shutdown, grace).await?;
    Ok(())
}
