//! Provider-independent integration contracts (IMP-P8-001/002/006/008–012).
//!
//! Business code depends on these narrow, capability-specific ports and never
//! on a provider's API. An adapter implements only what its provider
//! verifiably supports and reports anything else as unsupported. Provider
//! answers are observations: they change DEYPAY records only through the
//! lifecycle rules in `crate::contracts::operation`, enforced by PostgreSQL, and
//! never touch the ledger directly.
use std::{fmt, future::Future, sync::Arc};
use uuid::Uuid;

pub use crate::contracts::operation::{
    Decision, Observation, OperationState, ProviderEnvironment, ReviewReason, decide,
};

// ---------------------------------------------------------------------------
// IMP-P8-002: canonical provider errors
// ---------------------------------------------------------------------------

/// Whether a request reached the provider. This, not the error kind, decides
/// whether a state-changing request may ever be sent again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Delivery {
    /// The request certainly never reached the provider.
    NotSent,
    /// The provider received the request and answered.
    Answered,
    /// The request may have reached the provider; its effect is unknown.
    Uncertain,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProviderErrorKind {
    /// Local configuration is missing or invalid.
    Configuration,
    /// The provider rejected DEYPAY's credentials.
    Authentication,
    /// The credentials lack permission for the operation.
    Authorization,
    /// The provider, or DEYPAY's adapter, does not support the capability.
    UnsupportedCapability,
    SubscriptionRestricted,
    /// The provider refused the request as invalid.
    InvalidRequest,
    /// The provider has no such resource.
    NotFound,
    /// The provider asked DEYPAY to slow down.
    RateLimited,
    /// The provider refused the request for another reason.
    Rejected,
    /// The provider is temporarily unavailable.
    Unavailable,
    /// The network failed.
    Transport,
    /// No answer arrived in time.
    Timeout,
    /// The answer did not follow the documented contract.
    InvalidResponse,
    /// Provider data contradicts DEYPAY's records.
    Reconciliation,
    /// An authenticity or transport-security check failed.
    Security,
}

/// A provider failure. It is safe to log: it carries no request, response
/// body, personal data or credential.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProviderError {
    pub kind: ProviderErrorKind,
    pub delivery: Delivery,
    pub http_status: Option<u16>,
    pub retry_after_seconds: Option<u32>,
}

impl ProviderError {
    pub const fn new(kind: ProviderErrorKind, delivery: Delivery) -> Self {
        Self {
            kind,
            delivery,
            http_status: None,
            retry_after_seconds: None,
        }
    }

    pub const fn with_status(self, status: u16) -> Self {
        Self {
            http_status: Some(status),
            ..self
        }
    }

    pub const fn code(&self) -> &'static str {
        match self.kind {
            ProviderErrorKind::Configuration => "PROVIDER_CONFIGURATION",
            ProviderErrorKind::Authentication => "PROVIDER_AUTHENTICATION",
            ProviderErrorKind::Authorization => "PROVIDER_AUTHORIZATION",
            ProviderErrorKind::SubscriptionRestricted => "PROVIDER_SUBSCRIPTION",
            ProviderErrorKind::UnsupportedCapability => "PROVIDER_UNSUPPORTED",
            ProviderErrorKind::InvalidRequest => "PROVIDER_INVALID_REQUEST",
            ProviderErrorKind::NotFound => "PROVIDER_NOT_FOUND",
            ProviderErrorKind::RateLimited => "PROVIDER_RATE_LIMITED",
            ProviderErrorKind::Rejected => "PROVIDER_REJECTED",
            ProviderErrorKind::Unavailable => "PROVIDER_UNAVAILABLE",
            ProviderErrorKind::Transport => "PROVIDER_TRANSPORT",
            ProviderErrorKind::Timeout => "PROVIDER_TIMEOUT",
            ProviderErrorKind::InvalidResponse => "PROVIDER_INVALID_RESPONSE",
            ProviderErrorKind::Reconciliation => "PROVIDER_RECONCILIATION",
            ProviderErrorKind::Security => "PROVIDER_SECURITY",
        }
    }

    /// Only a request that certainly never reached the provider may be sent
    /// again without reconciliation; anything else risks a duplicate execution.
    pub const fn safe_to_resend(&self) -> bool {
        matches!(self.delivery, Delivery::NotSent)
    }

    /// Whether the provider may have acted on the request. Such an outcome is
    /// never a definitive failure: it is resolved by lookup.
    pub const fn may_have_executed(&self) -> bool {
        matches!(self.delivery, Delivery::Uncertain)
    }
}

