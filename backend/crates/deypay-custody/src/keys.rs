//! Restricted key-import formats and the key-to-address check.
//!
//! Only these declared encodings are accepted, each for one algorithm; the
//! caller states the format, nothing is guessed. A provider's key encoding is
//! accepted only once it is verified against that provider's documentation
//! and sandbox; OnSwitch's is not (see docs/engineering/CUSTODY.md).

use crate::secret::SecretKey;
use deypay_domain::custody::KeyAlgorithm;
use deypay_domain::wallet::ChainFamily;
use k256::elliptic_curve::sec1::ToEncodedPoint;
use sha3::{Digest, Keccak256};
use std::fmt;
use zeroize::Zeroizing;

/// A declared private-key encoding.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyFormat {
    /// A secp256k1 scalar as 64 hexadecimal digits, optionally `0x`-prefixed:
    /// the usual EVM account export.
    Secp256k1Hex,
    /// A 64-byte Solana keypair (Ed25519 seed, then its public key) in
    /// base58: the usual Solana wallet export. The embedded public key must
    /// match the seed.
    SolanaKeypairBase58,
    /// A 32-byte Ed25519 seed as 64 hexadecimal digits, optionally
    /// `0x`-prefixed. OnSwitch returns one such key per wallet
    /// (`POST /wallet/create`, `POST /wallet/export`); whether it is also the
    /// seed of the wallet's Solana address is not documented, so it is
    /// accepted for Solana only when it derives exactly that address.
    Ed25519SeedHex,
}

impl KeyFormat {
    pub const fn algorithm(self) -> KeyAlgorithm {
        match self {
            Self::Secp256k1Hex => KeyAlgorithm::Secp256k1,
            Self::SolanaKeypairBase58 | Self::Ed25519SeedHex => KeyAlgorithm::Ed25519,
        }
    }
}

/// Why key material was refused. Never carries the material.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyError {
    /// Not the declared encoding.
    Format,
    /// The key's algorithm is not the network's.
    Algorithm,
    /// Not a valid private key for its curve (zero or out of range).
    InvalidScalar,
    /// A keypair whose public half does not belong to its seed.
    KeypairMismatch,
    /// The key does not control the stated address.
    AddressMismatch,
    /// The stated address is not a canonical address of the network.
    Address,
}

impl fmt::Display for KeyError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::Format => "the key is not in the declared format",
            Self::Algorithm => "the key algorithm does not match the network",
            Self::InvalidScalar => "the key is not a valid private key",
            Self::KeypairMismatch => "the keypair's public key does not match its seed",
            Self::AddressMismatch => "the key does not control the address",
            Self::Address => "the address is not a canonical address of the network",
        })
    }
}

/// Decodes key text in its declared format. The text itself is the caller's
/// to zero; nothing here copies it beyond zeroed buffers.
pub fn parse_key(format: KeyFormat, text: &str) -> Result<SecretKey, KeyError> {
    match format {
        KeyFormat::Secp256k1Hex => {
            let digits = text.strip_prefix("0x").unwrap_or(text);
            if digits.len() != 64 {
                return Err(KeyError::Format);
            }
            let mut scalar = Zeroizing::new([0u8; 32]);
            hex::decode_to_slice(digits, scalar.as_mut_slice()).map_err(|_| KeyError::Format)?;
            let key = SecretKey::take(&mut scalar);
            secp256k1_public(&key)?;
            Ok(key)
        }
        KeyFormat::Ed25519SeedHex => {
            let digits = text.strip_prefix("0x").unwrap_or(text);
            if digits.len() != 64 {
                return Err(KeyError::Format);
            }
            let mut seed = Zeroizing::new([0u8; 32]);
            hex::decode_to_slice(digits, seed.as_mut_slice()).map_err(|_| KeyError::Format)?;
            Ok(SecretKey::take(&mut seed))
        }
        KeyFormat::SolanaKeypairBase58 => {
            let mut keypair = Zeroizing::new([0u8; 64]);
            let decoded = bs58::decode(text)
                .onto(keypair.as_mut_slice())
                .map_err(|_| KeyError::Format)?;
            if decoded != 64 {
                return Err(KeyError::Format);
            }
            let mut seed = Zeroizing::new([0u8; 32]);
            seed.copy_from_slice(&keypair[..32]);
            let key = SecretKey::take(&mut seed);
            if ed25519_public(&key) != keypair[32..] {
                return Err(KeyError::KeypairMismatch);
            }
            Ok(key)
        }
    }
}

