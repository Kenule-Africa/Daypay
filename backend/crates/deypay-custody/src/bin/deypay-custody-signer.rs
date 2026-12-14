//! The isolated custody signer process (docs/engineering/CUSTODY.md).
//!
//! It runs apart from the public API, with its own database login (granted
//! only deypay_custody_signer), listens on no network port and is the only
//! process that holds the root-key protector: DEYPAY's software KEK
//! (`CUSTODY_KEY_PROTECTOR=SOFTWARE_KEK_AES256GCM`, versions in the protected
//! file `CUSTODY_KEK_FILE`). It signs nothing that is not a transaction-bound,
//! single-use authorization and exposes no signing interface of any kind; no
//! chain signer is compiled in.
//!
//! Work, one unit at a time: approved custody jobs (data-key rotation, root
//! KEK rewrap, recovery verification) and, when
//! `CUSTODY_PROVISIONING_ENABLED=true`, custodial OnSwitch wallets for
//! deposit-address requests, so each provider-issued private key is sealed in
//! the process that receives it. Provisioning needs the OnSwitch settings
//! (`ONSWITCH_ENABLED`, `ONSWITCH_ENVIRONMENT`, `ONSWITCH_SERVICE_KEY`,
//! `ONSWITCH_WALLET_CALLBACK_URL`).
//!
//! Usage: `deypay-custody-signer [--check]`. `--check` validates the
//! configuration, the database login and the KEK file, then exits.

use deypay_custody::onswitch::{WalletApi, WalletApiConfig};
use deypay_custody::provisioning::Provisioner;
use deypay_custody::secret::SecretKey;
use deypay_custody::vault::{ChainSigner, ChainSignerError, SigningIntent, Vault};
use deypay_custody::{TEST_PROTECTOR_COMPILED, database, poll_interval, protector};
use deypay_shared::config::Settings;
use deypay_shared::telemetry::{init_logging, shutdown_signal};
use deypay_shared::types::wallet::ChainFamily;
use std::process::ExitCode;
use std::time::Duration;

/// No chain signer exists in this build (signing stays disabled).
enum NoChainSigner {}

impl ChainSigner for NoChainSigner {
    fn family(&self) -> ChainFamily {
        match *self {}
    }

    async fn sign(&self, _: &SigningIntent, _: &SecretKey) -> Result<Vec<u8>, ChainSignerError> {
        match *self {}
    }
}

fn main() -> ExitCode {
    if TEST_PROTECTOR_COMPILED {
        eprintln!("refusing to run: this build contains the test-only key protector");
        return ExitCode::from(2);
    }
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let check_only = match arguments.as_slice() {
        [] => false,
        [flag] if flag == "--check" => true,
        _ => {
            eprintln!("usage: deypay-custody-signer [--check]");
            return ExitCode::from(64);
        }
    };
    let runtime = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(_) => {
            eprintln!("custody signer runtime failed to start");
            return ExitCode::from(1);
        }
    };
    runtime.block_on(start(check_only))
}

fn provisioning_enabled() -> Result<bool, &'static str> {
    match std::env::var("CUSTODY_PROVISIONING_ENABLED")
        .ok()
        .as_deref()
    {
        None | Some("false") => Ok(false),
        Some("true") => Ok(true),
        Some(_) => Err("Invalid CUSTODY_PROVISIONING_ENABLED"),
    }
}

