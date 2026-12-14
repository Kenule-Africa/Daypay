use super::operations::ProviderError;
use std::future::Future;

/// One provider transaction record (`POST /wallet/transfer`,
/// `GET /wallet/{id}/transaction/{reference}`, `GET /wallet/{id}/transactions`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ProviderTransfer {
    pub reference: Option<String>,
    /// `send`, `receive`, `fee` or `transfer` (lower case as reported).
    pub kind: Option<String>,
    /// `successful`, `failed` or `processing` (lower case as reported).
    pub status: Option<String>,
    pub asset: Option<String>,
    pub amount: Option<String>,
    pub receiver: Option<String>,
    pub transaction_hash: Option<String>,
    pub explorer_url: Option<String>,
    /// Seconds since the Unix epoch, when the provider dated it.
    pub date: Option<i64>,
    /// Fee assets: `(provider asset code, decimal amount)`.
    pub fee: Vec<(String, String)>,
    /// Debits by provider network-qualified asset code, at the provider's precision.
    pub input: Vec<(String, String)>,
    /// Provider-reported aggregate amounts, kept separately from per-token units.
    pub input_total: Option<String>,
    pub output_total: Option<String>,
    pub fee_total: Option<String>,
    /// Output assets: `(provider asset code, decimal amount)`.
    pub output: Vec<(String, String)>,
}

/// A provider answer with the SHA-256 digest of its exact body.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Evidenced<T> {
    pub value: T,
    pub sha256: [u8; 32],
}

/// The provider operations the executor needs, in provider-independent form.
pub trait TransferProvider: Sync {
    /// The wallet's balance per provider asset code, as decimal text.
    fn balance(
        &self,
        wallet: &str,
    ) -> impl Future<Output = Result<Vec<(String, String)>, ProviderError>> + Send;
    /// Sends one transfer. Never retried by the adapter.
    fn transfer(
        &self,
        wallet: &str,
        asset_code: &str,
        recipient: &str,
        amount: &str,
    ) -> impl Future<Output = Result<Evidenced<ProviderTransfer>, ProviderError>> + Send;
    /// The transfer the provider knows by this reference (None: unknown).
    fn lookup(
        &self,
        wallet: &str,
        reference: &str,
    ) -> impl Future<Output = Result<Evidenced<Option<ProviderTransfer>>, ProviderError>> + Send;
    /// One page of the wallet's history, newest first; true when more pages exist.
    fn history(
        &self,
        wallet: &str,
        page: u32,
    ) -> impl Future<Output = Result<Evidenced<(Vec<ProviderTransfer>, bool)>, ProviderError>> + Send;
    /// The provider's network-fee estimate for a transfer, in USD.
    fn fee_estimate(
        &self,
        wallet: &str,
        asset_code: &str,
        amount: &str,
    ) -> impl Future<Output = Result<Evidenced<String>, ProviderError>> + Send;
}
