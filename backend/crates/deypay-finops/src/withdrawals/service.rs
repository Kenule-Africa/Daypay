//! External stablecoin withdrawals (IMP-P10-001–012).
//!
//! The rules live in PostgreSQL (migration
//! `202612040002_stablecoin_withdrawals.sql`): quotes, fees and limits, the
//! customer's single-use confirmation, the reservation of the whole debit,
//! the single-submission protocol, settlement only on final chain evidence and
//! release only on established non-execution. This module orchestrates the
//! three roles around them:
//!
//! * [`WithdrawalService`]: the customer API (quote, confirm, submit, cancel,
//!   history, unified activity), always for the authenticated customer.
//! * [`WithdrawalExecutor`]: the provider-facing worker. It reads the source
//!   wallet's provider balance (a pre-flight, never accounting), claims a
//!   submission before sending anything, sends each transfer once, looks it up
//!   by the provider's reference, and reconciles a lost outcome from the
//!   wallet's history. It never settles and never records chain evidence.
//! * [`WithdrawalVerifier`]: the chain-facing worker. It reads the transfer's
//!   transaction from an approved chain source ([`ChainTransferSource`]) and
//!   records the verdict, which settles the withdrawal when final and exact;
//!   it also records custody balances for reconciliation. It holds no
//!   provider key.
pub use crate::deposits::service::{
    ChainEvidence, ChainReport, ChainTransfer, ChainTransferSource, SourceError, VerificationTarget,
};
use deypay_providers::contracts::operations::{Delivery, ProviderError, ProviderErrorKind};
pub use deypay_shared::types::money::Precision;
use deypay_shared::types::money::{approved_precision, format_decimal, parse_decimal};
pub use deypay_shared::types::units::MinorUnits;
pub use deypay_shared::types::wallet::ChainFamily;
use std::future::Future;
use uuid::Uuid;

pub const MAX_PAGE: u32 = 100;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WithdrawalError {
    InvalidRequest,
    InvalidAmount,
    UnsupportedRoute,
    InvalidRecipient,
    InternalRecipient,
    NotEnabled,
    KycRequired,
    Restricted,
    AuthorizationInvalid,
    IdempotencyConflict,
    FeesNotConfigured,
    NetworkFeeUnavailable,
    LimitsNotConfigured,
    LimitExceeded,
    BelowMinimum,
    InsufficientFunds,
    QuoteExpired,
    NotCancellable,
    NotFound,
    NoCustodialWallet,
    /// The custodial balance on every possible route is below the total.
    InsufficientCustody,
    /// Custodial balances have not been observed recently; retry shortly.
    BalancesSyncing,
    /// An open custody shortfall holds this balance for review.
    CustodyReview,
    /// The recipient cannot receive this asset yet.
    RecipientUnavailable,
    /// A transfer to oneself.
    SelfTransfer,
    /// The payment request this quote was taken for is paid, cancelled or
    /// expired: a new submission is refused.
    PaymentRequestClosed,
    /// Another payment of the same request is already under way.
    PaymentRequestInProgress,
    SessionInvalid,
    /// Concurrent work on the same records; the request may be retried.
    Busy,
    /// The database could not be reached. Never answered with substitute data.
    Unavailable,
    /// Stored data failed an integrity check.
    Corrupt,
}

/// The terms of a quote, exactly as the customer must see them before
/// confirming, with the challenge they are bound to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Quote {
    pub id: Uuid,
    pub challenge: Uuid,
    pub expires_at: String,
    pub asset: String,
    pub precision: Precision,
    pub network: String,
    pub network_name: String,
    pub chain_family: ChainFamily,
    pub recipient: String,
    pub amount: MinorUnits,
    pub network_fee: MinorUnits,
    pub service_fee: MinorUnits,
    pub total: MinorUnits,
    pub receive: MinorUnits,
    pub available: MinorUnits,
    pub verification_method: String,
}

impl Quote {
    pub fn format(&self, units: MinorUnits) -> String {
        format_decimal(units, self.precision)
    }
}

/// One withdrawal as its owner may see it (no compliance reason, no provider
/// internals).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Withdrawal {
    pub id: Uuid,
    pub reference: String,
    pub status: String,
    /// pending, processing, confirming, recovering, delayed, under_review,
    /// completed, failed or cancelled (DEC-062).
    pub stage: String,
    pub asset: String,
    pub precision: Precision,
    pub network: String,
    pub network_name: String,
    pub chain_family: ChainFamily,
    pub recipient: String,
    pub amount: MinorUnits,
    pub network_fee: MinorUnits,
    pub service_fee: MinorUnits,
    pub total: MinorUnits,
    pub transaction_hash: Option<String>,
    pub explorer_url: Option<String>,
    pub failure_code: Option<String>,
    pub cancellable: bool,
    pub created_at: String,
    pub submitted_at: Option<String>,
    pub completed_at: Option<String>,
    pub updated_at: String,
    /// WITHDRAWAL (to an external address) or INTERNAL_TRANSFER (on chain to
    /// another DeyPay customer's custodial address).
    pub kind: String,
    /// The recipient's username for an internal transfer.
    pub counterparty_username: Option<String>,
}

impl Withdrawal {
    pub fn format(&self, units: MinorUnits) -> String {
        format_decimal(units, self.precision)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Accepted {
    pub replayed: bool,
    pub withdrawal: Withdrawal,
}

/// One entry of the customer's unified activity.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Activity {
    pub id: Uuid,
    /// DEPOSIT, INTERNAL_RECEIPT, WITHDRAWAL, INTERNAL_TRANSFER,
    /// INCOMING_TRANSFER (an internal transfer to this customer, before its
    /// on-chain receipt is credited) or LEDGER_TRANSFER (legacy, ledger-only).
    pub kind: String,
    /// IN or OUT.
    pub direction: String,
    pub reference: String,
    pub status: String,
    pub asset: String,
    pub precision: Precision,
    pub network: Option<String>,
    pub amount: MinorUnits,
    pub fee: MinorUnits,
    pub counterparty: Option<String>,
    pub transaction_hash: Option<String>,
    pub occurred_at: String,
    /// The provider's institution code of a bank payment's beneficiary,
    /// exactly as issued (for its logo only).
    pub bank_code: Option<String>,
    /// A bank payment's verified account holder (DEC-057).
    pub counterparty_name: Option<String>,
    /// SELF (the customer's own account: a cash out) or THIRD_PARTY.
    pub counterparty_relationship: Option<String>,
    /// The naira leg: paid out for a bank payment, paid in for an on-ramp,
    /// with its own precision.
    pub fiat: Option<FiatLeg>,
}

/// An exact fiat amount and its currency, already in decimal form.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FiatLeg {
    pub currency: String,
    pub amount: String,
}

/// Optional activity filters (IMP-P15-002). Kinds and statuses are the API's
/// values in upper case; dates are `YYYY-MM-DD` in UTC, both inclusive; the
/// search matches a reference prefix or part of the counterparty.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ActivityFilter {
    pub kinds: Vec<String>,
    pub statuses: Vec<String>,
    pub from: Option<String>,
    pub to: Option<String>,
    pub search: Option<String>,
    /// One asset's history (DEC-061), by symbol: `USDC`.
    pub asset: Option<String>,
}

