//! Customer identity verification API (API §17, Batch 3, DEC-042).
//!
//! Mount [`routes`] only through `auth.protect(..)`. Core never talks to
//! Didit and holds no Didit credential: starting a verification only queues
//! it (`kyc.request_verification`); the KYC worker creates the hosted session
//! and Core returns its link once it exists. `submit` records that the
//! customer came back from Didit, which is never evidence of a result; only
//! the decision the worker fetches from Didit can change the account status.
use crate::customers::routes::{error, json_response};
use axum::{
    Router,
    extract::State,
    http::StatusCode,
    response::Response,
    routing::{any, get, post},
};
use deypay_auth::authorization::browser::AuthenticatedCustomer;
use deypay_shared::database::DatabasePool;
use serde_json::{Value, json};
use sqlx::{PgPool, Row};
use std::sync::Arc;
use uuid::Uuid;

const STATUS: &str = "/api/v1/kyc/status";
const START: &str = "/api/v1/kyc/start";
const SUBMIT: &str = "/api/v1/kyc/submit";

pub struct VerificationApi {
    pub(super) pool: PgPool,
}

impl VerificationApi {
    /// The pool's login is the restricted API role (`deypay_app`).
    pub fn new(pool: DatabasePool) -> Arc<Self> {
        Arc::new(Self { pool })
    }
}

pub(super) type Api = State<Arc<VerificationApi>>;

pub fn routes(api: Arc<VerificationApi>) -> Router {
    Router::new()
        .route(STATUS, get(status))
        .route(START, post(start))
        .route(SUBMIT, post(submit))
        .route("/api/v1/kyc/manual", post(super::manual::submit))
        .with_state(api)
}

/// Mounted instead of [`routes`] when customer authentication is disabled.
pub fn unavailable() -> Router {
    let closed = any(|| async { unavailable_response() });
    [STATUS, START, SUBMIT, "/api/v1/kyc/manual"]
        .into_iter()
        .fold(Router::new(), |router, path| {
            router.route(path, closed.clone())
        })
}

pub(super) fn unavailable_response() -> Response {
    error(
        StatusCode::SERVICE_UNAVAILABLE,
        "SERVICE_UNAVAILABLE",
        "This service is unavailable",
        json!({}),
    )
}

