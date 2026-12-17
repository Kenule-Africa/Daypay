//! NGN on-ramp, own-bank cash-out, Pay Anyone, stablecoin conversion, the
//! Nigerian bank directory, account verification and bank beneficiaries
//! (Batch 2; API §§22–27).
//!
//! Mount only through `auth.protect(routes(..))`. Every handler takes the
//! customer from `AuthenticatedCustomer` and, where the database binds the
//! request to the session, the digest of the validated session cookie.
//! Nothing here talks to a provider: quotes and account checks are queued
//! for the provider lane and read back within a bounded wait, and an
//! accepted order is executed by the worker once every gate allows it.
//! Amounts are exact decimal strings, never rounded. A quote that needs the
//! customer's confirmation carries a challenge confirmed at
//! `/api/v1/withdrawals/authorizations/{challenge_id}/confirm`.
use crate::customers::routes::{error, json_object, json_response};
use axum::{
    Router,
    extract::{Path, RawQuery, Request, State},
    http::{HeaderMap, HeaderValue, StatusCode, header::HeaderName},
    response::{IntoResponse, Response},
    routing::{any, get, post},
};
use deypay_auth::authorization::browser::AuthenticatedCustomer;
use deypay_auth::sessions::cookies::request_token;
use deypay_finops::payments::postgres::PgPayments;
use deypay_finops::payments::service::{
    Beneficiary, Institution, Leg, PaymentError, PaymentIssueInput, PaymentKind, PaymentOrder,
    PaymentProgress, PaymentQuote, PaymentService, Pending, QuoteInput, ServiceNotice,
    VerifiedAccount,
};
use deypay_shared::database::DatabasePool;
use serde_json::{Map, Value, json};
use std::sync::Arc;
use uuid::Uuid;

const FX_QUOTES: &str = "/api/v1/fx/quotes";
const FX_CONVERSIONS: &str = "/api/v1/fx/conversions";
const FX_CONVERSION: &str = "/api/v1/fx/conversions/{order_id}";
const ONRAMP_QUOTES: &str = "/api/v1/onramp/quotes";
const ONRAMP_ORDERS: &str = "/api/v1/onramp/orders";
const ONRAMP_ORDER: &str = "/api/v1/onramp/orders/{order_id}";
const ONRAMP_DECLARATION: &str = "/api/v1/onramp/orders/{order_id}/payment-declaration";
const ONRAMP_ISSUES: &str = "/api/v1/onramp/orders/{order_id}/issues";
const SERVICE_NOTICES: &str = "/api/v1/service-notices";
const BANKS: &str = "/api/v1/banks";
const RESOLVE_ACCOUNT: &str = "/api/v1/banks/resolve-account";
const BENEFICIARIES: &str = "/api/v1/beneficiaries";
const BENEFICIARY: &str = "/api/v1/beneficiaries/{beneficiary_id}";
const OFFRAMP_QUOTES: &str = "/api/v1/offramp/quotes";
const OFFRAMP_WITHDRAWALS: &str = "/api/v1/offramp/withdrawals";
const OFFRAMP_WITHDRAWAL: &str = "/api/v1/offramp/withdrawals/{order_id}";
const BANK_QUOTES: &str = "/api/v1/payments/bank/quotes";
const BANK_PAYMENTS: &str = "/api/v1/payments/bank";
const BANK_PAYMENT: &str = "/api/v1/payments/bank/{order_id}";
const IDEMPOTENCY_KEY: &str = "idempotency-key";

const PATHS: [&str; 19] = [
    FX_QUOTES,
    FX_CONVERSIONS,
    FX_CONVERSION,
    ONRAMP_QUOTES,
    ONRAMP_ORDERS,
    ONRAMP_ORDER,
    ONRAMP_DECLARATION,
    ONRAMP_ISSUES,
    SERVICE_NOTICES,
    BANKS,
    RESOLVE_ACCOUNT,
    BENEFICIARIES,
    BENEFICIARY,
    OFFRAMP_QUOTES,
    OFFRAMP_WITHDRAWALS,
    OFFRAMP_WITHDRAWAL,
    BANK_QUOTES,
    BANK_PAYMENTS,
    BANK_PAYMENT,
];

pub struct PaymentApi {
    service: PaymentService<PgPayments>,
}

impl PaymentApi {
    /// The pool's login is the restricted API role (`deypay_app`).
    pub fn new(pool: DatabasePool) -> Arc<Self> {
        Arc::new(Self {
            service: PaymentService::new(PgPayments::new(pool)),
        })
    }
}

type Api = State<Arc<PaymentApi>>;

pub fn routes(api: Arc<PaymentApi>) -> Router {
    Router::new()
        .route(FX_QUOTES, post(fx_quote))
        .route(FX_CONVERSIONS, post(fx_convert))
        .route(FX_CONVERSION, get(fx_detail))
        .route(ONRAMP_QUOTES, post(onramp_quote))
        .route(ONRAMP_ORDERS, post(onramp_order))
        .route(ONRAMP_ORDER, get(onramp_detail))
        .route(ONRAMP_DECLARATION, post(declare_payment))
        .route(ONRAMP_ISSUES, post(report_payment_issue))
        .route(SERVICE_NOTICES, get(service_notices))
        .route(BANKS, get(banks))
        .route(RESOLVE_ACCOUNT, post(resolve_account))
        .route(
            BENEFICIARIES,
            get(list_beneficiaries).post(create_beneficiary),
        )
        .route(
            BENEFICIARY,
            get(beneficiary_detail)
                .patch(rename_beneficiary)
                .delete(remove_beneficiary),
        )
        .route(OFFRAMP_QUOTES, post(offramp_quote))
        .route(OFFRAMP_WITHDRAWALS, post(offramp_submit))
        .route(OFFRAMP_WITHDRAWAL, get(offramp_detail))
        .route(BANK_QUOTES, post(bank_quote))
        .route(BANK_PAYMENTS, post(bank_submit))
        .route(BANK_PAYMENT, get(bank_detail))
        .with_state(api)
}

