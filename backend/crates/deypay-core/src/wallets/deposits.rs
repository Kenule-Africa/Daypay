//! Customer deposit APIs (API §§19.6–19.7, 38; IMP-P9-008).
//!
//! Mount only through `auth.protect(routes(..))`. Every handler takes the
//! customer from `AuthenticatedCustomer`, and a deposit is read only together
//! with its owner: an unknown, foreign or malformed identifier gets the same
//! 404. Amounts are exact decimal strings at the asset's accounting precision.
//! A pending, held or failed deposit is never part of any balance; balances
//! come only from the ledger through the wallet APIs. Nothing here creates,
//! confirms or credits a deposit, and no customer-supplied transaction hash is
//! accepted as evidence.
use crate::customers::routes::{error, json_response};
use axum::{
    Router,
    extract::{Path, RawQuery, State},
    http::StatusCode,
    response::Response,
    routing::{any, get},
};
use deypay_auth::authorization::browser::AuthenticatedCustomer;
use deypay_finops::deposits::postgres::PgDeposits;
use deypay_finops::deposits::service::{
    ChainFamily, Deposit, DepositError, DepositService, MAX_PAGE,
};
use deypay_shared::database::DatabasePool;
use serde_json::{Value, json};
use std::sync::Arc;
use uuid::Uuid;

const DEPOSITS: &str = "/api/v1/deposits";
const DEPOSIT: &str = "/api/v1/deposits/{deposit_id}";
const DEFAULT_PAGE: u32 = 20;

pub struct DepositApi {
    service: DepositService<PgDeposits>,
}

impl DepositApi {
    /// The pool's login is the restricted API role (`deypay_app`).
    pub fn new(pool: DatabasePool) -> Arc<Self> {
        Arc::new(Self {
            service: DepositService::new(PgDeposits::new(pool)),
        })
    }
}

type Api = State<Arc<DepositApi>>;

pub fn routes(api: Arc<DepositApi>) -> Router {
    Router::new()
        .route(DEPOSITS, get(list))
        .route(DEPOSIT, get(detail))
        .with_state(api)
}

/// Mounted instead of [`routes`] when customer authentication is disabled.
pub fn unavailable() -> Router {
    let closed = any(|| async { unavailable_response() });
    Router::new()
        .route(DEPOSITS, closed.clone())
        .route(DEPOSIT, closed)
}

fn unavailable_response() -> Response {
    error(
        StatusCode::SERVICE_UNAVAILABLE,
        "SERVICE_UNAVAILABLE",
        "Deposits unavailable",
        json!({}),
    )
}

fn not_found() -> Response {
    error(
        StatusCode::NOT_FOUND,
        "TRANSACTION_NOT_FOUND",
        "Deposit not found",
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

fn failure(problem: DepositError) -> Response {
    match problem {
        DepositError::NotFound => not_found(),
        DepositError::InvalidRequest => invalid(),
        DepositError::Unavailable => {
            tracing::warn!(event = "deposit_store_unavailable", "Deposits unavailable");
            unavailable_response()
        }
        DepositError::Conflict | DepositError::NotPermitted | DepositError::Corrupt => {
            tracing::error!(event = "deposit_integrity_failure", problem = ?problem, "Deposit request failed");
            error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "INTERNAL_ERROR",
                "Internal error",
                json!({}),
            )
        }
    }
}

fn family(value: ChainFamily) -> &'static str {
    match value {
        ChainFamily::Evm => "evm",
        ChainFamily::Solana => "solana",
    }
}

fn deposit_json(deposit: &Deposit) -> Value {
    json!({
        "id": deposit.id.to_string(),
        "reference": deposit.reference,
        "type": "deposit",
        "status": deposit.status.public_status(),
        "stage": deposit.status.stage(),
        "asset": deposit.asset,
        "amount": deposit.amount.map(|units| deposit.format(units)),
        "network": deposit.network,
        "network_name": deposit.network_name,
        "chain_family": family(deposit.chain_family),
        "transaction_hash": deposit.transaction_hash,
        "address": deposit.address,
        "memo": deposit.memo,
        "confirmations": deposit.confirmations,
        "required_confirmations": deposit.required_confirmations,
        "detected_at": deposit.detected_at,
        "credited_at": deposit.credited_at,
        "updated_at": deposit.updated_at,
    })
}