pub(super) async fn view(pool: &PgPool, customer: Uuid) -> Result<Option<Value>, sqlx::Error> {
    let row = sqlx::query(
        "SELECT state, verification_id, session_url,
                to_char(url_expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') AS expires,
                can_start, account_status,
                to_char(updated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') AS updated,
                kyc.manual_status($1) AS manual FROM kyc.customer_status($1)",
    )
    .bind(customer)
    .fetch_optional(pool)
    .await?;
    Ok(row.map(|row| {
        let hosted_state: String = row.get("state");
        let account: String = row.get("account_status");
        let manual: Value = row.get("manual");
        let eligible = manual["eligible"] == true;
        let hosted_active = matches!(hosted_state.as_str(),
            "IN_PROGRESS" | "SUBMITTED" | "PENDING_REVIEW" | "ADDITIONAL_REVIEW");
        let state: &str = match account.as_str() {
            "KYC_APPROVED" => "APPROVED",
            "SUSPENDED" | "RESTRICTED" | "CLOSED" => "SUSPENDED",
            _ if hosted_active => &hosted_state,
            _ => match manual["status"].as_str() {
                Some("SUBMITTED" | "MANUAL_REVIEW") => "PENDING_REVIEW",
                Some("INFORMATION_REQUESTED") => "CORRECTIONS",
                Some("REJECTED") => "UNSUCCESSFUL",
                Some("EXPIRED") => "REVOKED",
                _ if eligible => "NOT_STARTED",
                _ if hosted_state == "APPROVED" => "UNAVAILABLE",
                _ => &hosted_state,
            }
        };
        let manual_case = !hosted_active && manual["case_id"].is_string()
            && (account != "KYC_APPROVED" || manual["status"] == "APPROVED");
        let (case_id, updated) = if manual_case {
            (manual["case_id"].as_str().map(str::to_owned), manual["updated_at"].as_str().map(str::to_owned))
        } else {
            (row.get::<Option<Uuid>, _>("verification_id").map(|id|id.to_string()),row.get::<Option<String>, _>("updated"))
        };
        let reason = manual["reason"].as_str().filter(|_|manual_case);
        json!({
            "manual": {"eligible": eligible, "document_types": manual["document_types"], "reason": reason},
            "kyc_case_id": case_id,
            "status": state.to_ascii_lowercase(),
            "financial_access_enabled": account == "KYC_APPROVED",
            "session_url": row.get::<Option<String>, _>("session_url"),
            "session_expires_at": row.get::<Option<String>, _>("expires"),
            "can_start": !eligible && state != "PENDING_REVIEW" && row.get::<bool, _>("can_start"),
            "updated_at": updated,
        })
    }))
}

pub(super) fn respond_view(
    result: Result<Option<Value>, sqlx::Error>,
    status: StatusCode,
) -> Response {
    match result {
        Ok(Some(data)) => json_response(status, json!({ "data": data })),
        Ok(None) => error(
            StatusCode::NOT_FOUND,
            "NOT_FOUND",
            "The requested resource was not found.",
            json!({}),
        ),
        Err(e) => {
            tracing::error!(error = %e, "Identity verification status unavailable");
            unavailable_response()
        }
    }
}

async fn status(State(api): Api, customer: AuthenticatedCustomer) -> Response {
    respond_view(view(&api.pool, customer.id()).await, StatusCode::OK)
}

/// Starts a verification, or returns the open one (idempotent). The hosted
/// link appears in `session_url` once the worker has created the session.
async fn start(State(api): Api, customer: AuthenticatedCustomer) -> Response {
    let requested =
        sqlx::query("SELECT verification_id, replayed FROM kyc.request_verification($1)")
            .bind(customer.id())
            .fetch_one(&api.pool)
            .await;
    match requested {
        Ok(row) => {
            let status = if row.get::<bool, _>("replayed") {
                StatusCode::OK
            } else {
                StatusCode::ACCEPTED
            };
            respond_view(view(&api.pool, customer.id()).await, status)
        }
        Err(sqlx::Error::Database(e)) => {
            let (status, code, message) = match e.code().as_deref() {
                Some("KY503") => (
                    StatusCode::SERVICE_UNAVAILABLE,
                    "KYC_UNAVAILABLE",
                    "Identity verification is not available yet.",
                ),
                Some("KY403") => (
                    StatusCode::FORBIDDEN,
                    "KYC_NOT_ALLOWED",
                    "This account cannot start identity verification.",
                ),
                Some("KY409") => (
                    StatusCode::CONFLICT,
                    "KYC_ALREADY_APPROVED",
                    "Your identity is already verified.",
                ),
                Some("KY412") => (
                    StatusCode::CONFLICT,
                    "PROFILE_REQUIRED",
                    "Add your legal first and last name to your profile first.",
                ),
                Some("KY429") => (
                    StatusCode::TOO_MANY_REQUESTS,
                    "KYC_RATE_LIMITED",
                    "Too many verification attempts today. Try again tomorrow.",
                ),
                _ => {
                    tracing::error!(code = ?e.code(), "Identity verification request failed");
                    return unavailable_response();
                }
            };
            error(status, code, message, json!({}))
        }
        Err(e) => {
            tracing::error!(error = %e, "Identity verification request failed");
            unavailable_response()
        }
    }
}

/// The customer came back from Didit: show "submitted" and check now.
async fn submit(State(api): Api, customer: AuthenticatedCustomer) -> Response {
    match sqlx::query_scalar::<_, bool>("SELECT kyc.customer_returned($1)")
        .bind(customer.id())
        .fetch_one(&api.pool)
        .await
    {
        Ok(_) => respond_view(view(&api.pool, customer.id()).await, StatusCode::OK),
        Err(e) => {
            tracing::error!(error = %e, "Identity verification return could not be recorded");
            unavailable_response()
        }
    }
}
