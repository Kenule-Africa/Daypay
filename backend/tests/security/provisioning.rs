//! Custodial OnSwitch wallet provisioning by the custody signer, against the
//! production migrations, role and grant scripts and the stablecoin registry.
//! The provider is a loopback simulator of the documented wallet endpoints
//! (`POST /wallet/create`, `GET /wallet/{id}`, `GET /wallets?name=`,
//! `POST /wallet/export`); its keys are public test vectors generated per
//! run, never customer keys. The vault uses the test-only root-key protector.
use axum::Router;
use axum::body::Bytes;
use axum::extract::{Path, RawQuery, State};
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use deypay_custody::keys::{KeyFormat, address_of, parse_key};
use deypay_custody::onswitch::WalletApi;
use deypay_custody::policy::KeyAlgorithm;
use deypay_custody::protector::software::TestSoftwareProtector;
use deypay_custody::provisioning::{Provisioner, Step};
use deypay_custody::vault::Vault;
use deypay_shared::database::MIGRATOR;
use deypay_shared::types::wallet::ChainFamily;
use serde_json::{Value, json};
use sqlx::PgPool;
use sqlx::postgres::PgPoolOptions;
use std::sync::{Arc, Mutex};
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
const SERVICE_KEY: &str = "sk_test_loopback";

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

/// The key, EVM address and Solana address of simulated wallet `n`: the
/// secp256k1 scalar `n`, and the same 32 bytes read as an Ed25519 seed.
fn wallet_keys(n: u64) -> (String, String, String) {
    let hex = format!("0x{n:064x}");
    let evm = address_of(
        ChainFamily::Evm,
        KeyAlgorithm::Secp256k1,
        &parse_key(KeyFormat::Secp256k1Hex, &hex).unwrap(),
    )
    .unwrap();
    let solana = address_of(
        ChainFamily::Solana,
        KeyAlgorithm::Ed25519,
        &parse_key(KeyFormat::Ed25519SeedHex, &hex).unwrap(),
    )
    .unwrap();
    (hex, evm, solana)
}

#[derive(Clone)]
struct SimulatedWallet {
    id: String,
    name: String,
    key: String,
    addresses: Value,
}

/// What the simulator does with the next creation.
#[derive(Clone, Copy, PartialEq, Eq)]
enum NextCreate {
    Answer,
    /// Creates the wallet, then fails the answer (a lost outcome).
    CreateAndFail,
    /// Creates two wallets with the name, then fails the answer.
    DuplicateAndFail,
    /// Answers with a Solana address the key does not control.
    ForeignSolana,
}

struct Simulator {
    wallets: Vec<SimulatedWallet>,
    next: NextCreate,
    keys: u64,
    creations: u32,
    exports: u32,
    read_failure: Option<StatusCode>,
    export_missing: bool,
}

type Shared = Arc<Mutex<Simulator>>;

fn envelope(data: Value) -> Response {
    let body = json!({"success": true, "message": "ok", "timestamp": "2026-12-03T10:00:00Z", "data": data});
    (
        [(header::CONTENT_TYPE, "application/json")],
        body.to_string(),
    )
        .into_response()
}

fn record(wallet: &SimulatedWallet) -> Value {
    json!({"id": wallet.id, "name": wallet.name, "address": wallet.addresses})
}

async fn create(State(state): State<Shared>, body: Bytes) -> Response {
    let request: Value = serde_json::from_slice(&body).unwrap();
    assert!(
        request["callback_url"]
            .as_str()
            .unwrap()
            .starts_with("https://")
    );
    let name = request["name"].as_str().unwrap().to_owned();
    assert!(name.bytes().all(|b| b.is_ascii_alphanumeric()) && name.starts_with("Dp"));
    let mut sim = state.lock().unwrap();
    sim.creations += 1;
    let mode = sim.next;
    sim.next = NextCreate::Answer;
    let copies = if mode == NextCreate::DuplicateAndFail {
        2
    } else {
        1
    };
    let mut created = None;
    for _ in 0..copies {
        sim.keys += 1;
        let (key, evm, mut solana) = wallet_keys(sim.keys);
        if mode == NextCreate::ForeignSolana {
            let bytes = (1u8..=255)
                .map(|tag| [tag; 32])
                .find(|bytes| ed25519_dalek::VerifyingKey::from_bytes(bytes).is_err())
                .unwrap();
            solana = bs58::encode(bytes).into_string();
        }
        let wallet = SimulatedWallet {
            id: format!("{:024x}", 0x5eed_0000 + sim.keys),
            name: name.clone(),
            key,
            addresses: json!({"POLYGON": evm, "ETHEREUM": evm, "SOLANA": solana}),
        };
        sim.wallets.push(wallet.clone());
        created = Some(wallet);
    }
    if matches!(
        mode,
        NextCreate::CreateAndFail | NextCreate::DuplicateAndFail
    ) {
        return (StatusCode::BAD_GATEWAY, "upstream timeout").into_response();
    }
    let wallet = created.unwrap();
    let mut data = record(&wallet);
    data["private_key"] = json!(wallet.key);
    data["note"] = json!("Do not share your private key.");
    envelope(data)
}

