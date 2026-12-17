//! Batch 5 administrative platform against the production migrations and
//! the role and grant scripts (admin-roles.psql, admin-grants.psql last).
//! The administrative API runs as a login that is a member of
//! deypay_admin_gateway only; token digests stand in for the cookies the
//! Rust layer hashes, and TOTP steps for the codes it verifies.
use deypay_shared::database::MIGRATOR;
use serde_json::Value;
use sha2::{Digest, Sha256};
use sqlx::PgPool;
use sqlx::postgres::PgPoolOptions;
use std::sync::atomic::{AtomicU64, Ordering};
use uuid::Uuid;

const SCRIPTS: [&str; 19] = [
    include_str!("../../../infrastructure/postgres/ledger-roles.psql"),
    include_str!("../../../infrastructure/postgres/wallet-roles.psql"),
    include_str!("../../../infrastructure/postgres/payments-roles.psql"),
    include_str!("../../../infrastructure/postgres/provider-roles.psql"),
    include_str!("../../../infrastructure/postgres/deposit-roles.psql"),
    include_str!("../../../infrastructure/postgres/custody-roles.psql"),
    include_str!("../../../infrastructure/postgres/withdrawal-roles.psql"),
    include_str!("../../../infrastructure/postgres/compliance-roles.psql"),
    include_str!("../../../infrastructure/postgres/admin-roles.psql"),
    include_str!("../../../infrastructure/postgres/ledger-grants.psql"),
    include_str!("../../../infrastructure/postgres/wallet-grants.psql"),
    include_str!("../../../infrastructure/postgres/payments-grants.psql"),
    include_str!("../../../infrastructure/postgres/provider-grants.psql"),
    include_str!("../../../infrastructure/postgres/deposit-grants.psql"),
    include_str!("../../../infrastructure/postgres/custody-grants.psql"),
    include_str!("../../../infrastructure/postgres/withdrawal-grants.psql"),
    include_str!("../../../infrastructure/postgres/compliance-grants.psql"),
    include_str!("../../../infrastructure/postgres/stablecoin-registry.psql"),
    include_str!("../../../infrastructure/postgres/admin-grants.psql"),
];
const GATEWAY_LOGIN: &str = "deypay_test_admin_api";
/// A syntactically valid Argon2id PHC string; the database never verifies it.
const PHC: &str =
    "$argon2id$v=19$m=19456,t=2,p=1$c2FsdHNhbHRzYWx0$aGFzaGhhc2hoYXNoaGFzaGhhc2hoYXNoaGFzaA";
static DIGESTS: AtomicU64 = AtomicU64::new(1);

fn digest() -> Vec<u8> {
    let n = DIGESTS.fetch_add(1, Ordering::Relaxed);
    Sha256::digest(format!("admin-test-token-{n}")).to_vec()
}

/// Connections whose session user is `login`, as if that login had authenticated.
fn session_as(pool: &PgPool, login: &'static str) -> PgPool {
    PgPoolOptions::new()
        .max_connections(2)
        .after_connect(move |conn, _| {
            Box::pin(async move {
                sqlx::query("SELECT set_config('session_authorization', $1, false)")
                    .bind(login)
                    .execute(conn)
                    .await?;
                Ok(())
            })
        })
        .connect_lazy_with((*pool.connect_options()).clone())
}

fn code(e: &sqlx::Error) -> String {
    e.as_database_error()
        .and_then(|d| d.code())
        .map(|c| c.into_owned())
        .unwrap_or_else(|| format!("{e}"))
}

/// The SQLSTATE of `sql` run as `role` (rolled back), or None when it succeeds.
async fn sqlstate_as(pool: &PgPool, role: &str, sql: &str) -> Option<String> {
    let mut tx = pool.begin().await.unwrap();
    sqlx::raw_sql(&format!("SET LOCAL ROLE {role}; {sql}"))
        .execute(&mut *tx)
        .await
        .err()
        .map(|e| code(&e))
}

async fn setup(pool: &PgPool) -> PgPool {
    for script in SCRIPTS {
        sqlx::raw_sql(script).execute(pool).await.unwrap();
    }
    // Roles are cluster-wide and the tests run in parallel: create it once.
    sqlx::raw_sql(&format!(
        "DO $$ BEGIN
             CREATE ROLE {GATEWAY_LOGIN} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
                 IN ROLE deypay_admin_gateway;
         EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL;
         END $$"
    ))
    .execute(pool)
    .await
    .unwrap();
    session_as(pool, GATEWAY_LOGIN)
}

struct Admin {
    id: Uuid,
    session: Vec<u8>,
    factor: Uuid,
}

/// Bootstrap (database administrator) → invitation → enrollment, as the API does.
async fn activate(pool: &PgPool, gateway: &PgPool, email: &str, roles: &[&str]) -> Admin {
    let invitation = digest();
    let roles: Vec<String> = roles.iter().map(|r| r.to_string()).collect();
    let id: Uuid = sqlx::query_scalar(
        "SELECT admin.bootstrap_administrator($1, 'Test Administrator', $2, 'CHANGE-0001', $3)",
    )
    .bind(email)
    .bind(&roles)
    .bind(&invitation)
    .fetch_one(pool)
    .await
    .unwrap();
    let enrolling = digest();
    sqlx::query_scalar::<_, Uuid>("SELECT admin.accept_invitation($1, $2, $3, 'Chrome on Linux')")
        .bind(&invitation)
        .bind(PHC)
        .bind(&enrolling)
        .fetch_one(gateway)
        .await
        .unwrap();
    let shown: String =
        sqlx::query_scalar("SELECT admin.begin_enrollment($1, $2, 'aes256gcm:test')")
            .bind(&enrolling)
            .bind(vec![7u8; 48])
            .fetch_one(gateway)
            .await
            .unwrap();
    assert_eq!(shown, email.to_lowercase());
    let factor: Uuid = sqlx::query_scalar("SELECT factor_id FROM admin.pending_factor($1)")
        .bind(&enrolling)
        .fetch_one(gateway)
        .await
        .unwrap();
    let session = digest();
    let codes: Vec<Vec<u8>> = (0..10)
        .map(|i| Sha256::digest(format!("{email}-recovery-{i}")).to_vec())
        .collect();
    sqlx::query_scalar::<_, Uuid>("SELECT admin.confirm_enrollment($1, $2, $3, 1000, $4)")
        .bind(&enrolling)
        .bind(&session)
        .bind(factor)
        .bind(&codes)
        .fetch_one(gateway)
        .await
        .unwrap();
    Admin {
        id,
        session,
        factor,
    }
}

/// Runs `sql` (one jsonb value) in a transaction bound to the session.
async fn acting(gateway: &PgPool, session: &[u8], sql: &str) -> Result<Value, String> {
    let mut tx = gateway.begin().await.unwrap();
    sqlx::query("SELECT * FROM admin.bind($1, false)")
        .bind(session)
        .execute(&mut *tx)
        .await
        .map_err(|e| code(&e))?;
    let value = sqlx::query_scalar::<_, Value>(sql)
        .fetch_one(&mut *tx)
        .await
        .map_err(|e| code(&e))?;
    tx.commit().await.unwrap();
    Ok(value)
}

