//! External stablecoin withdrawal and activity APIs (IMP-P10-001–008,
//! IMP-P15 activity).
//!
//! Mount only through `auth.protect(routes(..))`. Every handler takes the
//! customer from `AuthenticatedCustomer`; quote, confirmation, submission and
//! cancellation also pass the digest of the validated session cookie, so a
//! confirmation and its single-use token stay bound to the session and the
//! exact quoted terms (asset, network, destination address, amount and fees). Amounts
//! are exact decimal strings at the asset's accounting precision, never
//! rounded. Nothing here talks to a provider: an accepted withdrawal is
//! reserved and executed by the withdrawal worker once every gate allows it.
use crate::customers::routes::{error, json_object, json_response};
use axum::{
    Router,
    extract::{Path, RawQuery, Request, State},
    http::{HeaderMap, HeaderValue, StatusCode, header::HeaderName},
    response::Response,
    routing::{any, get, post},
};
use deypay_auth::authorization::browser::AuthenticatedCustomer;
use deypay_auth::sessions::cookies::request_token;
use deypay_finops::withdrawals::postgres::{PgWithdrawals, generate_proof_token};
use deypay_finops::withdrawals::service::{
    Activity, ActivityFilter, ChainFamily, CustodyStatus, MAX_PAGE, Quote, Withdrawal,
    WithdrawalError, WithdrawalService,
};
use deypay_shared::database::DatabasePool;
use percent_encoding::percent_decode_str;
use serde_json::{Value, json};
use std::sync::Arc;
use uuid::Uuid;

const QUOTES: &str = "/api/v1/withdrawals/quotes";
const WITHDRAWALS: &str = "/api/v1/withdrawals";
const WITHDRAWAL: &str = "/api/v1/withdrawals/{withdrawal_id}";
const CANCEL: &str = "/api/v1/withdrawals/{withdrawal_id}/cancel";
const ACTIVITY: &str = "/api/v1/activity";
/// On-chain internal transfer quotes (provider-backed, DEC-028). Confirmed
/// and submitted through the withdrawal endpoints, like any custodial send.
const INTERNAL_QUOTES: &str = "/api/v1/transfers/internal/quotes";
const CUSTODY_STATUS: &str = "/api/v1/wallets/custody-status";
const IDEMPOTENCY_KEY: &str = "idempotency-key";
const DEFAULT_PAGE: u32 = 20;

pub struct WithdrawalApi {
    service: WithdrawalService<PgWithdrawals>,
}

impl WithdrawalApi {
    /// The pool's login is the restricted API role (`deypay_app`).
    pub fn new(pool: DatabasePool) -> Arc<Self> {
        Arc::new(Self {
            service: WithdrawalService::new(PgWithdrawals::new(pool)),
        })
    }
}

type Api = State<Arc<WithdrawalApi>>;

pub fn routes(api: Arc<WithdrawalApi>) -> Router {
    Router::new()
        .route(QUOTES, post(quote))
        .route(WITHDRAWALS, post(submit).get(list))
        .route(WITHDRAWAL, get(detail))
        .route(CANCEL, post(cancel))
        .route(ACTIVITY, get(activity))
        .route(INTERNAL_QUOTES, post(quote_internal))
        .route(CUSTODY_STATUS, get(custody_status))
        .with_state(api)
}

/// The isolated verifier attaches this handler to its protected confirmation route.
pub fn confirmation(api: Arc<WithdrawalApi>) -> axum::routing::MethodRouter {
    post(confirm).with_state(api)
}

/// Mounted instead of [`routes`] when customer authentication is disabled.
pub fn unavailable() -> Router {
    let closed = any(|| async { unavailable_response() });
    [
        QUOTES,
        WITHDRAWALS,
        WITHDRAWAL,
        CANCEL,
        ACTIVITY,
        INTERNAL_QUOTES,
        CUSTODY_STATUS,
    ]
    .into_iter()
    .fold(Router::new(), |router, path| {
        router.route(path, closed.clone())
    })
}

fn unavailable_response() -> Response {
    error(
        StatusCode::SERVICE_UNAVAILABLE,
        "SERVICE_UNAVAILABLE",
        "Withdrawals unavailable",
        json!({}),
    )
}

