//! Route surfaces shared by every HTTP entry point, and the configuration
//! plan of the consolidated `deypay-core` process (docs/engineering/RUNTIME.md,
//! DECISIONS.md 2026-12-05).
//!
//! The core serves the customer API, the credential verifier and provider
//! webhooks from one listener and runs the ordinary durable lanes (email,
//! provider jobs). Every surface and lane keeps its own database login in its
//! own bounded pool, and the database checks each identity. Financial
//! operations (custody, deposit crediting, withdrawal execution, chain
//! observation) never run in this process: their configuration refuses startup.
use crate::{
    deposits, email_verification,
    login::{self, CustomerAuth, VerifierAuth, recovery::RecoverySettings},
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

/// One router for the core. Without the verifier the credential routes stay
/// closed (503), exactly as on the standalone general API; without webhooks
/// the webhook paths do not exist.
pub fn core_routes(customer: Router, verifier: Option<Router>, webhooks: Option<Router>) -> Router {
    customer
        .merge(verifier.unwrap_or_else(|| login::routes(None)))
        .merge(webhooks.unwrap_or_default())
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

/// The variables naming each core database login, in pool order: customer,
/// verifier, webhooks, provider jobs, email.
pub const CORE_DATABASE_URLS: [&str; 5] = [
    "DATABASE_URL",
    "DEYPAY_AUTH_DATABASE_URL",
    "WEBHOOKS_DATABASE_URL",
    "PROVIDER_DATABASE_URL",
    "EMAIL_DATABASE_URL",
];

/// Which optional surfaces and lanes the core runs. Each one is present
/// exactly when its feature is enabled, so no identity is idle and no enabled
/// feature lacks its identity.
#[derive(Debug, PartialEq, Eq)]
pub struct CorePlan {
    /// The credential verifier (`DEYPAY_AUTH_DATABASE_URL`, signing key file).
    pub verifier: bool,
    /// Provider webhooks and provider jobs (`WEBHOOKS_DATABASE_URL`,
    /// `PROVIDER_DATABASE_URL`, the OnSwitch settings).
    pub provider: bool,
    /// Verification and password-reset email (`EMAIL_DATABASE_URL`).
    pub email: bool,
}

pub fn core_plan(get: impl Fn(&str) -> Option<String>) -> Result<CorePlan, &'static str> {
    if FINANCIAL_OPERATIONS_ONLY
        .iter()
        .any(|name| get(name).is_some())
    {
        return Err("Financial-operations configuration is refused by the public core");
    }
    if FINANCIAL_ACTIVATION_FLAGS
        .iter()
        .any(|name| !matches!(get(name).as_deref(), None | Some("false")))
    {
        return Err("Financial activation runs only in the financial-operations deployment");
    }
    let present = |name| get(name).is_some();
    let verifier = present("DEYPAY_AUTH_DATABASE_URL");
    if verifier != (get("DEYPAY_LOGIN_MODE").as_deref() == Some("enabled")) {
        return Err(
            "DEYPAY_LOGIN_MODE=enabled and the verifier login (DEYPAY_AUTH_DATABASE_URL) go together",
        );
    }
    if !verifier && present("DEYPAY_AUTH_SIGNING_KEY_FILE") {
        return Err("The authentication signing key needs the verifier login");
    }
    let provider = get("ONSWITCH_ENABLED").as_deref() == Some("true");
    if present("WEBHOOKS_DATABASE_URL") != provider || present("PROVIDER_DATABASE_URL") != provider
    {
        return Err(
            "ONSWITCH_ENABLED=true needs both the webhook and provider-job logins, and only then",
        );
    }
    if !provider && present("ONSWITCH_SERVICE_KEY") {
        return Err("The OnSwitch service key needs ONSWITCH_ENABLED=true");
    }
    let flag = |name| get(name).as_deref() == Some("true");
    let email = flag("EMAIL_VERIFICATION_ENABLED") || flag("PASSWORD_RECOVERY_ENABLED");
    if present("EMAIL_DATABASE_URL") != email {
        return Err(
            "An enabled mail flow needs the email login (EMAIL_DATABASE_URL), and only then",
        );
    }
    if !email
        && [
            "RESEND_API_KEY",
            "EMAIL_VERIFY_TOKEN_KEY",
            "PASSWORD_RESET_TOKEN_KEY",
        ]
        .iter()
        .any(|name| present(name))
    {
        return Err("Email secrets need an enabled mail flow");
    }
    let urls: Vec<String> = CORE_DATABASE_URLS
        .iter()
        .filter_map(|name| get(name))
        .collect();
    if urls
        .iter()
        .enumerate()
        .any(|(index, url)| urls[..index].contains(url))
    {
        return Err("Each core workload needs its own database login");
    }
    Ok(CorePlan {
        verifier,
        provider,
        email,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn plan(values: &[(&str, &str)]) -> Result<CorePlan, &'static str> {
        let mut map = HashMap::from([("DATABASE_URL", "postgres://app@db/deypay")]);
        map.extend(values.iter().copied());
        core_plan(|name| map.get(name).map(|v| v.to_string()))
    }

    const FULL: [(&str, &str); 9] = [
        ("DEYPAY_LOGIN_MODE", "enabled"),
        ("DEYPAY_AUTH_DATABASE_URL", "postgres://auth@db/deypay"),
        (
            "DEYPAY_AUTH_SIGNING_KEY_FILE",
            "/etc/secrets/auth-signing-key",
        ),
        ("ONSWITCH_ENABLED", "true"),
        ("ONSWITCH_SERVICE_KEY", "sandbox-key"),
        ("WEBHOOKS_DATABASE_URL", "postgres://hooks@db/deypay"),
        ("PROVIDER_DATABASE_URL", "postgres://jobs@db/deypay"),
        ("EMAIL_VERIFICATION_ENABLED", "true"),
        ("EMAIL_DATABASE_URL", "postgres://mail@db/deypay"),
    ];

    #[test]
    fn the_minimal_and_the_full_core_are_accepted() {
        assert_eq!(
            plan(&[]),
            Ok(CorePlan {
                verifier: false,
                provider: false,
                email: false
            })
        );
        assert_eq!(
            plan(&FULL),
            Ok(CorePlan {
                verifier: true,
                provider: true,
                email: true
            })
        );
    }

    #[test]
    fn financial_operations_never_start_in_the_core() {
        for name in FINANCIAL_OPERATIONS_ONLY {
            let mut values = FULL.to_vec();
            values.push((name, "x"));
            assert!(plan(&values).is_err(), "{name} accepted");
        }
        for name in FINANCIAL_ACTIVATION_FLAGS {
            assert!(plan(&[(name, "true")]).is_err(), "{name} accepted");
            assert!(plan(&[(name, "TRUE")]).is_err(), "{name} accepted");
            assert!(plan(&[(name, "false")]).is_ok());
        }
    }

    #[test]
    fn every_enabled_feature_has_its_identity_and_no_identity_is_stray() {
        let without = |name: &str| -> Vec<(&str, &str)> {
            FULL.iter()
                .copied()
                .filter(|(key, _)| *key != name)
                .collect()
        };
        for name in [
            "DEYPAY_AUTH_DATABASE_URL",
            "DEYPAY_LOGIN_MODE",
            "WEBHOOKS_DATABASE_URL",
            "PROVIDER_DATABASE_URL",
            "ONSWITCH_ENABLED",
            "EMAIL_DATABASE_URL",
            "EMAIL_VERIFICATION_ENABLED",
        ] {
            assert!(plan(&without(name)).is_err(), "accepted without {name}");
        }
        assert!(plan(&[("DEYPAY_AUTH_SIGNING_KEY_FILE", "/k")]).is_err());
        assert!(plan(&[("ONSWITCH_SERVICE_KEY", "k")]).is_err());
        assert!(plan(&[("RESEND_API_KEY", "k")]).is_err());
        assert!(plan(&[("DEYPAY_LOGIN_MODE", "sandbox")]).is_ok());
        assert!(
            plan(&[
                ("PASSWORD_RECOVERY_ENABLED", "true"),
                ("EMAIL_DATABASE_URL", "postgres://mail@db/deypay")
            ])
            .is_ok()
        );
    }

    #[test]
    fn one_login_never_serves_two_workloads() {
        let mut values = FULL.to_vec();
        values.retain(|(key, _)| *key != "PROVIDER_DATABASE_URL");
        values.push(("PROVIDER_DATABASE_URL", "postgres://hooks@db/deypay"));
        assert!(plan(&values).is_err());
        values.retain(|(key, _)| *key != "PROVIDER_DATABASE_URL");
        values.push(("PROVIDER_DATABASE_URL", "postgres://app@db/deypay"));
        assert!(plan(&values).is_err());
    }
}
