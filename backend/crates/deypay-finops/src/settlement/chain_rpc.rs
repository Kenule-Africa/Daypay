//! Chain evidence from JSON-RPC nodes for Polygon PoS and Solana
//! (IMP-P9-004, IMP-P10-010/012): the production [`ChainTransferSource`] and
//! [`BalanceSource`] behind deposit finality, withdrawal settlement and custody
//! reconciliation.
//!
//! * Polygon PoS (EVM, chain id 137): `eth_getTransactionReceipt`, ERC-20
//!   `Transfer(address,address,uint256)` logs, and finality from the
//!   `finalized` block tag (Heimdall v2 milestones; a node that does not serve
//!   the tag gets no answer recorded, it never falls back to a depth count).
//! * Solana (mainnet-beta genesis): `getTransaction` with `jsonParsed`
//!   encoding at `finalized` commitment (falling back to `confirmed` only to
//!   report "seen, not final"), SPL Token `transfer`/`transferChecked`
//!   instructions (outer and inner) to token accounts owned by the recipient.
//!
//! The node URL is a secret (providers embed API keys in it): it is never
//! logged and only HTTPS is accepted. Each source checks at startup that its
//! node serves the expected chain. A source that cannot answer returns an
//! error, so nothing is recorded; it never guesses.
use crate::deposits::discovery::{DiscoveryError, DiscoverySource, EvmRange, Signature};
use crate::deposits::service::{
    ChainEvidence, ChainReport, ChainTransfer, ChainTransferSource, SourceError, VerificationTarget,
};
use crate::withdrawals::service::{BalanceEvidence, BalanceSource, BalanceTarget};
use deypay_shared::types::wallet::ChainFamily;
use reqwest::Url;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fmt;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use zeroize::Zeroizing;

const MAX_BODY: usize = 4 * 1024 * 1024;
/// keccak256("Transfer(address,address,uint256)").
const TRANSFER_TOPIC: &str = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef";
const POLYGON_CHAIN_ID: &str = "0x89";
const SOLANA_MAINNET_GENESIS: &str = "5eykt4UsFv8P8NJdTREpY1vzqKqZKvdpKuc147dw2N9d";
const SPL_PROGRAMS: [&str; 2] = ["spl-token", "spl-token-2022"];

/// One chain source: the DEYPAY network it serves and its node.
pub struct ChainRpc {
    network: String,
    family: ChainFamily,
    client: reqwest::Client,
    url: Zeroizing<String>,
}

impl fmt::Debug for ChainRpc {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("ChainRpc")
            .field("network", &self.network)
            .field("family", &self.family)
            .finish_non_exhaustive()
    }
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| i64::try_from(elapsed.as_secs()).unwrap_or(i64::MAX))
        .unwrap_or(0)
}