async fn wallet(State(state): State<Shared>, Path(id): Path<String>) -> Response {
    let sim = state.lock().unwrap();
    if let Some(status) = sim.read_failure {
        return status.into_response();
    }
    match sim.wallets.iter().find(|w| w.id == id) {
        Some(wallet) => {
            let mut read = record(wallet);
            let polygon = read["address"]["POLYGON"].as_str().unwrap();
            read["address"]["POLYGON"] = json!(format!("0x{}", polygon[2..].to_ascii_uppercase()));
            envelope(read)
        }
        None => (StatusCode::NOT_FOUND, "{}").into_response(),
    }
}

async fn wallets(State(state): State<Shared>, RawQuery(query): RawQuery) -> Response {
    let query = query.unwrap_or_default();
    let name = query
        .split('&')
        .find_map(|part| part.strip_prefix("name="))
        .map(|name| name.replace("%2D", "-"))
        .unwrap_or_default();
    let sim = state.lock().unwrap();
    let matching: Vec<Value> = sim
        .wallets
        .iter()
        .filter(|w| w.name == name)
        .map(record)
        .collect();
    let total = matching.len();
    envelope(json!({"data": matching, "page": 1, "limit": 100, "total": total, "pages": 1}))
}

async fn export(State(state): State<Shared>, body: Bytes) -> Response {
    let request: Value = serde_json::from_slice(&body).unwrap();
    let id = request["wallet_id"].as_str().unwrap().to_owned();
    let mut sim = state.lock().unwrap();
    sim.exports += 1;
    if sim.export_missing {
        return StatusCode::NOT_FOUND.into_response();
    }
    let wallet = sim.wallets.iter().find(|w| w.id == id).cloned().unwrap();
    envelope(json!({"name": wallet.name, "private_key": wallet.key, "note": "export"}))
}

