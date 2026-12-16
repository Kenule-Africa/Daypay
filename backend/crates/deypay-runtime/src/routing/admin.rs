//! Administrative API process (Batch 5, DEC-044).
//!
//! Serves `/api/v1/admin/*` on its own private socket under its own OS
//! identity (uid 10115) and database login, a member of
//! `deypay_admin_gateway` only. It holds the MFA sealing key in a protected
//! file and no provider, custody, signing or email credential. It also runs
//! the queued reconciliation worker, which executes requested suites as the
//! administrator who requested them, and the administrative alert run
//! (DEC-060), which turns recorded evidence into role-routed notifications.
//!
//! `deypay-admin bootstrap` creates one of the first administrators under
//! change control; it connects with a separate database-administrator URL
//! that the running service never receives.
use deypay_auth::admin::routes::{AdminAuth, routes as auth_routes};
use deypay_auth::admin::token_digest;
use deypay_auth::sessions::postgres::SessionToken;
use deypay_core::administration;
use deypay_shared::config::{Settings, api_bind};
use deypay_shared::telemetry::{init_logging, shutdown_signal};
use sqlx::{PgPool, Row};
use std::sync::Arc;
use std::time::Duration;

const LEASE_SECONDS: i32 = 300;

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args().skip(1);
    if let Some(command) = args.next() {
        if command == "bootstrap" {
            return bootstrap(args.collect()).await;
        }
        if command == "recover" {
            return recover(args.collect()).await;
        }
        return Err("Unknown command".into());
    }
    if std::env::var("DEYPAY_BOUNDARY_DISABLED").as_deref() == Ok("1") {
        deypay_shared::telemetry::http::closed().await?;
        return Ok(());
    }
    let settings = Settings::from_env()?;
    init_logging(&settings.log_level)?;
    let pool = deypay_shared::database::pool(&settings)?;
    let auth = Arc::new(AdminAuth::from_env(pool.clone())?);
    if std::env::var("ADMIN_RECONCILIATION_ENABLED").as_deref() != Ok("false") {
        let poll = std::env::var("ADMIN_RECONCILIATION_POLL_SECONDS")
            .ok()
            .and_then(|s| s.parse::<u64>().ok())
            .filter(|s| (5..=3600).contains(s))
            .unwrap_or(30);
        tokio::spawn(reconciliation_worker(
            pool.clone(),
            Duration::from_secs(poll),
        ));
    }
    if std::env::var("ADMIN_ALERTS_ENABLED").as_deref() != Ok("false") {
        let poll = std::env::var("ADMIN_ALERTS_POLL_SECONDS")
            .ok()
            .and_then(|s| s.parse::<u64>().ok())
            .filter(|s| (15..=600).contains(s))
            .unwrap_or(60);
        let revision = std::env::var("DEYPAY_RELEASE_REVISION")
            .ok()
            .filter(|r| valid_revision(r));
        tokio::spawn(alert_worker(
            pool.clone(),
            Duration::from_secs(poll),
            revision,
        ));
    }
    let addr = api_bind(std::env::var("API_BIND_ADDR").ok().as_deref())?;
    let ready_pool = pool.clone();
    let routes = auth
        .protect(auth_routes(auth.clone()).merge(administration::routes(auth.clone())))
        .merge(deypay_shared::telemetry::http::probes(move || {
            let pool = ready_pool.clone();
            async move { gateway_ready(&pool).await }
        }));
    let shutdown = shutdown_signal()?;
    deypay_shared::telemetry::http::listen(addr, routes, shutdown, settings.shutdown_grace).await?;
    Ok(())
}

/// Ready only when connected as a restricted login whose sole role is the
/// administrative gateway: never an owner, superuser or other runtime role.
async fn gateway_ready(pool: &PgPool) -> bool {
    let check = sqlx::query_scalar::<_, bool>(
        "SELECT pg_has_role(session_user, 'deypay_admin_gateway', 'MEMBER')
            AND has_function_privilege('admin.bind(bytea,boolean)', 'EXECUTE')
            AND NOT has_schema_privilege('ledger', 'USAGE')
            AND NOT has_table_privilege('admin.sessions', 'SELECT')
            AND EXISTS (SELECT FROM pg_roles WHERE rolname = session_user AND NOT
                (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls))
            AND NOT EXISTS (SELECT FROM pg_roles r WHERE r.rolname NOT IN (session_user, 'deypay_admin_gateway')
                AND pg_has_role(session_user, r.oid, 'MEMBER'))
            AND NOT EXISTS (SELECT FROM pg_database WHERE datname = current_database()
                AND pg_has_role(session_user, datdba, 'MEMBER'))",
    )
    .fetch_one(pool);
    matches!(
        tokio::time::timeout(Duration::from_secs(2), check).await,
        Ok(Ok(true))
    )
}

