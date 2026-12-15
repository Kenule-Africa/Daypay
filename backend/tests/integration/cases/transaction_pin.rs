//! DEC-055 transaction PIN on the isolated verifier: creation, change,
//! confirmation gating with charged guesses and a pause, and reset codes.
use super::super::bytes;
use super::*;
use axum::routing::post as post_route;
use serde_json::Value;
use sha2::{Digest, Sha256};

const PIN: &str = "/api/v1/auth/transaction-pin";
const RESET: &str = "/api/v1/auth/transaction-pin/reset";
const RESET_CONFIRM: &str = "/api/v1/auth/transaction-pin/reset/confirm";
const CONFIRM: &str =
    "/api/v1/withdrawals/authorizations/00000000-0000-4000-8000-000000000001/confirm";

fn pin_router(pool: PgPool) -> Router {
    let auth = BrowserAuth::new(store(pool), hasher(), BrowserOrigin::parse(ORIGIN).unwrap());
    // Stands in for the Core handler: echoes the body it receives and the customer.
    async fn issued(customer: AuthenticatedCustomer, body: String) -> String {
        format!("{}|{body}", customer.id())
    }
    auth.routes()
        .merge(auth.pin_routes(true))
        .merge(auth.confirmation_routes(post_route(issued), post_route(issued)))
}

async fn body(res: Response) -> Value {
    serde_json::from_slice(&bytes(res).await).unwrap()
}

