//! Capture the opaque creation credential and verify provider-executed address bindings.

use crate::keys::{self, KeyFormat};
use crate::onswitch::{ApiError, ProviderWallet, WalletApi};
use crate::policy::KeyAlgorithm;
use crate::protector::KeyProtector;
use crate::secret::SecretText;
use crate::vault::{CustodyError, Vault};
use deypay_shared::types::wallet::ChainFamily;
use sha2::{Digest, Sha256};
use sqlx::Row;
use std::collections::HashMap;
use uuid::Uuid;

/// What one request's provisioning step did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// The authenticated provider address is attached.
    Attached,
    /// Nothing to do, or another signer holds the wallet.
    Skipped,
    /// The provider's answer left the wallet uncertain or absent; it is
    /// recovered on a later pass (the reason is a provider-wallet outcome).
    Deferred(&'static str),
    /// The request failed with this code; nothing was attached.
    Failed(&'static str),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ProvisioningReport {
    pub attached: u32,
    pub deferred: u32,
    pub failed: u32,
    pub errors: u32,
}

impl ProvisioningReport {
    pub fn worked(&self) -> bool {
        self.attached + self.failed > 0
    }
}

struct Claim {
    action: String,
    provider_wallet: Option<Uuid>,
    reference: Option<String>,
    external_wallet: Option<String>,
    network_code: String,
    family: ChainFamily,
    address_key: String,
    lease: Option<Uuid>,
}

pub struct Provisioner<'a, P> {
    vault: &'a Vault<P>,
    api: &'a WalletApi,
    lease_seconds: i32,
}

impl<'a, P: KeyProtector> Provisioner<'a, P> {
    pub fn new(vault: &'a Vault<P>, api: &'a WalletApi, lease_seconds: i32) -> Self {
        Self {
            vault,
            api,
            lease_seconds,
        }
    }

    /// Consume an explicit, single-use recovery approval outside the onboarding path.
    pub async fn recover_approved(&self) -> Result<bool, CustodyError> {
        let row: Option<(Uuid, String, serde_json::Value)> = sqlx::query_as(
            "SELECT wallet,external_id,address_map FROM custody.claim_provider_export()",
        )
        .fetch_optional(self.vault.pool())
        .await?;
        let Some((wallet, external, addresses)) = row else {
            return Ok(false);
        };
        let stored = ProviderWallet {
            id: external.clone(),
            name: None,
            addresses: serde_json::from_value(addresses)
                .map_err(|_| CustodyError::Unexpected("stored provider map"))?,
        };
        let (verified, _) = self
            .api
            .wallet(&external)
            .await
            .map_err(|_| CustodyError::Unexpected("recovery read"))?;
        let digest = address_digest(&verified)?;
        if verified.id != external || digest != address_digest(&stored)? {
            return Err(CustodyError::Unexpected("recovery identity"));
        }
        let evm = verified
            .addresses
            .get("POLYGON")
            .ok_or(CustodyError::Unexpected("missing EVM address"))?;
        let capture = self.vault.prepare_capture(wallet).await?;
        let secret = self
            .api
            .export(&external)
            .await
            .map_err(|_| CustodyError::Unexpected("recovery export"))?;
        if !key_controls(ChainFamily::Evm, evm, &secret) {
            return Err(CustodyError::Unexpected("recovery EVM proof"));
        }
        self.vault
            .capture(wallet, None, &external, &digest, &secret, capture)
            .await?;
        Ok(true)
    }

    /// Automatic onboarding (migration 202612050001): creates missing wallet
    /// profiles of eligible customers and opens a provisioning request for
    /// every route without an address, within the creation gate and the retry
    /// backoff. Idempotent; returns how many requests it opened.
    pub async fn enqueue(&self, limit: i32) -> Result<i32, CustodyError> {
        let opened: i32 = sqlx::query_scalar("SELECT custody.enqueue_automatic_provisioning($1)")
            .bind(limit)
            .fetch_one(self.vault.pool())
            .await?;
        Ok(opened)
    }

    /// Works through up to `limit` open requests. A failure on one request is
    /// logged and never holds back the others.
    pub async fn run_once(&self, limit: i32) -> Result<ProvisioningReport, CustodyError> {
        let requests: Vec<Uuid> = sqlx::query_scalar("SELECT custody.provisioning_candidates($1)")
            .bind(limit)
            .fetch_all(self.vault.pool())
            .await?;
        let mut report = ProvisioningReport::default();
        let mut verified_wallets = HashMap::new();
        for request in requests {
            match self.process(request, &mut verified_wallets).await {
                Ok(Step::Attached) => report.attached += 1,
                Ok(Step::Skipped) => {}
                Ok(Step::Deferred(reason)) => {
                    tracing::warn!(%request, reason, "custodial wallet deferred");
                    report.deferred += 1;
                }
                Ok(Step::Failed(code)) => {
                    tracing::warn!(%request, code, "deposit address request failed");
                    report.failed += 1;
                }
                Err(error) => {
                    tracing::error!(%request, integrity = error.is_integrity_failure(), "custodial wallet processing failed");
                    // An independent database transaction closes an open attempt
                    // even when verification or import rolled its transaction back.
                    self.fail(request, "CUSTODY_PROCESSING_ERROR").await?;
                    report.errors += 1;
                }
            }
        }
        Ok(report)
    }

