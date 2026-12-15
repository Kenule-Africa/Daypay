//! Customer withdrawal and activity HTTP tests (IMP-P10-001/002/004/005/006/
//! 008, IMP-P15-001/003). Sessions come from the merged login routes; every
//! request runs as the restricted runtime role through the production session
//! guard. Registry, activation, fee, limit, ledger and custodial-wallet rows
//! are test fixtures written as the DBA or the custody signer would; nothing
//! here reaches a provider or a chain.
use super::login_sessions::RELEASE;
use super::profile_http::{customer, grants, login, role_pool};
use axum::{
    Router,
    body::{Body, to_bytes},
    http::{HeaderMap, Method, Request, StatusCode, header},
};
use deypay_auth::authorization::browser::BrowserAuth;
use deypay_auth::credentials::hashing::Argon2idHasher;
use deypay_auth::sessions::cookies::BrowserOrigin;
use deypay_auth::sessions::postgres::PgSessions;
use deypay_core::payments::withdrawals;
use deypay_shared::database::MIGRATOR;
use serde_json::{Value, json};
use sqlx::PgPool;
use tower::ServiceExt;
use uuid::Uuid;

const PIN: &str = "4829";
const ORIGIN: &str = "https://sandbox.example.test";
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
const POLYGON_USDC: &str = "0x3c499c542cef5e3811e1192ce70d8cc03d5c3359";
const RECIPIENT: &str = "0x2C7536E3605D9C16a7a3D7b1898e529396a65c23";
const RECIPIENT_CANONICAL: &str = "0x2c7536e3605d9c16a7a3d7b1898e529396a65c23";
const QUOTES: &str = "/api/v1/withdrawals/quotes";
const WITHDRAWALS: &str = "/api/v1/withdrawals";

async fn app(pool: &PgPool) -> sqlx::Result<Router> {
    grants(pool).await?;
    for script in SCRIPTS {
        sqlx::raw_sql(script).execute(pool).await?;
    }
    // A sandbox database with Polygon USDC enabled, the ledger activations and
    // platform accounts withdrawals need, and the provider capability.
    sqlx::raw_sql(
        "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox');
         UPDATE wallets.networks SET enabled = true, deposits_enabled = true, withdrawals_enabled = true
         WHERE code = 'polygon';
         UPDATE wallets.asset_networks m SET status = 'ENABLED', deposit_enabled = true, withdrawal_enabled = true
         FROM wallets.assets a, wallets.networks n
         WHERE a.id = m.asset_id AND n.id = m.network_id AND a.symbol = 'USDC' AND n.code = 'polygon';
         INSERT INTO ledger.capability_activations(capability, asset_id, approval_reference, max_operation_minor)
         SELECT c, a.id, 'TEST-FIXTURE', 1000000000000 FROM wallets.assets a,
             unnest(ARRAY['CUSTOMER_CREDIT','CUSTOMER_RESERVATION']) c WHERE a.symbol = 'USDC';
         INSERT INTO ledger.accounts(chart_code, account_type, normal_balance, negative_allowed, asset_id,
             owner_type, instance_key)
         SELECT c.code, c.account_type, c.normal_balance, c.negative_allowed, a.id, 'PLATFORM', v.instance
         FROM ledger.chart_accounts c, wallets.assets a,
              (VALUES ('1100','onswitch.polygon'), ('1170','onswitch.polygon'), ('4110','primary'),
                      ('5100','primary')) v(code, instance)
         WHERE c.code = v.code AND a.symbol = 'USDC';
         INSERT INTO integrations.provider_capabilities(provider_id, service, asset_id, network_id, environment,
             available, verification_level, evidence_reference)
         SELECT p.id, 'WALLET_TRANSFER', a.id, n.id, 'sandbox', true, 'DOCUMENTED', 'TEST-FIXTURE'
         FROM integrations.providers p, wallets.assets a, wallets.networks n
         WHERE p.provider_code = 'ONSWITCH' AND a.symbol = 'USDC' AND n.code = 'polygon';",
    )
    .execute(pool)
    .await?;
    // The provider worker's catalog check verifies the Polygon USDC mapping.
    let worker = role_pool(pool, "SET ROLE deypay_provider_worker").await?;
    sqlx::query("SELECT * FROM integrations.reconcile_provider_catalog('ONSWITCH', $1, $2)")
        .bind(
            json!([{"id": "polygon:usdc", "address": POLYGON_USDC, "decimals": 6, "chain_id": "137",
                      "wallet_supported": true}]),
        )
        .bind(vec![7u8; 32])
        .execute(&worker)
        .await?;
    let verifier = role_pool(pool, "SET ROLE deypay_auth").await?;
    let runtime = role_pool(pool, "SET ROLE deypay_app").await?;
    let auth = BrowserAuth::new(
        PgSessions::new(
            verifier.clone(),
            RELEASE.parse().unwrap(),
            [0x37; 32].into(),
        ),
        Argon2idHasher::new(32, 2, 1, 4).unwrap(),
        BrowserOrigin::parse(ORIGIN).unwrap(),
    );
    let confirmations = auth.confirmation_routes(
        deypay_core::transfers::routes::confirmation(
            deypay_core::transfers::routes::TransferApi::new(verifier.clone()),
        ),
        withdrawals::confirmation(withdrawals::WithdrawalApi::new(verifier)),
    );
    Ok(auth
        .routes()
        .merge(auth.pin_routes(false))
        .merge(confirmations)
        .merge(
            auth.protect(withdrawals::routes(withdrawals::WithdrawalApi::new(
                runtime,
            ))),
        ))
}

