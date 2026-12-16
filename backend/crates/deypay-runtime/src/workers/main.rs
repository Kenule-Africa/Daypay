//! Process entry point for durable background work.
mod prerequisites;
mod scheduler;

use deypay_auth::kyc::KycWorker;
use deypay_auth::notifications::NotificationMailer;
use deypay_auth::recovery::delivery::RecoveryWorker;
use deypay_auth::verification::delivery::VerificationWorker;
use deypay_finops::deposits::postgres::DepositWorker;
use deypay_finops::execution::provider_jobs::ProviderWorker;
use deypay_finops::withdrawals::postgres::{ChainWorker, WithdrawalWorker};
use deypay_providers::onswitch::OnSwitchConfig;
use deypay_shared::config::Settings;
use deypay_shared::database::{self, WorkloadAccess};
use deypay_shared::telemetry::{init_logging, shutdown_signal};
use prerequisites::{Expectation, Gate};
use std::{error::Error, sync::Arc, time::Duration};
use tokio::{sync::watch, task::JoinSet};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Mode {
    Idle,
    Email,
    Provider,
    Deposits,
    Withdrawals,
    Chain,
    Kyc,
}

/// The enabled workloads, in the order email, provider, deposits,
/// withdrawals, chain, kyc. Each needs its own login: at most one may be enabled.
fn select_mode(requested: Option<&str>, enabled: [bool; 6]) -> Result<Mode, &'static str> {
    const MODES: [(Mode, &str); 6] = [
        (Mode::Email, "email"),
        (Mode::Provider, "provider"),
        (Mode::Deposits, "deposits"),
        (Mode::Withdrawals, "withdrawals"),
        (Mode::Chain, "chain"),
        (Mode::Kyc, "kyc"),
    ];
    let mut active = MODES
        .iter()
        .zip(enabled)
        .filter(|(_, on)| *on)
        .map(|(mode, _)| *mode);
    let (actual, name) = match (active.next(), active.next()) {
        (None, _) => (Mode::Idle, "idle"),
        (Some(single), None) => single,
        _ => return Err("Incompatible workloads require separate worker logins"),
    };
    if requested.is_some_and(|mode| mode != name) {
        return Err("WORKER_MODE does not match the explicitly enabled handlers");
    }
    Ok(actual)
}

