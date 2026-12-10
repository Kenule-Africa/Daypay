//! Identity verification worker (Batch 3, DEC-042).
//!
//! Runs as its own worker mode (`WORKER_MODE=kyc`) under a login that holds
//! only `deypay_kyc_worker`; it is the only process with `DIDIT_API_KEY`.
//! It claims due work with `kyc.work`, creates Didit sessions for queued
//! requests, fetches decisions for open sessions and hands every result to the
//! database, which alone decides what it means (`kyc.record_decision`). The
//! customer's profile name is compared with the document name in memory and
//! only the yes/no answer is passed on.
use deypay_providers::didit::{Didit, DiditError, names_match};
use sqlx::{FromRow, PgPool};
use uuid::Uuid;

pub struct KycWorker {
    didit: Didit,
    batch: i32,
    lease: i32,
}

#[derive(FromRow)]
struct Work {
    verification_id: Uuid,
    lease: Uuid,
    action: String,
    session_id: Option<Uuid>,
    first_name: Option<String>,
    last_name: Option<String>,
}

impl KycWorker {
    pub fn new(didit: Didit) -> Self {
        Self {
            didit,
            batch: 10,
            lease: 60,
        }
    }

    pub fn from_env() -> Result<Option<Self>, &'static str> {
        let timeout = deypay_shared::config::email::number("DIDIT_TIMEOUT_SECONDS", 15, 1, 60)?;
        Ok(
            Didit::from_env(std::time::Duration::from_secs(timeout as u64))?.map(|didit| Self {
                didit,
                batch: 10,
                lease: (timeout + 30).max(30),
            }),
        )
    }

    pub async fn tick(&self, pool: &PgPool) -> sqlx::Result<bool> {
        let work = sqlx::query_as::<_, Work>(
            "SELECT verification_id, lease, action, session_id, first_name, last_name
             FROM kyc.work($1,$2,$3)",
        )
        .bind(self.didit.environment().as_str())
        .bind(self.batch)
        .bind(self.lease)
        .fetch_all(pool)
        .await?;
        let claimed = !work.is_empty();
        for item in work {
            let result = match item.action.as_str() {
                "CREATE" => self.create(pool, &item).await,
                _ => self.check(pool, &item).await,
            };
            match result {
                Ok(outcome) => tracing::info!(
                    verification_id = %item.verification_id,
                    action = %item.action,
                    outcome = %outcome,
                    "Identity verification work"
                ),
                Err(sqlx::Error::Database(e)) if e.code().as_deref() == Some("KY409") => {
                    tracing::warn!(verification_id = %item.verification_id, "Identity verification lease lost")
                }
                Err(error) => return Err(error),
            }
        }
        Ok(claimed)
    }

    async fn failure(&self, pool: &PgPool, item: &Work, error: DiditError) -> sqlx::Result<String> {
        let (outcome, retry) = match error {
            DiditError::Transient(seconds) => ("TRANSIENT", seconds.clamp(1, 86_400) as i32),
            DiditError::Permanent => ("PERMANENT", 900),
        };
        sqlx::query_scalar("SELECT kyc.record_failure($1,$2,$3,$4)")
            .bind(item.verification_id)
            .bind(item.lease)
            .bind(outcome)
            .bind(retry)
            .fetch_one(pool)
            .await
    }

    async fn create(&self, pool: &PgPool, item: &Work) -> sqlx::Result<String> {
        match self.didit.create_session(item.verification_id).await {
            Ok(session) => {
                sqlx::query_scalar(
                    "SELECT kyc.record_session($1,$2,$3,$4,$5,
                        CASE WHEN $6::text ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T' THEN $6::timestamptz END)",
                )
                .bind(item.verification_id)
                .bind(item.lease)
                .bind(self.didit.workflow())
                .bind(session.session_id)
                .bind(&session.url)
                .bind(session.expires_at.as_deref())
                .fetch_one(pool)
                .await
            }
            Err(error) => self.failure(pool, item, error).await,
        }
    }

    async fn check(&self, pool: &PgPool, item: &Work) -> sqlx::Result<String> {
        let Some(session) = item.session_id else {
            return self.failure(pool, item, DiditError::Transient(300)).await;
        };
        match self.didit.decision(session).await {
            Ok(decision) => {
                let names = match (&item.first_name, &item.last_name) {
                    (Some(first), Some(last)) => names_match(&decision.document_names, first, last),
                    _ => Some(false),
                };
                sqlx::query_scalar("SELECT kyc.record_decision($1,$2,$3,$4,$5,$6,$7,$8,$9)")
                    .bind(item.verification_id)
                    .bind(item.lease)
                    .bind(decision.workflow_id)
                    .bind(decision.vendor_data.as_deref())
                    .bind(&decision.status)
                    .bind(decision.id_document.as_deref())
                    .bind(decision.liveness.as_deref())
                    .bind(decision.face_match.as_deref())
                    .bind(names)
                    .fetch_one(pool)
                    .await
            }
            Err(error) => self.failure(pool, item, error).await,
        }
    }
}
