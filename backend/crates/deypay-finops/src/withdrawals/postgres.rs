//! PostgreSQL withdrawal adapters and worker lanes (IMP-P10-001–012).
//!
//! Each call runs one function from migration
//! `202612040002_stablecoin_withdrawals.sql` in its own transaction, as the
//! pool's login:
//! - [`PgWithdrawals`]: the customer API (`deypay_app`), always for the
//!   authenticated customer and the digest of that customer's session.
//! - [`PgWithdrawalExecution`]: the withdrawal executor
//!   (`deypay_withdrawal_executor`), which talks to the provider.
//! - [`PgWithdrawalVerification`]: the chain verifier
//!   (`deypay_withdrawal_verifier`), which records chain evidence and settles.
//!
//! [`WithdrawalWorker`] and [`ChainWorker`] are the worker lanes; each needs
//! its own login and explicit enablement.
use crate::deposits::discovery::{DepositDiscovery, DiscoverySettings};
use crate::deposits::postgres::{PgDepositDiscovery, PgDepositEvidence};
use crate::deposits::service::{ChainEvidence, DepositVerifier};
use crate::payments::postgres::{PgPaymentExecution, PgRevenueVerification};
use crate::payments::service::{PaymentExecutor, RevenueVerifier};
use crate::settlement::chain_rpc::ChainRpc;
use crate::withdrawals::service::*;
use deypay_providers::onswitch::{OnSwitch, OnSwitchConfig};
use deypay_shared::config::Environment;
use deypay_shared::types::money::format_decimal;
use serde_json::{Value, json};
use sqlx::{PgPool, Row, postgres::PgRow};
use uuid::Uuid;
use zeroize::Zeroizing;

const MAX_ATTEMPTS: usize = 3;

/// A fresh single-use confirmation token: 32 bytes from the operating
/// system's secure random source, as 64 lowercase hex characters. Only its
/// SHA-256 digest is stored.
pub fn generate_proof_token() -> Result<String, WithdrawalError> {
    let mut bytes = Zeroizing::new([0_u8; 32]);
    getrandom::getrandom(bytes.as_mut()).map_err(|_| WithdrawalError::Unavailable)?;
    Ok(hex::encode(bytes.as_ref()))
}

enum Arg {
    Text(Option<String>),
    Id(Option<Uuid>),
    Int(i32),
    BigInt(i64),
    Bytes(Vec<u8>),
    Texts(Vec<String>),
    OptTexts(Option<Vec<String>>),
    Json(Value),
    Bool(bool),
}

/// The customer-facing meaning of a withdrawal routine's SQLSTATE.
pub fn withdrawal_error(error: &sqlx::Error) -> WithdrawalError {
    map_error(error)
}

fn map_error(error: &sqlx::Error) -> WithdrawalError {
    let sqlx::Error::Database(db) = error else {
        return WithdrawalError::Unavailable;
    };
    match db.code().as_deref() {
        Some("WD001" | "22P02" | "23514") => WithdrawalError::InvalidRequest,
        Some("WD002") => WithdrawalError::InvalidAmount,
        Some("WD003") => WithdrawalError::UnsupportedRoute,
        Some("WD004" | "WA010") => WithdrawalError::InvalidRecipient,
        Some("WD005") => WithdrawalError::InternalRecipient,
        Some("WD006" | "LE010" | "LE015") => WithdrawalError::NotEnabled,
        Some("WD007") => WithdrawalError::KycRequired,
        Some("WD008" | "LE009" | "LE003") => WithdrawalError::Restricted,
        Some("WD009") => WithdrawalError::AuthorizationInvalid,
        Some("WD010") => WithdrawalError::IdempotencyConflict,
        Some("WD011") => WithdrawalError::FeesNotConfigured,
        Some("WD012") => WithdrawalError::NetworkFeeUnavailable,
        Some("WD013") => WithdrawalError::LimitsNotConfigured,
        Some("WD014" | "LE014") => WithdrawalError::LimitExceeded,
        Some("WD016" | "LE002") => WithdrawalError::InsufficientFunds,
        // PR004/PR005: the quote no longer matches, or was replaced for, its
        // payment request; the payer must quote again.
        Some("WD017" | "PR004" | "PR005") => WithdrawalError::QuoteExpired,
        Some("PR001") => WithdrawalError::PaymentRequestClosed,
        Some("PR002") => WithdrawalError::PaymentRequestInProgress,
        Some("WD018") => WithdrawalError::BelowMinimum,
        Some("WD019") => WithdrawalError::NotCancellable,
        Some("WD020") => WithdrawalError::NotFound,
        Some("WD021") => WithdrawalError::NoCustodialWallet,
        Some("WD022") => WithdrawalError::InsufficientCustody,
        Some("WD023") => WithdrawalError::BalancesSyncing,
        Some("WD024") => WithdrawalError::CustodyReview,
        Some("WD026") => WithdrawalError::RecipientUnavailable,
        Some("WD027") => WithdrawalError::SelfTransfer,
        Some("TR015") => WithdrawalError::SessionInvalid,
        Some("55P03" | "40P01" | "40001" | "23505") => WithdrawalError::Busy,
        _ => WithdrawalError::Unavailable,
    }
}

fn retryable(error: &sqlx::Error) -> bool {
    matches!(error, sqlx::Error::Database(db)
        if matches!(db.code().as_deref(), Some("40P01" | "40001")))
}

fn corrupt(error: sqlx::Error) -> WithdrawalError {
    tracing::error!(event = "withdrawal_decode_failure", error = %error, "Withdrawal result could not be decoded");
    WithdrawalError::Corrupt
}

#[derive(Clone)]
struct Calls(PgPool);

impl Calls {
    async fn call(&self, sql: &str, args: Vec<Arg>) -> Result<Vec<PgRow>, WithdrawalError> {
        let mut attempt = 0;
        loop {
            attempt += 1;
            match self.try_call(sql, &args).await {
                Ok(rows) => return Ok(rows),
                Err(error) if retryable(&error) && attempt < MAX_ATTEMPTS => continue,
                Err(error) => {
                    let mapped = map_error(&error);
                    // Only the SQLSTATE: database messages can echo the values involved.
                    let code = error
                        .as_database_error()
                        .and_then(|db| db.code())
                        .map(|c| c.into_owned());
                    if matches!(mapped, WithdrawalError::Unavailable | WithdrawalError::Busy) {
                        tracing::warn!(event = "withdrawal_database_failure", sqlstate = ?code, "Withdrawal call failed");
                    }
                    return Err(mapped);
                }
            }
        }
    }

    async fn try_call(&self, sql: &str, args: &[Arg]) -> Result<Vec<PgRow>, sqlx::Error> {
        let mut tx = self.0.begin().await?;
        let mut query = sqlx::query(sql);
        for arg in args {
            query = match arg {
                Arg::Text(value) => query.bind(value.clone()),
                Arg::Id(value) => query.bind(*value),
                Arg::Int(value) => query.bind(*value),
                Arg::BigInt(value) => query.bind(*value),
                Arg::Bytes(value) => query.bind(value.clone()),
                Arg::Texts(value) => query.bind(value.clone()),
                Arg::OptTexts(value) => query.bind(value.clone()),
                Arg::Json(value) => query.bind(value.clone()),
                Arg::Bool(value) => query.bind(*value),
            };
        }
        let rows = query.fetch_all(&mut *tx).await?;
        tx.commit().await?;
        Ok(rows)
    }

