//! The root-key protector: the only component that can wrap or unwrap a data
//! key. Root keys never enter the database or its backups.
//!
//! Owner decision of 2026-12-03: the production protector is DEYPAY's own
//! software key-encryption key (KEK), AES-256-GCM, with no paid KMS. The KEK
//! versions live in a protected file mounted only into the custody signer
//! (`CUSTODY_KEK_FILE`), never in the database, Git, logs or other processes.
//! A software KEK is not hardware-backed: whoever controls the signer host and
//! its secret mount can unwrap every data key it covers. That residual risk
//! and its mitigations are recorded in docs/engineering/CUSTODY.md; the
//! protector boundary stays the [`KeyProtector`] trait, so a hardware-backed
//! protector can replace it later without re-encrypting records.

use crate::secret::DataKey;
use std::fmt;
use std::future::Future;

/// Why the protector could not wrap or unwrap a data key.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProtectorError {
    /// The protector could not be reached or refused service: retry later.
    Unavailable,
    /// The wrapped key failed authentication: another root key, another
    /// context or tampering. An integrity failure, not an outage.
    Rejected,
    /// This protector does not hold the named root key (configuration).
    UnknownRootKey,
}

impl fmt::Display for ProtectorError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::Unavailable => "the root-key protector is unavailable",
            Self::Rejected => "the root-key protector rejected the wrapped data key",
            Self::UnknownRootKey => "the root-key protector does not hold this root key",
        })
    }
}

/// Wraps and unwraps data keys under named root keys. Implementations keep
/// the root keys inside the protector and bind each wrap to its context.
pub trait KeyProtector: Send + Sync {
    /// The kind recorded in `custody.root_keys.protector`.
    fn kind(&self) -> &str;

    /// Wraps `key` under the root key `reference`, bound to `context`.
    fn wrap(
        &self,
        reference: &str,
        key: &DataKey,
        context: &[u8],
    ) -> impl Future<Output = Result<Vec<u8>, ProtectorError>> + Send;

    /// Unwraps a key wrapped by `wrap` under the same root key and context.
    fn unwrap(
        &self,
        reference: &str,
        wrapped: &[u8],
        context: &[u8],
    ) -> impl Future<Output = Result<DataKey, ProtectorError>> + Send;
}

/// Why no production protector could be selected.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProtectorSelectionError {
    /// `CUSTODY_KEY_PROTECTOR` is not set.
    NotConfigured,
    /// The test-only software protector was named; it is never selectable.
    TestProtectorRefused,
    /// No protector of that kind is available in this build.
    Unavailable,
    /// The KEK file is missing, unreadable or invalid (never says why in
    /// terms of its content).
    KekFile,
}

impl fmt::Display for ProtectorSelectionError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::NotConfigured => "CUSTODY_KEY_PROTECTOR is not set; custody stays disabled",
            Self::TestProtectorRefused => {
                "the test-only software key protector can never be selected; custody stays disabled"
            }
            Self::Unavailable => {
                "no root-key protector of that kind is available in this build; custody stays disabled"
            }
            Self::KekFile => {
                "CUSTODY_KEK_FILE is missing, unreadable or not a valid KEK file; custody stays disabled"
            }
        })
    }
}

/// Selects the production protector named by `CUSTODY_KEY_PROTECTOR`: only
/// `SOFTWARE_KEK_AES256GCM`, with its KEK versions read from `kek_file`.
pub fn select_production_protector(
    value: Option<&str>,
    kek_file: Option<&str>,
) -> Result<kek::SoftwareKekProtector, ProtectorSelectionError> {
    match value.map(str::trim) {
        None | Some("") => Err(ProtectorSelectionError::NotConfigured),
        Some(name) if name.to_ascii_lowercase().contains("test") => {
            Err(ProtectorSelectionError::TestProtectorRefused)
        }
        Some(kek::KIND) => {
            let path = kek_file
                .map(str::trim)
                .filter(|path| !path.is_empty())
                .ok_or(ProtectorSelectionError::KekFile)?;
            kek::SoftwareKekProtector::load(std::path::Path::new(path))
        }
        Some(_) => Err(ProtectorSelectionError::Unavailable),
    }
}