/// A release identifier safe to record: letters, digits and `._:@/-`.
fn valid_revision(value: &str) -> bool {
    (1..=100).contains(&value.len())
        && value.bytes().all(|b| {
            b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b':' | b'@' | b'/' | b'-')
        })
}

/// Runs `admin.run_alerts` on a fixed cadence (DEC-060). Each run is one
/// transaction and is idempotent: a crash or restart repeats nothing that
/// committed, and a missed weekly or daily report is produced by the next
/// run. It reads only recorded evidence and sends nothing itself; the email
/// lane delivers what it queues.
async fn alert_worker(pool: PgPool, poll: Duration, revision: Option<String>) {
    loop {
        let run = sqlx::query_scalar::<_, serde_json::Value>("SELECT admin.run_alerts($1)")
            .bind(revision.as_deref())
            .fetch_one(&pool)
            .await;
        match run {
            Ok(summary) => tracing::debug!(%summary, "admin alert run"),
            Err(e) => {
                let code = e
                    .as_database_error()
                    .and_then(|d| d.code().map(|c| c.into_owned()))
                    .unwrap_or_else(|| "UNAVAILABLE".into());
                tracing::warn!(sqlstate = %code, "admin alert run failed")
            }
        }
        // DEC-061: webhook evidence past the retention policy (none while the
        // policy is unset; held evidence never expires).
        match sqlx::query_scalar::<_, i32>("SELECT admin.expire_webhook_evidence(500)")
            .fetch_one(&pool)
            .await
        {
            Ok(0) => {}
            Ok(expired) => tracing::info!(
                expired,
                "webhook evidence expired under the retention policy"
            ),
            Err(e) => {
                let code = e
                    .as_database_error()
                    .and_then(|d| d.code().map(|c| c.into_owned()))
                    .unwrap_or_else(|| "UNAVAILABLE".into());
                tracing::warn!(sqlstate = %code, "webhook evidence expiry failed")
            }
        }
        tokio::time::sleep(poll).await;
    }
}

/// Claims queued reconciliation requests one at a time. A failed run rolls
/// back entirely and its attempt is released in a separate transaction.
async fn reconciliation_worker(pool: PgPool, poll: Duration) {
    loop {
        match run_one(&pool).await {
            Ok(true) => continue,
            Ok(false) => {}
            Err(e) => tracing::warn!(error = %e, "reconciliation claim failed"),
        }
        tokio::time::sleep(poll).await;
    }
}

async fn run_one(pool: &PgPool) -> Result<bool, sqlx::Error> {
    let Some(row) =
        sqlx::query("SELECT request_id, lease_token FROM admin.claim_reconciliation($1)")
            .bind(LEASE_SECONDS)
            .fetch_optional(pool)
            .await?
    else {
        return Ok(false);
    };
    let (request, lease): (uuid::Uuid, uuid::Uuid) = (row.try_get(0)?, row.try_get(1)?);
    let outcome = async {
        let mut tx = pool.begin().await?;
        sqlx::query("SELECT set_config('statement_timeout', '240s', true)")
            .execute(&mut *tx)
            .await?;
        sqlx::query("SELECT admin.run_reconciliation($1, $2)")
            .bind(request)
            .bind(lease)
            .execute(&mut *tx)
            .await?;
        tx.commit().await
    }
    .await;
    if let Err(e) = outcome {
        let code = e
            .as_database_error()
            .and_then(|d| d.code().map(|c| c.into_owned()))
            .filter(|c| {
                c.bytes()
                    .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit())
            })
            .unwrap_or_else(|| "UNAVAILABLE".into());
        tracing::warn!(%request, sqlstate = %code, "reconciliation run failed");
        sqlx::query("SELECT admin.release_reconciliation($1, $2, $3)")
            .bind(request)
            .bind(lease)
            .bind(&code)
            .execute(pool)
            .await?;
    } else {
        tracing::info!(%request, "reconciliation run completed");
    }
    Ok(true)
}

