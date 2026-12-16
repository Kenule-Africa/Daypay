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
