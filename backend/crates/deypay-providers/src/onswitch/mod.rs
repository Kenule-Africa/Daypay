//! OnSwitch adapter (IMP-P8-014), built only from the official documentation
//! at <https://docs.onswitch.xyz/>; each item names the page it follows.
//!
//! Sandbox and live keys use the same host (`sandbox.md`, `authentication.md`),
//! so the key alone selects the OnSwitch environment and cannot be inspected.
//! DEYPAY therefore binds every key to an explicitly declared environment that
//! must match the deployment, and the database refuses callers configured for
//! the other environment. Phase 8 implements only documented, side-effect-free
//! operations: asset discovery, payment status lookup and webhook
//! authentication. Wallet creation (`POST /wallet/create`) returns a raw
//! private key and stays unimplemented until a custody model is approved; no
//! request here moves funds.
use crate::contracts::operations::{
    AssetCatalog, Delivery, HeaderSource, Observation, OperationReferences, OperationStatusLookup,
    ProviderAdapter, ProviderAsset, ProviderEnvironment, ProviderError, ProviderErrorKind,
    StatusReport, VerifiedWebhook, WebhookAuthenticator, WebhookEventType, WebhookRejection,
};
use crate::contracts::transfer::{Evidenced, ProviderTransfer, TransferProvider};
use crate::onswitch::http::{ProviderHttp, ProviderResponse, RequestKind, Timeouts};
use deypay_shared::config::Environment;
use hmac::{Hmac, Mac};
use reqwest::header::{HeaderMap, HeaderValue};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Deserializer};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use std::{fmt, time::Duration};
use uuid::Uuid;
use zeroize::Zeroizing;

/// The `integrations.providers` code.
pub const PROVIDER_CODE: &str = "ONSWITCH";
/// One host for both environments (`authentication.md`, `sandbox.md`).
const ORIGIN: &str = "https://api.onswitch.xyz";
const KEY_HEADER: &str = "x-service-key";
/// HMAC-SHA256 hex digest of the raw body (`webhook.md`).
const SIGNATURE_HEADER: &str = "x-switch-signature";
const PATH_SEGMENT: &str = "onswitch";
const DEFAULT_TIMEOUTS: Timeouts = Timeouts {
    connect: Duration::from_secs(5),
    total: Duration::from_secs(20),
};

/// An OnSwitch service key. It authenticates API calls and, per `webhook.md`,
/// also signs webhooks. It is never logged, serialized or copied needlessly,
/// and its memory is cleared when dropped.
pub struct ServiceKey(Zeroizing<String>);

impl ServiceKey {
    pub fn new(value: String) -> Result<Self, &'static str> {
        let value = Zeroizing::new(value);
        if value.is_empty()
            || value.len() > 512
            || !value.bytes().all(|byte| byte.is_ascii_graphic())
        {
            return Err("Invalid ONSWITCH_SERVICE_KEY");
        }
        Ok(Self(value))
    }

    fn header(&self) -> Result<HeaderValue, &'static str> {
        let mut value =
            HeaderValue::from_str(self.0.as_str()).map_err(|_| "Invalid ONSWITCH_SERVICE_KEY")?;
        value.set_sensitive(true);
        Ok(value)
    }

    fn mac(&self) -> Hmac<Sha256> {
        Hmac::<Sha256>::new_from_slice(self.0.as_bytes())
            .expect("HMAC-SHA256 accepts any key length")
    }
}

impl fmt::Debug for ServiceKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("ServiceKey(redacted)")
    }
}

#[derive(Debug)]
pub struct OnSwitchConfig {
    environment: ProviderEnvironment,
    key: ServiceKey,
    timeouts: Timeouts,
    /// DEYPAY's verified webhook endpoint, sent as `callback_url` with every
    /// initiation (DEC-059). Optional: lookups stay authoritative without it.
    payment_callback: Option<reqwest::Url>,
}

/// `ONSWITCH_PAYMENT_CALLBACK_URL` (DEC-059): HTTPS to a real host, with no
/// credentials, query or fragment; plain HTTP only to this machine outside
/// production. The webhook it reaches is authenticated by its signature, so
/// the URL itself is not a secret.
pub fn payment_callback(
    value: &str,
    deployment: Environment,
) -> Result<reqwest::Url, &'static str> {
    const INVALID: &str = "Invalid ONSWITCH_PAYMENT_CALLBACK_URL";
    if value.len() > 512 {
        return Err(INVALID);
    }
    let url = reqwest::Url::parse(value).map_err(|_| INVALID)?;
    let local = matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
    let scheme_ok = match url.scheme() {
        "https" => deployment != Environment::Production || !local,
        "http" => deployment != Environment::Production && local,
        _ => false,
    };
    if !scheme_ok
        || url.host().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(INVALID);
    }
    Ok(url)
}

impl OnSwitchConfig {
    pub fn from_env(deployment: Environment) -> Result<Option<Self>, &'static str> {
        Self::read(deployment, |name| std::env::var(name).ok())
    }

    /// Disabled unless ONSWITCH_ENABLED is "true". ONSWITCH_ENVIRONMENT must be
    /// stated explicitly and match the deployment: a production key only in a
    /// production deployment, a sandbox key everywhere else. Changing the key
    /// never enables anything by itself.
    pub fn read(
        deployment: Environment,
        get: impl Fn(&str) -> Option<String>,
    ) -> Result<Option<Self>, &'static str> {
        match get("ONSWITCH_ENABLED").as_deref() {
            None | Some("false") => return Ok(None),
            Some("true") => {}
            Some(_) => return Err("Invalid ONSWITCH_ENABLED"),
        }
        let environment = get("ONSWITCH_ENVIRONMENT")
            .as_deref()
            .and_then(ProviderEnvironment::parse)
            .ok_or("ONSWITCH_ENVIRONMENT must be sandbox or production")?;
        let expected = match deployment {
            Environment::Production => ProviderEnvironment::Production,
            Environment::Local | Environment::Test | Environment::Staging => {
                ProviderEnvironment::Sandbox
            }
        };
        if environment != expected {
            return Err("ONSWITCH_ENVIRONMENT does not match APP_ENV");
        }
        let key =
            ServiceKey::new(get("ONSWITCH_SERVICE_KEY").ok_or("Missing ONSWITCH_SERVICE_KEY")?)?;
        let total = match get("ONSWITCH_TIMEOUT_SECONDS") {
            None => DEFAULT_TIMEOUTS.total,
            Some(value) => value
                .parse::<u64>()
                .ok()
                .filter(|seconds| (5..=60).contains(seconds))
                .map(Duration::from_secs)
                .ok_or("Invalid ONSWITCH_TIMEOUT_SECONDS")?,
        };
        let payment_callback = get("ONSWITCH_PAYMENT_CALLBACK_URL")
            .filter(|value| !value.is_empty())
            .map(|value| payment_callback(&value, deployment))
            .transpose()?;
        Ok(Some(Self {
            environment,
            key,
            timeouts: Timeouts {
                connect: DEFAULT_TIMEOUTS.connect,
                total,
            },
            payment_callback,
        }))
    }

    /// The authorized sandbox account, for the acceptance tests.
    pub fn sandbox(key: ServiceKey) -> Self {
        Self {
            environment: ProviderEnvironment::Sandbox,
            key,
            timeouts: DEFAULT_TIMEOUTS,
            payment_callback: None,
        }
    }

    /// Whether initiations carry DEYPAY's webhook address (DEC-059).
    pub fn has_payment_callback(&self) -> bool {
        self.payment_callback.is_some()
    }

    pub fn request_timeout(&self) -> Duration {
        self.timeouts.total
    }

    pub fn environment(&self) -> ProviderEnvironment {
        self.environment
    }
}

/// The OnSwitch API client.
#[derive(Clone)]
pub struct OnSwitch {
    http: ProviderHttp,
    environment: ProviderEnvironment,
    payment_callback: Option<reqwest::Url>,
}

impl OnSwitch {
    /// Shared by read lanes using clones of this authenticated client.
    pub fn read_pause(&self) -> Option<std::time::Duration> {
        self.http.read_pause()
    }

    pub fn new(config: &OnSwitchConfig) -> Result<Self, &'static str> {
        Ok(Self {
            http: ProviderHttp::new(ORIGIN, config.timeouts, credentials(&config.key)?)?,
            environment: config.environment,
            payment_callback: config.payment_callback.clone(),
        })
    }

    #[cfg(test)]
    fn on_loopback(origin: reqwest::Url, key: &ServiceKey) -> Self {
        Self {
            http: ProviderHttp::loopback(origin, DEFAULT_TIMEOUTS, credentials(key).unwrap()),
            environment: ProviderEnvironment::Sandbox,
            payment_callback: None,
        }
    }

    #[cfg(test)]
    fn with_payment_callback(mut self, url: &str) -> Self {
        self.payment_callback = Some(reqwest::Url::parse(url).unwrap());
        self
    }

    /// DEYPAY holds one OnSwitch account per environment; it is the account
    /// scope of every OnSwitch operation and webhook.
    pub fn account_scope(&self) -> &'static str {
        self.environment.as_str()
    }

    /// `GET /asset` (`api-reference/miscellaneous/get-assets.md`).
    pub async fn assets(&self) -> Result<Vec<ProviderAsset>, ProviderError> {
        let response = self.http.get("/asset", &[]).await?;
        // The catalogue is a documented array: a missing or null `data` is not the contract.
        let Payload::Present(records) = parse::<Vec<AssetRecord>>(&response)? else {
            return Err(invalid(&response));
        };
        records
            .into_iter()
            .map(|record| record.into_asset().ok_or_else(|| invalid(&response)))
            .collect()
    }

    /// `GET /payment/status?reference=` (`api-reference/payment/get-status.md`).
    /// The reference "must be the UUID used to create the payment"
    /// (`guides/check-status.md`), which DEYPAY sends as its request reference.
    pub async fn payment_status(&self, reference: Uuid) -> Result<StatusReport, ProviderError> {
        let reference = reference.to_string();
        let response = self
            .http
            .get("/payment/status", &[("reference", reference.as_str())])
            .await?;
        let payment = match parse::<PaymentRecord>(&response)? {
            Payload::Present(payment) => payment,
            // The schema allows `data: null` without saying what it means:
            // weak evidence only, never proof that nothing was executed.
            Payload::Null => {
                return Ok(StatusReport {
                    observation: Observation::NotFound,
                    provider_status: None,
                    external_reference: None,
                    evidence_sha256: response.sha256,
                });
            }
            // An answer without `data` is not the documented contract.
            Payload::Missing => return Err(invalid(&response)),
        };
        if !payment.reference.eq_ignore_ascii_case(&reference) {
            return Err(invalid(&response));
        }
        let status = status_label(&payment.status).ok_or_else(|| invalid(&response))?;
        Ok(StatusReport {
            observation: payment_observation(&status),
            provider_status: Some(status),
            external_reference: Some(reference),
            evidence_sha256: response.sha256,
        })
    }
}

