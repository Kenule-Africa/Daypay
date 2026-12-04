//! PostgreSQL tests for the secure custody foundation (docs/engineering/
//! CUSTODY.md). Every scenario runs the production migrations and grant
//! scripts. The vault runs as deypay_custody_signer; operators run as logins
//! bound in ledger.operator_logins that hold deypay_custody_controller. Keys
//! are generated for each run and thrown away (never customer keys); root keys
//! exist only inside the test-only software protector. The chain signer is the
//! test-only binding-digest signer: no chain transaction builder exists.
//! Proof revocations and withdrawal status changes are made as
//! deypay_payments_owner, the role that owns those rows' workflow: no function
//! revokes a proof or cancels a withdrawal before Phase 10.
use deypay_custody::database::verify_signer_login;
use deypay_custody::keys::{self, KeyFormat, parse_key};
use deypay_custody::protector::ProtectorError;
use deypay_custody::protector::software::TestSoftwareProtector;
use deypay_custody::testing::BindingDigestTestSigner;
use deypay_custody::vault::{
    CustodyError, ImportOutcome, ImportRequest, JobOutcome, SigningOutcome, Vault, serve,
};
use deypay_domain::custody::{
    CustomerId, KeyAlgorithm, KeyLifecycle, NetworkId, SigningAuthorizationId, WalletKeyId,
};
use deypay_domain::wallet::ChainFamily;
use deypay_infrastructure::MIGRATOR;
use ed25519_dalek::{Signature, Verifier, VerifyingKey};
use sqlx::PgPool;
use sqlx::postgres::PgPoolOptions;
use std::time::Duration;
use uuid::Uuid;

const LEDGER_GRANTS: &str = include_str!("../../../../infrastructure/postgres/ledger-grants.psql");
const WALLET_GRANTS: &str = include_str!("../../../../infrastructure/postgres/wallet-grants.psql");
const PAYMENTS_GRANTS: &str =
    include_str!("../../../../infrastructure/postgres/payments-grants.psql");
const CUSTODY_GRANTS: &str =
    include_str!("../../../../infrastructure/postgres/custody-grants.psql");
const SCRIPTS: [&str; 8] = [
    include_str!("../../../../infrastructure/postgres/ledger-roles.psql"),
    include_str!("../../../../infrastructure/postgres/wallet-roles.psql"),
    include_str!("../../../../infrastructure/postgres/payments-roles.psql"),
    include_str!("../../../../infrastructure/postgres/custody-roles.psql"),
    LEDGER_GRANTS,
    WALLET_GRANTS,
    PAYMENTS_GRANTS,
    CUSTODY_GRANTS,
];
const MAKER: &str = "custody_maker_login";
const CHECKER: &str = "custody_checker_login";
const GUARD: &str = "custody_guard_login";
const AMOUNT: &str = "2500000";
const SIGNER: BindingDigestTestSigner = BindingDigestTestSigner;

/// The SQLSTATE of a failed statement (or the error text when there is none).
fn code(error: sqlx::Error) -> String {
    error
        .as_database_error()
        .and_then(|database| database.code())
        .map(|code| code.into_owned())
        .unwrap_or_else(|| error.to_string())
}

fn acting_as(pool: &PgPool, role: &'static str) -> PgPool {
    PgPoolOptions::new()
        .max_connections(4)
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

/// Connections whose session user is `login`, as if that login authenticated.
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

/// A role standing in for a login, created once per cluster.
async fn test_role(pool: &PgPool, name: &str, member_of: &str) {
    sqlx::raw_sql(&format!(
        "DO $$ BEGIN
             CREATE ROLE {name} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
                 IN ROLE {member_of};
         EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL;
         END $$"
    ))
    .execute(pool)
    .await
    .unwrap();
}

/// The SQLSTATE of `sql` run as `role`, rolled back.
async fn sqlstate(pool: &PgPool, role: &str, sql: &str) -> Option<String> {
    let mut transaction = pool.begin().await.unwrap();
    sqlx::query(&format!("SET LOCAL ROLE {role}"))
        .execute(&mut *transaction)
        .await
        .unwrap();
    sqlx::raw_sql(sql)
        .execute(&mut *transaction)
        .await
        .err()
        .map(code)
}

/// The SQLSTATE of `sql` run as the administrator, rolled back.
async fn refused(pool: &PgPool, sql: &str) -> Option<String> {
    let mut transaction = pool.begin().await.unwrap();
    sqlx::raw_sql(sql)
        .execute(&mut *transaction)
        .await
        .err()
        .map(code)
}

async fn scalar<T>(pool: &PgPool, sql: &str) -> T
where
    T: Send + Unpin + for<'r> sqlx::Decode<'r, sqlx::Postgres> + sqlx::Type<sqlx::Postgres>,
{
    sqlx::query_scalar(sql).fetch_one(pool).await.unwrap()
}

/// A disposable key generated for this run, as its owner would export it.
struct Held {
    text: String,
    address: String,
    format: KeyFormat,
    family: ChainFamily,
}

fn solana_key() -> Held {
    let mut seed = [0u8; 32];
    getrandom::getrandom(&mut seed).unwrap();
    let public = ed25519_dalek::SigningKey::from_bytes(&seed)
        .verifying_key()
        .to_bytes();
    let mut keypair = seed.to_vec();
    keypair.extend_from_slice(&public);
    Held {
        text: bs58::encode(&keypair).into_string(),
        address: bs58::encode(public).into_string(),
        format: KeyFormat::SolanaKeypairBase58,
        family: ChainFamily::Solana,
    }
}

fn evm_key() -> Held {
    let mut scalar = [0u8; 32];
    getrandom::getrandom(&mut scalar).unwrap();
    let text = hex::encode(scalar);
    let key = parse_key(KeyFormat::Secp256k1Hex, &text).unwrap();
    let address = keys::address_of(ChainFamily::Evm, KeyAlgorithm::Secp256k1, &key).unwrap();
    Held {
        text,
        address,
        format: KeyFormat::Secp256k1Hex,
        family: ChainFamily::Evm,
    }
}

#[derive(Clone, Copy)]
struct Network {
    id: Uuid,
    usdc: Uuid,
}

#[derive(Clone, Copy)]
struct Customer {
    id: Uuid,
    wallet: Uuid,
}

struct Operator {
    id: Uuid,
    session: PgPool,
}

impl Operator {
    async fn request(&self, action: &str, target: Uuid) -> Result<(Uuid, String), String> {
        sqlx::query_as(
            "SELECT approval_id, parameters_digest FROM custody.request_approval($1, $2, 'fixture request', 60, $3)",
        )
        .bind(action)
        .bind(target)
        .bind(self.id)
        .fetch_one(&self.session)
        .await
        .map_err(code)
    }

    async fn decide(&self, approval: Uuid, approve: bool, digest: &str) -> Result<String, String> {
        sqlx::query_scalar("SELECT custody.decide_approval($1, $2, $3, 'fixture decision', $4)")
            .bind(approval)
            .bind(approve)
            .bind(digest)
            .bind(self.id)
            .fetch_one(&self.session)
            .await
            .map_err(code)
    }

    async fn revoke(&self, approval: Uuid) -> Result<String, String> {
        sqlx::query_scalar("SELECT custody.revoke_approval($1, 'fixture revocation', $2)")
            .bind(approval)
            .bind(self.id)
            .fetch_one(&self.session)
            .await
            .map_err(code)
    }

    async fn freeze(&self, scope: &str, target: Option<Uuid>) -> Result<Uuid, String> {
        sqlx::query_scalar("SELECT custody.place_freeze($1, $2, 'fixture incident', $3)")
            .bind(scope)
            .bind(target)
            .bind(self.id)
            .fetch_one(&self.session)
            .await
            .map_err(code)
    }

    async fn suspend(&self, key: WalletKeyId) -> Result<String, String> {
        sqlx::query_scalar("SELECT custody.suspend_key_signing($1, 'fixture incident', $2)")
            .bind(key.get())
            .bind(self.id)
            .fetch_one(&self.session)
            .await
            .map_err(code)
    }

    async fn revoke_authorization(
        &self,
        authorization: SigningAuthorizationId,
    ) -> Result<String, String> {
        sqlx::query_scalar(
            "SELECT custody.revoke_signing_authorization($1, 'fixture incident', $2)",
        )
        .bind(authorization.get())
        .bind(self.id)
        .fetch_one(&self.session)
        .await
        .map_err(code)
    }
}

struct World {
    pool: PgPool,
    signer: PgPool,
    vault: Vault<TestSoftwareProtector>,
    usdc: Uuid,
    provider: Uuid,
    root: Uuid,
    solana: Network,
    evm: Network,
    maker: Operator,
    checker: Operator,
    guard: Operator,
}

async fn network(
    pool: &PgPool,
    usdc: Uuid,
    code: &str,
    family: &str,
    chain: &str,
    contract: &str,
) -> Network {
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO wallets.networks(code, name, chain_family, chain_identifier, enabled, withdrawals_enabled,
             evidence_reference)
         VALUES ($1, 'Custody fixture', $2, $3, true, true, 'TEST-FIXTURE') RETURNING id",
    )
    .bind(code)
    .bind(family)
    .bind(chain)
    .fetch_one(pool)
    .await
    .unwrap();
    let mapping: Uuid = sqlx::query_scalar(
        "INSERT INTO wallets.asset_networks(asset_id, network_id, token_contract, token_decimals, verification_status,
             evidence_reference, verified_at, status, withdrawal_enabled)
         VALUES ($1, $2, $3, 6, 'VERIFIED', 'TEST-FIXTURE', now(), 'ENABLED', true) RETURNING id",
    )
    .bind(usdc)
    .bind(id)
    .bind(contract)
    .fetch_one(pool)
    .await
    .unwrap();
    Network { id, usdc: mapping }
}