impl ChainRpc {
    /// The sources configured for this process: `POLYGON_RPC_URL` serves the
    /// DEYPAY network `polygon`, `SOLANA_RPC_URL` serves `solana`. Both are
    /// optional; a set value must be an HTTPS URL. `CHAIN_RPC_TIMEOUT_SECONDS`
    /// bounds every request (5–60, default 15).
    pub fn from_env(get: impl Fn(&str) -> Option<String>) -> Result<Vec<Self>, &'static str> {
        let timeout = match get("CHAIN_RPC_TIMEOUT_SECONDS") {
            None => Duration::from_secs(15),
            Some(text) => text
                .parse::<u64>()
                .ok()
                .filter(|seconds| (5..=60).contains(seconds))
                .map(Duration::from_secs)
                .ok_or("Invalid CHAIN_RPC_TIMEOUT_SECONDS")?,
        };
        let mut sources = Vec::new();
        for (variable, network, family) in [
            ("POLYGON_RPC_URL", "polygon", ChainFamily::Evm),
            ("SOLANA_RPC_URL", "solana", ChainFamily::Solana),
        ] {
            let Some(url) = get(variable).map(Zeroizing::new) else {
                continue;
            };
            let parsed = Url::parse(url.as_str()).map_err(|_| "Invalid chain RPC URL")?;
            if parsed.scheme() != "https" || parsed.host_str().is_none() {
                return Err("Chain RPC URLs must be HTTPS");
            }
            sources.push(Self::build(network, family, url, timeout, true)?);
        }
        Ok(sources)
    }

    /// TEST ONLY: a source against a loopback node simulator.
    pub fn loopback(network: &str, family: ChainFamily, url: &str) -> Result<Self, &'static str> {
        let parsed = Url::parse(url).map_err(|_| "Invalid chain RPC URL")?;
        if !matches!(parsed.host_str(), Some("127.0.0.1" | "localhost")) {
            return Err("loopback only");
        }
        Self::build(
            network,
            family,
            Zeroizing::new(url.to_owned()),
            Duration::from_secs(5),
            false,
        )
    }

    fn build(
        network: &str,
        family: ChainFamily,
        url: Zeroizing<String>,
        timeout: Duration,
        https_only: bool,
    ) -> Result<Self, &'static str> {
        let client = reqwest::Client::builder()
            .https_only(https_only)
            .connect_timeout(Duration::from_secs(5))
            .timeout(timeout)
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(|_| "Cannot configure the chain RPC transport")?;
        Ok(Self {
            network: network.to_owned(),
            family,
            client,
            url,
        })
    }

    pub fn network(&self) -> &str {
        &self.network
    }

    /// Checks that the node serves the expected chain (Polygon PoS mainnet,
    /// chain id 137; Solana mainnet-beta, by its genesis hash).
    pub async fn verify_chain(&self) -> Result<(), &'static str> {
        let (method, expected) = match self.family {
            ChainFamily::Evm => ("eth_chainId", POLYGON_CHAIN_ID),
            ChainFamily::Solana => ("getGenesisHash", SOLANA_MAINNET_GENESIS),
        };
        let (result, _) = self
            .call(method, json!([]))
            .await
            .map_err(|_| "The chain RPC node did not answer")?;
        if result.as_str() == Some(expected) {
            Ok(())
        } else {
            Err("The chain RPC node serves another chain")
        }
    }

    async fn call(&self, method: &str, params: Value) -> Result<(Value, Vec<u8>), SourceError> {
        self.request(method, params)
            .await
            .map_err(|error| match error {
                DiscoveryError::Invalid => SourceError::Invalid,
                DiscoveryError::RateLimited | DiscoveryError::Unavailable => {
                    SourceError::Unavailable
                }
            })
    }

    /// One JSON-RPC request. HTTP 429 and the JSON-RPC "limit exceeded"
    /// codes are told apart so discovery can back off that node.
    async fn request(
        &self,
        method: &str,
        params: Value,
    ) -> Result<(Value, Vec<u8>), DiscoveryError> {
        let body = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
        let mut response = self
            .client
            .post(self.url.as_str())
            .json(&body)
            .send()
            .await
            .map_err(|_| DiscoveryError::Unavailable)?;
        if response.status() == reqwest::StatusCode::TOO_MANY_REQUESTS {
            return Err(DiscoveryError::RateLimited);
        }
        if !response.status().is_success() {
            return Err(DiscoveryError::Unavailable);
        }
        let mut raw = Vec::new();
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|_| DiscoveryError::Unavailable)?
        {
            if raw.len() + chunk.len() > MAX_BODY {
                return Err(DiscoveryError::Unavailable);
            }
            raw.extend_from_slice(&chunk);
        }
        let mut answer: Value =
            serde_json::from_slice(&raw).map_err(|_| DiscoveryError::Invalid)?;
        if let Some(error) = answer.get("error").filter(|error| !error.is_null()) {
            // -32005: "limit exceeded" (EVM providers); 429 in the body (Solana).
            return Err(match error.get("code").and_then(Value::as_i64) {
                Some(-32005 | 429) => DiscoveryError::RateLimited,
                _ => DiscoveryError::Unavailable,
            });
        }
        let result = answer
            .get_mut("result")
            .map(Value::take)
            .ok_or(DiscoveryError::Invalid)?;
        Ok((result, raw))
    }

    fn evidence(report: ChainReport, reference: String, parts: &[&[u8]]) -> ChainEvidence {
        let mut digest = Sha256::new();
        for part in parts {
            digest.update(part);
        }
        ChainEvidence {
            report,
            evidence_reference: reference,
            sha256: digest.finalize().into(),
            observed_at: now(),
        }
    }

    async fn finalized_block(&self) -> Result<(u64, Vec<u8>), SourceError> {
        let (block, raw) = self
            .call("eth_getBlockByNumber", json!(["finalized", false]))
            .await?;
        let number = block
            .get("number")
            .and_then(Value::as_str)
            .and_then(hex_u64)
            .ok_or(SourceError::Invalid)?;
        Ok((number, raw))
    }

    fn check_canonical_receipt(
        receipt: &Value,
        canonical: &Value,
        expected_block: u64,
    ) -> Result<(), SourceError> {
        let receipt_block = receipt
            .get("blockNumber")
            .and_then(Value::as_str)
            .and_then(hex_u64)
            .ok_or(SourceError::Invalid)?;
        let canonical_block = canonical
            .get("number")
            .and_then(Value::as_str)
            .and_then(hex_u64)
            .ok_or(SourceError::Invalid)?;
        let receipt_hash = receipt
            .get("blockHash")
            .and_then(Value::as_str)
            .filter(|hash| valid_block_hash(hash))
            .ok_or(SourceError::Invalid)?;
        let canonical_hash = canonical
            .get("hash")
            .and_then(Value::as_str)
            .filter(|hash| valid_block_hash(hash))
            .ok_or(SourceError::Invalid)?;
        if receipt_block != expected_block
            || canonical_block != expected_block
            || !receipt_hash.eq_ignore_ascii_case(canonical_hash)
        {
            return Err(SourceError::Invalid);
        }
        Ok(())
    }

    async fn evm_inspect(&self, target: &VerificationTarget) -> Result<ChainEvidence, SourceError> {
        let hash = target.transaction_hash.to_ascii_lowercase();
        let (receipt, raw_receipt) = self
            .call("eth_getTransactionReceipt", json!([hash]))
            .await?;
        let reference = |finalized: Option<u64>| {
            format!(
                "rpc:{}:receipt:{hash}:finalized:{}",
                self.network,
                finalized.map_or_else(|| "-".to_owned(), |n| n.to_string())
            )
        };
        if receipt.is_null() {
            return Ok(Self::evidence(
                ChainReport::NotFound,
                reference(None),
                &[raw_receipt.as_slice()],
            ));
        }
        if receipt
            .get("transactionHash")
            .and_then(Value::as_str)
            .map(str::to_ascii_lowercase)
            != Some(hash.clone())
        {
            return Err(SourceError::Invalid);
        }
        let block = receipt
            .get("blockNumber")
            .and_then(Value::as_str)
            .and_then(hex_u64)
            .ok_or(SourceError::Invalid)?;
        let (finalized, raw_block) = self.finalized_block().await?;
        let block_tag = format!("0x{block:x}");
        let (canonical, raw_canonical) = self
            .call("eth_getBlockByNumber", json!([block_tag, false]))
            .await?;
        Self::check_canonical_receipt(&receipt, &canonical, block)?;
        let transaction_final = block <= finalized;
        let parts: [&[u8]; 3] = [&raw_receipt, &raw_block, &raw_canonical];
        match receipt.get("status").and_then(Value::as_str) {
            Some("0x1") => {}
            Some("0x0") if transaction_final => {
                return Ok(Self::evidence(
                    ChainReport::Failed,
                    reference(Some(finalized)),
                    &parts,
                ));
            }
            Some("0x0") => {
                let pending = ChainReport::Included {
                    transfers: Vec::new(),
                    transaction_final: false,
                };
                return Ok(Self::evidence(pending, reference(Some(finalized)), &parts));
            }
            _ => return Err(SourceError::Invalid),
        }
        let recipient = target.recipient.to_ascii_lowercase();
        let mut transfers = Vec::new();
        for log in receipt
            .get("logs")
            .and_then(Value::as_array)
            .ok_or(SourceError::Invalid)?
        {
            if log.get("removed").and_then(Value::as_bool) == Some(true) {
                continue;
            }
            let topics: Vec<&str> = log
                .get("topics")
                .and_then(Value::as_array)
                .map(|topics| topics.iter().filter_map(Value::as_str).collect())
                .unwrap_or_default();
            if topics.len() != 3 || !topics[0].eq_ignore_ascii_case(TRANSFER_TOPIC) {
                continue;
            }
            let to = topic_address(topics[2]).ok_or(SourceError::Invalid)?;
            if to != recipient {
                continue;
            }
            let contract = log
                .get("address")
                .and_then(Value::as_str)
                .map(str::to_ascii_lowercase)
                .filter(|address| address.len() == 42 && address.starts_with("0x"))
                .ok_or(SourceError::Invalid)?;
            let index = log
                .get("logIndex")
                .and_then(Value::as_str)
                .and_then(hex_u64)
                .ok_or(SourceError::Invalid)?;
            let amount = log
                .get("data")
                .and_then(Value::as_str)
                .and_then(hex_decimal)
                .ok_or(SourceError::Invalid)?;
            transfers.push(ChainTransfer {
                transfer_index: format!("log:{index}"),
                token_contract: contract,
                recipient: to,
                memo: None,
                amount_base_units: amount,
                block_reference: block.to_string(),
                confirmations: None,
                finalized: transaction_final,
            });
        }
        let report = ChainReport::Included {
            transfers,
            transaction_final,
        };
        Ok(Self::evidence(report, reference(Some(finalized)), &parts))
    }

    async fn solana_transaction(
        &self,
        signature: &str,
        commitment: &str,
    ) -> Result<(Value, Vec<u8>), SourceError> {
        self.call(
            "getTransaction",
            json!([signature, {"encoding": "jsonParsed", "commitment": commitment,
                               "maxSupportedTransactionVersion": 0}]),
        )
        .await
    }

    async fn solana_inspect(
        &self,
        target: &VerificationTarget,
    ) -> Result<ChainEvidence, SourceError> {
        let signature = target.transaction_hash.as_str();
        let (mut transaction, mut raw) = self.solana_transaction(signature, "finalized").await?;
        let mut finalized = true;
        if transaction.is_null() {
            finalized = false;
            (transaction, raw) = self.solana_transaction(signature, "confirmed").await?;
        }
        let reference = format!(
            "rpc:{}:transaction:{signature}:{}",
            self.network,
            if finalized { "finalized" } else { "confirmed" }
        );
        if transaction.is_null() {
            return Ok(Self::evidence(
                ChainReport::NotFound,
                reference,
                &[raw.as_slice()],
            ));
        }
        let slot = transaction
            .get("slot")
            .and_then(Value::as_u64)
            .ok_or(SourceError::Invalid)?;
        let meta = transaction.get("meta").ok_or(SourceError::Invalid)?;
        if meta.get("err").is_some_and(|err| !err.is_null()) {
            let report = if finalized {
                ChainReport::Failed
            } else {
                ChainReport::Included {
                    transfers: Vec::new(),
                    transaction_final: false,
                }
            };
            return Ok(Self::evidence(report, reference, &[raw.as_slice()]));
        }
        let transfers = solana_transfers(&transaction, &target.recipient, slot, finalized)?;
        let report = ChainReport::Included {
            transfers,
            transaction_final: finalized,
        };
        Ok(Self::evidence(report, reference, &[raw.as_slice()]))
    }
}