    async fn one(&self, sql: &str, args: Vec<Arg>) -> Result<PgRow, WithdrawalError> {
        self.call(sql, args)
            .await?
            .into_iter()
            .next()
            .ok_or(WithdrawalError::Corrupt)
    }
}

fn text(row: &PgRow, column: &str) -> Result<String, WithdrawalError> {
    row.try_get(column).map_err(corrupt)
}

fn optional(row: &PgRow, column: &str) -> Result<Option<String>, WithdrawalError> {
    row.try_get(column).map_err(corrupt)
}

fn units(row: &PgRow, column: &str) -> Result<MinorUnits, WithdrawalError> {
    text(row, column)?
        .parse::<MinorUnits>()
        .map_err(|_| WithdrawalError::Corrupt)
}

/// The naira leg of a payment row: all three columns or none.
fn fiat_leg(row: &PgRow) -> Result<Option<FiatLeg>, WithdrawalError> {
    let currency: Option<String> = optional(row, "fiat_currency")?;
    let digits: Option<i16> = row.try_get("fiat_precision").map_err(corrupt)?;
    let amount: Option<String> = optional(row, "fiat_amount_minor")?;
    match (currency, digits, amount) {
        (None, None, None) => Ok(None),
        (Some(currency), Some(digits), Some(amount)) => {
            let precision = u8::try_from(digits)
                .ok()
                .and_then(Precision::new)
                .ok_or(WithdrawalError::Corrupt)?;
            let units = amount
                .parse::<MinorUnits>()
                .map_err(|_| WithdrawalError::Corrupt)?;
            Ok(Some(FiatLeg {
                currency,
                amount: format_decimal(units, precision),
            }))
        }
        _ => Err(WithdrawalError::Corrupt),
    }
}

fn precision(row: &PgRow) -> Result<Precision, WithdrawalError> {
    let value: i16 = row.try_get("accounting_precision").map_err(corrupt)?;
    u8::try_from(value)
        .ok()
        .and_then(Precision::new)
        .ok_or(WithdrawalError::Corrupt)
}

fn family(row: &PgRow) -> Result<ChainFamily, WithdrawalError> {
    ChainFamily::parse(&text(row, "chain_family")?).ok_or(WithdrawalError::Corrupt)
}

const VIEW_COLUMNS: &str = "withdrawal_id, reference, status, stage, asset, accounting_precision, network_code, \
    network_name, chain_family, recipient, amount_minor, network_fee_minor, service_fee_minor, total_minor, \
    transaction_hash, explorer_url, failure_code, cancellable, created_at, submitted_at, completed_at, updated_at, \
    kind, counterparty_username";

fn withdrawal(row: &PgRow) -> Result<Withdrawal, WithdrawalError> {
    Ok(Withdrawal {
        id: row.try_get("withdrawal_id").map_err(corrupt)?,
        reference: text(row, "reference")?,
        status: text(row, "status")?,
        stage: text(row, "stage")?,
        asset: text(row, "asset")?,
        precision: precision(row)?,
        network: text(row, "network_code")?,
        network_name: text(row, "network_name")?,
        chain_family: family(row)?,
        recipient: text(row, "recipient")?,
        amount: units(row, "amount_minor")?,
        network_fee: units(row, "network_fee_minor")?,
        service_fee: units(row, "service_fee_minor")?,
        total: units(row, "total_minor")?,
        transaction_hash: optional(row, "transaction_hash")?,
        explorer_url: optional(row, "explorer_url")?,
        failure_code: optional(row, "failure_code")?,
        cancellable: row.try_get("cancellable").map_err(corrupt)?,
        created_at: text(row, "created_at")?,
        submitted_at: optional(row, "submitted_at")?,
        completed_at: optional(row, "completed_at")?,
        updated_at: text(row, "updated_at")?,
        kind: text(row, "kind")?,
        counterparty_username: optional(row, "counterparty_username")?,
    })
}

/// A quote from the columns `withdrawals.quote_internal_transfer` returns
/// (also returned by `withdrawals.quote_payment_request`).
pub fn internal_quote_from_row(row: &PgRow) -> Result<Quote, WithdrawalError> {
    quote_row(row, "recipient_username")
}

fn quote_row(row: &PgRow, recipient: &str) -> Result<Quote, WithdrawalError> {
    Ok(Quote {
        id: row.try_get("quote_id").map_err(corrupt)?,
        challenge: row.try_get("challenge_id").map_err(corrupt)?,
        expires_at: text(row, "expires_at")?,
        asset: text(row, "asset")?,
        precision: precision(row)?,
        network: text(row, "network_code")?,
        network_name: text(row, "network_name")?,
        chain_family: family(row)?,
        recipient: text(row, recipient)?,
        amount: units(row, "amount_minor")?,
        network_fee: units(row, "network_fee_minor")?,
        service_fee: units(row, "service_fee_minor")?,
        total: units(row, "total_minor")?,
        receive: units(row, "receive_minor")?,
        available: units(row, "available_minor")?,
        verification_method: text(row, "verification_method")?,
    })
}

/// The customer API's withdrawal store. Runs as the pool's login (`deypay_app`).
#[derive(Clone)]
pub struct PgWithdrawals(Calls);

impl PgWithdrawals {
    pub fn new(pool: PgPool) -> Self {
        Self(Calls(pool))
    }
}

impl WithdrawalStore for PgWithdrawals {
    async fn quote(
        &self,
        customer: Uuid,
        session: &str,
        asset: &str,
        network: &str,
        recipient: &str,
        amount: MinorUnits,
    ) -> Result<Quote, WithdrawalError> {
        let row = self
            .0
            .one(
                "SELECT quote_id, challenge_id, expires_at, asset, accounting_precision, network_code, network_name,
                        chain_family, recipient, amount_minor, network_fee_minor, service_fee_minor, total_minor,
                        receive_minor, available_minor, verification_method
                 FROM withdrawals.quote_withdrawal($1, $2, $3, $4, $5, $6)",
                vec![
                    Arg::Id(Some(customer)),
                    Arg::Text(Some(session.to_owned())),
                    Arg::Text(Some(asset.to_owned())),
                    Arg::Text(Some(network.to_owned())),
                    Arg::Text(Some(recipient.to_owned())),
                    Arg::Text(Some(amount.to_string())),
                ],
            )
            .await?;
        quote_row(&row, "recipient")
    }

    async fn quote_internal(
        &self,
        customer: Uuid,
        session: &str,
        recipient: Uuid,
        asset: &str,
        network: Option<&str>,
        amount: MinorUnits,
    ) -> Result<Quote, WithdrawalError> {
        let row = self
            .0
            .one(
                "SELECT quote_id, challenge_id, expires_at, asset, accounting_precision, network_code, network_name,
                        chain_family, recipient_username, amount_minor, network_fee_minor, service_fee_minor,
                        total_minor, receive_minor, available_minor, verification_method
                 FROM withdrawals.quote_internal_transfer($1, $2, $3, $4, $5, $6)",
                vec![
                    Arg::Id(Some(customer)),
                    Arg::Text(Some(session.to_owned())),
                    Arg::Id(Some(recipient)),
                    Arg::Text(Some(asset.to_owned())),
                    Arg::Text(network.map(str::to_owned)),
                    Arg::Text(Some(amount.to_string())),
                ],
            )
            .await?;
        quote_row(&row, "recipient_username")
    }