/// Mounted instead of [`routes`] when customer authentication is disabled.
pub fn unavailable() -> Router {
    let closed = any(|| async { unavailable_response() });
    PATHS.into_iter().fold(Router::new(), |router, path| {
        router.route(path, closed.clone())
    })
}

fn unavailable_response() -> Response {
    error(
        StatusCode::SERVICE_UNAVAILABLE,
        "SERVICE_UNAVAILABLE",
        "Payments unavailable",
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
        "Payment not found",
        json!({}),
    )
}

/// The provider did not answer within the API's bounded wait. The request
/// stays queued, so an identical retry shares it (DEC-057).
fn waiting() -> Response {
    error(
        StatusCode::GATEWAY_TIMEOUT,
        "PROVIDER_TIMEOUT",
        "This is taking longer than usual; try again shortly",
        json!({}),
    )
}

/// DEYPAY's per-customer quote limits, or the provider limiting DEYPAY's
/// key. The provider's own Retry-After is passed on when it gave one (DEC-056
/// keeps it, DEC-057 carries it to Core); otherwise DEYPAY asks for 10 s.
fn rate_limited(retry_after_seconds: Option<u32>) -> Response {
    let mut response = error(
        StatusCode::TOO_MANY_REQUESTS,
        "RATE_LIMITED",
        "Too many requests; try again shortly",
        json!({}),
    );
    let seconds = retry_after_seconds.unwrap_or(10).clamp(1, 3600);
    response.headers_mut().insert(
        HeaderName::from_static("retry-after"),
        HeaderValue::from(seconds),
    );
    response
}

/// Millionths of a dollar as plain decimal text: 200000 is "0.2".
fn usd_text(micros: u64) -> String {
    let whole = micros / 1_000_000;
    let fraction = micros % 1_000_000;
    if fraction == 0 {
        whole.to_string()
    } else {
        let fraction = format!("{fraction:06}");
        format!("{whole}.{}", fraction.trim_end_matches('0'))
    }
}

#[test]
fn provider_bounds_read_as_plain_dollars() {
    assert_eq!(usd_text(1_000_000), "1");
    assert_eq!(usd_text(200_000), "0.2");
    assert_eq!(usd_text(100_000_000_000), "100000");
    assert_eq!(usd_text(1_050_000), "1.05");
}

/// DEC-058: outside the provider's payout band for the corridor. The bound,
/// when DEYPAY recorded one, is returned in USD so the amount can be fixed.
fn outside_band(below: bool, limit_micros: Option<u64>) -> Response {
    let limit_usd = limit_micros.map(usd_text);
    let (code, message) = match (below, &limit_usd) {
        (true, Some(limit)) => (
            "BELOW_PROVIDER_MINIMUM",
            format!("The minimum for this payment is ${limit}"),
        ),
        (true, None) => (
            "BELOW_PROVIDER_MINIMUM",
            "This amount is below the minimum for this payment".to_owned(),
        ),
        (false, Some(limit)) => (
            "ABOVE_PROVIDER_MAXIMUM",
            format!("The maximum for this payment is ${limit}"),
        ),
        (false, None) => (
            "ABOVE_PROVIDER_MAXIMUM",
            "This amount is above the maximum for this payment".to_owned(),
        ),
    };
    error(
        StatusCode::UNPROCESSABLE_ENTITY,
        code,
        &message,
        json!({ "limit_usd": limit_usd }),
    )
}

