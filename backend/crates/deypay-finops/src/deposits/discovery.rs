//! Independent chain discovery of deposits (DEC-061).
//!
//! Finds every transaction that moves tokens to a DEYPAY address from the
//! chain itself, without the provider, and turns each into a recovery hint
//! for the existing inspection (`deposits.request_chain_recovery`), which
//! records every transfer with the chain's own amount. Nothing here reads an
//! amount or credits.
//!
//! * Polygon: `eth_getLogs` for ERC-20 `Transfer` events to the address from
//!   the deposit-enabled token contracts, over finalized blocks, in bounded
//!   ranges from a durable block checkpoint.
//! * Solana: the token accounts an address owns for the deposit mints
//!   (`getTokenAccountsByOwner`), each paged with `getSignaturesForAddress` at
//!   finalized commitment from the newest signature down to the checkpoint.
//!
//! Cursors move only in the database transaction that records a page's
//! hints, and only from the position they were read at, so a crash, a retry
//! or a second worker never skips a range. A rate-limited or failed node
//! backs that cursor off; the rest continue.
use crate::deposits::service::DepositError;
use deypay_shared::types::wallet::ChainFamily;
use std::future::Future;
use uuid::Uuid;

/// Signatures per Solana page (the RPC maximum is 1000).
pub const SOLANA_PAGE: u32 = 100;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiscoveryError {
    /// The node asked us to slow down (HTTP 429 or a rate-limit error).
    RateLimited,
    /// The node could not answer now.
    Unavailable,
    /// The answer failed validation; nothing is recorded.
    Invalid,
}

impl DiscoveryError {
    pub const fn as_db(self) -> &'static str {
        match self {
            Self::RateLimited => "RATE_LIMITED",
            Self::Unavailable => "UNAVAILABLE",
            Self::Invalid => "INVALID",
        }
    }
}

/// One Polygon range: the transactions with a matching transfer, the last
/// block scanned, and whether finalized blocks remain beyond it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EvmRange {
    pub transactions: Vec<String>,
    pub scanned_to: u64,
    pub more: bool,
}

/// One Solana signature: whether the transaction succeeded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Signature {
    pub signature: String,
    pub succeeded: bool,
}