impl ActivityFilter {
    fn valid(&self) -> bool {
        let code = |value: &String| {
            (1..=32).contains(&value.len())
                && value.bytes().all(|b| b.is_ascii_uppercase() || b == b'_')
        };
        let date = |value: &Option<String>| {
            value.as_deref().is_none_or(|v| {
                let b = v.as_bytes();
                b.len() == 10
                    && b[4] == b'-'
                    && b[7] == b'-'
                    && b.iter()
                        .enumerate()
                        .all(|(i, c)| i == 4 || i == 7 || c.is_ascii_digit())
            })
        };
        self.kinds.len() <= 12
            && self.statuses.len() <= 20
            && self.kinds.iter().all(code)
            && self.statuses.iter().all(code)
            && date(&self.from)
            && date(&self.to)
            && self.search.as_deref().is_none_or(|v| {
                (1..=64).contains(&v.chars().count()) && !v.chars().any(char::is_control)
            })
            && self.asset.as_deref().is_none_or(|v| {
                (2..=12).contains(&v.len())
                    && v.bytes()
                        .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit())
            })
    }
}

impl Activity {
    pub fn format(&self, units: MinorUnits) -> String {
        format_decimal(units, self.precision)
    }
}

/// Whether the customer's custodial balance on one network is synchronized
/// with the chain and whether a shortfall holds it for review.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CustodyStatus {
    pub asset: String,
    pub network: String,
    pub observed_at: Option<String>,
    pub synchronized: bool,
    pub under_review: bool,
}

/// The customer's withdrawal records. Every call takes the authenticated
/// customer and, where a session binding applies, the session cookie digest.
pub trait WithdrawalStore: Sync {
    fn quote(
        &self,
        customer: Uuid,
        session: &str,
        asset: &str,
        network: &str,
        recipient: &str,
        amount: MinorUnits,
    ) -> impl Future<Output = Result<Quote, WithdrawalError>> + Send;
    /// An internal transfer quote: `network` None lets the database choose
    /// the cheapest route the sender's custodial holdings cover.
    fn quote_internal(
        &self,
        customer: Uuid,
        session: &str,
        recipient: Uuid,
        asset: &str,
        network: Option<&str>,
        amount: MinorUnits,
    ) -> impl Future<Output = Result<Quote, WithdrawalError>> + Send;
    fn custody_status(
        &self,
        customer: Uuid,
    ) -> impl Future<Output = Result<Vec<CustodyStatus>, WithdrawalError>> + Send;
    fn confirm(
        &self,
        customer: Uuid,
        session: &str,
        challenge: Uuid,
        proof_digest: &str,
    ) -> impl Future<Output = Result<String, WithdrawalError>> + Send;
    fn submit(
        &self,
        customer: Uuid,
        session: &str,
        idempotency_key: &str,
        proof_digest: &str,
        quote: Uuid,
    ) -> impl Future<Output = Result<Accepted, WithdrawalError>> + Send;
    fn cancel(
        &self,
        customer: Uuid,
        session: &str,
        withdrawal: Uuid,
    ) -> impl Future<Output = Result<Withdrawal, WithdrawalError>> + Send;
    fn withdrawals(
        &self,
        customer: Uuid,
        cursor: Option<Uuid>,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<Withdrawal>, WithdrawalError>> + Send;
    fn withdrawal(
        &self,
        customer: Uuid,
        withdrawal: Uuid,
    ) -> impl Future<Output = Result<Option<Withdrawal>, WithdrawalError>> + Send;
    fn activity(
        &self,
        customer: Uuid,
        before: Option<(&str, Uuid)>,
        limit: u32,
        filter: &ActivityFilter,
    ) -> impl Future<Output = Result<Vec<Activity>, WithdrawalError>> + Send;
}

/// The proof of a confirmation: shown to the customer once.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Proof {
    pub token: String,
    pub expires_at: String,
}

pub struct WithdrawalService<S> {
    store: S,
}

/// The SHA-256 digest (lowercase hex) of a single-use proof token, the only
/// form in which it is stored.
pub fn proof_digest(token: &str) -> String {
    use sha2::{Digest, Sha256};
    hex::encode(Sha256::digest(token.as_bytes()))
}

