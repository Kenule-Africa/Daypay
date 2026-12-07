use axum::{
    http::{StatusCode, header},
    response::{IntoResponse, Response},
};
use serde_json::{Value, json};

pub fn json_response(status: StatusCode, body: Value) -> Response {
    (
        status,
        [
            (header::CONTENT_TYPE, "application/json"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        body.to_string(),
    )
        .into_response()
}

pub fn error(status: StatusCode, code: &str, message: &str, details: Value) -> Response {
    json_response(
        status,
        json!({"error":{"code":code,"message":message,"details":details}}),
    )
}
