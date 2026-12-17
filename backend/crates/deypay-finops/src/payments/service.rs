//! Fiat on-ramp, off-ramp, Pay Anyone and stablecoin conversion (Batch 2).
//!
//! The rules live in PostgreSQL (migration
//! `202612090002_payments_and_conversion.sql`): pricing, the immutable quote
//! and its confirmation, the reservation, the developer fee and its revenue
//! recipient, the order state machine, the funding transfer and every
//! ledger posting. This module orchestrates the three roles around them:
//!
//! * [`PaymentService`]: the customer API, always for the authenticated
//!   customer and the digest of that customer's session. It never talks to a
//!   provider: quotes and account checks are queued for the executor and
//!   read back.
//! * [`PaymentExecutor`]: the provider-facing worker (the withdrawal
//!   executor's login and key). It answers queued reads, initiates each
//!   accepted order once, looks lost or open orders up by DEYPAY's
//!   reference, walks the payment history for recovery and reads the company
//!   revenue wallet. It never posts to the ledger itself.
//! * [`RevenueVerifier`]: the chain-facing worker. A revenue receipt counts
//!   only on final chain evidence of exactly its amount to the recipient.
use crate::deposits::service::{
    ChainEvidence, ChainReport, ChainTransferSource, VerificationTarget,
};
use crate::withdrawals::service::ChainFamily;
use deypay_providers::contracts::operations::{Delivery, ProviderError, ProviderErrorKind};
use deypay_providers::contracts::payments::{
    BankAccount, DeveloperFee, FiatRoute, InitiateRequest, PaymentProvider, QuoteRequest,
    is_decimal,
};
use deypay_providers::contracts::transfer::{ProviderTransfer, TransferProvider};
use serde_json::{Map, Value};
use std::future::Future;
use uuid::Uuid;

pub const MAX_PAGE: u32 = 100;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PaymentError {
    InvalidRequest,
    InvalidAmount,
    UnsupportedRoute,
    /// The beneficiary is unknown, removed, stale or not the customer's own.
    BeneficiaryInvalid,
    NotEnabled,
    PricingNotConfigured,
    /// The company revenue recipient is missing or unverified: fee-bearing
    /// payments are closed.
    RevenueUnavailable,
    QuoteExpired,
    ProviderDeclined,
    ProviderUnavailable,
    /// The provider refused DEYPAY's own access (authentication or plan):
    /// nothing a customer can change (DEC-057).
    ProviderNotPermitted,
    /// The provider answered, but its figures cannot be used (DEC-057).
    ProviderAnswerUnusable,
    /// No provider answer arrived in time (DEC-057).
    ProviderTimeout,
    /// The provider has no rate for this route right now (its quote 404).
    RateUnavailable,
    /// Outside the provider's payout band for the corridor (DEC-058), with
    /// the bound as DEYPAY recorded it, in millionths of a US dollar.
    BelowProviderMinimum(Option<u64>),
    AboveProviderMaximum(Option<u64>),
    /// No worker picked the quote up in time: DEYPAY's own queue (DEC-057).
    QueueDelayed,
    /// DEYPAY's quote limits, or the provider limiting DEYPAY's key; with the
    /// provider's Retry-After in seconds when it gave one.
    RateLimited(Option<u32>),
    AccountNotVerified,
    NotFound,
    IdempotencyConflict,
    KycRequired,
    Restricted,
    AuthorizationInvalid,
    LimitExceeded,
    InsufficientFunds,
    NoCustodialWallet,
    /// An open custody shortfall holds this balance for review.
    CustodyReview,
    SessionInvalid,
    /// The payment can no longer be reported as sent, or reported (DEC-059).
    NotDeclarable,
    /// A payment issue is already open for this payment (DEC-059).
    IssueAlreadyOpen,
    Busy,
    Unavailable,
    Corrupt,
}

impl PaymentError {
    /// The SQLSTATE raised by the payment functions.
    pub fn from_sqlstate(code: Option<&str>) -> Self {
        match code {
            Some("PY001" | "WD001" | "22P02" | "22007" | "22008" | "23514") => Self::InvalidRequest,
            Some("PY002" | "WD002") => Self::InvalidAmount,
            Some("PY003" | "WD003") => Self::UnsupportedRoute,
            Some("PY004") => Self::BeneficiaryInvalid,
            Some("PY005" | "WD006" | "LE010" | "LE015") => Self::NotEnabled,
            Some("PY006" | "WD011" | "WD013") => Self::PricingNotConfigured,
            Some("PY007") => Self::RevenueUnavailable,
            Some("PY008" | "WD017") => Self::QuoteExpired,
            Some("PY009") => Self::ProviderDeclined,
            Some("PY010") => Self::ProviderUnavailable,
            Some("PY011") => Self::RateLimited(None),
            Some("PY012") => Self::AccountNotVerified,
            Some("PY013" | "WD020") => Self::NotFound,
            Some("PY014" | "WD010") => Self::IdempotencyConflict,
            Some("PY015") => Self::ProviderNotPermitted,
            Some("PY016") => Self::ProviderAnswerUnusable,
            Some("PY017") => Self::ProviderTimeout,
            Some("PY018") => Self::Busy,
            Some("PY019") => Self::QueueDelayed,
            Some("PY020") => Self::RateUnavailable,
            Some("PY021") => Self::BelowProviderMinimum(None),
            Some("PY022") => Self::AboveProviderMaximum(None),
            Some("PY023") => Self::NotDeclarable,
            Some("PY024") => Self::IssueAlreadyOpen,
            Some("WD007") => Self::KycRequired,
            Some("WD008" | "LE009" | "LE003") => Self::Restricted,
            Some("WD009") => Self::AuthorizationInvalid,
            Some("WD014" | "LE014") => Self::LimitExceeded,
            Some("WD016" | "LE002") => Self::InsufficientFunds,
            Some("WD021") => Self::NoCustodialWallet,
            Some("WD024") => Self::CustodyReview,
            Some("TR015") => Self::SessionInvalid,
            Some("55P03" | "40P01" | "40001" | "23505") => Self::Busy,
            _ => Self::Unavailable,
        }
    }
}

/// The four customer payment kinds, as the database names them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PaymentKind {
    Onramp,
    Offramp,
    PayAnyone,
    Conversion,
}

impl PaymentKind {
    pub const fn as_db(self) -> &'static str {
        match self {
            Self::Onramp => "ONRAMP",
            Self::Offramp => "OFFRAMP",
            Self::PayAnyone => "PAY_ANYONE",
            Self::Conversion => "CONVERSION",
        }
    }
}

/// Exact minor units at a precision, formatted as plain decimal text.
pub fn format_minor(minor: &str, precision: i16) -> Option<String> {
    let negative = minor.starts_with('-');
    let digits = minor.strip_prefix('-').unwrap_or(minor);
    if digits.is_empty()
        || !digits.bytes().all(|b| b.is_ascii_digit())
        || !(0..=18).contains(&precision)
    {
        return None;
    }
    let precision = precision as usize;
    let padded = format!("{digits:0>width$}", width = precision + 1);
    let (whole, fraction) = padded.split_at(padded.len() - precision);
    let whole = whole.trim_start_matches('0');
    let whole = if whole.is_empty() { "0" } else { whole };
    let sign = if negative { "-" } else { "" };
    Some(if precision == 0 {
        format!("{sign}{whole}")
    } else {
        format!("{sign}{whole}.{fraction}")
    })
}

/// One side of a payment: currency, network (stablecoins only), and the
/// exact amount.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Leg {
    pub currency: String,
    pub network: Option<String>,
    pub amount: String,
}

/// An immutable quote, exactly as the customer must see it before
/// confirming. `challenge` is absent for an on-ramp, which moves nothing of
/// the customer's until they pay.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PaymentQuote {
    pub id: Uuid,
    pub challenge: Option<Uuid>,
    pub expires_at: String,
    pub kind: String,
    pub source: Leg,
    pub destination: Leg,
    pub exact_output: bool,
    pub rate: String,
    pub fee_bps: i32,
    pub fee: Option<String>,
    pub fee_currency: Option<String>,
    /// How the fee is known (DEC-058): `NONE`, `PROVIDER_QUOTED`, or
    /// `POLICY_ESTIMATE` (expected from the policy; confirmed at initiation).
    pub fee_evidence: String,
    /// The provider's payout band and settlement time for the corridor in
    /// force when read (DEC-058); None when none is recorded or fresh.
    pub provider_min_usd: Option<String>,
    pub provider_max_usd: Option<String>,
    pub settlement_time: Option<String>,
    pub provider_fee: String,
    pub execution_cost: String,
    pub total_debit: String,
    pub beneficiary: Option<Uuid>,
    pub bank_name: Option<String>,
    /// The institution code of the beneficiary's bank, for presentation (logos).
    pub bank_code: Option<String>,
    pub account_number_masked: Option<String>,
    pub account_name: Option<String>,
    pub verification_method: String,
}