fn valid_token(token: &str) -> bool {
    token.len() == 64
        && token
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn valid_network(network: &str) -> bool {
    !network.is_empty()
        && network.len() <= 32
        && network
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

fn valid_key(key: &str) -> bool {
    (8..=128).contains(&key.len())
        && key
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'))
}

impl<S: WithdrawalStore> WithdrawalService<S> {
    pub fn new(store: S) -> Self {
        Self { store }
    }

    /// IMP-P10-001–004: validates the request shape, converts the amount
    /// exactly at the asset's approved precision and asks the database for
    /// the binding quote. Never rounds.
    pub async fn quote(
        &self,
        customer: Uuid,
        session: &str,
        asset: &str,
        network: &str,
        recipient: &str,
        amount: &str,
    ) -> Result<Quote, WithdrawalError> {
        let precision = approved_precision(asset)
            .filter(|_| matches!(asset, "USDC" | "USDT"))
            .ok_or(WithdrawalError::UnsupportedRoute)?;
        let units = parse_decimal(amount, precision).map_err(|_| WithdrawalError::InvalidAmount)?;
        if units.is_zero() {
            return Err(WithdrawalError::InvalidAmount);
        }
        let network_ok = valid_network(network);
        let recipient = recipient.trim();
        let recipient_ok = !recipient.is_empty()
            && recipient.len() <= 128
            && recipient.bytes().all(|b| b.is_ascii_alphanumeric());
        if !network_ok {
            return Err(WithdrawalError::UnsupportedRoute);
        }
        if !recipient_ok {
            return Err(WithdrawalError::InvalidRecipient);
        }
        self.store
            .quote(customer, session, asset, network, recipient, units)
            .await
    }

    /// An on-chain internal transfer to another DeyPay customer: the same
    /// amount rules as a withdrawal; the database resolves the recipient's
    /// custodial address, the route and the actual fees.
    pub async fn quote_internal(
        &self,
        customer: Uuid,
        session: &str,
        recipient: Uuid,
        asset: &str,
        network: Option<&str>,
        amount: &str,
    ) -> Result<Quote, WithdrawalError> {
        let precision = approved_precision(asset)
            .filter(|_| matches!(asset, "USDC" | "USDT"))
            .ok_or(WithdrawalError::UnsupportedRoute)?;
        let units = parse_decimal(amount, precision).map_err(|_| WithdrawalError::InvalidAmount)?;
        if units.is_zero() {
            return Err(WithdrawalError::InvalidAmount);
        }
        if network.is_some_and(|network| !valid_network(network)) {
            return Err(WithdrawalError::UnsupportedRoute);
        }
        if recipient == customer {
            return Err(WithdrawalError::SelfTransfer);
        }
        self.store
            .quote_internal(customer, session, recipient, asset, network, units)
            .await
    }

    pub async fn custody_status(
        &self,
        customer: Uuid,
    ) -> Result<Vec<CustodyStatus>, WithdrawalError> {
        self.store.custody_status(customer).await
    }

    /// IMP-P10-005: the customer confirms the displayed terms; the token is
    /// returned once and only its digest is stored.
    pub async fn confirm(
        &self,
        customer: Uuid,
        session: &str,
        challenge: Uuid,
        token: String,
    ) -> Result<Proof, WithdrawalError> {
        if !valid_token(&token) {
            return Err(WithdrawalError::Unavailable);
        }
        let expires_at = self
            .store
            .confirm(customer, session, challenge, &proof_digest(&token))
            .await?;
        Ok(Proof { token, expires_at })
    }

    /// IMP-P10-005/006: accepts an authorized quote and reserves the total.
    pub async fn submit(
        &self,
        customer: Uuid,
        session: &str,
        idempotency_key: &str,
        token: &str,
        quote: Uuid,
    ) -> Result<Accepted, WithdrawalError> {
        if !valid_key(idempotency_key) {
            return Err(WithdrawalError::InvalidRequest);
        }
        if !valid_token(token) {
            return Err(WithdrawalError::AuthorizationInvalid);
        }
        self.store
            .submit(
                customer,
                session,
                idempotency_key,
                &proof_digest(token),
                quote,
            )
            .await
    }

    pub async fn cancel(
        &self,
        customer: Uuid,
        session: &str,
        withdrawal: Uuid,
    ) -> Result<Withdrawal, WithdrawalError> {
        self.store.cancel(customer, session, withdrawal).await
    }

    pub async fn history(
        &self,
        customer: Uuid,
        cursor: Option<Uuid>,
        limit: u32,
    ) -> Result<Vec<Withdrawal>, WithdrawalError> {
        if !(1..=MAX_PAGE).contains(&limit) {
            return Err(WithdrawalError::InvalidRequest);
        }
        self.store.withdrawals(customer, cursor, limit).await
    }

    pub async fn withdrawal(
        &self,
        customer: Uuid,
        id: Uuid,
    ) -> Result<Withdrawal, WithdrawalError> {
        self.store
            .withdrawal(customer, id)
            .await?
            .ok_or(WithdrawalError::NotFound)
    }

    pub async fn activity(
        &self,
        customer: Uuid,
        before: Option<(&str, Uuid)>,
        limit: u32,
        filter: &ActivityFilter,
    ) -> Result<Vec<Activity>, WithdrawalError> {
        if !(1..=MAX_PAGE).contains(&limit) || !filter.valid() {
            return Err(WithdrawalError::InvalidRequest);
        }
        if let Some((time, _)) = before
            && (time.len() > 40
                || !time
                    .bytes()
                    .all(|b| b.is_ascii_digit() || matches!(b, b'-' | b':' | b'.' | b'T' | b'Z')))
        {
            return Err(WithdrawalError::InvalidRequest);
        }
        self.store.activity(customer, before, limit, filter).await
    }
}

// ---------------------------------------------------------------------------
// Provider amounts: exact conversion of the provider's decimal numbers
// ---------------------------------------------------------------------------

/// The provider's decimal amount (`10`, `10.5`, `0.181067`, `1e-6`) in
/// accounting units, or `None` when it is not exactly representable at this
/// precision (never rounded).
pub fn provider_amount(text: &str, precision: Precision) -> Option<MinorUnits> {
    let text = text.trim();
    let (mantissa, exponent) = match text.find(['e', 'E']) {
        Some(at) => (&text[..at], text[at + 1..].parse::<i32>().ok()?),
        None => (text, 0),
    };
    let (whole, fraction) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    if (whole.is_empty() && fraction.is_empty())
        || !whole.bytes().all(|b| b.is_ascii_digit())
        || !fraction.bytes().all(|b| b.is_ascii_digit())
        || whole.len() + fraction.len() > 40
    {
        return None;
    }
    // digits × 10^(exponent − fraction length), scaled to accounting units.
    let digits = format!("{whole}{fraction}");
    let digits = digits.trim_start_matches('0');
    let shift = exponent - i32::try_from(fraction.len()).ok()? + i32::from(precision.decimals());
    if digits.is_empty() {
        return Some(MinorUnits::ZERO);
    }
    let value: u128 = digits.parse().ok()?;
    if shift >= 0 {
        MinorUnits::new(value)?.checked_scale_up(u32::try_from(shift).ok()?)
    } else {
        let divisor = 10_u128.checked_pow(u32::try_from(-shift).ok()?)?;
        if value.is_multiple_of(divisor) {
            MinorUnits::new(value / divisor)
        } else {
            None
        }
    }
}

/// The amount as the provider takes it: a plain decimal at the asset's
/// precision (for example `10.500000`).
pub fn provider_decimal(units: MinorUnits, precision: Precision) -> String {
    format_decimal(units, precision)
}

// ---------------------------------------------------------------------------
// IMP-P10-007–009: the withdrawal executor (provider side)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TaskKind {
    /// Reserved: decide and, when allowed, send.
    Submit,
    /// Submitted with the provider's reference: look it up.
    Lookup,
    /// Submitted without a known reference (uncertain): reconcile.
    Reconcile,
}

impl TaskKind {
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "SUBMIT" => Some(Self::Submit),
            "LOOKUP" => Some(Self::Lookup),
            "RECONCILE" => Some(Self::Reconcile),
            _ => None,
        }
    }
}

/// Work due for one withdrawal (`withdrawals.executor_work`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExecutionTask {
    pub withdrawal: Uuid,
    pub kind: TaskKind,
    pub external_wallet: String,
    pub funding_codes: Vec<String>,
    pub asset_code: String,
    pub chain_family: ChainFamily,
    pub recipient: String,
    pub amount: MinorUnits,
    pub precision: Precision,
    pub network_fee: MinorUnits,
    pub provider_reference: Option<String>,
    /// Seconds since the Unix epoch.
    pub submitted_at: Option<i64>,
}

/// What `withdrawals.begin_submission` decided.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SubmissionDecision {
    Submit { lease: Uuid },
    Wait(String),
    Hold(String),
    Done,
}

pub use deypay_providers::contracts::transfer::{Evidenced, ProviderTransfer, TransferProvider};

/// How a submission ended, as the executor records it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SubmissionResult {
    Accepted {
        reference: String,
        status: Option<String>,
        transaction_hash: Option<String>,
        explorer_url: Option<String>,
    },
    /// An explicit refusal: still reconciled before any release.
    Refused { code: String },
    /// Anything that may have reached the provider.
    Unknown { code: String },
}

/// A provider status lookup, as the executor records it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StatusResult {
    /// PROCESSING, SUCCEEDED, FAILED or NOT_FOUND.
    pub result: &'static str,
    pub provider_status: Option<String>,
    pub transaction_hash: Option<String>,
    pub explorer_url: Option<String>,
    pub transfer: Option<ProviderTransfer>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FeeTarget {
    pub asset_network: Uuid,
    pub asset_code: String,
    pub wallet: Option<String>,
    pub reference_amount: MinorUnits,
    pub precision: Precision,
}