    async fn custody_status(&self, customer: Uuid) -> Result<Vec<CustodyStatus>, WithdrawalError> {
        let rows = self
            .0
            .call(
                "SELECT asset, network_code, observed_at, synchronized, under_review
                 FROM withdrawals.custody_status($1)",
                vec![Arg::Id(Some(customer))],
            )
            .await?;
        rows.iter()
            .map(|row| {
                Ok(CustodyStatus {
                    asset: text(row, "asset")?,
                    network: text(row, "network_code")?,
                    observed_at: optional(row, "observed_at")?,
                    synchronized: row.try_get("synchronized").map_err(corrupt)?,
                    under_review: row.try_get("under_review").map_err(corrupt)?,
                })
            })
            .collect()
    }

    async fn confirm(
        &self,
        customer: Uuid,
        session: &str,
        challenge: Uuid,
        proof_digest: &str,
    ) -> Result<String, WithdrawalError> {
        let row = self
            .0
            .one(
                "SELECT withdrawals.confirm_withdrawal($1, $2, $3, $4) AS expires_at",
                vec![
                    Arg::Id(Some(customer)),
                    Arg::Text(Some(session.to_owned())),
                    Arg::Id(Some(challenge)),
                    Arg::Text(Some(proof_digest.to_owned())),
                ],
            )
            .await?;
        text(&row, "expires_at")
    }

    async fn submit(
        &self,
        customer: Uuid,
        session: &str,
        idempotency_key: &str,
        proof_digest: &str,
        quote: Uuid,
    ) -> Result<Accepted, WithdrawalError> {
        let row = self
            .0
            .one(
                &format!(
                    "SELECT replayed, {VIEW_COLUMNS} FROM withdrawals.submit_withdrawal($1, $2, $3, $4, $5)"
                ),
                vec![
                    Arg::Id(Some(customer)),
                    Arg::Text(Some(session.to_owned())),
                    Arg::Text(Some(idempotency_key.to_owned())),
                    Arg::Text(Some(proof_digest.to_owned())),
                    Arg::Id(Some(quote)),
                ],
            )
            .await?;
        Ok(Accepted {
            replayed: row.try_get("replayed").map_err(corrupt)?,
            withdrawal: withdrawal(&row)?,
        })
    }

    async fn cancel(
        &self,
        customer: Uuid,
        session: &str,
        id: Uuid,
    ) -> Result<Withdrawal, WithdrawalError> {
        let row = self
            .0
            .one(
                &format!("SELECT {VIEW_COLUMNS} FROM withdrawals.cancel_withdrawal($1, $2, $3)"),
                vec![
                    Arg::Id(Some(customer)),
                    Arg::Text(Some(session.to_owned())),
                    Arg::Id(Some(id)),
                ],
            )
            .await?;
        withdrawal(&row)
    }

    async fn withdrawals(
        &self,
        customer: Uuid,
        cursor: Option<Uuid>,
        limit: u32,
    ) -> Result<Vec<Withdrawal>, WithdrawalError> {
        let limit = i32::try_from(limit).map_err(|_| WithdrawalError::InvalidRequest)?;
        self.0
            .call(
                &format!("SELECT {VIEW_COLUMNS} FROM withdrawals.customer_withdrawals($1, $2, $3)"),
                vec![Arg::Id(Some(customer)), Arg::Id(cursor), Arg::Int(limit)],
            )
            .await?
            .iter()
            .map(withdrawal)
            .collect()
    }

    async fn withdrawal(
        &self,
        customer: Uuid,
        id: Uuid,
    ) -> Result<Option<Withdrawal>, WithdrawalError> {
        self.0
            .call(
                &format!("SELECT {VIEW_COLUMNS} FROM withdrawals.customer_withdrawal($1, $2)"),
                vec![Arg::Id(Some(customer)), Arg::Id(Some(id))],
            )
            .await?
            .first()
            .map(withdrawal)
            .transpose()
    }

    async fn activity(
        &self,
        customer: Uuid,
        before: Option<(&str, Uuid)>,
        limit: u32,
        filter: &ActivityFilter,
    ) -> Result<Vec<Activity>, WithdrawalError> {
        let limit = i32::try_from(limit).map_err(|_| WithdrawalError::InvalidRequest)?;
        let list = |values: &Vec<String>| (!values.is_empty()).then(|| values.clone());
        let rows = self
            .0
            .call(
                "SELECT activity_id, kind, direction, reference, status, asset, accounting_precision, network_code,
                        amount_minor, fee_minor, counterparty, transaction_hash, occurred_at_text, bank_code,
                        counterparty_name, counterparty_relationship, fiat_currency, fiat_precision,
                        fiat_amount_minor
                 FROM withdrawals.customer_activity_page($1, $2::timestamptz, $3, $4, $5::text[], $6::text[],
                                                         $7::date, $8::date, $9, $10)",
                vec![
                    Arg::Id(Some(customer)),
                    Arg::Text(before.map(|(time, _)| time.to_owned())),
                    Arg::Id(before.map(|(_, id)| id)),
                    Arg::Int(limit),
                    Arg::OptTexts(list(&filter.kinds)),
                    Arg::OptTexts(list(&filter.statuses)),
                    Arg::Text(filter.from.clone()),
                    Arg::Text(filter.to.clone()),
                    Arg::Text(filter.search.clone()),
                    Arg::Text(filter.asset.clone()),
                ],
            )
            .await?;
        rows.iter()
            .map(|row| {
                Ok(Activity {
                    id: row.try_get("activity_id").map_err(corrupt)?,
                    kind: text(row, "kind")?,
                    direction: text(row, "direction")?,
                    reference: text(row, "reference")?,
                    status: text(row, "status")?,
                    asset: text(row, "asset")?,
                    precision: precision(row)?,
                    network: optional(row, "network_code")?,
                    amount: units(row, "amount_minor")?,
                    fee: units(row, "fee_minor")?,
                    counterparty: optional(row, "counterparty")?,
                    transaction_hash: optional(row, "transaction_hash")?,
                    occurred_at: text(row, "occurred_at_text")?,
                    bank_code: optional(row, "bank_code")?,
                    counterparty_name: optional(row, "counterparty_name")?,
                    counterparty_relationship: optional(row, "counterparty_relationship")?,
                    fiat: fiat_leg(row)?,
                })
            })
            .collect()
    }
}

/// The withdrawal executor's store (`deypay_withdrawal_executor`).
#[derive(Clone)]
pub struct PgWithdrawalExecution(Calls);

impl PgWithdrawalExecution {
    pub fn new(pool: PgPool) -> Self {
        Self(Calls(pool))
    }
}

fn amounts_json(entries: &[(String, String)]) -> Value {
    Value::Array(
        entries
            .iter()
            .map(|(id, amount)| json!({"id": id, "amount": amount}))
            .collect(),
    )
}

