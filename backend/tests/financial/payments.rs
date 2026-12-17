//! Batch 2 payments against the production migrations, role and grant
//! scripts and the stablecoin registry: the customer API runs as deypay_app,
//! Auth's confirmation as deypay_auth, the provider lane as
//! deypay_withdrawal_executor and the chain lane as
//! deypay_withdrawal_verifier. OnSwitch and the chain are test doubles that
//! exercise the real orchestration and database rules; nothing here contacts
//! a provider or a node, creates a real wallet or moves real funds.
use deypay_finops::payments::postgres::{PgPaymentExecution, PgPayments, PgRevenueVerification};
use deypay_finops::payments::service::*;
use deypay_finops::withdrawals::postgres::{
    PgWithdrawalExecution, PgWithdrawalVerification, PgWithdrawals,
};
use deypay_finops::withdrawals::service::{
    ActivityFilter, BalanceEvidence, BalanceSource, BalanceTarget, ChainEvidence, ChainReport,
    ChainTransfer, ChainTransferSource, FiatLeg, SourceError, VerificationTarget,
    WithdrawalExecutor, WithdrawalService, WithdrawalVerifier,
};
use deypay_providers::contracts::operations::{Delivery, ProviderError, ProviderErrorKind};
use deypay_providers::contracts::payments::{
    Amount, Deposit, FeeLine, InitiateRequest, Institution as ProviderInstitution, PaymentProvider,
    PaymentRecord, Quote, QuoteRequest, ResolvedAccount, WalletRecord,
};
use deypay_providers::contracts::transfer::{Evidenced, ProviderTransfer, TransferProvider};
use deypay_shared::database::MIGRATOR;
use serde_json::{Value, json};
use sqlx::PgPool;
use sqlx::postgres::PgPoolOptions;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use uuid::Uuid;

/// Every role and grant script a production database runs, in the same order
/// (DEC-059): the administrative scripts are included so the suspension
/// trigger fires as its real owner, deypay_admin_owner, and not as the test
/// superuser that hid the missing `operation_type` grant.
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
static TOKENS: AtomicU64 = AtomicU64::new(0x9000_0000);
const POLYGON_USDC: &str = "0x3c499c542cef5e3811e1192ce70d8cc03d5c3359";
const POLYGON_USDT: &str = "0xc2132d05d31c914a87c6611c10748aeb04b58e8f";
const SOLANA_USDC: &str = "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
/// The revenue wallet's Solana address and a customer's Solana address.
const REVENUE_SOLANA: &str = "So11111111111111111111111111111111111111112";
const CUSTOMER_SOLANA: &str = "9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM";
/// The company revenue wallet (a fixture id, never a real wallet) and its
/// Polygon address.
const REVENUE_WALLET: &str = "aaaaaaaaaaaaaaaaaaaaaaaa";
const REVENUE_ADDRESS: &str = "0x7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e";
/// The provider's transaction-specific deposit address of an off-ramp.
const PROVIDER_DEPOSIT: &str = "0x5d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5d";
/// OnSwitch's actual answer to `GET /institution?country=NG&currency=NGN&channel=BANK`
/// (production, 2026-12-09): 367 entries, 364 codes, of which 090567 and
/// 100010 each name more than one institution.
const DIRECTORY: &str = include_str!("../fixtures/onswitch/institutions-ng-2026-12-09.json");
/// GTBank's code as the provider issues it.
const GTBANK: &str = "000013";
/// Operator logins (roles in deypay_ledger_controller, created once per cluster).
const OPERATOR_ONE: &str = "deypay_test_payment_ops_one";
const OPERATOR_TWO: &str = "deypay_test_payment_ops_two";

fn directory() -> Vec<ProviderInstitution> {
    let answer: Value = serde_json::from_str(DIRECTORY).unwrap();
    answer["data"]
        .as_array()
        .unwrap()
        .iter()
        .map(|item| ProviderInstitution {
            code: item["code"].as_str().unwrap().into(),
            name: item["name"].as_str().unwrap().into(),
        })
        .collect()
}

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

/// A pool whose sessions act as an operator login.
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

/// The SQLSTATE of a failed call.
fn code<T>(result: Result<T, sqlx::Error>) -> Option<String> {
    result.err().and_then(|e| {
        e.as_database_error()
            .and_then(|db| db.code())
            .map(|c| c.into_owned())
    })
}

/// Two operators who may review deposits, payment cases and reconciliation.
struct Operators {
    one: Uuid,
    two: Uuid,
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

/// The SQLSTATE of `sql` run as the test's administrator (rolled back).
async fn sqlstate(pool: &PgPool, sql: &str) -> Option<String> {
    let mut tx = pool.begin().await.unwrap();
    let error = sqlx::raw_sql(sql).execute(&mut *tx).await.err();
    error.and_then(|e| {
        e.as_database_error()
            .and_then(|db| db.code())
            .map(|c| c.into_owned())
    })
}

struct Customer {
    id: Uuid,
    session: String,
    address: String,
}

struct World {
    pool: PgPool,
    store: PgPayments,
    service: PaymentService<PgPayments>,
    auth: WithdrawalService<PgWithdrawals>,
    execution: PgWithdrawalExecution,
    verification: PgWithdrawalVerification,
    usdc: Uuid,
}

async fn setup(pool: PgPool) -> World {
    for script in SCRIPTS {
        sqlx::raw_sql(script).execute(&pool).await.unwrap();
    }
    // Sandbox database; Polygon USDC and USDT enabled; the ledger
    // activations and the platform accounts payments need, including the
    // revenue accounts of the Polygon revenue instance.
    sqlx::raw_sql(
        "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox');
         UPDATE wallets.networks SET enabled = true, deposits_enabled = true, withdrawals_enabled = true
         WHERE code = 'polygon';
         UPDATE wallets.asset_networks m SET status = 'ENABLED', deposit_enabled = true, withdrawal_enabled = true
         FROM wallets.assets a, wallets.networks n
         WHERE a.id = m.asset_id AND n.id = m.network_id AND a.symbol IN ('USDC','USDT') AND n.code = 'polygon';
         INSERT INTO ledger.capability_activations(capability, asset_id, approval_reference, max_operation_minor)
         SELECT c, a.id, 'TEST-FIXTURE', 1000000000000 FROM wallets.assets a,
             unnest(ARRAY['CUSTOMER_CREDIT','CUSTOMER_RESERVATION','CUSTOMER_TRANSFER']) c
         WHERE a.symbol IN ('USDC','USDT');
         INSERT INTO ledger.accounts(chart_code, account_type, normal_balance, negative_allowed, asset_id,
             owner_type, instance_key)
         SELECT c.code, c.account_type, c.normal_balance, c.negative_allowed, a.id, 'PLATFORM', v.instance
         FROM ledger.chart_accounts c, wallets.assets a,
              (VALUES ('1100','onswitch.polygon'), ('1110','onswitch.polygon'), ('1170','onswitch.polygon'), ('4100','primary'),
                      ('4110','primary'), ('5100','primary'), ('1150','revenue.onswitch.polygon'),
                      ('1180','revenue.onswitch.polygon'), ('4120','primary'), ('4130','primary')) v(code, instance)
         WHERE c.code = v.code AND a.symbol IN ('USDC','USDT')
           AND (c.asset_symbols IS NULL OR a.symbol = ANY (c.asset_symbols));
         INSERT INTO integrations.provider_capabilities(provider_id, service, asset_id, network_id, environment,
             available, verification_level, evidence_reference)
         SELECT p.id, 'WALLET_TRANSFER', a.id, n.id, 'sandbox', true, 'DOCUMENTED', 'TEST-FIXTURE'
         FROM integrations.providers p, wallets.assets a, wallets.networks n
         WHERE p.provider_code = 'ONSWITCH' AND a.symbol IN ('USDC','USDT') AND n.code = 'polygon';",
    )
    .execute(&pool)
    .await
    .unwrap();
    let verdicts: Vec<(String, String)> = sqlx::query_as(
        "SELECT provider_asset_code, status FROM integrations.reconcile_provider_catalog('ONSWITCH', $1, $2)",
    )
    .bind(json!([
        {"id": "polygon:usdc", "address": POLYGON_USDC, "decimals": 6, "chain_id": "137", "wallet_supported": true},
        {"id": "polygon:usdt", "address": POLYGON_USDT, "decimals": 6, "chain_id": "137", "wallet_supported": true}
    ]))
    .bind(vec![7u8; 32])
    .fetch_all(&acting_as(&pool, "deypay_provider_worker"))
    .await
    .unwrap();
    assert!(verdicts.contains(&("polygon:usdc".to_owned(), "CATALOG_VERIFIED".to_owned())));
    let app = acting_as(&pool, "deypay_app");
    World {
        store: PgPayments::new(app.clone()),
        service: PaymentService::new(PgPayments::new(app)),
        auth: WithdrawalService::new(PgWithdrawals::new(acting_as(&pool, "deypay_auth"))),
        execution: PgWithdrawalExecution::new(acting_as(&pool, "deypay_withdrawal_executor")),
        verification: PgWithdrawalVerification::new(acting_as(&pool, "deypay_withdrawal_verifier")),
        usdc: scalar(&pool, "SELECT id FROM wallets.assets WHERE symbol = 'USDC'").await,
        pool,
    }
}

fn executor<P: PaymentProvider + TransferProvider>(
    world: &World,
    provider: P,
) -> PaymentExecutor<PgPaymentExecution, P> {
    PaymentExecutor::new(
        PgPaymentExecution::new(acting_as(&world.pool, "deypay_withdrawal_executor")),
        provider,
        60,
    )
}

impl World {
    /// The V1 pricing (0.5 % on ramps and Pay Anyone, nothing on
    /// conversion), the funding cost schedule (a fixed 0.20 maximum, no
    /// service fee), limits, the account lookup policy and the Polygon
    /// activations of every product.
    async fn configure(&self) {
        sqlx::raw_sql(
            "INSERT INTO payments.pricing_policies(operation_type, developer_fee_bps, approval_reference)
             VALUES ('ONRAMP', 50, 'TEST-FIXTURE'), ('OFFRAMP', 50, 'TEST-FIXTURE'),
                    ('PAY_ANYONE', 50, 'TEST-FIXTURE'), ('CONVERSION', 0, 'TEST-FIXTURE');
             INSERT INTO payments.fee_schedules(operation_type, asset_id, network_fee_mode, network_fee_fixed_minor,
                 approval_reference)
             SELECT 'PAYMENT_FUNDING', id, 'FIXED', 200000, 'TEST-FIXTURE' FROM wallets.assets
             WHERE symbol IN ('USDC','USDT');
             INSERT INTO payments.withdrawal_limits(asset_id, scope, amount_minor, approval_reference)
             SELECT a.id, x.scope, x.amount, 'TEST-FIXTURE' FROM wallets.assets a,
                 (VALUES ('MINIMUM', 1000000), ('PER_TRANSACTION', 50000000), ('ROLLING_24_HOURS', 60000000),
                         ('ROLLING_30_DAYS', 500000000)) x(scope, amount)
             WHERE a.symbol IN ('USDC','USDT');
             INSERT INTO payments.account_lookup_policy(window_seconds, lookups_per_window, lookups_per_day,
                 approval_reference)
             VALUES (3600, 5, 20, 'TEST-FIXTURE');
             INSERT INTO payments.payment_activations(operation_type, asset_network_id, max_operation_minor,
                 approval_reference)
             SELECT k, m.id, 1000000000, 'TEST-FIXTURE' FROM wallets.asset_networks m
             JOIN wallets.assets a ON a.id = m.asset_id JOIN wallets.networks n ON n.id = m.network_id,
                 unnest(ARRAY['ONRAMP','OFFRAMP','PAY_ANYONE','CONVERSION']) k
             WHERE a.symbol IN ('USDC','USDT') AND n.code = 'polygon';",
        )
        .execute(&self.pool)
        .await
        .unwrap();
    }

    /// The company revenue wallet and its Polygon USDC recipient, configured
    /// by the database administrator (unverified until the provider confirms).
    async fn configure_revenue(&self) {
        sqlx::raw_sql(&format!(
            "INSERT INTO payments.revenue_wallets(provider_id, environment, external_wallet_id, approval_reference)
             SELECT id, 'sandbox', '{REVENUE_WALLET}', 'TEST-FIXTURE' FROM integrations.providers
             WHERE provider_code = 'ONSWITCH';
             INSERT INTO payments.revenue_recipients(revenue_wallet_id, asset_network_id, address, approval_reference)
             SELECT w.id, m.id, '{REVENUE_ADDRESS}', 'TEST-FIXTURE' FROM payments.revenue_wallets w,
                 wallets.asset_networks m JOIN wallets.assets a ON a.id = m.asset_id
                 JOIN wallets.networks n ON n.id = m.network_id
             WHERE a.symbol = 'USDC' AND n.code = 'polygon';"
        ))
        .execute(&self.pool)
        .await
        .unwrap();
    }

    /// A KYC-approved customer with a live session, a created custodial
    /// wallet, active Polygon USDC and USDT addresses, and `funds` USDC.
    async fn customer(&self, tag: u8, funds: u128) -> Customer {
        self.customer_with(tag, funds, None).await
    }

    /// As [`World::customer`], with an active Solana USDC address too.
    async fn customer_with(&self, tag: u8, funds: u128, solana: Option<&str>) -> Customer {
        let id = Uuid::from_u128(0x0BA7_0000 + u128::from(tag));
        let session = format!("{tag:02x}").repeat(32);
        let address = format!("0x{:040x}", 0x00B0_B000_u128 * 1000 + u128::from(tag));
        sqlx::query(
            "INSERT INTO identity.users(id, email, email_verified_at, status) VALUES ($1, $2, now(), 'KYC_APPROVED')",
        )
        .bind(id)
        .bind(format!("customer-{tag}@payments.test"))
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
                              AND a.instance_key = 'onswitch.polygon' AND a.asset_id = $3),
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
        let lease = Uuid::from_u128(0x2EA5E + u128::from(tag));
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
        .bind(format!("{:024x}", 0x77d4_0000_u128 + u128::from(tag)))
        .bind(match solana {
            Some(solana) => json!({"POLYGON": address, "SOLANA": solana}),
            None => json!({"POLYGON": address}),
        })
        .bind(vec![tag; 32])
        .execute(&self.pool)
        .await
        .unwrap();
        sqlx::query(
            "INSERT INTO wallets.wallet_addresses(wallet_profile_id, asset_id, asset_network_id, network_id, provider_id,
                 address, external_wallet_reference, status)
             SELECT w.id, w.asset_id, an.id, an.network_id, p.id, $2, 'wallet-' || $3, 'PENDING_VERIFICATION'
             FROM wallets.wallet_profiles w
             JOIN wallets.asset_networks an ON an.asset_id = w.asset_id
             JOIN wallets.networks n ON n.id = an.network_id
             CROSS JOIN integrations.providers p
             WHERE w.user_id = $1 AND w.asset_symbol IN ('USDC','USDT') AND n.code = 'polygon'
               AND p.provider_code = 'ONSWITCH'",
        )
        .bind(id)
        .bind(&address)
        .bind(i32::from(tag))
        .execute(&self.pool)
        .await
        .unwrap();
        if let Some(solana) = solana {
            sqlx::query(
                "INSERT INTO wallets.wallet_addresses(wallet_profile_id, asset_id, asset_network_id, network_id,
                     provider_id, address, external_wallet_reference, status)
                 SELECT w.id, w.asset_id, an.id, an.network_id, p.id, $2, 'wallet-sol-' || $3, 'PENDING_VERIFICATION'
                 FROM wallets.wallet_profiles w
                 JOIN wallets.asset_networks an ON an.asset_id = w.asset_id
                 JOIN wallets.networks n ON n.id = an.network_id
                 CROSS JOIN integrations.providers p
                 WHERE w.user_id = $1 AND w.asset_symbol = 'USDC' AND n.code = 'solana'
                   AND p.provider_code = 'ONSWITCH'",
            )
            .bind(id)
            .bind(solana)
            .bind(i32::from(tag))
            .execute(&self.pool)
            .await
            .unwrap();
        }
        sqlx::query(
            "UPDATE wallets.wallet_addresses SET status = 'ACTIVE', verification_status = 'VERIFIED', verified_at = now(),
                 activated_at = now(), evidence_reference = 'TEST-FIXTURE', evidence_sha256 = sha256('fixture'::bytea)
             WHERE address = $1 OR address = $2",
        )
        .bind(&address)
        .bind(solana)
        .execute(&self.pool)
        .await
        .unwrap();
        Customer {
            id,
            session,
            address,
        }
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

    /// A USDC platform account's balance by chart code.
    async fn platform(&self, chart: &str) -> String {
        sqlx::query_scalar(
            "SELECT coalesce(sum(b.balance_minor), 0)::text FROM ledger.accounts a
             LEFT JOIN ledger.balances b ON b.account_id = a.id
             WHERE a.owner_type = 'PLATFORM' AND a.chart_code = $1 AND a.asset_id = $2",
        )
        .bind(chart)
        .bind(self.usdc)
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

    async fn order_status(&self, order: Uuid) -> (String, Option<String>) {
        sqlx::query_as("SELECT status, status_reason FROM payments.payment_orders WHERE id = $1")
            .bind(order)
            .fetch_one(&self.pool)
            .await
            .unwrap()
    }

    async fn due_now(&self, order: Uuid) {
        sqlx::query("UPDATE payments.payment_orders SET next_check_at = now() WHERE id = $1")
            .bind(order)
            .execute(&self.pool)
            .await
            .unwrap();
    }

    /// Verifies the revenue wallet through the provider double.
    async fn verify_revenue(&self) {
        let provider = Onswitch::default();
        let report = executor(self, provider).run_once(10).await.unwrap();
        assert!(report.revenue_reads >= 1);
        let status: String = scalar(
            &self.pool,
            "SELECT verification_status FROM payments.revenue_wallets",
        )
        .await;
        assert_eq!(status, "VERIFIED");
    }

    /// Queues a quote, lets the provider lane answer, and reads it back.
    async fn quote(
        &self,
        customer: &Customer,
        input: QuoteInput<'_>,
        provider: Onswitch,
    ) -> Result<PaymentQuote, PaymentError> {
        let request = match self
            .store
            .request_quote(customer.id, &customer.session, &input)
            .await
        {
            Err(PaymentError::Unavailable) => panic!(
                "request_payment_quote failed: {}",
                self.database_error(
                    sqlx::query("SELECT withdrawals.request_payment_quote($1, $2, $3, $4, $5, $6, $7, $8, $9)")
                        .bind(customer.id)
                        .bind(&customer.session)
                        .bind(input.kind.as_db())
                        .bind(input.asset)
                        .bind(input.network)
                        .bind(input.to_asset)
                        .bind(input.amount)
                        .bind(if input.exact_output { "DESTINATION" } else { "SOURCE" })
                        .bind(input.beneficiary)
                )
                .await
            ),
            other => other?,
        };
        executor(self, provider).run_once(10).await.unwrap();
        let result = match self
            .store
            .quote_result(customer.id, &customer.session, request)
            .await
        {
            Err(PaymentError::Unavailable) => panic!(
                "payment_quote_result failed: {}",
                self.database_error(
                    sqlx::query("SELECT * FROM withdrawals.payment_quote_result($1, $2, $3)")
                        .bind(customer.id)
                        .bind(&customer.session)
                        .bind(request)
                )
                .await
            ),
            other => other?,
        };
        match result {
            Pending::Ready(quote) => Ok(quote),
            Pending::Waiting => panic!("the provider lane did not answer"),
        }
    }

    /// The database's own message for a call the store reports only as
    /// unavailable (the store logs SQLSTATEs alone, as messages can echo values).
    async fn database_error(
        &self,
        query: sqlx::query::Query<'_, sqlx::Postgres, sqlx::postgres::PgArguments>,
    ) -> String {
        match query.execute(&acting_as(&self.pool, "deypay_app")).await {
            Ok(_) => "no error when repeated".into(),
            Err(error) => format!("{error:?}"),
        }
    }

    async fn confirm(&self, customer: &Customer, challenge: Uuid) -> String {
        let token = format!("{:064x}", TOKENS.fetch_add(1, Ordering::SeqCst));
        self.auth
            .confirm(customer.id, &customer.session, challenge, token)
            .await
            .unwrap()
            .token
    }

    /// GTBank 0123456789 verified for `customer` now, kept as a saved
    /// account or for one payment only.
    async fn verified_recipient(&self, customer: &Customer, save: bool) -> Beneficiary {
        if self
            .service
            .institutions(customer.id)
            .await
            .unwrap()
            .is_empty()
        {
            executor(self, Onswitch::default())
                .run_once(10)
                .await
                .unwrap();
        }
        let lookup = self
            .store
            .request_lookup(customer.id, &customer.session, GTBANK, "0123456789")
            .await
            .unwrap();
        executor(self, Onswitch::default())
            .run_once(10)
            .await
            .unwrap();
        self.service
            .create_beneficiary(
                customer.id,
                &customer.session,
                lookup,
                None,
                "INDIVIDUAL",
                save,
            )
            .await
            .unwrap()
    }

    /// A verified Pay Anyone beneficiary for `customer` (GTBank 000013, 0123456789).
    async fn beneficiary(&self, customer: &Customer) -> Uuid {
        // The bank directory is refreshed through the provider lane.
        assert!(
            self.service
                .institutions(customer.id)
                .await
                .unwrap()
                .is_empty()
        );
        executor(self, Onswitch::default())
            .run_once(10)
            .await
            .unwrap();
        // Every code that names one institution is offered; the two
        // ambiguous codes are not.
        let banks = self.service.institutions(customer.id).await.unwrap();
        assert_eq!(banks.len(), 362);
        let lookup = self
            .store
            .request_lookup(customer.id, &customer.session, GTBANK, "0123456789")
            .await
            .unwrap();
        executor(self, Onswitch::default())
            .run_once(10)
            .await
            .unwrap();
        let Pending::Ready(account) = self.store.lookup_result(customer.id, lookup).await.unwrap()
        else {
            panic!("not verified");
        };
        assert_eq!(account.account_name, "ADA OBI");
        assert_eq!(account.account_number_masked, "******6789");
        self.service
            .create_beneficiary(
                customer.id,
                &customer.session,
                lookup,
                Some("Ada"),
                "INDIVIDUAL",
                true,
            )
            .await
            .unwrap()
            .id
    }
}

impl World {
    async fn operators(&self) -> Operators {
        for login in [OPERATOR_ONE, OPERATOR_TWO] {
            sqlx::raw_sql(&format!(
                "DO $$ BEGIN
                     CREATE ROLE {login} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
                         IN ROLE deypay_ledger_controller;
                 EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL;
                 END $$"
            ))
            .execute(&self.pool)
            .await
            .unwrap();
        }
        let role: Uuid = scalar(
            &self.pool,
            "INSERT INTO audit.admin_roles(role_code, description) VALUES ('PAYMENT_OPERATIONS', 'fixture')
             RETURNING id",
        )
        .await;
        sqlx::query(
            "INSERT INTO audit.role_permissions(role_id, permission_id)
             SELECT $1, id FROM audit.admin_permissions
             WHERE permission_code LIKE 'DEPOSIT_%' OR permission_code LIKE 'WITHDRAWAL_REVIEW_%'
                OR permission_code = 'RECONCILIATION_OPERATE'",
        )
        .bind(role)
        .execute(&self.pool)
        .await
        .unwrap();
        let mut ids = Vec::new();
        for (login, email) in [
            (OPERATOR_ONE, "one@payments-ops.test"),
            (OPERATOR_TWO, "two@payments-ops.test"),
        ] {
            let user: Uuid = sqlx::query_scalar(
                "INSERT INTO identity.users(email, status, email_verified_at) VALUES ($1, 'CONTACT_VERIFIED', now())
                 RETURNING id",
            )
            .bind(email)
            .fetch_one(&self.pool)
            .await
            .unwrap();
            sqlx::query("INSERT INTO audit.admin_assignments(user_id, role_id) VALUES ($1, $2)")
                .bind(user)
                .bind(role)
                .execute(&self.pool)
                .await
                .unwrap();
            sqlx::query(
                "INSERT INTO ledger.operator_logins(login_name, user_id, approval_reference)
                 VALUES ($1, $2, 'TEST-FIXTURE')",
            )
            .bind(login)
            .bind(user)
            .execute(&self.pool)
            .await
            .unwrap();
            ids.push(user);
        }
        Operators {
            one: ids[0],
            two: ids[1],
        }
    }