/// A queued read: still waiting for the provider, or answered.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Pending<T> {
    Waiting,
    Ready(T),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Institution {
    pub code: String,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifiedAccount {
    pub lookup: Uuid,
    pub bank_code: String,
    pub bank_name: Option<String>,
    pub account_number_masked: String,
    pub account_name: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Beneficiary {
    pub id: Uuid,
    pub relationship: String,
    pub bank_code: String,
    pub bank_name: Option<String>,
    pub account_number_masked: String,
    pub account_name: String,
    pub holder_type: String,
    pub display_label: Option<String>,
    pub verified_at: String,
    pub verification_current: bool,
    pub created_at: String,
    /// Listed among the customer's saved accounts. False for a recipient
    /// verified for one payment only (DEC-061), which is never listed.
    pub saved: bool,
}

/// A payment order as the customer sees it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PaymentOrder {
    pub replayed: bool,
    pub id: Uuid,
    pub reference: String,
    pub kind: String,
    pub status: String,
    pub stage: String,
    pub source: Leg,
    pub destination: Leg,
    pub delivered: Option<String>,
    pub rate: Option<String>,
    pub fee_bps: i32,
    pub fee: Option<String>,
    pub fee_currency: Option<String>,
    pub execution_cost: Option<String>,
    pub actual_execution_cost: Option<String>,
    pub total_debit: Option<String>,
    pub bank_name: Option<String>,
    /// The institution code of the beneficiary's bank, for presentation (logos).
    pub bank_code: Option<String>,
    pub account_number_masked: Option<String>,
    pub account_name: Option<String>,
    pub payment_instructions: Option<Value>,
    pub instructions_expire_at: Option<String>,
    pub transaction_hash: Option<String>,
    pub explorer_url: Option<String>,
    pub credited: Option<bool>,
    pub failure_code: Option<String>,
    /// The provider's own status (lower case), kept apart from DEYPAY's.
    pub provider_status: Option<String>,
    /// On-ramp and conversion after provider completion: `awaiting_credit`,
    /// `delayed` or `credited` (by the deposit pipeline).
    pub settlement_status: Option<String>,
    pub refund: Option<Refund>,
    /// Cash Out and Pay: the NIP session reference the provider stated for
    /// the bank transfer, read with the order's detail only.
    pub bank_session_id: Option<String>,
    pub created_at: String,
    pub completed_at: Option<String>,
    pub updated_at: String,
}

/// Whether the funds a failed payment spent have come back to the customer:
/// `not_required` (nothing was spent), `expected`, `detected`, `verifying`,
/// `credited`, `partial`, `under_investigation` or `resolved`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refund {
    pub status: String,
    pub expected: Option<String>,
    pub credited: Option<String>,
}

/// "I've made the payment" (DEC-059): when DEYPAY recorded the customer's
/// report and where the provider confirmation request stands.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PaymentDeclaration {
    pub replayed: bool,
    pub declared_at: String,
    pub confirmation_status: String,
}

/// A customer's report that their transfer was not recognised (DEC-059).
/// Never banking passwords, card details, PINs or one-time codes.
pub struct PaymentIssueInput<'a> {
    /// RFC 3339 (`2026-12-16T09:30:00Z`).
    pub transferred_at: &'a str,
    pub originating_bank: &'a str,
    /// Naira, at most two decimals.
    pub amount: &'a str,
    pub bank_reference: Option<&'a str>,
    pub nip_session_id: Option<&'a str>,
    pub note: Option<&'a str>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PaymentIssueReport {
    pub replayed: bool,
    pub id: Uuid,
    pub case_reference: String,
    pub case_status: String,
    pub reported_at: String,
}

/// What the customer sees of their on-ramp's verification (DEC-059).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PaymentProgress {
    pub declared_at: Option<String>,
    pub confirmation_status: Option<String>,
    pub confirmation_provider_status: Option<String>,
    pub confirmation_answered_at: Option<String>,
    pub status_reason: Option<String>,
    pub last_checked_at: Option<String>,
    pub delayed: bool,
    pub under_investigation: bool,
    pub watch_until: Option<String>,
    pub issue_reference: Option<String>,
    pub issue_status: Option<String>,
    pub issue_reported_at: Option<String>,
}

/// An operator's customer-facing service notice (DEC-059).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServiceNotice {
    pub id: Uuid,
    pub scope: String,
    pub provider: Option<String>,
    pub severity: String,
    pub title: String,
    pub message: String,
    pub published_at: String,
}

/// `YYYY-MM-DDTHH:MM[:SS[.ffffff]](Z|±HH:MM)`; the database checks the
/// calendar.
pub fn timestamp_ok(text: &str) -> bool {
    let b = text.as_bytes();
    let digits = |range: std::ops::Range<usize>| {
        b.get(range)
            .is_some_and(|s| s.iter().all(u8::is_ascii_digit))
    };
    if b.len() < 17 || b.len() > 35 {
        return false;
    }
    if !(digits(0..4)
        && b[4] == b'-'
        && digits(5..7)
        && b[7] == b'-'
        && digits(8..10)
        && b[10] == b'T'
        && digits(11..13)
        && b[13] == b':'
        && digits(14..16))
    {
        return false;
    }
    let mut i = 16;
    if b.get(i) == Some(&b':') {
        if !digits(i + 1..i + 3) {
            return false;
        }
        i += 3;
        if b.get(i) == Some(&b'.') {
            let start = i + 1;
            let mut end = start;
            while b.get(end).is_some_and(u8::is_ascii_digit) {
                end += 1;
            }
            if !(1..=6).contains(&(end - start)) {
                return false;
            }
            i = end;
        }
    }
    match b.get(i) {
        Some(b'Z') => i + 1 == b.len(),
        Some(b'+' | b'-') => {
            i + 6 == b.len() && digits(i + 1..i + 3) && b[i + 3] == b':' && digits(i + 4..i + 6)
        }
        _ => false,
    }
}

fn naira_ok(text: &str) -> bool {
    let (whole, fraction) = text.split_once('.').unwrap_or((text, ""));
    (1..=12).contains(&whole.len())
        && whole.bytes().all(|b| b.is_ascii_digit())
        && (!text.contains('.') || (1..=2).contains(&fraction.len()))
        && fraction.bytes().all(|b| b.is_ascii_digit())
        && text.bytes().any(|b| (b'1'..=b'9').contains(&b))
}

fn issue_ok(input: &PaymentIssueInput<'_>) -> bool {
    let bank = input.originating_bank.trim();
    timestamp_ok(input.transferred_at)
        && (2..=80).contains(&bank.chars().count())
        && !bank.chars().any(char::is_control)
        && naira_ok(input.amount)
        && input.bank_reference.is_none_or(|r| {
            (4..=64).contains(&r.len())
                && r.bytes().all(|b| {
                    b.is_ascii_alphanumeric() || matches!(b, b'/' | b'_' | b'.' | b':' | b'-')
                })
        })
        && input
            .nip_session_id
            .is_none_or(|s| (10..=40).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_digit()))
        && input.note.is_none_or(|n| {
            n.chars().count() <= 1000 && !n.chars().any(|c| c.is_control() && c != '\n')
        })
}

pub struct QuoteInput<'a> {
    pub kind: PaymentKind,
    pub asset: &'a str,
    pub network: &'a str,
    pub to_asset: Option<&'a str>,
    pub amount: &'a str,
    /// True when `amount` is what the customer receives.
    pub exact_output: bool,
    pub beneficiary: Option<Uuid>,
}