    async fn claim(&self, request: Uuid) -> Result<Claim, CustodyError> {
        let mut transaction = self.vault.begin().await?;
        let row = sqlx::query(
            "SELECT action, provider_wallet_id, wallet_reference, external_wallet_id, customer_id, network_id,
                    network_code, chain_family, provider_address_key, key_in_custody, lease
             FROM custody.begin_wallet_provisioning($1, $2)",
        )
        .bind(request)
        .bind(self.lease_seconds)
        .fetch_one(&mut *transaction)
        .await?;
        let claim = Claim {
            action: row.try_get("action")?,
            provider_wallet: row.try_get("provider_wallet_id")?,
            reference: row.try_get("wallet_reference")?,
            external_wallet: row.try_get("external_wallet_id")?,
            network_code: row.try_get("network_code")?,
            family: ChainFamily::parse(row.try_get("chain_family")?)
                .ok_or(CustodyError::Unexpected("chain family"))?,
            address_key: row.try_get("provider_address_key")?,
            lease: row.try_get("lease")?,
        };
        transaction.commit().await?;
        Ok(claim)
    }

    /// Records a creation or lookup that produced no wallet.
    async fn outcome(
        &self,
        claim: &Claim,
        outcome: &'static str,
        code: &'static str,
    ) -> Result<Step, CustodyError> {
        sqlx::query("SELECT custody.record_provider_wallet_outcome($1, $2, $3, $4)")
            .bind(claim.provider_wallet)
            .bind(claim.lease)
            .bind(outcome)
            .bind(code)
            .execute(self.vault.pool())
            .await?;
        Ok(Step::Deferred(code))
    }

    async fn fail(&self, request: Uuid, code: &'static str) -> Result<Step, CustodyError> {
        sqlx::query("SELECT custody.fail_wallet_provisioning($1,$2)")
            .bind(request)
            .bind(code)
            .execute(self.vault.pool())
            .await?;
        Ok(Step::Failed(code))
    }

    async fn refuse_route(
        &self,
        request: Uuid,
        claim: &Claim,
        code: &'static str,
    ) -> Result<Step, CustodyError> {
        if claim.lease.is_some() {
            // The credential contains the external identity. A sibling route
            // can continue from it without creating or exporting another key.
            self.outcome(claim, "UNKNOWN", code).await?;
        }
        self.fail(request, code).await
    }

    pub async fn provision(&self, request: Uuid) -> Result<Step, CustodyError> {
        self.process(request, &mut HashMap::new()).await
    }

    async fn process(
        &self,
        request: Uuid,
        cache: &mut HashMap<String, (ProviderWallet, [u8; 32])>,
    ) -> Result<Step, CustodyError> {
        let claim = self.claim(request).await?;
        if matches!(claim.action.as_str(), "DONE" | "BUSY") {
            return Ok(Step::Skipped);
        }
        let step = self.process_claim(request, &claim, cache).await?;
        // Use the existing durable route backoff and exhaustion policy. A
        // deferred provider call used to leave SUBMITTED live every six seconds.
        if let Step::Deferred(code) = step {
            self.fail(request, code).await?;
        }
        Ok(step)
    }