    /// A Polygon USDC transfer to `recipient` the chain shows final: the
    /// deposit pipeline records it and holds it for screening.
    async fn chain_deposit(&self, tx: &str, recipient: &str, base_units: &str) -> Uuid {
        let (deposit, disposition): (Option<Uuid>, String) = sqlx::query_as(
            "SELECT deposit_id, disposition FROM deposits.record_chain_transfer('polygon', $1, 'log:7', $2, $3,
                 NULL, $4, '900', 64, true, 'rpc:polygon:receipt:fixture', $5, now())",
        )
        .bind(tx)
        .bind(POLYGON_USDC)
        .bind(recipient)
        .bind(base_units)
        .bind(vec![0x44u8; 32])
        .fetch_one(&self.pool)
        .await
        .unwrap();
        deposit.unwrap_or_else(|| panic!("no deposit recorded for {tx}: {disposition}"))
    }

    /// Compliance clears the deposit and the deposit processor credits it.
    async fn credit(&self, deposit: Uuid, operators: &Operators) {
        let cleared: String = sqlx::query_scalar(
            "SELECT deposits.decide_screening($1, 'CLEARED', 'fixture decision', $2)",
        )
        .bind(deposit)
        .bind(operators.one)
        .fetch_one(&session_as(&self.pool, OPERATOR_ONE))
        .await
        .unwrap();
        let credited: String = sqlx::query_scalar("SELECT deposits.credit_deposit($1)")
            .bind(deposit)
            .fetch_one(&self.pool)
            .await
            .unwrap();
        assert_eq!(credited, "CREDITED", "deposit {deposit} after {cleared}");
    }

    async fn deposit_status(&self, deposit: Uuid) -> String {
        sqlx::query_scalar("SELECT status::text FROM payments.deposits WHERE id = $1")
            .bind(deposit)
            .fetch_one(&self.pool)
            .await
            .unwrap()
    }

    /// One operator proposes a resolution with its evidence (and cannot
    /// approve it); the other approves it.
    #[allow(clippy::too_many_arguments)]
    async fn resolve(
        &self,
        operators: &Operators,
        order: Uuid,
        resolution: &str,
        refund: Option<Uuid>,
        late_record: Option<Uuid>,
        deposit: Option<Uuid>,
        outcome: Option<&str>,
    ) -> Result<String, String> {
        let proposal: Uuid = sqlx::query_scalar(
            "SELECT withdrawals.request_payment_resolution($1, $2, $3, $4, $5, $6, 'provider-ticket:fixture', $7,
                 'fixture evidence reviewed', $8)",
        )
        .bind(order)
        .bind(resolution)
        .bind(refund)
        .bind(late_record)
        .bind(deposit)
        .bind(outcome)
        .bind(vec![0x55u8; 32])
        .bind(operators.one)
        .fetch_one(&session_as(&self.pool, OPERATOR_ONE))
        .await
        .map_err(|e| format!("{:?}", code::<()>(Err(e))))?;
        let own = sqlx::query_scalar::<_, String>(
            "SELECT withdrawals.decide_payment_resolution($1, true, $2)",
        )
        .bind(proposal)
        .bind(operators.one)
        .fetch_one(&session_as(&self.pool, OPERATOR_ONE))
        .await;
        assert_eq!(
            code(own).as_deref(),
            Some("LE016"),
            "the proposer never approves"
        );
        sqlx::query_scalar("SELECT withdrawals.decide_payment_resolution($1, true, $2)")
            .bind(proposal)
            .bind(operators.two)
            .fetch_one(&session_as(&self.pool, OPERATOR_TWO))
            .await
            .map_err(|e| format!("{e:?}"))
    }

    /// The discrepancies an operator's payment reconciliation of a period records.
    async fn reconcile(&self, operators: &Operators, days_ago: i32) -> Vec<(String, String)> {
        let ops = session_as(&self.pool, OPERATOR_ONE);
        let run: Uuid = sqlx::query_scalar(
            "SELECT operations.start_reconciliation('PROVIDER_BALANCE', NULL,
                 now() - make_interval(days => $1 + 1), now() - make_interval(days => $1) + interval '1 minute', $2)",
        )
        .bind(days_ago)
        .bind(operators.one)
        .fetch_one(&ops)
        .await
        .unwrap();
        let _: i32 =
            sqlx::query_scalar("SELECT operations.reconcile_payment_orders($1, interval '0')")
                .bind(run)
                .fetch_one(&ops)
                .await
                .unwrap();
        let _: i32 =
            sqlx::query_scalar("SELECT operations.reconcile_revenue($1, interval '1 day')")
                .bind(run)
                .fetch_one(&ops)
                .await
                .unwrap();
        sqlx::query_as(
            "SELECT discrepancy_type, external_evidence_reference FROM operations.reconciliation_items
             WHERE reconciliation_run_id = $1 AND match_status <> 'MATCHED'",
        )
        .bind(run)
        .fetch_all(&self.pool)
        .await
        .unwrap()
    }

    async fn events(&self, aggregate: Uuid, event: &str) -> i64 {
        sqlx::query_scalar(
            "SELECT count(*) FROM integrations.outbox_events WHERE aggregate_id = $1 AND event_type = $2",
        )
        .bind(aggregate)
        .bind(event)
        .fetch_one(&self.pool)
        .await
        .unwrap()
    }

    async fn activity_status(&self, customer: Uuid, order: Uuid) -> String {
        sqlx::query_scalar(
            "SELECT status FROM withdrawals.customer_activity($1, NULL, NULL, 100) WHERE activity_id = $2",
        )
        .bind(customer)
        .bind(order)
        .fetch_one(&self.pool)
        .await
        .unwrap()
    }

    /// (refund id, status, expected, credited) of an order's refund case.
    async fn refund(&self, order: Uuid) -> (Uuid, String, String, String) {
        sqlx::query_as(
            "SELECT id, status, expected_minor::text, credited_minor::text FROM payments.payment_refunds
             WHERE order_id = $1",
        )
        .bind(order)
        .fetch_one(&self.pool)
        .await
        .unwrap()
    }

    /// Only `order` is looked up on the next run.
    async fn only_due(&self, order: Uuid) {
        sqlx::query(
            "UPDATE payments.payment_orders SET next_check_at = CASE WHEN id = $1 THEN now()
                                                                      ELSE now() + interval '1 day' END",
        )
        .bind(order)
        .execute(&self.pool)
        .await
        .unwrap();
    }

    /// The provider's record of a payment, as a status lookup reads it.
    async fn observe(&self, order: Uuid, status: &str) -> String {
        let reference: Uuid = sqlx::query_scalar(
            "SELECT provider_reference FROM payments.payment_orders WHERE id = $1",
        )
        .bind(order)
        .fetch_one(&self.pool)
        .await
        .unwrap();
        sqlx::query_scalar("SELECT withdrawals.record_payment_status($1, 'FOUND', $2, $3)")
            .bind(order)
            .bind(json!({"reference": reference.to_string(), "status": status}))
            .bind(vec![0x66u8; 32])
            .fetch_one(&acting_as(&self.pool, "deypay_withdrawal_executor"))
            .await
            .unwrap()
    }

    /// A 10 USDC Pay Anyone payment the provider accepted and DEYPAY funded:
    /// PROCESSING, with 10 USDC and the 0.181067 cost spent.
    async fn funded_bank_payment(&self, customer: &Customer, beneficiary: Uuid, key: &str) -> Uuid {
        let provider = Onswitch {
            quote: Mutex::new(Some(offramp_quote())),
            ..Onswitch::default()
        };
        let quote = self
            .quote(customer, pay_anyone(beneficiary), provider)
            .await
            .unwrap();
        let token = self.confirm(customer, quote.challenge.unwrap()).await;
        let order = self
            .service
            .submit(customer.id, &customer.session, key, Some(&token), quote.id)
            .await
            .unwrap()
            .id;
        let provider = Onswitch {
            initiation: Mutex::new(Some(Ok(offramp_record("AWAITING_DEPOSIT")))),
            ..Onswitch::default()
        };
        executor(self, provider).run_once(10).await.unwrap();
        let funding = WithdrawalExecutor::new(self.execution.clone(), Funding, 60);
        assert_eq!(funding.run_once(10).await.unwrap().submitted, 1);
        sqlx::query(
            "UPDATE payments.withdrawals SET next_check_at = now() WHERE payment_order_id = $1",
        )
        .bind(order)
        .execute(&self.pool)
        .await
        .unwrap();
        funding.run_once(10).await.unwrap();
        let verifier = WithdrawalVerifier::new(
            self.verification.clone(),
            vec![Chain(
                final_transfer(PROVIDER_DEPOSIT, "10000000"),
                "89818933",
            )],
        );
        assert_eq!(verifier.run_once(10).await.unwrap().settled, 1);
        assert_eq!(
            self.order_status(order).await,
            ("PROCESSING".into(), Some("FUNDED".into()))
        );
        order
    }

    /// Solana USDC as a second payment route: the network, its catalog
    /// entry, the OnSwitch custody and revenue ledger instances, the on-ramp
    /// activation and a revenue recipient the provider reports.
    async fn enable_solana(&self) {
        sqlx::raw_sql(&format!(
            "UPDATE wallets.networks SET enabled = true, deposits_enabled = true, withdrawals_enabled = true
             WHERE code = 'solana';
             UPDATE wallets.asset_networks m SET status = 'ENABLED', deposit_enabled = true, withdrawal_enabled = true
             FROM wallets.assets a, wallets.networks n
             WHERE a.id = m.asset_id AND n.id = m.network_id AND a.symbol = 'USDC' AND n.code = 'solana';
             INSERT INTO ledger.accounts(chart_code, account_type, normal_balance, negative_allowed, asset_id,
                 owner_type, instance_key)
             SELECT c.code, c.account_type, c.normal_balance, c.negative_allowed, a.id, 'PLATFORM', v.instance
             FROM ledger.chart_accounts c, wallets.assets a,
                  (VALUES ('1100','onswitch.solana'), ('1110','onswitch.solana'), ('1170','onswitch.solana'),
                          ('1150','revenue.onswitch.solana'), ('1180','revenue.onswitch.solana')) v(code, instance)
             WHERE c.code = v.code AND a.symbol = 'USDC'
               AND (c.asset_symbols IS NULL OR a.symbol = ANY (c.asset_symbols));
             INSERT INTO integrations.provider_capabilities(provider_id, service, asset_id, network_id, environment,
                 available, verification_level, evidence_reference)
             SELECT p.id, 'WALLET_TRANSFER', a.id, n.id, 'sandbox', true, 'DOCUMENTED', 'TEST-FIXTURE'
             FROM integrations.providers p, wallets.assets a, wallets.networks n
             WHERE p.provider_code = 'ONSWITCH' AND a.symbol = 'USDC' AND n.code = 'solana';
             INSERT INTO payments.payment_activations(operation_type, asset_network_id, max_operation_minor,
                 approval_reference)
             SELECT 'ONRAMP', m.id, 1000000000, 'TEST-FIXTURE' FROM wallets.asset_networks m
             JOIN wallets.assets a ON a.id = m.asset_id JOIN wallets.networks n ON n.id = m.network_id
             WHERE a.symbol = 'USDC' AND n.code = 'solana';
             INSERT INTO payments.revenue_recipients(revenue_wallet_id, asset_network_id, address, approval_reference)
             SELECT w.id, m.id, '{REVENUE_SOLANA}', 'TEST-FIXTURE' FROM payments.revenue_wallets w,
                 wallets.asset_networks m JOIN wallets.assets a ON a.id = m.asset_id
                 JOIN wallets.networks n ON n.id = m.network_id
             WHERE a.symbol = 'USDC' AND n.code = 'solana';"
        ))
        .execute(&self.pool)
        .await
        .unwrap();
        let verdicts: Vec<(String, String)> = sqlx::query_as(
            "SELECT provider_asset_code, status FROM integrations.reconcile_provider_catalog('ONSWITCH', $1, $2)",
        )
        .bind(json!([
            {"id": "polygon:usdc", "address": POLYGON_USDC, "decimals": 6, "chain_id": "137", "wallet_supported": true},
            {"id": "polygon:usdt", "address": POLYGON_USDT, "decimals": 6, "chain_id": "137", "wallet_supported": true},
            {"id": "solana:usdc", "address": SOLANA_USDC, "decimals": 6, "chain_id": "10000", "wallet_supported": true},
            {"id": "solana:usdt", "address": "Es9vMFrzaCERmJfrF4H2FYD4KCoNkY11McCe8BenwNYB", "decimals": 6, "chain_id": "10000", "wallet_supported": true}
        ]))
        .bind(vec![8u8; 32])
        .fetch_all(&acting_as(&self.pool, "deypay_provider_worker"))
        .await
        .unwrap();
        assert!(
            verdicts.contains(&("solana:usdc".to_owned(), "CATALOG_VERIFIED".to_owned())),
            "{verdicts:?}"
        );
    }

    /// A finalized Solana USDC transfer (an SPL instruction) to `recipient`.
    async fn solana_deposit(&self, signature: &str, recipient: &str, base_units: &str) -> Uuid {
        let (deposit, disposition): (Option<Uuid>, String) = sqlx::query_as(
            "SELECT deposit_id, disposition FROM deposits.record_chain_transfer('solana', $1, 'ix:2.1', $2, $3,
                 NULL, $4, '250000000', 40, true, 'rpc:solana:transaction:fixture', $5, now())",
        )
        .bind(signature)
        .bind(SOLANA_USDC)
        .bind(recipient)
        .bind(base_units)
        .bind(vec![0x45u8; 32])
        .fetch_one(&self.pool)
        .await
        .unwrap();
        deposit.unwrap_or_else(|| panic!("no deposit recorded for {signature}: {disposition}"))
    }

    /// A 15,000 NGN on-ramp quote for 9.95 USDC with the 0.05 fee.
    async fn onramp_quote(&self, customer: &Customer) -> PaymentQuote {
        self.onramp_quote_on(customer, "polygon").await
    }

    async fn onramp_quote_on(&self, customer: &Customer, network: &str) -> PaymentQuote {
        let provider = Onswitch {
            quote: Mutex::new(Some(Quote {
                rate: "1500".into(),
                expires_at: None,
                source: amount("15000", "NGN"),
                destination: amount("9.95", "USDC"),
                fee: None,
                developer_fee: Some(if network == "solana" {
                    solana_fee_line("0.05")
                } else {
                    fee_line("0.05")
                }),
            })),
            ..Onswitch::default()
        };
        self.quote(
            customer,
            QuoteInput {
                kind: PaymentKind::Onramp,
                asset: "USDC",
                network,
                to_asset: None,
                amount: "15000",
                exact_output: false,
                beneficiary: None,
            },
            provider,
        )
        .await
        .unwrap()
    }

    async fn provider_reference(&self, order: Uuid) -> Uuid {
        sqlx::query_scalar("SELECT provider_reference FROM payments.payment_orders WHERE id = $1")
            .bind(order)
            .fetch_one(&self.pool)
            .await
            .unwrap()
    }
}

/// OnSwitch's on-ramp record: awaiting the NGN transfer (with bank
/// instructions), or another status with the delivery hash.
fn onramp_record(status: &str, hash: Option<String>) -> PaymentRecord {
    PaymentRecord {
        reference: String::new(),
        status: status.into(),
        kind: "ONRAMP".into(),
        rate: Some("1500".into()),
        source: Some(amount("15000", "NGN")),
        destination: Some(amount("9.95", "USDC")),
        developer_fee: Some(fee_line("0.05")),
        deposit: (status == "AWAITING_DEPOSIT").then(|| Deposit {
            amount: "15000".into(),
            expires_at: Some("2099-01-01T00:00:00Z".into()),
            account_number: Some("9876543210".into()),
            account_name: Some("OnSwitch Collections".into()),
            bank_code: Some("100".into()),
            bank_name: Some("Collection Bank".into()),
            ..Deposit::default()
        }),
        hash,
        explorer_url: None,
        session_id: None,
    }
}

// ---------------------------------------------------------------------------
// Test doubles
// ---------------------------------------------------------------------------

/// OnSwitch's documented payment answers, scripted per test.
#[derive(Default)]
struct Onswitch {
    quote: Mutex<Option<Quote>>,
    /// The error a quote meets instead, when set.
    quote_error: Mutex<Option<ProviderError>>,
    /// Every quote request received, to check exactly what was sent.
    quoted: std::sync::Arc<Mutex<Vec<QuoteRequest>>>,
    initiation: Mutex<Option<Result<PaymentRecord, ProviderError>>>,
    initiated: std::sync::Arc<Mutex<Vec<InitiateRequest>>>,
    status: Mutex<Option<PaymentRecord>>,
    /// The answer to `POST /payment/confirm` (DEC-059), and each reference
    /// it was sent for.
    confirmation: Mutex<Option<Result<String, ProviderError>>>,
    confirmed: std::sync::Arc<Mutex<Vec<Uuid>>>,
    history_failure: Option<(u32, ProviderError)>,
    balances: Vec<(String, String)>,
    revenue_history: Mutex<Vec<ProviderTransfer>>,
}

fn evidenced<T>(value: T, byte: u8) -> Evidenced<T> {
    Evidenced {
        value,
        sha256: [byte; 32],
    }
}

fn unavailable() -> ProviderError {
    ProviderError::new(ProviderErrorKind::Unavailable, Delivery::Answered)
}

impl PaymentProvider for Onswitch {
    async fn quote(&self, request: &QuoteRequest) -> Result<Evidenced<Quote>, ProviderError> {
        self.quoted.lock().unwrap().push(request.clone());
        if let Some(error) = *self.quote_error.lock().unwrap() {
            return Err(error);
        }
        self.quote
            .lock()
            .unwrap()
            .clone()
            .map(|q| evidenced(q, 0x11))
            .ok_or_else(unavailable)
    }

    async fn initiate(
        &self,
        request: &InitiateRequest,
    ) -> Result<Evidenced<PaymentRecord>, ProviderError> {
        self.initiated.lock().unwrap().push(request.clone());
        let answer = self
            .initiation
            .lock()
            .unwrap()
            .clone()
            .unwrap_or(Err(ProviderError::new(
                ProviderErrorKind::Timeout,
                Delivery::Uncertain,
            )));
        answer.map(|mut record| {
            record.reference = request.reference().to_string();
            evidenced(record, 0x12)
        })
    }

    async fn payment(
        &self,
        reference: Uuid,
    ) -> Result<Evidenced<Option<PaymentRecord>>, ProviderError> {
        let record = self.status.lock().unwrap().clone().map(|mut record| {
            record.reference = reference.to_string();
            record
        });
        Ok(evidenced(record, 0x13))
    }

    async fn confirm_payment(&self, reference: Uuid) -> Result<Evidenced<String>, ProviderError> {
        self.confirmed.lock().unwrap().push(reference);
        self.confirmation
            .lock()
            .unwrap()
            .clone()
            .unwrap_or(Err(ProviderError::new(
                ProviderErrorKind::Timeout,
                Delivery::Uncertain,
            )))
            .map(|status| evidenced(status, 0x1c))
    }

    async fn payment_history(
        &self,
        _: u32,
    ) -> Result<Evidenced<(Vec<String>, bool)>, ProviderError> {
        Ok(evidenced((Vec::new(), false), 0x14))
    }

    async fn institutions(
        &self,
        country: &str,
    ) -> Result<Evidenced<Vec<ProviderInstitution>>, ProviderError> {
        assert_eq!(country, "NG");
        Ok(evidenced(directory(), 0x15))
    }

    async fn resolve_account(
        &self,
        _: &str,
        bank_code: &str,
        account_number: &str,
    ) -> Result<Evidenced<Option<ResolvedAccount>>, ProviderError> {
        let known = bank_code == GTBANK && account_number == "0123456789";
        Ok(evidenced(
            known.then(|| ResolvedAccount {
                account_number: account_number.into(),
                account_name: "ADA OBI".into(),
            }),
            0x16,
        ))
    }

    async fn wallet(&self, wallet: &str) -> Result<Evidenced<WalletRecord>, ProviderError> {
        Ok(evidenced(
            WalletRecord {
                id: wallet.into(),
                addresses: vec![
                    ("POLYGON".into(), REVENUE_ADDRESS.replacen('e', "E", 1)),
                    ("SOLANA".into(), REVENUE_SOLANA.into()),
                ],
            },
            0x17,
        ))
    }

    async fn wallet_balance(
        &self,
        _: &str,
    ) -> Result<Evidenced<Vec<(String, String)>>, ProviderError> {
        Ok(evidenced(
            if self.balances.is_empty() {
                vec![("polygon:usdc".into(), "0.05".into())]
            } else {
                self.balances.clone()
            },
            0x18,
        ))
    }
}

impl TransferProvider for Onswitch {
    async fn balance(&self, _: &str) -> Result<Vec<(String, String)>, ProviderError> {
        Err(unavailable())
    }

    async fn transfer(
        &self,
        _: &str,
        _: &str,
        _: &str,
        _: &str,
    ) -> Result<Evidenced<ProviderTransfer>, ProviderError> {
        panic!("the payments lane never sends a transfer itself");
    }

    async fn lookup(
        &self,
        _: &str,
        _: &str,
    ) -> Result<Evidenced<Option<ProviderTransfer>>, ProviderError> {
        Err(unavailable())
    }

    async fn history(
        &self,
        _: &str,
        page: u32,
    ) -> Result<Evidenced<(Vec<ProviderTransfer>, bool)>, ProviderError> {
        if let Some((failed_page, error)) = self.history_failure
            && page == failed_page
        {
            return Err(error);
        }
        let records = self.revenue_history.lock().unwrap();
        let offset = (page as usize - 1) * 100;
        let batch: Vec<_> = records.iter().skip(offset).take(100).cloned().collect();
        let more = batch.len() == 100 || self.history_failure.is_some();
        Ok(evidenced((batch, more), 0x19))
    }

    async fn fee_estimate(
        &self,
        _: &str,
        _: &str,
        _: &str,
    ) -> Result<Evidenced<String>, ProviderError> {
        Err(unavailable())
    }
}

/// The funding transfer's provider: the customer wallet holds enough, the
/// transfer is accepted and found successful with its hash.
struct Funding;

fn hash(n: u8) -> String {
    format!("0x{}", format!("{n:02x}").repeat(32))
}

fn funding_send(status: &str, tx: Option<String>) -> ProviderTransfer {
    ProviderTransfer {
        reference: Some(Uuid::from_u128(0xF0F0).to_string()),
        kind: Some("transfer".into()),
        status: Some(status.into()),
        asset: Some("polygon:usdc".into()),
        amount: Some("10".into()),
        receiver: Some(PROVIDER_DEPOSIT.into()),
        transaction_hash: tx,
        input: vec![("polygon:usdc".into(), "10".into())],
        output: vec![("polygon:usdc".into(), "10".into())],
        fee: vec![("polygon:usdc".into(), "0.181067".into())],
        ..ProviderTransfer::default()
    }
}

