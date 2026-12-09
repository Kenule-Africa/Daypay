//! The OnSwitch wallet calls the custody signer makes itself, so that a
//! provider-issued private key is received, verified and sealed inside this
//! process and never crosses another (docs/engineering/CUSTODY.md §6).
//!
//! Built from the official documentation at <https://docs.onswitch.xyz/>
//! (read 2026-12-03): `POST /wallet/create` (`name`, `callback_url`; returns
//! `id`, an `address` map per chain and `private_key`, "only returned on
//! creation"), `GET /wallet/{wallet_id}`, `GET /wallets?name=` and
//! `POST /wallet/export`. None documents idempotency, so DEYPAY names each
//! wallet with its own durable reference and recovers a lost creation by that
//! name; a creation is never repeated blindly.
//!
//! Outbound only, HTTPS only, no redirects, bounded timeouts and response
//! sizes. The service key is sent as a sensitive header and never logged;
//! private keys are held in zeroizing buffers.

use crate::secret::SecretText;
use deypay_shared::config::Environment;
use reqwest::header::{HeaderMap, HeaderValue};
use reqwest::{Method, StatusCode, Url};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fmt;
use std::time::Duration;
use zeroize::Zeroizing;

const ORIGIN: &str = "https://api.onswitch.xyz";
const MAX_BODY: usize = 256 * 1024;

/// What a call established, without ever carrying key material.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ApiError {
    /// The request certainly did not reach the provider (no connection).
    NotSent,
    /// The provider definitively refused the request (a 4xx answer other than
    /// 408 and 429): nothing was created or changed.
    Refused(u16),
    /// The request may have reached the provider (timeout, 408, 429, 5xx,
    /// unreadable answer): its effect is unknown.
    Unknown,
    /// The answer did not have the documented shape.
    Invalid(&'static str),
}

impl fmt::Display for ApiError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotSent => formatter.write_str("the OnSwitch request was not sent"),
            Self::Refused(status) => write!(formatter, "OnSwitch refused the request ({status})"),
            Self::Unknown => formatter.write_str("the OnSwitch request outcome is unknown"),
            Self::Invalid(what) => write!(formatter, "OnSwitch answered with an invalid {what}"),
        }
    }
}

/// A provider wallet as OnSwitch reports it: its identifier and its address
/// per chain (upper-case chain names, as documented: `POLYGON`, `SOLANA`, ...).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderWallet {
    pub id: String,
    pub name: Option<String>,
    pub addresses: BTreeMap<String, String>,
}

/// A wallet just created or exported, with its private key.
pub struct WalletWithKey {
    pub wallet: ProviderWallet,
    pub private_key: SecretText,
}

impl fmt::Debug for WalletWithKey {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("WalletWithKey")
            .field("wallet", &self.wallet)
            .field("private_key", &"redacted")
            .finish()
    }
}

/// The signer's OnSwitch configuration: enabled only when
/// `ONSWITCH_ENABLED=true`, with `ONSWITCH_ENVIRONMENT` matching `APP_ENV`
/// exactly as for the provider worker, the service key and the HTTPS URL of
/// DEYPAY's webhook listener that new wallets report to.
pub struct WalletApiConfig {
    key: Zeroizing<String>,
    callback_url: Url,
    timeout: Duration,
}

impl fmt::Debug for WalletApiConfig {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("WalletApiConfig")
            .field("callback_url", &self.callback_url.as_str())
            .field("timeout", &self.timeout)
            .finish_non_exhaustive()
    }
}

