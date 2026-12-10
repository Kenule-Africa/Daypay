//! Authenticated encryption of administrator TOTP secrets (DEC-045).
//!
//! The key is a 256-bit value read from the admin process's protected key
//! file and never reaches PostgreSQL. A stored secret is
//! `nonce (12) || AES-256-GCM ciphertext+tag`, with the key reference bound
//! as associated data, so a database reader learns nothing and a row cannot
//! be decrypted under a different key reference.
use aes_gcm::Aes256Gcm;
use aes_gcm::aead::{Aead, KeyInit, Payload};
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

const NONCE: usize = 12;
const CONTEXT: &str = "deypay-admin-mfa-v1";

pub struct MfaSealer {
    key: Zeroizing<[u8; 32]>,
    reference: String,
}

impl MfaSealer {
    pub fn new(key: Zeroizing<[u8; 32]>) -> Self {
        // A non-secret fingerprint identifies the key, supporting rotation.
        let fingerprint = Sha256::new()
            .chain_update(CONTEXT.as_bytes())
            .chain_update(b"\n")
            .chain_update(key.as_slice())
            .finalize();
        let reference = format!("aes256gcm:{}", hex::encode(&fingerprint[..8]));
        Self { key, reference }
    }

    /// Reads the hex key from the file named by `DEYPAY_ADMIN_MFA_KEY_FILE`.
    pub fn from_env() -> Result<Self, &'static str> {
        let path = std::env::var_os("DEYPAY_ADMIN_MFA_KEY_FILE").ok_or("Missing MFA key mount")?;
        let encoded =
            Zeroizing::new(std::fs::read_to_string(path).map_err(|_| "Cannot read MFA key")?);
        let mut key = Zeroizing::new([0u8; 32]);
        hex::decode_to_slice(encoded.trim_end(), key.as_mut()).map_err(|_| "Invalid MFA key")?;
        if key.iter().all(|b| *b == 0) {
            return Err("Invalid MFA key");
        }
        Ok(Self::new(key))
    }

    pub fn reference(&self) -> &str {
        &self.reference
    }

    fn cipher(&self) -> Aes256Gcm {
        Aes256Gcm::new(aes_gcm::Key::<Aes256Gcm>::from_slice(self.key.as_slice()))
    }

    fn aad(&self) -> Vec<u8> {
        format!("{CONTEXT}\n{}", self.reference).into_bytes()
    }

    pub fn seal(&self, secret: &[u8]) -> Result<Vec<u8>, &'static str> {
        let mut nonce = [0u8; NONCE];
        getrandom::getrandom(&mut nonce).map_err(|_| "Randomness unavailable")?;
        let aad = self.aad();
        let sealed = self
            .cipher()
            .encrypt(
                aes_gcm::Nonce::from_slice(&nonce),
                Payload {
                    msg: secret,
                    aad: &aad,
                },
            )
            .map_err(|_| "Cannot protect the secret")?;
        Ok([nonce.as_slice(), sealed.as_slice()].concat())
    }

    /// None when the reference names another key or the ciphertext was altered.
    pub fn open(&self, reference: &str, sealed: &[u8]) -> Option<Zeroizing<Vec<u8>>> {
        if reference != self.reference || sealed.len() <= NONCE + 16 {
            return None;
        }
        let (nonce, body) = sealed.split_at(NONCE);
        let aad = self.aad();
        self.cipher()
            .decrypt(
                aes_gcm::Nonce::from_slice(nonce),
                Payload {
                    msg: body,
                    aad: &aad,
                },
            )
            .ok()
            .map(Zeroizing::new)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sealed_secrets_round_trip_only_under_the_same_key() {
        let sealer = MfaSealer::new(Zeroizing::new([7u8; 32]));
        let other = MfaSealer::new(Zeroizing::new([8u8; 32]));
        assert_ne!(sealer.reference(), other.reference());
        let secret = b"12345678901234567890";
        let sealed = sealer.seal(secret).unwrap();
        assert!(!sealed.windows(secret.len()).any(|w| w == secret));
        assert_ne!(sealed, sealer.seal(secret).unwrap(), "nonces are fresh");
        assert_eq!(
            sealer.open(sealer.reference(), &sealed).unwrap().as_slice(),
            secret
        );
        assert!(other.open(sealer.reference(), &sealed).is_none());
        assert!(sealer.open(other.reference(), &sealed).is_none());
        let mut tampered = sealed.clone();
        *tampered.last_mut().unwrap() ^= 1;
        assert!(sealer.open(sealer.reference(), &tampered).is_none());
        assert!(sealer.open(sealer.reference(), &sealed[..20]).is_none());
    }
}