/// The approved fee schedule (0.05 + 0.1 %, fixed 0.20 network fee), the
/// limits and the Polygon USDC execution activation.
async fn configure(pool: &PgPool) {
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
    .execute(pool)
    .await
    .unwrap();
}

/// A KYC-approved, signed-in customer holding `funds` USDC minor units and a
/// created custodial OnSwitch wallet (written as the custody signer would).
async fn funded_customer(
    pool: &PgPool,
    app: &Router,
    name: &str,
    tag: u8,
    funds: u64,
) -> (Uuid, String) {
    let id = customer(pool, name).await.unwrap();
    sqlx::query("UPDATE identity.users SET status = 'KYC_APPROVED' WHERE id = $1")
        .bind(id)
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("SELECT wallets.initialize_customer_wallets($1)")
        .bind(id)
        .execute(pool)
        .await
        .unwrap();
    if funds > 0 {
        sqlx::query(
        "SELECT * FROM ledger.post_journal('TEST_FUNDING', $1, 'TEST_FUNDING', NULL,
             ARRAY[(SELECT a.id FROM ledger.accounts a WHERE a.chart_code = '1100' AND a.instance_key = 'onswitch.polygon'),
                   (SELECT c.available_account_id FROM wallets.assets s, ledger.customer_accounts($2, s.id) c
                    WHERE s.symbol = 'USDC')],
             ARRAY[(SELECT id FROM wallets.assets WHERE symbol = 'USDC'), (SELECT id FROM wallets.assets WHERE symbol = 'USDC')],
             ARRAY['DEBIT','CREDIT'], ARRAY[$3, $3], 'fixture', 'SYSTEM', NULL, NULL)",
    )
    .bind(format!("funding-{name}"))
    .bind(id)
    .bind(funds.to_string())
    .execute(pool)
    .await
    .unwrap();
    }
    let lease = Uuid::from_u128(0x1EA5E + u128::from(tag));
    sqlx::query(
        "INSERT INTO custody.provider_wallets(provider_id, environment, customer_id, wallet_reference)
         SELECT p.id, 'sandbox', $1, 'deypay-wal-' || gen_random_uuid() FROM integrations.providers p
         WHERE p.provider_code = 'ONSWITCH'",
    )
    .bind(id)
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE custody.provider_wallets SET status = 'SUBMITTING', lease_token = $2,
             locked_until = now() + interval '1 minute', attempt_count = 1, dispatched_at = now()
         WHERE customer_id = $1",
    )
    .bind(id)
    .bind(lease)
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "SELECT custody.record_provider_wallet(pw.id, $2, $3, $4, $5) FROM custody.provider_wallets pw
         WHERE pw.customer_id = $1",
    )
    .bind(id)
    .bind(lease)
    .bind(format!("{:024x}", 0x68d4_0000_u128 + u128::from(tag)))
    .bind(json!({"POLYGON": format!("0x{:040x}", 0x000B_0B00_u128 + u128::from(tag))}))
    .bind(vec![tag; 32])
    .execute(pool)
    .await
    .unwrap();
    let cookie = login(app, name).await;
    // Every debit confirmation needs the customer's transaction PIN (DEC-055).
    let (status, _, _) = call(
        app,
        Method::POST,
        "/api/v1/auth/transaction-pin",
        Some(&cookie),
        &[],
        Some(json!({"pin": PIN})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    (id, cookie)
}

async fn call(
    app: &Router,
    method: Method,
    path: &str,
    cookie: Option<&str>,
    headers: &[(&str, &str)],
    body: Option<Value>,
) -> (StatusCode, HeaderMap, Value) {
    let mut req = Request::builder().method(method.clone()).uri(path);
    if method != Method::GET {
        req = req.header(header::ORIGIN, ORIGIN);
    }
    if let Some(cookie) = cookie {
        req = req.header(header::COOKIE, cookie);
    }
    for (name, value) in headers {
        req = req.header(*name, *value);
    }
    let req = match body {
        Some(body) => req
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(body.to_string())),
        None => req.body(Body::empty()),
    };
    let res = app.clone().oneshot(req.unwrap()).await.unwrap();
    let status = res.status();
    let headers = res.headers().clone();
    assert_eq!(headers[header::CACHE_CONTROL], "no-store", "{path}");
    let bytes = to_bytes(res.into_body(), 1 << 20).await.unwrap();
    (status, headers, serde_json::from_slice(&bytes).unwrap())
}