/// The software KEK protector.
///
/// File format (`CUSTODY_KEK_FILE`, readable only by the signer's account):
/// one KEK version per line, `<reference>=<64 hexadecimal digits>`, where the
/// reference is the `custody.root_keys.key_reference` it serves; blank lines
/// and `#` comments are ignored. Retired versions stay in the file until no
/// record uses them (the database refuses to retire a root key in use).
///
/// Wrapping, per data key: a random 256-bit salt and HKDF-SHA256 over the KEK
/// derive a one-time AES-256-GCM key bound to the wrap context; it encrypts
/// the 32-byte data key once under a random 96-bit nonce with the context as
/// associated data. Every AES-GCM key here encrypts exactly one message, so
/// nonce reuse under one key cannot happen even across processes, restores
/// or clock faults, with no counter to persist. Output:
/// `0x01 || salt (32) || nonce (12) || ciphertext and tag (48)` = 93 bytes.
pub mod kek {
    use super::{KeyProtector, ProtectorError, ProtectorSelectionError};
    use crate::secret::{DataKey, random};
    use aes_gcm::Aes256Gcm;
    use aes_gcm::aead::{AeadInPlace, KeyInit};
    use hkdf::Hkdf;
    use sha2::Sha256;
    use std::collections::BTreeMap;
    use std::fmt;
    use zeroize::{Zeroize, Zeroizing};

    pub const KIND: &str = "SOFTWARE_KEK_AES256GCM";
    const FORMAT_VERSION: u8 = 1;
    const WRAP_INFO: &[u8] = b"deypay/custody/kek-wrap/v1\0";
    const WRAPPED_LENGTH: usize = 1 + 32 + 12 + 48;

    pub struct SoftwareKekProtector {
        keks: BTreeMap<String, Zeroizing<[u8; 32]>>,
    }

    impl fmt::Debug for SoftwareKekProtector {
        fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
            formatter
                .debug_struct("SoftwareKekProtector")
                .field("versions", &self.keks.keys().collect::<Vec<_>>())
                .finish()
        }
    }

    fn valid_reference(reference: &str) -> bool {
        let mut bytes = reference.bytes();
        matches!(bytes.next(), Some(b'a'..=b'z' | b'0'..=b'9'))
            && reference.len() <= 64
            && bytes.all(|b| matches!(b, b'a'..=b'z' | b'0'..=b'9' | b'.' | b'_' | b'-'))
    }

    impl SoftwareKekProtector {
        /// Reads the KEK file. Any malformed line, duplicate reference or
        /// all-zero key refuses the whole file.
        pub fn load(path: &std::path::Path) -> Result<Self, ProtectorSelectionError> {
            let mut text = Zeroizing::new(
                std::fs::read_to_string(path).map_err(|_| ProtectorSelectionError::KekFile)?,
            );
            let parsed = Self::parse(&text);
            text.zeroize();
            parsed
        }

        pub fn parse(text: &str) -> Result<Self, ProtectorSelectionError> {
            let mut keks = BTreeMap::new();
            for line in text.lines() {
                let line = line.trim();
                if line.is_empty() || line.starts_with('#') {
                    continue;
                }
                let (reference, digits) = line
                    .split_once('=')
                    .ok_or(ProtectorSelectionError::KekFile)?;
                let (reference, digits) = (reference.trim(), digits.trim());
                if !valid_reference(reference) || digits.len() != 64 || keks.contains_key(reference)
                {
                    return Err(ProtectorSelectionError::KekFile);
                }
                let mut key = Zeroizing::new([0u8; 32]);
                hex::decode_to_slice(digits, key.as_mut_slice())
                    .map_err(|_| ProtectorSelectionError::KekFile)?;
                if key.iter().all(|byte| *byte == 0) {
                    return Err(ProtectorSelectionError::KekFile);
                }
                keks.insert(reference.to_owned(), key);
            }
            if keks.is_empty() {
                return Err(ProtectorSelectionError::KekFile);
            }
            Ok(Self { keks })
        }

        /// The KEK versions this protector holds (references only).
        pub fn versions(&self) -> impl Iterator<Item = &str> {
            self.keks.keys().map(String::as_str)
        }

        fn one_time_cipher(
            &self,
            reference: &str,
            salt: &[u8],
            context: &[u8],
        ) -> Result<Aes256Gcm, ProtectorError> {
            let kek = self
                .keks
                .get(reference)
                .ok_or(ProtectorError::UnknownRootKey)?;
            let mut info = Vec::with_capacity(WRAP_INFO.len() + context.len());
            info.extend_from_slice(WRAP_INFO);
            info.extend_from_slice(context);
            let mut derived = Zeroizing::new([0u8; 32]);
            Hkdf::<Sha256>::new(Some(salt), kek.as_slice())
                .expand(&info, derived.as_mut_slice())
                .map_err(|_| ProtectorError::Unavailable)?;
            Ok(Aes256Gcm::new(aes_gcm::Key::<Aes256Gcm>::from_slice(
                derived.as_slice(),
            )))
        }
    }

    impl KeyProtector for SoftwareKekProtector {
        fn kind(&self) -> &str {
            KIND
        }

        async fn wrap(
            &self,
            reference: &str,
            key: &DataKey,
            context: &[u8],
        ) -> Result<Vec<u8>, ProtectorError> {
            let salt = random::<32>().map_err(|_| ProtectorError::Unavailable)?;
            let nonce = random::<12>().map_err(|_| ProtectorError::Unavailable)?;
            let cipher = self.one_time_cipher(reference, &salt, context)?;
            let mut buffer = Zeroizing::new(Vec::with_capacity(48));
            buffer.extend_from_slice(key.expose());
            cipher
                .encrypt_in_place(aes_gcm::Nonce::from_slice(&nonce), context, &mut *buffer)
                .map_err(|_| ProtectorError::Rejected)?;
            let mut wrapped = Vec::with_capacity(WRAPPED_LENGTH);
            wrapped.push(FORMAT_VERSION);
            wrapped.extend_from_slice(&salt);
            wrapped.extend_from_slice(&nonce);
            wrapped.extend_from_slice(&buffer);
            Ok(wrapped)
        }

        async fn unwrap(
            &self,
            reference: &str,
            wrapped: &[u8],
            context: &[u8],
        ) -> Result<DataKey, ProtectorError> {
            if !self.keks.contains_key(reference) {
                return Err(ProtectorError::UnknownRootKey);
            }
            if wrapped.len() != WRAPPED_LENGTH || wrapped[0] != FORMAT_VERSION {
                return Err(ProtectorError::Rejected);
            }
            let (salt, rest) = wrapped[1..].split_at(32);
            let (nonce, sealed) = rest.split_at(12);
            let cipher = self.one_time_cipher(reference, salt, context)?;
            let mut buffer = Zeroizing::new(sealed.to_vec());
            cipher
                .decrypt_in_place(aes_gcm::Nonce::from_slice(nonce), context, &mut *buffer)
                .map_err(|_| ProtectorError::Rejected)?;
            DataKey::take(&mut buffer).ok_or(ProtectorError::Rejected)
        }
    }
}

