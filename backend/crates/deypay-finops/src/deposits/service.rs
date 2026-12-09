//! Stablecoin deposits (IMP-P9-002–010).
//!
//! DEYPAY decides when a deposit becomes spendable; neither a provider nor a
//! customer can. Provider webhooks and chain evidence are observations
//! recorded in PostgreSQL (migration `202612021001_stablecoin_deposits.sql`),
//! which attributes them to a customer wallet and tracks finality. A deposit
//! is credited only by [`DepositCreditor`], once it is final, cleared by
//! compliance and eligible, through one idempotent ledger posting.
//!
//! [`ChainTransferSource`] is the provider-independent port for finality
//! evidence. No production source is registered: none has been selected or
//! approved, so no deposit can become final and none is credited (see
//! BLOCKERS.md). Customers read their deposits through [`DepositService`].
pub use crate::deposits::state::DepositStatus;
pub use deypay_shared::types::money::Precision;
use deypay_shared::types::money::format_decimal;
pub use deypay_shared::types::units::MinorUnits;
pub use deypay_shared::types::wallet::ChainFamily;
use std::future::Future;
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DepositError {
    /// Unknown, or another customer's (indistinguishable).
    NotFound,
    InvalidRequest,
    /// The request conflicts with the deposit's state.
    Conflict,
    /// The database role may not perform the operation.
    NotPermitted,
    /// The deposit database could not be reached. Never answered with substitute data.
    Unavailable,
    /// Stored data failed an integrity check.
    Corrupt,
}

/// One deposit as its owner may see it. Amounts are exact accounting units;
/// `amount` is `None` only when the received token amount is not exactly
/// representable, which holds the deposit for review.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Deposit {
    pub id: Uuid,
    pub reference: String,
    pub status: DepositStatus,
    pub asset: String,
    pub precision: Precision,
    pub amount: Option<MinorUnits>,
    pub network: String,
    pub network_name: String,
    pub chain_family: ChainFamily,
    pub transaction_hash: String,
    pub address: String,
    pub memo: Option<String>,
    pub confirmations: Option<u32>,
    pub required_confirmations: Option<u32>,
    pub detected_at: String,
    pub credited_at: Option<String>,
    pub updated_at: String,
}

impl Deposit {
    pub fn format(&self, units: MinorUnits) -> String {
        format_decimal(units, self.precision)
    }
}

pub const MAX_PAGE: u32 = 100;

/// The customer's deposit records. Every call takes the authenticated customer.
pub trait DepositStore: Sync {
    /// Newest first, after `cursor` (one of the customer's own deposits).
    fn deposits(
        &self,
        customer: Uuid,
        cursor: Option<Uuid>,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<Deposit>, DepositError>> + Send;
    fn deposit(
        &self,
        customer: Uuid,
        deposit: Uuid,
    ) -> impl Future<Output = Result<Option<Deposit>, DepositError>> + Send;
}

pub struct DepositService<S> {
    store: S,
}

impl<S: DepositStore> DepositService<S> {
    pub fn new(store: S) -> Self {
        Self { store }
    }

    pub async fn history(
        &self,
        customer: Uuid,
        cursor: Option<Uuid>,
        limit: u32,
    ) -> Result<Vec<Deposit>, DepositError> {
        if !(1..=MAX_PAGE).contains(&limit) {
            return Err(DepositError::InvalidRequest);
        }
        self.store.deposits(customer, cursor, limit).await
    }

    pub async fn deposit(&self, customer: Uuid, deposit: Uuid) -> Result<Deposit, DepositError> {
        self.store
            .deposit(customer, deposit)
            .await?
            .ok_or(DepositError::NotFound)
    }
}

// ---------------------------------------------------------------------------
// IMP-P9-006/007: crediting
// ---------------------------------------------------------------------------

/// What one credit attempt did (`deposits.credit_deposit`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CreditOutcome {
    Credited,
    /// Credited before, by this or another worker; nothing was posted.
    AlreadyCredited,
    /// No longer final, cleared and pending credit.
    NotReady,
    /// A platform gate (activation, hold, custody account) blocks it; retried later.
    Waiting(String),
    /// Held for an operator with this reason.
    Review(String),
}

