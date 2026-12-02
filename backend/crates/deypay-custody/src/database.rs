//! The custody signer's own database connection and login check.

use deypay_common::config::{Environment, Settings};
use sqlx::postgres::{PgConnectOptions, PgPoolOptions, PgSslMode};
use sqlx::{ConnectOptions, PgPool};
use std::time::Duration;

/// A lazily connecting pool for the signer's dedicated login, with the same
/// TLS policy as the other DEYPAY processes: certificate and host verified in
/// staging and production, statements never logged.
pub fn connect(settings: &Settings) -> Result<PgPool, &'static str> {
    let mut options = settings
        .database_url
        .parse::<PgConnectOptions>()
        .map_err(|_| "Invalid PostgreSQL connection settings")?
        .disable_statement_logging();
    if matches!(
        settings.environment,
        Environment::Staging | Environment::Production
    ) {
        options = options.ssl_mode(PgSslMode::VerifyFull);
    }
    Ok(PgPoolOptions::new()
        .max_connections(settings.max_connections)
        .acquire_timeout(Duration::from_secs(5))
        .connect_lazy_with(options))
}

/// Refuses any login other than a dedicated custody signer: it must act as
/// deypay_custody_signer and must not be a superuser, the customer API, a
/// custody operator or the custody owner.
pub async fn verify_signer_login(pool: &PgPool) -> Result<(), &'static str> {
    let verdict: Option<bool> = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r
                        WHERE r.rolname = 'deypay_custody_signer' AND pg_has_role(current_user, r.oid, 'USAGE'))
            AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r
                            WHERE r.rolname = current_user
                              AND (r.rolsuper OR r.rolbypassrls OR r.rolcreaterole OR r.rolcreatedb))
            AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r
                            WHERE r.rolname IN ('deypay_app', 'deypay_custody_controller', 'deypay_custody_owner')
                              AND pg_has_role(current_user, r.oid, 'MEMBER'))",
    )
    .fetch_one(pool)
    .await
    .map_err(|_| "the custody database is unreachable")?;
    match verdict {
        Some(true) => Ok(()),
        _ => Err("the database login is not a dedicated custody signer login"),
    }
}
