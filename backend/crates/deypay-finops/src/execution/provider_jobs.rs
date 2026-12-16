//! PostgreSQL side of the provider framework (IMP-P8-007/010/011/012). Every
//! write goes through the SECURITY DEFINER functions of migration
//! 202612010001: the webhook listener's login holds only
//! deypay_provider_webhooks and the worker's only deypay_provider_worker.
//! Neither reaches the ledger.
use deypay_providers::contracts::operations::{
    ClaimedJob, EvidenceFailure, JobKind, OperationReferences, ProviderEnvironment,
    ProviderJobRunner, ProviderJobStore, ProviderStoreError, RecordedWebhook, SealedEvidence,
    StatusCheck, VerifiedWebhook, WebhookInbox,
};
use deypay_providers::onswitch::{OnSwitch, OnSwitchConfig};
use deypay_shared::config::Environment;
use sqlx::{FromRow, PgPool};
use uuid::Uuid;

/// Logs only the SQLSTATE: database messages can echo the values involved.
fn store_error(error: sqlx::Error) -> ProviderStoreError {
    let code = error
        .as_database_error()
        .and_then(|database| database.code())
        .map(|code| code.into_owned());
    tracing::warn!(sqlstate = ?code, "Provider database call failed");
    if code.as_deref() == Some("PV006") {
        ProviderStoreError::Invalid
    } else {
        ProviderStoreError::Unavailable
    }
}

/// IMP-P8-010: the webhook inbox, written only through
/// `integrations.record_provider_webhook`.
#[derive(Clone)]
pub struct PgWebhookInbox {
    pool: PgPool,
    environment: ProviderEnvironment,
}

impl PgWebhookInbox {
    /// `environment` must be the one the database declares; the database
    /// refuses anything else.
    pub fn new(pool: PgPool, environment: ProviderEnvironment) -> Self {
        Self { pool, environment }
    }
}

impl PgWebhookInbox {
    async fn insert<'c, E: sqlx::PgExecutor<'c>>(
        &self,
        executor: E,
        provider_code: &str,
        event: &VerifiedWebhook,
    ) -> Result<RecordedWebhook, ProviderStoreError> {
        let (id, duplicate): (Uuid, bool) = sqlx::query_as(
            "SELECT webhook_id, duplicate FROM integrations.record_provider_webhook($1, $2, $3, $4, $5, $6, $7, $8, $9)",
        )
        .bind(self.environment.as_str())
        .bind(provider_code)
        .bind(event.identity.as_str())
        .bind(event.event_type.as_str())
        .bind(hex::encode(event.payload_sha256))
        .bind(event.operation_reference.as_deref())
        .bind(event.provider_status.as_deref())
        .bind(event.observation.map(|observation| observation.as_str()))
        .bind(&event.data)
        .fetch_one(executor)
        .await
        .map_err(store_error)?;
        Ok(RecordedWebhook { id, duplicate })
    }
}

impl WebhookInbox for PgWebhookInbox {
    async fn record(
        &self,
        provider_code: &str,
        event: &VerifiedWebhook,
    ) -> Result<RecordedWebhook, ProviderStoreError> {
        self.insert(&self.pool, provider_code, event).await
    }

    /// DEC-061: the record and its sealed evidence commit together. A
    /// redelivery keeps the evidence already stored; a body that differs from
    /// the recorded one is not stored, and the record stands.
    async fn record_with_evidence(
        &self,
        provider_code: &str,
        event: &VerifiedWebhook,
        evidence: &SealedEvidence,
    ) -> Result<RecordedWebhook, ProviderStoreError> {
        let mut tx = self.pool.begin().await.map_err(store_error)?;
        let recorded = self.insert(&mut *tx, provider_code, event).await?;
        let outcome: String = sqlx::query_scalar(
            "SELECT integrations.record_webhook_evidence($1, $2, $3, $4, $5, $6)",
        )
        .bind(recorded.id)
        .bind(&evidence.key_version)
        .bind(&evidence.key_reference)
        .bind(&evidence.sealed)
        .bind(evidence.payload_sha256.as_slice())
        .bind(evidence.byte_length)
        .fetch_one(&mut *tx)
        .await
        .map_err(store_error)?;
        tx.commit().await.map_err(store_error)?;
        if outcome == "MISMATCH" {
            tracing::warn!(
                provider = provider_code,
                webhook = %recorded.id,
                "A redelivered webhook body differs from the recorded one; its evidence was not stored"
            );
        }
        Ok(recorded)
    }