pub trait PaymentStore: Sync {
    fn institutions(
        &self,
        customer: Uuid,
    ) -> impl Future<Output = Result<Vec<Institution>, PaymentError>> + Send;
    fn request_lookup(
        &self,
        customer: Uuid,
        session: &str,
        bank_code: &str,
        account_number: &str,
    ) -> impl Future<Output = Result<Uuid, PaymentError>> + Send;
    fn lookup_result(
        &self,
        customer: Uuid,
        lookup: Uuid,
    ) -> impl Future<Output = Result<Pending<VerifiedAccount>, PaymentError>> + Send;
    fn create_beneficiary(
        &self,
        customer: Uuid,
        session: &str,
        lookup: Uuid,
        label: Option<&str>,
        holder_type: &str,
        save: bool,
    ) -> impl Future<Output = Result<Beneficiary, PaymentError>> + Send;
    fn beneficiaries(
        &self,
        customer: Uuid,
    ) -> impl Future<Output = Result<Vec<Beneficiary>, PaymentError>> + Send;
    fn update_beneficiary(
        &self,
        customer: Uuid,
        session: &str,
        beneficiary: Uuid,
        label: Option<&str>,
        remove: bool,
    ) -> impl Future<Output = Result<Option<Beneficiary>, PaymentError>> + Send;
    fn request_quote(
        &self,
        customer: Uuid,
        session: &str,
        input: &QuoteInput<'_>,
    ) -> impl Future<Output = Result<Uuid, PaymentError>> + Send;
    fn quote_result(
        &self,
        customer: Uuid,
        session: &str,
        request: Uuid,
    ) -> impl Future<Output = Result<Pending<PaymentQuote>, PaymentError>> + Send;
    fn submit(
        &self,
        customer: Uuid,
        session: &str,
        idempotency_key: &str,
        proof_digest: Option<&str>,
        quote: Uuid,
    ) -> impl Future<Output = Result<PaymentOrder, PaymentError>> + Send;
    fn orders(
        &self,
        customer: Uuid,
        kinds: &[&str],
        cursor: Option<Uuid>,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<PaymentOrder>, PaymentError>> + Send;
    fn order(
        &self,
        customer: Uuid,
        order: Uuid,
    ) -> impl Future<Output = Result<Option<PaymentOrder>, PaymentError>> + Send;
    fn declare_payment(
        &self,
        customer: Uuid,
        session: &str,
        order: Uuid,
    ) -> impl Future<Output = Result<PaymentDeclaration, PaymentError>> + Send;
    fn report_payment_issue(
        &self,
        customer: Uuid,
        session: &str,
        order: Uuid,
        idempotency_key: &str,
        input: &PaymentIssueInput<'_>,
    ) -> impl Future<Output = Result<PaymentIssueReport, PaymentError>> + Send;
    fn payment_progress(
        &self,
        customer: Uuid,
        order: Uuid,
    ) -> impl Future<Output = Result<Option<PaymentProgress>, PaymentError>> + Send;
    fn service_notices(
        &self,
    ) -> impl Future<Output = Result<Vec<ServiceNotice>, PaymentError>> + Send;
}

/// How long the API waits for a queued provider read before answering
/// "try again": the executor polls every second and the provider's own
/// deadline bounds the rest.
pub const WAIT_STEPS: u32 = 24;
pub const WAIT_STEP_MS: u64 = 500;

pub struct PaymentService<S> {
    store: S,
}

fn plain_amount(text: &str) -> bool {
    is_decimal(text) && text.len() <= 40
}

fn bank_code_ok(code: &str) -> bool {
    (1..=32).contains(&code.len())
        && code
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn account_number_ok(number: &str) -> bool {
    number.len() == 10 && number.bytes().all(|b| b.is_ascii_digit())
}

fn label_ok(label: Option<&str>) -> bool {
    label.is_none_or(|l| (1..=64).contains(&l.chars().count()) && !l.chars().any(char::is_control))
}

fn key_ok(key: &str) -> bool {
    (8..=128).contains(&key.len())
        && key
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'))
}

fn code_ok(code: &str) -> bool {
    (1..=16).contains(&code.len()) && code.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

impl<S: PaymentStore> PaymentService<S> {
    pub fn new(store: S) -> Self {
        Self { store }
    }

    pub async fn institutions(&self, customer: Uuid) -> Result<Vec<Institution>, PaymentError> {
        self.store.institutions(customer).await
    }

    /// Queues the account check and waits for the provider's answer.
    pub async fn resolve_account(
        &self,
        customer: Uuid,
        session: &str,
        bank_code: &str,
        account_number: &str,
    ) -> Result<Pending<VerifiedAccount>, PaymentError> {
        if !bank_code_ok(bank_code) || !account_number_ok(account_number) {
            return Err(PaymentError::InvalidRequest);
        }
        let lookup = self
            .store
            .request_lookup(customer, session, bank_code, account_number)
            .await?;
        for step in 0..WAIT_STEPS {
            if step > 0 {
                tokio::time::sleep(std::time::Duration::from_millis(WAIT_STEP_MS)).await;
            }
            if let Pending::Ready(account) = self.store.lookup_result(customer, lookup).await? {
                return Ok(Pending::Ready(account));
            }
        }
        Ok(Pending::Waiting)
    }

    pub async fn lookup_result(
        &self,
        customer: Uuid,
        lookup: Uuid,
    ) -> Result<Pending<VerifiedAccount>, PaymentError> {
        self.store.lookup_result(customer, lookup).await
    }

    pub async fn create_beneficiary(
        &self,
        customer: Uuid,
        session: &str,
        lookup: Uuid,
        label: Option<&str>,
        holder_type: &str,
        save: bool,
    ) -> Result<Beneficiary, PaymentError> {
        if !label_ok(label) || !matches!(holder_type, "INDIVIDUAL" | "BUSINESS") {
            return Err(PaymentError::InvalidRequest);
        }
        self.store
            .create_beneficiary(customer, session, lookup, label, holder_type, save)
            .await
    }

    pub async fn beneficiaries(&self, customer: Uuid) -> Result<Vec<Beneficiary>, PaymentError> {
        self.store.beneficiaries(customer).await
    }

    pub async fn beneficiary(&self, customer: Uuid, id: Uuid) -> Result<Beneficiary, PaymentError> {
        self.store
            .beneficiaries(customer)
            .await?
            .into_iter()
            .find(|b| b.id == id)
            .ok_or(PaymentError::NotFound)
    }

    pub async fn update_beneficiary(
        &self,
        customer: Uuid,
        session: &str,
        id: Uuid,
        label: Option<&str>,
        remove: bool,
    ) -> Result<Option<Beneficiary>, PaymentError> {
        if !label_ok(label) {
            return Err(PaymentError::InvalidRequest);
        }
        self.store
            .update_beneficiary(customer, session, id, label, remove)
            .await
    }

    /// Queues the quote and waits for the provider's figures; the database
    /// builds the binding quote from them exactly once.
    pub async fn quote(
        &self,
        customer: Uuid,
        session: &str,
        input: &QuoteInput<'_>,
    ) -> Result<Pending<(Uuid, PaymentQuote)>, PaymentError> {
        let shape_ok = plain_amount(input.amount)
            && code_ok(input.asset)
            && code_ok(input.network)
            && input.to_asset.is_none_or(code_ok)
            && (input.kind == PaymentKind::Conversion) == input.to_asset.is_some()
            && matches!(input.kind, PaymentKind::Offramp | PaymentKind::PayAnyone)
                == input.beneficiary.is_some();
        if !shape_ok {
            return Err(PaymentError::InvalidRequest);
        }
        let request = self.store.request_quote(customer, session, input).await?;
        for step in 0..WAIT_STEPS {
            if step > 0 {
                tokio::time::sleep(std::time::Duration::from_millis(WAIT_STEP_MS)).await;
            }
            if let Pending::Ready(quote) =
                self.store.quote_result(customer, session, request).await?
            {
                return Ok(Pending::Ready((request, quote)));
            }
        }
        Ok(Pending::Waiting)
    }

    pub async fn quote_result(
        &self,
        customer: Uuid,
        session: &str,
        request: Uuid,
    ) -> Result<Pending<PaymentQuote>, PaymentError> {
        self.store.quote_result(customer, session, request).await
    }

    pub async fn submit(
        &self,
        customer: Uuid,
        session: &str,
        idempotency_key: &str,
        token: Option<&str>,
        quote: Uuid,
    ) -> Result<PaymentOrder, PaymentError> {
        if !key_ok(idempotency_key) {
            return Err(PaymentError::InvalidRequest);
        }
        let digest = match token {
            None => None,
            Some(token) if token.len() == 64 && token.bytes().all(|b| b.is_ascii_hexdigit()) => {
                Some(crate::withdrawals::service::proof_digest(token))
            }
            Some(_) => return Err(PaymentError::AuthorizationInvalid),
        };
        self.store
            .submit(customer, session, idempotency_key, digest.as_deref(), quote)
            .await
    }

    pub async fn orders(
        &self,
        customer: Uuid,
        kinds: &[&str],
        cursor: Option<Uuid>,
        limit: u32,
    ) -> Result<Vec<PaymentOrder>, PaymentError> {
        if !(1..=MAX_PAGE).contains(&limit) {
            return Err(PaymentError::InvalidRequest);
        }
        self.store.orders(customer, kinds, cursor, limit).await
    }

    pub async fn order(&self, customer: Uuid, order: Uuid) -> Result<PaymentOrder, PaymentError> {
        self.store
            .order(customer, order)
            .await?
            .ok_or(PaymentError::NotFound)
    }

    /// "I've made the payment" (DEC-059): idempotent per order. It queues one
    /// provider confirmation request and an immediate status lookup; it never
    /// credits anything.
    pub async fn declare_payment(
        &self,
        customer: Uuid,
        session: &str,
        order: Uuid,
    ) -> Result<PaymentDeclaration, PaymentError> {
        self.store.declare_payment(customer, session, order).await
    }

    /// Reports an unrecognised transfer to support, linked to the order.
    pub async fn report_payment_issue(
        &self,
        customer: Uuid,
        session: &str,
        order: Uuid,
        idempotency_key: &str,
        input: &PaymentIssueInput<'_>,
    ) -> Result<PaymentIssueReport, PaymentError> {
        if !key_ok(idempotency_key) || !issue_ok(input) {
            return Err(PaymentError::InvalidRequest);
        }
        self.store
            .report_payment_issue(customer, session, order, idempotency_key, input)
            .await
    }

    pub async fn payment_progress(
        &self,
        customer: Uuid,
        order: Uuid,
    ) -> Result<PaymentProgress, PaymentError> {
        self.store
            .payment_progress(customer, order)
            .await?
            .ok_or(PaymentError::NotFound)
    }

    pub async fn service_notices(&self) -> Result<Vec<ServiceNotice>, PaymentError> {
        self.store.service_notices().await
    }
}

// ---------------------------------------------------------------------------
// The executor
// ---------------------------------------------------------------------------

/// A queued provider read (`withdrawals.provider_request_work`).
#[derive(Debug, Clone, PartialEq)]
pub struct ProviderRequestTask {
    pub id: Uuid,
    pub lease: Uuid,
    pub kind: String,
    pub payload: Value,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OrderAction {
    Initiate,
    Status,
}

/// An order due a provider call (`withdrawals.payment_order_work`).
#[derive(Debug, Clone, PartialEq)]
pub struct OrderTask {
    pub order: Uuid,
    pub lease: Option<Uuid>,
    pub action: OrderAction,
    pub instruction: Value,
}

/// A customer's reported payment due a provider confirmation request
/// (`withdrawals.payment_confirmation_work`, DEC-059).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConfirmationTask {
    pub declaration: Uuid,
    pub lease: Uuid,
    pub reference: Uuid,
}

/// What the provider answered to a confirmation request. Whatever it is,
/// the order is then looked up: an acknowledgement is never a payment.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Confirmation {
    Acknowledged {
        status: String,
        sha256: [u8; 32],
    },
    /// An answered, explicit refusal.
    Refused,
    /// Never left DEYPAY, or refused by the provider's rate limit: queued
    /// again after the provider's Retry-After, a few times at most.
    NotSent {
        retry_seconds: Option<u32>,
    },
    /// No usable answer: never sent again.
    Uncertain,
}

impl Confirmation {
    pub const fn as_db(&self) -> &'static str {
        match self {
            Self::Acknowledged { .. } => "ACKNOWLEDGED",
            Self::Refused => "REFUSED",
            Self::NotSent { .. } => "NOT_SENT",
            Self::Uncertain => "UNCERTAIN",
        }
    }
}

/// A confirmation that provably never left, or that the provider's rate
/// limit turned away, may be sent again; an explicit refusal is final;
/// anything else may have reached the provider and is never repeated.
pub fn confirmation_failure(error: &ProviderError) -> Confirmation {
    match (error.delivery, error.kind) {
        (Delivery::NotSent, _) | (_, ProviderErrorKind::RateLimited) => Confirmation::NotSent {
            retry_seconds: error.retry_after_seconds,
        },
        (
            Delivery::Answered,
            ProviderErrorKind::InvalidRequest
            | ProviderErrorKind::Authentication
            | ProviderErrorKind::Authorization
            | ProviderErrorKind::NotFound,
        ) => Confirmation::Refused,
        _ => Confirmation::Uncertain,
    }
}

/// The company revenue wallet's due reads (`withdrawals.revenue_wallet_work`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RevenueWalletTask {
    pub id: Uuid,
    pub external_wallet: String,
    pub verify_due: bool,
    pub balance_due: bool,
    pub history_due: bool,
}