impl CreditOutcome {
    pub fn parse(text: &str) -> Option<Self> {
        let reason = |value: &str| {
            (!value.is_empty()
                && value.len() <= 64
                && value
                    .bytes()
                    .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_'))
            .then(|| value.to_owned())
        };
        Some(match text {
            "CREDITED" => Self::Credited,
            "ALREADY_CREDITED" => Self::AlreadyCredited,
            "NOT_READY" => Self::NotReady,
            _ => match text.split_once(':')? {
                ("WAITING", value) => Self::Waiting(reason(value)?),
                ("REVIEW", value) => Self::Review(reason(value)?),
                _ => return None,
            },
        })
    }
}

/// Crediting persistence, used only by the deposit worker
/// (`deypay_deposit_processor`).
pub trait CreditStore: Sync {
    /// Final, cleared deposits not yet credited, oldest first.
    fn credit_work(
        &self,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<Uuid>, DepositError>> + Send;
    /// Re-checks everything under locks and posts at most once.
    fn credit(
        &self,
        deposit: Uuid,
    ) -> impl Future<Output = Result<CreditOutcome, DepositError>> + Send;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct CreditReport {
    pub credited: u32,
    pub already_credited: u32,
    pub not_ready: u32,
    pub waiting: u32,
    pub review: u32,
    /// Attempts that failed without an outcome; nothing was posted for them.
    pub failed: u32,
}

impl CreditReport {
    pub fn worked(&self) -> bool {
        self.credited + self.already_credited + self.not_ready + self.waiting + self.review > 0
    }
}

/// Drives eligible deposits through `deposits.credit_deposit`. Each attempt is
/// its own transaction, so one failing deposit never holds back the others,
/// and a repeated or concurrent attempt can never post twice.
pub struct DepositCreditor<S> {
    store: S,
}

impl<S: CreditStore> DepositCreditor<S> {
    pub fn new(store: S) -> Self {
        Self { store }
    }

    pub async fn run_once(&self, limit: u32) -> Result<CreditReport, DepositError> {
        let mut report = CreditReport::default();
        for deposit in self.store.credit_work(limit).await? {
            match self.store.credit(deposit).await {
                Ok(CreditOutcome::Credited) => report.credited += 1,
                Ok(CreditOutcome::AlreadyCredited) => report.already_credited += 1,
                Ok(CreditOutcome::NotReady) => report.not_ready += 1,
                Ok(CreditOutcome::Waiting(_)) => report.waiting += 1,
                Ok(CreditOutcome::Review(_)) => report.review += 1,
                // The database is gone: stop and let the caller back off.
                Err(DepositError::Unavailable) => return Err(DepositError::Unavailable),
                Err(_) => report.failed += 1,
            }
        }
        Ok(report)
    }
}

// ---------------------------------------------------------------------------
// IMP-P9-004: chain evidence
// ---------------------------------------------------------------------------

/// A deposit that needs chain evidence (`deposits.verification_work`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerificationTarget {
    pub deposit: Uuid,
    pub network: String,
    pub chain_family: ChainFamily,
    pub transaction_hash: String,
    /// Known once chain evidence bound the deposit to one transfer.
    pub transfer_index: Option<String>,
    pub token_contract: String,
    pub recipient: String,
    pub memo: Option<String>,
    pub amount_base_units: String,
}

/// One token transfer to the target's recipient, as read from the chain.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChainTransfer {
    /// EVM `log:<index>`; Solana `ix:<outer>` or `ix:<outer>.<inner>`.
    pub transfer_index: String,
    pub token_contract: String,
    pub recipient: String,
    pub memo: Option<String>,
    /// Token base units, decimal digits.
    pub amount_base_units: String,
    /// Block number, slot or hash of the including block.
    pub block_reference: String,
    pub confirmations: Option<u32>,
    /// The source attests finality under the network's documented policy.
    pub finalized: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChainReport {
    /// The transaction is on chain with every token transfer it makes to the
    /// target's recipient. `transaction_final` attests the transaction itself
    /// is final, so a transfer absent from it will never appear.
    Included {
        transfers: Vec<ChainTransfer>,
        transaction_final: bool,
    },
    /// The transaction failed on chain.
    Failed,
    /// The source cannot find the transaction (possibly not yet propagated).
    NotFound,
}

/// What a source answered, with the reference and digest of its raw evidence.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChainEvidence {
    pub report: ChainReport,
    pub evidence_reference: String,
    pub sha256: [u8; 32],
    /// Seconds since the Unix epoch.
    pub observed_at: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SourceError {
    /// The source could not answer now; nothing is recorded.
    Unavailable,
    /// The answer failed validation; nothing is recorded.
    Invalid,
}

/// The canonical finality-evidence port. An implementation reads an approved,
/// authenticated chain source and never guesses: when it cannot answer, it
/// returns an error and nothing is recorded.
pub trait ChainTransferSource: Sync {
    /// Whether this source serves the DEYPAY network code.
    fn serves(&self, network: &str) -> bool;
    fn inspect(
        &self,
        target: &VerificationTarget,
    ) -> impl Future<Output = Result<ChainEvidence, SourceError>> + Send;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Absence {
    NotFound,
    Failed,
}

impl Absence {
    pub const fn as_db(self) -> &'static str {
        match self {
            Self::NotFound => "NOT_FOUND",
            Self::Failed => "FAILED",
        }
    }
}

/// Where one recorded transfer landed (`deposits.record_chain_transfer`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecordedTransfer {
    pub deposit: Option<Uuid>,
    pub disposition: String,
}

/// A transaction to inspect for transfers to one DEYPAY address: queued from
/// the provider's wallet history (missed webhook) or after an internal
/// transfer settled. Only chain evidence decides what it holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecoveryHint {
    pub id: Uuid,
    pub network: String,
    pub chain_family: ChainFamily,
    pub transaction_hash: String,
    pub recipient: String,
}

