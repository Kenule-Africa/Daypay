//! Email provider delivery reports (Batch 3, Brevo).
//!
//! Served by the provider webhook listener at `POST /api/v1/webhooks/brevo`.
//! A report is acknowledged only after every final event in it is recorded
//! with `withdrawals.record_email_event`; otherwise Brevo delivers it again.
//! Recording is idempotent, so a repeated delivery changes nothing.
use axum::{
    Router,
    body::to_bytes,
    extract::{Request, State},
    http::StatusCode,
    response::Response,
    routing::post,
};
use deypay_providers::brevo::{BrevoWebhooks, ReportRejection, WEBHOOK_TOKEN_HEADER};
use deypay_shared::errors::{error, json_response};
use serde_json::json;
use sqlx::PgPool;
use std::sync::Arc;

pub const PATH: &str = "/api/v1/webhooks/brevo";
const MAX_REPORT_BYTES: usize = 256 * 1024;

#[derive(Clone)]
struct Reports {
    hooks: Arc<BrevoWebhooks>,
    pool: PgPool,
}

pub fn routes(hooks: BrevoWebhooks, pool: PgPool) -> Router {
    Router::new()
        .route(PATH, post(receive))
        .with_state(Reports {
            hooks: Arc::new(hooks),
            pool,
        })
}

async fn receive(State(reports): State<Reports>, request: Request) -> Response {
    let (parts, body) = request.into_parts();
    let Ok(body) = to_bytes(body, MAX_REPORT_BYTES).await else {
        return error(
            StatusCode::PAYLOAD_TOO_LARGE,
            "PAYLOAD_TOO_LARGE",
            "The webhook body is too large.",
            json!({}),
        );
    };
    let mut tokens = parts.headers.get_all(WEBHOOK_TOKEN_HEADER).iter();
    let token = match (tokens.next(), tokens.next()) {
        (Some(value), None) => Some(value.as_bytes()),
        _ => None,
    };
    let events = match reports.hooks.read(token, &body) {
        Ok(events) => events,
        Err(ReportRejection::Unauthenticated) => {
            tracing::warn!("Email delivery report authentication failed");
            return error(
                StatusCode::UNAUTHORIZED,
                "WEBHOOK_UNAUTHENTICATED",
                "The webhook could not be authenticated.",
                json!({}),
            );
        }
        Err(ReportRejection::Malformed) => {
            return error(
                StatusCode::BAD_REQUEST,
                "INVALID_REQUEST",
                "The webhook body is not a delivery report.",
                json!({}),
            );
        }
    };
    for event in &events {
        let recorded = sqlx::query_scalar::<_, String>(
            "SELECT withdrawals.record_email_event($1,$2,to_timestamp($3::double precision))",
        )
        .bind(&event.reference)
        .bind(event.outcome)
        .bind(event.occurred_at.map(|s| s as f64))
        .fetch_one(&reports.pool)
        .await;
        match recorded {
            Ok(effect) => tracing::info!(outcome = event.outcome, effect, "Email delivery report"),
            Err(_) => {
                tracing::error!("Email delivery report could not be recorded");
                return error(
                    StatusCode::SERVICE_UNAVAILABLE,
                    "SERVICE_UNAVAILABLE",
                    "The webhook could not be recorded; deliver it again.",
                    json!({}),
                );
            }
        }
    }
    json_response(StatusCode::OK, json!({"received": events.len()}))
}
