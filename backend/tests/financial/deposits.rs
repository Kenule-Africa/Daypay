//! PostgreSQL tests for stablecoin deposits (IMP-P9-001–010; test strategy
//! §18; SEC-DEP-001–008, SEC-WHK-004–007). Every scenario runs the production
//! migrations and grant scripts. Webhooks are recorded as
//! deypay_provider_webhooks and processed as deypay_provider_worker; chain
//! evidence is recorded as deypay_deposit_observer, credits as
//! deypay_deposit_processor and customer reads as deypay_app. Operators act
//! through logins bound in ledger.operator_logins. The registry rows, the
//! CUSTOMER_CREDIT activation and the chain evidence are test fixtures: no
//! provider, network or chain source is contacted, and none of this is
//! sandbox or production evidence.
use deypay_finops::deposits::discovery::*;
use deypay_finops::deposits::postgres::{
    PgDepositCredits, PgDepositDiscovery, PgDepositEvidence, PgDeposits,
};
use deypay_finops::deposits::service::*;
use deypay_finops::execution::provider_jobs::{PgProviderJobs, PgWebhookInbox};
use deypay_finops::webhooks::evidence::EvidenceKeyring;
use deypay_providers::contracts::operations::{
    EvidenceFailure, HeaderSource, IntakeOutcome, ProviderEnvironment, ProviderJobStore,
    RecordedWebhook, VerifiedWebhook, WebhookAuthenticator, WebhookEventType, WebhookInbox,
    WebhookIntake,
};
use deypay_providers::onswitch::{OnSwitchConfig, OnSwitchWebhooks, ServiceKey, webhook_signature};
use deypay_shared::config::Environment;
use deypay_shared::database::MIGRATOR;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use sqlx::PgPool;
use sqlx::postgres::PgPoolOptions;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use uuid::Uuid;

const SCRIPTS: [&str; 10] = [
    include_str!("../../../infrastructure/postgres/ledger-roles.psql"),
    include_str!("../../../infrastructure/postgres/wallet-roles.psql"),
    include_str!("../../../infrastructure/postgres/payments-roles.psql"),
    include_str!("../../../infrastructure/postgres/provider-roles.psql"),
    include_str!("../../../infrastructure/postgres/deposit-roles.psql"),
    include_str!("../../../infrastructure/postgres/ledger-grants.psql"),
    include_str!("../../../infrastructure/postgres/wallet-grants.psql"),
    include_str!("../../../infrastructure/postgres/payments-grants.psql"),
    include_str!("../../../infrastructure/postgres/provider-grants.psql"),
    include_str!("../../../infrastructure/postgres/deposit-grants.psql"),
];
const COMPLIANCE_LOGIN: &str = "deypay_test_deposit_compliance";
const OPERATIONS_LOGIN: &str = "deypay_test_deposit_operations";
const OUTSIDER_LOGIN: &str = "deypay_test_deposit_outsider";

const POLYGON_USDC: &str = "0x3c499c542cef5e3811e1192ce70d8cc03d5c3359";
const POLYGON_USDT: &str = "0xc2132d05d31c914a87c6611c10748aeb04b58e8f";
const TEST_USDT_18: &str = "0x4444444444444444444444444444444444444444";
const SOLANA_USDC: &str = "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
const ALICE_EVM: &str = "0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f";
const BOB_EVM: &str = "0x6d5d1c6f3e4a7b2c9f0e8d7c6b5a4f3e2d1c0b9b";
const STRANGER_EVM: &str = "0x7777777777777777777777777777777777777777";
const ALICE_SOLANA: &str = "9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM";
const UNIT: u128 = 1_000_000;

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

/// Connections whose session user is `login`, as if that login had
/// authenticated. Only the test administrator can open such sessions.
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

/// A role standing in for an operator login, created once per cluster.
async fn test_role(pool: &PgPool, name: &str) {
    sqlx::raw_sql(&format!(
        "DO $$ BEGIN
             CREATE ROLE {name} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
                 IN ROLE deypay_ledger_controller;
         EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL;
         END $$"
    ))
    .execute(pool)
    .await
    .unwrap();
}

/// The SQLSTATE of `sql` run on `pool` (rolled back), or None when it succeeds.
async fn sqlstate(pool: &PgPool, sql: &str) -> Option<String> {
    let mut tx = pool.begin().await.unwrap();
    let error = sqlx::raw_sql(sql).execute(&mut *tx).await.err();
    error.and_then(|e| {
        e.as_database_error()
            .and_then(|db| db.code())
            .map(|c| c.into_owned())
    })
}

/// The SQLSTATE of `sql` run as `role` (rolled back).
async fn sqlstate_as(pool: &PgPool, role: &str, sql: &str) -> Option<String> {
    sqlstate(pool, &format!("SET LOCAL ROLE {role}; {sql}")).await
}

async fn scalar<T>(pool: &PgPool, sql: &str) -> T
where
    T: Send + Unpin + for<'r> sqlx::Decode<'r, sqlx::Postgres> + sqlx::Type<sqlx::Postgres>,
{
    sqlx::query_scalar(sql).fetch_one(pool).await.unwrap()
}

fn now() -> i64 {
    i64::try_from(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs(),
    )
    .unwrap()
}

fn evm_tx(n: u64) -> String {
    format!("0x{n:064x}")
}

/// A Solana signature decoding to exactly 64 bytes: 63 zero bytes and one
/// non-zero byte.
fn solana_tx(digit: char) -> String {
    format!("{}{digit}", "1".repeat(63))
}

struct World {
    pool: PgPool,
    app: PgDeposits,
    credits: PgDepositCredits,
    evidence: PgDepositEvidence,
    inbox: PgWebhookInbox,
    jobs: PgProviderJobs,
    worker: PgPool,
    usdc: Uuid,
    onswitch: Uuid,
    compliance: Uuid,
    operations: Uuid,
}

async fn setup(pool: PgPool) -> World {
    sqlx::raw_sql(SCRIPTS[0]).execute(&pool).await.unwrap();
    for login in [COMPLIANCE_LOGIN, OPERATIONS_LOGIN, OUTSIDER_LOGIN] {
        test_role(&pool, login).await;
    }
    for script in &SCRIPTS[1..] {
        sqlx::raw_sql(script).execute(&pool).await.unwrap();
    }
    sqlx::raw_sql(
        "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox');
         INSERT INTO wallets.networks(code, name, chain_family, chain_identifier, enabled, deposits_enabled,
             required_confirmations, confirmation_policy_reference, evidence_reference) VALUES
             ('polygon', 'Polygon', 'EVM', '137', true, true, 3, 'TEST-FIXTURE finalized block', 'TEST-FIXTURE'),
             ('solana', 'Solana', 'SOLANA', '5eykt4UsFv8P8NJdTREpY1vzqKqZKvdpKuc147dw2N9d', true, true, NULL,
              'TEST-FIXTURE finalized commitment', 'TEST-FIXTURE'),
             ('testchain', 'Test chain', 'EVM', '31337', true, false, NULL, NULL, 'TEST-FIXTURE');",
    )
    .execute(&pool)
    .await
    .unwrap();
    let id = |sql: &'static str| {
        let pool = pool.clone();
        async move { scalar::<Uuid>(&pool, sql).await }
    };
    let usdc = id("SELECT id FROM wallets.assets WHERE symbol = 'USDC'").await;
    let onswitch =
        id("SELECT id FROM integrations.providers WHERE provider_code = 'ONSWITCH'").await;
    let polygon = id("SELECT id FROM wallets.networks WHERE code = 'polygon'").await;
    for (asset, network, contract, decimals, deposits) in [
        ("USDC", "polygon", POLYGON_USDC, 6, true),
        ("USDT", "polygon", POLYGON_USDT, 6, true),
        ("USDC", "solana", SOLANA_USDC, 6, true),
        ("USDT", "testchain", TEST_USDT_18, 18, false),
    ] {
        sqlx::query(
            "INSERT INTO wallets.asset_networks(asset_id, network_id, token_contract, token_decimals, deposit_enabled,
                 status, verification_status, evidence_reference, verified_at)
             SELECT a.id, n.id, $3, $4, $5, 'ENABLED', 'VERIFIED', 'TEST-FIXTURE', now()
             FROM wallets.assets a, wallets.networks n WHERE a.symbol = $1 AND n.code = $2",
        )
        .bind(asset)
        .bind(network)
        .bind(contract)
        .bind(decimals)
        .bind(deposits)
        .execute(&pool)
        .await
        .unwrap();
    }
    sqlx::query(
        "INSERT INTO integrations.provider_networks(provider_id, provider_network_code, network_id, evidence_reference)
         VALUES ($1, 'polygon', $2, 'TEST-FIXTURE')",
    )
    .bind(onswitch)
    .bind(polygon)
    .execute(&pool)
    .await
    .unwrap();

    // Operators with the deposit, reconciliation and ledger-control permissions.
    let role: Uuid = scalar(
        &pool,
        "INSERT INTO audit.admin_roles(role_code, description) VALUES ('DEPOSIT_OPERATIONS', 'fixture') RETURNING id",
    )
    .await;
    sqlx::query(
        "INSERT INTO audit.role_permissions(role_id, permission_id)
         SELECT $1, id FROM audit.admin_permissions
         WHERE permission_code LIKE 'DEPOSIT_%' OR permission_code LIKE 'LEDGER_%'
            OR permission_code = 'RECONCILIATION_OPERATE'",
    )
    .bind(role)
    .execute(&pool)
    .await
    .unwrap();
    let mut operators = Vec::new();
    for (login, email, assigned) in [
        (COMPLIANCE_LOGIN, "compliance@ops.test", true),
        (OPERATIONS_LOGIN, "operations@ops.test", true),
        (OUTSIDER_LOGIN, "outsider@ops.test", false),
    ] {
        let user: Uuid = sqlx::query_scalar(
            "INSERT INTO identity.users(email, status, email_verified_at) VALUES ($1, 'CONTACT_VERIFIED', now())
             RETURNING id",
        )
        .bind(email)
        .fetch_one(&pool)
        .await
        .unwrap();
        if assigned {
            sqlx::query("INSERT INTO audit.admin_assignments(user_id, role_id) VALUES ($1, $2)")
                .bind(user)
                .bind(role)
                .execute(&pool)
                .await
                .unwrap();
        }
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
        app: PgDeposits::new(acting_as(&pool, "deypay_app")),
        credits: PgDepositCredits::new(acting_as(&pool, "deypay_deposit_processor")),
        evidence: PgDepositEvidence::new(acting_as(&pool, "deypay_deposit_observer")),
        inbox: PgWebhookInbox::new(
            acting_as(&pool, "deypay_provider_webhooks"),
            ProviderEnvironment::Sandbox,
        ),
        jobs: PgProviderJobs::new(
            acting_as(&pool, "deypay_provider_worker"),
            ProviderEnvironment::Sandbox,
            60,
        ),
        worker: acting_as(&pool, "deypay_provider_worker"),
        usdc,
        onswitch,
        compliance: operators[0],
        operations: operators[1],
        pool,
    }
}

fn receive(identity: &str, transfer: Value) -> VerifiedWebhook {
    VerifiedWebhook {
        identity: identity.to_owned(),
        event_type: WebhookEventType::WalletReceive,
        operation_reference: None,
        observation: None,
        provider_status: Some(String::from("receive")),
        data: json!({"type": "receive", "transfer": transfer}),
        payload_sha256: Sha256::digest(identity.as_bytes()).into(),
    }
}

/// The OnSwitch adapter's normalized transfer (onswitch.rs `incoming_transfer`).
fn transfer(tx: &str, to: &str, token: &str, amount: &str) -> Value {
    json!({"network": "polygon", "token": token, "recipient": to, "tx_hash": tx, "amount": amount,
           "decimals": 6, "external_wallet": "wallet-alice"})
}

fn chain_transfer(
    index: &str,
    token: &str,
    to: &str,
    amount: &str,
    block: &str,
    confirmations: u32,
    finalized: bool,
) -> ChainTransfer {
    ChainTransfer {
        transfer_index: index.to_owned(),
        token_contract: token.to_owned(),
        recipient: to.to_owned(),
        memo: None,
        amount_base_units: amount.to_owned(),
        block_reference: block.to_owned(),
        confirmations: Some(confirmations),
        finalized,
    }
}

fn evidence(tag: u8) -> ChainEvidence {
    ChainEvidence {
        report: ChainReport::NotFound,
        evidence_reference: format!("rpc-fixture:{tag}"),
        sha256: [tag; 32],
        observed_at: now(),
    }
}

#[derive(Debug, sqlx::FromRow)]
struct Row {
    id: Uuid,
    status: String,
    finality_status: String,
    review_reason: Option<String>,
    transfer_index: Option<String>,
    credit_event_key: Option<String>,
    amount_minor: Option<String>,
    credit_journal_id: Option<Uuid>,
    user_id: Uuid,
}

impl World {
    /// A KYC-approved customer with wallets and their ledger accounts.
    async fn customer(&self, email: &str) -> Uuid {
        let id: Uuid = sqlx::query_scalar(
            "INSERT INTO identity.users(email, status, email_verified_at) VALUES ($1, 'KYC_APPROVED', now()) RETURNING id",
        )
        .bind(email)
        .fetch_one(&self.pool)
        .await
        .unwrap();
        sqlx::query("SELECT wallets.initialize_customer_wallets($1)")
            .bind(id)
            .execute(&self.pool)
            .await
            .unwrap();
        id
    }

