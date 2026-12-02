//! Envelope encryption of wallet keys.
//!
//! Each key record is sealed with XChaCha20-Poly1305 under its own random
//! 256-bit data key (DEK) and a random 192-bit nonce. The associated data
//! binds the ciphertext to its record, customer, network, address, algorithm
//! and encryption version, so a ciphertext moved to another record, or
//! replayed under another version, fails authentication. The DEK is stored
//! only wrapped by the root-key protector, bound to the record, version and
//! root key by the wrap context.

use crate::secret::{DataKey, RandomnessUnavailable, SecretKey, random};
use chacha20poly1305::aead::{AeadInPlace, KeyInit};
use chacha20poly1305::{Key, XChaCha20Poly1305, XNonce};
use deypay_domain::custody::{CustomerId, KeyAlgorithm, NetworkId, RootKeyId, WalletKeyId};
use zeroize::Zeroizing;

/// The cipher recorded in `custody.wallet_keys.cipher`.
pub const CIPHER: &str = "XCHACHA20POLY1305";
const KEY_CONTEXT: &[u8] = b"deypay/custody/wallet-key/v1\0";
const WRAP_CONTEXT: &[u8] = b"deypay/custody/data-key/v1\0";
const TAG_LENGTH: usize = 16;

/// Everything a sealed key is bound to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyBinding {
    pub record: WalletKeyId,
    pub customer: CustomerId,
    pub network: NetworkId,
    pub address: String,
    pub algorithm: KeyAlgorithm,
    pub encryption_version: u32,
}

impl KeyBinding {
    /// The same binding at another encryption version (data-key rotation).
    pub fn at_version(&self, encryption_version: u32) -> Self {
        Self {
            encryption_version,
            ..self.clone()
        }
    }

    /// The ciphertext's associated data: fixed-width identifiers and
    /// length-prefixed text, so no two bindings encode alike.
    pub fn associated_data(&self) -> Vec<u8> {
        let mut data = Vec::with_capacity(KEY_CONTEXT.len() + 48 + 4 + 32 + 4);
        data.extend_from_slice(KEY_CONTEXT);
        data.extend_from_slice(self.record.get().as_bytes());
        data.extend_from_slice(self.customer.get().as_bytes());
        data.extend_from_slice(self.network.get().as_bytes());
        push_text(&mut data, self.algorithm.as_str());
        push_text(&mut data, &self.address);
        data.extend_from_slice(&self.encryption_version.to_be_bytes());
        data
    }

    /// The context the root-key protector binds a wrapped DEK to.
    pub fn wrap_context(&self, root: RootKeyId) -> Vec<u8> {
        let mut data = Vec::with_capacity(WRAP_CONTEXT.len() + 36);
        data.extend_from_slice(WRAP_CONTEXT);
        data.extend_from_slice(self.record.get().as_bytes());
        data.extend_from_slice(&self.encryption_version.to_be_bytes());
        data.extend_from_slice(root.get().as_bytes());
        data
    }
}

fn push_text(data: &mut Vec<u8>, text: &str) {
    let length = u16::try_from(text.len()).unwrap_or(u16::MAX);
    data.extend_from_slice(&length.to_be_bytes());
    data.extend_from_slice(text.as_bytes());
}

/// A sealed key: the nonce and the ciphertext with its tag.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SealedKey {
    pub nonce: [u8; 24],
    pub ciphertext: Vec<u8>,
}

/// Sealing or opening failed. Never carries key material.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EnvelopeError {
    /// Authentication failed: tampered data, another binding or another DEK.
    Authentication,
    /// The stored nonce or ciphertext has the wrong length.
    Malformed,
    /// No random nonce could be drawn.
    Randomness,
}

impl From<RandomnessUnavailable> for EnvelopeError {
    fn from(_: RandomnessUnavailable) -> Self {
        Self::Randomness
    }
}

pub fn seal(
    key: &DataKey,
    binding: &KeyBinding,
    secret: &SecretKey,
) -> Result<SealedKey, EnvelopeError> {
    let nonce = random::<24>()?;
    let cipher = XChaCha20Poly1305::new(Key::from_slice(key.expose()));
    // Sized for the tag, so the buffer never reallocates and leaves a copy.
    let mut buffer = Zeroizing::new(Vec::with_capacity(32 + TAG_LENGTH));
    buffer.extend_from_slice(secret.expose());
    cipher
        .encrypt_in_place(
            XNonce::from_slice(&nonce),
            &binding.associated_data(),
            &mut *buffer,
        )
        .map_err(|_| EnvelopeError::Authentication)?;
    Ok(SealedKey {
        nonce,
        ciphertext: buffer.to_vec(),
    })
}

