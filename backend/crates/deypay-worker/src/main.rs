//! Process entry point for durable background work.
mod scheduler;

use deypay_common::{
    config::Settings,
    runtime::{init_logging, shutdown_signal},
};
use deypay_infrastructure::{
    database::{self, WorkloadAccess},
    deposits::DepositWorker,
    email_verification::VerificationWorker,
    password_recovery::RecoveryWorker,
    providers::ProviderWorker,
};
use std::{error::Error, sync::Arc, time::Duration};
use tokio::{sync::watch, task::JoinSet};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Mode {
    Idle,
    Email,
    Provider,
    Deposits,
}

fn select_mode(
    requested: Option<&str>,
    email: bool,
    provider: bool,
    deposits: bool,
) -> Result<Mode, &'static str> {
    let (actual, name) = match (email, provider, deposits) {
        (false, false, false) => (Mode::Idle, "idle"),
        (true, false, false) => (Mode::Email, "email"),
        (false, true, false) => (Mode::Provider, "provider"),
        (false, false, true) => (Mode::Deposits, "deposits"),
        _ => return Err("Incompatible workloads require separate worker logins"),
    };
    if requested.is_some_and(|mode| mode != name) {
        return Err("WORKER_MODE does not match the explicitly enabled handlers");
    }
    Ok(actual)
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    let pool = database::pool(&settings)?;
    let verification = VerificationWorker::from_env(settings.environment)?;
    let recovery = RecoveryWorker::from_env(settings.environment)?;
    let providers = ProviderWorker::from_env(settings.environment, pool.clone())?;
    let deposits = DepositWorker::from_env(pool.clone())?;
    let mode = select_mode(
        std::env::var("WORKER_MODE").ok().as_deref(),
        verification.is_some() || recovery.is_some(),
        providers.is_some(),
        deposits.is_some(),
    )?;
    let access = match mode {
        Mode::Idle => None,
        Mode::Email => Some(WorkloadAccess::Email {
            verification: verification.is_some(),
            recovery: recovery.is_some(),
        }),
        Mode::Provider => Some(WorkloadAccess::Provider),
        Mode::Deposits => Some(WorkloadAccess::Deposits),
    };
    let idle =
        Duration::from_millis(
            deypay_common::email::number("WORKER_POLL_MS", 1000, 100, 60000)? as u64,
        );
    let concurrency = deypay_common::email::number("PROVIDER_WORKER_CONCURRENCY", 1, 1, 8)? as u32;
    if mode == Mode::Provider && concurrency > settings.max_connections {
        return Err("Provider concurrency exceeds DB_MAX_CONNECTIONS".into());
    }
    if !ready(access, &pool).await {
        tracing::error!("Worker database check failed");
        return Err("Worker startup failed".into());
    }
    let shutdown = shutdown_signal()?;
    let (stop, stopping) = watch::channel(false);
    let mut tasks = JoinSet::new();
    if let Some(address) = std::env::var_os("WORKER_HEALTH_BIND_ADDR") {
        let address: std::net::SocketAddr = address
            .to_str()
            .and_then(|v| v.parse().ok())
            .ok_or("Invalid WORKER_HEALTH_BIND_ADDR")?;
        let listener = tokio::net::TcpListener::bind(address).await?;
        let probe_pool = pool.clone();
        let probes = deypay_common::http::probes(move || {
            let probe_pool = probe_pool.clone();
            async move { ready(access, &probe_pool).await }
        });
        let mut stopping = stopping.clone();
        tasks.spawn(async move {
            if deypay_common::http::serve(
                listener,
                probes,
                async move {
                    let _ = stopping.changed().await;
                },
                settings.shutdown_grace,
            )
            .await
            .is_err()
            {
                tracing::error!("Worker health listener stopped unexpectedly");
            }
        });
    }
    if let Some(worker) = verification {
        let pool = pool.clone();
        let stop = stopping.clone();
        tasks.spawn(async move {
            scheduler::run("verification", stop, idle, async || {
                worker.tick(&pool).await
            })
            .await
        });
    }
    if let Some(worker) = recovery {
        let pool = pool.clone();
        let stop = stopping.clone();
        tasks.spawn(async move {
            scheduler::run("recovery", stop, idle, async || worker.tick(&pool).await).await
        });
    }
    if let Some(worker) = providers {
        let worker = Arc::new(worker);
        for _ in 0..concurrency {
            let worker = worker.clone();
            let stop = stopping.clone();
            tasks.spawn(async move {
                scheduler::run("provider", stop, idle, async || worker.tick().await).await
            });
        }
    }
    if let Some(worker) = deposits {
        tasks.spawn(async move {
            scheduler::run("deposit_credit", stopping, idle, async || {
                worker.tick().await
            })
            .await
        });
    }
    if mode == Mode::Idle {
        tracing::info!("Worker connected; no job handlers registered");
    } else {
        tracing::info!(
            ?mode,
            pool_limit = settings.max_connections,
            "Worker connected; job handlers active"
        );
    }
    let result = scheduler::supervise(tasks, stop, shutdown, settings.shutdown_grace).await;
    pool.close().await;
    result?;
    tracing::info!("Worker stopped");
    Ok(())
}

async fn ready(access: Option<WorkloadAccess>, pool: &database::DatabasePool) -> bool {
    match access {
        Some(access) => access.ready(pool).await,
        None => database::ready(pool).await,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn one_identity_per_worker() {
        assert_eq!(select_mode(None, true, false, false), Ok(Mode::Email));
        assert_eq!(select_mode(None, false, false, false), Ok(Mode::Idle));
        assert!(select_mode(Some("deposits"), false, false, false).is_err());
        assert!(select_mode(Some("provider"), true, true, false).is_err());
        assert!(select_mode(None, false, true, true).is_err());
        assert!(select_mode(Some("unknown"), false, false, false).is_err());
    }
}