impl ProviderAdapter for OnSwitch {
    fn provider_code(&self) -> &str {
        PROVIDER_CODE
    }
}

impl AssetCatalog for OnSwitch {
    async fn supported_assets(&self) -> Result<Vec<ProviderAsset>, ProviderError> {
        self.assets().await
    }
}

impl OperationStatusLookup for OnSwitch {
    /// Only payments are looked up in Phase 8: by the UUID DEYPAY sent as their
    /// reference. Any other operation is reported as unsupported.
    async fn lookup_status(
        &self,
        operation: &OperationReferences,
    ) -> Result<StatusReport, ProviderError> {
        let unsupported =
            ProviderError::new(ProviderErrorKind::UnsupportedCapability, Delivery::NotSent);
        let reference = operation
            .request_reference
            .as_deref()
            .and_then(|text| Uuid::parse_str(text).ok())
            .ok_or(unsupported)?;
        self.payment_status(reference).await
    }
}

/// Verifies OnSwitch webhooks (`webhook.md`): `x-switch-signature` carries the
/// HMAC-SHA256 hex digest of the raw body, keyed with the service key. The
/// `x-switch-timestamp` header is not signed and cannot stop a replay; replays
/// are absorbed by the event identity instead.
pub struct OnSwitchWebhooks {
    key: ServiceKey,
}

impl OnSwitchWebhooks {
    pub fn new(config: OnSwitchConfig) -> Self {
        Self { key: config.key }
    }
}

impl ProviderAdapter for OnSwitchWebhooks {
    fn provider_code(&self) -> &str {
        PROVIDER_CODE
    }
}

impl WebhookAuthenticator for OnSwitchWebhooks {
    fn path_segment(&self) -> &str {
        PATH_SEGMENT
    }

    fn authenticate(
        &self,
        headers: &dyn HeaderSource,
        body: &[u8],
    ) -> Result<VerifiedWebhook, WebhookRejection> {
        let signature = headers
            .header(SIGNATURE_HEADER)
            .ok_or(WebhookRejection::MissingSignature)?;
        if signature.len() != 64 {
            return Err(WebhookRejection::MalformedSignature);
        }
        let mut digest = [0u8; 32];
        hex::decode_to_slice(signature, &mut digest)
            .map_err(|_| WebhookRejection::MalformedSignature)?;
        let mut mac = self.key.mac();
        mac.update(body);
        // verify_slice compares in constant time.
        mac.verify_slice(&digest)
            .map_err(|_| WebhookRejection::InvalidSignature)?;
        Ok(normalize(body))
    }
}

/// The `x-switch-signature` OnSwitch computes for `body`.
pub fn webhook_signature(key: &ServiceKey, body: &[u8]) -> String {
    let mut mac = key.mac();
    mac.update(body);
    hex::encode(mac.finalize().into_bytes())
}

fn credentials(key: &ServiceKey) -> Result<HeaderMap, &'static str> {
    let mut headers = HeaderMap::new();
    headers.insert(KEY_HEADER, key.header()?);
    Ok(headers)
}

/// The response envelope every documented operation shares. `data` keeps an
/// absent field (`None`) apart from an explicit `null` (`Some(None)`).
#[derive(Deserialize)]
#[serde(bound(deserialize = "T: Deserialize<'de>"))]
struct Envelope<T> {
    success: bool,
    #[serde(default, deserialize_with = "present")]
    data: Option<Option<T>>,
}

/// Called only when `data` is present, so a missing field stays `None`.
fn present<'de, D, T>(deserializer: D) -> Result<Option<Option<T>>, D::Error>
where
    D: Deserializer<'de>,
    T: Deserialize<'de>,
{
    Option::<T>::deserialize(deserializer).map(Some)
}

/// What a successful response carried in `data`.
enum Payload<T> {
    /// No `data` field: not the documented contract.
    Missing,
    /// An explicit `data: null`.
    Null,
    Present(T),
}

#[derive(Deserialize)]
struct AssetRecord {
    id: String,
    code: String,
    decimals: u8,
    address: String,
    blockchain: Blockchain,
    wallet_supported: Option<bool>,
    offramp_supported: Option<bool>,
    onramp_supported: Option<bool>,
}

#[derive(Deserialize)]
struct Blockchain {
    id: i64,
    name: String,
}

impl AssetRecord {
    fn into_asset(self) -> Option<ProviderAsset> {
        let valid = graphic(&self.id, 64)
            && graphic(&self.code, 16)
            && (self.address.is_empty() || graphic(&self.address, 128))
            && plain(&self.blockchain.name, 64);
        if !valid {
            return None;
        }
        Some(ProviderAsset {
            provider_asset_id: self.id,
            symbol: self.code,
            decimals: self.decimals,
            token_contract: self.address,
            network_name: self.blockchain.name,
            chain_id: self.blockchain.id,
            wallet_supported: self.wallet_supported,
            offramp_supported: self.offramp_supported,
            onramp_supported: self.onramp_supported,
        })
    }
}

#[derive(Deserialize)]
struct PaymentRecord {
    reference: String,
    status: String,
}

/// Decodes a successful answer. A body that is not the documented envelope,
/// or whose `data` is not the documented shape, is an invalid response.
fn parse<T: DeserializeOwned>(response: &ProviderResponse) -> Result<Payload<T>, ProviderError> {
    if let Some(failure) = response.failure(RequestKind::Read) {
        return Err(failure);
    }
    let envelope: Envelope<T> =
        serde_json::from_slice(&response.body).map_err(|_| invalid(response))?;
    if !envelope.success {
        return Err(
            ProviderError::new(ProviderErrorKind::Rejected, Delivery::Answered)
                .with_status(response.status.as_u16()),
        );
    }
    Ok(match envelope.data {
        None => Payload::Missing,
        Some(None) => Payload::Null,
        Some(Some(data)) => Payload::Present(data),
    })
}

fn invalid(response: &ProviderResponse) -> ProviderError {
    ProviderError::new(ProviderErrorKind::InvalidResponse, Delivery::Answered)
        .with_status(response.status.as_u16())
}

/// `webhook.md` lists seven payment statuses, the OpenAPI enum four. Only
/// COMPLETED and FAILED count as final. BLOCKED, REVERSED and anything
/// undocumented never settle an operation: they lead to review.
fn payment_observation(status: &str) -> Observation {
    match status {
        "AWAITING_DEPOSIT" | "PROCESSING" | "SCHEDULED" => Observation::InProgress,
        "COMPLETED" => Observation::Succeeded,
        "FAILED" => Observation::Failed,
        "REVERSED" => Observation::Reversed,
        _ => Observation::Indeterminate,
    }
}

fn status_label(text: &str) -> Option<String> {
    let valid = !text.is_empty()
        && text.len() <= 32
        && text
            .bytes()
            .all(|byte| byte.is_ascii_uppercase() || byte == b'_');
    if valid { Some(text.to_owned()) } else { None }
}

/// Printable ASCII without spaces.
fn graphic(text: &str, max: usize) -> bool {
    !text.is_empty() && text.len() <= max && text.bytes().all(|byte| byte.is_ascii_graphic())
}

/// Any text without control characters.
fn plain(text: &str, max: usize) -> bool {
    !text.is_empty() && text.len() <= max && !text.chars().any(char::is_control)
}

/// Fields kept from payment webhooks. The beneficiary (names, bank account
/// numbers) and free-text notes are personal or irrelevant and never stored.
const PAYMENT_FIELDS: [&str; 6] = [
    "type",
    "status",
    "reference",
    "rate",
    "created_at",
    "updated_at",
];
const PAYMENT_OBJECTS: [(&str, &[&str]); 5] = [
    ("source", &["amount", "amount_usd", "currency", "network"]),
    (
        "destination",
        &["amount", "amount_usd", "currency", "network"],
    ),
    (
        "developer_fee",
        &["amount", "amount_usd", "currency", "network"],
    ),
    ("deposit", &["amount", "address", "asset"]),
    ("meta", &["hash", "explorer_url", "session_id"]),
];
const WALLET_FIELDS: [&str; 10] = [
    "address", "wallet", "token", "decimals", "type", "sender", "receiver", "hash", "amount",
    "asset",
];

fn normalize(body: &[u8]) -> VerifiedWebhook {
    let payload_sha256: [u8; 32] = Sha256::digest(body).into();
    let (reason, fields) = match serde_json::from_slice::<Value>(body) {
        Ok(Value::Object(root)) => {
            let outcome = match root.get("data") {
                Some(Value::Object(data)) => {
                    payment_event(data, payload_sha256).ok_or("PAYMENT_FIELDS_INVALID")
                }
                _ => {
                    // The amount is read from its exact JSON text, never as a float.
                    let raw = serde_json::from_slice::<RawAmount>(body)
                        .ok()
                        .and_then(|raw| raw.amount);
                    wallet_event(&root, raw.as_deref(), payload_sha256)
                }
            };
            match outcome {
                Ok(event) => return event,
                Err(reason) => (reason, field_names(&root)),
            }
        }
        Ok(_) => ("NOT_AN_OBJECT", Vec::new()),
        Err(_) => ("NOT_JSON", Vec::new()),
    };
    // A sanitized reason and the top-level field names only: never a value,
    // so nothing personal is kept. The payload digest identifies the body.
    let mut data = Map::new();
    data.insert(String::from("reason"), Value::from(reason));
    data.insert(
        String::from("fields"),
        Value::Array(fields.into_iter().map(Value::String).collect()),
    );
    VerifiedWebhook {
        identity: format!("payload:{}", hex::encode(payload_sha256)),
        event_type: WebhookEventType::Unrecognized,
        operation_reference: None,
        observation: None,
        provider_status: None,
        data: Value::Object(data),
        payload_sha256,
    }
}