pub struct RevenueClaim {
    pub resume_page: u32,
    pub wallet: Uuid,
    pub operation: &'static str,
    pub provider: String,
    pub token: Uuid,
}

pub struct RevenuePage {
    pub data: Value,
    pub digest: [u8; 32],
    pub more: bool,
}

pub enum RevenueRead {
    Page(RevenuePage),
    Failed(ProviderError),
}

/// What the provider answered to an initiation.
#[derive(Debug, Clone, PartialEq)]
pub enum Initiation {
    Accepted {
        record: Value,
        sha256: [u8; 32],
    },
    /// An answered, explicit refusal: nothing was created.
    Rejected,
    /// The request provably never left DEYPAY.
    NotSent,
    /// No usable answer: looked up by reference, never sent again.
    Uncertain,
}

impl Initiation {
    pub const fn as_db(&self) -> &'static str {
        match self {
            Self::Accepted { .. } => "ACCEPTED",
            Self::Rejected => "REJECTED",
            Self::NotSent => "NOT_SENT",
            Self::Uncertain => "UNCERTAIN",
        }
    }
}

/// Only an answered, explicit refusal is a refusal; a request that never
/// left may be retried; everything else may have created a payment.
pub fn initiation_failure(error: &ProviderError) -> Initiation {
    match (error.delivery, error.kind) {
        (Delivery::NotSent, _) => Initiation::NotSent,
        (
            Delivery::Answered,
            ProviderErrorKind::InvalidRequest
            | ProviderErrorKind::Authentication
            | ProviderErrorKind::Authorization,
        ) => Initiation::Rejected,
        _ => Initiation::Uncertain,
    }
}

pub trait PaymentWorkStore: Sync {
    fn provider_requests(
        &self,
        limit: u32,
        lease_seconds: u32,
    ) -> impl Future<Output = Result<Vec<ProviderRequestTask>, PaymentError>> + Send;
    /// `outcome`: ANSWERED, REJECTED or FAILED.
    fn record_answer(
        &self,
        task: &ProviderRequestTask,
        outcome: &str,
        answer: Option<Value>,
        sha256: Option<[u8; 32]>,
    ) -> impl Future<Output = Result<String, PaymentError>> + Send;
    fn order_work(
        &self,
        limit: u32,
        lease_seconds: u32,
    ) -> impl Future<Output = Result<Vec<OrderTask>, PaymentError>> + Send;
    fn record_initiation(
        &self,
        task: &OrderTask,
        result: &Initiation,
    ) -> impl Future<Output = Result<String, PaymentError>> + Send;
    fn record_status(
        &self,
        order: Uuid,
        record: Option<Value>,
        sha256: [u8; 32],
    ) -> impl Future<Output = Result<String, PaymentError>> + Send;
    fn confirmation_work(
        &self,
        limit: u32,
        lease_seconds: u32,
    ) -> impl Future<Output = Result<Vec<ConfirmationTask>, PaymentError>> + Send;
    fn record_confirmation(
        &self,
        task: &ConfirmationTask,
        result: &Confirmation,
    ) -> impl Future<Output = Result<String, PaymentError>> + Send;
    fn history_target(&self) -> impl Future<Output = Result<Option<u32>, PaymentError>> + Send;
    fn record_history_page(
        &self,
        page: u32,
        references: &[String],
        more: bool,
        sha256: [u8; 32],
    ) -> impl Future<Output = Result<(), PaymentError>> + Send;
    fn record_history_failure(
        &self,
        page: u32,
    ) -> impl Future<Output = Result<(), PaymentError>> + Send;
    fn revenue_wallets(
        &self,
    ) -> impl Future<Output = Result<Vec<RevenueWalletTask>, PaymentError>> + Send;
    fn claim_sync(
        &self,
        wallet: Uuid,
        operation: &'static str,
    ) -> impl Future<Output = Result<Option<RevenueClaim>, PaymentError>> + Send;
    fn finish_sync(
        &self,
        claim: &RevenueClaim,
        result: RevenueRead,
    ) -> impl Future<Output = Result<Option<u32>, PaymentError>> + Send;
}

