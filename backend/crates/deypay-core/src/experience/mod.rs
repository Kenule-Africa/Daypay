//! Customer experience APIs (Batch 4): in-app notifications and notification
//! preferences, payment requests (links and QR codes) and support cases.
//!
//! Mount [`routes`] only through `auth.protect(..)`; every handler takes the
//! customer from `AuthenticatedCustomer` and every database routine is scoped
//! to that customer. [`public_routes`] serves only the payment link page's
//! minimal view and is safe without a session. Nothing here moves money: a
//! payment request is paid by an ordinary internal transfer (quote, Auth
//! confirmation, `POST /api/v1/withdrawals`), and a support case never
//! changes a balance, a reservation or the ledger.
pub mod sync;

use crate::customers::routes::{error, json_object, json_response};
use crate::payments::withdrawals::{
    failure as withdrawal_failure, internal_quote_json, session_digest,
};
use axum::{
    Router,
    extract::{Path, RawQuery, Request, State},
    http::StatusCode,
    response::Response,
    routing::{any, get, post},
};
use deypay_auth::authorization::browser::AuthenticatedCustomer;
use deypay_finops::withdrawals::postgres::{internal_quote_from_row, withdrawal_error};
use deypay_finops::withdrawals::service::WithdrawalError;
use deypay_shared::database::DatabasePool;
use percent_encoding::percent_decode_str;
use serde_json::{Map, Value, json};
use sqlx::{PgPool, Row, postgres::PgRow};
use std::sync::Arc;
use uuid::Uuid;

const NOTIFICATIONS: &str = "/api/v1/notifications";
const NOTIFICATION_SUMMARY: &str = "/api/v1/notifications/summary";
const NOTIFICATION_READ: &str = "/api/v1/notifications/{notification_id}/read";
const NOTIFICATIONS_READ_ALL: &str = "/api/v1/notifications/read-all";
const PREFERENCES: &str = "/api/v1/me/notification-preferences";
const LINKS: &str = "/api/v1/payment-links";
const LINK: &str = "/api/v1/payment-links/{payment_link_id}";
const LINK_CANCEL: &str = "/api/v1/payment-links/{payment_link_id}/cancel";
const LINK_QUOTES: &str = "/api/v1/payment-links/quotes";
const PUBLIC_LINK: &str = "/api/v1/public/payment-links/{token}";
const TICKETS: &str = "/api/v1/support/tickets";
const TICKET: &str = "/api/v1/support/tickets/{ticket_id}";
const TICKET_MESSAGES: &str = "/api/v1/support/tickets/{ticket_id}/messages";
const TICKET_CLOSE: &str = "/api/v1/support/tickets/{ticket_id}/close";
const DEFAULT_PAGE: u32 = 20;
const MAX_PAGE: u32 = 100;
const PREFERENCE_FIELDS: [&str; 5] = [
    "payment_activity",
    "receipts",
    "status_updates",
    "market_updates",
    "product_news",
];
const CATEGORIES: [&str; 10] = [
    "deposit_not_received",
    "withdrawal_problem",
    "bank_payment_problem",
    "conversion_problem",
    "pending_transaction",
    "failed_transaction",
    "refund_not_received",
    "incorrect_payment_details",
    "account_security",
    "general",
];

pub struct ExperienceApi {
    pool: PgPool,
}

impl ExperienceApi {
    /// The pool's login is the restricted API role (`deypay_app`).
    pub fn new(pool: DatabasePool) -> Arc<Self> {
        Arc::new(Self { pool })
    }
}

type Api = State<Arc<ExperienceApi>>;

pub fn routes(api: Arc<ExperienceApi>) -> Router {
    Router::new()
        .route(NOTIFICATIONS, get(notifications))
        .route(NOTIFICATION_SUMMARY, get(summary))
        .route(NOTIFICATION_READ, post(read_one))
        .route(NOTIFICATIONS_READ_ALL, post(read_all))
        .route(PREFERENCES, get(preferences).patch(update_preferences))
        .route(LINKS, post(create_link).get(list_links))
        .route(LINK_QUOTES, post(quote_link))
        .route(LINK, get(link_detail))
        .route(LINK_CANCEL, post(cancel_link))
        .route(TICKETS, post(create_ticket).get(list_tickets))
        .route(TICKET, get(ticket_detail))
        .route(TICKET_MESSAGES, post(reply_ticket))
        .route(TICKET_CLOSE, post(close_ticket))
        .with_state(api)
}

/// The payment link page's view: no session, no private data.
pub fn public_routes(api: Arc<ExperienceApi>) -> Router {
    Router::new()
        .route(PUBLIC_LINK, get(resolve_link))
        .with_state(api)
}