    async fn record_evidence_failure(&self, provider_code: &str, failure: EvidenceFailure) {
        tracing::error!(
            provider = provider_code,
            failure = failure.as_str(),
            "Webhook evidence could not be kept; the delivery was refused"
        );
        if let Err(error) =
            sqlx::query("SELECT integrations.record_webhook_evidence_failure($1, $2)")
                .bind(provider_code)
                .bind(failure.as_str())
                .execute(&self.pool)
                .await
        {
            // Logged by store_error; the refusal itself stands either way.
            let _ = store_error(error);
        }
    }
}

/// IMP-P8-011/012: durable provider jobs in `integrations.jobs`.
pub struct PgProviderJobs {
    pool: PgPool,
    environment: ProviderEnvironment,
    lease_seconds: i32,
}

impl PgProviderJobs {
    pub fn new(pool: PgPool, environment: ProviderEnvironment, lease_seconds: i32) -> Self {
        Self {
            pool,
            environment,
            lease_seconds,
        }
    }
}

#[derive(FromRow)]
struct ClaimRow {
    job_id: Uuid,
    job_kind: String,
    lease: Uuid,
    attempt: i32,
    subject: Uuid,
}

#[derive(FromRow)]
struct TargetRow {
    operation_id: Uuid,
    provider_code: String,
    account_scope: String,
    operation_type: String,
    request_reference: Option<String>,
    external_reference: Option<String>,
    correlation_id: Uuid,
}

impl ProviderJobStore for PgProviderJobs {
    async fn expire_submissions(&self, limit: u32) -> Result<u32, ProviderStoreError> {
        let limit = i32::try_from(limit.clamp(1, 1000)).unwrap_or(1000);
        let expired: i32 =
            sqlx::query_scalar("SELECT integrations.expire_provider_submissions($1)")
                .bind(limit)
                .fetch_one(&self.pool)
                .await
                .map_err(store_error)?;
        Ok(u32::try_from(expired).unwrap_or(0))
    }

    async fn claim(&self, providers: &[&str]) -> Result<Option<ClaimedJob>, ProviderStoreError> {
        let codes: Vec<String> = providers.iter().map(|code| (*code).to_owned()).collect();
        let row: Option<ClaimRow> = sqlx::query_as(
            "SELECT job_id, job_kind, lease, attempt, subject FROM integrations.claim_provider_job($1, $2, $3)",
        )
        .bind(self.environment.as_str())
        .bind(codes)
        .bind(self.lease_seconds)
        .fetch_optional(&self.pool)
        .await
        .map_err(store_error)?;
        let Some(row) = row else {
            return Ok(None);
        };
        let kind = match row.job_kind.as_str() {
            "PROVIDER_WEBHOOK" => JobKind::Webhook,
            "PROVIDER_STATUS_CHECK" => JobKind::StatusCheck,
            _ => return Err(ProviderStoreError::Invalid),
        };
        Ok(Some(ClaimedJob {
            id: row.job_id,
            kind,
            lease: row.lease,
            attempt: row.attempt,
            subject: row.subject,
        }))
    }

    async fn process_webhook(&self, job: &ClaimedJob) -> Result<String, ProviderStoreError> {
        sqlx::query_scalar("SELECT integrations.process_provider_webhook($1, $2)")
            .bind(job.id)
            .bind(job.lease)
            .fetch_one(&self.pool)
            .await
            .map_err(store_error)
    }

    async fn status_target(
        &self,
        job: &ClaimedJob,
    ) -> Result<Option<OperationReferences>, ProviderStoreError> {
        let row: Option<TargetRow> = sqlx::query_as(
            "SELECT operation_id, provider_code, account_scope, operation_type, request_reference,
                    external_reference, correlation_id
             FROM integrations.provider_status_target($1, $2)",
        )
        .bind(job.id)
        .bind(job.lease)
        .fetch_optional(&self.pool)
        .await
        .map_err(store_error)?;
        Ok(row.map(|row| OperationReferences {
            operation_id: row.operation_id,
            provider_code: row.provider_code,
            account_scope: row.account_scope,
            operation_type: row.operation_type,
            request_reference: row.request_reference,
            external_reference: row.external_reference,
            correlation_id: row.correlation_id,
        }))
    }