async fn operator(pool: &PgPool, login: &'static str, role: Uuid) -> Operator {
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO identity.users(email, status, email_verified_at) VALUES ($1, 'CONTACT_VERIFIED', now()) RETURNING id",
    )
    .bind(format!("{login}@ops.test"))
    .fetch_one(pool)
    .await
    .unwrap();
    sqlx::query("INSERT INTO audit.admin_assignments(user_id, role_id) VALUES ($1, $2)")
        .bind(id)
        .bind(role)
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("INSERT INTO ledger.operator_logins(login_name, user_id, approval_reference) VALUES ($1, $2, 'TEST-FIXTURE')")
        .bind(login)
        .bind(id)
        .execute(pool)
        .await
        .unwrap();
    test_role(pool, login, "deypay_custody_controller").await;
    Operator {
        id,
        session: session_as(pool, login),
    }
}

async fn admin_role(pool: &PgPool, code: &str, permissions: &[&str]) -> Uuid {
    let role: Uuid = sqlx::query_scalar(
        "INSERT INTO audit.admin_roles(role_code, description) VALUES ($1, 'fixture') RETURNING id",
    )
    .bind(code)
    .fetch_one(pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO audit.role_permissions(role_id, permission_id)
         SELECT $1, id FROM audit.admin_permissions WHERE permission_code = ANY ($2)",
    )
    .bind(role)
    .bind(
        permissions
            .iter()
            .map(|p| (*p).to_owned())
            .collect::<Vec<_>>(),
    )
    .execute(pool)
    .await
    .unwrap();
    role
}

async fn setup(pool: PgPool) -> World {
    for script in SCRIPTS {
        sqlx::raw_sql(script).execute(&pool).await.unwrap();
    }
    let root: Uuid = scalar(
        &pool,
        "INSERT INTO custody.root_keys(protector, key_reference, approval_reference)
         VALUES ('TEST_ONLY_SOFTWARE', 'root-1', 'TEST-FIXTURE') RETURNING id",
    )
    .await;
    let usdc: Uuid = scalar(&pool, "SELECT id FROM wallets.assets WHERE symbol = 'USDC'").await;
    // The ledger's release gate a reserved withdrawal needs (Phase 5).
    sqlx::query(
        "INSERT INTO ledger.capability_activations(capability, asset_id, approval_reference, max_operation_minor)
         VALUES ('CUSTOMER_RESERVATION', $1, 'TEST-FIXTURE', 1000000000000)",
    )
    .bind(usdc)
    .execute(&pool)
    .await
    .unwrap();
    let provider: Uuid = scalar(
        &pool,
        "INSERT INTO integrations.providers(provider_code, provider_name, provider_type, enabled, lifecycle_status)
         VALUES ('CUSTODY_FIXTURE', 'Provider fixture', 'TEST', true, 'APPROVED') RETURNING id",
    )
    .await;
    let solana = network(
        &pool,
        usdc,
        "sol-custody",
        "SOLANA",
        "11111111111111111111111111111111",
        &solana_key().address,
    )
    .await;
    let evm = network(
        &pool,
        usdc,
        "evm-custody",
        "EVM",
        "31337",
        "0x5555555555555555555555555555555555555555",
    )
    .await;
    let operations = admin_role(
        &pool,
        "CUSTODY_OPERATIONS",
        &["CUSTODY_PROTECT", "CUSTODY_REQUEST", "CUSTODY_APPROVE"],
    )
    .await;
    let protection = admin_role(
        &pool,
        "CUSTODY_PROTECTION",
        &["CUSTODY_PROTECT", "CUSTODY_REQUEST"],
    )
    .await;
    let maker = operator(&pool, MAKER, operations).await;
    let checker = operator(&pool, CHECKER, operations).await;
    let guard = operator(&pool, GUARD, protection).await;
    let signer = acting_as(&pool, "deypay_custody_signer");
    World {
        vault: Vault::new(
            signer.clone(),
            TestSoftwareProtector::generate(&["root-1", "root-2"]),
        ),
        signer,
        pool,
        usdc,
        provider,
        root,
        solana,
        evm,
        maker,
        checker,
        guard,
    }
}

impl World {
    /// A KYC-approved customer with initialized wallets.
    async fn customer(&self, email: &str) -> Customer {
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
        let wallet: Uuid = sqlx::query_scalar(
            "SELECT id FROM wallets.wallet_profiles WHERE user_id = $1 AND asset_symbol = 'USDC'",
        )
        .bind(id)
        .fetch_one(&self.pool)
        .await
        .unwrap();
        Customer { id, wallet }
    }