fn invalid() -> Response {
    error(
        StatusCode::BAD_REQUEST,
        "VALIDATION_ERROR",
        "Invalid request",
        json!({}),
    )
}

fn not_found() -> Response {
    error(
        StatusCode::NOT_FOUND,
        "TRANSACTION_NOT_FOUND",
        "Withdrawal not found",
        json!({}),
    )
}

pub(crate) fn failure(problem: WithdrawalError) -> Response {
    let unprocessable = StatusCode::UNPROCESSABLE_ENTITY;
    let (status, code, message) = match problem {
        WithdrawalError::InvalidRequest => (unprocessable, "VALIDATION_ERROR", "Invalid request"),
        WithdrawalError::InvalidAmount => (
            unprocessable,
            "INVALID_AMOUNT",
            "Enter a positive amount with no more decimal places than the asset allows",
        ),
        WithdrawalError::UnsupportedRoute => (
            unprocessable,
            "UNSUPPORTED_NETWORK",
            "This asset is not available on that network",
        ),
        WithdrawalError::InvalidRecipient => (
            unprocessable,
            "INVALID_ADDRESS",
            "Enter a valid address for the selected network",
        ),
        WithdrawalError::InternalRecipient => (
            unprocessable,
            "INTERNAL_ADDRESS",
            "This is a DeyPay address; send to DeyPay customers by internal transfer",
        ),
        WithdrawalError::NotEnabled => (
            StatusCode::FORBIDDEN,
            "WITHDRAWALS_NOT_ENABLED",
            "Withdrawals are not available for this asset and network",
        ),
        WithdrawalError::KycRequired => (
            StatusCode::FORBIDDEN,
            "KYC_REQUIRED",
            "Identity verification is required to withdraw",
        ),
        WithdrawalError::Restricted => (
            StatusCode::FORBIDDEN,
            "ACCOUNT_RESTRICTED",
            "This account cannot withdraw funds",
        ),
        WithdrawalError::AuthorizationInvalid => (
            StatusCode::FORBIDDEN,
            "AUTHORIZATION_INVALID",
            "This confirmation is no longer valid; request a new quote",
        ),
        WithdrawalError::IdempotencyConflict => (
            StatusCode::CONFLICT,
            "IDEMPOTENCY_CONFLICT",
            "This idempotency key was used for a different withdrawal",
        ),
        WithdrawalError::FeesNotConfigured | WithdrawalError::LimitsNotConfigured => (
            StatusCode::SERVICE_UNAVAILABLE,
            "WITHDRAWALS_NOT_CONFIGURED",
            "Withdrawals are not available yet",
        ),
        WithdrawalError::NetworkFeeUnavailable => (
            StatusCode::SERVICE_UNAVAILABLE,
            "NETWORK_FEE_UNAVAILABLE",
            "The network fee cannot be quoted right now; try again shortly",
        ),
        WithdrawalError::LimitExceeded => (
            unprocessable,
            "LIMIT_EXCEEDED",
            "The amount exceeds your withdrawal limit",
        ),
        WithdrawalError::BelowMinimum => (
            unprocessable,
            "BELOW_MINIMUM",
            "The amount is below the minimum withdrawal",
        ),
        WithdrawalError::InsufficientFunds => (
            unprocessable,
            "INSUFFICIENT_FUNDS",
            "Your available balance does not cover the amount and fees",
        ),
        WithdrawalError::QuoteExpired => (
            StatusCode::CONFLICT,
            "QUOTE_EXPIRED",
            "This quote has expired; request a new one",
        ),
        WithdrawalError::NotCancellable => (
            StatusCode::CONFLICT,
            "NOT_CANCELLABLE",
            "This withdrawal can no longer be cancelled",
        ),
        WithdrawalError::NotFound => return not_found(),
        WithdrawalError::NoCustodialWallet => (
            StatusCode::CONFLICT,
            "WALLET_NOT_READY",
            "Request a deposit address first to set up your custodial wallet",
        ),
        WithdrawalError::InsufficientCustody => (
            unprocessable,
            "INSUFFICIENT_FUNDS",
            "No single network holds enough of your balance for this amount and its fees; try a smaller amount",
        ),
        WithdrawalError::BalancesSyncing => (
            StatusCode::SERVICE_UNAVAILABLE,
            "BALANCES_SYNCING",
            "Your balances are being synchronized with the network; try again shortly",
        ),
        WithdrawalError::CustodyReview => (
            StatusCode::CONFLICT,
            "BALANCE_UNDER_REVIEW",
            "This balance is under review; sending is paused until it is resolved",
        ),
        WithdrawalError::RecipientUnavailable => (
            unprocessable,
            "RECIPIENT_UNAVAILABLE",
            "This recipient cannot receive this asset yet",
        ),
        WithdrawalError::SelfTransfer => (
            unprocessable,
            "SELF_TRANSFER_NOT_PERMITTED",
            "You cannot send to yourself",
        ),
        WithdrawalError::PaymentRequestClosed => (
            StatusCode::CONFLICT,
            "PAYMENT_REQUEST_UNAVAILABLE",
            "This payment request can no longer be paid",
        ),
        WithdrawalError::PaymentRequestInProgress => (
            StatusCode::CONFLICT,
            "PAYMENT_REQUEST_IN_PROGRESS",
            "This payment request is already being paid",
        ),
        WithdrawalError::SessionInvalid => (
            StatusCode::UNAUTHORIZED,
            "SESSION_INVALID",
            "Sign in again to continue",
        ),
        WithdrawalError::Busy => (
            StatusCode::SERVICE_UNAVAILABLE,
            "TRY_AGAIN",
            "Please try again",
        ),
        WithdrawalError::Unavailable => {
            tracing::warn!(
                event = "withdrawal_store_unavailable",
                "Withdrawals unavailable"
            );
            return unavailable_response();
        }
        WithdrawalError::Corrupt => {
            tracing::error!(
                event = "withdrawal_integrity_failure",
                "Withdrawal request failed"
            );
            (
                StatusCode::INTERNAL_SERVER_ERROR,
                "INTERNAL_ERROR",
                "Internal error",
            )
        }
    };
    error(status, code, message, json!({}))
}

