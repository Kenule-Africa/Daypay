//! Customer wallet HTTP tests (IMP-P6-006/009/010). Sessions come from the
//! merged login routes; wallet persistence runs as the restricted runtime
//! role, and balances are posted through the ledger's poster role.
use super::login_sessions::RELEASE;
use super::profile_http::{customer, grants, login, role_pool};
use axum::{
    Router,
    body::{Body, to_bytes},
    http::{Method, Request, StatusCode, header},
    response::Response,
};
use deypay_auth::authorization::browser::BrowserAuth;
use deypay_auth::credentials::hashing::Argon2idHasher;
use deypay_auth::sessions::cookies::BrowserOrigin;
use deypay_auth::sessions::postgres::PgSessions;
use deypay_core::wallets::routes as wallets;
use deypay_shared::database::MIGRATOR;
use serde_json::{Value, json};
use sqlx::PgPool;
use tower::ServiceExt;
use uuid::Uuid;

const ORIGIN: &str = "https://sandbox.example.test";
const SCRIPTS: [&str; 4] = [
    include_str!("../../../../infrastructure/postgres/ledger-roles.psql"),
    include_str!("../../../../infrastructure/postgres/wallet-roles.psql"),
    include_str!("../../../../infrastructure/postgres/ledger-grants.psql"),
    include_str!("../../../../infrastructure/postgres/wallet-grants.psql"),
];

async fn app(pool: &PgPool) -> sqlx::Result<(Router, PgPool)> {
    grants(pool).await?;
    for script in SCRIPTS {
        sqlx::raw_sql(script).execute(pool).await?;
    }
    let verifier = role_pool(pool, "SET ROLE deypay_auth").await?;
    let runtime = role_pool(pool, "SET ROLE deypay_app").await?;
    let auth = BrowserAuth::new(
        PgSessions::new(verifier, RELEASE.parse().unwrap(), [0x37; 32].into()),
        Argon2idHasher::new(32, 2, 1, 4).unwrap(),
        BrowserOrigin::parse(ORIGIN).unwrap(),
    );
    let routes = auth
        .routes()
        .merge(auth.protect(wallets::routes(wallets::WalletApi::new(runtime.clone()))));
    Ok((routes, runtime))
}

async fn send(
    app: &Router,
    method: Method,
    path: &str,
    cookie: Option<&str>,
    body: Option<Value>,
) -> Response {
    let mut req = Request::builder().method(method.clone()).uri(path);
    if method != Method::GET {
        req = req.header(header::ORIGIN, ORIGIN);
    }
    if let Some(cookie) = cookie {
        req = req.header(header::COOKIE, cookie);
    }
    let req = match body {
        Some(body) => req
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(body.to_string())),
        None => req.body(Body::empty()),
    };
    app.clone().oneshot(req.unwrap()).await.unwrap()
}

async fn call(
    app: &Router,
    method: Method,
    path: &str,
    cookie: Option<&str>,
    body: Option<Value>,
) -> (StatusCode, Value) {
    let res = send(app, method, path, cookie, body).await;
    let status = res.status();
    assert_eq!(res.headers()[header::CACHE_CONTROL], "no-store", "{path}");
    let bytes = to_bytes(res.into_body(), 1 << 20).await.unwrap();
    (status, serde_json::from_slice(&bytes).unwrap())
}

async fn get(app: &Router, path: &str, cookie: Option<&str>) -> (StatusCode, Value) {
    call(app, Method::GET, path, cookie, None).await
}

fn code(body: &Value) -> &str {
    body["error"]["code"].as_str().unwrap()
}

