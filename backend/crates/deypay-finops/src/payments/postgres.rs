//! PostgreSQL payment adapters (Batch 2).
//!
//! Each call runs one function from migration
//! `202612090002_payments_and_conversion.sql` in its own short transaction,
//! as the pool's login; no transaction is ever open during a provider call:
//! - [`PgPayments`]: the customer API (`deypay_app`).
//! - [`PgPaymentExecution`]: the withdrawal executor
//!   (`deypay_withdrawal_executor`), which talks to the provider.
//! - [`PgRevenueVerification`]: the chain verifier
//!   (`deypay_withdrawal_verifier`), which confirms revenue receipts.
use crate::deposits::service::ChainEvidence;
use crate::payments::service::*;
use crate::withdrawals::service::{ChainFamily, ChainVerdict};
use serde_json::Value;
use sqlx::{PgPool, Row, postgres::PgRow};
use uuid::Uuid;

const MAX_ATTEMPTS: usize = 3;

enum Arg {
    Text(Option<String>),
    Id(Option<Uuid>),
    Int(i32),
    Status(Option<i32>),
    Delay(Option<i64>),
    Bytes(Option<Vec<u8>>),
    Texts(Vec<String>),
    Json(Option<Value>),
    Bool(bool),
}

fn retryable(error: &sqlx::Error) -> bool {
    matches!(error, sqlx::Error::Database(db)
        if matches!(db.code().as_deref(), Some("40P01" | "40001")))
}

/// Whole seconds from 1 to 3600, or nothing.
fn retry_after_detail(detail: &str) -> Option<u32> {
    detail
        .parse::<u32>()
        .ok()
        .filter(|seconds| (1..=3600).contains(seconds))
}

