//! PostgreSQL deposit adapters (IMP-P9-002–009).
//!
//! Each call runs one function from migration
//! `202612021001_stablecoin_deposits.sql` in its own transaction, as the
//! pool's login:
//! - [`PgDeposits`]: the customer API (`deypay_app`), always for the
//!   authenticated customer.
//! - [`PgDepositCredits`]: the deposit worker (`deypay_deposit_processor`).
//! - [`PgDepositEvidence`]: a chain-evidence process (`deypay_deposit_observer`).
//!
//! Provider webhooks become deposit observations inside
//! `integrations.process_provider_webhook` (the Phase 8 provider worker); no
//! adapter here receives them.
use crate::deposits::discovery::*;
use crate::deposits::service::*;
use sqlx::{PgPool, Row, postgres::PgRow};
use uuid::Uuid;

/// Attempts for deadlocks and serialization failures.
const MAX_ATTEMPTS: usize = 3;

enum Arg {
    Text(Option<String>),
    Id(Option<Uuid>),
    Int(Option<i32>),
    BigInt(i64),
    Bool(bool),
    Bytes(Vec<u8>),
    Texts(Vec<String>),
}

fn map_error(error: &sqlx::Error) -> DepositError {
    let sqlx::Error::Database(db) = error else {
        return DepositError::Unavailable;
    };
    match db.code().as_deref() {
        Some("DP001" | "22P02" | "23514") => DepositError::InvalidRequest,
        Some("DP002") => DepositError::NotFound,
        Some("DP003" | "DP004" | "55000" | "23505") => DepositError::Conflict,
        Some("42501") => DepositError::NotPermitted,
        _ => DepositError::Unavailable,
    }
}

fn retryable(error: &sqlx::Error) -> bool {
    matches!(error, sqlx::Error::Database(db)
        if matches!(db.code().as_deref(), Some("40P01" | "40001")))
}

fn corrupt(error: sqlx::Error) -> DepositError {
    tracing::error!(event = "deposit_decode_failure", error = %error, "Deposit result could not be decoded");
    DepositError::Corrupt
}

#[derive(Clone)]
struct Calls(PgPool);

impl Calls {
    async fn call(&self, sql: &str, args: Vec<Arg>) -> Result<Vec<PgRow>, DepositError> {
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
                    if matches!(
                        mapped,
                        DepositError::Unavailable | DepositError::NotPermitted
                    ) {
                        tracing::warn!(event = "deposit_database_failure", sqlstate = ?code, "Deposit call failed");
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
                Arg::Bool(value) => query.bind(*value),
                Arg::Bytes(value) => query.bind(value.clone()),
                Arg::Texts(value) => query.bind(value.clone()),
            };
        }
        let rows = query.fetch_all(&mut *tx).await?;
        tx.commit().await?;
        Ok(rows)
    }

    async fn one(&self, sql: &str, args: Vec<Arg>) -> Result<PgRow, DepositError> {
        self.call(sql, args)
            .await?
            .into_iter()
            .next()
            .ok_or(DepositError::Corrupt)
    }
}

fn count(row: &PgRow, column: &str) -> Result<Option<u32>, DepositError> {
    let value: Option<i32> = row.try_get(column).map_err(corrupt)?;
    value
        .map(|n| u32::try_from(n).map_err(|_| DepositError::Corrupt))
        .transpose()
}

fn family(row: &PgRow) -> Result<ChainFamily, DepositError> {
    let text: String = row.try_get("chain_family").map_err(corrupt)?;
    ChainFamily::parse(&text).ok_or(DepositError::Corrupt)
}

