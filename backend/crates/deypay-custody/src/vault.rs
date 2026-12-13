//! The custody vault, over the PostgreSQL custody interface as the custody
//! signer's dedicated login (`deypay_custody_signer`): restricted key import,
//! approved custody jobs (data-key rotation, root-key rewrap, recovery
//! verification) and the transaction-bound signing gate.
//!
//! Every database transaction here is bounded by statement and idle timeouts,
//! so a stalled signer cannot hold the freeze lock or a work lock for long.
//! Work is claimed with row locks that end with the transaction: a crashed
//! signer leaves nothing half-done, and only committed work counts.

mod credential;

pub use crate::envelope::Cipher;
use crate::envelope::{self, EnvelopeError, KeyBinding, SealedKey};
use crate::keys::{self, KeyError, KeyFormat};
use crate::policy::{
    CustodyAction, CustomerId, KeyAlgorithm, KeyLifecycle, NetworkId, RootKeyId,
    SigningAuthorizationId, SigningDecision, WalletKeyId,
};
use crate::protector::{KeyProtector, ProtectorError};
use crate::secret::{DataKey, RandomnessUnavailable, SecretKey};
use deypay_shared::types::wallet::ChainFamily;
use serde_json::Value;
use sha2::{Digest, Sha256};
use sqlx::postgres::PgRow;
use sqlx::{PgConnection, PgPool, Postgres, Row, Transaction};
use std::fmt;
use std::future::Future;
use std::time::Duration;
use uuid::Uuid;

/// Keys rewrapped per transaction during a root-key rotation.
const REWRAP_BATCH: i32 = 50;
/// Authorizations considered per tick, so a deferred one cannot starve others.
const SIGNING_BATCH: i32 = 100;
const REWRAP_FAILED: &str = "a data key failed authentication during the root-key rewrap";

/// Why a custody operation did not complete. Never carries key material.
#[derive(Debug)]
pub enum CustodyError {
    Key(KeyError),
    Envelope(EnvelopeError),
    Protector(ProtectorError),
    /// No active root key, or the configured protector cannot use it.
    RootKey,
    /// The database refused the request; the SQLSTATE (class CU, or LE for
    /// the operator binding) names the rule.
    Refused(String),
    Database(sqlx::Error),
    /// The chain signer could not build or sign the transaction.
    Chain(ChainSignerError),
    /// A signature's commit was lost: the authorization is either signed or
    /// still authorized. It is never re-signed through another route.
    CommitUncertain,
    /// The database returned a value this build does not understand.
    Unexpected(&'static str),
}

impl CustodyError {
    /// Whether stored key material failed authentication or no longer
    /// controls its address (as opposed to an outage or a configuration gap).
    pub fn is_integrity_failure(&self) -> bool {
        matches!(
            self,
            Self::Envelope(EnvelopeError::Authentication | EnvelopeError::Malformed)
                | Self::Protector(ProtectorError::Rejected)
                | Self::Key(KeyError::AddressMismatch | KeyError::Address | KeyError::Algorithm)
        )
    }
}

impl fmt::Display for CustodyError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Key(error) => write!(formatter, "key refused: {error}"),
            Self::Envelope(EnvelopeError::Authentication) => {
                formatter.write_str("sealed key failed authentication")
            }
            Self::Envelope(EnvelopeError::Malformed) => {
                formatter.write_str("sealed key is malformed")
            }
            Self::Envelope(EnvelopeError::Randomness) => {
                formatter.write_str("no randomness available")
            }
            Self::Protector(error) => write!(formatter, "{error}"),
            Self::RootKey => {
                formatter.write_str("no usable active root key for the configured protector")
            }
            Self::Refused(code) => write!(formatter, "refused by the database ({code})"),
            // Database messages never contain bound values such as ciphertexts.
            Self::Database(error) => {
                write!(formatter, "custody database operation failed: {error}")
            }
            Self::Chain(error) => write!(formatter, "chain signer failed: {}", error.0),
            Self::CommitUncertain => {
                formatter.write_str("the signature's commit outcome is unknown")
            }
            Self::Unexpected(what) => write!(formatter, "unexpected {what} from the database"),
        }
    }
}

