//! DEC-061: encrypted raw webhook evidence.
//!
//! Keys are 256-bit values with a version label, installed by the runtime
//! supervisor as a mode-0400 file (`DEYPAY_WEBHOOK_EVIDENCE_KEYS_FILE`), one
//! `v<N>:<64 hex>` entry per line (or comma-separated). The first entry is the
//! active key that seals new evidence; later entries are kept only to open
//! older evidence. The webhook listener receives the active key alone; the
//! administrative process receives the whole set. Keys never reach
//! PostgreSQL. The KYC evidence, custody, authentication and administrator
//! MFA keys are separate and are never reused here.
//!
//! A sealed record is `nonce (12) || ciphertext || tag (16)`. The associated
//! data binds the deployment environment (`APP_ENV`), the key version, the key
//! fingerprint, the provider and the SHA-256 of the signed body, so evidence
//! cannot be opened in another environment or under another key, or moved to
//! a webhook record with a different body. Opening also checks that the
//! plaintext hashes to the recorded payload digest. The webhook row id is not
//! known when the body is sealed (the row is created in the same database
//! call), so the body digest, which the row also records, is the binding.
//!
//! Administrators see a redacted view ([`redacted_view`]): integrity is
//! verified on the full plaintext first, then personal and secret fields are
//! masked before anything leaves the process.
use aes_gcm::Aes256Gcm;
use aes_gcm::aead::{Aead, KeyInit, Payload};
use deypay_providers::contracts::operations::{EvidenceSealer, SealError, SealedEvidence};
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

const CONTEXT: &str = "deypay-webhook-evidence-v1";
const NONCE: usize = 12;
const TAG: usize = 16;
/// Environment variable naming the protected key file.
pub const KEYS_FILE: &str = "DEYPAY_WEBHOOK_EVIDENCE_KEYS_FILE";
/// The deployment environment every process declares; it is bound into each seal.
pub const ENVIRONMENT: &str = "APP_ENV";

struct EvidenceKey {
    version: String,
    reference: String,
    key: Zeroizing<[u8; 32]>,
}

impl EvidenceKey {
    fn cipher(&self) -> Aes256Gcm {
        Aes256Gcm::new(aes_gcm::Key::<Aes256Gcm>::from_slice(self.key.as_slice()))
    }

    fn aad(&self, environment: &str, provider: &str, payload_sha256: &[u8; 32]) -> Vec<u8> {
        format!(
            "{CONTEXT}\n{environment}\n{}\n{}\n{provider}\n{}",
            self.version,
            self.reference,
            hex::encode(payload_sha256)
        )
        .into_bytes()
    }
}

/// The non-secret fingerprint that identifies a key in stored evidence.
fn reference(key: &[u8; 32]) -> String {
    let digest = Sha256::new()
        .chain_update(CONTEXT.as_bytes())
        .chain_update(b"\n")
        .chain_update(key)
        .finalize();
    format!("aes256gcm:{}", hex::encode(&digest[..8]))
}

fn valid_version(version: &str) -> bool {
    let digits = version.strip_prefix('v').unwrap_or("");
    (1..=6).contains(&digits.len())
        && digits.bytes().all(|b| b.is_ascii_digit())
        && !digits.starts_with('0')
}

/// The evidence keys of one process. Debug output never shows key material.
pub struct EvidenceKeyring {
    environment: &'static str,
    keys: Vec<EvidenceKey>,
}

impl std::fmt::Debug for EvidenceKeyring {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("EvidenceKeyring")
            .field("environment", &self.environment)
            .field(
                "versions",
                &self.keys.iter().map(|k| &k.version).collect::<Vec<_>>(),
            )
            .finish()
    }
}