    /// A verified deposit address, recorded as the provisioning worker would.
    async fn address(
        &self,
        customer: Uuid,
        asset: &str,
        network: &str,
        address: &str,
        status: &str,
    ) -> Uuid {
        let id: Uuid = sqlx::query_scalar(
            "INSERT INTO wallets.wallet_addresses(wallet_profile_id, asset_id, asset_network_id, network_id, provider_id,
                 address, external_wallet_reference, status)
             SELECT w.id, w.asset_id, an.id, an.network_id, $5, $4, 'wallet-alice', 'PENDING_VERIFICATION'
             FROM wallets.wallet_profiles w
             JOIN wallets.asset_networks an ON an.asset_id = w.asset_id
             JOIN wallets.networks n ON n.id = an.network_id
             WHERE w.user_id = $1 AND w.asset_symbol = $2 AND n.code = $3
             RETURNING id",
        )
        .bind(customer)
        .bind(asset)
        .bind(network)
        .bind(address)
        .bind(self.onswitch)
        .fetch_one(&self.pool)
        .await
        .unwrap();
        sqlx::query(
            "UPDATE wallets.wallet_addresses SET status = 'ACTIVE', verification_status = 'VERIFIED', verified_at = now(),
                 activated_at = now(), evidence_reference = 'TEST-FIXTURE', evidence_sha256 = sha256('fixture'::bytea)
             WHERE id = $1",
        )
        .bind(id)
        .execute(&self.pool)
        .await
        .unwrap();
        if status != "ACTIVE" {
            sqlx::query(
                "UPDATE wallets.wallet_addresses SET status = $2,
                     retired_at = CASE WHEN $2 = 'RETIRED' THEN now() END,
                     retirement_reason = CASE WHEN $2 = 'RETIRED' THEN 'fixture rotation' END
                 WHERE id = $1",
            )
            .bind(id)
            .bind(status)
            .execute(&self.pool)
            .await
            .unwrap();
        }
        id
    }

    async fn deliver(&self, event: &VerifiedWebhook) -> String {
        let recorded = self.inbox.record("ONSWITCH", event).await.unwrap();
        if recorded.duplicate {
            return String::from("DUPLICATE_DELIVERY");
        }
        let job = self.jobs.claim(&["ONSWITCH"]).await.unwrap().unwrap();
        // The worker's call, made directly so a failure reports the database error.
        sqlx::query_scalar("SELECT integrations.process_provider_webhook($1, $2)")
            .bind(job.id)
            .bind(job.lease)
            .fetch_one(&self.worker)
            .await
            .unwrap()
    }

    async fn chain(
        &self,
        network: &str,
        tx: &str,
        transfer: ChainTransfer,
        tag: u8,
    ) -> RecordedTransfer {
        self.evidence
            .record_transfer(network, tx, &transfer, &evidence(tag))
            .await
            .unwrap()
    }

    async fn row(&self, deposit: Uuid) -> Row {
        sqlx::query_as(
            "SELECT id, status::text AS status, finality_status, review_reason, transfer_index,
                    credit_event_key, amount_minor::text AS amount_minor, credit_journal_id, user_id
             FROM payments.deposits WHERE id = $1",
        )
        .bind(deposit)
        .fetch_one(&self.pool)
        .await
        .unwrap()
    }

    async fn only_deposit(&self, tx: &str) -> Row {
        let ids: Vec<Uuid> =
            sqlx::query_scalar("SELECT id FROM payments.deposits WHERE blockchain_tx_hash = $1")
                .bind(tx)
                .fetch_all(&self.pool)
                .await
                .unwrap();
        assert_eq!(ids.len(), 1, "exactly one deposit for {tx}");
        self.row(ids[0]).await
    }

    /// A final USDC deposit to Alice's polygon address, chain-identified.
    async fn final_deposit(&self, tx: &str, amount: &str) -> Uuid {
        let recorded = self
            .chain(
                "polygon",
                tx,
                chain_transfer("log:4", POLYGON_USDC, ALICE_EVM, amount, "900", 5, true),
                1,
            )
            .await;
        let deposit = recorded.deposit.unwrap();
        assert_eq!(self.row(deposit).await.status, "SCREENING");
        deposit
    }

    async fn decide(
        &self,
        login: &'static str,
        operator: Uuid,
        deposit: Uuid,
        decision: &str,
    ) -> Result<String, String> {
        sqlx::query_scalar("SELECT deposits.decide_screening($1, $2, 'fixture decision', $3)")
            .bind(deposit)
            .bind(decision)
            .bind(operator)
            .fetch_one(&session_as(&self.pool, login))
            .await
            .map_err(|e| {
                e.as_database_error()
                    .and_then(|db| db.code())
                    .map(|c| c.into_owned())
                    .unwrap_or_default()
            })
    }

    async fn resolve(&self, deposit: Uuid, resolution: &str) -> Result<String, String> {
        sqlx::query_scalar("SELECT deposits.resolve_review($1, $2, 'fixture resolution', $3)")
            .bind(deposit)
            .bind(resolution)
            .bind(self.operations)
            .fetch_one(&session_as(&self.pool, OPERATIONS_LOGIN))
            .await
            .map_err(|e| {
                e.as_database_error()
                    .and_then(|db| db.code())
                    .map(|c| c.into_owned())
                    .unwrap_or_default()
            })
    }

    async fn activate_credit(&self, asset: Uuid, ceiling: u128) {
        sqlx::query(
            "INSERT INTO ledger.capability_activations(capability, asset_id, approval_reference, max_operation_minor)
             VALUES ('CUSTOMER_CREDIT', $1, 'TEST-FIXTURE', $2::numeric)",
        )
        .bind(asset)
        .bind(ceiling.to_string())
        .execute(&self.pool)
        .await
        .unwrap();
    }

    /// The custody account an operator opens for one provider and network.
    async fn open_custody(&self, chart: &str, asset: Uuid, instance: &str) -> Uuid {
        sqlx::query_scalar("SELECT ledger.open_platform_account($1, $2, $3, $4)")
            .bind(chart)
            .bind(asset)
            .bind(instance)
            .bind(self.operations)
            .fetch_one(&session_as(&self.pool, OPERATIONS_LOGIN))
            .await
            .unwrap()
    }

    async fn available(&self, customer: Uuid, asset: Uuid) -> u128 {
        let text: String =
            sqlx::query_scalar("SELECT available_minor FROM ledger.customer_balance($1, $2)")
                .bind(customer)
                .bind(asset)
                .fetch_one(&self.pool)
                .await
                .unwrap();
        text.parse().unwrap()
    }

    async fn journals(&self) -> i64 {
        scalar(&self.pool, "SELECT count(*) FROM ledger.journals").await
    }

    async fn violations(&self) -> Vec<String> {
        sqlx::query_scalar("SELECT kind FROM ledger.integrity_violations()")
            .fetch_all(&self.pool)
            .await
            .unwrap()
    }

    async fn retry_now(&self, deposit: Uuid) {
        sqlx::query("UPDATE payments.deposits SET next_credit_attempt_at = NULL WHERE id = $1")
            .bind(deposit)
            .execute(&self.pool)
            .await
            .unwrap();
    }
}

// ---------------------------------------------------------------------------
// IMP-P9-002/003/007: ingestion, identification and duplicates
// ---------------------------------------------------------------------------