/// The owner and mint of every token account the transaction touched, from
/// its pre- and post-token balances.
fn token_accounts(transaction: &Value) -> Result<HashMap<String, (String, String)>, SourceError> {
    let keys: Vec<String> = transaction
        .pointer("/transaction/message/accountKeys")
        .and_then(Value::as_array)
        .ok_or(SourceError::Invalid)?
        .iter()
        .map(|key| {
            key.as_str()
                .or_else(|| key.get("pubkey").and_then(Value::as_str))
                .map(str::to_owned)
                .ok_or(SourceError::Invalid)
        })
        .collect::<Result<_, _>>()?;
    let mut accounts = HashMap::new();
    for balances in ["/meta/preTokenBalances", "/meta/postTokenBalances"] {
        for balance in transaction
            .pointer(balances)
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            let index = balance
                .get("accountIndex")
                .and_then(Value::as_u64)
                .ok_or(SourceError::Invalid)?;
            let account = keys
                .get(usize::try_from(index).map_err(|_| SourceError::Invalid)?)
                .ok_or(SourceError::Invalid)?;
            let mint = balance
                .get("mint")
                .and_then(Value::as_str)
                .ok_or(SourceError::Invalid)?;
            let Some(owner) = balance.get("owner").and_then(Value::as_str) else {
                continue;
            };
            accounts.insert(account.clone(), (mint.to_owned(), owner.to_owned()));
        }
    }
    Ok(accounts)
}