fn deposit(row: &PgRow) -> Result<Deposit, DepositError> {
    let status: String = row.try_get("status").map_err(corrupt)?;
    let precision: i16 = row.try_get("accounting_precision").map_err(corrupt)?;
    let amount: Option<String> = row.try_get("amount_minor").map_err(corrupt)?;
    let deposit = Deposit {
        id: row.try_get("deposit_id").map_err(corrupt)?,
        reference: row.try_get("reference").map_err(corrupt)?,
        status: DepositStatus::parse(&status).ok_or(DepositError::Corrupt)?,
        asset: row.try_get("asset").map_err(corrupt)?,
        precision: u8::try_from(precision)
            .ok()
            .and_then(Precision::new)
            .ok_or(DepositError::Corrupt)?,
        amount: amount
            .map(|text| {
                text.parse::<MinorUnits>()
                    .map_err(|_| DepositError::Corrupt)
            })
            .transpose()?,
        network: row.try_get("network_code").map_err(corrupt)?,
        network_name: row.try_get("network_name").map_err(corrupt)?,
        chain_family: family(row)?,
        transaction_hash: row.try_get("tx_hash").map_err(corrupt)?,
        address: row.try_get("recipient_address").map_err(corrupt)?,
        memo: row.try_get("memo").map_err(corrupt)?,
        confirmations: count(row, "confirmations")?,
        required_confirmations: count(row, "required_confirmations")?,
        detected_at: row.try_get("detected_at").map_err(corrupt)?,
        credited_at: row.try_get("credited_at").map_err(corrupt)?,
        updated_at: row.try_get("updated_at").map_err(corrupt)?,
    };
    // A credited deposit always has an amount and a credit time; never report a guess.
    if deposit.status == DepositStatus::Credited
        && (deposit.amount.is_none() || deposit.credited_at.is_none())
    {
        return Err(DepositError::Corrupt);
    }
    Ok(deposit)
}

const DEPOSIT_COLUMNS: &str = "deposit_id, reference, status, asset, accounting_precision, amount_minor, \
    network_code, network_name, chain_family, tx_hash, recipient_address, memo, confirmations, \
    required_confirmations, detected_at, credited_at, updated_at";

/// The customer API's deposit store. Runs as the pool's login (`deypay_app`).
#[derive(Clone)]
pub struct PgDeposits(Calls);

impl PgDeposits {
    pub fn new(pool: PgPool) -> Self {
        Self(Calls(pool))
    }
}

impl DepositStore for PgDeposits {
    async fn deposits(
        &self,
        customer: Uuid,
        cursor: Option<Uuid>,
        limit: u32,
    ) -> Result<Vec<Deposit>, DepositError> {
        let limit = i32::try_from(limit).map_err(|_| DepositError::InvalidRequest)?;
        self.0
            .call(
                &format!("SELECT {DEPOSIT_COLUMNS} FROM deposits.customer_deposits($1, $2, $3)"),
                vec![
                    Arg::Id(Some(customer)),
                    Arg::Id(cursor),
                    Arg::Int(Some(limit)),
                ],
            )
            .await?
            .iter()
            .map(deposit)
            .collect()
    }

    async fn deposit(&self, customer: Uuid, id: Uuid) -> Result<Option<Deposit>, DepositError> {
        self.0
            .call(
                &format!("SELECT {DEPOSIT_COLUMNS} FROM deposits.customer_deposit($1, $2)"),
                vec![Arg::Id(Some(customer)), Arg::Id(Some(id))],
            )
            .await?
            .first()
            .map(deposit)
            .transpose()
    }
}

/// The deposit worker's crediting store (`deypay_deposit_processor`).
#[derive(Clone)]
pub struct PgDepositCredits(Calls);

impl PgDepositCredits {
    pub fn new(pool: PgPool) -> Self {
        Self(Calls(pool))
    }
}

impl CreditStore for PgDepositCredits {
    async fn credit_work(&self, limit: u32) -> Result<Vec<Uuid>, DepositError> {
        let limit =
            i32::try_from(limit.clamp(1, MAX_PAGE)).map_err(|_| DepositError::InvalidRequest)?;
        self.0
            .call(
                "SELECT deposit_id FROM deposits.credit_work($1)",
                vec![Arg::Int(Some(limit))],
            )
            .await?
            .iter()
            .map(|row| row.try_get("deposit_id").map_err(corrupt))
            .collect()
    }

    async fn credit(&self, deposit: Uuid) -> Result<CreditOutcome, DepositError> {
        let row = self
            .0
            .one(
                "SELECT deposits.credit_deposit($1) AS outcome",
                vec![Arg::Id(Some(deposit))],
            )
            .await?;
        let outcome: String = row.try_get("outcome").map_err(corrupt)?;
        CreditOutcome::parse(&outcome).ok_or(DepositError::Corrupt)
    }
}

/// A chain-evidence process's store (`deypay_deposit_observer`).
#[derive(Clone)]
pub struct PgDepositEvidence(Calls);

impl PgDepositEvidence {
    pub fn new(pool: PgPool) -> Self {
        Self(Calls(pool))
    }
}

fn text(row: &PgRow, column: &str) -> Result<String, DepositError> {
    row.try_get(column).map_err(corrupt)
}