fn failure(problem: PaymentError) -> Response {
    let unprocessable = StatusCode::UNPROCESSABLE_ENTITY;
    let (status, code, message) = match problem {
        PaymentError::InvalidRequest => (unprocessable, "VALIDATION_ERROR", "Invalid request"),
        PaymentError::InvalidAmount => (
            unprocessable,
            "INVALID_AMOUNT",
            "Enter a positive amount with no more decimal places than allowed",
        ),
        PaymentError::UnsupportedRoute => (
            unprocessable,
            "UNSUPPORTED_ASSET",
            "This asset is not available on that network",
        ),
        PaymentError::BeneficiaryInvalid => (
            unprocessable,
            "BENEFICIARY_INVALID",
            "Choose a verified bank account you saved",
        ),
        PaymentError::NotEnabled => (
            StatusCode::FORBIDDEN,
            "SERVICE_NOT_ENABLED",
            "This service is not available for this asset and network",
        ),
        PaymentError::PricingNotConfigured => (
            StatusCode::SERVICE_UNAVAILABLE,
            "SERVICE_NOT_CONFIGURED",
            "This service is not available yet",
        ),
        // Fee-bearing payments close when the company recipient is not
        // verified; the customer is told only that the service is paused.
        PaymentError::RevenueUnavailable => (
            StatusCode::SERVICE_UNAVAILABLE,
            "SERVICE_UNAVAILABLE",
            "This service is temporarily unavailable",
        ),
        PaymentError::QuoteExpired => (
            StatusCode::CONFLICT,
            "QUOTE_EXPIRED",
            "This quote has expired; request a new one",
        ),
        PaymentError::ProviderDeclined => (
            unprocessable,
            "QUOTE_UNAVAILABLE",
            "This amount cannot be quoted; try a different amount",
        ),
        PaymentError::ProviderUnavailable => (
            StatusCode::SERVICE_UNAVAILABLE,
            "PROVIDER_UNAVAILABLE",
            "The service is temporarily unavailable; try again shortly",
        ),
        PaymentError::ProviderNotPermitted => {
            tracing::error!(
                event = "payment_provider_not_permitted",
                "The payment provider refused DEYPAY's access"
            );
            (
                StatusCode::SERVICE_UNAVAILABLE,
                "PROVIDER_NOT_PERMITTED",
                "This service is not available right now",
            )
        }
        PaymentError::ProviderAnswerUnusable => {
            tracing::warn!(
                event = "payment_quote_unusable",
                "A provider quote failed DEYPAY's checks"
            );
            (
                StatusCode::BAD_GATEWAY,
                "QUOTE_REJECTED",
                "This amount cannot be quoted right now; try a different amount",
            )
        }
        PaymentError::ProviderTimeout => (
            StatusCode::GATEWAY_TIMEOUT,
            "PROVIDER_TIMEOUT",
            "This is taking longer than usual; try again shortly",
        ),
        PaymentError::RateLimited(retry_after_seconds) => {
            return rate_limited(retry_after_seconds);
        }
        PaymentError::BelowProviderMinimum(limit) => return outside_band(true, limit),
        PaymentError::AboveProviderMaximum(limit) => return outside_band(false, limit),
        PaymentError::RateUnavailable => {
            // The provider's own rate outage: one retry a minute is enough.
            let mut response = error(
                StatusCode::SERVICE_UNAVAILABLE,
                "RATE_UNAVAILABLE",
                "Rates are unavailable for this payment right now; try again in a minute",
                json!({}),
            );
            response.headers_mut().insert(
                HeaderName::from_static("retry-after"),
                HeaderValue::from_static("60"),
            );
            return response;
        }
        PaymentError::QueueDelayed => {
            // DEYPAY's own queue, not the provider: worth one prompt retry.
            let mut response = error(
                StatusCode::SERVICE_UNAVAILABLE,
                "QUOTE_QUEUE_DELAYED",
                "Quotes are busy; try again shortly",
                json!({}),
            );
            response.headers_mut().insert(
                HeaderName::from_static("retry-after"),
                HeaderValue::from_static("3"),
            );
            return response;
        }
        PaymentError::AccountNotVerified => (
            unprocessable,
            "ACCOUNT_NOT_VERIFIED",
            "This bank account could not be verified",
        ),
        PaymentError::NotFound => return not_found(),
        PaymentError::IdempotencyConflict => (
            StatusCode::CONFLICT,
            "IDEMPOTENCY_CONFLICT",
            "This idempotency key was used for a different payment",
        ),
        PaymentError::KycRequired => (
            StatusCode::FORBIDDEN,
            "KYC_REQUIRED",
            "Identity verification is required",
        ),
        PaymentError::Restricted => (
            StatusCode::FORBIDDEN,
            "ACCOUNT_RESTRICTED",
            "This account cannot make payments",
        ),
        PaymentError::AuthorizationInvalid => (
            StatusCode::FORBIDDEN,
            "AUTHORIZATION_INVALID",
            "This confirmation is no longer valid; request a new quote",
        ),
        PaymentError::LimitExceeded => (
            unprocessable,
            "LIMIT_EXCEEDED",
            "The amount exceeds your limit",
        ),
        PaymentError::InsufficientFunds => (
            unprocessable,
            "INSUFFICIENT_FUNDS",
            "Your available balance does not cover the amount and costs",
        ),
        PaymentError::NoCustodialWallet => (
            StatusCode::CONFLICT,
            "WALLET_NOT_READY",
            "Request a deposit address first to set up your custodial wallet",
        ),
        PaymentError::CustodyReview => (
            StatusCode::CONFLICT,
            "BALANCE_UNDER_REVIEW",
            "This balance is under review; payments are paused until it is resolved",
        ),
        PaymentError::SessionInvalid => (
            StatusCode::UNAUTHORIZED,
            "SESSION_INVALID",
            "Sign in again to continue",
        ),
        PaymentError::NotDeclarable => (
            StatusCode::CONFLICT,
            "PAYMENT_NOT_REPORTABLE",
            "This payment can no longer be reported here; contact support",
        ),
        PaymentError::IssueAlreadyOpen => (
            StatusCode::CONFLICT,
            "PAYMENT_ISSUE_OPEN",
            "We're already looking into this payment",
        ),
        PaymentError::Busy => {
            let mut response = error(
                StatusCode::SERVICE_UNAVAILABLE,
                "TRY_AGAIN",
                "Please try again",
                json!({}),
            );
            response.headers_mut().insert(
                HeaderName::from_static("retry-after"),
                HeaderValue::from_static("3"),
            );
            return response;
        }
        PaymentError::Unavailable => {
            tracing::warn!(event = "payment_store_unavailable", "Payments unavailable");
            return unavailable_response();
        }
        PaymentError::Corrupt => {
            tracing::error!(
                event = "payment_integrity_failure",
                "Payment request failed"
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
fn session_digest(headers: &HeaderMap) -> Option<String> {
    request_token(headers)
        .ok()
        .flatten()
        .map(|token| token.digest())
}

fn only_fields(fields: &Map<String, Value>, allowed: &[&str]) -> bool {
    fields.keys().all(|key| allowed.contains(&key.as_str()))
}

fn leg_json(leg: &Leg) -> Value {
    json!({"currency": leg.currency, "network": leg.network, "amount": leg.amount})
}

fn kind_name(kind: &str) -> &'static str {
    match kind {
        "ONRAMP" => "onramp",
        "OFFRAMP" => "offramp",
        "PAY_ANYONE" => "bank_payment",
        _ => "conversion",
    }
}

/// The current UTC time as RFC 3339 with milliseconds.
fn utc_now() -> String {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default();
    rfc3339(now.as_secs(), now.subsec_millis())
}

/// Civil date from days since 1970-01-01 (H. Hinnant's algorithm).
fn rfc3339(seconds: u64, millis: u32) -> String {
    let days = i64::try_from(seconds / 86_400).unwrap_or(0);
    let rest = seconds % 86_400;
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{millis:03}Z",
        rest / 3_600,
        rest % 3_600 / 60,
        rest % 60
    )
}

fn quote_json(quote: &PaymentQuote) -> Value {
    let provider_limits = if quote.provider_min_usd.is_some() || quote.provider_max_usd.is_some() {
        json!({ "min_usd": quote.provider_min_usd, "max_usd": quote.provider_max_usd })
    } else {
        Value::Null
    };
    json!({
        "quote_id": quote.id.to_string(),
        "challenge_id": quote.challenge.map(|c| c.to_string()),
        "operation_type": kind_name(&quote.kind),
        "expires_at": quote.expires_at,
        // The API's clock when the quote was returned, so a countdown is
        // exact on a device whose clock is wrong (DEC-057).
        "server_time": utc_now(),
        "verification_method": quote.verification_method.to_ascii_lowercase(),
        "terms": {
            "source": leg_json(&quote.source),
            "destination": leg_json(&quote.destination),
            "exact_output": quote.exact_output,
            "rate": quote.rate,
            "fee": {
                "rate_bps": quote.fee_bps,
                "amount": quote.fee,
                "currency": quote.fee_currency,
                // DEC-058: the DEYPAY fee is always inside the quoted amounts,
                // never added to the total. `estimated` says the amount is
                // the policy's expectation; the provider confirms it at
                // initiation, before anything moves.
                "included": true,
                "estimated": quote.fee_evidence == "POLICY_ESTIMATE",
            },
            "provider_fee": quote.provider_fee,
            "execution_cost": quote.execution_cost,
            "total_debit": quote.total_debit,
            // DEC-058: the payment partner's per-payment band in USD and its
            // stated settlement time, as last confirmed; null when unknown.
            "provider_limits": provider_limits,
            "settlement_estimate": quote.settlement_time,
            "beneficiary": quote.beneficiary.map(|id| json!({
                "id": id.to_string(),
                "bank_code": quote.bank_code,
                "bank_name": quote.bank_name,
                "account_number_masked": quote.account_number_masked,
                "account_name": quote.account_name,
            })),
        },
    })
}

fn order_json(order: &PaymentOrder) -> Value {
    json!({
        "id": order.id.to_string(),
        "reference": order.reference,
        "type": kind_name(&order.kind),
        "status": order.stage,
        "source": leg_json(&order.source),
        "destination": leg_json(&order.destination),
        "delivered_amount": order.delivered,
        "rate": order.rate,
        "fee": {
            "rate_bps": order.fee_bps,
            "amount": order.fee,
            "currency": order.fee_currency,
        },
        "execution_cost": order.execution_cost,
        "actual_execution_cost": order.actual_execution_cost,
        "total_debit": order.total_debit,
        "beneficiary": order.account_number_masked.as_ref().map(|masked| json!({
            "bank_code": order.bank_code,
            "bank_name": order.bank_name,
            "account_number_masked": masked,
            "account_name": order.account_name,
        })),
        "payment_instructions": order.payment_instructions,
        "instructions_expire_at": order.instructions_expire_at,
        "transaction_hash": order.transaction_hash,
        "explorer_url": order.explorer_url,
        "bank_session_id": order.bank_session_id,
        "credited": order.credited,
        "provider_status": order.provider_status,
        "settlement_status": order.settlement_status,
        "refund": order.refund.as_ref().map(|refund| json!({
            "status": refund.status,
            "expected_amount": refund.expected,
            "credited_amount": refund.credited,
        })),
        "failure_code": order.failure_code,
        "created_at": order.created_at,
        "completed_at": order.completed_at,
        "updated_at": order.updated_at,
    })
}

fn beneficiary_json(item: &Beneficiary) -> Value {
    json!({
        "id": item.id.to_string(),
        "type": "bank",
        "relationship": item.relationship.to_ascii_lowercase(),
        "bank_code": item.bank_code,
        "bank_name": item.bank_name,
        "account_number_masked": item.account_number_masked,
        "account_name": item.account_name,
        "holder_type": item.holder_type.to_ascii_lowercase(),
        "display_label": item.display_label,
        "verified_at": item.verified_at,
        "verification_current": item.verification_current,
        "created_at": item.created_at,
        "saved": item.saved,
    })
}

fn account_json(account: &VerifiedAccount) -> Value {
    json!({
        "lookup_id": account.lookup.to_string(),
        "bank_code": account.bank_code,
        "bank_name": account.bank_name,
        "account_number_masked": account.account_number_masked,
        "account_name": account.account_name,
        "verification_status": "verified",
    })
}

fn institution_json(item: &Institution) -> Value {
    json!({"code": item.code, "name": item.name})
}

/// Exactly one of the two amount fields, as a string.
fn one_amount<'a>(
    fields: &'a Map<String, Value>,
    source: &str,
    destination: &str,
) -> Option<(&'a str, bool)> {
    match (fields.get(source), fields.get(destination)) {
        (Some(Value::String(amount)), None) => Some((amount, false)),
        (None, Some(Value::String(amount))) => Some((amount, true)),
        _ => None,
    }
}

fn text<'a>(fields: &'a Map<String, Value>, name: &str) -> Option<&'a str> {
    fields.get(name).and_then(Value::as_str)
}