async fn start(check_only: bool) -> ExitCode {
    let settings = match Settings::from_env() {
        Ok(settings) => settings,
        Err(error) => {
            eprintln!("{error}");
            return ExitCode::from(2);
        }
    };
    if let Err(error) = init_logging(&settings.log_level) {
        eprintln!("{error}");
        return ExitCode::from(2);
    }
    let poll = match poll_interval(std::env::var("CUSTODY_POLL_SECONDS").ok().as_deref()) {
        Ok(poll) => poll,
        Err(error) => {
            tracing::error!(error, "custody signer configuration refused");
            return ExitCode::from(2);
        }
    };
    let wallets = match provisioning_enabled().and_then(|enabled| {
        if !enabled {
            return Ok(None);
        }
        let config = WalletApiConfig::read(settings.environment, |name| std::env::var(name).ok())?
            .ok_or("CUSTODY_PROVISIONING_ENABLED requires ONSWITCH_ENABLED=true")?;
        WalletApi::new(&config).map(Some)
    }) {
        Ok(wallets) => wallets,
        Err(error) => {
            tracing::error!(error, "custody signer configuration refused");
            return ExitCode::from(2);
        }
    };
    let pool = match database::connect(&settings) {
        Ok(pool) => pool,
        Err(error) => {
            tracing::error!(error, "custody signer configuration refused");
            return ExitCode::from(2);
        }
    };
    if let Err(error) = database::verify_signer_login(&pool).await {
        tracing::error!(error, "custody signer database login refused");
        return ExitCode::from(3);
    }
    let selected = protector::select_production_protector(
        std::env::var("CUSTODY_KEY_PROTECTOR").ok().as_deref(),
        std::env::var("CUSTODY_KEK_FILE").ok().as_deref(),
    );
    let key_protector = match selected {
        Ok(key_protector) => key_protector,
        Err(error) => {
            tracing::error!(%error, "custody signer not started; custody stays disabled");
            return ExitCode::from(3);
        }
    };
    tracing::info!(
        kek_versions = key_protector.versions().count(),
        provisioning = wallets.is_some(),
        "custody signer configuration accepted"
    );
    if check_only {
        return ExitCode::SUCCESS;
    }
    let shutdown = match shutdown_signal() {
        Ok(shutdown) => shutdown,
        Err(_) => {
            tracing::error!("custody signer could not install its shutdown handler");
            return ExitCode::from(1);
        }
    };
    // Report role readiness without adding a listener or exposing a signing operation.
    if let Some(path) = std::env::var_os("DEYPAY_CUSTODY_HEALTH_FILE") {
        let health_pool = pool.clone();
        tokio::spawn(async move {
            loop {
                if database::verify_signer_login(&health_pool).await.is_ok() {
                    if std::fs::write(&path, b"ready").is_err() {
                        tracing::error!("Cannot publish custody readiness");
                    }
                } else {
                    let _ = std::fs::remove_file(&path);
                }
                tokio::time::sleep(Duration::from_secs(5)).await;
            }
        });
    }
    let vault = Vault::new(pool, key_protector);
    let provisioner = wallets
        .as_ref()
        .map(|api| Provisioner::new(&vault, api, 120));
    tokio::pin!(shutdown);
    loop {
        let mut busy = match vault.tick::<NoChainSigner>(None).await {
            Ok(busy) => busy,
            Err(error) => {
                tracing::error!(%error, "custody job failed; retrying after the poll interval");
                false
            }
        };
        if let Some(provisioner) = &provisioner {
            match provisioner.recover_approved().await {
                Ok(true) => tracing::info!("approved EVM recovery sealed"),
                Ok(false) => {}
                Err(_) => tracing::warn!("approved EVM recovery needs review"),
            }
            // Customers never request addresses: the sweep opens them first.
            match provisioner.enqueue(50).await {
                Ok(opened) if opened > 0 => {
                    tracing::info!(opened, "automatic deposit-address requests opened");
                    busy = true;
                }
                Ok(_) => {}
                Err(error) => tracing::error!(%error, "automatic provisioning sweep failed"),
            }
            match provisioner.run_once(10).await {
                Ok(report) => busy |= report.worked(),
                Err(error) => tracing::error!(%error, "custodial wallet provisioning pass failed"),
            }
        }
        let pause = if busy { Duration::ZERO } else { poll };
        tokio::select! {
            biased;
            () = &mut shutdown => break,
            () = tokio::time::sleep(pause) => {}
        }
    }
    tracing::info!("custody signer stopped after finishing its current work");
    ExitCode::SUCCESS
}