fn transfer_evidence(observed: Option<&ProviderTransfer>) -> Value {
    observed.map_or(Value::Null, |t| json!({
        "reference": t.reference, "kind": t.kind, "receiver": t.receiver, "asset": t.asset, "amount": t.amount,
        "input": amounts_json(&t.input), "output": amounts_json(&t.output), "fee": amounts_json(&t.fee),
        "input_total": t.input_total, "output_total": t.output_total, "fee_total": t.fee_total,
        "status": t.status, "transaction_hash": t.transaction_hash, "explorer_url": t.explorer_url
    }))
}

impl ExecutionStore for PgWithdrawalExecution {
    async fn work(&self, limit: u32) -> Result<Vec<ExecutionTask>, WithdrawalError> {
        let limit = i32::try_from(limit).map_err(|_| WithdrawalError::InvalidRequest)?;
        let rows = self
            .0
            .call(
                "SELECT withdrawal_id, kind, external_wallet_id, provider_asset_code, chain_family, recipient,
                        withdrawals.funding_codes(withdrawal_id) AS funding_codes,
                        amount_minor, accounting_precision, network_fee_minor, provider_reference,
                        extract(epoch FROM submitted_at)::bigint AS submitted_at
                 FROM withdrawals.executor_work($1)",
                vec![Arg::Int(limit)],
            )
            .await?;
        rows.iter()
            .map(|row| {
                Ok(ExecutionTask {
                    withdrawal: row.try_get("withdrawal_id").map_err(corrupt)?,
                    kind: TaskKind::parse(&text(row, "kind")?).ok_or(WithdrawalError::Corrupt)?,
                    external_wallet: text(row, "external_wallet_id")?,
                    funding_codes: row.try_get("funding_codes").map_err(corrupt)?,
                    asset_code: text(row, "provider_asset_code")?,
                    chain_family: family(row)?,
                    recipient: text(row, "recipient")?,
                    amount: units(row, "amount_minor")?,
                    precision: precision(row)?,
                    network_fee: units(row, "network_fee_minor")?,
                    provider_reference: optional(row, "provider_reference")?,
                    submitted_at: row.try_get("submitted_at").map_err(corrupt)?,
                })
            })
            .collect()
    }

    async fn expire(&self, withdrawal: Uuid) -> Result<(), WithdrawalError> {
        self.0
            .call(
                "SELECT withdrawals.expire_submission($1)",
                vec![Arg::Id(Some(withdrawal))],
            )
            .await?;
        Ok(())
    }

    async fn begin_submission(
        &self,
        withdrawal: Uuid,
        provider_balance: Option<MinorUnits>,
        lease_seconds: u32,
    ) -> Result<SubmissionDecision, WithdrawalError> {
        let lease_seconds =
            i32::try_from(lease_seconds).map_err(|_| WithdrawalError::InvalidRequest)?;
        let row = self
            .0
            .one(
                "SELECT decision, reason, lease FROM withdrawals.begin_submission($1, $2, $3)",
                vec![
                    Arg::Id(Some(withdrawal)),
                    Arg::Text(provider_balance.map(|units| units.to_string())),
                    Arg::Int(lease_seconds),
                ],
            )
            .await?;
        let reason = optional(&row, "reason")?.unwrap_or_default();
        Ok(match text(&row, "decision")?.as_str() {
            "SUBMIT" => SubmissionDecision::Submit {
                lease: row
                    .try_get::<Option<Uuid>, _>("lease")
                    .map_err(corrupt)?
                    .ok_or(WithdrawalError::Corrupt)?,
            },
            "WAIT" => SubmissionDecision::Wait(reason),
            "HOLD" => SubmissionDecision::Hold(reason),
            "DONE" => SubmissionDecision::Done,
            _ => return Err(WithdrawalError::Corrupt),
        })
    }

    async fn record_submission(
        &self,
        withdrawal: Uuid,
        lease: Uuid,
        result: &SubmissionResult,
        observed: Option<&ProviderTransfer>,
        evidence: [u8; 32],
    ) -> Result<String, WithdrawalError> {
        let (kind, reference, status, hash, explorer, code) = match result {
            SubmissionResult::Accepted {
                reference,
                status,
                transaction_hash,
                explorer_url,
            } => (
                "ACCEPTED",
                Some(reference.clone()),
                status.clone(),
                transaction_hash.clone(),
                explorer_url.clone(),
                None,
            ),
            SubmissionResult::Refused { code } => {
                ("REFUSED", None, None, None, None, Some(code.clone()))
            }
            SubmissionResult::Unknown { code } => {
                ("UNKNOWN", None, None, None, None, Some(code.clone()))
            }
        };
        let status = status.filter(|s| {
            !s.is_empty() && s.len() <= 32 && s.bytes().all(|b| b.is_ascii_lowercase() || b == b'_')
        });
        let row = self
            .0
            .one(
                "SELECT withdrawals.record_submission($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) AS outcome",
                vec![
                    Arg::Id(Some(withdrawal)),
                    Arg::Id(Some(lease)),
                    Arg::Text(Some(kind.to_owned())),
                    Arg::Text(reference),
                    Arg::Text(status),
                    Arg::Text(hash),
                    Arg::Text(explorer),
                    Arg::Text(code),
                    Arg::Bytes(evidence.to_vec()),
                    Arg::Json(transfer_evidence(observed)),
                ],
            )
            .await?;
        text(&row, "outcome")
    }

    async fn record_status(
        &self,
        withdrawal: Uuid,
        result: &StatusResult,
        evidence: [u8; 32],
    ) -> Result<String, WithdrawalError> {
        let row = self
            .0
            .one(
                "SELECT withdrawals.record_provider_status($1, $2, $3, $4, $5, $6, $7) AS outcome",
                vec![
                    Arg::Id(Some(withdrawal)),
                    Arg::Text(Some(result.result.to_owned())),
                    Arg::Text(result.provider_status.clone()),
                    Arg::Text(result.transaction_hash.clone()),
                    Arg::Text(result.explorer_url.clone()),
                    Arg::Json(transfer_evidence(result.transfer.as_ref())),
                    Arg::Bytes(evidence.to_vec()),
                ],
            )
            .await?;
        text(&row, "outcome")
    }

    async fn record_reconciliation(
        &self,
        withdrawal: Uuid,
        matches: &[String],
        evidence: [u8; 32],
        complete: bool,
    ) -> Result<String, WithdrawalError> {
        let row = self
            .0
            .one(
                "SELECT withdrawals.record_reconciliation($1, $2, $3, $4) AS outcome",
                vec![
                    Arg::Id(Some(withdrawal)),
                    Arg::Texts(matches.to_vec()),
                    Arg::Bytes(evidence.to_vec()),
                    Arg::Bool(complete),
                ],
            )
            .await?;
        text(&row, "outcome")
    }

    async fn record_work_failure(
        &self,
        withdrawal: Uuid,
        stage: &'static str,
        code: &'static str,
    ) -> Result<String, WithdrawalError> {
        let row = self
            .0
            .one(
                "SELECT withdrawals.record_work_failure($1, $2, $3) AS outcome",
                vec![
                    Arg::Id(Some(withdrawal)),
                    Arg::Text(Some(stage.to_owned())),
                    Arg::Text(Some(code.to_owned())),
                ],
            )
            .await?;
        text(&row, "outcome")
    }