fn field<'a>(payload: &'a Value, name: &str) -> Option<&'a str> {
    payload.get(name).and_then(Value::as_str)
}

fn fiat(payload: &Value) -> Option<FiatRoute> {
    Some(FiatRoute {
        country: field(payload, "country")?.to_owned(),
        currency: field(payload, "currency")?.to_owned(),
        channel: field(payload, "channel")?.to_owned(),
    })
}

/// The developer fee exactly as the database authorized it: both fields or
/// neither.
fn developer_fee(payload: &Value) -> Option<Option<DeveloperFee>> {
    match (
        field(payload, "developer_fee"),
        field(payload, "developer_recipient"),
    ) {
        (None, None) => Some(None),
        (Some(percent), Some(recipient)) if is_decimal(percent) && !recipient.is_empty() => {
            Some(Some(DeveloperFee {
                percent: percent.to_owned(),
                recipient: recipient.to_owned(),
            }))
        }
        _ => None,
    }
}

/// The quote the database queued. A conversion quote never carries a
/// developer fee (the swap quote contract has none): a payload that does is
/// refused, not stripped. The swap initiation carries it (DEC-058).
pub fn quote_request(payload: &Value) -> Option<QuoteRequest> {
    let amount = field(payload, "amount")
        .filter(|a| is_decimal(a))?
        .to_owned();
    let exact_output = payload.get("exact_output")?.as_bool()?;
    match field(payload, "endpoint")? {
        "swap/quote" => {
            if payload.get("developer_fee").is_some()
                || payload.get("developer_recipient").is_some()
            {
                return None;
            }
            Some(QuoteRequest::Swap {
                from_asset: field(payload, "from_asset")?.to_owned(),
                to_asset: field(payload, "to_asset")?.to_owned(),
                amount,
                exact_output,
            })
        }
        endpoint @ ("onramp/quote" | "offramp/quote") => {
            let fiat = fiat(payload)?;
            let asset = field(payload, "asset")?.to_owned();
            let developer_fee = developer_fee(payload)?;
            Some(if endpoint == "onramp/quote" {
                QuoteRequest::Onramp {
                    fiat,
                    asset,
                    amount,
                    exact_output,
                    developer_fee,
                }
            } else {
                QuoteRequest::Offramp {
                    fiat,
                    asset,
                    amount,
                    exact_output,
                    developer_fee,
                }
            })
        }
        _ => None,
    }
}

/// The initiation the database instructed, bound to DEYPAY's reference.
pub fn initiate_request(instruction: &Value) -> Option<InitiateRequest> {
    let reference = Uuid::try_parse(field(instruction, "reference")?).ok()?;
    let amount = field(instruction, "amount")
        .filter(|a| is_decimal(a))?
        .to_owned();
    let exact_output = instruction.get("exact_output")?.as_bool()?;
    let beneficiary = instruction.get("beneficiary")?;
    match field(instruction, "endpoint")? {
        "onramp/initiate" => Some(InitiateRequest::Onramp {
            reference,
            fiat: fiat(instruction)?,
            asset: field(instruction, "asset")?.to_owned(),
            amount,
            exact_output,
            holder_name: field(beneficiary, "holder_name")?.to_owned(),
            wallet_address: field(beneficiary, "wallet_address")?.to_owned(),
            developer_fee: developer_fee(instruction)?,
        }),
        "offramp/initiate" => Some(InitiateRequest::Offramp {
            reference,
            fiat: fiat(instruction)?,
            asset: field(instruction, "asset")?.to_owned(),
            amount,
            exact_output,
            beneficiary: BankAccount {
                holder_type: field(beneficiary, "holder_type")?.to_owned(),
                holder_name: field(beneficiary, "holder_name")?.to_owned(),
                account_number: field(beneficiary, "account_number")?.to_owned(),
                bank_code: field(beneficiary, "bank_code")?.to_owned(),
            },
            sender_name: field(instruction, "sender_name").map(str::to_owned),
            refund_address: field(instruction, "refund_address")?.to_owned(),
            developer_fee: developer_fee(instruction)?,
        }),
        "swap/initiate" => Some(InitiateRequest::Swap {
            reference,
            from_asset: field(instruction, "from_asset")?.to_owned(),
            to_asset: field(instruction, "to_asset")?.to_owned(),
            amount,
            exact_output,
            wallet_address: field(beneficiary, "wallet_address")?.to_owned(),
            refund_address: field(instruction, "refund_address")?.to_owned(),
            developer_fee: developer_fee(instruction)?,
        }),
        _ => None,
    }
}

/// Incoming, successful transfers from the revenue wallet's history, as
/// `withdrawals.record_revenue_receipts` takes them. Sends, fees and
/// anything without a hash are never receipts.
pub fn revenue_receipts(history: &[ProviderTransfer]) -> Value {
    Value::Array(
        history
            .iter()
            .filter(|t| t.kind.as_deref() == Some("receive"))
            .filter(|t| t.status.as_deref() == Some("successful"))
            .filter_map(|t| {
                let mut item = Map::new();
                item.insert("asset".into(), t.asset.clone()?.into());
                item.insert("hash".into(), t.transaction_hash.clone()?.into());
                item.insert("amount".into(), t.amount.clone()?.into());
                if let Some(reference) = &t.reference {
                    item.insert("reference".into(), reference.clone().into());
                }
                Some(Value::Object(item))
            })
            .collect(),
    )
}

fn pairs_json(pairs: &[(String, String)], key: &str, value: &str) -> Value {
    Value::Array(
        pairs
            .iter()
            .map(|(k, v)| {
                let mut item = Map::new();
                item.insert(key.to_owned(), Value::String(k.clone()));
                item.insert(value.to_owned(), Value::String(v.clone()));
                Value::Object(item)
            })
            .collect(),
    )
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct PaymentReport {
    pub answered: u32,
    pub initiated: u32,
    pub uncertain: u32,
    pub lookups: u32,
    pub history_pages: u32,
    pub revenue_reads: u32,
    pub receipts: u32,
    pub provider_errors: u32,
    /// Confirmation requests answered by the provider (DEC-059).
    pub confirmations: u32,
}

impl PaymentReport {
    pub fn worked(&self) -> bool {
        self.answered
            + self.initiated
            + self.uncertain
            + self.lookups
            + self.history_pages
            + self.revenue_reads
            + self.confirmations
            > 0
    }
}

/// Why a provider read produced no usable answer, kept on the request so
/// the customer is told the actual cause (DEC-057). Classification only:
/// scheduling, retries and pacing belong to the provider resilience layer.
pub fn failure_reason(error: &ProviderError) -> &'static str {
    match error.kind {
        // A quote endpoint answering 404 has no rate for the route (observed
        // "No onramp rate found", 2026-12-16): a temporary outage, not a refusal.
        ProviderErrorKind::NotFound if error.delivery == Delivery::Answered => "RATE_UNAVAILABLE",
        ProviderErrorKind::RateLimited => "RATE_LIMITED",
        // A plan restriction is DEC-056's own classification: kept apart from
        // credentials so the operator knows which one to fix.
        ProviderErrorKind::SubscriptionRestricted => "SUBSCRIPTION",
        ProviderErrorKind::Authentication | ProviderErrorKind::Authorization => "NOT_PERMITTED",
        ProviderErrorKind::Timeout => "TIMEOUT",
        ProviderErrorKind::InvalidResponse => "INVALID_ANSWER",
        ProviderErrorKind::InvalidRequest
        | ProviderErrorKind::NotFound
        | ProviderErrorKind::Rejected
            if error.delivery == Delivery::Answered =>
        {
            "REFUSED"
        }
        _ => "UNAVAILABLE",
    }
}