async fn simulator() -> (Shared, String) {
    let state: Shared = Arc::new(Mutex::new(Simulator {
        wallets: Vec::new(),
        next: NextCreate::Answer,
        keys: 0,
        creations: 0,
        exports: 0,
        read_failure: None,
        export_missing: false,
    }));
    let app = Router::new()
        .route("/wallet/create", post(create))
        .route("/wallet/export", post(export))
        .route("/wallet/{id}", get(wallet))
        .route("/wallets", get(wallets))
        .with_state(state.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    (state, origin)
}

struct World {
    pool: PgPool,
    app: PgPool,
}

async fn setup(pool: PgPool) -> World {
    for script in SCRIPTS {
        sqlx::raw_sql(script).execute(&pool).await.unwrap();
    }
    sqlx::raw_sql(
        "INSERT INTO custody.root_keys(protector, key_reference, approval_reference)
             VALUES ('TEST_ONLY_SOFTWARE', 'root-1', 'TEST-FIXTURE');
         INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox');
         UPDATE wallets.networks SET enabled = true, deposits_enabled = true WHERE code IN ('polygon','solana');
         UPDATE wallets.asset_networks m SET status = 'ENABLED', deposit_enabled = true
         FROM wallets.assets a WHERE a.id = m.asset_id AND a.symbol = 'USDC';
         INSERT INTO ledger.capability_activations(capability, asset_id, approval_reference, max_operation_minor)
         SELECT 'CUSTOMER_CREDIT', id, 'TEST-FIXTURE', 1000000000 FROM wallets.assets WHERE symbol = 'USDC';
         INSERT INTO integrations.provider_capabilities(provider_id, service, environment, available,
             verification_level, evidence_reference)
         SELECT id, 'DEPOSIT_ADDRESS_PROVISIONING', 'sandbox', true, 'DOCUMENTED', 'TEST-FIXTURE'
         FROM integrations.providers WHERE provider_code = 'ONSWITCH';",
    )
    .execute(&pool)
    .await
    .unwrap();
    World {
        app: acting_as(&pool, "deypay_app"),
        pool,
    }
}

impl World {
    async fn customer(&self, tag: u8) -> (Uuid, Uuid) {
        let id = Uuid::from_u128(0x00C5_0000 + u128::from(tag));
        sqlx::query(
            "INSERT INTO identity.users(id, email, email_verified_at, status) VALUES ($1, $2, now(), 'KYC_APPROVED')",
        )
        .bind(id)
        .bind(format!("custodial-{tag}@provisioning.test"))
        .execute(&self.pool)
        .await
        .unwrap();
        sqlx::query("SELECT wallets.initialize_customer_wallets($1)")
            .bind(id)
            .execute(&self.app)
            .await
            .unwrap();
        let wallet: Uuid = sqlx::query_scalar(
            "SELECT id FROM wallets.wallet_profiles WHERE user_id = $1 AND asset_symbol = 'USDC'",
        )
        .bind(id)
        .fetch_one(&self.pool)
        .await
        .unwrap();
        (id, wallet)
    }

    /// The customer's address request through the Phase 6 customer function.
    async fn request(
        &self,
        customer: Uuid,
        wallet: Uuid,
        network: &str,
    ) -> (String, Option<String>) {
        sqlx::query_as("SELECT status, address FROM wallets.request_deposit_address($1, $2, $3)")
            .bind(customer)
            .bind(wallet)
            .bind(network)
            .fetch_one(&self.app)
            .await
            .unwrap()
    }

    async fn open_request(&self, wallet: Uuid, network: &str) -> Uuid {
        sqlx::query_scalar(
            "SELECT r.id FROM wallets.wallet_provisioning_requests r
             JOIN wallets.asset_networks an ON an.id = r.asset_network_id
             JOIN wallets.networks n ON n.id = an.network_id
             WHERE r.wallet_profile_id = $1 AND n.code = $2 ORDER BY r.created_at DESC LIMIT 1",
        )
        .bind(wallet)
        .bind(network)
        .fetch_one(&self.pool)
        .await
        .unwrap()
    }

    async fn provider_wallet(&self, customer: Uuid) -> (String, Option<String>) {
        sqlx::query_as("SELECT status, external_wallet_id FROM custody.provider_wallets WHERE customer_id = $1")
            .bind(customer)
            .fetch_one(&self.pool)
            .await
            .unwrap()
    }
}

async fn provisioner_parts(
    world: &World,
    origin: &str,
) -> (Vault<TestSoftwareProtector>, WalletApi) {
    let vault = Vault::new(
        acting_as(&world.pool, "deypay_custody_signer"),
        TestSoftwareProtector::generate(&["root-1"]),
    );
    let config =
        WalletApi::test_config(SERVICE_KEY, "https://deypay.test/api/v1/webhooks/onswitch");
    let api = WalletApi::loopback(origin.parse().unwrap(), &config).unwrap();
    (vault, api)
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_provider_wallet_is_created_once_verified_and_its_credential_sealed(pool: PgPool) {
    let world = setup(pool).await;
    let (simulator, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let provisioner = Provisioner::new(&vault, &api, 60);
    let (alice, wallet) = world.customer(1).await;

    // The customer asks for a Polygon address: a durable request, no address yet.
    assert_eq!(
        world.request(alice, wallet, "polygon").await,
        ("PENDING".into(), None)
    );
    let report = provisioner.run_once(10).await.unwrap();
    assert_eq!((report.attached, report.failed, report.errors), (1, 0, 0));
    let (_, evm, solana) = wallet_keys(1);
    assert_eq!(
        world.request(alice, wallet, "polygon").await,
        ("ACTIVE".into(), Some(evm.clone()))
    );
    let (status, external) = world.provider_wallet(alice).await;
    assert_eq!(status, "CREATED");
    assert_eq!(
        external.as_deref(),
        Some(format!("{:024x}", 0x5eed_0001).as_str())
    );

    let sealed: (String, i32, i32) = sqlx::query_as(
        "SELECT cipher,length(nonce),length(ciphertext) FROM custody.provider_credentials",
    )
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(sealed, ("AES256GCM".into(), 12, 82));

    assert_eq!(
        world.request(alice, wallet, "solana").await,
        ("PENDING".into(), None)
    );
    let report = provisioner.run_once(10).await.unwrap();
    assert_eq!(report.attached, 1);
    assert_eq!(
        world.request(alice, wallet, "solana").await,
        ("ACTIVE".into(), Some(solana.clone()))
    );
    let keys: i64 = sqlx::query_scalar("SELECT count(*) FROM custody.wallet_keys")
        .fetch_one(&world.pool)
        .await
        .unwrap();
    assert_eq!(keys, 0);
    {
        let sim = simulator.lock().unwrap();
        assert_eq!((sim.creations, sim.exports, sim.wallets.len()), (1, 0, 1));
    }
    // Nothing is left to do, and nothing is created again.
    assert_eq!(provisioner.run_once(10).await.unwrap().attached, 0);
    assert_eq!(simulator.lock().unwrap().creations, 1);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_lost_creation_is_recovered_by_name_never_repeated(pool: PgPool) {
    let world = setup(pool).await;
    let (simulator, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let provisioner = Provisioner::new(&vault, &api, 60);
    let (bob, wallet) = world.customer(2).await;
    world.request(bob, wallet, "polygon").await;
    simulator.lock().unwrap().next = NextCreate::CreateAndFail;
    let request = world.open_request(wallet, "polygon").await;
    assert_eq!(
        provisioner.provision(request).await.unwrap(),
        Step::Deferred("CREATION_OUTCOME_UNKNOWN")
    );
    assert_eq!(world.provider_wallet(bob).await.0, "UNKNOWN");
    assert_eq!(provisioner.enqueue(50).await.unwrap(), 1); // other, healthy network can recover it
    let request = world.open_request(wallet, "solana").await;
    // The next pass finds the wallet by its exact name and verifies it by ID.
    assert_eq!(
        provisioner.provision(request).await.unwrap(),
        Step::Attached
    );
    assert_eq!(world.request(bob, wallet, "solana").await.0, "ACTIVE");
    let sim = simulator.lock().unwrap();
    assert_eq!((sim.creations, sim.exports, sim.wallets.len()), (1, 0, 1));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn an_authenticated_off_curve_address_is_bound_without_local_signing_authority(pool: PgPool) {
    let world = setup(pool).await;
    let (simulator, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let provisioner = Provisioner::new(&vault, &api, 60);
    let (carol, wallet) = world.customer(3).await;
    world.request(carol, wallet, "solana").await;
    simulator.lock().unwrap().next = NextCreate::ForeignSolana;
    let request = world.open_request(wallet, "solana").await;
    assert_eq!(
        provisioner.provision(request).await.unwrap(),
        Step::Attached
    );
    assert_eq!(world.provider_wallet(carol).await.0, "CREATED");
    let attached: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM wallets.wallet_addresses WHERE wallet_profile_id = $1",
    )
    .bind(wallet)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(attached, 1);
    let keys: i64 = sqlx::query_scalar("SELECT count(*) FROM custody.wallet_keys")
        .fetch_one(&world.pool)
        .await
        .unwrap();
    assert_eq!(keys, 0);
    world.request(carol, wallet, "polygon").await;
    assert_eq!(provisioner.run_once(10).await.unwrap().attached, 1);
    assert_eq!(simulator.lock().unwrap().exports, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn duplicate_provider_wallets_are_never_chosen_silently(pool: PgPool) {
    let world = setup(pool).await;
    let (simulator, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let provisioner = Provisioner::new(&vault, &api, 60);
    let (dave, wallet) = world.customer(4).await;
    world.request(dave, wallet, "polygon").await;
    simulator.lock().unwrap().next = NextCreate::DuplicateAndFail;
    let request = world.open_request(wallet, "polygon").await;
    assert_eq!(
        provisioner.provision(request).await.unwrap(),
        Step::Deferred("CREATION_OUTCOME_UNKNOWN")
    );
    provisioner.enqueue(50).await.unwrap();
    let request = world.open_request(wallet, "solana").await;
    assert_eq!(
        provisioner.provision(request).await.unwrap(),
        Step::Deferred("DUPLICATE_PROVIDER_WALLETS")
    );
    assert_eq!(world.provider_wallet(dave).await.0, "REVIEW");
    // Further passes wait for the operator's choice.
    assert_eq!(provisioner.provision(request).await.unwrap(), Step::Skipped);
    assert_eq!(simulator.lock().unwrap().creations, 1);
}

// ---------------------------------------------------------------------------
// Automatic wallet onboarding (migration 202612050001): no customer request.
// ---------------------------------------------------------------------------

/// A registered customer whose email is verified (no wallet yet, no KYC).
async fn registered(world: &World, tag: u8) -> Uuid {
    let id = Uuid::from_u128(0x00A0_0000 + u128::from(tag));
    sqlx::query(
        "INSERT INTO identity.users(id, email, email_verified_at, status) VALUES ($1, $2, now(), 'CONTACT_VERIFIED')",
    )
    .bind(id)
    .bind(format!("onboarding-{tag}@provisioning.test"))
    .execute(&world.pool)
    .await
    .unwrap();
    id
}

/// The customer's setup progress as the API reads it.
async fn setup_status(world: &World, customer: Uuid) -> (String, i32, i32, bool, Option<String>) {
    sqlx::query_as(
        "SELECT stage, required_routes, ready_routes, addresses_visible, retry_at
         FROM wallets.customer_wallet_setup($1)",
    )
    .bind(customer)
    .fetch_one(&world.app)
    .await
    .unwrap()
}

/// What the customer is shown for one USDC network, read as the API does.
async fn shown(world: &World, customer: Uuid, network: &str) -> (String, Option<String>) {
    let wallet: Uuid = sqlx::query_scalar(
        "SELECT id FROM wallets.wallet_profiles WHERE user_id = $1 AND asset_symbol = 'USDC'",
    )
    .bind(customer)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    sqlx::query_as(
        "SELECT address_status, address FROM wallets.customer_wallet_networks($1, $2) WHERE network_code = $3",
    )
    .bind(customer)
    .bind(wallet)
    .bind(network)
    .fetch_one(&world.app)
    .await
    .unwrap()
}

async fn requests(world: &World, customer: Uuid) -> Vec<(String, String)> {
    sqlx::query_as(
        "SELECT n.code, r.status FROM wallets.wallet_provisioning_requests r
         JOIN wallets.wallet_profiles w ON w.id = r.wallet_profile_id
         JOIN wallets.asset_networks an ON an.id = r.asset_network_id
         JOIN wallets.networks n ON n.id = an.network_id
         WHERE w.user_id = $1 ORDER BY n.code, r.created_at",
    )
    .bind(customer)
    .fetch_all(&world.pool)
    .await
    .unwrap()
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_new_customer_is_provisioned_automatically_and_sees_addresses_only_after_kyc(
    pool: PgPool,
) {
    let world = setup(pool).await;
    let (simulator, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let provisioner = Provisioner::new(&vault, &api, 60);
    let ada = registered(&world, 1).await;
    assert_eq!(setup_status(&world, ada).await.0, "ACCOUNT");

    // The sweep creates the wallets and one request per route, once.
    assert_eq!(provisioner.enqueue(50).await.unwrap(), 2);
    assert_eq!(provisioner.enqueue(50).await.unwrap(), 0);
    assert_eq!(
        requests(&world, ada).await,
        [
            ("polygon".to_owned(), "PENDING".to_owned()),
            ("solana".to_owned(), "PENDING".to_owned())
        ]
    );
    assert_eq!(
        setup_status(&world, ada).await,
        ("WALLET".into(), 2, 0, false, None)
    );

    // One custodial wallet serves both networks; nothing is ready before both
    // addresses are verified and persisted.
    let report = provisioner.run_once(1).await.unwrap();
    assert_eq!(report.attached, 1);
    assert_eq!(setup_status(&world, ada).await.0, "ADDRESSES");
    assert_eq!(provisioner.run_once(10).await.unwrap().attached, 1);
    assert_eq!(
        setup_status(&world, ada).await,
        ("READY".into(), 2, 2, false, None)
    );
    assert_eq!(simulator.lock().unwrap().creations, 1);

    // The addresses belong to this customer, per network, with their keys
    // sealed; without KYC approval they stay hidden.
    let (_, evm, solana) = wallet_keys(1);
    let owned: Vec<(String, String)> = sqlx::query_as(
        "SELECT n.code, a.address FROM wallets.wallet_addresses a
         JOIN wallets.wallet_profiles w ON w.id = a.wallet_profile_id
         JOIN wallets.networks n ON n.id = a.network_id
         WHERE w.user_id = $1 AND a.status = 'ACTIVE' AND a.verification_status = 'VERIFIED' ORDER BY n.code",
    )
    .bind(ada)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        owned,
        [
            ("polygon".to_owned(), evm.clone()),
            ("solana".to_owned(), solana.clone())
        ]
    );
    let sealed: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM custody.wallet_keys WHERE customer_id = $1 AND cipher = 'AES256GCM'",
    )
    .bind(ada)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(sealed, 0);
    assert_eq!(shown(&world, ada, "polygon").await, ("HIDDEN".into(), None));

    // KYC approval (the existing deposit gate) shows them; nothing is redone.
    sqlx::query("UPDATE identity.users SET status = 'KYC_APPROVED' WHERE id = $1")
        .bind(ada)
        .execute(&world.pool)
        .await
        .unwrap();
    assert!(setup_status(&world, ada).await.3);
    assert_eq!(
        shown(&world, ada, "polygon").await,
        ("ACTIVE".into(), Some(evm))
    );
    assert_eq!(provisioner.enqueue(50).await.unwrap(), 0);
    assert_eq!(simulator.lock().unwrap().creations, 1);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn existing_customers_are_provisioned_once_even_when_sweeps_race(pool: PgPool) {
    let world = setup(pool).await;
    let (_simulator, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let provisioner = Provisioner::new(&vault, &api, 60);
    // An existing customer with wallets and an earlier manual Polygon request,
    // and one with wallets and no request at all.
    let (bob, bob_wallet) = world.customer(4).await;
    world.request(bob, bob_wallet, "polygon").await;
    let (carol, _) = world.customer(5).await;
    let (first, second) = tokio::join!(provisioner.enqueue(50), provisioner.enqueue(50));
    assert_eq!(first.unwrap() + second.unwrap(), 3);
    assert_eq!(
        requests(&world, bob).await,
        [
            ("polygon".to_owned(), "PENDING".to_owned()),
            ("solana".to_owned(), "PENDING".to_owned())
        ]
    );
    assert_eq!(requests(&world, carol).await.len(), 2);
    assert_eq!(provisioner.enqueue(50).await.unwrap(), 0);
    // An unverified or restricted customer gets nothing.
    let unverified = Uuid::from_u128(0x00A0_00FF);
    sqlx::query("INSERT INTO identity.users(id, email, status) VALUES ($1, 'unverified@provisioning.test', 'REGISTERED')")
        .bind(unverified)
        .execute(&world.pool)
        .await
        .unwrap();
    let dan = registered(&world, 6).await;
    sqlx::query("UPDATE identity.users SET status = 'SUSPENDED' WHERE id = $1")
        .bind(dan)
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(provisioner.enqueue(50).await.unwrap(), 0);
    assert_eq!(setup_status(&world, unverified).await.0, "UNAVAILABLE");
    assert_eq!(setup_status(&world, dan).await.0, "UNAVAILABLE");
    assert!(requests(&world, dan).await.is_empty());
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn off_curve_solana_and_polygon_complete_all_four_routes_before_kyc(pool: PgPool) {
    let world = setup(pool).await;
    let (simulator, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let provisioner = Provisioner::new(&vault, &api, 60);
    let eve = registered(&world, 7).await;
    sqlx::query(
        "UPDATE wallets.asset_networks m SET status='ENABLED', deposit_enabled=true
        FROM wallets.assets a WHERE a.id=m.asset_id AND a.symbol='USDT'",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    sqlx::query("INSERT INTO wallets.deposit_first_limits SELECT id,1000000,'TEST_FIXTURE',true FROM wallets.asset_networks")
        .execute(&world.pool).await.unwrap();
    sqlx::query("INSERT INTO ledger.capability_activations(capability,asset_id,approval_reference,max_operation_minor)
        SELECT 'CUSTOMER_CREDIT',id,'TEST_FIXTURE',1000000 FROM wallets.assets WHERE symbol='USDT'")
        .execute(&world.pool).await.unwrap();
    simulator.lock().unwrap().next = NextCreate::ForeignSolana;
    assert_eq!(provisioner.enqueue(50).await.unwrap(), 4);
    let report = provisioner.run_once(10).await.unwrap();
    assert_eq!((report.attached, report.failed), (4, 0));
    assert_eq!(provisioner.enqueue(50).await.unwrap(), 0);
    assert_eq!(
        setup_status(&world, eve).await,
        ("READY".into(), 4, 4, true, None)
    );
    assert_eq!(simulator.lock().unwrap().creations, 1);
    assert!(shown(&world, eve, "solana").await.1.is_some());
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn capture_survives_failed_verification_and_restarts_without_export(pool: PgPool) {
    let world = setup(pool).await;
    let (sim, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let signer = Provisioner::new(&vault, &api, 60);
    let (customer, wallet) = world.customer(8).await;
    world.request(customer, wallet, "polygon").await;
    sim.lock().unwrap().read_failure = Some(StatusCode::SERVICE_UNAVAILABLE);
    sim.lock().unwrap().export_missing = true;
    assert_eq!(signer.run_once(1).await.unwrap().deferred, 1);
    let (cipher, nonce, ciphertext): (String, i32, i32) = sqlx::query_as(
        "SELECT cipher, length(nonce), length(ciphertext) FROM custody.provider_credentials",
    )
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        (cipher.as_str(), nonce, ciphertext),
        ("AES256GCM", 12, wallet_keys(1).0.len() as i32 + 16)
    );
    assert_eq!(
        sqlx::query_scalar::<_, i64>("SELECT count(*) FROM wallets.wallet_addresses")
            .fetch_one(&world.pool)
            .await
            .unwrap(),
        0
    );
    let allowed: bool = sqlx::query_scalar(
        "SELECT has_table_privilege('deypay_app','custody.provider_credentials','SELECT')
             OR has_function_privilege('deypay_withdrawal_executor','custody.provider_credential(uuid,uuid)','EXECUTE')")
        .fetch_one(&world.pool).await.unwrap();
    assert!(!allowed);
    let signer = Provisioner::new(&vault, &api, 60);
    let request = world.open_request(wallet, "polygon").await;
    assert_eq!(signer.provision(request).await.unwrap(), Step::Skipped);
    // The other route recovers by the captured external ID; no name lookup/export.
    sim.lock().unwrap().read_failure = None;
    assert_eq!(signer.enqueue(50).await.unwrap(), 1);
    assert_eq!(signer.run_once(50).await.unwrap().attached, 1);
    assert_eq!(signer.enqueue(50).await.unwrap(), 0);
    sqlx::query("UPDATE wallets.wallet_provisioning_requests SET completed_at = now() - interval '6 minutes' WHERE id=$1")
        .bind(request).execute(&world.pool).await.unwrap();
    assert_eq!(signer.enqueue(50).await.unwrap(), 1);
    assert_eq!(signer.run_once(50).await.unwrap().attached, 1);
    let sim = sim.lock().unwrap();
    assert_eq!((sim.creations, sim.exports), (1, 0));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn lost_response_recovers_the_authenticated_identity_without_export(pool: PgPool) {
    let world = setup(pool).await;
    let (sim, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let signer = Provisioner::new(&vault, &api, 60);
    let (customer, wallet) = world.customer(9).await;
    sim.lock().unwrap().next = NextCreate::CreateAndFail;
    sim.lock().unwrap().export_missing = true;
    world.request(customer, wallet, "polygon").await;
    let request = world.open_request(wallet, "polygon").await;
    signer.provision(request).await.unwrap();
    assert_eq!(signer.enqueue(50).await.unwrap(), 1);
    assert_eq!(signer.run_once(50).await.unwrap().attached, 1);
    assert_eq!(world.provider_wallet(customer).await.0, "CREATED");
    sqlx::query("UPDATE wallets.wallet_provisioning_requests SET completed_at=now()-interval '1 hour' WHERE id=$1")
        .bind(request).execute(&world.pool).await.unwrap();
    assert_eq!(signer.enqueue(50).await.unwrap(), 1);
    assert_eq!(signer.run_once(50).await.unwrap().attached, 1);
    assert_eq!(setup_status(&world, customer).await.0, "READY");
    assert_eq!(signer.enqueue(50).await.unwrap(), 0);
    let sim = sim.lock().unwrap();
    assert_eq!((sim.creations, sim.exports), (1, 0));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn repeated_temporary_reads_back_off_and_exhaust_without_recreating(pool: PgPool) {
    let world = setup(pool).await;
    let (sim, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let signer = Provisioner::new(&vault, &api, 60);
    let customer = registered(&world, 10).await;
    sim.lock().unwrap().read_failure = Some(StatusCode::TOO_MANY_REQUESTS);
    for attempt in 1..=5 {
        assert_eq!(signer.enqueue(50).await.unwrap(), 2);
        assert_eq!(signer.run_once(50).await.unwrap().deferred, 2);
        let (stage, _, ready, _, retry_at) = setup_status(&world, customer).await;
        assert_eq!(ready, 0);
        assert_eq!(signer.enqueue(50).await.unwrap(), 0);
        if attempt == 5 {
            assert_eq!(stage, "ATTENTION");
            assert!(retry_at.is_none());
        } else {
            assert_eq!(stage, "RETRYING");
            assert!(retry_at.is_some());
            let waits: Vec<i32> = sqlx::query_scalar(
                "SELECT round(extract(epoch FROM (p.retry_at-r.completed_at))/60)::integer
                 FROM wallets.wallet_provisioning_requests r CROSS JOIN LATERAL
                   wallets.provisioning_retry(r.wallet_profile_id,r.asset_network_id) p
                 WHERE r.last_error_code='PROVIDER_RATE_LIMITED' AND r.completed_at > now()-interval '1 minute'")
                .fetch_all(&world.pool).await.unwrap();
            assert_eq!(waits, vec![5 * (1 << (attempt - 1)); 2]);
            sqlx::query("UPDATE wallets.wallet_provisioning_requests SET completed_at=completed_at-interval '2 hours' WHERE status='FAILED'")
                .execute(&world.pool).await.unwrap();
        }
    }
    let sim = sim.lock().unwrap();
    assert_eq!((sim.creations, sim.exports), (1, 0));
}

async fn legacy_wallet(
    world: &World,
    sim: &Shared,
    tag: u8,
) -> (Uuid, Uuid, Uuid, SimulatedWallet) {
    let (customer, profile) = world.customer(tag).await;
    sqlx::query(
        "UPDATE wallets.asset_networks m SET status='ENABLED', deposit_enabled=true
        FROM wallets.assets a WHERE a.id=m.asset_id AND a.symbol='USDT'",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    // Use the historic SQL interfaces to build the pre-upgrade record. No creation credential exists.
    let (key, polygon, solana) = wallet_keys(tag.into());
    let old = SimulatedWallet {
        id: format!("{tag:024x}"),
        name: format!("deypay-wal-{customer}"),
        key,
        addresses: json!({"POLYGON":polygon,"SOLANA":solana}),
    };
    let wallet: Uuid = sqlx::query_scalar("INSERT INTO custody.provider_wallets(provider_id,environment,customer_id,wallet_reference)
        SELECT id,'sandbox',$1,$2 FROM integrations.providers WHERE provider_code='ONSWITCH' RETURNING id")
        .bind(customer).bind(&old.name).fetch_one(&world.pool).await.unwrap();
    let lease = Uuid::from_u128(0x100b);
    sqlx::query("UPDATE custody.provider_wallets SET status='SUBMITTING', lease_token=$2,locked_until=now()+interval '1 minute'
        WHERE id=$1").bind(wallet).bind(lease).execute(&world.pool).await.unwrap();
    sqlx::query("SELECT custody.record_provider_wallet($1,$2,$3,$4,$5)")
        .bind(wallet)
        .bind(lease)
        .bind(&old.id)
        .bind(&old.addresses)
        .bind(vec![7u8; 32])
        .execute(&world.pool)
        .await
        .unwrap();
    let mut provider = sim.lock().unwrap();
    provider.wallets.push(old.clone());
    provider.export_missing = true;
    (customer, profile, wallet, old)
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_changed_provider_address_quarantines_the_existing_wallet(pool: PgPool) {
    let world = setup(pool).await;
    let (sim, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let signer = Provisioner::new(&vault, &api, 60);
    let (customer, profile, _, old) = legacy_wallet(&world, &sim, 15).await;
    sim.lock().unwrap().wallets[0].addresses["SOLANA"] = json!(wallet_keys(79).2);
    world.request(customer, profile, "solana").await;
    let request = world.open_request(profile, "solana").await;
    assert_eq!(
        signer.provision(request).await.unwrap(),
        Step::Failed("PROVIDER_WALLET_INCONSISTENT")
    );
    assert_eq!(world.provider_wallet(customer).await.1, Some(old.id));
    assert_eq!(signer.enqueue(50).await.unwrap(), 0);
    assert_eq!(sim.lock().unwrap().creations, 0);
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_legacy_created_wallet_without_a_key_reassesses_old_failures_and_binds_four_routes(
    pool: PgPool,
) {
    let world = setup(pool).await;
    let (sim, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let signer = Provisioner::new(&vault, &api, 60);
    let (customer, world_profile, wallet, old) = legacy_wallet(&world, &sim, 11).await;
    assert_eq!(signer.enqueue(50).await.unwrap(), 4);
    let legacy = world.open_request(world_profile, "solana").await;
    sqlx::query("SELECT wallets.begin_provisioning($1)")
        .bind(legacy)
        .execute(&world.pool)
        .await
        .unwrap();
    sqlx::query("SELECT custody.fail_wallet_provisioning($1,'INDEPENDENT_CONTROL_UNVERIFIED')")
        .bind(legacy)
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(signer.enqueue(50).await.unwrap(), 0);
    for count in [1, 0] {
        let marked: i32 = sqlx::query_scalar("SELECT custody.remediate_provider_bindings()")
            .fetch_one(&world.pool)
            .await
            .unwrap();
        assert_eq!(marked, count);
    }
    assert_eq!(signer.enqueue(50).await.unwrap(), 1);
    assert_eq!(signer.run_once(50).await.unwrap().attached, 4);
    assert_eq!(
        setup_status(&world, customer).await,
        ("READY".into(), 4, 4, true, None)
    );
    let unchanged:(String,String,String)=sqlx::query_as("SELECT status,external_wallet_id,wallet_reference FROM custody.provider_wallets WHERE id=$1")
        .bind(wallet).fetch_one(&world.pool).await.unwrap();
    assert_eq!(unchanged, ("CREATED".into(), old.id, old.name));
    assert_eq!(signer.enqueue(50).await.unwrap(), 0);
    let sim = sim.lock().unwrap();
    assert_eq!((sim.creations, sim.exports), (0, 0));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_legacy_polygon_key_survives_solana_recovery_and_serves_both_assets(pool: PgPool) {
    use deypay_custody::policy::{CustomerId, NetworkId};
    use deypay_custody::vault::ImportRequest;

    let world = setup(pool).await;
    let (sim, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let signer = Provisioner::new(&vault, &api, 60);
    let (customer, profile, wallet, old) = legacy_wallet(&world, &sim, 12).await;
    world.request(customer, profile, "polygon").await;
    let request = world.open_request(profile, "polygon").await;
    let mut tx = world.pool.begin().await.unwrap();
    sqlx::query("SELECT wallets.begin_provisioning($1)")
        .bind(request)
        .execute(&mut *tx)
        .await
        .unwrap();
    let (network, address): (Uuid, String) = sqlx::query_as(
        "SELECT network_id,address FROM custody.complete_wallet_provisioning($1,$2,NULL,$3,$4,$5)",
    )
    .bind(request)
    .bind(wallet)
    .bind(&old.id)
    .bind(&old.addresses)
    .bind(vec![7u8; 32])
    .fetch_one(&mut *tx)
    .await
    .unwrap();
    let format = KeyFormat::Secp256k1Hex;
    let key = parse_key(format, &old.key).unwrap();
    vault
        .import_in(
            &mut tx,
            &ImportRequest {
                customer: CustomerId::new(customer),
                network: NetworkId::new(network),
                address: &address,
                family: ChainFamily::Evm,
                import_reference: &format!("onswitch:{}:polygon", old.id),
            },
            format,
            &key,
        )
        .await
        .unwrap();
    sqlx::query("SELECT custody.confirm_wallet_provisioning($1)")
        .bind(request)
        .execute(&mut *tx)
        .await
        .unwrap();
    tx.commit().await.unwrap();
    let inventory = "SELECT id,ciphertext FROM custody.wallet_keys WHERE customer_id=$1";
    let before: Vec<(Uuid, Vec<u8>)> = sqlx::query_as(inventory)
        .bind(customer)
        .fetch_all(&world.pool)
        .await
        .unwrap();
    assert_eq!(before.len(), 1);
    assert_eq!(signer.enqueue(50).await.unwrap(), 3);
    let result = signer.run_once(50).await.unwrap();
    assert_eq!((result.attached, result.failed, result.errors), (3, 0, 0));
    assert_eq!(setup_status(&world, customer).await.0, "READY");
    assert_eq!(setup_status(&world, customer).await.2, 4);
    let after: Vec<(Uuid, Vec<u8>)> = sqlx::query_as(inventory)
        .bind(customer)
        .fetch_all(&world.pool)
        .await
        .unwrap();
    assert!(before == after, "legacy ciphertext or key identity changed");
    assert_eq!(world.provider_wallet(customer).await.1, Some(old.id));
    let sim = sim.lock().unwrap();
    assert_eq!((sim.creations, sim.exports), (0, 0));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_route_removed_during_attachment_keeps_the_captured_wallet_private(pool: PgPool) {
    let world = setup(pool).await;
    let (sim, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let signer = Provisioner::new(&vault, &api, 60);
    let (customer, profile) = world.customer(13).await;
    world.request(customer, profile, "polygon").await;
    // Exercise the registry change precisely between the provider record and
    // final address check, inside this disposable database only.
    sqlx::raw_sql("CREATE FUNCTION public.retire_fixture_mapping() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
        SET search_path=pg_catalog,pg_temp AS $$ BEGIN
            UPDATE integrations.provider_networks SET retired_at=now()
            WHERE provider_id=NEW.provider_id AND upper(provider_network_code)='POLYGON' AND retired_at IS NULL;
            RETURN NEW; END; $$;
        CREATE TRIGGER fixture_registry_change AFTER UPDATE ON custody.provider_wallets
        FOR EACH ROW WHEN (OLD.status <> 'CREATED' AND NEW.status='CREATED')
        EXECUTE FUNCTION public.retire_fixture_mapping();").execute(&world.pool).await.unwrap();
    assert_eq!(signer.run_once(1).await.unwrap().failed, 1);
    assert_eq!(
        world.provider_wallet(customer).await,
        ("UNKNOWN".into(), None)
    );
    let counts: (i64, i64) = sqlx::query_as(
        "SELECT (SELECT count(*) FROM custody.provider_credentials),
        (SELECT count(*) FROM wallets.wallet_addresses)",
    )
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(counts, (1, 0));
    let sim = sim.lock().unwrap();
    assert_eq!((sim.creations, sim.exports), (1, 0));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn approved_export_requires_matching_evm_and_is_single_use(pool: PgPool) {
    let world = setup(pool).await;
    let (sim, origin) = simulator().await;
    let (vault, api) = provisioner_parts(&world, &origin).await;
    let signer = Provisioner::new(&vault, &api, 60);
    let (_, _, wallet, old) = legacy_wallet(&world, &sim, 18).await;
    assert!(!signer.recover_approved().await.unwrap());
    for i in 0..3 {
        sqlx::query("INSERT INTO custody.provider_export_requests(approval_reference,provider_wallet_id) VALUES($1,$2)")
            .bind(format!("test-{i}")).bind(wallet).execute(&world.pool).await.unwrap();
        {
            let mut provider = sim.lock().unwrap();
            provider.export_missing = false;
            provider.wallets[0].key = if i == 0 {
                wallet_keys(30).0
            } else {
                old.key.clone()
            };
        }
        match i {
            0 => assert!(signer.recover_approved().await.is_err()),
            1 => assert!(signer.recover_approved().await.unwrap()),
            _ => assert!(!signer.recover_approved().await.unwrap()),
        }
        assert!(!signer.recover_approved().await.unwrap());
    }
    let count: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM custody.provider_credentials WHERE provider_wallet_id=$1",
    )
    .bind(wallet)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(count, 1);
    let provider = sim.lock().unwrap();
    assert_eq!((provider.creations, provider.exports), (0, 2));
}