/// Credits a verified deposit through the ledger's poster role.
pub(super) async fn deposit(pool: &PgPool, customer: Uuid, symbol: &str, minor: &str) {
    sqlx::raw_sql(&format!(
        "INSERT INTO ledger.capability_activations(capability, asset_id, approval_reference, max_operation_minor)
         SELECT 'CUSTOMER_CREDIT', id, 'TEST-FIXTURE', 1000000000000 FROM wallets.assets WHERE symbol = '{symbol}'
         ON CONFLICT DO NOTHING;
         INSERT INTO ledger.accounts(chart_code, account_type, normal_balance, negative_allowed, asset_id, owner_type)
         SELECT '1100', 'ASSET', 'DEBIT', false, id, 'PLATFORM' FROM wallets.assets WHERE symbol = '{symbol}'
         ON CONFLICT DO NOTHING;"
    ))
    .execute(pool)
    .await
    .unwrap();
    // Resolved as the administrator: the poster role reads no ledger tables.
    let (custody, available, asset): (Uuid, Uuid, Uuid) = sqlx::query_as(
        "SELECT (SELECT a.id FROM ledger.accounts a WHERE a.chart_code = '1100' AND a.asset_id = s.id),
                (SELECT a.id FROM ledger.accounts a WHERE a.owner_id = $1 AND a.customer_role = 'AVAILABLE'
                    AND a.asset_id = s.id),
                s.id
         FROM wallets.assets s WHERE s.symbol = $2",
    )
    .bind(customer)
    .bind(symbol)
    .fetch_one(pool)
    .await
    .unwrap();
    let mut tx = pool.begin().await.unwrap();
    sqlx::query("SET LOCAL ROLE deypay_ledger_poster")
        .execute(&mut *tx)
        .await
        .unwrap();
    sqlx::query(
        "SELECT * FROM ledger.post_journal('DEPOSIT_CONFIRMED', $1, 'RECOGNITION', NULL,
             ARRAY[$2, $3]::uuid[], ARRAY[$4, $4]::uuid[], ARRAY['DEBIT','CREDIT'], ARRAY[$5, $5],
             NULL, 'SYSTEM', NULL, NULL)",
    )
    .bind(format!("chain:http:{customer}"))
    .bind(custody)
    .bind(available)
    .bind(asset)
    .bind(minor)
    .execute(&mut *tx)
    .await
    .unwrap();
    tx.commit().await.unwrap();
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn wallet_routes_require_a_customer_session(pool: PgPool) -> sqlx::Result<()> {
    let (app, _) = app(&pool).await?;
    let wallet = Uuid::from_u128(7);
    for path in [
        "/api/v1/wallets".to_owned(),
        "/api/v1/wallets/setup".to_owned(),
        format!("/api/v1/wallets/{wallet}"),
        format!("/api/v1/wallets/{wallet}/balance"),
        format!("/api/v1/wallets/{wallet}/deposit-addresses?network=base"),
        "/api/v1/networks".to_owned(),
        "/api/v1/assets/USDC/networks".to_owned(),
    ] {
        let (status, body) = get(&app, &path, None).await;
        assert_eq!(
            (status, code(&body)),
            (StatusCode::UNAUTHORIZED, "AUTHENTICATION_REQUIRED"),
            "{path}"
        );
    }
    let (status, _) = call(
        &app,
        Method::POST,
        &format!("/api/v1/wallets/{wallet}/deposit-addresses"),
        Some("__Host-deypay_session=00"),
        Some(json!({"network": "base"})),
    )
    .await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert_eq!(
        sqlx::query_scalar::<_, i64>("SELECT count(*) FROM wallets.wallet_profiles")
            .fetch_one(&pool)
            .await?,
        0,
        "nothing was created without a session"
    );
    Ok(())
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn customers_see_only_their_own_ledger_backed_wallets(pool: PgPool) -> sqlx::Result<()> {
    let (app, _) = app(&pool).await?;
    let alice = customer(&pool, "walletalice").await?;
    customer(&pool, "walletbob").await?;
    let alice_cookie = login(&app, "walletalice").await;
    let bob_cookie = login(&app, "walletbob").await;

    let (status, body) = get(&app, "/api/v1/wallets", Some(&alice_cookie)).await;
    assert_eq!(status, StatusCode::OK);
    let wallets = body["data"].as_array().unwrap();
    assert_eq!(
        wallets
            .iter()
            .map(|w| w["asset"].as_str().unwrap())
            .collect::<Vec<_>>(),
        ["USDC", "USDT"],
        "USDC and USDT only; no customer NGN wallet"
    );
    for wallet in wallets {
        let mut keys: Vec<&str> = wallet
            .as_object()
            .unwrap()
            .keys()
            .map(String::as_str)
            .collect();
        keys.sort_unstable();
        assert_eq!(
            keys,
            [
                "asset",
                "asset_name",
                "balance",
                "capabilities",
                "created_at",
                "id",
                "ngn_rate",
                "restrictions",
                "status",
                "updated_at"
            ]
        );
        assert!(wallet["ngn_rate"].is_null());
        assert_eq!(wallet["status"], "active");
        assert_eq!(
            wallet["balance"],
            json!({"available": "0.000000", "reserved": "0.000000", "total": "0.000000"})
        );
        assert_eq!(
            wallet["restrictions"],
            json!(["kyc_required", "financial_activity_not_enabled"])
        );
        assert_eq!(
            wallet["capabilities"],
            json!({
                "deposit": false,
                "send": false,
                "withdraw": false,
                "add_money": false,
                "cash_out": false,
                "pay_anyone": false,
                "convert": false
            })
        );
    }
    let usdc = wallets[0]["id"].as_str().unwrap().to_owned();

    // The display rate is optional and expires independently of ledger balances.
    sqlx::raw_sql(
        "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox');
        SELECT integrations.record_wallet_rate('1582.441');",
    )
    .execute(&pool)
    .await?;
    let (_, priced) = get(&app, "/api/v1/wallets", Some(&alice_cookie)).await;
    for wallet in priced["data"].as_array().unwrap() {
        assert_eq!(wallet["ngn_rate"], "1582.441");
        assert_eq!(wallet["balance"]["total"], "0.000000");
    }
    sqlx::query(
        "UPDATE integrations.wallet_display_rates SET observed_at=now()-interval '11 minutes'",
    )
    .execute(&pool)
    .await?;

    // The balance is the ledger's, as exact decimal strings.
    deposit(&pool, alice, "USDC", "12500000").await;
    let (status, body) = get(
        &app,
        &format!("/api/v1/wallets/{usdc}/balance"),
        Some(&alice_cookie),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        body["data"],
        json!({"wallet_id": usdc, "asset": "USDC", "status": "active",
               "available": "12.500000", "reserved": "0.000000", "total": "12.500000"})
    );
    let (status, body) = get(
        &app,
        &format!("/api/v1/wallets/{usdc}"),
        Some(&alice_cookie),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(body["data"]["balance"]["total"], "12.500000");
    assert!(body["data"]["ngn_rate"].is_null());
    assert_eq!(
        body["data"]["networks"],
        json!([]),
        "no network is approved"
    );

    // Another customer's wallet, an unknown one and a malformed identifier all look alike.
    let (_, bob_wallets) = get(&app, "/api/v1/wallets", Some(&bob_cookie)).await;
    assert!(
        bob_wallets["data"]
            .as_array()
            .unwrap()
            .iter()
            .all(|w| w["id"] != usdc)
    );
    let not_found =
        json!({"error": {"code": "NOT_FOUND", "message": "Wallet not found", "details": {}}});
    for path in [
        format!("/api/v1/wallets/{usdc}"),
        format!("/api/v1/wallets/{usdc}/balance"),
        format!("/api/v1/wallets/{usdc}/deposit-addresses?network=base"),
        format!("/api/v1/wallets/{}", Uuid::from_u128(9)),
        "/api/v1/wallets/not-a-wallet/balance".to_owned(),
    ] {
        let (status, body) = get(&app, &path, Some(&bob_cookie)).await;
        assert_eq!(
            (status, &body),
            (StatusCode::NOT_FOUND, &not_found),
            "{path}"
        );
    }
    let (status, body) = call(
        &app,
        Method::POST,
        &format!("/api/v1/wallets/{usdc}/deposit-addresses"),
        Some(&bob_cookie),
        Some(json!({"network": "base"})),
    )
    .await;
    assert_eq!((status, &body), (StatusCode::NOT_FOUND, &not_found));

    // Deposit addresses: only explicitly supported networks, never a placeholder.
    let addresses = format!("/api/v1/wallets/{usdc}/deposit-addresses");
    let (status, body) = get(
        &app,
        &format!("{addresses}?network=base"),
        Some(&alice_cookie),
    )
    .await;
    assert_eq!(
        (status, code(&body)),
        (StatusCode::UNPROCESSABLE_ENTITY, "UNSUPPORTED_NETWORK")
    );
    for query in ["", "?network=base&network=polygon", "?chain=base"] {
        let (status, body) = get(&app, &format!("{addresses}{query}"), Some(&alice_cookie)).await;
        assert_eq!(
            (status, code(&body)),
            (StatusCode::BAD_REQUEST, "VALIDATION_ERROR"),
            "{query}"
        );
    }
    for (body, expected) in [
        (json!({"network": "base"}), StatusCode::UNPROCESSABLE_ENTITY),
        (
            json!({"network": "base", "customer_id": alice.to_string()}),
            StatusCode::BAD_REQUEST,
        ),
        (json!({"network": 1}), StatusCode::BAD_REQUEST),
        (json!({}), StatusCode::BAD_REQUEST),
    ] {
        let (status, _) = call(
            &app,
            Method::POST,
            &addresses,
            Some(&alice_cookie),
            Some(body.clone()),
        )
        .await;
        assert_eq!(status, expected, "{body}");
    }
    let without_origin = Request::builder()
        .method(Method::POST)
        .uri(&addresses)
        .header(header::COOKIE, &alice_cookie)
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(json!({"network": "base"}).to_string()))
        .unwrap();
    assert_eq!(
        app.clone().oneshot(without_origin).await.unwrap().status(),
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        sqlx::query_scalar::<_, i64>("SELECT count(*) FROM wallets.wallet_provisioning_requests")
            .fetch_one(&pool)
            .await?,
        0
    );

    // Supported networks are those explicitly enabled: none yet.
    let (status, body) = get(&app, "/api/v1/networks", Some(&alice_cookie)).await;
    assert_eq!((status, &body["data"]), (StatusCode::OK, &json!([])));
    let (status, body) = get(&app, "/api/v1/assets/usdc/networks", Some(&alice_cookie)).await;
    assert_eq!((status, &body["data"]), (StatusCode::OK, &json!([])));
    for asset in ["NGN", "DOGE", "x"] {
        let (status, body) = get(
            &app,
            &format!("/api/v1/assets/{asset}/networks"),
            Some(&alice_cookie),
        )
        .await;
        assert_eq!(
            (status, code(&body)),
            (StatusCode::UNPROCESSABLE_ENTITY, "UNSUPPORTED_ASSET"),
            "{asset}"
        );
    }
    Ok(())
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn wallet_reads_fail_closed_when_storage_is_unavailable(pool: PgPool) -> sqlx::Result<()> {
    let (app, runtime) = app(&pool).await?;
    customer(&pool, "walletcarol").await?;
    let cookie = login(&app, "walletcarol").await;
    let (status, _) = get(&app, "/api/v1/wallets", Some(&cookie)).await;
    assert_eq!(status, StatusCode::OK);
    runtime.close().await;
    let (status, body) = get(&app, "/api/v1/wallets", Some(&cookie)).await;
    assert_eq!(
        (status, &body),
        (
            StatusCode::SERVICE_UNAVAILABLE,
            &json!({"error": {"code": "SERVICE_UNAVAILABLE", "message": "Wallets unavailable", "details": {}}})
        ),
        "no balance is ever substituted"
    );
    Ok(())
}

/// Automatic onboarding progress (migration 202612050001): read-only, scoped
/// to the signed-in customer and derived from persisted provisioning state.
#[sqlx::test(migrator = "MIGRATOR")]
async fn wallet_setup_reports_real_progress_and_never_premature_readiness(
    pool: PgPool,
) -> sqlx::Result<()> {
    let (app, _) = app(&pool).await?;
    let ada = customer(&pool, "setupada").await?;
    let bob = customer(&pool, "setupbob").await?;
    sqlx::query("UPDATE identity.users SET status = 'CONTACT_VERIFIED' WHERE id = ANY($1)")
        .bind(vec![ada, bob])
        .execute(&pool)
        .await?;
    let ada_cookie = login(&app, "setupada").await;
    let bob_cookie = login(&app, "setupbob").await;
    let setup = |cookie: &str| {
        let app = app.clone();
        let cookie = cookie.to_owned();
        async move {
            let (status, body) = get(&app, "/api/v1/wallets/setup", Some(&cookie)).await;
            assert_eq!(status, StatusCode::OK, "{body}");
            body["data"].clone()
        }
    };

    // No route is configured: nothing to set up, the dashboard is not held.
    assert_eq!(
        setup(&ada_cookie).await,
        json!({"stage": "unavailable", "required_routes": 0, "ready_routes": 0,
               "addresses_visible": false, "retry_at": null})
    );

    // A sandbox route with an eligible provider: the wallets exist (created
    // on first read), no address is verified yet.
    sqlx::raw_sql(
        "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox');
         INSERT INTO wallets.networks(code, name, chain_family, chain_identifier, enabled, deposits_enabled,
             required_confirmations, confirmation_policy_reference, evidence_reference)
         VALUES ('polygon', 'Polygon', 'EVM', '137', true, true, 3, 'TEST-FIXTURE', 'TEST-FIXTURE');
         INSERT INTO wallets.asset_networks(asset_id, network_id, token_contract, token_decimals, deposit_enabled,
             status, verification_status, evidence_reference, verified_at)
         SELECT a.id, n.id, '0x3c499c542cef5e3811e1192ce70d8cc03d5c3359', 6, true, 'ENABLED', 'VERIFIED',
             'TEST-FIXTURE', now()
         FROM wallets.assets a, wallets.networks n WHERE a.symbol = 'USDC' AND n.code = 'polygon';
         INSERT INTO integrations.provider_capabilities(provider_id, service, environment, available,
             verification_level, evidence_reference)
         SELECT id, 'DEPOSIT_ADDRESS_PROVISIONING', 'sandbox', true, 'DOCUMENTED', 'TEST-FIXTURE'
         FROM integrations.providers WHERE provider_code = 'ONSWITCH';",
    )
    .execute(&pool)
    .await?;
    let pending = setup(&ada_cookie).await;
    assert_eq!(
        (
            &pending["stage"],
            &pending["required_routes"],
            &pending["ready_routes"]
        ),
        (&json!("wallet"), &json!(1), &json!(0))
    );

    // Only a verified, persisted address makes the wallet ready; without KYC
    // approval it is not shown.
    sqlx::query(
        "INSERT INTO wallets.wallet_addresses(wallet_profile_id, asset_id, asset_network_id, network_id,
             provider_id, address, status)
         SELECT w.id, w.asset_id, an.id, an.network_id,
             (SELECT id FROM integrations.providers WHERE provider_code = 'ONSWITCH'),
             '0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f', 'PENDING_VERIFICATION'
         FROM wallets.wallet_profiles w JOIN wallets.asset_networks an ON an.asset_id = w.asset_id
         WHERE w.user_id = $1 AND w.asset_symbol = 'USDC'",
    )
    .bind(ada)
    .execute(&pool)
    .await?;
    assert_eq!(setup(&ada_cookie).await["stage"], json!("wallet"));
    sqlx::query(
        "UPDATE wallets.wallet_addresses SET status = 'ACTIVE', verification_status = 'VERIFIED',
             verified_at = now(), activated_at = now(), evidence_reference = 'TEST-FIXTURE',
             evidence_sha256 = sha256('fixture'::bytea)
         WHERE wallet_profile_id IN (SELECT id FROM wallets.wallet_profiles WHERE user_id = $1)",
    )
    .bind(ada)
    .execute(&pool)
    .await?;
    assert_eq!(
        setup(&ada_cookie).await,
        json!({"stage": "ready", "required_routes": 1, "ready_routes": 1,
               "addresses_visible": false, "retry_at": null})
    );
    // Each customer sees only their own progress.
    assert_eq!(setup(&bob_cookie).await["stage"], json!("wallet"));
    Ok(())
}
