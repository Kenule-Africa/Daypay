//! Customer deposit HTTP tests (IMP-P9-008/010). Sessions come from the merged
//! login routes and deposits are read as the restricted runtime role. Deposits
//! are created through the production chain-evidence function with fixture
//! registry rows (test data, not provider or chain evidence); nothing here is
//! credited.
use super::login_sessions::RELEASE;
use super::profile_http::{customer, grants, login, role_pool};
use axum::{
    Router,
    body::{Body, to_bytes},
    http::{Request, StatusCode, header},
};
use deypay_auth::authorization::browser::BrowserAuth;
use deypay_auth::credentials::hashing::Argon2idHasher;
use deypay_auth::sessions::cookies::BrowserOrigin;
use deypay_auth::sessions::postgres::PgSessions;
use deypay_core::wallets::deposits;
use deypay_shared::database::MIGRATOR;
use serde_json::Value;
use sqlx::PgPool;
use tower::ServiceExt;
use uuid::Uuid;

const ORIGIN: &str = "https://sandbox.example.test";
const SCRIPTS: [&str; 10] = [
    include_str!("../../../../infrastructure/postgres/ledger-roles.psql"),
    include_str!("../../../../infrastructure/postgres/wallet-roles.psql"),
    include_str!("../../../../infrastructure/postgres/payments-roles.psql"),
    include_str!("../../../../infrastructure/postgres/provider-roles.psql"),
    include_str!("../../../../infrastructure/postgres/deposit-roles.psql"),
    include_str!("../../../../infrastructure/postgres/ledger-grants.psql"),
    include_str!("../../../../infrastructure/postgres/wallet-grants.psql"),
    include_str!("../../../../infrastructure/postgres/payments-grants.psql"),
    include_str!("../../../../infrastructure/postgres/provider-grants.psql"),
    include_str!("../../../../infrastructure/postgres/deposit-grants.psql"),
];
const USDC: &str = "0x3c499c542cef5e3811e1192ce70d8cc03d5c3359";

async fn app(pool: &PgPool) -> sqlx::Result<Router> {
    grants(pool).await?;
    for script in SCRIPTS {
        sqlx::raw_sql(script).execute(pool).await?;
    }
    sqlx::raw_sql(&format!(
        "INSERT INTO wallets.networks(code, name, chain_family, chain_identifier, enabled, deposits_enabled,
             required_confirmations, confirmation_policy_reference, evidence_reference)
         VALUES ('polygon', 'Polygon', 'EVM', '137', true, true, 3, 'TEST-FIXTURE', 'TEST-FIXTURE');
         INSERT INTO wallets.asset_networks(asset_id, network_id, token_contract, token_decimals, deposit_enabled,
             status, verification_status, evidence_reference, verified_at)
         SELECT a.id, n.id, '{USDC}', 6, true, 'ENABLED', 'VERIFIED', 'TEST-FIXTURE', now()
         FROM wallets.assets a, wallets.networks n WHERE a.symbol = 'USDC' AND n.code = 'polygon';"
    ))
    .execute(pool)
    .await?;
    let verifier = role_pool(pool, "SET ROLE deypay_auth").await?;
    let runtime = role_pool(pool, "SET ROLE deypay_app").await?;
    let auth = BrowserAuth::new(
        PgSessions::new(verifier, RELEASE.parse().unwrap(), [0x37; 32].into()),
        Argon2idHasher::new(32, 2, 1, 4).unwrap(),
        BrowserOrigin::parse(ORIGIN).unwrap(),
    );
    Ok(auth
        .routes()
        .merge(auth.protect(deposits::routes(deposits::DepositApi::new(runtime)))))
}

