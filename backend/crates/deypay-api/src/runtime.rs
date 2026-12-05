//! Customer, verifier and provider route assemblies for separate entry points.
use crate::{
    deposits, email_verification,
    login::{CustomerAuth, VerifierAuth, recovery::RecoverySettings},
    password_recovery, profile, provider_webhooks, registration, transfers, usernames, wallets,
    withdrawals,
};
use axum::Router;
use deypay_application::providers::{WebhookAuthenticator, WebhookIntake};
use deypay_common::config::Environment;
use deypay_infrastructure::{
    database::DatabasePool,
    onswitch::{OnSwitchConfig, OnSwitchWebhooks},
    providers::PgWebhookInbox,
};
use std::sync::Arc;

/// The customer surface: email verification, registration, usernames, the
/// reset-password page and every session-guarded customer route. All of it
/// uses the customer login's pool only.
pub fn customer_routes(
    environment: Environment,
    pool: DatabasePool,
    auth: Option<&Arc<CustomerAuth>>,
) -> Result<Router, &'static str> {
    // Customer profile, wallet, transfer, deposit and withdrawal routes exist only behind the customer session guard.
    let guarded = match auth {
        Some(auth) => auth.protect(
            profile::routes(profile::ProfileApi::new(pool.clone()))
                .merge(wallets::routes(wallets::WalletApi::new(pool.clone())))
                .merge(transfers::routes(transfers::TransferApi::new(pool.clone())))
                .merge(deposits::routes(deposits::DepositApi::new(pool.clone())))
                .merge(withdrawals::routes(withdrawals::WithdrawalApi::new(
                    pool.clone(),
                ))),
        ),
        None => profile::unavailable()
            .merge(wallets::unavailable())
            .merge(transfers::unavailable())
            .merge(deposits::unavailable())
            .merge(withdrawals::unavailable()),
    };
    Ok(Router::new()
        .merge(email_verification::routes(
            email_verification::Policy::from_env(environment)?,
        ))
        .merge(registration::routes(
            environment,
            registration::RegistrationSettings::from_env(environment)?,
        ))
        .merge(usernames::routes())
        .with_state(pool)
        .merge(password_recovery::page_routes())
        .merge(guarded))
}

/// The verifier surface: login, refresh, logout, session controls and, when
/// configured, password recovery (otherwise those two routes return 503).
pub fn verifier_routes(auth: &Arc<VerifierAuth>, recovery: Option<RecoverySettings>) -> Router {
    auth.routes().merge(auth.recovery_routes(recovery))
}

/// The provider webhook surface, recording authenticated deliveries through
/// the webhook login's pool. Signatures are checked before anything is stored.
pub fn webhook_routes(config: OnSwitchConfig, pool: DatabasePool) -> Router {
    let inbox = PgWebhookInbox::new(pool, config.environment());
    let authenticators: Vec<Arc<dyn WebhookAuthenticator>> =
        vec![Arc::new(OnSwitchWebhooks::new(config))];
    provider_webhooks::routes(Arc::new(WebhookIntake::new(authenticators, inbox)))
}

/// Configuration that belongs only to the restricted financial-operations
/// deployment or to a standalone worker identity. Its presence in the core
/// means a misrouted secret or identity.
pub const FINANCIAL_OPERATIONS_ONLY: [&str; 16] = [
    "CUSTODY_DATABASE_URL",
    "CUSTODY_KEK_BASE64",
    "CUSTODY_KEK_FILE",
    "CUSTODY_KEK_SOURCE",
    "CUSTODY_KEY_PROTECTOR",
    "CUSTODY_PROVISIONING_ENABLED",
    "CUSTODY_POLL_SECONDS",
    "ONSWITCH_WALLET_CALLBACK_URL",
    "DEPOSITS_DATABASE_URL",
    "WITHDRAWALS_DATABASE_URL",
    "CHAIN_DATABASE_URL",
    "POLYGON_RPC_URL",
    "SOLANA_RPC_URL",
    "FINOPS_PROCESSES",
    "WORKER_MODE",
    "RUNTIME_PROFILE",
];