impl EvidenceStore for PgDepositEvidence {
    async fn work(
        &self,
        limit: u32,
        recheck_seconds: u32,
        credited_within_seconds: u32,
    ) -> Result<Vec<VerificationTarget>, DepositError> {
        let as_int = |value: u32| i32::try_from(value).map_err(|_| DepositError::InvalidRequest);
        self.0
            .call(
                "SELECT deposit_id, network_code, chain_family, tx_hash, transfer_index, token_contract,
                    recipient_address, memo, amount_base_units
                 FROM deposits.verification_work($1, $2, $3)",
                vec![
                    Arg::Int(Some(as_int(limit)?)),
                    Arg::Int(Some(as_int(recheck_seconds)?)),
                    Arg::Int(Some(as_int(credited_within_seconds)?)),
                ],
            )
            .await?
            .iter()
            .map(|row| {
                Ok(VerificationTarget {
                    deposit: row.try_get("deposit_id").map_err(corrupt)?,
                    network: text(row, "network_code")?,
                    chain_family: family(row)?,
                    transaction_hash: text(row, "tx_hash")?,
                    transfer_index: row.try_get("transfer_index").map_err(corrupt)?,
                    token_contract: text(row, "token_contract")?,
                    recipient: text(row, "recipient_address")?,
                    memo: row.try_get("memo").map_err(corrupt)?,
                    amount_base_units: text(row, "amount_base_units")?,
                })
            })
            .collect()
    }

    async fn record_transfer(
        &self,
        network: &str,
        transaction_hash: &str,
        transfer: &ChainTransfer,
        evidence: &ChainEvidence,
    ) -> Result<RecordedTransfer, DepositError> {
        let confirmations = transfer
            .confirmations
            .map(i32::try_from)
            .transpose()
            .map_err(|_| DepositError::InvalidRequest)?;
        let row = self
            .0
            .one(
                "SELECT deposit_id, disposition FROM deposits.record_chain_transfer(
                     $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, to_timestamp($13))",
                vec![
                    Arg::Text(Some(network.to_owned())),
                    Arg::Text(Some(transaction_hash.to_owned())),
                    Arg::Text(Some(transfer.transfer_index.clone())),
                    Arg::Text(Some(transfer.token_contract.clone())),
                    Arg::Text(Some(transfer.recipient.clone())),
                    Arg::Text(transfer.memo.clone()),
                    Arg::Text(Some(transfer.amount_base_units.clone())),
                    Arg::Text(Some(transfer.block_reference.clone())),
                    Arg::Int(confirmations),
                    Arg::Bool(transfer.finalized),
                    Arg::Text(Some(evidence.evidence_reference.clone())),
                    Arg::Bytes(evidence.sha256.to_vec()),
                    Arg::BigInt(evidence.observed_at),
                ],
            )
            .await?;
        Ok(RecordedTransfer {
            deposit: row.try_get("deposit_id").map_err(corrupt)?,
            disposition: text(&row, "disposition")?,
        })
    }

    async fn record_absence(
        &self,
        deposit: Uuid,
        absence: Absence,
        evidence: &ChainEvidence,
    ) -> Result<String, DepositError> {
        let row = self
            .0
            .one(
                "SELECT deposits.record_chain_absence($1, $2, $3, $4, to_timestamp($5)) AS outcome",
                vec![
                    Arg::Id(Some(deposit)),
                    Arg::Text(Some(absence.as_db().to_owned())),
                    Arg::Text(Some(evidence.evidence_reference.clone())),
                    Arg::Bytes(evidence.sha256.to_vec()),
                    Arg::BigInt(evidence.observed_at),
                ],
            )
            .await?;
        text(&row, "outcome")
    }

    async fn recovery_work(&self, limit: u32) -> Result<Vec<RecoveryHint>, DepositError> {
        let limit = i32::try_from(limit).map_err(|_| DepositError::InvalidRequest)?;
        self.0
            .call(
                "SELECT hint_id, network_code, chain_family, tx_hash, recipient_address
                 FROM deposits.recovery_work($1)",
                vec![Arg::Int(Some(limit))],
            )
            .await?
            .iter()
            .map(|row| {
                Ok(RecoveryHint {
                    id: row.try_get("hint_id").map_err(corrupt)?,
                    network: text(row, "network_code")?,
                    chain_family: family(row)?,
                    transaction_hash: text(row, "tx_hash")?,
                    recipient: text(row, "recipient_address")?,
                })
            })
            .collect()
    }

    async fn finish_recovery(&self, hint: Uuid, outcome: &str) -> Result<String, DepositError> {
        let row = self
            .0
            .one(
                "SELECT deposits.finish_recovery($1, $2) AS outcome",
                vec![Arg::Id(Some(hint)), Arg::Text(Some(outcome.to_owned()))],
            )
            .await?;
        text(&row, "outcome")
    }
}

