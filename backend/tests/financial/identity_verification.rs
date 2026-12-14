//! Batch 3: Didit identity verification, email delivery reports and
//! security notifications, against the real migrations and grants. Didit and
//! Brevo are never called: the tests act as the KYC worker and the webhook
//! listener would after talking to them.
use super::*;

const WORKFLOW: &str = "9ff0bbcd-3a0b-4cdc-92c8-c0657ed265d5";

/// A fresh identifier without uuid's `v4` feature: unique within a run.
fn fresh_id() -> Uuid {
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(1);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let id = (nanos << 32) ^ u128::from(NEXT.fetch_add(1, Ordering::Relaxed));
    uuid::Builder::from_u128(id)
        .with_version(uuid::Version::Random)
        .into_uuid()
}

async fn enable_kyc(world: &World) {
    sqlx::query("INSERT INTO compliance.identity_verification_settings(enabled, environment) VALUES (true, 'sandbox')")
        .execute(&world.pool)
        .await
        .unwrap();
}

async fn applicant(world: &World, first: &str, last: &str) -> Uuid {
    let id = fresh_id();
    sqlx::query(
        "INSERT INTO identity.users(id, email, email_verified_at, status) VALUES ($1, $2, now(), 'CONTACT_VERIFIED')",
    )
    .bind(id)
    .bind(format!("kyc-{id}@example.test"))
    .execute(&world.pool)
    .await
    .unwrap();
    sqlx::query("INSERT INTO customers.profiles(user_id, first_name, last_name, country_code) VALUES ($1, $2, $3, 'NG')")
        .bind(id)
        .bind(first)
        .bind(last)
        .execute(&world.pool)
        .await
        .unwrap();
    id
}

async fn account_status(world: &World, customer: Uuid) -> String {
    sqlx::query_scalar("SELECT status FROM identity.users WHERE id = $1")
        .bind(customer)
        .fetch_one(&world.pool)
        .await
        .unwrap()
}

async fn customer_state(world: &World, customer: Uuid) -> (String, Option<String>, bool) {
    sqlx::query_as("SELECT state, session_url, can_start FROM kyc.customer_status($1)")
        .bind(customer)
        .fetch_one(&acting_as(&world.pool, "deypay_app"))
        .await
        .unwrap()
}

async fn request(world: &World, customer: Uuid) -> (Uuid, bool) {
    sqlx::query_as("SELECT verification_id, replayed FROM kyc.request_verification($1)")
        .bind(customer)
        .fetch_one(&acting_as(&world.pool, "deypay_app"))
        .await
        .unwrap()
}

/// Claims the next due item as the KYC worker: (verification, lease, action).
async fn claim(world: &World) -> Vec<(Uuid, Uuid, String)> {
    sqlx::query_as("SELECT verification_id, lease, action FROM kyc.work('sandbox', 10, 60)")
        .fetch_all(&acting_as(&world.pool, "deypay_kyc_worker"))
        .await
        .unwrap()
}

async fn start_session(world: &World, verification: Uuid) -> Uuid {
    let work = claim(world).await;
    let (id, lease, action) = work.iter().find(|w| w.0 == verification).unwrap().clone();
    assert_eq!(action, "CREATE");
    let session = fresh_id();
    let status: String = sqlx::query_scalar(
        "SELECT kyc.record_session($1, $2, $3, $4, 'https://verify.didit.me/session/test', now() + interval '7 days')",
    )
    .bind(id)
    .bind(lease)
    .bind(Uuid::parse_str(WORKFLOW).unwrap())
    .bind(session)
    .fetch_one(&acting_as(&world.pool, "deypay_kyc_worker"))
    .await
    .unwrap();
    assert_eq!(status, "STARTED");
    session
}

async fn notice(world: &World, session: Uuid, event: &str) -> String {
    sqlx::query_scalar("SELECT kyc.record_webhook($1, $2, 'Approved')")
        .bind(session)
        .bind(event)
        .fetch_one(&acting_as(&world.pool, "deypay_provider_webhooks"))
        .await
        .unwrap()
}

