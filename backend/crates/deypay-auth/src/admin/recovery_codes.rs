//! Single-use recovery codes issued with a confirmed authenticator. Each is
//! ten symbols from a 32-symbol alphabet without look-alikes (50 bits),
//! shown once as `XXXXX-XXXXX`; only a domain-separated SHA-256 digest is
//! stored, and five wrong codes in one session lock the account.
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

pub const COUNT: usize = 10;
const LENGTH: usize = 10;
const ALPHABET: &[u8; 32] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";

pub fn generate() -> Result<Vec<Zeroizing<String>>, &'static str> {
    (0..COUNT)
        .map(|_| {
            let mut bytes = Zeroizing::new([0u8; LENGTH]);
            getrandom::getrandom(bytes.as_mut_slice()).map_err(|_| "Randomness unavailable")?;
            let symbols: String = bytes
                .iter()
                .map(|b| ALPHABET[usize::from(b & 31)] as char)
                .collect();
            Ok(Zeroizing::new(format!(
                "{}-{}",
                &symbols[..LENGTH / 2],
                &symbols[LENGTH / 2..]
            )))
        })
        .collect()
}

/// The canonical form of a typed code: separators removed, upper case.
pub fn normalize(code: &str) -> Option<Zeroizing<String>> {
    let canonical: String = code
        .chars()
        .filter(|c| !matches!(c, '-' | ' '))
        .map(|c| c.to_ascii_uppercase())
        .collect();
    let canonical = Zeroizing::new(canonical);
    (canonical.len() == LENGTH && canonical.bytes().all(|b| ALPHABET.contains(&b)))
        .then_some(canonical)
}

pub fn digest(code: &str) -> Option<[u8; 32]> {
    let canonical = normalize(code)?;
    Some(
        Sha256::new()
            .chain_update(b"deypay-admin-recovery-v1\n")
            .chain_update(canonical.as_bytes())
            .finalize()
            .into(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codes_are_distinct_well_formed_and_digest_after_normalization() {
        let codes = generate().unwrap();
        assert_eq!(codes.len(), COUNT);
        let mut digests: Vec<_> = codes.iter().map(|c| digest(c).unwrap()).collect();
        digests.sort();
        digests.dedup();
        assert_eq!(digests.len(), COUNT);
        let code = codes[0].as_str();
        assert_eq!(code.len(), 11);
        assert_eq!(&code[5..6], "-");
        let typed = code.to_ascii_lowercase().replace('-', " ");
        assert_eq!(digest(&typed), digest(code));
        for invalid in [
            "",
            "ABCDE-FGHJ",
            "ABCDE-FGHJ0",
            "ABCDE-FGHJKL",
            "ABCDE-FGHJI",
        ] {
            assert!(digest(invalid).is_none(), "{invalid}");
        }
    }
}
