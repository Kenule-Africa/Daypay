//! Process entry point for durable background work.

use deypay_common::{
    config::Settings,
    runtime::{init_logging, shutdown_signal},
};
use deypay_infrastructure::{
    database, deposits::DepositWorker, email_verification::VerificationWorker,
    password_recovery::RecoveryWorker, providers::ProviderWorker,
};
use std::error::Error;

#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    let pool = database::pool(&settings)?;
    if !database::ready(&pool).await {
        tracing::error!("Worker database check failed");
        return Err("Worker startup failed".into());
    }
    let shutdown = shutdown_signal()?;
    let verification = VerificationWorker::from_env(settings.environment)?;
    let recovery = RecoveryWorker::from_env(settings.environment)?;
    // Provider jobs (IMP-P8-011): verified webhooks and status checks.
    let providers = ProviderWorker::from_env(settings.environment, pool.clone())?;
    // Deposit crediting (IMP-P9-006): final, cleared, eligible deposits only.
    let deposits = DepositWorker::from_env(pool.clone())?;
    if verification.is_none() && recovery.is_none() && providers.is_none() && deposits.is_none() {
        tracing::info!("Worker connected; no job handlers registered");
        shutdown.await;
    } else {
        tracing::info!(
            verification = verification.is_some(),
            password_reset = recovery.is_some(),
            providers = providers.is_some(),
            deposit_crediting = deposits.is_some(),
            "Worker connected; job handlers active"
        );
        tokio::pin!(shutdown);
        loop {
            // Each handler processes at most one job per tick. A failing
            // handler never blocks the others.
            let mut busy = false;
            let mut failed = false;
            if let Some(worker) = &verification {
                let result = tokio::select! {
                    biased;
                    _ = &mut shutdown => break,
                    result = worker.tick(&pool) => result,
                };
                match result {
                    Ok(worked) => busy |= worked,
                    Err(_) => {
                        tracing::error!("Verification email database operation failed");
                        failed = true;
                    }
                }
            }
            if let Some(worker) = &recovery {
                let result = tokio::select! {
                    biased;
                    _ = &mut shutdown => break,
                    result = worker.tick(&pool) => result,
                };
                match result {
                    Ok(worked) => busy |= worked,
                    Err(_) => {
                        tracing::error!("Password reset email database operation failed");
                        failed = true;
                    }
                }
            }
            if let Some(worker) = &providers {
                let result = tokio::select! {
                    biased;
                    _ = &mut shutdown => break,
                    result = worker.tick() => result,
                };
                match result {
                    Ok(worked) => busy |= worked,
                    Err(_) => {
                        tracing::error!("Provider job database operation failed");
                        failed = true;
                    }
                }
            }
            if let Some(worker) = &deposits {
                let result = tokio::select! {
                    biased;
                    _ = &mut shutdown => break,
                    result = worker.tick() => result,
                };
                match result {
                    Ok(worked) => busy |= worked,
                    Err(_) => {
                        tracing::error!("Deposit crediting database operation failed");
                        failed = true;
                    }
                }
            }
            let delay = match (busy, failed) {
                (true, _) => std::time::Duration::ZERO,
                (false, false) => std::time::Duration::from_secs(1),
                (false, true) => std::time::Duration::from_secs(2),
            };
            tokio::select! { biased; _=&mut shutdown=>break, _=tokio::time::sleep(delay)=>{} }
        }
    }
    pool.close().await;
    tracing::info!("Worker stopped");
    Ok(())
}