fn flag(args: &[String], name: &str) -> Option<String> {
    args.iter()
        .position(|a| a == name)
        .and_then(|i| args.get(i + 1))
        .cloned()
}

/// `deypay-admin bootstrap --email <address> --name <display name>
/// --roles <ROLE,ROLE> --approval <change reference>`
///
/// Needs `DEYPAY_ADMIN_BOOTSTRAP_DATABASE_URL` (a database administrator,
/// never the service login) and `ADMIN_ORIGIN`. Prints the one-time
/// invitation link once; only its SHA-256 digest is stored.
async fn bootstrap(args: Vec<String>) -> Result<(), Box<dyn std::error::Error>> {
    let (Some(email), Some(name), Some(roles), Some(approval)) = (
        flag(&args, "--email"),
        flag(&args, "--name"),
        flag(&args, "--roles"),
        flag(&args, "--approval"),
    ) else {
        return Err(
            "usage: deypay-admin bootstrap --email <address> --name <display name> --roles <ROLE,ROLE> --approval <reference>"
                .into(),
        );
    };
    let roles: Vec<String> = roles
        .split(',')
        .map(|r| r.trim().to_owned())
        .filter(|r| !r.is_empty())
        .collect();
    let url = std::env::var("DEYPAY_ADMIN_BOOTSTRAP_DATABASE_URL")
        .map_err(|_| "Missing DEYPAY_ADMIN_BOOTSTRAP_DATABASE_URL")?;
    let origin = std::env::var("ADMIN_ORIGIN").map_err(|_| "Missing ADMIN_ORIGIN")?;
    if deypay_auth::sessions::cookies::BrowserOrigin::parse(&origin).is_none() {
        return Err("ADMIN_ORIGIN must be an exact HTTPS origin".into());
    }
    let pool = sqlx::postgres::PgPoolOptions::new()
        .max_connections(1)
        .connect(&url)
        .await?;
    let token = SessionToken::generate()?;
    let user: uuid::Uuid =
        sqlx::query_scalar("SELECT admin.bootstrap_administrator($1, $2, $3, $4, $5)")
            .bind(&email)
            .bind(&name)
            .bind(&roles)
            .bind(&approval)
            .bind(&token_digest(&token)[..])
            .fetch_one(&pool)
            .await?;
    println!(
        "Administrator {user} created with roles {}.",
        roles.join(", ")
    );
    println!("Deliver this one-time link to them through a separate, trusted channel.");
    println!("It expires in 24 hours and is not shown again:");
    println!(
        "{origin}/admin/invitation#{}",
        token.cookie_value().as_str()
    );
    Ok(())
}

/// `deypay-admin recover --email <address> --approval <change reference>`
///
/// Database-administrator recovery when an administrator has lost access.
/// It revokes that administrator's sessions, password and authenticators,
/// then prints one new invitation. It does not move money or approve a
/// financial request.
async fn recover(args: Vec<String>) -> Result<(), Box<dyn std::error::Error>> {
    let (Some(email), Some(approval)) = (flag(&args, "--email"), flag(&args, "--approval")) else {
        return Err(
            "usage: deypay-admin recover --email <address> --approval <change reference>".into(),
        );
    };
    let url = std::env::var("DEYPAY_ADMIN_BOOTSTRAP_DATABASE_URL")
        .map_err(|_| "Missing DEYPAY_ADMIN_BOOTSTRAP_DATABASE_URL")?;
    let origin = std::env::var("ADMIN_ORIGIN").map_err(|_| "Missing ADMIN_ORIGIN")?;
    if deypay_auth::sessions::cookies::BrowserOrigin::parse(&origin).is_none() {
        return Err("ADMIN_ORIGIN must be an exact HTTPS origin".into());
    }
    let pool = sqlx::postgres::PgPoolOptions::new()
        .max_connections(1)
        .connect(&url)
        .await?;
    let token = SessionToken::generate()?;
    let user: uuid::Uuid = sqlx::query_scalar("SELECT admin.emergency_replace_access($1, $2, $3)")
        .bind(&email)
        .bind(&approval)
        .bind(&token_digest(&token)[..])
        .fetch_one(&pool)
        .await?;
    println!(
        "Administrator {user} must enroll again. Existing sessions and authenticators were revoked."
    );
    println!(
        "Deliver this one-time link through a separate, trusted channel. It is not shown again:"
    );
    println!(
        "{origin}/admin/invitation#{}",
        token.cookie_value().as_str()
    );
    Ok(())
}