/// The validated session cookie's digest. The guard has already accepted it.
pub(crate) fn session_digest(headers: &HeaderMap) -> Option<String> {
    request_token(headers)
        .ok()
        .flatten()
        .map(|token| token.digest())
}

fn family(value: ChainFamily) -> &'static str {
    match value {
        ChainFamily::Evm => "evm",
        ChainFamily::Solana => "solana",
    }
}

fn quote_json(quote: &Quote) -> Value {
    json!({
        "quote_id": quote.id.to_string(),
        "challenge_id": quote.challenge.to_string(),
        "operation_type": "withdrawal",
        "expires_at": quote.expires_at,
        "verification_method": quote.verification_method.to_ascii_lowercase(),
        "terms": {
            "asset": quote.asset,
            "network": quote.network,
            "network_name": quote.network_name,
            "chain_family": family(quote.chain_family),
            "destination_address": quote.recipient,
            "amount": quote.format(quote.amount),
            "network_fee": quote.format(quote.network_fee),
            "service_fee": quote.format(quote.service_fee),
            "total": quote.format(quote.total),
            "receive": quote.format(quote.receive),
            "available": quote.format(quote.available),
        },
    })
}

pub(crate) fn internal_quote_json(quote: &Quote) -> Value {
    json!({
        "quote_id": quote.id.to_string(),
        "challenge_id": quote.challenge.to_string(),
        "operation_type": "internal_transfer",
        "expires_at": quote.expires_at,
        "verification_method": quote.verification_method.to_ascii_lowercase(),
        "terms": {
            "asset": quote.asset,
            "network": quote.network,
            "network_name": quote.network_name,
            "chain_family": family(quote.chain_family),
            "recipient_username": quote.recipient,
            "amount": quote.format(quote.amount),
            "network_fee": quote.format(quote.network_fee),
            "service_fee": quote.format(quote.service_fee),
            "total": quote.format(quote.total),
            "receive": quote.format(quote.receive),
            "available": quote.format(quote.available),
        },
    })
}

fn custody_json(item: &CustodyStatus) -> Value {
    json!({
        "asset": item.asset,
        "network": item.network,
        "observed_at": item.observed_at,
        "synchronized": item.synchronized,
        "under_review": item.under_review,
    })
}

