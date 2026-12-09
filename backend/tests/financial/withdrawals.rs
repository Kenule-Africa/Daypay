//! Phase 10 withdrawals against the production migrations, role and grant
//! scripts and the stablecoin registry script: the customer API runs as
//! deypay_app, the executor as deypay_withdrawal_executor, the chain verifier
//! as deypay_withdrawal_verifier, and operators through logins bound in
//! ledger.operator_logins. The provider and the chain are test doubles that
//! exercise the real orchestration and database rules; nothing here contacts
//! OnSwitch or a node.
use deypay_finops::withdrawals::postgres::{
    PgWithdrawalExecution, PgWithdrawalVerification, PgWithdrawals,
};
use deypay_finops::withdrawals::service::*;
use deypay_providers::contracts::operations::{Delivery, ProviderError, ProviderErrorKind};
use deypay_shared::database::MIGRATOR;
use sqlx::PgPool;
use sqlx::postgres::PgPoolOptions;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use uuid::Uuid;

const SCRIPTS: [&str; 15] = [
    include_str!("../../../infrastructure/postgres/ledger-roles.psql"),
    include_str!("../../../infrastructure/postgres/wallet-roles.psql"),
    include_str!("../../../infrastructure/postgres/payments-roles.psql"),
    include_str!("../../../infrastructure/postgres/provider-roles.psql"),
    include_str!("../../../infrastructure/postgres/deposit-roles.psql"),
    include_str!("../../../infrastructure/postgres/custody-roles.psql"),
    include_str!("../../../infrastructure/postgres/withdrawal-roles.psql"),
    include_str!("../../../infrastructure/postgres/ledger-grants.psql"),
    include_str!("../../../infrastructure/postgres/wallet-grants.psql"),
    include_str!("../../../infrastructure/postgres/payments-grants.psql"),
    include_str!("../../../infrastructure/postgres/provider-grants.psql"),
    include_str!("../../../infrastructure/postgres/deposit-grants.psql"),
    include_str!("../../../infrastructure/postgres/custody-grants.psql"),
    include_str!("../../../infrastructure/postgres/withdrawal-grants.psql"),
    include_str!("../../../infrastructure/postgres/stablecoin-registry.psql"),
];
/// Distinct confirmation tokens across the tests of this binary.
static TOKENS: AtomicU64 = AtomicU64::new(0x7000_0000);
const MAKER: &str = "deypay_test_withdrawal_maker";
const CHECKER: &str = "deypay_test_withdrawal_checker";
const RECIPIENT: &str = "0x2C7536E3605D9C16a7a3D7b1898e529396a65c23";
const RECIPIENT_CANONICAL: &str = "0x2c7536e3605d9c16a7a3d7b1898e529396a65c23";
const POLYGON_USDC: &str = "0x3c499c542cef5e3811e1192ce70d8cc03d5c3359";

fn acting_as(pool: &PgPool, role: &'static str) -> PgPool {
    PgPoolOptions::new()
        .max_connections(8)
        .after_connect(move |conn, _| {
            Box::pin(async move {
                sqlx::query(&format!("SET ROLE {role}"))
                    .execute(conn)
                    .await?;
                Ok(())
            })
        })
        .connect_lazy_with((*pool.connect_options()).clone())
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

async fn scalar<T>(pool: &PgPool, sql: &str) -> T
where
    T: Send + Unpin + for<'r> sqlx::Decode<'r, sqlx::Postgres> + sqlx::Type<sqlx::Postgres>,
{
    sqlx::query_scalar(sql).fetch_one(pool).await.unwrap()
}

/// The SQLSTATE of `sql` run as `role` (rolled back), or None when it succeeds.
async fn sqlstate_as(pool: &PgPool, role: &str, sql: &str) -> Option<String> {
    let mut tx = pool.begin().await.unwrap();
    let error = sqlx::raw_sql(&format!("SET LOCAL ROLE {role}; {sql}"))
        .execute(&mut *tx)
        .await
        .err();
    error.and_then(|e| {
        e.as_database_error()
            .and_then(|db| db.code())
            .map(|c| c.into_owned())
    })
}

fn units(value: u128) -> MinorUnits {
    MinorUnits::new(value).unwrap()
}

struct Customer {
    id: Uuid,
    session: String,
}

struct World {
    pool: PgPool,
    service: WithdrawalService<PgWithdrawals>,
    verifier: WithdrawalService<PgWithdrawals>,
    execution: PgWithdrawalExecution,
    verification: PgWithdrawalVerification,
    usdc: Uuid,
    maker: Uuid,
    checker: Uuid,
}

async fn setup(pool: PgPool) -> World {
    sqlx::raw_sql(SCRIPTS[0]).execute(&pool).await.unwrap();
    for login in [MAKER, CHECKER] {
        sqlx::raw_sql(&format!(
            "DO $$ BEGIN
                 CREATE ROLE {login} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
                     IN ROLE deypay_ledger_controller;
             EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL;
             END $$"
        ))
        .execute(&pool)
        .await
        .unwrap();
    }
    for script in &SCRIPTS[1..] {
        sqlx::raw_sql(script).execute(&pool).await.unwrap();
    }
    // Sandbox database, Polygon USDC enabled for deposits and withdrawals,
    // the ledger activations and the platform accounts withdrawals need.
    sqlx::raw_sql(
        "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox');
         UPDATE wallets.networks SET enabled = true, deposits_enabled = true, withdrawals_enabled = true
         WHERE code = 'polygon';
         UPDATE wallets.asset_networks m SET status = 'ENABLED', deposit_enabled = true, withdrawal_enabled = true
         FROM wallets.assets a, wallets.networks n
         WHERE a.id = m.asset_id AND n.id = m.network_id AND a.symbol = 'USDC' AND n.code = 'polygon';
         INSERT INTO ledger.capability_activations(capability, asset_id, approval_reference, max_operation_minor)
         SELECT c, a.id, 'TEST-FIXTURE', 1000000000000 FROM wallets.assets a,
             unnest(ARRAY['CUSTOMER_CREDIT','CUSTOMER_RESERVATION','CUSTOMER_TRANSFER']) c WHERE a.symbol = 'USDC';
         INSERT INTO ledger.accounts(chart_code, account_type, normal_balance, negative_allowed, asset_id,
             owner_type, instance_key)
         SELECT c.code, c.account_type, c.normal_balance, c.negative_allowed, a.id, 'PLATFORM', v.instance
         FROM ledger.chart_accounts c, wallets.assets a,
              (VALUES ('1100','onswitch.polygon'), ('1170','onswitch.polygon'), ('4100','primary'),
                      ('4110','primary'), ('5100','primary')) v(code, instance)
         WHERE c.code = v.code AND a.symbol = 'USDC';
         INSERT INTO integrations.provider_capabilities(provider_id, service, asset_id, network_id, environment,
             available, verification_level, evidence_reference)
         SELECT p.id, 'WALLET_TRANSFER', a.id, n.id, 'sandbox', true, 'DOCUMENTED', 'TEST-FIXTURE'
         FROM integrations.providers p, wallets.assets a, wallets.networks n
         WHERE p.provider_code = 'ONSWITCH' AND a.symbol = 'USDC' AND n.code = 'polygon';",
    )
    .execute(&pool)
    .await
    .unwrap();
    // The live catalog confirms the Polygon USDC mapping (the provider worker's job).
    let verdicts: Vec<(String, String)> = sqlx::query_as(
        "SELECT provider_asset_code, status FROM integrations.reconcile_provider_catalog('ONSWITCH', $1, $2)",
    )
    .bind(serde_json::json!([
        {"id": "polygon:usdc", "address": POLYGON_USDC, "decimals": 6, "chain_id": "137", "wallet_supported": true}
    ]))
    .bind(vec![7u8; 32])
    .fetch_all(&acting_as(&pool, "deypay_provider_worker"))
    .await
    .unwrap();
    assert!(verdicts.contains(&("polygon:usdc".to_owned(), "CATALOG_VERIFIED".to_owned())));
    // Two operators who may propose and approve withdrawal resolutions.
    let role: Uuid = scalar(
        &pool,
        "INSERT INTO audit.admin_roles(role_code, description) VALUES ('WITHDRAWAL_OPERATIONS', 'fixture') RETURNING id",
    )
    .await;
    sqlx::query(
        "INSERT INTO audit.role_permissions(role_id, permission_id)
         SELECT $1, id FROM audit.admin_permissions
         WHERE permission_code LIKE 'WITHDRAWAL_%' OR permission_code = 'RECONCILIATION_OPERATE'",
    )
    .bind(role)
    .execute(&pool)
    .await
    .unwrap();
    let mut operators = Vec::new();
    for (login, email) in [(MAKER, "maker@ops.test"), (CHECKER, "checker@ops.test")] {
        let user: Uuid = sqlx::query_scalar(
            "INSERT INTO identity.users(email, status, email_verified_at) VALUES ($1, 'CONTACT_VERIFIED', now())
             RETURNING id",
        )
        .bind(email)
        .fetch_one(&pool)
        .await
        .unwrap();
        sqlx::query("INSERT INTO audit.admin_assignments(user_id, role_id) VALUES ($1, $2)")
            .bind(user)
            .bind(role)
            .execute(&pool)
            .await
            .unwrap();
        sqlx::query(
            "INSERT INTO ledger.operator_logins(login_name, user_id, approval_reference) VALUES ($1, $2, 'TEST-FIXTURE')",
        )
        .bind(login)
        .bind(user)
        .execute(&pool)
        .await
        .unwrap();
        operators.push(user);
    }
    World {
        service: WithdrawalService::new(PgWithdrawals::new(acting_as(&pool, "deypay_app"))),
        verifier: WithdrawalService::new(PgWithdrawals::new(acting_as(&pool, "deypay_auth"))),
        execution: PgWithdrawalExecution::new(acting_as(&pool, "deypay_withdrawal_executor")),
        verification: PgWithdrawalVerification::new(acting_as(&pool, "deypay_withdrawal_verifier")),
        usdc: scalar(&pool, "SELECT id FROM wallets.assets WHERE symbol = 'USDC'").await,
        maker: operators[0],
        checker: operators[1],
        pool,
    }
}

impl World {
    /// Approved fee schedule (flat 0.05 + 0.1 %, fixed 0.20 network fee),
    /// limits and the Polygon USDC execution activation.
    async fn configure(&self) {
        sqlx::raw_sql(
            "INSERT INTO payments.fee_schedules(operation_type, asset_id, service_flat_minor, service_rate_bps,
                 network_fee_mode, network_fee_fixed_minor, approval_reference)
             SELECT 'WITHDRAWAL', id, 50000, 10, 'FIXED', 200000, 'TEST-FIXTURE' FROM wallets.assets WHERE symbol = 'USDC';
             INSERT INTO payments.withdrawal_limits(asset_id, scope, amount_minor, approval_reference)
             SELECT a.id, x.scope, x.amount, 'TEST-FIXTURE' FROM wallets.assets a,
                 (VALUES ('MINIMUM', 1000000), ('PER_TRANSACTION', 50000000), ('ROLLING_24_HOURS', 60000000),
                         ('ROLLING_30_DAYS', 500000000)) x(scope, amount)
             WHERE a.symbol = 'USDC';
             INSERT INTO payments.withdrawal_activations(asset_network_id, approval_reference, max_operation_minor)
             SELECT m.id, 'TEST-FIXTURE', 1000000000 FROM wallets.asset_networks m
             JOIN wallets.assets a ON a.id = m.asset_id JOIN wallets.networks n ON n.id = m.network_id
             WHERE a.symbol = 'USDC' AND n.code = 'polygon';",
        )
        .execute(&self.pool)
        .await
        .unwrap();
    }

    /// A KYC-approved customer with a live session, funded with `funds`
    /// USDC minor units, and (when `custodial`) a created OnSwitch wallet.
    async fn customer(&self, tag: u8, funds: u128, custodial: bool) -> Customer {
        let id = Uuid::from_u128(0x00C0_FFEE_0000 + u128::from(tag));
        let session = format!("{tag:02x}").repeat(32);
        sqlx::query(
            "INSERT INTO identity.users(id, email, email_verified_at, status) VALUES ($1, $2, now(), 'KYC_APPROVED')",
        )
        .bind(id)
        .bind(format!("customer-{tag}@withdrawals.test"))
        .execute(&self.pool)
        .await
        .unwrap();
        sqlx::query(
            "INSERT INTO identity.sessions(user_id, token_hash, expires_at, absolute_expires_at)
             VALUES ($1, $2, now() + interval '1 hour', now() + interval '1 day')",
        )
        .bind(id)
        .bind(&session)
        .execute(&self.pool)
        .await
        .unwrap();
        sqlx::query("SELECT wallets.initialize_customer_wallets($1)")
            .bind(id)
            .execute(&self.pool)
            .await
            .unwrap();
        if funds > 0 {
            sqlx::query(
                "SELECT * FROM ledger.post_journal('TEST_FUNDING', $1, 'TEST_FUNDING', NULL,
                     ARRAY[(SELECT a.id FROM ledger.accounts a WHERE a.chart_code = '1100'
                              AND a.instance_key = 'onswitch.polygon'),
                           (SELECT c.available_account_id FROM ledger.customer_accounts($2, $3) c)],
                     ARRAY[$3, $3], ARRAY['DEBIT','CREDIT'], ARRAY[$4, $4], 'fixture', 'SYSTEM', NULL, NULL)",
            )
            .bind(format!("funding-{tag}"))
            .bind(id)
            .bind(self.usdc)
            .bind(funds.to_string())
            .execute(&self.pool)
            .await
            .unwrap();
        }
        if custodial {
            let lease = Uuid::from_u128(0x1EA5E + u128::from(tag));
            sqlx::query(
                "INSERT INTO custody.provider_wallets(provider_id, environment, customer_id, wallet_reference)
                 SELECT p.id, 'sandbox', $1, 'deypay-wal-' || gen_random_uuid() FROM integrations.providers p
                 WHERE p.provider_code = 'ONSWITCH'",
            )
            .bind(id)
            .execute(&self.pool)
            .await
            .unwrap();
            sqlx::query(
                "UPDATE custody.provider_wallets SET status = 'SUBMITTING', lease_token = $2,
                     locked_until = now() + interval '1 minute', attempt_count = 1, dispatched_at = now()
                 WHERE customer_id = $1",
            )
            .bind(id)
            .bind(lease)
            .execute(&self.pool)
            .await
            .unwrap();
            sqlx::query(
                "SELECT custody.record_provider_wallet(pw.id, $2, $3, $4, $5) FROM custody.provider_wallets pw
                 WHERE pw.customer_id = $1",
            )
            .bind(id)
            .bind(lease)
            .bind(format!("{:024x}", 0x68d4_0000_u128 + u128::from(tag)))
            .bind(serde_json::json!({"POLYGON": format!("0x{:040x}", 0x000A_11CE_u128 * 1000 + u128::from(tag))}))
            .bind(vec![tag; 32])
            .execute(&self.pool)
            .await
            .unwrap();
        }
        Customer { id, session }
    }

    async fn balance(&self, customer: Uuid) -> (String, String) {
        sqlx::query_as(
            "SELECT available_minor, reserved_minor FROM ledger.customer_balance($1, $2)",
        )
        .bind(customer)
        .bind(self.usdc)
        .fetch_one(&self.pool)
        .await
        .unwrap()
    }

    async fn platform(&self, chart: &str) -> String {
        sqlx::query_scalar(
            "SELECT coalesce(b.balance_minor, 0)::text FROM ledger.accounts a
             LEFT JOIN ledger.balances b ON b.account_id = a.id
             WHERE a.owner_type = 'PLATFORM' AND a.chart_code = $1",
        )
        .bind(chart)
        .fetch_one(&self.pool)
        .await
        .unwrap()
    }

    /// Quote, confirm and submit `amount` to the fixed recipient.
    async fn accepted(
        &self,
        customer: &Customer,
        amount: &str,
        key: &str,
    ) -> Result<Withdrawal, WithdrawalError> {
        let quote = self
            .service
            .quote(
                customer.id,
                &customer.session,
                "USDC",
                "polygon",
                RECIPIENT,
                amount,
            )
            .await?;
        let token = format!("{:064x}", TOKENS.fetch_add(1, Ordering::SeqCst));
        let proof = self
            .verifier
            .confirm(customer.id, &customer.session, quote.challenge, token)
            .await?;
        self.service
            .submit(customer.id, &customer.session, key, &proof.token, quote.id)
            .await
            .map(|accepted| accepted.withdrawal)
    }

    async fn status(&self, withdrawal: Uuid) -> (String, Option<String>) {
        sqlx::query_as("SELECT status, status_reason FROM payments.withdrawals WHERE id = $1")
            .bind(withdrawal)
            .fetch_one(&self.pool)
            .await
            .unwrap()
    }

    async fn violations(&self) -> i64 {
        scalar(
            &self.pool,
            "SELECT count(*) FROM ledger.integrity_violations()",
        )
        .await
    }
}