fn is_quote_endpoint(endpoint: &str) -> bool {
    matches!(endpoint, "onramp/quote" | "offramp/quote" | "swap/quote")
}

fn failure_note(reason: &str, retry_after_seconds: Option<u32>) -> Option<Value> {
    Some(match retry_after_seconds {
        Some(seconds) if reason == "RATE_LIMITED" => {
            serde_json::json!({ "reason": reason, "retry_after_seconds": seconds })
        }
        _ => serde_json::json!({ "reason": reason }),
    })
}

pub struct PaymentExecutor<S, P> {
    store: S,
    provider: P,
    lease_seconds: u32,
}

impl<S: PaymentWorkStore, P: PaymentProvider + TransferProvider> PaymentExecutor<S, P> {
    pub fn new(store: S, provider: P, lease_seconds: u32) -> Self {
        Self {
            store,
            provider,
            lease_seconds,
        }
    }

    /// Everything in one pass: customer requests first, then the background
    /// work. The worker runs the two halves on separate lanes (DEC-057).
    pub async fn run_once(&self, limit: u32) -> Result<PaymentReport, PaymentError> {
        let mut report = self.answer_requests(limit).await?;
        let background = self.run_background(limit).await?;
        report.initiated += background.initiated;
        report.uncertain += background.uncertain;
        report.lookups += background.lookups;
        report.history_pages += background.history_pages;
        report.revenue_reads += background.revenue_reads;
        report.receipts += background.receipts;
        report.provider_errors += background.provider_errors;
        report.confirmations += background.confirmations;
        Ok(report)
    }

    /// Customer-facing provider reads only: quotes, bank directory and
    /// account checks. A customer is waiting on each, so they get their own
    /// lane and never queue behind order recovery, history or corporate reads
    /// (DEC-057). Reads share the DEC-056 client and its provider cooldown.
    pub async fn answer_requests(&self, limit: u32) -> Result<PaymentReport, PaymentError> {
        let mut report = PaymentReport::default();
        for task in self
            .store
            .provider_requests(limit, self.lease_seconds)
            .await?
        {
            self.answer(&task, &mut report).await?;
        }
        Ok(report)
    }

    /// Customers' payment confirmations first, so the lookup each makes due
    /// runs in the same pass; then order initiation and status, history
    /// recovery and corporate reads.
    pub async fn run_background(&self, limit: u32) -> Result<PaymentReport, PaymentError> {
        let mut report = PaymentReport::default();
        for task in self
            .store
            .confirmation_work(limit.min(50), self.lease_seconds)
            .await?
        {
            self.confirm(&task, &mut report).await?;
        }
        for task in self.store.order_work(limit, self.lease_seconds).await? {
            match task.action {
                OrderAction::Initiate => self.initiate(&task, &mut report).await?,
                OrderAction::Status => self.status(&task, &mut report).await?,
            }
        }
        self.recover_history(&mut report).await?;
        self.read_revenue_wallets(&mut report).await?;
        Ok(report)
    }

    async fn answer(
        &self,
        task: &ProviderRequestTask,
        report: &mut PaymentReport,
    ) -> Result<(), PaymentError> {
        let endpoint = field(&task.payload, "endpoint").unwrap_or_default();
        // Provider time only; queue wait is claimed_at - created_at in SQL.
        let started = std::time::Instant::now();
        let outcome: Result<(Value, [u8; 32]), ProviderError> = match endpoint {
            "institution" => {
                let country = field(&task.payload, "country").unwrap_or_default();
                self.provider.institutions(country).await.map(|answer| {
                    (
                        serde_json::to_value(&answer.value).unwrap_or(Value::Null),
                        answer.sha256,
                    )
                })
            }
            "institution/lookup" => {
                let payload = &task.payload;
                let country = field(payload, "country").unwrap_or_default();
                let bank_code = field(payload, "bank_code").unwrap_or_default();
                let account_number = field(payload, "account_number").unwrap_or_default();
                match self
                    .provider
                    .resolve_account(country, bank_code, account_number)
                    .await
                {
                    Ok(answer) => match answer.value {
                        Some(account) => Ok((
                            serde_json::to_value(&account).unwrap_or(Value::Null),
                            answer.sha256,
                        )),
                        None => {
                            self.store
                                .record_answer(task, "REJECTED", None, Some(answer.sha256))
                                .await?;
                            report.answered += 1;
                            return Ok(());
                        }
                    },
                    Err(error) => Err(error),
                }
            }
            _ => match quote_request(&task.payload) {
                Some(request) => self.provider.quote(&request).await.map(|answer| {
                    (
                        serde_json::to_value(&answer.value).unwrap_or(Value::Null),
                        answer.sha256,
                    )
                }),
                None => {
                    tracing::error!(
                        event = "payment_request_invalid",
                        "Queued provider request is malformed"
                    );
                    self.store.record_answer(task, "FAILED", None, None).await?;
                    return Ok(());
                }
            },
        };
        match outcome {
            Ok((answer, sha256)) if !answer.is_null() => {
                self.store
                    .record_answer(task, "ANSWERED", Some(answer), Some(sha256))
                    .await?;
                report.answered += 1;
            }
            Ok(_) => {
                self.store
                    .record_answer(task, "FAILED", failure_note("INVALID_ANSWER", None), None)
                    .await?;
            }
            Err(error) => {
                report.provider_errors += 1;
                // Only quotes are answered here (lookups and directory reads
                // above return early or never 404): a 404 is a missing rate,
                // kept as a failure so the customer can retry, not a refusal.
                let refused = error.delivery == Delivery::Answered
                    && match error.kind {
                        ProviderErrorKind::InvalidRequest | ProviderErrorKind::Rejected => true,
                        ProviderErrorKind::NotFound => !is_quote_endpoint(endpoint),
                        _ => false,
                    };
                let outcome = if refused { "REJECTED" } else { "FAILED" };
                // DEC-057: the cause is kept so the customer is told it; the
                // endpoint and cause only are logged, never amounts.
                let cause = failure_reason(&error);
                tracing::warn!(
                    event = "payment_provider_read_failed",
                    endpoint,
                    reason = cause,
                    http_status = error.http_status,
                    provider_code = error.code(),
                    retry_after_seconds = error.retry_after_seconds,
                    provider_ms = u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
                    "Provider read failed"
                );
                self.store
                    .record_answer(
                        task,
                        outcome,
                        failure_note(cause, error.retry_after_seconds),
                        None,
                    )
                    .await?;
            }
        }
        Ok(())
    }

    async fn initiate(
        &self,
        task: &OrderTask,
        report: &mut PaymentReport,
    ) -> Result<(), PaymentError> {
        let result = match initiate_request(&task.instruction) {
            // Nothing was sent: the order is retried, then cancelled.
            None => {
                tracing::error!(
                    event = "payment_instruction_invalid",
                    "Order instruction is malformed"
                );
                Initiation::NotSent
            }
            Some(request) => match self.provider.initiate(&request).await {
                Ok(answer) => match serde_json::to_value(&answer.value) {
                    Ok(record) => Initiation::Accepted {
                        record,
                        sha256: answer.sha256,
                    },
                    Err(_) => Initiation::Uncertain,
                },
                Err(error) => {
                    report.provider_errors += 1;
                    initiation_failure(&error)
                }
            },
        };
        match result {
            Initiation::Accepted { .. } => report.initiated += 1,
            Initiation::Uncertain => report.uncertain += 1,
            _ => {}
        }
        self.store.record_initiation(task, &result).await?;
        Ok(())
    }