/// Claims the verification's check and records a fetched decision.
#[allow(clippy::too_many_arguments)]
async fn decide(
    world: &World,
    verification: Uuid,
    vendor: &str,
    status: &str,
    checks: [&str; 3],
    names: Option<bool>,
) -> String {
    sqlx::query("UPDATE compliance.identity_verifications SET next_check_at = now() WHERE id = $1")
        .bind(verification)
        .execute(&world.pool)
        .await
        .unwrap();
    let work = claim(world).await;
    let (id, lease, action) = work.iter().find(|w| w.0 == verification).unwrap().clone();
    assert_eq!(action, "CHECK");
    sqlx::query_scalar("SELECT kyc.record_decision($1, $2, $3, $4, $5, $6, $7, $8, $9)")
        .bind(id)
        .bind(lease)
        .bind(Uuid::parse_str(WORKFLOW).unwrap())
        .bind(vendor)
        .bind(status)
        .bind(checks[0])
        .bind(checks[1])
        .bind(checks[2])
        .bind(names)
        .fetch_one(&acting_as(&world.pool, "deypay_kyc_worker"))
        .await
        .unwrap()
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn identity_verification_is_decided_only_by_a_fetched_decision(pool: PgPool) {
    let world = setup(pool).await;
    let ada = applicant(&world, "Adaeze", "Okafor").await;
    // Not switched on: customers are told it is unavailable.
    assert_eq!(customer_state(&world, ada).await.0, "UNAVAILABLE");
    assert_eq!(
        sqlstate_as(
            &world.pool,
            "deypay_app",
            &format!("SELECT * FROM kyc.request_verification('{ada}')")
        )
        .await
        .as_deref(),
        Some("KY503")
    );
    enable_kyc(&world).await;
    assert_eq!(
        customer_state(&world, ada).await,
        ("NOT_STARTED".into(), None, true)
    );

    // Starting is idempotent while a verification is open.
    let (verification, replayed) = request(&world, ada).await;
    assert!(!replayed);
    assert_eq!(request(&world, ada).await, (verification, true));
    assert_eq!(customer_state(&world, ada).await.0, "IN_PROGRESS");
    // A production worker never sees a sandbox request.
    let production: Vec<(Uuid,)> =
        sqlx::query_as("SELECT verification_id FROM kyc.work('production', 10, 60)")
            .fetch_all(&acting_as(&world.pool, "deypay_kyc_worker"))
            .await
            .unwrap();
    assert!(production.is_empty());

    let session = start_session(&world, verification).await;
    let (state, url, can_start) = customer_state(&world, ada).await;
    assert_eq!(
        (state.as_str(), url.as_deref(), can_start),
        (
            "IN_PROGRESS",
            Some("https://verify.didit.me/session/test"),
            false
        )
    );
    // Returning from Didit is not evidence: the account does not change.
    let returned: bool = sqlx::query_scalar("SELECT kyc.customer_returned($1)")
        .bind(ada)
        .fetch_one(&acting_as(&world.pool, "deypay_app"))
        .await
        .unwrap();
    assert!(returned);
    assert_eq!(customer_state(&world, ada).await.0, "SUBMITTED");
    assert_eq!(account_status(&world, ada).await, "CONTACT_VERIFIED");

    // Webhooks only ask for a fresh check, once per event.
    assert_eq!(notice(&world, session, "evt-1").await, "QUEUED");
    assert_eq!(notice(&world, session, "evt-1").await, "DUPLICATE");
    assert_eq!(notice(&world, fresh_id(), "evt-2").await, "UNKNOWN");
    assert_eq!(account_status(&world, ada).await, "CONTACT_VERIFIED");

    // Didit says Approved but a check failed: additional review, no access.
    let outcome = decide(
        &world,
        verification,
        &verification.to_string(),
        "Approved",
        ["Approved", "Declined", "Approved"],
        Some(true),
    )
    .await;
    assert_eq!(outcome, "MANUAL_REVIEW");
    assert_eq!(account_status(&world, ada).await, "KYC_PENDING");
    assert_eq!(customer_state(&world, ada).await.0, "ADDITIONAL_REVIEW");
    let reason: String = scalar(
        &world.pool,
        &format!("SELECT review_reason FROM compliance.identity_verifications WHERE id = '{verification}'"),
    )
    .await;
    assert_eq!(reason, "CONTRADICTORY_RESULT");
    // A review is not re-claimed by the worker and later notices change nothing.
    assert_eq!(notice(&world, session, "evt-3").await, "FINAL");
    assert!(claim(&world).await.iter().all(|w| w.0 != verification));

    // Everything approved and the name matches: verified, notified.
    let bola = applicant(&world, "Bola", "Adeyemi").await;
    let (second, _) = request(&world, bola).await;
    start_session(&world, second).await;
    // A name mismatch or a session that is not ours never approves.
    let chidi = applicant(&world, "Chidi", "Eze").await;
    let (third, _) = request(&world, chidi).await;
    start_session(&world, third).await;
    let dayo = applicant(&world, "Dayo", "Ola").await;
    let (fourth, _) = request(&world, dayo).await;
    start_session(&world, fourth).await;
    let all = ["Approved", "Approved", "Approved"];
    assert_eq!(
        decide(
            &world,
            second,
            &second.to_string(),
            "Approved",
            all,
            Some(true)
        )
        .await,
        "APPROVED"
    );
    assert_eq!(
        decide(
            &world,
            third,
            &third.to_string(),
            "Approved",
            all,
            Some(false)
        )
        .await,
        "MANUAL_REVIEW"
    );
    assert_eq!(
        decide(
            &world,
            fourth,
            &second.to_string(),
            "Approved",
            all,
            Some(true)
        )
        .await,
        "MANUAL_REVIEW"
    );
    assert_eq!(account_status(&world, bola).await, "KYC_APPROVED");
    assert_eq!(account_status(&world, chidi).await, "KYC_PENDING");
    assert_eq!(account_status(&world, dayo).await, "KYC_PENDING");
    assert_eq!(customer_state(&world, bola).await.0, "APPROVED");
    assert_eq!(
        sqlstate_as(
            &world.pool,
            "deypay_app",
            &format!("SELECT * FROM kyc.request_verification('{bola}')")
        )
        .await
        .as_deref(),
        Some("KY409")
    );
    project(&world).await;
    let bola_notices = notices(&world, bola).await;
    assert!(
        bola_notices.iter().any(|n| n.0 == "KYC_APPROVED"
            && n.1 == "ACCOUNT"
            && n.2 == "account"
            && n.3.as_deref() == Some("PENDING")),
        "{bola_notices:?}"
    );
    assert!(
        notices(&world, chidi)
            .await
            .iter()
            .any(|n| n.0 == "KYC_IN_REVIEW")
    );

    // Declined: the customer may try again; nothing else changes.
    let efe = applicant(&world, "Efe", "Obi").await;
    let (fifth, _) = request(&world, efe).await;
    start_session(&world, fifth).await;
    assert_eq!(
        decide(
            &world,
            fifth,
            &fifth.to_string(),
            "Declined",
            ["Declined", "Approved", "Approved"],
            Some(true)
        )
        .await,
        "DECLINED"
    );
    assert_eq!(account_status(&world, efe).await, "CONTACT_VERIFIED");
    let (state, _, can_start) = customer_state(&world, efe).await;
    assert_eq!((state.as_str(), can_start), ("UNSUCCESSFUL", true));
    assert!(!request(&world, efe).await.1);

    // A lost lease cannot record anything.
    assert_eq!(
        sqlstate_as(
            &world.pool,
            "deypay_kyc_worker",
            &format!(
                "SELECT kyc.record_decision('{fifth}', gen_random_uuid(), '{WORKFLOW}', '{fifth}', 'Approved', 'Approved', 'Approved', 'Approved', true)"
            )
        )
        .await
        .as_deref(),
        Some("KY409")
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn kyc_roles_reach_only_their_interfaces(pool: PgPool) {
    let world = setup(pool).await;
    for (role, sql) in [
        (
            "deypay_app",
            "SELECT * FROM compliance.identity_verifications",
        ),
        ("deypay_app", "SELECT * FROM kyc.work('sandbox', 1, 60)"),
        (
            "deypay_app",
            "SELECT kyc.record_webhook(gen_random_uuid(), 'e', 'Approved')",
        ),
        (
            "deypay_app",
            "SELECT * FROM kyc.review_queue(gen_random_uuid())",
        ),
        (
            "deypay_kyc_worker",
            "SELECT * FROM kyc.request_verification(gen_random_uuid())",
        ),
        ("deypay_kyc_worker", "SELECT * FROM identity.users"),
        ("deypay_kyc_worker", "SELECT * FROM customers.profiles"),
        (
            "deypay_kyc_worker",
            "SELECT * FROM withdrawals.claim_notification_emails(1, 60)",
        ),
        (
            "deypay_kyc_worker",
            "UPDATE compliance.identity_verification_settings SET enabled = true",
        ),
        (
            "deypay_provider_webhooks",
            "SELECT * FROM kyc.work('sandbox', 1, 60)",
        ),
        (
            "deypay_provider_webhooks",
            "SELECT * FROM notifications.email_deliveries",
        ),
        (
            "deypay_notification_mailer",
            "SELECT withdrawals.record_email_event('<x>', 'DELIVERED', now())",
        ),
        (
            "deypay_ledger_controller",
            "SELECT * FROM kyc.work('sandbox', 1, 60)",
        ),
    ] {
        assert_eq!(
            sqlstate_as(&world.pool, role, sql).await.as_deref(),
            Some("42501"),
            "{role}: {sql}"
        );
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn security_notices_are_emailed_and_delivery_reports_are_final(pool: PgPool) {
    let world = setup(pool).await;
    let ada = applicant(&world, "Adaeze", "Okafor").await;
    for event in ["PASSWORD_CHANGED", "SIGN_IN", "UNKNOWN_EVENT"] {
        sqlx::query(
            "INSERT INTO integrations.outbox_events(aggregate_type, aggregate_id, event_type, payload)
             VALUES ('identity.security', $1, $2, '{\"device\": \"Chrome on Windows\"}')",
        )
        .bind(ada)
        .bind(event)
        .execute(&world.pool)
        .await
        .unwrap();
    }
    project(&world).await;
    let found = notices(&world, ada).await;
    assert_eq!(
        found,
        vec![
            (
                "PASSWORD_CHANGED".into(),
                "SECURITY".into(),
                "security".into(),
                Some("PENDING".into())
            ),
            (
                "SIGN_IN".into(),
                "SECURITY".into(),
                "security".into(),
                Some("PENDING".into())
            ),
        ]
    );
    let required: bool = scalar(
        &world.pool,
        &format!("SELECT required FROM notifications.notifications WHERE user_id = '{ada}' AND kind = 'PASSWORD_CHANGED'"),
    )
    .await;
    assert!(required);

    // The mailer sends; the provider accepts; reports then decide delivery.
    let mailer = acting_as(&world.pool, "deypay_notification_mailer");
    let claims: Vec<(Uuid, Uuid, String)> = sqlx::query_as(
        "SELECT delivery_id, lease, category FROM withdrawals.claim_notification_emails(10, 60)",
    )
    .fetch_all(&mailer)
    .await
    .unwrap();
    assert_eq!(claims.len(), 2);
    assert!(claims.iter().all(|c| c.2 == "SECURITY"));
    for (index, (delivery, lease, _)) in claims.iter().enumerate() {
        let status: String = sqlx::query_scalar(
            "SELECT withdrawals.finish_notification_email($1, $2, 'ACCEPTED', $3, NULL)",
        )
        .bind(delivery)
        .bind(lease)
        .bind(format!("<m{index}@relay.test>"))
        .fetch_one(&mailer)
        .await
        .unwrap();
        assert_eq!(status, "ACCEPTED");
    }
    let hooks = acting_as(&world.pool, "deypay_provider_webhooks");
    let report = |reference: &'static str, outcome: &'static str| {
        let hooks = hooks.clone();
        async move {
            sqlx::query_scalar::<_, String>("SELECT withdrawals.record_email_event($1, $2, now())")
                .bind(reference)
                .bind(outcome)
                .fetch_one(&hooks)
                .await
                .unwrap()
        }
    };
    assert_eq!(report("<m0@relay.test>", "DELIVERED").await, "APPLIED");
    assert_eq!(report("<m0@relay.test>", "DELIVERED").await, "IGNORED");
    // A hard bounce cannot undo a delivery; a complaint can.
    assert_eq!(report("<m0@relay.test>", "HARD_BOUNCE").await, "IGNORED");
    assert_eq!(report("<m0@relay.test>", "COMPLAINT").await, "APPLIED");
    // A bounce is final: a late "delivered" never overrides it.
    assert_eq!(report("<m1@relay.test>", "HARD_BOUNCE").await, "APPLIED");
    assert_eq!(report("<m1@relay.test>", "DELIVERED").await, "IGNORED");
    assert_eq!(report("<unknown@relay.test>", "DELIVERED").await, "UNKNOWN");
    let statuses: Vec<(String, Option<String>)> = sqlx::query_as(
        "SELECT status, failure_reason FROM notifications.email_deliveries WHERE user_id = $1 ORDER BY provider_reference",
    )
    .bind(ada)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        statuses,
        vec![
            ("BOUNCED".into(), Some("COMPLAINT".into())),
            ("BOUNCED".into(), Some("HARD_BOUNCE".into()))
        ]
    );
}

/// Two operators decide a manual review; neither alone can, and an approval
/// needs every check to have passed. Expired sessions can be restarted within
/// the daily limit.
#[sqlx::test(migrator = "MIGRATOR")]
async fn manual_review_needs_two_operators_and_restarts_respect_the_daily_limit(pool: PgPool) {
    let world = setup(pool).await;
    enable_kyc(&world).await;
    sqlx::query(
        "INSERT INTO audit.role_permissions(role_id, permission_id)
         SELECT r.id, p.id FROM audit.admin_roles r, audit.admin_permissions p
         WHERE r.role_code = 'WITHDRAWAL_OPERATIONS' AND p.permission_code IN ('KYC_REVIEW_VIEW', 'KYC_REVIEW_DECIDE')",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    let maker = session_as(&world.pool, MAKER);
    let checker = session_as(&world.pool, CHECKER);
    let review = |verification: Uuid, decision: &'static str, actor: Uuid, pool: PgPool| async move {
        sqlx::query_scalar::<_, String>(
            "SELECT kyc.review_verification($1, $2, $3, 'Checked against the document')",
        )
        .bind(actor)
        .bind(verification)
        .bind(decision)
        .fetch_one(&pool)
        .await
    };
    let all = ["Approved", "Approved", "Approved"];

    // A name mismatch with every check passed: two operators may approve.
    let chidi = applicant(&world, "Chidi", "Eze").await;
    let (first, _) = request(&world, chidi).await;
    start_session(&world, first).await;
    assert_eq!(
        decide(
            &world,
            first,
            &first.to_string(),
            "Approved",
            all,
            Some(false)
        )
        .await,
        "MANUAL_REVIEW"
    );
    let queued: Vec<Uuid> = sqlx::query_scalar("SELECT verification_id FROM kyc.review_queue($1)")
        .bind(world.maker)
        .fetch_all(&maker)
        .await
        .unwrap();
    assert!(queued.contains(&first));
    assert_eq!(
        review(first, "APPROVE", world.maker, maker.clone())
            .await
            .unwrap(),
        "PROPOSED"
    );
    // The proposer cannot confirm their own proposal.
    assert_eq!(
        review(first, "APPROVE", world.maker, maker.clone())
            .await
            .unwrap(),
        "PROPOSED"
    );
    assert_eq!(account_status(&world, chidi).await, "KYC_PENDING");
    assert_eq!(
        review(first, "APPROVE", world.checker, checker.clone())
            .await
            .unwrap(),
        "APPROVED"
    );
    assert_eq!(account_status(&world, chidi).await, "KYC_APPROVED");
    let closed = review(first, "APPROVE", world.checker, checker.clone())
        .await
        .unwrap_err();
    assert_eq!(
        closed.as_database_error().and_then(|e| e.code()).as_deref(),
        Some("KY409")
    );

    // A failed check can never be approved by review, only declined.
    let ada = applicant(&world, "Ada", "Nwosu").await;
    let (second, _) = request(&world, ada).await;
    start_session(&world, second).await;
    assert_eq!(
        decide(
            &world,
            second,
            &second.to_string(),
            "Approved",
            ["Approved", "Declined", "Approved"],
            Some(true)
        )
        .await,
        "MANUAL_REVIEW"
    );
    let refused = review(second, "APPROVE", world.maker, maker.clone())
        .await
        .unwrap_err();
    assert_eq!(
        refused
            .as_database_error()
            .and_then(|e| e.code())
            .as_deref(),
        Some("KY422")
    );
    assert_eq!(
        review(second, "DECLINE", world.maker, maker.clone())
            .await
            .unwrap(),
        "PROPOSED"
    );
    assert_eq!(
        review(second, "DECLINE", world.checker, checker.clone())
            .await
            .unwrap(),
        "DECLINED"
    );
    assert_eq!(account_status(&world, ada).await, "KYC_REQUIRED");
    let (state, _, can_start) = customer_state(&world, ada).await;
    assert_eq!((state.as_str(), can_start), ("UNSUCCESSFUL", true));
    // A customer cannot review.
    assert_eq!(
        sqlstate_as(
            &world.pool,
            "deypay_app",
            &format!("SELECT kyc.review_verification('{ada}', '{second}', 'APPROVE', 'Checked against the document')")
        )
        .await
        .as_deref(),
        Some("42501")
    );

    // An expired session can be restarted, but only within the daily limit.
    sqlx::query("UPDATE compliance.identity_verification_settings SET max_requests_per_day = 2")
        .execute(&world.pool)
        .await
        .unwrap();
    let efe = applicant(&world, "Efe", "Obi").await;
    let (third, _) = request(&world, efe).await;
    start_session(&world, third).await;
    assert_eq!(
        decide(
            &world,
            third,
            &third.to_string(),
            "Expired",
            ["Not Started", "Not Started", "Not Started"],
            None
        )
        .await,
        "EXPIRED"
    );
    let (state, _, can_start) = customer_state(&world, efe).await;
    assert_eq!((state.as_str(), can_start), ("EXPIRED", true));
    let (fourth, replayed) = request(&world, efe).await;
    assert!(!replayed);
    start_session(&world, fourth).await;
    assert_eq!(
        decide(
            &world,
            fourth,
            &fourth.to_string(),
            "Abandoned",
            ["Not Started", "Not Started", "Not Started"],
            None
        )
        .await,
        "ABANDONED"
    );
    assert_eq!(
        sqlstate_as(
            &world.pool,
            "deypay_app",
            &format!("SELECT * FROM kyc.request_verification('{efe}')")
        )
        .await
        .as_deref(),
        Some("KY429")
    );
    assert_eq!(account_status(&world, efe).await, "CONTACT_VERIFIED");
}

/// Records a fetched decision for `verification` as the worker would, with
/// the workflow and vendor_data the provider actually reported.
async fn decide_as(
    world: &World,
    verification: Uuid,
    workflow: Uuid,
    vendor: &str,
    checks: [&str; 3],
) -> String {
    sqlx::query("UPDATE compliance.identity_verifications SET next_check_at = now() WHERE id = $1")
        .bind(verification)
        .execute(&world.pool)
        .await
        .unwrap();
    let work = claim(world).await;
    let (id, lease, _) = work.iter().find(|w| w.0 == verification).unwrap().clone();
    sqlx::query_scalar("SELECT kyc.record_decision($1, $2, $3, $4, 'Approved', $5, $6, $7, true)")
        .bind(id)
        .bind(lease)
        .bind(workflow)
        .bind(vendor)
        .bind(checks[0])
        .bind(checks[1])
        .bind(checks[2])
        .fetch_one(&acting_as(&world.pool, "deypay_kyc_worker"))
        .await
        .unwrap()
}

/// Two authorized operators cannot approve identity evidence that belongs to
/// another verification or workflow, nor a missing check: correlation is
/// established by the fetched decision, never by review.
#[sqlx::test(migrator = "MIGRATOR")]
async fn review_cannot_approve_evidence_from_another_session_or_workflow(pool: PgPool) {
    let world = setup(pool).await;
    enable_kyc(&world).await;
    sqlx::query(
        "INSERT INTO audit.role_permissions(role_id, permission_id)
         SELECT r.id, p.id FROM audit.admin_roles r, audit.admin_permissions p
         WHERE r.role_code = 'WITHDRAWAL_OPERATIONS' AND p.permission_code IN ('KYC_REVIEW_VIEW', 'KYC_REVIEW_DECIDE')",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    let maker = session_as(&world.pool, MAKER);
    let checker = session_as(&world.pool, CHECKER);
    let review = |verification: Uuid, decision: &'static str, actor: Uuid, pool: PgPool| async move {
        sqlx::query_scalar::<_, String>(
            "SELECT kyc.review_verification($1, $2, $3, 'Compared the document with the profile')",
        )
        .bind(actor)
        .bind(verification)
        .bind(decision)
        .fetch_one(&pool)
        .await
    };
    let code = |result: Result<String, sqlx::Error>| {
        result
            .unwrap_err()
            .as_database_error()
            .and_then(|e| e.code())
            .map(|c| c.into_owned())
    };
    let all = ["Approved", "Approved", "Approved"];
    let workflow = Uuid::parse_str(WORKFLOW).unwrap();

    // Another customer's verification answered for this one.
    let gbenga = applicant(&world, "Gbenga", "Ade").await;
    let (mine, _) = request(&world, gbenga).await;
    start_session(&world, mine).await;
    let other = applicant(&world, "Halima", "Bello").await;
    let (theirs, _) = request(&world, other).await;
    assert_eq!(
        decide_as(&world, mine, workflow, &theirs.to_string(), all).await,
        "MANUAL_REVIEW"
    );
    // A different workflow (for example a weaker one) answered.
    let ifeoma = applicant(&world, "Ifeoma", "Udo").await;
    let (second, _) = request(&world, ifeoma).await;
    start_session(&world, second).await;
    assert_eq!(
        decide_as(&world, second, fresh_id(), &second.to_string(), all).await,
        "MANUAL_REVIEW"
    );
    for verification in [mine, second] {
        // The foreign outcomes were not kept as this customer's evidence.
        let (reason, correlated, doc, live, face): (
            String,
            bool,
            Option<String>,
            Option<String>,
            Option<String>,
        ) = sqlx::query_as(
            "SELECT review_reason, evidence_correlated, id_document, liveness, face_match
                 FROM compliance.identity_verifications WHERE id = $1",
        )
        .bind(verification)
        .fetch_one(&world.pool)
        .await
        .unwrap();
        assert_eq!((reason.as_str(), correlated), ("SESSION_MISMATCH", false));
        assert_eq!((doc, live, face), (None, None, None));
        // Neither operator can propose or confirm an approval.
        assert_eq!(
            code(review(verification, "APPROVE", world.maker, maker.clone()).await).as_deref(),
            Some("KY424")
        );
        assert_eq!(
            code(review(verification, "APPROVE", world.checker, checker.clone()).await).as_deref(),
            Some("KY424")
        );
        // Nor can the evidence be forced into an approval underneath them.
        assert_eq!(
            sqlx::query(
                "UPDATE compliance.identity_verifications SET status = 'APPROVED', review_reason = NULL,
                     decided_at = now() WHERE id = $1",
            )
            .bind(verification)
            .execute(&world.pool)
            .await
            .unwrap_err()
            .as_database_error()
            .and_then(|e| e.code())
            .as_deref(),
            Some("23514")
        );
    }
    assert_eq!(account_status(&world, gbenga).await, "KYC_PENDING");
    // Declining is still possible, and the customer may start again.
    assert_eq!(
        review(mine, "DECLINE", world.maker, maker.clone())
            .await
            .unwrap(),
        "PROPOSED"
    );
    assert_eq!(
        review(mine, "DECLINE", world.checker, checker.clone())
            .await
            .unwrap(),
        "DECLINED"
    );
    assert_eq!(account_status(&world, gbenga).await, "KYC_REQUIRED");
    assert!(customer_state(&world, gbenga).await.2);

    // A missing check on correlated evidence cannot be approved either.
    let jide = applicant(&world, "Jide", "Ola").await;
    let (third, _) = request(&world, jide).await;
    start_session(&world, third).await;
    assert_eq!(
        decide_as(
            &world,
            third,
            workflow,
            &third.to_string(),
            ["Approved", "", "Approved"]
        )
        .await,
        "MANUAL_REVIEW"
    );
    assert_eq!(
        code(review(third, "APPROVE", world.maker, maker.clone()).await).as_deref(),
        Some("KY422")
    );

    // Every decision carries the evidence it was made on.
    let evidence: Vec<serde_json::Value> = sqlx::query_scalar(
        "SELECT metadata FROM audit.audit_events
         WHERE action = 'IDENTITY_VERIFICATION_REVIEWED' AND resource_id = $1 ORDER BY created_at",
    )
    .bind(mine)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(evidence.len(), 2);
    assert!(
        evidence
            .iter()
            .all(|e| e["review_reason"] == "SESSION_MISMATCH"
                && e["evidence_correlated"] == false
                && e["decision"] == "DECLINE")
    );
    let fetched: serde_json::Value = sqlx::query_scalar(
        "SELECT detail FROM compliance.identity_verification_events
         WHERE verification_id = $1 AND event = 'DECISION_FETCHED'",
    )
    .bind(second)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(fetched["workflow_matches"], false);
    assert_eq!(fetched["vendor_data_matches"], true);
}

/// A provider double for the notification mailer: answers from a script and
/// records the idempotency id of every request. Nothing reaches Brevo.
struct ScriptedEmail {
    answers: Mutex<Vec<deypay_providers::resend::Delivery>>,
    seen: Mutex<Vec<Uuid>>,
}

impl deypay_providers::resend::EmailDelivery for ScriptedEmail {
    fn send<'a>(
        &'a self,
        id: Uuid,
        _message: &'a deypay_providers::resend::Message,
    ) -> deypay_providers::resend::SendResult<'a> {
        Box::pin(async move {
            self.seen.lock().unwrap().push(id);
            self.answers.lock().unwrap().remove(0)
        })
    }

    fn idempotency_seconds(&self) -> i32 {
        deypay_providers::brevo::IDEMPOTENCY_SECONDS
    }
}

/// Queues `count` support-reply emails for a fresh customer, oldest first.
async fn queued_emails(world: &World, n: u8, count: usize) -> Vec<Uuid> {
    let customer = world.customer(n, 0, false).await;
    let case: Uuid = sqlx::query_scalar(
        "SELECT case_id FROM withdrawals.create_support_case($1, $2, 'GENERAL', 'Help please',
             'Some details about my question.', NULL)",
    )
    .bind(customer.id)
    .bind(format!("mail-idempotency-{n}"))
    .fetch_one(&acting_as(&world.pool, "deypay_app"))
    .await
    .unwrap();
    for _ in 0..count {
        support_reply_event(world, case, "0 seconds").await;
    }
    project(world).await;
    sqlx::query_scalar(
        "SELECT id FROM notifications.email_deliveries WHERE user_id = $1 ORDER BY created_at, id",
    )
    .bind(customer.id)
    .fetch_all(&world.pool)
    .await
    .unwrap()
}

/// Brevo deduplicates a repeated idempotency key for a limited time. Inside
/// that window an unanswered or abandoned attempt is resent under the same
/// key; outside it an optional email is left UNCERTAIN, and a duplicate-request
/// answer is recorded as UNCERTAIN, never as acceptance, and never resent.
#[sqlx::test(migrator = "MIGRATOR")]
async fn notification_email_resends_only_under_the_provider_idempotency_key(pool: PgPool) {
    let world = setup(pool).await;
    world.configure().await;
    let mailer = acting_as(&world.pool, "deypay_notification_mailer");
    let deliveries = queued_emails(&world, 41, 2).await;
    assert_eq!(deliveries.len(), 2);
    let (optional, required) = (deliveries[0], deliveries[1]);
    sqlx::query(
        "UPDATE notifications.email_deliveries SET required = (id = $1) WHERE id = ANY($2)",
    )
    .bind(required)
    .bind(&deliveries)
    .execute(&world.pool)
    .await
    .unwrap();
    let state = |delivery: Uuid| {
        sqlx::query_as::<_, (String, Option<String>, Option<String>, i32, bool, bool)>(
            "SELECT status, failure_reason, last_outcome, attempts,
                    available_at <= idempotent_until - interval '30 seconds',
                    idempotent_until - first_attempt_at = interval '720 seconds'
             FROM notifications.email_deliveries WHERE id = $1",
        )
        .bind(delivery)
        .fetch_one(&world.pool)
    };
    let due = |delivery: Uuid| {
        sqlx::query(
            "UPDATE notifications.email_deliveries SET available_at = CASE WHEN id = $1 THEN now()
                 ELSE now() + interval '1 day' END WHERE status = 'PENDING'",
        )
        .bind(delivery)
        .execute(&world.pool)
    };
    let claim = || {
        sqlx::query_as::<_, (Uuid, Uuid)>(
            "SELECT delivery_id, lease FROM withdrawals.claim_notification_emails(10, 60, 720)",
        )
        .fetch_all(&mailer)
    };
    let finish = |delivery: Uuid, lease: Uuid, outcome: &'static str| {
        sqlx::query_scalar::<_, String>(
            "SELECT withdrawals.finish_notification_email($1, $2, $3, NULL,
                 CASE WHEN $3 = 'DUPLICATE' THEN NULL ELSE 600 END)",
        )
        .bind(delivery)
        .bind(lease)
        .bind(outcome)
        .fetch_one(&mailer)
    };
    let close_window = |delivery: Uuid| {
        sqlx::query(
            "UPDATE notifications.email_deliveries SET first_attempt_at = now() - interval '20 minutes',
                 idempotent_until = now() - interval '8 minutes' WHERE id = $1",
        )
        .bind(delivery)
        .execute(&world.pool)
    };

    // The window is bounded and fixed at the first attempt.
    for window in [-1, 1801] {
        assert_eq!(
            code_of(
                sqlx::query("SELECT * FROM withdrawals.claim_notification_emails(10, 60, $1)")
                    .bind(window)
                    .fetch_all(&mailer)
                    .await
            )
            .as_deref(),
            Some("NT400")
        );
    }

    // Optional email, no answer: resent under its key, due before the window
    // closes even though the worker asked for a ten-minute backoff.
    due(optional).await.unwrap();
    let claimed = claim().await.unwrap();
    assert_eq!(claimed.len(), 1);
    assert_eq!(
        finish(optional, claimed[0].1, "NO_ANSWER").await.unwrap(),
        "PENDING"
    );
    let (status, reason, outcome, attempts, early, window) = state(optional).await.unwrap();
    assert_eq!(
        (status.as_str(), reason, outcome.as_deref(), attempts),
        ("PENDING", None, Some("NO_ANSWER"), 1)
    );
    assert!(early && window);

    // Its worker then dies mid-send: inside the window it is offered again.
    due(optional).await.unwrap();
    let claimed = claim().await.unwrap();
    assert_eq!(claimed.iter().map(|c| c.0).collect::<Vec<_>>(), [optional]);
    sqlx::query("UPDATE notifications.email_deliveries SET locked_until = now() - interval '1 second' WHERE id = $1")
        .bind(optional)
        .execute(&world.pool)
        .await
        .unwrap();
    assert!(claim().await.unwrap().is_empty());
    let (status, _, outcome, attempts, early, window) = state(optional).await.unwrap();
    assert_eq!(
        (status.as_str(), outcome.as_deref(), attempts),
        ("PENDING", Some("LEASE_EXPIRED"), 2)
    );
    assert!(early && window, "the first attempt fixed the window");

    // Once the window has closed the key no longer protects it: an optional
    // email is never resent and is recorded as UNCERTAIN.
    close_window(optional).await.unwrap();
    due(optional).await.unwrap();
    assert!(claim().await.unwrap().is_empty());
    let (status, reason, ..) = state(optional).await.unwrap();
    assert_eq!(
        (status.as_str(), reason.as_deref()),
        ("UNCERTAIN", Some("LEASE_EXPIRED"))
    );

    // A required email outside the window is still sent at least once more;
    // a duplicate-request answer is not acceptance and ends its retries.
    due(required).await.unwrap();
    let claimed = claim().await.unwrap();
    assert_eq!(claimed.iter().map(|c| c.0).collect::<Vec<_>>(), [required]);
    assert_eq!(
        finish(required, claimed[0].1, "NO_ANSWER").await.unwrap(),
        "PENDING"
    );
    close_window(required).await.unwrap();
    due(required).await.unwrap();
    let claimed = claim().await.unwrap();
    assert_eq!(claimed.iter().map(|c| c.0).collect::<Vec<_>>(), [required]);
    assert_eq!(
        finish(required, claimed[0].1, "DUPLICATE").await.unwrap(),
        "UNCERTAIN"
    );
    let accepted: (String, Option<String>, Option<String>, bool) = sqlx::query_as(
        "SELECT status, failure_reason, last_outcome, provider_reference IS NULL AND accepted_at IS NULL
         FROM notifications.email_deliveries WHERE id = $1",
    )
    .bind(required)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        accepted,
        (
            "UNCERTAIN".into(),
            Some("ALREADY_PROCESSED".into()),
            Some("DUPLICATE".into()),
            true
        )
    );
    sqlx::query(
        "UPDATE notifications.email_deliveries SET available_at = now() - interval '1 day'",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    assert!(claim().await.unwrap().is_empty());
}

