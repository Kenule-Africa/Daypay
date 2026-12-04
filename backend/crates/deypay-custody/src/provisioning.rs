//! Custodial OnSwitch wallet provisioning, run by the custody signer.
//!
//! One deposit-address request at a time:
//!
//! 1. `custody.begin_wallet_provisioning` revalidates the request (Phase 6
//!    rules) and says what to do: create the customer's provider wallet,
//!    recover a creation whose outcome was lost, or attach an address of the
//!    wallet that already exists. Creation and recovery are leased, so one
//!    signer at a time talks to the provider about one wallet.
//! 2. The provider is asked (create, or look the wallet up by DEYPAY's name
//!    and export its key). A creation is never repeated after an uncertain
//!    outcome: it is looked up by name first.
//! 3. A second authenticated read (`GET /wallet/{id}`) must report exactly the
//!    same wallet; its digest is the evidence of the address mapping.
//! 4. The key must derive this network's address (secp256k1 for EVM, the
//!    Ed25519 seed for Solana). If it does not, the request fails with
//!    `KEY_DOES_NOT_CONTROL_ADDRESS` and nothing is attached.
//! 5. In one transaction: the provider wallet is recorded, the address is
//!    attached and verified, the key is sealed under AES-256-GCM and stored,
//!    and `custody.confirm_wallet_provisioning` refuses to commit an address
//!    without its key.

use crate::keys::{self, KeyFormat};
use crate::onswitch::{ApiError, ProviderWallet, WalletApi};
use crate::protector::KeyProtector;
use crate::secret::SecretText;
use crate::vault::{CustodyError, ImportRequest, Vault};
use deypay_domain::custody::{CustomerId, KeyAlgorithm, NetworkId};
use deypay_domain::wallet::ChainFamily;
use sqlx::Row;
use uuid::Uuid;