impl fmt::Display for ProviderError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.http_status {
            Some(status) => write!(f, "{} (HTTP {status})", self.code()),
            None => f.write_str(self.code()),
        }
    }
}

impl std::error::Error for ProviderError {}

// ---------------------------------------------------------------------------
// IMP-P8-001: capability contracts
// ---------------------------------------------------------------------------

/// Common to every provider adapter.
pub trait ProviderAdapter {
    /// The `integrations.providers` code this adapter serves.
    fn provider_code(&self) -> &str;
}

/// An asset on a network as the provider lists it. Provider identifiers stay
/// opaque: they are compared with DEYPAY's registry, never adopted by it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderAsset {
    pub provider_asset_id: String,
    pub symbol: String,
    pub decimals: u8,
    pub token_contract: String,
    pub network_name: String,
    pub chain_id: i64,
    pub wallet_supported: Option<bool>,
    pub offramp_supported: Option<bool>,
    pub onramp_supported: Option<bool>,
}

/// Capability discovery: what the provider says it supports. A listing is
/// documentation-level evidence, not an approval to route anything.
pub trait AssetCatalog: ProviderAdapter + Sync {
    fn supported_assets(
        &self,
    ) -> impl Future<Output = Result<Vec<ProviderAsset>, ProviderError>> + Send;
}

/// IMP-P8-006: the identities of one provider operation. Customers never
/// appear here; the provider sees DEYPAY references only.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OperationReferences {
    /// DEYPAY's operation identifier.
    pub operation_id: Uuid,
    pub provider_code: String,
    pub account_scope: String,
    pub operation_type: String,
    /// The reference DEYPAY sent to the provider, if the provider accepts one.
    pub request_reference: Option<String>,
    /// The provider's own identifier, once known.
    pub external_reference: Option<String>,
    /// The trace identifier in DEYPAY logs.
    pub correlation_id: Uuid,
}

/// A provider's answer to a status lookup.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StatusReport {
    pub observation: Observation,
    /// The provider's own status label, kept as evidence.
    pub provider_status: Option<String>,
    pub external_reference: Option<String>,
    /// SHA-256 of the provider response the report is based on.
    pub evidence_sha256: [u8; 32],
}

/// IMP-P8-012: status lookup by the references DEYPAY recorded. Used to
/// resolve pending and uncertain operations; never to submit anything.
pub trait OperationStatusLookup: ProviderAdapter + Sync {
    fn lookup_status(
        &self,
        operation: &OperationReferences,
    ) -> impl Future<Output = Result<StatusReport, ProviderError>> + Send;
}

// ---------------------------------------------------------------------------
// IMP-P8-008/009/010: webhook intake
// ---------------------------------------------------------------------------

/// Request headers, independent of the HTTP framework.
pub trait HeaderSource: Sync {
    /// The single value of a header; None when absent, repeated or not text.
    fn header(&self, name: &str) -> Option<&str>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WebhookEventType {
    /// The provider reports the status of an operation.
    PaymentStatus,
    /// Funds arrived at a provider wallet.
    WalletReceive,
    /// Funds left a provider wallet.
    WalletSend,
    /// Authentic, but not a documented event shape.
    Unrecognized,
}

impl WebhookEventType {
    pub const fn as_str(&self) -> &'static str {
        match self {
            Self::PaymentStatus => "PAYMENT_STATUS",
            Self::WalletReceive => "WALLET_RECEIVE",
            Self::WalletSend => "WALLET_SEND",
            Self::Unrecognized => "UNRECOGNIZED",
        }
    }
}