pub trait ExecutionStore: Sync {
    fn work(
        &self,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<ExecutionTask>, WithdrawalError>> + Send;
    fn expire(&self, withdrawal: Uuid) -> impl Future<Output = Result<(), WithdrawalError>> + Send;
    fn begin_submission(
        &self,
        withdrawal: Uuid,
        provider_balance: Option<MinorUnits>,
        lease_seconds: u32,
    ) -> impl Future<Output = Result<SubmissionDecision, WithdrawalError>> + Send;
    fn record_submission(
        &self,
        withdrawal: Uuid,
        lease: Uuid,
        result: &SubmissionResult,
        observed: Option<&ProviderTransfer>,
        evidence: [u8; 32],
    ) -> impl Future<Output = Result<String, WithdrawalError>> + Send;
    fn record_status(
        &self,
        withdrawal: Uuid,
        result: &StatusResult,
        evidence: [u8; 32],
    ) -> impl Future<Output = Result<String, WithdrawalError>> + Send;
    /// `complete`: the history read reached the submission's window or the
    /// end of the wallet's history, with no record that could be the
    /// submission left unplaced in time (DEC-062). Only a complete read can
    /// support a release.
    fn record_reconciliation(
        &self,
        withdrawal: Uuid,
        matches: &[String],
        evidence: [u8; 32],
        complete: bool,
    ) -> impl Future<Output = Result<String, WithdrawalError>> + Send;
    /// The provider could not be read for this withdrawal (`stage` LOOKUP or
    /// RECONCILE): the next attempt waits on a durable back-off (DEC-062).
    fn record_work_failure(
        &self,
        withdrawal: Uuid,
        stage: &'static str,
        code: &'static str,
    ) -> impl Future<Output = Result<String, WithdrawalError>> + Send;
    fn fee_targets(&self) -> impl Future<Output = Result<Vec<FeeTarget>, WithdrawalError>> + Send;
    /// Provider wallets due a balance read: `(provider wallet, external id)`.
    fn provider_balance_targets(
        &self,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<(Uuid, String)>, WithdrawalError>> + Send;
    /// Records the provider's reported balances (never the ledger's).
    fn record_provider_balances(
        &self,
        provider_wallet: Uuid,
        entries: &[(String, String)],
        evidence: [u8; 32],
    ) -> impl Future<Output = Result<u32, WithdrawalError>> + Send;
    /// Provider wallets due a history page for missed incoming transfers,
    /// each with the page its durable checkpoint expects next.
    fn history_targets(
        &self,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<HistoryTarget>, WithdrawalError>> + Send;
    /// Records one history page's receipts as chain-inspection hints and
    /// advances the checkpoint in the same transaction.
    fn record_history_page(
        &self,
        provider_wallet: Uuid,
        page: u32,
        receipts: &[(&str, &str, Option<&str>)],
        has_more: bool,
        evidence: [u8; 32],
    ) -> impl Future<Output = Result<HistoryProgress, WithdrawalError>> + Send;
    /// The provider did not answer for the expected page: back off without
    /// moving the checkpoint.
    fn record_history_failure(
        &self,
        provider_wallet: Uuid,
        page: u32,
    ) -> impl Future<Output = Result<(), WithdrawalError>> + Send;
    /// The provider refused history reads on the account's plan: pause every
    /// wallet's history scan until the next entitlement check (DEC-061).
    fn record_history_restricted(
        &self,
        provider_wallet: Uuid,
        page: u32,
    ) -> impl Future<Output = Result<(), WithdrawalError>> + Send;
    fn record_fee_estimate(
        &self,
        asset_network: Uuid,
        fee_usd: &str,
        evidence: [u8; 32],
    ) -> impl Future<Output = Result<(), WithdrawalError>> + Send;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ExecutionReport {
    pub submitted: u32,
    pub waiting: u32,
    pub held: u32,
    pub uncertain: u32,
    pub looked_up: u32,
    pub reconciled: u32,
    pub estimates: u32,
    pub balances: u32,
    pub scans: u32,
    pub provider_errors: u32,
}

impl ExecutionReport {
    pub fn worked(&self) -> bool {
        self.submitted
            + self.looked_up
            + self.reconciled
            + self.held
            + self.estimates
            + self.balances
            + self.scans
            > 0
    }
}

/// History pages read for one wallet in one executor run.
pub const HISTORY_PAGES_PER_WALLET: u32 = 5;

/// A custodial wallet due a history page.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HistoryTarget {
    pub provider_wallet: Uuid,
    pub wallet: String,
    pub page: u32,
}

/// What the checkpoint did with a recorded page.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HistoryProgress {
    /// The pass continues at the next page.
    Continue,
    /// The pass finished.
    Complete,
    /// Not the page the checkpoint expected; nothing changed.
    Stale,
}

/// Classifies a provider lookup answer.
pub fn status_result(transfer: Option<&ProviderTransfer>) -> StatusResult {
    let Some(transfer) = transfer else {
        return StatusResult {
            result: "NOT_FOUND",
            provider_status: None,
            transaction_hash: None,
            explorer_url: None,
            transfer: None,
        };
    };
    let status = transfer.status.as_deref().map(str::to_ascii_lowercase);
    let result = match status.as_deref() {
        Some("successful") => "SUCCEEDED",
        Some("failed") => "FAILED",
        // processing, and anything undocumented, is never final.
        _ => "PROCESSING",
    };
    StatusResult {
        result,
        provider_status: status.filter(|s| {
            !s.is_empty() && s.len() <= 32 && s.bytes().all(|b| b.is_ascii_lowercase() || b == b'_')
        }),
        transaction_hash: transfer.transaction_hash.clone(),
        explorer_url: transfer.explorer_url.clone(),
        transfer: Some(transfer.clone()),
    }
}

fn same_address(family: ChainFamily, left: &str, right: &str) -> bool {
    match (
        family.canonical_address(left),
        family.canonical_address(right),
    ) {
        (Some(left), Some(right)) => left == right,
        _ => false,
    }
}

/// IMP-P10-009: provider references in the wallet's history that can be the
/// submission whose outcome was lost: an outgoing transfer of exactly this
/// amount of this token to this recipient, dated no earlier than five minutes
/// before the submission. Every such record is returned: the database
/// refuses to choose between several.
///
/// DEC-062: an undated record is never associated (it could be an older
/// transfer of the same amount); its presence makes the read incomplete
/// instead (`undated_send`), so nothing is released on it either.
pub fn matching_sends(task: &ExecutionTask, history: &[ProviderTransfer]) -> Vec<String> {
    let earliest = task.submitted_at.map(|time| time - 300);
    let mut found: Vec<String> = candidate_sends(task, history)
        .filter(|item| match (earliest, item.date) {
            (Some(earliest), Some(date)) => date >= earliest,
            (Some(_), None) => false,
            (None, _) => true,
        })
        .filter_map(|item| item.reference.as_deref().and_then(canonical_reference))
        .collect();
    found.sort();
    found.dedup();
    found
}

/// Whether the history holds an undated record that could be the submission.
pub fn undated_send(task: &ExecutionTask, history: &[ProviderTransfer]) -> bool {
    task.submitted_at.is_some() && candidate_sends(task, history).any(|item| item.date.is_none())
}

fn candidate_sends<'a>(
    task: &'a ExecutionTask,
    history: &'a [ProviderTransfer],
) -> impl Iterator<Item = &'a ProviderTransfer> + 'a {
    history
        .iter()
        .filter(|item| matches!(item.kind.as_deref(), Some("send" | "transfer")))
        .filter(|item| {
            item.receiver
                .as_deref()
                .is_some_and(|receiver| same_address(task.chain_family, receiver, &task.recipient))
        })
        .filter(|item| {
            let direct = item.asset.as_deref() == Some(task.asset_code.as_str())
                && item
                    .amount
                    .as_deref()
                    .and_then(|amount| provider_amount(amount, task.precision))
                    == Some(task.amount);
            let via_output = item.output.iter().any(|(code, amount)| {
                code == &task.asset_code
                    && provider_amount(amount, task.precision) == Some(task.amount)
            });
            direct || via_output
        })
}

/// A provider reference in canonical form (lowercase UUID), or None.
pub fn canonical_reference(text: &str) -> Option<String> {
    Uuid::try_parse(text).ok().map(|id| id.to_string())
}

pub struct WithdrawalExecutor<S, P> {
    store: S,
    provider: P,
    lease_seconds: u32,
}

impl<S: ExecutionStore, P: TransferProvider> WithdrawalExecutor<S, P> {
    pub fn new(store: S, provider: P, lease_seconds: u32) -> Self {
        Self {
            store,
            provider,
            lease_seconds,
        }
    }