    async fn fee_targets(&self) -> Result<Vec<FeeTarget>, WithdrawalError> {
        let rows = self
            .0
            .call(
                "SELECT asset_network_id, provider_asset_code, external_wallet_id, reference_amount_minor,
                        accounting_precision
                 FROM withdrawals.fee_estimate_targets()",
                vec![],
            )
            .await?;
        rows.iter()
            .map(|row| {
                Ok(FeeTarget {
                    asset_network: row.try_get("asset_network_id").map_err(corrupt)?,
                    asset_code: text(row, "provider_asset_code")?,
                    wallet: optional(row, "external_wallet_id")?,
                    reference_amount: units(row, "reference_amount_minor")?,
                    precision: precision(row)?,
                })
            })
            .collect()
    }

    async fn record_fee_estimate(
        &self,
        asset_network: Uuid,
        fee_usd: &str,
        evidence: [u8; 32],
    ) -> Result<(), WithdrawalError> {
        self.0
            .call(
                "SELECT withdrawals.record_network_fee_estimate($1, $2, $3)",
                vec![
                    Arg::Id(Some(asset_network)),
                    Arg::Text(Some(fee_usd.to_owned())),
                    Arg::Bytes(evidence.to_vec()),
                ],
            )
            .await?;
        Ok(())
    }

    async fn provider_balance_targets(
        &self,
        limit: u32,
    ) -> Result<Vec<(Uuid, String)>, WithdrawalError> {
        let limit = i32::try_from(limit).map_err(|_| WithdrawalError::InvalidRequest)?;
        let rows = self
            .0
            .call(
                "SELECT provider_wallet_id, external_wallet_id FROM withdrawals.provider_balance_targets($1)",
                vec![Arg::Int(limit)],
            )
            .await?;
        wallet_targets(&rows)
    }

    async fn record_provider_balances(
        &self,
        provider_wallet: Uuid,
        entries: &[(String, String)],
        evidence: [u8; 32],
    ) -> Result<u32, WithdrawalError> {
        let entries = Value::Array(
            entries
                .iter()
                .map(|(id, balance)| json!({"id": id, "balance": balance}))
                .collect(),
        );
        let row = self
            .0
            .one(
                "SELECT withdrawals.record_provider_balances($1, $2, $3) AS recorded",
                vec![
                    Arg::Id(Some(provider_wallet)),
                    Arg::Json(entries),
                    Arg::Bytes(evidence.to_vec()),
                ],
            )
            .await?;
        let recorded: i32 = row.try_get("recorded").map_err(corrupt)?;
        u32::try_from(recorded).map_err(|_| WithdrawalError::Corrupt)
    }

    async fn history_targets(&self, limit: u32) -> Result<Vec<HistoryTarget>, WithdrawalError> {
        let limit = i32::try_from(limit).map_err(|_| WithdrawalError::InvalidRequest)?;
        let rows = self
            .0
            .call(
                // A pass in progress resumes; an idle wallet's head page is
                // read at most every 15 minutes.
                "SELECT provider_wallet_id, external_wallet_id, page FROM deposits.history_targets($1, 900)",
                vec![Arg::Int(limit)],
            )
            .await?;
        rows.iter()
            .map(|row| {
                let page: i32 = row.try_get("page").map_err(corrupt)?;
                Ok(HistoryTarget {
                    provider_wallet: row.try_get("provider_wallet_id").map_err(corrupt)?,
                    wallet: text(row, "external_wallet_id")?,
                    page: u32::try_from(page).map_err(|_| WithdrawalError::Corrupt)?,
                })
            })
            .collect()
    }

    async fn record_history_page(
        &self,
        provider_wallet: Uuid,
        page: u32,
        receipts: &[(&str, &str, Option<&str>)],
        has_more: bool,
        evidence: [u8; 32],
    ) -> Result<HistoryProgress, WithdrawalError> {
        let page = i32::try_from(page).map_err(|_| WithdrawalError::InvalidRequest)?;
        let receipts = Value::Array(
            receipts
                .iter()
                .map(|(asset, hash, receiver)| json!({"asset": asset, "hash": hash, "receiver": receiver}))
                .collect(),
        );
        let row = self
            .0
            .one(
                "SELECT deposits.record_history_page($1, $2, $3, $4, $5, 900) AS progress",
                vec![
                    Arg::Id(Some(provider_wallet)),
                    Arg::Int(page),
                    Arg::Json(receipts),
                    Arg::Bool(has_more),
                    Arg::Bytes(evidence.to_vec()),
                ],
            )
            .await?;
        match text(&row, "progress")?.as_str() {
            "CONTINUE" => Ok(HistoryProgress::Continue),
            "COMPLETE" => Ok(HistoryProgress::Complete),
            "STALE" => Ok(HistoryProgress::Stale),
            _ => Err(WithdrawalError::Corrupt),
        }
    }

    async fn record_history_failure(
        &self,
        provider_wallet: Uuid,
        page: u32,
    ) -> Result<(), WithdrawalError> {
        let page = i32::try_from(page).map_err(|_| WithdrawalError::InvalidRequest)?;
        self.0
            .call(
                "SELECT deposits.record_history_failure($1, $2)",
                vec![Arg::Id(Some(provider_wallet)), Arg::Int(page)],
            )
            .await?;
        Ok(())
    }

    async fn record_history_restricted(
        &self,
        provider_wallet: Uuid,
        page: u32,
    ) -> Result<(), WithdrawalError> {
        let page = i32::try_from(page).map_err(|_| WithdrawalError::InvalidRequest)?;
        self.0
            .call(
                "SELECT deposits.record_history_restricted($1, $2)",
                vec![Arg::Id(Some(provider_wallet)), Arg::Int(page)],
            )
            .await?;
        Ok(())
    }
}

fn wallet_targets(rows: &[PgRow]) -> Result<Vec<(Uuid, String)>, WithdrawalError> {
    rows.iter()
        .map(|row| {
            Ok((
                row.try_get("provider_wallet_id").map_err(corrupt)?,
                text(row, "external_wallet_id")?,
            ))
        })
        .collect()
}

/// The chain verifier's store (`deypay_withdrawal_verifier`).
#[derive(Clone)]
pub struct PgWithdrawalVerification(Calls);

impl PgWithdrawalVerification {
    pub fn new(pool: PgPool) -> Self {
        Self(Calls(pool))
    }
}

impl VerificationStore for PgWithdrawalVerification {
    async fn chain_work(&self, limit: u32) -> Result<Vec<ChainTask>, WithdrawalError> {
        let limit = i32::try_from(limit).map_err(|_| WithdrawalError::InvalidRequest)?;
        let rows = self
            .0
            .call(
                "SELECT withdrawal_id, network_code, chain_family, transaction_hash, token_contract, recipient,
                        amount_base_units
                 FROM withdrawals.chain_work($1)",
                vec![Arg::Int(limit)],
            )
            .await?;
        rows.iter()
            .map(|row| {
                Ok(ChainTask {
                    withdrawal: row.try_get("withdrawal_id").map_err(corrupt)?,
                    network: text(row, "network_code")?,
                    chain_family: family(row)?,
                    transaction_hash: text(row, "transaction_hash")?,
                    token_contract: text(row, "token_contract")?,
                    recipient: text(row, "recipient")?,
                    amount_base_units: text(row, "amount_base_units")?,
                })
            })
            .collect()
    }