fn withdrawal_json(item: &Withdrawal) -> Value {
    let internal = item.kind == "INTERNAL_TRANSFER";
    json!({
        "id": item.id.to_string(),
        "reference": item.reference,
        "type": if internal { "internal_transfer" } else { "withdrawal" },
        "recipient_username": item.counterparty_username,
        "stage": item.stage,
        "asset": item.asset,
        "network": item.network,
        "network_name": item.network_name,
        "chain_family": family(item.chain_family),
        "destination_address": item.recipient,
        "amount": item.format(item.amount),
        "network_fee": item.format(item.network_fee),
        "service_fee": item.format(item.service_fee),
        "total": item.format(item.total),
        "transaction_hash": item.transaction_hash,
        "explorer_url": item.explorer_url,
        "failure_code": item.failure_code,
        "cancellable": item.cancellable,
        "created_at": item.created_at,
        "submitted_at": item.submitted_at,
        "completed_at": item.completed_at,
        "updated_at": item.updated_at,
    })
}

fn activity_json(item: &Activity) -> Value {
    json!({
        "id": item.id.to_string(),
        "type": item.kind.to_ascii_lowercase(),
        "direction": item.direction.to_ascii_lowercase(),
        "reference": item.reference,
        "status": item.status.to_ascii_lowercase(),
        "asset": item.asset,
        "network": item.network,
        "amount": item.format(item.amount),
        "fee": item.format(item.fee),
        "counterparty": item.counterparty,
        "transaction_hash": item.transaction_hash,
        "occurred_at": item.occurred_at,
        "bank_code": item.bank_code,
        // DEC-057: who a bank payment went to and the naira that moved.
        "counterparty_name": item.counterparty_name,
        "counterparty_relationship": item.counterparty_relationship.as_deref().map(str::to_ascii_lowercase),
        "fiat_amount": item.fiat.as_ref().map(|leg| &leg.amount),
        "fiat_currency": item.fiat.as_ref().map(|leg| &leg.currency),
    })
}

fn only_fields(fields: &serde_json::Map<String, Value>, allowed: &[&str]) -> bool {
    fields.keys().all(|key| allowed.contains(&key.as_str()))
}

/// Body (API §21.1): `asset`, `network`, `destination_address` and `amount`
/// (decimal string).
/// Returns 201 with the binding terms and the confirmation challenge.
async fn quote(State(api): Api, customer: AuthenticatedCustomer, req: Request) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(WithdrawalError::SessionInvalid);
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if !only_fields(
        &fields,
        &["asset", "network", "destination_address", "amount"],
    ) {
        return invalid();
    }
    let text = |name: &str| fields.get(name).and_then(Value::as_str);
    let (Some(asset), Some(network), Some(recipient), Some(amount)) = (
        text("asset"),
        text("network"),
        text("destination_address"),
        text("amount"),
    ) else {
        return invalid();
    };
    match api
        .service
        .quote(customer.id(), &session, asset, network, recipient, amount)
        .await
    {
        Ok(quote) => json_response(StatusCode::CREATED, json!({"data": quote_json(&quote)})),
        Err(problem) => failure(problem),
    }
}

/// Body: `recipient_id` (from `/api/v1/recipients/resolve`), `asset`,
/// `amount` (decimal string) and optional `network` (omitted: the cheapest
/// route the sender's custodial holdings cover). Returns 201 with the binding
/// terms (route and actual fees) and the confirmation challenge; confirm at
/// `/api/v1/withdrawals/authorizations/{challenge_id}/confirm` and submit
/// with `POST /api/v1/withdrawals` exactly as for a withdrawal.
async fn quote_internal(
    State(api): Api,
    customer: AuthenticatedCustomer,
    req: Request,
) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(WithdrawalError::SessionInvalid);
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if !only_fields(&fields, &["recipient_id", "asset", "network", "amount"]) {
        return invalid();
    }
    let text = |name: &str| fields.get(name).and_then(Value::as_str);
    let network = match fields.get("network") {
        None | Some(Value::Null) => None,
        Some(Value::String(network)) => Some(network.as_str()),
        Some(_) => return invalid(),
    };
    let (Some(recipient), Some(asset), Some(amount)) = (
        text("recipient_id").and_then(|id| Uuid::try_parse(id).ok()),
        text("asset"),
        text("amount"),
    ) else {
        return invalid();
    };
    match api
        .service
        .quote_internal(customer.id(), &session, recipient, asset, network, amount)
        .await
    {
        Ok(quote) => json_response(
            StatusCode::CREATED,
            json!({"data": internal_quote_json(&quote)}),
        ),
        Err(problem) => failure(problem),
    }
}