    /// One pass over the due work, then any missing network-fee estimates.
    /// A provider failure on one withdrawal never holds back the others.
    pub async fn run_once(&self, limit: u32) -> Result<ExecutionReport, WithdrawalError> {
        let mut report = ExecutionReport::default();
        for task in self.store.work(limit).await? {
            match task.kind {
                TaskKind::Submit => self.submit(&task, &mut report).await?,
                TaskKind::Lookup => self.lookup(&task, &mut report).await?,
                TaskKind::Reconcile => self.reconcile(&task, &mut report).await?,
            }
        }
        for target in self.store.fee_targets().await? {
            let Some(wallet) = target.wallet.as_deref() else {
                continue;
            };
            let amount = provider_decimal(target.reference_amount, target.precision);
            match self
                .provider
                .fee_estimate(wallet, &target.asset_code, &amount)
                .await
            {
                Ok(answer) => {
                    self.store
                        .record_fee_estimate(target.asset_network, &answer.value, answer.sha256)
                        .await?;
                    report.estimates += 1;
                }
                Err(_) => report.provider_errors += 1,
            }
        }
        self.sync_balances(limit, &mut report).await?;
        self.scan_history(limit, &mut report).await?;
        Ok(report)
    }

    /// Reads each due wallet's balance from the provider. The observation is
    /// compared with chain and ledger by the database; it never changes the
    /// ledger.
    async fn sync_balances(
        &self,
        limit: u32,
        report: &mut ExecutionReport,
    ) -> Result<(), WithdrawalError> {
        for (provider_wallet, wallet) in self.store.provider_balance_targets(limit).await? {
            match self.provider.balance(&wallet).await {
                Ok(entries) => {
                    let evidence = balance_digest(provider_wallet, &entries);
                    self.store
                        .record_provider_balances(provider_wallet, &entries, evidence)
                        .await?;
                    report.balances += 1;
                }
                Err(_) => report.provider_errors += 1,
            }
        }
        Ok(())
    }

    /// Missed-webhook recovery: reads each due wallet's history from its
    /// durable checkpoint, at most `HISTORY_PAGES_PER_WALLET` pages per wallet
    /// and `limit` pages per run. A reported receipt is only a hint; the chain
    /// lane decides whether a transfer exists, and only the deposit pipeline
    /// credits.
    async fn scan_history(
        &self,
        limit: u32,
        report: &mut ExecutionReport,
    ) -> Result<(), WithdrawalError> {
        let mut budget = limit.max(1);
        for target in self.store.history_targets(limit).await? {
            let mut page = target.page;
            for _ in 0..HISTORY_PAGES_PER_WALLET {
                if budget == 0 {
                    return Ok(());
                }
                budget -= 1;
                let answer = match self.provider.history(&target.wallet, page).await {
                    Ok(answer) => answer,
                    Err(error) if error.kind == ProviderErrorKind::SubscriptionRestricted => {
                        // The account's plan, not this wallet: one pause for all.
                        report.provider_errors += 1;
                        self.store
                            .record_history_restricted(target.provider_wallet, page)
                            .await?;
                        return Ok(());
                    }
                    Err(_) => {
                        report.provider_errors += 1;
                        self.store
                            .record_history_failure(target.provider_wallet, page)
                            .await?;
                        break;
                    }
                };
                let (transfers, has_more) = &answer.value;
                let receipts: Vec<_> = history_receipts(transfers).collect();
                let progress = self
                    .store
                    .record_history_page(
                        target.provider_wallet,
                        page,
                        &receipts,
                        *has_more,
                        answer.sha256,
                    )
                    .await?;
                report.scans += 1;
                match progress {
                    HistoryProgress::Continue => page += 1,
                    HistoryProgress::Complete | HistoryProgress::Stale => break,
                }
            }
        }
        Ok(())
    }

    async fn submit(
        &self,
        task: &ExecutionTask,
        report: &mut ExecutionReport,
    ) -> Result<(), WithdrawalError> {
        // One provider read across catalog-verified routes of the authorized stablecoin.
        let balance = match self.provider.balance(&task.external_wallet).await {
            Ok(entries) => funding_balance(task, &entries),
            Err(_) => {
                report.provider_errors += 1;
                None
            }
        };
        let lease = match self
            .store
            .begin_submission(task.withdrawal, balance, self.lease_seconds)
            .await?
        {
            SubmissionDecision::Submit { lease } => lease,
            SubmissionDecision::Wait(_) => {
                report.waiting += 1;
                return Ok(());
            }
            SubmissionDecision::Hold(_) => {
                report.held += 1;
                return Ok(());
            }
            SubmissionDecision::Done => return Ok(()),
        };
        let amount = provider_decimal(task.amount, task.precision);
        let (result, observed, evidence) = match self
            .provider
            .transfer(
                &task.external_wallet,
                &task.asset_code,
                &task.recipient,
                &amount,
            )
            .await
        {
            Ok(answer) => match answer
                .value
                .reference
                .as_deref()
                .and_then(canonical_reference)
            {
                Some(reference) => (
                    SubmissionResult::Accepted {
                        reference,
                        status: answer.value.status.as_ref().map(|s| s.to_ascii_lowercase()),
                        transaction_hash: answer.value.transaction_hash.clone(),
                        explorer_url: answer.value.explorer_url.clone(),
                    },
                    Some(answer.value),
                    answer.sha256,
                ),
                // Accepted without a usable reference: the outcome is unknown.
                None => (
                    SubmissionResult::Unknown {
                        code: "PROVIDER_REFERENCE_MISSING".into(),
                    },
                    Some(answer.value),
                    answer.sha256,
                ),
            },
            Err(error) => (submission_failure(&error), None, [0u8; 32]),
        };
        let evidence = if evidence == [0u8; 32] {
            failure_digest(task.withdrawal, &result)
        } else {
            evidence
        };
        match &result {
            SubmissionResult::Accepted { .. } => report.submitted += 1,
            _ => report.uncertain += 1,
        }
        self.store
            .record_submission(task.withdrawal, lease, &result, observed.as_ref(), evidence)
            .await?;
        Ok(())
    }

    async fn lookup(
        &self,
        task: &ExecutionTask,
        report: &mut ExecutionReport,
    ) -> Result<(), WithdrawalError> {
        let Some(reference) = task.provider_reference.as_deref() else {
            return Ok(());
        };
        match self.provider.lookup(&task.external_wallet, reference).await {
            Ok(answer) => {
                if let Some(found) = &answer.value
                    && found
                        .reference
                        .as_deref()
                        .and_then(canonical_reference)
                        .as_deref()
                        != Some(reference)
                {
                    // The provider answered for another transfer: never applied.
                    report.provider_errors += 1;
                    self.store
                        .record_work_failure(
                            task.withdrawal,
                            "LOOKUP",
                            "PROVIDER_ANSWERED_OTHER_TRANSFER",
                        )
                        .await?;
                    return Ok(());
                }
                let result = status_result(answer.value.as_ref());
                self.store
                    .record_status(task.withdrawal, &result, answer.sha256)
                    .await?;
                report.looked_up += 1;
            }
            Err(error)
                if error.kind == ProviderErrorKind::NotFound
                    && error.delivery == Delivery::Answered =>
            {
                let result = status_result(None);
                self.store
                    .record_status(
                        task.withdrawal,
                        &result,
                        failure_digest(
                            task.withdrawal,
                            &SubmissionResult::Unknown {
                                code: "NOT_FOUND".into(),
                            },
                        ),
                    )
                    .await?;
                report.looked_up += 1;
            }
            Err(_) => {
                report.provider_errors += 1;
                self.store
                    .record_work_failure(task.withdrawal, "LOOKUP", "PROVIDER_LOOKUP_FAILED")
                    .await?;
            }
        }
        Ok(())
    }

