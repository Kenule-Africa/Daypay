//! A matching password is one precondition for session issuance.
use crate::credentials::passwords::{CredentialError, CredentialVerifier};
use std::future::Future;
use uuid::Uuid;
use zeroize::Zeroize;

/// Snapshot read by the credential repository. Never serialize or log this value.
pub struct LoginCredential {
    pub customer_id: Uuid,
    pub password_hash: String,
}

impl Drop for LoginCredential {
    fn drop(&mut self) {
        self.password_hash.zeroize();
    }
}

/// Carries the exact credential checked so issuance can detect concurrent
/// password changes. Only session persistence should consume this value.
pub struct CheckedCredential(LoginCredential);

impl CheckedCredential {
    pub fn snapshot(&self) -> &LoginCredential {
        &self.0
    }
}

pub async fn check_password(
    verifier: &impl CredentialVerifier,
    candidate: Option<LoginCredential>,
    password: &str,
) -> Result<CheckedCredential, CredentialError> {
    // Credential upgrades need a separate approved write policy.
    let _verified_password = verifier
        .verify(
            password,
            candidate.as_ref().map(|c| c.password_hash.as_str()),
        )
        .await?;
    candidate
        .map(CheckedCredential)
        .ok_or(CredentialError::Rejected)
}

/// Persistence must check the verified snapshot, email proof, account eligibility
/// and any prior cookie again inside the transaction that creates and audits the session.
/// Only digests of session secrets may cross this interface.
pub trait LoginStore: Send + Sync {
    /// None reserves deployment-wide capacity before reading the HTTP body.
    /// Some applies the shared budget for this normalized registration email.
    fn admit(
        &self,
        identifier: Option<&str>,
    ) -> impl Future<Output = Result<(), CredentialError>> + Send;
    fn credential(
        &self,
        email: &str,
    ) -> impl Future<Output = Result<Option<LoginCredential>, CredentialError>> + Send;
    fn record_rejection(
        &self,
        customer: Option<Uuid>,
    ) -> impl Future<Output = Result<(), CredentialError>> + Send;
    /// `remember` asks for a persistent session when the release allows it;
    /// `device` is a coarse, self-reported label (never security evidence).
    fn issue(
        &self,
        credential: CheckedCredential,
        email: &str,
        digest: &str,
        previous: Option<&str>,
        remember: bool,
        device: Option<&str>,
    ) -> impl Future<Output = Result<(), CredentialError>> + Send;
}

#[derive(Clone, Copy)]
pub struct SessionLifetime {
    idle_seconds: i32,
    absolute_seconds: i32,
}

impl SessionLifetime {
    pub fn new(idle_seconds: i32, absolute_seconds: i32) -> Option<Self> {
        (idle_seconds > 0 && absolute_seconds >= idle_seconds).then_some(Self {
            idle_seconds,
            absolute_seconds,
        })
    }
    pub fn idle_seconds(self) -> i32 {
        self.idle_seconds
    }
    pub fn absolute_seconds(self) -> i32 {
        self.absolute_seconds
    }
}

/// One atomic server-side operation checks the token, current customer status,
/// revocation and both deadlines. Refresh also replaces the old digest without
/// extending the original absolute deadline.
pub trait SessionStore: Send + Sync {
    fn validate(
        &self,
        current_digest: &str,
        replacement_digest: Option<&str>,
    ) -> impl Future<Output = Result<Option<SessionIdentity>, CredentialError>> + Send;
}

/// Snapshot obtained during validation of an opaque session against the database.
#[derive(Clone)]
pub struct SessionIdentity {
    pub customer_id: Uuid,
    pub account_status: String,
    /// A remembered session (DEC-040); its cookie outlives the browser.
    pub persistent: bool,
    /// Seconds until the session's absolute deadline, when known.
    pub remaining_seconds: Option<i64>,
}

/// Public management metadata. The session ID is an identifier, never a credential.
pub struct ActiveSession {
    pub session_id: Uuid,
    pub is_current: bool,
    pub created_at: String,
    pub expires_at: String,
    pub last_active_at: String,
    pub remembered: bool,
    pub device: Option<String>,
}

