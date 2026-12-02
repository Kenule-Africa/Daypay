//! The root-key protector: the only component that can wrap or unwrap a data
//! key. Root keys live in the protector (a KMS or HSM) and never in this
//! process's configuration, the database or its backups.
//!
//! No production protector is integrated in this build: selecting one is an
//! owner decision recorded in docs/engineering/BLOCKERS.md, and until it is
//! made the custody signer refuses to start (fail closed). There is no
//! environment-variable or file master-key fallback.

use crate::secret::DataKey;
use std::convert::Infallible;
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
}

impl fmt::Display for ProtectorSelectionError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::NotConfigured => "CUSTODY_KEY_PROTECTOR is not set; custody stays disabled",
            Self::TestProtectorRefused => {
                "the test-only software key protector can never be selected; custody stays disabled"
            }
            Self::Unavailable => {
                "no production root-key protector (KMS or HSM) is integrated in this build; custody stays disabled"
            }
        })
    }
}

/// Selects the production protector named by `CUSTODY_KEY_PROTECTOR`. None
/// is integrated yet, so every value fails closed; the result type makes a
/// successful selection impossible until one is.
pub fn select_production_protector(
    value: Option<&str>,
) -> Result<Infallible, ProtectorSelectionError> {
    match value.map(str::trim) {
        None | Some("") => Err(ProtectorSelectionError::NotConfigured),
        Some(name) if name.to_ascii_lowercase().contains("test") => {
            Err(ProtectorSelectionError::TestProtectorRefused)
        }
        Some(_) => Err(ProtectorSelectionError::Unavailable),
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

    #[test]
    fn no_configuration_selects_a_protector() {
        for value in [None, Some(""), Some("  ")] {
            assert_eq!(
                select_production_protector(value).err(),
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
                select_production_protector(Some(value)).err(),
                Some(ProtectorSelectionError::TestProtectorRefused),
                "{value}"
            );
        }
        for value in ["AWS_KMS", "HSM", "ENV", "FILE", "plaintext"] {
            assert_eq!(
                select_production_protector(Some(value)).err(),
                Some(ProtectorSelectionError::Unavailable),
                "{value}"
            );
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