/// The chain-discovery store (`deypay_deposit_observer`, DEC-061).
#[derive(Clone)]
pub struct PgDepositDiscovery(Calls);

impl PgDepositDiscovery {
    pub fn new(pool: PgPool) -> Self {
        Self(Calls(pool))
    }
}

fn int(value: u32) -> Result<i32, DepositError> {
    i32::try_from(value).map_err(|_| DepositError::InvalidRequest)
}

impl DiscoveryStore for PgDepositDiscovery {
    async fn owners(
        &self,
        limit: u32,
        refresh_seconds: u32,
    ) -> Result<Vec<DiscoveryOwner>, DepositError> {
        self.0
            .call(
                "SELECT network_code, owner_address, mints FROM deposits.discovery_owners($1, $2)",
                vec![
                    Arg::Int(Some(int(limit)?)),
                    Arg::Int(Some(int(refresh_seconds)?)),
                ],
            )
            .await?
            .iter()
            .map(|row| {
                Ok(DiscoveryOwner {
                    network: text(row, "network_code")?,
                    owner: text(row, "owner_address")?,
                    mints: row.try_get("mints").map_err(corrupt)?,
                })
            })
            .collect()
    }

    async fn record_accounts(
        &self,
        owner: &DiscoveryOwner,
        accounts: &[String],
    ) -> Result<(), DepositError> {
        self.0
            .one(
                "SELECT deposits.record_discovery_accounts($1, $2, $3) AS added",
                vec![
                    Arg::Text(Some(owner.network.clone())),
                    Arg::Text(Some(owner.owner.clone())),
                    Arg::Texts(accounts.to_vec()),
                ],
            )
            .await
            .map(|_| ())
    }

    async fn record_owner_failure(&self, owner: &DiscoveryOwner) -> Result<(), DepositError> {
        self.0
            .call(
                "SELECT deposits.record_discovery_owner_failure($1, $2) IS NULL AS done",
                vec![
                    Arg::Text(Some(owner.network.clone())),
                    Arg::Text(Some(owner.owner.clone())),
                ],
            )
            .await
            .map(|_| ())
    }

    async fn work(&self, limit: u32) -> Result<Vec<DiscoveryCursor>, DepositError> {
        self.0
            .call(
                "SELECT cursor_id, network_code, chain_family, scan_address, owner_address, tokens,
                    checkpoint, pass_head, pass_before
                 FROM deposits.discovery_work($1)",
                vec![Arg::Int(Some(int(limit)?))],
            )
            .await?
            .iter()
            .map(|row| {
                Ok(DiscoveryCursor {
                    id: row.try_get("cursor_id").map_err(corrupt)?,
                    network: text(row, "network_code")?,
                    chain_family: family(row)?,
                    scan_address: text(row, "scan_address")?,
                    owner: text(row, "owner_address")?,
                    tokens: row.try_get("tokens").map_err(corrupt)?,
                    checkpoint: row.try_get("checkpoint").map_err(corrupt)?,
                    pass_head: row.try_get("pass_head").map_err(corrupt)?,
                    pass_before: row.try_get("pass_before").map_err(corrupt)?,
                })
            })
            .collect()
    }

    async fn record_page(
        &self,
        cursor: &DiscoveryCursor,
        page: &DiscoveryPage,
        interval_seconds: u32,
    ) -> Result<String, DepositError> {
        let row = self
            .0
            .one(
                "SELECT deposits.record_discovery_page($1, $2, $3, $4, $5, $6, $7, $8, $9) AS outcome",
                vec![
                    Arg::Id(Some(cursor.id)),
                    Arg::Text(cursor.checkpoint.clone()),
                    Arg::Text(cursor.pass_before.clone()),
                    Arg::Texts(page.transactions.clone()),
                    Arg::Text(page.checkpoint.clone()),
                    Arg::Text(page.pass_head.clone()),
                    Arg::Text(page.pass_before.clone()),
                    Arg::Bool(page.complete),
                    Arg::Int(Some(int(interval_seconds)?)),
                ],
            )
            .await?;
        text(&row, "outcome")
    }