/// The names (not values) of an unrecognized body's top-level fields, for
/// diagnosis: lowercase identifiers only, sorted, at most 40.
fn field_names(root: &Map<String, Value>) -> Vec<String> {
    let mut names: Vec<String> = root
        .keys()
        .filter(|key| {
            (1..=32).contains(&key.len())
                && key
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
        })
        .cloned()
        .collect();
    names.sort();
    names.truncate(40);
    names
}

#[derive(Deserialize)]
struct RawAmount {
    amount: Option<Box<serde_json::value::RawValue>>,
}

/// Payment webhooks wrap the payment in `data` (`webhook.md`). Identity:
/// reference, status and update time, so each status change is one event.
fn payment_event(data: &Map<String, Value>, payload_sha256: [u8; 32]) -> Option<VerifiedWebhook> {
    let reference = Uuid::parse_str(data.get("reference")?.as_str()?)
        .ok()?
        .to_string();
    let status = status_label(data.get("status")?.as_str()?)?;
    let updated_at = data
        .get("updated_at")
        .and_then(Value::as_str)
        .filter(|text| graphic(text, 64))
        .unwrap_or("-");
    let mut kept = Map::new();
    copy_scalars(data, &mut kept, &PAYMENT_FIELDS);
    for (name, fields) in PAYMENT_OBJECTS {
        if let Some(Value::Object(inner)) = data.get(name) {
            let mut copied = Map::new();
            copy_scalars(inner, &mut copied, fields);
            kept.insert(name.to_owned(), Value::Object(copied));
        }
    }
    Some(VerifiedWebhook {
        identity: format!("payment:{reference}:{status}:{updated_at}"),
        event_type: WebhookEventType::PaymentStatus,
        observation: Some(payment_observation(&status)),
        operation_reference: Some(reference),
        provider_status: Some(status),
        data: Value::Object(kept),
        payload_sha256,
    })
}

/// Wallet webhooks are flat (`webhook.md`). Identity: wallet, direction,
/// transaction hash, asset and amount. Wallet, direction and hash contain no
/// ':' and the amount only digits, '.', 'e', '+', '-' or 'x' followed by hex,
/// so identities cannot collide. An amount that converts exactly is named in
/// base units, so the same transfer has one identity in either notation.
///
/// An amount that cannot be read exactly never discards the event: it is
/// kept with a sanitized `amount_issue`, and an incoming transfer carries a
/// `recovery` hint (network, transaction, recipient) instead of a transfer,
/// so the chain itself supplies the amount (`deposits.request_chain_recovery`).
fn wallet_event(
    root: &Map<String, Value>,
    raw_amount: Option<&serde_json::value::RawValue>,
    payload_sha256: [u8; 32],
) -> Result<VerifiedWebhook, &'static str> {
    let kind = root
        .get("type")
        .and_then(Value::as_str)
        .ok_or("UNKNOWN_SHAPE")?;
    let event_type = match kind {
        "receive" => WebhookEventType::WalletReceive,
        "send" => WebhookEventType::WalletSend,
        _ => return Err("WALLET_TYPE_UNKNOWN"),
    };
    let text = |field: &str| root.get(field).and_then(Value::as_str);
    let wallet = text("wallet")
        .filter(|value| graphic(value, 64) && !value.contains(':'))
        .ok_or("WALLET_ID_INVALID")?;
    let hash = text("hash")
        .filter(|value| graphic(value, 128) && !value.contains(':'))
        .ok_or("TX_HASH_INVALID")?;
    let asset = text("asset")
        .filter(|value| graphic(value, 64))
        .ok_or("ASSET_INVALID")?;
    let decimals = root
        .get("decimals")
        .and_then(Value::as_u64)
        .filter(|d| *d <= 36);
    let amount = match raw_amount {
        Some(raw) => wallet_amount(raw.get(), decimals),
        None => Err(AmountIssue::Missing),
    };
    let mut kept = Map::new();
    copy_scalars(root, &mut kept, &WALLET_FIELDS);
    let identity_amount = match &amount {
        Ok(WalletAmount::Base(base)) => base.clone(),
        Ok(WalletAmount::Converted { base, exact }) => {
            kept.insert(String::from("amount"), Value::String(exact.clone()));
            base.clone()
        }
        Err(issue) => {
            kept.remove("amount");
            kept.insert(String::from("amount_issue"), Value::from(issue.code()));
            match raw_amount.and_then(|raw| amount_text(raw.get())) {
                Some(exact) if *issue != AmountIssue::Malformed => {
                    kept.insert(String::from("amount"), Value::String(exact.clone()));
                    exact
                }
                _ => format!("x{}", hex::encode(&payload_sha256[..8])),
            }
        }
    };
    if let Ok(WalletAmount::Base(base) | WalletAmount::Converted { base, .. }) = &amount {
        kept.insert(
            String::from("amount_base_units"),
            Value::String(base.clone()),
        );
    }
    if event_type == WebhookEventType::WalletReceive
        && let Some(mut transfer) = incoming_transfer(root, wallet, hash, asset)
    {
        match &amount {
            Ok(WalletAmount::Base(base) | WalletAmount::Converted { base, .. }) => {
                transfer.insert(String::from("amount"), Value::String(base.clone()));
                kept.insert(String::from("transfer"), Value::Object(transfer));
            }
            Err(_) => {
                let recovery: Map<String, Value> = ["network", "tx_hash", "recipient"]
                    .into_iter()
                    .filter_map(|name| Some((name.to_owned(), transfer.get(name)?.clone())))
                    .collect();
                kept.insert(String::from("recovery"), Value::Object(recovery));
            }
        }
    }
    Ok(VerifiedWebhook {
        identity: format!("wallet:{wallet}:{kind}:{hash}:{asset}:{identity_amount}"),
        event_type,
        operation_reference: None,
        observation: None,
        provider_status: Some(kind.to_owned()),
        data: Value::Object(kept),
        payload_sha256,
    })
}

/// A wallet webhook amount, read exactly from its JSON text (a number or a
/// string). `webhook.md` documents base-unit integers (`"amount": 100000000`
/// with `"decimals": 6`), but OnSwitch has also sent token units
/// (`"amount": 1.010247`).
#[derive(Debug, PartialEq, Eq)]
enum WalletAmount {
    /// A plain integer: base units, as documented.
    Base(String),
    /// A value with a fractional part: token units, scaled exactly by
    /// `decimals`. `exact` is the value as sent, without an exponent.
    Converted { base: String, exact: String },
}

/// Why an amount could not be read exactly. Codes only, never values.
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
enum AmountIssue {
    Missing,
    Malformed,
    /// A whole number in decimal or exponent notation (`100.0`, `1e8`): it
    /// could be base or token units, so only the chain can tell.
    Ambiguous,
    DecimalsMissing,
    /// More fractional digits than the token has; never rounded.
    PrecisionExceeded,
    TooLarge,
}

impl AmountIssue {
    fn code(self) -> &'static str {
        match self {
            Self::Missing => "AMOUNT_MISSING",
            Self::Malformed => "AMOUNT_MALFORMED",
            Self::Ambiguous => "AMOUNT_AMBIGUOUS",
            Self::DecimalsMissing => "AMOUNT_DECIMALS_MISSING",
            Self::PrecisionExceeded => "AMOUNT_PRECISION_EXCEEDED",
            Self::TooLarge => "AMOUNT_TOO_LARGE",
        }
    }
}

/// The amount's text: a JSON number as written, or a JSON string's content.
fn amount_text(raw: &str) -> Option<String> {
    let text = if raw.starts_with('"') {
        serde_json::from_str::<String>(raw).ok()?
    } else {
        raw.to_owned()
    };
    (!text.is_empty()
        && text.len() <= 100
        && text
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'.' | b'e' | b'E' | b'+' | b'-')))
    .then_some(text)
}

/// An unsigned decimal `digits[.digits][(e|E)[+|-]digits]` as its significant
/// digits and scale (value = digits × 10^-scale, trailing zeros removed), or
/// None when malformed. Pure text arithmetic: no float is involved.
fn decimal_parts(text: &str) -> Option<(String, i64)> {
    let (mantissa, exponent) = match text.find(['e', 'E']) {
        Some(at) => (&text[..at], Some(&text[at + 1..])),
        None => (text, None),
    };
    let (whole, fraction) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    let digits = |part: &str| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit());
    if !digits(whole) || (mantissa.contains('.') && !digits(fraction)) {
        return None;
    }
    let shift = match exponent {
        None => 0,
        Some(exponent) => {
            let magnitude = exponent.strip_prefix(['+', '-']).unwrap_or(exponent);
            if !digits(magnitude) || magnitude.len() > 3 {
                return None;
            }
            let value: i64 = magnitude.parse().ok()?;
            if exponent.starts_with('-') {
                -value
            } else {
                value
            }
        }
    };
    let mut significant = format!("{whole}{fraction}");
    let mut scale = fraction.len() as i64 - shift;
    while significant.len() > 1 && significant.ends_with('0') {
        significant.pop();
        scale -= 1;
    }
    let significant = significant.trim_start_matches('0');
    if significant.is_empty() {
        return Some((String::from("0"), 0));
    }
    Some((significant.to_owned(), scale))
}

/// Reads a wallet amount exactly (see [`WalletAmount`]). `decimals` is the
/// token precision the event states (at most 36).
fn wallet_amount(raw: &str, decimals: Option<u64>) -> Result<WalletAmount, AmountIssue> {
    let text = amount_text(raw).ok_or(AmountIssue::Malformed)?;
    if text.bytes().all(|b| b.is_ascii_digit()) {
        let base = text.trim_start_matches('0');
        let base = if base.is_empty() { "0" } else { base };
        if base.len() > 78 {
            return Err(AmountIssue::TooLarge);
        }
        return Ok(WalletAmount::Base(base.to_owned()));
    }
    let (significant, scale) = decimal_parts(&text).ok_or(AmountIssue::Malformed)?;
    if scale <= 0 {
        return Err(AmountIssue::Ambiguous);
    }
    let decimals = decimals.ok_or(AmountIssue::DecimalsMissing)? as i64;
    if scale > decimals {
        return Err(AmountIssue::PrecisionExceeded);
    }
    let base = format!("{significant}{}", "0".repeat((decimals - scale) as usize));
    let base = base.trim_start_matches('0').to_owned();
    if base.len() > 78 {
        return Err(AmountIssue::TooLarge);
    }
    // The value as plain decimal text, e.g. "1.010247" or "0.0000001".
    let digits = significant.len() as i64;
    let exact = if digits > scale {
        let (whole, fraction) = significant.split_at((digits - scale) as usize);
        format!("{whole}.{fraction}")
    } else {
        format!("0.{}{significant}", "0".repeat((scale - digits) as usize))
    };
    Ok(WalletAmount::Converted { base, exact })
}

