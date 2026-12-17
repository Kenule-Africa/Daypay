//! Provider-independent payment contracts (Batch 2): fiat on-ramp and
//! off-ramp, stablecoin conversion, the bank directory, account
//! verification, provider beneficiaries and the company revenue wallet.
//!
//! Every amount is exact decimal text (never a float). Records serialize to
//! the JSON the `withdrawals.record_*` database functions validate, so the
//! database, not the adapter, decides whether an answer matches the
//! authorized terms.
use super::operations::ProviderError;
use super::transfer::Evidenced;
use serde::Serialize;
use std::future::Future;
use uuid::Uuid;

/// A non-negative decimal written without sign or exponent, at most 30
/// integer and 18 fractional digits.
pub fn is_decimal(text: &str) -> bool {
    let (whole, fraction) = match text.split_once('.') {
        Some((whole, fraction)) => (whole, Some(fraction)),
        None => (text, None),
    };
    !whole.is_empty()
        && whole.len() <= 30
        && whole.bytes().all(|b| b.is_ascii_digit())
        && fraction
            .is_none_or(|f| !f.is_empty() && f.len() <= 18 && f.bytes().all(|b| b.is_ascii_digit()))
}

/// The developer fee sent with a fee-bearing quote or initiation: a
/// percentage of the payment (`0.5` is 0.5 %, i.e. 50 basis points) paid in
/// real time to `recipient`, the company revenue wallet's address on the
/// payment's network. Never sent for a conversion.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeveloperFee {
    pub percent: String,
    pub recipient: String,
}

/// The fiat side of a ramp: country, currency and channel (V1: NG, NGN, BANK).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FiatRoute {
    pub country: String,
    pub currency: String,
    pub channel: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum QuoteRequest {
    /// Fiat in, stablecoin (`asset`) out.
    Onramp {
        fiat: FiatRoute,
        asset: String,
        amount: String,
        exact_output: bool,
        developer_fee: Option<DeveloperFee>,
    },
    /// Stablecoin (`asset`) in, fiat out to a bank account.
    Offramp {
        fiat: FiatRoute,
        asset: String,
        amount: String,
        exact_output: bool,
        developer_fee: Option<DeveloperFee>,
    },
    /// Stablecoin to stablecoin. The swap quote contract has no developer
    /// fee field, so none is sent; DEYPAY adjusts the quote for its expected
    /// fee and the initiation (which takes one) is the binding check.
    Swap {
        from_asset: String,
        to_asset: String,
        amount: String,
        exact_output: bool,
    },
}

/// A bank account as the provider pays it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BankAccount {
    /// `INDIVIDUAL` or `BUSINESS`.
    pub holder_type: String,
    pub holder_name: String,
    pub account_number: String,
    pub bank_code: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum InitiateRequest {
    Onramp {
        reference: Uuid,
        fiat: FiatRoute,
        asset: String,
        amount: String,
        exact_output: bool,
        holder_name: String,
        wallet_address: String,
        developer_fee: Option<DeveloperFee>,
    },
    Offramp {
        reference: Uuid,
        fiat: FiatRoute,
        asset: String,
        amount: String,
        exact_output: bool,
        beneficiary: BankAccount,
        sender_name: Option<String>,
        refund_address: String,
        developer_fee: Option<DeveloperFee>,
    },
    Swap {
        reference: Uuid,
        from_asset: String,
        to_asset: String,
        amount: String,
        exact_output: bool,
        wallet_address: String,
        refund_address: String,
        /// The approved conversion fee (DEC-058), sent as on- and off-ramp.
        developer_fee: Option<DeveloperFee>,
    },
}