impl TransferProvider for Funding {
    async fn balance(&self, _: &str) -> Result<Vec<(String, String)>, ProviderError> {
        Ok(vec![("polygon:usdc".into(), "100".into())])
    }

    async fn transfer(
        &self,
        _: &str,
        _: &str,
        _: &str,
        _: &str,
    ) -> Result<Evidenced<ProviderTransfer>, ProviderError> {
        Ok(evidenced(funding_send("processing", None), 1))
    }

    async fn lookup(
        &self,
        _: &str,
        _: &str,
    ) -> Result<Evidenced<Option<ProviderTransfer>>, ProviderError> {
        Ok(evidenced(
            Some(funding_send("successful", Some(hash(0xf1)))),
            2,
        ))
    }

    async fn history(
        &self,
        _: &str,
        _: u32,
    ) -> Result<Evidenced<(Vec<ProviderTransfer>, bool)>, ProviderError> {
        Ok(evidenced((Vec::new(), false), 3))
    }

    async fn fee_estimate(
        &self,
        _: &str,
        _: &str,
        _: &str,
    ) -> Result<Evidenced<String>, ProviderError> {
        Ok(evidenced("0.181067".into(), 4))
    }
}

/// The chain: one transaction's transfers and the custodial balance.
struct Chain(ChainReport, &'static str);

impl ChainTransferSource for Chain {
    fn serves(&self, network: &str) -> bool {
        network == "polygon"
    }

    async fn inspect(&self, _: &VerificationTarget) -> Result<ChainEvidence, SourceError> {
        Ok(ChainEvidence {
            report: self.0.clone(),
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

fn final_transfer(recipient: &str, amount: &str) -> ChainReport {
    ChainReport::Included {
        transfers: vec![ChainTransfer {
            transfer_index: "log:4".into(),
            token_contract: POLYGON_USDC.into(),
            recipient: recipient.into(),
            memo: None,
            amount_base_units: amount.into(),
            block_reference: "70000000".into(),
            confirmations: None,
            finalized: true,
        }],
        transaction_final: true,
    }
}

fn amount(value: &str, currency: &str) -> Amount {
    Amount {
        amount: value.into(),
        currency: currency.into(),
        network: None,
    }
}

fn fee_line(value: &str) -> FeeLine {
    FeeLine {
        amount: value.into(),
        currency: "USDC".into(),
        network: None,
        recipient: Some(REVENUE_ADDRESS.into()),
    }
}

/// The developer fee as stated on a Solana route: paid to the Solana revenue
/// recipient (a Polygon recipient there is refused as undisclosed).
fn solana_fee_line(value: &str) -> FeeLine {
    FeeLine {
        recipient: Some(REVENUE_SOLANA.into()),
        ..fee_line(value)
    }
}

/// An on-ramp record on the Solana route.
fn solana_onramp_record(status: &str, hash: Option<String>) -> PaymentRecord {
    PaymentRecord {
        developer_fee: Some(solana_fee_line("0.05")),
        ..onramp_record(status, hash)
    }
}

/// OnSwitch's off-ramp quote: 10 USDC to 15,000 NGN with the 0.5 % fee.
fn offramp_quote() -> Quote {
    Quote {
        rate: "1500".into(),
        expires_at: None,
        source: amount("10", "USDC"),
        destination: amount("15000", "NGN"),
        fee: None,
        developer_fee: Some(fee_line("0.05")),
    }
}

fn offramp_record(status: &str) -> PaymentRecord {
    PaymentRecord {
        reference: String::new(),
        status: status.into(),
        kind: "OFFRAMP".into(),
        rate: Some("1500".into()),
        source: Some(amount("10", "USDC")),
        destination: Some(amount("15000", "NGN")),
        developer_fee: Some(fee_line("0.05")),
        deposit: Some(Deposit {
            amount: "10".into(),
            address: Some(PROVIDER_DEPOSIT.into()),
            asset: Some("polygon:usdc".into()),
            ..Deposit::default()
        }),
        hash: None,
        explorer_url: None,
        session_id: None,
    }
}

fn pay_anyone(beneficiary: Uuid) -> QuoteInput<'static> {
    QuoteInput {
        kind: PaymentKind::PayAnyone,
        asset: "USDC",
        network: "polygon",
        to_asset: None,
        amount: "10",
        exact_output: false,
        beneficiary: Some(beneficiary),
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_recipient_verified_for_one_payment_is_never_listed_as_saved(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 100_000_000).await;

    // Not kept: verified and usable for its payment, never a saved account,
    // whatever happens to the payment afterwards. Nothing depends on the
    // browser removing it later.
    let once = world.verified_recipient(&alice, false).await;
    assert!(!once.saved);
    assert!(
        world
            .service
            .beneficiaries(alice.id)
            .await
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        world.service.beneficiary(alice.id, once.id).await,
        Err(PaymentError::NotFound)
    );
    let (removed, saved): (bool, bool) = sqlx::query_as(
        "SELECT removed_at IS NOT NULL, saved FROM payments.bank_beneficiaries WHERE id = $1",
    )
    .bind(once.id)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        (removed, saved),
        (false, false),
        "kept, unlisted, for the payment's record"
    );
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM audit.audit_events WHERE action = 'BENEFICIARY_VERIFIED_FOR_PAYMENT'"
        )
        .await,
        1
    );

    // Asked to keep the same account later: it becomes saved and listed.
    let kept = world.verified_recipient(&alice, true).await;
    assert_eq!((kept.id, kept.saved), (once.id, true));
    let listed: Vec<Uuid> = world
        .service
        .beneficiaries(alice.id)
        .await
        .unwrap()
        .into_iter()
        .map(|b| b.id)
        .collect();
    assert_eq!(listed, vec![once.id]);

    // Paying a saved account once more without "keep" never unsaves it.
    let again = world.verified_recipient(&alice, false).await;
    assert_eq!((again.id, again.saved), (once.id, true));
    assert_eq!(
        world.service.beneficiaries(alice.id).await.unwrap().len(),
        1
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn fee_bearing_payments_need_a_verified_recipient_and_conversions_carry_no_fee(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer(1, 100_000_000).await;
    let onramp = || QuoteInput {
        kind: PaymentKind::Onramp,
        asset: "USDC",
        network: "polygon",
        to_asset: None,
        amount: "15000",
        exact_output: false,
        beneficiary: None,
    };
    // Nothing is priced or activated yet: every product is closed.
    assert_eq!(
        world
            .store
            .request_quote(alice.id, &alice.session, &onramp())
            .await,
        Err(PaymentError::NotEnabled)
    );
    world.configure().await;
    // Priced at 0.5 % but no revenue recipient: fee-bearing quotes fail closed.
    assert_eq!(
        world
            .store
            .request_quote(alice.id, &alice.session, &onramp())
            .await,
        Err(PaymentError::RevenueUnavailable)
    );
    // A configured but unverified wallet is still closed.
    world.configure_revenue().await;
    assert_eq!(
        world
            .store
            .request_quote(alice.id, &alice.session, &onramp())
            .await,
        Err(PaymentError::RevenueUnavailable)
    );
    // A conversion carries no developer fee and needs no recipient.
    let provider = Onswitch {
        quote: Mutex::new(Some(Quote {
            rate: "0.999".into(),
            expires_at: None,
            source: amount("10", "USDC"),
            destination: amount("9.99", "USDT"),
            fee: None,
            developer_fee: None,
        })),
        ..Onswitch::default()
    };
    let sent = provider.quoted.clone();
    let conversion = world
        .quote(
            &alice,
            QuoteInput {
                kind: PaymentKind::Conversion,
                asset: "USDC",
                network: "polygon",
                to_asset: Some("USDT"),
                amount: "10",
                exact_output: false,
                beneficiary: None,
            },
            provider,
        )
        .await
        .unwrap();
    assert_eq!((conversion.fee_bps, conversion.fee.as_deref()), (0, None));
    assert_eq!(conversion.destination.amount, "9.990000");
    assert_eq!(conversion.total_debit, "10.200000");
    assert!(conversion.challenge.is_some());
    assert!(matches!(
        sent.lock().unwrap().as_slice(),
        [QuoteRequest::Swap { .. }]
    ));
    let payload: Value = scalar(
        &world.pool,
        "SELECT payload FROM payments.provider_requests WHERE payload ->> 'endpoint' = 'swap/quote'",
    )
    .await;
    assert!(payload.get("developer_fee").is_none() && payload.get("developer_recipient").is_none());

    // Once the provider confirms the wallet reports the address, the
    // on-ramp quote carries exactly 0.5 and the recipient.
    world.verify_revenue().await;
    let request = world
        .store
        .request_quote(alice.id, &alice.session, &onramp())
        .await
        .unwrap();
    let payload: Value = scalar(
        &world.pool,
        &format!("SELECT payload FROM payments.provider_requests WHERE id = '{request}'"),
    )
    .await;
    assert_eq!(payload["endpoint"], "onramp/quote");
    assert_eq!(payload["developer_fee"], "0.5");
    assert_eq!(payload["developer_recipient"], REVENUE_ADDRESS);
    assert_eq!(payload["amount"], "15000");

    // A recipient never names a customer address.
    assert_eq!(
        sqlstate(
            &world.pool,
            &format!(
                "UPDATE payments.revenue_recipients SET retired_at = now();
                 INSERT INTO payments.revenue_recipients(revenue_wallet_id, asset_network_id, address, approval_reference)
                 SELECT w.id, m.id, '{}', 'x' FROM payments.revenue_wallets w, wallets.asset_networks m
                 JOIN wallets.assets a ON a.id = m.asset_id JOIN wallets.networks n ON n.id = m.network_id
                 WHERE a.symbol = 'USDC' AND n.code = 'polygon'",
                alice.address
            )
        )
        .await
        .as_deref(),
        Some("PY007")
    );
    // The application role cannot configure revenue, pricing or activations.
    for sql in [
        "INSERT INTO payments.revenue_wallets(provider_id, environment, external_wallet_id, approval_reference)
         SELECT id, 'sandbox', 'bbbbbbbbbbbbbbbbbbbbbbbb', 'x' FROM integrations.providers",
        "INSERT INTO payments.pricing_policies(operation_type, developer_fee_bps, approval_reference)
         VALUES ('ONRAMP', 0, 'x')",
        "UPDATE payments.developer_fees SET status = 'COLLECTED'",
    ] {
        for role in ["deypay_app", "deypay_withdrawal_executor", "deypay_withdrawal_verifier"] {
            assert_eq!(sqlstate_as(&world.pool, role, sql).await.as_deref(), Some("42501"), "{role}: {sql}");
        }
    }
    // DEC-058: conversion may carry a fee, but only one policy is ever in
    // force: a second active row closes the product rather than guessing.
    // (Each call is rolled back, so the second runs in one batch.)
    assert_eq!(
        sqlstate(
            &world.pool,
            "INSERT INTO payments.pricing_policies(operation_type, developer_fee_bps, approval_reference)
             VALUES ('CONVERSION', 50, 'x')"
        )
        .await,
        None
    );
    assert_eq!(
        sqlstate(
            &world.pool,
            "INSERT INTO payments.pricing_policies(operation_type, developer_fee_bps, approval_reference)
             VALUES ('CONVERSION', 50, 'x'), ('CONVERSION', 0, 'y');
             SELECT withdrawals.pricing_policy('CONVERSION');"
        )
        .await
        .as_deref(),
        Some("PY006")
    );
    assert_eq!(world.violations().await, 0);
}

/// The fee-bearing off-ramp quote OnSwitch actually returns (production,
/// 2026-12-16): the fee is priced into the rate, and no fee field is sent.
fn offramp_quote_without_fee_fields() -> Quote {
    Quote {
        developer_fee: None,
        ..offramp_quote()
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn an_estimated_network_cost_never_exceeds_its_approved_maximum(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    // A fresh estimate of $0.05 and of $0.10, each with a 20 % buffer, against
    // an approved maximum of 0.10 USDC: 0.06 is reserved, 0.12 is refused.
    let cost = |usd: &'static str| {
        let pool = world.pool.clone();
        async move {
            let mut tx = pool.begin().await.unwrap();
            let schedule: Uuid = sqlx::query_scalar(
                "INSERT INTO payments.fee_schedules(operation_type, asset_id, network_fee_mode, network_fee_buffer_bps,
                     network_fee_max_minor, approval_reference)
                 SELECT 'WITHDRAWAL', id, 'PROVIDER_ESTIMATE', 2000, 100000, 'TEST-FIXTURE' FROM wallets.assets
                 WHERE symbol = 'USDC' RETURNING id",
            )
            .fetch_one(&mut *tx)
            .await
            .unwrap();
            sqlx::query(
                "INSERT INTO payments.network_fee_estimates(provider_id, environment, asset_network_id,
                     estimated_fee_usd, evidence_sha256)
                 SELECT p.id, integrations.declared_environment(), an.id, $1::numeric, decode(repeat('ab', 32), 'hex')
                 FROM integrations.providers p, wallets.asset_networks an
                 JOIN wallets.assets a ON a.id = an.asset_id JOIN wallets.networks n ON n.id = an.network_id
                 WHERE p.provider_code = 'ONSWITCH' AND a.symbol = 'USDC' AND n.code = 'polygon'",
            )
            .bind(usd)
            .execute(&mut *tx)
            .await
            .unwrap();
            let result: Result<String, sqlx::Error> = sqlx::query_scalar(
                "SELECT (withdrawals.network_fee(f, an.id, 6)).fee_minor::text
                 FROM payments.fee_schedules f, wallets.asset_networks an
                 JOIN wallets.assets a ON a.id = an.asset_id JOIN wallets.networks n ON n.id = an.network_id
                 WHERE f.id = $1 AND a.symbol = 'USDC' AND n.code = 'polygon'",
            )
            .bind(schedule)
            .fetch_one(&mut *tx)
            .await;
            tx.rollback().await.unwrap();
            result.map_err(|error| {
                error
                    .as_database_error()
                    .and_then(|db| db.code())
                    .map(|code| code.into_owned())
            })
        }
    };
    assert_eq!(cost("0.05").await, Ok("60000".to_owned()));
    assert_eq!(cost("0.10").await, Err(Some("WD012".to_owned())));

    // Only an estimate takes a maximum, and a recorded maximum never changes.
    assert_eq!(
        sqlstate(
            &world.pool,
            "INSERT INTO payments.fee_schedules(operation_type, asset_id, network_fee_mode, network_fee_fixed_minor,
                 network_fee_max_minor, approval_reference)
             SELECT 'WITHDRAWAL', id, 'FIXED', 1, 2, 'x' FROM wallets.assets WHERE symbol = 'USDC'"
        )
        .await
        .as_deref(),
        Some("23514")
    );
    assert!(
        sqlstate(
            &world.pool,
            "UPDATE payments.fee_schedules SET network_fee_max_minor = 1 WHERE operation_type = 'PAYMENT_FUNDING'"
        )
        .await
        .is_some()
    );
}

/// A recorded band: minimum, maximum, settlement time, and whether current.
type BandRow = (Option<String>, Option<String>, Option<String>, bool);

/// One NG/NGN corridor as OnSwitch's coverage lists it (DEC-058).
fn coverage(direction: &str, min: &str, max: &str) -> Value {
    json!([{
        "country": "NG",
        "currency": ["NGN"],
        "continent": "AFRICA",
        "default_channel": "BANK",
        "channel": ["BANK"],
        "direction": [direction],
        "settlement_time": { "BANK": "30-120 seconds" },
        "payout_limit": { "note": "USD notional per transaction", "BANK": { "min": min, "max": max } }
    }])
}

async fn record_coverage(
    world: &World,
    direction: &str,
    answer: Value,
) -> Result<Vec<(String, String, String, String)>, sqlx::Error> {
    // As the provider worker's own role: the grants are part of what is tested.
    sqlx::query_as(
        "SELECT country, currency, channel, change
         FROM integrations.record_provider_coverage('ONSWITCH', $1, $2, $3)",
    )
    .bind(direction)
    .bind(answer)
    .bind(vec![0x5a_u8; 32])
    .fetch_all(&acting_as(&world.pool, "deypay_provider_worker"))
    .await
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn provider_payout_bands_follow_the_provider_and_apply_only_while_fresh(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 100_000_000).await;
    let beneficiary = world.beneficiary(&alice).await;
    let answered = || Onswitch {
        quote: Mutex::new(Some(offramp_quote_without_fee_fields())),
        ..Onswitch::default()
    };
    let change = |rows: Vec<(String, String, String, String)>| {
        rows.into_iter()
            .map(|(country, currency, channel, change)| {
                format!("{country}/{currency}/{channel}:{change}")
            })
            .collect::<Vec<_>>()
    };

    // No band recorded: only DEYPAY's own limits apply.
    world
        .quote(&alice, pay_anyone(beneficiary), answered())
        .await
        .unwrap();

    // A $20 minimum refuses 10 USDC before the provider is asked, and names
    // the minimum so the customer can fix the amount.
    let rows = record_coverage(&world, "OFFRAMP", coverage("OFFRAMP", "$20", "$100,000"))
        .await
        .unwrap();
    assert_eq!(change(rows), ["NG/NGN/BANK:NEW"]);
    let untouched = Onswitch::default();
    let refused = world
        .quote(&alice, pay_anyone(beneficiary), untouched)
        .await;
    assert!(
        matches!(
            &refused,
            Err(PaymentError::BelowProviderMinimum(Some(20_000_000)))
        ),
        "{refused:?}"
    );
    // The NGN side was entered: the band is checked on the provider's answer.
    let exact = QuoteInput {
        amount: "15000",
        exact_output: true,
        ..pay_anyone(beneficiary)
    };
    let refused = world.quote(&alice, exact, answered()).await;
    assert!(
        matches!(
            &refused,
            Err(PaymentError::BelowProviderMinimum(Some(20_000_000)))
        ),
        "{refused:?}"
    );

    // The provider lowers its minimum to $0.20 and later restores $1: each
    // statement replaces the last and the history is kept.
    let rows = record_coverage(&world, "OFFRAMP", coverage("OFFRAMP", "$0.20", "$100,000"))
        .await
        .unwrap();
    assert_eq!(change(rows), ["NG/NGN/BANK:CHANGED"]);
    let rows = record_coverage(&world, "OFFRAMP", coverage("OFFRAMP", "$1", "$100,000"))
        .await
        .unwrap();
    assert_eq!(change(rows), ["NG/NGN/BANK:CHANGED"]);
    let rows = record_coverage(&world, "OFFRAMP", coverage("OFFRAMP", "$1", "$100,000"))
        .await
        .unwrap();
    assert_eq!(change(rows), ["NG/NGN/BANK:UNCHANGED"]);
    let history: Vec<BandRow> = sqlx::query_as(
        "SELECT min_usd::text, max_usd::text, settlement_time, retired_at IS NULL
         FROM integrations.provider_corridor_limits ORDER BY observed_at, id",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    let band = |min: &str, current| {
        (
            Some(min.to_owned()),
            Some("100000.000000".to_owned()),
            Some("30-120 seconds".to_owned()),
            current,
        )
    };
    assert_eq!(
        history,
        [
            band("20.000000", false),
            band("0.200000", false),
            band("1.000000", true)
        ]
    );
    // The quote shows the band and settlement time in force.
    let shown = world
        .quote(&alice, pay_anyone(beneficiary), answered())
        .await
        .unwrap();
    assert_eq!(shown.provider_min_usd.as_deref(), Some("1"));
    assert_eq!(shown.provider_max_usd.as_deref(), Some("100000"));
    assert_eq!(shown.settlement_time.as_deref(), Some("30-120 seconds"));

    // A $5 maximum refuses 10 USDC; the stricter of the two limits wins.
    record_coverage(&world, "OFFRAMP", coverage("OFFRAMP", "$1", "$5"))
        .await
        .unwrap();
    let refused = world
        .quote(&alice, pay_anyone(beneficiary), Onswitch::default())
        .await;
    assert!(
        matches!(
            &refused,
            Err(PaymentError::AboveProviderMaximum(Some(5_000_000)))
        ),
        "{refused:?}"
    );
    // An on-ramp band says nothing about cashing out.
    record_coverage(&world, "ONRAMP", coverage("ONRAMP", "$50", "$60"))
        .await
        .unwrap();

    // A band nobody has confirmed for over two hours is not applied.
    sqlx::query("ALTER TABLE integrations.provider_corridor_limits DISABLE TRIGGER provider_corridor_limit_guard")
        .execute(&world.pool)
        .await
        .unwrap();
    sqlx::query(
        "UPDATE integrations.provider_corridor_limits
         SET observed_at = observed_at - interval '3 hours', last_seen_at = last_seen_at - interval '3 hours',
             retired_at = retired_at - interval '3 hours'",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    sqlx::query("ALTER TABLE integrations.provider_corridor_limits ENABLE TRIGGER provider_corridor_limit_guard")
        .execute(&world.pool)
        .await
        .unwrap();
    world
        .quote(&alice, pay_anyone(beneficiary), answered())
        .await
        .unwrap();

    // A band that cannot be read exactly refuses the whole answer: nothing
    // is guessed and nothing changes.
    for (min, max) in [
        ("1 USD", "$5"),
        ("$1", "$1.0.0"),
        ("$1,00", "$5"),
        ("$6", "$5"),
        ("$1", "$0"),
    ] {
        let refused = record_coverage(&world, "OFFRAMP", coverage("OFFRAMP", min, max)).await;
        let code = refused
            .unwrap_err()
            .as_database_error()
            .and_then(|db| db.code())
            .map(|code| code.into_owned());
        assert_eq!(code.as_deref(), Some("PV006"), "{min} {max}");
    }
    let current: i64 = scalar(
        &world.pool,
        "SELECT count(*) FROM integrations.provider_corridor_limits WHERE retired_at IS NULL",
    )
    .await;
    assert_eq!(current, 2);

    // A recorded band never changes, and a corridor the provider stops
    // listing keeps no band.
    let edit = sqlx::query("UPDATE integrations.provider_corridor_limits SET min_usd = 0")
        .execute(&world.pool)
        .await;
    assert!(edit.is_err());
    let rows = record_coverage(&world, "OFFRAMP", json!([])).await.unwrap();
    assert_eq!(change(rows), ["NG/NGN/BANK:WITHDRAWN"]);

    // No runtime role but the provider worker records coverage.
    let denied = sqlx::query(
        "SELECT integrations.record_provider_coverage('ONSWITCH', 'OFFRAMP', '[]'::jsonb, decode(repeat('00', 32), 'hex'))",
    )
    .execute(&acting_as(&world.pool, "deypay_app"))
    .await;
    assert!(denied.is_err());
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_quote_without_fee_fields_is_an_estimate_the_initiation_must_confirm(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 100_000_000).await;
    let beneficiary = world.beneficiary(&alice).await;
    let quote = |provider| world.quote(&alice, pay_anyone(beneficiary), provider);
    let submit = |key: &'static str, quote: PaymentQuote, token: String| {
        let service = &world.service;
        let alice = &alice;
        async move {
            service
                .submit(alice.id, &alice.session, key, Some(&token), quote.id)
                .await
                .unwrap()
        }
    };

    // Accepted, not refused (PY016 before DEC-058): the policy's 0.5 % of the
    // 10 USDC paid is shown as an estimate, inside the amounts, never added.
    let provider = Onswitch {
        quote: Mutex::new(Some(offramp_quote_without_fee_fields())),
        ..Onswitch::default()
    };
    let estimated = quote(provider).await.unwrap();
    assert_eq!(estimated.fee.as_deref(), Some("0.050000"));
    assert_eq!(estimated.fee_evidence, "POLICY_ESTIMATE");
    assert_eq!(
        estimated.total_debit, "10.200000",
        "the fee is not charged twice"
    );
    assert_eq!(estimated.destination.amount, "15000.00");

    // The initiation states no fee either: nothing is funded and the whole
    // reservation returns.
    let token = world.confirm(&alice, estimated.challenge.unwrap()).await;
    let order = submit("fee-unknown-0001", estimated, token).await;
    let provider = Onswitch {
        initiation: Mutex::new(Some(Ok(PaymentRecord {
            developer_fee: None,
            ..offramp_record("AWAITING_DEPOSIT")
        }))),
        ..Onswitch::default()
    };
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(
        world.order_status(order.id).await,
        ("CANCELLED".into(), Some("PROVIDER_FEE_UNDISCLOSED".into()))
    );
    assert_eq!(
        world.balance(alice.id).await,
        ("100000000".into(), "0".into())
    );
    let funded: i64 = scalar(
        &world.pool,
        &format!(
            "SELECT count(*) FROM payments.withdrawals WHERE payment_order_id = '{}'",
            order.id
        ),
    )
    .await;
    assert_eq!(funded, 0);
    let fee: (String, Option<String>) = sqlx::query_as(
        "SELECT status, confirmed_minor::text FROM payments.developer_fees WHERE order_id = $1",
    )
    .bind(order.id)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(fee, ("NOT_EARNED".into(), None));

    // A fee above the estimate's ceiling, a zero fee, or one to another
    // recipient ends the order the same way, each with its own reason.
    for (n, (line, reason)) in [
        (fee_line("0.06"), "PROVIDER_FEE_EXCEEDS_AUTHORIZED"),
        (fee_line("0"), "PROVIDER_FEE_NOT_APPLIED"),
        (
            FeeLine {
                recipient: Some("0x00000000000000000000000000000000000000ee".into()),
                ..fee_line("0.05")
            },
            "PROVIDER_FEE_RECIPIENT_MISMATCH",
        ),
    ]
    .into_iter()
    .enumerate()
    {
        let provider = Onswitch {
            quote: Mutex::new(Some(offramp_quote_without_fee_fields())),
            ..Onswitch::default()
        };
        let quoted = quote(provider).await.unwrap();
        let token = world.confirm(&alice, quoted.challenge.unwrap()).await;
        let key = ["fee-check-0001", "fee-check-0002", "fee-check-0003"][n];
        let order = submit(key, quoted, token).await;
        let provider = Onswitch {
            initiation: Mutex::new(Some(Ok(PaymentRecord {
                developer_fee: Some(line),
                ..offramp_record("AWAITING_DEPOSIT")
            }))),
            ..Onswitch::default()
        };
        executor(&world, provider).run_once(10).await.unwrap();
        assert_eq!(
            world.order_status(order.id).await,
            ("CANCELLED".into(), Some(reason.into())),
            "{reason}"
        );
    }
    assert_eq!(
        world.balance(alice.id).await,
        ("100000000".into(), "0".into())
    );

    // The fee the initiation states is confirmed and funding proceeds; the
    // completion report need not repeat it: revenue is the confirmed amount.
    let provider = Onswitch {
        quote: Mutex::new(Some(offramp_quote_without_fee_fields())),
        ..Onswitch::default()
    };
    let quoted = quote(provider).await.unwrap();
    let token = world.confirm(&alice, quoted.challenge.unwrap()).await;
    let order = submit("fee-confirmed-0001", quoted, token).await;
    let provider = Onswitch {
        initiation: Mutex::new(Some(Ok(PaymentRecord {
            developer_fee: Some(fee_line("0.0499")),
            ..offramp_record("AWAITING_DEPOSIT")
        }))),
        ..Onswitch::default()
    };
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(world.order_status(order.id).await.0, "FUNDING");
    let confirmed: (Option<String>, Option<String>) = sqlx::query_as(
        "SELECT confirmed_minor::text, evidence FROM payments.developer_fees WHERE order_id = $1",
    )
    .bind(order.id)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        confirmed,
        (Some("49900".into()), Some("PROVIDER_INITIATION".into()))
    );
    let funding = WithdrawalExecutor::new(world.execution.clone(), Funding, 60);
    assert_eq!(funding.run_once(10).await.unwrap().submitted, 1);
    sqlx::query(
        "UPDATE payments.withdrawals SET next_check_at = now() WHERE payment_order_id = $1",
    )
    .bind(order.id)
    .execute(&world.pool)
    .await
    .unwrap();
    funding.run_once(10).await.unwrap();
    let verifier = WithdrawalVerifier::new(
        world.verification.clone(),
        vec![Chain(
            final_transfer(PROVIDER_DEPOSIT, "10000000"),
            "89818933",
        )],
    );
    assert_eq!(verifier.run_once(10).await.unwrap().settled, 1);
    let provider = Onswitch {
        status: Mutex::new(Some(PaymentRecord {
            hash: Some(hash(0xa2)),
            developer_fee: None,
            ..offramp_record("COMPLETED")
        })),
        ..Onswitch::default()
    };
    world.due_now(order.id).await;
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(world.order_status(order.id).await.0, "COMPLETED");
    let fee: (String, Option<String>) = sqlx::query_as(
        "SELECT status, earned_minor::text FROM payments.developer_fees WHERE order_id = $1",
    )
    .bind(order.id)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(fee, ("EARNED".into(), Some("49900".into())));
    assert_eq!(world.platform("4130").await, "49900");
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_conversion_carries_the_approved_fee_and_never_funds_a_worse_output(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    // The approved 0.5 % conversion policy replaces the 0 % one.
    for sql in [
        "UPDATE payments.pricing_policies SET retired_at = now() WHERE operation_type = 'CONVERSION'",
        "INSERT INTO payments.pricing_policies(operation_type, developer_fee_bps, approval_reference)
         VALUES ('CONVERSION', 50, 'TEST-FIXTURE')",
    ] {
        sqlx::query(sql).execute(&world.pool).await.unwrap();
    }
    let alice = world.customer(1, 100_000_000).await;
    let convert = || QuoteInput {
        kind: PaymentKind::Conversion,
        asset: "USDC",
        network: "polygon",
        to_asset: Some("USDT"),
        amount: "10",
        exact_output: false,
        beneficiary: None,
    };
    let swap_quote = || Quote {
        rate: "0.999".into(),
        expires_at: None,
        source: amount("10", "USDC"),
        destination: amount("9.99", "USDT"),
        fee: None,
        developer_fee: None,
    };
    let provider = Onswitch {
        quote: Mutex::new(Some(swap_quote())),
        ..Onswitch::default()
    };
    let quoted = world.quote(&alice, convert(), provider).await.unwrap();
    // The swap quote cannot carry the fee, so the receivable amount is the
    // provider's less the fee at its ceiling (0.051001 at the swap's rate).
    assert_eq!(
        (quoted.fee_bps, quoted.fee.as_deref()),
        (50, Some("0.050000"))
    );
    assert_eq!(quoted.fee_evidence, "POLICY_ESTIMATE");
    assert_eq!(quoted.destination.amount, "9.939050");
    assert_eq!(quoted.total_debit, "10.200000");
    let payload: Value = scalar(
        &world.pool,
        "SELECT payload FROM payments.provider_requests WHERE payload ->> 'endpoint' = 'swap/quote'",
    )
    .await;
    assert!(
        payload.get("developer_fee").is_none(),
        "the swap quote contract has no fee field"
    );

    let token = world.confirm(&alice, quoted.challenge.unwrap()).await;
    let order = world
        .service
        .submit(
            alice.id,
            &alice.session,
            "convert-fee-0001",
            Some(&token),
            quoted.id,
        )
        .await
        .unwrap();
    let kind: String = scalar(
        &world.pool,
        &format!(
            "SELECT operation_type FROM payments.developer_fees WHERE order_id = '{}'",
            order.id
        ),
    )
    .await;
    assert_eq!(kind, "CONVERSION");
    // The provider would deliver less than quoted once its fee applies:
    // nothing is funded.
    let record = |delivered: &str| PaymentRecord {
        kind: "SWAP".into(),
        rate: Some("0.999".into()),
        destination: Some(amount(delivered, "USDT")),
        ..offramp_record("AWAITING_DEPOSIT")
    };
    let provider = Onswitch {
        initiation: Mutex::new(Some(Ok(record("9.93")))),
        ..Onswitch::default()
    };
    let initiated = provider.initiated.clone();
    executor(&world, provider).run_once(10).await.unwrap();
    {
        let initiated = initiated.lock().unwrap();
        let [
            InitiateRequest::Swap {
                developer_fee: Some(fee),
                ..
            },
        ] = initiated.as_slice()
        else {
            panic!("one swap initiation with the fee");
        };
        assert_eq!(
            (fee.percent.as_str(), fee.recipient.as_str()),
            ("0.5", REVENUE_ADDRESS)
        );
    }
    assert_eq!(
        world.order_status(order.id).await,
        ("CANCELLED".into(), Some("PROVIDER_TERMS_CHANGED".into()))
    );
    assert_eq!(
        world.balance(alice.id).await,
        ("100000000".into(), "0".into())
    );

    // At least the quoted output, with the fee stated: funded, fee confirmed.
    let provider = Onswitch {
        quote: Mutex::new(Some(swap_quote())),
        ..Onswitch::default()
    };
    let quoted = world.quote(&alice, convert(), provider).await.unwrap();
    let token = world.confirm(&alice, quoted.challenge.unwrap()).await;
    let order = world
        .service
        .submit(
            alice.id,
            &alice.session,
            "convert-fee-0002",
            Some(&token),
            quoted.id,
        )
        .await
        .unwrap();
    let provider = Onswitch {
        initiation: Mutex::new(Some(Ok(record("9.94005")))),
        ..Onswitch::default()
    };
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(world.order_status(order.id).await.0, "FUNDING");
    let confirmed: Option<String> = scalar(
        &world.pool,
        &format!(
            "SELECT confirmed_minor::text FROM payments.developer_fees WHERE order_id = '{}'",
            order.id
        ),
    )
    .await;
    assert_eq!(confirmed.as_deref(), Some("50000"));
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_bank_payment_funds_the_provider_once_and_earns_then_collects_its_fee(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 100_000_000).await;
    let beneficiary = world.beneficiary(&alice).await;
    // A third-party account is paid through Pay Anyone, never cash-out.
    let mut cash_out = pay_anyone(beneficiary);
    cash_out.kind = PaymentKind::Offramp;
    assert_eq!(
        world
            .store
            .request_quote(alice.id, &alice.session, &cash_out)
            .await,
        Err(PaymentError::BeneficiaryInvalid)
    );

    let provider = Onswitch {
        quote: Mutex::new(Some(offramp_quote())),
        ..Onswitch::default()
    };
    let sent = provider.quoted.clone();
    let quote = world
        .quote(&alice, pay_anyone(beneficiary), provider)
        .await
        .unwrap();
    // The quote sent 0.5 and the verified recipient; the binding terms carry
    // the fee, the 0.20 execution-cost maximum and the total debit.
    let sent = sent.lock().unwrap().clone();
    let [
        QuoteRequest::Offramp {
            developer_fee: Some(fee),
            ..
        },
    ] = sent.as_slice()
    else {
        panic!("an off-ramp quote with the developer fee");
    };
    assert_eq!(
        (fee.percent.as_str(), fee.recipient.as_str()),
        ("0.5", REVENUE_ADDRESS)
    );
    assert_eq!(quote.kind, "PAY_ANYONE");
    assert_eq!(quote.fee_bps, 50);
    assert_eq!(quote.fee.as_deref(), Some("0.050000"));
    assert_eq!(quote.execution_cost, "0.200000");
    assert_eq!(quote.total_debit, "10.200000");
    assert_eq!(quote.destination.amount, "15000.00");
    assert_eq!(quote.account_name.as_deref(), Some("ADA OBI"));

    // Confirmed through Auth, then submitted: the whole debit is reserved.
    let token = world.confirm(&alice, quote.challenge.unwrap()).await;
    let order = world
        .service
        .submit(
            alice.id,
            &alice.session,
            "bank-pay-0001",
            Some(&token),
            quote.id,
        )
        .await
        .unwrap();
    assert_eq!(
        (order.kind.as_str(), order.status.as_str()),
        ("PAY_ANYONE", "ACCEPTED")
    );
    assert_eq!(
        world.balance(alice.id).await,
        ("89800000".into(), "10200000".into())
    );
    // The same key replays the same order; a token is never reusable.
    let replay = world
        .service
        .submit(
            alice.id,
            &alice.session,
            "bank-pay-0001",
            Some(&token),
            quote.id,
        )
        .await
        .unwrap();
    assert!(replay.replayed && replay.id == order.id);
    // DEC-057: the customer's own History row names the verified recipient,
    // says whose account it is and carries the naira paid out; the account
    // number stays masked. Another customer never sees it.
    let history = WithdrawalService::new(PgWithdrawals::new(acting_as(&world.pool, "deypay_app")));
    let rows = history
        .activity(alice.id, None, 10, &ActivityFilter::default())
        .await
        .unwrap();
    let row = rows.iter().find(|row| row.id == order.id).unwrap();
    assert_eq!(row.counterparty_name.as_deref(), Some("ADA OBI"));
    assert_eq!(
        row.counterparty_relationship.as_deref(),
        Some("THIRD_PARTY")
    );
    assert_eq!(
        row.fiat,
        Some(FiatLeg {
            currency: "NGN".into(),
            amount: "15000.00".into()
        })
    );
    assert!(
        row.counterparty
            .as_deref()
            .is_some_and(|text| text.ends_with("******6789") && !text.contains("0123456789"))
    );
    let named = ActivityFilter {
        search: Some("ada".into()),
        ..ActivityFilter::default()
    };
    assert!(
        history
            .activity(alice.id, None, 10, &named)
            .await
            .unwrap()
            .iter()
            .any(|row| row.id == order.id),
        "the recipient's name is searchable"
    );
    let bob = world.customer(2, 0).await;
    assert!(
        history
            .activity(bob.id, None, 10, &ActivityFilter::default())
            .await
            .unwrap()
            .iter()
            .all(|row| row.id != order.id)
    );

    // The provider lane initiates once, with DEYPAY's reference and the
    // authorized fee; the order then funds the provider's deposit address.
    let provider = Onswitch {
        initiation: Mutex::new(Some(Ok(offramp_record("AWAITING_DEPOSIT")))),
        ..Onswitch::default()
    };
    let initiated = provider.initiated.clone();
    let payments = executor(&world, provider);
    let report = payments.run_once(10).await.unwrap();
    assert_eq!(report.initiated, 1);
    {
        let initiated = initiated.lock().unwrap();
        let [
            InitiateRequest::Offramp {
                developer_fee: Some(fee),
                beneficiary,
                refund_address,
                ..
            },
        ] = initiated.as_slice()
        else {
            panic!("one off-ramp initiation");
        };
        assert_eq!(
            (fee.percent.as_str(), fee.recipient.as_str()),
            ("0.5", REVENUE_ADDRESS)
        );
        assert_eq!(beneficiary.account_number, "0123456789");
        assert_eq!(refund_address, &alice.address);
    }
    assert_eq!(world.order_status(order.id).await.0, "FUNDING");
    payments.run_once(10).await.unwrap();
    assert_eq!(initiated.lock().unwrap().len(), 1, "never initiated twice");

    // The funding transfer runs through the Batch 1 executor and verifier.
    let funding = WithdrawalExecutor::new(world.execution.clone(), Funding, 60);
    assert_eq!(funding.run_once(10).await.unwrap().submitted, 1);
    sqlx::query(
        "UPDATE payments.withdrawals SET next_check_at = now() WHERE payment_order_id = $1",
    )
    .bind(order.id)
    .execute(&world.pool)
    .await
    .unwrap();
    funding.run_once(10).await.unwrap();
    let verifier = WithdrawalVerifier::new(
        world.verification.clone(),
        vec![Chain(
            final_transfer(PROVIDER_DEPOSIT, "10000000"),
            "89818933",
        )],
    );
    assert_eq!(verifier.run_once(10).await.unwrap().settled, 1);
    assert_eq!(
        world.order_status(order.id).await,
        ("PROCESSING".into(), Some("FUNDED".into()))
    );
    // Alice paid 10 USDC and the actual 0.181067 cost of the 0.20 maximum;
    // DEYPAY took no service fee on the transfer and 1170 is untouched.
    assert_eq!(
        world.balance(alice.id).await,
        ("89818933".into(), "0".into())
    );
    assert_eq!(world.platform("1170").await, "0");
    assert_eq!(world.platform("4110").await, "0");
    assert_eq!(world.platform("5100").await, "0");

    // The provider reports completion with the fee it paid: earned, not
    // collected.
    let provider = Onswitch {
        status: Mutex::new(Some(PaymentRecord {
            hash: Some(hash(0xa1)),
            session_id: Some(NIP_SESSION.into()),
            ..offramp_record("COMPLETED")
        })),
        ..Onswitch::default()
    };
    world.due_now(order.id).await;
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(world.order_status(order.id).await.0, "COMPLETED");
    let fee: (String, Option<String>) = sqlx::query_as(
        "SELECT status, earned_minor::text FROM payments.developer_fees WHERE order_id = $1",
    )
    .bind(order.id)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(fee, ("EARNED".into(), Some("50000".into())));
    assert_eq!(world.platform("1180").await, "50000");
    assert_eq!(world.platform("4130").await, "50000");
    assert_eq!(world.platform("1150").await, "0");

    // The revenue wallet history shows the receipt; it is bound by the
    // payment's reference and collected only on final chain evidence.
    let reference: Uuid =
        sqlx::query_scalar("SELECT provider_reference FROM payments.payment_orders WHERE id = $1")
            .bind(order.id)
            .fetch_one(&world.pool)
            .await
            .unwrap();
    let receipt = ProviderTransfer {
        reference: Some(reference.to_string()),
        kind: Some("receive".into()),
        status: Some("successful".into()),
        asset: Some("polygon:usdc".into()),
        amount: Some("0.05".into()),
        receiver: Some(REVENUE_ADDRESS.into()),
        transaction_hash: Some(hash(0x5e)),
        ..ProviderTransfer::default()
    };
    let provider = Onswitch {
        revenue_history: Mutex::new(vec![receipt.clone()]),
        ..Onswitch::default()
    };
    sqlx::query("UPDATE payments.revenue_wallets SET history_checked_at = NULL")
        .execute(&world.pool)
        .await
        .unwrap();
    let report = executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(report.receipts, 1);
    assert_eq!(world.platform("1150").await, "0");
    let revenue = RevenueVerifier::new(
        PgRevenueVerification::new(acting_as(&world.pool, "deypay_withdrawal_verifier")),
        vec![Chain(final_transfer(REVENUE_ADDRESS, "50000"), "0")],
    );
    assert_eq!(revenue.run_once(10).await.unwrap().collected, 1);
    assert_eq!(world.platform("1150").await, "50000");
    assert_eq!(world.platform("1180").await, "0");
    assert_eq!(world.platform("4130").await, "50000");

    // The same receipt seen again is never counted twice, and a revenue
    // receipt never credits a customer.
    assert_eq!(replay_receipt(&world, receipt).await, 0);
    assert_eq!(world.platform("1150").await, "50000");
    let deposits: i64 = scalar(&world.pool, "SELECT count(*) FROM payments.deposits").await;
    assert_eq!(deposits, 0);
    assert_eq!(
        world.balance(alice.id).await,
        ("89818933".into(), "0".into())
    );
    // The order is the customer's receipt.
    let receipt = world.service.order(alice.id, order.id).await.unwrap();
    assert_eq!(receipt.stage, "completed");
    assert_eq!(receipt.fee.as_deref(), Some("0.050000"));
    assert_eq!(receipt.account_number_masked.as_deref(), Some("******6789"));
    // The bank's NIP session reference, exactly as the provider stated it.
    assert_eq!(receipt.bank_session_id.as_deref(), Some(NIP_SESSION));
    // Recorded once: a later, different value is audited and never replaces it.
    let again: String = sqlx::query_scalar(
        "SELECT withdrawals.record_bank_session($1, $2, '999999999999999999999999999999', $3)",
    )
    .bind(order.id)
    .bind(reference.to_string())
    .bind(vec![7u8; 32])
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(again, "MISMATCH");
    let receipt = world.service.order(alice.id, order.id).await.unwrap();
    assert_eq!(receipt.bank_session_id.as_deref(), Some(NIP_SESSION));
    assert_eq!(
        sqlstate(
            &world.pool,
            &format!(
                "UPDATE payments.payment_orders SET bank_session_id = NULL, \
                 bank_session_evidence_sha256 = NULL, bank_session_recorded_at = NULL WHERE id = '{}'",
                order.id
            )
        )
        .await
        .as_deref(),
        Some("55000")
    );
    assert_eq!(world.violations().await, 0);
}

const NIP_SESSION: &str = "184729305611082934715600428391";

#[sqlx::test(migrator = "MIGRATOR")]
async fn an_onramp_completes_only_once_the_deposit_pipeline_credits_its_delivery(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let operators = world.operators().await;
    let alice = world.customer(1, 0).await;
    // 15,000 NGN buys 9.95 USDC after the 0.05 fee, paid in USDC. Both
    // quotes come first: taking a quote runs the provider lane.
    let quote = world.onramp_quote(&alice).await;
    let early = world.onramp_quote(&alice).await;
    assert_eq!(quote.challenge, None);
    assert_eq!(quote.source.amount, "15000.00");
    assert_eq!(quote.destination.amount, "9.950000");
    assert_eq!(quote.fee.as_deref(), Some("0.050000"));
    // An on-ramp reserves nothing and takes no token.
    assert_eq!(
        world
            .service
            .submit(
                alice.id,
                &alice.session,
                "onramp-0001",
                Some(&"ab".repeat(32)),
                quote.id
            )
            .await
            .map(|o| o.id),
        Err(PaymentError::InvalidRequest)
    );
    let order = world
        .service
        .submit(alice.id, &alice.session, "onramp-0001", None, quote.id)
        .await
        .unwrap();
    let early = world
        .service
        .submit(alice.id, &alice.session, "onramp-0002", None, early.id)
        .await
        .unwrap()
        .id;
    assert_eq!(world.balance(alice.id).await, ("0".into(), "0".into()));

    // The provider's bank instructions become the order's.
    let provider = Onswitch {
        initiation: Mutex::new(Some(Ok(onramp_record("AWAITING_DEPOSIT", None)))),
        ..Onswitch::default()
    };
    executor(&world, provider).run_once(10).await.unwrap();
    let awaiting = world.service.order(alice.id, order.id).await.unwrap();
    assert_eq!(awaiting.status, "AWAITING_PAYMENT");
    let instructions = awaiting.payment_instructions.unwrap();
    assert_eq!(instructions["account_number"], "9876543210");
    assert_eq!(instructions["amount_minor"], "1500000");

    // The provider reports completion (its hash in upper case, as an EVM
    // hash may come). The fee is earned now (4120), but the order is only
    // finalizing: nothing is credited from the provider's answer.
    let provider = Onswitch {
        status: Mutex::new(Some(onramp_record(
            "COMPLETED",
            Some(format!("0x{}", "D1".repeat(32))),
        ))),
        ..Onswitch::default()
    };
    world.only_due(order.id).await;
    let lane = executor(&world, provider);
    lane.run_once(10).await.unwrap();
    assert_eq!(
        world.order_status(order.id).await,
        ("SETTLING".into(), Some("AWAITING_DELIVERY_CREDIT".into()))
    );
    let finalizing = world.service.order(alice.id, order.id).await.unwrap();
    assert_eq!(finalizing.stage, "finalizing");
    assert_eq!(finalizing.provider_status.as_deref(), Some("completed"));
    assert_eq!(
        finalizing.settlement_status.as_deref(),
        Some("awaiting_credit")
    );
    assert_eq!(finalizing.credited, Some(false));
    assert_eq!(finalizing.completed_at, None);
    assert_eq!(finalizing.refund, None);
    assert_eq!(
        world.activity_status(alice.id, order.id).await,
        "FINALIZING"
    );
    assert_eq!(world.balance(alice.id).await, ("0".into(), "0".into()));
    assert_eq!(world.platform("4120").await, "50000");
    assert_eq!(world.platform("1180").await, "50000");
    assert_eq!(world.events(order.id, "PAYMENT_SETTLING").await, 1);
    assert_eq!(world.events(order.id, "PAYMENT_COMPLETED").await, 0);
    let hints: Vec<(String, String)> = sqlx::query_as(
        "SELECT tx_hash, source FROM payments.deposit_recovery_hints WHERE recipient_address = $1",
    )
    .bind(&alice.address)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(hints, [(hash(0xd1), "PAYMENT_ORDER".to_owned())]);
    // The provider repeats its completion: nothing is recognized twice.
    assert_eq!(world.observe(order.id, "COMPLETED").await, "SETTLING");
    assert_eq!(world.order_status(order.id).await.0, "SETTLING");
    assert_eq!(world.platform("4120").await, "50000");

    // Chain evidence arrives but the deposit is not yet credited: still finalizing.
    let delivery = world
        .chain_deposit(&hash(0xd1), &alice.address, "9950000")
        .await;
    assert_eq!(world.deposit_status(delivery).await, "SCREENING");
    assert_eq!(world.order_status(order.id).await.0, "SETTLING");
    // A provider or reconciliation pass meanwhile reports it as not credited.
    let found = world.reconcile(&operators, 0).await;
    assert!(
        found.contains(&(
            "PAYMENT_DELIVERY_NOT_CREDITED".into(),
            format!("payment-order:{}", order.id)
        )),
        "{found:?}"
    );

    // The deposit pipeline credits it: only now is the order complete.
    world.credit(delivery, &operators).await;
    assert_eq!(
        world.order_status(order.id).await,
        ("COMPLETED".into(), Some("DELIVERY_CREDITED".into()))
    );
    let done = world.service.order(alice.id, order.id).await.unwrap();
    assert_eq!(done.stage, "completed");
    assert_eq!(done.credited, Some(true));
    assert_eq!(done.settlement_status.as_deref(), Some("credited"));
    assert!(done.completed_at.is_some());
    assert_eq!(world.activity_status(alice.id, order.id).await, "COMPLETED");
    assert_eq!(
        world.balance(alice.id).await,
        ("9950000".into(), "0".into())
    );
    assert_eq!(world.events(order.id, "PAYMENT_COMPLETED").await, 1);
    let transaction: String = sqlx::query_scalar(
        "SELECT t.status::text FROM payments.transactions t JOIN payments.payment_orders o
             ON o.transaction_id = t.id WHERE o.id = $1",
    )
    .bind(order.id)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(transaction, "COMPLETED");
    // A late duplicate completion changes nothing.
    assert_eq!(world.observe(order.id, "COMPLETED").await, "COMPLETED");
    assert_eq!(world.platform("4120").await, "50000");
    assert_eq!(
        world.balance(alice.id).await,
        ("9950000".into(), "0".into())
    );

    // The pipeline may credit a delivery before the provider reports it:
    // the order then completes as soon as the provider does.
    let ahead = world
        .chain_deposit(&hash(0xd2), &alice.address, "9950000")
        .await;
    world.credit(ahead, &operators).await;
    assert_eq!(world.order_status(early).await.0, "AWAITING_PAYMENT");
    let provider = Onswitch {
        status: Mutex::new(Some(onramp_record("COMPLETED", Some(hash(0xd2))))),
        ..Onswitch::default()
    };
    world.only_due(early).await;
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(
        world.order_status(early).await,
        ("COMPLETED".into(), Some("DELIVERY_CREDITED".into()))
    );
    assert_eq!(
        world.balance(alice.id).await,
        ("19900000".into(), "0".into())
    );
    assert_eq!(world.platform("4120").await, "100000");
    // EVM hashes compare in lower case; a Solana signature keeps its case.
    let canonical: (String, String) = sqlx::query_as(
        "SELECT deposits.canonical_tx_hash('EVM', $1), deposits.canonical_tx_hash('SOLANA', $2)",
    )
    .bind(format!("0x{}", "D1".repeat(32)))
    .bind(
        "5VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW",
    )
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(canonical.0, hash(0xd1));
    assert_eq!(
        canonical.1,
        "5VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW"
    );
    assert_eq!(world.violations().await, 0);
}

/// Batch 2's corrected settlement lifecycle on Solana: the provider's
/// completion (a base58 signature, case preserved) only finalizes the
/// order; it completes once the deposit pipeline credits that signature's
/// SPL transfer to the customer's Solana address.
#[sqlx::test(migrator = "MIGRATOR")]
async fn a_solana_onramp_completes_only_once_its_delivery_is_credited(pool: PgPool) {
    const SIGNATURE: &str =
        "5VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW";
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.enable_solana().await;
    world.verify_revenue().await;
    let operators = world.operators().await;
    let alice = world.customer_with(1, 0, Some(CUSTOMER_SOLANA)).await;
    let quote = world.onramp_quote_on(&alice, "solana").await;
    assert_eq!(quote.destination.amount, "9.950000");
    assert_eq!(quote.fee.as_deref(), Some("0.050000"));
    let order = match world
        .service
        .submit(alice.id, &alice.session, "onramp-sol-1", None, quote.id)
        .await
    {
        Ok(order) => order.id,
        Err(PaymentError::Unavailable) => panic!(
            "submit_payment failed: {}",
            world
                .database_error(
                    sqlx::query("SELECT withdrawals.submit_payment($1, $2, $3, $4, $5)")
                        .bind(alice.id)
                        .bind(&alice.session)
                        .bind("onramp-sol-1")
                        .bind(None::<&str>)
                        .bind(quote.id)
                )
                .await
        ),
        Err(other) => panic!("submit failed: {other:?}"),
    };
    let provider = Onswitch {
        initiation: Mutex::new(Some(Ok(solana_onramp_record("AWAITING_DEPOSIT", None)))),
        ..Onswitch::default()
    };
    let initiated = provider.initiated.clone();
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(initiated.lock().unwrap().len(), 1);
    assert_eq!(world.order_status(order).await.0, "AWAITING_PAYMENT");

    // The provider reports completion: finalizing, never credited from its answer.
    let provider = Onswitch {
        status: Mutex::new(Some(PaymentRecord {
            explorer_url: Some(format!("https://solscan.io/tx/{SIGNATURE}")),
            ..solana_onramp_record("COMPLETED", Some(SIGNATURE.into()))
        })),
        ..Onswitch::default()
    };
    world.only_due(order).await;
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(
        world.order_status(order).await,
        ("SETTLING".into(), Some("AWAITING_DELIVERY_CREDIT".into()))
    );
    assert_eq!(world.balance(alice.id).await, ("0".into(), "0".into()));
    let hints: Vec<(String, String)> = sqlx::query_as(
        "SELECT tx_hash, source FROM payments.deposit_recovery_hints WHERE recipient_address = $1",
    )
    .bind(CUSTOMER_SOLANA)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(hints, [(SIGNATURE.to_owned(), "PAYMENT_ORDER".to_owned())]);
    assert_eq!(world.events(order, "PAYMENT_COMPLETED").await, 0);

    // A transfer under a different signature never completes the order.
    let other = world
        .solana_deposit(
            "4VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW",
            CUSTOMER_SOLANA,
            "9950000",
        )
        .await;
    world.credit(other, &operators).await;
    assert_eq!(world.order_status(order).await.0, "SETTLING");

    // The signature's SPL transfer is recorded, then credited: only now complete.
    let delivery = world
        .solana_deposit(SIGNATURE, CUSTOMER_SOLANA, "9950000")
        .await;
    assert_eq!(world.deposit_status(delivery).await, "SCREENING");
    assert_eq!(world.order_status(order).await.0, "SETTLING");
    world.credit(delivery, &operators).await;
    assert_eq!(
        world.order_status(order).await,
        ("COMPLETED".into(), Some("DELIVERY_CREDITED".into()))
    );
    assert_eq!(world.events(order, "PAYMENT_COMPLETED").await, 1);
    assert_eq!(
        world.balance(alice.id).await,
        ("19900000".into(), "0".into())
    );
    // A repeated completion changes nothing.
    assert_eq!(world.observe(order, "COMPLETED").await, "COMPLETED");
    assert_eq!(world.events(order, "PAYMENT_COMPLETED").await, 1);
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_lost_initiation_is_never_sent_again_and_an_unsent_one_retries(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 100_000_000).await;
    let beneficiary = world.beneficiary(&alice).await;
    // Both quotes come first: taking a quote runs the provider lane, which
    // would otherwise initiate an order already submitted.
    let mut confirmed = Vec::new();
    for _ in 0..2 {
        let provider = Onswitch {
            quote: Mutex::new(Some(offramp_quote())),
            ..Onswitch::default()
        };
        let quote = world
            .quote(&alice, pay_anyone(beneficiary), provider)
            .await
            .unwrap();
        let token = world.confirm(&alice, quote.challenge.unwrap()).await;
        confirmed.push((quote.id, token));
    }
    let mut orders = Vec::new();
    for (key, (quote, token)) in ["bank-pay-1001", "bank-pay-1002"]
        .into_iter()
        .zip(confirmed)
    {
        orders.push(
            world
                .service
                .submit(alice.id, &alice.session, key, Some(&token), quote)
                .await
                .unwrap()
                .id,
        );
    }
    // A request that never left DEYPAY returns to ACCEPTED with a back-off;
    // nothing was created, so nothing is looked up.
    let provider = Onswitch {
        initiation: Mutex::new(Some(Err(ProviderError::new(
            ProviderErrorKind::Transport,
            Delivery::NotSent,
        )))),
        ..Onswitch::default()
    };
    let initiated = provider.initiated.clone();
    executor(&world, provider).run_once(1).await.unwrap();
    assert_eq!(initiated.lock().unwrap().len(), 1);
    let statuses: Vec<(String, Option<String>)> = sqlx::query_as(
        "SELECT status, status_reason FROM payments.payment_orders ORDER BY created_at",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert!(statuses.contains(&("ACCEPTED".into(), Some("PROVIDER_UNAVAILABLE".into()))));
    assert_eq!(orders.len(), 2);

    // A timeout may have created the payment: the order is looked up by its
    // reference, never initiated again, and the reservation stays.
    sqlx::query("UPDATE payments.payment_orders SET next_check_at = now()")
        .execute(&world.pool)
        .await
        .unwrap();
    let provider = Onswitch::default(); // initiation times out (uncertain)
    let initiated = provider.initiated.clone();
    let payments = executor(&world, provider);
    payments.run_once(10).await.unwrap();
    let sent_once = initiated.lock().unwrap().len();
    let after: Vec<(String, Option<String>)> = sqlx::query_as(
        "SELECT status, status_reason FROM payments.payment_orders ORDER BY created_at",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(sent_once, 2, "orders after the run: {after:?}");
    let unknown: i64 = scalar(
        &world.pool,
        "SELECT count(*) FROM payments.payment_orders WHERE status = 'INITIATION_UNKNOWN'",
    )
    .await;
    assert_eq!(unknown, 2);
    sqlx::query("UPDATE payments.payment_orders SET next_check_at = now()")
        .execute(&world.pool)
        .await
        .unwrap();
    payments.run_once(10).await.unwrap();
    assert_eq!(
        initiated.lock().unwrap().len(),
        sent_once,
        "never sent again"
    );
    assert_eq!(world.balance(alice.id).await.1, "20400000");

    // Not found is not proof the provider never accepted them: an hour of
    // absence changes nothing, and the reservation stays.
    // (The fixture ages the orders; the guard keeps created_at immutable.)
    let age = |hours: i32, lookups: i32| {
        let pool = world.pool.clone();
        async move {
            sqlx::raw_sql(&format!(
                "ALTER TABLE payments.payment_orders DISABLE TRIGGER guard_payment_order;
                 UPDATE payments.payment_orders SET created_at = now() - interval '{hours} hours',
                     check_attempts = {lookups}, next_check_at = now()
                 WHERE status IN ('INITIATION_UNKNOWN','UNDER_REVIEW');
                 ALTER TABLE payments.payment_orders ENABLE TRIGGER guard_payment_order;"
            ))
            .execute(&pool)
            .await
            .unwrap();
        }
    };
    age(1, 3).await;
    payments.run_once(10).await.unwrap();
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM payments.payment_orders WHERE status = 'INITIATION_UNKNOWN'"
        )
        .await,
        2
    );
    assert_eq!(world.balance(alice.id).await.1, "20400000");

    // After the bounded lookups (12, over at least two hours) they are held
    // for review with their reservations, never cancelled automatically.
    age(3, 12).await;
    payments.run_once(10).await.unwrap();
    for order in &orders {
        assert_eq!(
            world.order_status(*order).await,
            ("UNDER_REVIEW".into(), Some("INITIATION_UNRESOLVED".into()))
        );
        assert_eq!(world.events(*order, "PAYMENT_UNDER_REVIEW").await, 1);
        let shown = world.service.order(alice.id, *order).await.unwrap();
        assert_eq!(shown.stage, "under_review");
    }
    assert_eq!(
        world.balance(alice.id).await,
        ("79600000".into(), "20400000".into())
    );
    let authorized: i64 = scalar(
        &world.pool,
        "SELECT count(*) FROM payments.developer_fees WHERE status = 'AUTHORIZED'",
    )
    .await;
    assert_eq!(authorized, 2);
    // Held orders are still looked up; absence keeps them held.
    world.only_due(orders[0]).await;
    payments.run_once(10).await.unwrap();
    assert_eq!(world.order_status(orders[0]).await.0, "UNDER_REVIEW");
    assert_eq!(
        initiated.lock().unwrap().len(),
        sent_once,
        "never sent again"
    );

    // A record that appears after the absence proceeds exactly once, under
    // the quoted terms: one funding transfer, never a second.
    let provider = Onswitch {
        status: Mutex::new(Some(offramp_record("AWAITING_DEPOSIT"))),
        ..Onswitch::default()
    };
    let late = provider.initiated.clone();
    let found = executor(&world, provider);
    world.only_due(orders[0]).await;
    found.run_once(10).await.unwrap();
    assert_eq!(world.order_status(orders[0]).await.0, "FUNDING");
    world.only_due(orders[0]).await;
    found.run_once(10).await.unwrap();
    let fundings: i64 =
        sqlx::query_scalar("SELECT count(*) FROM payments.withdrawals WHERE payment_order_id = $1")
            .bind(orders[0])
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(fundings, 1);
    assert!(
        late.lock().unwrap().is_empty(),
        "a found record is never initiated again"
    );

    // The second is established as never created by two operators, with
    // the provider's written confirmation: cancelled and released whole,
    // then watched for a late record.
    let operators = world.operators().await;
    // An order with no unresolved initiation cannot be declared not created.
    assert_eq!(
        world
            .resolve(&operators, orders[0], "NOT_CREATED", None, None, None, None)
            .await,
        Err("Some(\"PY014\")".into())
    );
    assert_eq!(
        world
            .resolve(&operators, orders[1], "NOT_CREATED", None, None, None, None)
            .await
            .as_deref(),
        Ok("NOT_CREATED")
    );
    assert_eq!(
        world.order_status(orders[1]).await,
        ("CANCELLED".into(), Some("NOT_CREATED_CONFIRMED".into()))
    );
    assert_eq!(
        world.balance(alice.id).await,
        ("89800000".into(), "10200000".into())
    );
    let fee: String =
        sqlx::query_scalar("SELECT status FROM payments.developer_fees WHERE order_id = $1")
            .bind(orders[1])
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(fee, "NOT_EARNED");
    let shown = world.service.order(alice.id, orders[1]).await.unwrap();
    assert_eq!(
        shown.refund.map(|r| r.status).as_deref(),
        Some("not_required")
    );

    // A record that appears after cancellation is recorded, never funded,
    // and a duplicate observation adds nothing.
    for _ in 0..2 {
        world.only_due(orders[1]).await;
        found.run_once(10).await.unwrap();
    }
    assert_eq!(world.order_status(orders[1]).await.0, "CANCELLED");
    let records: Vec<(Uuid, String, String)> = sqlx::query_as(
        "SELECT id, order_status, provider_status FROM payments.payment_late_records WHERE order_id = $1",
    )
    .bind(orders[1])
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(records.len(), 1);
    assert_eq!(
        (records[0].1.as_str(), records[0].2.as_str()),
        ("CANCELLED", "AWAITING_DEPOSIT")
    );
    let funded: i64 =
        sqlx::query_scalar("SELECT count(*) FROM payments.withdrawals WHERE payment_order_id = $1")
            .bind(orders[1])
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(funded, 0);
    assert_eq!(
        world
            .events(orders[1], "PAYMENT_LATE_PROVIDER_RECORD")
            .await,
        1
    );
    assert!(late.lock().unwrap().is_empty());
    assert_eq!(
        world.balance(alice.id).await,
        ("89800000".into(), "10200000".into())
    );
    // Reconciliation reports it until operators close it with evidence.
    let reported = world.reconcile(&operators, 0).await;
    let key = format!("payment-late-record:{}", records[0].0);
    assert!(
        reported.contains(&("PAYMENT_LATE_PROVIDER_RECORD".into(), key.clone())),
        "{reported:?}"
    );
    assert_eq!(
        world
            .resolve(
                &operators,
                orders[1],
                "CLOSE_LATE_RECORD",
                None,
                Some(records[0].0),
                None,
                None
            )
            .await
            .as_deref(),
        Ok("CLOSE_LATE_RECORD")
    );
    let reported = world.reconcile(&operators, 1).await;
    assert!(!reported.iter().any(|(_, r)| r == &key), "{reported:?}");
    assert_eq!(world.platform("1180").await, "0");
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn an_initiation_interrupted_before_its_answer_is_looked_up_never_resent(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 100_000_000).await;
    let beneficiary = world.beneficiary(&alice).await;
    let provider = Onswitch {
        quote: Mutex::new(Some(offramp_quote())),
        ..Onswitch::default()
    };
    let quote = world
        .quote(&alice, pay_anyone(beneficiary), provider)
        .await
        .unwrap();
    let token = world.confirm(&alice, quote.challenge.unwrap()).await;
    let order = world
        .service
        .submit(
            alice.id,
            &alice.session,
            "bank-pay-3001",
            Some(&token),
            quote.id,
        )
        .await
        .unwrap()
        .id;
    // The lane claims the initiation, then stops before any answer is
    // recorded (a crash or restart): the lease runs out.
    let claimed: Vec<(Uuid, String)> =
        sqlx::query_as("SELECT order_id, action FROM withdrawals.payment_order_work(10, 30)")
            .fetch_all(&acting_as(&world.pool, "deypay_withdrawal_executor"))
            .await
            .unwrap();
    assert_eq!(claimed, [(order, "INITIATE".to_owned())]);
    sqlx::query("UPDATE payments.payment_orders SET locked_until = now() - interval '1 second' WHERE id = $1")
        .bind(order)
        .execute(&world.pool)
        .await
        .unwrap();
    // On restart it is uncertain: looked up by reference, never sent again.
    let provider = Onswitch::default();
    let initiated = provider.initiated.clone();
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(
        world.order_status(order).await,
        (
            "INITIATION_UNKNOWN".into(),
            Some("INITIATION_ANSWER_LOST".into())
        )
    );
    assert!(initiated.lock().unwrap().is_empty());
    assert_eq!(world.balance(alice.id).await.1, "10200000");
    // The provider's record is found: funded exactly once.
    let provider = Onswitch {
        status: Mutex::new(Some(offramp_record("AWAITING_DEPOSIT"))),
        ..Onswitch::default()
    };
    let initiated = provider.initiated.clone();
    let lane = executor(&world, provider);
    for _ in 0..2 {
        world.only_due(order).await;
        lane.run_once(10).await.unwrap();
    }
    assert_eq!(world.order_status(order).await.0, "FUNDING");
    assert!(initiated.lock().unwrap().is_empty());
    let fundings: i64 =
        sqlx::query_scalar("SELECT count(*) FROM payments.withdrawals WHERE payment_order_id = $1")
            .bind(order)
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(fundings, 1);
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_funded_payment_the_provider_fails_is_refunded_only_on_verified_evidence(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let operators = world.operators().await;
    let alice = world.customer(1, 100_000_000).await;
    let beneficiary = world.beneficiary(&alice).await;
    let order = world
        .funded_bank_payment(&alice, beneficiary, "bank-pay-2001")
        .await;
    assert_eq!(
        world.balance(alice.id).await,
        ("89818933".into(), "0".into())
    );

    // The provider fails it after funding. The stablecoins were spent on
    // the funding transfer: nothing is released, the fee is never earned,
    // and a refund case opens for the funded amount.
    let provider = Onswitch {
        status: Mutex::new(Some(offramp_record("FAILED"))),
        ..Onswitch::default()
    };
    world.only_due(order).await;
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(
        world.order_status(order).await,
        (
            "FAILED".into(),
            Some("PROVIDER_FAILED_REFUND_EXPECTED".into())
        )
    );
    // A duplicate failure observation opens nothing more.
    assert_eq!(world.observe(order, "FAILED").await, "FAILED");
    let (refund, status, expected, credited) = world.refund(order).await;
    assert_eq!(
        (status.as_str(), expected.as_str(), credited.as_str()),
        ("EXPECTED", "10000000", "0")
    );
    let address: String =
        sqlx::query_scalar("SELECT refund_address FROM payments.payment_refunds WHERE id = $1")
            .bind(refund)
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(address, alice.address);
    assert_eq!(world.events(refund, "PAYMENT_REFUND_EXPECTED").await, 1);
    assert_eq!(
        world.balance(alice.id).await,
        ("89818933".into(), "0".into())
    );
    let fee: String =
        sqlx::query_scalar("SELECT status FROM payments.developer_fees WHERE order_id = $1")
            .bind(order)
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(fee, "NOT_EARNED");
    assert_eq!(world.platform("4130").await, "0");
    assert_eq!(world.platform("1180").await, "0");
    let shown = world.service.order(alice.id, order).await.unwrap();
    assert_eq!(shown.stage, "failed");
    assert_eq!(shown.provider_status.as_deref(), Some("failed"));
    assert_eq!(
        shown.refund,
        Some(Refund {
            status: "expected".into(),
            expected: Some("10.000000".into()),
            credited: Some("0.000000".into()),
        })
    );
    assert_eq!(
        world.activity_status(alice.id, order).await,
        "REFUND_EXPECTED"
    );

    // A transfer of exactly that amount reaches the refund address: the
    // deposit pipeline credits it as a deposit, but amount, address and
    // timing alone never make it the refund.
    let returned = world
        .chain_deposit(&hash(0xe1), &alice.address, "10000000")
        .await;
    world.credit(returned, &operators).await;
    assert_eq!(
        world.balance(alice.id).await,
        ("99818933".into(), "0".into())
    );
    assert_eq!(world.refund(order).await.1, "EXPECTED");

    // Nothing linked within the window: overdue, reported in every
    // reconciliation period until resolved.
    sqlx::query(
        "UPDATE payments.payment_refunds SET due_at = now() - interval '1 second' WHERE id = $1",
    )
    .bind(refund)
    .execute(&world.pool)
    .await
    .unwrap();
    executor(&world, Onswitch::default())
        .run_once(10)
        .await
        .unwrap();
    assert_eq!(world.refund(order).await.1, "OVERDUE");
    assert_eq!(
        world.activity_status(alice.id, order).await,
        "REFUND_OVERDUE"
    );
    assert_eq!(world.events(refund, "PAYMENT_REFUND_OVERDUE").await, 1);
    let shown = world.service.order(alice.id, order).await.unwrap();
    assert_eq!(
        shown.refund.map(|r| r.status).as_deref(),
        Some("under_investigation")
    );
    let key = format!("payment-refund:{refund}");
    for period in [0, 30] {
        let reported = world.reconcile(&operators, period).await;
        assert!(
            reported.contains(&("PAYMENT_REFUND_OVERDUE".into(), key.clone())),
            "period {period}: {reported:?}"
        );
    }

    // The provider's evidence identifies the credited deposit as the refund:
    // two operators link it. The refund is credited; nothing is credited twice.
    assert_eq!(
        world
            .resolve(
                &operators,
                order,
                "LINK_REFUND_DEPOSIT",
                Some(refund),
                None,
                Some(returned),
                None
            )
            .await
            .as_deref(),
        Ok("LINK_REFUND_DEPOSIT")
    );
    let (_, status, _, credited) = world.refund(order).await;
    assert_eq!(
        (status.as_str(), credited.as_str()),
        ("CREDITED", "10000000")
    );
    assert_eq!(world.events(refund, "PAYMENT_REFUND_CREDITED").await, 1);
    assert_eq!(
        world.balance(alice.id).await,
        ("99818933".into(), "0".into())
    );
    let shown = world.service.order(alice.id, order).await.unwrap();
    assert_eq!(shown.refund.map(|r| r.status).as_deref(), Some("credited"));
    assert_eq!(world.activity_status(alice.id, order).await, "REFUNDED");
    // A credited refund takes no further link, and is no longer reported.
    assert_eq!(
        world
            .resolve(
                &operators,
                order,
                "LINK_REFUND_DEPOSIT",
                Some(refund),
                None,
                Some(returned),
                None
            )
            .await,
        Err("Some(\"PY014\")".into())
    );
    let reported = world.reconcile(&operators, 60).await;
    assert!(!reported.iter().any(|(_, r)| r == &key), "{reported:?}");
    assert_eq!(world.platform("4130").await, "0");
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_short_refund_is_partial_until_operators_resolve_it_with_evidence(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let operators = world.operators().await;
    let alice = world.customer(1, 100_000_000).await;
    let beneficiary = world.beneficiary(&alice).await;
    let order = world
        .funded_bank_payment(&alice, beneficiary, "bank-pay-2101")
        .await;
    assert_eq!(world.observe(order, "FAILED").await, "FAILED");
    let (refund, ..) = world.refund(order).await;

    // The returned transfer is final on chain but not yet credited: linked,
    // it is verifying, never credited early.
    let returned = world
        .chain_deposit(&hash(0xe2), &alice.address, "9800000")
        .await;
    // A deposit to another address is never accepted as the refund.
    let bob = world.customer(2, 0).await;
    let elsewhere = world
        .chain_deposit(&hash(0xe3), &bob.address, "10000000")
        .await;
    assert_eq!(
        world
            .resolve(
                &operators,
                order,
                "LINK_REFUND_DEPOSIT",
                Some(refund),
                None,
                Some(elsewhere),
                None
            )
            .await,
        Err("Some(\"PY014\")".into())
    );
    assert_eq!(
        world
            .resolve(
                &operators,
                order,
                "LINK_REFUND_DEPOSIT",
                Some(refund),
                None,
                Some(returned),
                None
            )
            .await
            .as_deref(),
        Ok("LINK_REFUND_DEPOSIT")
    );
    assert_eq!(world.refund(order).await.1, "VERIFYING");
    let shown = world.service.order(alice.id, order).await.unwrap();
    assert_eq!(shown.refund.map(|r| r.status).as_deref(), Some("verifying"));
    assert_eq!(
        world.balance(alice.id).await,
        ("89818933".into(), "0".into())
    );

    // Credited by the deposit pipeline: 9.80 of the 10 funded is partial.
    world.credit(returned, &operators).await;
    let (_, status, _, credited) = world.refund(order).await;
    assert_eq!((status.as_str(), credited.as_str()), ("PARTIAL", "9800000"));
    assert_eq!(
        world.balance(alice.id).await,
        ("99618933".into(), "0".into())
    );
    let shown = world.service.order(alice.id, order).await.unwrap();
    assert_eq!(
        shown.refund,
        Some(Refund {
            status: "partial".into(),
            expected: Some("10.000000".into()),
            credited: Some("9.800000".into()),
        })
    );
    let key = format!("payment-refund:{refund}");
    let reported = world.reconcile(&operators, 0).await;
    assert!(
        reported.contains(&("PAYMENT_REFUND_PARTIAL".into(), key.clone())),
        "{reported:?}"
    );
    // Closed only with an outcome and evidence, by two operators.
    assert_eq!(
        world
            .resolve(
                &operators,
                order,
                "CLOSE_REFUND",
                Some(refund),
                None,
                None,
                None
            )
            .await,
        Err("Some(\"PY014\")".into())
    );
    assert_eq!(
        world
            .resolve(
                &operators,
                order,
                "CLOSE_REFUND",
                Some(refund),
                None,
                None,
                Some("SHORTFALL_ACCEPTED")
            )
            .await
            .as_deref(),
        Ok("CLOSE_REFUND")
    );
    assert_eq!(world.refund(order).await.1, "RESOLVED");
    assert_eq!(world.events(refund, "PAYMENT_REFUND_RESOLVED").await, 1);
    let shown = world.service.order(alice.id, order).await.unwrap();
    assert_eq!(shown.refund.map(|r| r.status).as_deref(), Some("resolved"));
    let reported = world.reconcile(&operators, 1).await;
    assert!(!reported.iter().any(|(_, r)| r == &key), "{reported:?}");
    // Every action left an audit trail.
    let audited: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM audit.audit_events WHERE resource_id = $1
           AND action IN ('PAYMENT_RESOLUTION_REQUESTED','PAYMENT_RESOLUTION_APPROVED')",
    )
    .bind(order)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(audited, 4);
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn revenue_binds_only_unambiguous_receipts_and_late_payments_are_recorded(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let operators = world.operators().await;
    let alice = world.customer(1, 0).await;
    let mut orders = Vec::new();
    let mut quotes = Vec::new();
    for _ in 0..3 {
        quotes.push(world.onramp_quote(&alice).await);
    }
    for (n, quote) in quotes.iter().enumerate() {
        orders.push(
            world
                .service
                .submit(
                    alice.id,
                    &alice.session,
                    &format!("onramp-10{n}"),
                    None,
                    quote.id,
                )
                .await
                .unwrap()
                .id,
        );
    }
    let provider = Onswitch {
        initiation: Mutex::new(Some(Ok(onramp_record("AWAITING_DEPOSIT", None)))),
        ..Onswitch::default()
    };
    executor(&world, provider).run_once(10).await.unwrap();
    // Two complete at the provider (fees earned); the third expires unpaid.
    for (order, tx) in [(orders[0], 0xa1), (orders[1], 0xa2)] {
        let provider = Onswitch {
            status: Mutex::new(Some(onramp_record("COMPLETED", Some(hash(tx))))),
            ..Onswitch::default()
        };
        world.only_due(order).await;
        executor(&world, provider).run_once(10).await.unwrap();
        assert_eq!(world.order_status(order).await.0, "SETTLING");
    }
    assert_eq!(world.platform("4120").await, "100000");
    sqlx::query("UPDATE payments.payment_orders SET instructions_expire_at = now() - interval '1 hour' WHERE id = $1")
        .bind(orders[2])
        .execute(&world.pool)
        .await
        .unwrap();
    let provider = Onswitch {
        status: Mutex::new(Some(onramp_record("AWAITING_DEPOSIT", None))),
        ..Onswitch::default()
    };
    world.only_due(orders[2]).await;
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(world.order_status(orders[2]).await.0, "EXPIRED");

    // Revenue wallet receipts: one carries the first payment's hash and the
    // second's reference (two payments could claim it); one belongs to the
    // expired payment, whose fee was never earned; one to the second alone.
    let receipt = |tx: u8, order: Uuid| {
        let world = &world;
        async move {
            ProviderTransfer {
                reference: Some(world.provider_reference(order).await.to_string()),
                kind: Some("receive".into()),
                status: Some("successful".into()),
                asset: Some("polygon:usdc".into()),
                amount: Some("0.05".into()),
                receiver: Some(REVENUE_ADDRESS.into()),
                transaction_hash: Some(hash(tx)),
                ..ProviderTransfer::default()
            }
        }
    };
    for item in [
        receipt(0xa1, orders[1]).await,
        receipt(0x5c, orders[2]).await,
        receipt(0x5b, orders[1]).await,
    ] {
        assert_eq!(replay_receipt(&world, item).await, 1);
    }
    let matches: Vec<(String, String, Option<Uuid>)> = sqlx::query_as(
        "SELECT r.tx_hash, r.match_status, o.id FROM payments.revenue_receipts r
         LEFT JOIN payments.developer_fees f ON f.id = r.developer_fee_id
         LEFT JOIN payments.payment_orders o ON o.id = f.order_id
         ORDER BY r.observed_at, r.id",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        matches,
        [
            (hash(0xa1), "AMBIGUOUS".to_owned(), None),
            (hash(0x5c), "UNMATCHED".to_owned(), None),
            (hash(0x5b), "MATCHED".to_owned(), Some(orders[1])),
        ]
    );
    // Nothing is collected without final chain evidence, and the held
    // receipt is reported for reconciliation.
    assert_eq!(world.platform("1150").await, "0");
    let reported = world.reconcile(&operators, 0).await;
    assert!(
        reported
            .iter()
            .any(|(d, _)| d == "REVENUE_RECEIPT_AMBIGUOUS"),
        "{reported:?}"
    );

    // The customer pays the expired on-ramp late and the provider completes
    // it: the record is kept for review and the delivery queued for the
    // deposit pipeline; the order stays expired and earns no fee.
    for _ in 0..2 {
        let provider = Onswitch {
            status: Mutex::new(Some(onramp_record("COMPLETED", Some(hash(0xc3))))),
            ..Onswitch::default()
        };
        world.only_due(orders[2]).await;
        executor(&world, provider).run_once(10).await.unwrap();
    }
    assert_eq!(world.order_status(orders[2]).await.0, "EXPIRED");
    let late: Vec<(String, String)> = sqlx::query_as(
        "SELECT order_status, provider_status FROM payments.payment_late_records WHERE order_id = $1",
    )
    .bind(orders[2])
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(late, [("EXPIRED".to_owned(), "COMPLETED".to_owned())]);
    let hints: Vec<String> = sqlx::query_scalar(
        "SELECT tx_hash FROM payments.deposit_recovery_hints WHERE source = 'PAYMENT_ORDER' AND tx_hash = $1",
    )
    .bind(hash(0xc3))
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(hints.len(), 1);
    let fee: String =
        sqlx::query_scalar("SELECT status FROM payments.developer_fees WHERE order_id = $1")
            .bind(orders[2])
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(fee, "NOT_EARNED");
    assert_eq!(world.platform("4120").await, "100000");
    assert_eq!(world.balance(alice.id).await, ("0".into(), "0".into()));
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn runtime_roles_reach_only_their_payment_interface(pool: PgPool) {
    let world = setup(pool).await;
    let checks: [(&str, &str); 10] = [
        (
            "deypay_app",
            "SELECT * FROM withdrawals.provider_request_work(1, 30)",
        ),
        (
            "deypay_app",
            "SELECT * FROM withdrawals.revenue_wallet_work()",
        ),
        (
            "deypay_app",
            "SELECT ledger.collect_developer_fee('x', NULL, 'x', '1', NULL)",
        ),
        (
            "deypay_withdrawal_executor",
            "SELECT * FROM withdrawals.customer_payment_orders(NULL, NULL, NULL, 1)",
        ),
        (
            "deypay_withdrawal_executor",
            "SELECT * FROM withdrawals.revenue_chain_work(1)",
        ),
        (
            "deypay_withdrawal_verifier",
            "SELECT * FROM withdrawals.payment_order_work(1, 30)",
        ),
        // Payment cases are resolved only by operators, never by the
        // customer API or the provider lane.
        (
            "deypay_app",
            "SELECT withdrawals.request_payment_resolution(NULL, 'NOT_CREATED', NULL, NULL, NULL, NULL, 'x', decode('00', 'hex'), 'x', NULL)",
        ),
        (
            "deypay_withdrawal_executor",
            "SELECT withdrawals.decide_payment_resolution(NULL, true, NULL)",
        ),
        (
            "deypay_withdrawal_verifier",
            "SELECT * FROM withdrawals.payment_review_queue(NULL)",
        ),
        (
            "deypay_app",
            "SELECT * FROM withdrawals.refresh_refund(NULL)",
        ),
    ];
    for (role, sql) in checks {
        assert_eq!(
            sqlstate_as(&world.pool, role, sql).await.as_deref(),
            Some("42501"),
            "{role}: {sql}"
        );
    }
    // Nobody reads the revenue configuration or lookups directly.
    for table in [
        "payments.account_lookups",
        "payments.revenue_wallets",
        "payments.provider_requests",
        "payments.payment_refunds",
        "payments.payment_resolutions",
        "payments.payment_late_records",
    ] {
        assert_eq!(
            sqlstate_as(&world.pool, "deypay_app", &format!("SELECT 1 FROM {table}"))
                .await
                .as_deref(),
            Some("42501"),
            "{table}"
        );
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_code_the_provider_gives_two_institutions_is_never_offered_verified_or_paid(
    pool: PgPool,
) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 100_000_000).await;
    let beneficiary = world.beneficiary(&alice).await;

    // The refresh keeps one row per code, exactly as issued: leading zeros
    // and 3-, 5- and 6-character codes alike. A code returned for several
    // institutions is recorded as ambiguous with every name, never resolved
    // to one of them.
    let rows: Vec<(String, String, bool)> =
        sqlx::query_as("SELECT code, name, ambiguous FROM payments.institutions ORDER BY code")
            .fetch_all(&world.pool)
            .await
            .unwrap();
    assert_eq!(rows.len(), 364);
    let row = |code: &str| rows.iter().find(|r| r.0 == code).cloned().unwrap();
    assert_eq!(
        row(GTBANK),
        (GTBANK.into(), "Guaranty Trust Bank".into(), false)
    );
    assert_eq!(
        row("090567"),
        (
            "090567".into(),
            "Flutterwave Microfinance Bank | OK Microfinance Bank | Orokam Microfinance Bank"
                .into(),
            true
        )
    );
    assert_eq!(
        row("100010"),
        (
            "100010".into(),
            "Teasy International | Teasy Mobile".into(),
            true
        )
    );
    let lengths: Vec<usize> = rows.iter().map(|r| r.0.len()).collect();
    assert!(lengths.contains(&3) && lengths.contains(&5) && lengths.contains(&6));
    assert_eq!(rows.iter().filter(|r| r.2).count(), 2);

    // Not offered, and no account can be verified at it.
    let banks = world.service.institutions(alice.id).await.unwrap();
    assert!(
        banks
            .iter()
            .all(|b| b.code != "090567" && b.code != "100010")
    );
    assert!(banks.iter().any(|b| b.code == "000014"));
    assert_eq!(
        world
            .store
            .request_lookup(alice.id, &alice.session, "090567", "0123456789")
            .await,
        Err(PaymentError::InvalidRequest)
    );

    // A saved account whose code later becomes ambiguous can't be quoted...
    let mark = |ambiguous: bool| {
        sqlx::query("UPDATE payments.institutions SET ambiguous = $1 WHERE code = $2")
            .bind(ambiguous)
            .bind(GTBANK)
    };
    mark(true).execute(&world.pool).await.unwrap();
    assert_eq!(
        world
            .store
            .request_quote(alice.id, &alice.session, &pay_anyone(beneficiary))
            .await
            .map(|_| ()),
        Err(PaymentError::NotEnabled)
    );
    // ...nor submitted from a quote taken before...
    mark(false).execute(&world.pool).await.unwrap();
    let provider = Onswitch {
        quote: Mutex::new(Some(offramp_quote())),
        ..Onswitch::default()
    };
    let quote = world
        .quote(&alice, pay_anyone(beneficiary), provider)
        .await
        .unwrap();
    let token = world.confirm(&alice, quote.challenge.unwrap()).await;
    mark(true).execute(&world.pool).await.unwrap();
    assert_eq!(
        world
            .service
            .submit(
                alice.id,
                &alice.session,
                "ambiguous-0001",
                Some(&token),
                quote.id
            )
            .await
            .map(|_| ()),
        Err(PaymentError::NotEnabled)
    );
    // ...and an accepted order is cancelled unfunded, with nothing sent.
    mark(false).execute(&world.pool).await.unwrap();
    let quote = world
        .quote(
            &alice,
            pay_anyone(beneficiary),
            Onswitch {
                quote: Mutex::new(Some(offramp_quote())),
                ..Onswitch::default()
            },
        )
        .await
        .unwrap();
    let token = world.confirm(&alice, quote.challenge.unwrap()).await;
    let order = world
        .service
        .submit(
            alice.id,
            &alice.session,
            "ambiguous-0002",
            Some(&token),
            quote.id,
        )
        .await
        .unwrap();
    mark(true).execute(&world.pool).await.unwrap();
    let provider = Onswitch::default();
    let initiated = provider.initiated.clone();
    executor(&world, provider).run_once(10).await.unwrap();
    assert!(initiated.lock().unwrap().is_empty());
    assert_eq!(
        world.order_status(order.id).await,
        ("CANCELLED".into(), Some("BANK_UNAVAILABLE".into()))
    );
    assert_eq!(
        world.balance(alice.id).await,
        ("100000000".into(), "0".into())
    );
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn revenue_verification_recovers_on_canonical_match_and_preserves_evidence(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.enable_solana().await;
    // Register both tokens on each network using the same canonical address.
    sqlx::query("INSERT INTO payments.revenue_recipients(revenue_wallet_id,asset_network_id,address,approval_reference)
        SELECT r.revenue_wallet_id,t.id,r.address,'TEST-FIXTURE'
        FROM payments.revenue_recipients r JOIN wallets.asset_networks c ON c.id=r.asset_network_id
        JOIN wallets.asset_networks t ON t.network_id=c.network_id
        JOIN wallets.assets a ON a.id=t.asset_id WHERE a.symbol='USDT'")
        .execute(&world.pool).await.unwrap();
    let wallet: Uuid = scalar(&world.pool, "SELECT id FROM payments.revenue_wallets").await;
    // Exercise canonicalization as the fixture owner. Runtime calls use leases.
    let db = world.pool.clone();
    let record = "SELECT withdrawals.record_revenue_wallet($1,$2,$3,$4)";
    let eligible = "SELECT count(*) FROM payments.revenue_recipients r
        JOIN payments.revenue_wallets w ON w.id=r.revenue_wallet_id
        CROSS JOIN LATERAL withdrawals.revenue_recipient(r.asset_network_id,w.provider_id,false) v
        WHERE v.recipient_id=r.id AND v.address=r.address AND v.revenue_wallet_id=w.id";
    for evidence in [
        json!({"POLYGON":REVENUE_ADDRESS}),
        json!({"SOLANA":REVENUE_SOLANA}),
        json!({"POLYGON":"0xinvalid","SOLANA":REVENUE_SOLANA}),
        json!({"POLYGON":REVENUE_ADDRESS.replacen('7',"6",1),"SOLANA":REVENUE_SOLANA}),
        json!({"POLYGON":REVENUE_ADDRESS,"SOLANA":REVENUE_SOLANA.replacen('S',"s",1)}),
    ] {
        let status: String = sqlx::query_scalar(record)
            .bind(wallet)
            .bind(REVENUE_WALLET)
            .bind(evidence)
            .bind(vec![1u8; 32])
            .fetch_one(&db)
            .await
            .unwrap();
        assert_eq!(status, "MISMATCH");
        assert_eq!(scalar::<i64>(&world.pool, eligible).await, 0);
    }
    // No reset, timestamp manipulation or replacement wallet. The next scheduled
    // read returns mixed-case Polygon and the original case-sensitive Solana key.
    let worker = executor(&world, Onswitch::default());
    assert_eq!(worker.run_once(10).await.unwrap().revenue_reads, 1);
    let (id, status, addresses, digest): (Uuid,String,Value,Vec<u8>) = sqlx::query_as(
        "SELECT id,verification_status,reported_addresses,verification_sha256 FROM payments.revenue_wallets")
        .fetch_one(&world.pool).await.unwrap();
    assert_eq!(id, wallet);
    assert_eq!(status, "VERIFIED");
    assert_eq!(addresses["POLYGON"], REVENUE_ADDRESS.replacen('e', "E", 1));
    assert_eq!(addresses["SOLANA"], REVENUE_SOLANA);
    assert_eq!(digest, vec![0x17; 32]);
    assert_eq!(scalar::<i64>(&world.pool, eligible).await, 4);
    worker.run_once(10).await.unwrap();
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM payments.revenue_balance_observations"
        )
        .await,
        1
    );
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM audit.audit_events
        WHERE action IN ('REVENUE_WALLET_MISMATCH','REVENUE_WALLET_VERIFIED')"
        )
        .await,
        2
    );

    let partial = "SELECT failure='BALANCE_INCOMPLETE' AND succeeded_at IS NULL
        AND partial_at IS NOT NULL AND retry_at>=attempted_at+interval '60 seconds'
        FROM payments.revenue_sync WHERE operation='BALANCE'";
    assert!(scalar::<bool>(&world.pool, partial).await);
    assert_eq!(worker.run_once(10).await.unwrap().revenue_reads, 0);
    sqlx::query("UPDATE payments.revenue_sync SET retry_at=now() WHERE operation='BALANCE'")
        .execute(&world.pool)
        .await
        .unwrap();
    let complete = Onswitch {
        balances: ["polygon:usdc", "polygon:usdt", "solana:usdc", "solana:usdt"]
            .map(|asset| (asset.into(), "0".into()))
            .to_vec(),
        ..Onswitch::default()
    };
    executor(&world, complete).run_once(10).await.unwrap();
    let recovered = "SELECT failure IS NULL AND succeeded_at IS NOT NULL AND partial_at IS NULL
        FROM payments.revenue_sync WHERE operation='BALANCE'";
    assert!(scalar::<bool>(&world.pool, recovered).await);
    let observed =
        "SELECT count(*) FROM payments.revenue_balance_observations WHERE balance_minor=0";
    assert_eq!(scalar::<i64>(&world.pool, observed).await, 4);

    // A retired binding closes its two recipients immediately and the wallet
    // cannot be reverified against even a previously matching report.
    sqlx::query(
        "UPDATE integrations.provider_networks SET retired_at=clock_timestamp()
        WHERE provider_network_code='polygon' AND retired_at IS NULL",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    assert_eq!(scalar::<i64>(&world.pool, eligible).await, 2);
    let status: String = sqlx::query_scalar(record)
        .bind(wallet)
        .bind(REVENUE_WALLET)
        .bind(addresses)
        .bind(digest)
        .fetch_one(&db)
        .await
        .unwrap();
    assert_eq!(status, "MISMATCH");
    assert_eq!(scalar::<i64>(&world.pool, eligible).await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn corporate_reads_are_independent_leased_and_recover_after_restart(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let wallet: Uuid = scalar(&world.pool, "SELECT id FROM payments.revenue_wallets").await;
    let first = PgPaymentExecution::new(acting_as(&world.pool, "deypay_withdrawal_executor"));
    let second = PgPaymentExecution::new(acting_as(&world.pool, "deypay_withdrawal_executor"));
    let (a, b) = tokio::join!(
        first.claim_sync(wallet, "HISTORY"),
        second.claim_sync(wallet, "HISTORY")
    );
    let claims: Vec<_> = [a.unwrap(), b.unwrap()].into_iter().flatten().collect();
    assert_eq!(claims.len(), 1);
    // Model a worker dying mid-request. Only the replacement may finish.
    sqlx::query("UPDATE payments.revenue_sync SET lease_until=now() WHERE operation='HISTORY'")
        .execute(&world.pool)
        .await
        .unwrap();
    let replacement = second.claim_sync(wallet, "HISTORY").await.unwrap().unwrap();
    assert!(
        first
            .finish_sync(&claims[0], history_page(1, false))
            .await
            .unwrap()
            .is_none()
    );
    assert!(
        scalar::<bool>(
            &world.pool,
            "SELECT history_checked_at IS NULL FROM payments.revenue_wallets"
        )
        .await
    );
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM payments.revenue_receipts"
        )
        .await,
        0
    );
    let mut limited = ProviderError::new(ProviderErrorKind::RateLimited, Delivery::Answered);
    limited.retry_after_seconds = Some(900);
    second
        .finish_sync(&replacement, RevenueRead::Failed(limited.with_status(429)))
        .await
        .unwrap();
    let pool = &world.pool;
    let state = "FROM payments.revenue_sync WHERE operation='HISTORY'";
    assert!(
        scalar::<bool>(
            pool,
            &format!("SELECT retry_at>=attempted_at+interval '900 seconds' {state}")
        )
        .await
    );
    let expire = "UPDATE payments.revenue_sync SET retry_at=now(),retry_floor=NULL WHERE operation='HISTORY'";
    let incomplete = "SELECT history_checked_at IS NULL FROM payments.revenue_wallets";
    let fresh = executor(&world, Onswitch::default());
    fresh.run_once(10).await.unwrap();
    assert!(scalar::<bool>(pool, incomplete).await);
    assert_eq!(
        scalar::<i64>(
            pool,
            "SELECT count(*) FROM payments.revenue_balance_observations"
        )
        .await,
        1
    );
    for (page, kind, expected) in [
        (2, ProviderErrorKind::Transport, "PROVIDER_TRANSPORT"),
        (
            1,
            ProviderErrorKind::SubscriptionRestricted,
            "PROVIDER_SUBSCRIPTION",
        ),
    ] {
        sqlx::query(expire).execute(pool).await.unwrap();
        let provider = Onswitch {
            history_failure: Some((page, ProviderError::new(kind, Delivery::Answered))),
            ..Onswitch::default()
        };
        executor(&world, provider).run_once(10).await.unwrap();
        assert!(scalar::<bool>(pool, incomplete).await);
        assert_eq!(
            scalar::<String>(pool, &format!("SELECT failure {state}")).await,
            expected
        );
        assert!(first.claim_sync(wallet, "HISTORY").await.unwrap().is_none());
        if page == 2 {
            assert!(
                scalar::<bool>(
                    pool,
                    &format!("SELECT retry_at>=attempted_at+interval '120 seconds' {state}")
                )
                .await
            );
        }
    }
    assert!(
        scalar::<bool>(
            pool,
            &format!("SELECT retry_at>=attempted_at+interval '1 day' {state}")
        )
        .await
    );
    sqlx::query("UPDATE payments.revenue_wallets SET verified_at=now()-interval '1 day'")
        .execute(pool)
        .await
        .unwrap();
    assert_eq!(fresh.run_once(10).await.unwrap().revenue_reads, 1);
    sqlx::query(expire).execute(pool).await.unwrap();
    fresh.run_once(10).await.unwrap();
    assert!(!scalar::<bool>(pool, incomplete).await);
    let reset =
        "SELECT failures=0 AND retry_at IS NULL AND failure IS NULL AND succeeded_at IS NOT NULL";
    assert!(scalar::<bool>(pool, &format!("{reset} {state}")).await);
    assert_eq!(world.violations().await, 0);
}

async fn replay_receipt(world: &World, item: ProviderTransfer) -> u32 {
    sqlx::query("UPDATE payments.revenue_wallets SET history_checked_at=NULL")
        .execute(&world.pool)
        .await
        .unwrap();
    let provider = Onswitch {
        revenue_history: Mutex::new(vec![item]),
        ..Onswitch::default()
    };
    executor(world, provider)
        .run_once(10)
        .await
        .unwrap()
        .receipts
}

fn incoming(i: usize) -> ProviderTransfer {
    ProviderTransfer {
        kind: Some("receive".into()),
        status: Some("successful".into()),
        asset: Some("polygon:usdc".into()),
        amount: Some("0.05".into()),
        transaction_hash: Some(format!("0x{i:064x}")),
        ..ProviderTransfer::default()
    }
}

fn history_page(page: u32, more: bool) -> RevenueRead {
    RevenueRead::Page(RevenuePage {
        data: json!({"page":page,"receipts":revenue_receipts(&[incoming(1)])}),
        digest: [9; 32],
        more,
    })
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn history_checkpoints_survive_interruptions_and_refresh_the_head(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let pool = &world.pool;
    let db = acting_as(pool, "deypay_withdrawal_executor");
    for query in [
        "SELECT withdrawals.record_revenue_wallet(NULL,NULL,NULL,NULL)",
        "SELECT withdrawals.record_revenue_balances(NULL,NULL,NULL)",
        "SELECT withdrawals.record_revenue_receipts(NULL,NULL,NULL)",
    ] {
        let error = sqlx::query(query).execute(&db).await.unwrap_err();
        assert_eq!(
            error.as_database_error().unwrap().code().as_deref(),
            Some("42501")
        );
    }
    let provider = |start, failure| Onswitch {
        revenue_history: Mutex::new((start..451).map(incoming).collect()),
        history_failure: failure,
        ..Onswitch::default()
    };
    let count = "SELECT count(*) FROM payments.revenue_receipts";
    let state = "FROM payments.revenue_sync WHERE operation='HISTORY'";
    let due = "UPDATE payments.revenue_sync SET retry_at=now() WHERE operation='HISTORY'";
    let first = executor(&world, provider(1, None));
    assert_eq!(first.run_once(10).await.unwrap().receipts, 300);
    assert_eq!(first.run_once(10).await.unwrap().revenue_reads, 0);
    assert!(
        scalar::<bool>(
            pool,
            &format!("SELECT resume_page=3 AND succeeded_at IS NULL {state}")
        )
        .await
    );
    sqlx::query(due).execute(pool).await.unwrap();
    let error = ProviderError::new(ProviderErrorKind::Transport, Delivery::Answered);
    let interrupted = executor(&world, provider(0, Some((4, error))));
    interrupted.run_once(10).await.unwrap();
    // One new record at the head, page three overlaps the previous pass.
    assert_eq!(scalar::<i64>(pool, count).await, 301);
    assert!(
        scalar::<bool>(
            pool,
            &format!("SELECT resume_page=3 AND failure='PROVIDER_TRANSPORT' {state}")
        )
        .await
    );
    for expected in [400, 451] {
        sqlx::query(due).execute(pool).await.unwrap();
        executor(&world, provider(0, None))
            .run_once(10)
            .await
            .unwrap();
        assert_eq!(scalar::<i64>(pool, count).await, expected);
    }
    assert!(
        scalar::<bool>(
            pool,
            &format!(
                "SELECT resume_page=2 AND succeeded_at IS NOT NULL AND failure IS NULL {state}"
            )
        )
        .await
    );
    assert_eq!(world.platform("1150").await, "0");
    assert_eq!(world.violations().await, 0);
}

fn onramp_input(amount: &str) -> QuoteInput<'_> {
    QuoteInput {
        kind: PaymentKind::Onramp,
        asset: "USDC",
        network: "polygon",
        to_asset: None,
        amount,
        exact_output: false,
        beneficiary: None,
    }
}

fn failing(kind: ProviderErrorKind, retry_after_seconds: Option<u32>) -> Onswitch {
    let mut error = ProviderError::new(kind, Delivery::Answered).with_status(match kind {
        ProviderErrorKind::RateLimited => 429,
        ProviderErrorKind::Authorization => 403,
        ProviderErrorKind::Timeout => 408,
        _ => 503,
    });
    error.retry_after_seconds = retry_after_seconds;
    Onswitch {
        quote_error: Mutex::new(Some(error)),
        ..Onswitch::default()
    }
}

/// DEC-057: every quote failure names its cause, an identical waiting quote
/// is shared and unanswered quotes are bounded.
#[sqlx::test(migrator = "MIGRATOR")]
async fn quote_failures_name_their_cause_and_waiting_quotes_are_shared(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 0).await;
    let request = |amount: &'static str| {
        let (store, alice) = (&world.store, &alice);
        async move {
            store
                .request_quote(alice.id, &alice.session, &onramp_input(amount))
                .await
        }
    };
    let result = |id: Uuid| {
        let (store, alice) = (&world.store, &alice);
        async move {
            store
                .quote_result(alice.id, &alice.session, id)
                .await
                .map(|_| ())
        }
    };

    // A repeated tap shares the waiting request; another amount does not.
    let first = request("15000").await.unwrap();
    assert_eq!(request("15000").await.unwrap(), first);
    let second = request("16000").await.unwrap();
    let third = request("17000").await.unwrap();
    assert_ne!(first, second);
    // At most three unanswered quotes per customer; repeating a waiting one
    // is still shared at the limit, because sharing asks the provider nothing.
    assert_eq!(request("18000").await, Err(PaymentError::RateLimited(None)));
    assert_eq!(request("15000").await.unwrap(), first);

    // The provider limits DEYPAY: each read is told so, with the provider's
    // own deadline, never "try again".
    let limited = failing(ProviderErrorKind::RateLimited, Some(30));
    let sent = limited.quoted.clone();
    executor(&world, limited).run_once(10).await.unwrap();
    assert_eq!(sent.lock().unwrap().len(), 3);
    let within = |error: Result<(), PaymentError>| matches!(error, Err(PaymentError::RateLimited(Some(seconds))) if (1..=30).contains(&seconds));
    for id in [first, second, third] {
        assert!(within(result(id).await), "provider deadline passed on");
    }
    // Core honours the deadline the worker learned: no new quote is queued,
    // for this customer or any other, until it passes (DEC-056 keeps the
    // cooldown in the worker's process; DEC-057 keeps the deadline here).
    assert!(within(request("19000").await.map(|_| ())));
    let bob = world.customer(2, 0).await;
    assert!(within(
        world
            .store
            .request_quote(bob.id, &bob.session, &onramp_input("19000"))
            .await
            .map(|_| ())
    ));
    // A deadline longer than DEYPAY's own quote lifetime is still honoured.
    let retry_left: f64 = scalar(
        &world.pool,
        "SELECT extract(epoch FROM max(retry_at) - clock_timestamp())::float8 FROM payments.provider_requests",
    )
    .await;
    assert!(retry_left > 20.0 && retry_left <= 30.0, "{retry_left}");
    // Time passes.
    sqlx::query("UPDATE payments.provider_requests SET retry_at = clock_timestamp() - interval '1 second' WHERE retry_at IS NOT NULL")
        .execute(&world.pool)
        .await
        .unwrap();
    let reasons: Vec<Option<String>> = sqlx::query_scalar(
        "SELECT failure_reason FROM payments.provider_requests WHERE user_id = $1 ORDER BY created_at",
    )
    .bind(alice.id)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(reasons, vec![Some("RATE_LIMITED".to_owned()); 3]);

    // Each other cause is reported as itself. A plan restriction (DEC-056's
    // classification) and refused credentials both tell the customer it is
    // not theirs to fix, and stay apart for the operator.
    for (kind, expected) in [
        (
            ProviderErrorKind::SubscriptionRestricted,
            PaymentError::ProviderNotPermitted,
        ),
        (
            ProviderErrorKind::Authorization,
            PaymentError::ProviderNotPermitted,
        ),
        (ProviderErrorKind::Timeout, PaymentError::ProviderTimeout),
        (
            ProviderErrorKind::Unavailable,
            PaymentError::ProviderUnavailable,
        ),
        // DEC-058: a quote 404 ("No onramp rate found") is a rate outage the
        // customer can retry, not a refusal of the amount.
        (ProviderErrorKind::NotFound, PaymentError::RateUnavailable),
    ] {
        let id = request("19000").await.unwrap();
        executor(&world, failing(kind, None))
            .run_once(10)
            .await
            .unwrap();
        assert_eq!(result(id).await, Err(expected), "{kind:?}");
    }
    let reasons: Vec<String> = sqlx::query_scalar(
        "SELECT failure_reason FROM payments.provider_requests
         WHERE failure_reason IN ('SUBSCRIPTION','NOT_PERMITTED') ORDER BY created_at",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(reasons, ["SUBSCRIPTION", "NOT_PERMITTED"]);
    // A refusal is a declined quote, never "try again".
    let id = request("19000").await.unwrap();
    executor(&world, failing(ProviderErrorKind::InvalidRequest, None))
        .run_once(10)
        .await
        .unwrap();
    assert_eq!(result(id).await, Err(PaymentError::ProviderDeclined));
    // Figures that fail DEYPAY's checks are refused as unusable.
    let id = request("19000").await.unwrap();
    let wrong = Onswitch {
        quote: Mutex::new(Some(Quote {
            rate: "1500".into(),
            expires_at: None,
            source: amount("14000", "NGN"),
            destination: amount("9.95", "USDC"),
            fee: None,
            developer_fee: Some(fee_line("0.05")),
        })),
        ..Onswitch::default()
    };
    executor(&world, wrong).run_once(10).await.unwrap();
    assert_eq!(result(id).await, Err(PaymentError::ProviderAnswerUnusable));
    // A request no worker picked up in time waited in DEYPAY's queue; one a
    // worker claimed waited for the provider. Neither is "unavailable".
    let id = request("19000").await.unwrap();
    sqlx::query("UPDATE payments.provider_requests SET expires_at = clock_timestamp() - interval '1 second' WHERE id = $1")
        .bind(id)
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(result(id).await, Err(PaymentError::QueueDelayed));
    let id = request("19000").await.unwrap();
    sqlx::query(
        "UPDATE payments.provider_requests SET claimed_at = clock_timestamp(),
         expires_at = clock_timestamp() - interval '1 second' WHERE id = $1",
    )
    .bind(id)
    .execute(&world.pool)
    .await
    .unwrap();
    assert_eq!(result(id).await, Err(PaymentError::ProviderTimeout));
    // Every answered or failed request records when it was first claimed,
    // so queue wait and provider time can be measured apart.
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM payments.provider_requests
             WHERE status IN ('ANSWERED','FAILED','REJECTED') AND (claimed_at IS NULL
                OR claimed_at < created_at OR answered_at < claimed_at)",
        )
        .await,
        0
    );
}

/// DEC-057: customer requests have their own lane. Background work never
/// answers them, and they never wait for it.
#[sqlx::test(migrator = "MIGRATOR")]
async fn customer_requests_have_their_own_lane(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 0).await;
    let id = world
        .store
        .request_quote(alice.id, &alice.session, &onramp_input("15000"))
        .await
        .unwrap();
    let provider = failing(ProviderErrorKind::Unavailable, None);
    let sent = provider.quoted.clone();
    let lanes = executor(&world, provider);
    lanes.run_background(10).await.unwrap();
    assert!(
        sent.lock().unwrap().is_empty(),
        "background lane left it alone"
    );
    let claimed: Option<String> =
        sqlx::query_scalar("SELECT claimed_at::text FROM payments.provider_requests WHERE id = $1")
            .bind(id)
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(claimed, None);
    lanes.answer_requests(10).await.unwrap();
    assert_eq!(sent.lock().unwrap().len(), 1);
    assert_eq!(
        world
            .store
            .quote_result(alice.id, &alice.session, id)
            .await
            .map(|_| ()),
        Err(PaymentError::ProviderUnavailable)
    );
}