impl EvidenceKeyring {
    /// Parses `v<N>:<64 hex>` entries separated by newlines or commas for one
    /// environment (`local`, `test`, `staging` or `production`). Refuses an
    /// unknown environment, an empty set, malformed or all-zero keys, and
    /// repeated versions or keys.
    pub fn parse(environment: &str, text: &str) -> Result<Self, &'static str> {
        let environment = match environment {
            "local" => "local",
            "test" => "test",
            "staging" => "staging",
            "production" => "production",
            _ => return Err("APP_ENV must be local, test, staging or production"),
        };
        let mut keys: Vec<EvidenceKey> = Vec::new();
        for entry in text
            .split([',', '\n'])
            .map(str::trim)
            .filter(|e| !e.is_empty())
        {
            let (version, encoded) = entry
                .split_once(':')
                .ok_or("Each webhook evidence key needs a version")?;
            if !valid_version(version) {
                return Err("Invalid webhook evidence key version");
            }
            let mut key = Zeroizing::new([0u8; 32]);
            hex::decode_to_slice(encoded, key.as_mut())
                .map_err(|_| "Invalid webhook evidence key")?;
            if key.iter().all(|b| *b == 0) {
                return Err("Invalid webhook evidence key");
            }
            let reference = reference(&key);
            if keys
                .iter()
                .any(|k| k.version == version || k.reference == reference)
            {
                return Err("Repeated webhook evidence key or version");
            }
            keys.push(EvidenceKey {
                version: version.to_owned(),
                reference,
                key,
            });
        }
        if keys.is_empty() {
            return Err("No webhook evidence key");
        }
        Ok(Self { environment, keys })
    }

    /// Reads the protected key file, if the supervisor installed one, for the
    /// environment this process declares.
    pub fn from_env() -> Result<Option<Self>, &'static str> {
        let Some(path) = std::env::var_os(KEYS_FILE) else {
            return Ok(None);
        };
        let environment = std::env::var(ENVIRONMENT).unwrap_or_default();
        let text = Zeroizing::new(
            std::fs::read_to_string(path).map_err(|_| "Cannot read the webhook evidence keys")?,
        );
        Self::parse(&environment, &text).map(Some)
    }

    pub fn environment(&self) -> &str {
        self.environment
    }

    pub fn active_version(&self) -> &str {
        &self.keys[0].version
    }

    pub fn versions(&self) -> impl Iterator<Item = &str> {
        self.keys.iter().map(|k| k.version.as_str())
    }

    /// Opens evidence sealed under any key in the set. None when the version
    /// or fingerprint is unknown, the record was altered, or the plaintext is
    /// not the body the webhook record was made from.
    pub fn open(
        &self,
        key_version: &str,
        key_reference: &str,
        provider: &str,
        payload_sha256: &[u8; 32],
        sealed: &[u8],
    ) -> Option<Zeroizing<Vec<u8>>> {
        let key = self
            .keys
            .iter()
            .find(|k| k.version == key_version && k.reference == key_reference)?;
        if sealed.len() < NONCE + TAG {
            return None;
        }
        let (nonce, body) = sealed.split_at(NONCE);
        let aad = key.aad(self.environment, provider, payload_sha256);
        let plain = key
            .cipher()
            .decrypt(
                aes_gcm::Nonce::from_slice(nonce),
                Payload {
                    msg: body,
                    aad: &aad,
                },
            )
            .ok()
            .map(Zeroizing::new)?;
        let digest: [u8; 32] = Sha256::digest(plain.as_slice()).into();
        (digest == *payload_sha256).then_some(plain)
    }
}

/// Field names whose values are masked whenever evidence is shown: names,
/// bank, identity and document numbers, contact details, birth dates and
/// secrets. Keys are compared without case, `_` or `-`.
const MASKED_EXACT: &[&str] = &[
    "name", "pin", "otp", "dob", "nin", "ssn", "msisdn", "mobile",
];
/// Masked when a key ends with one of these (`sender_account_number`, `client_secret`).
const MASKED_SUFFIXES: &[&str] = &[
    "accountnumber",
    "accountname",
    "accountholder",
    "holdername",
    "customername",
    "sendername",
    "recipientname",
    "beneficiaryname",
    "firstname",
    "middlename",
    "lastname",
    "fullname",
    "surname",
    "bvn",
    "phone",
    "phonenumber",
    "email",
    "emailaddress",
    "dateofbirth",
    "birthdate",
    "homeaddress",
    "residentialaddress",
    "streetaddress",
    "documentnumber",
    "idnumber",
    "password",
    "secret",
    "apikey",
    "accesstoken",
    "refreshtoken",
    "authtoken",
    "privatekey",
    "mnemonic",
    "authorization",
];
const MASK: &str = "[REDACTED]";

fn masked(key: &str) -> bool {
    let key: String = key
        .chars()
        .filter(|c| *c != '_' && *c != '-')
        .flat_map(char::to_lowercase)
        .collect();
    MASKED_EXACT.contains(&key.as_str()) || MASKED_SUFFIXES.iter().any(|s| key.ends_with(s))
}

fn mask(value: &mut serde_json::Value, count: &mut usize) {
    match value {
        serde_json::Value::Object(map) => {
            for (key, item) in map.iter_mut() {
                if masked(key) && !item.is_null() {
                    *item = serde_json::Value::String(MASK.to_owned());
                    *count += 1;
                } else {
                    mask(item, count);
                }
            }
        }
        serde_json::Value::Array(items) => items.iter_mut().for_each(|item| mask(item, count)),
        _ => {}
    }
}