/// Mounted instead of [`routes`] when customer authentication is disabled.
pub fn unavailable() -> Router {
    let closed = any(|| async {
        error(
            StatusCode::SERVICE_UNAVAILABLE,
            "SERVICE_UNAVAILABLE",
            "This service is unavailable",
            json!({}),
        )
    });
    [
        NOTIFICATIONS,
        NOTIFICATION_SUMMARY,
        NOTIFICATION_READ,
        NOTIFICATIONS_READ_ALL,
        PREFERENCES,
        LINKS,
        LINK_QUOTES,
        LINK,
        LINK_CANCEL,
        TICKETS,
        TICKET,
        TICKET_MESSAGES,
        TICKET_CLOSE,
    ]
    .into_iter()
    .fold(Router::new(), |router, path| {
        router.route(path, closed.clone())
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Problem {
    Invalid,
    NotFound,
    ConsentRequired,
    UsernameRequired,
    RequestUnavailable,
    RequestInProgress,
    CaseClosed,
    RateLimited,
    Withdrawal(WithdrawalError),
}

fn problem(error: &sqlx::Error) -> Problem {
    let code = error
        .as_database_error()
        .and_then(|db| db.code())
        .map(|c| c.into_owned());
    match code.as_deref() {
        Some("NT400" | "SP400" | "22P02" | "23514") => Problem::Invalid,
        Some("NT404" | "SP404" | "WD020") => Problem::NotFound,
        Some("NT422") => Problem::ConsentRequired,
        Some("PR001") => Problem::RequestUnavailable,
        Some("PR002") => Problem::RequestInProgress,
        Some("PR003") => Problem::UsernameRequired,
        Some("PR429" | "SP429") => Problem::RateLimited,
        Some("SP409") => Problem::CaseClosed,
        _ => {
            let mapped = withdrawal_error(error);
            if matches!(mapped, WithdrawalError::Unavailable | WithdrawalError::Busy) {
                tracing::warn!(event = "experience_database_failure", sqlstate = ?code, "Customer experience call failed");
            }
            Problem::Withdrawal(mapped)
        }
    }
}

fn respond(problem: Problem) -> Response {
    let unprocessable = StatusCode::UNPROCESSABLE_ENTITY;
    match problem {
        Problem::Invalid => error(
            unprocessable,
            "VALIDATION_ERROR",
            "Invalid request",
            json!({}),
        ),
        Problem::NotFound => error(StatusCode::NOT_FOUND, "NOT_FOUND", "Not found", json!({})),
        Problem::ConsentRequired => error(
            unprocessable,
            "VALIDATION_ERROR",
            "Marketing topics need your marketing consent first",
            json!({"reason": "marketing_consent_required"}),
        ),
        Problem::UsernameRequired => error(
            unprocessable,
            "USERNAME_REQUIRED",
            "Choose a username before requesting payments",
            json!({}),
        ),
        Problem::RequestUnavailable => error(
            StatusCode::CONFLICT,
            "PAYMENT_REQUEST_UNAVAILABLE",
            "This payment request can no longer be paid",
            json!({}),
        ),
        Problem::RequestInProgress => error(
            StatusCode::CONFLICT,
            "PAYMENT_REQUEST_IN_PROGRESS",
            "A payment of this request is already under way",
            json!({}),
        ),
        Problem::CaseClosed => error(
            StatusCode::CONFLICT,
            "SUPPORT_CASE_CLOSED",
            "This case is closed; open a new one if you still need help",
            json!({}),
        ),
        Problem::RateLimited => error(
            StatusCode::TOO_MANY_REQUESTS,
            "RATE_LIMITED",
            "Too many requests; try again later",
            json!({}),
        ),
        Problem::Withdrawal(inner) => withdrawal_failure(inner),
    }
}

fn invalid() -> Response {
    error(
        StatusCode::BAD_REQUEST,
        "VALIDATION_ERROR",
        "Invalid request",
        json!({}),
    )
}

fn corrupt(failure: sqlx::Error) -> Response {
    tracing::error!(event = "experience_decode_failure", error = %failure, "Customer experience result could not be decoded");
    error(
        StatusCode::INTERNAL_SERVER_ERROR,
        "INTERNAL_ERROR",
        "Something went wrong",
        json!({}),
    )
}

/// A customer-facing failure carried through the decoding helpers. Boxed so
/// every `Result` stays small (`clippy::result_large_err`).
type Failure = Box<Response>;

fn decode(failure: sqlx::Error) -> Failure {
    Box::new(corrupt(failure))
}

/// Runs one routine and returns its rows, or the customer-facing failure.
async fn rows(
    query: sqlx::query::Query<'_, sqlx::Postgres, sqlx::postgres::PgArguments>,
    pool: &PgPool,
) -> Result<Vec<PgRow>, Failure> {
    query
        .fetch_all(pool)
        .await
        .map_err(|e| Box::new(respond(problem(&e))))
}

fn text(row: &PgRow, column: &str) -> Result<String, Failure> {
    row.try_get(column).map_err(decode)
}

fn optional(row: &PgRow, column: &str) -> Result<Option<String>, Failure> {
    row.try_get(column).map_err(decode)
}

/// An exact decimal of a minor-unit amount, never rounded.
fn decimal(minor: &str, precision: i16) -> Option<String> {
    let precision = usize::try_from(precision).ok()?;
    if minor.is_empty() || !minor.bytes().all(|b| b.is_ascii_digit()) || precision > 18 {
        return None;
    }
    if precision == 0 {
        return Some(minor.to_owned());
    }
    let padded = format!("{minor:0>width$}", width = precision + 1);
    let (whole, fraction) = padded.split_at(padded.len() - precision);
    Some(format!("{whole}.{fraction}"))
}

/// A link token: 32 random bytes, base64url without padding (43 characters).
fn new_token() -> Option<String> {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut bytes = zeroize::Zeroizing::new([0_u8; 33]);
    getrandom::getrandom(&mut bytes[..32]).ok()?;
    let mut out = String::with_capacity(44);
    for chunk in bytes.chunks(3) {
        let n = (u32::from(chunk[0]) << 16) | (u32::from(chunk[1]) << 8) | u32::from(chunk[2]);
        for shift in [18, 12, 6, 0] {
            out.push(ALPHABET[((n >> shift) & 63) as usize] as char);
        }
    }
    out.truncate(43);
    Some(out)
}

fn valid_token(token: &str) -> bool {
    token.len() == 43
        && token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

type Cursor = Option<(String, Uuid)>;

/// `before`/`before_id`/`limit` plus the named boolean flags; each at most once.
fn page(query: Option<&str>, flags: &[&str]) -> Option<(Cursor, u32, Vec<String>)> {
    let (mut before, mut before_id, mut limit, mut set) = (None, None, None, Vec::new());
    for part in query.unwrap_or("").split('&').filter(|p| !p.is_empty()) {
        match part.split_once('=')? {
            ("before", value) if before.is_none() => {
                let time = percent_decode_str(value).decode_utf8().ok()?.into_owned();
                if time.len() > 40
                    || !time.bytes().all(|b| {
                        b.is_ascii_digit() || matches!(b, b'-' | b':' | b'.' | b'T' | b'Z')
                    })
                {
                    return None;
                }
                before = Some(time);
            }
            ("before_id", value) if before_id.is_none() => {
                before_id = Some(Uuid::try_parse(value).ok()?)
            }
            ("limit", value) if limit.is_none() => {
                let n: u32 = value.parse().ok()?;
                if !(1..=MAX_PAGE).contains(&n) {
                    return None;
                }
                limit = Some(n);
            }
            (name, "true") if flags.contains(&name) && !set.iter().any(|s| s == name) => {
                set.push(name.to_owned())
            }
            _ => return None,
        }
    }
    let cursor = match (before, before_id) {
        (Some(time), Some(id)) => Some((time, id)),
        (None, None) => None,
        _ => return None,
    };
    Some((cursor, limit.unwrap_or(DEFAULT_PAGE), set))
}

fn listing(items: Vec<Value>, last: Option<(String, Uuid)>, limit: u32, extra: Value) -> Response {
    let next = last
        .filter(|_| items.len() == limit as usize)
        .map(|(time, id)| json!({"before": time, "before_id": id.to_string()}));
    let mut meta = json!({"next": next});
    if let (Some(meta), Value::Object(extra)) = (meta.as_object_mut(), extra) {
        meta.extend(extra);
    }
    json_response(StatusCode::OK, json!({"data": items, "meta": meta}))
}

fn only(fields: &Map<String, Value>, allowed: &[&str]) -> bool {
    fields.keys().all(|key| allowed.contains(&key.as_str()))
}

fn lower(value: Option<String>) -> Option<String> {
    value.map(|v| v.to_ascii_lowercase())
}

// ---------------------------------------------------------------------------
// Notifications
// ---------------------------------------------------------------------------

fn notification_json(row: &PgRow) -> Result<Value, Failure> {
    Ok(json!({
        "id": row.try_get::<Uuid, _>("notification_id").map_err(decode)?.to_string(),
        "type": text(row, "kind")?.to_ascii_lowercase(),
        "category": text(row, "category")?.to_ascii_lowercase(),
        "tone": text(row, "tone")?,
        "title": text(row, "title")?,
        "body": text(row, "body")?,
        "link": optional(row, "link")?,
        "reference": optional(row, "transaction_reference")?,
        "required": row.try_get::<bool, _>("required").map_err(decode)?,
        "email_status": lower(optional(row, "email_status")?),
        "created_at": text(row, "created_at_text")?,
        "read_at": optional(row, "read_at")?,
    }))
}

async fn unread(pool: &PgPool, customer: Uuid) -> Result<i32, Failure> {
    sqlx::query_scalar::<_, i32>("SELECT withdrawals.unread_notifications($1)")
        .bind(customer)
        .fetch_one(pool)
        .await
        .map_err(|e| Box::new(respond(problem(&e))))
}

/// Query: `before`, `before_id`, `limit` (1–100) and `unread=true`.
async fn notifications(
    State(api): Api,
    customer: AuthenticatedCustomer,
    RawQuery(query): RawQuery,
) -> Response {
    let Some((cursor, limit, flags)) = page(query.as_deref(), &["unread"]) else {
        return invalid();
    };
    let found = match rows(
        sqlx::query(
            "SELECT notification_id, kind, category, tone, title, body, link, transaction_reference, required,
                    email_status, created_at_text, read_at
             FROM withdrawals.customer_notifications($1, $2::timestamptz, $3, $4, $5)",
        )
        .bind(customer.id())
        .bind(cursor.as_ref().map(|(t, _)| t.clone()))
        .bind(cursor.as_ref().map(|(_, id)| *id))
        .bind(limit as i32)
        .bind(!flags.is_empty()),
        &api.pool,
    )
    .await
    {
        Ok(found) => found,
        Err(response) => return *response,
    };
    let mut items = Vec::with_capacity(found.len());
    let mut last = None;
    for row in &found {
        match notification_json(row) {
            Ok(item) => items.push(item),
            Err(response) => return *response,
        }
        last = Some((
            row.try_get::<String, _>("created_at_text")
                .unwrap_or_default(),
            row.try_get::<Uuid, _>("notification_id")
                .unwrap_or_default(),
        ));
    }
    let count = match unread(&api.pool, customer.id()).await {
        Ok(count) => count,
        Err(response) => return *response,
    };
    listing(items, last, limit, json!({"unread": count}))
}

async fn summary(State(api): Api, customer: AuthenticatedCustomer) -> Response {
    match unread(&api.pool, customer.id()).await {
        Ok(count) => json_response(StatusCode::OK, json!({"data": {"unread": count}})),
        Err(response) => *response,
    }
}

async fn read_one(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
) -> Response {
    let Ok(id) = Uuid::try_parse(&id) else {
        return respond(Problem::NotFound);
    };
    match sqlx::query_scalar::<_, String>("SELECT withdrawals.read_notification($1, $2)")
        .bind(customer.id())
        .bind(id)
        .fetch_one(&api.pool)
        .await
    {
        Ok(read_at) => json_response(
            StatusCode::OK,
            json!({"data": {"id": id.to_string(), "read_at": read_at}}),
        ),
        Err(e) => respond(problem(&e)),
    }
}

async fn read_all(State(api): Api, customer: AuthenticatedCustomer) -> Response {
    match sqlx::query_scalar::<_, i32>("SELECT withdrawals.read_all_notifications($1)")
        .bind(customer.id())
        .fetch_one(&api.pool)
        .await
    {
        Ok(count) => json_response(
            StatusCode::OK,
            json!({"data": {"marked": count, "unread": 0}}),
        ),
        Err(e) => respond(problem(&e)),
    }
}

fn preferences_json(row: &PgRow) -> Result<Value, Failure> {
    let flag = |name: &str| row.try_get::<bool, _>(name).map_err(decode);
    let consent = flag("marketing_consent")?;
    Ok(json!({
        "payment_activity": flag("payment_activity")?,
        "receipts": flag("receipts")?,
        "status_updates": flag("status_updates")?,
        "market_updates": flag("market_updates")?,
        "product_news": flag("product_news")?,
        "email_notifications": flag("email_notifications")?,
        "marketing_consent": consent,
        "marketing_effective": {
            "market_updates": consent && flag("market_updates")?,
            "product_news": consent && flag("product_news")?,
        },
        "updated_at": optional(row, "updated_at")?,
    }))
}

const PREFERENCE_COLUMNS: &str = "payment_activity, receipts, status_updates, market_updates, product_news, \
    email_notifications, marketing_consent, updated_at";

async fn preferences(State(api): Api, customer: AuthenticatedCustomer) -> Response {
    let found = match rows(
        sqlx::query(&format!(
            "SELECT {PREFERENCE_COLUMNS} FROM withdrawals.notification_preferences($1)"
        ))
        .bind(customer.id()),
        &api.pool,
    )
    .await
    {
        Ok(found) => found,
        Err(response) => return *response,
    };
    match found.first().map(preferences_json) {
        Some(Ok(data)) => json_response(StatusCode::OK, json!({"data": data})),
        Some(Err(response)) => *response,
        None => respond(Problem::NotFound),
    }
}

/// Body: one or more of the five optional categories as booleans. Security
/// and servicing messages are not preferences and cannot be switched off.
async fn update_preferences(
    State(api): Api,
    customer: AuthenticatedCustomer,
    req: Request,
) -> Response {
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if fields.is_empty()
        || !only(&fields, &PREFERENCE_FIELDS)
        || fields.values().any(|v| !v.is_boolean())
    {
        return invalid();
    }
    let flag = |name: &str| fields.get(name).and_then(Value::as_bool);
    let found = match rows(
        sqlx::query(&format!(
            "SELECT {PREFERENCE_COLUMNS} FROM withdrawals.update_notification_preferences($1, $2, $3, $4, $5, $6)"
        ))
        .bind(customer.id())
        .bind(flag("payment_activity"))
        .bind(flag("receipts"))
        .bind(flag("status_updates"))
        .bind(flag("market_updates"))
        .bind(flag("product_news")),
        &api.pool,
    )
    .await
    {
        Ok(found) => found,
        Err(response) => return *response,
    };
    match found.first().map(preferences_json) {
        Some(Ok(data)) => json_response(StatusCode::OK, json!({"data": data})),
        Some(Err(response)) => *response,
        None => respond(Problem::NotFound),
    }
}

// ---------------------------------------------------------------------------
// Payment requests
// ---------------------------------------------------------------------------

const REQUEST_COLUMNS: &str = "request_id, token, asset, accounting_precision, amount_minor, description, status, \
    transaction_reference, expires_at, created_at_text, requester_username";

fn request_json(row: &PgRow) -> Result<Value, Failure> {
    let precision: i16 = row.try_get("accounting_precision").map_err(decode)?;
    let amount = match optional(row, "amount_minor")? {
        Some(minor) => Some(
            decimal(&minor, precision)
                .ok_or_else(|| corrupt(sqlx::Error::Protocol("invalid stored amount".into())))?,
        ),
        None => None,
    };
    let token = text(row, "token")?;
    Ok(json!({
        "id": row.try_get::<Uuid, _>("request_id").map_err(decode)?.to_string(),
        "token": token,
        "path": format!("/pay/{token}"),
        "asset": text(row, "asset")?,
        "amount": amount,
        "description": optional(row, "description")?,
        "status": text(row, "status")?.to_ascii_lowercase(),
        "transaction_reference": optional(row, "transaction_reference")?,
        "expires_at": text(row, "expires_at")?,
        "created_at": text(row, "created_at_text")?,
        "requester": {"username": optional(row, "requester_username")?},
    }))
}

fn single_request(found: Result<Vec<PgRow>, Failure>, status: StatusCode) -> Response {
    match found {
        Ok(found) => match found.first().map(request_json) {
            Some(Ok(data)) => json_response(status, json!({"data": data})),
            Some(Err(response)) => *response,
            None => respond(Problem::NotFound),
        },
        Err(response) => *response,
    }
}

/// Body: `asset` (`USDC` or `USDT`), optional `amount` (decimal string),
/// optional `description` (up to 140 characters) and optional
/// `expires_in_hours` (1–720, default 168).
async fn create_link(State(api): Api, customer: AuthenticatedCustomer, req: Request) -> Response {
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if !only(
        &fields,
        &["asset", "amount", "description", "expires_in_hours"],
    ) {
        return invalid();
    }
    let Some(asset) = fields.get("asset").and_then(Value::as_str) else {
        return invalid();
    };
    let amount = match fields.get("amount") {
        None | Some(Value::Null) => None,
        Some(Value::String(v)) => Some(v.trim().to_owned()),
        Some(_) => return invalid(),
    };
    let description = match fields.get("description") {
        None | Some(Value::Null) => None,
        Some(Value::String(v)) if v.chars().count() <= 140 => Some(v.clone()),
        Some(_) => return invalid(),
    };
    let hours = match fields.get("expires_in_hours") {
        None | Some(Value::Null) => 168,
        Some(v) => match v.as_i64().and_then(|n| i32::try_from(n).ok()) {
            Some(n) if (1..=720).contains(&n) => n,
            _ => return invalid(),
        },
    };
    let Some(token) = new_token() else {
        return respond(Problem::Withdrawal(WithdrawalError::Unavailable));
    };
    single_request(
        rows(
            sqlx::query(&format!(
                "SELECT {REQUEST_COLUMNS} FROM withdrawals.create_payment_request($1, $2, $3, $4, $5, $6)"
            ))
            .bind(customer.id())
            .bind(token)
            .bind(asset.to_owned())
            .bind(amount)
            .bind(description)
            .bind(hours),
            &api.pool,
        )
        .await,
        StatusCode::CREATED,
    )
}

async fn list_links(
    State(api): Api,
    customer: AuthenticatedCustomer,
    RawQuery(query): RawQuery,
) -> Response {
    let Some((cursor, limit, _)) = page(query.as_deref(), &[]) else {
        return invalid();
    };
    let found = match rows(
        sqlx::query(&format!(
            "SELECT {REQUEST_COLUMNS} FROM withdrawals.customer_payment_requests($1, $2::timestamptz, $3, $4)"
        ))
        .bind(customer.id())
        .bind(cursor.as_ref().map(|(t, _)| t.clone()))
        .bind(cursor.as_ref().map(|(_, id)| *id))
        .bind(limit as i32),
        &api.pool,
    )
    .await
    {
        Ok(found) => found,
        Err(response) => return *response,
    };
    let mut items = Vec::with_capacity(found.len());
    let mut last = None;
    for row in &found {
        match request_json(row) {
            Ok(item) => items.push(item),
            Err(response) => return *response,
        }
        last = Some((
            row.try_get::<String, _>("created_at_text")
                .unwrap_or_default(),
            row.try_get::<Uuid, _>("request_id").unwrap_or_default(),
        ));
    }
    listing(items, last, limit, json!({}))
}

async fn link_detail(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
) -> Response {
    let Ok(id) = Uuid::try_parse(&id) else {
        return respond(Problem::NotFound);
    };
    single_request(
        rows(
            sqlx::query(&format!(
                "SELECT {REQUEST_COLUMNS} FROM withdrawals.customer_payment_request($1, $2)"
            ))
            .bind(customer.id())
            .bind(id),
            &api.pool,
        )
        .await,
        StatusCode::OK,
    )
}

async fn cancel_link(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
) -> Response {
    let Ok(id) = Uuid::try_parse(&id) else {
        return respond(Problem::NotFound);
    };
    single_request(
        rows(
            sqlx::query(&format!(
                "SELECT {REQUEST_COLUMNS} FROM withdrawals.cancel_payment_request($1, $2)"
            ))
            .bind(customer.id())
            .bind(id),
            &api.pool,
        )
        .await,
        StatusCode::OK,
    )
}

/// Body: `token`, optional `network`, and `amount` when the request has
/// none. Returns 201 with an internal transfer quote to the requester; confirm
/// and submit it exactly like any internal transfer.
async fn quote_link(State(api): Api, customer: AuthenticatedCustomer, req: Request) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return withdrawal_failure(WithdrawalError::SessionInvalid);
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if !only(&fields, &["token", "network", "amount"]) {
        return invalid();
    }
    let Some(token) = fields
        .get("token")
        .and_then(Value::as_str)
        .filter(|t| valid_token(t))
    else {
        return respond(Problem::RequestUnavailable);
    };
    let optional_text = |name: &str| match fields.get(name) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(v)) => Ok(Some(v.trim().to_owned())),
        Some(_) => Err(()),
    };
    let (Ok(network), Ok(amount)) = (optional_text("network"), optional_text("amount")) else {
        return invalid();
    };
    if network
        .as_deref()
        .is_some_and(|n| !matches!(n, "polygon" | "solana"))
    {
        return withdrawal_failure(WithdrawalError::UnsupportedRoute);
    }
    let found = match rows(
        sqlx::query(
            "SELECT quote_id, challenge_id, expires_at, asset, accounting_precision, network_code, network_name,
                    chain_family, recipient_username, amount_minor, network_fee_minor, service_fee_minor,
                    total_minor, receive_minor, available_minor, verification_method
             FROM withdrawals.quote_payment_request($1, $2, $3, $4, $5)",
        )
        .bind(customer.id())
        .bind(session)
        .bind(token.to_owned())
        .bind(network)
        .bind(amount),
        &api.pool,
    )
    .await
    {
        Ok(found) => found,
        Err(response) => return *response,
    };
    match found.first().map(internal_quote_from_row) {
        Some(Ok(quote)) => json_response(
            StatusCode::CREATED,
            json!({"data": internal_quote_json(&quote)}),
        ),
        Some(Err(problem)) => withdrawal_failure(problem),
        None => respond(Problem::RequestUnavailable),
    }
}

/// The minimal public view of a request.
fn public_view(row: &PgRow) -> Result<Value, Failure> {
    let precision: i16 = row.try_get("accounting_precision").map_err(decode)?;
    let amount = optional(row, "amount_minor")?.and_then(|minor| decimal(&minor, precision));
    Ok(json!({
        "requester": {"username": optional(row, "requester_username")?},
        "asset": text(row, "asset")?,
        "amount": amount,
        "description": optional(row, "description")?,
        "status": text(row, "status")?.to_ascii_lowercase(),
        "expires_at": text(row, "expires_at")?,
    }))
}

/// Public: the requester's username, asset, amount, description, status and
/// expiry. Unknown and malformed tokens are the same 404.
async fn resolve_link(State(api): Api, Path(token): Path<String>) -> Response {
    if !valid_token(&token) {
        return respond(Problem::NotFound);
    }
    let found = match rows(
        sqlx::query(
            "SELECT requester_username, asset, accounting_precision, amount_minor, description, status, expires_at
             FROM withdrawals.resolve_payment_request($1)",
        )
        .bind(token),
        &api.pool,
    )
    .await
    {
        Ok(found) => found,
        Err(response) => return *response,
    };
    let Some(row) = found.first() else {
        return respond(Problem::NotFound);
    };
    let view = public_view(row);
    match view {
        Ok(data) => json_response(StatusCode::OK, json!({"data": data})),
        Err(response) => *response,
    }
}

// ---------------------------------------------------------------------------
// Support cases
// ---------------------------------------------------------------------------

const CASE_COLUMNS: &str = "case_id, reference, category, subject, status, priority, transaction_reference, \
    created_at_text, updated_at, messages";

fn case_json(row: &PgRow) -> Result<Value, Failure> {
    Ok(json!({
        "id": row.try_get::<Uuid, _>("case_id").map_err(decode)?.to_string(),
        "reference": text(row, "reference")?,
        "category": text(row, "category")?.to_ascii_lowercase(),
        "subject": text(row, "subject")?,
        "status": text(row, "status")?.to_ascii_lowercase(),
        "priority": text(row, "priority")?.to_ascii_lowercase(),
        "transaction_reference": optional(row, "transaction_reference")?,
        "created_at": text(row, "created_at_text")?,
        "updated_at": text(row, "updated_at")?,
        "messages": row.try_get::<Value, _>("messages").map_err(decode)?,
    }))
}

fn single_case(found: Result<Vec<PgRow>, Failure>, status: StatusCode) -> Response {
    match found {
        Ok(found) => match found.first().map(case_json) {
            Some(Ok(data)) => json_response(status, json!({"data": data})),
            Some(Err(response)) => *response,
            None => respond(Problem::NotFound),
        },
        Err(response) => *response,
    }
}

/// Header `Idempotency-Key`; body `category`, `subject` (3–120 characters),
/// `description` (10–4000) and optional `transaction_reference` (one of the
/// customer's own transactions). No attachments are accepted.
async fn create_ticket(State(api): Api, customer: AuthenticatedCustomer, req: Request) -> Response {
    let Some(key) = req
        .headers()
        .get("idempotency-key")
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned)
        .filter(|k| {
            (8..=128).contains(&k.len())
                && k.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'))
        })
    else {
        return invalid();
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if !only(
        &fields,
        &[
            "category",
            "subject",
            "description",
            "transaction_reference",
        ],
    ) {
        return invalid();
    }
    let text_field = |name: &str| fields.get(name).and_then(Value::as_str);
    let (Some(category), Some(subject), Some(description)) = (
        text_field("category").filter(|c| CATEGORIES.contains(c)),
        text_field("subject"),
        text_field("description"),
    ) else {
        return respond(Problem::Invalid);
    };
    let reference = match fields.get("transaction_reference") {
        None | Some(Value::Null) => None,
        Some(Value::String(v)) if v.len() <= 64 => {
            Some(v.trim().to_owned()).filter(|v| !v.is_empty())
        }
        Some(_) => return invalid(),
    };
    let found = match rows(
        sqlx::query(&format!(
            "SELECT replayed, {CASE_COLUMNS} FROM withdrawals.create_support_case($1, $2, $3, $4, $5, $6)"
        ))
        .bind(customer.id())
        .bind(key)
        .bind(category.to_ascii_uppercase())
        .bind(subject.to_owned())
        .bind(description.to_owned())
        .bind(reference),
        &api.pool,
    )
    .await
    {
        Ok(found) => found,
        Err(response) => return *response,
    };
    let Some(row) = found.first() else {
        return respond(Problem::NotFound);
    };
    let replayed: bool = match row.try_get("replayed") {
        Ok(v) => v,
        Err(e) => return corrupt(e),
    };
    match case_json(row) {
        Ok(data) => {
            let mut response = json_response(
                if replayed {
                    StatusCode::OK
                } else {
                    StatusCode::CREATED
                },
                json!({"data": data}),
            );
            if replayed {
                response.headers_mut().insert(
                    "idempotency-replayed",
                    axum::http::HeaderValue::from_static("true"),
                );
            }
            response
        }
        Err(response) => *response,
    }
}

async fn list_tickets(
    State(api): Api,
    customer: AuthenticatedCustomer,
    RawQuery(query): RawQuery,
) -> Response {
    let Some((cursor, limit, _)) = page(query.as_deref(), &[]) else {
        return invalid();
    };
    let found = match rows(
        sqlx::query(&format!(
            "SELECT {CASE_COLUMNS} FROM withdrawals.customer_support_cases($1, $2::timestamptz, $3, $4)"
        ))
        .bind(customer.id())
        .bind(cursor.as_ref().map(|(t, _)| t.clone()))
        .bind(cursor.as_ref().map(|(_, id)| *id))
        .bind(limit as i32),
        &api.pool,
    )
    .await
    {
        Ok(found) => found,
        Err(response) => return *response,
    };
    let mut items = Vec::with_capacity(found.len());
    let mut last = None;
    for row in &found {
        match case_json(row) {
            Ok(mut item) => {
                if let Some(map) = item.as_object_mut() {
                    map.remove("messages");
                }
                items.push(item)
            }
            Err(response) => return *response,
        }
        last = Some((
            row.try_get::<String, _>("created_at_text")
                .unwrap_or_default(),
            row.try_get::<Uuid, _>("case_id").unwrap_or_default(),
        ));
    }
    listing(items, last, limit, json!({}))
}

async fn ticket_detail(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
) -> Response {
    let Ok(id) = Uuid::try_parse(&id) else {
        return respond(Problem::NotFound);
    };
    single_case(
        rows(
            sqlx::query(&format!(
                "SELECT {CASE_COLUMNS} FROM withdrawals.customer_support_case($1, $2)"
            ))
            .bind(customer.id())
            .bind(id),
            &api.pool,
        )
        .await,
        StatusCode::OK,
    )
}

/// Body: exactly `message` (1–4000 characters).
async fn reply_ticket(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
    req: Request,
) -> Response {
    let Ok(id) = Uuid::try_parse(&id) else {
        return respond(Problem::NotFound);
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    let Some(message) = fields
        .get("message")
        .and_then(Value::as_str)
        .filter(|_| fields.len() == 1)
    else {
        return invalid();
    };
    single_case(
        rows(
            sqlx::query(&format!(
                "SELECT {CASE_COLUMNS} FROM withdrawals.reply_support_case($1, $2, $3)"
            ))
            .bind(customer.id())
            .bind(id)
            .bind(message.to_owned()),
            &api.pool,
        )
        .await,
        StatusCode::CREATED,
    )
}

async fn close_ticket(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
) -> Response {
    let Ok(id) = Uuid::try_parse(&id) else {
        return respond(Problem::NotFound);
    };
    single_case(
        rows(
            sqlx::query(&format!(
                "SELECT {CASE_COLUMNS} FROM withdrawals.close_support_case($1, $2)"
            ))
            .bind(customer.id())
            .bind(id),
            &api.pool,
        )
        .await,
        StatusCode::OK,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn link_tokens_are_long_random_and_url_safe() {
        let (a, b) = (new_token().unwrap(), new_token().unwrap());
        assert_ne!(a, b);
        assert!(valid_token(&a) && valid_token(&b));
        assert!(!valid_token("short"));
        assert!(!valid_token(&format!("{}=", &a[..42])));
    }

    #[test]
    fn amounts_are_exact_decimals() {
        assert_eq!(decimal("1500000", 6).as_deref(), Some("1.500000"));
        assert_eq!(decimal("5", 6).as_deref(), Some("0.000005"));
        assert_eq!(decimal("150000", 2).as_deref(), Some("1500.00"));
        assert_eq!(decimal("-1", 6), None);
        assert_eq!(decimal("1.5", 6), None);
    }

    #[test]
    fn pages_accept_only_bounded_cursors_and_known_flags() {
        let id = "42e0fca0-5942-4ef0-974e-ef84594a35ef";
        assert_eq!(page(None, &[]), Some((None, 20, vec![])));
        let time = "2026-12-09T10:00:00.000000Z";
        assert_eq!(
            page(
                Some(&format!("before={time}&before_id={id}&limit=5&unread=true")),
                &["unread"]
            ),
            Some((
                Some((time.to_owned(), Uuid::try_parse(id).unwrap())),
                5,
                vec!["unread".to_owned()]
            ))
        );
        for bad in [
            "limit=0",
            "limit=101",
            "unread=true",
            "before=x",
            "before_id=not-a-uuid",
            "limit=1&limit=2",
            "before=%27drop",
        ] {
            assert_eq!(page(Some(bad), &[]), None, "{bad}");
        }
    }
}