/// DEC-057: the per-customer limit holds under concurrent requests from
/// several tabs (one advisory lock per customer, whatever the asset).
#[sqlx::test(migrator = "MIGRATOR")]
async fn concurrent_quote_requests_cannot_exceed_the_customer_limit(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 0).await;
    let amounts = ["15000", "15100", "15200", "15300", "15400", "15500"];
    let attempts = amounts.map(|amount| {
        let (store, alice) = (&world.store, &alice);
        async move {
            store
                .request_quote(alice.id, &alice.session, &onramp_input(amount))
                .await
        }
    });
    let [a, b, c, d, e, f] = attempts;
    let results = tokio::join!(a, b, c, d, e, f);
    let results = [
        results.0, results.1, results.2, results.3, results.4, results.5,
    ];
    assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 3);
    assert!(
        results
            .iter()
            .all(|r| r.is_ok() || *r == Err(PaymentError::RateLimited(None)))
    );
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM payments.provider_requests WHERE status = 'PENDING'"
        )
        .await,
        3
    );
}

// ---------------------------------------------------------------------------
// DEC-059: payment confirmation, held on-ramps, rechecks and service notices
// ---------------------------------------------------------------------------

impl World {
    /// (confirmation status, provider status, attempts) of an order's report.
    async fn declaration(&self, order: Uuid) -> (String, Option<String>, i32) {
        sqlx::query_as(
            "SELECT confirmation_status, provider_status, confirmation_attempts
             FROM payments.payment_declarations WHERE order_id = $1",
        )
        .bind(order)
        .fetch_one(&self.pool)
        .await
        .unwrap()
    }