/// One scripted history page: its entries and whether more follow, or
/// `None` when the provider fails that page.
type HistoryPage = Option<(Vec<ProviderTransfer>, bool)>;

/// The provider: OnSwitch's documented answers, scripted per test.
#[derive(Default)]
struct Provider {
    balance: Mutex<Option<String>>,
    transfer: Mutex<Option<Result<ProviderTransfer, ProviderError>>>,
    lookup: Mutex<Option<Option<ProviderTransfer>>>,
    history: Mutex<Vec<ProviderTransfer>>,
    /// Paged history by page number (`None`: the provider fails that page).
    /// When empty, page 1 is `history` and there are no more pages.
    pages: Mutex<std::collections::HashMap<u32, HistoryPage>>,
    /// Every history page asked for, in order.
    asked: std::sync::Arc<Mutex<Vec<u32>>>,
    sent: Mutex<u32>,
}

impl TransferProvider for Provider {
    async fn balance(&self, _: &str) -> Result<Vec<(String, String)>, ProviderError> {
        match self.balance.lock().unwrap().clone() {
            Some(amount) => Ok(vec![("polygon:usdc".into(), amount)]),
            None => Err(ProviderError::new(
                ProviderErrorKind::Unavailable,
                Delivery::Answered,
            )),
        }
    }

    async fn transfer(
        &self,
        _: &str,
        _: &str,
        _: &str,
        _: &str,
    ) -> Result<Evidenced<ProviderTransfer>, ProviderError> {
        *self.sent.lock().unwrap() += 1;
        let answer = self
            .transfer
            .lock()
            .unwrap()
            .clone()
            .unwrap_or(Err(ProviderError::new(
                ProviderErrorKind::Timeout,
                Delivery::Uncertain,
            )));
        answer.map(|value| Evidenced {
            value,
            sha256: [1; 32],
        })
    }

    async fn lookup(
        &self,
        _: &str,
        _: &str,
    ) -> Result<Evidenced<Option<ProviderTransfer>>, ProviderError> {
        let value = self.lookup.lock().unwrap().clone().unwrap_or(None);
        Ok(Evidenced {
            value,
            sha256: [2; 32],
        })
    }

    async fn history(
        &self,
        _: &str,
        page: u32,
    ) -> Result<Evidenced<(Vec<ProviderTransfer>, bool)>, ProviderError> {
        self.asked.lock().unwrap().push(page);
        let pages = self.pages.lock().unwrap();
        let value = if pages.is_empty() {
            let history = if page == 1 {
                self.history.lock().unwrap().clone()
            } else {
                Vec::new()
            };
            (history, false)
        } else {
            match pages.get(&page).cloned() {
                Some(Some(answer)) => answer,
                Some(None) => {
                    return Err(ProviderError::new(
                        ProviderErrorKind::RateLimited,
                        Delivery::Answered,
                    ));
                }
                None => (Vec::new(), false),
            }
        };
        Ok(Evidenced {
            value,
            sha256: [3; 32],
        })
    }

    async fn fee_estimate(
        &self,
        _: &str,
        _: &str,
        _: &str,
    ) -> Result<Evidenced<String>, ProviderError> {
        Ok(Evidenced {
            value: "0.181067".into(),
            sha256: [4; 32],
        })
    }
}

fn reference(n: u128) -> String {
    Uuid::from_u128(n).to_string()
}

fn hash(n: u8) -> String {
    format!("0x{}", format!("{n:02x}").repeat(32))
}

fn sent(n: u128, status: &str, tx: Option<String>) -> ProviderTransfer {
    ProviderTransfer {
        reference: Some(reference(n)),
        kind: Some("transfer".into()),
        status: Some(status.into()),
        asset: Some("polygon:usdc".into()),
        amount: Some("10".into()),
        receiver: Some(RECIPIENT_CANONICAL.into()),
        transaction_hash: tx,
        fee: vec![("polygon:usdc".into(), "0.181067".into())],
        ..ProviderTransfer::default()
    }
}