/// Per network: when the custodial balance was last observed on chain and
/// whether sending is paused for review. Never a balance.
async fn custody_status(State(api): Api, customer: AuthenticatedCustomer) -> Response {
    match api.service.custody_status(customer.id()).await {
        Ok(items) => {
            let data: Vec<Value> = items.iter().map(custody_json).collect();
            json_response(StatusCode::OK, json!({"data": data}))
        }
        Err(problem) => failure(problem),
    }
}

/// Body: exactly `{"confirm": true}`. Returns the single-use token once.
async fn confirm(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
    req: Request,
) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(WithdrawalError::SessionInvalid);
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if fields.len() != 1 || fields.get("confirm") != Some(&Value::Bool(true)) {
        return invalid();
    }
    // Unknown and malformed challenges are indistinguishable from expired ones.
    let Ok(challenge) = Uuid::try_parse(&id) else {
        return failure(WithdrawalError::AuthorizationInvalid);
    };
    let token = match generate_proof_token() {
        Ok(token) => token,
        Err(problem) => return failure(problem),
    };
    match api
        .service
        .confirm(customer.id(), &session, challenge, token)
        .await
    {
        Ok(proof) => json_response(
            StatusCode::OK,
            json!({"data": {"authorization_token": proof.token, "expires_at": proof.expires_at}}),
        ),
        Err(problem) => failure(problem),
    }
}

/// Header `Idempotency-Key` and body `quote_id` and `authorization_token`.
/// Returns 202: the withdrawal is accepted and its funds reserved; execution
/// follows. A repeated identical request returns the original withdrawal with
/// `Idempotency-Replayed: true`.
async fn submit(State(api): Api, customer: AuthenticatedCustomer, req: Request) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(WithdrawalError::SessionInvalid);
    };
    let mut keys = req.headers().get_all(IDEMPOTENCY_KEY).iter();
    let key = match (keys.next().and_then(|v| v.to_str().ok()), keys.next()) {
        (Some(key), None) => key.to_owned(),
        _ => return invalid(),
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if !only_fields(&fields, &["quote_id", "authorization_token"]) {
        return invalid();
    }
    let (Some(quote), Some(token)) = (
        fields
            .get("quote_id")
            .and_then(Value::as_str)
            .and_then(|text| Uuid::try_parse(text).ok()),
        fields.get("authorization_token").and_then(Value::as_str),
    ) else {
        return invalid();
    };
    match api
        .service
        .submit(customer.id(), &session, &key, token, quote)
        .await
    {
        Ok(accepted) => {
            let mut response = json_response(
                StatusCode::ACCEPTED,
                json!({"data": withdrawal_json(&accepted.withdrawal)}),
            );
            if accepted.replayed {
                response.headers_mut().insert(
                    HeaderName::from_static("idempotency-replayed"),
                    HeaderValue::from_static("true"),
                );
            }
            response
        }
        Err(problem) => failure(problem),
    }
}

async fn cancel(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
    req: Request,
) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(WithdrawalError::SessionInvalid);
    };
    let Ok(id) = Uuid::try_parse(&id) else {
        return not_found();
    };
    match api.service.cancel(customer.id(), &session, id).await {
        Ok(item) => json_response(StatusCode::OK, json!({"data": withdrawal_json(&item)})),
        Err(problem) => failure(problem),
    }
}

/// `limit` (1–100, default 20) and `cursor` (the last `id` of the previous
/// page), each at most once; nothing else.
fn page_query(query: Option<&str>) -> Option<(Option<Uuid>, u32)> {
    let (mut cursor, mut limit) = (None, None);
    for part in query.unwrap_or("").split('&').filter(|p| !p.is_empty()) {
        match part.split_once('=')? {
            ("cursor", value) if cursor.is_none() => cursor = Some(Uuid::try_parse(value).ok()?),
            ("limit", value) if limit.is_none() => limit = Some(page_limit(value)?),
            _ => return None,
        }
    }
    Some((cursor, limit.unwrap_or(DEFAULT_PAGE)))
}

fn page_limit(value: &str) -> Option<u32> {
    let parsed: u32 = value.parse().ok()?;
    (!value.starts_with('0') && (1..=MAX_PAGE).contains(&parsed)).then_some(parsed)
}

