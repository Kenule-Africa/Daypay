use crate::config::{Environment, Settings};
use sqlx::postgres::{PgConnectOptions, PgPoolOptions, PgSslMode};
use sqlx::{ConnectOptions, PgPool};
use std::time::Duration;

pub fn pool(settings: &Settings) -> Result<PgPool, &'static str> {
    let mut options = settings
        .database_url
        .parse::<PgConnectOptions>()
        .map_err(|_| "Invalid PostgreSQL connection settings")?
        .disable_statement_logging();
    if let Some(dir) = std::env::var_os("DEYPAY_DB_SOCKET") {
        options = options.socket(std::path::PathBuf::from(dir));
    }
    if matches!(
        settings.environment,
        Environment::Staging | Environment::Production
    ) {
        options = options.ssl_mode(PgSslMode::VerifyFull);
    }
    Ok(PgPoolOptions::new()
        .max_connections(settings.max_connections)
        .acquire_timeout(Duration::from_secs(2))
        .connect_lazy_with(options))
}

pub async fn ready(pool: &PgPool) -> bool {
    matches!(
        tokio::time::timeout(
            Duration::from_secs(2),
            sqlx::query_scalar::<_, i32>("SELECT 1").fetch_one(pool),
        )
        .await,
        Ok(Ok(1))
    )
}

/// The hosted API must authenticate directly as the restricted application login
/// even in a release where login is disabled.
pub async fn customer_login_ready(pool: &PgPool) -> bool {
    let check = sqlx::query_scalar::<_, bool>(
        "SELECT current_user = 'deypay_app' AND session_user = current_user
           AND NOT has_function_privilege(current_user,'payments.confirm_transfer_authorization(uuid,text,uuid,text)','EXECUTE')
           AND NOT has_function_privilege(current_user,'withdrawals.confirm_withdrawal(uuid,text,uuid,text)','EXECUTE')
           AND has_schema_privilege('customers','USAGE')
           AND has_table_privilege('customers.registration_documents','SELECT')
           AND has_function_privilege('customers.username_available(text)','EXECUTE')
           AND has_function_privilege('deposits.customer_deposits(uuid,uuid,integer)','EXECUTE')
           AND has_function_privilege('withdrawals.customer_withdrawals(uuid,uuid,integer)','EXECUTE')
           AND has_function_privilege('withdrawals.customer_payment_orders(uuid,text[],uuid,integer)','EXECUTE')
           AND EXISTS (SELECT FROM pg_roles WHERE rolname = current_user AND NOT
              (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls))
           AND NOT EXISTS (SELECT FROM pg_roles WHERE rolname <> current_user AND pg_has_role(oid,'MEMBER'))
           AND NOT EXISTS (SELECT FROM pg_database WHERE datname = current_database() AND pg_has_role(datdba,'MEMBER'))"
    ).fetch_one(pool);
    matches!(
        tokio::time::timeout(Duration::from_secs(2), check).await,
        Ok(Ok(true))
    )
}

pub use sqlx::PgPool as DatabasePool;

#[derive(Clone, Copy)]
pub enum WorkloadAccess {
    Email {
        verification: bool,
        recovery: bool,
        notifications: bool,
    },
    Provider,
    Webhooks,
    Deposits,
    Withdrawals,
    Chain,
    /// The KYC worker: Didit sessions and decisions only.
    Kyc,
}