    async fn process_claim(
        &self,
        request: Uuid,
        claim: &Claim,
        cache: &mut HashMap<String, (ProviderWallet, [u8; 32])>,
    ) -> Result<Step, CustodyError> {
        let wallet_id = claim
            .provider_wallet
            .ok_or(CustodyError::Unexpected("wallet identity"))?;
        if claim.action == "REVIEW" {
            return self.fail(request, "PROVIDER_WALLET_REVIEW").await;
        }
        let saved: Option<(String, Vec<u8>)> = sqlx::query_as(
            "SELECT external_wallet_id,address_digest FROM custody.captured_wallet_identity($1,$2)",
        )
        .bind(wallet_id)
        .bind(request)
        .fetch_optional(self.vault.pool())
        .await?;
        let mut expected = saved.as_ref().map(|(_, digest)| digest.clone());
        let external = if let Some((id, _)) = &saved {
            if claim
                .external_wallet
                .as_ref()
                .is_some_and(|stored| stored != id)
            {
                return self
                    .refuse_route(request, claim, "PROVIDER_WALLET_INCONSISTENT")
                    .await;
            }
            id.clone()
        } else {
            match claim.action.as_str() {
                "CREATE" => {
                    let reference = claim
                        .reference
                        .as_deref()
                        .ok_or(CustodyError::Unexpected("wallet reference"))?;
                    let capture = match self.vault.prepare_capture(wallet_id).await {
                        Ok(key) => key,
                        Err(_) => {
                            return self
                                .outcome(claim, "REFUSED", "CAPTURE_PROTECTOR_UNAVAILABLE")
                                .await;
                        }
                    };
                    let created = match self.api.create(reference).await {
                        Ok(created) => created,
                        Err(ApiError::NotSent) => {
                            return self.outcome(claim, "REFUSED", "PROVIDER_UNREACHABLE").await;
                        }
                        Err(ApiError::Refused(409)) => {
                            return self
                                .outcome(claim, "UNKNOWN", "CREATION_OUTCOME_UNKNOWN")
                                .await;
                        }
                        Err(e @ ApiError::Refused(_)) => {
                            return self.outcome(claim, "PERMANENT", e.code()).await;
                        }
                        Err(_) => {
                            return self
                                .outcome(claim, "UNKNOWN", "CREATION_OUTCOME_UNKNOWN")
                                .await;
                        }
                    };
                    let digest = address_digest(&created.wallet)?;
                    self.vault
                        .capture(
                            wallet_id,
                            claim.lease,
                            &created.wallet.id,
                            &digest,
                            &created.private_key,
                            capture,
                        )
                        .await?;
                    expected = Some(digest.to_vec());
                    created.wallet.id
                }
                "RECOVER" if claim.external_wallet.is_none() => {
                    let reference = claim
                        .reference
                        .as_deref()
                        .ok_or(CustodyError::Unexpected("wallet reference"))?;
                    match self.api.wallets_named(reference).await {
                        Ok(wallets) if wallets.len() == 1 => {
                            expected = Some(address_digest(&wallets[0])?.to_vec());
                            wallets[0].id.clone()
                        }
                        Ok(wallets) if wallets.is_empty() => {
                            return self
                                .outcome(claim, "ABSENT", "PROVIDER_WALLET_ABSENT")
                                .await;
                        }
                        Ok(_) => {
                            return self
                                .outcome(claim, "AMBIGUOUS", "DUPLICATE_PROVIDER_WALLETS")
                                .await;
                        }
                        Err(e) => return self.outcome(claim, "UNKNOWN", e.code()).await,
                    }
                }
                "RECOVER" | "ATTACH" => claim
                    .external_wallet
                    .clone()
                    .ok_or(CustodyError::Unexpected("provider wallet"))?,
                _ => return Err(CustodyError::Unexpected("wallet action")),
            }
        };
        let (verified, evidence) = if let Some(read) = cache.get(&external) {
            read.clone()
        } else {
            match self.api.wallet(&external).await {
                Ok(read) => {
                    cache.insert(external.clone(), read.clone());
                    read
                }
                Err(e) if claim.lease.is_some() => {
                    return self.outcome(claim, "UNKNOWN", e.code()).await;
                }
                Err(e) => return Ok(Step::Deferred(e.code())),
            }
        };
        let digest = address_digest(&verified)?;
        // Older envelopes used the exact (case-preserving) JSON map as AAD.
        // Accept that original fingerprint too; never rewrite an envelope.
        let raw = serde_json::to_vec(&verified.addresses)
            .map_err(|_| CustodyError::Unexpected("address map"))?;
        let original: [u8; 32] = Sha256::digest(raw).into();
        if verified.id != external
            || expected
                .as_deref()
                .is_some_and(|d| d != digest && d != original && claim.action != "ATTACH")
        {
            if claim.lease.is_some() {
                return self
                    .outcome(claim, "PERMANENT", "PROVIDER_WALLET_INCONSISTENT")
                    .await;
            }
            return self.fail(request, "PROVIDER_WALLET_INCONSISTENT").await;
        }
        let addresses = serde_json::to_value(&verified.addresses)
            .map_err(|_| CustodyError::Unexpected("addresses"))?;
        let Some(address) = verified.addresses.get(&claim.address_key) else {
            return self
                .refuse_route(request, claim, "PROVIDER_ADDRESS_MISSING")
                .await;
        };
        if claim.family.canonical_address(address).is_none() {
            return self
                .refuse_route(request, claim, "PROVIDER_WALLET_INCONSISTENT")
                .await;
        }
        let mut transaction = self.vault.begin().await?;
        let attached = sqlx::query(
            "SELECT address_id
             FROM custody.complete_wallet_provisioning($1, $2, $3, $4, $5, $6)",
        )
        .bind(request)
        .bind(claim.provider_wallet)
        .bind(claim.lease)
        .bind(&verified.id)
        .bind(&addresses)
        .bind(evidence.as_slice())
        .fetch_optional(&mut *transaction)
        .await;
        if let Err(sqlx::Error::Database(error)) = &attached
            && matches!(error.code().as_deref(), Some("CU004" | "CU001" | "CU005"))
        {
            transaction.rollback().await?;
            return self
                .refuse_route(request, claim, "PROVIDER_WALLET_INCONSISTENT")
                .await;
        }
        if attached?.is_none() {
            // The registry may change after the claim. Never publish a newly
            // CREATED wallet if completion could not attach its verified route.
            transaction.rollback().await?;
            return self
                .refuse_route(request, claim, "PROVIDER_ADDRESS_MISSING")
                .await;
        }
        sqlx::query("SELECT custody.confirm_wallet_provisioning($1)")
            .bind(request)
            .execute(&mut *transaction)
            .await?;
        transaction.commit().await?;
        tracing::info!(%request, network = %claim.network_code, "custodial deposit address attached");
        Ok(Step::Attached)
    }
}