    async fn status(
        &self,
        task: &OrderTask,
        report: &mut PaymentReport,
    ) -> Result<(), PaymentError> {
        let Some(reference) =
            field(&task.instruction, "reference").and_then(|r| Uuid::try_parse(r).ok())
        else {
            return Err(PaymentError::Corrupt);
        };
        match self.provider.payment(reference).await {
            Ok(answer) => {
                let record = match answer.value {
                    Some(record) => {
                        Some(serde_json::to_value(&record).map_err(|_| PaymentError::Corrupt)?)
                    }
                    None => None,
                };
                self.store
                    .record_status(task.order, record, answer.sha256)
                    .await?;
                report.lookups += 1;
            }
            // Looked up again on the order's back-off schedule.
            Err(_) => report.provider_errors += 1,
        }
        Ok(())
    }

    /// `POST /payment/confirm` for a customer's reported payment (DEC-059).
    /// Sent once per lease; the recorded answer makes the order due for an
    /// authoritative lookup at once. Only references are logged.
    async fn confirm(
        &self,
        task: &ConfirmationTask,
        report: &mut PaymentReport,
    ) -> Result<(), PaymentError> {
        let result = match self.provider.confirm_payment(task.reference).await {
            Ok(answer) => {
                report.confirmations += 1;
                Confirmation::Acknowledged {
                    status: answer.value,
                    sha256: answer.sha256,
                }
            }
            Err(error) => {
                report.provider_errors += 1;
                let result = confirmation_failure(&error);
                tracing::warn!(
                    event = "payment_confirmation_failed",
                    outcome = result.as_db(),
                    http_status = error.http_status,
                    provider_code = error.code(),
                    retry_after_seconds = error.retry_after_seconds,
                    "Provider payment confirmation was not acknowledged"
                );
                result
            }
        };
        let outcome = self.store.record_confirmation(task, &result).await?;
        tracing::info!(
            event = "payment_confirmation_recorded",
            outcome = outcome.as_str(),
            "Payment confirmation recorded"
        );
        Ok(())
    }

    async fn recover_history(&self, report: &mut PaymentReport) -> Result<(), PaymentError> {
        let Some(page) = self.store.history_target().await? else {
            return Ok(());
        };
        match self.provider.payment_history(page).await {
            Ok(answer) => {
                let (references, more) = answer.value;
                self.store
                    .record_history_page(page, &references, more, answer.sha256)
                    .await?;
                report.history_pages += 1;
            }
            Err(_) => {
                report.provider_errors += 1;
                self.store.record_history_failure(page).await?;
            }
        }
        Ok(())
    }

    async fn read_revenue_wallets(&self, report: &mut PaymentReport) -> Result<(), PaymentError> {
        for wallet in self.store.revenue_wallets().await? {
            for (operation, due) in [
                ("VERIFY", wallet.verify_due),
                ("BALANCE", wallet.balance_due),
                ("HISTORY", wallet.history_due),
            ] {
                if !due {
                    continue;
                }
                let Some(claim) = self.store.claim_sync(wallet.id, operation).await? else {
                    continue;
                };
                // Always refresh the head. Revisit the last full page before
                // advancing one page. PostgreSQL checkpoints each response.
                for page in [1, claim.resume_page, claim.resume_page + 1] {
                    let result = self
                        .read_page(&wallet.external_wallet, operation, page)
                        .await;
                    let more = result.as_ref().is_ok_and(|p| p.more);
                    let outcome = match result {
                        Ok(data) => {
                            report.revenue_reads += 1;
                            RevenueRead::Page(data)
                        }
                        Err(error) => RevenueRead::Failed(error),
                    };
                    let Some(added) = self.store.finish_sync(&claim, outcome).await? else {
                        break;
                    };
                    report.receipts += added;
                    if !more {
                        break;
                    }
                }
            }
        }
        Ok(())
    }

    async fn read_page(
        &self,
        wallet: &str,
        operation: &str,
        page: u32,
    ) -> Result<RevenuePage, ProviderError> {
        match operation {
            "VERIFY" => {
                let answer = self.provider.wallet(wallet).await?;
                let addresses: Map<String, Value> = answer
                    .value
                    .addresses
                    .into_iter()
                    .map(|(network, address)| (network, Value::String(address)))
                    .collect();
                Ok(RevenuePage {
                    data: serde_json::json!({"id":answer.value.id,"addresses":addresses}),
                    digest: answer.sha256,
                    more: false,
                })
            }
            "BALANCE" => {
                let answer = self.provider.wallet_balance(wallet).await?;
                Ok(RevenuePage {
                    data: pairs_json(&answer.value, "asset", "amount"),
                    digest: answer.sha256,
                    more: false,
                })
            }
            "HISTORY" => {
                let answer = self.provider.history(wallet, page).await?;
                let (transfers, more) = answer.value;
                Ok(RevenuePage {
                    data: serde_json::json!({"page": page, "receipts": revenue_receipts(&transfers)}),
                    digest: answer.sha256,
                    more,
                })
            }
            _ => Err(ProviderError::new(
                ProviderErrorKind::UnsupportedCapability,
                Delivery::NotSent,
            )),
        }
    }
}

// ---------------------------------------------------------------------------
// The revenue chain verifier
// ---------------------------------------------------------------------------

/// A revenue receipt awaiting chain evidence (`withdrawals.revenue_chain_work`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReceiptTask {
    pub receipt: Uuid,
    pub network: String,
    pub chain_family: ChainFamily,
    pub transaction_hash: String,
    pub recipient: String,
    pub token_contract: String,
    pub amount_base_units: String,
}

