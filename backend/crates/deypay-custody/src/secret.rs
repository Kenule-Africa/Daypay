//! Secret material. Never printed, never cloned, zeroed when dropped.

use std::fmt;
use zeroize::Zeroizing;

/// A wallet private key: a 32-byte Ed25519 seed or secp256k1 scalar.
pub struct SecretKey {
    bytes: Zeroizing<[u8; 32]>,
}

impl SecretKey {
    /// Takes the key out of `source`, which is zeroed.
    pub(crate) fn take(source: &mut [u8; 32]) -> Self {
        let mut bytes = Zeroizing::new([0u8; 32]);
        bytes.copy_from_slice(source);
        zeroize::Zeroize::zeroize(source);
        Self { bytes }
    }

    pub(crate) fn expose(&self) -> &[u8; 32] {
        &self.bytes
    }
}

impl fmt::Debug for SecretKey {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("SecretKey(redacted)")
    }
}

/// A data-encryption key (DEK): 32 random bytes sealing one key record.
pub struct DataKey {
    bytes: Zeroizing<[u8; 32]>,
}

impl DataKey {
    /// A fresh key from the operating system's random source.
    pub fn generate() -> Result<Self, RandomnessUnavailable> {
        let mut bytes = Zeroizing::new([0u8; 32]);
        getrandom::getrandom(bytes.as_mut_slice()).map_err(|_| RandomnessUnavailable)?;
        Ok(Self { bytes })
    }

    /// Takes an unwrapped key out of `source`, which is zeroed.
    pub(crate) fn take(source: &mut [u8]) -> Option<Self> {
        if source.len() != 32 {
            zeroize::Zeroize::zeroize(source);
            return None;
        }
        let mut bytes = Zeroizing::new([0u8; 32]);
        bytes.copy_from_slice(source);
        zeroize::Zeroize::zeroize(source);
        Some(Self { bytes })
    }

    pub(crate) fn expose(&self) -> &[u8; 32] {
        &self.bytes
    }
}

impl fmt::Debug for DataKey {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("DataKey(redacted)")
    }
}

/// Key text as a provider delivered it (for example OnSwitch's hex private
/// key): printable ASCII, at most 256 characters, zeroed when dropped and
/// never printed.
pub struct SecretText(Zeroizing<String>);

impl SecretText {
    pub(crate) fn new(text: Zeroizing<String>) -> Option<Self> {
        (!text.is_empty() && text.len() <= 256 && text.bytes().all(|byte| byte.is_ascii_graphic()))
            .then_some(Self(text))
    }

    pub(crate) fn expose(&self) -> &str {
        self.0.as_str()
    }
}

impl fmt::Debug for SecretText {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("SecretText(redacted)")
    }
}

/// The operating system's random source failed; nothing was generated.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RandomnessUnavailable;

/// Random bytes for nonces.
pub(crate) fn random<const N: usize>() -> Result<[u8; N], RandomnessUnavailable> {
    let mut bytes = [0u8; N];
    getrandom::getrandom(&mut bytes).map_err(|_| RandomnessUnavailable)?;
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn secrets_never_print_and_their_sources_are_cleared() {
        let mut source = [7u8; 32];
        let key = SecretKey::take(&mut source);
        assert_eq!(source, [0u8; 32]);
        assert_eq!(key.expose(), &[7u8; 32]);
        assert_eq!(format!("{key:?}"), "SecretKey(redacted)");

        let mut wrapped = vec![9u8; 32];
        let data_key = DataKey::take(&mut wrapped).unwrap();
        assert!(wrapped.iter().all(|byte| *byte == 0));
        assert_eq!(format!("{data_key:?}"), "DataKey(redacted)");
        let mut short = vec![1u8; 31];
        assert!(DataKey::take(&mut short).is_none());
        assert!(short.iter().all(|byte| *byte == 0));
    }

    #[test]
    fn generated_data_keys_differ() {
        let first = DataKey::generate().unwrap();
        let second = DataKey::generate().unwrap();
        assert_ne!(first.expose(), second.expose());
        assert_ne!(random::<24>().unwrap(), random::<24>().unwrap());
    }
}
