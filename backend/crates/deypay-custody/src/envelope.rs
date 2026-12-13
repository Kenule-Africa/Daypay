//! Envelope encryption of wallet keys.
//!
//! Each key record is sealed under its own random 256-bit data key (DEK).
//! New records and data-key rotations use AES-256-GCM (owner decision of
//! 2026-12-03): a fresh DEK per record version, a random 96-bit nonce and a
//! 128-bit tag. Because a DEK seals exactly one record version, no AES-GCM key
//! ever encrypts under two nonces, whatever the randomness: nonce reuse is
//! impossible by construction, not merely improbable. Records sealed earlier
//! with XChaCha20-Poly1305 (192-bit nonce) keep opening under their declared
//! cipher until a data-key rotation moves them to AES-256-GCM; a stored
//! ciphertext is never reinterpreted under another cipher.
//!
//! The associated data binds the ciphertext to its record, customer, network,
//! address, algorithm, encryption version and (for AES-256-GCM) the cipher,
//! so a ciphertext moved to another record, or replayed under another version
//! or cipher, fails authentication. The DEK is stored only wrapped by the
//! root-key protector, bound to the record, version and root key by the wrap
//! context.

use crate::policy::{CustomerId, KeyAlgorithm, NetworkId, RootKeyId, WalletKeyId};
use crate::secret::{DataKey, RandomnessUnavailable, SecretKey, random};
use aes_gcm::Aes256Gcm;
use chacha20poly1305::aead::{AeadInPlace, KeyInit};
use chacha20poly1305::{Key, XChaCha20Poly1305, XNonce};
use zeroize::Zeroizing;

const KEY_CONTEXT: &[u8] = b"deypay/custody/wallet-key/v1\0";
const KEY_CONTEXT_V2: &[u8] = b"deypay/custody/wallet-key/v2\0";
const WRAP_CONTEXT: &[u8] = b"deypay/custody/data-key/v1\0";
const TAG_LENGTH: usize = 16;

/// The record cipher declared in `custody.wallet_keys.cipher`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Cipher {
    /// The first custody release's cipher; still opened, never used to seal.
    XChaCha20Poly1305,
    /// The cipher of every new seal.
    Aes256Gcm,
}

impl Cipher {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::XChaCha20Poly1305 => "XCHACHA20POLY1305",
            Self::Aes256Gcm => "AES256GCM",
        }
    }

    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "XCHACHA20POLY1305" => Some(Self::XChaCha20Poly1305),
            "AES256GCM" => Some(Self::Aes256Gcm),
            _ => None,
        }
    }

    pub const fn nonce_length(self) -> usize {
        match self {
            Self::XChaCha20Poly1305 => 24,
            Self::Aes256Gcm => 12,
        }
    }

    /// The cipher of a stored record: the declared one when the interface
    /// returns it, else the one its nonce length identifies. The database
    /// constraint `wallet_key_envelope` binds each cipher to its nonce
    /// length, so both always agree; a disagreement is malformed data.
    pub fn of_stored(declared: Option<&str>, nonce: &[u8]) -> Result<Self, EnvelopeError> {
        let by_length = match nonce.len() {
            24 => Self::XChaCha20Poly1305,
            12 => Self::Aes256Gcm,
            _ => return Err(EnvelopeError::Malformed),
        };
        match declared {
            None => Ok(by_length),
            Some(text) if Self::parse(text) == Some(by_length) => Ok(by_length),
            Some(_) => Err(EnvelopeError::Malformed),
        }
    }
}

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
        self.encode(KEY_CONTEXT, None)
    }

    /// The associated data of an AES-256-GCM record, which also binds the
    /// cipher's name.
    pub fn associated_data_v2(&self, cipher: Cipher) -> Vec<u8> {
        self.encode(KEY_CONTEXT_V2, Some(cipher))
    }

    fn encode(&self, context: &[u8], cipher: Option<Cipher>) -> Vec<u8> {
        let mut data = Vec::with_capacity(context.len() + 48 + 4 + 32 + 4 + 20);
        data.extend_from_slice(context);
        data.extend_from_slice(self.record.get().as_bytes());
        data.extend_from_slice(self.customer.get().as_bytes());
        data.extend_from_slice(self.network.get().as_bytes());
        push_text(&mut data, self.algorithm.as_str());
        push_text(&mut data, &self.address);
        data.extend_from_slice(&self.encryption_version.to_be_bytes());
        if let Some(cipher) = cipher {
            push_text(&mut data, cipher.as_str());
        }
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

/// A sealed key: its cipher, the nonce and the ciphertext with its tag.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SealedKey {
    pub cipher: Cipher,
    pub nonce: Vec<u8>,
    pub ciphertext: Vec<u8>,
}