impl WalletApiConfig {
    pub fn read(
        deployment: Environment,
        get: impl Fn(&str) -> Option<String>,
    ) -> Result<Option<Self>, &'static str> {
        match get("ONSWITCH_ENABLED").as_deref() {
            None | Some("false") => return Ok(None),
            Some("true") => {}
            Some(_) => return Err("Invalid ONSWITCH_ENABLED"),
        }
        // An owner-run live acceptance uses a production key from a separate,
        // isolated local deployment whose database is declared production.
        let live_acceptance = match get("ONSWITCH_LIVE_ACCEPTANCE").as_deref() {
            None | Some("false") => false,
            Some("true") if deployment == Environment::Local => true,
            Some("true") => {
                return Err("ONSWITCH_LIVE_ACCEPTANCE is only for an isolated local deployment");
            }
            Some(_) => return Err("Invalid ONSWITCH_LIVE_ACCEPTANCE"),
        };
        let expected = match deployment {
            Environment::Production => "production",
            Environment::Local if live_acceptance => "production",
            Environment::Local | Environment::Test | Environment::Staging => "sandbox",
        };
        if get("ONSWITCH_ENVIRONMENT").as_deref() != Some(expected) {
            return Err("ONSWITCH_ENVIRONMENT does not match APP_ENV");
        }
        let key =
            Zeroizing::new(get("ONSWITCH_SERVICE_KEY").ok_or("Missing ONSWITCH_SERVICE_KEY")?);
        if key.is_empty() || key.len() > 512 || !key.bytes().all(|byte| byte.is_ascii_graphic()) {
            return Err("Invalid ONSWITCH_SERVICE_KEY");
        }
        let callback_url = get("ONSWITCH_WALLET_CALLBACK_URL")
            .and_then(|text| Url::parse(&text).ok())
            .filter(|url| {
                url.scheme() == "https" && url.host_str().is_some() && url.password().is_none()
            })
            .ok_or("ONSWITCH_WALLET_CALLBACK_URL must be the HTTPS URL of the webhook listener")?;
        let timeout = match get("ONSWITCH_TIMEOUT_SECONDS") {
            None => Duration::from_secs(20),
            Some(text) => text
                .parse::<u64>()
                .ok()
                .filter(|seconds| (5..=60).contains(seconds))
                .map(Duration::from_secs)
                .ok_or("Invalid ONSWITCH_TIMEOUT_SECONDS")?,
        };
        Ok(Some(Self {
            key,
            callback_url,
            timeout,
        }))
    }
}

/// The OnSwitch wallet client.
pub struct WalletApi {
    client: reqwest::Client,
    origin: Url,
    callback_url: Url,
}