/// The real notification mailer against a scripted provider: the lost answer
/// and the retry carry the same idempotency id, and the provider's
/// duplicate-request answer stops further sends without recording acceptance.
#[sqlx::test(migrator = "MIGRATOR")]
async fn mailer_resends_with_a_stable_key_and_stops_at_a_duplicate_answer(pool: PgPool) {
    use deypay_providers::resend::Delivery as Sent;
    let world = setup(pool).await;
    world.configure().await;
    let deliveries = queued_emails(&world, 42, 1).await;
    let delivery = deliveries[0];
    let provider = std::sync::Arc::new(ScriptedEmail {
        answers: Mutex::new(vec![Sent::Uncertain, Sent::Duplicate]),
        seen: Mutex::new(Vec::new()),
    });
    let mailer = deypay_auth::notifications::NotificationMailer::sandbox(
        provider.clone(),
        deypay_shared::notifications::AppOrigin::parse("https://deypay.app", false).unwrap(),
    );
    let lane = acting_as(&world.pool, "deypay_notification_mailer");
    let row = || {
        sqlx::query_as::<_, (String, Option<String>, i32, Option<String>)>(
            "SELECT status, failure_reason, attempts, provider_reference
             FROM notifications.email_deliveries WHERE id = $1",
        )
        .bind(delivery)
        .fetch_one(&world.pool)
    };
    let release = || {
        sqlx::query("UPDATE notifications.email_deliveries SET available_at = now() WHERE status = 'PENDING'")
            .execute(&world.pool)
    };

    assert!(mailer.tick(&lane).await.unwrap());
    assert_eq!(row().await.unwrap(), ("PENDING".into(), None, 1, None));
    release().await.unwrap();
    assert!(mailer.tick(&lane).await.unwrap());
    assert_eq!(
        row().await.unwrap(),
        (
            "UNCERTAIN".into(),
            Some("ALREADY_PROCESSED".into()),
            2,
            None
        )
    );
    release().await.unwrap();
    assert!(!mailer.tick(&lane).await.unwrap());
    assert_eq!(*provider.seen.lock().unwrap(), [delivery, delivery]);
}