/// The customer's verified USDC address on the fixture network.
async fn address(pool: &PgPool, customer: Uuid, address: &str) {
    sqlx::query("SELECT wallets.initialize_customer_wallets($1)")
        .bind(customer)
        .execute(pool)
        .await
        .unwrap();
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO wallets.wallet_addresses(wallet_profile_id, asset_id, asset_network_id, network_id, provider_id,
             address, status)
         SELECT w.id, w.asset_id, an.id, an.network_id, (SELECT id FROM integrations.providers WHERE provider_code = 'ONSWITCH'),
             $2, 'PENDING_VERIFICATION'
         FROM wallets.wallet_profiles w JOIN wallets.asset_networks an ON an.asset_id = w.asset_id
         WHERE w.user_id = $1 AND w.asset_symbol = 'USDC'
         RETURNING id",
    )
    .bind(customer)
    .bind(address)
    .fetch_one(pool)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE wallets.wallet_addresses SET status = 'ACTIVE', verification_status = 'VERIFIED', verified_at = now(),
             activated_at = now(), evidence_reference = 'TEST-FIXTURE', evidence_sha256 = sha256('fixture'::bytea)
         WHERE id = $1",
    )
    .bind(id)
    .execute(pool)
    .await
    .unwrap();
}

/// Chain evidence for one transfer, recorded as the observer role would.
async fn observe(
    pool: &PgPool,
    tx: u64,
    index: &str,
    to: &str,
    amount: &str,
    confirmations: i32,
) -> Uuid {
    let mut conn = pool.begin().await.unwrap();
    sqlx::query("SET LOCAL ROLE deypay_deposit_observer")
        .execute(&mut *conn)
        .await
        .unwrap();
    let id: Uuid = sqlx::query_scalar(
        "SELECT deposit_id FROM deposits.record_chain_transfer('polygon', $1, $2, $3, $4, NULL, $5, '100', $6, true,
             'fixture', sha256('fixture'::bytea), now())",
    )
    .bind(format!("0x{tx:064x}"))
    .bind(index)
    .bind(USDC)
    .bind(to)
    .bind(amount)
    .bind(confirmations)
    .fetch_one(&mut *conn)
    .await
    .unwrap();
    conn.commit().await.unwrap();
    id
}

async fn get(app: &Router, path: &str, cookie: Option<&str>) -> (StatusCode, Value) {
    let mut req = Request::get(path);
    if let Some(cookie) = cookie {
        req = req.header(header::COOKIE, cookie);
    }
    let res = app
        .clone()
        .oneshot(req.body(Body::empty()).unwrap())
        .await
        .unwrap();
    let status = res.status();
    assert_eq!(res.headers()[header::CACHE_CONTROL], "no-store", "{path}");
    let bytes = to_bytes(res.into_body(), 1 << 20).await.unwrap();
    (status, serde_json::from_slice(&bytes).unwrap())
}