/// Financial activation flags: the core accepts only an explicit "false".
pub const FINANCIAL_ACTIVATION_FLAGS: [&str; 3] = [
    "DEPOSIT_CREDITING_ENABLED",
    "WITHDRAWAL_EXECUTION_ENABLED",
    "CHAIN_OBSERVER_ENABLED",
];

/// Credentials that must never reach the public customer process.
pub const ISOLATED_CREDENTIALS: [&str; 8] = [
    "DEYPAY_AUTH_DATABASE_URL",
    "DEYPAY_AUTH_SIGNING_KEY_FILE",
    "DEYPAY_AUTH_SIGNING_KEY",
    "PASSWORD_RESET_TOKEN_KEY",
    "RECOVERY_EMAIL_DATABASE_URL",
    "ONSWITCH_SERVICE_KEY",
    "PROVIDER_DATABASE_URL",
    "WEBHOOKS_DATABASE_URL",
];
pub const CORE_DATABASE_URLS: [&str; 2] = ["DATABASE_URL", "EMAIL_DATABASE_URL"];

pub fn core_plan(get: impl Fn(&str) -> Option<String>) -> Result<(), &'static str> {
    if FINANCIAL_OPERATIONS_ONLY
        .iter()
        .chain(&ISOLATED_CREDENTIALS)
        .any(|key| get(key).is_some())
    {
        return Err("Isolated workload configuration refused by the public core");
    }
    if FINANCIAL_ACTIVATION_FLAGS
        .iter()
        .chain(&["ONSWITCH_ENABLED", "PASSWORD_RECOVERY_ENABLED"])
        .any(|key| !matches!(get(key).as_deref(), None | Some("false")))
    {
        return Err("Financial activation runs only in FinOps and password recovery only in Auth");
    }
    let mail_enabled = get("EMAIL_VERIFICATION_ENABLED").as_deref() == Some("true");
    if mail_enabled != get("EMAIL_DATABASE_URL").is_some()
        || (!mail_enabled
            && ["RESEND_API_KEY", "EMAIL_VERIFY_TOKEN_KEY"]
                .iter()
                .any(|k| get(k).is_some()))
    {
        return Err("Verification mail needs its own login and enabled flow");
    }
    if mail_enabled && get("EMAIL_DATABASE_URL") == get("DATABASE_URL") {
        return Err("Each core workload needs its own database login");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn core_only_accepts_customer_and_verification_workloads() {
        let plan = |values: &[(&str, &str)]| {
            core_plan(|key| {
                values
                    .iter()
                    .find(|(name, _)| *name == key)
                    .map(|(_, v)| v.to_string())
            })
        };
        assert!(plan(&[]).is_ok());
        assert!(plan(&[("DEYPAY_LOGIN_MODE", "enabled")]).is_ok());
        for name in FINANCIAL_OPERATIONS_ONLY
            .iter()
            .chain(&ISOLATED_CREDENTIALS)
        {
            assert!(plan(&[(name, "")]).is_err(), "{name}");
        }
        for name in FINANCIAL_ACTIVATION_FLAGS
            .iter()
            .chain(&["ONSWITCH_ENABLED", "PASSWORD_RECOVERY_ENABLED"])
        {
            assert!(plan(&[(name, "true")]).is_err(), "{name}");
            assert!(plan(&[(name, "false")]).is_ok(), "{name}");
        }
        assert!(plan(&[("EMAIL_DATABASE_URL", "mail")]).is_err());
        assert!(plan(&[("EMAIL_VERIFICATION_ENABLED", "true")]).is_err());
        assert!(
            plan(&[
                ("EMAIL_DATABASE_URL", "mail"),
                ("EMAIL_VERIFICATION_ENABLED", "true")
            ])
            .is_ok()
        );
        assert!(
            plan(&[
                ("DATABASE_URL", "mail"),
                ("EMAIL_DATABASE_URL", "mail"),
                ("EMAIL_VERIFICATION_ENABLED", "true")
            ])
            .is_err()
        );
    }
}