/// The withdrawals lane needs the OnSwitch settings to execute payouts, and
/// those settings also describe the provider worker. Only the provider lane,
/// or a process with no lane assigned, constructs the provider worker.
fn runs_provider_worker(requested: Option<&str>) -> bool {
    matches!(requested, None | Some("provider"))
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    let pool = database::pool(&settings)?;
    let verification = VerificationWorker::from_env(settings.environment)?;
    let recovery = RecoveryWorker::from_env(settings.environment)?;
    let mailer = NotificationMailer::from_env(settings.environment)?;
    let requested = std::env::var("WORKER_MODE").ok();
    let providers = if runs_provider_worker(requested.as_deref()) {
        ProviderWorker::from_env(settings.environment, pool.clone())?
    } else {
        None
    };
    let deposits = DepositWorker::from_env(pool.clone())?;
    let withdrawals = WithdrawalWorker::from_env(settings.environment, pool.clone())?;
    let chain = ChainWorker::from_env(pool.clone())?;
    let kyc = KycWorker::from_env()?;
    let mode = select_mode(
        requested.as_deref(),
        [
            verification.is_some() || recovery.is_some() || mailer.is_some(),
            providers.is_some(),
            deposits.is_some(),
            withdrawals.is_some(),
            chain.is_some(),
            kyc.is_some(),
        ],
    )?;
    let access = match mode {
        Mode::Idle => None,
        Mode::Email => Some(WorkloadAccess::Email {
            verification: verification.is_some(),
            recovery: recovery.is_some(),
            notifications: mailer.is_some(),
        }),
        Mode::Provider => Some(WorkloadAccess::Provider),
        Mode::Deposits => Some(WorkloadAccess::Deposits),
        Mode::Withdrawals => Some(WorkloadAccess::Withdrawals),
        Mode::Chain => Some(WorkloadAccess::Chain),
        Mode::Kyc => Some(WorkloadAccess::Kyc),
    };
    let idle = Duration::from_millis(deypay_shared::config::email::number(
        "WORKER_POLL_MS",
        1000,
        100,
        60000,
    )? as u64);
    let concurrency =
        deypay_shared::config::email::number("PROVIDER_WORKER_CONCURRENCY", 1, 1, 8)? as u32;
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
    let health = Arc::new(scheduler::Health::default());
    // Financial lanes wait (not ready, claiming nothing) until the database's
    // provider environment is declared and matches their key.
    let gate: Option<Arc<Gate>> = match mode {
        Mode::Idle | Mode::Email | Mode::Kyc => None,
        Mode::Provider | Mode::Deposits | Mode::Withdrawals | Mode::Chain => {
            let key = match mode {
                Mode::Provider | Mode::Withdrawals => {
                    OnSwitchConfig::from_env(settings.environment)?
                }
                _ => None,
            };
            let expected = Expectation {
                provider: key.as_ref().map(|c| c.environment().as_str()),
            };
            let (gate, watcher) =
                prerequisites::start(lane_name(mode), pool.clone(), expected, stopping.clone())
                    .await;
            tasks.spawn(watcher);
            Some(gate)
        }
    };
    if let Some(address) = std::env::var_os("WORKER_HEALTH_BIND_ADDR")
        .or_else(|| std::env::var_os("DEYPAY_INTERNAL_SOCKET").map(|_| "127.0.0.1:0".into()))
    {
        let address: std::net::SocketAddr = address
            .to_str()
            .and_then(|v| v.parse().ok())
            .ok_or("Invalid WORKER_HEALTH_BIND_ADDR")?;
        let probe_pool = pool.clone();
        let (probe_gate, probe_health) = (gate.clone(), health.clone());
        let probes = deypay_shared::telemetry::http::probes(move || {
            let probe_pool = probe_pool.clone();
            let open = probe_gate.as_ref().is_none_or(|gate| gate.is_open());
            let healthy = probe_health.healthy();
            async move { open && healthy && ready(access, &probe_pool).await }
        });
        let mut stopping = stopping.clone();
        tasks.spawn(async move {
            if deypay_shared::telemetry::http::listen(
                address,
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
        let failures = health.lane();
        tasks.spawn(async move {
            scheduler::run("verification", stop, idle, failures, || worker.tick(&pool)).await
        });
    }
    if let Some(worker) = recovery {
        let pool = pool.clone();
        let stop = stopping.clone();
        let failures = health.lane();
        tasks.spawn(async move {
            scheduler::run("recovery", stop, idle, failures, || worker.tick(&pool)).await
        });
    }
    if let Some(worker) = mailer {
        // DEC-060: administrative alert emails on their own lane, so neither
        // queue can hold up the other. Without a console origin the queue is
        // kept, durable, until NOTIFICATION_ADMIN_BASE_URL is configured.
        if worker.sends_admin_alerts() {
            let worker = worker.clone();
            let pool = pool.clone();
            let stop = stopping.clone();
            let failures = health.lane();
            tasks.spawn(async move {
                scheduler::run("admin_alert_email", stop, idle, failures, || {
                    worker.admin_tick(&pool)
                })
                .await
            });
        } else {
            tracing::warn!(
                "admin_alert_email_not_configured: set NOTIFICATION_ADMIN_BASE_URL to email administrators"
            );
        }
        let pool = pool.clone();
        let stop = stopping.clone();
        let failures = health.lane();
        tasks.spawn(async move {
            scheduler::run("notification_email", stop, idle, failures, || {
                worker.tick(&pool)
            })
            .await
        });
    }
    if let Some(worker) = kyc {
        let pool = pool.clone();
        let stop = stopping.clone();
        let failures = health.lane();
        tasks.spawn(async move {
            scheduler::run("identity_verification", stop, idle, failures, || {
                worker.tick(&pool)
            })
            .await
        });
    }
    let gate = gate.unwrap_or_else(|| Arc::new(Gate::open()));
    if let Some(worker) = providers {
        let worker = Arc::new(worker);
        for _ in 0..concurrency {
            let (worker, gate) = (worker.clone(), gate.clone());
            let stop = stopping.clone();
            let failures = health.lane();
            tasks.spawn(async move {
                scheduler::run("provider", stop, idle, failures, || gate.run(worker.tick())).await
            });
        }
    }
    if let Some(worker) = deposits {
        let stop = stopping.clone();
        let (gate, failures) = (gate.clone(), health.lane());
        tasks.spawn(async move {
            scheduler::run("deposit_credit", stop, idle, failures, || {
                gate.run(worker.tick())
            })
            .await
        });
    }
    if let Some(worker) = withdrawals {
        // Two lanes on one worker and one provider client: background
        // financial work, and customer requests that someone is waiting on
        // (DEC-057). Neither can hold the other up.
        let worker = Arc::new(worker);
        let stop = stopping.clone();
        let (gate_background, failures) = (gate.clone(), health.lane());
        let background = worker.clone();
        tasks.spawn(async move {
            scheduler::run("withdrawal_execution", stop, idle, failures, || {
                gate_background.run(background.tick())
            })
            .await
        });
        let stop = stopping.clone();
        let (gate_requests, failures) = (gate.clone(), health.lane());
        let requests = worker.clone();
        tasks.spawn(async move {
            scheduler::run("provider_requests", stop, idle, failures, || {
                gate_requests.run(requests.requests_tick())
            })
            .await
        });
        // Customer notifications: database work only, never behind a provider.
        let stop = stopping.clone();
        let (gate_notifications, failures) = (gate.clone(), health.lane());
        tasks.spawn(async move {
            scheduler::run("notification_projection", stop, idle, failures, || {
                gate_notifications.run(worker.notifications_tick())
            })
            .await
        });
    }
    if let Some(worker) = chain {
        // Every source must serve its expected chain before anything is read from it.
        if let Err(error) = worker.verify_chains().await {
            tracing::error!(error, "Chain source refused");
            return Err("Worker startup failed".into());
        }
        let (gate, failures) = (gate.clone(), health.lane());
        tasks.spawn(async move {
            scheduler::run("chain_observer", stopping, idle, failures, || {
                gate.run(worker.tick())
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

fn lane_name(mode: Mode) -> &'static str {
    match mode {
        Mode::Idle => "idle",
        Mode::Email => "email",
        Mode::Provider => "provider",
        Mode::Deposits => "deposits",
        Mode::Withdrawals => "withdrawals",
        Mode::Chain => "chain",
        Mode::Kyc => "kyc",
    }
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
        let none = [false; 6];
        assert_eq!(
            select_mode(None, [true, false, false, false, false, false]),
            Ok(Mode::Email)
        );
        assert_eq!(select_mode(None, none), Ok(Mode::Idle));
        assert!(select_mode(Some("deposits"), none).is_err());
        assert!(select_mode(Some("provider"), [true, true, false, false, false, false]).is_err());
        assert!(select_mode(None, [false, true, true, false, false, false]).is_err());
        assert!(select_mode(Some("unknown"), none).is_err());
        assert_eq!(
            select_mode(
                Some("withdrawals"),
                [false, false, false, true, false, false]
            ),
            Ok(Mode::Withdrawals)
        );
        assert_eq!(
            select_mode(None, [false, false, false, false, true, false]),
            Ok(Mode::Chain)
        );
        // The provider key and the chain verifier never share a login.
        assert!(select_mode(None, [false, false, false, true, true, false]).is_err());
        assert!(select_mode(None, [false, true, false, true, false, false]).is_err());
        // The Didit key has its own login and never shares one.
        assert_eq!(
            select_mode(Some("kyc"), [false, false, false, false, false, true]),
            Ok(Mode::Kyc)
        );
        assert!(select_mode(None, [true, false, false, false, false, true]).is_err());
        assert!(select_mode(None, [false, true, false, false, false, true]).is_err());
    }

    #[test]
    fn only_the_provider_lane_builds_the_provider_worker() {
        assert!(runs_provider_worker(None));
        assert!(runs_provider_worker(Some("provider")));
        assert!(!runs_provider_worker(Some("withdrawals")));
        assert!(!runs_provider_worker(Some("email")));
    }
}