    async fn reconcile(
        &self,
        task: &ExecutionTask,
        report: &mut ExecutionReport,
    ) -> Result<(), WithdrawalError> {
        self.store.expire(task.withdrawal).await?;
        let mut history = Vec::new();
        let mut digest = sha2_concat_start();
        // Five pages per pass; a read that ends before the submission's
        // window (or the wallet's last page) is incomplete, never proof
        // that the submission was not executed.
        let mut complete = false;
        for page in 1..=5 {
            match self.provider.history(&task.external_wallet, page).await {
                Ok(answer) => {
                    digest.extend_from_slice(&answer.sha256);
                    let (items, more) = answer.value;
                    let reached_window = task.submitted_at.is_some_and(|submitted| {
                        items
                            .iter()
                            .any(|item| item.date.is_some_and(|date| date < submitted - 300))
                    });
                    history.extend(items);
                    if !more || reached_window {
                        complete = true;
                        break;
                    }
                }
                Err(_) => {
                    report.provider_errors += 1;
                    self.store
                        .record_work_failure(
                            task.withdrawal,
                            "RECONCILE",
                            "PROVIDER_HISTORY_FAILED",
                        )
                        .await?;
                    return Ok(());
                }
            }
        }
        let matches = matching_sends(task, &history);
        let complete = complete && !undated_send(task, &history);
        self.store
            .record_reconciliation(task.withdrawal, &matches, sha256(&digest), complete)
            .await?;
        report.reconciled += 1;
        Ok(())
    }
}

/// The incoming transfers worth a chain inspection: reported as received,
/// not reported failed, with an asset and a transaction hash.
pub fn history_receipts(
    history: &[ProviderTransfer],
) -> impl Iterator<Item = (&str, &str, Option<&str>)> {
    history
        .iter()
        .filter(|t| t.kind.as_deref() == Some("receive") && t.status.as_deref() != Some("failed"))
        .filter_map(|t| {
            Some((
                t.asset.as_deref()?,
                t.transaction_hash.as_deref()?,
                t.receiver.as_deref(),
            ))
        })
}

/// The balance endpoint is read through a parsed breakdown, so the evidence
/// is the digest of exactly what was recorded, bound to the wallet.
fn balance_digest(provider_wallet: Uuid, entries: &[(String, String)]) -> [u8; 32] {
    let mut text = format!("deypay/provider-balance/v1/{provider_wallet}");
    for (asset, amount) in entries {
        text.push('\n');
        text.push_str(asset);
        text.push('=');
        text.push_str(amount);
    }
    sha256(text.as_bytes())
}

fn sha2_concat_start() -> Vec<u8> {
    b"deypay/withdrawal/reconciliation/v1".to_vec()
}

fn sha256(bytes: &[u8]) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    Sha256::digest(bytes).into()
}

/// Evidence for an outcome without a provider body: the digest of what was
/// learned, bound to the withdrawal.
fn failure_digest(withdrawal: Uuid, result: &SubmissionResult) -> [u8; 32] {
    sha256(format!("deypay/withdrawal/submission/{withdrawal}/{result:?}").as_bytes())
}

fn funding_balance(task: &ExecutionTask, entries: &[(String, String)]) -> Option<MinorUnits> {
    let mut seen = std::collections::HashSet::new();
    let mut total = MinorUnits::ZERO;
    for (code, value) in entries {
        if task.funding_codes.contains(code) {
            if !seen.insert(code) {
                return None;
            }
            total = total.checked_add(provider_amount_floor(value, task.precision)?)?;
        }
    }
    Some(total)
}

/// The provider balance rounded down to accounting units (a pre-flight only).
fn provider_amount_floor(text: &str, precision: Precision) -> Option<MinorUnits> {
    let text = text.trim();
    if text.contains(['e', 'E']) {
        return provider_amount(text, precision);
    }
    let (whole, fraction) = text.split_once('.').unwrap_or((text, ""));
    let places = usize::from(precision.decimals());
    let kept: String = fraction.chars().take(places).collect();
    let trimmed = if kept.is_empty() {
        whole.to_owned()
    } else {
        format!("{whole}.{kept}")
    };
    provider_amount(&trimmed, precision)
}

/// A submission failure classified by what it proves.
pub fn submission_failure(error: &ProviderError) -> SubmissionResult {
    let code = match error.kind {
        ProviderErrorKind::InvalidRequest => "PROVIDER_INVALID_REQUEST",
        ProviderErrorKind::Authentication => "PROVIDER_AUTHENTICATION",
        ProviderErrorKind::Authorization => "PROVIDER_AUTHORIZATION",
        ProviderErrorKind::NotFound => "PROVIDER_NOT_FOUND",
        ProviderErrorKind::RateLimited => "PROVIDER_RATE_LIMITED",
        ProviderErrorKind::Rejected => "PROVIDER_REJECTED",
        ProviderErrorKind::InvalidResponse => "PROVIDER_INVALID_RESPONSE",
        ProviderErrorKind::Configuration => "PROVIDER_CONFIGURATION",
        ProviderErrorKind::UnsupportedCapability => "PROVIDER_UNSUPPORTED",
        _ => "PROVIDER_UNAVAILABLE",
    }
    .to_owned();
    // Only an answered, explicit refusal is a refusal; everything else may
    // have moved money.
    match (error.delivery, error.kind) {
        (
            Delivery::Answered,
            ProviderErrorKind::InvalidRequest
            | ProviderErrorKind::Authentication
            | ProviderErrorKind::Authorization
            | ProviderErrorKind::NotFound,
        ) => SubmissionResult::Refused { code },
        _ => SubmissionResult::Unknown { code },
    }
}

// ---------------------------------------------------------------------------
// IMP-P10-010–012: the chain verifier
// ---------------------------------------------------------------------------

/// A withdrawal whose transaction needs chain evidence (`withdrawals.chain_work`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChainTask {
    pub withdrawal: Uuid,
    pub network: String,
    pub chain_family: ChainFamily,
    pub transaction_hash: String,
    pub token_contract: String,
    pub recipient: String,
    pub amount_base_units: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChainVerdict {
    /// Final, and it transfers exactly the amount of the token to the recipient.
    Confirmed {
        transfer_index: String,
        block: String,
    },
    Pending,
    Failed,
    /// Final without a matching transfer.
    Mismatch,
    NotFound,
}

impl ChainVerdict {
    pub const fn as_db(&self) -> &'static str {
        match self {
            Self::Confirmed { .. } => "CONFIRMED",
            Self::Pending => "PENDING",
            Self::Failed => "FAILED",
            Self::Mismatch => "MISMATCH",
            Self::NotFound => "NOT_FOUND",
        }
    }
}

impl ChainTask {
    pub fn target(&self) -> VerificationTarget {
        VerificationTarget {
            deposit: self.withdrawal,
            network: self.network.clone(),
            chain_family: self.chain_family,
            transaction_hash: self.transaction_hash.clone(),
            transfer_index: None,
            token_contract: self.token_contract.clone(),
            recipient: self.recipient.clone(),
            memo: None,
            amount_base_units: self.amount_base_units.clone(),
        }
    }
}