impl std::error::Error for CustodyError {}

impl From<KeyError> for CustodyError {
    fn from(error: KeyError) -> Self {
        Self::Key(error)
    }
}

impl From<EnvelopeError> for CustodyError {
    fn from(error: EnvelopeError) -> Self {
        Self::Envelope(error)
    }
}

impl From<ProtectorError> for CustodyError {
    fn from(error: ProtectorError) -> Self {
        Self::Protector(error)
    }
}

impl From<RandomnessUnavailable> for CustodyError {
    fn from(_: RandomnessUnavailable) -> Self {
        Self::Envelope(EnvelopeError::Randomness)
    }
}

impl From<sqlx::Error> for CustodyError {
    fn from(error: sqlx::Error) -> Self {
        match error
            .as_database_error()
            .and_then(|database| database.code())
        {
            Some(code) if code.starts_with("CU") || code.starts_with("LE") => {
                Self::Refused(code.into_owned())
            }
            _ => Self::Database(error),
        }
    }
}

/// The key a deposit address is imported with.
pub struct ImportRequest<'a> {
    pub customer: CustomerId,
    pub network: NetworkId,
    pub family: ChainFamily,
    pub address: &'a str,
    /// The importer's idempotency key for this address.
    pub import_reference: &'a str,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ImportOutcome {
    pub wallet_key: WalletKeyId,
    /// `ImportedEncrypted` for a completed import: never `Active`.
    pub lifecycle: KeyLifecycle,
    pub replayed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JobOutcome {
    DataKeyRotated {
        wallet_key: WalletKeyId,
        encryption_version: u32,
    },
    /// The key decrypts and controls its address; activation needs a new
    /// dual-controlled approval.
    RecoveryVerified { wallet_key: WalletKeyId },
    /// One batch rewrapped under the active root key; more may follow.
    Rewrapped { count: usize },
    /// No key uses the old root key any more; it retired.
    RootKeyRetired,
    /// Keys still under the old root key are locked by other work.
    RewrapWaiting,
    /// The job cannot succeed and was closed as failed.
    Failed { reason: &'static str },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SigningOutcome {
    Signed { payload_sha256: [u8; 32] },
    Deferred(String),
    Refused(String),
    Expired,
    Unavailable(String),
}

/// The authorized intent a chain signer turns into one signed transaction.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SigningIntent {
    pub authorization: SigningAuthorizationId,
    pub transaction_id: Uuid,
    pub operation_type: String,
    pub chain_family: ChainFamily,
    pub chain_identifier: String,
    pub token_contract: String,
    pub token_decimals: i16,
    pub source_address: String,
    pub recipient_address: String,
    pub amount_minor: String,
    pub fee_minor: String,
    pub binding_digest: String,
}

/// A chain signer builds the transaction for an authorized intent and signs
/// it. It never signs caller-supplied bytes. No production chain signer is
/// implemented: chain signing stays disabled until a transaction builder is
/// verified for a network (see docs/engineering/CUSTODY.md).
pub trait ChainSigner: Send + Sync {
    fn family(&self) -> ChainFamily;