impl WorkloadAccess {
    /// Check the login, inherited role and actual executable interface without
    /// claiming a job or invoking a financial function during a health probe.
    pub async fn ready(self, pool: &PgPool) -> bool {
        let (roles, required): (Vec<&str>, Vec<&str>) = match self {
            Self::Webhooks => (
                vec!["deypay_provider_webhooks"],
                vec![
                    "integrations.record_provider_webhook(text,text,text,text,text,text,text,text,jsonb)",
                    "integrations.record_webhook_evidence(uuid,text,text,bytea,bytea,integer)",
                    "integrations.record_webhook_evidence_failure(text,text)",
                    "withdrawals.record_email_event(text,text,timestamptz)",
                    "kyc.record_webhook(uuid,text,text)",
                    "integrations.environment_status()",
                ],
            ),
            Self::Provider => (
                vec!["deypay_provider_worker"],
                vec![
                    "integrations.claim_provider_job(text,text[],integer)",
                    "integrations.process_provider_webhook(uuid,uuid)",
                    "integrations.provider_status_target(uuid,uuid)",
                    "integrations.record_provider_status_check(uuid,uuid,text,text,text,bytea,integer)",
                    "integrations.expire_provider_submissions(integer)",
                    "integrations.record_wallet_rate(text)",
                    "integrations.reconcile_provider_catalog(text,jsonb,bytea)",
                    "integrations.record_provider_coverage(text,text,jsonb,bytea)",
                    "integrations.environment_status()",
                ],
            ),
            Self::Deposits => (
                vec!["deypay_deposit_processor"],
                vec![
                    "deposits.credit_work(integer)",
                    "deposits.credit_deposit(uuid)",
                    "integrations.environment_status()",
                ],
            ),
            Self::Withdrawals => (
                vec!["deypay_withdrawal_executor"],
                vec![
                    "withdrawals.funding_codes(uuid)",
                    "withdrawals.executor_work(integer)",
                    "withdrawals.expire_submission(uuid)",
                    "withdrawals.begin_submission(uuid,text,integer)",
                    "withdrawals.record_submission(uuid,uuid,text,text,text,text,text,text,bytea,jsonb)",
                    "withdrawals.record_provider_status(uuid,text,text,text,text,jsonb,bytea)",
                    "withdrawals.record_reconciliation(uuid,text[],bytea)",
                    // DEC-062: complete-history reconciliation and durable back-off.
                    "withdrawals.record_reconciliation(uuid,text[],bytea,boolean)",
                    "withdrawals.record_work_failure(uuid,text,text)",
                    "withdrawals.fee_estimate_targets()",
                    "withdrawals.record_network_fee_estimate(uuid,text,bytea)",
                    "withdrawals.provider_balance_targets(integer)",
                    "withdrawals.record_provider_balances(uuid,jsonb,bytea)",
                    "deposits.history_targets(integer,integer)",
                    "deposits.record_history_page(uuid,integer,jsonb,boolean,bytea,integer)",
                    "deposits.record_history_failure(uuid,integer)",
                    // DEC-061: the account-level history pause on a plan refusal.
                    "deposits.record_history_restricted(uuid,integer)",
                    "withdrawals.provider_request_work(integer,integer)",
                    "withdrawals.record_provider_answer(uuid,uuid,text,jsonb,bytea)",
                    "withdrawals.payment_order_work(integer,integer)",
                    "withdrawals.record_payment_initiation(uuid,uuid,text,jsonb,bytea)",
                    "withdrawals.record_payment_status(uuid,text,jsonb,bytea)",
                    "withdrawals.record_bank_session(uuid,text,text,bytea)",
                    "withdrawals.payment_history_target()",
                    "withdrawals.record_payment_history_page(integer,text[],boolean,bytea)",
                    "withdrawals.record_payment_history_failure(integer)",
                    "withdrawals.claim_revenue_sync(uuid,text)",
                    "withdrawals.finish_revenue_sync(uuid,text,uuid,jsonb,bytea,text,integer,bigint,boolean)",
                    "withdrawals.revenue_wallet_work()",
                    // DEC-059: provider confirmation of a customer's reported payment.
                    "withdrawals.payment_confirmation_work(integer,integer)",
                    "withdrawals.record_payment_confirmation(uuid,uuid,text,text,bytea,integer)",
                    // Customer notification projection (Batch 4), run by this worker.
                    "withdrawals.project_notifications(integer)",
                    "integrations.environment_status()",
                ],
            ),
            Self::Chain => (
                vec!["deypay_deposit_observer", "deypay_withdrawal_verifier"],
                vec![
                    "deposits.verification_work(integer,integer,integer)",
                    "deposits.record_chain_transfer(text,text,text,text,text,text,text,text,integer,boolean,text,bytea,timestamptz)",
                    "deposits.record_chain_absence(uuid,text,text,bytea,timestamptz)",
                    "withdrawals.chain_work(integer)",
                    "withdrawals.record_chain_result(uuid,text,text,text,text,bytea,timestamptz)",
                    "withdrawals.record_work_failure(uuid,text,text)",
                    "withdrawals.custody_balance_targets(integer)",
                    "withdrawals.record_custody_balance(uuid,uuid,text,text,text,bytea,timestamptz)",
                    "withdrawals.revenue_chain_work(integer)",
                    "withdrawals.record_revenue_chain_result(uuid,text,text,text,text,bytea)",
                    "deposits.recovery_work(integer)",
                    "deposits.finish_recovery(uuid,text)",
                    // DEC-061: independent deposit discovery.
                    "deposits.discovery_owners(integer,integer)",
                    "deposits.record_discovery_accounts(text,text,text[])",
                    "deposits.record_discovery_owner_failure(text,text)",
                    "deposits.discovery_work(integer)",
                    "deposits.record_discovery_page(uuid,text,text,text[],text,text,text,boolean,integer)",
                    "deposits.record_discovery_failure(uuid,text)",
                    "integrations.environment_status()",
                ],
            ),
            Self::Kyc => (
                vec!["deypay_kyc_worker"],
                vec![
                    "kyc.work(text,integer,integer)",
                    "kyc.record_session(uuid,uuid,uuid,uuid,text,timestamptz)",
                    "kyc.record_failure(uuid,uuid,text,integer)",
                    "kyc.record_decision(uuid,uuid,uuid,text,text,text,text,text,boolean)",
                ],
            ),
            Self::Email {
                verification,
                recovery,
                notifications,
            } => {
                let mut functions = Vec::new();
                let mut roles = Vec::new();
                if notifications {
                    roles.push("deypay_notification_mailer");
                    functions.extend([
                        "withdrawals.claim_notification_emails(integer,integer,integer)",
                        "withdrawals.finish_notification_email(uuid,uuid,text,text,integer)",
                        "withdrawals.claim_admin_emails(integer,integer,integer)",
                        "withdrawals.finish_admin_email(uuid,uuid,text,text,integer)",
                    ]);
                }
                if verification {
                    functions.extend([
                        "integrations.dispatch_verification_email(integer)",
                        "integrations.claim_verification_email(text,integer,integer)",
                        "integrations.prepare_verification_email(uuid,uuid,text,text)",
                        "integrations.finish_verification_email(uuid,uuid,text,bigint,uuid)",
                    ]);
                }
                if recovery {
                    functions.extend([
                        "integrations.dispatch_password_reset_email(integer)",
                        "integrations.claim_password_reset_email(text,integer,integer)",
                        "integrations.prepare_password_reset_email(uuid,uuid,text,text)",
                        "integrations.finish_password_reset_email(uuid,uuid,text,bigint,uuid)",
                        "integrations.dispatch_transaction_pin_reset_email(integer)",
                        "integrations.claim_transaction_pin_reset_email(text,integer,integer)",
                        "integrations.prepare_transaction_pin_reset_email(uuid,uuid,text,text)",
                        "integrations.finish_transaction_pin_reset_email(uuid,uuid,text,bigint,uuid)",
                    ]);
                }
                (roles, functions)
            }
        };
        let email = matches!(self, Self::Email { .. });
        let check = sqlx::query_scalar::<_, bool>(
            "SELECT current_user = session_user
             AND current_user NOT IN ('deypay_app', 'deypay_auth')
             AND EXISTS (SELECT FROM pg_catalog.pg_roles r WHERE r.rolname = current_user
               AND r.rolcanlogin AND NOT (r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls))
             AND NOT EXISTS (SELECT FROM pg_catalog.pg_database WHERE datname = current_database() AND pg_has_role(datdba,'MEMBER'))
             AND NOT EXISTS (SELECT FROM unnest($1::text[]) wanted
               WHERE NOT EXISTS (SELECT FROM pg_catalog.pg_roles r WHERE r.rolname = wanted AND pg_has_role(r.oid,'USAGE')))
             AND NOT EXISTS (SELECT FROM pg_catalog.pg_roles r WHERE r.rolname <> current_user AND r.rolname <> ALL($1::text[])
               AND NOT ($3 AND r.rolname = 'deypay_notification_mailer') AND pg_has_role(r.oid,'MEMBER'))
             AND NOT EXISTS (SELECT FROM unnest($2::text[]) signature
               LEFT JOIN pg_catalog.pg_proc p ON p.oid = to_regprocedure(signature)
               WHERE p.oid IS NULL OR NOT has_function_privilege(p.oid,'EXECUTE') OR NOT has_schema_privilege(p.pronamespace,'USAGE'))
             AND NOT EXISTS (SELECT FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON p.pronamespace = n.oid
               WHERE n.nspname IN ('integrations','deposits','identity','custody','ledger','payments','wallets','withdrawals','kyc')
                 AND p.prosecdef AND has_schema_privilege(n.oid,'USAGE') AND has_function_privilege(p.oid,'EXECUTE')
                 AND NOT EXISTS (SELECT FROM unnest($2::text[]) signature WHERE p.oid = to_regprocedure(signature))
                 AND NOT ($3 AND n.nspname = 'integrations' AND p.proname IN
                   ('dispatch_verification_email','claim_verification_email','prepare_verification_email','finish_verification_email',
                    'dispatch_password_reset_email','claim_password_reset_email','prepare_password_reset_email','finish_password_reset_email',
                    'dispatch_transaction_pin_reset_email','claim_transaction_pin_reset_email',
                    'prepare_transaction_pin_reset_email','finish_transaction_pin_reset_email'))
                 AND NOT ($3 AND n.nspname = 'withdrawals' AND p.proname IN ('claim_notification_emails','finish_notification_email',
                   'claim_admin_emails','finish_admin_email')))"
        ).bind(roles).bind(required).bind(email).fetch_one(pool);
        matches!(
            tokio::time::timeout(Duration::from_secs(2), check).await,
            Ok(Ok(true))
        )
    }
}

pub static MIGRATOR: sqlx::migrate::Migrator = sqlx::migrate!("../../migrations");