/// Every SPL Token transfer in the transaction to a token account owned by
/// `recipient`, identified by its instruction path (`ix:<outer>` or
/// `ix:<outer>.<inner>`).
fn solana_transfers(
    transaction: &Value,
    recipient: &str,
    slot: u64,
    finalized: bool,
) -> Result<Vec<ChainTransfer>, SourceError> {
    let accounts = token_accounts(transaction)?;
    let mut found = Vec::new();
    let mut consider = |path: String, instruction: &Value| -> Result<(), SourceError> {
        let program = instruction.get("program").and_then(Value::as_str);
        if !program.is_some_and(|program| SPL_PROGRAMS.contains(&program)) {
            return Ok(());
        }
        let Some(parsed) = instruction.get("parsed") else {
            return Ok(());
        };
        let kind = parsed.get("type").and_then(Value::as_str);
        if !matches!(kind, Some("transfer" | "transferChecked")) {
            return Ok(());
        }
        let info = parsed.get("info").ok_or(SourceError::Invalid)?;
        let destination = info
            .get("destination")
            .and_then(Value::as_str)
            .ok_or(SourceError::Invalid)?;
        let Some((mint, owner)) = accounts.get(destination) else {
            return Ok(());
        };
        if let Some(declared) = info.get("mint").and_then(Value::as_str)
            && declared != mint
        {
            return Err(SourceError::Invalid);
        }
        if owner != recipient {
            return Ok(());
        }
        let amount = info
            .get("amount")
            .and_then(Value::as_str)
            .or_else(|| info.pointer("/tokenAmount/amount").and_then(Value::as_str))
            .filter(|amount| {
                !amount.is_empty()
                    && amount.len() <= 78
                    && amount.bytes().all(|b| b.is_ascii_digit())
            })
            .ok_or(SourceError::Invalid)?;
        let significant = amount.trim_start_matches('0');
        found.push(ChainTransfer {
            transfer_index: path,
            token_contract: mint.clone(),
            recipient: owner.clone(),
            memo: None,
            amount_base_units: if significant.is_empty() {
                "0".to_owned()
            } else {
                significant.to_owned()
            },
            block_reference: slot.to_string(),
            confirmations: None,
            finalized,
        });
        Ok(())
    };
    let outer = transaction
        .pointer("/transaction/message/instructions")
        .and_then(Value::as_array)
        .ok_or(SourceError::Invalid)?;
    for (index, instruction) in outer.iter().enumerate() {
        consider(format!("ix:{index}"), instruction)?;
    }
    for group in transaction
        .pointer("/meta/innerInstructions")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let outer_index = group
            .get("index")
            .and_then(Value::as_u64)
            .ok_or(SourceError::Invalid)?;
        for (inner, instruction) in group
            .get("instructions")
            .and_then(Value::as_array)
            .ok_or(SourceError::Invalid)?
            .iter()
            .enumerate()
        {
            consider(format!("ix:{outer_index}.{inner}"), instruction)?;
        }
    }
    Ok(found)
}