    /// An on-ramp the provider initiated: AWAITING_PAYMENT with instructions.
    async fn awaiting_onramp(&self, customer: &Customer, key: &str) -> Uuid {
        let quote = self.onramp_quote(customer).await;
        let order = self
            .service
            .submit(customer.id, &customer.session, key, None, quote.id)
            .await
            .unwrap()
            .id;
        let provider = Onswitch {
            initiation: Mutex::new(Some(Ok(onramp_record("AWAITING_DEPOSIT", None)))),
            ..Onswitch::default()
        };
        self.only_due(order).await;
        executor(self, provider).run_once(10).await.unwrap();
        assert_eq!(self.order_status(order).await.0, "AWAITING_PAYMENT");
        order
    }
}

/// The production incident (order da08fdb2…): the customer reported paying,
/// the provider answered the confirmation with PROCESSING, then went back to
/// AWAITING_DEPOSIT. Nothing is credited, the order never claims the money
/// arrived, and the confirmation is never sent twice.
#[sqlx::test(migrator = "MIGRATOR")]
async fn a_confirmation_acknowledgement_never_credits_and_a_reverted_status_is_held(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 0).await;
    let bob = world.customer(2, 0).await;
    let order = world.awaiting_onramp(&alice, "onramp-dec059-1").await;

    // Only the owner may report it; a repeat returns the first report.
    assert_eq!(
        world
            .service
            .declare_payment(bob.id, &bob.session, order)
            .await,
        Err(PaymentError::NotFound)
    );
    let first = world
        .service
        .declare_payment(alice.id, &alice.session, order)
        .await
        .unwrap();
    assert!(!first.replayed);
    assert_eq!(first.confirmation_status, "QUEUED");
    let again = world
        .service
        .declare_payment(alice.id, &alice.session, order)
        .await
        .unwrap();
    assert!(again.replayed);
    assert_eq!(again.declared_at, first.declared_at);
    assert_eq!(world.events(order, "PAYMENT_DECLARED").await, 1);

    // The provider acknowledges with PROCESSING; the status lookup that the
    // answer makes due at once still reads AWAITING_DEPOSIT.
    let confirmed = std::sync::Arc::new(Mutex::new(Vec::new()));
    let provider = Onswitch {
        confirmation: Mutex::new(Some(Ok("PROCESSING".into()))),
        confirmed: confirmed.clone(),
        status: Mutex::new(Some(onramp_record("AWAITING_DEPOSIT", None))),
        ..Onswitch::default()
    };
    let lane = executor(&world, provider);
    let report = lane.run_once(10).await.unwrap();
    assert_eq!(report.confirmations, 1);
    assert!(report.lookups >= 1);
    let reference = world.provider_reference(order).await;
    assert_eq!(*confirmed.lock().unwrap(), vec![reference]);
    assert_eq!(
        world.declaration(order).await,
        ("ACKNOWLEDGED".into(), Some("PROCESSING".into()), 1)
    );
    assert_eq!(world.order_status(order).await.0, "AWAITING_PAYMENT");

    // The provider's own status says PROCESSING: still awaiting payment.
    assert_eq!(world.observe(order, "PROCESSING").await, "AWAITING_PAYMENT");
    assert_eq!(
        world.order_status(order).await,
        (
            "AWAITING_PAYMENT".into(),
            Some("PROVIDER_PROCESSING".into())
        )
    );
    // ...and back to AWAITING_DEPOSIT: held as reverted, never credited.
    assert_eq!(
        world.observe(order, "AWAITING_DEPOSIT").await,
        "AWAITING_PAYMENT"
    );
    assert_eq!(
        world.order_status(order).await,
        (
            "AWAITING_PAYMENT".into(),
            Some("PROVIDER_STATUS_REVERTED".into())
        )
    );
    assert_eq!(
        world
            .events(order, "PAYMENT_PROVIDER_STATUS_REVERTED")
            .await,
        1
    );

    // Further passes never resend the confirmation.
    world.only_due(order).await;
    lane.run_once(10).await.unwrap();
    assert_eq!(confirmed.lock().unwrap().len(), 1);
    assert_eq!(world.balance(alice.id).await, ("0".into(), "0".into()));
    assert_eq!(world.events(order, "PAYMENT_COMPLETED").await, 0);
    assert_eq!(world.events(order, "PAYMENT_SETTLING").await, 0);
    assert_eq!(world.platform("4120").await, "0");

    // The customer sees their report and the provider's acknowledgement.
    let progress = world
        .service
        .payment_progress(alice.id, order)
        .await
        .unwrap();
    assert_eq!(progress.declared_at, Some(first.declared_at.clone()));
    assert_eq!(
        progress.confirmation_status.as_deref(),
        Some("ACKNOWLEDGED")
    );
    assert_eq!(
        progress.status_reason.as_deref(),
        Some("PROVIDER_STATUS_REVERTED")
    );
    assert!(!progress.delayed);
    assert_eq!(
        world.service.payment_progress(bob.id, order).await,
        Err(PaymentError::NotFound)
    );
}