#[sqlx::test(migrator = "MIGRATOR")]
async fn provider_webhooks_record_and_attribute_deposits_but_never_credit(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    world
        .address(alice, "USDT", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    // Everything a credit could need, except finality evidence and screening.
    world.activate_credit(world.usdc, 1_000_000 * UNIT).await;
    world
        .open_custody("1100", world.usdc, "onswitch.polygon")
        .await;
    let tx = evm_tx(1);
    // A checksummed (mixed-case) address and hash are canonicalized.
    let mixed = ALICE_EVM.replace("c4c", "C4C");
    let event = receive(
        "wallet:a:receive:1",
        transfer(
            &tx.to_uppercase().replacen("0X", "0x", 1),
            &mixed,
            POLYGON_USDC,
            "100000000",
        ),
    );
    assert_eq!(world.deliver(&event).await, "DEPOSIT_RECORDED");
    let deposit = world.only_deposit(&tx).await;
    assert_eq!(
        (
            deposit.status.as_str(),
            deposit.finality_status.as_str(),
            deposit.user_id
        ),
        ("DETECTED", "UNVERIFIED", alice)
    );
    assert_eq!(deposit.amount_minor.as_deref(), Some("100000000"));
    assert_eq!(
        (deposit.transfer_index, deposit.credit_event_key),
        (None, None),
        "provisional until chain evidence"
    );
    // A DEPOSIT transaction follows the deposit and records every status change.
    let (kind, status): (String, String) = sqlx::query_as(
        "SELECT t.transaction_type, t.status::text FROM payments.transactions t
         JOIN payments.deposits d ON d.transaction_id = t.id WHERE d.id = $1",
    )
    .bind(deposit.id)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!((kind.as_str(), status.as_str()), ("DEPOSIT", "DETECTED"));
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM integrations.outbox_events WHERE event_type = 'DEPOSIT_DETECTED'"
        )
        .await,
        1
    );

    // The same delivery again, and the same transfer under another delivery identity.
    assert_eq!(world.deliver(&event).await, "DUPLICATE_DELIVERY");
    let again = receive(
        "wallet:a:receive:1:redelivered",
        transfer(&tx, ALICE_EVM, POLYGON_USDC, "100000000"),
    );
    assert_eq!(world.deliver(&again).await, "DEPOSIT_MATCHED");
    world.only_deposit(&tx).await;

    // Observations that cannot be attributed are kept, never deposits.
    let mut held = Vec::new();
    for (identity, body, outcome) in [
        (
            "w:unknown",
            transfer(&evm_tx(2), STRANGER_EVM, POLYGON_USDC, "5"),
            "UNKNOWN_ADDRESS",
        ),
        (
            "w:token",
            transfer(
                &evm_tx(3),
                ALICE_EVM,
                "0x9999999999999999999999999999999999999999",
                "5",
            ),
            "UNSUPPORTED_TOKEN",
        ),
        (
            "w:network",
            {
                let mut b = transfer(&evm_tx(4), ALICE_EVM, POLYGON_USDC, "5");
                b["network"] = json!("ethereum");
                b
            },
            "UNMAPPED_NETWORK",
        ),
        (
            "w:decimals",
            {
                let mut b = transfer(&evm_tx(5), ALICE_EVM, POLYGON_USDC, "5");
                b["decimals"] = json!(18);
                b
            },
            "DECIMALS_MISMATCH",
        ),
        (
            "w:wallet",
            {
                let mut b = transfer(&evm_tx(6), ALICE_EVM, POLYGON_USDC, "5");
                b["external_wallet"] = json!("someone-elses-wallet");
                b
            },
            "PROVIDER_MISMATCH",
        ),
    ] {
        assert_eq!(
            world.deliver(&receive(identity, body)).await,
            "DEPOSIT_HELD",
            "{outcome}"
        );
        held.push(outcome);
    }
    let dispositions: Vec<String> = sqlx::query_scalar(
        "SELECT disposition FROM payments.deposit_observations
         WHERE disposition NOT IN ('NEW_DEPOSIT','MATCHED_DEPOSIT') ORDER BY recorded_at",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(dispositions, held);
    let attributed: Option<Uuid> = scalar(
        &world.pool,
        "SELECT attributed_user_id FROM payments.deposit_observations WHERE disposition = 'DECIMALS_MISMATCH'",
    )
    .await;
    assert_eq!(
        attributed,
        Some(alice),
        "a held observation names the address holder for triage"
    );

    // Unreadable transfers and receive events without one go to the webhook review queue.
    let bad = transfer("0xnot-a-hash", ALICE_EVM, POLYGON_USDC, "5");
    assert_eq!(
        world.deliver(&receive("w:bad", bad)).await,
        "DEPOSIT_INVALID"
    );
    let mut bare = receive("w:bare", json!({}));
    bare.data = json!({"type": "receive"});
    assert_eq!(world.deliver(&bare).await, "DEPOSIT_TRANSFER_MISSING");
    let reviewed: Vec<String> = sqlx::query_scalar(
        "SELECT processing_outcome FROM integrations.webhook_events WHERE processing_status = 'UNDER_REVIEW' ORDER BY received_at",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        reviewed,
        vec!["DEPOSIT_INVALID", "DEPOSIT_TRANSFER_MISSING"]
    );

    // Even fully activated, a provider report alone never becomes spendable.
    assert_eq!(
        world
            .decide(COMPLIANCE_LOGIN, world.compliance, deposit.id, "CLEARED")
            .await,
        Ok(String::from("CLEARED"))
    );
    assert!(world.credits.credit_work(10).await.unwrap().is_empty());
    assert_eq!(
        world.credits.credit(deposit.id).await.unwrap(),
        CreditOutcome::NotReady
    );
    assert_eq!(world.journals().await, 0);
    assert_eq!(world.available(alice, world.usdc).await, 0);
    assert_eq!(
        scalar::<i64>(&world.pool, "SELECT count(*) FROM payments.deposits").await,
        1
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn unreadable_webhook_amounts_queue_chain_inspection_once_and_never_credit(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    let tx = evm_tx(61);
    // The adapter could not read the amount exactly (onswitch.rs `wallet_event`):
    // it sends a recovery hint instead of a transfer.
    let unreadable = |identity: &str, network: &str| VerifiedWebhook {
        identity: identity.to_owned(),
        event_type: WebhookEventType::WalletReceive,
        operation_reference: None,
        observation: None,
        provider_status: Some(String::from("receive")),
        data: json!({"type": "receive", "amount": "1.0102471",
                     "amount_issue": "AMOUNT_PRECISION_EXCEEDED",
                     "recovery": {"network": network, "tx_hash": tx, "recipient": ALICE_EVM}}),
        payload_sha256: Sha256::digest(identity.as_bytes()).into(),
    };
    let hints = |pool: PgPool, tx: String| async move {
        sqlx::query_as::<_, (String, String)>(
            "SELECT source, recipient_address FROM payments.deposit_recovery_hints WHERE tx_hash = $1",
        )
        .bind(tx)
        .fetch_all(&pool)
        .await
        .unwrap()
    };
    let first = unreadable("wallet:a:receive:61:1.0102471", "polygon");
    assert_eq!(world.deliver(&first).await, "DEPOSIT_RECOVERY_QUEUED");
    assert_eq!(
        hints(world.pool.clone(), tx.clone()).await,
        vec![(String::from("PROVIDER_WEBHOOK"), ALICE_EVM.to_owned())]
    );
    // A hint is not a deposit and never a credit.
    assert_eq!(
        scalar::<i64>(&world.pool, "SELECT count(*) FROM payments.deposits").await,
        0
    );
    let status: String = sqlx::query_scalar(
        "SELECT processing_status::text FROM integrations.webhook_events WHERE approved_fallback_key = $1",
    )
    .bind(&first.identity)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(status, "PROCESSED");

    // Replays and other deliveries of the same transaction queue nothing more.
    assert_eq!(world.deliver(&first).await, "DUPLICATE_DELIVERY");
    let other = unreadable("wallet:a:receive:61:x0011223344556677", "polygon");
    assert_eq!(world.deliver(&other).await, "DEPOSIT_RECOVERY_KNOWN");
    assert_eq!(hints(world.pool.clone(), tx.clone()).await.len(), 1);

    // The chain supplies the amount and binds one deposit; a later unreadable
    // delivery for that transfer is already known and changes nothing.
    world
        .chain(
            "polygon",
            &tx,
            chain_transfer("log:2", POLYGON_USDC, ALICE_EVM, "1010247", "100", 1, false),
            1,
        )
        .await;
    let deposit = world.only_deposit(&tx).await;
    assert_eq!(deposit.amount_minor.as_deref(), Some("1010247"));
    let late = unreadable("wallet:a:receive:61:late", "polygon");
    assert_eq!(world.deliver(&late).await, "DEPOSIT_RECOVERY_KNOWN");
    assert_eq!(
        scalar::<i64>(&world.pool, "SELECT count(*) FROM payments.deposits").await,
        1
    );
    assert_eq!(hints(world.pool.clone(), tx.clone()).await.len(), 1);

    // A network the provider mapping does not know is kept for review.
    let unmapped = unreadable("wallet:a:receive:61:unmapped", "tron");
    assert_eq!(world.deliver(&unmapped).await, "DEPOSIT_RECOVERY_UNMAPPED");
    let status: String = sqlx::query_scalar(
        "SELECT processing_status::text FROM integrations.webhook_events WHERE approved_fallback_key = $1",
    )
    .bind(&unmapped.identity)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(status, "UNDER_REVIEW");
}

/// The production OnSwitch adapter with a test service key: bodies are signed
/// and authenticated exactly as a delivery is (DEC-061 end-to-end tests).
struct Signed(String);
impl HeaderSource for Signed {
    fn header(&self, name: &str) -> Option<&str> {
        (name == "x-switch-signature").then_some(self.0.as_str())
    }
}

fn signed(body: &str) -> Signed {
    let key = ServiceKey::new(String::from("deposit-test-service-key")).unwrap();
    Signed(webhook_signature(&key, body.as_bytes()))
}

fn onswitch_event(body: &str) -> VerifiedWebhook {
    onswitch_webhooks()
        .authenticate(&signed(body), body.as_bytes())
        .unwrap()
}

fn onswitch_webhooks() -> OnSwitchWebhooks {
    let values = [
        ("ONSWITCH_ENABLED", "true"),
        ("ONSWITCH_ENVIRONMENT", "sandbox"),
        ("ONSWITCH_SERVICE_KEY", "deposit-test-service-key"),
    ];
    let config = OnSwitchConfig::read(Environment::Test, |name| {
        values
            .iter()
            .find(|(key, _)| *key == name)
            .map(|(_, value)| value.to_string())
    })
    .unwrap()
    .unwrap();
    OnSwitchWebhooks::new(config)
}

fn polygon_receive(tx: &str, amount: &str) -> String {
    format!(
        r#"{{"address":"{ALICE_EVM}","wallet":"wallet-alice","token":"{POLYGON_USDC}","decimals":6,"type":"receive","sender":"{STRANGER_EVM}","receiver":"{ALICE_EVM}","hash":"{tx}","amount":{amount},"asset":"polygon:usdc"}}"#
    )
}

/// A chain source answering every inspection with one fixed report.
struct FixedChain(Mutex<ChainReport>);

impl ChainTransferSource for FixedChain {
    fn serves(&self, network: &str) -> bool {
        network == "polygon"
    }

    async fn inspect(&self, _: &VerificationTarget) -> Result<ChainEvidence, SourceError> {
        Ok(ChainEvidence {
            report: self.0.lock().unwrap().clone(),
            evidence_reference: "rpc-fixture:polygon:receipt".into(),
            sha256: [9; 32],
            observed_at: now(),
        })
    }
}

async fn deposit_amounts(pool: &PgPool, tx: &str) -> Vec<(Option<String>, String)> {
    sqlx::query_as(
        "SELECT transfer_index, amount_base_units::text FROM payments.deposits
         WHERE blockchain_tx_hash = $1 ORDER BY transfer_index NULLS FIRST",
    )
    .bind(tx)
    .fetch_all(pool)
    .await
    .unwrap()
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_provider_amount_of_100_meaning_100_usdc_is_settled_by_the_chain(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    let tx = evm_tx(100);
    // OnSwitch reports 100 USDC as the plain integer 100. Read as documented
    // base units it would be 0.0001 USDC; DEYPAY assumes neither.
    let event = onswitch_event(&polygon_receive(&tx, "100"));
    assert_eq!(event.event_type, WebhookEventType::WalletReceive);
    assert_eq!(event.data["amount_reading"], "UNIT_AMBIGUOUS");
    assert!(event.data.get("transfer").is_none());
    assert_eq!(world.deliver(&event).await, "DEPOSIT_RECOVERY_QUEUED");
    // No provisional deposit, transaction or customer-visible amount exists
    // before the chain has spoken: nothing misleading can be shown.
    for table in ["payments.deposits", "payments.deposit_observations"] {
        assert_eq!(
            scalar::<i64>(&world.pool, &format!("SELECT count(*) FROM {table}")).await,
            0,
            "{table}"
        );
    }
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM payments.transactions WHERE transaction_type = 'DEPOSIT'"
        )
        .await,
        0
    );

    // The chain shows 100 USDC (100000000 base units): exactly that is recorded.
    let chain = FixedChain(Mutex::new(ChainReport::Included {
        transfers: vec![chain_transfer(
            "log:4",
            POLYGON_USDC,
            ALICE_EVM,
            "100000000",
            "100",
            1,
            false,
        )],
        transaction_final: true,
    }));
    let verifier = DepositVerifier::new(
        PgDepositEvidence::new(acting_as(&world.pool, "deypay_deposit_observer")),
        vec![chain],
        60,
        3600,
    );
    verifier.run_once(10).await.unwrap();
    let deposit = world.only_deposit(&tx).await;
    assert_eq!(deposit.amount_minor.as_deref(), Some("100000000"));
    assert_eq!(deposit.user_id, alice);
    assert_eq!(deposit.transfer_index.as_deref(), Some("log:4"));
    assert_ne!(
        deposit.status, "CREDITED",
        "finality and screening still gate the credit"
    );
    let outcome: Option<String> = sqlx::query_scalar(
        "SELECT outcome FROM payments.deposit_recovery_hints WHERE tx_hash = $1",
    )
    .bind(&tx)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(outcome.as_deref(), Some("RECORDED"));

    // Redeliveries, in either notation, never add a deposit or an inspection.
    assert_eq!(
        world
            .deliver(&onswitch_event(&polygon_receive(&tx, "100")))
            .await,
        "DUPLICATE_DELIVERY"
    );
    assert_eq!(
        world
            .deliver(&onswitch_event(&polygon_receive(&tx, "100.0")))
            .await,
        "DEPOSIT_RECOVERY_KNOWN"
    );
    assert_eq!(
        world
            .deliver(&onswitch_event(&polygon_receive(&tx, "100000000")))
            .await,
        "DEPOSIT_RECOVERY_KNOWN"
    );
    verifier.run_once(10).await.unwrap();
    assert_eq!(
        deposit_amounts(&world.pool, &tx).await,
        vec![(Some("log:4".to_owned()), "100000000".to_owned())]
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn every_transfer_of_one_transaction_is_found_and_recorded_once(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    let tx = evm_tx(200);
    // One transfer of the transaction is already known and indexed.
    world
        .chain(
            "polygon",
            &tx,
            chain_transfer("log:1", POLYGON_USDC, ALICE_EVM, "5000000", "100", 1, false),
            1,
        )
        .await;
    // A webhook for the transaction still asks for an inspection: an indexed
    // deposit for one transfer is not the identity of another.
    assert_eq!(
        world
            .deliver(&onswitch_event(&polygon_receive(&tx, "7")))
            .await,
        "DEPOSIT_RECOVERY_QUEUED"
    );
    let both = ChainReport::Included {
        transfers: vec![
            chain_transfer("log:1", POLYGON_USDC, ALICE_EVM, "5000000", "100", 2, false),
            chain_transfer("log:2", POLYGON_USDC, ALICE_EVM, "7000000", "100", 2, false),
        ],
        transaction_final: true,
    };
    let verifier = DepositVerifier::new(
        PgDepositEvidence::new(acting_as(&world.pool, "deypay_deposit_observer")),
        vec![FixedChain(Mutex::new(both))],
        60,
        3600,
    );
    let expected = vec![
        (Some("log:1".to_owned()), "5000000".to_owned()),
        (Some("log:2".to_owned()), "7000000".to_owned()),
    ];
    verifier.run_once(10).await.unwrap();
    assert_eq!(deposit_amounts(&world.pool, &tx).await, expected);
    // Repeated inspections and deliveries record nothing twice.
    assert_eq!(
        world
            .deliver(&onswitch_event(&polygon_receive(&tx, "5")))
            .await,
        "DEPOSIT_RECOVERY_KNOWN"
    );
    verifier.run_once(10).await.unwrap();
    verifier.run_once(10).await.unwrap();
    assert_eq!(deposit_amounts(&world.pool, &tx).await, expected);

    // An inspection that gave up is repeated when a webhook proves the
    // transaction exists; an operator can always ask again.
    let late = evm_tx(201);
    assert_eq!(
        world
            .deliver(&onswitch_event(&polygon_receive(&late, "1")))
            .await,
        "DEPOSIT_RECOVERY_QUEUED"
    );
    sqlx::query(
        "UPDATE payments.deposit_recovery_hints SET outcome = 'NOT_FOUND', resolved_at = clock_timestamp(),
             attempts = 20 WHERE tx_hash = $1",
    )
    .bind(&late)
    .execute(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        world
            .deliver(&onswitch_event(&polygon_receive(&late, "1.5")))
            .await,
        "DEPOSIT_RECOVERY_REQUEUED"
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn chain_evidence_binds_transfers_and_tracks_configured_finality(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    let bob = world.customer("bob@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    world
        .address(bob, "USDC", "polygon", BOB_EVM, "ACTIVE")
        .await;
    world
        .address(alice, "USDC", "solana", ALICE_SOLANA, "ACTIVE")
        .await;
    world
        .address(alice, "USDT", "testchain", ALICE_EVM, "ACTIVE")
        .await;

    // A provider observation, then chain evidence for the same transfer binds it.
    let tx = evm_tx(10);
    world
        .deliver(&receive(
            "w:10",
            transfer(&tx, ALICE_EVM, POLYGON_USDC, "2500000"),
        ))
        .await;
    let pending = world
        .chain(
            "polygon",
            &tx,
            chain_transfer("log:7", POLYGON_USDC, ALICE_EVM, "2500000", "100", 1, false),
            1,
        )
        .await;
    let bound = world.only_deposit(&tx).await;
    assert_eq!(
        pending,
        RecordedTransfer {
            deposit: Some(bound.id),
            disposition: "MATCHED_DEPOSIT".into()
        }
    );
    assert_eq!(bound.transfer_index.as_deref(), Some("log:7"));
    assert_eq!(
        bound.credit_event_key,
        Some(format!("deposit:polygon:{tx}:log:7"))
    );
    assert_eq!(
        (bound.status.as_str(), bound.finality_status.as_str()),
        ("CONFIRMING", "PENDING")
    );
    // Finality needs the source's attestation and the configured confirmations.
    world
        .chain(
            "polygon",
            &tx,
            chain_transfer("log:7", POLYGON_USDC, ALICE_EVM, "2500000", "100", 2, true),
            2,
        )
        .await;
    assert_eq!(
        world.row(bound.id).await.finality_status,
        "PENDING",
        "2 of 3 confirmations"
    );
    world
        .chain(
            "polygon",
            &tx,
            chain_transfer("log:7", POLYGON_USDC, ALICE_EVM, "2500000", "100", 9, false),
            3,
        )
        .await;
    assert_eq!(
        world.row(bound.id).await.finality_status,
        "PENDING",
        "not attested final"
    );
    world
        .chain(
            "polygon",
            &tx,
            chain_transfer("log:7", POLYGON_USDC, ALICE_EVM, "2500000", "100", 3, true),
            4,
        )
        .await;
    let finalized = world.row(bound.id).await;
    assert_eq!(
        (
            finalized.status.as_str(),
            finalized.finality_status.as_str()
        ),
        ("SCREENING", "FINAL")
    );
    // A final transfer that moves block is a contradiction, never an update.
    world
        .chain(
            "polygon",
            &tx,
            chain_transfer("log:7", POLYGON_USDC, ALICE_EVM, "2500000", "101", 3, true),
            5,
        )
        .await;
    let moved = world.row(bound.id).await;
    assert_eq!(
        (
            moved.status.as_str(),
            moved.review_reason.as_deref(),
            moved.finality_status.as_str()
        ),
        ("UNDER_REVIEW", Some("FINALITY_CONTRADICTED"), "INVALIDATED")
    );

    // One transaction, several transfers: each is its own deposit (database design §16.2).
    let multi = evm_tx(11);
    for (index, to, amount) in [
        ("log:3", ALICE_EVM, "1000000"),
        ("log:5", ALICE_EVM, "1000000"),
        ("log:9", BOB_EVM, "7000000"),
    ] {
        let recorded = world
            .chain(
                "polygon",
                &multi,
                chain_transfer(index, POLYGON_USDC, to, amount, "200", 1, false),
                6,
            )
            .await;
        assert_eq!(recorded.disposition, "NEW_DEPOSIT", "{index}");
    }
    let keys: Vec<String> = sqlx::query_scalar(
        "SELECT credit_event_key FROM payments.deposits WHERE blockchain_tx_hash = $1 ORDER BY transfer_index",
    )
    .bind(&multi)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        keys,
        ["log:3", "log:5", "log:9"].map(|i| format!("deposit:polygon:{multi}:{i}"))
    );
    // Repeated evidence is the same deposit; a provider event matching two
    // identical transfers is ambiguous and creates nothing.
    let repeat = world
        .chain(
            "polygon",
            &multi,
            chain_transfer("log:5", POLYGON_USDC, ALICE_EVM, "1000000", "200", 2, false),
            7,
        )
        .await;
    assert_eq!(repeat.disposition, "MATCHED_DEPOSIT");
    assert_eq!(
        world
            .deliver(&receive(
                "w:11",
                transfer(&multi, ALICE_EVM, POLYGON_USDC, "1000000")
            ))
            .await,
        "DEPOSIT_HELD"
    );
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            &format!("SELECT count(*) FROM payments.deposits WHERE blockchain_tx_hash = '{multi}'")
        )
        .await,
        3
    );
    // Conflicting evidence for an identified transfer holds it.
    let conflict = world
        .chain(
            "polygon",
            &multi,
            chain_transfer("log:9", POLYGON_USDC, BOB_EVM, "7000001", "200", 2, false),
            8,
        )
        .await;
    assert_eq!(conflict.disposition, "EVIDENCE_CONFLICT");
    let held = world.row(conflict.deposit.unwrap()).await;
    assert_eq!(
        (held.status.as_str(), held.review_reason.as_deref()),
        ("UNDER_REVIEW", Some("EVIDENCE_CONFLICT"))
    );

    // Solana instruction indexes; an unsolicited transfer is found by the chain alone.
    let signature = solana_tx('2');
    let solana = world
        .chain(
            "solana",
            &signature,
            chain_transfer(
                "ix:2.1",
                SOLANA_USDC,
                ALICE_SOLANA,
                "300000",
                "250000000",
                40,
                true,
            ),
            9,
        )
        .await;
    let row = world.row(solana.deposit.unwrap()).await;
    assert_eq!(
        (row.status.as_str(), row.transfer_index.as_deref()),
        ("SCREENING", Some("ix:2.1")),
        "a network with a finality policy and no count is final on attestation"
    );

    // A network without any confirmation policy is never final.
    let none = world
        .chain(
            "testchain",
            &evm_tx(12),
            chain_transfer(
                "log:0",
                TEST_USDT_18,
                ALICE_EVM,
                "5000000000000000000",
                "7",
                1000,
                true,
            ),
            10,
        )
        .await;
    let row = world.row(none.deposit.unwrap()).await;
    assert_eq!(
        (row.finality_status.as_str(), row.amount_minor.as_deref()),
        ("PENDING", Some("5000000")),
        "18-decimal amounts convert exactly"
    );
    // Dust below accounting precision is never rounded.
    let dust = world
        .chain(
            "testchain",
            &evm_tx(13),
            chain_transfer(
                "log:0",
                TEST_USDT_18,
                ALICE_EVM,
                "5000000000000000001",
                "7",
                1,
                false,
            ),
            11,
        )
        .await;
    let row = world.row(dust.deposit.unwrap()).await;
    assert_eq!(
        (
            row.status.as_str(),
            row.review_reason.as_deref(),
            row.amount_minor
        ),
        ("UNDER_REVIEW", Some("AMOUNT_NOT_REPRESENTABLE"), None)
    );
    assert_eq!(
        world.resolve(row.id, "RESUME").await,
        Err(String::from("DP003")),
        "never resumed toward a credit"
    );

    // Absence: not found keeps waiting; a failure goes to review, never straight to an end.
    let lost = world
        .chain(
            "polygon",
            &evm_tx(14),
            chain_transfer("log:1", POLYGON_USDC, ALICE_EVM, "10", "300", 1, false),
            12,
        )
        .await
        .deposit
        .unwrap();
    assert_eq!(
        world
            .evidence
            .record_absence(lost, Absence::NotFound, &evidence(13))
            .await,
        Ok(String::from("MISSING"))
    );
    let missing = world.row(lost).await;
    assert_eq!(
        (missing.status.as_str(), missing.finality_status.as_str()),
        ("CONFIRMING", "MISSING")
    );
    assert_eq!(
        world
            .evidence
            .record_absence(lost, Absence::Failed, &evidence(14))
            .await,
        Ok(String::from("UNDER_REVIEW"))
    );
    assert_eq!(
        world.row(lost).await.review_reason.as_deref(),
        Some("CHAIN_TRANSFER_FAILED")
    );
    assert_eq!(
        world.resolve(lost, "FAIL").await,
        Ok(String::from("FAILED"))
    );
    let unconfirmed_tx = evm_tx(15);
    world
        .deliver(&receive(
            "w:15",
            transfer(&unconfirmed_tx, ALICE_EVM, POLYGON_USDC, "42"),
        ))
        .await;
    let unconfirmed = world.only_deposit(&unconfirmed_tx).await.id;
    world
        .evidence
        .record_absence(unconfirmed, Absence::Failed, &evidence(15))
        .await
        .unwrap();
    assert_eq!(
        world.row(unconfirmed).await.review_reason.as_deref(),
        Some("PROVIDER_EVIDENCE_UNCONFIRMED")
    );

    // Malformed evidence is refused outright and records nothing.
    let before: i64 = scalar(
        &world.pool,
        "SELECT count(*) FROM payments.deposit_observations",
    )
    .await;
    for (network, tx, index, token, to, amount) in [
        ("polygon", evm_tx(16), "ix:1", POLYGON_USDC, ALICE_EVM, "5"),
        (
            "polygon",
            String::from("0x1234"),
            "log:1",
            POLYGON_USDC,
            ALICE_EVM,
            "5",
        ),
        (
            "polygon",
            evm_tx(16),
            "log:01",
            POLYGON_USDC,
            ALICE_EVM,
            "5",
        ),
        (
            "polygon",
            evm_tx(16),
            "log:1",
            POLYGON_USDC,
            "not-an-address",
            "5",
        ),
        ("polygon", evm_tx(16), "log:1", POLYGON_USDC, ALICE_EVM, "0"),
        (
            "polygon",
            evm_tx(16),
            "log:1",
            POLYGON_USDC,
            ALICE_EVM,
            "1.5",
        ),
        ("solana", evm_tx(16), "ix:1", SOLANA_USDC, ALICE_SOLANA, "5"),
        ("unknown", evm_tx(16), "log:1", POLYGON_USDC, ALICE_EVM, "5"),
    ] {
        let refused = world
            .evidence
            .record_transfer(
                network,
                &tx,
                &chain_transfer(index, token, to, amount, "1", 1, false),
                &evidence(16),
            )
            .await;
        assert_eq!(
            refused,
            Err(DepositError::InvalidRequest),
            "{network} {tx} {index} {to} {amount}"
        );
    }
    let mut future = evidence(17);
    future.observed_at = now() + 3600;
    assert_eq!(
        world
            .evidence
            .record_transfer(
                "polygon",
                &evm_tx(16),
                &chain_transfer("log:1", POLYGON_USDC, ALICE_EVM, "5", "1", 1, false),
                &future
            )
            .await,
        Err(DepositError::InvalidRequest)
    );
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM payments.deposit_observations"
        )
        .await,
        before
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn concurrent_observations_of_one_transfer_create_one_deposit(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    let tx = evm_tx(20);
    let mut tasks = Vec::new();
    for tag in 0..8_u8 {
        let evidence_store = world.evidence.clone();
        let tx = tx.clone();
        tasks.push(tokio::spawn(async move {
            evidence_store
                .record_transfer(
                    "polygon",
                    &tx,
                    &chain_transfer("log:2", POLYGON_USDC, ALICE_EVM, "9000000", "50", 1, false),
                    &evidence(tag),
                )
                .await
                .unwrap()
                .disposition
        }));
    }
    let event = receive("w:20", transfer(&tx, ALICE_EVM, POLYGON_USDC, "9000000"));
    let webhook = world.deliver(&event);
    let (webhook, results) = tokio::join!(webhook, async {
        let mut out = Vec::new();
        for task in tasks {
            out.push(task.await.unwrap());
        }
        out
    });
    assert!(
        matches!(webhook.as_str(), "DEPOSIT_RECORDED" | "DEPOSIT_MATCHED"),
        "{webhook}"
    );
    let created = results.iter().filter(|d| *d == "NEW_DEPOSIT").count()
        + usize::from(webhook == "DEPOSIT_RECORDED");
    assert_eq!(created, 1, "{results:?} {webhook}");
    let row = world.only_deposit(&tx).await;
    assert_eq!(row.transfer_index.as_deref(), Some("log:2"));
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM payments.deposit_observations"
        )
        .await,
        9
    );
}

// ---------------------------------------------------------------------------
// IMP-P9-005/006/007: compliance, crediting and duplicate prevention
// ---------------------------------------------------------------------------

#[sqlx::test(migrator = "MIGRATOR")]
async fn only_final_cleared_eligible_deposits_credit_exactly_once(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    let tx = evm_tx(30);
    let deposit = world.final_deposit(&tx, "12500000").await;

    // Final but not screened: nothing to credit.
    assert!(world.credits.credit_work(10).await.unwrap().is_empty());
    assert_eq!(
        world.credits.credit(deposit).await.unwrap(),
        CreditOutcome::NotReady
    );
    // Operators: unassigned, unbound and self-deciding operators are refused.
    assert_eq!(
        world
            .decide(OUTSIDER_LOGIN, Uuid::nil(), deposit, "CLEARED")
            .await,
        Err(String::from("LE016"))
    );
    let outsider: Uuid = scalar(
        &world.pool,
        "SELECT id FROM identity.users WHERE email = 'outsider@ops.test'",
    )
    .await;
    assert_eq!(
        world
            .decide(OUTSIDER_LOGIN, outsider, deposit, "CLEARED")
            .await,
        Err(String::from("LE013"))
    );
    assert_eq!(
        world
            .decide(COMPLIANCE_LOGIN, world.operations, deposit, "CLEARED")
            .await,
        Err(String::from("LE016"))
    );
    assert_eq!(
        world
            .decide(COMPLIANCE_LOGIN, world.compliance, deposit, "CLEARED")
            .await,
        Ok(String::from("CLEARED"))
    );
    assert_eq!(
        world
            .decide(COMPLIANCE_LOGIN, world.compliance, deposit, "REJECTED")
            .await,
        Err(String::from("DP003")),
        "decisions are final"
    );
    assert_eq!(world.credits.credit_work(10).await.unwrap(), vec![deposit]);

    // Platform gates wait with backoff: no activation, then no custody account.
    assert_eq!(
        world.credits.credit(deposit).await.unwrap(),
        CreditOutcome::Waiting("DEPOSITS_NOT_ENABLED".into())
    );
    assert!(
        world.credits.credit_work(10).await.unwrap().is_empty(),
        "backing off"
    );
    world.activate_credit(world.usdc, 1_000 * UNIT).await;
    world.retry_now(deposit).await;
    assert_eq!(
        world.credits.credit(deposit).await.unwrap(),
        CreditOutcome::Waiting("CUSTODY_ACCOUNT_MISSING".into())
    );
    assert_eq!(world.journals().await, 0);
    let custody = world
        .open_custody("1100", world.usdc, "onswitch.polygon")
        .await;
    world.retry_now(deposit).await;

    // Concurrent workers: exactly one posting.
    let mut tasks = Vec::new();
    for _ in 0..8 {
        let credits = world.credits.clone();
        tasks.push(tokio::spawn(async move {
            credits.credit(deposit).await.unwrap()
        }));
    }
    let mut outcomes = Vec::new();
    for task in tasks {
        outcomes.push(task.await.unwrap());
    }
    assert_eq!(
        outcomes
            .iter()
            .filter(|o| **o == CreditOutcome::Credited)
            .count(),
        1,
        "{outcomes:?}"
    );
    assert!(
        outcomes
            .iter()
            .all(|o| matches!(o, CreditOutcome::Credited | CreditOutcome::AlreadyCredited)),
        "{outcomes:?}"
    );
    assert_eq!(
        world.credits.credit(deposit).await.unwrap(),
        CreditOutcome::AlreadyCredited
    );
    assert_eq!(world.available(alice, world.usdc).await, 12_500_000);
    assert_eq!(world.journals().await, 1);
    let credited = world.row(deposit).await;
    assert_eq!(credited.status, "CREDITED");
    // The journal: custody debited, the customer's available balance credited,
    // under the chain transfer's identity.
    let lines: Vec<(Uuid, String, String)> = sqlx::query_as(
        "SELECT e.account_id, e.direction, e.amount_minor::text FROM ledger.entries e
         JOIN ledger.journals j ON j.id = e.journal_id JOIN ledger.accounting_events ev ON ev.id = j.accounting_event_id
         WHERE j.id = $1 AND j.event_type = 'DEPOSIT_CREDITED' AND ev.economic_event_key = $2
           AND ev.posting_purpose = 'DEPOSIT_CREDIT' ORDER BY e.direction",
    )
    .bind(credited.credit_journal_id)
    .bind(format!("deposit:polygon:{tx}:log:4"))
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(lines.len(), 2);
    assert_eq!(
        (lines[0].1.as_str(), lines[1].0, lines[1].1.as_str()),
        ("CREDIT", custody, "DEBIT")
    );
    assert!(lines.iter().all(|l| l.2 == "12500000"));
    assert!(world.violations().await.is_empty());
    let (status, completed): (String, bool) = sqlx::query_as(
        "SELECT t.status::text, t.completed_at IS NOT NULL FROM payments.transactions t
         JOIN payments.deposits d ON d.transaction_id = t.id WHERE d.id = $1",
    )
    .bind(deposit)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!((status.as_str(), completed), ("CREDITED", true));
    let mut history: Vec<String> = sqlx::query_scalar(
        "SELECT coalesce(h.previous_status::text, '-') || '>' || h.new_status::text
         FROM payments.transaction_status_history h
         JOIN payments.deposits d ON d.transaction_id = h.transaction_id WHERE d.id = $1",
    )
    .bind(deposit)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    history.sort();
    assert_eq!(
        history,
        ["->DETECTED", "DETECTED>SCREENING", "SCREENING>CREDITED"]
    );
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM integrations.outbox_events WHERE event_type = 'DEPOSIT_CREDITED'"
        )
        .await,
        1
    );

    // The table refuses a credit without its conditions, whoever writes it.
    let other = world.final_deposit(&evm_tx(31), "1000000").await;
    for sql in [
        format!("UPDATE payments.deposits SET status = 'CREDITED' WHERE id = '{other}'"),
        format!(
            "UPDATE payments.deposits SET status = 'CREDITED', credit_journal_id = '{}', credited_at = now() WHERE id = '{other}'",
            credited.credit_journal_id.unwrap()
        ),
        format!(
            "UPDATE payments.deposits SET credit_event_key = 'deposit:polygon:x:log:1' WHERE id = '{deposit}'"
        ),
        format!("UPDATE payments.deposits SET amount_minor = 1 WHERE id = '{deposit}'"),
        format!("DELETE FROM payments.deposits WHERE id = '{deposit}'"),
    ] {
        assert!(sqlstate(&world.pool, &sql).await.is_some(), "{sql}");
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn customer_restrictions_ceilings_and_rejections_hold_deposits(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    world.activate_credit(world.usdc, 50 * UNIT).await;
    world
        .open_custody("1100", world.usdc, "onswitch.polygon")
        .await;

    // A compliance restriction holds the credit; resuming re-checks it.
    let restricted = world.final_deposit(&evm_tx(40), "1000000").await;
    world
        .decide(COMPLIANCE_LOGIN, world.compliance, restricted, "CLEARED")
        .await
        .unwrap();
    sqlx::query("INSERT INTO compliance.account_restrictions(user_id, restriction_type, reason_code, active) VALUES ($1, 'COMPLIANCE', 'FIXTURE', true)")
        .bind(alice)
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(
        world.credits.credit(restricted).await.unwrap(),
        CreditOutcome::Review("ACCOUNT_RESTRICTED".into())
    );
    assert_eq!(
        world.resolve(restricted, "RESUME").await,
        Ok(String::from("SCREENING"))
    );
    assert_eq!(
        world.credits.credit(restricted).await.unwrap(),
        CreditOutcome::Review("ACCOUNT_RESTRICTED".into())
    );
    sqlx::query("UPDATE compliance.account_restrictions SET active = false, lifted_at = now() WHERE user_id = $1")
        .bind(alice)
        .execute(&world.pool)
        .await
        .unwrap();
    world.resolve(restricted, "RESUME").await.unwrap();
    assert_eq!(
        world.credits.credit(restricted).await.unwrap(),
        CreditOutcome::Credited
    );

    // Above the activated per-operation ceiling: held, never partially credited.
    let large = world.final_deposit(&evm_tx(41), "60000000").await;
    world
        .decide(COMPLIANCE_LOGIN, world.compliance, large, "CLEARED")
        .await
        .unwrap();
    assert_eq!(
        world.credits.credit(large).await.unwrap(),
        CreditOutcome::Review("CREDIT_NOT_PERMITTED".into())
    );
    assert_eq!(world.available(alice, world.usdc).await, UNIT);

    // A rejection ends the deposit without a credit.
    let rejected = world.final_deposit(&evm_tx(42), "2000000").await;
    assert_eq!(
        world
            .decide(COMPLIANCE_LOGIN, world.compliance, rejected, "REJECTED")
            .await,
        Ok(String::from("REJECTED"))
    );
    assert_eq!(world.row(rejected).await.status, "REJECTED");
    assert_eq!(
        world.credits.credit(rejected).await.unwrap(),
        CreditOutcome::NotReady
    );

    // A late deposit to a retired address is recorded and held.
    let bob = world.customer("bob@customer.test").await;
    world
        .address(bob, "USDC", "polygon", BOB_EVM, "RETIRED")
        .await;
    let late = world
        .chain(
            "polygon",
            &evm_tx(43),
            chain_transfer("log:0", POLYGON_USDC, BOB_EVM, "3000000", "900", 5, true),
            1,
        )
        .await;
    let late = world.row(late.deposit.unwrap()).await;
    assert_eq!(
        (
            late.status.as_str(),
            late.review_reason.as_deref(),
            late.user_id
        ),
        ("UNDER_REVIEW", Some("ADDRESS_NOT_ACTIVE"), bob)
    );
    assert_eq!(
        world
            .decide(COMPLIANCE_LOGIN, world.compliance, late.id, "CLEARED")
            .await,
        Ok(String::from("CLEARED"))
    );
    assert!(
        !world
            .credits
            .credit_work(10)
            .await
            .unwrap()
            .contains(&late.id)
    );

    // An operator never acts on their own deposit.
    let own_tx = evm_tx(44);
    let compliance_wallets: i32 = scalar(
        &world.pool,
        &format!(
            "SELECT wallets.initialize_customer_wallets('{}')",
            world.compliance
        ),
    )
    .await;
    assert_eq!(compliance_wallets, 2);
    sqlx::query("UPDATE identity.users SET status = 'KYC_APPROVED' WHERE id = $1")
        .bind(world.compliance)
        .execute(&world.pool)
        .await
        .unwrap();
    world
        .address(world.compliance, "USDC", "polygon", STRANGER_EVM, "ACTIVE")
        .await;
    let own = world
        .chain(
            "polygon",
            &own_tx,
            chain_transfer("log:0", POLYGON_USDC, STRANGER_EVM, "1", "900", 5, true),
            2,
        )
        .await;
    assert_eq!(
        world
            .decide(
                COMPLIANCE_LOGIN,
                world.compliance,
                own.deposit.unwrap(),
                "CLEARED"
            )
            .await,
        Err(String::from("DP004"))
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn deposit_before_kyc_respects_route_ceiling_and_replay(pool: PgPool) {
    let world = setup(pool).await;
    let customer = world
        .creditable_customer("receive@customer.test", ALICE_EVM)
        .await;
    world.activate_credit(world.usdc, 50 * UNIT).await;
    world
        .open_custody("1100", world.usdc, "onswitch.polygon")
        .await;
    sqlx::query("UPDATE identity.users SET status='KYC_REQUIRED' WHERE id=$1")
        .bind(customer)
        .execute(&world.pool)
        .await
        .unwrap();
    sqlx::query("INSERT INTO wallets.deposit_first_limits SELECT a.asset_network_id,1000000,'test decision',true
        FROM wallets.wallet_addresses a WHERE a.address=$1")
        .bind(ALICE_EVM).execute(&world.pool).await.unwrap();
    let permitted = world.ready_deposit(51, ALICE_EVM, "1000000").await;
    let above_limit = world.ready_deposit(52, ALICE_EVM, "1000001").await;
    assert_eq!(
        world.credits.credit(permitted).await.unwrap(),
        CreditOutcome::Credited
    );
    assert_eq!(
        world.credits.credit(permitted).await.unwrap(),
        CreditOutcome::AlreadyCredited
    );
    assert_eq!(
        world.credits.credit(above_limit).await.unwrap(),
        CreditOutcome::Review("PRE_KYC_DEPOSIT_LIMIT".into())
    );
    assert_eq!(world.credit_journals().await, 1);
    assert_eq!(world.available(customer, world.usdc).await, UNIT);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_screened_solana_deposit_can_credit_once_during_manual_review(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("receiving@customer.test").await;
    world
        .address(alice, "USDC", "solana", ALICE_SOLANA, "ACTIVE")
        .await;
    world.activate_credit(world.usdc, 100 * UNIT).await;
    world
        .open_custody("1100", world.usdc, "onswitch.solana")
        .await;
    sqlx::query("UPDATE identity.users SET status='KYC_PENDING' WHERE id=$1")
        .bind(alice)
        .execute(&world.pool)
        .await
        .unwrap();
    sqlx::query("INSERT INTO wallets.deposit_first_limits SELECT a.asset_network_id,60000000,'test decision',true
        FROM wallets.wallet_addresses a WHERE a.address=$1").bind(ALICE_SOLANA).execute(&world.pool).await.unwrap();
    let receipt = world
        .chain(
            "solana",
            &solana_tx('2'),
            chain_transfer(
                "ix:2.1",
                SOLANA_USDC,
                ALICE_SOLANA,
                "40000000",
                "250000000",
                40,
                true,
            ),
            9,
        )
        .await;
    let deposit = receipt.deposit.unwrap();
    world
        .decide(COMPLIANCE_LOGIN, world.compliance, deposit, "CLEARED")
        .await
        .unwrap();
    assert_eq!(
        world.credits.credit(deposit).await.unwrap(),
        CreditOutcome::Credited
    );
    assert_eq!(
        world.credits.credit(deposit).await.unwrap(),
        CreditOutcome::AlreadyCredited
    );
    assert_eq!(world.credit_journals().await, 1);
    assert_eq!(world.available(alice, world.usdc).await, 40 * UNIT);

    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    world
        .open_custody("1100", world.usdc, "onswitch.polygon")
        .await;
    sqlx::query("INSERT INTO wallets.deposit_first_limits SELECT a.asset_network_id,60000000,'test decision',true
        FROM wallets.wallet_addresses a WHERE a.address=$1").bind(ALICE_EVM).execute(&world.pool).await.unwrap();
    let polygon = world.ready_deposit(51, ALICE_EVM, "60000000").await;
    assert_eq!(
        world.credits.credit(polygon).await.unwrap(),
        CreditOutcome::Credited
    );
    assert_eq!(
        world.credits.credit(polygon).await.unwrap(),
        CreditOutcome::AlreadyCredited
    );
    assert_eq!(world.credit_journals().await, 2);
    assert_eq!(world.available(alice, world.usdc).await, 100 * UNIT);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_wallet_suspension_racing_a_credit_is_honoured(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    world.activate_credit(world.usdc, 1_000 * UNIT).await;
    world
        .open_custody("1100", world.usdc, "onswitch.polygon")
        .await;
    let deposit = world.final_deposit(&evm_tx(50), "1000000").await;
    world
        .decide(COMPLIANCE_LOGIN, world.compliance, deposit, "CLEARED")
        .await
        .unwrap();

    // An uncommitted suspension holds the wallet row; the credit must wait for it.
    let mut suspension = world.pool.begin().await.unwrap();
    sqlx::query(
        "UPDATE wallets.wallet_profiles SET status = 'SUSPENDED', status_reason = 'fixture suspension'
         WHERE user_id = $1 AND asset_symbol = 'USDC'",
    )
    .bind(alice)
    .execute(&mut *suspension)
    .await
    .unwrap();
    let credits = world.credits.clone();
    let attempt = tokio::spawn(async move { credits.credit(deposit).await.unwrap() });
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert!(
        !attempt.is_finished(),
        "the credit waits for the wallet lock"
    );
    suspension.commit().await.unwrap();
    assert_eq!(
        attempt.await.unwrap(),
        CreditOutcome::Review("WALLET_NOT_RECEIVABLE".into())
    );
    assert_eq!(world.journals().await, 0);
    assert_eq!(world.available(alice, world.usdc).await, 0);
}

// ---------------------------------------------------------------------------
// IMP-P9-004/009: reorganization after credit
// ---------------------------------------------------------------------------

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_reorganized_credit_is_held_and_reversed_only_by_an_approved_correction(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    world.activate_credit(world.usdc, 1_000 * UNIT).await;
    world
        .open_custody("1100", world.usdc, "onswitch.polygon")
        .await;
    let tx = evm_tx(60);
    let deposit = world.final_deposit(&tx, "4000000").await;
    world
        .decide(COMPLIANCE_LOGIN, world.compliance, deposit, "CLEARED")
        .await
        .unwrap();
    assert_eq!(
        world.credits.credit(deposit).await.unwrap(),
        CreditOutcome::Credited
    );
    let journal = world.row(deposit).await.credit_journal_id.unwrap();

    // The chain no longer has the transfer: review, ledger untouched.
    assert_eq!(
        world
            .evidence
            .record_absence(deposit, Absence::NotFound, &evidence(2))
            .await,
        Ok(String::from("REORG_REVIEW"))
    );
    let held = world.row(deposit).await;
    assert_eq!(
        (
            held.status.as_str(),
            held.finality_status.as_str(),
            held.credit_journal_id
        ),
        ("REORG_REVIEW", "INVALIDATED", Some(journal))
    );
    assert_eq!(
        world.available(alice, world.usdc).await,
        4 * UNIT,
        "the journal is never deleted"
    );
    assert_eq!(
        scalar::<i64>(&world.pool, "SELECT count(*) FROM integrations.outbox_events WHERE event_type = 'DEPOSIT_REORG_DETECTED'").await,
        1
    );
    // Neither resolution is possible without its evidence.
    assert_eq!(
        world.resolve(deposit, "REINSTATE").await,
        Err(String::from("DP003"))
    );
    assert_eq!(
        world.resolve(deposit, "REVERSED").await,
        Err(String::from("DP003"))
    );

    // Re-final evidence allows reinstatement.
    world
        .chain(
            "polygon",
            &tx,
            chain_transfer("log:4", POLYGON_USDC, ALICE_EVM, "4000000", "905", 5, true),
            3,
        )
        .await;
    assert_eq!(
        world.resolve(deposit, "REINSTATE").await,
        Ok(String::from("CREDITED"))
    );
    // Contradicted again, then reversed through the Phase 5 maker-checker correction.
    world
        .evidence
        .record_absence(deposit, Absence::Failed, &evidence(4))
        .await
        .unwrap();
    assert_eq!(world.row(deposit).await.status, "REORG_REVIEW");
    let request: Uuid = sqlx::query_scalar("SELECT ledger.request_correction('REVERSAL', $1, NULL, 'chain reorganization', 'TEST-FIXTURE', $2)")
        .bind(journal)
        .bind(world.operations)
        .fetch_one(&session_as(&world.pool, OPERATIONS_LOGIN))
        .await
        .unwrap();
    let approver = session_as(&world.pool, COMPLIANCE_LOGIN);
    sqlx::query("SELECT ledger.decide_correction($1, $2, true, 'evidence reviewed')")
        .bind(request)
        .bind(world.compliance)
        .execute(&approver)
        .await
        .unwrap();
    sqlx::query("SELECT * FROM ledger.execute_correction($1, $2)")
        .bind(request)
        .bind(world.compliance)
        .execute(&approver)
        .await
        .unwrap();
    assert_eq!(
        world.resolve(deposit, "REVERSED").await,
        Ok(String::from("REVERSED"))
    );
    assert_eq!(world.available(alice, world.usdc).await, 0);
    assert!(world.violations().await.is_empty());
    assert_eq!(
        world.resolve(deposit, "REINSTATE").await,
        Err(String::from("DP003")),
        "reversed is final"
    );
}

// ---------------------------------------------------------------------------
// IMP-P9-009: reconciliation
// ---------------------------------------------------------------------------

#[sqlx::test(migrator = "MIGRATOR")]
async fn reconciliation_reports_every_deposit_discrepancy_and_changes_nothing(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    world.activate_credit(world.usdc, 1_000 * UNIT).await;
    world
        .open_custody("1100", world.usdc, "onswitch.polygon")
        .await;
    let credited = world.final_deposit(&evm_tx(70), "1000000").await;
    world
        .decide(COMPLIANCE_LOGIN, world.compliance, credited, "CLEARED")
        .await
        .unwrap();
    world.credits.credit(credited).await.unwrap();
    world
        .deliver(&receive(
            "w:71",
            transfer(&evm_tx(71), ALICE_EVM, POLYGON_USDC, "5"),
        ))
        .await;
    world
        .deliver(&receive(
            "w:72",
            transfer(&evm_tx(72), STRANGER_EVM, POLYGON_USDC, "5"),
        ))
        .await;
    let reorg = world.final_deposit(&evm_tx(73), "2000000").await;
    world
        .decide(COMPLIANCE_LOGIN, world.compliance, reorg, "CLEARED")
        .await
        .unwrap();
    world.credits.credit(reorg).await.unwrap();
    world
        .evidence
        .record_absence(reorg, Absence::NotFound, &evidence(5))
        .await
        .unwrap();
    world
        .chain(
            "polygon",
            &evm_tx(74),
            chain_transfer("log:0", POLYGON_USDC, ALICE_EVM, "1", "1", 1, false),
            6,
        )
        .await;
    world
        .chain(
            "polygon",
            &evm_tx(74),
            chain_transfer("log:0", POLYGON_USDC, ALICE_EVM, "2", "1", 1, false),
            7,
        )
        .await;
    // A deposit credit journal no deposit records (posted outside the workflow by an administrator).
    sqlx::query("SELECT * FROM ledger.credit_deposit('deposit:polygon:orphan:log:0', $1, $2, '7', 'onswitch.polygon', $3, NULL)")
        .bind(alice)
        .bind(world.usdc)
        .bind(scalar::<Uuid>(&world.pool, &format!("SELECT transaction_id FROM payments.deposits WHERE id = '{credited}'")).await)
        .execute(&world.pool)
        .await
        .unwrap();

    let snapshot = "SELECT string_agg(d::text, '|' ORDER BY d.id) FROM payments.deposits d";
    let before: String = scalar(&world.pool, snapshot).await;
    let journals = world.journals().await;
    let operator = session_as(&world.pool, OPERATIONS_LOGIN);
    let run: Uuid = sqlx::query_scalar(
        "SELECT operations.start_reconciliation('PROVIDER_TRANSACTIONS', NULL, now() - interval '1 hour', now() + interval '1 hour', $1)",
    )
    .bind(world.operations)
    .fetch_one(&operator)
    .await
    .unwrap();
    let found: i32 = sqlx::query_scalar("SELECT operations.reconcile_deposits($1, interval '0')")
        .bind(run)
        .fetch_one(&operator)
        .await
        .unwrap();
    let mut items: Vec<(String, Option<String>)> = sqlx::query_as(
        "SELECT match_status, discrepancy_type FROM operations.reconciliation_items WHERE reconciliation_run_id = $1",
    )
    .bind(run)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    items.sort();
    let mut expected: Vec<(String, Option<String>)> = [
        ("INTEGRITY_VIOLATION", Some("DEPOSIT_REORG")),
        ("MATCHED", None),
        ("MATCHED", None),
        ("MISSING_EXTERNAL", Some("DEPOSIT_STALLED")),
        ("MISSING_EXTERNAL", Some("DEPOSIT_UNDER_REVIEW")),
        ("MISSING_INTERNAL", Some("CREDIT_WITHOUT_DEPOSIT")),
        ("MISSING_INTERNAL", Some("DEPOSIT_EVIDENCE_CONFLICT")),
        ("MISSING_INTERNAL", Some("DEPOSIT_UNKNOWN_ADDRESS")),
    ]
    .into_iter()
    .map(|(s, d)| (s.to_owned(), d.map(str::to_owned)))
    .collect();
    expected.sort();
    assert_eq!(items, expected);
    assert_eq!(found, 6);
    assert_eq!(
        scalar::<i64>(&world.pool, &format!("SELECT count(*) FROM operations.reconciliation_cases c JOIN operations.reconciliation_items i ON i.id = c.reconciliation_item_id WHERE i.reconciliation_run_id = '{run}'")).await,
        6
    );
    assert_eq!(
        scalar::<String>(&world.pool, snapshot).await,
        before,
        "reconciliation never changes a deposit"
    );
    assert_eq!(world.journals().await, journals, "nor posts");
    // Only an operator holding RECONCILIATION_OPERATE runs it.
    assert_eq!(
        sqlstate_as(
            &world.pool,
            "deypay_deposit_processor",
            &format!("SELECT operations.reconcile_deposits('{run}', interval '0')")
        )
        .await
        .as_deref(),
        Some("42501")
    );
}

// ---------------------------------------------------------------------------
// IMP-P9-008: customer reads
// ---------------------------------------------------------------------------

#[sqlx::test(migrator = "MIGRATOR")]
async fn customers_read_only_their_own_deposits_newest_first(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    let bob = world.customer("bob@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    world
        .address(bob, "USDC", "polygon", BOB_EVM, "ACTIVE")
        .await;
    let mut alices = Vec::new();
    for n in 0..5 {
        let tx = evm_tx(80 + n);
        world
            .deliver(&receive(
                &format!("w:{n}"),
                transfer(
                    &tx,
                    ALICE_EVM,
                    POLYGON_USDC,
                    &((n + 1) * 1_500_000).to_string(),
                ),
            ))
            .await;
        alices.push(world.only_deposit(&tx).await.id);
    }
    world
        .deliver(&receive(
            "w:bob",
            transfer(&evm_tx(90), BOB_EVM, POLYGON_USDC, "1"),
        ))
        .await;
    let service = DepositService::new(world.app.clone());

    let first = service.history(alice, None, 2).await.unwrap();
    assert_eq!(
        first.iter().map(|d| d.id).collect::<Vec<_>>(),
        vec![alices[4], alices[3]]
    );
    let second = service.history(alice, Some(alices[3]), 2).await.unwrap();
    assert_eq!(
        second.iter().map(|d| d.id).collect::<Vec<_>>(),
        vec![alices[2], alices[1]]
    );
    let shown = &first[0];
    assert_eq!(
        (shown.asset.as_str(), shown.network.as_str(), shown.status),
        ("USDC", "polygon", DepositStatus::Detected)
    );
    assert_eq!(shown.format(shown.amount.unwrap()), "7.500000");
    assert_eq!(
        (shown.address.as_str(), shown.required_confirmations),
        (ALICE_EVM, Some(3))
    );
    assert!(shown.reference.starts_with("DP-"));

    // Isolation: another customer's deposit is unknown, and their cursor invalid.
    assert_eq!(
        service.deposit(bob, alices[0]).await,
        Err(DepositError::NotFound)
    );
    assert_eq!(
        service.history(bob, Some(alices[0]), 10).await,
        Err(DepositError::InvalidRequest)
    );
    assert_eq!(service.history(bob, None, 10).await.unwrap().len(), 1);
    assert_eq!(
        service.history(alice, None, 0).await,
        Err(DepositError::InvalidRequest)
    );
    assert_eq!(
        service.history(alice, None, 101).await,
        Err(DepositError::InvalidRequest)
    );
    assert_eq!(
        service.deposit(alice, alices[2]).await.unwrap().id,
        alices[2]
    );
}

// ---------------------------------------------------------------------------
// Trust boundaries
// ---------------------------------------------------------------------------

#[sqlx::test(migrator = "MIGRATOR")]
async fn deposit_roles_reach_only_their_interface(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    let deposit = world.final_deposit(&evm_tx(95), "1000000").await;
    let usdc = world.usdc;
    let compliance = world.compliance;
    let chain_call = format!(
        "SELECT * FROM deposits.record_chain_transfer('polygon','{}','log:1','{POLYGON_USDC}','{ALICE_EVM}',NULL,'1','1',1,true,'x','\\x00'::bytea,now())",
        evm_tx(96)
    );
    let ledger_call = format!(
        "SELECT * FROM ledger.credit_deposit('deposit:polygon:x:log:1','{alice}','{usdc}','1','onswitch.polygon','{deposit}',NULL)"
    );
    let refused: Vec<(&str, String)> = vec![
        ("deypay_app", "SELECT * FROM payments.deposits".into()),
        ("deypay_app", "SELECT * FROM payments.deposit_observations".into()),
        ("deypay_app", format!("SELECT deposits.credit_deposit('{deposit}')")),
        ("deypay_app", chain_call),
        ("deypay_deposit_processor", "SELECT * FROM payments.deposits".into()),
        ("deypay_deposit_processor", format!("SELECT deposits.record_chain_absence('{deposit}','NOT_FOUND','x',sha256('x'::bytea),now())")),
        ("deypay_deposit_processor", ledger_call.clone()),
        ("deypay_deposit_processor", format!("SELECT deposits.decide_screening('{deposit}','CLEARED','x','{compliance}')")),
        ("deypay_deposit_observer", format!("SELECT deposits.credit_deposit('{deposit}')")),
        ("deypay_deposit_observer", "SELECT * FROM deposits.customer_deposits(gen_random_uuid(), NULL, 1)".into()),
        ("deypay_provider_worker", format!("SELECT deposits.record_provider_observation('{deposit}')")),
        ("deypay_ledger_poster", ledger_call),
        ("deypay_ledger_controller", format!("SELECT deposits.credit_deposit('{deposit}')")),
        ("deypay_deposit_observer", "INSERT INTO integrations.provider_networks(provider_id, provider_network_code, network_id, evidence_reference) SELECT id, 'evil', (SELECT id FROM wallets.networks LIMIT 1), 'x' FROM integrations.providers LIMIT 1".into()),
    ];
    for (role, sql) in &refused {
        assert_eq!(
            sqlstate_as(&world.pool, role, sql).await.as_deref(),
            Some("42501"),
            "{role}: {sql}"
        );
    }
    // Provider network mappings and observations are history.
    assert!(
        sqlstate(&world.pool, "UPDATE integrations.provider_networks SET network_id = (SELECT id FROM wallets.networks WHERE code = 'solana')")
            .await
            .is_some()
    );
    assert!(
        sqlstate(&world.pool, "DELETE FROM integrations.provider_networks")
            .await
            .is_some()
    );
    assert!(
        sqlstate(
            &world.pool,
            "UPDATE payments.deposit_observations SET disposition = 'INVALID'"
        )
        .await
        .is_some()
    );
    // A role holding the processor role with the observer or operator role
    // fails the grant checks. Roles are cluster-wide, so this runs in a
    // transaction that is rolled back and never visible to other tests.
    let body = SCRIPTS[9].replacen("BEGIN;", "", 1).replace("COMMIT;", "");
    for second in ["deypay_deposit_observer", "deypay_ledger_controller"] {
        let mut tx = world.pool.begin().await.unwrap();
        sqlx::raw_sql(&format!("CREATE ROLE deypay_test_deposit_dual NOLOGIN IN ROLE deypay_deposit_processor, {second}"))
            .execute(&mut *tx)
            .await
            .unwrap();
        let rerun = sqlx::raw_sql(&body).execute(&mut *tx).await;
        tx.rollback().await.ok();
        assert!(
            rerun.is_err(),
            "the processor must stay separate from {second}"
        );
    }
    // The script itself still passes on the real role layout.
    sqlx::raw_sql(SCRIPTS[9])
        .execute(&world.pool)
        .await
        .unwrap();
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn deposit_transitions_match_the_domain_lifecycle(pool: PgPool) {
    let world = setup(pool).await;
    for from in DepositStatus::ALL {
        for to in DepositStatus::ALL {
            let allowed: bool = sqlx::query_scalar("SELECT deposits.transition_allowed($1, $2)")
                .bind(from.as_db())
                .bind(to.as_db())
                .fetch_one(&world.pool)
                .await
                .unwrap();
            assert_eq!(allowed, from.can_become(to), "{from:?} → {to:?}");
        }
    }
}

// ---------------------------------------------------------------------------
// P9-REV-001: customer restrictions and deposit credits are serialized
// ---------------------------------------------------------------------------

/// A change to the customer-level state the receiving rule reads.
#[derive(Clone, Copy, Debug)]
enum Restriction {
    /// A new `compliance.account_restrictions` row: nothing existed to lock.
    NewRestrictionRow,
    /// A status change on `identity.users`.
    AccountSuspended,
}

impl Restriction {
    const ALL: [Self; 2] = [Self::NewRestrictionRow, Self::AccountSuspended];

    async fn apply(self, conn: &mut sqlx::PgConnection, customer: Uuid) {
        let sql = match self {
            Self::NewRestrictionRow => {
                "INSERT INTO compliance.account_restrictions(user_id, restriction_type, reason_code, active)
                 VALUES ($1, 'COMPLIANCE', 'P9_REV_001', true)"
            }
            Self::AccountSuspended => "UPDATE identity.users SET status = 'SUSPENDED' WHERE id = $1",
        };
        sqlx::query(sql).bind(customer).execute(conn).await.unwrap();
    }
}

async fn lift_restrictions(pool: &PgPool, customer: Uuid) {
    sqlx::raw_sql(&format!(
        "UPDATE compliance.account_restrictions SET active = false, lifted_at = now()
             WHERE user_id = '{customer}' AND active;
         UPDATE identity.users SET status = 'KYC_APPROVED' WHERE id = '{customer}';"
    ))
    .execute(pool)
    .await
    .unwrap();
}

/// An explicit transaction on a connection of its own, with its backend id.
async fn own_transaction(
    pool: &PgPool,
    role: Option<&str>,
) -> (sqlx::Transaction<'static, sqlx::Postgres>, i32) {
    let mut tx = pool.begin().await.unwrap();
    let pid: i32 = sqlx::query_scalar("SELECT pg_backend_pid()")
        .fetch_one(&mut *tx)
        .await
        .unwrap();
    if let Some(role) = role {
        sqlx::query(&format!("SET LOCAL ROLE {role}"))
            .execute(&mut *tx)
            .await
            .unwrap();
    }
    (tx, pid)
}

/// PostgreSQL's lock graph: coordination by lock state, not by timing.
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

async fn credit_in(tx: &mut sqlx::Transaction<'static, sqlx::Postgres>, deposit: Uuid) -> String {
    sqlx::query_scalar("SELECT deposits.credit_deposit($1)")
        .bind(deposit)
        .fetch_one(&mut **tx)
        .await
        .unwrap()
}

impl World {
    /// A customer ready to be credited: verified address, activation and custody account.
    async fn creditable_customer(&self, email: &str, address: &str) -> Uuid {
        let customer = self.customer(email).await;
        self.address(customer, "USDC", "polygon", address, "ACTIVE")
            .await;
        customer
    }

    /// A final, cleared deposit to `address`, ready to credit.
    async fn ready_deposit(&self, tx: u64, address: &str, amount: &str) -> Uuid {
        let recorded = self
            .chain(
                "polygon",
                &evm_tx(tx),
                chain_transfer("log:4", POLYGON_USDC, address, amount, "900", 5, true),
                1,
            )
            .await;
        let deposit = recorded.deposit.unwrap();
        assert_eq!(self.row(deposit).await.status, "SCREENING");
        self.decide(COMPLIANCE_LOGIN, self.compliance, deposit, "CLEARED")
            .await
            .unwrap();
        deposit
    }

    async fn credit_journals(&self) -> i64 {
        scalar(
            &self.pool,
            "SELECT count(*) FROM ledger.journals WHERE event_type = 'DEPOSIT_CREDITED'",
        )
        .await
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_restriction_that_commits_first_always_stops_a_pending_credit(pool: PgPool) {
    let world = setup(pool).await;
    world.activate_credit(world.usdc, 1_000 * UNIT).await;
    world
        .open_custody("1100", world.usdc, "onswitch.polygon")
        .await;
    let alice = world
        .creditable_customer("alice@customer.test", ALICE_EVM)
        .await;
    let mut next_tx = 100;

    for restriction in Restriction::ALL {
        // A. The restriction holds the guard first; the credit waits for it,
        //    then sees it and posts nothing.
        next_tx += 1;
        let deposit = world.ready_deposit(next_tx, ALICE_EVM, "1000000").await;
        let (mut writer, writer_pid) = own_transaction(&world.pool, None).await;
        restriction.apply(&mut writer, alice).await;
        let (mut credit, credit_pid) =
            own_transaction(&world.pool, Some("deypay_deposit_processor")).await;
        let attempt = tokio::spawn(async move {
            let outcome = credit_in(&mut credit, deposit).await;
            credit.commit().await.unwrap();
            outcome
        });
        wait_until_blocked(&world.pool, credit_pid, writer_pid).await;
        writer.commit().await.unwrap();
        assert_eq!(
            attempt.await.unwrap(),
            "REVIEW:ACCOUNT_RESTRICTED",
            "{restriction:?}"
        );
        assert_eq!(world.credit_journals().await, 0, "{restriction:?}");
        assert_eq!(world.available(alice, world.usdc).await, 0);
        let held = world.row(deposit).await;
        assert_eq!(
            (held.status.as_str(), held.credit_journal_id),
            ("UNDER_REVIEW", None)
        );
        lift_restrictions(&world.pool, alice).await;

        // C. A restriction committed after the credit's transaction began, even
        //    after it read the work queue, is still seen by the decision.
        next_tx += 1;
        let deposit = world.ready_deposit(next_tx, ALICE_EVM, "1000000").await;
        let (mut credit, _) = own_transaction(&world.pool, Some("deypay_deposit_processor")).await;
        let queued: Vec<Uuid> =
            sqlx::query_scalar("SELECT deposit_id FROM deposits.credit_work(10)")
                .fetch_all(&mut *credit)
                .await
                .unwrap();
        assert!(queued.contains(&deposit));
        let (mut writer, _) = own_transaction(&world.pool, None).await;
        restriction.apply(&mut writer, alice).await;
        writer.commit().await.unwrap();
        assert_eq!(
            credit_in(&mut credit, deposit).await,
            "REVIEW:ACCOUNT_RESTRICTED",
            "{restriction:?}"
        );
        credit.commit().await.unwrap();
        assert_eq!(world.credit_journals().await, 0, "{restriction:?}");

        // D. An existing restriction refuses outright.
        next_tx += 1;
        let deposit = world.ready_deposit(next_tx, ALICE_EVM, "1000000").await;
        assert_eq!(
            world.credits.credit(deposit).await.unwrap(),
            CreditOutcome::Review(String::from("ACCOUNT_RESTRICTED")),
            "{restriction:?}"
        );
        assert_eq!(world.credit_journals().await, 0);
        lift_restrictions(&world.pool, alice).await;
    }

    // A decision in a stronger isolation level could read a snapshot older
    // than its locks, so it is refused before anything is read.
    next_tx += 1;
    let deposit = world.ready_deposit(next_tx, ALICE_EVM, "1000000").await;
    let mut repeatable = world.pool.begin().await.unwrap();
    sqlx::raw_sql(
        "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ; SET LOCAL ROLE deypay_deposit_processor",
    )
    .execute(&mut *repeatable)
    .await
    .unwrap();
    let refused = sqlx::query_scalar::<_, String>("SELECT deposits.credit_deposit($1)")
        .bind(deposit)
        .fetch_one(&mut *repeatable)
        .await
        .unwrap_err();
    assert_eq!(
        refused
            .as_database_error()
            .and_then(|db| db.code())
            .as_deref(),
        Some("WA002")
    );
    repeatable.rollback().await.unwrap();
    assert!(world.violations().await.is_empty());
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_credit_holding_the_guard_commits_before_a_restriction(pool: PgPool) {
    let world = setup(pool).await;
    world.activate_credit(world.usdc, 1_000 * UNIT).await;
    world
        .open_custody("1100", world.usdc, "onswitch.polygon")
        .await;
    let alice = world
        .creditable_customer("alice@customer.test", ALICE_EVM)
        .await;
    let bob = world
        .creditable_customer("bob@customer.test", BOB_EVM)
        .await;
    let mut credited = 0;

    for (n, restriction) in Restriction::ALL.into_iter().enumerate() {
        // B. The credit holds the guard (uncommitted); the restriction waits
        //    until the credit has committed, so it never precedes it.
        let deposit = world
            .ready_deposit(200 + n as u64, ALICE_EVM, "1000000")
            .await;
        let (mut credit, credit_pid) =
            own_transaction(&world.pool, Some("deypay_deposit_processor")).await;
        assert_eq!(credit_in(&mut credit, deposit).await, "CREDITED");
        let (mut writer, writer_pid) = own_transaction(&world.pool, None).await;
        let restricting = tokio::spawn(async move {
            restriction.apply(&mut writer, alice).await;
            writer.commit().await.unwrap();
        });
        wait_until_blocked(&world.pool, writer_pid, credit_pid).await;
        // The guard is per customer: restricting someone else does not wait.
        let (mut other, _) = own_transaction(&world.pool, None).await;
        restriction.apply(&mut other, bob).await;
        other.commit().await.unwrap();
        assert!(!restricting.is_finished(), "{restriction:?}");
        credit.commit().await.unwrap();
        restricting.await.unwrap();
        credited += 1;
        assert_eq!(
            world.available(alice, world.usdc).await,
            credited * UNIT,
            "{restriction:?}"
        );
        assert_eq!(world.row(deposit).await.status, "CREDITED");

        // The restriction is now in force for every later credit.
        let later = world
            .ready_deposit(220 + n as u64, ALICE_EVM, "1000000")
            .await;
        assert_eq!(
            world.credits.credit(later).await.unwrap(),
            CreditOutcome::Review(String::from("ACCOUNT_RESTRICTED")),
            "{restriction:?}"
        );
        lift_restrictions(&world.pool, alice).await;
        lift_restrictions(&world.pool, bob).await;
    }
    assert_eq!(world.credit_journals().await, 2);
    assert!(world.violations().await.is_empty());
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn credits_stay_exactly_once_and_leave_nothing_when_rolled_back(pool: PgPool) {
    let world = setup(pool).await;
    world.activate_credit(world.usdc, 1_000 * UNIT).await;
    world
        .open_custody("1100", world.usdc, "onswitch.polygon")
        .await;
    let alice = world
        .creditable_customer("alice@customer.test", ALICE_EVM)
        .await;

    // F. A credit rolled back after posting leaves no journal, balance, status or event.
    let deposit = world.ready_deposit(300, ALICE_EVM, "2500000").await;
    let (mut credit, _) = own_transaction(&world.pool, Some("deypay_deposit_processor")).await;
    assert_eq!(credit_in(&mut credit, deposit).await, "CREDITED");
    credit.rollback().await.unwrap();
    assert_eq!(world.credit_journals().await, 0);
    assert_eq!(world.available(alice, world.usdc).await, 0);
    let row = world.row(deposit).await;
    assert_eq!(
        (row.status.as_str(), row.credit_journal_id),
        ("SCREENING", None)
    );
    let (status, events): (String, i64) = sqlx::query_as(
        "SELECT t.status::text, (SELECT count(*) FROM integrations.outbox_events WHERE event_type = 'DEPOSIT_CREDITED')
         FROM payments.transactions t JOIN payments.deposits d ON d.transaction_id = t.id WHERE d.id = $1",
    )
    .bind(deposit)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!((status.as_str(), events), ("SCREENING", 0));

    // E. Two concurrent credits of the same deposit: the second waits for the
    //    first's deposit lock (the shared guard never blocks it) and posts nothing.
    let (mut first, first_pid) =
        own_transaction(&world.pool, Some("deypay_deposit_processor")).await;
    assert_eq!(credit_in(&mut first, deposit).await, "CREDITED");
    let (mut second, second_pid) =
        own_transaction(&world.pool, Some("deypay_deposit_processor")).await;
    let duplicate = tokio::spawn(async move {
        let outcome = credit_in(&mut second, deposit).await;
        second.commit().await.unwrap();
        outcome
    });
    wait_until_blocked(&world.pool, second_pid, first_pid).await;
    first.commit().await.unwrap();
    assert_eq!(duplicate.await.unwrap(), "ALREADY_CREDITED");
    assert_eq!(world.credit_journals().await, 1);
    assert_eq!(world.available(alice, world.usdc).await, 2_500_000);
    assert!(world.violations().await.is_empty());
}

/// A node with fixed answers for discovery.
struct ScriptedDiscovery {
    evm: Vec<String>,
    solana: Vec<String>,
    accounts: Vec<String>,
}

impl DiscoverySource for ScriptedDiscovery {
    fn discovers(&self, network: &str) -> bool {
        matches!(network, "polygon" | "solana")
    }
    async fn token_accounts(&self, _: &str, _: &[String]) -> Result<Vec<String>, DiscoveryError> {
        Ok(self.accounts.clone())
    }
    async fn evm_range(
        &self,
        _: &str,
        contracts: &[String],
        checkpoint: Option<u64>,
        _: u64,
        _: u64,
    ) -> Result<EvmRange, DiscoveryError> {
        assert_eq!(contracts, [POLYGON_USDC, POLYGON_USDT]);
        Ok(EvmRange {
            transactions: if checkpoint.is_none() {
                self.evm.clone()
            } else {
                Vec::new()
            },
            scanned_to: 1000,
            more: false,
        })
    }
    async fn signatures(
        &self,
        _: &str,
        until: Option<&str>,
        _: Option<&str>,
        _: u32,
    ) -> Result<Vec<Signature>, DiscoveryError> {
        Ok(if until.is_none() {
            self.solana
                .iter()
                .map(|s| Signature {
                    signature: s.clone(),
                    succeeded: true,
                })
                .collect()
        } else {
            Vec::new()
        })
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn chain_discovery_finds_deposits_without_the_provider(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    world
        .address(alice, "USDC", "solana", ALICE_SOLANA, "ACTIVE")
        .await;
    let observer = acting_as(&world.pool, "deypay_deposit_observer");
    let store = PgDepositDiscovery::new(observer.clone());
    let evm = evm_tx(300);
    let signature = solana_tx('3');
    let token_account = "7xKXtg2CW87d97TXJSDpbD5jBkheTqA83TZRuJosgAsU".to_owned();
    let discovery = DepositDiscovery::new(
        store.clone(),
        vec![ScriptedDiscovery {
            evm: vec![evm.clone(), "not a hash".to_owned()],
            solana: vec![signature.clone()],
            accounts: vec![token_account.clone()],
        }],
        DiscoverySettings::default(),
    );
    let report = discovery.run_once(10).await.unwrap();
    // The EVM address, the token account and the Solana owner's own cursor.
    assert_eq!((report.accounts, report.pages, report.failures), (1, 3, 0));

    // Each discovered transaction is one inspection for the owner; an
    // unusable one is skipped. Nothing is a deposit until the chain is read.
    let hints: Vec<(String, String, String)> = sqlx::query_as(
        "SELECT tx_hash, recipient_address, source FROM payments.deposit_recovery_hints ORDER BY tx_hash",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        hints,
        vec![
            (
                evm.clone(),
                ALICE_EVM.to_owned(),
                "CHAIN_DISCOVERY".to_owned()
            ),
            (
                signature.clone(),
                ALICE_SOLANA.to_owned(),
                "CHAIN_DISCOVERY".to_owned()
            ),
        ]
    );
    assert_eq!(
        scalar::<i64>(&world.pool, "SELECT count(*) FROM payments.deposits").await,
        0
    );
    let checkpoints: Vec<(String, Option<String>)> = sqlx::query_as(
        "SELECT scan_address, checkpoint FROM payments.deposit_discovery_cursors ORDER BY scan_address",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        checkpoints,
        vec![
            (ALICE_EVM.to_owned(), Some("1000".to_owned())),
            (token_account.clone(), Some(signature.clone())),
            (ALICE_SOLANA.to_owned(), Some(signature.clone())),
        ]
    );

    // A completed scan waits for its interval; a cursor read before another
    // worker moved it records nothing.
    assert_eq!(discovery.run_once(10).await.unwrap().pages, 0);
    let mut stale = DiscoveryCursor {
        id: scalar::<Uuid>(
            &world.pool,
            "SELECT id FROM payments.deposit_discovery_cursors WHERE checkpoint = '1000'",
        )
        .await,
        network: "polygon".into(),
        chain_family: ChainFamily::Evm,
        scan_address: ALICE_EVM.into(),
        owner: ALICE_EVM.into(),
        tokens: vec![],
        checkpoint: None,
        pass_head: None,
        pass_before: None,
    };
    let page = DiscoveryPage {
        transactions: vec![evm_tx(301)],
        checkpoint: Some("2000".into()),
        pass_head: None,
        pass_before: None,
        complete: true,
    };
    assert_eq!(store.record_page(&stale, &page, 60).await.unwrap(), "STALE");
    // Rediscovering a transaction under inspection asks for nothing new.
    stale.checkpoint = Some("1000".into());
    let again = DiscoveryPage {
        transactions: vec![evm.clone()],
        ..page
    };
    assert_eq!(
        store.record_page(&stale, &again, 60).await.unwrap(),
        "COMPLETE"
    );
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM payments.deposit_recovery_hints"
        )
        .await,
        2
    );

    // A node that rate-limits backs the cursor off without moving it.
    store
        .record_failure(stale.id, DiscoveryError::RateLimited)
        .await
        .unwrap();
    let (error, failures, checkpoint, waits): (Option<String>, i32, Option<String>, bool) =
        sqlx::query_as(
            "SELECT last_error, failures, checkpoint, next_attempt_at > clock_timestamp() + interval '50 seconds'
             FROM payments.deposit_discovery_cursors WHERE id = $1",
        )
        .bind(stale.id)
        .fetch_one(&world.pool)
        .await
        .unwrap();
    assert_eq!(
        (error.as_deref(), failures, checkpoint.as_deref(), waits),
        (Some("RATE_LIMITED"), 1, Some("2000"), true)
    );
    // Discovery's interface is the observer's alone.
    assert_eq!(
        sqlstate_as(
            &world.pool,
            "deypay_deposit_processor",
            "SELECT * FROM deposits.discovery_work(10)"
        )
        .await
        .as_deref(),
        Some("42501")
    );
}

/// A Solana node where the owner has no token account until its first
/// deposit creates one; only the owner address shows that transaction.
struct FirstSolanaDeposit {
    owner: String,
    signature: String,
    accounts: std::sync::Arc<std::sync::Mutex<Vec<String>>>,
}

impl DiscoverySource for FirstSolanaDeposit {
    fn discovers(&self, network: &str) -> bool {
        network == "solana"
    }
    async fn token_accounts(&self, _: &str, _: &[String]) -> Result<Vec<String>, DiscoveryError> {
        Ok(self.accounts.lock().unwrap().clone())
    }
    async fn evm_range(
        &self,
        _: &str,
        _: &[String],
        _: Option<u64>,
        _: u64,
        _: u64,
    ) -> Result<EvmRange, DiscoveryError> {
        Err(DiscoveryError::Invalid)
    }
    async fn signatures(
        &self,
        address: &str,
        until: Option<&str>,
        _: Option<&str>,
        _: u32,
    ) -> Result<Vec<Signature>, DiscoveryError> {
        Ok(if address == self.owner && until.is_none() {
            vec![Signature {
                signature: self.signature.clone(),
                succeeded: true,
            }]
        } else {
            Vec::new()
        })
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_first_solana_deposit_to_a_new_token_account_is_found_without_the_provider(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "solana", ALICE_SOLANA, "ACTIVE")
        .await;
    let observer = acting_as(&world.pool, "deypay_deposit_observer");
    let signature = solana_tx('5');
    let token_account = "7xKXtg2CW87d97TXJSDpbD5jBkheTqA83TZRuJosgAsU".to_owned();
    let accounts = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let source = FirstSolanaDeposit {
        owner: ALICE_SOLANA.to_owned(),
        signature: signature.clone(),
        accounts: accounts.clone(),
    };
    let discovery = DepositDiscovery::new(
        PgDepositDiscovery::new(observer),
        vec![source],
        DiscoverySettings::default(),
    );

    // No token account yet and no webhook: the owner's own cursor sees the
    // transaction that created the account and asks the chain about it.
    let report = discovery.run_once(10).await.unwrap();
    assert_eq!((report.accounts, report.pages, report.failures), (0, 1, 0));
    let hints: Vec<(String, String, String)> = sqlx::query_as(
        "SELECT tx_hash, recipient_address, source FROM payments.deposit_recovery_hints",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        hints,
        vec![(
            signature.clone(),
            ALICE_SOLANA.to_owned(),
            "CHAIN_DISCOVERY".to_owned()
        )]
    );
    assert_eq!(
        scalar::<i64>(&world.pool, "SELECT count(*) FROM payments.deposits").await,
        0,
        "nothing is a deposit until the chain inspection records it"
    );
    // The owner's account list is due again at once, not at the next refresh.
    assert!(
        scalar::<bool>(
            &world.pool,
            "SELECT refreshed_at IS NULL FROM payments.deposit_discovery_owners"
        )
        .await
    );

    // The node now lists the new account: it gets its own cursor.
    accounts.lock().unwrap().push(token_account.clone());
    let report = discovery.run_once(10).await.unwrap();
    assert_eq!(report.accounts, 1);
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            &format!(
                "SELECT count(*) FROM payments.deposit_discovery_cursors WHERE scan_address = '{token_account}'"
            )
        )
        .await,
        1
    );
    // Rediscovering the same transaction asks for nothing new.
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM payments.deposit_recovery_hints"
        )
        .await,
        1
    );
}

/// The next customer-sync payload within half a second.
async fn next_signal(listener: &mut sqlx::postgres::PgListener) -> Option<String> {
    tokio::time::timeout(Duration::from_millis(500), listener.recv())
        .await
        .ok()
        .map(|n| n.unwrap().payload().to_owned())
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn committed_deposit_changes_signal_the_customer_and_rollbacks_do_not(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    let bob = world.customer("bob@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    let mut listener = sqlx::postgres::PgListener::connect_with(&world.pool)
        .await
        .unwrap();
    listener.listen("deypay_customer_sync").await.unwrap();

    // Chain evidence records the deposit: alice's app is told once it commits.
    world
        .chain(
            "polygon",
            &evm_tx(400),
            chain_transfer("log:0", POLYGON_USDC, ALICE_EVM, "2500000", "100", 1, false),
            1,
        )
        .await;
    assert_eq!(next_signal(&mut listener).await, Some(alice.to_string()));
    while next_signal(&mut listener).await.is_some() {}

    // A change that rolls back is never announced.
    let mut tx = world.pool.begin().await.unwrap();
    sqlx::query("UPDATE payments.transactions SET updated_at = now() WHERE user_id = $1")
        .bind(alice)
        .execute(&mut *tx)
        .await
        .unwrap();
    assert_eq!(next_signal(&mut listener).await, None, "not before commit");
    tx.rollback().await.unwrap();
    assert_eq!(next_signal(&mut listener).await, None);

    // The same change committed is announced, to alice only.
    sqlx::query("UPDATE payments.transactions SET updated_at = now() WHERE user_id = $1")
        .bind(alice)
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(next_signal(&mut listener).await, Some(alice.to_string()));
    assert_ne!(next_signal(&mut listener).await, Some(bob.to_string()));
}

/// Runs the notification projector once (the withdrawal lane's job; its role
/// grants are covered by the withdrawal tests).
async fn project_notices(pool: &PgPool) -> i32 {
    sqlx::query_scalar("SELECT withdrawals.project_notifications(100)")
        .fetch_one(pool)
        .await
        .unwrap()
}

type DepositNotice = (String, Option<String>, Option<String>, Option<String>);

/// (kind, link, reference, email status) of a customer's notifications.
async fn deposit_notices(pool: &PgPool, customer: Uuid) -> Vec<DepositNotice> {
    sqlx::query_as(
        "SELECT n.kind, n.link, n.transaction_reference, d.status FROM notifications.notifications n
         LEFT JOIN notifications.email_deliveries d ON d.notification_id = n.id
         WHERE n.user_id = $1 ORDER BY n.created_at, n.id",
    )
    .bind(customer)
    .fetch_all(pool)
    .await
    .unwrap()
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_deposit_is_announced_once_and_only_after_its_credit_commits(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    let tx = evm_tx(40);
    let deposit = world.final_deposit(&tx, "12500000").await;

    // Detected, final and awaiting clearance: nothing is announced yet.
    project_notices(&world.pool).await;
    assert!(deposit_notices(&world.pool, alice).await.is_empty());

    assert_eq!(
        world
            .decide(COMPLIANCE_LOGIN, world.compliance, deposit, "CLEARED")
            .await,
        Ok(String::from("CLEARED"))
    );
    world.activate_credit(world.usdc, 1_000 * UNIT).await;
    world
        .open_custody("1100", world.usdc, "onswitch.polygon")
        .await;
    world.retry_now(deposit).await;
    project_notices(&world.pool).await;
    assert!(
        deposit_notices(&world.pool, alice).await.is_empty(),
        "clearance alone is not a credit"
    );
    assert_eq!(
        world.credits.credit(deposit).await.unwrap(),
        CreditOutcome::Credited
    );

    // The committed credit is announced once, in the app and by email.
    project_notices(&world.pool).await;
    project_notices(&world.pool).await;
    let reference: String = sqlx::query_scalar(
        "SELECT t.public_reference FROM payments.transactions t
         JOIN payments.deposits d ON d.transaction_id = t.id WHERE d.id = $1",
    )
    .bind(deposit)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    let expected: Vec<DepositNotice> = vec![(
        "DEPOSIT_CREDITED".to_owned(),
        Some(format!("/app/deposits/{deposit}")),
        Some(reference.clone()),
        Some("PENDING".to_owned()),
    )];
    assert_eq!(deposit_notices(&world.pool, alice).await, expected);

    // Retried credits, a repeated chain inspection request and a replayed
    // announcement of the same deposit add nothing.
    assert_eq!(
        world.credits.credit(deposit).await.unwrap(),
        CreditOutcome::AlreadyCredited
    );
    let polygon: Uuid = scalar(
        &world.pool,
        "SELECT id FROM wallets.networks WHERE code = 'polygon'",
    )
    .await;
    sqlx::query_scalar::<_, String>(
        "SELECT deposits.request_chain_recovery($1, $2, $3, 'CHAIN_DISCOVERY', NULL)",
    )
    .bind(polygon)
    .bind(&tx)
    .bind(ALICE_EVM)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    sqlx::query("SELECT deposits.publish($1, 'DEPOSIT_CREDITED', NULL)")
        .bind(deposit)
        .execute(&world.pool)
        .await
        .unwrap();
    project_notices(&world.pool).await;
    assert_eq!(deposit_notices(&world.pool, alice).await, expected);
    let parked: i64 = scalar(
        &world.pool,
        "SELECT count(*) FROM notifications.pending_events WHERE parked_at IS NOT NULL OR attempts > 0",
    )
    .await;
    assert_eq!(parked, 0, "a skipped duplicate is not a projection failure");

    // The branded email states the amount, asset, network and reference and
    // links to the deposit; it is claimed for sending once.
    let claimed: Vec<(String, Value)> = sqlx::query_as(
        "SELECT template_id, template_data FROM withdrawals.claim_notification_emails(10, 60)",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(claimed.len(), 1);
    let origin =
        deypay_shared::notifications::AppOrigin::parse("https://deypay.app", false).unwrap();
    let rendered =
        deypay_shared::notifications::render(&claimed[0].0, &claimed[0].1, &origin).unwrap();
    for shown in [
        "12.50 USDC".to_owned(),
        "Polygon".to_owned(),
        reference,
        format!("https://deypay.app/app/deposits/{deposit}"),
    ] {
        assert!(rendered.text.contains(&shown), "{shown}: {}", rendered.text);
    }
    let again: Vec<(Uuid,)> =
        sqlx::query_as("SELECT delivery_id FROM withdrawals.claim_notification_emails(10, 60)")
            .fetch_all(&world.pool)
            .await
            .unwrap();
    assert!(again.is_empty());
}

// Non-production test keys for webhook evidence.
const EVIDENCE_V1: &str = "v1:1111111111111111111111111111111111111111111111111111111111111111";
const EVIDENCE_V2: &str = "v2:2222222222222222222222222222222222222222222222222222222222222222";

type EvidenceRow = (String, String, Vec<u8>, Vec<u8>, Vec<u8>, i32);

async fn evidence_row(pool: &PgPool, webhook: Uuid) -> EvidenceRow {
    sqlx::query_as(
        "SELECT key_version, key_reference, sealed, sealed_sha256, payload_sha256, byte_length
         FROM integrations.webhook_evidence WHERE webhook_event_id = $1",
    )
    .bind(webhook)
    .fetch_one(pool)
    .await
    .unwrap()
}

/// Delivers a signed OnSwitch body through the real intake.
async fn deliver(intake: &WebhookIntake<PgWebhookInbox>, body: &str) -> RecordedWebhook {
    match intake
        .receive("onswitch", &signed(body), body.as_bytes())
        .await
    {
        IntakeOutcome::Accepted(recorded) => recorded,
        other => panic!("{other:?}"),
    }
}

async fn alert_kinds(pool: &PgPool) -> Vec<String> {
    sqlx::query_scalar(
        "SELECT kind FROM admin.alert_sources() WHERE kind LIKE 'WEBHOOK_EVIDENCE%' ORDER BY kind",
    )
    .fetch_all(pool)
    .await
    .unwrap()
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn webhook_bodies_are_kept_encrypted_with_their_record_and_never_in_plaintext(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@customer.test").await;
    world
        .address(alice, "USDC", "polygon", ALICE_EVM, "ACTIVE")
        .await;
    let intake = |keys: &str| {
        WebhookIntake::new(
            vec![Arc::new(onswitch_webhooks()) as Arc<dyn WebhookAuthenticator>],
            world.inbox.clone(),
        )
        .with_evidence(Arc::new(EvidenceKeyring::parse("test", keys).unwrap()))
    };
    let tx = evm_tx(50);
    let body = polygon_receive(&tx, "100");
    let first = intake(EVIDENCE_V1);
    let recorded = deliver(&first, &body).await;
    assert!(!recorded.duplicate);

    // Stored sealed under v1, bound to the record's payload hash.
    let (version, reference, sealed, sealed_sha, payload_sha, length) =
        evidence_row(&world.pool, recorded.id).await;
    assert_eq!(version, "v1");
    assert_eq!(length as usize, body.len());
    assert_eq!(payload_sha, Sha256::digest(body.as_bytes()).to_vec());
    assert_eq!(sealed_sha, Sha256::digest(&sealed).to_vec());
    assert!(
        !sealed.windows(tx.len()).any(|w| w == tx.as_bytes()),
        "the transaction hash is not readable in storage"
    );
    let recorded_hash: String =
        sqlx::query_scalar("SELECT payload_hash FROM integrations.webhook_events WHERE id = $1")
            .bind(recorded.id)
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(recorded_hash, hex::encode(&payload_sha));
    let digest: [u8; 32] = payload_sha.clone().try_into().unwrap();
    let admin_keys =
        EvidenceKeyring::parse("test", &format!("{EVIDENCE_V2},{EVIDENCE_V1}")).unwrap();
    assert_eq!(
        admin_keys
            .open(&version, &reference, "ONSWITCH", &digest, &sealed)
            .unwrap()
            .as_slice(),
        body.as_bytes()
    );

    // A redelivery keeps the evidence already stored.
    assert!(deliver(&first, &body).await.duplicate);
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM integrations.webhook_evidence"
        )
        .await,
        1
    );

    // After rotation new evidence uses v2; the admin key set opens both.
    let rotated = intake(&format!("{EVIDENCE_V2}\n{EVIDENCE_V1}"));
    let later_body = polygon_receive(&evm_tx(51), "250");
    let later = deliver(&rotated, &later_body).await;
    let (version, reference, sealed, _, payload_sha, _) = evidence_row(&world.pool, later.id).await;
    assert_eq!(version, "v2");
    let digest: [u8; 32] = payload_sha.try_into().unwrap();
    assert_eq!(
        admin_keys
            .open(&version, &reference, "ONSWITCH", &digest, &sealed)
            .unwrap()
            .as_slice(),
        later_body.as_bytes()
    );

    // Evidence is immutable: no rewrite, no removal, no other bytes.
    for sql in [
        format!("UPDATE integrations.webhook_evidence SET sealed = sealed || '\\x00'::bytea WHERE webhook_event_id = '{}'", recorded.id),
        format!("UPDATE integrations.webhook_evidence SET key_version = 'v9' WHERE webhook_event_id = '{}'", recorded.id),
        format!("DELETE FROM integrations.webhook_evidence WHERE webhook_event_id = '{}'", recorded.id),
        format!(
            "INSERT INTO integrations.webhook_evidence(webhook_event_id, key_version, key_reference, sealed, sealed_sha256, payload_sha256, byte_length)
             VALUES ('{}', 'v1', 'aes256gcm:0000000000000000', '\\x00', sha256('\\x01'::bytea), sha256('\\x01'::bytea), 0)",
            Uuid::from_u128(77)
        ),
    ] {
        assert!(sqlstate(&world.pool, &sql).await.is_some(), "{sql}");
    }
    // The listener writes through its function alone and reads nothing back.
    assert_eq!(
        sqlstate_as(
            &world.pool,
            "deypay_provider_webhooks",
            "SELECT count(*) FROM integrations.webhook_evidence"
        )
        .await
        .as_deref(),
        Some("42501")
    );
    assert!(alert_kinds(&world.pool).await.is_empty());

    // Without a key the webhook is still recorded, never in plaintext, and the
    // missing evidence is raised to operators.
    let unkeyed = WebhookIntake::new(
        vec![Arc::new(onswitch_webhooks()) as Arc<dyn WebhookAuthenticator>],
        world.inbox.clone(),
    );
    let plain_body = polygon_receive(&evm_tx(52), "7");
    let outcome = unkeyed
        .receive("onswitch", &signed(&plain_body), plain_body.as_bytes())
        .await;
    assert!(matches!(outcome, IntakeOutcome::Accepted(_)));
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM integrations.webhook_evidence"
        )
        .await,
        2
    );
    assert_eq!(alert_kinds(&world.pool).await, ["WEBHOOK_EVIDENCE_MISSING"]);

    // A delivery refused for its evidence is counted and raised.
    world
        .inbox
        .record_evidence_failure("ONSWITCH", EvidenceFailure::SealFailed)
        .await;
    assert_eq!(
        alert_kinds(&world.pool).await,
        ["WEBHOOK_EVIDENCE_FAILED", "WEBHOOK_EVIDENCE_MISSING"]
    );
}