fn address_digest(wallet: &ProviderWallet) -> Result<[u8; 32], CustodyError> {
    // Sorted provider map; independent of JSON member order.
    let mut canonical = wallet.addresses.clone();
    for address in canonical.values_mut() {
        if let Some(normalized) = ChainFamily::Evm.canonical_address(address) {
            *address = normalized;
        }
    }
    let bytes =
        serde_json::to_vec(&canonical).map_err(|_| CustodyError::Unexpected("address map"))?;
    Ok(Sha256::digest(bytes).into())
}

/// A candidate encoding. Only an exact independent address match establishes control.
pub fn key_format(family: ChainFamily) -> KeyFormat {
    match family {
        ChainFamily::Evm => KeyFormat::Secp256k1Hex,
        ChainFamily::Solana => KeyFormat::Ed25519SeedHex,
    }
}

/// Whether a provider-issued key derives `address` on a network of this
/// family. Only a yes or no leaves this crate; the key itself never does.
pub fn key_controls(family: ChainFamily, address: &str, text: &SecretText) -> bool {
    controlling_key(family, address, text).is_ok()
}

/// The key, parsed in the family's form, only if it derives `address`.
fn controlling_key(
    family: ChainFamily,
    address: &str,
    text: &SecretText,
) -> Result<crate::secret::SecretKey, keys::KeyError> {
    let format = key_format(family);
    let secret = keys::parse_key(format, text.expose())?;
    keys::verify_controls(family, KeyAlgorithm::for_family(family), address, &secret)?;
    Ok(secret)
}

#[cfg(test)]
mod tests {
    use super::*;
    use zeroize::Zeroizing;

    fn text(value: &str) -> SecretText {
        SecretText::new(Zeroizing::new(value.to_owned())).unwrap()
    }

    #[test]
    fn a_provider_key_is_accepted_only_for_the_address_it_derives() {
        // Public test vectors: the secp256k1 scalar 1 and RFC 8032 test 1.
        let evm = text("0x0000000000000000000000000000000000000000000000000000000000000001");
        assert!(
            controlling_key(
                ChainFamily::Evm,
                "0x7e5f4552091a69125d5dfcb7b8c2659029395bdf",
                &evm
            )
            .is_ok()
        );
        assert_eq!(
            controlling_key(
                ChainFamily::Evm,
                "0x2c7536e3605d9c16a7a3d7b1898e529396a65c23",
                &evm
            )
            .err(),
            Some(keys::KeyError::AddressMismatch)
        );
        let seed = text("0x9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60");
        assert!(
            controlling_key(
                ChainFamily::Solana,
                "FVen3X669xLzsi6N2V91DoiyzHzg1uAgqiT8jZ9nS96Z",
                &seed
            )
            .is_ok()
        );
        // The same key does not derive an unrelated Solana address.
        assert_eq!(
            controlling_key(
                ChainFamily::Solana,
                "586Z7H2vpX9qNhN2T4e9Utugie3ogjbxzGaMtM3E6HR5",
                &seed
            )
            .err(),
            Some(keys::KeyError::AddressMismatch)
        );
        assert_eq!(key_format(ChainFamily::Evm), KeyFormat::Secp256k1Hex);
        assert_eq!(key_format(ChainFamily::Solana), KeyFormat::Ed25519SeedHex);
    }
}