/// An on-ramp that an earlier release moved to PROCESSING on the provider's
/// word alone, now AWAITING_DEPOSIT again, is held for review, not trusted.
#[sqlx::test(migrator = "MIGRATOR")]
async fn an_onramp_already_marked_processing_is_held_when_the_provider_reverts(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 0).await;
    let order = world.awaiting_onramp(&alice, "onramp-dec059-2").await;
    sqlx::query(
        "UPDATE payments.payment_orders SET status = 'PROCESSING', status_reason = 'PAYMENT_RECEIVED'
         WHERE id = $1",
    )
    .bind(order)
    .execute(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        world.observe(order, "AWAITING_DEPOSIT").await,
        "UNDER_REVIEW"
    );
    assert_eq!(
        world.order_status(order).await,
        (
            "UNDER_REVIEW".into(),
            Some("PROVIDER_STATUS_REVERTED".into())
        )
    );
    // Still looked up; a later completion settles through the pipeline.
    let provider = Onswitch {
        status: Mutex::new(Some(onramp_record("COMPLETED", Some(hash(0xd3))))),
        ..Onswitch::default()
    };
    world.only_due(order).await;
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(world.order_status(order).await.0, "SETTLING");
    assert_eq!(world.balance(alice.id).await, ("0".into(), "0".into()));
}