/// Sealing or opening failed. Never carries key material.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EnvelopeError {
    /// Authentication failed: tampered data, another binding or another DEK.
    Authentication,
    /// The stored nonce or ciphertext has the wrong length, or the declared
    /// cipher does not match it.
    Malformed,
    /// No random nonce could be drawn.
    Randomness,
}

impl From<RandomnessUnavailable> for EnvelopeError {
    fn from(_: RandomnessUnavailable) -> Self {
        Self::Randomness
    }
}

/// Seals `secret` under `key` with AES-256-GCM. The caller passes a freshly
/// generated DEK used for nothing else.
pub fn seal(
    key: &DataKey,
    binding: &KeyBinding,
    secret: &SecretKey,
) -> Result<SealedKey, EnvelopeError> {
    seal_bytes(
        key,
        &binding.associated_data_v2(Cipher::Aes256Gcm),
        secret.expose(),
    )
}

pub(crate) fn seal_bytes(
    key: &DataKey,
    context: &[u8],
    plaintext: &[u8],
) -> Result<SealedKey, EnvelopeError> {
    let nonce = random::<12>()?;
    let cipher = Aes256Gcm::new(aes_gcm::Key::<Aes256Gcm>::from_slice(key.expose()));
    // Sized for the tag, so the buffer never reallocates and leaves a copy.
    let mut buffer = Zeroizing::new(Vec::with_capacity(plaintext.len() + TAG_LENGTH));
    buffer.extend_from_slice(plaintext);
    cipher
        .encrypt_in_place(aes_gcm::Nonce::from_slice(&nonce), context, &mut *buffer)
        .map_err(|_| EnvelopeError::Authentication)?;
    Ok(SealedKey {
        cipher: Cipher::Aes256Gcm,
        nonce: nonce.to_vec(),
        ciphertext: buffer.to_vec(),
    })
}

/// Opens a sealed key under its declared cipher.
pub fn open(
    key: &DataKey,
    binding: &KeyBinding,
    sealed: &SealedKey,
) -> Result<SecretKey, EnvelopeError> {
    if sealed.ciphertext.len() != 32 + TAG_LENGTH
        || sealed.nonce.len() != sealed.cipher.nonce_length()
    {
        return Err(EnvelopeError::Malformed);
    }
    let mut buffer = Zeroizing::new(sealed.ciphertext.clone());
    let opened = match sealed.cipher {
        Cipher::XChaCha20Poly1305 => XChaCha20Poly1305::new(Key::from_slice(key.expose()))
            .decrypt_in_place(
                XNonce::from_slice(&sealed.nonce),
                &binding.associated_data(),
                &mut *buffer,
            ),
        Cipher::Aes256Gcm => Aes256Gcm::new(aes_gcm::Key::<Aes256Gcm>::from_slice(key.expose()))
            .decrypt_in_place(
                aes_gcm::Nonce::from_slice(&sealed.nonce),
                &binding.associated_data_v2(Cipher::Aes256Gcm),
                &mut *buffer,
            ),
    };
    opened.map_err(|_| EnvelopeError::Authentication)?;
    let mut plaintext = Zeroizing::new([0u8; 32]);
    plaintext.copy_from_slice(&buffer);
    Ok(SecretKey::take(&mut plaintext))
}

