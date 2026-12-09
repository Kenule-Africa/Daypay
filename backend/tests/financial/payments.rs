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
    BalanceEvidence, BalanceSource, BalanceTarget, ChainEvidence, ChainReport, ChainTransfer,
    ChainTransferSource, SourceError, VerificationTarget, WithdrawalExecutor, WithdrawalService,
    WithdrawalVerifier,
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
static TOKENS: AtomicU64 = AtomicU64::new(0x9000_0000);
const POLYGON_USDC: &str = "0x3c499c542cef5e3811e1192ce70d8cc03d5c3359";
const POLYGON_USDT: &str = "0xc2132d05d31c914a87c6611c10748aeb04b58e8f";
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
        .bind(json!({"POLYGON": address}))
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
        sqlx::query(
            "UPDATE wallets.wallet_addresses SET status = 'ACTIVE', verification_status = 'VERIFIED', verified_at = now(),
                 activated_at = now(), evidence_reference = 'TEST-FIXTURE', evidence_sha256 = sha256('fixture'::bytea)
             WHERE address = $1",
        )
        .bind(&address)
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
            )
            .await
            .unwrap()
            .id
    }
}

// ---------------------------------------------------------------------------
// Test doubles
// ---------------------------------------------------------------------------

/// OnSwitch's documented payment answers, scripted per test.
#[derive(Default)]
struct Onswitch {
    quote: Mutex<Option<Quote>>,
    /// Every quote request received, to check exactly what was sent.
    quoted: std::sync::Arc<Mutex<Vec<QuoteRequest>>>,
    initiation: Mutex<Option<Result<PaymentRecord, ProviderError>>>,
    initiated: std::sync::Arc<Mutex<Vec<InitiateRequest>>>,
    status: Mutex<Option<PaymentRecord>>,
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
                addresses: vec![("POLYGON".into(), REVENUE_ADDRESS.into())],
            },
            0x17,
        ))
    }

    async fn wallet_balance(
        &self,
        _: &str,
    ) -> Result<Evidenced<Vec<(String, String)>>, ProviderError> {
        Ok(evidenced(
            vec![("polygon:usdc".into(), "0.05".into())],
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
        _: u32,
    ) -> Result<Evidenced<(Vec<ProviderTransfer>, bool)>, ProviderError> {
        Ok(evidenced(
            (self.revenue_history.lock().unwrap().clone(), false),
            0x19,
        ))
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
    // Conversion pricing can never carry a fee.
    assert_eq!(
        sqlstate(
            &world.pool,
            "INSERT INTO payments.pricing_policies(operation_type, developer_fee_bps, approval_reference)
             VALUES ('CONVERSION', 50, 'x')"
        )
        .await
        .as_deref(),
        Some("23514")
    );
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
    let report = match executor(&world, provider).run_once(10).await {
        Ok(report) => report,
        // The store reports only SQLSTATEs; repeat the receipt call to see
        // the database's own message.
        Err(error) => {
            let wallet: Uuid = scalar(&world.pool, "SELECT id FROM payments.revenue_wallets").await;
            let replay = sqlx::query("SELECT withdrawals.record_revenue_receipts($1, $2, $3)")
                .bind(wallet)
                .bind(json!([{
                    "asset": "polygon:usdc", "hash": hash(0x5e), "amount": "0.05",
                    "address": REVENUE_ADDRESS, "reference": reference.to_string(),
                }]))
                .bind(vec![9u8; 32])
                .execute(&acting_as(&world.pool, "deypay_withdrawal_executor"))
                .await;
            panic!("revenue history run failed ({error:?}); receipt replay: {replay:?}");
        }
    };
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
    let again = PgPaymentExecution::new(acting_as(&world.pool, "deypay_withdrawal_executor"));
    let wallet: Uuid = scalar(&world.pool, "SELECT id FROM payments.revenue_wallets").await;
    let added = again
        .record_revenue_receipts(wallet, revenue_receipts(&[receipt]), [0x20; 32])
        .await
        .unwrap();
    assert_eq!(added, 0);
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
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn an_onramp_order_takes_no_debit_and_credits_only_through_deposits(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    world.configure_revenue().await;
    world.verify_revenue().await;
    let alice = world.customer(1, 0).await;
    // 15,000 NGN buys 9.95 USDC after the 0.05 fee, paid in USDC.
    let provider = Onswitch {
        quote: Mutex::new(Some(Quote {
            rate: "1500".into(),
            expires_at: None,
            source: amount("15000", "NGN"),
            destination: amount("9.95", "USDC"),
            fee: None,
            developer_fee: Some(fee_line("0.05")),
        })),
        ..Onswitch::default()
    };
    let quote = world
        .quote(
            &alice,
            QuoteInput {
                kind: PaymentKind::Onramp,
                asset: "USDC",
                network: "polygon",
                to_asset: None,
                amount: "15000",
                exact_output: false,
                beneficiary: None,
            },
            provider,
        )
        .await
        .unwrap();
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
    assert_eq!(world.balance(alice.id).await, ("0".into(), "0".into()));

    // The provider's bank instructions become the order's.
    let expires = "2099-01-01T00:00:00Z";
    let provider = Onswitch {
        initiation: Mutex::new(Some(Ok(PaymentRecord {
            reference: String::new(),
            status: "AWAITING_DEPOSIT".into(),
            kind: "ONRAMP".into(),
            rate: Some("1500".into()),
            source: Some(amount("15000", "NGN")),
            destination: Some(amount("9.95", "USDC")),
            developer_fee: Some(fee_line("0.05")),
            deposit: Some(Deposit {
                amount: "15000".into(),
                expires_at: Some(expires.into()),
                account_number: Some("9876543210".into()),
                account_name: Some("OnSwitch Collections".into()),
                bank_code: Some("100".into()),
                bank_name: Some("Collection Bank".into()),
                ..Deposit::default()
            }),
            hash: None,
            explorer_url: None,
        }))),
        ..Onswitch::default()
    };
    executor(&world, provider).run_once(10).await.unwrap();
    let awaiting = world.service.order(alice.id, order.id).await.unwrap();
    assert_eq!(awaiting.status, "AWAITING_PAYMENT");
    let instructions = awaiting.payment_instructions.unwrap();
    assert_eq!(instructions["account_number"], "9876543210");
    assert_eq!(instructions["amount_minor"], "1500000");

    // Completion records delivery and earns the fee (4120), but the
    // customer is credited only by the deposit pipeline on chain evidence.
    let provider = Onswitch {
        status: Mutex::new(Some(PaymentRecord {
            reference: String::new(),
            status: "COMPLETED".into(),
            kind: "ONRAMP".into(),
            rate: Some("1500".into()),
            source: Some(amount("15000", "NGN")),
            destination: Some(amount("9.95", "USDC")),
            developer_fee: Some(fee_line("0.05")),
            deposit: None,
            hash: Some(hash(0xd1)),
            explorer_url: None,
        })),
        ..Onswitch::default()
    };
    world.due_now(order.id).await;
    executor(&world, provider).run_once(10).await.unwrap();
    assert_eq!(world.order_status(order.id).await.0, "COMPLETED");
    assert_eq!(world.balance(alice.id).await, ("0".into(), "0".into()));
    assert_eq!(world.platform("4120").await, "50000");
    assert_eq!(world.platform("1180").await, "50000");
    let hints: Vec<(String, String)> = sqlx::query_as(
        "SELECT tx_hash, source FROM payments.deposit_recovery_hints WHERE recipient_address = $1",
    )
    .bind(&alice.address)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(hints, [(hash(0xd1), "PAYMENT_ORDER".to_owned())]);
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

    // The provider never created them: after the safety window they are
    // cancelled and the whole reservation returns.
    // (The fixture ages the orders; the guard keeps created_at immutable.)
    sqlx::raw_sql(
        "ALTER TABLE payments.payment_orders DISABLE TRIGGER guard_payment_order;
         UPDATE payments.payment_orders SET created_at = now() - interval '1 hour', next_check_at = now();
         ALTER TABLE payments.payment_orders ENABLE TRIGGER guard_payment_order;",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    payments.run_once(10).await.unwrap();
    let cancelled: i64 = scalar(
        &world.pool,
        "SELECT count(*) FROM payments.payment_orders
         WHERE status = 'CANCELLED' AND status_reason = 'NOT_CREATED_BY_PROVIDER'",
    )
    .await;
    assert_eq!(cancelled, 2);
    assert_eq!(
        world.balance(alice.id).await,
        ("100000000".into(), "0".into())
    );
    let not_earned: i64 = scalar(
        &world.pool,
        "SELECT count(*) FROM payments.developer_fees WHERE status = 'NOT_EARNED'",
    )
    .await;
    assert_eq!(not_earned, 2);
    assert_eq!(world.platform("1180").await, "0");
    assert_eq!(world.violations().await, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn runtime_roles_reach_only_their_payment_interface(pool: PgPool) {
    let world = setup(pool).await;
    let checks: [(&str, &str); 6] = [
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