/// A webhook whose authenticity was verified, normalized and minimized.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifiedWebhook {
    /// The approved event identity: deliveries of the same event share it.
    pub identity: String,
    pub event_type: WebhookEventType,
    /// The operation reference the event is about, if any.
    pub operation_reference: Option<String>,
    pub observation: Option<Observation>,
    /// The provider's own status or event label.
    pub provider_status: Option<String>,
    /// Allow-listed, non-personal fields kept as reconciliation evidence.
    pub data: serde_json::Value,
    /// SHA-256 of the exact signed body.
    pub payload_sha256: [u8; 32],
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WebhookRejection {
    MissingSignature,
    MalformedSignature,
    InvalidSignature,
}

/// IMP-P8-009: verifies a provider's documented webhook authentication over
/// the raw body, then normalizes the event.
pub trait WebhookAuthenticator: ProviderAdapter + Send + Sync {
    /// The URL path segment under /api/v1/webhooks/.
    fn path_segment(&self) -> &str;
    fn authenticate(
        &self,
        headers: &dyn HeaderSource,
        body: &[u8],
    ) -> Result<VerifiedWebhook, WebhookRejection>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProviderStoreError {
    /// The database could not complete the request; nothing was changed.
    Unavailable,
    /// The database refused the request as invalid.
    Invalid,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RecordedWebhook {
    pub id: Uuid,
    /// The event was already recorded by an earlier delivery.
    pub duplicate: bool,
}

/// DEC-061: the exact signed body of an authenticated webhook, sealed with
/// AES-256-GCM under a versioned evidence key before it is stored. Holds no
/// plaintext and no key.
#[derive(Clone, PartialEq, Eq)]
pub struct SealedEvidence {
    pub key_version: String,
    /// The key's non-secret fingerprint (`aes256gcm:<16 hex>`).
    pub key_reference: String,
    /// `nonce (12) || ciphertext || tag (16)`.
    pub sealed: Vec<u8>,
    /// SHA-256 of the signed body, equal to the webhook's payload hash.
    pub payload_sha256: [u8; 32],
    pub byte_length: i32,
}

impl std::fmt::Debug for SealedEvidence {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SealedEvidence")
            .field("key_version", &self.key_version)
            .field("byte_length", &self.byte_length)
            .finish_non_exhaustive()
    }
}

/// The evidence could not be sealed (no randomness or no usable key).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SealError;

/// Seals a verified webhook body for storage. Failure refuses the delivery:
/// a body is never kept in plaintext instead.
pub trait EvidenceSealer: Send + Sync {
    fn seal(
        &self,
        provider_code: &str,
        payload_sha256: &[u8; 32],
        body: &[u8],
    ) -> Result<SealedEvidence, SealError>;
}

/// Why a delivery was refused for its evidence (counted, never with a payload).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EvidenceFailure {
    SealFailed,
    StoreFailed,
}

impl EvidenceFailure {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::SealFailed => "SEAL_FAILED",
            Self::StoreFailed => "STORE_FAILED",
        }
    }
}

/// IMP-P8-010: durable storage of authenticated webhooks.
pub trait WebhookInbox: Sync {
    fn record(
        &self,
        provider_code: &str,
        event: &VerifiedWebhook,
    ) -> impl Future<Output = Result<RecordedWebhook, ProviderStoreError>> + Send;

    /// Records the webhook and its sealed evidence together, or neither.
    /// Inboxes that keep evidence override this; others record the event only.
    fn record_with_evidence(
        &self,
        provider_code: &str,
        event: &VerifiedWebhook,
        evidence: &SealedEvidence,
    ) -> impl Future<Output = Result<RecordedWebhook, ProviderStoreError>> + Send {
        let _ = evidence;
        self.record(provider_code, event)
    }