fn optional_fixed(fields: &Map<String, Value>, name: &str, expected: &str) -> bool {
    match fields.get(name) {
        None => true,
        Some(Value::String(value)) => value == expected,
        Some(_) => false,
    }
}

async fn quote(api: &PaymentApi, customer: Uuid, session: &str, input: QuoteInput<'_>) -> Response {
    match api.service.quote(customer, session, &input).await {
        Ok(Pending::Ready((_, quote))) => {
            json_response(StatusCode::CREATED, json!({"data": quote_json(&quote)}))
        }
        Ok(Pending::Waiting) => waiting(),
        Err(problem) => failure(problem),
    }
}

/// `POST /api/v1/fx/quotes`: `source_asset`, `destination_asset`,
/// `network`, and exactly one of `source_amount` / `destination_amount`.
/// Conversions carry no DEYPAY fee.
async fn fx_quote(State(api): Api, customer: AuthenticatedCustomer, req: Request) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(PaymentError::SessionInvalid);
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if !only_fields(
        &fields,
        &[
            "source_asset",
            "destination_asset",
            "network",
            "source_amount",
            "destination_amount",
        ],
    ) {
        return invalid();
    }
    let (Some(asset), Some(to_asset), Some(network), Some((amount, exact_output))) = (
        text(&fields, "source_asset"),
        text(&fields, "destination_asset"),
        text(&fields, "network"),
        one_amount(&fields, "source_amount", "destination_amount"),
    ) else {
        return invalid();
    };
    let input = QuoteInput {
        kind: PaymentKind::Conversion,
        asset,
        network,
        to_asset: Some(to_asset),
        amount,
        exact_output,
        beneficiary: None,
    };
    quote(&api, customer.id(), &session, input).await
}