impl ChainTransferSource for ChainRpc {
    fn serves(&self, network: &str) -> bool {
        network == self.network
    }

    async fn inspect(&self, target: &VerificationTarget) -> Result<ChainEvidence, SourceError> {
        if target.network != self.network || target.chain_family != self.family {
            return Err(SourceError::Invalid);
        }
        match self.family {
            ChainFamily::Evm => self.evm_inspect(target).await,
            ChainFamily::Solana => self.solana_inspect(target).await,
        }
    }
}

impl BalanceSource for ChainRpc {
    fn serves_balances(&self, network: &str) -> bool {
        network == self.network
    }

    async fn token_balance(&self, target: &BalanceTarget) -> Result<BalanceEvidence, SourceError> {
        if target.network != self.network || target.chain_family != self.family {
            return Err(SourceError::Invalid);
        }
        match self.family {
            ChainFamily::Evm => {
                let address = target.address.to_ascii_lowercase();
                let holder = address
                    .strip_prefix("0x")
                    .filter(|hex| hex.len() == 40)
                    .ok_or(SourceError::Invalid)?;
                let (finalized, raw_block) = self.finalized_block().await?;
                let call = json!([{"to": target.token_contract.to_ascii_lowercase(),
                                   "data": format!("0x70a08231{holder:0>64}")},
                                  format!("0x{finalized:x}")]);
                let (result, raw_call) = self.call("eth_call", call).await?;
                let balance = result
                    .as_str()
                    .and_then(hex_decimal)
                    .ok_or(SourceError::Invalid)?;
                let mut digest = Sha256::new();
                digest.update(&raw_block);
                digest.update(&raw_call);
                Ok(BalanceEvidence {
                    base_units: balance,
                    block_reference: finalized.to_string(),
                    evidence_reference: format!(
                        "rpc:{}:balanceOf:{address}@{finalized}",
                        self.network
                    ),
                    sha256: digest.finalize().into(),
                    observed_at: now(),
                })
            }
            ChainFamily::Solana => {
                let (result, raw) = self
                    .call(
                        "getTokenAccountsByOwner",
                        json!([target.address, {"mint": target.token_contract},
                               {"encoding": "jsonParsed", "commitment": "finalized"}]),
                    )
                    .await?;
                let slot = result
                    .pointer("/context/slot")
                    .and_then(Value::as_u64)
                    .ok_or(SourceError::Invalid)?;
                let mut total: u128 = 0;
                for account in result
                    .get("value")
                    .and_then(Value::as_array)
                    .ok_or(SourceError::Invalid)?
                {
                    let amount = account
                        .pointer("/account/data/parsed/info/tokenAmount/amount")
                        .and_then(Value::as_str)
                        .and_then(|text| text.parse::<u128>().ok())
                        .ok_or(SourceError::Invalid)?;
                    total = total.checked_add(amount).ok_or(SourceError::Invalid)?;
                }
                Ok(BalanceEvidence {
                    base_units: total.to_string(),
                    block_reference: slot.to_string(),
                    evidence_reference: format!(
                        "rpc:{}:tokenAccounts:{}@{slot}",
                        self.network, target.address
                    ),
                    sha256: Sha256::digest(&raw).into(),
                    observed_at: now(),
                })
            }
        }
    }
}

fn hex_u64(text: &str) -> Option<u64> {
    let digits = text.strip_prefix("0x")?;
    if digits.is_empty() || digits.len() > 16 {
        return None;
    }
    u64::from_str_radix(digits, 16).ok()
}

fn valid_block_hash(hash: &str) -> bool {
    hash.strip_prefix("0x").is_some_and(|digits| {
        digits.len() == 64 && digits.bytes().all(|byte| byte.is_ascii_hexdigit())
    })
}

/// The address in an indexed `address` topic (the last 20 bytes).
fn topic_address(topic: &str) -> Option<String> {
    let digits = topic
        .strip_prefix("0x")
        .filter(|digits| digits.len() == 64)?;
    if !digits.bytes().all(|b| b.is_ascii_hexdigit()) || !digits[..24].bytes().all(|b| b == b'0') {
        return None;
    }
    Some(format!("0x{}", digits[24..].to_ascii_lowercase()))
}

