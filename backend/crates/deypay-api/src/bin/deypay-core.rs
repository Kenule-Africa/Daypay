//! `deypay-core`: the one public DeyPay process (docs/engineering/RUNTIME.md,
//! DECISIONS.md 2026-12-05). A single listener serves the customer API, the
//! credential verifier and provider webhooks; supervised lanes run the
//! ordinary durable jobs (verification and recovery email, provider webhook
//! and status jobs).
//!
//! Each surface and lane uses its own database login in its own bounded pool:
//! `DATABASE_URL` (the customer login), `DEYPAY_AUTH_DATABASE_URL` (the
//! verifier), `WEBHOOKS_DATABASE_URL`, `PROVIDER_DATABASE_URL` and
//! `EMAIL_DATABASE_URL`. The database verifies every identity before the
//! listener opens. Customer handlers only ever receive the customer pool; the
//! verifier's key and login stay inside the verifier surface.
//!
//! Custody, deposit crediting, withdrawal execution and chain observation run
//! only in the restricted financial-operations deployment: their
//! configuration refuses startup here (`runtime::core_plan`).
//!
//! The listener binds `API_BIND_ADDR`, else `0.0.0.0:$PORT` (Render), else
//! loopback 8000. SIGTERM stops new work, drains HTTP requests and in-flight
//! ticks within `SHUTDOWN_GRACE_SECONDS`, then closes the pools. A failed lane
//! or listener fails the whole instance so its platform restarts it.
use deypay_api::{
    login::{CustomerAuth, VerifierAuth, recovery::RecoverySettings},
    runtime,
};
use deypay_common::{
    config::{Environment, Settings, listen_bind},
    email::number,
    runtime::{init_logging, shutdown_signal},
    scheduler,
};
use deypay_infrastructure::{
    database::{self, DatabasePool, WorkloadAccess},
    email_verification::VerificationWorker,
    onswitch::OnSwitchConfig,
    password_recovery::RecoveryWorker,
    providers::ProviderWorker,
};
use std::{error::Error, sync::Arc, time::Duration};
use tokio::{net::TcpListener, sync::watch, task::JoinSet};

/// Default pool caps per core instance: 5 customer + 4 verifier + 2 webhooks
/// + 3 provider jobs + 3 email = 17 connections with everything enabled.
const VERIFIER_POOL: u32 = 4;
const WEBHOOKS_POOL: u32 = 2;
const PROVIDER_POOL: u32 = 3;
const EMAIL_POOL: u32 = 3;