/// `POST /api/v1/onramp/quotes`: `destination_asset`, `network`, optional
/// `source_currency` (`NGN`), and exactly one of `source_amount` (NGN) /
/// `destination_amount`.
async fn onramp_quote(State(api): Api, customer: AuthenticatedCustomer, req: Request) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(PaymentError::SessionInvalid);
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if !only_fields(
        &fields,
        &[
            "source_currency",
            "destination_asset",
            "network",
            "source_amount",
            "destination_amount",
        ],
    ) || !optional_fixed(&fields, "source_currency", "NGN")
    {
        return invalid();
    }
    let (Some(asset), Some(network), Some((amount, exact_output))) = (
        text(&fields, "destination_asset"),
        text(&fields, "network"),
        one_amount(&fields, "source_amount", "destination_amount"),
    ) else {
        return invalid();
    };
    let input = QuoteInput {
        kind: PaymentKind::Onramp,
        asset,
        network,
        to_asset: None,
        amount,
        exact_output,
        beneficiary: None,
    };
    quote(&api, customer.id(), &session, input).await
}

/// Off-ramp and Pay Anyone quotes: `asset_field`, `network`,
/// `beneficiary_id` (a verified saved bank account), optional
/// `destination_currency` (`NGN`) and exactly one of `source_amount` /
/// `receive_amount`.
async fn bank_side_quote(
    api: &PaymentApi,
    customer: Uuid,
    req: Request,
    kind: PaymentKind,
    asset_field: &str,
) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(PaymentError::SessionInvalid);
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if !only_fields(
        &fields,
        &[
            asset_field,
            "destination_currency",
            "network",
            "beneficiary_id",
            "source_amount",
            "receive_amount",
        ],
    ) || !optional_fixed(&fields, "destination_currency", "NGN")
    {
        return invalid();
    }
    let (Some(asset), Some(network), Some(beneficiary), Some((amount, exact_output))) = (
        text(&fields, asset_field),
        text(&fields, "network"),
        text(&fields, "beneficiary_id").and_then(|id| Uuid::try_parse(id).ok()),
        one_amount(&fields, "source_amount", "receive_amount"),
    ) else {
        return invalid();
    };
    let input = QuoteInput {
        kind,
        asset,
        network,
        to_asset: None,
        amount,
        exact_output,
        beneficiary: Some(beneficiary),
    };
    quote(api, customer, &session, input).await
}

async fn offramp_quote(State(api): Api, customer: AuthenticatedCustomer, req: Request) -> Response {
    bank_side_quote(
        &api,
        customer.id(),
        req,
        PaymentKind::Offramp,
        "source_asset",
    )
    .await
}

async fn bank_quote(State(api): Api, customer: AuthenticatedCustomer, req: Request) -> Response {
    bank_side_quote(
        &api,
        customer.id(),
        req,
        PaymentKind::PayAnyone,
        "funding_asset",
    )
    .await
}