impl InitiateRequest {
    pub fn reference(&self) -> Uuid {
        match self {
            Self::Onramp { reference, .. }
            | Self::Offramp { reference, .. }
            | Self::Swap { reference, .. } => *reference,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Amount {
    pub amount: String,
    pub currency: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub network: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct FeeLine {
    pub amount: String,
    pub currency: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub network: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub recipient: Option<String>,
}

/// A provider quote. `fee.total` is the provider's own fee where stated.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Quote {
    pub rate: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<String>,
    pub source: Amount,
    pub destination: Amount,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fee: Option<QuoteFee>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub developer_fee: Option<FeeLine>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct QuoteFee {
    pub total: String,
    pub currency: String,
}

/// Where the customer (or DEYPAY's funding transfer) pays the provider:
/// a bank account for an on-ramp, a chain address for an off-ramp or swap.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize)]
pub struct Deposit {
    pub amount: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub address: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub asset: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub account_number: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub account_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bank_code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bank_name: Option<String>,
}

/// The provider's record of one payment, by DEYPAY's reference.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PaymentRecord {
    pub reference: String,
    /// Upper case as reported (`AWAITING_DEPOSIT`, `PROCESSING`, `COMPLETED`, `FAILED`, …).
    pub status: String,
    /// `ONRAMP`, `OFFRAMP`, `SWAP` or `WALLET`.
    #[serde(rename = "type")]
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rate: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<Amount>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub destination: Option<Amount>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub developer_fee: Option<FeeLine>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deposit: Option<Deposit>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hash: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub explorer_url: Option<String>,
    /// `meta.session_id`: the NIP session reference of a bank payout, once
    /// the provider states it (digits only; anything else is dropped).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Institution {
    pub code: String,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ResolvedAccount {
    pub account_number: String,
    pub account_name: String,
}

/// A provider wallet's own record: its receiving address per provider
/// network code.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WalletRecord {
    pub id: String,
    pub addresses: Vec<(String, String)>,
}

/// One field a provider beneficiary needs (`GET /beneficiary/requirement`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BeneficiaryRequirement {
    pub path: String,
    pub pattern: String,
    pub required: bool,
}

/// A beneficiary saved at the provider.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderBeneficiary {
    pub id: String,
    pub name: String,
    pub category: String,
}

/// The provider payment operations, in provider-independent form. Quotes,
/// lookups and reads change nothing; `initiate` creates a payment and is
/// never retried: a lost answer is resolved with [`PaymentProvider::payment`]
/// by the same reference.
pub trait PaymentProvider: Sync {
    fn quote(
        &self,
        request: &QuoteRequest,
    ) -> impl Future<Output = Result<Evidenced<Quote>, ProviderError>> + Send;
    fn initiate(
        &self,
        request: &InitiateRequest,
    ) -> impl Future<Output = Result<Evidenced<PaymentRecord>, ProviderError>> + Send;
    /// The payment the provider knows by this reference (None: unknown).
    fn payment(
        &self,
        reference: Uuid,
    ) -> impl Future<Output = Result<Evidenced<Option<PaymentRecord>>, ProviderError>> + Send;
    /// Asks the provider to look for a customer's reported transfer now
    /// (DEC-059); the answer is the provider's stated status. State-changing:
    /// sent once, never repeated after an unknown outcome, and never evidence
    /// that funds arrived. Only a status lookup or webhook-led lookup settles.
    fn confirm_payment(
        &self,
        reference: Uuid,
    ) -> impl Future<Output = Result<Evidenced<String>, ProviderError>> + Send;
    /// The DEYPAY references on one page of the account's payment history;
    /// true when more pages exist. Each is then looked up by reference.
    fn payment_history(
        &self,
        page: u32,
    ) -> impl Future<Output = Result<Evidenced<(Vec<String>, bool)>, ProviderError>> + Send;
    fn institutions(
        &self,
        country: &str,
    ) -> impl Future<Output = Result<Evidenced<Vec<Institution>>, ProviderError>> + Send;
    /// The account holder's name (None: the provider cannot verify the account).
    fn resolve_account(
        &self,
        country: &str,
        bank_code: &str,
        account_number: &str,
    ) -> impl Future<Output = Result<Evidenced<Option<ResolvedAccount>>, ProviderError>> + Send;
    fn wallet(
        &self,
        wallet: &str,
    ) -> impl Future<Output = Result<Evidenced<WalletRecord>, ProviderError>> + Send;
    /// The wallet's balance per provider asset code, as evidence.
    fn wallet_balance(
        &self,
        wallet: &str,
    ) -> impl Future<Output = Result<Evidenced<Vec<(String, String)>>, ProviderError>> + Send;
}

#[cfg(test)]
mod tests {
    use super::is_decimal;

    #[test]
    fn decimals_are_plain_and_bounded() {
        for good in ["0", "1", "0.5", "150050", "100.123456789012345678"] {
            assert!(is_decimal(good), "{good}");
        }
        for bad in [
            "",
            ".5",
            "5.",
            "-1",
            "1e3",
            "1.2.3",
            "0x10",
            " 1",
            "1.1234567890123456789",
        ] {
            assert!(!is_decimal(bad), "{bad}");
        }
    }
}
