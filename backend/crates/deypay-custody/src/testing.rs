//! TEST ONLY. A chain signer standing in for the absent chain transaction
//! builders, so automated tests exercise the real signing gate, decryption
//! and single-use consumption. It signs the authorization's binding digest,
//! which no chain accepts as a transaction. Compiled only for unit tests or
//! with the `test-key-protector` feature, which no release build enables.

use crate::secret::SecretKey;
use crate::vault::{ChainSigner, ChainSignerError, SigningIntent};
use deypay_shared::types::wallet::ChainFamily;
use ed25519_dalek::Signer;

pub struct BindingDigestTestSigner;

impl ChainSigner for BindingDigestTestSigner {
    fn family(&self) -> ChainFamily {
        ChainFamily::Solana
    }

    async fn sign(
        &self,
        intent: &SigningIntent,
        key: &SecretKey,
    ) -> Result<Vec<u8>, ChainSignerError> {
        if intent.chain_family != ChainFamily::Solana {
            return Err(ChainSignerError(
                "the test signer signs only Solana intents",
            ));
        }
        let signing_key = ed25519_dalek::SigningKey::from_bytes(key.expose());
        Ok(signing_key
            .sign(intent.binding_digest.as_bytes())
            .to_bytes()
            .to_vec())
    }
}