    async fn record_status_check(
        &self,
        job: &ClaimedJob,
        check: &StatusCheck,
    ) -> Result<String, ProviderStoreError> {
        let (result, status, reference, evidence, delay) = match check {
            StatusCheck::Observed(report) => (
                report.observation.as_str(),
                report.provider_status.as_deref(),
                report.external_reference.as_deref(),
                Some(report.evidence_sha256.to_vec()),
                0,
            ),
            StatusCheck::LookupFailed(error) => (
                "LOOKUP_FAILED",
                None,
                None,
                None,
                error.retry_after_seconds.map_or(0, |seconds| {
                    i32::try_from(seconds.min(86_400)).unwrap_or(86_400)
                }),
            ),
            StatusCheck::Unsupported => ("UNSUPPORTED", None, None, None, 0),
        };
        sqlx::query_scalar(
            "SELECT integrations.record_provider_status_check($1, $2, $3, $4, $5, $6, $7)",
        )
        .bind(job.id)
        .bind(job.lease)
        .bind(result)
        .bind(status)
        .bind(reference)
        .bind(evidence)
        .bind(delay)
        .fetch_one(&self.pool)
        .await
        .map_err(store_error)
    }
}

/// The provider worker (IMP-P8-011): applies verified webhooks and checks the
/// status of pending and uncertain operations, one job per tick. Disabled
/// unless ONSWITCH_ENABLED is true. Its database login must hold
/// deypay_provider_worker only.
pub struct ProviderWorker {
    runner: ProviderJobRunner<PgProviderJobs, OnSwitch>,
    /// Checks DEYPAY's provider asset mappings against the live catalog.
    catalog: OnSwitch,
    pool: PgPool,
    rate_checked: std::sync::Mutex<Option<std::time::Instant>>,
    catalog_checked: std::sync::Mutex<Option<std::time::Instant>>,
    coverage_checked: std::sync::Mutex<Option<std::time::Instant>>,
}

/// How often the provider asset mappings are checked against `GET /asset`.
const CATALOG_INTERVAL: std::time::Duration = std::time::Duration::from_secs(30 * 60);