    async fn record_failure(
        &self,
        cursor: Uuid,
        error: DiscoveryError,
    ) -> Result<(), DepositError> {
        self.0
            .call(
                "SELECT deposits.record_discovery_failure($1, $2) IS NULL AS done",
                vec![
                    Arg::Id(Some(cursor)),
                    Arg::Text(Some(error.as_db().to_owned())),
                ],
            )
            .await
            .map(|_| ())
    }
}

/// The deposit worker's crediting loop (IMP-P9-006). Disabled unless
/// `DEPOSIT_CREDITING_ENABLED=true`; the worker's login must then hold
/// `deypay_deposit_processor` (never with the observer or an operator role).
/// Enabling it credits nothing by itself: a deposit is credited only when it
/// is final, cleared, eligible and the asset's `CUSTOMER_CREDIT` activation
/// exists.
pub struct DepositWorker {
    creditor: DepositCreditor<PgDepositCredits>,
    batch: u32,
}

impl DepositWorker {
    pub fn from_env(pool: PgPool) -> Result<Option<Self>, &'static str> {
        Self::read(pool, |name| std::env::var(name).ok())
    }

    pub fn read(
        pool: PgPool,
        get: impl Fn(&str) -> Option<String>,
    ) -> Result<Option<Self>, &'static str> {
        match get("DEPOSIT_CREDITING_ENABLED").as_deref() {
            None | Some("false") => return Ok(None),
            Some("true") => {}
            Some(_) => return Err("Invalid DEPOSIT_CREDITING_ENABLED"),
        }
        let batch = match get("DEPOSIT_CREDITING_BATCH") {
            None => 10,
            Some(value) => value
                .parse()
                .ok()
                .filter(|n| (1..=MAX_PAGE).contains(n))
                .ok_or("Invalid DEPOSIT_CREDITING_BATCH")?,
        };
        Ok(Some(Self {
            creditor: DepositCreditor::new(PgDepositCredits::new(pool)),
            batch,
        }))
    }

    /// Attempts one batch; returns whether any deposit moved.
    pub async fn tick(&self) -> Result<bool, DepositError> {
        let report = self.creditor.run_once(self.batch).await?;
        if report.credited > 0 {
            tracing::info!(credited = report.credited, "Deposits credited");
        }
        if report.review > 0 || report.waiting > 0 || report.failed > 0 {
            tracing::warn!(
                review = report.review,
                waiting = report.waiting,
                failed = report.failed,
                "Deposits not credited"
            );
        }
        // Waiting and ineligible candidates can still be visible on the next poll.
        // Only a committed credit warrants immediately looking for another batch.
        Ok(report.credited > 0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(values: &[(&str, &str)]) -> Result<Option<u32>, &'static str> {
        let pool = sqlx::postgres::PgPoolOptions::new()
            .connect_lazy("postgres://unused@127.0.0.1/unused")
            .unwrap();
        DepositWorker::read(pool, |name| {
            values
                .iter()
                .find(|(key, _)| *key == name)
                .map(|(_, value)| value.to_string())
        })
        .map(|worker| worker.map(|w| w.batch))
    }

    #[tokio::test]
    async fn crediting_is_explicitly_enabled_and_bounded() {
        assert_eq!(read(&[]), Ok(None));
        assert_eq!(read(&[("DEPOSIT_CREDITING_ENABLED", "false")]), Ok(None));
        assert_eq!(read(&[("DEPOSIT_CREDITING_ENABLED", "true")]), Ok(Some(10)));
        assert_eq!(
            read(&[
                ("DEPOSIT_CREDITING_ENABLED", "true"),
                ("DEPOSIT_CREDITING_BATCH", "25")
            ]),
            Ok(Some(25))
        );
        for bad in ["yes", "TRUE", "1", ""] {
            assert!(
                read(&[("DEPOSIT_CREDITING_ENABLED", bad)]).is_err(),
                "{bad}"
            );
        }
        for bad in ["0", "101", "x"] {
            assert!(
                read(&[
                    ("DEPOSIT_CREDITING_ENABLED", "true"),
                    ("DEPOSIT_CREDITING_BATCH", bad)
                ])
                .is_err(),
                "{bad}"
            );
        }
    }
}