impl WalletApi {
    pub fn new(config: &WalletApiConfig) -> Result<Self, &'static str> {
        Self::build(
            Url::parse(ORIGIN).map_err(|_| "Invalid OnSwitch origin")?,
            config,
        )
    }

    /// TEST ONLY: the same client against a loopback provider simulator.
    #[cfg(any(test, feature = "test-key-protector"))]
    pub fn loopback(origin: Url, config: &WalletApiConfig) -> Result<Self, &'static str> {
        if !matches!(origin.host_str(), Some("127.0.0.1" | "localhost")) {
            return Err("loopback only");
        }
        Self::build(origin, config)
    }

    /// TEST ONLY: a configuration for the loopback simulator.
    #[cfg(any(test, feature = "test-key-protector"))]
    pub fn test_config(key: &str, callback: &str) -> WalletApiConfig {
        WalletApiConfig {
            key: Zeroizing::new(key.to_owned()),
            callback_url: Url::parse(callback).unwrap(),
            timeout: Duration::from_secs(5),
        }
    }

    fn build(origin: Url, config: &WalletApiConfig) -> Result<Self, &'static str> {
        let mut key = HeaderValue::from_str(config.key.as_str())
            .map_err(|_| "Invalid ONSWITCH_SERVICE_KEY")?;
        key.set_sensitive(true);
        let mut headers = HeaderMap::new();
        headers.insert("x-service-key", key);
        headers.insert(
            reqwest::header::ACCEPT,
            HeaderValue::from_static("application/json"),
        );
        let client = reqwest::Client::builder()
            .default_headers(headers)
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(5))
            .timeout(config.timeout)
            .https_only(origin.scheme() == "https")
            .build()
            .map_err(|_| "OnSwitch client could not be built")?;
        Ok(Self {
            client,
            origin,
            callback_url: config.callback_url.clone(),
        })
    }

    /// `POST /wallet/create`: a new wallet named `reference`, reporting to
    /// DEYPAY's webhook listener. Returns the wallet and its private key.
    pub async fn create(&self, reference: &str) -> Result<WalletWithKey, ApiError> {
        let body = serde_json::json!({
            "name": reference,
            "callback_url": self.callback_url.as_str(),
        });
        let data = self
            .call(Method::POST, "/wallet/create", Some(&body))
            .await?;
        let created: CreatedRecord =
            serde_json::from_slice(data.as_slice()).map_err(|_| ApiError::Invalid("wallet"))?;
        let wallet = created.wallet.into_wallet()?;
        Ok(WalletWithKey {
            wallet,
            private_key: SecretText::new(created.private_key.0)
                .ok_or(ApiError::Invalid("private key"))?,
        })
    }

    /// `GET /wallet/{wallet_id}`: the provider's current record of a wallet,
    /// with the SHA-256 digest of the exact answer as evidence.
    pub async fn wallet(&self, id: &str) -> Result<(ProviderWallet, [u8; 32]), ApiError> {
        if !valid_wallet_id(id) {
            return Err(ApiError::Invalid("wallet identifier"));
        }
        let data = self
            .call(Method::GET, &format!("/wallet/{id}"), None)
            .await?;
        let digest: [u8; 32] = Sha256::digest(data.as_slice()).into();
        let record: WalletRecord =
            serde_json::from_slice(data.as_slice()).map_err(|_| ApiError::Invalid("wallet"))?;
        Ok((record.into_wallet()?, digest))
    }

    /// `GET /wallets?name=`: every wallet carrying exactly this name (all
    /// pages, at most 5).
    pub async fn wallets_named(&self, name: &str) -> Result<Vec<ProviderWallet>, ApiError> {
        let mut found = Vec::new();
        for page in 1..=5u32 {
            let path = format!("/wallets?page={page}&limit=100");
            let mut url = self.url(&path)?;
            url.query_pairs_mut().append_pair("name", name);
            let data = self.send(Method::GET, url, None).await?;
            let listing: WalletPage = serde_json::from_slice(data.as_slice())
                .map_err(|_| ApiError::Invalid("wallet list"))?;
            for record in listing.data {
                let wallet = record.into_wallet()?;
                // The filter's matching rule is undocumented: keep exact names only.
                if wallet.name.as_deref() == Some(name) {
                    found.push(wallet);
                }
            }
            if page >= listing.pages {
                return Ok(found);
            }
        }
        Err(ApiError::Invalid("wallet list length"))
    }

    /// `POST /wallet/export`: the wallet's private key again (recovery of a
    /// creation whose answer was lost, or a network attached later).
    pub async fn export(&self, id: &str) -> Result<SecretText, ApiError> {
        if !valid_wallet_id(id) {
            return Err(ApiError::Invalid("wallet identifier"));
        }
        let body = serde_json::json!({ "wallet_id": id });
        let data = self
            .call(Method::POST, "/wallet/export", Some(&body))
            .await?;
        let exported: ExportRecord =
            serde_json::from_slice(data.as_slice()).map_err(|_| ApiError::Invalid("export"))?;
        SecretText::new(exported.private_key.0).ok_or(ApiError::Invalid("private key"))
    }

    fn url(&self, path: &str) -> Result<Url, ApiError> {
        self.origin
            .join(path)
            .map_err(|_| ApiError::Invalid("path"))
    }

    /// The `data` member of a successful answer, re-serialized.
    async fn call(
        &self,
        method: Method,
        path: &str,
        body: Option<&serde_json::Value>,
    ) -> Result<Zeroizing<Vec<u8>>, ApiError> {
        let url = self.url(path)?;
        self.send(method, url, body).await
    }

    async fn send(
        &self,
        method: Method,
        url: Url,
        body: Option<&serde_json::Value>,
    ) -> Result<Zeroizing<Vec<u8>>, ApiError> {
        let mut request = self.client.request(method, url);
        if let Some(body) = body {
            request = request.json(body);
        }
        let mut response = request.send().await.map_err(|error| {
            if error.is_connect() && !error.is_timeout() {
                ApiError::NotSent
            } else {
                ApiError::Unknown
            }
        })?;
        let status = response.status();
        let mut raw = Zeroizing::new(Vec::new());
        while let Some(chunk) = response.chunk().await.map_err(|_| ApiError::Unknown)? {
            if raw.len() + chunk.len() > MAX_BODY {
                return Err(ApiError::Unknown);
            }
            raw.extend_from_slice(&chunk);
        }
        if status.is_client_error()
            && status != StatusCode::REQUEST_TIMEOUT
            && status != StatusCode::TOO_MANY_REQUESTS
        {
            return Err(ApiError::Refused(status.as_u16()));
        }
        if !status.is_success() {
            return Err(ApiError::Unknown);
        }
        // The documented envelope: { success, message, timestamp, data }.
        let mut envelope: serde_json::Value =
            serde_json::from_slice(raw.as_slice()).map_err(|_| ApiError::Unknown)?;
        if envelope.get("success").and_then(serde_json::Value::as_bool) != Some(true) {
            zeroize_json(&mut envelope);
            return Err(ApiError::Unknown);
        }
        let mut data = envelope
            .get_mut("data")
            .map(serde_json::Value::take)
            .ok_or(ApiError::Invalid("envelope"))?;
        zeroize_json(&mut envelope);
        let bytes =
            Zeroizing::new(serde_json::to_vec(&data).map_err(|_| ApiError::Invalid("envelope"))?);
        zeroize_json(&mut data);
        Ok(bytes)
    }
}