/// A chain node that can enumerate transfers to an address.
pub trait DiscoverySource: Sync {
    fn discovers(&self, network: &str) -> bool;
    /// Solana: the token accounts `owner` holds for `mints`.
    fn token_accounts(
        &self,
        owner: &str,
        mints: &[String],
    ) -> impl Future<Output = Result<Vec<String>, DiscoveryError>> + Send;
    /// Polygon: transfers to `address` from `contracts` in the next range
    /// after `checkpoint` (or `lookback` blocks back on the first scan).
    fn evm_range(
        &self,
        address: &str,
        contracts: &[String],
        checkpoint: Option<u64>,
        lookback: u64,
        range: u64,
    ) -> impl Future<Output = Result<EvmRange, DiscoveryError>> + Send;
    /// Solana: finalized signatures of `account`, newest first, older than
    /// `before` and newer than `until`.
    fn signatures(
        &self,
        account: &str,
        until: Option<&str>,
        before: Option<&str>,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<Signature>, DiscoveryError>> + Send;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoveryOwner {
    pub network: String,
    pub owner: String,
    pub mints: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoveryCursor {
    pub id: Uuid,
    pub network: String,
    pub chain_family: ChainFamily,
    pub scan_address: String,
    pub owner: String,
    pub tokens: Vec<String>,
    pub checkpoint: Option<String>,
    pub pass_head: Option<String>,
    pub pass_before: Option<String>,
}

/// What one page moves the cursor to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoveryPage {
    pub transactions: Vec<String>,
    pub checkpoint: Option<String>,
    pub pass_head: Option<String>,
    pub pass_before: Option<String>,
    pub complete: bool,
}

pub trait DiscoveryStore: Sync {
    fn owners(
        &self,
        limit: u32,
        refresh_seconds: u32,
    ) -> impl Future<Output = Result<Vec<DiscoveryOwner>, DepositError>> + Send;
    fn record_accounts(
        &self,
        owner: &DiscoveryOwner,
        accounts: &[String],
    ) -> impl Future<Output = Result<(), DepositError>> + Send;
    fn record_owner_failure(
        &self,
        owner: &DiscoveryOwner,
    ) -> impl Future<Output = Result<(), DepositError>> + Send;
    fn work(
        &self,
        limit: u32,
    ) -> impl Future<Output = Result<Vec<DiscoveryCursor>, DepositError>> + Send;
    /// CONTINUE, COMPLETE or STALE (the cursor moved meanwhile).
    fn record_page(
        &self,
        cursor: &DiscoveryCursor,
        page: &DiscoveryPage,
        interval_seconds: u32,
    ) -> impl Future<Output = Result<String, DepositError>> + Send;
    fn record_failure(
        &self,
        cursor: Uuid,
        error: DiscoveryError,
    ) -> impl Future<Output = Result<(), DepositError>> + Send;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DiscoverySettings {
    /// Seconds between completed scans of one cursor (15–3600).
    pub interval_seconds: u32,
    /// Polygon blocks scanned back on an address's first scan.
    pub lookback_blocks: u64,
    /// Polygon blocks per `eth_getLogs` request.
    pub range_blocks: u64,
    /// Seconds between safety-net refreshes of a Solana owner's token
    /// accounts (60–86 400). New accounts are found sooner: the owner address
    /// has its own cursor, and a transaction found there refreshes at once.
    pub refresh_seconds: u32,
}

impl Default for DiscoverySettings {
    fn default() -> Self {
        Self {
            interval_seconds: 60,
            // About a day of Polygon PoS blocks.
            lookback_blocks: 43_200,
            range_blocks: 2_000,
            refresh_seconds: 900,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct DiscoveryReport {
    pub pages: u32,
    pub transactions: u32,
    pub accounts: u32,
    pub failures: u32,
    pub rate_limited: u32,
    pub stale: u32,
    pub unserved: u32,
}

impl DiscoveryReport {
    pub const fn worked(&self) -> bool {
        self.pages + self.accounts + self.failures > 0
    }
}

pub struct DepositDiscovery<S, C> {
    store: S,
    sources: Vec<C>,
    settings: DiscoverySettings,
}

impl<S: DiscoveryStore, C: DiscoverySource> DepositDiscovery<S, C> {
    pub fn new(store: S, sources: Vec<C>, settings: DiscoverySettings) -> Self {
        Self {
            store,
            sources,
            settings,
        }
    }

    pub async fn run_once(&self, limit: u32) -> Result<DiscoveryReport, DepositError> {
        let mut report = DiscoveryReport::default();
        // Networks that rate-limited us this pass are not asked again in it.
        let mut paused: Vec<String> = Vec::new();
        for owner in self
            .store
            .owners(limit, self.settings.refresh_seconds)
            .await?
        {
            let Some(source) = self.sources.iter().find(|s| s.discovers(&owner.network)) else {
                report.unserved += 1;
                continue;
            };
            if paused.contains(&owner.network) {
                continue;
            }
            match source.token_accounts(&owner.owner, &owner.mints).await {
                Ok(accounts) => {
                    self.store.record_accounts(&owner, &accounts).await?;
                    report.accounts += u32::try_from(accounts.len()).unwrap_or(u32::MAX);
                }
                Err(error) => {
                    if error == DiscoveryError::RateLimited {
                        report.rate_limited += 1;
                        paused.push(owner.network.clone());
                    }
                    report.failures += 1;
                    self.store.record_owner_failure(&owner).await?;
                }
            }
        }
        for cursor in self.store.work(limit).await? {
            let Some(source) = self.sources.iter().find(|s| s.discovers(&cursor.network)) else {
                report.unserved += 1;
                continue;
            };
            if paused.contains(&cursor.network) {
                continue;
            }
            let page = match cursor.chain_family {
                ChainFamily::Evm => self.evm_page(source, &cursor).await,
                ChainFamily::Solana => solana_page(source, &cursor).await,
            };
            match page {
                Ok(page) => {
                    let outcome = self
                        .store
                        .record_page(&cursor, &page, self.settings.interval_seconds)
                        .await?;
                    if outcome == "STALE" {
                        report.stale += 1;
                    } else {
                        report.pages += 1;
                        report.transactions +=
                            u32::try_from(page.transactions.len()).unwrap_or(u32::MAX);
                    }
                }
                Err(error) => {
                    if error == DiscoveryError::RateLimited {
                        report.rate_limited += 1;
                        paused.push(cursor.network.clone());
                    }
                    report.failures += 1;
                    self.store.record_failure(cursor.id, error).await?;
                }
            }
        }
        Ok(report)
    }

    async fn evm_page(
        &self,
        source: &C,
        cursor: &DiscoveryCursor,
    ) -> Result<DiscoveryPage, DiscoveryError> {
        let checkpoint = match cursor.checkpoint.as_deref() {
            None => None,
            Some(text) => Some(text.parse::<u64>().map_err(|_| DiscoveryError::Invalid)?),
        };
        let range = source
            .evm_range(
                &cursor.scan_address,
                &cursor.tokens,
                checkpoint,
                self.settings.lookback_blocks,
                self.settings.range_blocks,
            )
            .await?;
        if checkpoint.is_some_and(|done| range.scanned_to < done) {
            return Err(DiscoveryError::Invalid);
        }
        Ok(DiscoveryPage {
            transactions: range.transactions,
            checkpoint: Some(range.scanned_to.to_string()),
            pass_head: None,
            pass_before: None,
            complete: !range.more,
        })
    }
}

/// One Solana page: newest first from `pass_before` (or the newest) down to
/// the checkpoint. A full page continues the pass from its oldest signature;
/// a short page completes it and the newest signature of the pass becomes
/// the checkpoint. Failed transactions page the cursor but ask for nothing.
async fn solana_page<C: DiscoverySource>(
    source: &C,
    cursor: &DiscoveryCursor,
) -> Result<DiscoveryPage, DiscoveryError> {
    let signatures = source
        .signatures(
            &cursor.scan_address,
            cursor.checkpoint.as_deref(),
            cursor.pass_before.as_deref(),
            SOLANA_PAGE,
        )
        .await?;
    if signatures.len() > SOLANA_PAGE as usize {
        return Err(DiscoveryError::Invalid);
    }
    let head = cursor
        .pass_head
        .clone()
        .or_else(|| signatures.first().map(|s| s.signature.clone()));
    let transactions = signatures
        .iter()
        .filter(|s| s.succeeded)
        .map(|s| s.signature.clone())
        .collect();
    if signatures.len() < SOLANA_PAGE as usize {
        return Ok(DiscoveryPage {
            transactions,
            checkpoint: head.or_else(|| cursor.checkpoint.clone()),
            pass_head: None,
            pass_before: None,
            complete: true,
        });
    }
    Ok(DiscoveryPage {
        transactions,
        checkpoint: cursor.checkpoint.clone(),
        pass_head: head,
        pass_before: signatures.last().map(|s| s.signature.clone()),
        complete: false,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    #[derive(Default)]
    struct Store {
        cursors: Mutex<Vec<DiscoveryCursor>>,
        owners: Mutex<Vec<DiscoveryOwner>>,
        hints: Mutex<Vec<String>>,
        failures: Mutex<Vec<(Uuid, DiscoveryError)>>,
        accounts: Mutex<Vec<String>>,
    }

    impl DiscoveryStore for Store {
        async fn owners(&self, _: u32, _: u32) -> Result<Vec<DiscoveryOwner>, DepositError> {
            Ok(std::mem::take(&mut *self.owners.lock().unwrap()))
        }
        async fn record_accounts(
            &self,
            owner: &DiscoveryOwner,
            accounts: &[String],
        ) -> Result<(), DepositError> {
            for account in accounts {
                self.accounts.lock().unwrap().push(account.clone());
                let mut cursors = self.cursors.lock().unwrap();
                let id = Uuid::from_u128(0x5000 + cursors.len() as u128);
                cursors.push(DiscoveryCursor {
                    id,
                    network: owner.network.clone(),
                    chain_family: ChainFamily::Solana,
                    scan_address: account.clone(),
                    owner: owner.owner.clone(),
                    tokens: owner.mints.clone(),
                    checkpoint: None,
                    pass_head: None,
                    pass_before: None,
                });
            }
            Ok(())
        }
        async fn record_owner_failure(&self, _: &DiscoveryOwner) -> Result<(), DepositError> {
            Ok(())
        }
        async fn work(&self, _: u32) -> Result<Vec<DiscoveryCursor>, DepositError> {
            Ok(self.cursors.lock().unwrap().clone())
        }
        async fn record_page(
            &self,
            cursor: &DiscoveryCursor,
            page: &DiscoveryPage,
            _: u32,
        ) -> Result<String, DepositError> {
            let mut cursors = self.cursors.lock().unwrap();
            let stored = cursors.iter_mut().find(|c| c.id == cursor.id).unwrap();
            if stored.checkpoint != cursor.checkpoint || stored.pass_before != cursor.pass_before {
                return Ok("STALE".into());
            }
            self.hints
                .lock()
                .unwrap()
                .extend(page.transactions.iter().cloned());
            stored.checkpoint = page.checkpoint.clone();
            stored.pass_head = page.pass_head.clone();
            stored.pass_before = page.pass_before.clone();
            Ok(if page.complete {
                "COMPLETE"
            } else {
                "CONTINUE"
            }
            .into())
        }
        async fn record_failure(
            &self,
            cursor: Uuid,
            error: DiscoveryError,
        ) -> Result<(), DepositError> {
            self.failures.lock().unwrap().push((cursor, error));
            Ok(())
        }
    }

    /// A chain with a fixed signature history (newest first) per account and
    /// fixed Polygon logs per block.
    struct Chain {
        history: Vec<Signature>,
        logs: Vec<(u64, String)>,
        finalized: u64,
        fail: Option<DiscoveryError>,
    }

    impl DiscoverySource for Chain {
        fn discovers(&self, network: &str) -> bool {
            matches!(network, "solana" | "polygon")
        }
        async fn token_accounts(
            &self,
            _: &str,
            _: &[String],
        ) -> Result<Vec<String>, DiscoveryError> {
            Ok(vec!["Acct1111111111111111111111111111111".into()])
        }
        async fn evm_range(
            &self,
            _: &str,
            _: &[String],
            checkpoint: Option<u64>,
            lookback: u64,
            range: u64,
        ) -> Result<EvmRange, DiscoveryError> {
            if let Some(error) = self.fail {
                return Err(error);
            }
            let from = checkpoint.map_or(self.finalized.saturating_sub(lookback), |c| c + 1);
            let to = (from + range - 1).min(self.finalized);
            Ok(EvmRange {
                transactions: self
                    .logs
                    .iter()
                    .filter(|(block, _)| (from..=to).contains(block))
                    .map(|(_, tx)| tx.clone())
                    .collect(),
                scanned_to: to,
                more: to < self.finalized,
            })
        }
        async fn signatures(
            &self,
            _: &str,
            until: Option<&str>,
            before: Option<&str>,
            limit: u32,
        ) -> Result<Vec<Signature>, DiscoveryError> {
            if let Some(error) = self.fail {
                return Err(error);
            }
            let start = before.map_or(0, |b| {
                self.history.iter().position(|s| s.signature == b).unwrap() + 1
            });
            let end = until.map_or(self.history.len(), |u| {
                self.history
                    .iter()
                    .position(|s| s.signature == u)
                    .unwrap_or(self.history.len())
            });
            Ok(self.history[start..end.max(start)]
                .iter()
                .take(limit as usize)
                .cloned()
                .collect())
        }
    }

    fn signature(n: usize, succeeded: bool) -> Signature {
        Signature {
            signature: format!("sig{n:04}"),
            succeeded,
        }
    }

    fn evm_cursor() -> DiscoveryCursor {
        DiscoveryCursor {
            id: Uuid::from_u128(1),
            network: "polygon".into(),
            chain_family: ChainFamily::Evm,
            scan_address: "0xabc".into(),
            owner: "0xabc".into(),
            tokens: vec!["0xtoken".into()],
            checkpoint: None,
            pass_head: None,
            pass_before: None,
        }
    }

    #[tokio::test]
    async fn solana_passes_page_back_to_the_checkpoint_and_never_skip() {
        // 250 signatures, newest first; one failed transaction.
        let history: Vec<Signature> = (0..250).rev().map(|n| signature(n, n != 7)).collect();
        let store = Store::default();
        store.owners.lock().unwrap().push(DiscoveryOwner {
            network: "solana".into(),
            owner: "Owner111111111111111111111111111111".into(),
            mints: vec!["Mint".into()],
        });
        let chain = Chain {
            history,
            logs: vec![],
            finalized: 0,
            fail: None,
        };
        let discovery = DepositDiscovery::new(store, vec![chain], DiscoverySettings::default());
        // Pages of 100, 100 and 50: the pass completes on the third.
        for _ in 0..3 {
            discovery.run_once(10).await.unwrap();
        }
        let hints = discovery.store.hints.lock().unwrap().clone();
        assert_eq!(hints.len(), 249, "every successful transaction, once");
        assert!(!hints.contains(&"sig0007".to_owned()));
        let cursor = discovery.store.cursors.lock().unwrap()[0].clone();
        assert_eq!(cursor.checkpoint.as_deref(), Some("sig0249"));
        assert_eq!((cursor.pass_head, cursor.pass_before), (None, None));
        // Nothing new: a further pass asks for nothing.
        discovery.run_once(10).await.unwrap();
        assert_eq!(discovery.store.hints.lock().unwrap().len(), 249);
    }

    #[tokio::test]
    async fn polygon_ranges_advance_only_over_finalized_blocks() {
        let store = Store::default();
        store.cursors.lock().unwrap().push(evm_cursor());
        let chain = Chain {
            history: vec![],
            logs: vec![
                (95_000, "0xold".into()),
                (99_000, "0xa".into()),
                (100_000, "0xb".into()),
            ],
            finalized: 100_000,
            fail: None,
        };
        let settings = DiscoverySettings {
            lookback_blocks: 3_000,
            range_blocks: 2_000,
            ..DiscoverySettings::default()
        };
        let discovery = DepositDiscovery::new(store, vec![chain], settings);
        discovery.run_once(10).await.unwrap();
        discovery.run_once(10).await.unwrap();
        assert_eq!(
            *discovery.store.hints.lock().unwrap(),
            vec!["0xa".to_owned(), "0xb".to_owned()]
        );
        let cursor = discovery.store.cursors.lock().unwrap()[0].clone();
        assert_eq!(cursor.checkpoint.as_deref(), Some("100000"));
        discovery.run_once(10).await.unwrap();
        assert_eq!(discovery.store.hints.lock().unwrap().len(), 2);
    }

    #[tokio::test]
    async fn a_rate_limited_node_backs_off_without_moving_the_cursor() {
        let store = Store::default();
        store.cursors.lock().unwrap().push(evm_cursor());
        let chain = Chain {
            history: vec![],
            logs: vec![(1, "0xa".into())],
            finalized: 10,
            fail: Some(DiscoveryError::RateLimited),
        };
        let discovery = DepositDiscovery::new(store, vec![chain], DiscoverySettings::default());
        let report = discovery.run_once(10).await.unwrap();
        assert_eq!((report.rate_limited, report.pages), (1, 0));
        assert_eq!(
            *discovery.store.failures.lock().unwrap(),
            vec![(Uuid::from_u128(1), DiscoveryError::RateLimited)]
        );
        assert_eq!(discovery.store.cursors.lock().unwrap()[0].checkpoint, None);
        assert!(discovery.store.hints.lock().unwrap().is_empty());
    }
}