#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    let plan = runtime::core_plan(|name| std::env::var(name).ok())?;
    let environment = settings.environment;
    let hosted = matches!(environment, Environment::Staging | Environment::Production);
    let address = listen_bind(
        std::env::var("API_BIND_ADDR").ok().as_deref(),
        std::env::var("PORT").ok().as_deref(),
    )?;
    let idle = Duration::from_millis(number("WORKER_POLL_MS", 1000, 100, 60000)? as u64);

    // Customer surface: the restricted application login only.
    let app_pool = database::pool(&settings)?;
    if hosted && !database::customer_login_ready(&app_pool).await {
        return Err("Restricted application database login unavailable".into());
    }
    let customer_auth = CustomerAuth::beside_verifier(environment, app_pool.clone())?;
    if let Some(auth) = &customer_auth
        && !auth.ready().await
    {
        return Err("Authentication database is unready".into());
    }

    // Verifier: its own login, release proof and signing key.
    let verifier = match plan.verifier {
        false => None,
        true => {
            let verifier_settings = settings
                .workload(
                    "DEYPAY_AUTH_DATABASE_URL",
                    "AUTH_DB_MAX_CONNECTIONS",
                    VERIFIER_POOL,
                )?
                .ok_or("Missing DEYPAY_AUTH_DATABASE_URL")?;
            let auth = VerifierAuth::from_env(&verifier_settings).await?;
            let routes = runtime::verifier_routes(&auth, RecoverySettings::from_env()?);
            Some((auth, routes))
        }
    };

    // Provider webhooks and provider jobs: two logins, one OnSwitch environment.
    let (webhooks, provider) = match plan.provider {
        false => (None, None),
        true => {
            let config = OnSwitchConfig::from_env(environment)?
                .ok_or("ONSWITCH_ENABLED must be true for provider webhooks")?;
            let hooks_pool = restricted_pool(
                &settings,
                "WEBHOOKS_DATABASE_URL",
                "WEBHOOKS_DB_MAX_CONNECTIONS",
                WEBHOOKS_POOL,
                WorkloadAccess::Webhooks,
            )
            .await?;
            let jobs_settings = settings
                .workload(
                    "PROVIDER_DATABASE_URL",
                    "PROVIDER_DB_MAX_CONNECTIONS",
                    PROVIDER_POOL,
                )?
                .ok_or("Missing PROVIDER_DATABASE_URL")?;
            let concurrency = number("PROVIDER_WORKER_CONCURRENCY", 1, 1, 8)? as u32;
            if concurrency > jobs_settings.max_connections {
                return Err("Provider concurrency exceeds PROVIDER_DB_MAX_CONNECTIONS".into());
            }
            let jobs_pool = database::pool(&jobs_settings)?;
            if !WorkloadAccess::Provider.ready(&jobs_pool).await {
                return Err("Provider-job database permissions or connectivity unavailable".into());
            }
            let worker = ProviderWorker::from_env(environment, jobs_pool.clone())?
                .ok_or("ONSWITCH_ENABLED must be true for provider jobs")?;
            (
                Some((
                    runtime::webhook_routes(config, hooks_pool.clone()),
                    hooks_pool,
                )),
                Some((Arc::new(worker), concurrency, jobs_pool)),
            )
        }
    };

    // Verification and password-reset email: one login for both flows.
    let verification = VerificationWorker::from_env(environment)?;
    let recovery = RecoveryWorker::from_env(environment)?;
    if plan.email != (verification.is_some() || recovery.is_some()) {
        return Err("Email lanes do not match the enabled mail flows".into());
    }
    let mail_pool = match plan.email {
        false => None,
        true => Some(
            restricted_pool(
                &settings,
                "EMAIL_DATABASE_URL",
                "EMAIL_DB_MAX_CONNECTIONS",
                EMAIL_POOL,
                WorkloadAccess::Email {
                    verification: verification.is_some(),
                    recovery: recovery.is_some(),
                },
            )
            .await?,
        ),
    };

    // One router; readiness covers every identity that serves HTTP traffic.
    let probe = Readiness {
        hosted,
        app: app_pool.clone(),
        customer: customer_auth.clone(),
        verifier: verifier.as_ref().map(|(auth, _)| auth.clone()),
        webhooks: webhooks.as_ref().map(|(_, pool)| pool.clone()),
    };
    let app = runtime::core_routes(
        runtime::customer_routes(environment, app_pool.clone(), customer_auth.as_ref())?,
        verifier.map(|(_, routes)| routes),
        webhooks.as_ref().map(|(routes, _)| routes.clone()),
    )
    .merge(deypay_common::http::probes(move || {
        let probe = probe.clone();
        async move { probe.ready().await }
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
    if let (Some(worker), Some(pool)) = (recovery, mail_pool.clone()) {
        let stop = stopping.clone();
        lanes += 1;
        tasks.spawn(
            async move { scheduler::run("recovery", stop, idle, || worker.tick(&pool)).await },
        );
    }
    if let Some((worker, concurrency, _)) = &provider {
        for _ in 0..*concurrency {
            let worker = worker.clone();
            let stop = stopping.clone();
            lanes += 1;
            tasks.spawn(
                async move { scheduler::run("provider", stop, idle, || worker.tick()).await },
            );
        }
    }
    tracing::info!(
        address = %address,
        verifier = plan.verifier,
        webhooks = plan.provider,
        lanes,
        "DeyPay core listening"
    );
    let result = scheduler::supervise(tasks, stop, shutdown, settings.shutdown_grace).await;
    app_pool.close().await;
    for pool in [
        webhooks.map(|(_, pool)| pool),
        provider.map(|(_, _, pool)| pool),
        mail_pool,
    ]
    .into_iter()
    .flatten()
    {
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
    if !access.ready(&pool).await {
        tracing::error!(login = url_key, "Workload database check failed");
        return Err("Workload database permissions or connectivity unavailable".into());
    }
    Ok(pool)
}

#[derive(Clone)]
struct Readiness {
    hosted: bool,
    app: DatabasePool,
    customer: Option<Arc<CustomerAuth>>,
    verifier: Option<Arc<VerifierAuth>>,
    webhooks: Option<DatabasePool>,
}

impl Readiness {
    /// Ready when every identity serving HTTP passes its own check. Lanes are
    /// checked at startup and supervised; their storage errors back off per
    /// lane without taking customer traffic out of service.
    async fn ready(&self) -> bool {
        let customer = async {
            match &self.customer {
                Some(auth) if self.hosted => {
                    database::customer_login_ready(&self.app).await && auth.ready().await
                }
                Some(auth) => auth.ready().await,
                None if self.hosted => database::customer_login_ready(&self.app).await,
                None => database::ready(&self.app).await,
            }
        };
        let verifier = async {
            match &self.verifier {
                Some(auth) => auth.ready().await,
                None => true,
            }
        };
        let webhooks = async {
            match &self.webhooks {
                Some(pool) => WorkloadAccess::Webhooks.ready(pool).await,
                None => true,
            }
        };
        let (customer, verifier, webhooks) = tokio::join!(customer, verifier, webhooks);
        customer && verifier && webhooks
    }
}