/// One-time verification (owner policy): an approved identity never expires
/// and is never renewed. Time passing, a late Didit "Expired" or "Declined"
/// notice and a new request change nothing, the worker never looks at it
/// again, and no verification outcome can move the account back.
#[sqlx::test(migrator = "MIGRATOR")]
async fn an_approved_identity_does_not_expire_or_need_renewal(pool: PgPool) {
    let world = setup(pool).await;
    enable_kyc(&world).await;
    let ada = applicant(&world, "Ada", "Okafor").await;
    let (verification, _) = request(&world, ada).await;
    let session = start_session(&world, verification).await;
    let workflow = Uuid::parse_str(WORKFLOW).unwrap();
    let approved = ["Approved", "Approved", "Approved"];
    assert_eq!(
        decide_as(
            &world,
            verification,
            workflow,
            &verification.to_string(),
            approved
        )
        .await,
        "APPROVED"
    );
    assert_eq!(account_status(&world, ada).await, "KYC_APPROVED");

    // Years later: nothing is due, and late provider notices are final.
    sqlx::query(
        "UPDATE compliance.identity_verifications SET next_check_at = now() - interval '3 years',
             url_expires_at = now() - interval '3 years' WHERE id = $1",
    )
    .bind(verification)
    .execute(&world.pool)
    .await
    .unwrap();
    assert!(claim(&world).await.iter().all(|w| w.0 != verification));
    for (event, status) in [("late-expired", "Expired"), ("late-declined", "Declined")] {
        let answer: String = sqlx::query_scalar("SELECT kyc.record_webhook($1, $2, $3)")
            .bind(session)
            .bind(event)
            .bind(status)
            .fetch_one(&acting_as(&world.pool, "deypay_provider_webhooks"))
            .await
            .unwrap();
        assert_eq!(answer, "FINAL");
    }
    assert!(claim(&world).await.iter().all(|w| w.0 != verification));

    // No new verification can be started, and the customer is told so.
    assert_eq!(
        code_of(
            sqlx::query("SELECT * FROM kyc.request_verification($1)")
                .bind(ada)
                .fetch_one(&acting_as(&world.pool, "deypay_app"))
                .await
        )
        .as_deref(),
        Some("KY409")
    );
    let (state, _, can_start) = customer_state(&world, ada).await;
    assert_eq!((state.as_str(), can_start), ("APPROVED", false));

    // No verification outcome moves an approved account back.
    for target in ["KYC_REQUIRED", "KYC_PENDING"] {
        sqlx::query("SELECT kyc.apply_status($1, $2)")
            .bind(ada)
            .bind(target)
            .execute(&world.pool)
            .await
            .unwrap();
    }
    assert_eq!(account_status(&world, ada).await, "KYC_APPROVED");
    let row: (String, i64) = sqlx::query_as(
        "SELECT v.status, (SELECT count(*) FROM compliance.identity_verifications w WHERE w.user_id = $2)
         FROM compliance.identity_verifications v WHERE v.id = $1",
    )
    .bind(verification)
    .bind(ada)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(row, ("APPROVED".into(), 1));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn manual_kyc_opens_only_by_policy_and_two_reviewers_can_revoke(pool: PgPool) {
    let world = setup(pool).await;
    let customer = applicant(&world, "Test", "Applicant").await;
    let app = acting_as(&world.pool, "deypay_app");
    let submit = |case: Uuid, policy: Uuid, db: PgPool| async move {
        sqlx::query_scalar::<_, Uuid>(
            "SELECT kyc.manual_submit($1,$2,$3,'PASSPORT',decode(repeat('ab',100),'hex'))",
        )
        .bind(customer)
        .bind(case)
        .bind(policy)
        .fetch_one(&db)
        .await
    };
    let mut case = fresh_id();
    let mut policy = fresh_id();
    assert!(submit(case, policy, app.clone()).await.is_err());
    sqlx::query("INSERT INTO compliance.manual_kyc_policies VALUES($1,true,ARRAY['PASSPORT'],ARRAY['AML','AGE'],18,5,
        'test retention','test compliance','test legal',decode(repeat('12',32),'hex'))")
        .bind(policy).execute(&world.pool).await.unwrap();
    assert_eq!(submit(case, policy, app.clone()).await.unwrap(), case);
    assert_eq!(submit(fresh_id(), policy, app.clone()).await.unwrap(), case);
    assert_eq!(account_status(&world, customer).await, "KYC_PENDING");
    assert!(
        sqlx::query("SELECT sealed_evidence FROM compliance.kyc_documents")
            .execute(&app)
            .await
            .is_err()
    );
    // Exercise the inner review interface with the existing operator-bound fixture sessions.
    sqlx::raw_sql("INSERT INTO audit.role_permissions(role_id,permission_id)
        SELECT r.id,p.id FROM audit.admin_roles r,audit.admin_permissions p WHERE r.role_code='WITHDRAWAL_OPERATIONS'
        AND p.permission_code IN ('KYC_REVIEW_VIEW','KYC_REVIEW_DECIDE');
        GRANT EXECUTE ON FUNCTION kyc.manual_evidence(uuid,uuid),kyc.manual_decision(uuid,uuid,text,text,jsonb)
        TO deypay_ledger_controller;").execute(&world.pool).await.unwrap();
    let maker = session_as(&world.pool, MAKER);
    let checker = session_as(&world.pool, CHECKER);
    assert!(
        sqlx::query("SELECT kyc.manual_evidence($1,$2)")
            .bind(world.maker)
            .bind(case)
            .execute(&app)
            .await
            .is_err()
    );
    enable_kyc(&world).await;
    assert!(
        sqlx::query("SELECT * FROM kyc.request_verification($1)")
            .bind(customer)
            .execute(&app)
            .await
            .is_err()
    );
    for (decision, reason, status) in [
        ("CORRECTIONS", "UNREADABLE_DOCUMENT", "KYC_REQUIRED"),
        ("REJECT", "DOCUMENT_INVALID", "KYC_REQUIRED"),
        ("APPROVE", "CHECKS_PASSED", "KYC_APPROVED"),
        ("REVOKE", "COMPLIANCE_REVIEW", "KYC_REQUIRED"),
    ] {
        for (actor, db) in [
            (world.maker, &maker),
            (world.maker, &maker),
            (world.checker, &checker),
        ] {
            sqlx::query("SELECT kyc.manual_evidence($1,$2)")
                .bind(actor)
                .bind(case)
                .execute(db)
                .await
                .unwrap();
            if decision == "APPROVE" {
                assert!(
                    sqlx::query("SELECT kyc.manual_decision($1,$2,'APPROVE','CHECKS_PASSED','{}')")
                        .bind(actor)
                        .bind(case)
                        .execute(db)
                        .await
                        .is_err()
                );
            }
            let outcome: String = sqlx::query_scalar(
                "SELECT kyc.manual_decision($1,$2,$3,$4,jsonb_build_object('AGE',true,'AML',true))",
            )
            .bind(actor)
            .bind(case)
            .bind(decision)
            .bind(reason)
            .fetch_one(db)
            .await
            .unwrap();
            if matches!(decision, "APPROVE" | "REJECT") {
                assert_ne!(outcome, "PROPOSED");
                break;
            }
            assert_eq!(outcome == "PROPOSED", actor == world.maker);
        }
        assert_eq!(account_status(&world, customer).await, status);
        if matches!(decision, "CORRECTIONS" | "REJECT") {
            if decision == "CORRECTIONS" {
                sqlx::query("UPDATE compliance.manual_kyc_policies SET enabled=false")
                    .execute(&world.pool)
                    .await
                    .unwrap();
                policy = fresh_id();
                sqlx::query("INSERT INTO compliance.manual_kyc_policies VALUES($1,true,ARRAY['PASSPORT'],ARRAY['AML','AGE'],18,5,
                    'test retention','test compliance','test legal',decode(repeat('12',32),'hex'),'test ordinary reviewer')")
                    .bind(policy).execute(&world.pool).await.unwrap();
            }
            let previous = case;
            case = submit(fresh_id(), policy, app.clone()).await.unwrap();
            assert_ne!(case, previous);
        }
    }
}
