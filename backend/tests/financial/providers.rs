//! PostgreSQL tests for the provider framework (IMP-P8-001/003/006/007/010–012;
//! test strategy §§27–29; SEC-WHK-003–007, SEC-TST-004/005). Every scenario
//! runs the production migrations and grant scripts. Webhook intake runs as
//! deypay_provider_webhooks and worker calls as deypay_provider_worker; only
//! workflow calls that no runtime role holds yet run as the administrator.
//! No provider is contacted: provider answers are the documented OnSwitch
//! status values.
use deypay_finops::execution::provider_jobs::{PgProviderJobs, PgWebhookInbox};
use deypay_providers::contracts::operations::{
    ClaimedJob, Decision, JobKind, Observation, OperationState, ProviderEnvironment,
    ProviderJobStore, ProviderStoreError, StatusCheck, StatusReport, VerifiedWebhook,
    WebhookEventType, WebhookInbox, decide,
};
use deypay_shared::database::MIGRATOR;
use sqlx::PgPool;
use sqlx::postgres::PgPoolOptions;
use uuid::Uuid;

const SCRIPTS: [&str; 2] = [
    include_str!("../../../infrastructure/postgres/provider-roles.psql"),
    include_str!("../../../infrastructure/postgres/provider-grants.psql"),
];
const FIRST: &str = "064b519b-5087-d200-0000-00000000000e";
const SECOND: &str = "164b519b-5087-d200-0000-00000000000f";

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

/// Exercise probes with an actual inherited login. SET ROLE alone must fail.
#[sqlx::test(migrator = "MIGRATOR")]
async fn probes_require_the_dedicated_login_and_effective_grants(pool: PgPool) {
    use deypay_shared::database::WorkloadAccess;
    let world = setup(pool, None).await;
    let nonce: Uuid = sqlx::query_scalar("SELECT gen_random_uuid()")
        .fetch_one(&world.pool)
        .await
        .unwrap();
    let login = format!("probe_{}", nonce.simple());
    sqlx::raw_sql(&format!(
        "CREATE ROLE {login} LOGIN PASSWORD '{nonce}'; GRANT deypay_provider_worker TO {login}"
    ))
    .execute(&world.pool)
    .await
    .unwrap();
    let worker = PgPoolOptions::new()
        .max_connections(1)
        .connect_with(
            (*world.pool.connect_options())
                .clone()
                .username(&login)
                .password(&nonce.to_string()),
        )
        .await
        .unwrap();
    assert!(WorkloadAccess::Provider.ready(&worker).await);
    assert!(!WorkloadAccess::Webhooks.ready(&worker).await);
    assert!(!WorkloadAccess::Provider.ready(&world.pool).await);
    assert!(
        !WorkloadAccess::Provider
            .ready(&acting_as(&world.pool, "deypay_provider_worker"))
            .await
    );
    // Change only this disposable database while other suites verify cluster roles.
    sqlx::query("REVOKE EXECUTE ON FUNCTION integrations.process_provider_webhook(uuid,uuid) FROM deypay_provider_worker")
        .execute(&world.pool)
        .await
        .unwrap();
    assert!(!WorkloadAccess::Provider.ready(&worker).await);
    worker.close().await;
    sqlx::query(&format!("DROP ROLE {login}"))
        .execute(&world.pool)
        .await
        .unwrap();
}

struct World {
    pool: PgPool,
    inbox: PgWebhookInbox,
    jobs: PgProviderJobs,
}

/// Applies the provider scripts; declares the environment when one is given.
async fn setup(pool: PgPool, environment: Option<ProviderEnvironment>) -> World {
    for script in SCRIPTS {
        sqlx::raw_sql(script).execute(&pool).await.unwrap();
    }
    let declared = environment.unwrap_or(ProviderEnvironment::Sandbox);
    if let Some(environment) = environment {
        sqlx::query("INSERT INTO integrations.provider_environment(environment) VALUES ($1)")
            .bind(environment.as_str())
            .execute(&pool)
            .await
            .unwrap();
    }
    World {
        inbox: PgWebhookInbox::new(acting_as(&pool, "deypay_provider_webhooks"), declared),
        jobs: PgProviderJobs::new(acting_as(&pool, "deypay_provider_worker"), declared, 60),
        pool,
    }
}

/// The SQLSTATE of `sql` run as `role` (rolled back).
async fn sqlstate(pool: &PgPool, role: &str, sql: &str) -> Option<String> {
    let mut tx = pool.begin().await.unwrap();
    sqlx::query(&format!("SET LOCAL ROLE {role}"))
        .execute(&mut *tx)
        .await
        .unwrap();
    let error = sqlx::raw_sql(sql).execute(&mut *tx).await.err();
    error.and_then(|e| {
        e.as_database_error()
            .and_then(|db| db.code())
            .map(|c| c.into_owned())
    })
}

/// The SQLSTATE of `sql` run as the administrator (rolled back).
async fn refused(pool: &PgPool, sql: &str) -> Option<String> {
    let mut tx = pool.begin().await.unwrap();
    let error = sqlx::raw_sql(sql).execute(&mut *tx).await.err();
    error.and_then(|e| {
        e.as_database_error()
            .and_then(|db| db.code())
            .map(|c| c.into_owned())
    })
}