async fn code_of(res: Response, status: StatusCode) -> String {
    assert_eq!(res.status(), status);
    body(res).await["error"]["code"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn status(app: &Router, cookie: &str) -> Value {
    let req = Request::get(PIN)
        .header(header::ORIGIN, ORIGIN)
        .header(header::COOKIE, cookie)
        .body(Body::empty())
        .unwrap();
    let res = call(app, req).await;
    assert_eq!(res.status(), StatusCode::OK);
    body(res).await["data"].clone()
}

async fn confirm(app: &Router, cookie: &str, pin: Option<&str>) -> Response {
    let payload = match pin {
        Some(pin) => json!({"confirm": true, "pin": pin}),
        None => json!({"confirm": true}),
    };
    call(app, post(CONFIRM, payload.to_string(), Some(cookie))).await
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_pin_is_created_once_changed_with_the_current_pin_and_never_stored_in_clear(
    pool: PgPool,
) -> sqlx::Result<()> {
    let app = pin_router(runtime(&pool).await?);
    let ada = seed(&pool, "ada").await?;
    let cookie = pair(&login(&app, "ada@example.test", PW, None).await);

    assert_eq!(
        status(&app, &cookie).await,
        json!({"configured": false, "locked_until": null})
    );
    // Without a session nothing is revealed or stored.
    rejected(call(&app, post(PIN, json!({"pin": "4829"}).to_string(), None)).await).await;
    // Trivial PINs are refused before anything is stored.
    for weak in ["1234", "0000", "9876", "48291", "48a9"] {
        let res = call(
            &app,
            post(PIN, json!({"pin": weak}).to_string(), Some(&cookie)),
        )
        .await;
        assert_eq!(res.status(), StatusCode::UNPROCESSABLE_ENTITY, "{weak}");
    }
    let created = call(
        &app,
        post(PIN, json!({"pin": "4829"}).to_string(), Some(&cookie)),
    )
    .await;
    assert_eq!(created.status(), StatusCode::OK);
    assert_eq!(status(&app, &cookie).await["configured"], true);
    let stored: String =
        sqlx::query_scalar("SELECT pin_hash FROM identity.transaction_pins WHERE user_id=$1")
            .bind(ada)
            .fetch_one(&pool)
            .await?;
    assert!(stored.starts_with("$argon2id$") && !stored.contains("4829"));

    // A second create is refused; a change needs the right current PIN.
    let again = call(
        &app,
        post(PIN, json!({"pin": "5930"}).to_string(), Some(&cookie)),
    )
    .await;
    assert_eq!(
        code_of(again, StatusCode::CONFLICT).await,
        "TRANSACTION_PIN_EXISTS"
    );
    let wrong = call(
        &app,
        post(
            PIN,
            json!({"current_pin": "1111", "pin": "5930"}).to_string(),
            Some(&cookie),
        ),
    )
    .await;
    assert_eq!(
        code_of(wrong, StatusCode::UNPROCESSABLE_ENTITY).await,
        "TRANSACTION_PIN_INCORRECT"
    );
    let changed = call(
        &app,
        post(
            PIN,
            json!({"current_pin": "4829", "pin": "5930"}).to_string(),
            Some(&cookie),
        ),
    )
    .await;
    assert_eq!(changed.status(), StatusCode::OK);
    // The successful check ended the run of wrong guesses.
    let failed: i32 = sqlx::query_scalar(
        "SELECT failed_attempts FROM identity.transaction_pins WHERE user_id=$1",
    )
    .bind(ada)
    .fetch_one(&pool)
    .await?;
    assert_eq!(failed, 0);
    let events: Vec<String> = sqlx::query_scalar(
        "SELECT action FROM audit.audit_events WHERE resource_id=$1 AND action LIKE 'TRANSACTION_PIN_%' ORDER BY created_at",
    )
    .bind(ada)
    .fetch_all(&pool)
    .await?;
    assert_eq!(events, ["TRANSACTION_PIN_SET", "TRANSACTION_PIN_CHANGED"]);
    Ok(())
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn confirmations_need_the_pin_and_pause_after_five_wrong_guesses(
    pool: PgPool,
) -> sqlx::Result<()> {
    let app = pin_router(runtime(&pool).await?);
    let ada = seed(&pool, "ada").await?;
    let cookie = pair(&login(&app, "ada@example.test", PW, None).await);

    // No PIN yet: the proof is not issued and the customer is asked to create one.
    let missing = confirm(&app, &cookie, Some("4829")).await;
    assert_eq!(
        code_of(missing, StatusCode::CONFLICT).await,
        "TRANSACTION_PIN_NOT_SET"
    );
    call(
        &app,
        post(PIN, json!({"pin": "4829"}).to_string(), Some(&cookie)),
    )
    .await;

    // An older client without the PIN, or a malformed PIN, never reaches the handler.
    let absent = confirm(&app, &cookie, None).await;
    assert_eq!(
        code_of(absent, StatusCode::UNPROCESSABLE_ENTITY).await,
        "TRANSACTION_PIN_REQUIRED"
    );
    let extra = call(
        &app,
        post(
            CONFIRM,
            json!({"confirm": true, "pin": "4829", "x": 1}).to_string(),
            Some(&cookie),
        ),
    )
    .await;
    assert_eq!(extra.status(), StatusCode::BAD_REQUEST);

    // The right PIN reaches the handler, which sees exactly {"confirm":true}.
    let ok = confirm(&app, &cookie, Some("4829")).await;
    assert_eq!(ok.status(), StatusCode::OK);
    assert_eq!(
        String::from_utf8(bytes(ok).await.to_vec()).unwrap(),
        format!("{ada}|{{\"confirm\":true}}")
    );

    // Wrong guesses count down, then the PIN pauses for 30 minutes, even for the right PIN.
    for left in (1..=4).rev() {
        let res = confirm(&app, &cookie, Some("1111")).await;
        assert_eq!(res.status(), StatusCode::UNPROCESSABLE_ENTITY);
        assert_eq!(
            body(res).await["error"]["details"]["attempts_remaining"],
            left
        );
    }
    let fifth = confirm(&app, &cookie, Some("1111")).await;
    assert_eq!(
        code_of(fifth, StatusCode::LOCKED).await,
        "TRANSACTION_PIN_LOCKED"
    );
    let paused = confirm(&app, &cookie, Some("4829")).await;
    assert_eq!(paused.status(), StatusCode::LOCKED);
    let until = &status(&app, &cookie).await["locked_until"];
    assert!(until.is_string(), "{until}");
    let remaining: f64 = sqlx::query_scalar(
        "SELECT extract(epoch FROM locked_until-clock_timestamp())::float8 FROM identity.transaction_pins WHERE user_id=$1",
    )
    .bind(ada)
    .fetch_one(&pool)
    .await?;
    assert!((1700.0..=1800.0).contains(&remaining), "{remaining}");

    // Once the pause ends, a fresh run starts and the right PIN works again.
    sqlx::query(
        "UPDATE identity.transaction_pins SET locked_until=clock_timestamp()-interval '1 second' WHERE user_id=$1",
    )
    .bind(ada)
    .execute(&pool)
    .await?;
    assert_eq!(
        confirm(&app, &cookie, Some("4829")).await.status(),
        StatusCode::OK
    );
    let locked: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM audit.audit_events WHERE resource_id=$1 AND action='TRANSACTION_PIN_LOCKED'",
    )
    .bind(ada)
    .fetch_one(&pool)
    .await?;
    assert_eq!(locked, 1);
    Ok(())
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_forgotten_pin_is_replaced_with_a_single_use_emailed_code(
    pool: PgPool,
) -> sqlx::Result<()> {
    let app = pin_router(runtime(&pool).await?);
    let ada = seed(&pool, "ada").await?;
    let cookie = pair(&login(&app, "ada@example.test", PW, None).await);

    // A reset needs a PIN to replace.
    let early = call(&app, post(RESET, "{}".into(), Some(&cookie))).await;
    assert_eq!(
        code_of(early, StatusCode::CONFLICT).await,
        "TRANSACTION_PIN_NOT_SET"
    );
    call(
        &app,
        post(PIN, json!({"pin": "4829"}).to_string(), Some(&cookie)),
    )
    .await;

    let queued = call(&app, post(RESET, "{}".into(), Some(&cookie))).await;
    assert_eq!(queued.status(), StatusCode::ACCEPTED);
    // A second request inside the cooldown is refused.
    let soon = call(&app, post(RESET, "{}".into(), Some(&cookie))).await;
    assert_eq!(soon.status(), StatusCode::TOO_MANY_REQUESTS);
    let intents: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM integrations.outbox_events WHERE aggregate_id=$1 AND event_type='TRANSACTION_PIN_RESET_REQUESTED'",
    )
    .bind(ada)
    .fetch_one(&pool)
    .await?;
    assert_eq!(intents, 1);

    // The worker stores only the code's digest; stand in for it with a known code.
    let challenge = Uuid::from_u128(0x7e57_0001);
    let digest = hex::encode(Sha256::digest(
        format!("DEYPAY/transaction-pin-reset/v1\n{challenge}\n482913").as_bytes(),
    ));
    sqlx::query(
        "INSERT INTO identity.verification_challenges(id,user_id,challenge_type,destination,code_hash,expires_at)
         VALUES ($1,$2,'TRANSACTION_PIN_RESET','ada@example.test',$3,clock_timestamp()+interval '10 minutes')",
    )
    .bind(challenge)
    .bind(ada)
    .bind(&digest)
    .execute(&pool)
    .await?;

    let reset = |code: &str, pin: &str| {
        post(
            RESET_CONFIRM,
            json!({"code": code, "pin": pin}).to_string(),
            Some(&cookie),
        )
    };
    let wrong = call(&app, reset("000000", "5930")).await;
    assert_eq!(
        code_of(wrong, StatusCode::UNPROCESSABLE_ENTITY).await,
        "TRANSACTION_PIN_CODE_INCORRECT"
    );
    let weak = call(&app, reset("482913", "1111")).await;
    assert_eq!(weak.status(), StatusCode::UNPROCESSABLE_ENTITY);
    let done = call(&app, reset("482913", "5930")).await;
    assert_eq!(done.status(), StatusCode::OK);
    // The code works once; the new PIN confirms payments.
    let reused = call(&app, reset("482913", "6041")).await;
    assert_eq!(
        code_of(reused, StatusCode::UNPROCESSABLE_ENTITY).await,
        "TRANSACTION_PIN_CODE_EXPIRED"
    );
    assert_eq!(
        confirm(&app, &cookie, Some("5930")).await.status(),
        StatusCode::OK
    );
    assert_eq!(
        confirm(&app, &cookie, Some("4829")).await.status(),
        StatusCode::UNPROCESSABLE_ENTITY
    );
    Ok(())
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn reset_codes_are_unavailable_without_the_reset_email_worker(
    pool: PgPool,
) -> sqlx::Result<()> {
    let auth = BrowserAuth::new(
        store(runtime(&pool).await?),
        hasher(),
        BrowserOrigin::parse(ORIGIN).unwrap(),
    );
    let app = auth.routes().merge(auth.pin_routes(false));
    seed(&pool, "ada").await?;
    let cookie = pair(&login(&app, "ada@example.test", PW, None).await);
    let res = call(&app, post(RESET, "{}".into(), Some(&cookie))).await;
    assert_eq!(res.status(), StatusCode::SERVICE_UNAVAILABLE);
    Ok(())
}