async fn list(
    State(api): Api,
    customer: AuthenticatedCustomer,
    RawQuery(query): RawQuery,
) -> Response {
    let Some((cursor, limit)) = page_query(query.as_deref()) else {
        return invalid();
    };
    match api.service.history(customer.id(), cursor, limit).await {
        Ok(items) => {
            let next = items
                .last()
                .filter(|_| items.len() == limit as usize)
                .map(|last| last.id.to_string());
            let data: Vec<Value> = items.iter().map(withdrawal_json).collect();
            json_response(
                StatusCode::OK,
                json!({"data": data, "meta": {"next_cursor": next}}),
            )
        }
        Err(problem) => failure(problem),
    }
}

async fn detail(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
) -> Response {
    let Ok(id) = Uuid::try_parse(&id) else {
        return not_found();
    };
    match api.service.withdrawal(customer.id(), id).await {
        Ok(item) => json_response(StatusCode::OK, json!({"data": withdrawal_json(&item)})),
        Err(problem) => failure(problem),
    }
}

/// `limit` (1–100, default 20) and, for the next page, `before` and
/// `before_id` (the `occurred_at` and `id` of the previous page's last entry).
type ActivityQuery = (Option<(String, Uuid)>, u32, ActivityFilter);

/// `before`, `before_id`, `limit` and the optional filters `type` and
/// `status` (comma-separated API values), `from` and `to` (`YYYY-MM-DD`) and
/// `q` (a reference prefix or part of the counterparty). Each at most once.
fn activity_query(query: Option<&str>) -> Option<ActivityQuery> {
    let (mut before, mut before_id, mut limit) = (None, None, None);
    let mut filter = ActivityFilter::default();
    let (mut kinds, mut statuses) = (false, false);
    let codes = |value: &str| -> Option<Vec<String>> {
        let decoded = percent_decode_str(value).decode_utf8().ok()?;
        let list: Vec<String> = decoded
            .split(',')
            .map(|v| v.trim().to_ascii_uppercase())
            .collect();
        (!list.is_empty() && list.iter().all(|v| !v.is_empty())).then_some(list)
    };
    for part in query.unwrap_or("").split('&').filter(|p| !p.is_empty()) {
        match part.split_once('=')? {
            ("before", value) if before.is_none() => {
                before = Some(percent_decode_str(value).decode_utf8().ok()?.into_owned());
            }
            ("before_id", value) if before_id.is_none() => {
                before_id = Some(Uuid::try_parse(value).ok()?)
            }
            ("limit", value) if limit.is_none() => limit = Some(page_limit(value)?),
            ("type", value) if !kinds => {
                kinds = true;
                filter.kinds = codes(value)?;
            }
            ("status", value) if !statuses => {
                statuses = true;
                filter.statuses = codes(value)?;
            }
            ("asset", value) if filter.asset.is_none() => {
                filter.asset = Some(value.to_ascii_uppercase());
            }
            ("from", value) if filter.from.is_none() => filter.from = Some(value.to_owned()),
            ("to", value) if filter.to.is_none() => filter.to = Some(value.to_owned()),
            ("q", value) if filter.search.is_none() => {
                let text = percent_decode_str(&value.replace('+', " "))
                    .decode_utf8()
                    .ok()?
                    .trim()
                    .to_owned();
                if !text.is_empty() {
                    filter.search = Some(text);
                }
            }
            _ => return None,
        }
    }
    let cursor = match (before, before_id) {
        (Some(time), Some(id)) => Some((time, id)),
        (None, None) => None,
        _ => return None,
    };
    Some((cursor, limit.unwrap_or(DEFAULT_PAGE), filter))
}