/// Overwrites every string in a parsed answer before it is dropped.
fn zeroize_json(value: &mut serde_json::Value) {
    match value {
        serde_json::Value::String(text) => zeroize::Zeroize::zeroize(text),
        serde_json::Value::Array(items) => items.iter_mut().for_each(zeroize_json),
        serde_json::Value::Object(members) => members.values_mut().for_each(zeroize_json),
        _ => {}
    }
}

fn valid_wallet_id(id: &str) -> bool {
    id.len() == 24
        && id
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

/// A key string that is zeroed when dropped.
struct KeyText(Zeroizing<String>);

impl<'de> Deserialize<'de> for KeyText {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        String::deserialize(deserializer).map(|text| Self(Zeroizing::new(text)))
    }
}

#[derive(Deserialize)]
struct WalletRecord {
    id: String,
    #[serde(default)]
    name: Option<String>,
    address: BTreeMap<String, String>,
}

impl WalletRecord {
    fn into_wallet(self) -> Result<ProviderWallet, ApiError> {
        if !valid_wallet_id(&self.id) {
            return Err(ApiError::Invalid("wallet identifier"));
        }
        if self.address.is_empty()
            || self.address.len() > 64
            || self.address.iter().any(|(chain, address)| {
                chain.is_empty()
                    || chain.len() > 32
                    || !chain.bytes().all(|byte| {
                        byte.is_ascii_uppercase() || byte.is_ascii_digit() || byte == b'_'
                    })
                    || address.is_empty()
                    || address.len() > 128
                    || !address.bytes().all(|byte| byte.is_ascii_graphic())
            })
        {
            return Err(ApiError::Invalid("wallet addresses"));
        }
        Ok(ProviderWallet {
            id: self.id,
            name: self.name,
            addresses: self.address,
        })
    }
}

#[derive(Deserialize)]
struct CreatedRecord {
    #[serde(flatten)]
    wallet: WalletRecord,
    private_key: KeyText,
}

#[derive(Deserialize)]
struct ExportRecord {
    private_key: KeyText,
}