/// Header `Idempotency-Key`; body `quote_id` and, for a debit,
/// `authorization_token`. A repeated identical request returns the original
/// order with `Idempotency-Replayed: true`.
async fn submit(
    api: &PaymentApi,
    customer: Uuid,
    req: Request,
    kind: &str,
    created: StatusCode,
) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(PaymentError::SessionInvalid);
    };
    let mut keys = req.headers().get_all(IDEMPOTENCY_KEY).iter();
    let key = match (keys.next().and_then(|v| v.to_str().ok()), keys.next()) {
        (Some(key), None) => key.to_owned(),
        _ => return invalid(),
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    // An on-ramp debits nothing of the customer's, so it takes no token.
    let debit = kind != "ONRAMP";
    let allowed: &[&str] = if debit {
        &["quote_id", "authorization_token"]
    } else {
        &["quote_id"]
    };
    if !only_fields(&fields, allowed) {
        return invalid();
    }
    let Some(quote) = text(&fields, "quote_id").and_then(|id| Uuid::try_parse(id).ok()) else {
        return invalid();
    };
    let token = text(&fields, "authorization_token");
    if debit && token.is_none() {
        return invalid();
    }
    match api
        .service
        .submit(customer, &session, &key, token, quote)
        .await
    {
        // The confirmed quote decides the order's kind; the route only
        // decides whether a token is required.
        Ok(order) => {
            let mut response = json_response(created, json!({"data": order_json(&order)}));
            if order.replayed {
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

async fn fx_convert(State(api): Api, customer: AuthenticatedCustomer, req: Request) -> Response {
    submit(&api, customer.id(), req, "CONVERSION", StatusCode::ACCEPTED).await
}

async fn onramp_order(State(api): Api, customer: AuthenticatedCustomer, req: Request) -> Response {
    submit(&api, customer.id(), req, "ONRAMP", StatusCode::CREATED).await
}

async fn offramp_submit(
    State(api): Api,
    customer: AuthenticatedCustomer,
    req: Request,
) -> Response {
    submit(&api, customer.id(), req, "OFFRAMP", StatusCode::ACCEPTED).await
}

async fn bank_submit(State(api): Api, customer: AuthenticatedCustomer, req: Request) -> Response {
    submit(&api, customer.id(), req, "PAY_ANYONE", StatusCode::ACCEPTED).await
}

async fn detail(api: &PaymentApi, customer: Uuid, id: &str, kind: &str) -> Response {
    let Ok(id) = Uuid::try_parse(id) else {
        return not_found();
    };
    match api.service.order(customer, id).await {
        Ok(order) if order.kind == kind => {
            json_response(StatusCode::OK, json!({"data": order_json(&order)}))
        }
        Ok(_) => not_found(),
        Err(problem) => failure(problem),
    }
}

async fn fx_detail(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
) -> Response {
    detail(&api, customer.id(), &id, "CONVERSION").await
}

/// An on-ramp with its verification progress (DEC-059): the customer's
/// report, the provider confirmation request, the latest lookup and any
/// issue report. Nothing here is evidence of payment; only `status` is.
async fn onramp_detail(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
) -> Response {
    let Ok(id) = Uuid::try_parse(&id) else {
        return not_found();
    };
    let order = match api.service.order(customer.id(), id).await {
        Ok(order) if order.kind == "ONRAMP" => order,
        Ok(_) => return not_found(),
        Err(problem) => return failure(problem),
    };
    let progress = match api.service.payment_progress(customer.id(), id).await {
        Ok(progress) => progress,
        Err(problem) => return failure(problem),
    };
    let mut data = order_json(&order);
    data["verification"] = progress_json(&progress);
    json_response(StatusCode::OK, json!({"data": data}))
}

fn lower(value: Option<&String>) -> Option<String> {
    value.map(|v| v.to_ascii_lowercase())
}

fn progress_json(progress: &PaymentProgress) -> Value {
    json!({
        "declared_at": progress.declared_at,
        "confirmation_status": lower(progress.confirmation_status.as_ref()),
        "confirmation_provider_status": lower(progress.confirmation_provider_status.as_ref()),
        "confirmation_answered_at": progress.confirmation_answered_at,
        "reason": lower(progress.status_reason.as_ref()),
        "last_checked_at": progress.last_checked_at,
        "delayed": progress.delayed,
        "under_investigation": progress.under_investigation,
        "watch_until": progress.watch_until,
        "issue": progress.issue_reference.as_ref().map(|reference| json!({
            "case_reference": reference,
            "status": lower(progress.issue_status.as_ref()),
            "reported_at": progress.issue_reported_at,
        })),
    })
}

/// `POST /api/v1/onramp/orders/{order_id}/payment-declaration` — "I've made
/// the payment". No body. Idempotent per order: a repeat answers 200 with
/// the first report. It asks the provider to look for the transfer and
/// checks the payment at once; it never credits anything.
async fn declare_payment(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
    headers: HeaderMap,
) -> Response {
    let Some(session) = session_digest(&headers) else {
        return failure(PaymentError::SessionInvalid);
    };
    let Ok(id) = Uuid::try_parse(&id) else {
        return not_found();
    };
    match api
        .service
        .declare_payment(customer.id(), &session, id)
        .await
    {
        Ok(declaration) => json_response(
            if declaration.replayed {
                StatusCode::OK
            } else {
                StatusCode::ACCEPTED
            },
            json!({"data": {
                "order_id": id.to_string(),
                "declared_at": declaration.declared_at,
                "confirmation_status": declaration.confirmation_status.to_ascii_lowercase(),
                "replayed": declaration.replayed,
            }}),
        ),
        Err(problem) => failure(problem),
    }
}

/// `POST /api/v1/onramp/orders/{order_id}/issues` with an `Idempotency-Key`:
/// a transfer the customer made but DEYPAY has not recognised, opened as a
/// support case linked to the payment. Never banking passwords, card
/// details, PINs or one-time codes: only the fields below are accepted.
async fn report_payment_issue(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
    req: Request,
) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(PaymentError::SessionInvalid);
    };
    let mut keys = req.headers().get_all(IDEMPOTENCY_KEY).iter();
    let key = match (keys.next().and_then(|v| v.to_str().ok()), keys.next()) {
        (Some(key), None) => key.to_owned(),
        _ => return invalid(),
    };
    let Ok(id) = Uuid::try_parse(&id) else {
        return not_found();
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if !only_fields(
        &fields,
        &[
            "transferred_at",
            "originating_bank",
            "amount",
            "bank_reference",
            "nip_session_id",
            "note",
        ],
    ) {
        return invalid();
    }
    let optional = |name: &str| match fields.get(name) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) if value.trim().is_empty() => Ok(None),
        Some(Value::String(value)) => Ok(Some(value.as_str())),
        Some(_) => Err(()),
    };
    let (Some(transferred_at), Some(bank), Some(amount)) = (
        text(&fields, "transferred_at"),
        text(&fields, "originating_bank"),
        text(&fields, "amount"),
    ) else {
        return invalid();
    };
    let (Ok(bank_reference), Ok(nip_session_id), Ok(note)) = (
        optional("bank_reference"),
        optional("nip_session_id"),
        optional("note"),
    ) else {
        return invalid();
    };
    let input = PaymentIssueInput {
        transferred_at,
        originating_bank: bank,
        amount,
        bank_reference,
        nip_session_id,
        note,
    };
    match api
        .service
        .report_payment_issue(customer.id(), &session, id, &key, &input)
        .await
    {
        Ok(report) => json_response(
            if report.replayed {
                StatusCode::OK
            } else {
                StatusCode::CREATED
            },
            json!({"data": {
                "id": report.id.to_string(),
                "order_id": id.to_string(),
                "case_reference": report.case_reference,
                "status": report.case_status.to_ascii_lowercase(),
                "reported_at": report.reported_at,
                "replayed": report.replayed,
            }}),
        ),
        Err(problem) => failure(problem),
    }
}

fn notice_json(notice: &ServiceNotice) -> Value {
    json!({
        "id": notice.id.to_string(),
        "scope": notice.scope.to_ascii_lowercase(),
        "provider": notice.provider.as_ref().map(|p| p.to_ascii_lowercase()),
        "severity": notice.severity.to_ascii_lowercase(),
        "title": notice.title,
        "message": notice.message,
        "published_at": notice.published_at,
    })
}

/// `GET /api/v1/service-notices`: operators' notices in force (DEC-059).
async fn service_notices(State(api): Api, _customer: AuthenticatedCustomer) -> Response {
    match api.service.service_notices().await {
        Ok(notices) => {
            let data: Vec<Value> = notices.iter().map(notice_json).collect();
            json_response(StatusCode::OK, json!({"data": data}))
        }
        Err(problem) => failure(problem),
    }
}

async fn offramp_detail(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
) -> Response {
    detail(&api, customer.id(), &id, "OFFRAMP").await
}

async fn bank_detail(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
) -> Response {
    detail(&api, customer.id(), &id, "PAY_ANYONE").await
}

/// `GET /api/v1/banks?country=NG` (the only supported country; the query may
/// be omitted).
async fn banks(
    State(api): Api,
    customer: AuthenticatedCustomer,
    RawQuery(query): RawQuery,
) -> Response {
    if !matches!(query.as_deref(), None | Some("") | Some("country=NG")) {
        return invalid();
    }
    match api.service.institutions(customer.id()).await {
        Ok(items) if items.is_empty() => waiting(),
        Ok(items) => {
            let data: Vec<Value> = items.iter().map(institution_json).collect();
            json_response(StatusCode::OK, json!({"data": data}))
        }
        Err(problem) => failure(problem),
    }
}

/// `POST /api/v1/banks/resolve-account`: `bank_code` and a 10-digit
/// `account_number`. Rate-limited per customer in the database; the answer
/// carries the masked number and the provider-verified holder name only.
async fn resolve_account(
    State(api): Api,
    customer: AuthenticatedCustomer,
    req: Request,
) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(PaymentError::SessionInvalid);
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if !only_fields(&fields, &["bank_code", "account_number"]) {
        return invalid();
    }
    let (Some(bank_code), Some(account_number)) =
        (text(&fields, "bank_code"), text(&fields, "account_number"))
    else {
        return invalid();
    };
    match api
        .service
        .resolve_account(customer.id(), &session, bank_code, account_number)
        .await
    {
        Ok(Pending::Ready(account)) => {
            json_response(StatusCode::OK, json!({"data": account_json(&account)}))
        }
        Ok(Pending::Waiting) => waiting(),
        Err(problem) => failure(problem),
    }
}