/// A request that may have reached the provider is never sent again; one
/// that never left, or met the provider's rate limit, is retried a few
/// times at most; a lost answer is uncertain and the order looked up.
#[sqlx::test(migrator = "MIGRATOR")]
async fn confirmation_requests_are_never_repeated_after_an_unknown_outcome(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 0).await;
    let timed_out = world.awaiting_onramp(&alice, "onramp-dec059-3").await;
    let limited = world.awaiting_onramp(&alice, "onramp-dec059-4").await;
    let lost = world.awaiting_onramp(&alice, "onramp-dec059-5").await;

    // A timeout after sending: UNCERTAIN, never resent.
    world
        .service
        .declare_payment(alice.id, &alice.session, timed_out)
        .await
        .unwrap();
    let confirmed = std::sync::Arc::new(Mutex::new(Vec::new()));
    let lane = executor(
        &world,
        Onswitch {
            confirmed: confirmed.clone(),
            status: Mutex::new(Some(onramp_record("AWAITING_DEPOSIT", None))),
            ..Onswitch::default()
        },
    );
    lane.run_once(10).await.unwrap();
    assert_eq!(world.declaration(timed_out).await.0, "UNCERTAIN");
    lane.run_once(10).await.unwrap();
    assert_eq!(confirmed.lock().unwrap().len(), 1);
    assert_eq!(world.order_status(timed_out).await.0, "AWAITING_PAYMENT");

    // The provider's rate limit: queued again after its Retry-After.
    world
        .service
        .declare_payment(alice.id, &alice.session, limited)
        .await
        .unwrap();
    let mut rate_limited = ProviderError::new(ProviderErrorKind::RateLimited, Delivery::NotSent);
    rate_limited.retry_after_seconds = Some(120);
    executor(
        &world,
        Onswitch {
            confirmation: Mutex::new(Some(Err(rate_limited))),
            status: Mutex::new(Some(onramp_record("AWAITING_DEPOSIT", None))),
            ..Onswitch::default()
        },
    )
    .run_once(10)
    .await
    .unwrap();
    assert_eq!(world.declaration(limited).await, ("QUEUED".into(), None, 1));
    let delay: f64 = sqlx::query_scalar(
        "SELECT extract(epoch FROM confirmation_next_at - now())::float8
         FROM payments.payment_declarations WHERE order_id = $1",
    )
    .bind(limited)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert!((100.0..=121.0).contains(&delay), "{delay}");

    // A worker that died holding the lease: the request may have left, so
    // it is UNCERTAIN, never resent, and the order is due for a lookup.
    world
        .service
        .declare_payment(alice.id, &alice.session, lost)
        .await
        .unwrap();
    let executor_pool = acting_as(&world.pool, "deypay_withdrawal_executor");
    let leased: Vec<(Uuid, Uuid, Uuid)> =
        sqlx::query_as("SELECT * FROM withdrawals.payment_confirmation_work(10, 5)")
            .fetch_all(&executor_pool)
            .await
            .unwrap();
    assert_eq!(leased.len(), 1);
    assert_eq!(leased[0].2, world.provider_reference(lost).await);
    sqlx::query(
        "UPDATE payments.payment_declarations SET locked_until = now() - interval '1 second'
         WHERE order_id = $1",
    )
    .bind(lost)
    .execute(&world.pool)
    .await
    .unwrap();
    let again: Vec<(Uuid, Uuid, Uuid)> =
        sqlx::query_as("SELECT * FROM withdrawals.payment_confirmation_work(10, 5)")
            .fetch_all(&executor_pool)
            .await
            .unwrap();
    assert!(again.is_empty());
    assert_eq!(world.declaration(lost).await.0, "UNCERTAIN");
    // The late answer of the lost lease is stale and changes nothing.
    let stale: String = sqlx::query_scalar(
        "SELECT withdrawals.record_payment_confirmation($1, $2, 'ACKNOWLEDGED', 'COMPLETED', $3, NULL)",
    )
    .bind(leased[0].0)
    .bind(leased[0].1)
    .bind(vec![0x1du8; 32])
    .fetch_one(&executor_pool)
    .await
    .unwrap();
    assert_eq!(stale, "STALE");
    assert_eq!(world.declaration(lost).await.0, "UNCERTAIN");
    assert_eq!(world.balance(alice.id).await, ("0".into(), "0".into()));
}