/// DEC-058: a provider band in USD, as plain decimal text written by DEYPAY.
/// In millionths of a dollar; None for anything but plain decimal text.
fn usd_detail(db: &(dyn sqlx::error::DatabaseError + 'static)) -> Option<u64> {
    let detail = db
        .try_downcast_ref::<sqlx::postgres::PgDatabaseError>()?
        .detail()?;
    usd_micros(detail)
}

fn usd_micros(text: &str) -> Option<u64> {
    let (whole, fraction) = text.split_once('.').unwrap_or((text, ""));
    let digits = |part: &str| part.bytes().all(|b| b.is_ascii_digit());
    if whole.is_empty()
        || whole.len() > 12
        || fraction.len() > 6
        || fraction.is_empty() == text.contains('.')
        || !digits(whole)
        || !digits(fraction)
    {
        return None;
    }
    let whole: u64 = whole.parse().ok()?;
    let fraction: u64 = format!("{fraction:0<6}").parse().ok()?;
    Some(whole * 1_000_000 + fraction)
}

#[test]
fn provider_bounds_are_read_exactly_in_micro_dollars() {
    assert_eq!(usd_micros("1"), Some(1_000_000));
    assert_eq!(usd_micros("0.2"), Some(200_000));
    assert_eq!(usd_micros("100000"), Some(100_000_000_000));
    for bad in [
        "",
        "1.",
        ".5",
        "1.2345678",
        "-1",
        "1e3",
        "1,000",
        "1234567890123",
    ] {
        assert_eq!(usd_micros(bad), None, "{bad}");
    }
}

fn corrupt(error: sqlx::Error) -> PaymentError {
    tracing::error!(event = "payment_decode_failure", error = %error, "Payment result could not be decoded");
    PaymentError::Corrupt
}

#[derive(Clone)]
struct Calls(PgPool);

impl Calls {
    async fn call(&self, sql: &str, args: Vec<Arg>) -> Result<Vec<PgRow>, PaymentError> {
        let mut attempt = 0;
        loop {
            attempt += 1;
            match self.try_call(sql, &args).await {
                Ok(rows) => return Ok(rows),
                Err(error) if retryable(&error) && attempt < MAX_ATTEMPTS => continue,
                Err(error) => {
                    // Only the SQLSTATE: database messages can echo the values involved.
                    let code = error
                        .as_database_error()
                        .and_then(|db| db.code())
                        .map(|c| c.into_owned());
                    let mapped = match &error {
                        sqlx::Error::Database(db) => {
                            match PaymentError::from_sqlstate(code.as_deref()) {
                                // DEC-057: the provider's Retry-After travels in DETAIL
                                // as whole seconds (written by DEYPAY, never a value
                                // from the request).
                                PaymentError::RateLimited(None) => PaymentError::RateLimited(
                                    db.try_downcast_ref::<sqlx::postgres::PgDatabaseError>()
                                        .and_then(|pg| pg.detail())
                                        .and_then(retry_after_detail),
                                ),
                                PaymentError::BelowProviderMinimum(None) => {
                                    PaymentError::BelowProviderMinimum(usd_detail(db.as_ref()))
                                }
                                PaymentError::AboveProviderMaximum(None) => {
                                    PaymentError::AboveProviderMaximum(usd_detail(db.as_ref()))
                                }
                                mapped => mapped,
                            }
                        }
                        _ => PaymentError::Unavailable,
                    };
                    if matches!(mapped, PaymentError::Unavailable | PaymentError::Busy) {
                        tracing::warn!(event = "payment_database_failure", sqlstate = ?code, "Payment call failed");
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
                Arg::Status(value) => query.bind(*value),
                Arg::Delay(value) => query.bind(*value),
                Arg::Int(value) => query.bind(*value),
                Arg::Bytes(value) => query.bind(value.clone()),
                Arg::Texts(value) => query.bind(value.clone()),
                Arg::Json(value) => query.bind(value.clone()),
                Arg::Bool(value) => query.bind(*value),
            };
        }
        let rows = query.fetch_all(&mut *tx).await?;
        tx.commit().await?;
        Ok(rows)
    }

    async fn one(&self, sql: &str, args: Vec<Arg>) -> Result<PgRow, PaymentError> {
        self.call(sql, args)
            .await?
            .into_iter()
            .next()
            .ok_or(PaymentError::Corrupt)
    }
}

fn get<'r, T: sqlx::Decode<'r, sqlx::Postgres> + sqlx::Type<sqlx::Postgres>>(
    row: &'r PgRow,
    column: &str,
) -> Result<T, PaymentError> {
    row.try_get(column).map_err(corrupt)
}

fn int(value: u32) -> Result<i32, PaymentError> {
    i32::try_from(value).map_err(|_| PaymentError::InvalidRequest)
}

fn text(value: &str) -> Arg {
    Arg::Text(Some(value.to_owned()))
}

/// Minor units at a precision as exact decimal text (None when absent).
fn amount(
    row: &PgRow,
    column: &str,
    precision: Option<i16>,
) -> Result<Option<String>, PaymentError> {
    let minor: Option<String> = get(row, column)?;
    match (minor, precision) {
        (None, _) => Ok(None),
        (Some(minor), Some(precision)) => format_minor(&minor, precision)
            .map(Some)
            .ok_or(PaymentError::Corrupt),
        (Some(_), None) => Err(PaymentError::Corrupt),
    }
}

fn leg(row: &PgRow, side: &str) -> Result<(Leg, Option<i16>), PaymentError> {
    let precision: Option<i16> = get(row, &format!("{side}_precision"))?;
    Ok((
        Leg {
            currency: get(row, &format!("{side}_currency"))?,
            network: get(row, &format!("{side}_network"))?,
            amount: amount(row, &format!("{side}_amount_minor"), precision)?
                .ok_or(PaymentError::Corrupt)?,
        },
        precision,
    ))
}

/// The developer fee is paid in the stablecoin: the destination of an
/// on-ramp, the source of every other payment.
fn fee_precision(kind: &str, source: Option<i16>, destination: Option<i16>) -> Option<i16> {
    if kind == "ONRAMP" {
        destination
    } else {
        source
    }
}

fn quote(row: &PgRow) -> Result<PaymentQuote, PaymentError> {
    let kind: String = get(row, "operation_type")?;
    let (source, source_precision) = leg(row, "source")?;
    let (destination, destination_precision) = leg(row, "destination")?;
    let fee_precision = fee_precision(&kind, source_precision, destination_precision);
    Ok(PaymentQuote {
        id: get(row, "quote_id")?,
        challenge: get(row, "challenge_id")?,
        expires_at: get(row, "expires_at")?,
        source,
        destination,
        exact_output: get(row, "exact_output")?,
        rate: get(row, "rate")?,
        fee_bps: get(row, "developer_fee_bps")?,
        fee: amount(row, "developer_fee_minor", fee_precision)?,
        fee_currency: get(row, "developer_fee_currency")?,
        fee_evidence: get(row, "developer_fee_evidence")?,
        provider_min_usd: get(row, "provider_min_usd")?,
        provider_max_usd: get(row, "provider_max_usd")?,
        settlement_time: get(row, "settlement_time")?,
        provider_fee: amount(row, "provider_fee_minor", fee_precision)?.unwrap_or_default(),
        execution_cost: amount(row, "execution_cost_minor", source_precision)?.unwrap_or_default(),
        total_debit: amount(row, "total_debit_minor", source_precision)?.unwrap_or_default(),
        beneficiary: get(row, "beneficiary_id")?,
        bank_name: get(row, "bank_name")?,
        bank_code: get(row, "bank_code")?,
        account_number_masked: get(row, "account_number_masked")?,
        account_name: get(row, "account_name")?,
        verification_method: get(row, "verification_method")?,
        kind,
    })
}

/// The refund of a funded payment that failed, in the source asset.
fn refund(row: &PgRow, precision: Option<i16>) -> Result<Option<Refund>, PaymentError> {
    let Some(status) = get::<Option<String>>(row, "refund_status")? else {
        return Ok(None);
    };
    Ok(Some(Refund {
        status,
        expected: amount(row, "refund_expected_minor", precision)?,
        credited: amount(row, "refund_credited_minor", precision)?,
    }))
}

const ORDER_COLUMNS: &str = "order_id, reference, operation_type, status, stage, source_currency, source_network, \
    source_precision, source_amount_minor, destination_currency, destination_network, destination_precision, \
    destination_amount_minor, delivered_amount_minor, rate, developer_fee_bps, developer_fee_minor, \
    developer_fee_currency, execution_cost_minor, actual_execution_cost_minor, total_debit_minor, bank_name, \
    account_number_masked, account_name, payment_instructions, instructions_expire_at, transaction_hash, \
    explorer_url, credited, failure_code, created_at, completed_at, updated_at, bank_code, provider_status, \
    settlement_status, refund_status, refund_expected_minor, refund_credited_minor";

fn order(row: &PgRow, replayed: bool) -> Result<PaymentOrder, PaymentError> {
    let kind: String = get(row, "operation_type")?;
    let (source, source_precision) = leg(row, "source")?;
    let (destination, destination_precision) = leg(row, "destination")?;
    let fee_precision = fee_precision(&kind, source_precision, destination_precision);
    Ok(PaymentOrder {
        replayed,
        id: get(row, "order_id")?,
        reference: get(row, "reference")?,
        status: get(row, "status")?,
        stage: get(row, "stage")?,
        source,
        destination,
        delivered: amount(row, "delivered_amount_minor", destination_precision)?,
        rate: get(row, "rate")?,
        fee_bps: get(row, "developer_fee_bps")?,
        fee: amount(row, "developer_fee_minor", fee_precision)?,
        fee_currency: get(row, "developer_fee_currency")?,
        execution_cost: amount(row, "execution_cost_minor", source_precision)?,
        actual_execution_cost: amount(row, "actual_execution_cost_minor", source_precision)?,
        total_debit: amount(row, "total_debit_minor", source_precision)?,
        bank_name: get(row, "bank_name")?,
        bank_code: get(row, "bank_code")?,
        account_number_masked: get(row, "account_number_masked")?,
        account_name: get(row, "account_name")?,
        payment_instructions: get(row, "payment_instructions")?,
        instructions_expire_at: get(row, "instructions_expire_at")?,
        transaction_hash: get(row, "transaction_hash")?,
        explorer_url: get(row, "explorer_url")?,
        credited: get(row, "credited")?,
        failure_code: get(row, "failure_code")?,
        provider_status: get(row, "provider_status")?,
        settlement_status: get(row, "settlement_status")?,
        refund: refund(row, source_precision)?,
        bank_session_id: None,
        created_at: get(row, "created_at")?,
        completed_at: get(row, "completed_at")?,
        updated_at: get(row, "updated_at")?,
        kind,
    })
}

const BENEFICIARY_COLUMNS: &str = "beneficiary_id, relationship, bank_code, bank_name, account_number_masked, \
    account_name, holder_type, display_label, verified_at, verification_current, created_at";

fn beneficiary(row: &PgRow) -> Result<Beneficiary, PaymentError> {
    Ok(Beneficiary {
        id: get(row, "beneficiary_id")?,
        relationship: get(row, "relationship")?,
        bank_code: get(row, "bank_code")?,
        bank_name: get(row, "bank_name")?,
        account_number_masked: get(row, "account_number_masked")?,
        account_name: get(row, "account_name")?,
        holder_type: get(row, "holder_type")?,
        display_label: get(row, "display_label")?,
        verified_at: get(row, "verified_at")?,
        verification_current: get(row, "verification_current")?,
        created_at: get(row, "created_at")?,
        // Only saved accounts are listed; a creation states it explicitly.
        saved: true,
    })
}

/// The customer API (`deypay_app`).
#[derive(Clone)]
pub struct PgPayments(Calls);

impl PgPayments {
    pub fn new(pool: PgPool) -> Self {
        Self(Calls(pool))
    }
}

impl PaymentStore for PgPayments {
    async fn institutions(&self, customer: Uuid) -> Result<Vec<Institution>, PaymentError> {
        let rows = self
            .0
            .call(
                "SELECT code, name FROM withdrawals.list_institutions($1)",
                vec![Arg::Id(Some(customer))],
            )
            .await?;
        rows.iter()
            .map(|row| {
                Ok(Institution {
                    code: get(row, "code")?,
                    name: get(row, "name")?,
                })
            })
            .collect()
    }

    async fn request_lookup(
        &self,
        customer: Uuid,
        session: &str,
        bank_code: &str,
        account_number: &str,
    ) -> Result<Uuid, PaymentError> {
        let row = self
            .0
            .one(
                "SELECT withdrawals.request_account_lookup($1, $2, $3, $4) AS lookup_id",
                vec![
                    Arg::Id(Some(customer)),
                    text(session),
                    text(bank_code),
                    text(account_number),
                ],
            )
            .await?;
        get(&row, "lookup_id")
    }

    async fn lookup_result(
        &self,
        customer: Uuid,
        lookup: Uuid,
    ) -> Result<Pending<VerifiedAccount>, PaymentError> {
        let row = self
            .0
            .one(
                "SELECT state, bank_code, bank_name, account_number_masked, account_name
                 FROM withdrawals.account_lookup_result($1, $2)",
                vec![Arg::Id(Some(customer)), Arg::Id(Some(lookup))],
            )
            .await?;
        let state: String = get(&row, "state")?;
        if state != "VERIFIED" {
            return Ok(Pending::Waiting);
        }
        Ok(Pending::Ready(VerifiedAccount {
            lookup,
            bank_code: get(&row, "bank_code")?,
            bank_name: get(&row, "bank_name")?,
            account_number_masked: get::<Option<String>>(&row, "account_number_masked")?
                .ok_or(PaymentError::Corrupt)?,
            account_name: get::<Option<String>>(&row, "account_name")?
                .ok_or(PaymentError::Corrupt)?,
        }))
    }

    async fn create_beneficiary(
        &self,
        customer: Uuid,
        session: &str,
        lookup: Uuid,
        label: Option<&str>,
        holder_type: &str,
        save: bool,
    ) -> Result<Beneficiary, PaymentError> {
        let row = self
            .0
            .one(
                &format!(
                    "SELECT {BENEFICIARY_COLUMNS}, saved FROM withdrawals.create_beneficiary($1, $2, $3, $4, $5, $6)"
                ),
                vec![
                    Arg::Id(Some(customer)),
                    text(session),
                    Arg::Id(Some(lookup)),
                    Arg::Text(label.map(str::to_owned)),
                    text(holder_type),
                    Arg::Bool(save),
                ],
            )
            .await?;
        Ok(Beneficiary {
            saved: get(&row, "saved")?,
            ..beneficiary(&row)?
        })
    }

    async fn beneficiaries(&self, customer: Uuid) -> Result<Vec<Beneficiary>, PaymentError> {
        let rows = self
            .0
            .call(
                &format!(
                    "SELECT {BENEFICIARY_COLUMNS} FROM withdrawals.customer_beneficiaries($1)"
                ),
                vec![Arg::Id(Some(customer))],
            )
            .await?;
        rows.iter().map(beneficiary).collect()
    }

    async fn update_beneficiary(
        &self,
        customer: Uuid,
        session: &str,
        id: Uuid,
        label: Option<&str>,
        remove: bool,
    ) -> Result<Option<Beneficiary>, PaymentError> {
        let rows = self
            .0
            .call(
                &format!(
                    "SELECT {BENEFICIARY_COLUMNS} FROM withdrawals.update_beneficiary($1, $2, $3, $4, $5)"
                ),
                vec![
                    Arg::Id(Some(customer)),
                    text(session),
                    Arg::Id(Some(id)),
                    Arg::Text(label.map(str::to_owned)),
                    Arg::Bool(remove),
                ],
            )
            .await?;
        rows.first().map(beneficiary).transpose()
    }

    async fn request_quote(
        &self,
        customer: Uuid,
        session: &str,
        input: &QuoteInput<'_>,
    ) -> Result<Uuid, PaymentError> {
        let row = self
            .0
            .one(
                "SELECT withdrawals.request_payment_quote($1, $2, $3, $4, $5, $6, $7, $8, $9) AS request_id",
                vec![
                    Arg::Id(Some(customer)),
                    text(session),
                    text(input.kind.as_db()),
                    text(input.asset),
                    text(input.network),
                    Arg::Text(input.to_asset.map(str::to_owned)),
                    text(input.amount),
                    text(if input.exact_output {
                        "DESTINATION"
                    } else {
                        "SOURCE"
                    }),
                    Arg::Id(input.beneficiary),
                ],
            )
            .await?;
        get(&row, "request_id")
    }

    async fn quote_result(
        &self,
        customer: Uuid,
        session: &str,
        request: Uuid,
    ) -> Result<Pending<PaymentQuote>, PaymentError> {
        let row = self
            .0
            .one(
                "SELECT * FROM withdrawals.payment_quote_result($1, $2, $3)",
                vec![
                    Arg::Id(Some(customer)),
                    text(session),
                    Arg::Id(Some(request)),
                ],
            )
            .await?;
        let state: String = get(&row, "state")?;
        if state != "READY" {
            return Ok(Pending::Waiting);
        }
        quote(&row).map(Pending::Ready)
    }

    async fn submit(
        &self,
        customer: Uuid,
        session: &str,
        idempotency_key: &str,
        proof_digest: Option<&str>,
        quote: Uuid,
    ) -> Result<PaymentOrder, PaymentError> {
        let row = self
            .0
            .one(
                &format!(
                    "SELECT replayed, {ORDER_COLUMNS} FROM withdrawals.submit_payment($1, $2, $3, $4, $5)"
                ),
                vec![
                    Arg::Id(Some(customer)),
                    text(session),
                    text(idempotency_key),
                    Arg::Text(proof_digest.map(str::to_owned)),
                    Arg::Id(Some(quote)),
                ],
            )
            .await?;
        order(&row, get(&row, "replayed")?)
    }

    async fn orders(
        &self,
        customer: Uuid,
        kinds: &[&str],
        cursor: Option<Uuid>,
        limit: u32,
    ) -> Result<Vec<PaymentOrder>, PaymentError> {
        let rows = self
            .0
            .call(
                &format!(
                    "SELECT {ORDER_COLUMNS} FROM withdrawals.customer_payment_orders($1, $2, $3, $4)"
                ),
                vec![
                    Arg::Id(Some(customer)),
                    Arg::Texts(kinds.iter().map(|k| (*k).to_owned()).collect()),
                    Arg::Id(cursor),
                    Arg::Int(int(limit)?),
                ],
            )
            .await?;
        rows.iter().map(|row| order(row, false)).collect()
    }

    async fn order(&self, customer: Uuid, id: Uuid) -> Result<Option<PaymentOrder>, PaymentError> {
        let rows = self
            .0
            .call(
                &format!("SELECT {ORDER_COLUMNS} FROM withdrawals.customer_payment_order($1, $2)"),
                vec![Arg::Id(Some(customer)), Arg::Id(Some(id))],
            )
            .await?;
        let Some(mut found) = rows.first().map(|row| order(row, false)).transpose()? else {
            return Ok(None);
        };
        if matches!(found.kind.as_str(), "OFFRAMP" | "PAY_ANYONE") {
            let row = self
                .0
                .one(
                    "SELECT withdrawals.customer_order_bank_session($1, $2) AS bank_session_id",
                    vec![Arg::Id(Some(customer)), Arg::Id(Some(id))],
                )
                .await?;
            found.bank_session_id = get(&row, "bank_session_id")?;
        }
        Ok(Some(found))
    }

    async fn declare_payment(
        &self,
        customer: Uuid,
        session: &str,
        order: Uuid,
    ) -> Result<PaymentDeclaration, PaymentError> {
        let row = self
            .0
            .one(
                "SELECT replayed, declared_at, confirmation_status FROM withdrawals.declare_payment($1, $2, $3)",
                vec![Arg::Id(Some(customer)), text(session), Arg::Id(Some(order))],
            )
            .await?;
        Ok(PaymentDeclaration {
            replayed: get(&row, "replayed")?,
            declared_at: get(&row, "declared_at")?,
            confirmation_status: get(&row, "confirmation_status")?,
        })
    }

    async fn report_payment_issue(
        &self,
        customer: Uuid,
        session: &str,
        order: Uuid,
        idempotency_key: &str,
        input: &PaymentIssueInput<'_>,
    ) -> Result<PaymentIssueReport, PaymentError> {
        let optional = |value: Option<&str>| {
            Arg::Text(
                value
                    .map(str::trim)
                    .filter(|v| !v.is_empty())
                    .map(str::to_owned),
            )
        };
        let row = self
            .0
            .one(
                "SELECT replayed, report_id, case_reference, case_status, reported_at
                 FROM withdrawals.report_payment_issue($1, $2, $3, $4, $5::timestamptz, $6, $7, $8, $9, $10)",
                vec![
                    Arg::Id(Some(customer)),
                    text(session),
                    Arg::Id(Some(order)),
                    text(idempotency_key),
                    text(input.transferred_at),
                    text(input.originating_bank.trim()),
                    text(input.amount),
                    optional(input.bank_reference),
                    optional(input.nip_session_id),
                    optional(input.note),
                ],
            )
            .await?;
        Ok(PaymentIssueReport {
            replayed: get(&row, "replayed")?,
            id: get(&row, "report_id")?,
            case_reference: get(&row, "case_reference")?,
            case_status: get(&row, "case_status")?,
            reported_at: get(&row, "reported_at")?,
        })
    }

    async fn payment_progress(
        &self,
        customer: Uuid,
        order: Uuid,
    ) -> Result<Option<PaymentProgress>, PaymentError> {
        let rows = self
            .0
            .call(
                "SELECT declared_at, confirmation_status, confirmation_provider_status, confirmation_answered_at,
                        status_reason, last_checked_at, delayed, under_investigation, watch_until,
                        issue_reference, issue_status, issue_reported_at
                 FROM withdrawals.customer_payment_progress($1, $2)",
                vec![Arg::Id(Some(customer)), Arg::Id(Some(order))],
            )
            .await?;
        rows.first()
            .map(|row| {
                let delayed: Option<bool> = get(row, "delayed")?;
                let investigating: Option<bool> = get(row, "under_investigation")?;
                Ok(PaymentProgress {
                    declared_at: get(row, "declared_at")?,
                    confirmation_status: get(row, "confirmation_status")?,
                    confirmation_provider_status: get(row, "confirmation_provider_status")?,
                    confirmation_answered_at: get(row, "confirmation_answered_at")?,
                    status_reason: get(row, "status_reason")?,
                    last_checked_at: get(row, "last_checked_at")?,
                    delayed: delayed.unwrap_or(false),
                    under_investigation: investigating.unwrap_or(false),
                    watch_until: get(row, "watch_until")?,
                    issue_reference: get(row, "issue_reference")?,
                    issue_status: get(row, "issue_status")?,
                    issue_reported_at: get(row, "issue_reported_at")?,
                })
            })
            .transpose()
    }

    async fn service_notices(&self) -> Result<Vec<ServiceNotice>, PaymentError> {
        let rows = self
            .0
            .call(
                "SELECT notice_id, scope, provider_code, severity, title, message, published_at
                 FROM withdrawals.current_service_notices()",
                vec![],
            )
            .await?;
        rows.iter()
            .map(|row| {
                Ok(ServiceNotice {
                    id: get(row, "notice_id")?,
                    scope: get(row, "scope")?,
                    provider: get(row, "provider_code")?,
                    severity: get(row, "severity")?,
                    title: get(row, "title")?,
                    message: get(row, "message")?,
                    published_at: get(row, "published_at")?,
                })
            })
            .collect()
    }
}

/// The withdrawal executor's payment calls (`deypay_withdrawal_executor`).
pub struct PgPaymentExecution(Calls);

impl PgPaymentExecution {
    pub fn new(pool: PgPool) -> Self {
        Self(Calls(pool))
    }
}

impl PaymentWorkStore for PgPaymentExecution {
    async fn provider_requests(
        &self,
        limit: u32,
        lease_seconds: u32,
    ) -> Result<Vec<ProviderRequestTask>, PaymentError> {
        let rows = self
            .0
            .call(
                "SELECT request_id, lease, request_kind, payload FROM withdrawals.provider_request_work($1, $2)",
                vec![Arg::Int(int(limit)?), Arg::Int(int(lease_seconds)?)],
            )
            .await?;
        rows.iter()
            .map(|row| {
                Ok(ProviderRequestTask {
                    id: get(row, "request_id")?,
                    lease: get(row, "lease")?,
                    kind: get(row, "request_kind")?,
                    payload: get(row, "payload")?,
                })
            })
            .collect()
    }

    async fn record_answer(
        &self,
        task: &ProviderRequestTask,
        outcome: &str,
        answer: Option<Value>,
        sha256: Option<[u8; 32]>,
    ) -> Result<String, PaymentError> {
        let row = self
            .0
            .one(
                "SELECT withdrawals.record_provider_answer($1, $2, $3, $4, $5) AS outcome",
                vec![
                    Arg::Id(Some(task.id)),
                    Arg::Id(Some(task.lease)),
                    text(outcome),
                    Arg::Json(answer),
                    Arg::Bytes(sha256.map(|s| s.to_vec())),
                ],
            )
            .await?;
        get(&row, "outcome")
    }

    async fn order_work(
        &self,
        limit: u32,
        lease_seconds: u32,
    ) -> Result<Vec<OrderTask>, PaymentError> {
        let rows = self
            .0
            .call(
                "SELECT order_id, lease, action, instruction FROM withdrawals.payment_order_work($1, $2)",
                vec![Arg::Int(int(limit)?), Arg::Int(int(lease_seconds)?)],
            )
            .await?;
        rows.iter()
            .map(|row| {
                let action: String = get(row, "action")?;
                Ok(OrderTask {
                    order: get(row, "order_id")?,
                    lease: get(row, "lease")?,
                    action: match action.as_str() {
                        "INITIATE" => OrderAction::Initiate,
                        "STATUS" => OrderAction::Status,
                        _ => return Err(PaymentError::Corrupt),
                    },
                    instruction: get(row, "instruction")?,
                })
            })
            .collect()
    }

    async fn record_initiation(
        &self,
        task: &OrderTask,
        result: &Initiation,
    ) -> Result<String, PaymentError> {
        let (answer, sha256) = match result {
            Initiation::Accepted { record, sha256 } => {
                (Some(record.clone()), Some(sha256.to_vec()))
            }
            _ => (None, None),
        };
        let row = self
            .0
            .one(
                "SELECT withdrawals.record_payment_initiation($1, $2, $3, $4, $5) AS outcome",
                vec![
                    Arg::Id(Some(task.order)),
                    Arg::Id(task.lease),
                    text(result.as_db()),
                    Arg::Json(answer),
                    Arg::Bytes(sha256),
                ],
            )
            .await?;
        get(&row, "outcome")
    }

    async fn record_status(
        &self,
        order: Uuid,
        record: Option<Value>,
        sha256: [u8; 32],
    ) -> Result<String, PaymentError> {
        let result = if record.is_some() {
            "FOUND"
        } else {
            "NOT_FOUND"
        };
        let session = record.as_ref().and_then(|record| {
            Some((
                record.get("reference")?.as_str()?.to_owned(),
                record.get("session_id")?.as_str()?.to_owned(),
            ))
        });
        let row = self
            .0
            .one(
                "SELECT withdrawals.record_payment_status($1, $2, $3, $4) AS outcome",
                vec![
                    Arg::Id(Some(order)),
                    text(result),
                    Arg::Json(record),
                    Arg::Bytes(Some(sha256.to_vec())),
                ],
            )
            .await?;
        let outcome = get(&row, "outcome")?;
        // The bank's session reference, from the same provider answer. It
        // never decides the payment's outcome, so a failure here is logged
        // and retried on the next lookup.
        if let Some((reference, session)) = session {
            match self
                .0
                .one(
                    "SELECT withdrawals.record_bank_session($1, $2, $3, $4) AS outcome",
                    vec![
                        Arg::Id(Some(order)),
                        text(&reference),
                        text(&session),
                        Arg::Bytes(Some(sha256.to_vec())),
                    ],
                )
                .await
            {
                Ok(row) if matches!(get::<String>(&row, "outcome").as_deref(), Ok("MISMATCH")) => {
                    tracing::warn!(event = "payment_bank_session_mismatch", order = %order);
                }
                Ok(_) => {}
                Err(_) => {
                    tracing::warn!(event = "payment_bank_session_not_recorded", order = %order);
                }
            }
        }
        Ok(outcome)
    }

    async fn confirmation_work(
        &self,
        limit: u32,
        lease_seconds: u32,
    ) -> Result<Vec<ConfirmationTask>, PaymentError> {
        let rows = self
            .0
            .call(
                "SELECT declaration_id, lease, reference FROM withdrawals.payment_confirmation_work($1, $2)",
                vec![Arg::Int(int(limit)?), Arg::Int(int(lease_seconds)?)],
            )
            .await?;
        rows.iter()
            .map(|row| {
                Ok(ConfirmationTask {
                    declaration: get(row, "declaration_id")?,
                    lease: get(row, "lease")?,
                    reference: get(row, "reference")?,
                })
            })
            .collect()
    }

    async fn record_confirmation(
        &self,
        task: &ConfirmationTask,
        result: &Confirmation,
    ) -> Result<String, PaymentError> {
        let (status, sha256, retry) = match result {
            Confirmation::Acknowledged { status, sha256 } => {
                (Some(status.clone()), Some(sha256.to_vec()), None)
            }
            Confirmation::NotSent { retry_seconds } => (
                None,
                None,
                retry_seconds.map(|seconds| i32::try_from(seconds.min(3600)).unwrap_or(3600)),
            ),
            _ => (None, None, None),
        };
        let row = self
            .0
            .one(
                "SELECT withdrawals.record_payment_confirmation($1, $2, $3, $4, $5, $6) AS outcome",
                vec![
                    Arg::Id(Some(task.declaration)),
                    Arg::Id(Some(task.lease)),
                    text(result.as_db()),
                    Arg::Text(status),
                    Arg::Bytes(sha256),
                    Arg::Status(retry),
                ],
            )
            .await?;
        get(&row, "outcome")
    }

    async fn history_target(&self) -> Result<Option<u32>, PaymentError> {
        let rows = self
            .0
            .call(
                "SELECT page FROM withdrawals.payment_history_target()",
                vec![],
            )
            .await?;
        rows.first()
            .map(|row| {
                let page: i32 = get(row, "page")?;
                u32::try_from(page).map_err(|_| PaymentError::Corrupt)
            })
            .transpose()
    }

    async fn record_history_page(
        &self,
        page: u32,
        references: &[String],
        more: bool,
        sha256: [u8; 32],
    ) -> Result<(), PaymentError> {
        self.0
            .call(
                "SELECT withdrawals.record_payment_history_page($1, $2, $3, $4)",
                vec![
                    Arg::Int(int(page)?),
                    Arg::Texts(references.to_vec()),
                    Arg::Bool(more),
                    Arg::Bytes(Some(sha256.to_vec())),
                ],
            )
            .await?;
        Ok(())
    }

    async fn record_history_failure(&self, page: u32) -> Result<(), PaymentError> {
        self.0
            .call(
                "SELECT withdrawals.record_payment_history_failure($1)",
                vec![Arg::Int(int(page)?)],
            )
            .await?;
        Ok(())
    }

    async fn revenue_wallets(&self) -> Result<Vec<RevenueWalletTask>, PaymentError> {
        let rows = self
            .0
            .call(
                "SELECT revenue_wallet_id, external_wallet_id, verify_due, balance_due, history_due
                 FROM withdrawals.revenue_wallet_work()",
                vec![],
            )
            .await?;
        rows.iter()
            .map(|row| {
                Ok(RevenueWalletTask {
                    id: get(row, "revenue_wallet_id")?,
                    external_wallet: get(row, "external_wallet_id")?,
                    verify_due: get(row, "verify_due")?,
                    balance_due: get(row, "balance_due")?,
                    history_due: get(row, "history_due")?,
                })
            })
            .collect()
    }

    async fn claim_sync(
        &self,
        wallet: Uuid,
        operation: &'static str,
    ) -> Result<Option<RevenueClaim>, PaymentError> {
        let rows = self
            .0
            .call(
                "SELECT * FROM withdrawals.claim_revenue_sync($1,$2)",
                vec![Arg::Id(Some(wallet)), text(operation)],
            )
            .await?;
        rows.first()
            .map(|row| {
                Ok(RevenueClaim {
                    resume_page: u32::try_from(get::<i32>(row, "resume_page")?)
                        .map_err(|_| PaymentError::Corrupt)?,
                    wallet,
                    operation,
                    provider: get(row, "provider")?,
                    token: get(row, "token")?,
                })
            })
            .transpose()
    }

    async fn finish_sync(
        &self,
        claim: &RevenueClaim,
        result: RevenueRead,
    ) -> Result<Option<u32>, PaymentError> {
        let mut data = None;
        let mut digest = None;
        let mut more = false;
        let mut http = None;
        let mut delay = None;
        let code = match result {
            RevenueRead::Failed(error) => {
                http = error.http_status.map(i32::from);
                delay = error.retry_after_seconds.map(i64::from);
                Some(error.code())
            }
            RevenueRead::Page(page) => {
                data = Some(page.data);
                digest = Some(page.digest.to_vec());
                more = page.more;
                None
            }
        };
        let rows = self
            .0
            .call(
                "SELECT * FROM withdrawals.finish_revenue_sync($1,$2,$3,$4,$5,$6,$7,$8,$9)",
                vec![
                    Arg::Id(Some(claim.wallet)),
                    text(claim.operation),
                    Arg::Id(Some(claim.token)),
                    Arg::Json(data),
                    Arg::Bytes(digest),
                    Arg::Text(code.map(str::to_owned)),
                    Arg::Status(http),
                    Arg::Delay(delay),
                    Arg::Bool(more),
                ],
            )
            .await?;
        let Some(row) = rows.first() else {
            return Ok(None);
        };
        if let Some(failure) = get::<Option<String>>(row, "failure")? {
            let failures: i32 = get(row, "failures")?;
            let retry: Option<String> = get(row, "retry_at")?;
            tracing::warn!(
                provider = %claim.provider, operation = claim.operation, classification = %failure,
                http_status = ?http, failures, next_attempt = ?retry, correlation = %claim.token,
                "Corporate wallet read deferred"
            );
            return Ok(None);
        }
        let added: i32 = get(row, "added")?;
        Ok(Some(
            u32::try_from(added).map_err(|_| PaymentError::Corrupt)?,
        ))
    }
}

/// The chain verifier's revenue calls (`deypay_withdrawal_verifier`).
pub struct PgRevenueVerification(Calls);

impl PgRevenueVerification {
    pub fn new(pool: PgPool) -> Self {
        Self(Calls(pool))
    }
}

impl RevenueChainStore for PgRevenueVerification {
    async fn receipt_work(&self, limit: u32) -> Result<Vec<ReceiptTask>, PaymentError> {
        let rows = self
            .0
            .call(
                "SELECT receipt_id, network_code, chain_family, tx_hash, recipient, token_contract,
                        amount_base_units
                 FROM withdrawals.revenue_chain_work($1)",
                vec![Arg::Int(int(limit)?)],
            )
            .await?;
        rows.iter()
            .map(|row| {
                let family: String = get(row, "chain_family")?;
                Ok(ReceiptTask {
                    receipt: get(row, "receipt_id")?,
                    network: get(row, "network_code")?,
                    chain_family: ChainFamily::parse(&family).ok_or(PaymentError::Corrupt)?,
                    transaction_hash: get(row, "tx_hash")?,
                    recipient: get(row, "recipient")?,
                    token_contract: get(row, "token_contract")?,
                    amount_base_units: get(row, "amount_base_units")?,
                })
            })
            .collect()
    }

    async fn record_receipt_result(
        &self,
        receipt: Uuid,
        verdict: &ChainVerdict,
        evidence: &ChainEvidence,
    ) -> Result<String, PaymentError> {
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
                "SELECT withdrawals.record_revenue_chain_result($1, $2, $3, $4, $5, $6) AS outcome",
                vec![
                    Arg::Id(Some(receipt)),
                    text(verdict.as_db()),
                    Arg::Text(index),
                    Arg::Text(block),
                    text(&evidence.evidence_reference),
                    Arg::Bytes(Some(evidence.sha256.to_vec())),
                ],
            )
            .await?;
        get(&row, "outcome")
    }
}

#[cfg(test)]
mod tests {
    use super::retry_after_detail;

    #[test]
    fn only_bounded_whole_seconds_become_retry_after() {
        assert_eq!(retry_after_detail("30"), Some(30));
        assert_eq!(retry_after_detail("3600"), Some(3600));
        for refused in ["", "0", "3601", "-1", "1.5", " 30", "soon"] {
            assert_eq!(retry_after_detail(refused), None, "{refused:?}");
        }
    }
}