/// What the chain evidence means for this withdrawal. The source already
/// limits the transfers to the recipient; the token and exact amount must
/// match too.
pub fn chain_verdict(task: &ChainTask, report: &ChainReport) -> ChainVerdict {
    match report {
        ChainReport::Failed => ChainVerdict::Failed,
        ChainReport::NotFound => ChainVerdict::NotFound,
        ChainReport::Included {
            transfers,
            transaction_final,
        } => {
            let matching = transfers.iter().find(|transfer| {
                same_address(
                    task.chain_family,
                    &transfer.token_contract,
                    &task.token_contract,
                ) && same_address(task.chain_family, &transfer.recipient, &task.recipient)
                    && transfer.amount_base_units == task.amount_base_units
            });
            match matching {
                Some(transfer) if transfer.finalized => ChainVerdict::Confirmed {
                    transfer_index: transfer.transfer_index.clone(),
                    block: transfer.block_reference.clone(),
                },
                Some(_) => ChainVerdict::Pending,
                None if *transaction_final => ChainVerdict::Mismatch,
                None => ChainVerdict::Pending,
            }
        }
    }
}

/// A custody address to read (`withdrawals.custody_balance_targets`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BalanceTarget {
    pub provider_wallet: Uuid,
    pub asset_network: Uuid,
    pub network: String,
    pub chain_family: ChainFamily,
    pub address: String,
    pub token_contract: String,
}

/// A finalized token balance read from the chain.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BalanceEvidence {
    pub base_units: String,
    pub block_reference: String,
    pub evidence_reference: String,
    pub sha256: [u8; 32],
    /// Seconds since the Unix epoch.
    pub observed_at: i64,
}

/// Token balances at finalized state, from the same approved chain source.
pub trait BalanceSource: Sync {
    fn serves_balances(&self, network: &str) -> bool;
    fn token_balance(
        &self,
        target: &BalanceTarget,
    ) -> impl Future<Output = Result<BalanceEvidence, SourceError>> + Send;
}