async fn scalar<T>(pool: &PgPool, sql: &str) -> T
where
    T: Send + Unpin + for<'r> sqlx::Decode<'r, sqlx::Postgres> + sqlx::Type<sqlx::Postgres>,
{
    sqlx::query_scalar(sql).fetch_one(pool).await.unwrap()
}

impl World {
    /// Creates a non-financial ONSWITCH operation as the owning workflow would.
    async fn create(
        &self,
        operation_type: &str,
        idempotency: &str,
        reference: Option<&str>,
    ) -> (Uuid, String, bool) {
        sqlx::query_as(
            "SELECT operation_id, operation_status, replayed FROM integrations.create_provider_operation(
                 'ONSWITCH', 'sandbox', $1, 'PAYOUT', NULL, 1, $2, $3, NULL, NULL)",
        )
        .bind(operation_type)
        .bind(idempotency)
        .bind(reference)
        .fetch_one(&self.pool)
        .await
        .unwrap()
    }

    async fn release(&self, operation: Uuid) -> String {
        sqlx::query_scalar("SELECT integrations.release_provider_operation($1)")
            .bind(operation)
            .fetch_one(&self.pool)
            .await
            .unwrap()
    }

    async fn claim_submission(&self, operation: Uuid) -> (String, Option<Uuid>, i32) {
        sqlx::query_as("SELECT claim_outcome, lease, attempt FROM integrations.claim_provider_submission($1, 30)")
            .bind(operation)
            .fetch_one(&self.pool)
            .await
            .unwrap()
    }

    async fn record_submission(
        &self,
        operation: Uuid,
        lease: Uuid,
        result: &str,
        external_reference: Option<&str>,
    ) -> String {
        sqlx::query_scalar(
            "SELECT integrations.record_provider_submission($1, $2, $3, $4, NULL, NULL, NULL)",
        )
        .bind(operation)
        .bind(lease)
        .bind(result)
        .bind(external_reference)
        .fetch_one(&self.pool)
        .await
        .unwrap()
    }

    /// Records a capability row as the database administrator does.
    async fn capability(&self, service: &str, environment: &str, level: &str, operational: bool) {
        sqlx::query(
            "INSERT INTO integrations.provider_capabilities(provider_id, service, environment, available,
                 production_approved, verification_level, evidence_reference, operational)
             SELECT id, $1, $2, $3 <> 'UNSUPPORTED', $3 = 'PRODUCTION_ENABLED', $3,
                 CASE WHEN $3 = 'UNSUPPORTED' THEN NULL ELSE 'docs.onswitch.xyz (test fixture)' END, $4
             FROM integrations.providers WHERE provider_code = 'ONSWITCH'",
        )
        .bind(service)
        .bind(environment)
        .bind(level)
        .bind(operational)
        .execute(&self.pool)
        .await
        .unwrap();
    }

    async fn status(&self, operation: Uuid) -> (String, Option<String>) {
        sqlx::query_as(
            "SELECT status, review_reason FROM integrations.provider_operations WHERE id = $1",
        )
        .bind(operation)
        .fetch_one(&self.pool)
        .await
        .unwrap()
    }

    /// An operation the provider accepted, with its status check armed.
    async fn submitted(&self, idempotency: &str, reference: &str) -> Uuid {
        let (operation, _, _) = self
            .create("STABLECOIN_PAYOUT", idempotency, Some(reference))
            .await;
        assert_eq!(self.release(operation).await, "READY");
        let (outcome, lease, _) = self.claim_submission(operation).await;
        assert_eq!(outcome, "CLAIMED");
        assert_eq!(
            self.record_submission(operation, lease.unwrap(), "ACCEPTED", Some(reference))
                .await,
            "SUBMITTED"
        );
        operation
    }

    /// Makes every provider job due now, as if time had passed.
    async fn time_passes(&self) {
        sqlx::query("UPDATE integrations.jobs SET available_at = now() WHERE job_type LIKE 'PROVIDER_%' AND status = 'PENDING'")
            .execute(&self.pool)
            .await
            .unwrap();
    }

    async fn claim_job(&self) -> Option<ClaimedJob> {
        self.jobs.claim(&["ONSWITCH"]).await.unwrap()
    }
}

fn payment_event(
    reference: &str,
    status: &str,
    observation: Observation,
    updated: &str,
) -> VerifiedWebhook {
    VerifiedWebhook {
        identity: format!("payment:{reference}:{status}:{updated}"),
        event_type: WebhookEventType::PaymentStatus,
        operation_reference: Some(reference.to_owned()),
        observation: Some(observation),
        provider_status: Some(status.to_owned()),
        data: serde_json::json!({"status": status, "reference": reference}),
        payload_sha256: [updated.len() as u8; 32],
    }
}