    /// A verified, active USDC deposit address of the customer.
    async fn deposit_address(
        &self,
        customer: Customer,
        network: Network,
        address: &str,
        memo: Option<&str>,
    ) {
        let id: Uuid = sqlx::query_scalar(
            "INSERT INTO wallets.wallet_addresses(wallet_profile_id, asset_id, asset_network_id, network_id, provider_id,
                 address, memo_tag, status)
             VALUES ($1, $2, $3, $4, $5, $6, $7, 'PENDING_VERIFICATION') RETURNING id",
        )
        .bind(customer.wallet)
        .bind(self.usdc)
        .bind(network.usdc)
        .bind(network.id)
        .bind(self.provider)
        .bind(address)
        .bind(memo)
        .fetch_one(&self.pool)
        .await
        .unwrap();
        sqlx::query(
            "UPDATE wallets.wallet_addresses SET verification_status = 'VERIFIED', verified_at = now(),
                 evidence_reference = 'TEST-FIXTURE', evidence_sha256 = sha256('fixture'::bytea), status = 'ACTIVE',
                 activated_at = now()
             WHERE id = $1",
        )
        .bind(id)
        .execute(&self.pool)
        .await
        .unwrap();
    }

    async fn import(
        &self,
        customer: Customer,
        network: Network,
        held: &Held,
        reference: &str,
    ) -> Result<ImportOutcome, CustodyError> {
        let key = parse_key(held.format, &held.text).unwrap();
        self.vault
            .import(
                &ImportRequest {
                    customer: CustomerId::new(customer.id),
                    network: NetworkId::new(network.id),
                    family: held.family,
                    address: &held.address,
                    import_reference: reference,
                },
                held.format,
                &key,
            )
            .await
    }

    async fn lifecycle(&self, key: WalletKeyId) -> String {
        sqlx::query_scalar("SELECT lifecycle FROM custody.wallet_keys WHERE id = $1")
            .bind(key.get())
            .fetch_one(&self.pool)
            .await
            .unwrap()
    }

    /// Requests and approves an action with two operators.
    async fn dual(&self, action: &str, target: Uuid) -> String {
        let (approval, digest) = self.maker.request(action, target).await.unwrap();
        self.checker.decide(approval, true, &digest).await.unwrap()
    }

    /// A customer whose Solana deposit address key is imported and activated.
    async fn signing_customer(&self, email: &str) -> (Customer, Held, WalletKeyId) {
        let customer = self.customer(email).await;
        let held = solana_key();
        self.deposit_address(customer, self.solana, &held.address, None)
            .await;
        let imported = self
            .import(customer, self.solana, &held, &format!("import-{email}"))
            .await
            .unwrap();
        assert_eq!(
            self.dual("ACTIVATE_KEY", imported.wallet_key.get()).await,
            "EXECUTED"
        );
        (customer, held, imported.wallet_key)
    }

    /// The administrator's custody signing activation for the token.
    async fn activate(&self, network: Network, ceiling: &str) {
        sqlx::query(
            "INSERT INTO custody.signing_activations(asset_network_id, operation_type, approval_reference,
                 max_operation_minor)
             VALUES ($1, 'WITHDRAWAL', 'TEST-FIXTURE', $2::numeric)",
        )
        .bind(network.usdc)
        .bind(ceiling)
        .execute(&self.pool)
        .await
        .unwrap();
    }

    /// A reserved withdrawal and the customer's proof, consumed accepting it
    /// and bound to exactly these terms (what the withdrawal workflow will do).
    async fn withdrawal(
        &self,
        customer: Customer,
        recipient: &str,
        amount: &str,
        proof_seconds: f64,
    ) -> (Uuid, Uuid) {
        let session: Uuid = sqlx::query_scalar(
            "INSERT INTO identity.sessions(user_id, token_hash, expires_at, absolute_expires_at)
             VALUES ($1, gen_random_uuid()::text, now() + interval '1 hour', now() + interval '12 hours') RETURNING id",
        )
        .bind(customer.id)
        .fetch_one(&self.pool)
        .await
        .unwrap();
        let transaction: Uuid = sqlx::query_scalar(
            "INSERT INTO payments.transactions(public_reference, user_id, transaction_type, status, source_asset_id,
                 source_amount_minor)
             VALUES ('WD-' || gen_random_uuid(), $1, 'WITHDRAWAL', 'RESERVED', $2, $3::numeric) RETURNING id",
        )
        .bind(customer.id)
        .bind(self.usdc)
        .bind(amount)
        .fetch_one(&self.pool)
        .await
        .unwrap();
        let digest: String = sqlx::query_scalar(
            "SELECT custody.signing_binding('WITHDRAWAL', $1, $2, $3, $4, $5::numeric, 0)",
        )
        .bind(customer.id)
        .bind(customer.wallet)
        .bind(self.solana.usdc)
        .bind(recipient)
        .bind(amount)
        .fetch_one(&self.pool)
        .await
        .unwrap();
        let challenge: Uuid = sqlx::query_scalar(
            "INSERT INTO identity.verification_challenges(user_id, challenge_type, code_hash, session_id, operation_type,
                 binding_version, binding_digest, expires_at, consumed_at)
             VALUES ($1, 'TRANSACTION_CONFIRMATION', 'none:explicit-confirmation', $2, 'WITHDRAWAL', 1, $3,
                 now() + interval '5 minutes', now()) RETURNING id",
        )
        .bind(customer.id)
        .bind(session)
        .bind(&digest)
        .fetch_one(&self.pool)
        .await
        .unwrap();
        let proof: Uuid = sqlx::query_scalar(
            "INSERT INTO identity.transaction_proofs(user_id, challenge_id, proof_hash, expires_at, challenge_completed_at,
                 consumed_at, accepted_transaction_id)
             SELECT $1, c.id, gen_random_uuid()::text, now() + make_interval(secs => $3), c.consumed_at, now(), $4
             FROM identity.verification_challenges c WHERE c.id = $2 RETURNING id",
        )
        .bind(customer.id)
        .bind(challenge)
        .bind(proof_seconds)
        .bind(transaction)
        .fetch_one(&self.pool)
        .await
        .unwrap();
        (transaction, proof)
    }

    async fn authorize(
        &self,
        customer: Customer,
        withdrawal: (Uuid, Uuid),
        recipient: &str,
        amount: &str,
    ) -> Result<(SigningAuthorizationId, String, bool), String> {
        sqlx::query_as::<_, (Uuid, String, bool)>(
            "SELECT authorization_id, authorization_status, replayed
             FROM custody.authorize_signing($1, $2, 'WITHDRAWAL', $3, $4, $5, $6, $7::numeric, 0)",
        )
        .bind(withdrawal.0)
        .bind(withdrawal.1)
        .bind(customer.id)
        .bind(customer.wallet)
        .bind(self.solana.usdc)
        .bind(recipient)
        .bind(amount)
        .fetch_one(&self.pool)
        .await
        .map(|(id, status, replayed)| (SigningAuthorizationId::new(id), status, replayed))
        .map_err(code)
    }

    /// A signing authorization for a fresh withdrawal of AMOUNT.
    async fn authorized(&self, customer: Customer) -> SigningAuthorizationId {
        let recipient = solana_key().address;
        let withdrawal = self.withdrawal(customer, &recipient, AMOUNT, 300.0).await;
        self.authorize(customer, withdrawal, &recipient, AMOUNT)
            .await
            .unwrap()
            .0
    }

    async fn status(&self, authorization: SigningAuthorizationId) -> String {
        sqlx::query_scalar("SELECT status FROM custody.signing_authorizations WHERE id = $1")
            .bind(authorization.get())
            .fetch_one(&self.pool)
            .await
            .unwrap()
    }

    async fn sign(&self, authorization: SigningAuthorizationId) -> SigningOutcome {
        self.vault.sign(authorization, &SIGNER).await.unwrap()
    }

    async fn jobs(&self) -> Vec<JobOutcome> {
        let mut outcomes = Vec::new();
        while let Some(outcome) = self.vault.run_job().await.unwrap() {
            outcomes.push(outcome);
        }
        outcomes
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn custody_is_unreachable_except_through_each_roles_own_functions(pool: PgPool) {
    let world = setup(pool).await;
    // Rerunning the ledger and wallet scripts after the custody grants keeps
    // their allowlists exact.
    for script in [
        LEDGER_GRANTS,
        WALLET_GRANTS,
        PAYMENTS_GRANTS,
        CUSTODY_GRANTS,
    ] {
        sqlx::raw_sql(script).execute(&world.pool).await.unwrap();
    }
    let api_exists: bool = scalar(
        &world.pool,
        "SELECT EXISTS (SELECT FROM pg_roles WHERE rolname = 'deypay_app')",
    )
    .await;
    let mut roles = vec!["deypay_custody_signer", "deypay_custody_controller"];
    if api_exists {
        roles.push("deypay_app");
        let reachable: bool = scalar(
            &world.pool,
            "SELECT has_schema_privilege('deypay_app', 'custody', 'USAGE')",
        )
        .await;
        assert!(
            !reachable,
            "the customer API must not reach the custody schema"
        );
    }
    let key = Uuid::nil();
    for role in roles {
        for sql in [
            "SELECT * FROM custody.wallet_keys".to_owned(),
            "SELECT * FROM custody.root_keys".to_owned(),
            "SELECT * FROM custody.signing_authorizations".to_owned(),
            format!("UPDATE custody.wallet_keys SET lifecycle = 'ACTIVE' WHERE id = '{key}'"),
            "INSERT INTO custody.root_keys(protector, key_reference, approval_reference) VALUES ('X_KMS', 'r', 'a')"
                .to_owned(),
            "INSERT INTO custody.signing_activations(asset_network_id, operation_type, approval_reference,
                 max_operation_minor) VALUES (gen_random_uuid(), 'WITHDRAWAL', 'a', 1)"
                .to_owned(),
            format!(
                "SELECT * FROM custody.authorize_signing('{key}', '{key}', 'WITHDRAWAL', '{key}', '{key}', '{key}', 'x', 1, 0)"
            ),
            "SELECT custody.quarantine_after_restore('restore')".to_owned(),
            // Only custody functions may lock a withdrawal and its proof.
            format!("SELECT * FROM payments.lock_execution_authorization('{key}', '{key}')"),
        ] {
            assert_eq!(sqlstate(&world.pool, role, &sql).await.as_deref(), Some("42501"), "{role}: {sql}");
        }
    }
    // The signer cannot act as an operator, nor an operator as the signer.
    for sql in [
        "SELECT custody.place_freeze('GLOBAL', NULL, 'x', gen_random_uuid())",
        "SELECT * FROM custody.request_approval('ACTIVATE_KEY', gen_random_uuid(), 'x', 60, gen_random_uuid())",
    ] {
        assert_eq!(
            sqlstate(&world.pool, "deypay_custody_signer", sql)
                .await
                .as_deref(),
            Some("42501"),
            "{sql}"
        );
    }
    for sql in [
        "SELECT * FROM custody.begin_signing(gen_random_uuid())",
        "SELECT * FROM custody.claim_custody_job()",
        "SELECT * FROM custody.active_root_key()",
    ] {
        assert_eq!(
            sqlstate(&world.pool, "deypay_custody_controller", sql)
                .await
                .as_deref(),
            Some("42501"),
            "{sql}"
        );
    }
    // Key material is released only for work claimed in the same transaction.
    for sql in [
        "SELECT * FROM custody.signing_material(gen_random_uuid())",
        "SELECT * FROM custody.job_key_envelope(gen_random_uuid())",
        "SELECT custody.record_signature(gen_random_uuid(), '\\x01')",
    ] {
        assert_eq!(
            sqlstate(&world.pool, "deypay_custody_signer", sql)
                .await
                .as_deref(),
            Some("CU010"),
            "{sql}"
        );
    }
    // No column can hold a plaintext key.
    let columns: Vec<String> = sqlx::query_scalar(
        "SELECT column_name::text FROM information_schema.columns
         WHERE table_schema = 'custody' AND table_name = 'wallet_keys' ORDER BY ordinal_position",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        columns,
        [
            "id",
            "customer_id",
            "network_id",
            "provider_id",
            "address",
            "algorithm",
            "import_reference",
            "lifecycle",
            "cipher",
            "encryption_version",
            "nonce",
            "ciphertext",
            "wrapped_dek",
            "root_key_id",
            "created_at",
            "imported_at",
            "lifecycle_changed_at",
            "updated_at"
        ]
    );
    assert_eq!(verify_signer_login(&world.signer).await, Ok(()));
    assert!(
        verify_signer_login(&world.pool).await.is_err(),
        "a superuser is not a signer login"
    );
    assert!(
        verify_signer_login(&world.maker.session).await.is_err(),
        "an operator is not a signer login"
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn imports_seal_only_keys_controlling_the_customers_own_address(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@custody.test").await;
    let bob = world.customer("bob@custody.test").await;
    let solana = solana_key();
    let evm = evm_key();
    let bobs = solana_key();
    world
        .deposit_address(alice, world.solana, &solana.address, None)
        .await;
    world
        .deposit_address(alice, world.evm, &evm.address, None)
        .await;
    world
        .deposit_address(bob, world.solana, &bobs.address, None)
        .await;

    // A key that does not control the address is refused before anything is written.
    let wrong = Held {
        address: solana.address.clone(),
        ..solana_key()
    };
    assert!(matches!(
        world
            .import(alice, world.solana, &wrong, "import-wrong")
            .await,
        Err(CustodyError::Key(keys::KeyError::AddressMismatch))
    ));
    // A key for another family is never assumed to serve this network.
    let cross = Held {
        family: ChainFamily::Solana,
        ..evm_key()
    };
    assert!(matches!(
        world
            .import(alice, world.solana, &cross, "import-cross")
            .await,
        Err(CustodyError::Key(keys::KeyError::Algorithm))
    ));
    // Claiming the wrong family for a network is refused by the database.
    assert!(matches!(
        world.import(alice, world.solana, &evm, "import-claimed").await,
        Err(CustodyError::Refused(code)) if code == "CU001"
    ));
    // Bob's address, or an address that is nobody's deposit address, is refused.
    assert!(matches!(
        world.import(alice, world.solana, &bobs, "import-bobs").await,
        Err(CustodyError::Refused(code)) if code == "CU005"
    ));
    let stranger = solana_key();
    assert!(matches!(
        world.import(alice, world.solana, &stranger, "import-stranger").await,
        Err(CustodyError::Refused(code)) if code == "CU005"
    ));
    assert_eq!(
        scalar::<i64>(&world.pool, "SELECT count(*) FROM custody.wallet_keys").await,
        0
    );

    let imported = world
        .import(alice, world.solana, &solana, "import-alice-sol")
        .await
        .unwrap();
    assert_eq!(
        imported.lifecycle,
        KeyLifecycle::ImportedEncrypted,
        "an import never activates"
    );
    assert!(!imported.replayed);
    let evm_imported = world
        .import(alice, world.evm, &evm, "import-alice-evm")
        .await
        .unwrap();
    assert_eq!(evm_imported.lifecycle, KeyLifecycle::ImportedEncrypted);

    // Only an AES-256-GCM envelope (96-bit nonce, 128-bit tag) is stored,
    // never the key.
    let (cipher, version, nonce, ciphertext, wrapped, root): (
        String,
        i32,
        Vec<u8>,
        Vec<u8>,
        Vec<u8>,
        Uuid,
    ) = sqlx::query_as(
        "SELECT cipher, encryption_version, nonce, ciphertext, wrapped_dek, root_key_id
             FROM custody.wallet_keys WHERE id = $1",
    )
    .bind(imported.wallet_key.get())
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        (cipher.as_str(), version, nonce.len(), ciphertext.len()),
        ("AES256GCM", 1, 12, 48)
    );
    assert_eq!(root, world.root);
    let keypair = bs58::decode(&solana.text).into_vec().unwrap();
    let seed = &keypair[..32];
    for stored in [&ciphertext, &wrapped] {
        assert!(
            !stored.windows(32).any(|window| window == seed),
            "no stored bytes contain the seed"
        );
    }
    let history: Vec<(Option<String>, String, String)> = sqlx::query_as(
        "SELECT from_lifecycle, to_lifecycle, actor_type FROM custody.key_transitions
         WHERE wallet_key_id = $1 ORDER BY created_at, to_lifecycle DESC",
    )
    .bind(imported.wallet_key.get())
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        history,
        [
            (
                None,
                "PENDING_IMPORT".to_owned(),
                "CUSTODY_SIGNER".to_owned()
            ),
            (
                Some("PENDING_IMPORT".to_owned()),
                "IMPORTED_ENCRYPTED".to_owned(),
                "CUSTODY_SIGNER".to_owned()
            ),
        ]
    );

    // Replays change nothing; conflicting references are refused.
    let replay = world
        .import(alice, world.solana, &solana, "import-alice-sol")
        .await
        .unwrap();
    assert_eq!(
        (replay.wallet_key, replay.replayed),
        (imported.wallet_key, true)
    );
    let unchanged: Vec<u8> =
        sqlx::query_scalar("SELECT ciphertext FROM custody.wallet_keys WHERE id = $1")
            .bind(imported.wallet_key.get())
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(unchanged, ciphertext);
    assert!(matches!(
        world.import(alice, world.solana, &solana, "another-reference").await,
        Err(CustodyError::Refused(code)) if code == "CU004"
    ));
    // One current address per wallet and token: another customer's address
    // reusing an import reference is a conflict too.
    let erin = world.customer("erin@custody.test").await;
    let erins = solana_key();
    world
        .deposit_address(erin, world.solana, &erins.address, None)
        .await;
    assert!(matches!(
        world.import(erin, world.solana, &erins, "import-alice-sol").await,
        Err(CustodyError::Refused(code)) if code == "CU004"
    ));

    // A shared (memo) address never gets a customer key.
    let carol = world.customer("carol@custody.test").await;
    let shared = solana_key();
    world
        .deposit_address(carol, world.solana, &shared.address, Some("memo-1"))
        .await;
    assert!(matches!(
        world.import(carol, world.solana, &shared, "import-shared").await,
        Err(CustodyError::Refused(code)) if code == "CU005"
    ));

    // A protector outage leaves the import pending; the same import resumes.
    let dave = world.customer("dave@custody.test").await;
    let daves = solana_key();
    world
        .deposit_address(dave, world.solana, &daves.address, None)
        .await;
    world.vault.protector().set_available(false);
    assert!(matches!(
        world
            .import(dave, world.solana, &daves, "import-dave")
            .await,
        Err(CustodyError::Protector(ProtectorError::Unavailable))
    ));
    let pending: String = sqlx::query_scalar(
        "SELECT lifecycle FROM custody.wallet_keys WHERE import_reference = 'import-dave'",
    )
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(pending, "PENDING_IMPORT");
    world.vault.protector().set_available(true);
    let resumed = world
        .import(dave, world.solana, &daves, "import-dave")
        .await
        .unwrap();
    assert_eq!(
        (resumed.lifecycle, resumed.replayed),
        (KeyLifecycle::ImportedEncrypted, true)
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn the_database_guards_the_vault_and_its_history(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@custody.test").await;
    let held = solana_key();
    world
        .deposit_address(alice, world.solana, &held.address, None)
        .await;
    let imported = world
        .import(alice, world.solana, &held, "import-alice")
        .await
        .unwrap();
    let key = imported.wallet_key.get();
    let bob = world.customer("bob@custody.test").await;
    let pending = solana_key();
    world
        .deposit_address(bob, world.solana, &pending.address, None)
        .await;
    let pending_key: Uuid = sqlx::query_scalar(
        "SELECT wallet_key_id FROM custody.begin_key_import($1, $2, $3, 'ED25519', 'pending-import')",
    )
    .bind(bob.id)
    .bind(world.solana.id)
    .bind(&pending.address)
    .fetch_one(&world.signer)
    .await
    .unwrap();
    let root = world.root;
    for (sql, expected) in [
        (format!("UPDATE custody.wallet_keys SET lifecycle = 'ACTIVE' WHERE id = '{pending_key}'"), "CU003"),
        (format!("UPDATE custody.wallet_keys SET address = 'x{}' WHERE id = '{key}'", &held.address[1..]), "55000"),
        (format!("UPDATE custody.wallet_keys SET customer_id = gen_random_uuid() WHERE id = '{key}'"), "55000"),
        (format!("UPDATE custody.wallet_keys SET wrapped_dek = '\\x00{}' WHERE id = '{key}'", "00".repeat(40)), "CU003"),
        (format!("UPDATE custody.wallet_keys SET cipher = NULL, encryption_version = NULL, nonce = NULL, ciphertext = NULL,
             wrapped_dek = NULL, root_key_id = NULL, imported_at = NULL WHERE id = '{key}'"), "CU003"),
        ("DELETE FROM custody.wallet_keys".to_owned(), "55000"),
        ("UPDATE custody.key_transitions SET reason = 'rewritten'".to_owned(), "55000"),
        ("DELETE FROM custody.key_transitions".to_owned(), "55000"),
        ("INSERT INTO custody.root_keys(protector, key_reference, approval_reference)
          VALUES ('TEST_ONLY_SOFTWARE', 'root-2', 'x')".to_owned(), "23505"),
        ("INSERT INTO custody.root_keys(protector, key_reference, status, approval_reference)
          VALUES ('TEST_ONLY_SOFTWARE', 'root-3', 'DECRYPT_ONLY', 'x')".to_owned(), "CU006"),
        (format!("UPDATE custody.root_keys SET status = 'RETIRED' WHERE id = '{root}'"), "CU006"),
        (format!("UPDATE custody.root_keys SET key_reference = 'moved' WHERE id = '{root}'"), "55000"),
        ("DELETE FROM custody.root_keys".to_owned(), "55000"),
        ("DELETE FROM custody.signing_control".to_owned(), "55000"),
        ("INSERT INTO custody.wallet_keys(id, customer_id, network_id, provider_id, address, algorithm, import_reference,
              lifecycle) SELECT gen_random_uuid(), customer_id, network_id, provider_id, 'y' || address, algorithm,
              'direct', 'ACTIVE' FROM custody.wallet_keys LIMIT 1".to_owned(), "CU003"),
    ] {
        assert_eq!(refused(&world.pool, &sql).await.as_deref(), Some(expected), "{sql}");
    }
    // A compromised key never returns, whoever asks.
    assert_eq!(world.dual("MARK_COMPROMISED", key).await, "EXECUTED");
    for next in [
        "ACTIVE",
        "IMPORTED_ENCRYPTED",
        "RECOVERY_REQUIRED",
        "RETIRED",
    ] {
        assert_eq!(
            refused(
                &world.pool,
                &format!("UPDATE custody.wallet_keys SET lifecycle = '{next}' WHERE id = '{key}'")
            )
            .await
            .as_deref(),
            Some("CU003"),
            "{next}"
        );
    }
    assert_eq!(
        world.maker.request("ACTIVATE_KEY", key).await,
        Err("CU003".to_owned())
    );
    // The history records who acted, under which approval.
    let (actor_type, actor, approval): (String, Option<Uuid>, Option<Uuid>) = sqlx::query_as(
        "SELECT actor_type, actor_id, approval_id FROM custody.key_transitions
         WHERE wallet_key_id = $1 AND to_lifecycle = 'COMPROMISED'",
    )
    .bind(key)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        (actor_type.as_str(), actor),
        ("ADMIN", Some(world.checker.id))
    );
    assert!(approval.is_some());
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn dual_control_binds_two_operators_to_the_exact_change(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@custody.test").await;
    let held = solana_key();
    world
        .deposit_address(alice, world.solana, &held.address, None)
        .await;
    let imported = world
        .import(alice, world.solana, &held, "import-alice")
        .await
        .unwrap();
    let key = imported.wallet_key;

    let (approval, digest) = world
        .maker
        .request("ACTIVATE_KEY", key.get())
        .await
        .unwrap();
    assert_eq!(
        world.maker.request("ACTIVATE_KEY", key.get()).await,
        Err("CU009".to_owned())
    );
    let listed: Vec<(Uuid, String)> =
        sqlx::query_as("SELECT approval_id, parameters_digest FROM custody.open_approvals($1)")
            .bind(world.checker.id)
            .fetch_all(&world.checker.session)
            .await
            .unwrap();
    assert_eq!(listed, [(approval, digest.clone())]);
    // Nobody approves their own request, without the permission, as someone
    // else, or for parameters other than those requested.
    assert_eq!(
        world.maker.decide(approval, true, &digest).await,
        Err("CU009".to_owned())
    );
    assert_eq!(
        world.guard.decide(approval, true, &digest).await,
        Err("LE013".to_owned())
    );
    let impostor = Operator {
        id: world.checker.id,
        session: world.maker.session.clone(),
    };
    assert_eq!(
        impostor.decide(approval, true, &digest).await,
        Err("LE016".to_owned())
    );
    assert_eq!(
        world.checker.decide(approval, true, &"0".repeat(64)).await,
        Err("CU009".to_owned())
    );
    assert_eq!(world.lifecycle(key).await, "IMPORTED_ENCRYPTED");
    assert_eq!(
        world
            .checker
            .decide(approval, true, &digest)
            .await
            .as_deref(),
        Ok("EXECUTED")
    );
    assert_eq!(world.lifecycle(key).await, "ACTIVE");
    assert_eq!(
        world.checker.decide(approval, true, &digest).await,
        Err("CU009".to_owned())
    );

    // One operator stops signing at once; resuming needs two.
    assert_eq!(
        world.guard.suspend(key).await.as_deref(),
        Ok("SIGNING_SUSPENDED")
    );
    assert_eq!(
        world.guard.suspend(key).await.as_deref(),
        Ok("SIGNING_SUSPENDED")
    );
    assert_eq!(world.dual("RESUME_KEY", key.get()).await, "EXECUTED");
    assert_eq!(world.lifecycle(key).await, "ACTIVE");

    // A request whose target changed before the decision is refused.
    let (retire, retire_digest) = world.maker.request("RETIRE_KEY", key.get()).await.unwrap();
    world.guard.suspend(key).await.unwrap();
    assert_eq!(
        world.checker.decide(retire, true, &retire_digest).await,
        Err("CU009".to_owned())
    );
    assert_eq!(world.checker.revoke(retire).await.as_deref(), Ok("REVOKED"));

    // Requests expire; a requester may withdraw their own; an operator
    // without approval rights may not withdraw someone else's.
    let digest_now: String = sqlx::query_scalar(
        "SELECT custody.approval_digest('RESUME_KEY', $1, custody.approval_target('RESUME_KEY', $1))",
    )
    .bind(key.get())
    .fetch_one(&world.pool)
    .await
    .unwrap();
    let expired: Uuid = sqlx::query_scalar(
        "INSERT INTO custody.approvals(action, target_id, parameters, parameters_digest, reason, requested_by,
             requested_at, expires_at)
         VALUES ('RESUME_KEY', $1, custody.approval_target('RESUME_KEY', $1), $2, 'old request', $3,
             now() - interval '2 hours', now() - interval '1 hour') RETURNING id",
    )
    .bind(key.get())
    .bind(&digest_now)
    .bind(world.maker.id)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        world
            .checker
            .decide(expired, true, &digest_now)
            .await
            .as_deref(),
        Ok("EXPIRED")
    );
    assert_eq!(world.lifecycle(key).await, "SIGNING_SUSPENDED");
    let (mine, _) = world.maker.request("RESUME_KEY", key.get()).await.unwrap();
    assert_eq!(world.guard.revoke(mine).await, Err("CU009".to_owned()));
    assert_eq!(world.maker.revoke(mine).await.as_deref(), Ok("REVOKED"));
    let (rejected, rejected_digest) = world.guard.request("RESUME_KEY", key.get()).await.unwrap();
    assert_eq!(
        world
            .checker
            .decide(rejected, false, &rejected_digest)
            .await
            .as_deref(),
        Ok("REJECTED")
    );
    assert_eq!(world.lifecycle(key).await, "SIGNING_SUSPENDED");

    let audited: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM audit.audit_events WHERE resource_type IN ('custody.approval', 'custody.wallet_key')
             AND actor_type = 'ADMIN'",
    )
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert!(audited >= 8, "{audited}");
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn signing_needs_a_bound_customer_authorization_and_consumes_it_once(pool: PgPool) {
    let world = setup(pool).await;
    let (alice, held, key) = world.signing_customer("alice@custody.test").await;
    let recipient = solana_key().address;
    let withdrawal = world.withdrawal(alice, &recipient, AMOUNT, 300.0).await;

    // The customer's proof must be consumed accepting exactly these terms.
    assert_eq!(
        world
            .authorize(alice, withdrawal, &recipient, "2500001")
            .await,
        Err("CU007".to_owned())
    );
    assert_eq!(
        world
            .authorize(alice, withdrawal, &solana_key().address, AMOUNT)
            .await,
        Err("CU007".to_owned())
    );
    let bob = world.customer("bob@custody.test").await;
    assert_eq!(
        world.authorize(bob, withdrawal, &recipient, AMOUNT).await,
        Err("CU007".to_owned())
    );
    assert_eq!(
        world
            .authorize(
                alice,
                withdrawal,
                "0x5555555555555555555555555555555555555555",
                AMOUNT
            )
            .await,
        Err("CU007".to_owned())
    );
    let (authorization, status, replayed) = world
        .authorize(alice, withdrawal, &recipient, AMOUNT)
        .await
        .unwrap();
    assert_eq!((status.as_str(), replayed), ("AUTHORIZED", false));
    assert_eq!(
        world.authorize(alice, withdrawal, &recipient, AMOUNT).await,
        Ok((authorization, "AUTHORIZED".to_owned(), true))
    );

    // No activation yet: signing waits.
    assert!(
        matches!(world.sign(authorization).await, SigningOutcome::Deferred(reason) if reason.contains("not activated"))
    );
    world.activate(world.solana, "100000000").await;

    // Two signers race for the same authorization: exactly one signs.
    let (first, second) = tokio::join!(
        world.vault.sign(authorization, &SIGNER),
        world.vault.sign(authorization, &SIGNER)
    );
    let outcomes = [first.unwrap(), second.unwrap()];
    assert_eq!(
        outcomes
            .iter()
            .filter(|outcome| matches!(outcome, SigningOutcome::Signed { .. }))
            .count(),
        1,
        "{outcomes:?}"
    );
    assert!(
        outcomes
            .iter()
            .any(|outcome| matches!(outcome, SigningOutcome::Unavailable(_)))
    );
    assert_eq!(world.status(authorization).await, "SIGNED");
    assert!(
        matches!(world.sign(authorization).await, SigningOutcome::Unavailable(reason) if reason == "already signed")
    );

    // The recorded payload is the customer key's signature over the binding.
    let (payload, digest, sha): (Vec<u8>, String, Vec<u8>) = sqlx::query_as(
        "SELECT signed_payload, binding_digest, signed_payload_sha256 FROM custody.signing_authorizations WHERE id = $1",
    )
    .bind(authorization.get())
    .fetch_one(&world.pool)
    .await
    .unwrap();
    let public: [u8; 32] = bs58::decode(&held.address)
        .into_vec()
        .unwrap()
        .try_into()
        .unwrap();
    let signature = Signature::from_slice(&payload).unwrap();
    assert!(
        VerifyingKey::from_bytes(&public)
            .unwrap()
            .verify(digest.as_bytes(), &signature)
            .is_ok()
    );
    assert_eq!(sha.len(), 32);

    // Revoked customer proof, a withdrawal that moved on, an amount above the
    // ceiling: refused and recorded. A restricted customer: deferred.
    let revoked = world.authorized(alice).await;
    sqlx::query(
        "UPDATE identity.transaction_proofs SET revoked_at = now()
         WHERE id = (SELECT customer_proof_id FROM custody.signing_authorizations WHERE id = $1)",
    )
    .bind(revoked.get())
    .execute(&world.pool)
    .await
    .unwrap();
    assert!(
        matches!(world.sign(revoked).await, SigningOutcome::Refused(reason) if reason.contains("revoked"))
    );
    assert_eq!(world.status(revoked).await, "REFUSED");
    let moved = world.authorized(alice).await;
    sqlx::query(
        "UPDATE payments.transactions SET status = 'FAILED'
         WHERE id = (SELECT transaction_id FROM custody.signing_authorizations WHERE id = $1)",
    )
    .bind(moved.get())
    .execute(&world.pool)
    .await
    .unwrap();
    assert!(matches!(
        world.sign(moved).await,
        SigningOutcome::Refused(_)
    ));
    let large_recipient = solana_key().address;
    let large = world
        .withdrawal(alice, &large_recipient, "100000001", 300.0)
        .await;
    let (large, _, _) = world
        .authorize(alice, large, &large_recipient, "100000001")
        .await
        .unwrap();
    assert!(
        matches!(world.sign(large).await, SigningOutcome::Refused(reason) if reason.contains("ceiling"))
    );
    let restricted = world.authorized(alice).await;
    sqlx::query(
        "INSERT INTO compliance.account_restrictions(user_id, restriction_type, reason_code, active)
         VALUES ($1, 'WITHDRAWAL_BLOCK', 'FIXTURE', true)",
    )
    .bind(alice.id)
    .execute(&world.pool)
    .await
    .unwrap();
    assert!(
        matches!(world.sign(restricted).await, SigningOutcome::Deferred(reason) if reason.contains("ACCOUNT_RESTRICTED"))
    );
    assert_eq!(world.status(restricted).await, "AUTHORIZED");
    sqlx::query("UPDATE compliance.account_restrictions SET active = false, lifted_at = now() WHERE user_id = $1")
        .bind(alice.id)
        .execute(&world.pool)
        .await
        .unwrap();
    assert!(matches!(
        world.sign(restricted).await,
        SigningOutcome::Signed { .. }
    ));

    // An operator revocation ends an authorization; a suspended key waits; a
    // retired key's open authorizations are revoked with it.
    let cancelled = world.authorized(alice).await;
    assert_eq!(
        world.guard.revoke_authorization(cancelled).await.as_deref(),
        Ok("REVOKED")
    );
    assert!(
        matches!(world.sign(cancelled).await, SigningOutcome::Unavailable(reason) if reason == "already revoked")
    );
    let waiting = world.authorized(alice).await;
    world.guard.suspend(key).await.unwrap();
    assert!(
        matches!(world.sign(waiting).await, SigningOutcome::Deferred(reason) if reason.contains("not active"))
    );
    assert_eq!(world.dual("RETIRE_KEY", key.get()).await, "EXECUTED");
    assert_eq!(world.status(waiting).await, "REVOKED");
    assert_eq!(
        world
            .authorize(
                alice,
                world.withdrawal(alice, &recipient, AMOUNT, 300.0).await,
                &recipient,
                AMOUNT
            )
            .await,
        Err("CU005".to_owned())
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn expired_authorizations_are_closed_never_signed(pool: PgPool) {
    let world = setup(pool).await;
    let (alice, _, _) = world.signing_customer("alice@custody.test").await;
    world.activate(world.solana, "100000000").await;
    let recipient = solana_key().address;
    let withdrawal = world.withdrawal(alice, &recipient, AMOUNT, 1.5).await;
    let (authorization, _, _) = world
        .authorize(alice, withdrawal, &recipient, AMOUNT)
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(2000)).await;
    assert_eq!(world.sign(authorization).await, SigningOutcome::Expired);
    assert_eq!(world.status(authorization).await, "EXPIRED");
    assert_eq!(
        world
            .authorize(alice, withdrawal, &recipient, AMOUNT)
            .await
            .unwrap()
            .1,
        "EXPIRED"
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn freezes_serialize_with_signing_and_lift_only_with_two_operators(pool: PgPool) {
    let world = setup(pool).await;
    let (alice, _, key) = world.signing_customer("alice@custody.test").await;
    world.activate(world.solana, "100000000").await;

    // A freeze waits for a signing decision in flight and binds every later one.
    let in_flight = world.authorized(alice).await;
    let mut signing = world.signer.begin().await.unwrap();
    let decision: String = sqlx::query_scalar("SELECT decision FROM custody.begin_signing($1)")
        .bind(in_flight.get())
        .fetch_one(&mut *signing)
        .await
        .unwrap();
    assert_eq!(decision, "SIGN");
    let session = world.guard.session.clone();
    let guard = world.guard.id;
    let freeze = tokio::spawn(async move {
        sqlx::query_scalar::<_, Uuid>("SELECT custody.place_freeze('GLOBAL', NULL, 'incident', $1)")
            .bind(guard)
            .fetch_one(&session)
            .await
    });
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(
        !freeze.is_finished(),
        "a freeze waits for the signing decision in flight"
    );
    sqlx::query("SELECT custody.record_signature($1, $2)")
        .bind(in_flight.get())
        .bind(&b"payload"[..])
        .execute(&mut *signing)
        .await
        .unwrap();
    signing.commit().await.unwrap();
    let global = freeze.await.unwrap().unwrap();
    assert_eq!(world.status(in_flight).await, "SIGNED");
    let blocked = world.authorized(alice).await;
    assert!(
        matches!(world.sign(blocked).await, SigningOutcome::Deferred(reason) if reason == "signing is frozen")
    );
    assert_eq!(
        world.guard.freeze("GLOBAL", None).await,
        Ok(global),
        "freezes are idempotent"
    );

    // Lifting needs two operators; the protector-only operator cannot approve.
    let (lift, digest) = world.guard.request("LIFT_FREEZE", global).await.unwrap();
    assert_eq!(
        world.guard.decide(lift, true, &digest).await,
        Err("LE013".to_owned())
    );
    assert!(matches!(
        world.sign(blocked).await,
        SigningOutcome::Deferred(_)
    ));
    assert_eq!(
        world.checker.decide(lift, true, &digest).await.as_deref(),
        Ok("EXECUTED")
    );
    assert!(matches!(
        world.sign(blocked).await,
        SigningOutcome::Signed { .. }
    ));

    // Every scope blocks exactly what it covers.
    for (scope, target) in [
        ("CUSTOMER", alice.id),
        ("WALLET_KEY", key.get()),
        ("NETWORK", world.solana.id),
        ("ASSET_NETWORK", world.solana.usdc),
    ] {
        let freeze = world.guard.freeze(scope, Some(target)).await.unwrap();
        let held = world.authorized(alice).await;
        assert!(
            matches!(world.sign(held).await, SigningOutcome::Deferred(reason) if reason == "signing is frozen"),
            "{scope}"
        );
        assert_eq!(
            world.dual("LIFT_FREEZE", freeze).await,
            "EXECUTED",
            "{scope}"
        );
        assert!(
            matches!(world.sign(held).await, SigningOutcome::Signed { .. }),
            "{scope}"
        );
    }
    let unrelated = world
        .guard
        .freeze("NETWORK", Some(world.evm.id))
        .await
        .unwrap();
    let free = world.authorized(alice).await;
    assert!(matches!(
        world.sign(free).await,
        SigningOutcome::Signed { .. }
    ));
    assert_eq!(
        refused(
            &world.pool,
            &format!("UPDATE custody.freezes SET lifted_at = now() WHERE id = '{unrelated}'")
        )
        .await
        .as_deref(),
        Some("23514"),
        "a lift needs its approval"
    );
    assert_eq!(
        world.guard.freeze("NETWORK", None).await,
        Err("CU001".to_owned())
    );
    assert_eq!(
        world.guard.freeze("CUSTOMER", Some(Uuid::nil())).await,
        Err("CU002".to_owned())
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn custody_jobs_rotate_data_keys_rewrap_root_keys_and_verify_recovery(pool: PgPool) {
    let world = setup(pool).await;
    let (alice, _, key) = world.signing_customer("alice@custody.test").await;
    world.activate(world.solana, "100000000").await;
    let bob = world.customer("bob@custody.test").await;
    let evm = evm_key();
    world
        .deposit_address(bob, world.evm, &evm.address, None)
        .await;
    let evm_key = world
        .import(bob, world.evm, &evm, "import-bob-evm")
        .await
        .unwrap()
        .wallet_key;

    // Data-key rotation: approved by two operators, carried out by the signer.
    let (before_nonce, before_wrapped): (Vec<u8>, Vec<u8>) =
        sqlx::query_as("SELECT nonce, wrapped_dek FROM custody.wallet_keys WHERE id = $1")
            .bind(key.get())
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(world.dual("ROTATE_DATA_KEY", key.get()).await, "APPROVED");
    world.vault.protector().set_available(false);
    assert!(matches!(
        world.vault.run_job().await,
        Err(CustodyError::Protector(ProtectorError::Unavailable))
    ));
    world.vault.protector().set_available(true);
    assert_eq!(
        world.jobs().await,
        [JobOutcome::DataKeyRotated {
            wallet_key: key,
            encryption_version: 2
        }]
    );
    let (version, nonce, wrapped): (i32, Vec<u8>, Vec<u8>) = sqlx::query_as(
        "SELECT encryption_version, nonce, wrapped_dek FROM custody.wallet_keys WHERE id = $1",
    )
    .bind(key.get())
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(version, 2);
    assert_ne!((nonce, wrapped), (before_nonce, before_wrapped));
    let after_rotation = world.authorized(alice).await;
    assert!(matches!(
        world.sign(after_rotation).await,
        SigningOutcome::Signed { .. }
    ));

    // Root-key rotation: the administrator registers the new root key; two
    // operators approve the rewrap; the old root key retires when unused.
    sqlx::query("UPDATE custody.root_keys SET status = 'DECRYPT_ONLY' WHERE id = $1")
        .bind(world.root)
        .execute(&world.pool)
        .await
        .unwrap();
    let carol = world.customer("carol@custody.test").await;
    let carols = solana_key();
    world
        .deposit_address(carol, world.solana, &carols.address, None)
        .await;
    assert!(matches!(
        world
            .import(carol, world.solana, &carols, "import-carol")
            .await,
        Err(CustodyError::RootKey)
    ));
    let second_root: Uuid = scalar(
        &world.pool,
        "INSERT INTO custody.root_keys(protector, key_reference, approval_reference)
         VALUES ('TEST_ONLY_SOFTWARE', 'root-2', 'TEST-FIXTURE') RETURNING id",
    )
    .await;
    world
        .import(carol, world.solana, &carols, "import-carol")
        .await
        .unwrap();
    assert_eq!(world.dual("REWRAP_ROOT_KEY", world.root).await, "APPROVED");
    let outcomes = world.jobs().await;
    assert_eq!(
        outcomes,
        [
            JobOutcome::Rewrapped { count: 2 },
            JobOutcome::RootKeyRetired
        ]
    );
    let (retired, remaining): (String, i64) = sqlx::query_as(
        "SELECT (SELECT status FROM custody.root_keys WHERE id = $1),
                (SELECT count(*) FROM custody.wallet_keys WHERE root_key_id <> $2)",
    )
    .bind(world.root)
    .bind(second_root)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!((retired.as_str(), remaining), ("RETIRED", 0));
    let after_rewrap = world.authorized(alice).await;
    assert!(matches!(
        world.sign(after_rewrap).await,
        SigningOutcome::Signed { .. }
    ));
    assert_eq!(
        world.dual("ROTATE_DATA_KEY", evm_key.get()).await,
        "APPROVED"
    );
    assert!(matches!(
        world.jobs().await.as_slice(),
        [JobOutcome::DataKeyRotated { .. }]
    ));

    // A restore quarantines every signing-capable key behind a global freeze;
    // each key returns only after verification and a new activation.
    let open = world.authorized(alice).await;
    let quarantined: i32 =
        sqlx::query_scalar("SELECT custody.quarantine_after_restore('restored from backup')")
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(quarantined, 1);
    assert_eq!(world.lifecycle(key).await, "RECOVERY_REQUIRED");
    assert_eq!(world.status(open).await, "REVOKED");
    assert_eq!(world.dual("VERIFY_RECOVERY", key.get()).await, "APPROVED");
    assert_eq!(
        world.jobs().await,
        [JobOutcome::RecoveryVerified { wallet_key: key }]
    );
    assert_eq!(world.lifecycle(key).await, "IMPORTED_ENCRYPTED");
    let recipient = solana_key().address;
    let withdrawal = world.withdrawal(alice, &recipient, AMOUNT, 300.0).await;
    assert_eq!(
        world.authorize(alice, withdrawal, &recipient, AMOUNT).await,
        Err("CU005".to_owned()),
        "a recovered key signs nothing until it is activated again"
    );
    assert_eq!(world.dual("ACTIVATE_KEY", key.get()).await, "EXECUTED");
    let next = world.authorized(alice).await;
    assert!(
        matches!(world.sign(next).await, SigningOutcome::Deferred(reason) if reason == "signing is frozen")
    );
    let global: Uuid = scalar(
        &world.pool,
        "SELECT id FROM custody.freezes WHERE scope = 'GLOBAL' AND lifted_at IS NULL",
    )
    .await;
    assert_eq!(world.dual("LIFT_FREEZE", global).await, "EXECUTED");
    assert!(matches!(
        world.sign(next).await,
        SigningOutcome::Signed { .. }
    ));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn tampered_key_material_stops_signing_and_needs_recovery(pool: PgPool) {
    let world = setup(pool).await;
    let (alice, _, key) = world.signing_customer("alice@custody.test").await;
    world.activate(world.solana, "100000000").await;
    // Someone with database access swaps in material that is not this key's
    // (shaped like a rotation, so only the cryptography can tell).
    let mut forged = [0u8; 12 + 48 + 93];
    getrandom::getrandom(&mut forged).unwrap();
    sqlx::query(
        "UPDATE custody.wallet_keys SET encryption_version = encryption_version + 1, nonce = $2, ciphertext = $3,
             wrapped_dek = $4
         WHERE id = $1",
    )
    .bind(key.get())
    .bind(&forged[..12])
    .bind(&forged[12..60])
    .bind(&forged[60..])
    .execute(&world.pool)
    .await
    .unwrap();
    let authorization = world.authorized(alice).await;
    let failure = world.vault.sign(authorization, &SIGNER).await.unwrap_err();
    assert!(failure.is_integrity_failure(), "{failure}");
    assert_eq!(world.lifecycle(key).await, "RECOVERY_REQUIRED");
    assert_eq!(world.status(authorization).await, "AUTHORIZED");
    assert!(matches!(
        world.sign(authorization).await,
        SigningOutcome::Deferred(_)
    ));
    // Recovery verification fails closed and leaves the key out of service.
    assert_eq!(world.dual("VERIFY_RECOVERY", key.get()).await, "APPROVED");
    assert_eq!(
        world.jobs().await,
        [JobOutcome::Failed {
            reason: "the key failed recovery verification"
        }]
    );
    assert_eq!(world.lifecycle(key).await, "RECOVERY_REQUIRED");
    let failed: String =
        sqlx::query_scalar("SELECT status FROM custody.approvals WHERE action = 'VERIFY_RECOVERY'")
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(failed, "FAILED");
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn the_signer_loop_finishes_its_work_and_stops_on_shutdown(pool: PgPool) {
    let world = setup(pool).await;
    let (alice, _, _) = world.signing_customer("alice@custody.test").await;
    world.activate(world.solana, "100000000").await;
    let first = world.authorized(alice).await;
    let second = world.authorized(alice).await;
    serve(
        &world.vault,
        Some(&SIGNER),
        Duration::from_millis(20),
        tokio::time::sleep(Duration::from_millis(600)),
    )
    .await;
    assert_eq!(world.status(first).await, "SIGNED");
    assert_eq!(world.status(second).await, "SIGNED");
    // A production build has no chain signer: the same loop signs nothing.
    let untouched = world.authorized(alice).await;
    serve::<_, BindingDigestTestSigner>(
        &world.vault,
        None,
        Duration::from_millis(20),
        tokio::time::sleep(Duration::from_millis(200)),
    )
    .await;
    assert_eq!(world.status(untouched).await, "AUTHORIZED");
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn concurrent_imports_of_one_address_converge_on_one_record(pool: PgPool) {
    let world = setup(pool).await;
    let alice = world.customer("alice@custody.test").await;
    let held = solana_key();
    world
        .deposit_address(alice, world.solana, &held.address, None)
        .await;
    let (first, second) = tokio::join!(
        world.import(alice, world.solana, &held, "import-race"),
        world.import(alice, world.solana, &held, "import-race")
    );
    let (first, second) = (first.unwrap(), second.unwrap());
    assert_eq!(first.wallet_key, second.wallet_key);
    assert_eq!(
        (first.lifecycle, second.lifecycle),
        (
            KeyLifecycle::ImportedEncrypted,
            KeyLifecycle::ImportedEncrypted
        )
    );
    assert!(first.replayed || second.replayed);
    let (records, transitions): (i64, i64) = sqlx::query_as(
        "SELECT (SELECT count(*) FROM custody.wallet_keys), (SELECT count(*) FROM custody.key_transitions)",
    )
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!((records, transitions), (1, 2));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn authorizations_bind_operation_wallet_network_and_fee(pool: PgPool) {
    let world = setup(pool).await;
    let (alice, _, _) = world.signing_customer("alice@custody.test").await;
    let bob = world.customer("bob@custody.test").await;
    let recipient = solana_key().address;
    let withdrawal = world.withdrawal(alice, &recipient, AMOUNT, 300.0).await;
    for (operation, wallet, asset_network, fee, expected) in [
        (
            "INTERNAL_TRANSFER",
            alice.wallet,
            world.solana.usdc,
            "0",
            Err("CU001".to_owned()),
        ),
        (
            "WITHDRAWAL",
            bob.wallet,
            world.solana.usdc,
            "0",
            Err("CU007".to_owned()),
        ),
        (
            "WITHDRAWAL",
            alice.wallet,
            world.evm.usdc,
            "0",
            Err("CU007".to_owned()),
        ),
        (
            "WITHDRAWAL",
            alice.wallet,
            world.solana.usdc,
            "1",
            Err("CU007".to_owned()),
        ),
        (
            "WITHDRAWAL",
            alice.wallet,
            world.solana.usdc,
            "0",
            Ok("AUTHORIZED".to_owned()),
        ),
    ] {
        let outcome = sqlx::query_scalar::<_, String>(
            "SELECT authorization_status FROM custody.authorize_signing($1, $2, $3, $4, $5, $6, $7, $8::numeric,
                 $9::numeric)",
        )
        .bind(withdrawal.0)
        .bind(withdrawal.1)
        .bind(operation)
        .bind(alice.id)
        .bind(wallet)
        .bind(asset_network)
        .bind(&recipient)
        .bind(AMOUNT)
        .bind(fee)
        .fetch_one(&world.pool)
        .await
        .map_err(code);
        assert_eq!(outcome, expected, "{operation} {fee}");
    }
    // An unknown authorization is never signed.
    assert!(matches!(
        world
            .sign(SigningAuthorizationId::new(Uuid::from_u128(1)))
            .await,
        SigningOutcome::Unavailable(_)
    ));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn approvals_decide_once_and_recovery_needs_an_approver(pool: PgPool) {
    let world = setup(pool).await;
    let (_, _, key) = world.signing_customer("alice@custody.test").await;
    world.guard.suspend(key).await.unwrap();
    let (approval, digest) = world.maker.request("RESUME_KEY", key.get()).await.unwrap();
    let twin = Operator {
        id: world.checker.id,
        session: session_as(&world.pool, CHECKER),
    };
    let (first, second) = tokio::join!(
        world.checker.decide(approval, true, &digest),
        twin.decide(approval, true, &digest)
    );
    let decisions = [first, second];
    assert_eq!(
        decisions
            .iter()
            .filter(|decision| decision.as_deref() == Ok("EXECUTED"))
            .count(),
        1,
        "{decisions:?}"
    );
    assert!(
        decisions.contains(&Err("CU009".to_owned())),
        "{decisions:?}"
    );

    sqlx::query("SELECT custody.quarantine_after_restore('restored for the test')")
        .execute(&world.pool)
        .await
        .unwrap();
    let (recovery, recovery_digest) = world
        .guard
        .request("VERIFY_RECOVERY", key.get())
        .await
        .unwrap();
    assert_eq!(
        world.guard.decide(recovery, true, &recovery_digest).await,
        Err("LE013".to_owned())
    );
    let unclaimed = format!("SELECT custody.complete_recovery_verification('{recovery}')");
    assert_eq!(
        sqlstate(&world.pool, "deypay_custody_signer", &unclaimed)
            .await
            .as_deref(),
        Some("CU010"),
        "the signer acts only on a job it claimed"
    );
    assert_eq!(world.lifecycle(key).await, "RECOVERY_REQUIRED");
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn freezes_survive_restarts_and_resist_bypass(pool: PgPool) {
    let world = setup(pool).await;
    let (alice, _, _) = world.signing_customer("alice@custody.test").await;
    world.activate(world.solana, "100000000").await;
    let freeze = world
        .guard
        .freeze("CUSTOMER", Some(alice.id))
        .await
        .unwrap();
    let blocked = world.authorized(alice).await;
    // A restarted signer (new process, new connections) sees the same freeze.
    let restarted = Vault::new(
        acting_as(&world.pool, "deypay_custody_signer"),
        TestSoftwareProtector::generate(&["root-1"]),
    );
    assert!(matches!(
        restarted.sign(blocked, &SIGNER).await.unwrap(),
        SigningOutcome::Deferred(reason) if reason == "signing is frozen"
    ));
    // A signer login cannot talk its way past the gate: whatever it sets in
    // its own transaction, recording or releasing material re-runs every check.
    let id = blocked.get();
    for sql in [
        format!(
            "SELECT set_config('custody.signing', '{id}', true); SELECT custody.record_signature('{id}', '\\x01')"
        ),
        format!(
            "SELECT set_config('custody.signing', '{id}', true); SELECT * FROM custody.signing_material('{id}')"
        ),
    ] {
        assert_eq!(
            sqlstate(&world.pool, "deypay_custody_signer", &sql)
                .await
                .as_deref(),
            Some("CU010"),
            "{sql}"
        );
    }
    assert_eq!(world.status(blocked).await, "AUTHORIZED");
    let lift = format!("UPDATE custody.freezes SET lifted_at = now() WHERE id = '{freeze}'");
    for (role, sql) in [
        ("deypay_custody_signer", lift.as_str()),
        ("deypay_custody_signer", "DELETE FROM custody.freezes"),
        ("deypay_custody_controller", lift.as_str()),
    ] {
        assert_eq!(
            sqlstate(&world.pool, role, sql).await.as_deref(),
            Some("42501"),
            "{role}: {sql}"
        );
    }
    assert_eq!(
        refused(&world.pool, "DELETE FROM custody.freezes")
            .await
            .as_deref(),
        Some("55000")
    );
    assert!(matches!(
        world.sign(blocked).await,
        SigningOutcome::Deferred(_)
    ));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn recovery_and_rotation_survive_missing_keys_and_interruptions(pool: PgPool) {
    let world = setup(pool).await;
    let (_, _, key) = world.signing_customer("alice@custody.test").await;
    sqlx::query("SELECT custody.quarantine_after_restore('restored for the test')")
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(world.dual("VERIFY_RECOVERY", key.get()).await, "APPROVED");
    // A protector without the record's root-key version cannot recover it; the
    // approved job waits, unchanged, for the right key.
    let without_root = Vault::new(
        acting_as(&world.pool, "deypay_custody_signer"),
        TestSoftwareProtector::generate(&["root-2"]),
    );
    assert!(matches!(
        without_root.run_job().await,
        Err(CustodyError::Protector(ProtectorError::UnknownRootKey))
    ));
    let waiting: String = scalar(
        &world.pool,
        "SELECT status FROM custody.approvals WHERE action = 'VERIFY_RECOVERY'",
    )
    .await;
    assert_eq!(waiting, "APPROVED");
    assert_eq!(
        world.jobs().await,
        [JobOutcome::RecoveryVerified { wallet_key: key }]
    );

    // An interrupted root-key rewrap resumes where it stopped, and the old
    // root key retires only once no record needs it.
    sqlx::query("UPDATE custody.root_keys SET status = 'DECRYPT_ONLY' WHERE id = $1")
        .bind(world.root)
        .execute(&world.pool)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO custody.root_keys(protector, key_reference, approval_reference)
         VALUES ('TEST_ONLY_SOFTWARE', 'root-2', 'TEST-FIXTURE')",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    assert_eq!(world.dual("REWRAP_ROOT_KEY", world.root).await, "APPROVED");
    world.vault.protector().set_available(false);
    assert!(world.vault.run_job().await.is_err());
    let unchanged: Uuid =
        sqlx::query_scalar("SELECT root_key_id FROM custody.wallet_keys WHERE id = $1")
            .bind(key.get())
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(unchanged, world.root);
    world.vault.protector().set_available(true);
    assert_eq!(
        world.jobs().await,
        [
            JobOutcome::Rewrapped { count: 1 },
            JobOutcome::RootKeyRetired
        ]
    );
    let retired: String = sqlx::query_scalar("SELECT status FROM custody.root_keys WHERE id = $1")
        .bind(world.root)
        .fetch_one(&world.pool)
        .await
        .unwrap();
    assert_eq!(retired, "RETIRED");
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_sealed_key_moved_to_another_record_fails_authentication(pool: PgPool) {
    let world = setup(pool).await;
    let (alice, _, alices) = world.signing_customer("alice@custody.test").await;
    let (_, _, bobs) = world.signing_customer("bob@custody.test").await;
    world.activate(world.solana, "100000000").await;
    // Bob's genuine envelope written over Alice's record in the shape of a
    // data-key rotation: only the associated data and wrap context reveal it.
    sqlx::query(
        "UPDATE custody.wallet_keys alice_key SET encryption_version = alice_key.encryption_version + 1,
             nonce = bob_key.nonce, ciphertext = bob_key.ciphertext, wrapped_dek = bob_key.wrapped_dek
         FROM custody.wallet_keys bob_key WHERE alice_key.id = $1 AND bob_key.id = $2",
    )
    .bind(alices.get())
    .bind(bobs.get())
    .execute(&world.pool)
    .await
    .unwrap();
    let authorization = world.authorized(alice).await;
    let failure = world.vault.sign(authorization, &SIGNER).await.unwrap_err();
    assert!(failure.is_integrity_failure(), "{failure}");
    assert_eq!(world.lifecycle(alices).await, "RECOVERY_REQUIRED");
    assert_eq!(world.lifecycle(bobs).await, "ACTIVE");
    assert_eq!(world.status(authorization).await, "AUTHORIZED");
}

/// Waits until backend `waiting` is blocked by backend `holder` in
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

/// A change to the authorization state behind a signing decision, made by
/// the payments owner on its own connection (CUS-REV-001).
#[derive(Clone, Copy, Debug)]
enum Competitor {
    RevokeProof,
    CancelWithdrawal,
}

impl Competitor {
    fn sql(self) -> &'static str {
        match self {
            Self::RevokeProof => {
                "UPDATE identity.transaction_proofs SET revoked_at = clock_timestamp() WHERE id = $1"
            }
            Self::CancelWithdrawal => {
                "UPDATE payments.transactions SET status = 'CANCELLED', updated_at = clock_timestamp()
                 WHERE id = $1"
            }
        }
    }

    fn refusal(self) -> &'static str {
        match self {
            Self::RevokeProof => "the customer authorization was revoked",
            Self::CancelWithdrawal => "the withdrawal is no longer awaiting signing",
        }
    }

    /// The proof or the withdrawal this competitor changes.
    async fn row(self, world: &World, authorization: SigningAuthorizationId) -> Uuid {
        let column = match self {
            Self::RevokeProof => "customer_proof_id",
            Self::CancelWithdrawal => "transaction_id",
        };
        sqlx::query_scalar(&format!(
            "SELECT {column} FROM custody.signing_authorizations WHERE id = $1"
        ))
        .bind(authorization.get())
        .fetch_one(&world.pool)
        .await
        .unwrap()
    }
}

async fn pid(connection: &mut sqlx::PgConnection) -> i32 {
    sqlx::query_scalar("SELECT pg_backend_pid()")
        .fetch_one(connection)
        .await
        .unwrap()
}

/// Both orders of a signing decision racing `competitor`, each through
/// independent connections.
async fn signing_serializes_with(world: World, competitor: Competitor) {
    let (alice, _, _) = world.signing_customer("alice@custody.test").await;
    world.activate(world.solana, "100000000").await;
    let payments = acting_as(&world.pool, "deypay_payments_owner");

    // A. The change commits first: neither a new authorization nor a signature follows.
    let recipient = solana_key().address;
    let withdrawal = world.withdrawal(alice, &recipient, AMOUNT, 300.0).await;
    let changed = match competitor {
        Competitor::RevokeProof => withdrawal.1,
        Competitor::CancelWithdrawal => withdrawal.0,
    };
    sqlx::query(competitor.sql())
        .bind(changed)
        .execute(&payments)
        .await
        .unwrap();
    assert_eq!(
        world.authorize(alice, withdrawal, &recipient, AMOUNT).await,
        Err("CU007".to_owned())
    );
    let first = world.authorized(alice).await;
    let row = competitor.row(&world, first).await;
    sqlx::query(competitor.sql())
        .bind(row)
        .execute(&payments)
        .await
        .unwrap();
    assert_eq!(
        world.sign(first).await,
        SigningOutcome::Refused(competitor.refusal().to_owned())
    );
    assert_eq!(world.status(first).await, "REFUSED");

    // A'. The change holds its row first: the decision waits for it, then sees it.
    let second = world.authorized(alice).await;
    let row = competitor.row(&world, second).await;
    let mut changing = payments.begin().await.unwrap();
    let changing_pid = pid(&mut changing).await;
    sqlx::query(competitor.sql())
        .bind(row)
        .execute(&mut *changing)
        .await
        .unwrap();
    let mut deciding = world.signer.acquire().await.unwrap();
    let deciding_pid = pid(&mut deciding).await;
    let decision = tokio::spawn(async move {
        sqlx::query_as::<_, (String, Option<String>)>(
            "SELECT decision, reason FROM custody.begin_signing($1)",
        )
        .bind(second.get())
        .fetch_one(&mut *deciding)
        .await
    });
    wait_until_blocked(&world.pool, deciding_pid, changing_pid).await;
    changing.commit().await.unwrap();
    let (outcome, reason) = decision.await.unwrap().unwrap();
    assert_eq!(
        (outcome.as_str(), reason.as_deref()),
        ("REFUSED", Some(competitor.refusal()))
    );
    assert_eq!(world.status(second).await, "REFUSED");

    // B. The decision holds the rows first: the change waits until the
    // signature is recorded and committed, then proceeds; a second signer
    // cannot take the same authorization meanwhile.
    let third = world.authorized(alice).await;
    let row = competitor.row(&world, third).await;
    let mut signing = world.signer.begin().await.unwrap();
    let signing_pid = pid(&mut signing).await;
    let decided: String = sqlx::query_scalar("SELECT decision FROM custody.begin_signing($1)")
        .bind(third.get())
        .fetch_one(&mut *signing)
        .await
        .unwrap();
    assert_eq!(decided, "SIGN");
    let mut competing = payments.acquire().await.unwrap();
    let competing_pid = pid(&mut competing).await;
    let sql = competitor.sql();
    let change = tokio::spawn(async move {
        sqlx::query(sql)
            .bind(row)
            .execute(&mut *competing)
            .await
            .map(|done| done.rows_affected())
    });
    wait_until_blocked(&world.pool, competing_pid, signing_pid).await;
    assert!(!change.is_finished());
    let rival: String = sqlx::query_scalar("SELECT decision FROM custody.begin_signing($1)")
        .bind(third.get())
        .fetch_one(&world.signer)
        .await
        .unwrap();
    assert_eq!(
        rival, "UNAVAILABLE",
        "another signer cannot take the authorization"
    );
    sqlx::query("SELECT custody.record_signature($1, $2)")
        .bind(third.get())
        .bind(&b"payload"[..])
        .execute(&mut *signing)
        .await
        .unwrap();
    signing.commit().await.unwrap();
    assert_eq!(
        change.await.unwrap().unwrap(),
        1,
        "the change proceeds after the signature"
    );
    assert_eq!(world.status(third).await, "SIGNED");
    // The authorization was consumed once; a later decision finds it decided.
    assert!(matches!(
        world.sign(third).await,
        SigningOutcome::Unavailable(reason) if reason == "already signed"
    ));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn signing_and_proof_revocation_are_serialized(pool: PgPool) {
    signing_serializes_with(setup(pool).await, Competitor::RevokeProof).await;
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn signing_and_withdrawal_cancellation_are_serialized(pool: PgPool) {
    signing_serializes_with(setup(pool).await, Competitor::CancelWithdrawal).await;
}
