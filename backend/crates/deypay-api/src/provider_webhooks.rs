//! Provider webhook intake (API §36, IMP-P8-008/009).
//!
//! Served by `deypay-core` on Render and by the dedicated
//! `deypay-provider-webhooks` listener in the self-hosted release, through the
//! webhook login only. OnSwitch signs webhooks with its service key, so the
//! process serving this route holds that key; the standalone customer API
//! never does (DECISIONS.md 2026-12-05 records the core exception). A
//! delivery is acknowledged (any 2xx, per OnSwitch's `webhook.md`) only after
//! it is authenticated and durably recorded; otherwise the provider delivers
//! it again. Nothing here changes a
//! balance: the worker applies recorded events through the provider lifecycle.
use crate::profile::{error, json_response};
use axum::{
    Router,
    body::to_bytes,
    extract::{Path, Request, State},
    http::{HeaderMap, StatusCode},
    response::Response,
    routing::post,
};
use deypay_application::providers::{HeaderSource, IntakeOutcome, WebhookIntake};
use deypay_infrastructure::providers::PgWebhookInbox;
use serde_json::json;
use std::sync::Arc;

/// Provider events are small JSON documents; larger bodies are refused unread.
pub const MAX_WEBHOOK_BYTES: usize = 64 * 1024;
const WEBHOOKS: &str = "/api/v1/webhooks/{provider}";

pub type Intake = WebhookIntake<PgWebhookInbox>;

pub fn routes(intake: Arc<Intake>) -> Router {
    Router::new()
        .route(WEBHOOKS, post(receive))
        .with_state(intake)
}

struct Headers<'a>(&'a HeaderMap);

impl HeaderSource for Headers<'_> {
    /// A repeated header is ambiguous and counts as absent.
    fn header(&self, name: &str) -> Option<&str> {
        let mut values = self.0.get_all(name).iter();
        let value = values.next()?;
        if values.next().is_some() {
            return None;
        }
        value.to_str().ok()
    }
}

async fn receive(
    State(intake): State<Arc<Intake>>,
    Path(provider): Path<String>,
    request: Request,
) -> Response {
    let (parts, body) = request.into_parts();
    let Ok(body) = to_bytes(body, MAX_WEBHOOK_BYTES).await else {
        return error(
            StatusCode::PAYLOAD_TOO_LARGE,
            "PAYLOAD_TOO_LARGE",
            "The webhook body is too large.",
            json!({}),
        );
    };
    match intake
        .receive(&provider, &Headers(&parts.headers), &body)
        .await
    {
        IntakeOutcome::Accepted(_) => json_response(StatusCode::OK, json!({"received": true})),
        IntakeOutcome::UnknownProvider => error(
            StatusCode::NOT_FOUND,
            "NOT_FOUND",
            "The requested resource was not found.",
            json!({}),
        ),
        IntakeOutcome::Rejected(reason) => {
            tracing::warn!(provider = %provider, reason = ?reason, "Provider webhook authentication failed");
            error(
                StatusCode::UNAUTHORIZED,
                "WEBHOOK_UNAUTHENTICATED",
                "The webhook could not be authenticated.",
                json!({}),
            )
        }
        IntakeOutcome::Unavailable => {
            tracing::error!(provider = %provider, "Provider webhook could not be recorded");
            error(
                StatusCode::SERVICE_UNAVAILABLE,
                "SERVICE_UNAVAILABLE",
                "The webhook could not be recorded; deliver it again.",
                json!({}),
            )
        }
    }
}