/// A stored envelope, checked for its cipher and lengths.
pub fn stored(
    declared_cipher: Option<&str>,
    nonce: Vec<u8>,
    ciphertext: Vec<u8>,
) -> Result<SealedKey, EnvelopeError> {
    Ok(SealedKey {
        cipher: Cipher::of_stored(declared_cipher, &nonce)?,
        nonce,
        ciphertext,
    })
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

    /// A record sealed by the first custody release (XChaCha20-Poly1305 and
    /// the v1 associated data), built here exactly as that release did.
    fn legacy_seal(key: &DataKey, binding: &KeyBinding) -> SealedKey {
        let nonce = random::<24>().unwrap();
        let mut buffer = [0x42u8; 32].to_vec();
        XChaCha20Poly1305::new(Key::from_slice(key.expose()))
            .encrypt_in_place(
                XNonce::from_slice(&nonce),
                &binding.associated_data(),
                &mut buffer,
            )
            .unwrap();
        SealedKey {
            cipher: Cipher::XChaCha20Poly1305,
            nonce: nonce.to_vec(),
            ciphertext: buffer,
        }
    }

    #[test]
    fn new_seals_are_aes_256_gcm_with_96_bit_nonces_and_128_bit_tags() {
        let data_key = DataKey::generate().unwrap();
        let sealed = seal(&data_key, &binding(), &secret()).unwrap();
        assert_eq!(sealed.cipher, Cipher::Aes256Gcm);
        assert_eq!(sealed.nonce.len(), 12);
        assert_eq!(sealed.ciphertext.len(), 32 + 16);
        assert_ne!(&sealed.ciphertext[..32], &[0x42u8; 32]);
        assert_eq!(
            open(&data_key, &binding(), &sealed).unwrap().expose(),
            &[0x42u8; 32]
        );
    }

    #[test]
    fn a_sealed_key_opens_only_under_its_own_binding_and_key() {
        let data_key = DataKey::generate().unwrap();
        let sealed = seal(&data_key, &binding(), &secret()).unwrap();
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
    }

    #[test]
    fn a_ciphertext_is_never_reinterpreted_under_another_cipher() {
        let data_key = DataKey::generate().unwrap();
        let legacy = legacy_seal(&data_key, &binding());
        // The declared cipher opens it; it never opens as AES-256-GCM.
        assert_eq!(
            open(&data_key, &binding(), &legacy).unwrap().expose(),
            &[0x42u8; 32]
        );
        let relabelled = SealedKey {
            cipher: Cipher::Aes256Gcm,
            ..legacy.clone()
        };
        assert_eq!(
            open(&data_key, &binding(), &relabelled).err(),
            Some(EnvelopeError::Malformed)
        );
        let fresh = seal(&data_key, &binding(), &secret()).unwrap();
        let mislabelled = SealedKey {
            cipher: Cipher::XChaCha20Poly1305,
            ..fresh
        };
        assert_eq!(
            open(&data_key, &binding(), &mislabelled).err(),
            Some(EnvelopeError::Malformed)
        );
    }

    #[test]
    fn stored_envelopes_must_agree_with_their_declared_cipher() {
        assert_eq!(
            stored(Some("AES256GCM"), vec![0; 12], vec![0; 48]).map(|s| s.cipher),
            Ok(Cipher::Aes256Gcm)
        );
        assert_eq!(
            stored(Some("XCHACHA20POLY1305"), vec![0; 24], vec![0; 48]).map(|s| s.cipher),
            Ok(Cipher::XChaCha20Poly1305)
        );
        assert_eq!(
            stored(None, vec![0; 24], vec![0; 48]).map(|s| s.cipher),
            Ok(Cipher::XChaCha20Poly1305)
        );
        for (declared, length) in [
            (Some("AES256GCM"), 24),
            (Some("XCHACHA20POLY1305"), 12),
            (Some("CHACHA20"), 12),
            (None, 16),
            (None, 0),
        ] {
            assert_eq!(
                stored(declared, vec![0; length], vec![0; 48]).err(),
                Some(EnvelopeError::Malformed),
                "{declared:?} {length}"
            );
        }
    }

    #[test]
    fn every_seal_uses_a_fresh_nonce() {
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
        assert_ne!(
            base.associated_data_v2(Cipher::Aes256Gcm),
            moved.associated_data_v2(Cipher::Aes256Gcm)
        );
        assert_ne!(
            base.associated_data(),
            base.associated_data_v2(Cipher::Aes256Gcm)
        );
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
        assert!(
            base.associated_data_v2(Cipher::Aes256Gcm)
                .starts_with(KEY_CONTEXT_V2)
        );
    }
}