fn base58(text: &str, min: usize, max: usize) -> bool {
    (min..=max).contains(&text.len())
        && text
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() && !matches!(b, b'0' | b'O' | b'I' | b'l'))
}

fn evm_hash(text: &str) -> bool {
    text.len() == 66 && text.starts_with("0x") && text[2..].bytes().all(|b| b.is_ascii_hexdigit())
}

/// The transactions of `eth_getLogs` results, in order and once each. Every
/// log must be a `Transfer` to `recipient`, inside the range and not removed.
fn evm_log_transactions(
    logs: &Value,
    recipient: &str,
    from: u64,
    to: u64,
) -> Result<Vec<String>, DiscoveryError> {
    let mut found: Vec<String> = Vec::new();
    for log in logs.as_array().ok_or(DiscoveryError::Invalid)? {
        if log.get("removed").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let topics = log
            .get("topics")
            .and_then(Value::as_array)
            .ok_or(DiscoveryError::Invalid)?;
        let to_address = topics
            .get(2)
            .and_then(Value::as_str)
            .and_then(topic_address);
        let block = log
            .get("blockNumber")
            .and_then(Value::as_str)
            .and_then(hex_u64)
            .ok_or(DiscoveryError::Invalid)?;
        if topics.first().and_then(Value::as_str) != Some(TRANSFER_TOPIC)
            || to_address.as_deref() != Some(recipient)
            || !(from..=to).contains(&block)
        {
            return Err(DiscoveryError::Invalid);
        }
        let hash = log
            .get("transactionHash")
            .and_then(Value::as_str)
            .filter(|hash| evm_hash(hash))
            .ok_or(DiscoveryError::Invalid)?
            .to_ascii_lowercase();
        if !found.contains(&hash) {
            found.push(hash);
        }
    }
    Ok(found)
}

impl DiscoverySource for ChainRpc {
    fn discovers(&self, network: &str) -> bool {
        network == self.network
    }

    async fn token_accounts(
        &self,
        owner: &str,
        mints: &[String],
    ) -> Result<Vec<String>, DiscoveryError> {
        if self.family != ChainFamily::Solana || !base58(owner, 32, 44) {
            return Err(DiscoveryError::Invalid);
        }
        let mut accounts: Vec<String> = Vec::new();
        for mint in mints {
            let (result, _) = self
                .request(
                    "getTokenAccountsByOwner",
                    json!([owner, {"mint": mint},
                           {"encoding": "jsonParsed", "commitment": "finalized"}]),
                )
                .await?;
            for entry in result
                .get("value")
                .and_then(Value::as_array)
                .ok_or(DiscoveryError::Invalid)?
            {
                let account = entry
                    .get("pubkey")
                    .and_then(Value::as_str)
                    .filter(|key| base58(key, 32, 44))
                    .ok_or(DiscoveryError::Invalid)?;
                if !accounts.iter().any(|known| known == account) {
                    accounts.push(account.to_owned());
                }
            }
        }
        if accounts.len() > 100 {
            return Err(DiscoveryError::Invalid);
        }
        Ok(accounts)
    }

    async fn evm_range(
        &self,
        address: &str,
        contracts: &[String],
        checkpoint: Option<u64>,
        lookback: u64,
        range: u64,
    ) -> Result<EvmRange, DiscoveryError> {
        let recipient = address.to_ascii_lowercase();
        let holder = recipient
            .strip_prefix("0x")
            .filter(|hex| hex.len() == 40 && hex.bytes().all(|b| b.is_ascii_hexdigit()))
            .ok_or(DiscoveryError::Invalid)?;
        if self.family != ChainFamily::Evm || range == 0 {
            return Err(DiscoveryError::Invalid);
        }
        let (finalized, _) = self.finalized_block().await.map_err(|error| match error {
            SourceError::Invalid => DiscoveryError::Invalid,
            SourceError::Unavailable => DiscoveryError::Unavailable,
        })?;
        let from = checkpoint.map_or(finalized.saturating_sub(lookback), |done| done + 1);
        if from > finalized {
            return Ok(EvmRange {
                transactions: Vec::new(),
                scanned_to: checkpoint.unwrap_or(finalized),
                more: false,
            });
        }
        let to = from.saturating_add(range - 1).min(finalized);
        let transactions = if contracts.is_empty() {
            Vec::new()
        } else {
            let addresses: Vec<String> = contracts.iter().map(|c| c.to_ascii_lowercase()).collect();
            let (logs, _) = self
                .request(
                    "eth_getLogs",
                    json!([{"fromBlock": format!("0x{from:x}"), "toBlock": format!("0x{to:x}"),
                            "address": addresses,
                            "topics": [TRANSFER_TOPIC, null, format!("0x{holder:0>64}")]}]),
                )
                .await?;
            evm_log_transactions(&logs, &recipient, from, to)?
        };
        Ok(EvmRange {
            transactions,
            scanned_to: to,
            more: to < finalized,
        })
    }