impl ProviderWorker {
    pub fn from_env(deployment: Environment, pool: PgPool) -> Result<Option<Self>, &'static str> {
        let Some(config) = OnSwitchConfig::from_env(deployment)? else {
            return Ok(None);
        };
        let lease =
            deypay_shared::config::email::number("PROVIDER_JOB_LEASE_SECONDS", 60, 30, 600)?;
        if u64::from(lease as u32) < config.request_timeout().as_secs() + 5 {
            return Err(
                "Provider job lease must exceed the request timeout by at least five seconds",
            );
        }
        let jobs = PgProviderJobs::new(pool.clone(), config.environment(), lease);
        Ok(Some(Self {
            runner: ProviderJobRunner::new(jobs, vec![OnSwitch::new(&config)?]),
            catalog: OnSwitch::new(&config)?,
            pool,
            rate_checked: std::sync::Mutex::new(None),
            catalog_checked: std::sync::Mutex::new(None),
            coverage_checked: std::sync::Mutex::new(None),
        }))
    }

    /// At most every 30 minutes (and first at startup): records the
    /// catalog's verdict on each DEYPAY provider asset mapping. Only a
    /// CATALOG_VERIFIED mapping can be used to move funds; duplicated or
    /// conflicting catalog entries are never resolved silently.
    async fn check_catalog(&self) {
        let due = {
            let Ok(mut checked) = self.catalog_checked.lock() else {
                return;
            };
            if checked.is_some_and(|at| at.elapsed() < CATALOG_INTERVAL) {
                false
            } else {
                *checked = Some(std::time::Instant::now());
                true
            }
        };
        if !due {
            return;
        }
        let (catalog, digest) = match self.catalog.catalog_for_reconciliation().await {
            Ok(answer) => answer,
            Err(error) => {
                tracing::warn!(provider_error = ?error.code(), "Provider asset catalog unavailable");
                return;
            }
        };
        let verdicts: Result<Vec<(String, String, Option<String>)>, sqlx::Error> = sqlx::query_as(
            "SELECT provider_asset_code, status, detail
             FROM integrations.reconcile_provider_catalog('ONSWITCH', $1, $2)",
        )
        .bind(catalog)
        .bind(digest.to_vec())
        .fetch_all(&self.pool)
        .await;
        match verdicts {
            Ok(verdicts) => {
                for (code, status, detail) in verdicts {
                    if status == "CATALOG_VERIFIED" {
                        tracing::info!(asset = %code, detail = ?detail, "Provider asset mapping verified");
                    } else {
                        tracing::warn!(asset = %code, status = %status, detail = ?detail, "Provider asset mapping not verified");
                    }
                }
            }
            Err(error) => {
                let code = error
                    .as_database_error()
                    .and_then(|db| db.code())
                    .map(|c| c.into_owned());
                tracing::warn!(sqlstate = ?code, "Provider asset catalog check failed");
            }
        }
    }

    /// DEC-058: at most every 30 minutes (and first at startup), records the
    /// provider's payout band for each NG/NGN corridor and direction. A band
    /// is applied to quotes only while it is fresh (two hours), so a failed
    /// read never leaves an old band in force for long.
    async fn check_coverage(&self) {
        {
            let Ok(mut checked) = self.coverage_checked.lock() else {
                return;
            };
            if checked.is_some_and(|at| at.elapsed() < CATALOG_INTERVAL) {
                return;
            }
            *checked = Some(std::time::Instant::now());
        }
        for direction in ["ONRAMP", "OFFRAMP"] {
            let (coverage, digest) = match self.catalog.coverage(direction).await {
                Ok(answer) => answer,
                Err(error) => {
                    tracing::warn!(direction, provider_error = ?error.code(), "Provider coverage unavailable");
                    continue;
                }
            };
            let changes: Result<Vec<(String, String, String, String)>, sqlx::Error> =
                sqlx::query_as(
                    "SELECT country, currency, channel, change
                     FROM integrations.record_provider_coverage('ONSWITCH', $1, $2, $3)",
                )
                .bind(direction)
                .bind(coverage)
                .bind(digest.to_vec())
                .fetch_all(&self.pool)
                .await;
            match changes {
                Ok(changes) => {
                    for (country, currency, channel, change) in changes {
                        if change != "UNCHANGED" {
                            tracing::info!(direction, %country, %currency, %channel, %change, "Provider payout band recorded");
                        }
                    }
                }
                Err(error) => {
                    let code = error
                        .as_database_error()
                        .and_then(|db| db.code())
                        .map(|c| c.into_owned());
                    tracing::warn!(direction, sqlstate = ?code, "Provider coverage could not be recorded");
                }
            }
        }
    }

    async fn refresh_rate(&self) {
        {
            let Ok(mut last) = self.rate_checked.lock() else {
                return;
            };
            if last.is_some_and(|at| at.elapsed().as_secs() < 300) {
                return;
            }
            *last = Some(std::time::Instant::now());
        }
        if let Ok(rate) = self.catalog.ngn_display_rate().await
            && sqlx::query("SELECT integrations.record_wallet_rate($1)")
                .bind(rate)
                .execute(&self.pool)
                .await
                .is_ok()
        {
            return;
        }
        tracing::warn!("Wallet display rate unavailable");
    }

    /// Processes at most one job; returns whether there was work.
    pub async fn tick(&self) -> Result<bool, ProviderStoreError> {
        self.check_catalog().await;
        self.check_coverage().await;
        self.refresh_rate().await;
        let report = self.runner.tick().await?;
        if report.expired_submissions > 0 {
            tracing::warn!(
                count = report.expired_submissions,
                "Provider submissions whose worker lost its lease are now UNKNOWN"
            );
        }
        if let Some(processed) = &report.job {
            tracing::info!(
                job_id = %processed.job.id,
                kind = ?processed.job.kind,
                attempt = processed.job.attempt,
                outcome = %processed.outcome,
                correlation_id = ?processed.correlation_id,
                provider_error = ?processed.provider_error.map(|error| error.code()),
                "Provider job processed"
            );
        }
        Ok(report.worked())
    }
}