/// The chain: one receipt and the custodial wallet's token balance in base
/// units, scripted per test.
struct Chain(Mutex<ChainReport>, &'static str);

/// Holdings after one settled 10 USDC withdrawal from a 100 USDC wallet
/// (100 − 10 − 0.181067 network fee).
const SETTLED_HOLDINGS: &str = "89818933";

fn chain(report: ChainReport) -> Chain {
    Chain(Mutex::new(report), SETTLED_HOLDINGS)
}

impl ChainTransferSource for Chain {
    fn serves(&self, network: &str) -> bool {
        network == "polygon"
    }

    async fn inspect(&self, _: &VerificationTarget) -> Result<ChainEvidence, SourceError> {
        Ok(ChainEvidence {
            report: self.0.lock().unwrap().clone(),
            evidence_reference: "rpc:polygon:receipt:test".into(),
            sha256: [5; 32],
            observed_at: 1_800_000_000,
        })
    }
}

impl BalanceSource for Chain {
    fn serves_balances(&self, network: &str) -> bool {
        network == "polygon"
    }

    async fn token_balance(&self, _: &BalanceTarget) -> Result<BalanceEvidence, SourceError> {
        Ok(BalanceEvidence {
            base_units: self.1.into(),
            block_reference: "70000001".into(),
            evidence_reference: "rpc:polygon:balanceOf:test".into(),
            sha256: [6; 32],
            observed_at: 1_800_000_000,
        })
    }
}

fn final_transfer(amount: &str) -> ChainReport {
    ChainReport::Included {
        transfers: vec![ChainTransfer {
            transfer_index: "log:7".into(),
            token_contract: POLYGON_USDC.into(),
            recipient: RECIPIENT_CANONICAL.into(),
            memo: None,
            amount_base_units: amount.into(),
            block_reference: "70000000".into(),
            confirmations: None,
            finalized: true,
        }],
        transaction_final: true,
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn quotes_fail_closed_until_every_approval_exists(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer(1, 100_000_000, true).await;
    let quote = |recipient: &'static str, amount: &'static str| {
        let world = &world;
        let alice = &alice;
        async move {
            world
                .service
                .quote(
                    alice.id,
                    &alice.session,
                    "USDC",
                    "polygon",
                    recipient,
                    amount,
                )
                .await
                .err()
        }
    };
    // Nothing configured: no execution activation.
    assert_eq!(
        quote(RECIPIENT, "10").await,
        Some(WithdrawalError::NotEnabled)
    );
    sqlx::raw_sql(
        "INSERT INTO payments.withdrawal_activations(asset_network_id, approval_reference, max_operation_minor)
         SELECT m.id, 'TEST-FIXTURE', 1000000000 FROM wallets.asset_networks m
         JOIN wallets.assets a ON a.id = m.asset_id JOIN wallets.networks n ON n.id = m.network_id
         WHERE a.symbol = 'USDC' AND n.code = 'polygon'",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        quote(RECIPIENT, "10").await,
        Some(WithdrawalError::FeesNotConfigured)
    );
    sqlx::raw_sql(
        "INSERT INTO payments.fee_schedules(operation_type, asset_id, network_fee_mode, network_fee_buffer_bps,
             approval_reference)
         SELECT 'WITHDRAWAL', id, 'PROVIDER_ESTIMATE', 1000, 'TEST-FIXTURE' FROM wallets.assets WHERE symbol = 'USDC'",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    // The provider estimate is required and must be fresh.
    assert_eq!(
        quote(RECIPIENT, "10").await,
        Some(WithdrawalError::NetworkFeeUnavailable)
    );
    let executor = WithdrawalExecutor::new(world.execution.clone(), Provider::default(), 60);
    let report = executor.run_once(10).await.unwrap();
    assert_eq!(report.estimates, 1);
    assert_eq!(
        quote(RECIPIENT, "10").await,
        Some(WithdrawalError::LimitsNotConfigured)
    );
    sqlx::raw_sql(
        "INSERT INTO payments.withdrawal_limits(asset_id, scope, amount_minor, approval_reference)
         SELECT a.id, x.scope, x.amount, 'TEST-FIXTURE' FROM wallets.assets a,
             (VALUES ('MINIMUM', 1000000), ('PER_TRANSACTION', 50000000), ('ROLLING_24_HOURS', 60000000),
                     ('ROLLING_30_DAYS', 500000000)) x(scope, amount)
         WHERE a.symbol = 'USDC'",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    // The estimate (0.181067 USD) at par plus the 10 % buffer, rounded up.
    let quoted = world
        .service
        .quote(alice.id, &alice.session, "USDC", "polygon", RECIPIENT, "10")
        .await
        .unwrap();
    assert_eq!(quoted.network_fee, units(199_174));
    assert_eq!(quoted.service_fee, units(0));
    assert_eq!(quoted.recipient, RECIPIENT_CANONICAL);
    assert_eq!(quoted.total, units(10_199_174));
    // Recipient, amount, route and limit rules.
    assert_eq!(
        quote("0xnot-an-address", "10").await,
        Some(WithdrawalError::InvalidRecipient)
    );
    assert_eq!(
        quote("0x3c499c542cef5e3811e1192ce70d8cc03d5c3359", "10").await,
        Some(WithdrawalError::InvalidRecipient)
    );
    let own: String = scalar(
        &world.pool,
        &format!(
            "SELECT addresses->>'POLYGON' FROM custody.provider_wallets WHERE customer_id = '{}'",
            alice.id
        ),
    )
    .await;
    let own: &'static str = Box::leak(own.into_boxed_str());
    assert_eq!(
        quote(own, "10").await,
        Some(WithdrawalError::InternalRecipient)
    );
    assert_eq!(
        quote(RECIPIENT, "0.5").await,
        Some(WithdrawalError::BelowMinimum)
    );
    assert_eq!(
        quote(RECIPIENT, "51").await,
        Some(WithdrawalError::LimitExceeded)
    );
    assert_eq!(
        quote(RECIPIENT, "10.0000001").await,
        Some(WithdrawalError::InvalidAmount)
    );
    assert_eq!(
        world
            .service
            .quote(alice.id, &alice.session, "USDC", "solana", RECIPIENT, "10")
            .await
            .err(),
        Some(WithdrawalError::UnsupportedRoute)
    );
    // Without a custodial wallet, and without funds.
    let bob = world.customer(2, 0, false).await;
    assert_eq!(
        world
            .service
            .quote(bob.id, &bob.session, "USDC", "polygon", RECIPIENT, "10")
            .await
            .err(),
        Some(WithdrawalError::NoCustodialWallet)
    );
    let carol = world.customer(3, 1_000_000, true).await;
    assert_eq!(
        world
            .service
            .quote(carol.id, &carol.session, "USDC", "polygon", RECIPIENT, "10")
            .await
            .err(),
        Some(WithdrawalError::InsufficientFunds)
    );
    // A stale estimate is never used.
    sqlx::raw_sql("ALTER TABLE payments.network_fee_estimates DISABLE TRIGGER immutable_network_fee_estimates;
                   UPDATE payments.network_fee_estimates SET observed_at = now() - interval '11 minutes';
                   ALTER TABLE payments.network_fee_estimates ENABLE TRIGGER immutable_network_fee_estimates;")
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(
        quote(RECIPIENT, "10").await,
        Some(WithdrawalError::NetworkFeeUnavailable)
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_withdrawal_settles_once_on_final_chain_evidence_and_books_its_fees(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 100_000_000, true).await;
    let accepted = world
        .accepted(&alice, "10", "withdrawal-key-001")
        .await
        .unwrap();
    assert_eq!(
        (accepted.stage.as_str(), accepted.cancellable),
        ("pending", true)
    );
    assert_eq!(accepted.total, units(10_260_000));
    assert_eq!(
        world.balance(alice.id).await,
        ("89740000".into(), "10260000".into())
    );

    // The executor: an unknown provider balance means no submission.
    let provider = Provider::default();
    let executor = WithdrawalExecutor::new(world.execution.clone(), provider, 60);
    let report = executor.run_once(10).await.unwrap();
    assert_eq!((report.submitted, report.waiting), (0, 1));
    assert_eq!(
        world.status(accepted.id).await.1.as_deref(),
        Some("PROVIDER_BALANCE_UNKNOWN")
    );

    let provider = Provider::default();
    *provider.balance.lock().unwrap() = Some("10.2".into());
    *provider.transfer.lock().unwrap() = Some(Ok(sent(77, "processing", None)));
    *provider.lookup.lock().unwrap() = Some(Some(sent(77, "successful", Some(hash(0xab)))));
    let executor = WithdrawalExecutor::new(world.execution.clone(), provider, 60);
    sqlx::query("UPDATE payments.withdrawals SET next_check_at = now() WHERE id = $1")
        .bind(accepted.id)
        .execute(&world.pool)
        .await
        .unwrap();
    let report = executor.run_once(10).await.unwrap();
    assert_eq!(report.submitted, 1);
    assert_eq!(world.status(accepted.id).await.0, "SUBMITTED");
    // The lookup by the provider's reference: successful with a hash.
    sqlx::query("UPDATE payments.withdrawals SET next_check_at = now() WHERE id = $1")
        .bind(accepted.id)
        .execute(&world.pool)
        .await
        .unwrap();
    executor.run_once(10).await.unwrap();
    assert_eq!(world.status(accepted.id).await.0, "CONFIRMING");

    // A transfer not yet final waits; a final, exact transfer settles.
    let pending = chain(ChainReport::Included {
        transfers: vec![],
        transaction_final: false,
    });
    let verifier = WithdrawalVerifier::new(world.verification.clone(), vec![pending]);
    let report = verifier.run_once(10).await.unwrap();
    assert_eq!((report.settled, report.balances), (0, 1));
    assert_eq!(world.status(accepted.id).await.0, "CONFIRMING");
    sqlx::query("UPDATE payments.withdrawals SET next_check_at = now() WHERE id = $1")
        .bind(accepted.id)
        .execute(&world.pool)
        .await
        .unwrap();
    let verifier = WithdrawalVerifier::new(
        world.verification.clone(),
        vec![chain(final_transfer("10000000"))],
    );
    let report = verifier.run_once(10).await.unwrap();
    assert_eq!(report.settled, 1);
    let done = world
        .service
        .withdrawal(alice.id, accepted.id)
        .await
        .unwrap();
    assert_eq!(done.stage, "completed");
    assert_eq!(done.transaction_hash.as_deref(), Some(hash(0xab).as_str()));

    // The customer paid the amount, the service fee and the actual network
    // cost (0.181067 of the 0.20 quoted maximum) once; the unused 0.018933
    // returned to them (DEC-031: cost recovery is never revenue). The service
    // fee is earned revenue whose tokens never left Alice's custodial wallet:
    // an uncollected DEYPAY asset (1170), apart from customer backing (1100,
    // exactly Alice's balance). Nothing reached a DEYPAY treasury.
    assert_eq!(
        world.balance(alice.id).await,
        ("89758933".into(), "0".into())
    );
    assert_eq!(world.platform("1100").await, "89758933");
    assert_eq!(world.platform("1170").await, "60000");
    assert_eq!(world.platform("4110").await, "60000");
    assert_eq!(world.platform("5100").await, "0");
    let charged: (Option<String>, Option<String>) = sqlx::query_as(
        "SELECT charged_network_fee_minor::text, actual_network_fee_minor::text FROM payments.withdrawals WHERE id = $1",
    )
    .bind(accepted.id)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(charged, (Some("181067".into()), Some("181067".into())));
    // The chain double's 89.818933 is backing plus uncollected fees.
    assert_eq!(world.violations().await, 0);
    let operation: String = scalar(
        &world.pool,
        &format!(
            "SELECT o.status FROM integrations.provider_operations o JOIN payments.withdrawals w
             ON w.provider_operation_id = o.id WHERE w.id = '{}'",
            accepted.id
        ),
    )
    .await;
    assert_eq!(operation, "CONFIRMED");
    // Repeated evidence changes nothing; the activity shows the withdrawal.
    let again = world
        .verification
        .record_chain_result(
            accepted.id,
            &ChainVerdict::Confirmed {
                transfer_index: "log:7".into(),
                block: "70000000".into(),
            },
            &ChainEvidence {
                report: final_transfer("10000000"),
                evidence_reference: "rpc:polygon:receipt:again".into(),
                sha256: [9; 32],
                observed_at: 1_800_000_100,
            },
        )
        .await
        .unwrap();
    assert_eq!(again, "COMPLETED");
    assert_eq!(world.platform("4110").await, "60000");
    let activity = world
        .service
        .activity(alice.id, None, 10, &deypay_finops::withdrawals::service::ActivityFilter::default())
        .await
        .unwrap();
    assert_eq!(activity.len(), 1);
    assert_eq!(
        (activity[0].kind.as_str(), activity[0].direction.as_str()),
        ("WITHDRAWAL", "OUT")
    );
    assert_eq!(activity[0].fee, units(241_067));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_confirmation_binds_one_quote_and_is_used_once(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 100_000_000, true).await;
    let quote = world
        .service
        .quote(alice.id, &alice.session, "USDC", "polygon", RECIPIENT, "10")
        .await
        .unwrap();
    let token = "1".repeat(64);
    // Submitting before confirming, or with another token, is refused.
    assert_eq!(
        world
            .service
            .submit(alice.id, &alice.session, "key-00000001", &token, quote.id)
            .await
            .err(),
        Some(WithdrawalError::AuthorizationInvalid)
    );
    let proof = world
        .verifier
        .confirm(alice.id, &alice.session, quote.challenge, token.clone())
        .await
        .unwrap();
    // A confirmation is completed once.
    assert_eq!(
        world
            .verifier
            .confirm(alice.id, &alice.session, quote.challenge, "2".repeat(64))
            .await
            .err(),
        Some(WithdrawalError::AuthorizationInvalid)
    );
    // Another customer or session cannot use it.
    let bob = world.customer(2, 100_000_000, true).await;
    assert!(
        world
            .service
            .submit(bob.id, &bob.session, "key-00000002", &proof.token, quote.id)
            .await
            .is_err()
    );
    let first = world
        .service
        .submit(
            alice.id,
            &alice.session,
            "key-00000001",
            &proof.token,
            quote.id,
        )
        .await
        .unwrap();
    assert!(!first.replayed);
    // The same request replays the same withdrawal; nothing is reserved twice.
    let replay = world
        .service
        .submit(
            alice.id,
            &alice.session,
            "key-00000001",
            &proof.token,
            quote.id,
        )
        .await
        .unwrap();
    assert!(replay.replayed);
    assert_eq!(replay.withdrawal.id, first.withdrawal.id);
    assert_eq!(
        world.balance(alice.id).await,
        ("89740000".into(), "10260000".into())
    );
    // The proof and the quote cannot be used again under another key.
    assert!(matches!(
        world
            .service
            .submit(
                alice.id,
                &alice.session,
                "key-00000003",
                &proof.token,
                quote.id
            )
            .await
            .err(),
        Some(WithdrawalError::QuoteExpired | WithdrawalError::AuthorizationInvalid)
    ));
    // A key reused for another quote is a conflict.
    let other = world
        .service
        .quote(alice.id, &alice.session, "USDC", "polygon", RECIPIENT, "5")
        .await
        .unwrap();
    let other_proof = world
        .verifier
        .confirm(alice.id, &alice.session, other.challenge, "3".repeat(64))
        .await
        .unwrap();
    assert_eq!(
        world
            .service
            .submit(
                alice.id,
                &alice.session,
                "key-00000001",
                &other_proof.token,
                other.id
            )
            .await
            .err(),
        Some(WithdrawalError::IdempotencyConflict)
    );
    // An expired quote is refused.
    sqlx::query("UPDATE payments.withdrawal_quotes SET expires_at = created_at + interval '1 microsecond' WHERE id = $1")
        .bind(other.id)
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(
        world
            .service
            .submit(
                alice.id,
                &alice.session,
                "key-00000004",
                &other_proof.token,
                other.id
            )
            .await
            .err(),
        Some(WithdrawalError::QuoteExpired)
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn concurrent_withdrawals_cannot_exceed_the_rolling_limit(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 200_000_000, true).await;
    // The 24-hour limit is 60: two 40s cannot both be accepted.
    let mut prepared = Vec::new();
    for n in 0..2u8 {
        let quote = world
            .service
            .quote(alice.id, &alice.session, "USDC", "polygon", RECIPIENT, "40")
            .await
            .unwrap();
        let proof = world
            .verifier
            .confirm(
                alice.id,
                &alice.session,
                quote.challenge,
                format!("{n:x}").repeat(64),
            )
            .await
            .unwrap();
        prepared.push((quote.id, proof.token));
    }
    let (a, b) = (&prepared[0], &prepared[1]);
    let (first, second) = tokio::join!(
        world
            .service
            .submit(alice.id, &alice.session, "parallel-key-1", &a.1, a.0),
        world
            .service
            .submit(alice.id, &alice.session, "parallel-key-2", &b.1, b.0),
    );
    let outcomes = [first.map(|_| ()), second.map(|_| ())];
    assert_eq!(
        outcomes.iter().filter(|o| o.is_ok()).count(),
        1,
        "{outcomes:?}"
    );
    assert!(outcomes.contains(&Err(WithdrawalError::LimitExceeded)));
    let (_, reserved) = world.balance(alice.id).await;
    // 40 + the 0.20 network fee + 0.05 flat and 0.1 % (0.04) service fee.
    assert_eq!(reserved, "40290000");
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn an_uncertain_submission_is_never_sent_again_and_is_reconciled(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 100_000_000, true).await;
    let withdrawal = world
        .accepted(&alice, "10", "uncertain-key-1")
        .await
        .unwrap();
    // The transfer times out: the outcome is unknown.
    let provider = Provider::default();
    *provider.balance.lock().unwrap() = Some("50".into());
    let executor = WithdrawalExecutor::new(world.execution.clone(), provider, 60);
    let report = executor.run_once(10).await.unwrap();
    assert_eq!(report.uncertain, 1);
    assert_eq!(
        world.status(withdrawal.id).await,
        (
            "PENDING_RECONCILIATION".into(),
            Some("SUBMISSION_UNCERTAIN".into())
        )
    );
    // A second pass reconciles from the wallet's history; it never transfers again.
    let provider = Provider::default();
    *provider.balance.lock().unwrap() = Some("50".into());
    let mut found = sent(99, "processing", None);
    found.kind = Some("send".into());
    found.receiver = Some(RECIPIENT.into());
    provider.history.lock().unwrap().push(found);
    let executor = WithdrawalExecutor::new(world.execution.clone(), provider, 60);
    sqlx::query("UPDATE payments.withdrawals SET next_check_at = now() WHERE id = $1")
        .bind(withdrawal.id)
        .execute(&world.pool)
        .await
        .unwrap();
    let report = executor.run_once(10).await.unwrap();
    assert_eq!(
        (report.reconciled, report.submitted, report.uncertain),
        (1, 0, 0)
    );
    let (status, _) = world.status(withdrawal.id).await;
    assert_eq!(status, "SUBMITTED");
    let linked: String = scalar(
        &world.pool,
        &format!(
            "SELECT provider_reference FROM payments.withdrawals WHERE id = '{}'",
            withdrawal.id
        ),
    )
    .await;
    assert_eq!(linked, reference(99));

    // Another uncertain submission with nothing in the history stays pending,
    // then goes to review after 30 minutes; never released automatically.
    let second = world
        .accepted(&alice, "5", "uncertain-key-2")
        .await
        .unwrap();
    let provider = Provider::default();
    *provider.balance.lock().unwrap() = Some("50".into());
    let executor = WithdrawalExecutor::new(world.execution.clone(), provider, 60);
    executor.run_once(10).await.unwrap();
    let reconcile = |id: Uuid| {
        let world = &world;
        async move {
            world
                .execution
                .record_reconciliation(id, &[], [8; 32])
                .await
                .unwrap()
        }
    };
    assert_eq!(reconcile(second.id).await, "PENDING_RECONCILIATION");
    sqlx::query("UPDATE payments.withdrawals SET submitted_at = now() - interval '31 minutes' WHERE id = $1")
        .bind(second.id)
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(reconcile(second.id).await, "UNDER_REVIEW");
    let (_, reserved) = world.balance(alice.id).await;
    // 10.26 for the first, 5 + 0.20 + 0.055 for the second.
    assert_eq!(reserved, "15515000");
    // Nothing can submit it again.
    let decision = world
        .execution
        .begin_submission(second.id, Some(units(50_000_000)), 60)
        .await
        .unwrap();
    assert_eq!(decision, SubmissionDecision::Done);

    // Two operators establish non-execution with recorded evidence.
    let maker = session_as(&world.pool, MAKER);
    let checker = session_as(&world.pool, CHECKER);
    let resolution: Uuid = sqlx::query_scalar(
        "SELECT withdrawals.request_resolution($1, 'NOT_EXECUTED', NULL, 'onswitch-support:case-1', $2, 'provider confirmed', $3)",
    )
    .bind(second.id)
    .bind(vec![4u8; 32])
    .bind(world.maker)
    .fetch_one(&maker)
    .await
    .unwrap();
    let own = sqlx::query("SELECT withdrawals.decide_resolution($1, true, $2)")
        .bind(resolution)
        .bind(world.maker)
        .execute(&maker)
        .await
        .unwrap_err();
    assert_eq!(
        own.as_database_error().and_then(|e| e.code()).as_deref(),
        Some("LE016")
    );
    let decided: String = sqlx::query_scalar("SELECT withdrawals.decide_resolution($1, true, $2)")
        .bind(resolution)
        .bind(world.checker)
        .fetch_one(&checker)
        .await
        .unwrap();
    assert_eq!(decided, "NOT_EXECUTED");
    assert_eq!(world.status(second.id).await.0, "FAILED");
    let (_, reserved) = world.balance(alice.id).await;
    assert_eq!(reserved, "10260000");
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn failures_release_only_when_nothing_moved(pool: PgPool) {
    // No transfer in this test reaches the chain double's wallet balance:
    // it still holds the 100 USDC it was funded with, so no shortfall opens.
    const UNMOVED_HOLDINGS: &str = "100000000";
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 100_000_000, true).await;
    let start = |key: &'static str| {
        let world = &world;
        let alice = &alice;
        async move {
            let withdrawal = world.accepted(alice, "10", key).await.unwrap();
            let decision = world
                .execution
                .begin_submission(withdrawal.id, Some(units(100_000_000)), 60)
                .await
                .unwrap();
            let SubmissionDecision::Submit { lease } = decision else {
                panic!("{decision:?}");
            };
            (withdrawal.id, lease)
        }
    };
    let accept = |id: Uuid, lease: Uuid, n: u128| {
        let world = &world;
        async move {
            world
                .execution
                .record_submission(
                    id,
                    lease,
                    &SubmissionResult::Accepted {
                        reference: reference(n),
                        status: Some("processing".into()),
                        transaction_hash: None,
                        explorer_url: None,
                    },
                    [1; 32],
                )
                .await
                .unwrap()
        }
    };
    // Failed without a transaction: released.
    let (first, lease) = start("failure-key-1").await;
    assert_eq!(accept(first, lease, 1).await, "ACCEPTED");
    let failed = status_result(Some(&sent(1, "failed", None)));
    assert_eq!(
        world
            .execution
            .record_status(first, &failed, [2; 32])
            .await
            .unwrap(),
        "FAILED"
    );
    assert_eq!(
        world.balance(alice.id).await,
        ("100000000".into(), "0".into())
    );

    // Failed with a transaction: the chain decides; a failed transaction releases.
    let (second, lease) = start("failure-key-2").await;
    accept(second, lease, 2).await;
    let failed = status_result(Some(&sent(2, "failed", Some(hash(0x02)))));
    assert_eq!(
        world
            .execution
            .record_status(second, &failed, [2; 32])
            .await
            .unwrap(),
        "CONFIRMING"
    );
    let verifier = WithdrawalVerifier::new(
        world.verification.clone(),
        vec![Chain(Mutex::new(ChainReport::Failed), UNMOVED_HOLDINGS)],
    );
    verifier.run_once(10).await.unwrap();
    assert_eq!(
        world.status(second).await,
        ("FAILED".into(), Some("CHAIN_TRANSACTION_FAILED".into()))
    );

    // The provider says it failed but the chain shows the transfer: never
    // settled nor released, held for review.
    let (third, lease) = start("failure-key-3").await;
    accept(third, lease, 3).await;
    let failed = status_result(Some(&sent(3, "failed", Some(hash(0x03)))));
    world
        .execution
        .record_status(third, &failed, [2; 32])
        .await
        .unwrap();
    let verifier = WithdrawalVerifier::new(
        world.verification.clone(),
        vec![Chain(
            Mutex::new(final_transfer("10000000")),
            UNMOVED_HOLDINGS,
        )],
    );
    verifier.run_once(10).await.unwrap();
    assert_eq!(
        world.status(third).await,
        (
            "UNDER_REVIEW".into(),
            Some("PROVIDER_CHAIN_CONTRADICTION".into())
        )
    );

    // A successful report whose chain transfer has another amount is held too.
    let (fourth, lease) = start("failure-key-4").await;
    accept(fourth, lease, 4).await;
    let succeeded = status_result(Some(&sent(4, "successful", Some(hash(0x04)))));
    world
        .execution
        .record_status(fourth, &succeeded, [2; 32])
        .await
        .unwrap();
    let verifier = WithdrawalVerifier::new(
        world.verification.clone(),
        vec![Chain(
            Mutex::new(final_transfer("9999999")),
            UNMOVED_HOLDINGS,
        )],
    );
    verifier.run_once(10).await.unwrap();
    assert_eq!(
        world.status(fourth).await,
        (
            "UNDER_REVIEW".into(),
            Some("CHAIN_TRANSFER_MISMATCH".into())
        )
    );
    // Only the two released withdrawals returned their funds.
    assert_eq!(world.balance(alice.id).await.1, "20520000");
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn cancellation_holds_and_freezes_act_before_submission_only(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 100_000_000, true).await;
    let cancelled = world
        .accepted(&alice, "10", "cancel-key-0001")
        .await
        .unwrap();
    let after = world
        .service
        .cancel(alice.id, &alice.session, cancelled.id)
        .await
        .unwrap();
    assert_eq!(after.stage, "cancelled");
    assert_eq!(
        world.balance(alice.id).await,
        ("100000000".into(), "0".into())
    );

    // Once claimed for submission it can no longer be cancelled.
    let claimed = world
        .accepted(&alice, "10", "cancel-key-0002")
        .await
        .unwrap();
    assert!(matches!(
        world
            .execution
            .begin_submission(claimed.id, Some(units(50_000_000)), 60)
            .await
            .unwrap(),
        SubmissionDecision::Submit { .. }
    ));
    assert_eq!(
        world
            .service
            .cancel(alice.id, &alice.session, claimed.id)
            .await
            .err(),
        Some(WithdrawalError::NotCancellable)
    );

    // A custody freeze makes a reserved withdrawal wait; a restriction placed
    // after acceptance holds it for review with the funds still reserved.
    let frozen = world
        .accepted(&alice, "10", "cancel-key-0003")
        .await
        .unwrap();
    sqlx::query("INSERT INTO custody.freezes(scope, customer_id, reason) VALUES ('CUSTOMER', $1, 'fixture')")
        .bind(alice.id)
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(
        world
            .execution
            .begin_submission(frozen.id, Some(units(50_000_000)), 60)
            .await
            .unwrap(),
        SubmissionDecision::Wait("CUSTODY_FREEZE".into())
    );
    sqlx::query(
        "INSERT INTO compliance.account_restrictions(user_id, restriction_type, reason_code, active)
         VALUES ($1, 'COMPLIANCE', 'FIXTURE', true)",
    )
    .bind(alice.id)
    .execute(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        world
            .execution
            .begin_submission(frozen.id, Some(units(50_000_000)), 60)
            .await
            .unwrap(),
        SubmissionDecision::Hold("ACCOUNT_RESTRICTED".into())
    );
    assert_eq!(world.status(frozen.id).await.0, "UNDER_REVIEW");
    // A restricted customer cannot quote either.
    assert_eq!(
        world
            .service
            .quote(alice.id, &alice.session, "USDC", "polygon", RECIPIENT, "10")
            .await
            .err(),
        Some(WithdrawalError::Restricted)
    );
}

/// An explicit transaction on a connection of its own, with its backend id.
async fn own_transaction(pool: &PgPool) -> (sqlx::Transaction<'static, sqlx::Postgres>, i32) {
    let mut tx = pool.begin().await.unwrap();
    let pid: i32 = sqlx::query_scalar("SELECT pg_backend_pid()")
        .fetch_one(&mut *tx)
        .await
        .unwrap();
    (tx, pid)
}

async fn wait_until_blocked(pool: &PgPool, waiting: i32, holder: i32) {
    for _ in 0..400 {
        let blocked: bool = sqlx::query_scalar("SELECT $2 = ANY (pg_blocking_pids($1))")
            .bind(waiting)
            .bind(holder)
            .fetch_one(pool)
            .await
            .unwrap();
        if blocked {
            return;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    panic!("backend {waiting} never waited for backend {holder}");
}

async fn restrict(conn: &mut sqlx::PgConnection, customer: Uuid) {
    sqlx::query(
        "INSERT INTO compliance.account_restrictions(user_id, restriction_type, reason_code, active)
         VALUES ($1, 'COMPLIANCE', 'GUARD_TEST', true)",
    )
    .bind(customer)
    .execute(conn)
    .await
    .unwrap();
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn spending_decisions_serialize_with_customer_restrictions(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 100_000_000, true).await;
    let bob = world.customer(2, 0, false).await;

    // A: the restriction commits first; the reservation waits for it, then refuses.
    let quote = world
        .service
        .quote(alice.id, &alice.session, "USDC", "polygon", RECIPIENT, "10")
        .await
        .unwrap();
    let proof = world
        .verifier
        .confirm(alice.id, &alice.session, quote.challenge, "a".repeat(64))
        .await
        .unwrap();
    let (mut writer, writer_pid) = own_transaction(&world.pool).await;
    restrict(&mut writer, alice.id).await;
    let (mut spender, spender_pid) = own_transaction(&world.pool).await;
    sqlx::query("SET LOCAL ROLE deypay_app")
        .execute(&mut *spender)
        .await
        .unwrap();
    let digest = proof_digest(&proof.token);
    let session = alice.session.clone();
    let customer = alice.id;
    let quote_id = quote.id;
    let waiting = tokio::spawn(async move {
        let result = sqlx::query(
            "SELECT * FROM withdrawals.submit_withdrawal($1, $2, 'guard-key-0001', $3, $4)",
        )
        .bind(customer)
        .bind(session)
        .bind(digest)
        .bind(quote_id)
        .fetch_all(&mut *spender)
        .await;
        let code = result.err().and_then(|e| {
            e.as_database_error()
                .and_then(|db| db.code())
                .map(|c| c.into_owned())
        });
        spender.rollback().await.unwrap();
        code
    });
    wait_until_blocked(&world.pool, spender_pid, writer_pid).await;
    writer.commit().await.unwrap();
    let refused = waiting.await.unwrap();
    assert!(
        matches!(refused.as_deref(), Some("WD008" | "LE009")),
        "{refused:?}"
    );
    assert_eq!(
        world.balance(alice.id).await,
        ("100000000".into(), "0".into())
    );
    sqlx::raw_sql(&format!(
        "UPDATE compliance.account_restrictions SET active = false, lifted_at = now() WHERE user_id = '{}'",
        alice.id
    ))
    .execute(&world.pool)
    .await
    .unwrap();

    // B: the reservation holds the guard first; the restriction waits until it commits.
    let quote = world
        .service
        .quote(alice.id, &alice.session, "USDC", "polygon", RECIPIENT, "10")
        .await
        .unwrap();
    let proof = world
        .verifier
        .confirm(alice.id, &alice.session, quote.challenge, "b".repeat(64))
        .await
        .unwrap();
    let (mut spender, spender_pid) = own_transaction(&world.pool).await;
    sqlx::query("SET LOCAL ROLE deypay_app")
        .execute(&mut *spender)
        .await
        .unwrap();
    sqlx::query("SELECT * FROM withdrawals.submit_withdrawal($1, $2, 'guard-key-0002', $3, $4)")
        .bind(alice.id)
        .bind(&alice.session)
        .bind(proof_digest(&proof.token))
        .bind(quote.id)
        .fetch_all(&mut *spender)
        .await
        .unwrap();
    let (writer, writer_pid) = own_transaction(&world.pool).await;
    let target = alice.id;
    let blocked = tokio::spawn(async move {
        let mut writer = writer;
        restrict(&mut writer, target).await;
        writer.commit().await.unwrap();
    });
    wait_until_blocked(&world.pool, writer_pid, spender_pid).await;
    spender.commit().await.unwrap();
    blocked.await.unwrap();
    assert_eq!(
        world.balance(alice.id).await,
        ("89740000".into(), "10260000".into())
    );

    // Internal transfers take both customers' guards: a restriction of the
    // sender committed first stops the transfer.
    let (mut writer, writer_pid) = own_transaction(&world.pool).await;
    sqlx::query("UPDATE compliance.account_restrictions SET active = false, lifted_at = now() WHERE user_id = $1 AND active")
        .bind(alice.id)
        .execute(&world.pool)
        .await
        .unwrap();
    restrict(&mut writer, alice.id).await;
    let (mut transfer, transfer_pid) = own_transaction(&world.pool).await;
    let usdc = world.usdc;
    let (sender, recipient) = (alice.id, bob.id);
    let waiting = tokio::spawn(async move {
        let result = sqlx::query(
            "SELECT * FROM ledger.transfer_between_customers('guard-transfer-1', $1, $2, $3, '1000000', NULL,
                 'CUSTOMER', $1, NULL)",
        )
        .bind(sender)
        .bind(recipient)
        .bind(usdc)
        .fetch_all(&mut *transfer)
        .await;
        let code = result.err().and_then(|e| {
            e.as_database_error()
                .and_then(|db| db.code())
                .map(|c| c.into_owned())
        });
        transfer.rollback().await.unwrap();
        code
    });
    wait_until_blocked(&world.pool, transfer_pid, writer_pid).await;
    writer.commit().await.unwrap();
    assert_eq!(waiting.await.unwrap().as_deref(), Some("LE009"));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn reconciliation_reports_settlements_stalls_and_custody_backing(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 100_000_000, true).await;
    let withdrawal = world
        .accepted(&alice, "10", "reconcile-key-1")
        .await
        .unwrap();
    let SubmissionDecision::Submit { lease } = world
        .execution
        .begin_submission(withdrawal.id, Some(units(50_000_000)), 60)
        .await
        .unwrap()
    else {
        panic!("not submitted");
    };
    world
        .execution
        .record_submission(
            withdrawal.id,
            lease,
            &SubmissionResult::Accepted {
                reference: reference(5),
                status: Some("successful".into()),
                transaction_hash: None,
                explorer_url: None,
            },
            [1; 32],
        )
        .await
        .unwrap();
    world
        .execution
        .record_status(
            withdrawal.id,
            &status_result(Some(&sent(5, "successful", Some(hash(0x05))))),
            [2; 32],
        )
        .await
        .unwrap();
    // The chain double reports a custody balance of 89.818933 USDC.
    let verifier = WithdrawalVerifier::new(
        world.verification.clone(),
        vec![chain(final_transfer("10000000"))],
    );
    let report = verifier.run_once(10).await.unwrap();
    assert_eq!((report.settled, report.balances), (1, 1));
    // A second withdrawal stays reserved: a stall for reconciliation.
    world
        .accepted(&alice, "5", "reconcile-key-2")
        .await
        .unwrap();

    let operator = session_as(&world.pool, MAKER);
    let run: Uuid = sqlx::query_scalar(
        "SELECT operations.start_reconciliation('PROVIDER_BALANCE', NULL, now() - interval '1 day', now() + interval '1 minute', $1)",
    )
    .bind(world.maker)
    .fetch_one(&operator)
    .await
    .unwrap();
    let custody: i32 =
        sqlx::query_scalar("SELECT operations.reconcile_custody_balances($1, interval '1 day')")
            .bind(run)
            .fetch_one(&operator)
            .await
            .unwrap();
    // Ledger custody 100 − 10 − 0.181067 = 89.818933: exactly the chain balance.
    assert_eq!(custody, 0);
    let stalled: i32 =
        sqlx::query_scalar("SELECT operations.reconcile_withdrawals($1, interval '0')")
            .bind(run)
            .fetch_one(&operator)
            .await
            .unwrap();
    assert_eq!(stalled, 1);
    let matched: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM operations.reconciliation_items WHERE reconciliation_run_id = $1 AND match_status = 'MATCHED'",
    )
    .bind(run)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(matched, 2, "the settlement and the custody backing match");
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn runtime_roles_reach_only_their_withdrawal_interface(pool: PgPool) {
    let world = setup(pool).await;
    for (role, sql) in [
        (
            "deypay_app",
            "SELECT withdrawals.confirm_withdrawal(NULL,NULL,NULL,NULL)",
        ),
        (
            "deypay_auth",
            "SELECT * FROM withdrawals.submit_withdrawal(NULL,NULL,NULL,NULL,NULL)",
        ),
        (
            "deypay_auth",
            "SELECT * FROM withdrawals.begin_submission(NULL,NULL,1)",
        ),
        (
            "deypay_auth",
            "SELECT * FROM withdrawals.record_chain_result(NULL,NULL,NULL,NULL,NULL,NULL,NULL)",
        ),
        ("deypay_app", "SELECT * FROM withdrawals.executor_work(1)"),
        ("deypay_app", "SELECT * FROM payments.withdrawals"),
        ("deypay_app", "SELECT * FROM custody.provider_wallets"),
        (
            "deypay_withdrawal_executor",
            "SELECT * FROM withdrawals.chain_work(1)",
        ),
        (
            "deypay_withdrawal_executor",
            "SELECT * FROM payments.withdrawals",
        ),
        (
            "deypay_withdrawal_executor",
            "SELECT * FROM ledger.reserve_funds('k', gen_random_uuid(), gen_random_uuid(), '1', NULL, 'X', 'SYSTEM', NULL, NULL)",
        ),
        (
            "deypay_withdrawal_verifier",
            "SELECT * FROM withdrawals.begin_submission(gen_random_uuid(), '1', 60)",
        ),
        (
            "deypay_withdrawal_verifier",
            "INSERT INTO payments.fee_schedules(operation_type, asset_id, network_fee_mode, network_fee_fixed_minor, approval_reference) SELECT 'WITHDRAWAL', id, 'FIXED', 0, 'x' FROM wallets.assets LIMIT 1",
        ),
        (
            "deypay_provider_worker",
            "SELECT * FROM withdrawals.executor_work(1)",
        ),
    ] {
        assert_eq!(
            sqlstate_as(&world.pool, role, sql).await.as_deref(),
            Some("42501"),
            "{role}: {sql}"
        );
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn workers_read_the_declared_environment_instead_of_failing(pool: PgPool) {
    // Undeclared: the probe answers NULL (a readiness failure), not PV001.
    let undeclared: Option<String> =
        scalar(&pool, "SELECT integrations.environment_status()").await;
    assert_eq!(undeclared, None);
    let world = setup(pool).await;
    for role in [
        "deypay_provider_worker",
        "deypay_provider_webhooks",
        "deypay_deposit_processor",
        "deypay_deposit_observer",
        "deypay_withdrawal_executor",
        "deypay_withdrawal_verifier",
    ] {
        let declared: Option<String> =
            sqlx::query_scalar("SELECT integrations.environment_status()")
                .fetch_one(&acting_as(&world.pool, role))
                .await
                .unwrap();
        assert_eq!(declared.as_deref(), Some("sandbox"), "{role}");
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn an_open_custody_shortfall_holds_spending_until_it_is_resolved(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 100_000_000, true).await;
    let polygon = |status: &[CustodyStatus]| {
        status
            .iter()
            .find(|s| s.asset == "USDC" && s.network == "polygon")
            .cloned()
            .expect("the custodial Polygon USDC route is reported")
    };
    let before = polygon(&world.service.custody_status(alice.id).await.unwrap());
    assert!(!before.under_review);
    assert!(!before.synchronized, "no chain observation yet");
    assert_eq!(before.observed_at, None);

    let shortfall: Uuid = sqlx::query_scalar(
        "INSERT INTO payments.custody_shortfalls(user_id, asset_id, expected_minor, observed_minor)
         VALUES ($1, $2, 100000000, 90000000) RETURNING id",
    )
    .bind(alice.id)
    .bind(world.usdc)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert!(polygon(&world.service.custody_status(alice.id).await.unwrap()).under_review);
    assert!(matches!(
        world.accepted(&alice, "10", "shortfall-key-1").await,
        Err(WithdrawalError::CustodyReview)
    ));
    assert_eq!(
        world.balance(alice.id).await,
        ("100000000".into(), "0".into())
    );

    // Parity returns: the shortfall closes and spending resumes. Nothing
    // in the ledger was rewritten while it was open.
    sqlx::query(
        "UPDATE payments.custody_shortfalls SET resolved_at = clock_timestamp() WHERE id = $1",
    )
    .bind(shortfall)
    .execute(&world.pool)
    .await
    .unwrap();
    assert!(!polygon(&world.service.custody_status(alice.id).await.unwrap()).under_review);
    world
        .accepted(&alice, "10", "shortfall-key-2")
        .await
        .unwrap();
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn internal_transfers_refuse_self_uncustodied_and_unactivated_routes(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 100_000_000, true).await;
    let bob = world.customer(2, 0, true).await;
    let carol = world.customer(3, 0, false).await;
    sqlx::query("INSERT INTO customers.usernames(user_id, username) VALUES ($1, 'bobmensah')")
        .bind(bob.id)
        .execute(&world.pool)
        .await
        .unwrap();
    let quote = |recipient: Uuid| {
        let world = &world;
        let alice = &alice;
        async move {
            world
                .service
                .quote_internal(alice.id, &alice.session, recipient, "USDC", None, "10")
                .await
        }
    };
    assert!(matches!(
        quote(alice.id).await,
        Err(WithdrawalError::SelfTransfer)
    ));
    // The database refuses a self transfer on its own, too.
    assert_eq!(
        sqlstate_as(
            &world.pool,
            "deypay_app",
            &format!(
                "SELECT * FROM withdrawals.quote_internal_transfer('{}', '{}', '{}', 'USDC', NULL, '10000000')",
                alice.id, alice.session, alice.id
            ),
        )
        .await
        .as_deref(),
        Some("WD027")
    );
    assert!(matches!(
        quote(carol.id).await,
        Err(WithdrawalError::RecipientUnavailable)
    ));
    // No internal transfer activation exists: fail closed.
    assert!(matches!(
        quote(bob.id).await,
        Err(WithdrawalError::NotEnabled)
    ));
    let quotes: i64 = scalar(
        &world.pool,
        "SELECT count(*) FROM payments.withdrawal_quotes",
    )
    .await;
    assert_eq!(quotes, 0);
    assert_eq!(
        world.balance(alice.id).await,
        ("100000000".into(), "0".into())
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn an_internal_transfer_settles_on_chain_and_only_hints_the_recipient_credit(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    // Approved internal transfer fees (fixed 0.20 network fee, no service
    // fee) and the Polygon USDC internal transfer activation.
    sqlx::raw_sql(
        "INSERT INTO payments.fee_schedules(operation_type, asset_id, network_fee_mode, network_fee_fixed_minor,
             approval_reference)
         SELECT 'INTERNAL_TRANSFER', id, 'FIXED', 200000, 'TEST-FIXTURE' FROM wallets.assets WHERE symbol = 'USDC';
         INSERT INTO payments.internal_transfer_activations(asset_network_id, approval_reference, max_operation_minor)
         SELECT m.id, 'TEST-FIXTURE', 1000000000 FROM wallets.asset_networks m
         JOIN wallets.assets a ON a.id = m.asset_id JOIN wallets.networks n ON n.id = m.network_id
         WHERE a.symbol = 'USDC' AND n.code = 'polygon';",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    let alice = world.customer(1, 100_000_000, true).await;
    let bob = world.customer(2, 0, true).await;
    // A recipient is addressed by an active username; without one, refused.
    assert!(matches!(
        world
            .service
            .quote_internal(alice.id, &alice.session, bob.id, "USDC", None, "10")
            .await,
        Err(WithdrawalError::RecipientUnavailable)
    ));
    sqlx::query("INSERT INTO customers.usernames(user_id, username) VALUES ($1, 'bobmensah')")
        .bind(bob.id)
        .execute(&world.pool)
        .await
        .unwrap();
    // Bob's verified deposit address is his custodial wallet's Polygon address.
    let bob_address = format!("0x{:040x}", 0x000A_11CE_u128 * 1000 + 2);
    sqlx::query(
        "INSERT INTO wallets.wallet_addresses(wallet_profile_id, asset_id, asset_network_id, network_id, provider_id,
             address, external_wallet_reference, status)
         SELECT w.id, w.asset_id, an.id, an.network_id, p.id, $2, 'wallet-bob', 'PENDING_VERIFICATION'
         FROM wallets.wallet_profiles w
         JOIN wallets.asset_networks an ON an.asset_id = w.asset_id
         JOIN wallets.networks n ON n.id = an.network_id
         CROSS JOIN integrations.providers p
         WHERE w.user_id = $1 AND w.asset_symbol = 'USDC' AND n.code = 'polygon' AND p.provider_code = 'ONSWITCH';
         ",
    )
    .bind(bob.id)
    .bind(&bob_address)
    .execute(&world.pool)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE wallets.wallet_addresses SET status = 'ACTIVE', verification_status = 'VERIFIED', verified_at = now(),
             activated_at = now(), evidence_reference = 'TEST-FIXTURE', evidence_sha256 = sha256('fixture'::bytea)
         WHERE address = $1",
    )
    .bind(&bob_address)
    .execute(&world.pool)
    .await
    .unwrap();

    // Without a chain observation of Alice's custodial wallet: syncing.
    let quote = || async {
        world
            .service
            .quote_internal(alice.id, &alice.session, bob.id, "USDC", None, "10")
            .await
    };
    assert!(matches!(
        quote().await,
        Err(WithdrawalError::BalancesSyncing)
    ));
    // The chain lane observes both custodial wallets holding 100 USDC.
    let observer = WithdrawalVerifier::new(
        world.verification.clone(),
        vec![Chain(Mutex::new(ChainReport::Failed), "100000000")],
    );
    assert_eq!(observer.run_once(10).await.unwrap().balances, 2);

    let quoted = quote().await.unwrap();
    let token = format!("{:064x}", TOKENS.fetch_add(1, Ordering::SeqCst));
    let proof = world
        .verifier
        .confirm(alice.id, &alice.session, quoted.challenge, token)
        .await
        .unwrap();
    let transfer = world
        .service
        .submit(
            alice.id,
            &alice.session,
            "internal-key-1",
            &proof.token,
            quoted.id,
        )
        .await
        .unwrap()
        .withdrawal;
    assert_eq!(transfer.kind, "INTERNAL_TRANSFER");
    assert_eq!(quoted.recipient, "bobmensah");
    assert_eq!(transfer.counterparty_username.as_deref(), Some("bobmensah"));
    assert_eq!(transfer.total, units(10_200_000));
    assert_eq!(
        world.balance(alice.id).await,
        ("89800000".into(), "10200000".into())
    );

    // OnSwitch executes it once; the chain shows the exact transfer to Bob.
    let SubmissionDecision::Submit { lease } = world
        .execution
        .begin_submission(transfer.id, Some(units(100_000_000)), 60)
        .await
        .unwrap()
    else {
        panic!("not submitted");
    };
    let to_bob = ProviderTransfer {
        receiver: Some(bob_address.clone()),
        ..sent(9, "successful", Some(hash(0x09)))
    };
    world
        .execution
        .record_submission(
            transfer.id,
            lease,
            &SubmissionResult::Accepted {
                reference: reference(9),
                status: Some("processing".into()),
                transaction_hash: None,
                explorer_url: None,
            },
            [1; 32],
        )
        .await
        .unwrap();
    world
        .execution
        .record_status(transfer.id, &status_result(Some(&to_bob)), [2; 32])
        .await
        .unwrap();
    let on_chain = ChainReport::Included {
        transfers: vec![ChainTransfer {
            transfer_index: "log:3".into(),
            token_contract: POLYGON_USDC.into(),
            recipient: bob_address.clone(),
            memo: None,
            amount_base_units: "10000000".into(),
            block_reference: "70000002".into(),
            confirmations: None,
            finalized: true,
        }],
        transaction_final: true,
    };
    let verifier = WithdrawalVerifier::new(
        world.verification.clone(),
        vec![Chain(Mutex::new(on_chain), "100000000")],
    );
    assert_eq!(verifier.run_once(10).await.unwrap().settled, 1);
    assert_eq!(world.status(transfer.id).await.0, "COMPLETED");
    // Alice bore the actual 0.181067 network cost; the rest of the quoted
    // 0.20 maximum returned to her.
    assert_eq!(
        world.balance(alice.id).await,
        ("89818933".into(), "0".into())
    );
    // Bob is not credited by the settlement: only a recovery hint for the
    // deposit pipeline, which credits on its own chain evidence.
    assert_eq!(world.balance(bob.id).await, ("0".into(), "0".into()));
    let hints: Vec<(String, String, Option<Uuid>)> = sqlx::query_as(
        "SELECT tx_hash, source, withdrawal_id FROM payments.deposit_recovery_hints WHERE recipient_address = $1",
    )
    .bind(&bob_address)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        hints,
        [(
            hash(0x09),
            "INTERNAL_TRANSFER".to_owned(),
            Some(transfer.id)
        )]
    );
    // A second verification pass changes nothing: the transfer is final.
    verifier.run_once(10).await.unwrap();
    let count: i64 = scalar(
        &world.pool,
        "SELECT count(*) FROM payments.deposit_recovery_hints",
    )
    .await;
    assert_eq!(count, 1);
    assert_eq!(world.balance(bob.id).await, ("0".into(), "0".into()));
    let listed = world
        .service
        .withdrawal(alice.id, transfer.id)
        .await
        .unwrap();
    assert_eq!(listed.kind, "INTERNAL_TRANSFER");
    // No internal transfer service fee in V1, and the recovered network cost
    // is neither revenue nor an uncollected DEYPAY asset.
    assert_eq!(world.platform("4100").await, "0");
    assert_eq!(world.platform("1170").await, "0");
    assert_eq!(world.platform("5100").await, "0");
    assert_eq!(world.violations().await, 0);
}

/// An incoming transfer to `receiver` as OnSwitch's wallet history reports it.
fn receive(n: u8, receiver: &str) -> ProviderTransfer {
    ProviderTransfer {
        reference: Some(reference(0x4ec0_0000 + u128::from(n))),
        kind: Some("receive".into()),
        status: Some("successful".into()),
        asset: Some("polygon:usdc".into()),
        amount: Some("1".into()),
        receiver: Some(receiver.into()),
        transaction_hash: Some(hash(n)),
        ..ProviderTransfer::default()
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn history_recovery_pages_through_checkpoints_without_skipping_or_crediting(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 100_000_000, true).await;
    let address = format!("0x{:040x}", 0x000A_11CE_u128 * 1000 + 1);
    let wallet: Uuid =
        sqlx::query_scalar("SELECT id FROM custody.provider_wallets WHERE customer_id = $1")
            .bind(alice.id)
            .fetch_one(&world.pool)
            .await
            .unwrap();
    let hints = || async {
        let hashes: Vec<String> = sqlx::query_scalar(
            "SELECT tx_hash FROM payments.deposit_recovery_hints WHERE source = 'PROVIDER_HISTORY' ORDER BY tx_hash",
        )
        .fetch_all(&world.pool)
        .await
        .unwrap();
        hashes
    };
    let cursor = || async {
        let row: (Option<String>, Option<i32>, i32, bool, bool) = sqlx::query_as(
            "SELECT pass_kind, next_page, failures, last_full_at IS NOT NULL, last_full_truncated
             FROM payments.deposit_history_cursors WHERE provider_wallet_id = $1",
        )
        .bind(wallet)
        .fetch_one(&world.pool)
        .await
        .unwrap();
        row
    };
    let page = |n: u32, entries: Vec<ProviderTransfer>, more: bool| (n, Some((entries, more)));
    let run = |pages: Vec<(u32, HistoryPage)>| {
        let world = &world;
        async move {
            let provider = Provider::default();
            provider.pages.lock().unwrap().extend(pages);
            let asked = provider.asked.clone();
            let executor = WithdrawalExecutor::new(world.execution.clone(), provider, 60);
            let report = executor.run_once(10).await.unwrap();
            let asked = asked.lock().unwrap().clone();
            (report, asked)
        }
    };

    // First scan: a full pass. Pages 1 and 2 are recorded; page 3 fails
    // (rate limited), so the pass stops at its checkpoint and backs off.
    let (report, asked) = run(vec![
        page(1, vec![receive(1, &address), receive(2, &address)], true),
        page(2, vec![receive(3, &address)], true),
        (3, None),
    ])
    .await;
    assert_eq!(asked, [1, 2, 3]);
    assert_eq!((report.scans, report.provider_errors >= 1), (2, true));
    assert_eq!(hints().await, [hash(1), hash(2), hash(3)]);
    assert_eq!(
        cursor().await,
        (Some("FULL".into()), Some(3), 1, false, false)
    );

    // While backing off, nothing is read.
    let (_, asked) = run(vec![page(3, vec![], false)]).await;
    assert!(asked.is_empty(), "{asked:?}");

    // After the back-off the pass resumes at page 3, not page 1. A new
    // transaction meanwhile shifted the history by one: page 3 repeats an
    // entry already recorded (a duplicate, recorded once) and the pass
    // reads on to the end.
    sqlx::query("UPDATE payments.deposit_history_cursors SET next_attempt_at = now() WHERE provider_wallet_id = $1")
        .bind(wallet)
        .execute(&world.pool)
        .await
        .unwrap();
    let (_, asked) = run(vec![
        page(1, vec![receive(6, &address), receive(1, &address)], true),
        page(3, vec![receive(3, &address), receive(4, &address)], true),
        page(4, vec![receive(5, &address)], false),
    ])
    .await;
    assert_eq!(asked, [3, 4]);
    assert_eq!(hints().await, [hash(1), hash(2), hash(3), hash(4), hash(5)]);
    assert_eq!(cursor().await, (None, None, 0, true, false));

    // A page the checkpoint does not expect changes nothing.
    let stale = world
        .execution
        .record_history_page(
            wallet,
            7,
            &[("polygon:usdc", hash(9).as_str(), None)],
            false,
            [9; 32],
        )
        .await
        .unwrap();
    assert_eq!(stale, HistoryProgress::Stale);
    assert_eq!(hints().await.len(), 5);

    // Head scans are not due again for 15 minutes.
    let (_, asked) = run(vec![page(1, vec![receive(6, &address)], true)]).await;
    assert!(asked.is_empty(), "{asked:?}");

    // Fifteen minutes later: a head scan reads page 1 only. It holds one
    // new receipt and one already recorded, so nothing older was missed.
    sqlx::query(
        "UPDATE payments.deposit_history_cursors SET last_head_at = now() - interval '20 minutes'
         WHERE provider_wallet_id = $1",
    )
    .bind(wallet)
    .execute(&world.pool)
    .await
    .unwrap();
    let (_, asked) = run(vec![
        page(1, vec![receive(6, &address), receive(1, &address)], true),
        page(2, vec![receive(7, &address)], false),
    ])
    .await;
    assert_eq!(asked, [1]);
    assert_eq!(hints().await.len(), 6);

    // A head page of nothing but unseen receipts, with more behind it,
    // becomes a full pass so older misses are found.
    sqlx::query(
        "UPDATE payments.deposit_history_cursors SET last_head_at = now() - interval '20 minutes'
         WHERE provider_wallet_id = $1",
    )
    .bind(wallet)
    .execute(&world.pool)
    .await
    .unwrap();
    let (_, asked) = run(vec![
        page(1, vec![receive(8, &address)], true),
        page(2, vec![receive(7, &address)], false),
    ])
    .await;
    assert_eq!(asked, [1, 2]);
    assert_eq!(hints().await.len(), 8);

    // After downtime (no head scan for over an hour) a full pass runs even
    // though the page looks familiar.
    sqlx::query(
        "UPDATE payments.deposit_history_cursors SET last_head_at = now() - interval '2 hours'
         WHERE provider_wallet_id = $1",
    )
    .bind(wallet)
    .execute(&world.pool)
    .await
    .unwrap();
    let (_, asked) = run(vec![
        page(1, vec![receive(8, &address)], true),
        page(2, vec![receive(10, &address)], false),
    ])
    .await;
    assert_eq!(asked, [1, 2]);
    assert_eq!(hints().await.len(), 9);

    // Hints only: nothing was credited.
    assert_eq!(
        world.balance(alice.id).await,
        ("100000000".into(), "0".into())
    );
    let deposits: i64 = scalar(&world.pool, "SELECT count(*) FROM payments.deposits").await;
    assert_eq!(deposits, 0);
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn polygon_usdt_is_verified_and_activates_like_the_other_routes(pool: PgPool) {
    // A database registered before DEC-029 holds Polygon USDT UNVERIFIED.
    for script in &SCRIPTS[..14] {
        sqlx::raw_sql(script).execute(&pool).await.unwrap();
    }
    sqlx::raw_sql(
        "INSERT INTO wallets.networks(code, name, chain_family, chain_identifier, confirmation_policy_reference,
             evidence_reference)
         VALUES ('polygon', 'Polygon PoS', 'EVM', '137', 'DEYPAY-FINALITY-POLYGON-FINALIZED-BLOCK-TAG-V1', 'fixture');
         INSERT INTO wallets.asset_networks(asset_id, network_id, token_contract, token_decimals, verification_status,
             evidence_reference)
         SELECT a.id, n.id, '0xc2132d05d31c914a87c6611c10748aeb04b58e8f', 6, 'UNVERIFIED', 'PoS-bridged USDT'
         FROM wallets.assets a, wallets.networks n WHERE a.symbol = 'USDT' AND n.code = 'polygon';",
    )
    .execute(&pool)
    .await
    .unwrap();
    // The registry promotes it once; a rerun changes nothing.
    for _ in 0..2 {
        sqlx::raw_sql(SCRIPTS[14]).execute(&pool).await.unwrap();
    }
    let routes: Vec<(String, String, String, i16, String)> = sqlx::query_as(
        "SELECT a.symbol, n.code, m.token_contract, m.token_decimals, m.verification_status
         FROM wallets.asset_networks m JOIN wallets.assets a ON a.id = m.asset_id
         JOIN wallets.networks n ON n.id = m.network_id ORDER BY n.code, a.symbol",
    )
    .fetch_all(&pool)
    .await
    .unwrap();
    assert_eq!(routes.len(), 4);
    assert!(
        routes.iter().all(|r| r.3 == 6 && r.4 == "VERIFIED"),
        "{routes:?}"
    );
    assert!(routes.contains(&(
        "USDT".into(),
        "polygon".into(),
        "0xc2132d05d31c914a87c6611c10748aeb04b58e8f".into(),
        6,
        "VERIFIED".into()
    )));
    let evidence: String = scalar(
        &pool,
        "SELECT m.evidence_reference FROM wallets.asset_networks m JOIN wallets.assets a ON a.id = m.asset_id
         WHERE a.symbol = 'USDT' AND m.token_contract = '0xc2132d05d31c914a87c6611c10748aeb04b58e8f'",
    )
    .await;
    assert!(
        evidence.contains("DEC-029") && evidence.contains("USDT0"),
        "{evidence}"
    );

    // The live catalog entry the owner observed verifies the OnSwitch mapping.
    sqlx::query("INSERT INTO integrations.provider_environment(environment) VALUES ('production')")
        .execute(&pool)
        .await
        .unwrap();
    let verdicts: Vec<(String, String)> = sqlx::query_as(
        "SELECT provider_asset_code, status FROM integrations.reconcile_provider_catalog('ONSWITCH', $1, $2)",
    )
    .bind(serde_json::json!([
        {"id": "polygon:usdc", "address": POLYGON_USDC, "decimals": 6, "chain_id": "137", "wallet_supported": true},
        {"id": "polygon:usdt", "address": "0xc2132d05d31c914a87c6611c10748aeb04b58e8f", "decimals": 6,
         "chain_id": "137", "wallet_supported": true}
    ]))
    .bind(vec![7u8; 32])
    .fetch_all(&acting_as(&pool, "deypay_provider_worker"))
    .await
    .unwrap();
    assert!(
        verdicts.contains(&("polygon:usdt".to_owned(), "CATALOG_VERIFIED".to_owned())),
        "{verdicts:?}"
    );

    // Normal activation applies to it as to every other route: once its
    // network is enabled it can be enabled for deposits and withdrawals.
    sqlx::raw_sql(
        "UPDATE wallets.networks SET enabled = true, deposits_enabled = true, withdrawals_enabled = true
         WHERE code = 'polygon';
         UPDATE wallets.asset_networks m SET status = 'ENABLED', deposit_enabled = true, withdrawal_enabled = true
         FROM wallets.assets a, wallets.networks n
         WHERE a.id = m.asset_id AND n.id = m.network_id AND a.symbol = 'USDT' AND n.code = 'polygon';",
    )
    .execute(&pool)
    .await
    .unwrap();
    let enabled: String = scalar(
        &pool,
        "SELECT m.status FROM wallets.asset_networks m JOIN wallets.assets a ON a.id = m.asset_id
         WHERE a.symbol = 'USDT' AND m.token_contract = '0xc2132d05d31c914a87c6611c10748aeb04b58e8f'",
    )
    .await;
    assert_eq!(enabled, "ENABLED");
}