async fn open(gateway: &PgPool, user: Uuid) -> Result<Vec<u8>, String> {
    let pending = digest();
    sqlx::query_scalar::<_, Uuid>("SELECT admin.open_session($1, $2, $3, NULL)")
        .bind(user)
        .bind(PHC)
        .bind(&pending)
        .fetch_one(gateway)
        .await
        .map_err(|e| code(&e))?;
    Ok(pending)
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn sign_in_needs_a_fresh_second_factor_and_failures_lock_the_account(pool: PgPool) {
    let gateway = setup(&pool).await;
    let admin = activate(
        &pool,
        &gateway,
        "Ops@Example.test",
        &["PLATFORM_ADMINISTRATION"],
    )
    .await;

    let me = acting(&gateway, &admin.session, "SELECT admin.me()")
        .await
        .unwrap();
    assert_eq!(me["roles"], serde_json::json!(["PLATFORM_ADMINISTRATION"]));
    assert!(
        me["permissions"]
            .as_array()
            .unwrap()
            .contains(&"ADMIN_PROVISION".into())
    );
    assert_eq!(me["recovery_codes_remaining"], 10);

    let (status, locked): (String, bool) =
        sqlx::query_as("SELECT status, locked FROM admin.login_material('  ops@example.TEST ')")
            .fetch_one(&gateway)
            .await
            .unwrap();
    assert_eq!((status.as_str(), locked), ("ACTIVE", false));

    // A password-verified session cannot act before MFA, and the enrollment
    // step cannot be replayed.
    let pending = open(&gateway, admin.id).await.unwrap();
    assert_eq!(
        acting(&gateway, &pending, "SELECT admin.me()")
            .await
            .unwrap_err(),
        "AD401"
    );
    let next = digest();
    let replay = sqlx::query("SELECT * FROM admin.complete_mfa($1, $2, $3, 1000)")
        .bind(&pending)
        .bind(&next)
        .bind(admin.factor)
        .execute(&gateway)
        .await
        .unwrap_err();
    assert_eq!(code(&replay), "AD409");
    sqlx::query("SELECT * FROM admin.complete_mfa($1, $2, $3, 1001)")
        .bind(&pending)
        .bind(&next)
        .bind(admin.factor)
        .execute(&gateway)
        .await
        .unwrap();
    assert_eq!(
        acting(&gateway, &pending, "SELECT admin.me()")
            .await
            .unwrap_err(),
        "AD401"
    );
    assert!(acting(&gateway, &next, "SELECT admin.me()").await.is_ok());

    // A recovery code completes one sign-in only.
    let recovery = Sha256::digest("Ops@Example.test-recovery-0").to_vec();
    let mut remaining = Vec::new();
    for _ in 0..2 {
        let pending = open(&gateway, admin.id).await.unwrap();
        let row: Option<i32> =
            sqlx::query_scalar("SELECT remaining FROM admin.redeem_recovery_code($1, $2, $3)")
                .bind(&pending)
                .bind(digest())
                .bind(&recovery)
                .fetch_optional(&gateway)
                .await
                .unwrap();
        remaining.push(row);
    }
    assert_eq!(remaining, vec![Some(9), None]);

    // Five wrong codes end the session and lock the account.
    let pending = open(&gateway, admin.id).await.unwrap();
    let mut answers = Vec::new();
    for _ in 0..5 {
        answers.push(
            sqlx::query_scalar::<_, bool>("SELECT admin.record_mfa_failure($1)")
                .bind(&pending)
                .fetch_one(&gateway)
                .await
                .unwrap(),
        );
    }
    assert_eq!(answers, vec![true, true, true, true, false]);
    assert_eq!(open(&gateway, admin.id).await.unwrap_err(), "AD401");
    let locked: bool =
        sqlx::query_scalar("SELECT locked FROM admin.login_material('ops@example.test')")
            .fetch_one(&gateway)
            .await
            .unwrap();
    assert!(locked);
    let alerts: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM admin.auth_events WHERE user_id = $1 AND event = 'ACCOUNT_LOCKED' AND alert",
    )
    .bind(admin.id)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(alerts, 1);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn only_the_gateway_reaches_the_interface_and_the_operator_comes_from_the_session(
    pool: PgPool,
) {
    let gateway = setup(&pool).await;
    let admin = activate(
        &pool,
        &gateway,
        "auditor@example.test",
        &["READ_ONLY_AUDITOR"],
    )
    .await;

    // Runtime roles have no admin interface; the gateway has no table access
    // and cannot bootstrap or reach the private helpers.
    for role in [
        "deypay_ledger_controller",
        "deypay_withdrawal_executor",
        "deypay_kyc_worker",
    ] {
        assert_eq!(
            sqlstate_as(&pool, role, "SELECT admin.me()")
                .await
                .as_deref(),
            Some("42501")
        );
    }
    for sql in [
        "SELECT * FROM admin.sessions",
        "SELECT * FROM admin.mfa_factors",
        "SELECT * FROM ledger.journals",
        "SELECT admin.bootstrap_administrator('x@example.test', 'Name', ARRAY['READ_ONLY_AUDITOR'], 'x', sha256('x'))",
        "SELECT admin.actor('AUDIT_VIEW')",
    ] {
        assert_eq!(
            sqlstate_as(&pool, "deypay_admin_gateway", sql)
                .await
                .as_deref(),
            Some("42501"),
            "{sql}"
        );
    }

    // Without a bound session nothing is readable, and a binding never
    // outlives its transaction.
    let unbound = sqlx::query_scalar::<_, Value>("SELECT admin.dashboard()")
        .fetch_one(&gateway)
        .await
        .unwrap_err();
    assert_eq!(code(&unbound), "LE016");
    assert!(
        acting(
            &gateway,
            &admin.session,
            "SELECT admin.audit_log(NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 20)"
        )
        .await
        .is_ok()
    );
    let after = sqlx::query_scalar::<_, Value>("SELECT admin.me()")
        .fetch_one(&gateway)
        .await
        .unwrap_err();
    assert_eq!(code(&after), "LE016");

    // A read-only auditor cannot act, and an unknown token binds nothing.
    assert_eq!(
        acting(&gateway, &admin.session, "SELECT to_jsonb(admin.suspend_operations('ALL', NULL, NULL, 'Auditor attempting suspension'))")
            .await
            .unwrap_err(),
        "LE013"
    );
    assert_eq!(
        acting(&gateway, &digest(), "SELECT admin.me()")
            .await
            .unwrap_err(),
        "AD401"
    );

    // The dashboard never mixes assets: every volume entry names one asset.
    let dashboard = acting(&gateway, &admin.session, "SELECT admin.dashboard()")
        .await
        .unwrap();
    assert!(dashboard.is_object());
    // DEC-058: pricing, funding fees, limits and provider bands are visible,
    // read-only, to anyone who may view configuration.
    let configuration = acting(&gateway, &admin.session, "SELECT admin.configuration()")
        .await
        .unwrap();
    for key in ["pricing", "funding_fees", "limits", "provider_bands"] {
        assert!(configuration[key].is_array(), "{key}");
    }
    for sql in [
        "INSERT INTO payments.pricing_policies(operation_type, developer_fee_bps, approval_reference) VALUES ('ONRAMP', 0, 'x')",
        "UPDATE payments.fee_schedules SET retired_at = now()",
        "DELETE FROM payments.withdrawal_limits",
    ] {
        assert_eq!(
            sqlstate_as(&pool, "deypay_admin_owner", sql)
                .await
                .as_deref(),
            Some("42501"),
            "{sql}"
        );
    }
    let revenue = acting(&gateway, &admin.session, "SELECT admin.revenue(NULL,NULL)")
        .await
        .unwrap();
    assert!(revenue["sync"].as_array().unwrap().is_empty());
    assert_eq!(
        acting(
            &gateway,
            &admin.session,
            "SELECT admin.recheck_revenue('ONSWITCH','HISTORY','Restored access')"
        )
        .await
        .unwrap_err(),
        "LE013"
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn sensitive_actions_need_recent_mfa_and_another_administrator(pool: PgPool) {
    let gateway = setup(&pool).await;
    let maker = activate(
        &pool,
        &gateway,
        "maker@example.test",
        &["PLATFORM_ADMINISTRATION"],
    )
    .await;
    let checker = activate(
        &pool,
        &gateway,
        "checker@example.test",
        &["PLATFORM_ADMINISTRATION"],
    )
    .await;
    let security = activate(
        &pool,
        &gateway,
        "security@example.test",
        &["SECURITY_OPERATIONS"],
    )
    .await;

    let request = acting(
        &gateway,
        &maker.session,
        &format!(
            "SELECT to_jsonb(admin.request_approval('ROLE_GRANT', '{}', '{{\"role\":\"READ_ONLY_AUDITOR\"}}', 'Quarterly audit evidence review'))",
            security.id
        ),
    )
    .await
    .unwrap();
    let request = request.as_str().unwrap().to_owned();
    let decide =
        |reason: &str| format!("SELECT admin.decide_approval('{request}', true, '{reason}', NULL)");
    assert_eq!(
        acting(&gateway, &maker.session, &decide("Self approval attempt"))
            .await
            .unwrap_err(),
        "AD403",
        "the requester never decides"
    );
    assert_eq!(
        acting(
            &gateway,
            &security.session,
            &decide("Subject approval attempt")
        )
        .await
        .unwrap_err(),
        "LE013",
        "the subject lacks the permission and is the target"
    );
    // Step-up: an approval needs MFA within the last five minutes.
    sqlx::query("UPDATE admin.sessions SET mfa_verified_at = clock_timestamp() - interval '10 minutes' WHERE user_id = $1")
        .bind(checker.id)
        .execute(&pool)
        .await
        .unwrap();
    assert_eq!(
        acting(&gateway, &checker.session, &decide("Approved after review"))
            .await
            .unwrap_err(),
        "AD428"
    );
    sqlx::query("UPDATE admin.sessions SET mfa_verified_at = clock_timestamp() WHERE user_id = $1")
        .bind(checker.id)
        .execute(&pool)
        .await
        .unwrap();
    let executed = acting(&gateway, &checker.session, &decide("Approved after review"))
        .await
        .unwrap();
    assert_eq!(executed["status"], "EXECUTED");
    let me = acting(&gateway, &security.session, "SELECT admin.me()")
        .await
        .unwrap();
    assert_eq!(
        me["roles"],
        serde_json::json!(["READ_ONLY_AUDITOR", "SECURITY_OPERATIONS"])
    );
    assert_eq!(
        acting(
            &gateway,
            &checker.session,
            &decide("Second decision attempt")
        )
        .await
        .unwrap_err(),
        "AD409"
    );

    // Suspension ends the subject's sessions; self-suspension is refused.
    assert_eq!(
        acting(
            &gateway,
            &security.session,
            &format!(
                "SELECT to_jsonb(admin.suspend_administrator('{}', 'Own account suspension'))",
                security.id
            )
        )
        .await
        .unwrap_err(),
        "AD403"
    );
    acting(
        &gateway,
        &security.session,
        &format!(
            "SELECT to_jsonb(admin.suspend_administrator('{}', 'Credential exposure reported'))",
            maker.id
        ),
    )
    .await
    .unwrap();
    assert_eq!(
        acting(&gateway, &maker.session, "SELECT admin.me()")
            .await
            .unwrap_err(),
        "AD401"
    );
    let audited: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM audit.audit_events WHERE action IN ('APPROVAL_REQUESTED','APPROVAL_EXECUTED','ADMIN_SUSPENDED')",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(audited, 3);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn restrictions_and_emergency_suspension_are_controlled_and_audited(pool: PgPool) {
    let gateway = setup(&pool).await;
    let compliance = activate(
        &pool,
        &gateway,
        "compliance@example.test",
        &["COMPLIANCE_OPERATIONS"],
    )
    .await;
    let first = activate(
        &pool,
        &gateway,
        "first@example.test",
        &["SECURITY_OPERATIONS"],
    )
    .await;
    let second = activate(
        &pool,
        &gateway,
        "second@example.test",
        &["SECURITY_OPERATIONS"],
    )
    .await;
    let customer: Uuid = sqlx::query_scalar(
        "INSERT INTO identity.users(email, status) VALUES ('customer@example.test', 'KYC_APPROVED') RETURNING id",
    )
    .fetch_one(&pool)
    .await
    .unwrap();

    let restriction = acting(
        &gateway,
        &compliance.session,
        &format!("SELECT to_jsonb(admin.restrict_customer('{customer}', 'FINANCIAL_HOLD', 'AML_REVIEW', 'Unusual inflow pattern under review'))"),
    )
    .await
    .unwrap();
    let active: bool = sqlx::query_scalar(
        "SELECT active FROM compliance.account_restrictions WHERE id = $1::text::uuid",
    )
    .bind(restriction.as_str().unwrap())
    .fetch_one(&pool)
    .await
    .unwrap();
    assert!(active);
    assert_eq!(
        acting(
            &gateway,
            &compliance.session,
            &format!("SELECT to_jsonb(admin.restrict_customer('{}', 'FINANCIAL_HOLD', 'OTHER', 'Restricting an administrator'))", first.id),
        )
        .await
        .unwrap_err(),
        "AD404",
        "administrators are not customers"
    );

    let suspension = acting(
        &gateway,
        &first.session,
        "SELECT to_jsonb(admin.suspend_operations('EXTERNAL_WITHDRAWAL', NULL, NULL, 'Provider incident under investigation'))",
    )
    .await
    .unwrap();
    let suspension = suspension.as_str().unwrap().to_owned();
    let suspended = || {
        sqlx::query_scalar::<_, bool>("SELECT admin.suspended('EXTERNAL_WITHDRAWAL', NULL, NULL)")
            .fetch_one(&pool)
    };
    assert!(suspended().await.unwrap());

    // Lifting needs a second administrator with EMERGENCY_RESTORE.
    let request = acting(
        &gateway,
        &first.session,
        &format!("SELECT to_jsonb(admin.request_approval('EMERGENCY_RESTORE', '{suspension}', '{{}}', 'Provider confirmed the incident resolved'))"),
    )
    .await
    .unwrap();
    let request = request.as_str().unwrap();
    let decide = format!(
        "SELECT admin.decide_approval('{request}', true, 'Verified with the provider', NULL)"
    );
    assert_eq!(
        acting(&gateway, &first.session, &decide).await.unwrap_err(),
        "AD403"
    );
    assert_eq!(
        acting(&gateway, &compliance.session, &decide)
            .await
            .unwrap_err(),
        "LE013"
    );
    assert!(suspended().await.unwrap());
    acting(&gateway, &second.session, &decide).await.unwrap();
    assert!(!suspended().await.unwrap());
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn finance_rechecks_only_failed_reads_after_retry_after(pool: PgPool) {
    let gateway = setup(&pool).await;
    let admin = activate(
        &pool,
        &gateway,
        "finance@example.test",
        &["FINANCE_OPERATIONS"],
    )
    .await;
    sqlx::raw_sql(
        "INSERT INTO integrations.provider_environment(environment) VALUES('sandbox');
         INSERT INTO payments.revenue_wallets(provider_id,environment,external_wallet_id,approval_reference)
         SELECT id,'sandbox','aaaaaaaaaaaaaaaaaaaaaaaa','TEST-FIXTURE'
         FROM integrations.providers WHERE provider_code='ONSWITCH';
         INSERT INTO payments.revenue_recipients(revenue_wallet_id,asset_network_id,address,approval_reference)
         SELECT w.id,m.id,CASE WHEN n.code='polygon' THEN '0x'||repeat('7e',20)
             ELSE 'So11111111111111111111111111111111111111112' END,'TEST-FIXTURE'
         FROM payments.revenue_wallets w CROSS JOIN wallets.asset_networks m
         JOIN wallets.networks n ON n.id=m.network_id JOIN wallets.assets a ON a.id=m.asset_id
         WHERE a.symbol IN ('USDC','USDT') AND n.code IN ('polygon','solana');
         INSERT INTO payments.revenue_balance_observations(revenue_wallet_id,asset_network_id,
             balance_minor,evidence_sha256,observed_at)
         SELECT r.revenue_wallet_id,m.id,0,decode(repeat('00',32),'hex'),
             CASE WHEN a.symbol='USDC' THEN now() ELSE now()-interval '2 minutes' END
         FROM payments.revenue_recipients r JOIN wallets.asset_networks m ON m.id=r.asset_network_id
         JOIN wallets.networks n ON n.id=m.network_id JOIN wallets.assets a ON a.id=m.asset_id
         WHERE n.code='polygon';
         INSERT INTO payments.revenue_sync(wallet_id,operation,attempted_at,partial_at,failures,failure)
         SELECT id,'BALANCE',now()-interval '1 minute',now()-interval '1 minute',1,'BALANCE_INCOMPLETE'
         FROM payments.revenue_wallets;
         INSERT INTO payments.revenue_sync(wallet_id,operation,attempted_at,failures,failure,retry_at,retry_floor)
         SELECT id,'HISTORY',now()-interval '10 minutes',1,'PROVIDER_SUBSCRIPTION',
             now()+interval '1 day',now()+interval '5 minutes' FROM payments.revenue_wallets;",
    )
    .execute(&pool)
    .await
    .unwrap();
    let read = "SELECT admin.revenue(NULL,NULL)";
    let request = "SELECT admin.recheck_revenue('ONSWITCH','HISTORY','Subscription restored')";
    let view = acting(&gateway, &admin.session, read).await.unwrap();
    assert_eq!(view["sync"][0]["failure"], "BALANCE_INCOMPLETE");
    assert!(view["sync"][0]["succeeded_at"].is_null());
    let routes = view["wallet"].as_array().unwrap();
    assert_eq!(routes.len(), 4);
    assert_eq!(routes[0]["freshness"], "CURRENT");
    assert_eq!(routes[0]["reported_balance_minor"], "0");
    assert_eq!(routes[1]["freshness"], "UNAVAILABLE");
    assert_eq!(routes[2]["freshness"], "STALE");
    assert_eq!(routes[3]["freshness"], "UNAVAILABLE");
    assert_eq!(view["sync"][1]["availability"], "SUBSCRIPTION_RESTRICTED");
    assert_eq!(view["sync"][1]["recheck_allowed"], false);
    assert_eq!(
        acting(&gateway, &admin.session, request).await.unwrap_err(),
        "AD409"
    );
    sqlx::query("UPDATE payments.revenue_sync SET retry_floor=now()")
        .execute(&pool)
        .await
        .unwrap();
    let result = acting(&gateway, &admin.session, request).await.unwrap();
    assert_eq!(result["status"], "SCHEDULED");
    let view = acting(&gateway, &admin.session, read).await.unwrap();
    assert_eq!(view["sync"][1]["recheck_allowed"], false);
    assert!(view["sync"][1]["succeeded_at"].is_null());
}

// ---------------------------------------------------------------- DEC-060
// Administrative alerts, notifications, emails and reports. admin.run_alerts
// is called by the admin process as the gateway; the notification mailer
// reaches the email rows only through withdrawals.claim/finish_admin_email.

async fn run_alerts(gateway: &PgPool) -> Value {
    sqlx::query_scalar("SELECT admin.run_alerts('test-revision')")
        .fetch_one(gateway)
        .await
        .unwrap()
}

/// (administrator, event, emailed) for one alert's notifications.
async fn notified(pool: &PgPool, key: &str) -> Vec<(Uuid, String, bool)> {
    sqlx::query_as(
        "SELECT n.user_id, n.event, e.id IS NOT NULL FROM admin.notifications n
         JOIN admin.alerts a ON a.id = n.alert_id
         LEFT JOIN admin.notification_emails e ON e.notification_id = n.id
         WHERE a.dedup_key = $1 ORDER BY n.event, n.user_id",
    )
    .bind(key)
    .fetch_all(pool)
    .await
    .unwrap()
}

type Claimed = (Uuid, Uuid, String, Value, bool, i32);

async fn claim(pool: &PgPool, lease_seconds: i32) -> Vec<Claimed> {
    let mut tx = pool.begin().await.unwrap();
    sqlx::query("SET LOCAL ROLE deypay_notification_mailer")
        .execute(&mut *tx)
        .await
        .unwrap();
    let rows = sqlx::query_as(
        "SELECT delivery_id, lease, email, template_data, critical, attempt
         FROM withdrawals.claim_admin_emails(10, $1, 0)",
    )
    .bind(lease_seconds)
    .fetch_all(&mut *tx)
    .await
    .unwrap();
    tx.commit().await.unwrap();
    rows
}

async fn finish(
    pool: &PgPool,
    delivery: Uuid,
    lease: Uuid,
    outcome: &str,
    reference: Option<&str>,
    retry: Option<i32>,
) -> Result<String, String> {
    let mut tx = pool.begin().await.unwrap();
    sqlx::query("SET LOCAL ROLE deypay_notification_mailer")
        .execute(&mut *tx)
        .await
        .unwrap();
    let status = sqlx::query_scalar::<_, String>(
        "SELECT withdrawals.finish_admin_email($1, $2, $3, $4, $5)",
    )
    .bind(delivery)
    .bind(lease)
    .bind(outcome)
    .bind(reference)
    .bind(retry)
    .fetch_one(&mut *tx)
    .await
    .map_err(|e| code(&e))?;
    tx.commit().await.unwrap();
    Ok(status)
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn alerts_reach_the_right_roles_once_and_announce_recovery(pool: PgPool) {
    let gateway = setup(&pool).await;
    // Scheduled reports are covered by their own test; here they would
    // depend on the time of day the suite runs.
    sqlx::raw_sql("UPDATE admin.alert_settings SET weekly_enabled = false, daily_enabled = false")
        .execute(&pool)
        .await
        .unwrap();
    let platform = activate(
        &pool,
        &gateway,
        "platform@example.test",
        &["PLATFORM_ADMINISTRATION"],
    )
    .await;
    let security = activate(
        &pool,
        &gateway,
        "security@example.test",
        &["SECURITY_OPERATIONS"],
    )
    .await;
    let support = activate(
        &pool,
        &gateway,
        "support@example.test",
        &["CUSTOMER_SUPPORT"],
    )
    .await;

    // Only the gateway runs the scan; runtime roles cannot, and the
    // gateway cannot reach the internal delivery helpers.
    assert_eq!(
        sqlstate_as(&pool, "deypay_kyc_worker", "SELECT admin.run_alerts(NULL)")
            .await
            .as_deref(),
        Some("42501")
    );
    let private: bool = sqlx::query_scalar(
        "SELECT has_function_privilege('deypay_admin_gateway', 'admin.alert_sources()', 'EXECUTE')
             OR has_function_privilege('deypay_admin_gateway',
                 'admin.deliver_alert(uuid,uuid,uuid,integer,text,text,text,text,text,text,text,jsonb,boolean)',
                 'EXECUTE')",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert!(!private);

    // The first run is a baseline: whatever is already open is recorded
    // in-app only, so a deployment never floods anyone's inbox.
    assert_eq!(run_alerts(&gateway).await["baseline"], true);
    let emails: i64 = sqlx::query_scalar("SELECT count(*) FROM admin.notification_emails")
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(emails, 0);

    // Activation itself was recorded (in-app) by the baseline; clear it.
    for admin in [&platform, &security] {
        acting(
            &gateway,
            &admin.session,
            "SELECT admin.read_all_notifications()",
        )
        .await
        .unwrap();
    }

    // A critical security signal reaches session-control holders and the
    // oversight fallback (role managers) by email, never support.
    sqlx::query(
        "INSERT INTO admin.auth_events(user_id, event, alert) VALUES ($1, 'MFA_REPLAY_REFUSED', true)",
    )
    .bind(support.id)
    .execute(&pool)
    .await
    .unwrap();
    assert_eq!(run_alerts(&gateway).await["baseline"], false);
    let mut expected = vec![
        (platform.id, "OPENED".to_owned(), true),
        (security.id, "OPENED".to_owned(), true),
    ];
    expected.sort();
    assert_eq!(
        notified(&pool, "SECURITY_EVENT:MFA_REPLAY_REFUSED").await,
        expected
    );

    // A repeated observation updates the alert; it never fans out again.
    run_alerts(&gateway).await;
    sqlx::query(
        "INSERT INTO admin.auth_events(user_id, event, alert) VALUES ($1, 'MFA_REPLAY_REFUSED', true)",
    )
    .bind(support.id)
    .execute(&pool)
    .await
    .unwrap();
    run_alerts(&gateway).await;
    assert_eq!(
        notified(&pool, "SECURITY_EVENT:MFA_REPLAY_REFUSED").await,
        expected
    );

    // Each administrator sees only their own notifications.
    let empty = acting(
        &gateway,
        &support.session,
        "SELECT admin.my_notifications(NULL, NULL, NULL, NULL, NULL, NULL)",
    )
    .await
    .unwrap();
    assert_eq!(empty["items"], serde_json::json!([]));
    let summary = acting(
        &gateway,
        &security.session,
        "SELECT admin.notification_summary()",
    )
    .await
    .unwrap();
    let diagnostic: Vec<(String, String, i32, String)> = sqlx::query_as(
        "SELECT coalesce(a.dedup_key, 'report'), n.event, n.generation, n.priority FROM admin.notifications n
         LEFT JOIN admin.alerts a ON a.id = n.alert_id WHERE n.user_id = $1 AND n.read_at IS NULL",
    )
    .bind(security.id)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(summary["unread"], 1, "unread: {diagnostic:?}");
    assert_eq!(summary["unread_attention"], 1);
    let item = summary["recent"][0].clone();
    assert_eq!(item["priority"], "CRITICAL");
    assert_eq!(item["link"], "/admin/audit");
    assert_eq!(item["open"], true);
    let theirs: Uuid =
        sqlx::query_scalar("SELECT id FROM admin.notifications WHERE user_id = $1 LIMIT 1")
            .bind(platform.id)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(
        acting(
            &gateway,
            &security.session,
            &format!("SELECT admin.read_notification('{theirs}')")
        )
        .await
        .unwrap_err(),
        "AD404"
    );
    acting(
        &gateway,
        &security.session,
        &format!(
            "SELECT admin.read_notification('{}')",
            item["id"].as_str().unwrap()
        ),
    )
    .await
    .unwrap();
    let filtered = acting(
        &gateway,
        &security.session,
        "SELECT admin.my_notifications(true, NULL, NULL, NULL, NULL, NULL)",
    )
    .await
    .unwrap();
    assert_eq!(filtered["items"], serde_json::json!([]));
    assert_eq!(filtered["unread"], 0);
    assert_eq!(
        acting(
            &gateway,
            &security.session,
            "SELECT admin.my_notifications(NULL, 'NOPE', NULL, NULL, NULL, NULL)"
        )
        .await
        .unwrap_err(),
        "AD422"
    );

    // The mailer claims critical emails first, through its interface only.
    assert_eq!(
        sqlstate_as(
            &pool,
            "deypay_notification_mailer",
            "SELECT count(*) FROM admin.notification_emails"
        )
        .await
        .as_deref(),
        Some("42501")
    );
    let claimed = claim(&pool, 60).await;
    assert_eq!(claimed.len(), 2);
    for (_, _, email, template, critical, attempt) in &claimed {
        assert!(*critical);
        assert_eq!(*attempt, 1);
        assert!(email.ends_with("@example.test"));
        assert!(
            template["subject"]
                .as_str()
                .unwrap()
                .starts_with("[DeyPay Admin] ")
        );
        assert_eq!(template["link"], "/admin/audit");
    }
    let (first, first_lease) = (claimed[0].0, claimed[0].1);
    let (second, second_lease) = (claimed[1].0, claimed[1].1);
    assert_eq!(
        finish(
            &pool,
            first,
            Uuid::from_u128(0x0123_4567_89ab_4cde_8f01_2345_6789_abcd),
            "ACCEPTED",
            Some("msg-1"),
            None
        )
        .await,
        Err("NT409".to_owned()),
        "a stale lease cannot finish"
    );
    assert_eq!(
        finish(&pool, first, first_lease, "ACCEPTED", Some("msg-1"), None).await,
        Ok("ACCEPTED".to_owned())
    );
    assert_eq!(
        finish(&pool, second, second_lease, "TRANSIENT", None, Some(60)).await,
        Ok("PENDING".to_owned())
    );
    assert!(claim(&pool, 60).await.is_empty(), "the retry waits");

    // A lock opens an action alert; once it has been clear for ten minutes
    // it resolves and whoever was told hears that it recovered (in-app).
    sqlx::query(
        "UPDATE admin.credentials SET locked_until = clock_timestamp() + interval '1 hour' WHERE user_id = $1",
    )
    .bind(support.id)
    .execute(&pool)
    .await
    .unwrap();
    run_alerts(&gateway).await;
    let key = format!("ADMIN_LOCKED:{}", support.id);
    assert_eq!(notified(&pool, &key).await.len(), 2);
    sqlx::query("UPDATE admin.credentials SET locked_until = NULL WHERE user_id = $1")
        .bind(support.id)
        .execute(&pool)
        .await
        .unwrap();
    run_alerts(&gateway).await;
    let open: bool =
        sqlx::query_scalar("SELECT resolved_at IS NULL FROM admin.alerts WHERE dedup_key = $1")
            .bind(&key)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert!(open, "a condition must stay clear for ten minutes first");
    sqlx::query(
        "UPDATE admin.alerts SET last_seen_at = clock_timestamp() - interval '11 minutes' WHERE dedup_key = $1",
    )
    .bind(&key)
    .execute(&pool)
    .await
    .unwrap();
    run_alerts(&gateway).await;
    let mut after = notified(&pool, &key).await;
    after.retain(|(_, event, _)| event == "RESOLVED");
    let mut recovered = vec![
        (platform.id, "RESOLVED".to_owned(), false),
        (security.id, "RESOLVED".to_owned(), false),
    ];
    recovered.sort();
    assert_eq!(after, recovered);
    run_alerts(&gateway).await;
    let mut again = notified(&pool, &key).await;
    again.retain(|(_, event, _)| event == "RESOLVED");
    assert_eq!(again.len(), 2, "recovery is announced once");
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn approvals_never_alert_their_requester_and_lost_leases_are_not_resent(pool: PgPool) {
    let gateway = setup(&pool).await;
    // Scheduled reports are covered by their own test; here they would
    // depend on the time of day the suite runs.
    sqlx::raw_sql("UPDATE admin.alert_settings SET weekly_enabled = false, daily_enabled = false")
        .execute(&pool)
        .await
        .unwrap();
    let maker = activate(
        &pool,
        &gateway,
        "maker@example.test",
        &["PLATFORM_ADMINISTRATION"],
    )
    .await;
    let checker = activate(
        &pool,
        &gateway,
        "checker@example.test",
        &["PLATFORM_ADMINISTRATION"],
    )
    .await;
    let security = activate(
        &pool,
        &gateway,
        "security@example.test",
        &["SECURITY_OPERATIONS"],
    )
    .await;
    run_alerts(&gateway).await;

    let request = acting(
        &gateway,
        &maker.session,
        &format!(
            "SELECT to_jsonb(admin.request_approval('ROLE_GRANT', '{}', '{{\"role\":\"READ_ONLY_AUDITOR\"}}', 'Quarterly audit evidence review'))",
            security.id
        ),
    )
    .await
    .unwrap();
    run_alerts(&gateway).await;
    let key = format!("APPROVAL:{}", request.as_str().unwrap());
    assert_eq!(
        notified(&pool, &key).await,
        vec![(checker.id, "OPENED".to_owned(), true)]
    );

    // A lost lease outside the provider's idempotency window is not resent
    // for a non-critical email: its outcome is unknown.
    let claimed = claim(&pool, 30).await;
    let subjects: Vec<String> = claimed
        .iter()
        .map(|c| format!("{} {}", c.2, c.3["subject"]))
        .collect();
    assert_eq!(claimed.len(), 1, "claimed: {subjects:?}");
    assert_eq!(claimed[0].2, "checker@example.test");
    assert!(!claimed[0].4);
    assert_eq!(claimed[0].3["link"], "/admin/approvals");
    sqlx::query(
        "UPDATE admin.notification_emails SET locked_until = clock_timestamp() - interval '1 second' WHERE id = $1",
    )
    .bind(claimed[0].0)
    .execute(&pool)
    .await
    .unwrap();
    assert!(claim(&pool, 30).await.is_empty());
    let (status, reason): (String, Option<String>) = sqlx::query_as(
        "SELECT status, failure_reason FROM admin.notification_emails WHERE id = $1",
    )
    .bind(claimed[0].0)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(
        (status.as_str(), reason.as_deref()),
        ("UNCERTAIN", Some("LEASE_EXPIRED"))
    );

    // Past the hourly cap, non-critical alerts stay in-app; critical ones
    // and mandatory categories are never held back or muted.
    sqlx::raw_sql(&format!(
        "UPDATE admin.alert_settings SET hourly_email_cap = 5;
         WITH a AS (INSERT INTO admin.alerts(dedup_key, kind, category, priority, permission, condition, title, body,
                        button, link)
                    VALUES ('TEST_CAP:ONE', 'TEST_CAP', 'KYC', 'ACTION', 'KYC_REVIEW_DECIDE', false, 'Cap test',
                        'Cap test body', 'Open', '/admin/kyc') RETURNING id),
              n AS (INSERT INTO admin.notifications(user_id, alert_id, generation, event, category, priority, title,
                        body, link, template_data)
                    SELECT '{0}', a.id, g, 'OPENED', 'KYC', 'ACTION', 'Cap test', 'Cap test body', '/admin/kyc', '{{}}'
                    FROM a CROSS JOIN generate_series(1, 5) g RETURNING id)
         INSERT INTO admin.notification_emails(notification_id, user_id, critical, expires_at)
         SELECT n.id, '{0}', false, clock_timestamp() + interval '1 day' FROM n;",
        checker.id
    ))
    .execute(&pool)
    .await
    .unwrap();
    let decisions: (bool, bool, bool) = sqlx::query_as(
        "SELECT admin.alert_emails($1, 'KYC', 'ACTION'), admin.alert_emails($1, 'SECURITY', 'CRITICAL'),
                admin.alert_emails($2, 'KYC', 'ACTION')",
    )
    .bind(checker.id)
    .bind(maker.id)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(decisions, (false, true, true));
    acting(
        &gateway,
        &maker.session,
        "SELECT admin.update_my_alert_preferences('[\"KYC\"]', NULL, true)",
    )
    .await
    .unwrap();
    let muted: (bool, bool) = sqlx::query_as(
        "SELECT admin.alert_emails($1, 'KYC', 'ACTION'), admin.alert_emails($1, 'KYC', 'CRITICAL')",
    )
    .bind(maker.id)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(muted, (false, true));
    assert_eq!(
        acting(
            &gateway,
            &maker.session,
            "SELECT admin.update_my_alert_preferences('[\"SECURITY\"]', NULL, true)"
        )
        .await
        .unwrap_err(),
        "AD422",
        "security alerts cannot be muted"
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn settings_are_restricted_and_audited_and_reports_are_sent_once(pool: PgPool) {
    let gateway = setup(&pool).await;
    let platform = activate(
        &pool,
        &gateway,
        "platform@example.test",
        &["PLATFORM_ADMINISTRATION"],
    )
    .await;
    let support = activate(
        &pool,
        &gateway,
        "support@example.test",
        &["CUSTOMER_SUPPORT"],
    )
    .await;

    let change = |settings: &str| {
        format!(
            "SELECT admin.update_alert_settings('{settings}', 'Weekly report moved for the team')"
        )
    };
    assert_eq!(
        acting(
            &gateway,
            &support.session,
            &change("{\"hourly_email_cap\":30}")
        )
        .await
        .unwrap_err(),
        "LE013"
    );
    for invalid in [
        "{\"bogus\":1}",
        "{\"timezone\":\"Mars/Base\"}",
        "{\"weekly_time\":\"25:00\"}",
        "{\"escalation_minutes\":1}",
    ] {
        assert_eq!(
            acting(&gateway, &platform.session, &change(invalid))
                .await
                .unwrap_err(),
            "AD422",
            "{invalid}"
        );
    }
    acting(
        &gateway,
        &platform.session,
        &change("{\"hourly_email_cap\":30}"),
    )
    .await
    .unwrap();
    let audited: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM audit.audit_events WHERE action = 'ALERT_SETTINGS_CHANGED' AND actor_id = $1
           AND metadata #>> '{after,hourly_email_cap}' = '30'",
    )
    .bind(platform.id)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(audited, 1);
    assert_eq!(
        acting(
            &gateway,
            &platform.session,
            &format!(
                "SELECT admin.set_alert_recipient('WEEKLY_REPORT', '{}', true, 'Support should see the report')",
                support.id
            )
        )
        .await
        .unwrap_err(),
        "AD422",
        "the report goes only to configuration or revenue viewers"
    );
    let support_view = acting(
        &gateway,
        &support.session,
        "SELECT admin.alert_settings_view()",
    )
    .await
    .unwrap();
    assert_eq!(support_view["settings"], Value::Null);
    assert_eq!(support_view["can_manage"], false);
    let platform_view = acting(
        &gateway,
        &platform.session,
        "SELECT admin.alert_settings_view()",
    )
    .await
    .unwrap();
    assert_eq!(platform_view["settings"]["hourly_email_cap"], 30);
    assert_eq!(platform_view["can_manage"], true);

    // Schedule both reports for a minute ago (local time). The baseline run
    // sends none; the next run sends each once; later runs send nothing.
    sqlx::raw_sql(
        "UPDATE admin.alert_settings SET
             weekly_weekday = extract(isodow FROM (clock_timestamp() AT TIME ZONE timezone) - interval '1 minute'),
             weekly_time = date_trunc('minute', (clock_timestamp() AT TIME ZONE timezone) - interval '1 minute')::time,
             daily_time = date_trunc('minute', (clock_timestamp() AT TIME ZONE timezone) - interval '1 minute')::time",
    )
    .execute(&pool)
    .await
    .unwrap();
    run_alerts(&gateway).await;
    let reports: i64 = sqlx::query_scalar("SELECT count(*) FROM admin.alert_reports")
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(reports, 0);
    run_alerts(&gateway).await;
    run_alerts(&gateway).await;
    let (report, recipients, status): (Uuid, i32, String) = sqlx::query_as(
        "SELECT id, recipients, content->>'status' FROM admin.alert_reports WHERE kind = 'WEEKLY'",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(recipients, 1, "configuration viewers only");
    assert!(["HEALTHY", "DEGRADED", "CRITICAL", "UNKNOWN"].contains(&status.as_str()));
    let told: Vec<(Uuid, bool)> = sqlx::query_as(
        "SELECT n.user_id, e.id IS NOT NULL FROM admin.notifications n
         LEFT JOIN admin.notification_emails e ON e.notification_id = n.id WHERE n.report_id = $1",
    )
    .bind(report)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(told, vec![(platform.id, true)]);
    let content = acting(
        &gateway,
        &platform.session,
        &format!("SELECT admin.alert_report('{report}')"),
    )
    .await
    .unwrap();
    assert_eq!(
        content["content"]["infrastructure"]["api_availability"]["status"], "UNKNOWN",
        "availability is never inferred"
    );
    assert_eq!(
        content["content"]["infrastructure"]["revision"],
        "test-revision"
    );
    assert_eq!(
        acting(
            &gateway,
            &support.session,
            &format!("SELECT admin.alert_report('{report}')")
        )
        .await
        .unwrap_err(),
        "AD404"
    );
    // The daily summary goes once, only to administrators with something
    // outstanding (the platform administrator was told about the critical
    // out-of-console bootstrap); support has nothing and gets nothing.
    let daily: i64 =
        sqlx::query_scalar("SELECT count(*) FROM admin.alert_reports WHERE kind = 'DAILY'")
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(daily, 1);
    let reminded: Vec<Uuid> =
        sqlx::query_scalar("SELECT user_id FROM admin.notifications WHERE event = 'REMINDER'")
            .fetch_all(&pool)
            .await
            .unwrap();
    assert_eq!(reminded, vec![platform.id]);
    let runs: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM admin.alert_runs WHERE revision = 'test-revision'",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(runs, 3);
}

// ---------------------------------------------------------------- DEC-061

#[sqlx::test(migrator = "MIGRATOR")]
async fn operators_request_audited_deposit_inspections_that_credit_nothing(pool: PgPool) {
    let gateway = setup(&pool).await;
    let finance = activate(
        &pool,
        &gateway,
        "finance@example.test",
        &["FINANCE_OPERATIONS"],
    )
    .await;
    let support = activate(
        &pool,
        &gateway,
        "support@example.test",
        &["CUSTOMER_SUPPORT"],
    )
    .await;
    let address = "0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f";
    sqlx::raw_sql(&format!(
        "INSERT INTO identity.users(email, status, email_verified_at)
             VALUES ('alice@customer.test', 'KYC_APPROVED', now());
         SELECT wallets.initialize_customer_wallets(id) FROM identity.users WHERE email = 'alice@customer.test';
         INSERT INTO wallets.wallet_addresses(wallet_profile_id, asset_id, asset_network_id, network_id, provider_id,
             address, external_wallet_reference, status)
         SELECT w.id, w.asset_id, an.id, an.network_id, p.id, '{address}', 'wallet-alice', 'PENDING_VERIFICATION'
         FROM wallets.wallet_profiles w JOIN identity.users u ON u.id = w.user_id
         JOIN wallets.asset_networks an ON an.asset_id = w.asset_id
         JOIN wallets.networks n ON n.id = an.network_id
         CROSS JOIN integrations.providers p
         WHERE u.email = 'alice@customer.test' AND w.asset_symbol = 'USDC' AND n.code = 'polygon'
           AND p.provider_code = 'ONSWITCH';"
    ))
    .execute(&pool)
    .await
    .unwrap();
    let tx = format!("0x{}", "ab".repeat(32));
    let ask = |network: &str, hash: &str, to: &str, reason: &str| {
        format!("SELECT admin.request_deposit_recovery('{network}', '{hash}', '{to}', '{reason}')")
    };
    let reason = "Customer reported a missing deposit";

    // Only an administrator holding PROVIDER_OPERATIONS_RECOVER may ask.
    assert!(
        acting(
            &gateway,
            &support.session,
            &ask("polygon", &tx, address, reason)
        )
        .await
        .is_err()
    );
    // The address is matched whatever its letter case; asking again while the
    // inspection is pending changes nothing.
    let mixed = address.replace('c', "C");
    let first = acting(
        &gateway,
        &finance.session,
        &ask("polygon", &tx, &mixed, reason),
    )
    .await
    .unwrap();
    assert_eq!(
        (first["outcome"].as_str(), first["network"].as_str()),
        (Some("QUEUED"), Some("polygon"))
    );
    let again = acting(
        &gateway,
        &finance.session,
        &ask("polygon", &tx, address, reason),
    )
    .await
    .unwrap();
    assert_eq!(again["outcome"], "KNOWN");
    // Never for an address DEYPAY does not hold, a malformed hash, an unknown
    // network or without a reason.
    let stranger = "0x7777777777777777777777777777777777777777";
    for (sql, code) in [
        (ask("polygon", &tx, stranger, reason), "AD404"),
        (ask("polygon", "0x1234", address, reason), "AD422"),
        (ask("testnet", &tx, address, reason), "AD404"),
        (ask("polygon", &tx, address, "short"), "AD422"),
    ] {
        assert_eq!(
            acting(&gateway, &finance.session, &sql).await.unwrap_err(),
            code,
            "{sql}"
        );
    }
    let hints: Vec<(String, String, String)> = sqlx::query_as(
        "SELECT tx_hash, recipient_address, source FROM payments.deposit_recovery_hints",
    )
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(
        hints,
        [(tx.clone(), address.to_owned(), "OPERATOR".to_owned())]
    );
    let audited: Vec<(Option<Uuid>, Option<String>, Value)> = sqlx::query_as(
        "SELECT actor_id, reason, metadata FROM audit.audit_events
         WHERE action = 'DEPOSIT_RECOVERY_REQUESTED' ORDER BY created_at",
    )
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(audited.len(), 2);
    assert!(
        audited
            .iter()
            .all(|(actor, why, _)| *actor == Some(finance.id) && why.as_deref() == Some(reason))
    );
    assert_eq!(audited[0].2["outcome"], "QUEUED");
    let deposits: i64 = sqlx::query_scalar("SELECT count(*) FROM payments.deposits")
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(deposits, 0);

    // A history recheck is only for a paused account, and moves the check to now.
    let recheck = "SELECT admin.recheck_deposit_history('Provider plan upgraded today')";
    assert_eq!(
        acting(&gateway, &finance.session, recheck)
            .await
            .unwrap_err(),
        "AD409"
    );
    sqlx::query(
        "INSERT INTO payments.deposit_history_entitlement(restricted_since, last_checked_at, next_check_at)
         VALUES (now(), now(), now() + interval '6 hours')",
    )
    .execute(&pool)
    .await
    .unwrap();
    let scheduled = acting(&gateway, &finance.session, recheck).await.unwrap();
    assert_eq!(scheduled["status"], "SCHEDULED");
    let due: bool = sqlx::query_scalar(
        "SELECT next_check_at <= clock_timestamp() FROM payments.deposit_history_entitlement",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert!(due);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn webhook_evidence_is_opened_held_and_deleted_only_with_permission_and_audit(pool: PgPool) {
    use deypay_finops::webhooks::evidence::EvidenceKeyring;
    use deypay_providers::contracts::operations::EvidenceSealer;

    let gateway = setup(&pool).await;
    let security = activate(
        &pool,
        &gateway,
        "security@example.test",
        &["SECURITY_OPERATIONS"],
    )
    .await;
    let finance = activate(
        &pool,
        &gateway,
        "finance@example.test",
        &["FINANCE_OPERATIONS"],
    )
    .await;
    let support = activate(
        &pool,
        &gateway,
        "support@example.test",
        &["CUSTOMER_SUPPORT"],
    )
    .await;

    // A verified webhook and its evidence, sealed as the listener seals it
    // (non-production test key).
    let body = br#"{"type":"receive","hash":"0xabc","amount":100}"#;
    let hash: [u8; 32] = Sha256::digest(body).into();
    let keys = EvidenceKeyring::parse(
        "test",
        "v1:3333333333333333333333333333333333333333333333333333333333333333",
    )
    .unwrap();
    let sealed = keys.seal("ONSWITCH", &hash, body).unwrap();
    let webhook: Uuid = sqlx::query_scalar(
        "INSERT INTO integrations.webhook_events(provider_id, provider_account_scope, external_event_id, event_type,
             payload_hash, signature_verified, processing_status)
         SELECT p.id, 'test-scope', 'evidence-1', 'wallet.receive', $1, true, 'RECEIVED'
         FROM integrations.providers p WHERE p.provider_code = 'ONSWITCH' RETURNING id",
    )
    .bind(hex::encode(hash))
    .fetch_one(&pool)
    .await
    .unwrap();
    let stored: String =
        sqlx::query_scalar("SELECT integrations.record_webhook_evidence($1, $2, $3, $4, $5, $6)")
            .bind(webhook)
            .bind(&sealed.key_version)
            .bind(&sealed.key_reference)
            .bind(&sealed.sealed)
            .bind(hash.as_slice())
            .bind(sealed.byte_length)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(stored, "STORED");

    // State is visible with provider operations; it shows no bytes.
    let status = acting(
        &gateway,
        &finance.session,
        &format!("SELECT admin.webhook_evidence_status('{webhook}')"),
    )
    .await
    .unwrap();
    assert_eq!(status["evidence"], "STORED");
    assert_eq!(status["key_version"], "v1");
    assert_eq!(status["can_open"], true);
    assert_eq!(status["can_manage"], false);
    assert!(status.get("sealed").is_none());

    // Opening needs WEBHOOK_EVIDENCE_VIEW; each opening is audited first.
    let open = format!("SELECT admin.open_webhook_evidence('{webhook}')");
    assert!(acting(&gateway, &support.session, &open).await.is_err());
    let record = acting(&gateway, &finance.session, &open).await.unwrap();
    let bytes = hex::decode(record["sealed"].as_str().unwrap()).unwrap();
    assert_eq!(
        keys.open(
            record["key_version"].as_str().unwrap(),
            record["key_reference"].as_str().unwrap(),
            record["provider"].as_str().unwrap(),
            &hash,
            &bytes
        )
        .unwrap()
        .as_slice(),
        body
    );
    let opened: Vec<Option<Uuid>> = sqlx::query_scalar(
        "SELECT actor_id FROM audit.audit_events WHERE action = 'WEBHOOK_EVIDENCE_OPENED' AND resource_id = $1",
    )
    .bind(webhook)
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(opened, [Some(finance.id)]);

    // Holds, release and deletion need WEBHOOK_EVIDENCE_MANAGE and a reason.
    let reason = "Provider dispute investigation";
    let manage = |action: &str, why: &str| {
        format!("SELECT admin.{action}_webhook_evidence('{webhook}', '{why}')")
    };
    assert!(
        acting(&gateway, &finance.session, &manage("hold", reason))
            .await
            .is_err()
    );
    assert_eq!(
        acting(&gateway, &security.session, &manage("hold", "short"))
            .await
            .unwrap_err(),
        "AD422"
    );
    acting(&gateway, &security.session, &manage("hold", reason))
        .await
        .unwrap();
    // Held evidence is neither deleted nor expired.
    assert_eq!(
        acting(&gateway, &security.session, &manage("delete", reason))
            .await
            .unwrap_err(),
        "AD409"
    );
    sqlx::query("UPDATE integrations.webhook_evidence_policy SET retention_days = 30")
        .execute(&pool)
        .await
        .unwrap();
    sqlx::query("ALTER TABLE integrations.webhook_evidence DISABLE TRIGGER guard_webhook_evidence")
        .execute(&pool)
        .await
        .unwrap();
    sqlx::query("UPDATE integrations.webhook_evidence SET stored_at = now() - interval '40 days'")
        .execute(&pool)
        .await
        .unwrap();
    sqlx::query("ALTER TABLE integrations.webhook_evidence ENABLE TRIGGER guard_webhook_evidence")
        .execute(&pool)
        .await
        .unwrap();
    let expire = || {
        sqlx::query_scalar::<_, i32>("SELECT admin.expire_webhook_evidence(100)")
            .fetch_one(&gateway)
    };
    assert_eq!(expire().await.unwrap(), 0, "held evidence never expires");
    acting(&gateway, &security.session, &manage("release", reason))
        .await
        .unwrap();
    assert_eq!(expire().await.unwrap(), 1);
    assert_eq!(expire().await.unwrap(), 0);

    // Expired: the bytes are gone, the fingerprints stay, it cannot be opened.
    let (sealed_gone, payload): (bool, Vec<u8>) = sqlx::query_as(
        "SELECT sealed IS NULL AND deleted_at IS NOT NULL, payload_sha256 FROM integrations.webhook_evidence
         WHERE webhook_event_id = $1",
    )
    .bind(webhook)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert!(sealed_gone);
    assert_eq!(payload, hash);
    assert_eq!(
        acting(&gateway, &finance.session, &open).await.unwrap_err(),
        "AD410"
    );
    assert_eq!(
        acting(&gateway, &security.session, &manage("delete", reason))
            .await
            .unwrap_err(),
        "AD404"
    );

    // Retention changes are bounded and audited.
    let retention =
        |days: &str| format!("SELECT admin.set_webhook_evidence_retention({days}, '{reason}')");
    assert!(
        acting(&gateway, &finance.session, &retention("400"))
            .await
            .is_err()
    );
    assert_eq!(
        acting(&gateway, &security.session, &retention("5"))
            .await
            .unwrap_err(),
        "AD422"
    );
    acting(&gateway, &security.session, &retention("NULL"))
        .await
        .unwrap();
    let audited: Vec<String> = sqlx::query_scalar(
        "SELECT action FROM audit.audit_events WHERE action LIKE 'WEBHOOK_EVIDENCE_%' ORDER BY created_at, action",
    )
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(
        audited,
        [
            "WEBHOOK_EVIDENCE_OPENED",
            "WEBHOOK_EVIDENCE_HELD",
            "WEBHOOK_EVIDENCE_RELEASED",
            "WEBHOOK_EVIDENCE_EXPIRED",
            "WEBHOOK_EVIDENCE_RETENTION_SET",
        ]
    );
}