#[derive(Deserialize)]
struct WalletPage {
    data: Vec<WalletRecord>,
    pages: u32,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(values: &[(&str, &str)]) -> Result<Option<WalletApiConfig>, &'static str> {
        let values: BTreeMap<String, String> = values
            .iter()
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
            .collect();
        WalletApiConfig::read(Environment::Staging, |name| values.get(name).cloned())
    }

    #[test]
    fn the_wallet_client_is_configured_explicitly_and_fails_closed() {
        assert!(read(&[]).unwrap().is_none());
        assert!(read(&[("ONSWITCH_ENABLED", "false")]).unwrap().is_none());
        assert!(read(&[("ONSWITCH_ENABLED", "yes")]).is_err());
        let base = [
            ("ONSWITCH_ENABLED", "true"),
            ("ONSWITCH_ENVIRONMENT", "sandbox"),
            ("ONSWITCH_SERVICE_KEY", "sk_test_value"),
            (
                "ONSWITCH_WALLET_CALLBACK_URL",
                "https://deypay.example/api/v1/webhooks/onswitch",
            ),
        ];
        let config = read(&base).unwrap().unwrap();
        assert!(!format!("{config:?}").contains("sk_test_value"));
        for (name, value) in [
            ("ONSWITCH_ENVIRONMENT", "production"),
            ("ONSWITCH_SERVICE_KEY", ""),
            ("ONSWITCH_SERVICE_KEY", "has space"),
            ("ONSWITCH_WALLET_CALLBACK_URL", "http://deypay.example/hook"),
            ("ONSWITCH_WALLET_CALLBACK_URL", "not a url"),
            ("ONSWITCH_TIMEOUT_SECONDS", "4"),
            ("ONSWITCH_TIMEOUT_SECONDS", "61"),
        ] {
            let mut values = base.to_vec();
            values.retain(|(existing, _)| *existing != name);
            values.push((name, value));
            assert!(read(&values).is_err(), "{name}={value}");
        }
        let mut missing = base.to_vec();
        missing.retain(|(name, _)| *name != "ONSWITCH_WALLET_CALLBACK_URL");
        assert!(read(&missing).is_err());
        // Live acceptance: only an isolated local deployment, only a live key.
        let mut live = base.to_vec();
        live.retain(|(name, _)| *name != "ONSWITCH_ENVIRONMENT");
        live.push(("ONSWITCH_ENVIRONMENT", "production"));
        live.push(("ONSWITCH_LIVE_ACCEPTANCE", "true"));
        let get = |values: &[(&str, &str)], name: &str| {
            values
                .iter()
                .find(|(key, _)| *key == name)
                .map(|(_, value)| (*value).to_owned())
        };
        assert!(
            WalletApiConfig::read(Environment::Local, |name| get(&live, name))
                .unwrap()
                .is_some()
        );
        assert!(read(&live).is_err());
        let mut sandbox = base.to_vec();
        sandbox.push(("ONSWITCH_LIVE_ACCEPTANCE", "true"));
        assert!(WalletApiConfig::read(Environment::Local, |name| get(&sandbox, name)).is_err());
    }

    #[test]
    fn wallet_records_are_validated() {
        let good = WalletRecord {
            id: "68d4f2a91eb37c15b8e3a4f7".into(),
            name: Some("deypay-wal-x".into()),
            address: BTreeMap::from([
                (
                    "POLYGON".into(),
                    "0x7e5f4552091a69125d5dfcb7b8c2659029395bdf".into(),
                ),
                (
                    "SOLANA".into(),
                    "FVen3X669xLzsi6N2V91DoiyzHzg1uAgqiT8jZ9nS96Z".into(),
                ),
            ]),
        };
        assert!(good.into_wallet().is_ok());
        for (id, chain, address) in [
            ("68D4F2A91EB37C15B8E3A4F7", "POLYGON", "0x1"),
            ("68d4f2a91eb37c15b8e3a4f", "POLYGON", "0x1"),
            ("68d4f2a91eb37c15b8e3a4f7", "polygon", "0x1"),
            ("68d4f2a91eb37c15b8e3a4f7", "POLYGON", ""),
            ("68d4f2a91eb37c15b8e3a4f7", "POLYGON", "has space"),
        ] {
            let record = WalletRecord {
                id: id.into(),
                name: None,
                address: BTreeMap::from([(chain.into(), address.into())]),
            };
            assert!(record.into_wallet().is_err(), "{id} {chain} {address}");
        }
        let empty = WalletRecord {
            id: "68d4f2a91eb37c15b8e3a4f7".into(),
            name: None,
            address: BTreeMap::new(),
        };
        assert!(empty.into_wallet().is_err());
    }

    #[test]
    fn created_wallets_keep_their_key_out_of_debug_output() {
        let created: CreatedRecord = serde_json::from_str(
            r#"{"id":"68d4f2a91eb37c15b8e3a4f7","name":"n","address":{"POLYGON":"0x7e5f4552091a69125d5dfcb7b8c2659029395bdf"},
                "private_key":"0x0000000000000000000000000000000000000000000000000000000000000001","note":"x"}"#,
        )
        .unwrap();
        let with_key = WalletWithKey {
            wallet: created.wallet.into_wallet().unwrap(),
            private_key: SecretText::new(created.private_key.0).unwrap(),
        };
        let printed = format!("{with_key:?}");
        assert!(printed.contains("redacted") && !printed.contains("0000000000000001"));
    }
}