fn code(body: &Value) -> &str {
    body["error"]["code"].as_str().unwrap()
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn deposit_routes_require_a_customer_session(pool: PgPool) -> sqlx::Result<()> {
    let app = app(&pool).await?;
    for path in [
        "/api/v1/deposits".to_owned(),
        format!("/api/v1/deposits/{}", Uuid::from_u128(7)),
    ] {
        for cookie in [None, Some("__Host-deypay_session=00")] {
            let (status, body) = get(&app, &path, cookie).await;
            assert_eq!(
                (status, code(&body)),
                (StatusCode::UNAUTHORIZED, "AUTHENTICATION_REQUIRED"),
                "{path}"
            );
        }
    }
    Ok(())
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn customers_see_only_their_own_deposits_with_public_states(
    pool: PgPool,
) -> sqlx::Result<()> {
    let app = app(&pool).await?;
    let alice = customer(&pool, "depositalice").await?;
    let bob = customer(&pool, "depositbob").await?;
    let alice_addr = "0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f";
    address(&pool, alice, alice_addr).await;
    address(&pool, bob, "0x6d5d1c6f3e4a7b2c9f0e8d7c6b5a4f3e2d1c0b9b").await;
    let final_deposit = observe(&pool, 1, "log:1", alice_addr, "12500000", 5).await;
    let confirming = observe(&pool, 2, "log:0", alice_addr, "1000000", 1).await;
    let held = observe(&pool, 3, "log:2", alice_addr, "3000000", 1).await;
    observe(&pool, 3, "log:2", alice_addr, "3000001", 1).await;
    let bobs = observe(
        &pool,
        4,
        "log:0",
        "0x6d5d1c6f3e4a7b2c9f0e8d7c6b5a4f3e2d1c0b9b",
        "1",
        1,
    )
    .await;
    let alice_cookie = login(&app, "depositalice").await;
    let bob_cookie = login(&app, "depositbob").await;

    let (status, first) = get(&app, "/api/v1/deposits?limit=2", Some(&alice_cookie)).await;
    assert_eq!(status, StatusCode::OK);
    let page: Vec<&str> = first["data"]
        .as_array()
        .unwrap()
        .iter()
        .map(|d| d["id"].as_str().unwrap())
        .collect();
    assert_eq!(page, [held.to_string(), confirming.to_string()]);
    let cursor = first["meta"]["next_cursor"].as_str().unwrap();
    assert_eq!(cursor, confirming.to_string());
    let (_, second) = get(
        &app,
        &format!("/api/v1/deposits?limit=2&cursor={cursor}"),
        Some(&alice_cookie),
    )
    .await;
    assert_eq!(second["data"].as_array().unwrap().len(), 1);
    assert_eq!(second["meta"]["next_cursor"], Value::Null);

    let shown = &second["data"][0];
    let mut keys: Vec<&str> = shown
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    keys.sort_unstable();
    assert_eq!(
        keys,
        [
            "address",
            "amount",
            "asset",
            "chain_family",
            "confirmations",
            "credited_at",
            "detected_at",
            "id",
            "memo",
            "network",
            "network_name",
            "reference",
            "required_confirmations",
            "stage",
            "status",
            "transaction_hash",
            "type",
            "updated_at",
        ],
        "no internal review, screening or ledger fields"
    );
    assert_eq!(shown["id"], final_deposit.to_string());
    assert_eq!(
        (&shown["status"], &shown["stage"], &shown["amount"]),
        (
            &Value::from("pending"),
            &Value::from("checking"),
            &Value::from("12.500000")
        )
    );
    assert_eq!(
        (&shown["address"], &shown["asset"], &shown["network"]),
        (
            &Value::from(alice_addr),
            &Value::from("USDC"),
            &Value::from("polygon")
        )
    );
    assert_eq!(shown["transaction_hash"], format!("0x{:064x}", 1));
    assert_eq!(
        (&shown["required_confirmations"], &shown["credited_at"]),
        (&Value::from(3), &Value::Null)
    );

    let (_, detail) = get(
        &app,
        &format!("/api/v1/deposits/{held}"),
        Some(&alice_cookie),
    )
    .await;
    assert_eq!(
        (&detail["data"]["status"], &detail["data"]["stage"]),
        (&Value::from("under_review"), &Value::from("under_review"))
    );
    let (_, detail) = get(
        &app,
        &format!("/api/v1/deposits/{confirming}"),
        Some(&alice_cookie),
    )
    .await;
    assert_eq!(
        (&detail["data"]["stage"], &detail["data"]["confirmations"]),
        (&Value::from("confirming"), &Value::from(1))
    );

    // Another customer's, unknown and malformed deposits look the same.
    for path in [
        format!("/api/v1/deposits/{final_deposit}"),
        format!("/api/v1/deposits/{}", Uuid::from_u128(9)),
        "/api/v1/deposits/not-a-deposit".to_owned(),
    ] {
        let (status, body) = get(&app, &path, Some(&bob_cookie)).await;
        assert_eq!(
            (status, code(&body)),
            (StatusCode::NOT_FOUND, "TRANSACTION_NOT_FOUND"),
            "{path}"
        );
    }
    let (_, own) = get(&app, "/api/v1/deposits", Some(&bob_cookie)).await;
    assert_eq!(own["data"].as_array().unwrap().len(), 1);
    assert_eq!(own["data"][0]["id"], bobs.to_string());
    // A foreign cursor and any other query are refused.
    for query in [
        format!("cursor={final_deposit}"),
        "limit=0".into(),
        "limit=101".into(),
        "status=pending".into(),
    ] {
        let (status, body) = get(
            &app,
            &format!("/api/v1/deposits?{query}"),
            Some(&bob_cookie),
        )
        .await;
        assert_eq!(
            (status, code(&body)),
            (StatusCode::BAD_REQUEST, "VALIDATION_ERROR"),
            "{query}"
        );
    }
    Ok(())
}