impl ReceiptTask {
    pub fn target(&self) -> VerificationTarget {
        VerificationTarget {
            deposit: self.receipt,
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

/// The same exact-match rule as a withdrawal's settlement.
pub fn receipt_verdict(
    task: &ReceiptTask,
    report: &ChainReport,
) -> crate::withdrawals::service::ChainVerdict {
    let as_withdrawal = crate::withdrawals::service::ChainTask {
        withdrawal: task.receipt,
        network: task.network.clone(),
        chain_family: task.chain_family,
        transaction_hash: task.transaction_hash.clone(),
        token_contract: task.token_contract.clone(),
        recipient: task.recipient.clone(),
        amount_base_units: task.amount_base_units.clone(),
    };
    crate::withdrawals::service::chain_verdict(&as_withdrawal, report)
}

pub trait RevenueChainStore: Sync {
    fn receipt_work(
        &self,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<ReceiptTask>, PaymentError>> + Send;
    fn record_receipt_result(
        &self,
        receipt: Uuid,
        verdict: &crate::withdrawals::service::ChainVerdict,
        evidence: &ChainEvidence,
    ) -> impl Future<Output = Result<String, PaymentError>> + Send;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct RevenueReport {
    pub verdicts: u32,
    pub collected: u32,
    pub unanswered: u32,
}

pub struct RevenueVerifier<S, C> {
    store: S,
    sources: Vec<C>,
}

impl<S: RevenueChainStore, C: ChainTransferSource> RevenueVerifier<S, C> {
    pub fn new(store: S, sources: Vec<C>) -> Self {
        Self { store, sources }
    }

    pub async fn run_once(&self, limit: u32) -> Result<RevenueReport, PaymentError> {
        let mut report = RevenueReport::default();
        for task in self.store.receipt_work(limit).await? {
            let Some(source) = self.sources.iter().find(|s| s.serves(&task.network)) else {
                continue;
            };
            let Ok(evidence) = source.inspect(&task.target()).await else {
                report.unanswered += 1;
                continue;
            };
            let verdict = receipt_verdict(&task, &evidence.report);
            let outcome = self
                .store
                .record_receipt_result(task.receipt, &verdict, &evidence)
                .await?;
            report.verdicts += 1;
            if outcome == "CONFIRMED" {
                report.collected += 1;
            }
        }
        Ok(report)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::deposits::service::ChainTransfer;
    use crate::withdrawals::service::ChainVerdict;
    use serde_json::json;

    fn fee_payload(endpoint: &str) -> Value {
        json!({
            "endpoint": endpoint, "amount": "100.5", "exact_output": false, "asset": "usdc_polygon",
            "country": "NG", "currency": "NGN", "channel": "BANK",
            "developer_fee": "0.5", "developer_recipient": "0x00000000000000000000000000000000000000aa",
        })
    }

    #[test]
    fn minor_units_format_exactly() {
        assert_eq!(format_minor("150050", 2).as_deref(), Some("1500.50"));
        assert_eq!(format_minor("5", 6).as_deref(), Some("0.000005"));
        assert_eq!(format_minor("0", 2).as_deref(), Some("0.00"));
        assert_eq!(format_minor("42", 0).as_deref(), Some("42"));
        assert_eq!(format_minor("-1", 2).as_deref(), Some("-0.01"));
        assert_eq!(format_minor("1.5", 2), None);
        assert_eq!(format_minor("", 2), None);
    }

    #[test]
    fn ramp_quotes_carry_the_authorized_fee_and_conversions_never_do() {
        let Some(QuoteRequest::Onramp {
            developer_fee: Some(fee),
            amount,
            ..
        }) = quote_request(&fee_payload("onramp/quote"))
        else {
            panic!("on-ramp quote");
        };
        assert_eq!(fee.percent, "0.5");
        assert_eq!(amount, "100.5");
        assert!(matches!(
            quote_request(&fee_payload("offramp/quote")),
            Some(QuoteRequest::Offramp {
                developer_fee: Some(_),
                ..
            })
        ));
        // A fee without its recipient (or the reverse) is never sent.
        let mut partial = fee_payload("offramp/quote");
        partial
            .as_object_mut()
            .unwrap()
            .remove("developer_recipient");
        assert_eq!(quote_request(&partial), None);
        let swap = json!({"endpoint": "swap/quote", "amount": "10", "exact_output": true,
                          "from_asset": "usdc_polygon", "to_asset": "usdt_polygon"});
        assert!(matches!(
            quote_request(&swap),
            Some(QuoteRequest::Swap { .. })
        ));
        let mut swap_with_fee = swap.clone();
        swap_with_fee["developer_fee"] = json!("0.5");
        assert_eq!(quote_request(&swap_with_fee), None);
        // Amounts are exact decimal text only.
        let mut float = fee_payload("onramp/quote");
        float["amount"] = json!(100.5);
        assert_eq!(quote_request(&float), None);
    }

    #[test]
    fn initiations_are_bound_to_the_reference_and_the_authorized_fee() {
        let reference = Uuid::from_u128(0x5eed);
        let mut instruction = fee_payload("offramp/initiate");
        instruction["reference"] = json!(reference.to_string());
        instruction["refund_address"] = json!("0x00000000000000000000000000000000000000bb");
        instruction["beneficiary"] = json!({"holder_type": "INDIVIDUAL", "holder_name": "Ada Obi",
                                            "account_number": "0123456789", "bank_code": "058"});
        let request = initiate_request(&instruction).expect("off-ramp");
        assert_eq!(request.reference(), reference);
        let InitiateRequest::Offramp {
            developer_fee: Some(fee),
            ..
        } = request
        else {
            panic!("fee");
        };
        assert_eq!(fee.recipient, "0x00000000000000000000000000000000000000aa");
        let swap = json!({"endpoint": "swap/initiate", "reference": reference.to_string(), "amount": "10",
                          "exact_output": false, "from_asset": "usdc_polygon", "to_asset": "usdt_polygon",
                          "beneficiary": {"wallet_address": "0x01"}, "refund_address": "0x02",
                          "developer_fee": "0.5", "developer_recipient": "0x03"});
        // DEC-058: the swap initiation carries the approved fee, both fields or none.
        let Some(InitiateRequest::Swap {
            developer_fee: Some(fee),
            ..
        }) = initiate_request(&swap)
        else {
            panic!("swap fee");
        };
        assert_eq!(
            (fee.percent.as_str(), fee.recipient.as_str()),
            ("0.5", "0x03")
        );
        let mut partial = swap.clone();
        partial
            .as_object_mut()
            .unwrap()
            .remove("developer_recipient");
        assert_eq!(initiate_request(&partial), None);
        partial.as_object_mut().unwrap().remove("developer_fee");
        assert!(matches!(
            initiate_request(&partial),
            Some(InitiateRequest::Swap {
                developer_fee: None,
                ..
            })
        ));
        let mut missing = instruction.clone();
        missing.as_object_mut().unwrap().remove("reference");
        assert_eq!(initiate_request(&missing), None);
    }

    #[test]
    fn a_missing_rate_is_its_own_retryable_reason() {
        let answered = ProviderError::new(ProviderErrorKind::NotFound, Delivery::Answered);
        assert_eq!(failure_reason(&answered), "RATE_UNAVAILABLE");
        assert!(is_quote_endpoint("onramp/quote") && is_quote_endpoint("swap/quote"));
        assert!(!is_quote_endpoint("institution/lookup"));
        assert!(matches!(
            PaymentError::from_sqlstate(Some("PY020")),
            PaymentError::RateUnavailable
        ));
        let refused = ProviderError::new(ProviderErrorKind::InvalidRequest, Delivery::Answered);
        assert_eq!(failure_reason(&refused), "REFUSED");
        assert!(matches!(
            PaymentError::from_sqlstate(Some("PY021")),
            PaymentError::BelowProviderMinimum(None)
        ));
        assert!(matches!(
            PaymentError::from_sqlstate(Some("PY022")),
            PaymentError::AboveProviderMaximum(None)
        ));
    }

    #[test]
    fn only_answered_refusals_cancel_and_unsent_requests_retry() {
        let error = |kind, delivery| ProviderError::new(kind, delivery);
        assert_eq!(
            initiation_failure(&error(
                ProviderErrorKind::InvalidRequest,
                Delivery::Answered
            )),
            Initiation::Rejected
        );
        assert_eq!(
            initiation_failure(&error(ProviderErrorKind::Transport, Delivery::NotSent)),
            Initiation::NotSent
        );
        for kind in [
            ProviderErrorKind::Timeout,
            ProviderErrorKind::Unavailable,
            ProviderErrorKind::InvalidResponse,
            ProviderErrorKind::Rejected,
        ] {
            assert_eq!(
                initiation_failure(&error(kind, Delivery::Uncertain)),
                Initiation::Uncertain
            );
        }
        assert_eq!(
            initiation_failure(&error(ProviderErrorKind::Timeout, Delivery::Answered)),
            Initiation::Uncertain
        );
    }

    #[test]
    fn only_successful_incoming_transfers_with_a_hash_are_receipts() {
        let transfer = |kind: &str, status: &str, hash: Option<&str>| ProviderTransfer {
            reference: Some("r1".into()),
            kind: Some(kind.into()),
            status: Some(status.into()),
            asset: Some("usdc_polygon".into()),
            amount: Some("0.5".into()),
            transaction_hash: hash.map(str::to_owned),
            ..ProviderTransfer::default()
        };
        let receipts = revenue_receipts(&[
            transfer("receive", "successful", Some("0xabc")),
            transfer("send", "successful", Some("0xdef")),
            transfer("receive", "processing", Some("0x123")),
            transfer("receive", "successful", None),
            transfer("fee", "successful", Some("0x456")),
        ]);
        assert_eq!(
            receipts,
            json!([{"asset": "usdc_polygon", "hash": "0xabc", "amount": "0.5", "reference": "r1"}])
        );
    }

    #[test]
    fn a_receipt_is_collected_only_on_a_final_exact_transfer() {
        let task = ReceiptTask {
            receipt: Uuid::from_u128(0x5eed),
            network: "polygon".into(),
            chain_family: ChainFamily::Evm,
            transaction_hash: "0xabc".into(),
            recipient: "0x00000000000000000000000000000000000000aa".into(),
            token_contract: "0x00000000000000000000000000000000000000cc".into(),
            amount_base_units: "500000".into(),
        };
        let report = |amount: &str, finalized: bool| ChainReport::Included {
            transfers: vec![ChainTransfer {
                transfer_index: "log:1".into(),
                token_contract: task.token_contract.clone(),
                recipient: task.recipient.clone(),
                memo: None,
                amount_base_units: amount.into(),
                block_reference: "100".into(),
                confirmations: None,
                finalized,
            }],
            transaction_final: finalized,
        };
        assert!(matches!(
            receipt_verdict(&task, &report("500000", true)),
            ChainVerdict::Confirmed { .. }
        ));
        assert_eq!(
            receipt_verdict(&task, &report("500000", false)),
            ChainVerdict::Pending
        );
        assert_eq!(
            receipt_verdict(&task, &report("499999", true)),
            ChainVerdict::Mismatch
        );
        assert_eq!(
            receipt_verdict(&task, &ChainReport::NotFound),
            ChainVerdict::NotFound
        );
    }
}