pub trait VerificationStore: Sync {
    fn chain_work(
        &self,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<ChainTask>, WithdrawalError>> + Send;
    fn record_chain_result(
        &self,
        withdrawal: Uuid,
        verdict: &ChainVerdict,
        evidence: &ChainEvidence,
    ) -> impl Future<Output = Result<String, WithdrawalError>> + Send;
    fn balance_targets(
        &self,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<BalanceTarget>, WithdrawalError>> + Send;
    fn record_balance(
        &self,
        target: &BalanceTarget,
        evidence: &BalanceEvidence,
    ) -> impl Future<Output = Result<(), WithdrawalError>> + Send;
    /// No chain source could inspect this withdrawal's transfer: the next
    /// check waits on a durable back-off (DEC-062).
    fn record_work_failure(
        &self,
        withdrawal: Uuid,
        code: &'static str,
    ) -> impl Future<Output = Result<String, WithdrawalError>> + Send;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct VerifierReport {
    pub settled: u32,
    pub verdicts: u32,
    pub balances: u32,
    pub unanswered: u32,
    pub unserved: u32,
}

impl VerifierReport {
    pub fn worked(&self) -> bool {
        self.verdicts + self.balances > 0
    }
}

pub struct WithdrawalVerifier<S, C> {
    store: S,
    sources: Vec<C>,
}

impl<S: VerificationStore, C: ChainTransferSource + BalanceSource> WithdrawalVerifier<S, C> {
    pub fn new(store: S, sources: Vec<C>) -> Self {
        Self { store, sources }
    }

    pub async fn run_once(&self, limit: u32) -> Result<VerifierReport, WithdrawalError> {
        let mut report = VerifierReport::default();
        for task in self.store.chain_work(limit).await? {
            let Some(source) = self.sources.iter().find(|s| s.serves(&task.network)) else {
                report.unserved += 1;
                self.store
                    .record_work_failure(task.withdrawal, "CHAIN_SOURCE_NOT_CONFIGURED")
                    .await?;
                continue;
            };
            let Ok(evidence) = source.inspect(&task.target()).await else {
                report.unanswered += 1;
                self.store
                    .record_work_failure(task.withdrawal, "CHAIN_SOURCE_UNAVAILABLE")
                    .await?;
                continue;
            };
            let verdict = chain_verdict(&task, &evidence.report);
            let outcome = self
                .store
                .record_chain_result(task.withdrawal, &verdict, &evidence)
                .await?;
            report.verdicts += 1;
            if outcome == "COMPLETED" {
                report.settled += 1;
            }
        }
        for target in self.store.balance_targets(limit).await? {
            let Some(source) = self
                .sources
                .iter()
                .find(|s| s.serves_balances(&target.network))
            else {
                report.unserved += 1;
                continue;
            };
            match source.token_balance(&target).await {
                Ok(evidence) => {
                    self.store.record_balance(&target, &evidence).await?;
                    report.balances += 1;
                }
                Err(_) => report.unanswered += 1,
            }
        }
        Ok(report)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SIX: Precision = match Precision::new(6) {
        Some(precision) => precision,
        None => panic!("six decimals"),
    };

    fn units(value: u128) -> MinorUnits {
        MinorUnits::new(value).unwrap()
    }

    #[test]
    fn provider_amounts_convert_exactly_or_not_at_all() {
        for (text, expected) in [
            ("10", Some(10_000_000)),
            ("10.5", Some(10_500_000)),
            ("10.500000", Some(10_500_000)),
            ("0.181067", Some(181_067)),
            ("1e-6", Some(1)),
            ("1.5E1", Some(15_000_000)),
            ("0", Some(0)),
            ("0.0000001", None),
            ("1e-7", None),
            ("-1", None),
            ("1,000", None),
            ("", None),
            ("abc", None),
        ] {
            assert_eq!(provider_amount(text, SIX), expected.map(units), "{text}");
        }
        assert_eq!(provider_decimal(units(10_500_000), SIX), "10.500000");
        assert_eq!(
            provider_amount_floor("12.3456789", SIX),
            Some(units(12_345_678))
        );
        assert_eq!(provider_amount_floor("7", SIX), Some(units(7_000_000)));
    }

    #[test]
    fn unified_preflight_counts_only_verified_asset_routes_once() {
        let mut t = task();
        t.funding_codes.push("solana:usdc".into());
        let mut balances = vec![
            ("polygon:usdc".into(), "2".into()),
            ("solana:usdc".into(), "1".into()),
            ("polygon:usdt".into(), "8".into()),
        ];
        assert_eq!(funding_balance(&t, &balances), Some(units(3_000_000)));
        balances.push(balances[0].clone());
        assert_eq!(funding_balance(&t, &balances), None);
    }

    fn task() -> ExecutionTask {
        ExecutionTask {
            withdrawal: Uuid::from_u128(1),
            kind: TaskKind::Reconcile,
            external_wallet: "68d4f2a91eb37c15b8e3a4f7".into(),
            funding_codes: vec!["polygon:usdc".into()],
            asset_code: "polygon:usdc".into(),
            chain_family: ChainFamily::Evm,
            recipient: "0x2c7536e3605d9c16a7a3d7b1898e529396a65c23".into(),
            amount: units(10_000_000),
            precision: SIX,
            network_fee: units(200_000),
            provider_reference: None,
            submitted_at: Some(1_000_000),
        }
    }

    fn send(reference: u128, receiver: &str, amount: &str, date: Option<i64>) -> ProviderTransfer {
        ProviderTransfer {
            reference: Some(Uuid::from_u128(reference).to_string()),
            kind: Some("send".into()),
            status: Some("processing".into()),
            asset: Some("polygon:usdc".into()),
            amount: Some(amount.into()),
            receiver: Some(receiver.into()),
            date,
            ..ProviderTransfer::default()
        }
    }

    #[test]
    fn a_lost_submission_is_matched_only_by_token_recipient_amount_and_time() {
        let recipient = "0x2C7536E3605D9C16a7a3D7b1898e529396a65c23";
        let history = vec![
            send(1, recipient, "10", Some(1_000_100)),
            // Too early, other amount, other recipient, other token, a receive.
            send(2, recipient, "10", Some(999_000)),
            send(3, recipient, "10.000001", Some(1_000_100)),
            send(
                4,
                "0x7e5f4552091a69125d5dfcb7b8c2659029395bdf",
                "10",
                Some(1_000_100),
            ),
            ProviderTransfer {
                asset: Some("polygon:usdt".into()),
                ..send(5, recipient, "10", Some(1_000_100))
            },
            ProviderTransfer {
                kind: Some("receive".into()),
                ..send(6, recipient, "10", Some(1_000_100))
            },
        ];
        assert_eq!(
            matching_sends(&task(), &history),
            vec![Uuid::from_u128(1).to_string()]
        );
        assert!(!undated_send(&task(), &history));
        // Two candidates are both returned; the database refuses to choose.
        let mut twice = history.clone();
        twice.push(send(7, recipient, "10.0", Some(1_000_200)));
        assert_eq!(matching_sends(&task(), &twice).len(), 2);
        // DEC-062: an undated record is never associated, and it makes the
        // read incomplete, so nothing is released on it either.
        let mut undated = history.clone();
        undated.push(send(9, recipient, "10", None));
        assert_eq!(
            matching_sends(&task(), &undated),
            vec![Uuid::from_u128(1).to_string()]
        );
        assert!(undated_send(&task(), &undated));
        // The output assets of a detailed record match as well.
        let detailed = ProviderTransfer {
            asset: None,
            amount: None,
            output: vec![("polygon:usdc".into(), "10".into())],
            ..send(8, recipient, "0", Some(1_000_100))
        };
        assert_eq!(
            matching_sends(&task(), &[detailed]),
            vec![Uuid::from_u128(8).to_string()]
        );
    }

    #[test]
    fn only_explicit_answered_refusals_count_as_refusals() {
        let refused = ProviderError::new(ProviderErrorKind::InvalidRequest, Delivery::Answered);
        assert!(matches!(
            submission_failure(&refused),
            SubmissionResult::Refused { .. }
        ));
        for error in [
            ProviderError::new(ProviderErrorKind::InvalidRequest, Delivery::Uncertain),
            ProviderError::new(ProviderErrorKind::Unavailable, Delivery::Answered),
            ProviderError::new(ProviderErrorKind::RateLimited, Delivery::Answered),
            ProviderError::new(ProviderErrorKind::InvalidResponse, Delivery::Answered),
            ProviderError::new(ProviderErrorKind::Unavailable, Delivery::Uncertain),
        ] {
            assert!(
                matches!(submission_failure(&error), SubmissionResult::Unknown { .. }),
                "{error:?}"
            );
        }
    }

    #[test]
    fn provider_statuses_are_final_only_when_documented() {
        let with = |status: &str| ProviderTransfer {
            status: Some(status.into()),
            ..ProviderTransfer::default()
        };
        assert_eq!(status_result(Some(&with("successful"))).result, "SUCCEEDED");
        assert_eq!(status_result(Some(&with("FAILED"))).result, "FAILED");
        assert_eq!(
            status_result(Some(&with("processing"))).result,
            "PROCESSING"
        );
        assert_eq!(status_result(Some(&with("reversed"))).result, "PROCESSING");
        assert_eq!(status_result(None).result, "NOT_FOUND");
    }

    fn chain_task() -> ChainTask {
        ChainTask {
            withdrawal: Uuid::from_u128(9),
            network: "polygon".into(),
            chain_family: ChainFamily::Evm,
            transaction_hash: format!("0x{}", "ab".repeat(32)),
            token_contract: "0x3c499c542cef5e3811e1192ce70d8cc03d5c3359".into(),
            recipient: "0x2c7536e3605d9c16a7a3d7b1898e529396a65c23".into(),
            amount_base_units: "10000000".into(),
        }
    }

    fn transfer(amount: &str, finalized: bool) -> ChainTransfer {
        ChainTransfer {
            transfer_index: "log:3".into(),
            token_contract: "0x3C499c542cEF5E3811e1192ce70d8cC03d5c3359".into(),
            recipient: "0x2c7536e3605d9c16a7a3d7b1898e529396a65c23".into(),
            memo: None,
            amount_base_units: amount.into(),
            block_reference: "70000000".into(),
            confirmations: None,
            finalized,
        }
    }

    #[test]
    fn only_a_final_exact_transfer_confirms_a_withdrawal() {
        let included = |transfers, transaction_final| ChainReport::Included {
            transfers,
            transaction_final,
        };
        assert_eq!(
            chain_verdict(
                &chain_task(),
                &included(vec![transfer("10000000", true)], true)
            ),
            ChainVerdict::Confirmed {
                transfer_index: "log:3".into(),
                block: "70000000".into()
            }
        );
        assert_eq!(
            chain_verdict(
                &chain_task(),
                &included(vec![transfer("10000000", false)], false)
            ),
            ChainVerdict::Pending
        );
        assert_eq!(
            chain_verdict(
                &chain_task(),
                &included(vec![transfer("9999999", true)], true)
            ),
            ChainVerdict::Mismatch
        );
        assert_eq!(
            chain_verdict(&chain_task(), &included(vec![], false)),
            ChainVerdict::Pending
        );
        assert_eq!(
            chain_verdict(&chain_task(), &ChainReport::Failed),
            ChainVerdict::Failed
        );
        assert_eq!(
            chain_verdict(&chain_task(), &ChainReport::NotFound),
            ChainVerdict::NotFound
        );
    }

    #[test]
    fn proofs_are_stored_only_as_digests() {
        let token = "a".repeat(64);
        assert_eq!(proof_digest(&token).len(), 64);
        assert_ne!(proof_digest(&token), token);
        assert!(valid_token(&token));
        assert!(!valid_token("A"));
        assert!(valid_key("withdrawal-0001"));
        assert!(!valid_key("short"));
        assert!(!valid_key("has space here"));
    }

    #[test]
    fn only_reported_receipts_with_a_hash_become_recovery_hints() {
        let entry = |kind: &str, status: &str, hash: Option<&str>| ProviderTransfer {
            kind: Some(kind.into()),
            status: Some(status.into()),
            asset: Some("usdc_polygon".into()),
            transaction_hash: hash.map(Into::into),
            receiver: Some("0x7e5f4552091a69125d5dfcb7b8c2659029395bdf".into()),
            ..ProviderTransfer::default()
        };
        let history = [
            entry("receive", "successful", Some("0xaa")),
            entry("receive", "processing", Some("0xbb")),
            entry("receive", "failed", Some("0xcc")),
            entry("receive", "successful", None),
            entry("send", "successful", Some("0xdd")),
        ];
        let hints: Vec<_> = history_receipts(&history)
            .map(|(_, hash, _)| hash)
            .collect();
        assert_eq!(hints, ["0xaa", "0xbb"]);
    }

    #[test]
    fn balance_evidence_is_bound_to_the_wallet_and_the_amounts() {
        let entries = vec![("usdc_polygon".to_owned(), "1.5".to_owned())];
        let a = balance_digest(Uuid::nil(), &entries);
        assert_eq!(a, balance_digest(Uuid::nil(), &entries));
        assert_ne!(a, balance_digest(Uuid::from_u128(1), &entries));
        assert_ne!(
            a,
            balance_digest(Uuid::nil(), &[("usdc_polygon".into(), "1.50".into())])
        );
    }
}
