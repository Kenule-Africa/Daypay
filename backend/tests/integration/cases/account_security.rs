//! Batch 3 account security (DEC-040): remember-me sessions, authenticated
//! password change and login activity on the isolated verifier.
use super::super::bytes;
use super::*;
use axum::http::Method;
use deypay_auth::authorization::browser::security::SecuritySettings;
use deypay_auth::credentials::passwords::CompromisedPasswords;
use deypay_auth::identity::registration::RegistrationError;
use serde_json::Value;
use std::sync::Arc;

const PASSWORD: &str = "/api/v1/auth/password";
const ACTIVITY: &str = "/api/v1/auth/activity";
const NEW_PW: &str = "Changed2!password";
const LISTED_PW: &str = "Listed3!password";

/// A screening dataset that lists exactly one password.
struct Listed;
impl CompromisedPasswords for Listed {
    fn contains(&self, digest: &[u8; 32]) -> Result<bool, RegistrationError> {
        use sha2::{Digest, Sha256};
        Ok(
            deypay_auth::credentials::passwords::screening_digests(LISTED_PW)
                .iter()
                .any(|listed| listed == digest)
                || *digest == <[u8; 32]>::from(Sha256::digest(b"never-matches")),
        )
    }
}

fn secure_router(pool: PgPool, remember: Option<i32>) -> Router {
    let auth = BrowserAuth::with_remember(
        store(pool),
        hasher(),
        BrowserOrigin::parse(ORIGIN).unwrap(),
        remember,
    );
    async fn who(customer: AuthenticatedCustomer) -> String {
        customer.id().to_string()
    }
    auth.routes()
        .merge(auth.security_routes(SecuritySettings::new(Some(Arc::new(Listed)))))
        .merge(auth.protect(Router::new().route("/test/principal", get(who).post(who))))
}

fn cookie_of(res: &Response) -> (String, String) {
    assert_eq!(res.status(), StatusCode::OK);
    let (cookie, attributes) = res.headers()[header::SET_COOKIE]
        .to_str()
        .unwrap()
        .split_once("; ")
        .unwrap();
    (cookie.to_owned(), attributes.to_owned())
}

async fn remembered_login(app: &Router, email: &str, remember: bool) -> Response {
    let req = Request::post(LOGIN)
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::ORIGIN, ORIGIN)
        .header(
            header::USER_AGENT,
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
        )
        .body(Body::from(
            json!({"identifier": email, "password": PW, "remember": remember}).to_string(),
        ))
        .unwrap();
    call(app, req).await
}

async fn change(app: &Router, cookie: &str, current: &str, new: &str) -> Response {
    call(
        app,
        post(
            PASSWORD,
            json!({"current_password": current, "new_password": new}).to_string(),
            Some(cookie),
        ),
    )
    .await
}