impl RecoveryHint {
    /// A chain source reads the transaction and every transfer it makes to the
    /// recipient; no deposit exists yet, so the deposit, contract and amount
    /// are not part of the question.
    fn target(&self) -> VerificationTarget {
        VerificationTarget {
            deposit: self.id,
            network: self.network.clone(),
            chain_family: self.chain_family,
            transaction_hash: self.transaction_hash.clone(),
            transfer_index: None,
            token_contract: String::new(),
            recipient: self.recipient.clone(),
            memo: None,
            amount_base_units: "0".into(),
        }
    }
}

/// Evidence persistence, used only by a chain-evidence process
/// (`deypay_deposit_observer`).
pub trait EvidenceStore: Sync {
    fn work(
        &self,
        limit: u32,
        recheck_seconds: u32,
        credited_within_seconds: u32,
    ) -> impl Future<Output = Result<Vec<VerificationTarget>, DepositError>> + Send;
    fn record_transfer(
        &self,
        network: &str,
        transaction_hash: &str,
        transfer: &ChainTransfer,
        evidence: &ChainEvidence,
    ) -> impl Future<Output = Result<RecordedTransfer, DepositError>> + Send;
    fn record_absence(
        &self,
        deposit: Uuid,
        absence: Absence,
        evidence: &ChainEvidence,
    ) -> impl Future<Output = Result<String, DepositError>> + Send;
    fn recovery_work(
        &self,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<RecoveryHint>, DepositError>> + Send;
    /// RECORDED, NO_TRANSFER, FAILED or NOT_FOUND (retried later).
    fn finish_recovery(
        &self,
        hint: Uuid,
        outcome: &str,
    ) -> impl Future<Output = Result<String, DepositError>> + Send;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct VerificationReport {
    pub inspected: u32,
    pub transfers: u32,
    pub absences: u32,
    /// Deposits on networks no registered source serves.
    pub unserved: u32,
    /// Sources that could not answer; nothing was recorded for them.
    pub unanswered: u32,
    /// Answers the database refused as invalid; the target is skipped, so
    /// one bad answer never holds back the rest of the batch.
    pub rejected: u32,
    /// Recovery hints resolved or rescheduled.
    pub recovered: u32,
}

/// Collects chain evidence for deposits through registered sources. Every
/// transfer to the recipient is recorded (binding provisional deposits and
/// revealing unsolicited ones). A target the chain does not contain is
/// recorded as absent: failed when the transaction failed or is final without
/// it, otherwise not found. The database decides what the evidence means.
pub struct DepositVerifier<S, C> {
    store: S,
    sources: Vec<C>,
    recheck_seconds: u32,
    credited_within_seconds: u32,
}

impl<S: EvidenceStore, C: ChainTransferSource> DepositVerifier<S, C> {
    pub fn new(
        store: S,
        sources: Vec<C>,
        recheck_seconds: u32,
        credited_within_seconds: u32,
    ) -> Self {
        Self {
            store,
            sources,
            recheck_seconds,
            credited_within_seconds,
        }
    }

    pub async fn run_once(&self, limit: u32) -> Result<VerificationReport, DepositError> {
        let mut report = VerificationReport::default();
        let work = self
            .store
            .work(limit, self.recheck_seconds, self.credited_within_seconds)
            .await?;
        for target in work {
            let Some(source) = self.sources.iter().find(|s| s.serves(&target.network)) else {
                report.unserved += 1;
                continue;
            };
            let Ok(evidence) = source.inspect(&target).await else {
                report.unanswered += 1;
                continue;
            };
            report.inspected += 1;
            match self.record(&target, &evidence, &mut report).await {
                Ok(()) => {}
                Err(DepositError::InvalidRequest) => {
                    report.rejected += 1;
                }
                Err(other) => return Err(other),
            }
        }
        self.recover(limit, &mut report).await?;
        Ok(report)
    }

    /// Missed-webhook and internal-transfer recovery: each transfer the chain
    /// shows to the hinted address is recorded exactly as a webhook-reported
    /// one would be, so finality, screening and crediting follow the normal
    /// path, and the database's unique transfer identity prevents a second
    /// deposit for the same transfer.
    async fn recover(
        &self,
        limit: u32,
        report: &mut VerificationReport,
    ) -> Result<(), DepositError> {
        for hint in self.store.recovery_work(limit).await? {
            let Some(source) = self.sources.iter().find(|s| s.serves(&hint.network)) else {
                report.unserved += 1;
                continue;
            };
            let Ok(evidence) = source.inspect(&hint.target()).await else {
                report.unanswered += 1;
                continue;
            };
            report.inspected += 1;
            let outcome = match &evidence.report {
                ChainReport::Included {
                    transfers,
                    transaction_final,
                } => {
                    let mut recorded = 0;
                    for transfer in transfers {
                        match self
                            .store
                            .record_transfer(
                                &hint.network,
                                &hint.transaction_hash,
                                transfer,
                                &evidence,
                            )
                            .await
                        {
                            Ok(_) => recorded += 1,
                            Err(DepositError::InvalidRequest) => report.rejected += 1,
                            Err(other) => return Err(other),
                        }
                    }
                    report.transfers += recorded;
                    match (recorded > 0, transaction_final) {
                        (true, _) => "RECORDED",
                        (false, true) => "NO_TRANSFER",
                        (false, false) => "NOT_FOUND",
                    }
                }
                ChainReport::Failed => "FAILED",
                ChainReport::NotFound => "NOT_FOUND",
            };
            self.store.finish_recovery(hint.id, outcome).await?;
            report.recovered += 1;
        }
        Ok(())
    }

    async fn record(
        &self,
        target: &VerificationTarget,
        evidence: &ChainEvidence,
        report: &mut VerificationReport,
    ) -> Result<(), DepositError> {
        let absence = match &evidence.report {
            ChainReport::Included {
                transfers,
                transaction_final,
            } => {
                let mut confirmed = false;
                for transfer in transfers {
                    let recorded = self
                        .store
                        .record_transfer(
                            &target.network,
                            &target.transaction_hash,
                            transfer,
                            evidence,
                        )
                        .await?;
                    report.transfers += 1;
                    confirmed |= recorded.deposit == Some(target.deposit)
                        && matches!(
                            recorded.disposition.as_str(),
                            "NEW_DEPOSIT" | "MATCHED_DEPOSIT"
                        );
                }
                match (confirmed, transaction_final) {
                    (true, _) => None,
                    (false, true) => Some(Absence::Failed),
                    (false, false) => Some(Absence::NotFound),
                }
            }
            ChainReport::Failed => Some(Absence::Failed),
            ChainReport::NotFound => Some(Absence::NotFound),
        };
        if let Some(absence) = absence {
            self.store
                .record_absence(target.deposit, absence, evidence)
                .await?;
            report.absences += 1;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    fn run<F: Future>(future: F) -> F::Output {
        let mut future = std::pin::pin!(future);
        let mut context = std::task::Context::from_waker(std::task::Waker::noop());
        match future.as_mut().poll(&mut context) {
            std::task::Poll::Ready(output) => output,
            std::task::Poll::Pending => panic!("test doubles complete synchronously"),
        }
    }

    #[test]
    fn credit_outcomes_parse_strictly() {
        assert_eq!(
            CreditOutcome::parse("CREDITED"),
            Some(CreditOutcome::Credited)
        );
        assert_eq!(
            CreditOutcome::parse("WAITING:DEPOSITS_NOT_ENABLED"),
            Some(CreditOutcome::Waiting("DEPOSITS_NOT_ENABLED".into()))
        );
        assert_eq!(
            CreditOutcome::parse("REVIEW:KYC_REQUIRED"),
            Some(CreditOutcome::Review("KYC_REQUIRED".into()))
        );
        for bad in [
            "",
            "credited",
            "WAITING:",
            "REVIEW:lower",
            "OTHER:X",
            "WAITING:A:B",
        ] {
            assert_eq!(CreditOutcome::parse(bad), None, "{bad}");
        }
    }

    /// Records calls; the real crediting rules run against PostgreSQL in
    /// deypay-infrastructure/tests/deposits.rs.
    struct Credits(Vec<Result<CreditOutcome, DepositError>>, Mutex<u32>);
    impl CreditStore for Credits {
        async fn credit_work(&self, _: u32) -> Result<Vec<Uuid>, DepositError> {
            Ok((1..=self.0.len() as u128).map(Uuid::from_u128).collect())
        }
        async fn credit(&self, _: Uuid) -> Result<CreditOutcome, DepositError> {
            let mut next = self.1.lock().unwrap();
            *next += 1;
            self.0[*next as usize - 1].clone()
        }
    }

    #[test]
    fn creditor_counts_outcomes_and_stops_when_the_database_is_gone() {
        let creditor = DepositCreditor::new(Credits(
            vec![
                Ok(CreditOutcome::Credited),
                Ok(CreditOutcome::Waiting("ASSET_ON_HOLD".into())),
                Err(DepositError::Conflict),
                Ok(CreditOutcome::Review("KYC_REQUIRED".into())),
            ],
            Mutex::new(0),
        ));
        let report = run(creditor.run_once(10)).unwrap();
        assert_eq!(
            (
                report.credited,
                report.waiting,
                report.failed,
                report.review
            ),
            (1, 1, 1, 1)
        );
        let gone = DepositCreditor::new(Credits(
            vec![Err(DepositError::Unavailable), Ok(CreditOutcome::Credited)],
            Mutex::new(0),
        ));
        assert_eq!(run(gone.run_once(10)), Err(DepositError::Unavailable));
        assert_eq!(*gone.store.1.lock().unwrap(), 1, "stopped after the outage");
    }

    fn target(index: Option<&str>) -> VerificationTarget {
        VerificationTarget {
            deposit: Uuid::from_u128(7),
            network: "polygon".into(),
            chain_family: ChainFamily::Evm,
            transaction_hash: format!("0x{}", "ab".repeat(32)),
            transfer_index: index.map(str::to_owned),
            token_contract: "0x3c499c542cef5e3811e1192ce70d8cc03d5c3359".into(),
            recipient: "0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f".into(),
            memo: None,
            amount_base_units: "1000000".into(),
        }
    }

    fn transfer(index: &str, amount: &str) -> ChainTransfer {
        ChainTransfer {
            transfer_index: index.into(),
            token_contract: "0x3c499c542cef5e3811e1192ce70d8cc03d5c3359".into(),
            recipient: "0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f".into(),
            memo: None,
            amount_base_units: amount.into(),
            block_reference: "65000000".into(),
            confirmations: Some(300),
            finalized: true,
        }
    }

    /// Evidence store double: transfers matching the target's amount land on
    /// the target; others land on another deposit.
    #[derive(Default)]
    struct Evidence {
        targets: Vec<VerificationTarget>,
        hints: Vec<RecoveryHint>,
        log: Mutex<Vec<String>>,
    }
    impl EvidenceStore for Evidence {
        async fn work(
            &self,
            _: u32,
            _: u32,
            _: u32,
        ) -> Result<Vec<VerificationTarget>, DepositError> {
            Ok(self.targets.clone())
        }
        async fn record_transfer(
            &self,
            _: &str,
            _: &str,
            transfer: &ChainTransfer,
            _: &ChainEvidence,
        ) -> Result<RecordedTransfer, DepositError> {
            if transfer.transfer_index == "log:bad" {
                return Err(DepositError::InvalidRequest);
            }
            self.log
                .lock()
                .unwrap()
                .push(format!("transfer {}", transfer.transfer_index));
            let deposit = if transfer.amount_base_units == "1000000" {
                Uuid::from_u128(7)
            } else {
                Uuid::from_u128(8)
            };
            Ok(RecordedTransfer {
                deposit: Some(deposit),
                disposition: "MATCHED_DEPOSIT".into(),
            })
        }
        async fn record_absence(
            &self,
            deposit: Uuid,
            absence: Absence,
            _: &ChainEvidence,
        ) -> Result<String, DepositError> {
            self.log
                .lock()
                .unwrap()
                .push(format!("absent {deposit} {}", absence.as_db()));
            Ok("MISSING".into())
        }
        async fn recovery_work(&self, _: u32) -> Result<Vec<RecoveryHint>, DepositError> {
            Ok(self.hints.clone())
        }
        async fn finish_recovery(&self, hint: Uuid, outcome: &str) -> Result<String, DepositError> {
            self.log
                .lock()
                .unwrap()
                .push(format!("hint {hint} {outcome}"));
            Ok(outcome.into())
        }
    }

    struct Source(Result<ChainReport, SourceError>);
    impl ChainTransferSource for Source {
        fn serves(&self, network: &str) -> bool {
            network == "polygon"
        }
        async fn inspect(&self, _: &VerificationTarget) -> Result<ChainEvidence, SourceError> {
            self.0.clone().map(|report| ChainEvidence {
                report,
                evidence_reference: "fixture".into(),
                sha256: [1; 32],
                observed_at: 1_700_000_000,
            })
        }
    }

    fn verify(report: Result<ChainReport, SourceError>) -> (VerificationReport, Vec<String>) {
        let verifier = DepositVerifier::new(
            Evidence {
                targets: vec![target(None)],
                ..Evidence::default()
            },
            vec![Source(report)],
            60,
            0,
        );
        let report = run(verifier.run_once(10)).unwrap();
        let log = verifier.store.log.lock().unwrap().clone();
        (report, log)
    }

    #[test]
    fn every_transfer_is_recorded_and_a_missing_target_is_reported_absent() {
        let id = Uuid::from_u128(7);
        let (report, log) = verify(Ok(ChainReport::Included {
            transfers: vec![transfer("log:3", "5"), transfer("log:9", "1000000")],
            transaction_final: true,
        }));
        assert_eq!((report.transfers, report.absences), (2, 0));
        assert_eq!(log, vec!["transfer log:3", "transfer log:9"]);

        // The transaction is final but has no transfer matching the target.
        let (_, log) = verify(Ok(ChainReport::Included {
            transfers: vec![transfer("log:3", "5")],
            transaction_final: true,
        }));
        assert_eq!(log.last().unwrap(), &format!("absent {id} FAILED"));
        // Not final yet: the target may still appear.
        let (_, log) = verify(Ok(ChainReport::Included {
            transfers: vec![],
            transaction_final: false,
        }));
        assert_eq!(log, vec![format!("absent {id} NOT_FOUND")]);
        let (_, log) = verify(Ok(ChainReport::Failed));
        assert_eq!(log, vec![format!("absent {id} FAILED")]);
    }

    /// Answers per target, by transaction hash.
    struct PerTarget;
    impl ChainTransferSource for PerTarget {
        fn serves(&self, _: &str) -> bool {
            true
        }
        async fn inspect(&self, target: &VerificationTarget) -> Result<ChainEvidence, SourceError> {
            let index = if target.transaction_hash == "bad" {
                "log:bad"
            } else {
                "log:1"
            };
            Ok(ChainEvidence {
                report: ChainReport::Included {
                    transfers: vec![transfer(index, "1000000")],
                    transaction_final: true,
                },
                evidence_reference: "fixture".into(),
                sha256: [2; 32],
                observed_at: 1_700_000_000,
            })
        }
    }

    #[test]
    fn a_refused_answer_is_skipped_without_holding_back_the_batch() {
        let mut bad = target(None);
        bad.transaction_hash = "bad".into();
        let verifier = DepositVerifier::new(
            Evidence {
                targets: vec![bad, target(None)],
                ..Evidence::default()
            },
            vec![PerTarget],
            60,
            0,
        );
        let report = run(verifier.run_once(10)).unwrap();
        assert_eq!(
            (report.rejected, report.inspected, report.transfers),
            (1, 2, 1)
        );
        assert_eq!(*verifier.store.log.lock().unwrap(), vec!["transfer log:1"]);
    }

    #[test]
    fn an_unanswered_source_records_nothing_and_unserved_networks_are_skipped() {
        let (report, log) = verify(Err(SourceError::Unavailable));
        assert_eq!((report.unanswered, report.inspected), (1, 0));
        assert!(log.is_empty());
        let mut other = target(None);
        other.network = "solana".into();
        let verifier = DepositVerifier::new(
            Evidence {
                targets: vec![other],
                ..Evidence::default()
            },
            vec![Source(Ok(ChainReport::NotFound))],
            60,
            0,
        );
        let report = run(verifier.run_once(10)).unwrap();
        assert_eq!(report.unserved, 1);
        assert!(verifier.store.log.lock().unwrap().is_empty());
    }

    fn recover(report: Result<ChainReport, SourceError>) -> (VerificationReport, Vec<String>) {
        let verifier = DepositVerifier::new(
            Evidence {
                hints: vec![RecoveryHint {
                    id: Uuid::from_u128(42),
                    network: "polygon".into(),
                    chain_family: ChainFamily::Evm,
                    transaction_hash: "0xabc".into(),
                    recipient: "0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f".into(),
                }],
                ..Evidence::default()
            },
            vec![Source(report)],
            60,
            0,
        );
        let report = run(verifier.run_once(10)).unwrap();
        let log = verifier.store.log.lock().unwrap().clone();
        (report, log)
    }

    #[test]
    fn a_recovery_hint_records_chain_transfers_and_never_credits_by_itself() {
        let hint = Uuid::from_u128(42);
        let (report, log) = recover(Ok(ChainReport::Included {
            transfers: vec![transfer("log:4", "1000000")],
            transaction_final: true,
        }));
        assert_eq!((report.transfers, report.recovered), (1, 1));
        // Recorded as chain evidence; nothing else (crediting is the processor's).
        assert_eq!(
            log,
            vec!["transfer log:4".to_owned(), format!("hint {hint} RECORDED")]
        );

        let (_, log) = recover(Ok(ChainReport::Included {
            transfers: vec![],
            transaction_final: true,
        }));
        assert_eq!(log, vec![format!("hint {hint} NO_TRANSFER")]);
        let (_, log) = recover(Ok(ChainReport::Included {
            transfers: vec![],
            transaction_final: false,
        }));
        assert_eq!(log, vec![format!("hint {hint} NOT_FOUND")]);
        let (_, log) = recover(Ok(ChainReport::Failed));
        assert_eq!(log, vec![format!("hint {hint} FAILED")]);
        // No answer: nothing is recorded and the hint stays due.
        let (report, log) = recover(Err(SourceError::Unavailable));
        assert_eq!((report.unanswered, report.recovered), (1, 0));
        assert!(log.is_empty());
    }
}