async fn list_beneficiaries(State(api): Api, customer: AuthenticatedCustomer) -> Response {
    match api.service.beneficiaries(customer.id()).await {
        Ok(items) => {
            let data: Vec<Value> = items.iter().map(beneficiary_json).collect();
            json_response(StatusCode::OK, json!({"data": data}))
        }
        Err(problem) => failure(problem),
    }
}

/// `POST /api/v1/beneficiaries`: `type` (`bank`), `lookup_id` (a verified
/// account from `/api/v1/banks/resolve-account` in this session), optional
/// `holder_type` (`individual` or `business`), `display_label` and `save`
/// (default true; false verifies the account for one payment without adding
/// it to the saved accounts, enforced by the database).
async fn create_beneficiary(
    State(api): Api,
    customer: AuthenticatedCustomer,
    req: Request,
) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(PaymentError::SessionInvalid);
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if !only_fields(
        &fields,
        &["type", "lookup_id", "holder_type", "display_label", "save"],
    ) || text(&fields, "type") != Some("bank")
    {
        return invalid();
    }
    let Some(lookup) = text(&fields, "lookup_id").and_then(|id| Uuid::try_parse(id).ok()) else {
        return invalid();
    };
    let holder_type = match fields.get("holder_type") {
        None => "INDIVIDUAL",
        Some(Value::String(kind)) if kind == "individual" => "INDIVIDUAL",
        Some(Value::String(kind)) if kind == "business" => "BUSINESS",
        Some(_) => return invalid(),
    };
    let label = match fields.get("display_label") {
        None | Some(Value::Null) => None,
        Some(Value::String(label)) => Some(label.as_str()),
        Some(_) => return invalid(),
    };
    let save = match fields.get("save") {
        None => true,
        Some(Value::Bool(save)) => *save,
        Some(_) => return invalid(),
    };
    match api
        .service
        .create_beneficiary(customer.id(), &session, lookup, label, holder_type, save)
        .await
    {
        Ok(item) => json_response(
            StatusCode::CREATED,
            json!({"data": beneficiary_json(&item)}),
        ),
        Err(problem) => failure(problem),
    }
}

