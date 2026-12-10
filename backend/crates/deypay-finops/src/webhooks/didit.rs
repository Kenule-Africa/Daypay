//! Didit identity verification notices (Batch 3, DEC-042).
//!
//! Served by the provider webhook listener at `POST /api/v1/webhooks/didit`.
//! An authenticated, fresh notice only marks the session due with
//! `kyc.record_webhook`: the KYC worker then fetches the decision from Didit
//! itself, so a forged, replayed, duplicated or out-of-order notice cannot
//! decide anything. Didit retries on 5xx, so a notice is acknowledged only
//! once recorded.
use axum::{
    Router,
    body::to_bytes,
    extract::{Request, State},
    http::StatusCode,
    response::Response,
    routing::post,
};
use deypay_providers::didit::{DiditWebhooks, NoticeRejection};
use deypay_shared::errors::{error, json_response};
use serde_json::json;
use sqlx::PgPool;
use std::sync::Arc;

pub const PATH: &str = "/api/v1/webhooks/didit";
const MAX_NOTICE_BYTES: usize = 256 * 1024;

#[derive(Clone)]
struct Notices {
    hooks: Arc<DiditWebhooks>,
    pool: PgPool,
}

pub fn routes(hooks: DiditWebhooks, pool: PgPool) -> Router {
    Router::new()
        .route(PATH, post(receive))
        .with_state(Notices {
            hooks: Arc::new(hooks),
            pool,
        })
}

async fn receive(State(notices): State<Notices>, request: Request) -> Response {
    let (parts, body) = request.into_parts();
    let Ok(body) = to_bytes(body, MAX_NOTICE_BYTES).await else {
        return error(
            StatusCode::PAYLOAD_TOO_LARGE,
            "PAYLOAD_TOO_LARGE",
            "The webhook body is too large.",
            json!({}),
        );
    };
    // A repeated header is ambiguous and counts as absent.
    let header = |name: &str| {
        let mut values = parts.headers.get_all(name).iter();
        match (values.next(), values.next()) {
            (Some(value), None) => value.to_str().ok().map(str::to_owned),
            _ => None,
        }
    };
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let notice = match notices.hooks.read(header, &body, now) {
        Ok(notice) => notice,
        Err(NoticeRejection::Malformed) => {
            return error(
                StatusCode::BAD_REQUEST,
                "INVALID_REQUEST",
                "The webhook body is not a verification notice.",
                json!({}),
            );
        }
        Err(reason) => {
            tracing::warn!(reason = ?reason, "Didit webhook authentication failed");
            return error(
                StatusCode::UNAUTHORIZED,
                "WEBHOOK_UNAUTHENTICATED",
                "The webhook could not be authenticated.",
                json!({}),
            );
        }
    };
    match sqlx::query_scalar::<_, String>("SELECT kyc.record_webhook($1,$2,$3)")
        .bind(notice.session_id)
        .bind(&notice.event_id)
        .bind(notice.status.as_deref())
        .fetch_one(&notices.pool)
        .await
    {
        Ok(effect) => {
            tracing::info!(effect = %effect, "Didit verification notice");
            json_response(StatusCode::OK, json!({"received": true}))
        }
        Err(_) => {
            tracing::error!("Didit verification notice could not be recorded");
            error(
                StatusCode::SERVICE_UNAVAILABLE,
                "SERVICE_UNAVAILABLE",
                "The webhook could not be recorded; deliver it again.",
                json!({}),
            )
        }
    }
}
