//! The isolated custody signer process (docs/engineering/CUSTODY.md).
//!
//! It runs apart from the public API, with its own database login (granted
//! only deypay_custody_signer), listens on no network port and is the only
//! process that would hold the root-key protector. It signs nothing that is
//! not a transaction-bound, single-use authorization, and exposes no signing
//! interface of any kind.
//!
//! This build integrates no production root-key protector (KMS or HSM) and no
//! chain transaction builder, so after validating its configuration and its
//! database login it refuses to start: custody stays fail-closed.
//!
//! Usage: `deypay-custody-signer [--check]`. `--check` validates and exits;
//! both exit non-zero while no protector is available.

use deypay_common::config::Settings;
use deypay_common::runtime::init_logging;
use deypay_custody::{TEST_PROTECTOR_COMPILED, database, poll_interval, protector};
use std::process::ExitCode;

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
    // No production root-key protector is integrated: there is nothing to
    // select, so the signer stops here (fail closed).
    let Err(error) = protector::select_production_protector(
        std::env::var("CUSTODY_KEY_PROTECTOR").ok().as_deref(),
    );
    tracing::error!(
        %error,
        check_only,
        poll_seconds = poll.as_secs(),
        "custody signer not started; custody signing and key import stay disabled"
    );
    ExitCode::from(3)
}