/// A customer who reported paying never sees their payment silently
/// expire: after the instructions lapse it is held for investigation and
/// watched, and a late provider completion settles it exactly once.
#[sqlx::test(migrator = "MIGRATOR")]
async fn a_declared_payment_is_held_not_expired_and_a_late_completion_credits_once(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let operators = world.operators().await;
    let alice = world.customer(1, 0).await;
    let order = world.awaiting_onramp(&alice, "onramp-dec059-6").await;
    world
        .service
        .declare_payment(alice.id, &alice.session, order)
        .await
        .unwrap();
    let pending = || Onswitch {
        confirmation: Mutex::new(Some(Ok("AWAITING_DEPOSIT".into()))),
        status: Mutex::new(Some(onramp_record("AWAITING_DEPOSIT", None))),
        ..Onswitch::default()
    };
    executor(&world, pending()).run_once(10).await.unwrap();
    sqlx::query(
        "UPDATE payments.payment_orders SET instructions_expire_at = now() - interval '1 hour' WHERE id = $1",
    )
    .bind(order)
    .execute(&world.pool)
    .await
    .unwrap();
    world.only_due(order).await;
    executor(&world, pending()).run_once(10).await.unwrap();
    assert_eq!(
        world.order_status(order).await,
        (
            "UNDER_REVIEW".into(),
            Some("DECLARED_PAYMENT_UNRECOGNIZED".into())
        )
    );
    let fee: String =
        sqlx::query_scalar("SELECT status FROM payments.developer_fees WHERE order_id = $1")
            .bind(order)
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(fee, "AUTHORIZED");
    let progress = world
        .service
        .payment_progress(alice.id, order)
        .await
        .unwrap();
    assert!(progress.under_investigation);
    // Still on the lookup schedule.
    let watched: bool = sqlx::query_scalar(
        "SELECT next_check_at < now() + interval '40 minutes' FROM payments.payment_orders WHERE id = $1",
    )
    .bind(order)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert!(watched);

    // The provider completes it late: settles through the deposit pipeline.
    let provider = Onswitch {
        status: Mutex::new(Some(onramp_record("COMPLETED", Some(hash(0xd4))))),
        ..Onswitch::default()
    };
    world.only_due(order).await;
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(world.order_status(order).await.0, "SETTLING");
    assert_eq!(world.platform("4120").await, "50000");
    // A repeated completion is not recognised twice.
    world.observe(order, "COMPLETED").await;
    assert_eq!(world.platform("4120").await, "50000");
    let delivery = world
        .chain_deposit(&hash(0xd4), &alice.address, "9950000")
        .await;
    world.credit(delivery, &operators).await;
    assert_eq!(world.order_status(order).await.0, "COMPLETED");
    assert_eq!(
        world.balance(alice.id).await,
        ("9950000".into(), "0".into())
    );
    assert_eq!(world.events(order, "PAYMENT_COMPLETED").await, 1);
    // A repeated report only returns the first one.
    assert_eq!(
        world
            .service
            .declare_payment(alice.id, &alice.session, order)
            .await
            .map(|d| d.replayed),
        Ok(true)
    );
}

/// "Report a payment issue": a support case linked to the payment, one open
/// at a time, idempotent, validated, and never a credit.
#[sqlx::test(migrator = "MIGRATOR")]
async fn a_payment_issue_opens_one_linked_support_case_and_queues_a_check(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 0).await;
    let order = world.awaiting_onramp(&alice, "onramp-dec059-7").await;
    let issue = PaymentIssueInput {
        transferred_at: "2099-01-01T00:00:00Z",
        originating_bank: "Kuda Microfinance Bank",
        amount: "15000",
        bank_reference: Some("KUDA/REF-1234"),
        nip_session_id: Some("100004261216093012345678901234"),
        note: Some("Sent from my Kuda account"),
    };
    // A transfer time in the future is refused by the database.
    assert_eq!(
        world
            .service
            .report_payment_issue(alice.id, &alice.session, order, "issue-key-0001", &issue)
            .await
            .map(|r| r.replayed),
        Err(PaymentError::InvalidRequest)
    );
    let now: String = scalar(
        &world.pool,
        "SELECT to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"')",
    )
    .await;
    let issue = PaymentIssueInput {
        transferred_at: &now,
        ..issue
    };
    // Shapes are checked before the database.
    for bad in [
        PaymentIssueInput {
            amount: "15000.123",
            ..issue
        },
        PaymentIssueInput {
            nip_session_id: Some("12ab"),
            ..issue
        },
        PaymentIssueInput {
            transferred_at: "yesterday",
            ..issue
        },
    ] {
        assert_eq!(
            world
                .service
                .report_payment_issue(alice.id, &alice.session, order, "issue-key-0002", &bad)
                .await
                .map(|r| r.replayed),
            Err(PaymentError::InvalidRequest)
        );
    }
    let report = world
        .service
        .report_payment_issue(alice.id, &alice.session, order, "issue-key-0003", &issue)
        .await
        .unwrap();
    assert!(!report.replayed);
    let replay = world
        .service
        .report_payment_issue(alice.id, &alice.session, order, "issue-key-0003", &issue)
        .await
        .unwrap();
    assert!(replay.replayed);
    assert_eq!(replay.case_reference, report.case_reference);
    assert_eq!(
        world
            .service
            .report_payment_issue(alice.id, &alice.session, order, "issue-key-0004", &issue)
            .await
            .map(|r| r.replayed),
        Err(PaymentError::IssueAlreadyOpen)
    );
    let (category, amount): (String, String) = sqlx::query_as(
        "SELECT c.category, i.amount_minor::text FROM payments.payment_issue_reports i
         JOIN support.cases c ON c.id = i.support_case_id WHERE i.order_id = $1",
    )
    .bind(order)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(category, "DEPOSIT_NOT_RECEIVED");
    assert_eq!(amount, "1500000");
    // The report also stands as the customer's declaration.
    assert_eq!(world.declaration(order).await.0, "QUEUED");
    let progress = world
        .service
        .payment_progress(alice.id, order)
        .await
        .unwrap();
    assert_eq!(progress.issue_reference, Some(report.case_reference));
    assert!(progress.under_investigation);
    assert_eq!(world.balance(alice.id).await, ("0".into(), "0".into()));
}

/// Operators' rechecks only make the order due for the executor's own
/// lookup, at most once a minute per order; notices are informational and
/// a restoration tells the affected customers.
#[sqlx::test(migrator = "MIGRATOR")]
async fn rechecks_are_rate_limited_and_restored_services_notify_customers(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let operators = world.operators().await;
    let alice = world.customer(1, 0).await;
    let order = world.awaiting_onramp(&alice, "onramp-dec059-8").await;
    sqlx::query(
        "UPDATE payments.payment_orders SET next_check_at = now() + interval '1 day' WHERE id = $1",
    )
    .bind(order)
    .execute(&world.pool)
    .await
    .unwrap();
    let admin = acting_as(&world.pool, "deypay_admin_owner");
    let recheck = |reason: &'static str| {
        let admin = admin.clone();
        let actor = operators.one;
        async move {
            code(
                sqlx::query_scalar::<_, String>(
                    "SELECT withdrawals.request_order_recheck($1, $2, $3)",
                )
                .bind(actor)
                .bind(order)
                .bind(reason)
                .fetch_one(&admin)
                .await,
            )
        }
    };
    assert_eq!(recheck("short").await.as_deref(), Some("AD422"));
    assert_eq!(recheck("Customer reports paying from Kuda").await, None);
    let due: bool = sqlx::query_scalar(
        "SELECT next_check_at <= now() FROM payments.payment_orders WHERE id = $1",
    )
    .bind(order)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert!(due);
    assert_eq!(
        recheck("Customer reports paying from Kuda")
            .await
            .as_deref(),
        Some("AD429")
    );

    // A notice, published as the administrative owner; one per service.
    let publish = |title: &'static str| {
        let admin = admin.clone();
        let actor = operators.one;
        async move {
            sqlx::query_scalar::<_, Uuid>(
                "SELECT withdrawals.publish_service_notice($1, 'ONRAMP', 'ONSWITCH', NULL, 'OUTAGE', $2,
                     'Bank transfers into DeyPay are delayed by a banking network outage.')",
            )
            .bind(actor)
            .bind(title)
            .fetch_one(&admin)
            .await
        }
    };
    let notice = publish("Add Money is paused").await.unwrap();
    assert_eq!(
        code(publish("Add Money is paused again").await).as_deref(),
        Some("AD409")
    );
    let shown = world.service.service_notices().await.unwrap();
    assert_eq!(shown.len(), 1);
    assert_eq!(shown[0].scope, "ONRAMP");
    assert_eq!(shown[0].provider.as_deref(), Some("ONSWITCH"));
    // The restoration ends it and tells the customer with an open on-ramp.
    let notified: i32 = sqlx::query_scalar("SELECT withdrawals.end_service_notice($1, $2, true)")
        .bind(operators.one)
        .bind(notice)
        .fetch_one(&admin)
        .await
        .unwrap();
    assert_eq!(notified, 1);
    let kinds: Vec<String> = sqlx::query_scalar(
        "SELECT kind FROM notifications.notifications WHERE user_id = $1 AND kind = 'SERVICE_RESTORED'",
    )
    .bind(alice.id)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(kinds.len(), 1);
    assert!(world.service.service_notices().await.unwrap().is_empty());
    // A published notice only ends; it is never edited or deleted.
    assert_eq!(
        sqlstate(
            &world.pool,
            &format!("UPDATE payments.service_notices SET title = 'Edited' WHERE id = '{notice}'"),
        )
        .await
        .as_deref(),
        Some("55000")
    );
    assert!(
        sqlstate(
            &world.pool,
            &format!("DELETE FROM payments.service_notices WHERE id = '{notice}'"),
        )
        .await
        .is_some()
    );
    // The customer API cannot reach the operator functions.
    assert_eq!(
        sqlstate_as(
            &world.pool,
            "deypay_app",
            &format!(
                "SELECT withdrawals.request_order_recheck('{}', '{order}', 'Customer reports paying')",
                operators.one
            ),
        )
        .await
        .as_deref(),
        Some("42501")
    );
}

/// Capability reporting (DEC-059): each product is offered exactly where its
/// own activation, route, catalogue and custodial wallet allow it, and an
/// emergency suspension closes it at once, as the initiations enforce.
#[sqlx::test(migrator = "MIGRATOR")]
async fn capabilities_follow_activations_and_suspensions(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let alice = world.customer(1, 0).await;
    let app = acting_as(&world.pool, "deypay_app");
    let read = |customer: Uuid| {
        let app = app.clone();
        async move {
            let rows: Vec<(String, bool, bool, bool, bool, bool, bool)> = sqlx::query_as(
                "SELECT asset, internal_transfer, external_withdrawal, onramp, offramp, pay_anyone, conversion
                 FROM withdrawals.customer_capabilities($1)",
            )
            .bind(customer)
            .fetch_all(&app)
            .await
            .unwrap();
            rows
        }
    };
    // Payments are activated on Polygon; transfers and withdrawals are not.
    let usdc = |rows: &[(String, bool, bool, bool, bool, bool, bool)]| {
        rows.iter().find(|r| r.0 == "USDC").cloned().unwrap()
    };
    assert_eq!(
        usdc(&read(alice.id).await),
        ("USDC".into(), false, false, true, true, true, true)
    );
    // A customer without a custodial wallet can start nothing.
    let stranger = Uuid::from_u128(0x0BA7_FFFF);
    assert!(
        read(stranger)
            .await
            .iter()
            .all(|r| !(r.1 || r.2 || r.3 || r.4 || r.5 || r.6))
    );

    // Activating internal transfers on Polygon USDC opens "send".
    sqlx::raw_sql(
        "INSERT INTO payments.internal_transfer_activations(asset_network_id, approval_reference, max_operation_minor)
         SELECT m.id, 'TEST-FIXTURE', 100000000 FROM wallets.asset_networks m
         JOIN wallets.assets a ON a.id = m.asset_id JOIN wallets.networks n ON n.id = m.network_id
         WHERE a.symbol = 'USDC' AND n.code = 'polygon'",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    assert!(usdc(&read(alice.id).await).1);

    // Emergency suspensions close the product (and only it).
    let operators = world.operators().await;
    for scope in ["INTERNAL_TRANSFER", "ONRAMP"] {
        sqlx::query(
            "INSERT INTO admin.financial_suspensions(scope, reason, suspended_by)
             VALUES ($1, 'Provider outage drill for capabilities', $2)",
        )
        .bind(scope)
        .bind(operators.one)
        .execute(&world.pool)
        .await
        .unwrap();
    }
    assert_eq!(
        usdc(&read(alice.id).await),
        ("USDC".into(), false, false, false, true, true, true)
    );
}

/// DEC-062 (incident DP-03A336C500FCF1D8): a funding transfer whose provider
/// reports a malformed hash keeps its order FUNDING while lookups continue;
/// an order an earlier release parked as FUNDING_UNDER_REVIEW resumes on the
/// next pass; the payment then completes with no operator and no second
/// funding transfer.
#[sqlx::test(migrator = "MIGRATOR")]
async fn a_funding_transfer_with_an_invalid_hash_recovers_without_an_operator(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 100_000_000).await;
    let beneficiary = world.beneficiary(&alice).await;
    let provider = Onswitch {
        quote: Mutex::new(Some(offramp_quote())),
        ..Onswitch::default()
    };
    let quote = world
        .quote(&alice, pay_anyone(beneficiary), provider)
        .await
        .unwrap();
    let token = world.confirm(&alice, quote.challenge.unwrap()).await;
    let order = world
        .service
        .submit(
            alice.id,
            &alice.session,
            "dec062-funding-0001",
            Some(&token),
            quote.id,
        )
        .await
        .unwrap()
        .id;
    let provider = Onswitch {
        initiation: Mutex::new(Some(Ok(offramp_record("AWAITING_DEPOSIT")))),
        ..Onswitch::default()
    };
    executor(&world, provider).run_once(10).await.unwrap();
    let funding = WithdrawalExecutor::new(world.execution.clone(), Funding, 60);
    assert_eq!(funding.run_once(10).await.unwrap().submitted, 1);
    let withdrawal: Uuid =
        sqlx::query_scalar("SELECT id FROM payments.withdrawals WHERE payment_order_id = $1")
            .bind(order)
            .fetch_one(&world.pool)
            .await
            .unwrap();

    // The provider reports the transfer successful with a malformed hash.
    let recorded: String = sqlx::query_scalar(
        "SELECT withdrawals.record_provider_status($1, 'SUCCEEDED', 'successful',
                '0xnot-a-transaction-hash', NULL, NULL, $2)",
    )
    .bind(withdrawal)
    .bind(vec![0x71u8; 32])
    .fetch_one(&acting_as(&world.pool, "deypay_withdrawal_executor"))
    .await
    .unwrap();
    assert_eq!(recorded, "SUBMITTED");
    let held: (String, Option<String>, Option<String>) = sqlx::query_as(
        "SELECT status, status_reason, transaction_hash FROM payments.withdrawals WHERE id = $1",
    )
    .bind(withdrawal)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        held,
        (
            "SUBMITTED".into(),
            Some("PROVIDER_HASH_INVALID".into()),
            None
        )
    );
    assert_eq!(world.order_status(order).await.0, "FUNDING");

    // The state an earlier release left both in: resumed on the next pass.
    sqlx::raw_sql(&format!(
        "UPDATE payments.withdrawals SET status = 'UNDER_REVIEW' WHERE id = '{withdrawal}';
         UPDATE payments.payment_orders SET status = 'UNDER_REVIEW', status_reason = 'FUNDING_UNDER_REVIEW'
         WHERE id = '{order}';"
    ))
    .execute(&world.pool)
    .await
    .unwrap();
    world.only_due(order).await;
    executor(&world, Onswitch::default())
        .run_once(10)
        .await
        .unwrap();
    assert_eq!(
        world.order_status(order).await,
        ("FUNDING".into(), Some("FUNDING_RECOVERING".into()))
    );
    let resynced: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM audit.audit_events WHERE action = 'PAYMENT_FUNDING_RESYNCED' AND resource_id = $1",
    )
    .bind(order)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(resynced, 1);

    // The funding transfer is looked up again (never resubmitted); a valid
    // hash and final chain evidence fund the order.
    sqlx::query("UPDATE payments.withdrawals SET next_check_at = now() WHERE id = $1")
        .bind(withdrawal)
        .execute(&world.pool)
        .await
        .unwrap();
    let report = funding.run_once(10).await.unwrap();
    assert_eq!((report.submitted, report.looked_up), (0, 1));
    let verifier = WithdrawalVerifier::new(
        world.verification.clone(),
        vec![Chain(
            final_transfer(PROVIDER_DEPOSIT, "10000000"),
            "89818933",
        )],
    );
    assert_eq!(verifier.run_once(10).await.unwrap().settled, 1);
    assert_eq!(
        world.order_status(order).await,
        ("PROCESSING".into(), Some("FUNDED".into()))
    );
    let provider = Onswitch {
        status: Mutex::new(Some(PaymentRecord {
            hash: Some(hash(0xa3)),
            ..offramp_record("COMPLETED")
        })),
        ..Onswitch::default()
    };
    world.only_due(order).await;
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(world.order_status(order).await.0, "COMPLETED");
    let counts: (i64, i64, i64) = sqlx::query_as(
        "SELECT (SELECT count(*) FROM payments.withdrawals WHERE payment_order_id = $1),
                (SELECT count(*) FROM payments.withdrawal_resolutions WHERE withdrawal_id = $2),
                (SELECT count(*) FROM payments.payment_resolutions WHERE order_id = $1)",
    )
    .bind(order)
    .bind(withdrawal)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(counts, (1, 0, 0));
    assert_eq!(world.violations().await, 0);
}

/// DEC-062: a Solana fee recipient is compared exactly (base58 is case
/// sensitive); a recipient that differs only in letter case is another
/// address, so the payment ends before any instruction is shown.
#[sqlx::test(migrator = "MIGRATOR")]
async fn a_solana_fee_recipient_differing_in_case_is_refused(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.enable_solana().await;
    world.verify_revenue().await;
    let alice = world.customer_with(1, 0, Some(CUSTOMER_SOLANA)).await;
    let quote = world.onramp_quote_on(&alice, "solana").await;
    let order = world
        .service
        .submit(alice.id, &alice.session, "onramp-sol-case", None, quote.id)
        .await
        .unwrap()
        .id;
    let provider = Onswitch {
        initiation: Mutex::new(Some(Ok(PaymentRecord {
            developer_fee: Some(FeeLine {
                recipient: Some(REVENUE_SOLANA.to_lowercase()),
                ..solana_fee_line("0.05")
            }),
            ..solana_onramp_record("AWAITING_DEPOSIT", None)
        }))),
        ..Onswitch::default()
    };
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(
        world.order_status(order).await.1.as_deref(),
        Some("PROVIDER_FEE_RECIPIENT_MISMATCH")
    );
}