pub fn open(
    key: &DataKey,
    binding: &KeyBinding,
    sealed: &SealedKey,
) -> Result<SecretKey, EnvelopeError> {
    if sealed.ciphertext.len() != 32 + TAG_LENGTH {
        return Err(EnvelopeError::Malformed);
    }
    let cipher = XChaCha20Poly1305::new(Key::from_slice(key.expose()));
    let mut buffer = Zeroizing::new(sealed.ciphertext.clone());
    cipher
        .decrypt_in_place(
            XNonce::from_slice(&sealed.nonce),
            &binding.associated_data(),
            &mut *buffer,
        )
        .map_err(|_| EnvelopeError::Authentication)?;
    let mut plaintext = Zeroizing::new([0u8; 32]);
    plaintext.copy_from_slice(&buffer);
    Ok(SecretKey::take(&mut plaintext))
}

/// The stored nonce, checked for length.
pub fn stored_nonce(bytes: &[u8]) -> Result<[u8; 24], EnvelopeError> {
    bytes.try_into().map_err(|_| EnvelopeError::Malformed)
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    fn binding() -> KeyBinding {
        KeyBinding {
            record: WalletKeyId::new(Uuid::from_u128(1)),
            customer: CustomerId::new(Uuid::from_u128(2)),
            network: NetworkId::new(Uuid::from_u128(3)),
            address: "0x7e5f4552091a69125d5dfcb7b8c2659029395bdf".into(),
            algorithm: KeyAlgorithm::Secp256k1,
            encryption_version: 1,
        }
    }

    fn secret() -> SecretKey {
        let mut bytes = [0x42u8; 32];
        SecretKey::take(&mut bytes)
    }

    #[test]
    fn a_sealed_key_opens_only_under_its_own_binding_and_key() {
        let data_key = DataKey::generate().unwrap();
        let sealed = seal(&data_key, &binding(), &secret()).unwrap();
        assert_eq!(sealed.ciphertext.len(), 48);
        assert_ne!(&sealed.ciphertext[..32], &[0x42u8; 32]);
        assert_eq!(
            open(&data_key, &binding(), &sealed).unwrap().expose(),
            &[0x42u8; 32]
        );

        let base = binding();
        let others = [
            KeyBinding {
                record: WalletKeyId::new(Uuid::from_u128(9)),
                ..base.clone()
            },
            KeyBinding {
                customer: CustomerId::new(Uuid::from_u128(9)),
                ..base.clone()
            },
            KeyBinding {
                network: NetworkId::new(Uuid::from_u128(9)),
                ..base.clone()
            },
            KeyBinding {
                address: "0x2c7536e3605d9c16a7a3d7b1898e529396a65c23".into(),
                ..base.clone()
            },
            KeyBinding {
                algorithm: KeyAlgorithm::Ed25519,
                ..base.clone()
            },
            base.at_version(2),
        ];
        for other in others {
            assert_eq!(
                open(&data_key, &other, &sealed).err(),
                Some(EnvelopeError::Authentication),
                "{other:?}"
            );
        }
        let stranger = DataKey::generate().unwrap();
        assert_eq!(
            open(&stranger, &binding(), &sealed).err(),
            Some(EnvelopeError::Authentication)
        );
    }

    #[test]
    fn tampering_is_detected() {
        let data_key = DataKey::generate().unwrap();
        let sealed = seal(&data_key, &binding(), &secret()).unwrap();
        for index in [0, 31, 32, 47] {
            let mut tampered = sealed.clone();
            tampered.ciphertext[index] ^= 1;
            assert_eq!(
                open(&data_key, &binding(), &tampered).err(),
                Some(EnvelopeError::Authentication)
            );
        }
        let mut nonce = sealed.clone();
        nonce.nonce[0] ^= 1;
        assert_eq!(
            open(&data_key, &binding(), &nonce).err(),
            Some(EnvelopeError::Authentication)
        );
        let mut short = sealed.clone();
        short.ciphertext.pop();
        assert_eq!(
            open(&data_key, &binding(), &short).err(),
            Some(EnvelopeError::Malformed)
        );
        assert_eq!(stored_nonce(&[0u8; 23]), Err(EnvelopeError::Malformed));
        assert_eq!(stored_nonce(&[7u8; 24]), Ok([7u8; 24]));
    }

    #[test]
    fn every_seal_draws_a_fresh_nonce() {
        let data_key = DataKey::generate().unwrap();
        let first = seal(&data_key, &binding(), &secret()).unwrap();
        let second = seal(&data_key, &binding(), &secret()).unwrap();
        assert_ne!(first.nonce, second.nonce);
        assert_ne!(first.ciphertext, second.ciphertext);
    }

    #[test]
    fn bindings_encode_unambiguously() {
        let base = binding();
        let moved = KeyBinding {
            address: format!("{}0", &base.address[..41]),
            ..base.clone()
        };
        assert_ne!(base.associated_data(), moved.associated_data());
        let root = RootKeyId::new(Uuid::from_u128(5));
        assert_ne!(
            base.wrap_context(root),
            base.at_version(2).wrap_context(root)
        );
        assert_ne!(
            base.wrap_context(root),
            base.wrap_context(RootKeyId::new(Uuid::from_u128(6)))
        );
        assert!(base.associated_data().starts_with(KEY_CONTEXT));
    }
}