fn code(body: &Value) -> &str {
    body["error"]["code"].as_str().unwrap()
}

fn keys(value: &Value) -> Vec<&str> {
    let mut keys: Vec<&str> = value
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    keys.sort_unstable();
    keys
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn withdrawal_routes_require_a_customer_session(pool: PgPool) -> sqlx::Result<()> {
    let app = app(&pool).await?;
    let id = Uuid::from_u128(7);
    for (method, path) in [
        (Method::POST, QUOTES.to_owned()),
        (
            Method::POST,
            format!("/api/v1/withdrawals/authorizations/{id}/confirm"),
        ),
        (Method::POST, WITHDRAWALS.to_owned()),
        (Method::GET, WITHDRAWALS.to_owned()),
        (Method::GET, format!("{WITHDRAWALS}/{id}")),
        (Method::POST, format!("{WITHDRAWALS}/{id}/cancel")),
        (Method::GET, "/api/v1/activity".to_owned()),
    ] {
        for cookie in [None, Some("__Host-deypay_session=00")] {
            let body = (method == Method::POST).then(|| json!({}));
            let (status, _, body) = call(&app, method.clone(), &path, cookie, &[], body).await;
            assert_eq!(
                (status, code(&body)),
                (StatusCode::UNAUTHORIZED, "AUTHENTICATION_REQUIRED"),
                "{method} {path}"
            );
        }
    }
    Ok(())
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_withdrawal_is_quoted_confirmed_accepted_once_and_cancelled_over_http(
    pool: PgPool,
) -> sqlx::Result<()> {
    let app = app(&pool).await?;
    let (alice, alice_cookie) = funded_customer(&pool, &app, "withdrawalice", 1, 100_000_000).await;
    let (_, bob_cookie) = funded_customer(&pool, &app, "withdrawbob", 2, 0).await;
    let alice_cookie = Some(alice_cookie.as_str());
    let bob_cookie = Some(bob_cookie.as_str());
    let request = json!({"asset": "USDC", "network": "polygon", "destination_address": RECIPIENT, "amount": "10"});

    // Closed until every approval exists.
    let (status, _, body) = call(
        &app,
        Method::POST,
        QUOTES,
        alice_cookie,
        &[],
        Some(request.clone()),
    )
    .await;
    assert_eq!(
        (status, code(&body)),
        (StatusCode::FORBIDDEN, "WITHDRAWALS_NOT_ENABLED")
    );
    configure(&pool).await;

    // Only the four documented fields, and a valid address for the network.
    let mut extra = request.clone();
    extra["fee"] = json!("0");
    let (status, _, body) = call(&app, Method::POST, QUOTES, alice_cookie, &[], Some(extra)).await;
    assert_eq!(
        (status, code(&body)),
        (StatusCode::BAD_REQUEST, "VALIDATION_ERROR")
    );
    let mut bad = request.clone();
    bad["destination_address"] = json!("0xnot-an-address");
    let (status, _, body) = call(&app, Method::POST, QUOTES, alice_cookie, &[], Some(bad)).await;
    assert_eq!(
        (status, code(&body)),
        (StatusCode::UNPROCESSABLE_ENTITY, "INVALID_ADDRESS")
    );

    // The quote: exact terms, bound to a confirmation challenge.
    let (status, _, quote) =
        call(&app, Method::POST, QUOTES, alice_cookie, &[], Some(request)).await;
    assert_eq!(status, StatusCode::CREATED, "{quote}");
    let quote = &quote["data"];
    assert_eq!(
        keys(quote),
        [
            "challenge_id",
            "expires_at",
            "operation_type",
            "quote_id",
            "terms",
            "verification_method"
        ]
    );
    assert_eq!(
        (&quote["operation_type"], &quote["verification_method"]),
        (&json!("withdrawal"), &json!("confirmation"))
    );
    let terms = &quote["terms"];
    for (field, value) in [
        ("asset", "USDC"),
        ("network", "polygon"),
        ("chain_family", "evm"),
        ("destination_address", RECIPIENT_CANONICAL),
        ("amount", "10.000000"),
        ("network_fee", "0.200000"),
        ("service_fee", "0.060000"),
        ("total", "10.260000"),
        ("receive", "10.000000"),
        ("available", "100.000000"),
    ] {
        assert_eq!(terms[field], json!(value), "{field}");
    }
    let challenge = quote["challenge_id"].as_str().unwrap();
    let quote_id = quote["quote_id"].as_str().unwrap();
    let confirm = format!("/api/v1/withdrawals/authorizations/{challenge}/confirm");

    // Another customer cannot confirm it; the body must be exactly {"confirm": true}.
    let (status, _, body) = call(
        &app,
        Method::POST,
        &confirm,
        bob_cookie,
        &[],
        Some(json!({"confirm": true, "pin": PIN})),
    )
    .await;
    assert_eq!(
        (status, code(&body)),
        (StatusCode::FORBIDDEN, "AUTHORIZATION_INVALID")
    );
    let (status, _, body) = call(
        &app,
        Method::POST,
        &confirm,
        alice_cookie,
        &[],
        Some(json!({"confirm": false, "pin": PIN})),
    )
    .await;
    assert_eq!(
        (status, code(&body)),
        (StatusCode::BAD_REQUEST, "VALIDATION_ERROR")
    );
    let (status, _, proof) = call(
        &app,
        Method::POST,
        &confirm,
        alice_cookie,
        &[],
        Some(json!({"confirm": true, "pin": PIN})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let token = proof["data"]["authorization_token"]
        .as_str()
        .unwrap()
        .to_owned();

    // Submission: an Idempotency-Key is required; the same request replays.
    let submit = json!({"quote_id": quote_id, "authorization_token": token});
    let (status, _, body) = call(
        &app,
        Method::POST,
        WITHDRAWALS,
        alice_cookie,
        &[],
        Some(submit.clone()),
    )
    .await;
    assert_eq!(
        (status, code(&body)),
        (StatusCode::BAD_REQUEST, "VALIDATION_ERROR")
    );
    let key = [("Idempotency-Key", "http-withdrawal-0001")];
    let (status, headers, accepted) = call(
        &app,
        Method::POST,
        WITHDRAWALS,
        alice_cookie,
        &key,
        Some(submit.clone()),
    )
    .await;
    assert_eq!(status, StatusCode::ACCEPTED, "{accepted}");
    assert!(headers.get("idempotency-replayed").is_none());
    let withdrawal = &accepted["data"];
    assert_eq!(
        keys(withdrawal),
        [
            "amount",
            "asset",
            "cancellable",
            "chain_family",
            "completed_at",
            "created_at",
            "destination_address",
            "explorer_url",
            "failure_code",
            "id",
            "network",
            "network_fee",
            "network_name",
            "recipient_username",
            "reference",
            "service_fee",
            "stage",
            "submitted_at",
            "total",
            "transaction_hash",
            "type",
            "updated_at",
        ],
        "no internal status, review reason or provider fields"
    );
    // An external withdrawal names no DEYPAY recipient.
    assert!(withdrawal["recipient_username"].is_null());
    assert_eq!(
        (
            &withdrawal["stage"],
            &withdrawal["cancellable"],
            &withdrawal["total"]
        ),
        (&json!("pending"), &json!(true), &json!("10.260000"))
    );
    let id = withdrawal["id"].as_str().unwrap().to_owned();
    let (status, headers, replay) = call(
        &app,
        Method::POST,
        WITHDRAWALS,
        alice_cookie,
        &key,
        Some(submit),
    )
    .await;
    assert_eq!(status, StatusCode::ACCEPTED);
    assert_eq!(headers["idempotency-replayed"], "true");
    assert_eq!(replay["data"]["id"], json!(id));
    let reserved: (String, String) =
        sqlx::query_as("SELECT available_minor, reserved_minor FROM wallets.assets s, ledger.customer_balance($1, s.id) WHERE s.symbol = 'USDC'")
            .bind(alice)
            .fetch_one(&pool)
            .await?;
    assert_eq!(reserved, ("89740000".to_owned(), "10260000".to_owned()));

    // Owners see it in history, detail and activity; nobody else does.
    let (status, _, list) = call(&app, Method::GET, WITHDRAWALS, alice_cookie, &[], None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(list["data"].as_array().unwrap().len(), 1);
    assert_eq!(list["meta"]["next_cursor"], Value::Null);
    let detail_path = format!("{WITHDRAWALS}/{id}");
    let (status, _, detail) = call(&app, Method::GET, &detail_path, alice_cookie, &[], None).await;
    assert_eq!(
        (status, &detail["data"]["id"]),
        (StatusCode::OK, &json!(id))
    );
    for path in [
        detail_path.clone(),
        format!("{WITHDRAWALS}/{}", Uuid::from_u128(9)),
        format!("{WITHDRAWALS}/not-a-withdrawal"),
    ] {
        let (status, _, body) = call(&app, Method::GET, &path, bob_cookie, &[], None).await;
        assert_eq!(
            (status, code(&body)),
            (StatusCode::NOT_FOUND, "TRANSACTION_NOT_FOUND"),
            "{path}"
        );
    }
    let (_, _, activity) = call(
        &app,
        Method::GET,
        "/api/v1/activity",
        alice_cookie,
        &[],
        None,
    )
    .await;
    let entry = &activity["data"][0];
    assert_eq!(activity["data"].as_array().unwrap().len(), 1);
    for (field, value) in [
        ("id", id.as_str()),
        ("type", "withdrawal"),
        ("direction", "out"),
        ("status", "pending"),
        ("asset", "USDC"),
        ("network", "polygon"),
        ("amount", "10.000000"),
        ("fee", "0.260000"),
        ("counterparty", RECIPIENT_CANONICAL),
    ] {
        assert_eq!(entry[field], json!(value), "{field}");
    }
    assert_eq!(activity["meta"]["next"], Value::Null);
    let (_, _, theirs) = call(&app, Method::GET, "/api/v1/activity", bob_cookie, &[], None).await;
    assert_eq!(theirs["data"], json!([]));

    // Paging rules.
    for query in [
        format!("{WITHDRAWALS}?limit=0"),
        format!("{WITHDRAWALS}?status=pending"),
        "/api/v1/activity?before=2026-12-04T00:00:00Z".to_owned(),
        "/api/v1/activity?limit=101".to_owned(),
    ] {
        let (status, _, body) = call(&app, Method::GET, &query, alice_cookie, &[], None).await;
        assert_eq!(
            (status, code(&body)),
            (StatusCode::BAD_REQUEST, "VALIDATION_ERROR"),
            "{query}"
        );
    }

    // Cancellation before submission releases the reservation, once.
    let cancel = format!("{WITHDRAWALS}/{id}/cancel");
    let (status, _, _) = call(
        &app,
        Method::POST,
        &cancel,
        bob_cookie,
        &[],
        Some(json!({})),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    let (status, _, cancelled) = call(
        &app,
        Method::POST,
        &cancel,
        alice_cookie,
        &[],
        Some(json!({})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        (
            &cancelled["data"]["stage"],
            &cancelled["data"]["cancellable"]
        ),
        (&json!("cancelled"), &json!(false))
    );
    // A repeated cancellation returns the same cancelled withdrawal; the
    // reservation is released once (the balance is checked below).
    let (status, _, again) = call(
        &app,
        Method::POST,
        &cancel,
        alice_cookie,
        &[],
        Some(json!({})),
    )
    .await;
    assert_eq!(
        (status, &again["data"]["stage"]),
        (StatusCode::OK, &json!("cancelled"))
    );
    let (_, _, activity) = call(
        &app,
        Method::GET,
        "/api/v1/activity",
        alice_cookie,
        &[],
        None,
    )
    .await;
    assert_eq!(activity["data"][0]["status"], json!("cancelled"));
    let released: (String, String) =
        sqlx::query_as("SELECT available_minor, reserved_minor FROM wallets.assets s, ledger.customer_balance($1, s.id) WHERE s.symbol = 'USDC'")
            .bind(alice)
            .fetch_one(&pool)
            .await?;
    assert_eq!(released, ("100000000".to_owned(), "0".to_owned()));
    Ok(())
}