async fn reason(res: Response) -> String {
    assert_eq!(res.status(), StatusCode::UNPROCESSABLE_ENTITY);
    let body: Value = serde_json::from_slice(&bytes(res).await).unwrap();
    body["error"]["details"]["reason"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn remembered_sessions_outlive_the_browser_and_rotate_after_idling(
    pool: PgPool,
) -> sqlx::Result<()> {
    let app = secure_router(runtime(&pool).await?, Some(1200));
    let ada = seed(&pool, "ada").await?;

    // Remember-me: a persistent cookie for the remember window, recorded as
    // a persistent session with the browser's coarse label.
    let (remembered, attributes) =
        cookie_of(&remembered_login(&app, "ada@example.test", true).await);
    assert_eq!(
        attributes,
        "Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=1200"
    );
    let (persistent, device, lifetime): (bool, Option<String>, f64) = sqlx::query_as(
        "SELECT persistent, device_label, extract(epoch FROM absolute_expires_at - created_at)::float8
         FROM identity.sessions WHERE token_hash = $1",
    )
    .bind(SessionToken::from_cookie(remembered.split_once('=').unwrap().1).unwrap().digest())
    .fetch_one(&pool)
    .await?;
    assert!(persistent);
    assert_eq!(device.as_deref(), Some("Chrome on Windows"));
    assert_eq!(lifetime.round() as i64, 1200);

    // Without remember-me the cookie ends with the browser.
    let (_, attributes) = cookie_of(&remembered_login(&app, "ada@example.test", false).await);
    assert_eq!(attributes, "Path=/; Secure; HttpOnly; SameSite=Lax");
    // A release without remember-me ignores the request.
    let plain = router(auth_pool(&pool).await?, hasher());
    let response = call(
        &plain,
        post(
            LOGIN,
            json!({"identifier": "ada@example.test", "password": PW, "remember": true}).to_string(),
            None,
        ),
    )
    .await;
    assert_eq!(
        pair(&response).split_once('=').unwrap().0,
        "__Host-deypay_session"
    );

    // An idle remembered session is not accepted as it is, only through a
    // rotation, which re-issues a persistent cookie; an idle ordinary
    // session has simply expired.
    let idle = SessionToken::generate().unwrap();
    let lapsed = SessionToken::generate().unwrap();
    sqlx::query(
        "INSERT INTO identity.sessions(auth_release, user_id, token_hash, created_at, last_activity_at, expires_at,
             absolute_expires_at, persistent)
         VALUES ($1, $2, $3, now() - interval '10 minutes', now() - interval '10 minutes', now() + interval '10 minutes',
                 now() + interval '10 minutes', true),
                ($1, $2, $4, now() - interval '10 minutes', now() - interval '10 minutes', now() - interval '8 minutes',
                 now() + interval '10 minutes', false)",
    )
    .bind(RELEASE.parse::<Uuid>().unwrap())
    .bind(ada)
    .bind(idle.digest())
    .bind(lapsed.digest())
    .execute(&pool)
    .await?;
    let idle_cookie = format!("__Host-deypay_session={}", idle.cookie_value().as_str());
    let lapsed_cookie = format!("__Host-deypay_session={}", lapsed.cookie_value().as_str());
    rejected(principal(&app, Some(&idle_cookie)).await).await;
    rejected(call(&app, post(REFRESH, String::new(), Some(&lapsed_cookie))).await).await;
    let rotated = call(&app, post(REFRESH, String::new(), Some(&idle_cookie))).await;
    let (fresh, attributes) = cookie_of(&rotated);
    let max_age: i64 = attributes
        .rsplit_once("Max-Age=")
        .unwrap()
        .1
        .parse()
        .unwrap();
    assert!((1..=600).contains(&max_age), "{attributes}");
    assert_eq!(principal(&app, Some(&fresh)).await.status(), StatusCode::OK);
    rejected(principal(&app, Some(&idle_cookie)).await).await;
    Ok(())
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn a_password_change_needs_the_current_password_and_ends_every_other_session(
    pool: PgPool,
) -> sqlx::Result<()> {
    let app = secure_router(runtime(&pool).await?, None);
    let ada = seed(&pool, "ada").await?;
    let here = pair(&login(&app, "ada@example.test", PW, None).await);
    let elsewhere = pair(&login(&app, "ada@example.test", PW, None).await);

    // Origin, session and body checks come first.
    let mut foreign = post(
        PASSWORD,
        json!({"current_password": PW, "new_password": NEW_PW}).to_string(),
        Some(&here),
    );
    foreign
        .headers_mut()
        .insert(header::ORIGIN, "https://elsewhere.test".parse().unwrap());
    assert_eq!(call(&app, foreign).await.status(), StatusCode::FORBIDDEN);
    rejected(
        call(
            &app,
            post(
                PASSWORD,
                json!({"current_password": PW, "new_password": NEW_PW}).to_string(),
                None,
            ),
        )
        .await,
    )
    .await;
    assert_eq!(
        call(
            &app,
            post(PASSWORD, "{\"current_password\":\"x\"}".into(), Some(&here))
        )
        .await
        .status(),
        StatusCode::BAD_REQUEST
    );

    // The new password follows the enrollment policy and screening.
    assert_eq!(
        reason(change(&app, &here, "Wrong1!password", NEW_PW).await).await,
        "current_password_incorrect"
    );
    assert_eq!(
        reason(change(&app, &here, PW, "weak").await).await,
        "password_rejected"
    );
    assert_eq!(
        reason(change(&app, &here, PW, LISTED_PW).await).await,
        "password_rejected"
    );
    assert_eq!(
        reason(change(&app, &here, PW, PW).await).await,
        "password_unchanged"
    );

    // The change rotates this browser's session and ends the other one.
    let changed = change(&app, &here, PW, NEW_PW).await;
    let (rotated, attributes) = cookie_of(&changed);
    assert_eq!(attributes, "Path=/; Secure; HttpOnly; SameSite=Lax");
    assert_ne!(rotated, here);
    assert_eq!(
        principal(&app, Some(&rotated)).await.status(),
        StatusCode::OK
    );
    rejected(principal(&app, Some(&here)).await).await;
    rejected(principal(&app, Some(&elsewhere)).await).await;
    rejected(login(&app, "ada@example.test", PW, None).await).await;
    assert_eq!(
        login(&app, "ada@example.test", NEW_PW, None).await.status(),
        StatusCode::OK
    );
    let (changed_events, security_events): (i64, i64) = sqlx::query_as(
        "SELECT (SELECT count(*) FROM audit.audit_events WHERE action = 'PASSWORD_CHANGED' AND resource_id = $1),
                (SELECT count(*) FROM integrations.outbox_events
                 WHERE aggregate_type = 'identity.security' AND aggregate_id = $1 AND event_type = 'PASSWORD_CHANGED')",
    )
    .bind(ada)
    .fetch_one(&pool)
    .await?;
    assert_eq!((changed_events, security_events), (1, 1));
    let revoked: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM audit.audit_events WHERE action = 'SESSION_REVOKED' AND reason = 'PASSWORD_CHANGED'
           AND actor_id = $1",
    )
    .bind(ada)
    .fetch_one(&pool)
    .await?;
    assert_eq!(revoked, 1);

    // Wrong current passwords are counted: five in 15 minutes pause changes,
    // even with the right password.
    for _ in 0..4 {
        assert_eq!(
            reason(change(&app, &rotated, "Wrong1!password", "Other4!password").await).await,
            "current_password_incorrect"
        );
    }
    assert_eq!(
        change(&app, &rotated, NEW_PW, "Other4!password")
            .await
            .status(),
        StatusCode::TOO_MANY_REQUESTS
    );
    assert_eq!(
        principal(&app, Some(&rotated)).await.status(),
        StatusCode::OK
    );
    Ok(())
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn login_activity_lists_the_accounts_own_events_without_secrets(
    pool: PgPool,
) -> sqlx::Result<()> {
    let app = secure_router(runtime(&pool).await?, Some(1200));
    seed(&pool, "ada").await?;
    seed(&pool, "ben").await?;
    let ada = cookie_of(&remembered_login(&app, "ada@example.test", true).await).0;
    rejected(login(&app, "ada@example.test", "Wrong1!password", None).await).await;
    let ben = pair(&login(&app, "ben@example.test", PW, None).await);
    let other = pair(&login(&app, "ada@example.test", PW, None).await);
    let other_id: Uuid =
        sqlx::query_scalar("SELECT id FROM identity.sessions WHERE token_hash = $1")
            .bind(
                SessionToken::from_cookie(other.split_once('=').unwrap().1)
                    .unwrap()
                    .digest(),
            )
            .fetch_one(&pool)
            .await?;
    let revoke = Request::builder()
        .method(Method::DELETE)
        .uri(format!("/api/v1/auth/sessions/{other_id}"))
        .header(header::COOKIE, &ada)
        .header(header::ORIGIN, ORIGIN)
        .body(Body::empty())
        .unwrap();
    assert_eq!(call(&app, revoke).await.status(), StatusCode::OK);

    rejected(call(&app, Request::get(ACTIVITY).body(Body::empty()).unwrap()).await).await;
    let res = call(
        &app,
        Request::get(ACTIVITY)
            .header(header::COOKIE, &ada)
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(res.status(), StatusCode::OK);
    assert_eq!(res.headers()[header::CACHE_CONTROL], "no-store");
    let raw = bytes(res).await;
    let text = String::from_utf8(raw.to_vec()).unwrap();
    assert!(!text.contains("example.test") && !text.contains("token") && !text.contains("hash"));
    let body: Value = serde_json::from_str(&text).unwrap();
    let rows = body["data"].as_array().unwrap();
    let kinds: Vec<&str> = rows
        .iter()
        .map(|r| r["activity"].as_str().unwrap())
        .collect();
    assert_eq!(
        kinds.iter().filter(|k| **k == "sign_in").count(),
        2,
        "{kinds:?}"
    );
    assert_eq!(kinds.iter().filter(|k| **k == "sign_in_failed").count(), 1);
    assert!(
        rows.iter()
            .any(|r| r["activity"] == "session_ended" && r["detail"] == "revoked")
    );
    assert!(rows.iter().any(|r| r["activity"] == "sign_in"
        && r["is_current"] == true
        && r["device"] == "Chrome on Windows"));
    // Another customer's history never appears.
    let res = call(
        &app,
        Request::get(ACTIVITY)
            .header(header::COOKIE, &ben)
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    let body: Value = serde_json::from_slice(&bytes(res).await).unwrap();
    assert_eq!(body["data"].as_array().unwrap().len(), 1);
    // Sign-ins and revocations reach the security notification queue.
    let published: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM integrations.outbox_events WHERE aggregate_type = 'identity.security'
           AND event_type IN ('SIGN_IN','SESSION_ENDED')",
    )
    .fetch_one(&pool)
    .await?;
    assert_eq!(published, 4);
    Ok(())
}