    async fn record_chain_result(
        &self,
        withdrawal: Uuid,
        verdict: &ChainVerdict,
        evidence: &ChainEvidence,
    ) -> Result<String, WithdrawalError> {
        let (index, block) = match verdict {
            ChainVerdict::Confirmed {
                transfer_index,
                block,
            } => (Some(transfer_index.clone()), Some(block.clone())),
            _ => (None, None),
        };
        let row = self
            .0
            .one(
                "SELECT withdrawals.record_chain_result($1, $2, $3, $4, $5, $6, to_timestamp($7)) AS outcome",
                vec![
                    Arg::Id(Some(withdrawal)),
                    Arg::Text(Some(verdict.as_db().to_owned())),
                    Arg::Text(index),
                    Arg::Text(block),
                    Arg::Text(Some(evidence.evidence_reference.clone())),
                    Arg::Bytes(evidence.sha256.to_vec()),
                    Arg::BigInt(evidence.observed_at),
                ],
            )
            .await?;
        text(&row, "outcome")
    }

    async fn balance_targets(&self, limit: u32) -> Result<Vec<BalanceTarget>, WithdrawalError> {
        let limit = i32::try_from(limit).map_err(|_| WithdrawalError::InvalidRequest)?;
        let rows = self
            .0
            .call(
                "SELECT provider_wallet_id, asset_network_id, network_code, chain_family, address, token_contract
                 FROM withdrawals.custody_balance_targets($1)",
                vec![Arg::Int(limit)],
            )
            .await?;
        rows.iter()
            .map(|row| {
                Ok(BalanceTarget {
                    provider_wallet: row.try_get("provider_wallet_id").map_err(corrupt)?,
                    asset_network: row.try_get("asset_network_id").map_err(corrupt)?,
                    network: text(row, "network_code")?,
                    chain_family: family(row)?,
                    address: text(row, "address")?,
                    token_contract: text(row, "token_contract")?,
                })
            })
            .collect()
    }

    async fn record_balance(
        &self,
        target: &BalanceTarget,
        evidence: &BalanceEvidence,
    ) -> Result<(), WithdrawalError> {
        self.0
            .call(
                "SELECT withdrawals.record_custody_balance($1, $2, $3, $4, $5, $6, to_timestamp($7))",
                vec![
                    Arg::Id(Some(target.provider_wallet)),
                    Arg::Id(Some(target.asset_network)),
                    Arg::Text(Some(evidence.base_units.clone())),
                    Arg::Text(Some(evidence.block_reference.clone())),
                    Arg::Text(Some(evidence.evidence_reference.clone())),
                    Arg::Bytes(evidence.sha256.to_vec()),
                    Arg::BigInt(evidence.observed_at),
                ],
            )
            .await?;
        Ok(())
    }

    async fn record_work_failure(
        &self,
        withdrawal: Uuid,
        code: &'static str,
    ) -> Result<String, WithdrawalError> {
        let row = self
            .0
            .one(
                "SELECT withdrawals.record_work_failure($1, 'CHAIN', $2) AS outcome",
                vec![Arg::Id(Some(withdrawal)), Arg::Text(Some(code.to_owned()))],
            )
            .await?;
        text(&row, "outcome")
    }
}

fn batch(get: &impl Fn(&str) -> Option<String>, name: &'static str) -> Result<u32, &'static str> {
    match get(name) {
        None => Ok(10),
        Some(value) => value
            .parse()
            .ok()
            .filter(|n| (1..=50).contains(n))
            .ok_or(name),
    }
}

/// The withdrawal executor lane. Disabled unless
/// `WITHDRAWAL_EXECUTION_ENABLED=true`; it then needs the OnSwitch settings
/// and a login holding only `deypay_withdrawal_executor`. Enabling it moves
/// nothing by itself: a withdrawal is submitted only when the customer
/// authorized it and every database gate (activation, provider capability,
/// verified asset mapping, freezes, restrictions) allows it.
pub struct WithdrawalWorker {
    executor: WithdrawalExecutor<PgWithdrawalExecution, OnSwitch>,
    /// Batch 2 payments share this lane's login and provider key: quotes,
    /// account checks, initiations, status recovery and the revenue wallet.
    payments: PaymentExecutor<PgPaymentExecution, OnSwitch>,
    /// Customer notifications are projected from the outbox on this lane's
    /// login (Batch 4, `withdrawals.project_notifications`).
    notifications: PgPool,
    batch: u32,
}

impl WithdrawalWorker {
    pub fn from_env(deployment: Environment, pool: PgPool) -> Result<Option<Self>, &'static str> {
        Self::read(deployment, pool, |name| std::env::var(name).ok())
    }

    pub fn read(
        deployment: Environment,
        pool: PgPool,
        get: impl Fn(&str) -> Option<String>,
    ) -> Result<Option<Self>, &'static str> {
        match get("WITHDRAWAL_EXECUTION_ENABLED").as_deref() {
            None | Some("false") => return Ok(None),
            Some("true") => {}
            Some(_) => return Err("Invalid WITHDRAWAL_EXECUTION_ENABLED"),
        }
        let config = OnSwitchConfig::read(deployment, &get)?
            .ok_or("WITHDRAWAL_EXECUTION_ENABLED requires ONSWITCH_ENABLED=true")?;
        // DEC-059: without a callback the provider sends no status webhooks
        // for new payments; lookups stay authoritative, only slower to notice.
        if deployment == Environment::Production && !config.has_payment_callback() {
            tracing::warn!(
                event = "payment_callback_not_configured",
                "ONSWITCH_PAYMENT_CALLBACK_URL is not set; payment status relies on lookups"
            );
        }
        // The lease covers the provider deadline plus time to record the answer.
        let lease = u32::try_from(config.request_timeout().as_secs()).unwrap_or(60) + 30;
        let provider = OnSwitch::new(&config)?;
        Ok(Some(Self {
            notifications: pool.clone(),
            payments: PaymentExecutor::new(
                PgPaymentExecution::new(pool.clone()),
                provider.clone(),
                lease,
            ),
            executor: WithdrawalExecutor::new(PgWithdrawalExecution::new(pool), provider, lease),
            batch: batch(&get, "WITHDRAWAL_EXECUTION_BATCH")?,
        }))
    }

    /// One pass; returns whether anything was done.
    pub async fn tick(&self) -> Result<bool, WithdrawalError> {
        let report = self.executor.run_once(self.batch).await?;
        if report.balances + report.scans > 0 {
            tracing::info!(
                balances = report.balances,
                history_scans = report.scans,
                "Provider balances and history read"
            );
        }
        if report.submitted + report.uncertain + report.held > 0 {
            tracing::info!(
                submitted = report.submitted,
                uncertain = report.uncertain,
                held = report.held,
                "Withdrawals submitted"
            );
        }
        if report.provider_errors > 0 {
            tracing::warn!(
                errors = report.provider_errors,
                "Withdrawal provider calls failed"
            );
        }
        // Customer requests (quotes, bank checks) run on their own lane:
        // see `requests_tick` (DEC-057).
        let payments = self
            .payments
            .run_background(self.batch)
            .await
            .map_err(|_| WithdrawalError::Unavailable)?;
        if payments.initiated + payments.uncertain > 0 {
            tracing::info!(
                initiated = payments.initiated,
                uncertain = payments.uncertain,
                "Payments initiated"
            );
        }
        if payments.provider_errors > 0 {
            tracing::warn!(
                errors = payments.provider_errors,
                "Payment provider calls failed"
            );
        }
        // Notifications are projected on their own lane (`notifications_tick`).
        Ok(report.worked() || payments.worked())
    }

    /// One projection pass over the notification outbox. Its own lane, so a
    /// customer's notification never waits behind provider reads in the
    /// financial tick (DEC-057): delivery is bounded by the worker poll, not
    /// by provider timeouts. A failure is logged; events stay queued.
    pub async fn notifications_tick(&self) -> Result<bool, WithdrawalError> {
        let projected =
            match sqlx::query_scalar::<_, i32>("SELECT withdrawals.project_notifications($1)")
                .bind(i32::try_from(self.batch.clamp(1, 500)).unwrap_or(100))
                .fetch_one(&self.notifications)
                .await
            {
                Ok(count) => count,
                Err(error) => {
                    let code = error
                        .as_database_error()
                        .and_then(|db| db.code())
                        .map(|c| c.into_owned());
                    tracing::warn!(event = "notification_projection_failure", sqlstate = ?code,
                    "Notification projection failed");
                    0
                }
            };
        if projected > 0 {
            tracing::info!(events = projected, "Customer notifications projected");
        }
        Ok(projected > 0)
    }

    /// One pass over customer-facing provider reads only: quotes, the bank
    /// directory and account checks. Run on its own lane so a customer never
    /// waits behind withdrawal, order, history or corporate reads, which keep
    /// their own lane and cannot be starved by it (DEC-057). Both lanes use
    /// clones of one OnSwitch client, so DEC-056's read cooldown is shared.
    pub async fn requests_tick(&self) -> Result<bool, WithdrawalError> {
        let report = self
            .payments
            .answer_requests(self.batch)
            .await
            .map_err(|_| WithdrawalError::Unavailable)?;
        if report.provider_errors > 0 {
            tracing::warn!(
                errors = report.provider_errors,
                "Customer provider reads failed"
            );
        }
        Ok(report.worked())
    }
}