/// One entry of the account's own security history (no secrets, no address).
pub struct SecurityActivity {
    pub occurred_at: String,
    pub activity: String,
    pub detail: Option<String>,
    pub device: Option<String>,
    pub is_current: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PasswordChange {
    Changed,
    /// The current password was wrong (and counted).
    Rejected,
    /// Too many wrong current passwords recently.
    Limited,
    /// The password changed concurrently; nothing was written.
    Stale,
    Invalid,
}

/// Outcome of a password change with the caller's session lifetime.
pub struct PasswordChangeResult {
    pub outcome: PasswordChange,
    pub persistent: bool,
    pub remaining_seconds: Option<i64>,
}

/// Verifier-only account security capabilities (DEC-040). Each resolves the
/// account from the presented session digest inside PostgreSQL.
pub trait AccountSecurity: Send + Sync {
    /// The session owner's stored credential, to verify a current password.
    fn session_credential(
        &self,
        digest: &str,
    ) -> impl Future<Output = Result<Option<LoginCredential>, CredentialError>> + Send;
    /// `credential` is the fingerprint of the checked hash and the new hash;
    /// None records a wrong current password. None when the session is not live.
    fn change_password(
        &self,
        digest: &str,
        replacement: &str,
        credential: Option<(&str, &str)>,
    ) -> impl Future<Output = Result<Option<PasswordChangeResult>, CredentialError>> + Send;
    fn security_activity(
        &self,
        digest: &str,
    ) -> impl Future<Output = Result<Option<Vec<SecurityActivity>>, CredentialError>> + Send;
}

pub enum RevokedSession {
    Current,
    Other,
    Absent,
}

/// Verifier-only controls. Each operation resolves ownership from the presented
/// cookie and commits any revocation and audit evidence in one database transaction.
pub trait SessionControls: Send + Sync {
    fn logout(&self, digest: &str) -> impl Future<Output = Result<(), CredentialError>> + Send;
    fn list_sessions(
        &self,
        digest: &str,
    ) -> impl Future<Output = Result<Vec<ActiveSession>, CredentialError>> + Send;
    /// An absent target represents a malformed path. Authenticate and account for the attempt.
    fn revoke_session(
        &self,
        digest: &str,
        target: Option<Uuid>,
    ) -> impl Future<Output = Result<RevokedSession, CredentialError>> + Send;
}

#[allow(clippy::too_many_arguments)]
pub async fn login(
    store: &impl LoginStore,
    verifier: &impl CredentialVerifier,
    email: &str,
    password: &str,
    digest: &str,
    previous_digest: Option<&str>,
    remember: bool,
    device: Option<&str>,
) -> Result<(), CredentialError> {
    let candidate = store.credential(email).await?;
    let customer = candidate.as_ref().map(|candidate| candidate.customer_id);
    let checked = match check_password(verifier, candidate, password).await {
        Err(CredentialError::Rejected) => {
            store.record_rejection(customer).await?;
            return Err(CredentialError::Rejected);
        }
        result => result?,
    };
    store
        .issue(checked, email, digest, previous_digest, remember, device)
        .await
}

/// A customer's transaction PIN (DEC-055), as the verifier may see it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PinStatus {
    pub configured: bool,
    /// RFC 3339 UTC time a pause ends, while the PIN is paused.
    pub locked_until: Option<String>,
}

/// One charged PIN guess. `Ready` carries the hash to check and how many
/// guesses remain if this one is wrong.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PinAttempt {
    Ready { hash: String, remaining: i32 },
    Locked { until: String },
    Missing,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PinStored {
    Set,
    Changed,
    /// A PIN already exists; changing it needs the current PIN.
    Exists,
    /// The PIN changed between the check and the write.
    Stale,
    Invalid,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PinResetRequest {
    Queued,
    Throttled,
    NotSet,
    Ineligible,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PinReset {
    Reset,
    /// Wrong code; the code still has guesses left.
    Rejected,
    /// No usable code: none requested, used, expired or out of guesses.
    Expired,
    Invalid,
}

/// Verifier-only transaction PIN capabilities (DEC-055). Each resolves the
/// account from the session digest; None when the session is not live.
pub trait TransactionPins: Send + Sync {
    fn pin_status(
        &self,
        digest: &str,
    ) -> impl Future<Output = Result<Option<PinStatus>, CredentialError>> + Send;
    /// Charges one guess before the caller checks it.
    fn pin_attempt(
        &self,
        digest: &str,
    ) -> impl Future<Output = Result<Option<PinAttempt>, CredentialError>> + Send;
    /// Refunds the charged guess after a match against the hash with this fingerprint.
    fn pin_accept(
        &self,
        digest: &str,
        fingerprint: &str,
    ) -> impl Future<Output = Result<bool, CredentialError>> + Send;
    /// `fingerprint` is None to create the first PIN, or the fingerprint of the
    /// hash the caller just matched to replace it.
    fn set_pin(
        &self,
        digest: &str,
        fingerprint: Option<&str>,
        new_hash: &str,
    ) -> impl Future<Output = Result<Option<PinStored>, CredentialError>> + Send;
    fn request_pin_reset(
        &self,
        digest: &str,
        cooldown_seconds: i32,
        requests_per_hour: i32,
    ) -> impl Future<Output = Result<Option<PinResetRequest>, CredentialError>> + Send;
    fn reset_pin(
        &self,
        digest: &str,
        code: &str,
        new_hash: &str,
        guesses: i32,
    ) -> impl Future<Output = Result<Option<PinReset>, CredentialError>> + Send;
}