async fn beneficiary_detail(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
) -> Response {
    let Ok(id) = Uuid::try_parse(&id) else {
        return failure(PaymentError::NotFound);
    };
    match api.service.beneficiary(customer.id(), id).await {
        Ok(item) => json_response(StatusCode::OK, json!({"data": beneficiary_json(&item)})),
        Err(problem) => failure(problem),
    }
}

/// `PATCH`: exactly `display_label` (a string, or null to clear it).
async fn rename_beneficiary(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
    req: Request,
) -> Response {
    let Some(session) = session_digest(req.headers()) else {
        return failure(PaymentError::SessionInvalid);
    };
    let Ok(id) = Uuid::try_parse(&id) else {
        return failure(PaymentError::NotFound);
    };
    let Some(fields) = json_object(req).await else {
        return invalid();
    };
    if fields.len() != 1 {
        return invalid();
    }
    let label = match fields.get("display_label") {
        Some(Value::Null) => None,
        Some(Value::String(label)) => Some(label.as_str()),
        _ => return invalid(),
    };
    match api
        .service
        .update_beneficiary(customer.id(), &session, id, label, false)
        .await
    {
        Ok(Some(item)) => json_response(StatusCode::OK, json!({"data": beneficiary_json(&item)})),
        Ok(None) => failure(PaymentError::NotFound),
        Err(problem) => failure(problem),
    }
}

async fn remove_beneficiary(
    State(api): Api,
    customer: AuthenticatedCustomer,
    Path(id): Path<String>,
    headers: HeaderMap,
) -> Response {
    let Some(session) = session_digest(&headers) else {
        return failure(PaymentError::SessionInvalid);
    };
    let Ok(id) = Uuid::try_parse(&id) else {
        return failure(PaymentError::NotFound);
    };
    match api
        .service
        .update_beneficiary(customer.id(), &session, id, None, true)
        .await
    {
        Ok(_) => StatusCode::NO_CONTENT.into_response(),
        Err(problem) => failure(problem),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fields(value: Value) -> Map<String, Value> {
        value.as_object().cloned().unwrap()
    }

    #[test]
    fn exactly_one_amount_is_accepted() {
        let both = fields(json!({"source_amount": "1", "receive_amount": "2"}));
        assert_eq!(one_amount(&both, "source_amount", "receive_amount"), None);
        let none = fields(json!({}));
        assert_eq!(one_amount(&none, "source_amount", "receive_amount"), None);
        let number = fields(json!({"source_amount": 1}));
        assert_eq!(one_amount(&number, "source_amount", "receive_amount"), None);
        let receive = fields(json!({"receive_amount": "30000.00"}));
        assert_eq!(
            one_amount(&receive, "source_amount", "receive_amount"),
            Some(("30000.00", true))
        );
    }

    #[test]
    fn fiat_currency_is_ngn_only() {
        assert!(optional_fixed(&fields(json!({})), "source_currency", "NGN"));
        assert!(optional_fixed(
            &fields(json!({"source_currency": "NGN"})),
            "source_currency",
            "NGN"
        ));
        assert!(!optional_fixed(
            &fields(json!({"source_currency": "USD"})),
            "source_currency",
            "NGN"
        ));
    }

    #[test]
    fn every_route_closes_without_authentication() {
        assert_eq!(PATHS.len(), 19);
        let unique: std::collections::BTreeSet<_> = PATHS.iter().collect();
        assert_eq!(unique.len(), PATHS.len());
    }
}

#[cfg(test)]
mod time_tests {
    use super::rfc3339;

    #[test]
    fn formats_utc_instants() {
        assert_eq!(rfc3339(0, 0), "1970-01-01T00:00:00.000Z");
        assert_eq!(rfc3339(951_782_400, 5), "2000-02-29T00:00:00.005Z");
        assert_eq!(rfc3339(1_797_379_199, 999), "2026-12-15T23:59:59.999Z");
    }
}