/// The chain observer lane: deposit finality evidence (Phase 9) and
/// withdrawal settlement evidence and custody balances (Phase 10) from the
/// configured RPC sources. Disabled unless `CHAIN_OBSERVER_ENABLED=true`; it
/// then needs at least one source and a login holding exactly
/// `deypay_deposit_observer` and `deypay_withdrawal_verifier`. It holds no
/// provider key.
pub struct ChainWorker {
    deposits: DepositVerifier<PgDepositEvidence, ChainRpc>,
    discovery: Option<DepositDiscovery<PgDepositDiscovery, ChainRpc>>,
    withdrawals: WithdrawalVerifier<PgWithdrawalVerification, ChainRpc>,
    revenue: RevenueVerifier<PgRevenueVerification, ChainRpc>,
    probes: Vec<ChainRpc>,
    sources: Vec<String>,
    batch: u32,
}

impl ChainWorker {
    pub fn from_env(pool: PgPool) -> Result<Option<Self>, &'static str> {
        Self::read(pool, |name| std::env::var(name).ok())
    }

    pub fn read(
        pool: PgPool,
        get: impl Fn(&str) -> Option<String>,
    ) -> Result<Option<Self>, &'static str> {
        match get("CHAIN_OBSERVER_ENABLED").as_deref() {
            None | Some("false") => return Ok(None),
            Some("true") => {}
            Some(_) => return Err("Invalid CHAIN_OBSERVER_ENABLED"),
        }
        let deposit_sources = ChainRpc::from_env(&get)?;
        let withdrawal_sources = ChainRpc::from_env(&get)?;
        let revenue_sources = ChainRpc::from_env(&get)?;
        let probes = ChainRpc::from_env(&get)?;
        let discovery = match discovery_settings(&get)? {
            None => None,
            Some(settings) => Some(DepositDiscovery::new(
                PgDepositDiscovery::new(pool.clone()),
                ChainRpc::from_env(&get)?,
                settings,
            )),
        };
        if deposit_sources.is_empty() {
            return Err("CHAIN_OBSERVER_ENABLED requires POLYGON_RPC_URL or SOLANA_RPC_URL");
        }
        let sources = deposit_sources
            .iter()
            .map(|s| s.network().to_owned())
            .collect();
        Ok(Some(Self {
            // Re-check a seen deposit every 30 s; keep checking credited ones for 2 h (reorgs).
            deposits: DepositVerifier::new(
                PgDepositEvidence::new(pool.clone()),
                deposit_sources,
                30,
                7200,
            ),
            discovery,
            withdrawals: WithdrawalVerifier::new(
                PgWithdrawalVerification::new(pool.clone()),
                withdrawal_sources,
            ),
            revenue: RevenueVerifier::new(PgRevenueVerification::new(pool), revenue_sources),
            probes,
            sources,
            batch: batch(&get, "CHAIN_OBSERVER_BATCH")?,
        }))
    }

    pub fn networks(&self) -> &[String] {
        &self.sources
    }

    /// Every configured node must serve its expected chain (Polygon PoS
    /// mainnet, Solana mainnet-beta) before anything is read from it.
    pub async fn verify_chains(&self) -> Result<(), &'static str> {
        for probe in &self.probes {
            probe.verify_chain().await?;
        }
        Ok(())
    }

    /// One pass over deposits and withdrawals; returns whether anything was recorded.
    pub async fn tick(&self) -> Result<bool, WithdrawalError> {
        // Discovery first, so the transactions it finds are inspected in this pass.
        let discovered = match &self.discovery {
            None => false,
            Some(discovery) => {
                let report = discovery
                    .run_once(self.batch)
                    .await
                    .map_err(|_| WithdrawalError::Unavailable)?;
                if report.failures > 0 {
                    tracing::warn!(
                        event = "deposit_discovery_failure",
                        failures = report.failures,
                        rate_limited = report.rate_limited,
                        "Chain discovery pages were not served; those cursors back off"
                    );
                }
                if report.transactions > 0 {
                    tracing::info!(
                        event = "deposit_discovery",
                        transactions = report.transactions,
                        "Chain discovery found transactions to inspect"
                    );
                }
                report.worked()
            }
        };
        let deposits = self
            .deposits
            .run_once(self.batch)
            .await
            .map_err(|_| WithdrawalError::Unavailable)?;
        let withdrawals = self.withdrawals.run_once(self.batch).await?;
        let revenue = self
            .revenue
            .run_once(self.batch)
            .await
            .map_err(|_| WithdrawalError::Unavailable)?;
        if revenue.collected > 0 {
            tracing::info!(
                collected = revenue.collected,
                "Revenue receipts confirmed on chain"
            );
        }
        if deposits.unanswered + withdrawals.unanswered > 0 {
            tracing::warn!(
                deposits = deposits.unanswered,
                withdrawals = withdrawals.unanswered,
                "Chain sources did not answer"
            );
        }
        if withdrawals.settled > 0 {
            tracing::info!(
                settled = withdrawals.settled,
                "Withdrawals settled on chain evidence"
            );
        }
        Ok(discovered
            || deposits.transfers
                + deposits.absences
                + deposits.recovered
                + withdrawals.verdicts
                + withdrawals.balances
                + revenue.verdicts
                > 0)
    }
}