/// The administrator's view of verified evidence: the JSON body with personal
/// and secret fields masked, and how many were masked. A body that is not
/// JSON is withheld (None): it cannot be masked field by field.
pub fn redacted_view(plain: &[u8]) -> Option<(serde_json::Value, usize)> {
    let mut body = serde_json::from_slice::<serde_json::Value>(plain).ok()?;
    let mut count = 0;
    mask(&mut body, &mut count);
    Some((body, count))
}

impl EvidenceSealer for EvidenceKeyring {
    /// Seals under the active key with a fresh random nonce.
    fn seal(
        &self,
        provider_code: &str,
        payload_sha256: &[u8; 32],
        body: &[u8],
    ) -> Result<SealedEvidence, SealError> {
        let byte_length = i32::try_from(body.len()).map_err(|_| SealError)?;
        let key = &self.keys[0];
        let mut nonce = [0u8; NONCE];
        getrandom::getrandom(&mut nonce).map_err(|_| SealError)?;
        let aad = key.aad(self.environment, provider_code, payload_sha256);
        let ciphertext = key
            .cipher()
            .encrypt(
                aes_gcm::Nonce::from_slice(&nonce),
                Payload {
                    msg: body,
                    aad: &aad,
                },
            )
            .map_err(|_| SealError)?;
        Ok(SealedEvidence {
            key_version: key.version.clone(),
            key_reference: key.reference.clone(),
            sealed: [nonce.as_slice(), ciphertext.as_slice()].concat(),
            payload_sha256: *payload_sha256,
            byte_length,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Non-production test keys.
    const V1: &str = "v1:0101010101010101010101010101010101010101010101010101010101010101";
    const V2: &str = "v2:0202020202020202020202020202020202020202020202020202020202020202";

    fn digest(body: &[u8]) -> [u8; 32] {
        Sha256::digest(body).into()
    }

    #[test]
    fn evidence_round_trips_only_under_its_key_provider_and_digest() {
        let ring = EvidenceKeyring::parse("test", V1).unwrap();
        let body = br#"{"event":"wallet.receive","amount":"100"}"#;
        let hash = digest(body);
        let sealed = ring.seal("ONSWITCH", &hash, body).unwrap();
        assert_eq!(sealed.key_version, "v1");
        assert!(sealed.key_reference.starts_with("aes256gcm:"));
        assert_eq!(sealed.byte_length as usize, body.len());
        assert_eq!(sealed.sealed.len(), body.len() + NONCE + TAG);
        assert!(
            !sealed.sealed.windows(6).any(|w| w == b"amount"),
            "no plaintext is stored"
        );
        assert_ne!(
            sealed.sealed,
            ring.seal("ONSWITCH", &hash, body).unwrap().sealed,
            "nonces are fresh"
        );
        let open = |provider: &str, hash: &[u8; 32], bytes: &[u8]| {
            ring.open(
                &sealed.key_version,
                &sealed.key_reference,
                provider,
                hash,
                bytes,
            )
            .map(|p| p.to_vec())
        };
        assert_eq!(open("ONSWITCH", &hash, &sealed.sealed).unwrap(), body);
        assert!(
            open("DIDIT", &hash, &sealed.sealed).is_none(),
            "another provider"
        );
        assert!(
            open("ONSWITCH", &digest(b"other"), &sealed.sealed).is_none(),
            "another record"
        );
        let mut tampered = sealed.sealed.clone();
        tampered[NONCE] ^= 1;
        assert!(open("ONSWITCH", &hash, &tampered).is_none());
        assert!(open("ONSWITCH", &hash, &sealed.sealed[..20]).is_none());
        assert!(
            ring.open(
                "v1",
                "aes256gcm:0000000000000000",
                "ONSWITCH",
                &hash,
                &sealed.sealed
            )
            .is_none(),
            "a different key under the same version label"
        );
    }

    #[test]
    fn rotation_seals_with_the_new_key_and_still_opens_old_evidence() {
        let body = b"{}";
        let hash = digest(body);
        let old = EvidenceKeyring::parse("test", V1).unwrap();
        let before = old.seal("ONSWITCH", &hash, body).unwrap();
        // After rotation the new key comes first; the old one stays for reads.
        let rotated = EvidenceKeyring::parse("test", &format!("{V2}\n{V1}")).unwrap();
        assert_eq!(rotated.active_version(), "v2");
        assert_eq!(rotated.versions().collect::<Vec<_>>(), ["v2", "v1"]);
        let after = rotated.seal("ONSWITCH", &hash, body).unwrap();
        assert_eq!(after.key_version, "v2");
        for sealed in [&before, &after] {
            assert_eq!(
                rotated
                    .open(
                        &sealed.key_version,
                        &sealed.key_reference,
                        "ONSWITCH",
                        &hash,
                        &sealed.sealed
                    )
                    .unwrap()
                    .as_slice(),
                body
            );
        }
        // The listener holds the active key alone and cannot open older evidence.
        let listener = EvidenceKeyring::parse("test", V2).unwrap();
        assert!(
            listener
                .open(
                    &before.key_version,
                    &before.key_reference,
                    "ONSWITCH",
                    &hash,
                    &before.sealed
                )
                .is_none()
        );
    }

    #[test]
    fn evidence_opens_only_in_the_environment_that_sealed_it() {
        let body = br#"{"event":"wallet.receive"}"#;
        let hash = digest(body);
        let staging = EvidenceKeyring::parse("staging", V1).unwrap();
        let sealed = staging.seal("ONSWITCH", &hash, body).unwrap();
        let open = |ring: &EvidenceKeyring| {
            ring.open(
                &sealed.key_version,
                &sealed.key_reference,
                "ONSWITCH",
                &hash,
                &sealed.sealed,
            )
        };
        assert!(open(&staging).is_some());
        // The same key installed in production by mistake still cannot open staging evidence.
        assert!(open(&EvidenceKeyring::parse("production", V1).unwrap()).is_none());
        assert_eq!(staging.environment(), "staging");
        for environment in ["", "prod", "Production", "dev"] {
            assert!(
                EvidenceKeyring::parse(environment, V1).is_err(),
                "{environment}"
            );
        }
    }

    #[test]
    fn administrators_see_evidence_with_personal_and_secret_fields_masked() {
        let body = br#"{"event":"payout.completed","reference":"DP-1","amount":"1500.00",
            "data":{"account_number":"0123456789","accountName":"ADA OKAFOR","bank_name":"GTBank",
            "customer":{"email":"ada@example.test","phone-number":"+2348000000000","bvn":"22222222222",
              "name":"Ada","date_of_birth":"1990-01-01"},
            "meta":{"session_id":"184729305611082934715600428391","client_secret":"s3cret","token":"USDC"},
            "beneficiaries":[{"sender_account_number":"9999999999","network":"polygon"}],
            "address":"0x1111111111111111111111111111111111111111","middle_name":null}}"#;
        let (view, count) = redacted_view(body).unwrap();
        let text = view.to_string();
        for hidden in [
            "0123456789",
            "ADA OKAFOR",
            "ada@example.test",
            "+2348000000000",
            "22222222222",
            "\"Ada\"",
            "1990-01-01",
            "s3cret",
            "9999999999",
        ] {
            assert!(!text.contains(hidden), "{hidden} is masked");
        }
        assert_eq!(count, 9);
        // What an investigation needs stays readable.
        assert_eq!(view["reference"], "DP-1");
        assert_eq!(view["amount"], "1500.00");
        assert_eq!(view["data"]["bank_name"], "GTBank");
        assert_eq!(
            view["data"]["meta"]["session_id"],
            "184729305611082934715600428391"
        );
        assert_eq!(view["data"]["meta"]["token"], "USDC");
        assert_eq!(view["data"]["beneficiaries"][0]["network"], "polygon");
        assert_eq!(
            view["data"]["address"],
            "0x1111111111111111111111111111111111111111"
        );
        assert!(view["data"]["middle_name"].is_null());
        assert_eq!(view["data"]["account_number"], "[REDACTED]");
        // A body that is not JSON cannot be masked field by field, so it is withheld.
        assert!(redacted_view(b"account=0123456789").is_none());
    }

    #[test]
    fn malformed_key_sets_are_refused() {
        for text in [
            "",
            "0101010101010101010101010101010101010101010101010101010101010101",
            "v0:0101010101010101010101010101010101010101010101010101010101010101",
            "v1:0101",
            "v1:0000000000000000000000000000000000000000000000000000000000000000",
            &format!("{V1},{V1}"),
            &format!("{V1},v3:0101010101010101010101010101010101010101010101010101010101010101"),
        ] {
            assert!(EvidenceKeyring::parse("test", text).is_err(), "{text}");
        }
        let ring = EvidenceKeyring::parse("test", &format!("{V1}, {V2}\n")).unwrap();
        assert_eq!(ring.versions().count(), 2);
        assert!(
            !format!("{ring:?}").contains("0101"),
            "keys never appear in logs"
        );
    }
}