fn observed(observation: Observation, status: &str) -> StatusCheck {
    StatusCheck::Observed(StatusReport {
        observation,
        provider_status: Some(status.to_owned()),
        external_reference: None,
        evidence_sha256: [3; 32],
    })
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn the_database_lifecycle_matches_the_domain_model(pool: PgPool) {
    for from in OperationState::ALL {
        for to in OperationState::ALL {
            let allowed: bool =
                sqlx::query_scalar("SELECT integrations.provider_transition_allowed($1, $2)")
                    .bind(from.as_str())
                    .bind(to.as_str())
                    .fetch_one(&pool)
                    .await
                    .unwrap();
            assert_eq!(allowed, from.allows(to), "{from:?} -> {to:?}");
        }
        for observation in Observation::ALL {
            let decided: (Option<String>, Option<String>, bool) = sqlx::query_as(
                "SELECT next_status, review_reason, deferred FROM integrations.provider_observation_decision($1, $2)",
            )
            .bind(from.as_str())
            .bind(observation.as_str())
            .fetch_one(&pool)
            .await
            .unwrap();
            let expected = match decide(from, observation) {
                Decision::Transition(next) => (Some(next.as_str().to_owned()), None, false),
                Decision::Unchanged => (None, None, false),
                Decision::Review(reason) => (None, Some(reason.as_str().to_owned()), false),
                Decision::Defer => (None, None, true),
            };
            assert_eq!(decided, expected, "{from:?} + {observation:?}");
        }
    }
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn the_environment_is_declared_once_and_callers_must_match_it(pool: PgPool) {
    let world = setup(pool, None).await;
    assert_eq!(
        refused(&world.pool, "SELECT integrations.declared_environment()")
            .await
            .as_deref(),
        Some("PV001")
    );
    // Nothing works until the database administrator declares the environment.
    assert_eq!(
        world
            .inbox
            .record(
                "ONSWITCH",
                &payment_event(FIRST, "PROCESSING", Observation::InProgress, "t1")
            )
            .await,
        Err(ProviderStoreError::Unavailable)
    );
    sqlx::query("INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox')")
        .execute(&world.pool)
        .await
        .unwrap();
    for sql in [
        "UPDATE integrations.provider_environment SET environment = 'production'",
        "DELETE FROM integrations.provider_environment",
        "TRUNCATE integrations.provider_environment",
    ] {
        assert_eq!(
            refused(&world.pool, sql).await.as_deref(),
            Some("55000"),
            "{sql}"
        );
    }
    assert_eq!(
        refused(
            &world.pool,
            "INSERT INTO integrations.provider_environment(environment) VALUES ('production')"
        )
        .await
        .as_deref(),
        Some("23505")
    );
    // A process configured for production cannot use a sandbox database.
    let production = PgWebhookInbox::new(
        acting_as(&world.pool, "deypay_provider_webhooks"),
        ProviderEnvironment::Production,
    );
    assert_eq!(
        production
            .record(
                "ONSWITCH",
                &payment_event(FIRST, "PROCESSING", Observation::InProgress, "t1")
            )
            .await,
        Err(ProviderStoreError::Unavailable)
    );
    assert_eq!(
        sqlstate(
            &world.pool,
            "deypay_provider_worker",
            "SELECT * FROM integrations.claim_provider_job('production', ARRAY['ONSWITCH'], 60)"
        )
        .await
        .as_deref(),
        Some("PV002")
    );
    assert!(world.claim_job().await.is_none());
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn operations_are_idempotent_and_their_lifecycle_is_enforced(pool: PgPool) {
    let world = setup(pool, Some(ProviderEnvironment::Sandbox)).await;
    let (operation, status, replayed) = world
        .create("STABLECOIN_PAYOUT", "payout:1", Some(FIRST))
        .await;
    assert_eq!((status.as_str(), replayed), ("VALIDATED", false));
    // A retry after a timeout returns the same operation, never a second one.
    let (again, status, replayed) = world
        .create("STABLECOIN_PAYOUT", "payout:1", Some(FIRST))
        .await;
    assert_eq!(
        (again, status.as_str(), replayed),
        (operation, "VALIDATED", true)
    );
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM integrations.provider_operations"
        )
        .await,
        1
    );
    let create = |idempotency: &str, reference: &str| {
        format!(
            "SELECT * FROM integrations.create_provider_operation('ONSWITCH', 'sandbox', 'STABLECOIN_PAYOUT',
                 'PAYOUT', NULL, 1, '{idempotency}', '{reference}', NULL, NULL)"
        )
    };
    // The same key for a different request, or the same provider reference
    // for another operation, is refused.
    assert_eq!(
        refused(&world.pool, &create("payout:1", SECOND))
            .await
            .as_deref(),
        Some("PV005")
    );
    assert_eq!(
        refused(&world.pool, &create("payout:2", FIRST))
            .await
            .as_deref(),
        Some("23505")
    );
    assert_eq!(
        refused(
            &world.pool,
            "SELECT * FROM integrations.create_provider_operation('NUVIONX', 'sandbox', 'STABLECOIN_PAYOUT',
                 'PAYOUT', NULL, 1, 'payout:3', NULL, NULL, NULL)"
        )
        .await
        .as_deref(),
        Some("PV004")
    );
    assert_eq!(
        refused(
            &world.pool,
            "SELECT * FROM integrations.create_provider_operation('ONSWITCH', 'sandbox', 'payout',
                 'PAYOUT', NULL, 1, 'payout:3', NULL, NULL, NULL)"
        )
        .await
        .as_deref(),
        Some("PV006")
    );

    // One economic operation per transaction leg and authorized attempt.
    let customer: Uuid = scalar(
        &world.pool,
        "INSERT INTO identity.users(email, status, email_verified_at)
         VALUES ('provider-payout@customer.test', 'KYC_APPROVED', now()) RETURNING id",
    )
    .await;
    let transaction: Uuid = sqlx::query_scalar(
        "INSERT INTO payments.transactions(public_reference, user_id, transaction_type, status, source_asset_id,
             source_amount_minor)
         SELECT 'TX-' || gen_random_uuid(), $1, 'WITHDRAWAL', 'RESERVED', id, 1000000
         FROM wallets.assets WHERE symbol = 'USDC' RETURNING id",
    )
    .bind(customer)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    let financial = |idempotency: &str| {
        format!(
            "SELECT * FROM integrations.create_provider_operation('ONSWITCH', 'sandbox', 'STABLECOIN_PAYOUT',
                 'PAYOUT', '{transaction}', 1, '{idempotency}', NULL, NULL, NULL)"
        )
    };
    assert_eq!(refused(&world.pool, &financial("tx:1")).await, None);
    sqlx::raw_sql(&financial("tx:1"))
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(
        refused(&world.pool, &financial("tx:2")).await.as_deref(),
        Some("23505")
    );

    // The lifecycle refuses shortcuts, even from the administrator.
    let jump = format!(
        "UPDATE integrations.provider_operations SET status = 'CONFIRMED', transition_cause = 'WEBHOOK' WHERE id = '{operation}'"
    );
    assert_eq!(refused(&world.pool, &jump).await.as_deref(), Some("PV010"));
    assert_eq!(world.release(operation).await, "READY");
    assert_eq!(world.release(operation).await, "READY");
    let cancel = format!(
        "SELECT integrations.cancel_provider_operation('{operation}', 'CUSTOMER_CANCELLED')"
    );
    sqlx::raw_sql(&cancel).execute(&world.pool).await.unwrap();
    sqlx::raw_sql(&cancel).execute(&world.pool).await.unwrap();
    assert_eq!(
        world.status(operation).await,
        (String::from("REJECTED"), None)
    );
    let reopen = format!(
        "UPDATE integrations.provider_operations SET status = 'READY', transition_cause = 'RELEASE' WHERE id = '{operation}'"
    );
    assert_eq!(
        refused(&world.pool, &reopen).await.as_deref(),
        Some("PV010")
    );
    let rebind = format!(
        "UPDATE integrations.provider_operations SET provider_request_reference = '{SECOND}' WHERE id = '{operation}'"
    );
    assert_eq!(
        refused(&world.pool, &rebind).await.as_deref(),
        Some("55000")
    );

    // Every transition is recorded, append-only.
    let history: Vec<(Option<String>, String, String, Option<String>)> = sqlx::query_as(
        "SELECT previous_status, new_status, cause, error_code FROM integrations.provider_operation_transitions
         WHERE provider_operation_id = $1 ORDER BY id",
    )
    .bind(operation)
    .fetch_all(&world.pool)
    .await
    .unwrap();
    let step = |previous: Option<&str>, next: &str, cause: &str, error: Option<&str>| {
        (
            previous.map(str::to_owned),
            next.to_owned(),
            cause.to_owned(),
            error.map(str::to_owned),
        )
    };
    assert_eq!(
        history,
        vec![
            step(None, "CREATED", "CREATION", None),
            step(Some("CREATED"), "VALIDATED", "VALIDATION", None),
            step(Some("VALIDATED"), "READY", "RELEASE", None),
            step(
                Some("READY"),
                "REJECTED",
                "CANCELLATION",
                Some("CUSTOMER_CANCELLED")
            ),
        ]
    );
    assert_eq!(
        refused(
            &world.pool,
            "UPDATE integrations.provider_operation_transitions SET cause = 'WEBHOOK'"
        )
        .await
        .as_deref(),
        Some("55000")
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn submissions_are_gated_claimed_once_and_never_repeated_after_uncertainty(pool: PgPool) {
    let world = setup(pool, Some(ProviderEnvironment::Sandbox)).await;
    let (operation, _, _) = world
        .create("STABLECOIN_PAYOUT", "payout:1", Some(FIRST))
        .await;
    // Not released yet, then not enabled: nothing may be sent.
    assert_eq!(world.claim_submission(operation).await.0, "NOT_READY");
    world.release(operation).await;
    assert_eq!(
        world.claim_submission(operation).await,
        (String::from("NOT_ENABLED"), None, 0)
    );
    world
        .capability(
            "STABLECOIN_PAYOUT",
            "production",
            "PRODUCTION_ENABLED",
            true,
        )
        .await;
    assert_eq!(world.claim_submission(operation).await.0, "NOT_ENABLED");
    world
        .capability("STABLECOIN_PAYOUT", "sandbox", "DOCUMENTED", true)
        .await;

    // Two workers race for the same operation: exactly one may send it.
    let (first, second) = tokio::join!(
        world.claim_submission(operation),
        world.claim_submission(operation)
    );
    let mut outcomes = [first.0.clone(), second.0.clone()];
    outcomes.sort();
    assert_eq!(
        outcomes,
        [String::from("CLAIMED"), String::from("NOT_READY")]
    );
    let lease = first.1.or(second.1).unwrap();
    assert_eq!(world.status(operation).await.0, "SUBMITTING");

    // The request certainly never left: it may be sent again, by a new claim.
    let stranger = Uuid::from_u128(0x5eed);
    assert_eq!(
        world
            .record_submission(operation, stranger, "NOT_RECEIVED", None)
            .await,
        "LEASE_LOST"
    );
    assert_eq!(
        world
            .record_submission(operation, lease, "NOT_RECEIVED", None)
            .await,
        "READY"
    );
    let (claimed, lease, attempt) = world.claim_submission(operation).await;
    assert_eq!((claimed.as_str(), attempt), ("CLAIMED", 2));

    // The worker crashes after claiming: the request may have left, so the
    // operation becomes UNKNOWN and is resolved by lookup, never resent.
    sqlx::query("UPDATE integrations.provider_operations SET locked_until = now() - interval '1 second' WHERE id = $1")
        .bind(operation)
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(world.jobs.expire_submissions(10).await, Ok(1));
    assert_eq!(world.status(operation).await.0, "UNKNOWN");
    assert_eq!(world.claim_submission(operation).await.0, "NOT_READY");
    assert_eq!(
        world
            .record_submission(operation, lease.unwrap(), "ACCEPTED", Some(FIRST))
            .await,
        "LEASE_LOST"
    );
    let check: (String, i32) = sqlx::query_as(
        "SELECT status, attempts FROM integrations.jobs WHERE job_type = 'PROVIDER_STATUS_CHECK' AND execution_key = $1",
    )
    .bind(operation.to_string())
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(check, (String::from("PENDING"), 0));

    // An explicit UNSUPPORTED capability rejects; a non-operational one waits.
    let (unsupported, _, _) = world
        .create("STABLECOIN_SWAP", "swap:1", Some(SECOND))
        .await;
    world.release(unsupported).await;
    world
        .capability("STABLECOIN_SWAP", "sandbox", "UNSUPPORTED", true)
        .await;
    assert_eq!(world.claim_submission(unsupported).await.0, "REJECTED");
    let rejected: (String, Option<String>) = sqlx::query_as(
        "SELECT status, last_error_code FROM integrations.provider_operations WHERE id = $1",
    )
    .bind(unsupported)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        rejected,
        (
            String::from("REJECTED"),
            Some(String::from("CAPABILITY_UNSUPPORTED"))
        )
    );
    let (paused, _, _) = world.create("STABLECOIN_ONRAMP", "onramp:1", None).await;
    world.release(paused).await;
    world
        .capability("STABLECOIN_ONRAMP", "sandbox", "SANDBOX_TESTED", false)
        .await;
    assert_eq!(world.claim_submission(paused).await.0, "RESTRICTED");
    assert_eq!(world.status(paused).await.0, "READY");
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn production_dispatch_needs_an_approved_provider_and_production_evidence(pool: PgPool) {
    let world = setup(pool, Some(ProviderEnvironment::Production)).await;
    let (operation, _, _) = world
        .create("STABLECOIN_PAYOUT", "payout:1", Some(FIRST))
        .await;
    world.release(operation).await;
    // Sandbox evidence, or production evidence for a provider that is still a
    // candidate, never enables a production operation.
    world
        .capability("STABLECOIN_PAYOUT", "sandbox", "SANDBOX_TESTED", true)
        .await;
    assert_eq!(
        world.claim_submission(operation).await.0,
        "PROVIDER_UNAVAILABLE"
    );
    sqlx::query("UPDATE integrations.providers SET lifecycle_status = 'APPROVED', enabled = true WHERE provider_code = 'ONSWITCH'")
        .execute(&world.pool)
        .await
        .unwrap();
    assert_eq!(world.claim_submission(operation).await.0, "NOT_ENABLED");
    world
        .capability(
            "STABLECOIN_PAYOUT",
            "production",
            "CONTRACTUALLY_APPROVED",
            true,
        )
        .await;
    assert_eq!(world.claim_submission(operation).await.0, "NOT_ENABLED");
    let eligible: Vec<(Uuid, String, i32)> = sqlx::query_as(
        "SELECT * FROM integrations.eligible_providers('STABLECOIN_PAYOUT', NULL, NULL)",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert!(eligible.is_empty());
    sqlx::query(
        "UPDATE integrations.provider_capabilities SET verification_level = 'PRODUCTION_ENABLED', production_approved = true
         WHERE service = 'STABLECOIN_PAYOUT' AND environment = 'production'",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    let eligible: Vec<(Uuid, String, i32)> = sqlx::query_as(
        "SELECT * FROM integrations.eligible_providers('STABLECOIN_PAYOUT', NULL, NULL)",
    )
    .fetch_all(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        eligible
            .iter()
            .map(|(_, code, priority)| (code.as_str(), *priority))
            .collect::<Vec<_>>(),
        [("ONSWITCH", 100)]
    );
    assert_eq!(world.claim_submission(operation).await.0, "CLAIMED");
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn status_checks_move_operations_forward_and_never_backward(pool: PgPool) {
    let world = setup(pool, Some(ProviderEnvironment::Sandbox)).await;
    world
        .capability("STABLECOIN_PAYOUT", "sandbox", "DOCUMENTED", true)
        .await;
    let operation = world.submitted("payout:1", FIRST).await;
    // The first check waits for the provider to work.
    assert!(world.claim_job().await.is_none());
    world.time_passes().await;
    let job = world.claim_job().await.unwrap();
    assert_eq!(
        (job.kind, job.subject, job.attempt),
        (JobKind::StatusCheck, operation, 1)
    );
    let target = world.jobs.status_target(&job).await.unwrap().unwrap();
    assert_eq!(
        (
            target.provider_code.as_str(),
            target.request_reference.as_deref(),
            target.account_scope.as_str()
        ),
        ("ONSWITCH", Some(FIRST), "sandbox")
    );
    assert_eq!(
        world
            .jobs
            .record_status_check(&job, &observed(Observation::InProgress, "PROCESSING"))
            .await,
        Ok(String::from("APPLIED"))
    );
    assert_eq!(world.status(operation).await.0, "PENDING");
    // A replayed answer to a finished job changes nothing.
    assert_eq!(
        world
            .jobs
            .record_status_check(&job, &observed(Observation::Succeeded, "COMPLETED"))
            .await,
        Ok(String::from("LEASE_LOST"))
    );

    world.time_passes().await;
    let job = world.claim_job().await.unwrap();
    assert_eq!(job.attempt, 2);
    assert_eq!(
        world
            .jobs
            .record_status_check(&job, &observed(Observation::Succeeded, "COMPLETED"))
            .await,
        Ok(String::from("APPLIED"))
    );
    assert_eq!(
        world.status(operation).await,
        (String::from("CONFIRMED"), None)
    );
    let finished: (String, Option<String>) = sqlx::query_as(
        "SELECT status, last_error FROM integrations.jobs WHERE job_type = 'PROVIDER_STATUS_CHECK' AND execution_key = $1",
    )
    .bind(operation.to_string())
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(finished, (String::from("SUCCEEDED"), None));

    // An unanswered lookup is rescheduled no sooner than the provider asked.
    let pending = world.submitted("payout:2", SECOND).await;
    world.time_passes().await;
    let job = world.claim_job().await.unwrap();
    let mut failure = deypay_providers::contracts::operations::ProviderError::new(
        deypay_providers::contracts::operations::ProviderErrorKind::RateLimited,
        deypay_providers::contracts::operations::Delivery::Answered,
    );
    failure.retry_after_seconds = Some(600);
    assert_eq!(
        world
            .jobs
            .record_status_check(&job, &StatusCheck::LookupFailed(failure))
            .await,
        Ok(String::from("LOOKUP_FAILED"))
    );
    assert!(
        scalar::<bool>(
            &world.pool,
            &format!(
                "SELECT status = 'PENDING' AND last_error = 'LOOKUP_FAILED' AND available_at >= now() + interval '590 seconds'
                 FROM integrations.jobs WHERE execution_key = '{pending}'"
            )
        )
        .await
    );
    assert_eq!(world.status(pending).await.0, "SUBMITTED");

    // An operation no adapter can look up goes to review instead of looping.
    world.time_passes().await;
    let job = world.claim_job().await.unwrap();
    assert_eq!(
        world
            .jobs
            .record_status_check(&job, &StatusCheck::Unsupported)
            .await,
        Ok(String::from("UNSUPPORTED"))
    );
    assert_eq!(
        world.status(pending).await,
        (
            String::from("SUBMITTED"),
            Some(String::from("STATUS_LOOKUP_UNSUPPORTED"))
        )
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn verified_webhooks_are_recorded_once_and_applied_by_reference(pool: PgPool) {
    let world = setup(pool, Some(ProviderEnvironment::Sandbox)).await;
    world
        .capability("STABLECOIN_PAYOUT", "sandbox", "DOCUMENTED", true)
        .await;
    let operation = world.submitted("payout:1", FIRST).await;

    let processing = payment_event(FIRST, "PROCESSING", Observation::InProgress, "t1");
    let first = world.inbox.record("ONSWITCH", &processing).await.unwrap();
    let again = world.inbox.record("ONSWITCH", &processing).await.unwrap();
    assert!(!first.duplicate && again.duplicate && again.id == first.id);
    assert_eq!(
        scalar::<i64>(
            &world.pool,
            "SELECT count(*) FROM integrations.jobs WHERE job_type = 'PROVIDER_WEBHOOK'"
        )
        .await,
        1
    );
    let job = world.claim_job().await.unwrap();
    assert_eq!((job.kind, job.subject), (JobKind::Webhook, first.id));
    assert_eq!(
        world.jobs.process_webhook(&job).await,
        Ok(String::from("APPLIED"))
    );
    assert_eq!(world.status(operation).await.0, "PENDING");
    let recorded: (String, Option<Uuid>, Option<String>, String) = sqlx::query_as(
        "SELECT processing_status, provider_operation_id, processing_outcome, provider_account_scope
         FROM integrations.webhook_events WHERE id = $1",
    )
    .bind(first.id)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        recorded,
        (
            String::from("PROCESSED"),
            Some(operation),
            Some(String::from("APPLIED")),
            String::from("sandbox")
        )
    );

    // Completion, then a late PROCESSING delivery and a contradicting FAILED:
    // the final state stays and the contradiction goes to review.
    for (status, observation, updated, outcome) in [
        ("COMPLETED", Observation::Succeeded, "t2", "APPLIED"),
        ("PROCESSING", Observation::InProgress, "t0", "UNCHANGED"),
        ("FAILED", Observation::Failed, "t3", "REVIEW"),
    ] {
        world
            .inbox
            .record(
                "ONSWITCH",
                &payment_event(FIRST, status, observation, updated),
            )
            .await
            .unwrap();
        let job = world.claim_job().await.unwrap();
        assert_eq!(
            world.jobs.process_webhook(&job).await,
            Ok(String::from(outcome)),
            "{status}"
        );
    }
    assert_eq!(
        world.status(operation).await,
        (
            String::from("CONFIRMED"),
            Some(String::from("CONTRADICTION"))
        )
    );
    let review: (String, String, Option<String>) = sqlx::query_as(
        "SELECT new_status, cause, error_code FROM integrations.provider_operation_transitions
         WHERE provider_operation_id = $1 ORDER BY id DESC LIMIT 1",
    )
    .bind(operation)
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        review,
        (
            String::from("CONFIRMED"),
            String::from("WEBHOOK"),
            Some(String::from("CONTRADICTION"))
        )
    );

    // Unknown references, wallet movements without a normalized transfer
    // (Phase 9 turns those into deposit observations) and unrecognized events
    // are kept for review.
    let wallet = VerifiedWebhook {
        identity: String::from("wallet:65f1c2a9b8e7d6c5b4a39281:receive:0xabc:base:usdc:100"),
        event_type: WebhookEventType::WalletReceive,
        operation_reference: None,
        observation: None,
        provider_status: Some(String::from("receive")),
        data: serde_json::json!({"amount": 100, "asset": "base:usdc"}),
        payload_sha256: [5; 32],
    };
    for (event, outcome) in [
        (
            payment_event(SECOND, "COMPLETED", Observation::Succeeded, "t1"),
            "UNMATCHED",
        ),
        (wallet, "DEPOSIT_TRANSFER_MISSING"),
    ] {
        let recorded = world.inbox.record("ONSWITCH", &event).await.unwrap();
        let job = world.claim_job().await.unwrap();
        assert_eq!(
            world.jobs.process_webhook(&job).await,
            Ok(String::from(outcome))
        );
        let status: String = sqlx::query_scalar(
            "SELECT processing_status FROM integrations.webhook_events WHERE id = $1",
        )
        .bind(recorded.id)
        .fetch_one(&world.pool)
        .await
        .unwrap();
        assert_eq!(status, "UNDER_REVIEW", "{outcome}");
    }

    // Invalid records are refused outright.
    let mut malformed = payment_event(FIRST, "PROCESSING", Observation::InProgress, "t9");
    malformed.identity = String::from("payment with spaces");
    assert_eq!(
        world.inbox.record("ONSWITCH", &malformed).await,
        Err(ProviderStoreError::Invalid)
    );
    let mut orphan = payment_event(FIRST, "PROCESSING", Observation::InProgress, "t9");
    orphan.observation = None;
    assert_eq!(
        world.inbox.record("ONSWITCH", &orphan).await,
        Err(ProviderStoreError::Invalid)
    );
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn webhooks_for_an_operation_in_flight_wait_for_the_submission(pool: PgPool) {
    let world = setup(pool, Some(ProviderEnvironment::Sandbox)).await;
    world
        .capability("STABLECOIN_PAYOUT", "sandbox", "DOCUMENTED", true)
        .await;
    let (operation, _, _) = world
        .create("STABLECOIN_PAYOUT", "payout:1", Some(FIRST))
        .await;
    world.release(operation).await;
    let (_, lease, _) = world.claim_submission(operation).await;
    // The provider's webhook overtakes its own HTTP answer.
    let event = world
        .inbox
        .record(
            "ONSWITCH",
            &payment_event(FIRST, "PROCESSING", Observation::InProgress, "t1"),
        )
        .await
        .unwrap();
    let job = world.claim_job().await.unwrap();
    assert_eq!(
        world.jobs.process_webhook(&job).await,
        Ok(String::from("DEFERRED"))
    );
    assert_eq!(world.status(operation).await.0, "SUBMITTING");
    assert!(world.claim_job().await.is_none());
    assert_eq!(
        world
            .record_submission(operation, lease.unwrap(), "ACCEPTED", Some(FIRST))
            .await,
        "SUBMITTED"
    );
    sqlx::query(
        "UPDATE integrations.jobs SET available_at = now() WHERE job_type = 'PROVIDER_WEBHOOK'",
    )
    .execute(&world.pool)
    .await
    .unwrap();
    let job = world.claim_job().await.unwrap();
    assert_eq!((job.subject, job.attempt), (event.id, 2));
    assert_eq!(
        world.jobs.process_webhook(&job).await,
        Ok(String::from("APPLIED"))
    );
    assert_eq!(world.status(operation).await.0, "PENDING");
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn crashed_workers_lose_their_jobs_and_retries_are_bounded(pool: PgPool) {
    let world = setup(pool, Some(ProviderEnvironment::Sandbox)).await;
    world
        .capability("STABLECOIN_PAYOUT", "sandbox", "DOCUMENTED", true)
        .await;
    let operation = world.submitted("payout:1", FIRST).await;
    world
        .inbox
        .record(
            "ONSWITCH",
            &payment_event(FIRST, "PROCESSING", Observation::InProgress, "t1"),
        )
        .await
        .unwrap();
    let crashed = world.claim_job().await.unwrap();
    // The job stays leased until the lease expires.
    assert!(world.claim_job().await.is_none());
    sqlx::query(
        "UPDATE integrations.jobs SET locked_until = now() - interval '1 second' WHERE id = $1",
    )
    .bind(crashed.id)
    .execute(&world.pool)
    .await
    .unwrap();
    let recovered = world.claim_job().await.unwrap();
    assert_eq!((recovered.id, recovered.attempt), (crashed.id, 2));
    assert_ne!(recovered.lease, crashed.lease);
    assert_eq!(
        world.jobs.process_webhook(&crashed).await,
        Ok(String::from("LEASE_LOST"))
    );
    assert_eq!(
        world.jobs.process_webhook(&recovered).await,
        Ok(String::from("APPLIED"))
    );
    assert_eq!(world.status(operation).await.0, "PENDING");

    // A status check that never gets a final answer ends in review, not a loop.
    sqlx::query(
        "UPDATE integrations.jobs SET attempts = max_attempts, available_at = now()
         WHERE job_type = 'PROVIDER_STATUS_CHECK' AND execution_key = $1",
    )
    .bind(operation.to_string())
    .execute(&world.pool)
    .await
    .unwrap();
    assert!(world.claim_job().await.is_none());
    assert_eq!(
        world.status(operation).await,
        (
            String::from("PENDING"),
            Some(String::from("STATUS_UNRESOLVED"))
        )
    );
    let job: (String, Option<String>) = sqlx::query_as(
        "SELECT status, last_error FROM integrations.jobs WHERE job_type = 'PROVIDER_STATUS_CHECK' AND execution_key = $1",
    )
    .bind(operation.to_string())
    .fetch_one(&world.pool)
    .await
    .unwrap();
    assert_eq!(
        job,
        (
            String::from("DEAD_LETTER"),
            Some(String::from("ATTEMPTS_EXHAUSTED"))
        )
    );
    // The review flag stays until an operator review resolves it.
    let clear = format!(
        "UPDATE integrations.provider_operations SET review_reason = NULL WHERE id = '{operation}'"
    );
    assert_eq!(refused(&world.pool, &clear).await.as_deref(), Some("55000"));
}

#[sqlx::test(migrator = "MIGRATOR")]
async fn provider_roles_hold_only_their_own_interface(pool: PgPool) {
    let world = setup(pool, Some(ProviderEnvironment::Sandbox)).await;
    // The grant script is safe to apply again.
    sqlx::raw_sql(SCRIPTS[1])
        .execute(&world.pool)
        .await
        .unwrap();
    for (role, sql) in [
        (
            "deypay_provider_webhooks",
            "SELECT * FROM integrations.webhook_events",
        ),
        (
            "deypay_provider_webhooks",
            "SELECT * FROM integrations.claim_provider_job('sandbox', ARRAY['ONSWITCH'], 60)",
        ),
        (
            "deypay_provider_webhooks",
            "INSERT INTO integrations.jobs(job_type, execution_key, payload, max_attempts, available_at) VALUES ('PROVIDER_WEBHOOK', 'x', '{}', 1, now())",
        ),
        (
            "deypay_provider_worker",
            "SELECT * FROM integrations.provider_operations",
        ),
        (
            "deypay_provider_worker",
            "UPDATE integrations.provider_operations SET status = 'CONFIRMED'",
        ),
        (
            "deypay_provider_worker",
            "SELECT * FROM integrations.record_provider_webhook('sandbox', 'ONSWITCH', 'x', 'UNRECOGNIZED', repeat('0', 64), NULL, NULL, NULL, '{}')",
        ),
        (
            "deypay_provider_worker",
            "SELECT * FROM integrations.create_provider_operation('ONSWITCH', 'sandbox', 'STABLECOIN_PAYOUT', 'PAYOUT', NULL, 1, 'x', NULL, NULL, NULL)",
        ),
        (
            "deypay_provider_worker",
            "SELECT * FROM integrations.claim_provider_submission(gen_random_uuid(), 30)",
        ),
        ("deypay_provider_worker", "SELECT * FROM ledger.accounts"),
        (
            "deypay_app",
            "SELECT * FROM integrations.record_provider_webhook('sandbox', 'ONSWITCH', 'x', 'UNRECOGNIZED', repeat('0', 64), NULL, NULL, NULL, '{}')",
        ),
        (
            "deypay_app",
            "SELECT * FROM integrations.claim_provider_job('sandbox', ARRAY['ONSWITCH'], 60)",
        ),
    ] {
        assert_eq!(
            sqlstate(&world.pool, role, sql).await.as_deref(),
            Some("42501"),
            "{role}: {sql}"
        );
    }
}