/// IMP-P9-002: the canonical incoming transfer of a `receive` wallet event
/// (`webhook.md`): the chain label of `asset` (`polygon` in `polygon:usdc`),
/// the token contract, the receiving address, the transaction hash, the
/// decimals when sent, and the OnSwitch wallet; the caller adds the base-unit
/// amount. DEYPAY maps the chain label to its own network and checks
/// everything against its registries. OnSwitch sends no log or instruction
/// index and no finality evidence, so the result is an observation only,
/// never grounds for a credit. Missing or inconsistent fields leave it out,
/// and the event is kept for review instead.
fn incoming_transfer(
    root: &Map<String, Value>,
    wallet: &str,
    hash: &str,
    asset: &str,
) -> Option<Map<String, Value>> {
    let text = |field: &str| {
        root.get(field)
            .and_then(Value::as_str)
            .filter(|value| graphic(value, 128))
    };
    let (chain, _) = asset.split_once(':')?;
    let chain_valid = (1..=32).contains(&chain.len())
        && chain
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_')
        && chain.as_bytes()[0].is_ascii_alphanumeric();
    let token = text("token")?;
    let receiver = text("receiver")?;
    // `address` is the wallet's own address; it must be the receiver.
    if let Some(address) = text("address") {
        let same = address == receiver
            || (address.starts_with("0x") && address.eq_ignore_ascii_case(receiver));
        if !same {
            return None;
        }
    }
    let mut transfer = Map::new();
    match root.get("decimals") {
        None | Some(Value::Null) => {}
        Some(value) => {
            let decimals = value.as_u64().filter(|d| *d <= 36)?;
            transfer.insert(String::from("decimals"), Value::from(decimals));
        }
    }
    if !chain_valid {
        return None;
    }
    for (name, value) in [
        ("network", chain),
        ("token", token),
        ("recipient", receiver),
        ("tx_hash", hash),
        ("external_wallet", wallet),
    ] {
        transfer.insert(String::from(name), Value::String(value.to_owned()));
    }
    Some(transfer)
}

/// Copies only scalar values of the listed fields; long or control-character
/// strings are dropped.
fn copy_scalars(from: &Map<String, Value>, into: &mut Map<String, Value>, fields: &[&str]) {
    for field in fields {
        match from.get(*field) {
            Some(value @ (Value::Bool(_) | Value::Number(_) | Value::Null)) => {
                into.insert((*field).to_owned(), value.clone());
            }
            Some(Value::String(text)) if plain(text, 256) => {
                into.insert((*field).to_owned(), Value::String(text.clone()));
            }
            _ => {}
        }
    }
}

// ---------------------------------------------------------------------------
// Wallet transfers (IMP-P10-007–009), from `api-reference/wallet/*.md`
// ---------------------------------------------------------------------------
// `POST /wallet/transfer` takes no caller reference and no idempotency key:
// the withdrawal executor claims every submission before sending it, sends it
// once, and reconciles an uncertain outcome from the wallet's history. The
// provider's `reference` (a UUID) identifies the transfer afterwards.

/// One transaction record as the wallet endpoints document it.
#[derive(Deserialize)]
struct WalletTransferRecord {
    #[serde(default)]
    reference: Option<String>,
    #[serde(rename = "type", default)]
    kind: Option<String>,
    #[serde(default)]
    status: Option<String>,
    #[serde(default)]
    asset: Option<String>,
    #[serde(default)]
    amount: Option<Box<serde_json::value::RawValue>>,
    #[serde(default)]
    receiver: Option<String>,
    #[serde(default)]
    transaction_hash: Option<String>,
    #[serde(default)]
    explorer_url: Option<String>,
    #[serde(default)]
    date: Option<String>,
    #[serde(default)]
    fee: Option<AssetAmounts>,
    #[serde(default)]
    output: Option<AssetAmounts>,
    #[serde(default)]
    input: Option<AssetAmounts>,
}

#[derive(Deserialize)]
struct AssetAmounts {
    #[serde(default)]
    amount: Option<Box<serde_json::value::RawValue>>,
    #[serde(default)]
    assets: Option<Vec<AssetAmount>>,
}

#[derive(Deserialize)]
struct AssetAmount {
    id: String,
    amount: Box<serde_json::value::RawValue>,
}

#[derive(Deserialize)]
struct BalanceRecord {
    #[serde(default)]
    breakdown: Vec<BalanceEntry>,
}

#[derive(Deserialize)]
struct BalanceEntry {
    id: String,
    balance: Box<serde_json::value::RawValue>,
}

#[derive(Deserialize)]
struct FeeRecord {
    estimated_fee: serde_json::Number,
}

fn short(text: Option<String>, max: usize) -> Option<String> {
    text.filter(|text| graphic(text, max))
}

/// Seconds since the Unix epoch of an RFC 3339 time (`2025-09-25T10:00:00Z`,
/// fractions and offsets allowed), or None.
pub fn rfc3339_seconds(text: &str) -> Option<i64> {
    let bytes = text.as_bytes();
    if bytes.len() < 20
        || bytes[4] != b'-'
        || bytes[7] != b'-'
        || !matches!(bytes[10], b'T' | b't' | b' ')
        || bytes[13] != b':'
        || bytes[16] != b':'
    {
        return None;
    }
    let number = |range: std::ops::Range<usize>| text.get(range)?.parse::<i64>().ok();
    let (year, month, day) = (number(0..4)?, number(5..7)?, number(8..10)?);
    let (hour, minute, second) = (number(11..13)?, number(14..16)?, number(17..19)?);
    if !(1..=12).contains(&month)
        || !(1..=31).contains(&day)
        || hour > 23
        || minute > 59
        || second > 60
    {
        return None;
    }
    let mut rest = &text[19..];
    if let Some(fraction) = rest.strip_prefix('.') {
        let digits = fraction.bytes().take_while(u8::is_ascii_digit).count();
        if digits == 0 {
            return None;
        }
        rest = &fraction[digits..];
    }
    let offset = match rest {
        "Z" | "z" => 0,
        _ if rest.len() == 6
            && matches!(rest.as_bytes()[0], b'+' | b'-')
            && rest.as_bytes()[3] == b':' =>
        {
            let hours = rest.get(1..3)?.parse::<i64>().ok()?;
            let minutes = rest.get(4..6)?.parse::<i64>().ok()?;
            let sign = if rest.starts_with('-') { -1 } else { 1 };
            sign * (hours * 3600 + minutes * 60)
        }
        _ => return None,
    };
    // Days from the civil date (Howard Hinnant's algorithm).
    let (y, m) = if month <= 2 {
        (year - 1, month + 9)
    } else {
        (year, month - 3)
    };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * m + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    Some(days * 86_400 + hour * 3600 + minute * 60 + second - offset)
}

/// A JSON number as plain decimal text, or None for negatives and non-finite
/// values. Integers keep every digit; fractions are written without an
/// exponent, at most 18 places.
fn decimal_text(number: &serde_json::Number) -> Option<String> {
    if let Some(whole) = number.as_u64() {
        return Some(whole.to_string());
    }
    let value = number
        .as_f64()
        .filter(|value| value.is_finite() && *value >= 0.0)?;
    let text = format!("{value:.18}");
    let text = text.trim_end_matches('0').trim_end_matches('.');
    Some(if text.is_empty() {
        "0".to_owned()
    } else {
        text.to_owned()
    })
}

#[derive(Deserialize)]
struct DisplayRate {
    currency: String,
    rate: Box<serde_json::value::RawValue>,
}

fn ngn_rate(rows: &[DisplayRate]) -> Option<String> {
    let mut rates = rows.iter().filter(|r| r.currency == "NGN");
    let value = exact_amount(&rates.next()?.rate)?;
    (rates.next().is_none() && value.bytes().any(|b| matches!(b, b'1'..=b'9'))).then_some(value)
}

impl OnSwitch {
    pub async fn ngn_display_rate(&self) -> Result<String, ProviderError> {
        let response = self.http.get("/rates", &[("direction", "OFFRAMP")]).await?;
        let Payload::Present(rows) = parse::<Vec<DisplayRate>>(&response)? else {
            return Err(invalid(&response));
        };
        ngn_rate(&rows).ok_or_else(|| invalid(&response))
    }
}

impl OnSwitch {
    /// `GET /coverage?direction=&country=NG&currency=NGN`
    /// (`api-reference/miscellaneous/get-coverage.md`): the corridors exactly
    /// as listed, with the digest of what is passed on. The payout bands are
    /// display strings ("$1", "$100,000") and are read strictly by
    /// `integrations.record_provider_coverage`, never here. A missing or
    /// null `data` changes nothing: recorded bands then age out.
    pub async fn coverage(&self, direction: &str) -> Result<(Value, [u8; 32]), ProviderError> {
        if !matches!(direction, "ONRAMP" | "OFFRAMP") {
            return Err(not_sent_invalid());
        }
        let response = self
            .http
            .get(
                "/coverage",
                &[
                    ("direction", direction),
                    ("country", "NG"),
                    ("currency", "NGN"),
                ],
            )
            .await?;
        let Payload::Present(rows) = parse::<Vec<Value>>(&response)? else {
            return Err(invalid(&response));
        };
        let coverage = Value::Array(rows);
        let digest: [u8; 32] = Sha256::digest(coverage.to_string().as_bytes()).into();
        Ok((coverage, digest))
    }
}