/// TEST ONLY. An in-memory protector with randomly generated root keys, for
/// automated tests. Compiled only for this crate's unit tests or with the
/// `test-key-protector` feature, which no release build enables; no
/// configuration value selects it.
#[cfg(any(test, feature = "test-key-protector"))]
pub mod software {
    use super::{KeyProtector, ProtectorError};
    use crate::secret::{DataKey, random};
    use chacha20poly1305::aead::{AeadInPlace, KeyInit};
    use chacha20poly1305::{Key, XChaCha20Poly1305, XNonce};
    use std::collections::HashMap;
    use std::sync::atomic::{AtomicBool, Ordering};
    use zeroize::Zeroizing;

    pub const KIND: &str = "TEST_ONLY_SOFTWARE";

    pub struct TestSoftwareProtector {
        roots: HashMap<String, Zeroizing<[u8; 32]>>,
        available: AtomicBool,
    }

    impl TestSoftwareProtector {
        /// Generates one random root key per reference.
        pub fn generate(references: &[&str]) -> Self {
            let roots = references
                .iter()
                .map(|reference| {
                    let mut root = Zeroizing::new([0u8; 32]);
                    getrandom::getrandom(root.as_mut_slice())
                        .expect("randomness for a test root key");
                    ((*reference).to_owned(), root)
                })
                .collect();
            Self {
                roots,
                available: AtomicBool::new(true),
            }
        }

        /// Simulates a protector outage (or its end) for failure tests.
        pub fn set_available(&self, available: bool) {
            self.available.store(available, Ordering::SeqCst);
        }

        fn cipher(&self, reference: &str) -> Result<XChaCha20Poly1305, ProtectorError> {
            if !self.available.load(Ordering::SeqCst) {
                return Err(ProtectorError::Unavailable);
            }
            let root = self
                .roots
                .get(reference)
                .ok_or(ProtectorError::UnknownRootKey)?;
            Ok(XChaCha20Poly1305::new(Key::from_slice(root.as_slice())))
        }
    }

    impl KeyProtector for TestSoftwareProtector {
        fn kind(&self) -> &str {
            KIND
        }