/// The canonical address the key controls on a network of this family.
pub fn address_of(
    family: ChainFamily,
    algorithm: KeyAlgorithm,
    key: &SecretKey,
) -> Result<String, KeyError> {
    if KeyAlgorithm::for_family(family) != algorithm {
        return Err(KeyError::Algorithm);
    }
    match algorithm {
        KeyAlgorithm::Ed25519 => Ok(bs58::encode(ed25519_public(key)).into_string()),
        KeyAlgorithm::Secp256k1 => {
            let point = secp256k1_public(key)?;
            let digest = Keccak256::digest(&point.as_bytes()[1..]);
            Ok(format!("0x{}", hex::encode(&digest[12..])))
        }
    }
}

/// Checks that the key controls `address` on a network of this family and
/// returns the address in canonical form.
pub fn verify_controls(
    family: ChainFamily,
    algorithm: KeyAlgorithm,
    address: &str,
    key: &SecretKey,
) -> Result<String, KeyError> {
    if KeyAlgorithm::for_family(family) != algorithm {
        return Err(KeyError::Algorithm);
    }
    let canonical = family.canonical_address(address).ok_or(KeyError::Address)?;
    if address_of(family, algorithm, key)? != canonical {
        return Err(KeyError::AddressMismatch);
    }
    Ok(canonical)
}

fn ed25519_public(key: &SecretKey) -> [u8; 32] {
    // SigningKey zeroes its copy of the seed when dropped.
    ed25519_dalek::SigningKey::from_bytes(key.expose())
        .verifying_key()
        .to_bytes()
}

fn secp256k1_public(key: &SecretKey) -> Result<k256::EncodedPoint, KeyError> {
    // k256::SecretKey zeroes its scalar when dropped.
    let scalar =
        k256::SecretKey::from_bytes(key.expose().into()).map_err(|_| KeyError::InvalidScalar)?;
    Ok(scalar.public_key().to_encoded_point(false))
}

#[cfg(test)]
mod tests {
    use super::*;

    // Public test vectors only (never customer keys): RFC 8032 §7.1 tests 1
    // and 2, and well-known EVM vectors, cross-checked with an independent
    // Keccak-256 implementation.
    const RFC8032_TEST1_KEYPAIR: &str =
        "49W385L4rePHy6PAaQUovbD2aacgN4HsKXSMeUzRg4fmwXszN91JuMFrQRj3vMDpZuRF3ZknQBuRBoWQJEfXstMw";
    const RFC8032_TEST1_ADDRESS: &str = "FVen3X669xLzsi6N2V91DoiyzHzg1uAgqiT8jZ9nS96Z";
    const RFC8032_TEST2_ADDRESS: &str = "586Z7H2vpX9qNhN2T4e9Utugie3ogjbxzGaMtM3E6HR5";
    // Test 1's seed with test 2's public key.
    const MISMATCHED_KEYPAIR: &str =
        "49W385L4rePHy6PAaQUovbD2aacgN4HsKXSMeUzRg4fmmAKmRtx9Zv4guQziLvixpzbwmuov52LhLMddT2YyY2gT";
    const EVM_KEY_ONE: &str = "0x0000000000000000000000000000000000000000000000000000000000000001";
    const EVM_KEY_ONE_ADDRESS: &str = "0x7e5f4552091a69125d5dfcb7b8c2659029395bdf";
    const EVM_KEY_WEB3: &str = "4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318";
    const EVM_KEY_WEB3_ADDRESS: &str = "0x2C7536E3605D9C16a7a3D7b1898e529396a65c23";

    #[test]
    fn hex_ed25519_seeds_control_only_the_address_they_derive() {
        // RFC 8032 §7.1 test 1 secret key (the seed), in the OnSwitch shape.
        let seed = "0x9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60";
        let key = parse_key(KeyFormat::Ed25519SeedHex, seed).unwrap();
        assert_eq!(KeyFormat::Ed25519SeedHex.algorithm(), KeyAlgorithm::Ed25519);
        assert_eq!(
            verify_controls(
                ChainFamily::Solana,
                KeyAlgorithm::Ed25519,
                RFC8032_TEST1_ADDRESS,
                &key
            ),
            Ok(RFC8032_TEST1_ADDRESS.to_owned())
        );
        assert_eq!(
            verify_controls(
                ChainFamily::Solana,
                KeyAlgorithm::Ed25519,
                RFC8032_TEST2_ADDRESS,
                &key
            ),
            Err(KeyError::AddressMismatch)
        );
        for bad in [
            &seed[..65],
            "0xzz61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
            "",
        ] {
            assert_eq!(
                parse_key(KeyFormat::Ed25519SeedHex, bad).err(),
                Some(KeyError::Format)
            );
        }
    }