async fn activity(
    State(api): Api,
    customer: AuthenticatedCustomer,
    RawQuery(query): RawQuery,
) -> Response {
    let Some((cursor, limit, filter)) = activity_query(query.as_deref()) else {
        return invalid();
    };
    let before = cursor.as_ref().map(|(time, id)| (time.as_str(), *id));
    match api
        .service
        .activity(customer.id(), before, limit, &filter)
        .await
    {
        Ok(items) => {
            let next = items
                .last()
                .filter(|_| items.len() == limit as usize)
                .map(|last| json!({"before": last.occurred_at, "before_id": last.id.to_string()}));
            let data: Vec<Value> = items.iter().map(activity_json).collect();
            json_response(
                StatusCode::OK,
                json!({"data": data, "meta": {"next": next}}),
            )
        }
        Err(problem) => failure(problem),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use deypay_finops::withdrawals::service::{MinorUnits, Precision};

    #[test]
    fn queries_accept_only_bounded_pages_and_cursors() {
        let id = "42e0fca0-5942-4ef0-974e-ef84594a35ef";
        assert_eq!(page_query(None), Some((None, 20)));
        assert_eq!(
            page_query(Some(&format!("cursor={id}&limit=5"))),
            Some((Uuid::try_parse(id).ok(), 5))
        );
        for bad in [
            "limit=0",
            "limit=101",
            "cursor=x",
            "status=failed",
            "limit=1&limit=2",
        ] {
            assert_eq!(page_query(Some(bad)), None, "{bad}");
        }
        let time = "2026-12-03T10:00:00.000000Z";
        assert_eq!(
            activity_query(Some(&format!("before={time}&before_id={id}&limit=10"))),
            Some((
                Some((time.to_owned(), Uuid::try_parse(id).unwrap())),
                10,
                ActivityFilter::default()
            ))
        );
        assert_eq!(activity_query(Some(&format!("before={time}"))), None);
        assert_eq!(activity_query(Some("kind=deposit")), None);
        let (_, _, filter) = activity_query(Some(
            "type=onramp,pay_anyone&status=refund_expected&from=2026-12-01&to=2026-12-09&q=DP%2D12",
        ))
        .unwrap();
        assert_eq!(filter.kinds, ["ONRAMP", "PAY_ANYONE"]);
        assert_eq!(filter.statuses, ["REFUND_EXPECTED"]);
        assert_eq!(
            (
                filter.from.as_deref(),
                filter.to.as_deref(),
                filter.search.as_deref()
            ),
            (Some("2026-12-01"), Some("2026-12-09"), Some("DP-12"))
        );
        assert_eq!(activity_query(Some("type=deposit&type=withdrawal")), None);
        assert_eq!(activity_query(Some("status=")), None);
        let (_, _, filter) = activity_query(Some("asset=usdc&type=deposit")).unwrap();
        assert_eq!(filter.asset.as_deref(), Some("USDC"));
        assert_eq!(activity_query(Some("asset=USDC&asset=USDT")), None);
    }

    #[test]
    fn withdrawals_show_exact_amounts_and_no_internal_reasons() {
        let six = Precision::new(6).unwrap();
        let item = Withdrawal {
            id: Uuid::nil(),
            reference: "DP-0123456789ABCDEF".into(),
            status: "UNDER_REVIEW".into(),
            stage: "under_review".into(),
            asset: "USDC".into(),
            precision: six,
            network: "polygon".into(),
            network_name: "Polygon PoS".into(),
            chain_family: ChainFamily::Evm,
            recipient: "0x2c7536e3605d9c16a7a3d7b1898e529396a65c23".into(),
            amount: MinorUnits::new(10_000_000).unwrap(),
            network_fee: MinorUnits::new(200_000).unwrap(),
            service_fee: MinorUnits::new(50_000).unwrap(),
            total: MinorUnits::new(10_250_000).unwrap(),
            transaction_hash: None,
            explorer_url: None,
            failure_code: None,
            cancellable: false,
            created_at: "2026-12-03T10:00:00.000000Z".into(),
            submitted_at: None,
            completed_at: None,
            updated_at: "2026-12-03T10:00:00.000000Z".into(),
            kind: "WITHDRAWAL".into(),
            counterparty_username: None,
        };
        let shown = withdrawal_json(&item);
        assert_eq!(shown["total"], "10.250000");
        assert_eq!(shown["stage"], "under_review");
        assert_eq!(shown["type"], "withdrawal");
        assert!(shown.get("status").is_none());
        assert!(shown.get("status_reason").is_none());
        let internal = Withdrawal {
            kind: "INTERNAL_TRANSFER".into(),
            counterparty_username: Some("ada".into()),
            ..item
        };
        let shown = withdrawal_json(&internal);
        assert_eq!(shown["type"], "internal_transfer");
        assert_eq!(shown["recipient_username"], "ada");
    }
}