    async fn signatures(
        &self,
        account: &str,
        until: Option<&str>,
        before: Option<&str>,
        limit: u32,
    ) -> Result<Vec<Signature>, DiscoveryError> {
        if self.family != ChainFamily::Solana || !base58(account, 32, 44) {
            return Err(DiscoveryError::Invalid);
        }
        let mut options = json!({"limit": limit, "commitment": "finalized"});
        if let Some(until) = until {
            options["until"] = json!(until);
        }
        if let Some(before) = before {
            options["before"] = json!(before);
        }
        let (result, _) = self
            .request("getSignaturesForAddress", json!([account, options]))
            .await?;
        let entries = result.as_array().ok_or(DiscoveryError::Invalid)?;
        if entries.len() > limit as usize {
            return Err(DiscoveryError::Invalid);
        }
        entries
            .iter()
            .map(|entry| {
                let signature = entry
                    .get("signature")
                    .and_then(Value::as_str)
                    .filter(|s| base58(s, 64, 88))
                    .ok_or(DiscoveryError::Invalid)?;
                Ok(Signature {
                    signature: signature.to_owned(),
                    succeeded: entry.get("err").is_none_or(Value::is_null),
                })
            })
            .collect()
    }
}

/// A `0x`-prefixed hexadecimal unsigned integer (up to 256 bits) in decimal.
pub fn hex_decimal(text: &str) -> Option<String> {
    let digits = text.strip_prefix("0x")?;
    if digits.is_empty() || digits.len() > 64 || !digits.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    // Base 10^9 limbs, least significant first.
    let mut limbs: Vec<u64> = vec![0];
    for nibble in digits.bytes() {
        let mut carry = u64::from(char::from(nibble).to_digit(16)?);
        for limb in &mut limbs {
            let value = *limb * 16 + carry;
            *limb = value % 1_000_000_000;
            carry = value / 1_000_000_000;
        }
        while carry > 0 {
            limbs.push(carry % 1_000_000_000);
            carry /= 1_000_000_000;
        }
    }
    let mut text = limbs.last().map(u64::to_string).unwrap_or_default();
    for limb in limbs.iter().rev().skip(1) {
        text.push_str(&format!("{limb:09}"));
    }
    Some(text)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hexadecimal_amounts_convert_exactly() {
        assert_eq!(hex_decimal("0x0").as_deref(), Some("0"));
        assert_eq!(hex_decimal("0x989680").as_deref(), Some("10000000"));
        assert_eq!(
            hex_decimal(&format!("0x{}", "f".repeat(64))).as_deref(),
            Some("115792089237316195423570985008687907853269984665640564039457584007913129639935")
        );
        assert_eq!(
            hex_decimal("0x00000000000000000000000000000000000000000000000000000000000f4240")
                .as_deref(),
            Some("1000000")
        );
        for bad in ["", "0x", "989680", "0xzz", &format!("0x{}", "1".repeat(65))] {
            assert_eq!(hex_decimal(bad), None, "{bad}");
        }
        assert_eq!(hex_u64("0x1b4"), Some(436));
        assert_eq!(hex_u64("1b4"), None);
    }

    #[test]
    fn evm_receipt_must_match_the_canonical_block_at_its_height() {
        let hash = format!("0x{}", "ab".repeat(32));
        let receipt = json!({"blockNumber": "0x10", "blockHash": hash});
        let canonical = json!({"number": "0x10", "hash": format!("0x{}", "AB".repeat(32))});
        assert!(ChainRpc::check_canonical_receipt(&receipt, &canonical, 16).is_ok());

        let different_hash = json!({"number": "0x10", "hash": format!("0x{}", "cd".repeat(32))});
        assert_eq!(
            ChainRpc::check_canonical_receipt(&receipt, &different_hash, 16).err(),
            Some(SourceError::Invalid)
        );
        let different_height = json!({"number": "0x11", "hash": format!("0x{}", "ab".repeat(32))});
        assert_eq!(
            ChainRpc::check_canonical_receipt(&receipt, &different_height, 16).err(),
            Some(SourceError::Invalid)
        );
        assert!(!valid_block_hash("0xabc"));
    }

    #[test]
    fn discovered_logs_must_be_transfers_to_the_address_in_range() {
        let recipient = "0x2c7536e3605d9c16a7a3d7b1898e529396a65c23";
        let topic = "0x0000000000000000000000002c7536e3605d9c16a7a3d7b1898e529396a65c23";
        let tx = format!("0x{}", "AB".repeat(32));
        let log = |block: &str, to: &str| {
            json!({"topics": [TRANSFER_TOPIC, topic, to], "blockNumber": block,
                   "transactionHash": tx, "removed": false})
        };
        let logs = json!([log("0x10", topic), log("0x11", topic),
                          {"removed": true, "topics": [], "blockNumber": "0x0"}]);
        assert_eq!(
            evm_log_transactions(&logs, recipient, 16, 17).unwrap(),
            [tx.to_ascii_lowercase()]
        );
        let other = "0x000000000000000000000000ffffffffffffffffffffffffffffffffffffffff";
        assert_eq!(
            evm_log_transactions(&json!([log("0x10", other)]), recipient, 16, 17).err(),
            Some(DiscoveryError::Invalid)
        );
        assert_eq!(
            evm_log_transactions(&json!([log("0x20", topic)]), recipient, 16, 17).err(),
            Some(DiscoveryError::Invalid)
        );
        assert!(base58(
            "5eykt4UsFv8P8NJdTREpY1vzqKqZKvdpKuc147dw2N9d",
            32,
            44
        ));
        assert!(!base58("0OIl", 1, 44));
    }

    #[test]
    fn transfer_topics_carry_a_padded_address() {
        assert_eq!(
            topic_address("0x0000000000000000000000002C7536E3605D9C16a7a3D7b1898e529396a65c23")
                .as_deref(),
            Some("0x2c7536e3605d9c16a7a3d7b1898e529396a65c23")
        );
        assert_eq!(
            topic_address("0x1000000000000000000000002c7536e3605d9c16a7a3d7b1898e529396a65c23"),
            None
        );
    }

    #[test]
    fn solana_transfers_are_found_by_owner_mint_and_instruction_path() {
        let mint = "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
        let transaction = json!({
            "slot": 300,
            "transaction": {"message": {
                "accountKeys": [{"pubkey": "Sender"}, {"pubkey": "DestTokenAccount"}, {"pubkey": "OtherTokenAccount"}],
                "instructions": [
                    {"program": "spl-token", "parsed": {"type": "transferChecked", "info": {
                        "destination": "DestTokenAccount", "mint": mint,
                        "tokenAmount": {"amount": "2500000"}}}},
                    {"program": "system", "parsed": {"type": "transfer", "info": {"destination": "DestTokenAccount"}}}
                ]}},
            "meta": {
                "err": null,
                "postTokenBalances": [
                    {"accountIndex": 1, "mint": mint, "owner": "RecipientWallet"},
                    {"accountIndex": 2, "mint": mint, "owner": "SomeoneElse"}
                ],
                "innerInstructions": [{"index": 0, "instructions": [
                    {"program": "spl-token", "parsed": {"type": "transfer", "info": {
                        "destination": "DestTokenAccount", "amount": "500000"}}},
                    {"program": "spl-token", "parsed": {"type": "transfer", "info": {
                        "destination": "OtherTokenAccount", "amount": "9"}}}
                ]}]
            }
        });
        let found = solana_transfers(&transaction, "RecipientWallet", 300, true).unwrap();
        assert_eq!(
            found
                .iter()
                .map(|t| (t.transfer_index.as_str(), t.amount_base_units.as_str()))
                .collect::<Vec<_>>(),
            [("ix:0", "2500000"), ("ix:0.0", "500000")]
        );
        assert!(
            found
                .iter()
                .all(|t| t.token_contract == mint && t.finalized && t.block_reference == "300")
        );
        // A declared mint that disagrees with the token account is invalid evidence.
        let mut forged = transaction.clone();
        forged["transaction"]["message"]["instructions"][0]["parsed"]["info"]["mint"] =
            json!("Another");
        assert_eq!(
            solana_transfers(&forged, "RecipientWallet", 300, true).err(),
            Some(SourceError::Invalid)
        );
    }

    #[test]
    fn sources_accept_only_https_node_urls() {
        let only = |values: &'static [(&'static str, &'static str)]| {
            ChainRpc::from_env(move |name| {
                values
                    .iter()
                    .find(|(k, _)| *k == name)
                    .map(|(_, v)| (*v).to_owned())
            })
        };
        assert!(only(&[]).unwrap().is_empty());
        let sources = only(&[("POLYGON_RPC_URL", "https://polygon.example/v2/secret")]).unwrap();
        assert_eq!(sources.len(), 1);
        assert!(sources[0].serves("polygon") && !sources[0].serves("solana"));
        assert!(!format!("{:?}", sources[0]).contains("secret"));
        assert!(only(&[("SOLANA_RPC_URL", "http://solana.example")]).is_err());
        assert!(only(&[("SOLANA_RPC_URL", "not a url")]).is_err());
        assert!(only(&[("CHAIN_RPC_TIMEOUT_SECONDS", "2")]).is_err());
    }
}