    #[test]
    fn solana_keypairs_derive_their_rfc8032_addresses() {
        let key = parse_key(KeyFormat::SolanaKeypairBase58, RFC8032_TEST1_KEYPAIR).unwrap();
        assert_eq!(
            hex::encode(ed25519_public(&key)),
            "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
        );
        assert_eq!(
            verify_controls(
                ChainFamily::Solana,
                KeyAlgorithm::Ed25519,
                RFC8032_TEST1_ADDRESS,
                &key
            ),
            Ok(RFC8032_TEST1_ADDRESS.to_owned())
        );
        assert_eq!(
            verify_controls(
                ChainFamily::Solana,
                KeyAlgorithm::Ed25519,
                RFC8032_TEST2_ADDRESS,
                &key
            ),
            Err(KeyError::AddressMismatch)
        );
    }

    #[test]
    fn evm_keys_derive_their_known_addresses() {
        let one = parse_key(KeyFormat::Secp256k1Hex, EVM_KEY_ONE).unwrap();
        assert_eq!(
            address_of(ChainFamily::Evm, KeyAlgorithm::Secp256k1, &one),
            Ok(EVM_KEY_ONE_ADDRESS.to_owned())
        );
        let web3 = parse_key(KeyFormat::Secp256k1Hex, EVM_KEY_WEB3).unwrap();
        // A checksummed address is accepted and returned canonical.
        assert_eq!(
            verify_controls(
                ChainFamily::Evm,
                KeyAlgorithm::Secp256k1,
                EVM_KEY_WEB3_ADDRESS,
                &web3
            ),
            Ok(EVM_KEY_WEB3_ADDRESS.to_ascii_lowercase())
        );
        assert_eq!(
            verify_controls(
                ChainFamily::Evm,
                KeyAlgorithm::Secp256k1,
                EVM_KEY_ONE_ADDRESS,
                &web3
            ),
            Err(KeyError::AddressMismatch)
        );
    }

    #[test]
    fn a_key_is_never_assumed_to_serve_another_family() {
        let solana = parse_key(KeyFormat::SolanaKeypairBase58, RFC8032_TEST1_KEYPAIR).unwrap();
        let evm = parse_key(KeyFormat::Secp256k1Hex, EVM_KEY_ONE).unwrap();
        assert_eq!(
            address_of(ChainFamily::Evm, KeyAlgorithm::Ed25519, &solana),
            Err(KeyError::Algorithm)
        );
        assert_eq!(
            address_of(ChainFamily::Solana, KeyAlgorithm::Secp256k1, &evm),
            Err(KeyError::Algorithm)
        );
        assert_eq!(
            verify_controls(
                ChainFamily::Solana,
                KeyAlgorithm::Ed25519,
                EVM_KEY_ONE_ADDRESS,
                &solana
            ),
            Err(KeyError::Address)
        );
    }

    #[test]
    fn malformed_or_invalid_material_is_refused() {
        for text in [
            "",
            "0x",
            "01",
            &EVM_KEY_ONE[..65],
            &format!("{EVM_KEY_ONE}00"),
            &format!(" {EVM_KEY_WEB3}"),
            "zz0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318",
        ] {
            assert_eq!(
                parse_key(KeyFormat::Secp256k1Hex, text).err(),
                Some(KeyError::Format),
                "{text:?}"
            );
        }
        // Zero and the curve order are not private keys.
        for scalar in [
            "0000000000000000000000000000000000000000000000000000000000000000",
            "fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141",
        ] {
            assert_eq!(
                parse_key(KeyFormat::Secp256k1Hex, scalar).err(),
                Some(KeyError::InvalidScalar)
            );
        }
        for text in [
            "",
            RFC8032_TEST1_ADDRESS,
            &RFC8032_TEST1_KEYPAIR[..80],
            &format!("{RFC8032_TEST1_KEYPAIR}1"),
            "0OIl",
        ] {
            assert_eq!(
                parse_key(KeyFormat::SolanaKeypairBase58, text).err(),
                Some(KeyError::Format),
                "{text:?}"
            );
        }
        assert_eq!(
            parse_key(KeyFormat::SolanaKeypairBase58, MISMATCHED_KEYPAIR).err(),
            Some(KeyError::KeypairMismatch)
        );
    }

    #[test]
    fn errors_name_no_material() {
        for error in [
            KeyError::Format,
            KeyError::Algorithm,
            KeyError::InvalidScalar,
            KeyError::KeypairMismatch,
            KeyError::AddressMismatch,
            KeyError::Address,
        ] {
            let text = error.to_string();
            assert!(
                !text.contains("4c0883") && !text.contains("49W385"),
                "{text}"
            );
        }
        assert_eq!(KeyFormat::Secp256k1Hex.algorithm(), KeyAlgorithm::Secp256k1);
        assert_eq!(
            KeyFormat::SolanaKeypairBase58.algorithm(),
            KeyAlgorithm::Ed25519
        );
    }
}