/// `limit` (1–100, default 20) and `cursor` (the last `id` of the previous
/// page), each at most once; nothing else.
fn page_query(query: Option<&str>) -> Option<(Option<Uuid>, u32)> {
    let (mut cursor, mut limit) = (None, None);
    for part in query.unwrap_or("").split('&').filter(|p| !p.is_empty()) {
        match part.split_once('=')? {
            ("cursor", value) if cursor.is_none() => cursor = Some(Uuid::try_parse(value).ok()?),
            ("limit", value) if limit.is_none() => {
                let parsed: u32 = value.parse().ok()?;
                if value.starts_with('0') || !(1..=MAX_PAGE).contains(&parsed) {
                    return None;
                }
                limit = Some(parsed);
            }
            _ => return None,
        }
    }
    Some((cursor, limit.unwrap_or(DEFAULT_PAGE)))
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
        Ok(deposits) => {
            let mut next = None;
            if let Some(last) = deposits.last().filter(|_| deposits.len() == limit as usize) {
                match api.service.history(customer.id(), Some(last.id), 1).await {
                    Ok(older) if !older.is_empty() => next = Some(last.id.to_string()),
                    Ok(_) => {}
                    Err(problem) => return failure(problem),
                }
            }
            let data: Vec<Value> = deposits.iter().map(deposit_json).collect();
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
    match api.service.deposit(customer.id(), id).await {
        Ok(deposit) => json_response(StatusCode::OK, json!({"data": deposit_json(&deposit)})),
        Err(problem) => failure(problem),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use deypay_finops::deposits::service::{DepositStatus, MinorUnits, Precision};

    #[test]
    fn pages_take_only_a_bounded_limit_and_a_cursor() {
        let id = "42e0fca0-5942-4ef0-974e-ef84594a35ef";
        assert_eq!(page_query(None), Some((None, 20)));
        assert_eq!(page_query(Some("limit=5")), Some((None, 5)));
        assert_eq!(
            page_query(Some(&format!("cursor={id}&limit=100"))),
            Some((Uuid::try_parse(id).ok(), 100))
        );
        for bad in [
            "limit=0",
            "limit=101",
            "limit=05",
            "limit=-1",
            "limit=5&limit=6",
            "cursor=nope",
            "limit",
            "status=pending",
            "tx_hash=0xabc",
        ] {
            assert_eq!(page_query(Some(bad)), None, "{bad}");
        }
    }

    #[test]
    fn deposits_show_exact_amounts_and_public_states_only() {
        let mut deposit = Deposit {
            id: Uuid::nil(),
            reference: "DP-0123456789ABCDEF".into(),
            status: DepositStatus::Screening,
            asset: "USDC".into(),
            precision: Precision::new(6).unwrap(),
            amount: MinorUnits::new(12_500_000),
            network: "polygon".into(),
            network_name: "Polygon".into(),
            chain_family: ChainFamily::Evm,
            transaction_hash: format!("0x{}", "ab".repeat(32)),
            address: "0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f".into(),
            memo: None,
            confirmations: Some(64),
            required_confirmations: Some(128),
            detected_at: "2026-12-02T10:00:00.000000Z".into(),
            credited_at: None,
            updated_at: "2026-12-02T10:05:00.000000Z".into(),
        };
        let shown = deposit_json(&deposit);
        assert_eq!(shown["amount"], "12.500000");
        assert_eq!(
            (&shown["status"], &shown["stage"]),
            (&json!("pending"), &json!("checking"))
        );
        assert_eq!(shown["chain_family"], "evm");
        deposit.status = DepositStatus::Rejected;
        deposit.amount = None;
        let rejected = deposit_json(&deposit);
        // A screening rejection is reported like any failure, with no reason.
        assert_eq!(
            (&rejected["status"], &rejected["stage"]),
            (&json!("failed"), &json!("failed"))
        );
        assert_eq!(rejected["amount"], Value::Null);
        assert!(rejected.get("review_reason").is_none());
    }
}