        async fn wrap(
            &self,
            reference: &str,
            key: &DataKey,
            context: &[u8],
        ) -> Result<Vec<u8>, ProtectorError> {
            let cipher = self.cipher(reference)?;
            let nonce = random::<24>().map_err(|_| ProtectorError::Unavailable)?;
            let mut buffer = Zeroizing::new(Vec::with_capacity(48));
            buffer.extend_from_slice(key.expose());
            cipher
                .encrypt_in_place(XNonce::from_slice(&nonce), context, &mut *buffer)
                .map_err(|_| ProtectorError::Rejected)?;
            let mut wrapped = nonce.to_vec();
            wrapped.extend_from_slice(&buffer);
            Ok(wrapped)
        }

        async fn unwrap(
            &self,
            reference: &str,
            wrapped: &[u8],
            context: &[u8],
        ) -> Result<DataKey, ProtectorError> {
            let cipher = self.cipher(reference)?;
            if wrapped.len() != 24 + 48 {
                return Err(ProtectorError::Rejected);
            }
            let mut buffer = Zeroizing::new(wrapped[24..].to_vec());
            cipher
                .decrypt_in_place(XNonce::from_slice(&wrapped[..24]), context, &mut *buffer)
                .map_err(|_| ProtectorError::Rejected)?;
            DataKey::take(&mut buffer).ok_or(ProtectorError::Rejected)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::software::TestSoftwareProtector;
    use super::*;

    fn block_on<F: Future>(future: F) -> F::Output {
        let mut future = std::pin::pin!(future);
        let mut context = std::task::Context::from_waker(std::task::Waker::noop());
        match future.as_mut().poll(&mut context) {
            std::task::Poll::Ready(output) => output,
            std::task::Poll::Pending => panic!("the test protector never waits"),
        }
    }

    const KEK_A: &str = "1111111111111111111111111111111111111111111111111111111111111111";
    const KEK_B: &str = "2222222222222222222222222222222222222222222222222222222222222222";

    #[test]
    fn only_the_software_kek_protector_with_a_valid_file_is_selectable() {
        for value in [None, Some(""), Some("  ")] {
            assert_eq!(
                select_production_protector(value, Some("/x")).err(),
                Some(ProtectorSelectionError::NotConfigured)
            );
        }
        for value in [
            "TEST_ONLY_SOFTWARE",
            "test_only_software",
            "software-test",
            "TEST",
        ] {
            assert_eq!(
                select_production_protector(Some(value), Some("/x")).err(),
                Some(ProtectorSelectionError::TestProtectorRefused),
                "{value}"
            );
        }
        for value in ["AWS_KMS", "HSM", "ENV", "FILE", "plaintext"] {
            assert_eq!(
                select_production_protector(Some(value), Some("/x")).err(),
                Some(ProtectorSelectionError::Unavailable),
                "{value}"
            );
        }
        for file in [None, Some(""), Some("/definitely/missing/kek")] {
            assert_eq!(
                select_production_protector(Some(kek::KIND), file).err(),
                Some(ProtectorSelectionError::KekFile)
            );
        }
        let path = std::env::temp_dir().join(format!("deypay-kek-{}", std::process::id()));
        std::fs::write(&path, format!("# test\nkek-v1={KEK_A}\n")).unwrap();
        let selected = select_production_protector(Some(kek::KIND), path.to_str()).unwrap();
        std::fs::remove_file(&path).unwrap();
        assert_eq!(selected.kind(), kek::KIND);
        assert_eq!(selected.versions().collect::<Vec<_>>(), ["kek-v1"]);
        assert!(!format!("{selected:?}").contains("1111"));
    }

    #[test]
    fn kek_files_are_strict() {
        let zero = "0".repeat(64);
        for text in [
            String::new(),
            "# only a comment".to_owned(),
            format!("kek-v1 {KEK_A}"),
            format!("Kek-V1={KEK_A}"),
            format!("kek-v1={}", &KEK_A[..63]),
            format!("kek-v1={KEK_A}0"),
            format!("kek-v1={}", "g".repeat(64)),
            format!("kek-v1={zero}"),
            format!("kek-v1={KEK_A}\nkek-v1={KEK_B}"),
        ] {
            assert_eq!(
                kek::SoftwareKekProtector::parse(&text).err(),
                Some(ProtectorSelectionError::KekFile),
                "{text:?}"
            );
        }
        let two =
            kek::SoftwareKekProtector::parse(&format!("kek-v1={KEK_A}\n\nkek-v2 = {KEK_B}\n"))
                .unwrap();
        assert_eq!(two.versions().collect::<Vec<_>>(), ["kek-v1", "kek-v2"]);
    }

    #[test]
    fn kek_wraps_bind_version_and_context_and_never_repeat() {
        let protector =
            kek::SoftwareKekProtector::parse(&format!("kek-v1={KEK_A}\nkek-v2={KEK_B}")).unwrap();
        let key = DataKey::generate().unwrap();
        let wrapped = block_on(protector.wrap("kek-v1", &key, b"context")).unwrap();
        assert_eq!(wrapped.len(), 93);
        assert_eq!(wrapped[0], 1);
        assert!(!wrapped.windows(32).any(|window| window == key.expose()));
        let unwrapped = block_on(protector.unwrap("kek-v1", &wrapped, b"context")).unwrap();
        assert_eq!(unwrapped.expose(), key.expose());
        // Another KEK version, another context or any changed byte is refused.
        assert_eq!(
            block_on(protector.unwrap("kek-v2", &wrapped, b"context")).err(),
            Some(ProtectorError::Rejected)
        );
        assert_eq!(
            block_on(protector.unwrap("kek-v1", &wrapped, b"another")).err(),
            Some(ProtectorError::Rejected)
        );
        assert_eq!(
            block_on(protector.unwrap("kek-v3", &wrapped, b"context")).err(),
            Some(ProtectorError::UnknownRootKey)
        );
        for index in [0, 1, 32, 33, 45, 46, 92] {
            let mut tampered = wrapped.clone();
            tampered[index] ^= 1;
            assert_eq!(
                block_on(protector.unwrap("kek-v1", &tampered, b"context")).err(),
                Some(ProtectorError::Rejected),
                "byte {index}"
            );
        }
        assert_eq!(
            block_on(protector.unwrap("kek-v1", &wrapped[..92], b"context")).err(),
            Some(ProtectorError::Rejected)
        );
        // Every wrap draws its own salt (its own one-time key) and nonce.
        let again = block_on(protector.wrap("kek-v1", &key, b"context")).unwrap();
        assert_ne!(wrapped[1..33], again[1..33]);
        assert_ne!(wrapped[33..45], again[33..45]);
        assert_ne!(wrapped, again);
        // Rotation: the same data key rewrapped under the next KEK version.
        let rewrapped = block_on(protector.wrap("kek-v2", &unwrapped, b"context")).unwrap();
        assert_eq!(
            block_on(protector.unwrap("kek-v2", &rewrapped, b"context"))
                .unwrap()
                .expose(),
            key.expose()
        );
    }

    #[test]
    fn many_wraps_never_share_a_salt_or_nonce() {
        let protector = kek::SoftwareKekProtector::parse(&format!("kek-v1={KEK_A}")).unwrap();
        let key = DataKey::generate().unwrap();
        let mut seen = std::collections::HashSet::new();
        for _ in 0..2000 {
            let wrapped = block_on(protector.wrap("kek-v1", &key, b"context")).unwrap();
            assert!(seen.insert(wrapped[1..45].to_vec()));
        }
    }

    #[test]
    fn wrapped_keys_unwrap_only_under_their_root_and_context() {
        let protector = TestSoftwareProtector::generate(&["root-a", "root-b"]);
        let key = DataKey::generate().unwrap();
        let wrapped = block_on(protector.wrap("root-a", &key, b"context")).unwrap();
        assert_eq!(wrapped.len(), 72);
        let unwrapped = block_on(protector.unwrap("root-a", &wrapped, b"context")).unwrap();
        assert_eq!(unwrapped.expose(), key.expose());
        assert_eq!(
            block_on(protector.unwrap("root-b", &wrapped, b"context")).err(),
            Some(ProtectorError::Rejected)
        );
        assert_eq!(
            block_on(protector.unwrap("root-a", &wrapped, b"another")).err(),
            Some(ProtectorError::Rejected)
        );
        assert_eq!(
            block_on(protector.unwrap("root-c", &wrapped, b"context")).err(),
            Some(ProtectorError::UnknownRootKey)
        );
        let mut tampered = wrapped.clone();
        tampered[30] ^= 1;
        assert_eq!(
            block_on(protector.unwrap("root-a", &tampered, b"context")).err(),
            Some(ProtectorError::Rejected)
        );
        protector.set_available(false);
        assert_eq!(
            block_on(protector.wrap("root-a", &key, b"context")).err(),
            Some(ProtectorError::Unavailable)
        );
        assert_eq!(protector.kind(), software::KIND);
    }
}
