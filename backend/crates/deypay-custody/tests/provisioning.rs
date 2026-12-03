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
use deypay_custody::protector::software::TestSoftwareProtector;
use deypay_custody::provisioning::{Provisioner, Step};
use deypay_custody::vault::Vault;
use deypay_domain::custody::KeyAlgorithm;
use deypay_domain::wallet::ChainFamily;
use deypay_infrastructure::MIGRATOR;
use serde_json::{Value, json};
use sqlx::PgPool;
use sqlx::postgres::PgPoolOptions;
use std::sync::{Arc, Mutex};
use uuid::Uuid;

const SCRIPTS: [&str; 15] = [
    include_str!("../../../../infrastructure/postgres/ledger-roles.psql"),
    include_str!("../../../../infrastructure/postgres/wallet-roles.psql"),
    include_str!("../../../../infrastructure/postgres/payments-roles.psql"),
    include_str!("../../../../infrastructure/postgres/provider-roles.psql"),
    include_str!("../../../../infrastructure/postgres/deposit-roles.psql"),
    include_str!("../../../../infrastructure/postgres/custody-roles.psql"),
    include_str!("../../../../infrastructure/postgres/withdrawal-roles.psql"),
    include_str!("../../../../infrastructure/postgres/ledger-grants.psql"),
    include_str!("../../../../infrastructure/postgres/wallet-grants.psql"),
    include_str!("../../../../infrastructure/postgres/payments-grants.psql"),
    include_str!("../../../../infrastructure/postgres/provider-grants.psql"),
    include_str!("../../../../infrastructure/postgres/deposit-grants.psql"),
    include_str!("../../../../infrastructure/postgres/custody-grants.psql"),
    include_str!("../../../../infrastructure/postgres/withdrawal-grants.psql"),
    include_str!("../../../../infrastructure/postgres/stablecoin-registry.psql"),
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
            solana = wallet_keys(sim.keys + 1000).2;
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
    match sim.wallets.iter().find(|w| w.id == id) {
        Some(wallet) => envelope(record(wallet)),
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
async fn a_custodial_wallet_is_created_once_verified_and_its_keys_sealed(pool: PgPool) {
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

    // The key is sealed with AES-256-GCM and never stored in the clear.
    let (cipher, nonce, ciphertext, lifecycle): (String, Vec<u8>, Vec<u8>, String) = sqlx::query_as(
        "SELECT cipher, nonce, ciphertext, lifecycle FROM custody.wallet_keys WHERE address = $1",
    )
    .bind(&evm)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        (cipher.as_str(), nonce.len(), ciphertext.len()),
        ("AES256GCM", 12, 48)
    );
    assert_eq!(lifecycle, "IMPORTED_ENCRYPTED");
    let secret = [&[0u8; 31][..], &[1u8]].concat();
    assert!(
        !ciphertext
            .windows(32)
            .any(|window| window == secret.as_slice())
    );

    // The Solana address of the same wallet: no second wallet, the key is
    // exported again and must derive the Solana address before it is shown.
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
    let algorithm: String =
        sqlx::query_scalar("SELECT algorithm FROM custody.wallet_keys WHERE address = $1")
            .bind(&solana)
            .fetch_one(&world.pool)
            .await
            .unwrap();
    assert_eq!(algorithm, "ED25519");
    {
        let sim = simulator.lock().unwrap();
        assert_eq!((sim.creations, sim.exports, sim.wallets.len()), (1, 1, 1));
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
    // The next pass looks the wallet up by DEYPAY's name and exports its key.
    assert_eq!(
        provisioner.provision(request).await.unwrap(),
        Step::Attached
    );
    let (_, evm, _) = wallet_keys(1);
    assert_eq!(
        world.request(bob, wallet, "polygon").await,
        ("ACTIVE".into(), Some(evm))
    );
    let sim = simulator.lock().unwrap();
    assert_eq!((sim.creations, sim.exports, sim.wallets.len()), (1, 1, 1));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_key_that_does_not_control_the_address_is_refused(pool: PgPool) {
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
        Step::Failed("KEY_DOES_NOT_CONTROL_ADDRESS")
    );
    // The provider wallet is recorded; the Solana address is never shown and
    // no key is stored for it.
    assert_eq!(world.provider_wallet(carol).await.0, "CREATED");
    let attached: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM wallets.wallet_addresses WHERE wallet_profile_id = $1",
    )
    .bind(wallet)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(attached, 0);
    let keys: i64 = sqlx::query_scalar("SELECT count(*) FROM custody.wallet_keys")
        .fetch_one(&world.pool)
        .await
        .unwrap();
    assert_eq!(keys, 0);
    let failure: String = sqlx::query_scalar(
        "SELECT last_error_code FROM wallets.wallet_provisioning_requests WHERE id = $1",
    )
    .bind(request)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(failure, "KEY_DOES_NOT_CONTROL_ADDRESS");
    // The Polygon address of the same wallet is fine: its key controls it.
    world.request(carol, wallet, "polygon").await;
    assert_eq!(provisioner.run_once(10).await.unwrap().attached, 1);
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
    assert_eq!(
        provisioner.provision(request).await.unwrap(),
        Step::Deferred("DUPLICATE_PROVIDER_WALLETS")
    );
    assert_eq!(world.provider_wallet(dave).await.0, "REVIEW");
    // Further passes wait for the operator's choice.
    assert_eq!(provisioner.provision(request).await.unwrap(), Step::Skipped);
    assert_eq!(
        world.request(dave, wallet, "polygon").await,
        ("PENDING".into(), None)
    );
}