    /// Counts a delivery refused for its evidence, for operator alerts.
    fn record_evidence_failure(
        &self,
        provider_code: &str,
        failure: EvidenceFailure,
    ) -> impl Future<Output = ()> + Send {
        let _ = (provider_code, failure);
        async {}
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IntakeOutcome {
    /// Durably recorded now or by an earlier delivery: acknowledge it.
    Accepted(RecordedWebhook),
    /// No adapter serves this path.
    UnknownProvider,
    /// Authentication failed; nothing was recorded.
    Rejected(WebhookRejection),
    /// Not recorded: do not acknowledge, so the provider delivers it again.
    Unavailable,
}

/// IMP-P8-008: authenticate first, record durably, acknowledge only then.
pub struct WebhookIntake<I> {
    authenticators: Vec<Arc<dyn WebhookAuthenticator>>,
    inbox: I,
    evidence: Option<Arc<dyn EvidenceSealer>>,
}

impl<I: WebhookInbox> WebhookIntake<I> {
    pub fn new(authenticators: Vec<Arc<dyn WebhookAuthenticator>>, inbox: I) -> Self {
        Self {
            authenticators,
            inbox,
            evidence: None,
        }
    }

    /// DEC-061: keep every authenticated body as sealed evidence. A body that
    /// cannot be sealed or stored is refused, so the provider delivers it again.
    pub fn with_evidence(mut self, sealer: Arc<dyn EvidenceSealer>) -> Self {
        self.evidence = Some(sealer);
        self
    }

    pub async fn receive(
        &self,
        path_segment: &str,
        headers: &dyn HeaderSource,
        body: &[u8],
    ) -> IntakeOutcome {
        let Some(authenticator) = self
            .authenticators
            .iter()
            .find(|candidate| candidate.path_segment() == path_segment)
        else {
            return IntakeOutcome::UnknownProvider;
        };
        let event = match authenticator.authenticate(headers, body) {
            Ok(event) => event,
            Err(rejection) => return IntakeOutcome::Rejected(rejection),
        };
        let provider = authenticator.provider_code();
        let recorded = match &self.evidence {
            None => self.inbox.record(provider, &event).await,
            Some(sealer) => {
                // The signature was verified over exactly these bytes.
                let Ok(sealed) = sealer.seal(provider, &event.payload_sha256, body) else {
                    self.inbox
                        .record_evidence_failure(provider, EvidenceFailure::SealFailed)
                        .await;
                    return IntakeOutcome::Unavailable;
                };
                let recorded = self
                    .inbox
                    .record_with_evidence(provider, &event, &sealed)
                    .await;
                if recorded.is_err() {
                    self.inbox
                        .record_evidence_failure(provider, EvidenceFailure::StoreFailed)
                        .await;
                }
                recorded
            }
        };
        match recorded {
            Ok(recorded) => IntakeOutcome::Accepted(recorded),
            Err(_) => IntakeOutcome::Unavailable,
        }
    }
}

// ---------------------------------------------------------------------------
// IMP-P8-011/012: durable provider jobs
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JobKind {
    /// Apply a recorded webhook.
    Webhook,
    /// Look up a pending or uncertain operation.
    StatusCheck,
}

/// A job leased to this worker. Another worker can take it over only after
/// the lease expires, and then this worker's results are refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ClaimedJob {
    pub id: Uuid,
    pub kind: JobKind,
    pub lease: Uuid,
    pub attempt: i32,
    /// The webhook event or the provider operation.
    pub subject: Uuid,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StatusCheck {
    Observed(StatusReport),
    /// No answer this time; the check is rescheduled.
    LookupFailed(ProviderError),
    /// No adapter can look the operation up; it goes to review.
    Unsupported,
}

/// Provider job persistence, used only by provider workers.
pub trait ProviderJobStore: Sync {
    /// Moves submissions whose worker lost its lease to UNKNOWN.
    fn expire_submissions(
        &self,
        limit: u32,
    ) -> impl Future<Output = Result<u32, ProviderStoreError>> + Send;
    fn claim(
        &self,
        providers: &[&str],
    ) -> impl Future<Output = Result<Option<ClaimedJob>, ProviderStoreError>> + Send;
    /// Applies a webhook job and returns the processing outcome.
    fn process_webhook(
        &self,
        job: &ClaimedJob,
    ) -> impl Future<Output = Result<String, ProviderStoreError>> + Send;
    fn status_target(
        &self,
        job: &ClaimedJob,
    ) -> impl Future<Output = Result<Option<OperationReferences>, ProviderStoreError>> + Send;
    fn record_status_check(
        &self,
        job: &ClaimedJob,
        check: &StatusCheck,
    ) -> impl Future<Output = Result<String, ProviderStoreError>> + Send;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JobReport {
    pub job: ClaimedJob,
    /// The database's processing outcome, for example APPLIED, UNMATCHED or LOOKUP_FAILED.
    pub outcome: String,
    /// The provider failure behind a failed lookup.
    pub provider_error: Option<ProviderError>,
    pub correlation_id: Option<Uuid>,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct TickReport {
    pub expired_submissions: u32,
    pub job: Option<JobReport>,
}

impl TickReport {
    pub fn worked(&self) -> bool {
        self.expired_submissions > 0 || self.job.is_some()
    }
}

/// Runs provider jobs one at a time. A status check asks only the operation's
/// own provider; nothing here submits or resubmits an operation.
pub struct ProviderJobRunner<S, L> {
    store: S,
    lookups: Vec<L>,
}

impl<S: ProviderJobStore, L: OperationStatusLookup> ProviderJobRunner<S, L> {
    pub fn new(store: S, lookups: Vec<L>) -> Self {
        Self { store, lookups }
    }

    pub async fn tick(&self) -> Result<TickReport, ProviderStoreError> {
        let expired_submissions = self.store.expire_submissions(100).await?;
        let providers: Vec<&str> = self
            .lookups
            .iter()
            .map(|lookup| lookup.provider_code())
            .collect();
        let claimed = if providers.is_empty() {
            None
        } else {
            self.store.claim(&providers).await?
        };
        let Some(job) = claimed else {
            return Ok(TickReport {
                expired_submissions,
                job: None,
            });
        };
        let report = match job.kind {
            JobKind::Webhook => JobReport {
                job,
                outcome: self.store.process_webhook(&job).await?,
                provider_error: None,
                correlation_id: None,
            },
            JobKind::StatusCheck => self.check_status(job).await?,
        };
        Ok(TickReport {
            expired_submissions,
            job: Some(report),
        })
    }

    async fn check_status(&self, job: ClaimedJob) -> Result<JobReport, ProviderStoreError> {
        let Some(target) = self.store.status_target(&job).await? else {
            return Ok(JobReport {
                job,
                outcome: String::from("LEASE_LOST"),
                provider_error: None,
                correlation_id: None,
            });
        };
        let lookup = self
            .lookups
            .iter()
            .find(|lookup| lookup.provider_code() == target.provider_code);
        let check = match lookup {
            None => StatusCheck::Unsupported,
            Some(lookup) => match lookup.lookup_status(&target).await {
                Ok(report) => StatusCheck::Observed(report),
                Err(error) if error.kind == ProviderErrorKind::UnsupportedCapability => {
                    StatusCheck::Unsupported
                }
                Err(error) => StatusCheck::LookupFailed(error),
            },
        };
        let outcome = self.store.record_status_check(&job, &check).await?;
        let provider_error = match check {
            StatusCheck::LookupFailed(error) => Some(error),
            StatusCheck::Observed(_) | StatusCheck::Unsupported => None,
        };
        Ok(JobReport {
            job,
            outcome,
            provider_error,
            correlation_id: Some(target.correlation_id),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::pin::pin;
    use std::sync::Mutex;
    use std::task::{Context, Poll, Waker};

    /// The test doubles complete immediately, so one poll is enough.
    fn run<F: Future>(future: F) -> F::Output {
        match pin!(future).poll(&mut Context::from_waker(Waker::noop())) {
            Poll::Ready(output) => output,
            Poll::Pending => panic!("test doubles complete synchronously"),
        }
    }

    struct NoHeaders;
    impl HeaderSource for NoHeaders {
        fn header(&self, _: &str) -> Option<&str> {
            None
        }
    }

    fn event() -> VerifiedWebhook {
        VerifiedWebhook {
            identity: String::from("payment:ref:COMPLETED:t"),
            event_type: WebhookEventType::PaymentStatus,
            operation_reference: Some(String::from("ref")),
            observation: Some(Observation::Succeeded),
            provider_status: Some(String::from("COMPLETED")),
            data: serde_json::json!({"status": "COMPLETED"}),
            payload_sha256: [7; 32],
        }
    }

    struct FixedAuthenticator(Result<VerifiedWebhook, WebhookRejection>);
    impl ProviderAdapter for FixedAuthenticator {
        fn provider_code(&self) -> &str {
            "TESTPROVIDER"
        }
    }
    impl WebhookAuthenticator for FixedAuthenticator {
        fn path_segment(&self) -> &str {
            "testprovider"
        }
        fn authenticate(
            &self,
            _: &dyn HeaderSource,
            _: &[u8],
        ) -> Result<VerifiedWebhook, WebhookRejection> {
            self.0.clone()
        }
    }

    #[derive(Default)]
    struct Inbox {
        unavailable: bool,
        recorded: Mutex<Vec<(String, String)>>,
        evidence: Mutex<Vec<SealedEvidence>>,
        failures: Mutex<Vec<EvidenceFailure>>,
    }
    impl WebhookInbox for Inbox {
        async fn record_with_evidence(
            &self,
            provider_code: &str,
            event: &VerifiedWebhook,
            evidence: &SealedEvidence,
        ) -> Result<RecordedWebhook, ProviderStoreError> {
            let recorded = self.record(provider_code, event).await?;
            self.evidence.lock().unwrap().push(evidence.clone());
            Ok(recorded)
        }
        async fn record_evidence_failure(&self, _: &str, failure: EvidenceFailure) {
            self.failures.lock().unwrap().push(failure);
        }
        async fn record(
            &self,
            provider_code: &str,
            event: &VerifiedWebhook,
        ) -> Result<RecordedWebhook, ProviderStoreError> {
            if self.unavailable {
                return Err(ProviderStoreError::Unavailable);
            }
            let mut recorded = self.recorded.lock().unwrap();
            let duplicate = recorded
                .iter()
                .any(|(_, identity)| *identity == event.identity);
            if !duplicate {
                recorded.push((provider_code.to_owned(), event.identity.clone()));
            }
            Ok(RecordedWebhook {
                id: Uuid::from_u128(1),
                duplicate,
            })
        }
    }

    fn intake(
        result: Result<VerifiedWebhook, WebhookRejection>,
        inbox: Inbox,
    ) -> WebhookIntake<Inbox> {
        WebhookIntake::new(vec![Arc::new(FixedAuthenticator(result))], inbox)
    }

    #[test]
    fn webhooks_are_acknowledged_only_once_authenticated_and_recorded() {
        let accepting = intake(Ok(event()), Inbox::default());
        let first = run(accepting.receive("testprovider", &NoHeaders, b"{}"));
        let second = run(accepting.receive("testprovider", &NoHeaders, b"{}"));
        assert_eq!(
            (first, second),
            (
                IntakeOutcome::Accepted(RecordedWebhook {
                    id: Uuid::from_u128(1),
                    duplicate: false
                }),
                IntakeOutcome::Accepted(RecordedWebhook {
                    id: Uuid::from_u128(1),
                    duplicate: true
                })
            )
        );
        assert_eq!(
            accepting.inbox.recorded.lock().unwrap().as_slice(),
            [(String::from("TESTPROVIDER"), event().identity)]
        );
        assert_eq!(
            run(accepting.receive("otherprovider", &NoHeaders, b"{}")),
            IntakeOutcome::UnknownProvider
        );

        let forged = intake(Err(WebhookRejection::InvalidSignature), Inbox::default());
        assert_eq!(
            run(forged.receive("testprovider", &NoHeaders, b"{}")),
            IntakeOutcome::Rejected(WebhookRejection::InvalidSignature)
        );
        assert!(forged.inbox.recorded.lock().unwrap().is_empty());

        let offline = intake(
            Ok(event()),
            Inbox {
                unavailable: true,
                ..Inbox::default()
            },
        );
        assert_eq!(
            run(offline.receive("testprovider", &NoHeaders, b"{}")),
            IntakeOutcome::Unavailable
        );
    }

    /// Stands in for the AES-256-GCM keyring: marks what it was given.
    struct Sealer(bool);
    impl EvidenceSealer for Sealer {
        fn seal(
            &self,
            _: &str,
            payload_sha256: &[u8; 32],
            body: &[u8],
        ) -> Result<SealedEvidence, SealError> {
            if !self.0 {
                return Err(SealError);
            }
            Ok(SealedEvidence {
                key_version: "v1".into(),
                key_reference: "aes256gcm:0000000000000000".into(),
                sealed: body.iter().map(|b| b ^ 0xff).collect(),
                payload_sha256: *payload_sha256,
                byte_length: body.len() as i32,
            })
        }
    }

    #[test]
    fn evidence_is_kept_with_the_record_or_the_delivery_is_refused() {
        let keeping = intake(Ok(event()), Inbox::default()).with_evidence(Arc::new(Sealer(true)));
        assert!(matches!(
            run(keeping.receive("testprovider", &NoHeaders, b"{\"a\":1}")),
            IntakeOutcome::Accepted(_)
        ));
        let kept = keeping.inbox.evidence.lock().unwrap().clone();
        assert_eq!(kept.len(), 1);
        assert_eq!(kept[0].payload_sha256, event().payload_sha256);
        assert_eq!(kept[0].byte_length, 7);

        // A body that cannot be sealed is never stored in its place: the
        // delivery is refused, counted, and delivered again by the provider.
        let failing = intake(Ok(event()), Inbox::default()).with_evidence(Arc::new(Sealer(false)));
        assert_eq!(
            run(failing.receive("testprovider", &NoHeaders, b"{}")),
            IntakeOutcome::Unavailable
        );
        assert!(failing.inbox.recorded.lock().unwrap().is_empty());
        assert_eq!(
            failing.inbox.failures.lock().unwrap().as_slice(),
            [EvidenceFailure::SealFailed]
        );

        let offline = intake(
            Ok(event()),
            Inbox {
                unavailable: true,
                ..Inbox::default()
            },
        )
        .with_evidence(Arc::new(Sealer(true)));
        assert_eq!(
            run(offline.receive("testprovider", &NoHeaders, b"{}")),
            IntakeOutcome::Unavailable
        );
        assert_eq!(
            offline.inbox.failures.lock().unwrap().as_slice(),
            [EvidenceFailure::StoreFailed]
        );
    }

    #[test]
    fn only_requests_that_never_left_may_be_resent() {
        let not_sent = ProviderError::new(ProviderErrorKind::Transport, Delivery::NotSent);
        let uncertain = ProviderError::new(ProviderErrorKind::Timeout, Delivery::Uncertain);
        let refused = ProviderError::new(ProviderErrorKind::InvalidRequest, Delivery::Answered)
            .with_status(400);
        assert!(not_sent.safe_to_resend() && !not_sent.may_have_executed());
        assert!(!uncertain.safe_to_resend() && uncertain.may_have_executed());
        assert!(!refused.safe_to_resend() && !refused.may_have_executed());
        assert_eq!(refused.to_string(), "PROVIDER_INVALID_REQUEST (HTTP 400)");
        assert_eq!(uncertain.to_string(), "PROVIDER_TIMEOUT");
    }

    const OPERATION: Uuid = Uuid::from_u128(0x0e);

    #[derive(Default)]
    struct Store {
        jobs: Mutex<Vec<ClaimedJob>>,
        checks: Mutex<Vec<StatusCheck>>,
        claimed_for: Mutex<Vec<String>>,
    }
    impl ProviderJobStore for Store {
        async fn expire_submissions(&self, _: u32) -> Result<u32, ProviderStoreError> {
            Ok(0)
        }
        async fn claim(
            &self,
            providers: &[&str],
        ) -> Result<Option<ClaimedJob>, ProviderStoreError> {
            self.claimed_for
                .lock()
                .unwrap()
                .extend(providers.iter().map(|code| code.to_string()));
            Ok(self.jobs.lock().unwrap().pop())
        }
        async fn process_webhook(&self, _: &ClaimedJob) -> Result<String, ProviderStoreError> {
            Ok(String::from("APPLIED"))
        }
        async fn status_target(
            &self,
            job: &ClaimedJob,
        ) -> Result<Option<OperationReferences>, ProviderStoreError> {
            Ok(Some(OperationReferences {
                operation_id: job.subject,
                provider_code: String::from("TESTPROVIDER"),
                account_scope: String::from("sandbox"),
                operation_type: String::from("TEST_OPERATION"),
                request_reference: Some(String::from("ref")),
                external_reference: None,
                correlation_id: Uuid::from_u128(0xc0),
            }))
        }
        async fn record_status_check(
            &self,
            _: &ClaimedJob,
            check: &StatusCheck,
        ) -> Result<String, ProviderStoreError> {
            self.checks.lock().unwrap().push(check.clone());
            Ok(String::from(match check {
                StatusCheck::Observed(_) => "APPLIED",
                StatusCheck::LookupFailed(_) => "LOOKUP_FAILED",
                StatusCheck::Unsupported => "UNSUPPORTED",
            }))
        }
    }

    struct Lookup(Result<StatusReport, ProviderError>);
    impl ProviderAdapter for Lookup {
        fn provider_code(&self) -> &str {
            "TESTPROVIDER"
        }
    }
    impl OperationStatusLookup for Lookup {
        async fn lookup_status(
            &self,
            operation: &OperationReferences,
        ) -> Result<StatusReport, ProviderError> {
            assert_eq!(operation.operation_id, OPERATION);
            self.0.clone()
        }
    }

    fn job(kind: JobKind) -> ClaimedJob {
        ClaimedJob {
            id: Uuid::from_u128(0x10),
            kind,
            lease: Uuid::from_u128(0x11),
            attempt: 1,
            subject: OPERATION,
        }
    }

    fn report() -> StatusReport {
        StatusReport {
            observation: Observation::Succeeded,
            provider_status: Some(String::from("COMPLETED")),
            external_reference: Some(String::from("ref")),
            evidence_sha256: [9; 32],
        }
    }

    fn runner(
        jobs: Vec<ClaimedJob>,
        lookup: Result<StatusReport, ProviderError>,
    ) -> ProviderJobRunner<Store, Lookup> {
        let store = Store::default();
        *store.jobs.lock().unwrap() = jobs;
        ProviderJobRunner::new(store, vec![Lookup(lookup)])
    }

    #[test]
    fn status_checks_record_what_the_provider_said_and_nothing_else() {
        let observed = runner(vec![job(JobKind::StatusCheck)], Ok(report()));
        let tick = run(observed.tick()).unwrap();
        let processed = tick.job.unwrap();
        assert_eq!(
            (processed.outcome.as_str(), processed.correlation_id),
            ("APPLIED", Some(Uuid::from_u128(0xc0)))
        );
        assert_eq!(
            observed.store.checks.lock().unwrap().as_slice(),
            [StatusCheck::Observed(report())]
        );
        assert_eq!(
            observed.store.claimed_for.lock().unwrap().as_slice(),
            [String::from("TESTPROVIDER")]
        );

        let failure =
            ProviderError::new(ProviderErrorKind::Unavailable, Delivery::Answered).with_status(503);
        let failing = runner(vec![job(JobKind::StatusCheck)], Err(failure));
        let failed = run(failing.tick()).unwrap().job.unwrap();
        assert_eq!(
            (failed.outcome.as_str(), failed.provider_error),
            ("LOOKUP_FAILED", Some(failure))
        );

        let unsupported = runner(
            vec![job(JobKind::StatusCheck)],
            Err(ProviderError::new(
                ProviderErrorKind::UnsupportedCapability,
                Delivery::NotSent,
            )),
        );
        run(unsupported.tick()).unwrap();
        assert_eq!(
            unsupported.store.checks.lock().unwrap().as_slice(),
            [StatusCheck::Unsupported]
        );
    }

    #[test]
    fn webhook_jobs_are_applied_by_the_store_and_idle_ticks_report_no_work() {
        let webhooks = runner(vec![job(JobKind::Webhook)], Ok(report()));
        let tick = run(webhooks.tick()).unwrap();
        assert!(tick.worked());
        assert_eq!(tick.job.unwrap().outcome, "APPLIED");
        assert!(webhooks.store.checks.lock().unwrap().is_empty());

        let idle = run(webhooks.tick()).unwrap();
        assert_eq!(idle, TickReport::default());
        assert!(!idle.worked());
    }
}
