use super::{BrowserAuth, failure, reply};
use crate::credentials::passwords::CredentialVerifier;
use crate::sessions::cookies::{expired_session_cookie, request_token};
use crate::sessions::postgres::SessionToken;
use crate::sessions::service::{RevokedSession, SessionControls, SessionStore};
use axum::{
    Router,
    extract::{Path, Request, State, rejection::PathRejection},
    http::{StatusCode, header},
    response::{IntoResponse, Response},
    routing::{delete, get, post},
};
use serde_json::json;
use std::sync::Arc;
use uuid::Uuid;

impl<R: SessionControls + SessionStore + 'static, V: CredentialVerifier + Send + 'static>
    BrowserAuth<R, V>
{
    pub(super) fn control_routes() -> Router<Arc<Self>> {
        Router::new()
            .route("/api/v1/auth/logout", post(Self::logout))
            .route("/api/v1/auth/sessions", get(Self::list))
            .route("/api/v1/auth/sessions/{session_id}", delete(Self::revoke))
    }
    fn control_cookie(&self, req: &Request) -> Result<Option<SessionToken>, StatusCode> {
        if !self.guard.origin.permits(req.method(), req.headers()) {
            return Err(StatusCode::FORBIDDEN);
        }
        request_token(req.headers()).map_err(|_| StatusCode::UNAUTHORIZED)
    }
    async fn logout(State(auth): State<Arc<Self>>, req: Request) -> Response {
        match auth.control_cookie(&req) {
            Ok(Some(token)) => match auth.guard.store.logout(&token.digest()).await {
                Ok(()) => cleared(),
                Err(e) => failure(e),
            },
            Ok(None) => cleared(),
            Err(status) => reply(status),
        }
    }
    async fn list(State(auth): State<Arc<Self>>, req: Request) -> Response {
        let token = match auth.control_cookie(&req) {
            Ok(Some(token)) => token,
            Ok(None) => return reply(StatusCode::UNAUTHORIZED),
            Err(status) => return reply(status),
        };
        match auth.guard.store.list_sessions(&token.digest()).await {
            Ok(sessions) => {
                let records: Vec<_> = sessions
                    .into_iter()
                    .map(|s| {
                        json!({
                            "session_id": s.session_id.to_string(),
                            "is_current": s.is_current,
                            "created_at": s.created_at,
                            "expires_at": s.expires_at,
                            "last_active_at": s.last_active_at,
                            "remembered": s.remembered,
                            "device": s.device
                        })
                    })
                    .collect();
                (
                    [
                        (header::CONTENT_TYPE, "application/json"),
                        (header::CACHE_CONTROL, "no-store"),
                    ],
                    json!({"data": records}).to_string(),
                )
                    .into_response()
            }
            Err(e) => failure(e),
        }
    }
    async fn revoke(
        State(auth): State<Arc<Self>>,
        target: Result<Path<String>, PathRejection>,
        req: Request,
    ) -> Response {
        let token = match auth.control_cookie(&req) {
            Ok(Some(token)) => token,
            Ok(None) => return reply(StatusCode::UNAUTHORIZED),
            Err(status) => return reply(status),
        };
        let digest = token.digest();
        let id = target
            .ok()
            .and_then(|Path(value)| Uuid::parse_str(&value).ok());
        match auth.guard.store.revoke_session(&digest, id).await {
            Ok(RevokedSession::Current) => cleared(),
            Ok(RevokedSession::Other) => reply(StatusCode::OK),
            Ok(RevokedSession::Absent) if id.is_none() => reply(StatusCode::BAD_REQUEST),
            Ok(RevokedSession::Absent) => reply(StatusCode::NOT_FOUND),
            Err(e) => failure(e),
        }
    }
}

fn cleared() -> Response {
    let mut response = reply(StatusCode::OK);
    response
        .headers_mut()
        .insert(header::SET_COOKIE, expired_session_cookie());
    response
}