#[test]
fn display_rates_require_one_positive_exact_ngn_value() {
    let rate = |body: &str| ngn_rate(&serde_json::from_str::<Vec<DisplayRate>>(body).unwrap());
    assert_eq!(
        rate(r#"[{"currency":"NGN","rate":1582.441}]"#).as_deref(),
        Some("1582.441")
    );
    assert_eq!(rate(r#"[{"currency":"NGN","rate":0}]"#), None);
    assert_eq!(
        rate(r#"[{"currency":"NGN","rate":1},{"currency":"NGN","rate":2}]"#),
        None
    );
}

// Keep the original decimal digits. A binary float cannot represent a token debit exactly.
fn exact_amount(value: &serde_json::value::RawValue) -> Option<String> {
    let text = value.get();
    let (whole, fraction) = text.split_once('.').unwrap_or((text, ""));
    (whole.len() <= 30
        && fraction.len() <= 30
        && !whole.is_empty()
        && whole
            .bytes()
            .chain(fraction.bytes())
            .all(|b| b.is_ascii_digit()))
    .then(|| text.to_owned())
}

type TransferAmounts = (Option<String>, Vec<(String, String)>);

fn transfer_amounts(side: Option<AssetAmounts>) -> Option<TransferAmounts> {
    let Some(side) = side else {
        return Some((None, Vec::new()));
    };
    let total = match side.amount {
        Some(value) => Some(exact_amount(&value)?),
        None => None,
    };
    let entries = side
        .assets
        .unwrap_or_default()
        .into_iter()
        .map(|entry| Some((short(Some(entry.id), 64)?, exact_amount(&entry.amount)?)))
        .collect::<Option<Vec<_>>>()?;
    Some((total, entries))
}

impl WalletTransferRecord {
    fn into_transfer(self) -> Option<ProviderTransfer> {
        let (input_total, input) = transfer_amounts(self.input)?;
        let (output_total, output) = transfer_amounts(self.output)?;
        let (fee_total, fee) = transfer_amounts(self.fee)?;
        Some(ProviderTransfer {
            reference: short(self.reference, 64),
            kind: short(self.kind, 32).map(|kind| kind.to_ascii_lowercase()),
            status: short(self.status, 32).map(|status| status.to_ascii_lowercase()),
            asset: short(self.asset, 64),
            amount: self.amount.as_deref().and_then(exact_amount),
            receiver: short(self.receiver, 128),
            transaction_hash: short(self.transaction_hash, 128),
            explorer_url: short(self.explorer_url, 512).filter(|url| url.starts_with("https://")),
            date: self.date.as_deref().and_then(rfc3339_seconds),
            input,
            output,
            fee,
            input_total,
            output_total,
            fee_total,
        })
    }
}

fn wallet_id_ok(wallet: &str) -> bool {
    wallet.len() == 24
        && wallet
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn not_sent_invalid() -> ProviderError {
    ProviderError::new(ProviderErrorKind::InvalidRequest, Delivery::NotSent)
}

impl OnSwitch {
    /// The catalog as `integrations.reconcile_provider_catalog` reads it: one
    /// entry per listed asset (duplicates kept), with the digest of exactly
    /// what is passed.
    pub async fn catalog_for_reconciliation(&self) -> Result<(Value, [u8; 32]), ProviderError> {
        let assets = self.assets().await?;
        let entries: Vec<Value> = assets
            .into_iter()
            .map(|asset| {
                serde_json::json!({
                    "id": asset.provider_asset_id,
                    "address": asset.token_contract,
                    "decimals": asset.decimals,
                    "chain_id": asset.chain_id.to_string(),
                    "wallet_supported": asset.wallet_supported,
                })
            })
            .collect();
        let catalog = Value::Array(entries);
        let digest: [u8; 32] = Sha256::digest(catalog.to_string().as_bytes()).into();
        Ok((catalog, digest))
    }
}

impl TransferProvider for OnSwitch {
    /// `GET /wallet/{wallet_id}/balance`: the `breakdown` per asset id.
    async fn balance(&self, wallet: &str) -> Result<Vec<(String, String)>, ProviderError> {
        if !wallet_id_ok(wallet) {
            return Err(not_sent_invalid());
        }
        let response = self
            .http
            .get(&format!("/wallet/{wallet}/balance"), &[])
            .await?;
        let Payload::Present(record) = parse::<BalanceRecord>(&response)? else {
            return Err(invalid(&response));
        };
        let mut seen = std::collections::HashSet::new();
        let mut entries = Vec::with_capacity(record.breakdown.len());
        for entry in record.breakdown {
            if !graphic(&entry.id, 64) || !seen.insert(entry.id.clone()) {
                return Err(invalid(&response));
            }
            entries.push((
                entry.id,
                exact_amount(&entry.balance).ok_or_else(|| invalid(&response))?,
            ));
        }
        Ok(entries)
    }

    /// `POST /wallet/transfer` with `wallet_id`, `asset`, `recipient` and the
    /// exact decimal `amount`. Sent once; an unclear failure is uncertain.
    async fn transfer(
        &self,
        wallet: &str,
        asset_code: &str,
        recipient: &str,
        amount: &str,
    ) -> Result<Evidenced<ProviderTransfer>, ProviderError> {
        let safe_code = !asset_code.is_empty()
            && asset_code.len() <= 64
            && asset_code
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b':');
        let safe_recipient = !recipient.is_empty()
            && recipient.len() <= 128
            && recipient.bytes().all(|b| b.is_ascii_alphanumeric());
        let safe_amount = !amount.is_empty()
            && amount.len() <= 48
            && amount.bytes().all(|b| b.is_ascii_digit() || b == b'.')
            && amount.bytes().filter(|b| *b == b'.').count() <= 1
            && !amount.starts_with('.')
            && !amount.ends_with('.');
        if !wallet_id_ok(wallet) || !safe_code || !safe_recipient || !safe_amount {
            return Err(not_sent_invalid());
        }
        // Every value is checked to need no JSON escaping; the amount is a
        // JSON number written exactly as DEYPAY computed it.
        let body = format!(
            r#"{{"wallet_id":"{wallet}","asset":"{asset_code}","recipient":"{recipient}","amount":{amount}}}"#
        );
        let response = self
            .http
            .send_text(
                reqwest::Method::POST,
                "/wallet/transfer",
                &[],
                Some(body),
                RequestKind::StateChanging,
            )
            .await?;
        if let Some(failure) = response.failure(RequestKind::StateChanging) {
            return Err(failure);
        }
        let envelope: Envelope<WalletTransferRecord> = serde_json::from_slice(&response.body)
            .map_err(|_| {
                ProviderError::new(ProviderErrorKind::InvalidResponse, Delivery::Uncertain)
            })?;
        if !envelope.success {
            // A 2xx answer that says it failed proves nothing about the funds.
            return Err(
                ProviderError::new(ProviderErrorKind::Rejected, Delivery::Uncertain)
                    .with_status(response.status.as_u16()),
            );
        }
        let Some(Some(record)) = envelope.data else {
            return Err(ProviderError::new(
                ProviderErrorKind::InvalidResponse,
                Delivery::Uncertain,
            ));
        };
        Ok(Evidenced {
            value: record.into_transfer().ok_or_else(|| invalid(&response))?,
            sha256: response.sha256,
        })
    }

    /// `GET /wallet/{wallet_id}/transaction/{reference}`. `data: null` is
    /// reported as unknown to the provider (weak evidence only).
    async fn lookup(
        &self,
        wallet: &str,
        reference: &str,
    ) -> Result<Evidenced<Option<ProviderTransfer>>, ProviderError> {
        if !wallet_id_ok(wallet) || Uuid::try_parse(reference).is_err() {
            return Err(not_sent_invalid());
        }
        let response = self
            .http
            .get(&format!("/wallet/{wallet}/transaction/{reference}"), &[])
            .await?;
        let value = match parse::<WalletTransferRecord>(&response)? {
            Payload::Present(record) => {
                Some(record.into_transfer().ok_or_else(|| invalid(&response))?)
            }
            Payload::Null => None,
            Payload::Missing => return Err(invalid(&response)),
        };
        Ok(Evidenced {
            value,
            sha256: response.sha256,
        })
    }

    /// `GET /wallet/{wallet_id}/transactions?page=&limit=100`: one page; more
    /// pages may exist when it is full (the endpoint returns no totals).
    async fn history(
        &self,
        wallet: &str,
        page: u32,
    ) -> Result<Evidenced<(Vec<ProviderTransfer>, bool)>, ProviderError> {
        if !wallet_id_ok(wallet) || page == 0 {
            return Err(not_sent_invalid());
        }
        let page_text = page.to_string();
        let response = self
            .http
            .get(
                &format!("/wallet/{wallet}/transactions"),
                &[("page", page_text.as_str()), ("limit", "100")],
            )
            .await?;
        let Payload::Present(records) = parse::<Vec<WalletTransferRecord>>(&response)? else {
            return Err(invalid(&response));
        };
        if records.len() > 100
            || records
                .iter()
                .any(|r| r.status.is_none() || r.kind.is_none())
        {
            return Err(invalid(&response));
        }
        let more = records.len() == 100;
        Ok(Evidenced {
            value: (
                records
                    .into_iter()
                    .map(WalletTransferRecord::into_transfer)
                    .collect::<Option<Vec<_>>>()
                    .ok_or_else(|| invalid(&response))?,
                more,
            ),
            sha256: response.sha256,
        })
    }

    /// `POST /wallet/fee` (`wallet_id`, `amount`, `asset`): the network fee
    /// estimate in USD.
    async fn fee_estimate(
        &self,
        wallet: &str,
        asset_code: &str,
        amount: &str,
    ) -> Result<Evidenced<String>, ProviderError> {
        let safe = wallet_id_ok(wallet)
            && !asset_code.is_empty()
            && asset_code.len() <= 64
            && asset_code
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b':')
            && !amount.is_empty()
            && amount.len() <= 48
            && amount.bytes().all(|b| b.is_ascii_digit() || b == b'.');
        if !safe {
            return Err(not_sent_invalid());
        }
        let body =
            format!(r#"{{"wallet_id":"{wallet}","amount":{amount},"asset":"{asset_code}"}}"#);
        // An estimate changes nothing at the provider.
        let response = self
            .http
            .send_text(
                reqwest::Method::POST,
                "/wallet/fee",
                &[],
                Some(body),
                RequestKind::Read,
            )
            .await?;
        let Payload::Present(record) = parse::<FeeRecord>(&response)? else {
            return Err(invalid(&response));
        };
        let fee = decimal_text(&record.estimated_fee).ok_or_else(|| invalid(&response))?;
        Ok(Evidenced {
            value: fee,
            sha256: response.sha256,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::onswitch::http::tests::{answer, serve_once};

    fn key() -> ServiceKey {
        ServiceKey::new(String::from("test-service-key")).unwrap()
    }

    fn config(
        values: &[(&str, &str)],
        deployment: Environment,
    ) -> Result<Option<OnSwitchConfig>, &'static str> {
        OnSwitchConfig::read(deployment, |name| {
            values
                .iter()
                .find(|(key, _)| *key == name)
                .map(|(_, value)| value.to_string())
        })
    }

    #[test]
    fn the_payment_callback_is_optional_and_strictly_validated() {
        let live = |callback: &'static str| {
            config(
                &[
                    ("ONSWITCH_ENABLED", "true"),
                    ("ONSWITCH_ENVIRONMENT", "production"),
                    ("ONSWITCH_SERVICE_KEY", "sk_live_value"),
                    ("ONSWITCH_PAYMENT_CALLBACK_URL", callback),
                ],
                Environment::Production,
            )
        };
        assert!(!live("").unwrap().unwrap().has_payment_callback());
        assert!(
            live("https://deypay.app/api/v1/webhooks/onswitch")
                .unwrap()
                .unwrap()
                .has_payment_callback()
        );
        for bad in [
            "http://deypay.app/api/v1/webhooks/onswitch",
            "https://localhost/api/v1/webhooks/onswitch",
            "https://user:pass@deypay.app/hook",
            "https://deypay.app/hook?token=1",
            "https://deypay.app/hook#x",
            "ftp://deypay.app/hook",
            "not a url",
        ] {
            assert_eq!(
                live(bad).err(),
                Some("Invalid ONSWITCH_PAYMENT_CALLBACK_URL"),
                "{bad}"
            );
        }
        // Plain HTTP only to this machine, and never in production.
        assert!(payment_callback("http://localhost:8080/hook", Environment::Local).is_ok());
        assert!(payment_callback("http://example.com/hook", Environment::Local).is_err());
        assert!(payment_callback("http://localhost:8080/hook", Environment::Production).is_err());
    }

    #[test]
    fn configuration_is_explicit_and_bound_to_the_deployment() {
        assert!(config(&[], Environment::Production).unwrap().is_none());
        assert!(
            config(&[("ONSWITCH_ENABLED", "false")], Environment::Local)
                .unwrap()
                .is_none()
        );
        assert_eq!(
            config(&[("ONSWITCH_ENABLED", "yes")], Environment::Local).err(),
            Some("Invalid ONSWITCH_ENABLED")
        );
        let sandbox = [
            ("ONSWITCH_ENABLED", "true"),
            ("ONSWITCH_ENVIRONMENT", "sandbox"),
            ("ONSWITCH_SERVICE_KEY", "sk_test_value"),
        ];
        let live = [
            ("ONSWITCH_ENABLED", "true"),
            ("ONSWITCH_ENVIRONMENT", "production"),
            ("ONSWITCH_SERVICE_KEY", "sk_live_value"),
        ];
        let loaded = config(&sandbox, Environment::Staging).unwrap().unwrap();
        assert_eq!(loaded.environment(), ProviderEnvironment::Sandbox);
        // The key is never shown.
        let shown = format!("{loaded:?}");
        assert!(!shown.contains("sk_test_value"), "{shown}");
        // A sandbox key never serves production, nor a live key anything else.
        for (values, deployment) in [
            (&sandbox, Environment::Production),
            (&live, Environment::Test),
            (&live, Environment::Staging),
        ] {
            assert_eq!(
                config(values, deployment).err(),
                Some("ONSWITCH_ENVIRONMENT does not match APP_ENV")
            );
        }
        assert!(config(&live, Environment::Production).unwrap().is_some());
        for (values, error) in [
            (
                &[
                    ("ONSWITCH_ENABLED", "true"),
                    ("ONSWITCH_ENVIRONMENT", "sandbox"),
                ][..],
                "Missing ONSWITCH_SERVICE_KEY",
            ),
            (
                &[
                    ("ONSWITCH_ENABLED", "true"),
                    ("ONSWITCH_ENVIRONMENT", "live"),
                ][..],
                "ONSWITCH_ENVIRONMENT must be sandbox or production",
            ),
            (
                &[
                    ("ONSWITCH_ENABLED", "true"),
                    ("ONSWITCH_ENVIRONMENT", "sandbox"),
                    ("ONSWITCH_SERVICE_KEY", "has space"),
                ][..],
                "Invalid ONSWITCH_SERVICE_KEY",
            ),
            (
                &[
                    ("ONSWITCH_ENABLED", "true"),
                    ("ONSWITCH_ENVIRONMENT", "sandbox"),
                    ("ONSWITCH_SERVICE_KEY", "sk_test_value"),
                    ("ONSWITCH_TIMEOUT_SECONDS", "600"),
                ][..],
                "Invalid ONSWITCH_TIMEOUT_SECONDS",
            ),
        ] {
            assert_eq!(config(values, Environment::Local).err(), Some(error));
        }
    }

    struct Headers(Vec<(&'static str, String)>);

    impl HeaderSource for Headers {
        fn header(&self, name: &str) -> Option<&str> {
            self.0
                .iter()
                .find(|(header, _)| *header == name)
                .map(|(_, value)| value.as_str())
        }
    }

    fn signed(body: &[u8]) -> Headers {
        Headers(vec![(SIGNATURE_HEADER, webhook_signature(&key(), body))])
    }

    const PAYMENT: &str = r#"{"success":true,"message":"Payment updated","timestamp":"2026-04-18T14:22:08.631Z","data":{"status":"COMPLETED","type":"OFFRAMP","reference":"064B519B-5087-D200-0000-00000000000E","beneficiary":{"holder_type":"INDIVIDUAL","holder_name":"Ada Customer","account_number":"0123456789","bank_code":"058"},"rate":1500.5,"source":{"amount":10,"amount_usd":10,"currency":"USDT","network":"BSC"},"destination":{"amount":15005,"currency":"NGN","network":"FIAT"},"deposit":{"amount":10,"address":"0xabc","asset":"bsc:usdt","note":["Send only USDT"]},"meta":{"hash":"0xdef","session_id":"S1","explorer_url":"https://bscscan.com/tx/0xdef"},"created_at":"2026-04-18T14:20:00.000Z","updated_at":"2026-04-18T14:22:08.000Z"}}"#;

    const WALLET: &str = r#"{"address":"0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f","wallet":"65f1c2a9b8e7d6c5b4a39281","token":"0x833589fcd6edb6e08f4c7c32d4f71b54bda02913","decimals":6,"type":"receive","sender":"0x1111111111111111111111111111111111111111","receiver":"0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f","hash":"0xabc123","amount":100000000,"asset":"base:usdc"}"#;

    #[test]
    fn webhooks_are_authenticated_over_the_raw_body_and_minimized() {
        let webhooks = OnSwitchWebhooks { key: key() };
        let body = PAYMENT.as_bytes();
        let event = webhooks.authenticate(&signed(body), body).unwrap();
        assert_eq!(event.event_type, WebhookEventType::PaymentStatus);
        assert_eq!(
            event.identity,
            "payment:064b519b-5087-d200-0000-00000000000e:COMPLETED:2026-04-18T14:22:08.000Z"
        );
        assert_eq!(event.observation, Some(Observation::Succeeded));
        assert_eq!(
            event.operation_reference.as_deref(),
            Some("064b519b-5087-d200-0000-00000000000e")
        );
        assert_eq!(event.payload_sha256, <[u8; 32]>::from(Sha256::digest(body)));
        // Personal data and free text never reach the inbox.
        let kept = event.data.to_string();
        assert!(
            !kept.contains("Ada") && !kept.contains("0123456789") && !kept.contains("Send only"),
            "{kept}"
        );
        assert_eq!(event.data["meta"]["hash"], "0xdef");
        assert_eq!(event.data["destination"]["currency"], "NGN");

        // An upper-case digest is the same signature.
        let upper = Headers(vec![(
            SIGNATURE_HEADER,
            webhook_signature(&key(), body).to_uppercase(),
        )]);
        assert!(webhooks.authenticate(&upper, body).is_ok());
        // Missing, malformed, forged and tampered deliveries are refused.
        let other = ServiceKey::new(String::from("another-key")).unwrap();
        let tampered = PAYMENT.replace("COMPLETED", "FAILED");
        for (headers, payload, rejection) in [
            (Headers(vec![]), body, WebhookRejection::MissingSignature),
            (
                Headers(vec![(SIGNATURE_HEADER, String::from("abc"))]),
                body,
                WebhookRejection::MalformedSignature,
            ),
            (
                Headers(vec![(SIGNATURE_HEADER, "zz".repeat(32))]),
                body,
                WebhookRejection::MalformedSignature,
            ),
            (
                Headers(vec![(SIGNATURE_HEADER, webhook_signature(&other, body))]),
                body,
                WebhookRejection::InvalidSignature,
            ),
            (
                signed(body),
                tampered.as_bytes(),
                WebhookRejection::InvalidSignature,
            ),
        ] {
            assert_eq!(
                webhooks.authenticate(&headers, payload).err(),
                Some(rejection)
            );
        }
    }

    #[test]
    fn wallet_movements_and_unknown_shapes_get_stable_identities() {
        let webhooks = OnSwitchWebhooks { key: key() };
        let wallet = webhooks
            .authenticate(&signed(WALLET.as_bytes()), WALLET.as_bytes())
            .unwrap();
        assert_eq!(wallet.event_type, WebhookEventType::WalletReceive);
        assert_eq!(
            wallet.identity,
            "wallet:65f1c2a9b8e7d6c5b4a39281:receive:0xabc123:base:usdc:100000000"
        );
        assert_eq!(
            (wallet.observation, wallet.operation_reference),
            (None, None)
        );
        assert_eq!(wallet.data["amount"], 100_000_000);
        assert_eq!(wallet.provider_status.as_deref(), Some("receive"));
        // IMP-P9-002: the canonical transfer for the deposit pipeline.
        assert_eq!(
            wallet.data["transfer"],
            serde_json::json!({
                "network": "base",
                "token": "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913",
                "recipient": "0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f",
                "tx_hash": "0xabc123",
                "amount": "100000000",
                "decimals": 6,
                "external_wallet": "65f1c2a9b8e7d6c5b4a39281",
            })
        );
        // An outgoing movement, or a receive whose receiver is not the wallet's
        // address, carries no transfer and is kept for review.
        for body in [
            WALLET.replace(r#""type":"receive""#, r#""type":"send""#),
            WALLET.replace(
                r#""receiver":"0x5c4c0b5e2d3f6a1b8e9d7c6b5a4f3e2d1c0b9a8f""#,
                r#""receiver":"0x2222222222222222222222222222222222222222""#,
            ),
            WALLET.replace(r#""decimals":6"#, r#""decimals":"6""#),
            WALLET.replace(r#""asset":"base:usdc""#, r#""asset":"usdc""#),
            WALLET.replace(
                r#","token":"0x833589fcd6edb6e08f4c7c32d4f71b54bda02913""#,
                "",
            ),
        ] {
            let event = webhooks
                .authenticate(&signed(body.as_bytes()), body.as_bytes())
                .unwrap();
            assert!(event.data.get("transfer").is_none(), "{body}");
        }

        let bodies: [&[u8]; 4] = [
            b"not json",
            br#"{"event":"something.new"}"#,
            br#"{"data":{"reference":"not-a-uuid","status":"COMPLETED"}}"#,
            br#"{"wallet":"w:1","type":"receive","hash":"0x1","amount":1,"asset":"base:usdc"}"#,
        ];
        for body in bodies {
            let event = webhooks.authenticate(&signed(body), body).unwrap();
            assert_eq!(event.event_type, WebhookEventType::Unrecognized);
            assert_eq!(
                event.identity,
                format!("payload:{}", hex::encode(Sha256::digest(body)))
            );
            assert!(event.data["reason"].as_str().is_some());
            assert!(event.data.get("amount").is_none());
        }
        // Only a sanitized reason and field names are kept, never values.
        let event = webhooks
            .authenticate(
                &signed(br#"{"event":"x","email":"a@b.c"}"#),
                br#"{"event":"x","email":"a@b.c"}"#,
            )
            .unwrap();
        assert_eq!(
            event.data,
            serde_json::json!({"reason": "UNKNOWN_SHAPE", "fields": ["email", "event"]})
        );
    }

    /// The production body that was recorded as UNRECOGNIZED: a Solana USDC
    /// receive with the amount in token units.
    const SOLANA_RECEIVE: &str = r#"{"address":"9xQeWvG816bUx9EPjHmaT23yvVM2ZWbrrpZb9PusVFin","wallet":"6a1f00c2b8e7d6c5b4a39281","token":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v","blockchain":"SOLANA","asset":"solana:usdc","decimals":6,"type":"receive","sender":"7dHbWXmci3dT8UFYWYZweBLXgycu7Y3iL6trKn1Y7ARj","receiver":"9xQeWvG816bUx9EPjHmaT23yvVM2ZWbrrpZb9PusVFin","hash":"5VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW","amount":1.010247}"#;

    #[test]
    fn decimal_wallet_amounts_convert_exactly_to_base_units() {
        let webhooks = OnSwitchWebhooks { key: key() };
        let event = webhooks
            .authenticate(
                &signed(SOLANA_RECEIVE.as_bytes()),
                SOLANA_RECEIVE.as_bytes(),
            )
            .unwrap();
        assert_eq!(event.event_type, WebhookEventType::WalletReceive);
        assert!(
            event.identity.ends_with(":solana:usdc:1010247"),
            "{}",
            event.identity
        );
        assert_eq!(event.data["amount"], "1.010247");
        assert_eq!(event.data["amount_base_units"], "1010247");
        assert_eq!(event.data["transfer"]["amount"], "1010247");
        assert_eq!(event.data["transfer"]["decimals"], 6);
        assert_eq!(event.data["transfer"]["network"], "solana");
        assert!(event.data.get("amount_issue").is_none());

        // The same transfer in base units has the same identity, so a
        // redelivery in the other notation is a duplicate.
        let base = SOLANA_RECEIVE.replace(r#""amount":1.010247"#, r#""amount":1010247"#);
        let same = webhooks
            .authenticate(&signed(base.as_bytes()), base.as_bytes())
            .unwrap();
        assert_eq!(same.identity, event.identity);
        assert_eq!(same.data["transfer"], event.data["transfer"]);

        let read = |raw: &str, decimals: Option<u64>| wallet_amount(raw, decimals);
        let converted = |base: &str, exact: &str| {
            Ok(WalletAmount::Converted {
                base: base.to_owned(),
                exact: exact.to_owned(),
            })
        };
        assert_eq!(read("1.010247", Some(6)), converted("1010247", "1.010247"));
        assert_eq!(
            read(r#""1.010247""#, Some(6)),
            converted("1010247", "1.010247")
        );
        assert_eq!(read("1.0102470", Some(6)), converted("1010247", "1.010247"));
        assert_eq!(read("1.5e-6", Some(7)), converted("15", "0.0000015"));
        assert_eq!(
            read("1E-7", Some(18)),
            converted("100000000000", "0.0000001")
        );
        assert_eq!(read("0.000001", Some(6)), converted("1", "0.000001"));
        assert_eq!(read("12.5e-1", Some(6)), converted("1250000", "1.25"));
        assert_eq!(
            read("100000000", Some(6)),
            Ok(WalletAmount::Base("100000000".into()))
        );
        assert_eq!(read(r#""007""#, None), Ok(WalletAmount::Base("7".into())));
        // Never rounded, never guessed.
        assert_eq!(
            read("1.0102471", Some(6)),
            Err(AmountIssue::PrecisionExceeded)
        );
        assert_eq!(
            read("1.0102470000000001", Some(6)),
            Err(AmountIssue::PrecisionExceeded)
        );
        assert_eq!(read("1.5", None), Err(AmountIssue::DecimalsMissing));
        assert_eq!(read("100.0", Some(6)), Err(AmountIssue::Ambiguous));
        assert_eq!(read("1e8", Some(6)), Err(AmountIssue::Ambiguous));
        assert_eq!(read("12.5e1", Some(6)), Err(AmountIssue::Ambiguous));
        for malformed in [
            "-1.5", "1.", ".5", "1e", "1e1000", "true", "null", r#""1,5""#, r#"" 1""#, "{}",
        ] {
            assert_eq!(
                read(malformed, Some(6)),
                Err(AmountIssue::Malformed),
                "{malformed}"
            );
        }
        assert_eq!(read(&"9".repeat(79), Some(6)), Err(AmountIssue::TooLarge));
    }

    #[test]
    fn unreadable_amounts_keep_the_event_and_ask_the_chain() {
        let webhooks = OnSwitchWebhooks { key: key() };
        for (amount, issue) in [
            (r#""amount":1.0102471"#, "AMOUNT_PRECISION_EXCEEDED"),
            (r#""amount":1e2"#, "AMOUNT_AMBIGUOUS"),
            (r#""amount":"lots""#, "AMOUNT_MALFORMED"),
            (r#""amount":-1"#, "AMOUNT_MALFORMED"),
        ] {
            let body = SOLANA_RECEIVE.replace(r#""amount":1.010247"#, amount);
            let event = webhooks
                .authenticate(&signed(body.as_bytes()), body.as_bytes())
                .unwrap();
            assert_eq!(event.event_type, WebhookEventType::WalletReceive, "{body}");
            assert_eq!(event.data["amount_issue"], issue);
            assert!(event.data.get("transfer").is_none());
            assert!(event.data.get("amount_base_units").is_none());
            assert_eq!(
                event.data["recovery"],
                serde_json::json!({
                    "network": "solana",
                    "tx_hash": "5VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW",
                    "recipient": "9xQeWvG816bUx9EPjHmaT23yvVM2ZWbrrpZb9PusVFin",
                })
            );
            // Redelivering the same body is the same event.
            let again = webhooks
                .authenticate(&signed(body.as_bytes()), body.as_bytes())
                .unwrap();
            assert_eq!(again.identity, event.identity);
        }
        // A missing amount too; a decimal without decimals cannot convert.
        let body = SOLANA_RECEIVE.replace(r#","amount":1.010247"#, "");
        let event = webhooks
            .authenticate(&signed(body.as_bytes()), body.as_bytes())
            .unwrap();
        assert_eq!(event.data["amount_issue"], "AMOUNT_MISSING");
        assert!(event.data.get("recovery").is_some());
        let body = SOLANA_RECEIVE.replace(r#""decimals":6,"#, "");
        let event = webhooks
            .authenticate(&signed(body.as_bytes()), body.as_bytes())
            .unwrap();
        assert_eq!(event.data["amount_issue"], "AMOUNT_DECIMALS_MISSING");
        // An outgoing movement never asks for deposit recovery.
        let body = SOLANA_RECEIVE
            .replace(r#""type":"receive""#, r#""type":"send""#)
            .replace(r#""amount":1.010247"#, r#""amount":1.0102471"#);
        let event = webhooks
            .authenticate(&signed(body.as_bytes()), body.as_bytes())
            .unwrap();
        assert_eq!(event.event_type, WebhookEventType::WalletSend);
        assert!(event.data.get("recovery").is_none());
    }

    #[tokio::test]
    async fn wallet_execution_uses_the_service_key_and_preserves_each_network_and_decimal() {
        let response = answer(
            "200 OK",
            r#"{"success":true,"data":{
            "reference":"12345678-1234-1234-1234-123456789abc","type":"transfer","status":"processing",
            "input":{"amount":10,"assets":[{"id":"polygon:usdc","amount":10.000000000000000001}]},
            "output":{"amount":10,"assets":[{"id":"solana:usdt","amount":10}]},
            "fee":{"amount":0.05,"assets":[{"id":"polygon:usdc","amount":0.05}]}}}"#,
        );
        let (origin, server) = serve_once(Some(response));
        let client = OnSwitch::on_loopback(origin, &key());
        let transfer = client
            .transfer(
                "68d4f2a91eb37c15b8e3a4f7",
                "solana:usdt",
                "586Z7H2vpX9qNhN2T4e9Utugie3ogjbxzGaMtM3E6HR5",
                "10",
            )
            .await
            .unwrap()
            .value;
        assert_eq!(
            transfer.input,
            vec![("polygon:usdc".into(), "10.000000000000000001".into())]
        );
        assert_eq!(transfer.output, vec![("solana:usdt".into(), "10".into())]);
        assert_eq!(transfer.fee, vec![("polygon:usdc".into(), "0.05".into())]);
        assert_eq!(transfer.fee_total.as_deref(), Some("0.05"));
        let request = server.join().unwrap();
        assert!(
            request.contains("POST /wallet/transfer")
                && request
                    .to_ascii_lowercase()
                    .contains("x-service-key: test-service-key")
        );
        assert!(!request.contains("private_key") && !request.contains("signature"));
    }

    #[test]
    fn payment_statuses_settle_only_when_final() {
        for (status, observation) in [
            ("AWAITING_DEPOSIT", Observation::InProgress),
            ("PROCESSING", Observation::InProgress),
            ("SCHEDULED", Observation::InProgress),
            ("COMPLETED", Observation::Succeeded),
            ("FAILED", Observation::Failed),
            ("REVERSED", Observation::Reversed),
            ("BLOCKED", Observation::Indeterminate),
            ("SOMETHING_NEW", Observation::Indeterminate),
        ] {
            assert_eq!(payment_observation(status), observation, "{status}");
        }
        assert_eq!(status_label("completed"), None);
        assert_eq!(status_label("COMPLETED"), Some(String::from("COMPLETED")));
    }

    const REFERENCE: Uuid = Uuid::from_u128(0x064b519b_5087_d200_0000_00000000000e);

    async fn lookup(answer: String) -> (Result<StatusReport, ProviderError>, String) {
        let (origin, server) = serve_once(Some(answer));
        let result = OnSwitch::on_loopback(origin, &key())
            .payment_status(REFERENCE)
            .await;
        (result, server.join().unwrap())
    }

    fn payment(status: &str, reference: &str) -> String {
        format!(
            r#"{{"success":true,"status":200,"message":"ok","timestamp":"2026-04-18T14:22:08.631Z","data":{{"status":"{status}","type":"OFFRAMP","reference":"{reference}"}}}}"#
        )
    }

    #[tokio::test]
    async fn payment_status_lookups_follow_the_documented_contract() {
        let (result, request) = lookup(answer(
            "200 OK",
            &payment("COMPLETED", &REFERENCE.to_string()),
        ))
        .await;
        assert!(
            request.starts_with(&format!(
                "GET /payment/status?reference={REFERENCE} HTTP/1.1"
            )),
            "{request}"
        );
        let lowercase = request.to_ascii_lowercase();
        assert!(lowercase.contains("x-service-key: test-service-key"));
        assert!(lowercase.contains("accept: application/json"));
        let report = result.unwrap();
        assert_eq!(
            (
                report.observation,
                report.provider_status.as_deref(),
                report.external_reference
            ),
            (
                Observation::Succeeded,
                Some("COMPLETED"),
                Some(REFERENCE.to_string())
            )
        );

        let (result, _) = lookup(answer(
            "200 OK",
            r#"{"success":true,"status":200,"message":"ok","timestamp":"2026-04-18T14:22:08.631Z","data":null}"#,
        ))
        .await;
        assert_eq!(result.unwrap().observation, Observation::NotFound);

        let foreign = Uuid::from_u128(7).to_string();
        for (canned, kind) in [
            (
                answer("200 OK", &payment("COMPLETED", &foreign)),
                ProviderErrorKind::InvalidResponse,
            ),
            (
                answer("200 OK", "not json"),
                ProviderErrorKind::InvalidResponse,
            ),
            // Without `data` the answer is not the contract: never NOT_FOUND.
            (
                answer(
                    "200 OK",
                    r#"{"success":true,"status":200,"message":"ok","timestamp":"2026-04-18T14:22:08.631Z"}"#,
                ),
                ProviderErrorKind::InvalidResponse,
            ),
            (
                answer(
                    "200 OK",
                    r#"{"success":true,"status":200,"message":"ok","timestamp":"2026-04-18T14:22:08.631Z","data":"COMPLETED"}"#,
                ),
                ProviderErrorKind::InvalidResponse,
            ),
            (
                answer(
                    "200 OK",
                    r#"{"success":false,"message":"nope","timestamp":"2026-04-18T14:22:08.631Z","data":null}"#,
                ),
                ProviderErrorKind::Rejected,
            ),
            (
                answer(
                    "400 Bad Request",
                    r#"{"success":false,"message":"reference is invalid","timestamp":"2026-04-18T14:22:08.631Z","data":null}"#,
                ),
                ProviderErrorKind::InvalidRequest,
            ),
            (
                answer("401 Unauthorized", "{}"),
                ProviderErrorKind::Authentication,
            ),
            (
                answer("503 Service Unavailable", "{}"),
                ProviderErrorKind::Unavailable,
            ),
        ] {
            let (result, _) = lookup(canned).await;
            let error = result.unwrap_err();
            assert_eq!((error.kind, error.delivery), (kind, Delivery::Answered));
        }
    }

    #[test]
    fn the_envelope_keeps_a_missing_data_field_apart_from_null() {
        let decode = |body: &str| {
            let response = ProviderResponse {
                status: reqwest::StatusCode::OK,
                body: body.as_bytes().to_vec(),
                sha256: [0; 32],
                retry_after_seconds: None,
            };
            parse::<PaymentRecord>(&response).map(|payload| match payload {
                Payload::Missing => "missing",
                Payload::Null => "null",
                Payload::Present(_) => "present",
            })
        };
        assert_eq!(decode(r#"{"success":true,"message":"ok"}"#), Ok("missing"));
        assert_eq!(decode(r#"{"success":true,"data":null}"#), Ok("null"));
        assert_eq!(
            decode(r#"{"success":true,"data":{"reference":"r","status":"COMPLETED"}}"#),
            Ok("present")
        );
        // A `data` value that is not the documented object is malformed.
        for body in [
            r#"{"success":true,"data":"COMPLETED"}"#,
            r#"{"success":true,"data":{"status":"COMPLETED"}}"#,
            r#"{"data":null}"#,
        ] {
            assert_eq!(
                decode(body).map_err(|error| error.kind),
                Err(ProviderErrorKind::InvalidResponse),
                "{body}"
            );
        }
    }

    #[tokio::test]
    async fn the_asset_catalogue_requires_its_documented_data() {
        for body in [
            r#"{"success":true,"status":200,"message":"ok","timestamp":"2026-04-18T14:22:08.631Z"}"#,
            r#"{"success":true,"status":200,"message":"ok","timestamp":"2026-04-18T14:22:08.631Z","data":null}"#,
        ] {
            let (origin, server) = serve_once(Some(answer("200 OK", body)));
            let error = OnSwitch::on_loopback(origin, &key())
                .supported_assets()
                .await
                .unwrap_err();
            server.join().unwrap();
            assert_eq!(
                (error.kind, error.delivery),
                (ProviderErrorKind::InvalidResponse, Delivery::Answered),
                "{body}"
            );
        }
    }

    #[tokio::test]
    async fn cloned_readers_honor_the_same_provider_deadline() {
        let reply = answer("429 Slow", "{}").replacen("\r\n", "\r\nRetry-After: 900\r\n", 1);
        let (origin, server) = serve_once(Some(reply));
        let reader = OnSwitch::on_loopback(origin, &key());
        let other = reader.clone();
        assert!(reader.assets().await.is_err());
        server.join().unwrap();
        assert!(other.read_pause().is_some());
        let Err(error) = other.history("aaaaaaaaaaaaaaaaaaaaaaaa", 1).await else {
            panic!("paused read reached provider");
        };
        assert_eq!(error.kind, ProviderErrorKind::RateLimited);
        assert_eq!(error.delivery, Delivery::NotSent);
        assert!(error.retry_after_seconds.unwrap() > 890);
    }

    #[tokio::test]
    async fn history_distinguishes_empty_invalid_and_restricted_answers() {
        let wallet = "aaaaaaaaaaaaaaaaaaaaaaaa";
        let restricted = r#"{"success":false,"message":"API access is unavailable on the Free plan","data":null}"#;
        for (status, body, expected) in [
            ("400 Bad Request", restricted, "PROVIDER_SUBSCRIPTION"),
            ("400 Bad Request", "{}", "PROVIDER_INVALID_REQUEST"),
            ("503 Unavailable", "{}", "PROVIDER_UNAVAILABLE"),
            ("429 Slow", "{}", "PROVIDER_RATE_LIMITED"),
            (
                "200 OK",
                r#"{"success":true,"data":null}"#,
                "PROVIDER_INVALID_RESPONSE",
            ),
            (
                "200 OK",
                r#"{"success":true,"data":[{}]}"#,
                "PROVIDER_INVALID_RESPONSE",
            ),
            ("200 OK", r#"{"success":true,"data":[]}"#, "EMPTY"),
        ] {
            let reply = answer(status, body).replacen("\r\n", "\r\nRetry-After: 90\r\n", 1);
            let (origin, server) = serve_once(Some(reply));
            let result = OnSwitch::on_loopback(origin, &key())
                .history(wallet, 1)
                .await;
            server.join().unwrap();
            match result {
                Ok(page) => {
                    assert_eq!(expected, "EMPTY");
                    assert!(page.value.0.is_empty() && !page.value.1);
                }
                Err(error) => {
                    assert_eq!(error.code(), expected);
                    if status.starts_with("429") {
                        assert_eq!(error.retry_after_seconds, Some(90));
                    }
                }
            }
        }
    }

    #[tokio::test]
    async fn lookups_are_asset_discovery_and_payment_references_only() {
        let body = r#"{"success":true,"status":200,"message":"Assets fetched successfully","timestamp":"2026-04-18T14:22:08.631Z","data":[{"id":"solana:usdc","name":"USD Coin","code":"USDC","decimals":6,"address":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v","blockchain":{"id":10000,"name":"Solana"},"offramp_supported":true,"onramp_supported":false,"swap_supported":true,"wallet_supported":true}]}"#;
        let (origin, server) = serve_once(Some(answer("200 OK", body)));
        let assets = OnSwitch::on_loopback(origin, &key())
            .supported_assets()
            .await
            .unwrap();
        assert!(server.join().unwrap().starts_with("GET /asset HTTP/1.1"));
        assert_eq!(
            assets,
            vec![ProviderAsset {
                provider_asset_id: String::from("solana:usdc"),
                symbol: String::from("USDC"),
                decimals: 6,
                token_contract: String::from("EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v"),
                network_name: String::from("Solana"),
                chain_id: 10000,
                wallet_supported: Some(true),
                offramp_supported: Some(true),
                onramp_supported: Some(false),
            }]
        );

        // Only a UUID request reference can be looked up; nothing is sent otherwise.
        let unreachable = reqwest::Url::parse("http://127.0.0.1:9/").unwrap();
        let client = OnSwitch::on_loopback(unreachable, &key());
        let operation = OperationReferences {
            operation_id: Uuid::from_u128(1),
            provider_code: String::from(PROVIDER_CODE),
            account_scope: String::from("sandbox"),
            operation_type: String::from("WALLET_TRANSFER"),
            request_reference: None,
            external_reference: Some(String::from("0xhash")),
            correlation_id: Uuid::from_u128(2),
        };
        let error = client.lookup_status(&operation).await.unwrap_err();
        assert_eq!(
            (error.kind, error.delivery),
            (ProviderErrorKind::UnsupportedCapability, Delivery::NotSent)
        );
        assert_eq!(client.provider_code(), PROVIDER_CODE);
        assert_eq!(client.account_scope(), "sandbox");
    }
}

pub mod http;
pub mod payments;