    fn sign(
        &self,
        intent: &SigningIntent,
        key: &SecretKey,
    ) -> impl Future<Output = Result<Vec<u8>, ChainSignerError>> + Send;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ChainSignerError(pub &'static str);

#[derive(Debug, Clone, PartialEq, Eq)]
struct RootKey {
    id: RootKeyId,
    protector: String,
    reference: String,
}

struct StoredKey {
    binding: KeyBinding,
    lifecycle: KeyLifecycle,
    sealed: SealedKey,
    wrapped: Vec<u8>,
    root: RootKey,
}

/// How a claimed custody job ends when it does not succeed.
enum Failure {
    /// Close the job as failed; `failed_key` failed an integrity check.
    Permanent {
        reason: &'static str,
        failed_key: Option<WalletKeyId>,
    },
    /// Roll back and retry later (outage, configuration, database).
    Transient(CustodyError),
}

impl From<CustodyError> for Failure {
    fn from(error: CustodyError) -> Self {
        Self::Transient(error)
    }
}

impl From<sqlx::Error> for Failure {
    fn from(error: sqlx::Error) -> Self {
        Self::Transient(error.into())
    }
}

/// An integrity failure closes the job; anything else is retried.
fn on_key(error: CustodyError, key: WalletKeyId, reason: &'static str) -> Failure {
    if error.is_integrity_failure() {
        Failure::Permanent {
            reason,
            failed_key: Some(key),
        }
    } else {
        Failure::Transient(error)
    }
}

fn lifecycle_of(value: &str) -> Result<KeyLifecycle, CustodyError> {
    KeyLifecycle::parse(value).ok_or(CustodyError::Unexpected("key lifecycle"))
}

fn stored_key(row: &PgRow) -> Result<StoredKey, CustodyError> {
    let algorithm = KeyAlgorithm::parse(row.try_get("algorithm")?)
        .ok_or(CustodyError::Unexpected("key algorithm"))?;
    let version: i32 = row.try_get("encryption_version")?;
    Ok(StoredKey {
        binding: KeyBinding {
            record: WalletKeyId::new(row.try_get("wallet_key_id")?),
            customer: CustomerId::new(row.try_get("customer_id")?),
            network: NetworkId::new(row.try_get("network_id")?),
            address: row.try_get("address")?,
            algorithm,
            encryption_version: u32::try_from(version)
                .map_err(|_| CustodyError::Unexpected("encryption version"))?,
        },
        lifecycle: lifecycle_of(row.try_get("lifecycle")?)?,
        // The declared cipher where the interface returns it; otherwise the
        // one its nonce length identifies (bound by `wallet_key_envelope`).
        sealed: envelope::stored(
            row.try_get::<Option<String>, _>("cipher")
                .ok()
                .flatten()
                .as_deref(),
            row.try_get("nonce")?,
            row.try_get("ciphertext")?,
        )?,
        wrapped: row.try_get("wrapped_dek")?,
        root: RootKey {
            id: RootKeyId::new(row.try_get("root_key_id")?),
            protector: row.try_get("protector")?,
            reference: row.try_get("key_reference")?,
        },
    })
}

const KEY_COLUMNS: &str = "wallet_key_id, customer_id, network_id, address, algorithm, lifecycle, \
     encryption_version, nonce, ciphertext, wrapped_dek, root_key_id, protector, key_reference";
/// The columns of an interface that also declares the record cipher.
const ENVELOPE_COLUMNS: &str = "wallet_key_id, customer_id, network_id, address, algorithm, lifecycle, cipher,      encryption_version, nonce, ciphertext, wrapped_dek, root_key_id, protector, key_reference";

pub struct Vault<P> {
    pool: PgPool,
    protector: P,
}

impl<P: KeyProtector> Vault<P> {
    pub fn new(pool: PgPool, protector: P) -> Self {
        Self { pool, protector }
    }

    pub fn protector(&self) -> &P {
        &self.protector
    }

    pub(crate) fn pool(&self) -> &PgPool {
        &self.pool
    }

    pub(crate) async fn begin(&self) -> Result<Transaction<'static, Postgres>, CustodyError> {
        let mut transaction = self.pool.begin().await?;
        sqlx::query(
            "SELECT set_config('statement_timeout', '10s', true),
                    set_config('idle_in_transaction_session_timeout', '30s', true)",
        )
        .execute(&mut *transaction)
        .await?;
        Ok(transaction)
    }

    async fn active_root<'c, E>(&self, executor: E) -> Result<RootKey, CustodyError>
    where
        E: sqlx::Executor<'c, Database = Postgres>,
    {
        let row: Option<(Uuid, String, String)> = sqlx::query_as(
            "SELECT root_key_id, protector, key_reference FROM custody.active_root_key()",
        )
        .fetch_optional(executor)
        .await?;
        let (id, protector, reference) = row.ok_or(CustodyError::RootKey)?;
        if protector != self.protector.kind() {
            return Err(CustodyError::RootKey);
        }
        Ok(RootKey {
            id: RootKeyId::new(id),
            protector,
            reference,
        })
    }

    /// Unwraps the record's DEK, opens the key and re-derives its address.
    async fn open(&self, stored: &StoredKey) -> Result<SecretKey, CustodyError> {
        let data_key = self.unwrap_data_key(stored).await?;
        open_with(&data_key, stored)
    }

    async fn unwrap_data_key(&self, stored: &StoredKey) -> Result<DataKey, CustodyError> {
        if stored.root.protector != self.protector.kind() {
            return Err(CustodyError::RootKey);
        }
        let context = stored.binding.wrap_context(stored.root.id);
        Ok(self
            .protector
            .unwrap(&stored.root.reference, &stored.wrapped, &context)
            .await?)
    }

    /// Seals `key` under a fresh DEK wrapped by `root`, and proves the result
    /// opens to the same address before anything is recorded.
    async fn seal(
        &self,
        root: &RootKey,
        binding: &KeyBinding,
        key: &SecretKey,
    ) -> Result<(SealedKey, Vec<u8>), CustodyError> {
        let data_key = DataKey::generate()?;
        let sealed = envelope::seal(&data_key, binding, key)?;
        let wrapped = self
            .protector
            .wrap(&root.reference, &data_key, &binding.wrap_context(root.id))
            .await?;
        let check = StoredKey {
            binding: binding.clone(),
            lifecycle: KeyLifecycle::ImportedEncrypted,
            sealed: sealed.clone(),
            wrapped: wrapped.clone(),
            root: root.clone(),
        };
        self.open(&check).await?;
        Ok((sealed, wrapped))
    }

    /// Imports the key controlling a customer's deposit address. The key must
    /// control the address before anything is written; the database binds
    /// the record to that customer's own deposit address. The result is
    /// `ImportedEncrypted`: activation needs two operators. Idempotent per
    /// address and import reference; a pending import resumes.
    pub async fn import(
        &self,
        request: &ImportRequest<'_>,
        format: KeyFormat,
        key: &SecretKey,
    ) -> Result<ImportOutcome, CustodyError> {
        // Each statement commits on its own: an outage after the start leaves
        // the import pending, and the same import resumes.
        let mut connection = self.pool.acquire().await?;
        self.import_on(&mut connection, request, format, key).await
    }

    /// [`Vault::import`] inside the caller's transaction, so that the key
    /// commits together with whatever it belongs to (for example the
    /// provider-wallet address it controls) or not at all.
    pub async fn import_in(
        &self,
        transaction: &mut Transaction<'static, Postgres>,
        request: &ImportRequest<'_>,
        format: KeyFormat,
        key: &SecretKey,
    ) -> Result<ImportOutcome, CustodyError> {
        self.import_on(transaction, request, format, key).await
    }

    async fn import_on(
        &self,
        connection: &mut PgConnection,
        request: &ImportRequest<'_>,
        format: KeyFormat,
        key: &SecretKey,
    ) -> Result<ImportOutcome, CustodyError> {
        let algorithm = format.algorithm();
        let address = keys::verify_controls(request.family, algorithm, request.address, key)?;
        let (id, lifecycle, replayed): (Uuid, String, bool) = sqlx::query_as(
            "SELECT wallet_key_id, lifecycle, replayed FROM custody.begin_key_import($1, $2, $3, $4, $5)",
        )
        .bind(request.customer.get())
        .bind(request.network.get())
        .bind(&address)
        .bind(algorithm.as_str())
        .bind(request.import_reference)
        .fetch_one(&mut *connection)
        .await?;
        let wallet_key = WalletKeyId::new(id);
        let lifecycle = lifecycle_of(&lifecycle)?;
        if lifecycle != KeyLifecycle::PendingImport {
            return Ok(ImportOutcome {
                wallet_key,
                lifecycle,
                replayed,
            });
        }
        let binding = KeyBinding {
            record: wallet_key,
            customer: request.customer,
            network: request.network,
            address,
            algorithm,
            encryption_version: 1,
        };
        let root = self.active_root(&mut *connection).await?;
        let (sealed, wrapped) = self.seal(&root, &binding, key).await?;
        let (lifecycle, completed_before): (String, bool) = sqlx::query_as(
            "SELECT lifecycle, replayed FROM custody.complete_key_import_v2($1, $2, $3, $4, $5, $6)",
        )
        .bind(id)
        .bind(sealed.cipher.as_str())
        .bind(sealed.nonce.as_slice())
        .bind(&sealed.ciphertext)
        .bind(&wrapped)
        .bind(root.id.get())
        .fetch_one(&mut *connection)
        .await?;
        Ok(ImportOutcome {
            wallet_key,
            lifecycle: lifecycle_of(&lifecycle)?,
            replayed: replayed || completed_before,
        })
    }

    /// Claims and carries out one approved custody job (or one batch of a
    /// root-key rewrap). `Ok(None)` when there is none.
    pub async fn run_job(&self) -> Result<Option<JobOutcome>, CustodyError> {
        let mut transaction = self.begin().await?;
        let claimed: Option<(Uuid, String, Uuid, Value)> = sqlx::query_as(
            "SELECT approval_id, action, target_id, parameters FROM custody.claim_custody_job()",
        )
        .fetch_optional(&mut *transaction)
        .await?;
        let Some((approval, action, _target, parameters)) = claimed else {
            transaction.rollback().await?;
            return Ok(None);
        };
        let result = match CustodyAction::parse(&action) {
            Some(CustodyAction::RotateDataKey) => {
                self.rotate_data_key(&mut transaction, approval, &parameters)
                    .await
            }
            Some(CustodyAction::VerifyRecovery) => {
                self.verify_recovery(&mut transaction, approval).await
            }
            Some(CustodyAction::RewrapRootKey) => {
                self.rewrap(&mut transaction, approval, &parameters).await
            }
            _ => Err(Failure::Transient(CustodyError::Unexpected(
                "custody action",
            ))),
        };
        match result {
            Ok(outcome) => {
                transaction.commit().await?;
                Ok(Some(outcome))
            }
            Err(Failure::Permanent { reason, failed_key }) => {
                tracing::error!(%approval, reason, "custody job failed and was closed");
                sqlx::query("SELECT custody.fail_custody_job($1, $2, $3)")
                    .bind(approval)
                    .bind(reason)
                    .bind(failed_key.map(WalletKeyId::get))
                    .execute(&mut *transaction)
                    .await?;
                transaction.commit().await?;
                Ok(Some(JobOutcome::Failed { reason }))
            }
            Err(Failure::Transient(error)) => {
                transaction.rollback().await?;
                Err(error)
            }
        }
    }

    async fn job_key(
        &self,
        transaction: &mut Transaction<'static, Postgres>,
        approval: Uuid,
    ) -> Result<Option<StoredKey>, CustodyError> {
        let row = sqlx::query(&format!(
            "SELECT {ENVELOPE_COLUMNS} FROM custody.job_key_envelope($1)"
        ))
        .bind(approval)
        .fetch_optional(&mut **transaction)
        .await?;
        row.as_ref().map(stored_key).transpose()
    }

    async fn rotate_data_key(
        &self,
        transaction: &mut Transaction<'static, Postgres>,
        approval: Uuid,
        parameters: &Value,
    ) -> Result<JobOutcome, Failure> {
        let Some(stored) = self.job_key(transaction, approval).await? else {
            return Err(Failure::Permanent {
                reason: "the key no longer has sealed material",
                failed_key: None,
            });
        };
        let approved_version = parameters.get("encryption_version").and_then(Value::as_u64);
        let rotatable = matches!(
            stored.lifecycle,
            KeyLifecycle::ImportedEncrypted
                | KeyLifecycle::Active
                | KeyLifecycle::SigningSuspended
                | KeyLifecycle::RotationPending
        );
        if !rotatable || approved_version != Some(u64::from(stored.binding.encryption_version)) {
            return Err(Failure::Permanent {
                reason: "the key changed after the data-key rotation was approved",
                failed_key: None,
            });
        }
        let key = stored.binding.record;
        let secret = self.open(&stored).await.map_err(|error| {
            on_key(
                error,
                key,
                "the key failed authentication during data-key rotation",
            )
        })?;
        let root = self.active_root(&mut **transaction).await?;
        let next_version = stored
            .binding
            .encryption_version
            .checked_add(1)
            .ok_or(CustodyError::Unexpected("encryption version"))?;
        let next = stored.binding.at_version(next_version);
        let (sealed, wrapped) = self.seal(&root, &next, &secret).await?;
        drop(secret);
        let recorded: i32 = sqlx::query_scalar(
            "SELECT custody.complete_data_key_rotation_v2($1, $2, $3, $4, $5, $6, $7)",
        )
        .bind(approval)
        .bind(
            i32::try_from(next_version)
                .map_err(|_| CustodyError::Unexpected("encryption version"))?,
        )
        .bind(sealed.cipher.as_str())
        .bind(sealed.nonce.as_slice())
        .bind(&sealed.ciphertext)
        .bind(&wrapped)
        .bind(root.id.get())
        .fetch_one(&mut **transaction)
        .await?;
        Ok(JobOutcome::DataKeyRotated {
            wallet_key: key,
            encryption_version: u32::try_from(recorded)
                .map_err(|_| CustodyError::Unexpected("encryption version"))?,
        })
    }

    async fn verify_recovery(
        &self,
        transaction: &mut Transaction<'static, Postgres>,
        approval: Uuid,
    ) -> Result<JobOutcome, Failure> {
        let Some(stored) = self.job_key(transaction, approval).await? else {
            return Err(Failure::Permanent {
                reason: "the key no longer has sealed material",
                failed_key: None,
            });
        };
        if stored.lifecycle != KeyLifecycle::RecoveryRequired {
            return Err(Failure::Permanent {
                reason: "the key changed after recovery verification was approved",
                failed_key: None,
            });
        }
        let key = stored.binding.record;
        self.open(&stored)
            .await
            .map_err(|error| on_key(error, key, "the key failed recovery verification"))?;
        let _: String = sqlx::query_scalar("SELECT custody.complete_recovery_verification($1)")
            .bind(approval)
            .fetch_one(&mut **transaction)
            .await?;
        Ok(JobOutcome::RecoveryVerified { wallet_key: key })
    }

    async fn rewrap(
        &self,
        transaction: &mut Transaction<'static, Postgres>,
        approval: Uuid,
        parameters: &Value,
    ) -> Result<JobOutcome, Failure> {
        let approved_target = parameters
            .get("to_root_key_id")
            .and_then(Value::as_str)
            .and_then(|text| Uuid::parse_str(text).ok())
            .ok_or(CustodyError::Unexpected("rewrap target"))?;
        let root = self.active_root(&mut **transaction).await?;
        if root.id.get() != approved_target {
            return Err(Failure::Permanent {
                reason: "the active root key changed after the rewrap was approved",
                failed_key: None,
            });
        }
        let rows = sqlx::query(&format!(
            "SELECT {KEY_COLUMNS} FROM custody.rewrap_batch($1, $2)"
        ))
        .bind(approval)
        .bind(REWRAP_BATCH)
        .fetch_all(&mut **transaction)
        .await?;
        if rows.is_empty() {
            let count = self
                .rewrap_credentials(transaction, approval, &root)
                .await?;
            if count > 0 {
                return Ok(JobOutcome::Rewrapped { count });
            }
            let finished: bool = sqlx::query_scalar("SELECT custody.finish_root_rewrap($1)")
                .bind(approval)
                .fetch_one(&mut **transaction)
                .await?;
            return Ok(if finished {
                JobOutcome::RootKeyRetired
            } else {
                JobOutcome::RewrapWaiting
            });
        }
        for row in &rows {
            let stored = stored_key(row)?;
            let key = stored.binding.record;
            let data_key = self
                .unwrap_data_key(&stored)
                .await
                .map_err(|error| on_key(error, key, REWRAP_FAILED))?;
            // The data key must still open its own record before it moves.
            open_with(&data_key, &stored).map_err(|error| on_key(error, key, REWRAP_FAILED))?;
            let context = stored.binding.wrap_context(root.id);
            let wrapped = self
                .protector
                .wrap(&root.reference, &data_key, &context)
                .await
                .map_err(CustodyError::from)?;
            let moved = StoredKey {
                wrapped: wrapped.clone(),
                root: root.clone(),
                ..stored
            };
            self.open(&moved).await?;
            sqlx::query("SELECT custody.record_rewrap($1, $2, $3)")
                .bind(approval)
                .bind(key.get())
                .bind(&wrapped)
                .execute(&mut **transaction)
                .await?;
        }
        Ok(JobOutcome::Rewrapped { count: rows.len() })
    }

    /// Authorizations awaiting a decision on networks of `family`.
    pub async fn signing_candidates(
        &self,
        family: ChainFamily,
        limit: i32,
    ) -> Result<Vec<SigningAuthorizationId>, CustodyError> {
        let ids: Vec<Uuid> = sqlx::query_scalar("SELECT custody.signing_candidates($1, $2)")
            .bind(vec![family.as_str().to_owned()])
            .bind(limit)
            .fetch_all(&self.pool)
            .await?;
        Ok(ids.into_iter().map(SigningAuthorizationId::new).collect())
    }

    /// Decides one authorization and, when every check passes, signs its
    /// intent and consumes it, all in one transaction that holds the freeze
    /// lock: no signature is recorded after a committed freeze, and a lost
    /// commit is reported, never retried elsewhere.
    pub async fn sign<C: ChainSigner>(
        &self,
        authorization: SigningAuthorizationId,
        chain: &C,
    ) -> Result<SigningOutcome, CustodyError> {
        let mut transaction = self.begin().await?;
        let (decision, reason): (String, Option<String>) =
            sqlx::query_as("SELECT decision, reason FROM custody.begin_signing($1)")
                .bind(authorization.get())
                .fetch_one(&mut *transaction)
                .await?;
        let reason = reason.unwrap_or_default();
        match SigningDecision::parse(&decision)
            .ok_or(CustodyError::Unexpected("signing decision"))?
        {
            SigningDecision::Sign => {}
            SigningDecision::Defer => {
                transaction.rollback().await?;
                return Ok(SigningOutcome::Deferred(reason));
            }
            SigningDecision::Unavailable => {
                transaction.rollback().await?;
                return Ok(SigningOutcome::Unavailable(reason));
            }
            SigningDecision::Refused => {
                transaction.commit().await?;
                return Ok(SigningOutcome::Refused(reason));
            }
            SigningDecision::Expired => {
                transaction.commit().await?;
                return Ok(SigningOutcome::Expired);
            }
        }
        let row = sqlx::query(
            // The key columns are named as stored_key reads them: the key's
            // address is the authorization's source address.
            "SELECT transaction_id, operation_type, chain_family, chain_identifier, token_contract, token_decimals,
                    source_address, source_address AS address, recipient_address, amount_minor, fee_minor,
                    binding_digest, wallet_key_id, customer_id, network_id, algorithm, 'ACTIVE' AS lifecycle,
                    encryption_version, nonce, ciphertext, wrapped_dek, root_key_id, protector, key_reference
             FROM custody.signing_material($1)",
        )
        .bind(authorization.get())
        .fetch_one(&mut *transaction)
        .await?;
        let family = ChainFamily::parse(row.try_get("chain_family")?)
            .ok_or(CustodyError::Unexpected("chain family"))?;
        if family != chain.family() {
            transaction.rollback().await?;
            return Err(CustodyError::Unexpected("chain family"));
        }
        let intent = SigningIntent {
            authorization,
            transaction_id: row.try_get("transaction_id")?,
            operation_type: row.try_get("operation_type")?,
            chain_family: family,
            chain_identifier: row.try_get("chain_identifier")?,
            token_contract: row.try_get("token_contract")?,
            token_decimals: row.try_get("token_decimals")?,
            source_address: row.try_get("source_address")?,
            recipient_address: row.try_get("recipient_address")?,
            amount_minor: row.try_get("amount_minor")?,
            fee_minor: row.try_get("fee_minor")?,
            binding_digest: row.try_get("binding_digest")?,
        };
        let stored = stored_key(&row)?;
        let secret = match self.open(&stored).await {
            Ok(secret) => secret,
            Err(error) if error.is_integrity_failure() => {
                tracing::error!(%error, "a signing key failed its integrity check; it now requires recovery");
                sqlx::query("SELECT custody.report_signing_key_failure($1, $2)")
                    .bind(authorization.get())
                    .bind("the key failed authentication or its address check while signing")
                    .execute(&mut *transaction)
                    .await?;
                transaction.commit().await?;
                return Err(error);
            }
            Err(error) => {
                transaction.rollback().await?;
                return Err(error);
            }
        };
        let payload = match chain.sign(&intent, &secret).await {
            Ok(payload) => payload,
            Err(error) => {
                transaction.rollback().await?;
                return Err(CustodyError::Chain(error));
            }
        };
        drop(secret);
        sqlx::query("SELECT custody.record_signature($1, $2)")
            .bind(authorization.get())
            .bind(&payload)
            .execute(&mut *transaction)
            .await?;
        if transaction.commit().await.is_err() {
            tracing::error!(
                authorization = %authorization.get(),
                "signature commit outcome unknown; never re-signed through another route"
            );
            return Err(CustodyError::CommitUncertain);
        }
        Ok(SigningOutcome::Signed {
            payload_sha256: Sha256::digest(&payload).into(),
        })
    }

    /// One unit of work: an approved custody job, then the waiting
    /// authorizations for the chain this build can sign (none in a
    /// production build). True when anything was done.
    pub async fn tick<C: ChainSigner>(&self, chain: Option<&C>) -> Result<bool, CustodyError> {
        let mut busy = self.run_job().await?.is_some();
        if let Some(chain) = chain {
            for authorization in self
                .signing_candidates(chain.family(), SIGNING_BATCH)
                .await?
            {
                busy |= !matches!(
                    self.sign(authorization, chain).await?,
                    SigningOutcome::Deferred(_) | SigningOutcome::Unavailable(_)
                );
            }
        }
        Ok(busy)
    }
}

fn open_with(data_key: &DataKey, stored: &StoredKey) -> Result<SecretKey, CustodyError> {
    let secret = envelope::open(data_key, &stored.binding, &stored.sealed)?;
    let algorithm = stored.binding.algorithm;
    keys::verify_controls(
        algorithm.family(),
        algorithm,
        &stored.binding.address,
        &secret,
    )?;
    Ok(secret)
}

/// Runs the custody signer until `shutdown` resolves, finishing the unit of
/// work in progress first. One unit at a time per process; several signer
/// processes may run, since every claim skips work locked by another.
pub async fn serve<P: KeyProtector, C: ChainSigner>(
    vault: &Vault<P>,
    chain: Option<&C>,
    poll_interval: Duration,
    shutdown: impl Future<Output = ()>,
) {
    tokio::pin!(shutdown);
    loop {
        let pause = match vault.tick(chain).await {
            Ok(true) => Duration::ZERO,
            Ok(false) => poll_interval,
            Err(error) => {
                tracing::error!(%error, "custody work failed; retrying after the poll interval");
                poll_interval
            }
        };
        tokio::select! {
            biased;
            () = &mut shutdown => break,
            () = tokio::time::sleep(pause) => {}
        }
    }
    tracing::info!("custody signer stopped after finishing its current work");
}