/// What one request's provisioning step did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// The address is attached (and its key sealed when it was not yet).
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
    customer: Uuid,
    network: Uuid,
    network_code: String,
    family: ChainFamily,
    address_key: String,
    key_in_custody: bool,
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
        for request in requests {
            match self.provision(request).await {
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
                    tracing::error!(%request, %error, "custodial wallet provisioning failed; retried later");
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
            customer: row.try_get("customer_id")?,
            network: row.try_get("network_id")?,
            network_code: row.try_get("network_code")?,
            family: ChainFamily::parse(row.try_get("chain_family")?)
                .ok_or(CustodyError::Unexpected("chain family"))?,
            address_key: row.try_get("provider_address_key")?,
            key_in_custody: row.try_get("key_in_custody")?,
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

    pub async fn provision(&self, request: Uuid) -> Result<Step, CustodyError> {
        let claim = self.claim(request).await?;
        let (wallet, key) = match claim.action.as_str() {
            "DONE" | "BUSY" => return Ok(Step::Skipped),
            "CREATE" => {
                let reference = claim
                    .reference
                    .as_deref()
                    .ok_or(CustodyError::Unexpected("wallet reference"))?;
                match self.api.create(reference).await {
                    Ok(created) => (created.wallet, Some(created.private_key)),
                    Err(ApiError::Refused(_)) => {
                        return self.outcome(&claim, "REFUSED", "PROVIDER_REFUSED").await;
                    }
                    Err(_) => {
                        return self
                            .outcome(&claim, "UNKNOWN", "CREATION_OUTCOME_UNKNOWN")
                            .await;
                    }
                }
            }
            "RECOVER" => {
                let found = match (&claim.external_wallet, claim.reference.as_deref()) {
                    (Some(chosen), _) => self
                        .api
                        .wallet(chosen)
                        .await
                        .map(|(wallet, _)| vec![wallet]),
                    (None, Some(reference)) => self.api.wallets_named(reference).await,
                    (None, None) => return Err(CustodyError::Unexpected("wallet reference")),
                };
                let wallet = match found {
                    Ok(mut wallets) if wallets.len() == 1 => wallets.remove(0),
                    Ok(wallets) if wallets.is_empty() => {
                        return self
                            .outcome(&claim, "ABSENT", "PROVIDER_WALLET_ABSENT")
                            .await;
                    }
                    Ok(_) => {
                        return self
                            .outcome(&claim, "AMBIGUOUS", "DUPLICATE_PROVIDER_WALLETS")
                            .await;
                    }
                    Err(_) => return self.outcome(&claim, "UNKNOWN", "LOOKUP_FAILED").await,
                };
                match self.api.export(&wallet.id).await {
                    Ok(key) => (wallet, Some(key)),
                    Err(_) => return self.outcome(&claim, "UNKNOWN", "EXPORT_FAILED").await,
                }
            }
            "ATTACH" => {
                let id = claim
                    .external_wallet
                    .clone()
                    .ok_or(CustodyError::Unexpected("provider wallet"))?;
                let key = if claim.key_in_custody {
                    None
                } else {
                    match self.api.export(&id).await {
                        Ok(key) => Some(key),
                        // The wallet is recorded; the request waits for the provider.
                        Err(_) => return Ok(Step::Deferred("EXPORT_FAILED")),
                    }
                };
                let placeholder = ProviderWallet {
                    id,
                    name: None,
                    addresses: Default::default(),
                };
                (placeholder, key)
            }
            _ => return Err(CustodyError::Unexpected("provisioning action")),
        };
        // The second authenticated read: the provider must report the same
        // wallet; its digest is the address-mapping evidence.
        let (verified, evidence) = match self.api.wallet(&wallet.id).await {
            Ok(read) => read,
            Err(_) if claim.lease.is_some() => {
                return self
                    .outcome(&claim, "UNKNOWN", "VERIFICATION_READ_FAILED")
                    .await;
            }
            Err(_) => return Ok(Step::Deferred("VERIFICATION_READ_FAILED")),
        };
        if verified.id != wallet.id
            || (!wallet.addresses.is_empty() && verified.addresses != wallet.addresses)
        {
            if claim.lease.is_some() {
                return self
                    .outcome(&claim, "UNKNOWN", "PROVIDER_WALLET_INCONSISTENT")
                    .await;
            }
            return Ok(Step::Deferred("PROVIDER_WALLET_INCONSISTENT"));
        }
        let addresses = serde_json::to_value(&verified.addresses)
            .map_err(|_| CustodyError::Unexpected("addresses"))?;
        let address = verified.addresses.get(&claim.address_key).cloned();
        // The key must control this network's address before anything is attached.
        let secret = match (&key, &address) {
            (Some(text), Some(address)) => match controlling_key(claim.family, address, text) {
                Ok(secret) => Some(secret),
                Err(_) => {
                    let mut transaction = self.vault.begin().await?;
                    sqlx::query("SELECT custody.record_provider_wallet($1, $2, $3, $4, $5)")
                        .bind(claim.provider_wallet)
                        .bind(claim.lease)
                        .bind(&verified.id)
                        .bind(&addresses)
                        .bind(evidence.as_slice())
                        .execute(&mut *transaction)
                        .await?;
                    sqlx::query("SELECT custody.fail_wallet_provisioning($1, $2)")
                        .bind(request)
                        .bind("KEY_DOES_NOT_CONTROL_ADDRESS")
                        .execute(&mut *transaction)
                        .await?;
                    transaction.commit().await?;
                    return Ok(Step::Failed("KEY_DOES_NOT_CONTROL_ADDRESS"));
                }
            },
            _ => None,
        };
        drop(key);
        let mut transaction = self.vault.begin().await?;
        let attached = sqlx::query(
            "SELECT address_id, network_id, address, key_in_custody
             FROM custody.complete_wallet_provisioning($1, $2, $3, $4, $5, $6)",
        )
        .bind(request)
        .bind(claim.provider_wallet)
        .bind(claim.lease)
        .bind(&verified.id)
        .bind(&addresses)
        .bind(evidence.as_slice())
        .fetch_optional(&mut *transaction)
        .await?;
        let Some(attached) = attached else {
            transaction.commit().await?;
            return Ok(Step::Failed("PROVIDER_ADDRESS_MISSING"));
        };
        let canonical: String = attached.try_get("address")?;
        if !attached.try_get::<bool, _>("key_in_custody")? {
            let secret = secret
                .as_ref()
                .ok_or(CustodyError::Unexpected("key material"))?;
            let import_reference = format!("onswitch:{}:{}", verified.id, claim.network_code);
            self.vault
                .import_in(
                    &mut transaction,
                    &ImportRequest {
                        customer: CustomerId::new(claim.customer),
                        network: NetworkId::new(claim.network),
                        family: claim.family,
                        address: &canonical,
                        import_reference: &import_reference,
                    },
                    key_format(claim.family),
                    secret,
                )
                .await?;
        }
        drop(secret);
        sqlx::query("SELECT custody.confirm_wallet_provisioning($1)")
            .bind(request)
            .execute(&mut *transaction)
            .await?;
        transaction.commit().await?;
        tracing::info!(%request, network = %claim.network_code, "custodial deposit address attached");
        Ok(Step::Attached)
    }
}

/// OnSwitch's single private key per wallet, read in the form each network
/// family needs: a secp256k1 scalar for EVM, an Ed25519 seed for Solana.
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