/// Independent deposit discovery (DEC-061) runs with the chain observer
/// unless `DEPOSIT_DISCOVERY_ENABLED=false`. It only finds transactions for
/// the observer to inspect; it never records an amount or credits.
/// `DEPOSIT_DISCOVERY_INTERVAL_SECONDS` (15–3600, default 60) spaces completed
/// scans of one address, `DEPOSIT_DISCOVERY_LOOKBACK_BLOCKS` (0–1 000 000,
/// default 43 200 ≈ one day of Polygon) bounds a new address's first scan and
/// `DEPOSIT_DISCOVERY_RANGE_BLOCKS` (1–10 000, default 2 000) bounds one
/// `eth_getLogs` request. `DEPOSIT_DISCOVERY_ACCOUNT_REFRESH_SECONDS`
/// (60–86 400, default 900) spaces the safety-net refresh of each Solana
/// owner's token-account list; a first deposit to a new token account is
/// found sooner, by the scan of the owner address itself.
fn discovery_settings(
    get: &impl Fn(&str) -> Option<String>,
) -> Result<Option<DiscoverySettings>, &'static str> {
    match get("DEPOSIT_DISCOVERY_ENABLED").as_deref() {
        None | Some("true") => {}
        Some("false") => return Ok(None),
        Some(_) => return Err("Invalid DEPOSIT_DISCOVERY_ENABLED"),
    }
    let defaults = DiscoverySettings::default();
    let number = |name: &'static str, min: u64, max: u64, default: u64| match get(name) {
        None => Ok(default),
        Some(text) => text
            .parse::<u64>()
            .ok()
            .filter(|value| (min..=max).contains(value))
            .ok_or(name),
    };
    let interval = number(
        "DEPOSIT_DISCOVERY_INTERVAL_SECONDS",
        15,
        3600,
        u64::from(defaults.interval_seconds),
    )
    .map_err(|_| "Invalid DEPOSIT_DISCOVERY_INTERVAL_SECONDS")?;
    Ok(Some(DiscoverySettings {
        interval_seconds: u32::try_from(interval).unwrap_or(defaults.interval_seconds),
        lookback_blocks: number(
            "DEPOSIT_DISCOVERY_LOOKBACK_BLOCKS",
            0,
            1_000_000,
            defaults.lookback_blocks,
        )
        .map_err(|_| "Invalid DEPOSIT_DISCOVERY_LOOKBACK_BLOCKS")?,
        range_blocks: number(
            "DEPOSIT_DISCOVERY_RANGE_BLOCKS",
            1,
            10_000,
            defaults.range_blocks,
        )
        .map_err(|_| "Invalid DEPOSIT_DISCOVERY_RANGE_BLOCKS")?,
        refresh_seconds: u32::try_from(
            number(
                "DEPOSIT_DISCOVERY_ACCOUNT_REFRESH_SECONDS",
                60,
                86_400,
                u64::from(defaults.refresh_seconds),
            )
            .map_err(|_| "Invalid DEPOSIT_DISCOVERY_ACCOUNT_REFRESH_SECONDS")?,
        )
        .unwrap_or(defaults.refresh_seconds),
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn discovery_is_on_with_the_observer_and_bounded() {
        let read = |values: &'static [(&'static str, &'static str)]| {
            discovery_settings(&move |name: &str| {
                values
                    .iter()
                    .find(|(key, _)| *key == name)
                    .map(|(_, value)| (*value).to_owned())
            })
        };
        assert_eq!(read(&[]).unwrap(), Some(DiscoverySettings::default()));
        assert_eq!(
            read(&[("DEPOSIT_DISCOVERY_ENABLED", "false")]).unwrap(),
            None
        );
        assert!(read(&[("DEPOSIT_DISCOVERY_ENABLED", "yes")]).is_err());
        assert!(read(&[("DEPOSIT_DISCOVERY_INTERVAL_SECONDS", "5")]).is_err());
        assert!(read(&[("DEPOSIT_DISCOVERY_RANGE_BLOCKS", "0")]).is_err());
        assert!(read(&[("DEPOSIT_DISCOVERY_LOOKBACK_BLOCKS", "2000000")]).is_err());
        assert!(read(&[("DEPOSIT_DISCOVERY_ACCOUNT_REFRESH_SECONDS", "30")]).is_err());
        assert!(read(&[("DEPOSIT_DISCOVERY_ACCOUNT_REFRESH_SECONDS", "90000")]).is_err());
        let refresh = read(&[("DEPOSIT_DISCOVERY_ACCOUNT_REFRESH_SECONDS", "300")])
            .unwrap()
            .unwrap();
        assert_eq!(refresh.refresh_seconds, 300);
        let custom = read(&[
            ("DEPOSIT_DISCOVERY_INTERVAL_SECONDS", "120"),
            ("DEPOSIT_DISCOVERY_RANGE_BLOCKS", "500"),
        ])
        .unwrap()
        .unwrap();
        assert_eq!((custom.interval_seconds, custom.range_blocks), (120, 500));
    }

    fn pool() -> PgPool {
        sqlx::postgres::PgPoolOptions::new()
            .connect_lazy("postgres://unused@127.0.0.1/unused")
            .unwrap()
    }

    fn lookup<'a>(values: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> Option<String> + 'a {
        move |name| {
            values
                .iter()
                .find(|(key, _)| *key == name)
                .map(|(_, value)| (*value).to_owned())
        }
    }

    #[tokio::test]
    async fn lanes_are_explicitly_enabled_and_fail_closed() {
        assert!(
            WithdrawalWorker::read(Environment::Staging, pool(), lookup(&[]))
                .unwrap()
                .is_none()
        );
        assert!(
            WithdrawalWorker::read(
                Environment::Staging,
                pool(),
                lookup(&[("WITHDRAWAL_EXECUTION_ENABLED", "yes")])
            )
            .is_err()
        );
        // Enabled without the provider is refused.
        assert!(
            WithdrawalWorker::read(
                Environment::Staging,
                pool(),
                lookup(&[("WITHDRAWAL_EXECUTION_ENABLED", "true")])
            )
            .is_err()
        );
        assert!(ChainWorker::read(pool(), lookup(&[])).unwrap().is_none());
        assert!(ChainWorker::read(pool(), lookup(&[("CHAIN_OBSERVER_ENABLED", "true")])).is_err());
        let worker = ChainWorker::read(
            pool(),
            lookup(&[
                ("CHAIN_OBSERVER_ENABLED", "true"),
                ("SOLANA_RPC_URL", "https://rpc.example/key"),
            ]),
        )
        .unwrap()
        .unwrap();
        assert_eq!(worker.networks(), ["solana"]);
        assert!(
            ChainWorker::read(
                pool(),
                lookup(&[
                    ("CHAIN_OBSERVER_ENABLED", "true"),
                    ("SOLANA_RPC_URL", "https://rpc.example"),
                    ("CHAIN_OBSERVER_BATCH", "0")
                ]),
            )
            .is_err()
        );
    }

    #[test]
    fn proof_tokens_are_random_hex() {
        let first = generate_proof_token().unwrap();
        assert_eq!(first.len(), 64);
        assert_ne!(first, generate_proof_token().unwrap());
    }
}
