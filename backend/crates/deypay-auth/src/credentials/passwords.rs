use crate::identity::registration::{EnrollmentFuture, PasswordEnrollment, RegistrationError};
use sha2::{Digest, Sha256};
use std::future::Future;
use unicode_properties::{GeneralCategoryGroup, UnicodeGeneralCategory};

/// The registration transport already limits the entire request to 64 KiB.
/// Apply the same byte ceiling to direct credential work without truncation.
pub const MAX_PASSWORD_BYTES: usize = 64 * 1024;

#[derive(Clone, Copy)]
pub struct PasswordPolicy {
    pub minimum_characters: usize,
    pub maximum_characters: usize,
    pub require_uppercase: bool,
    pub require_lowercase: bool,
    pub require_digit: bool,
    pub require_special: bool,
}

impl PasswordPolicy {
    /// Owner-approved enrollment policy (2026-12-08) for registration and
    /// password reset. Ordinary login never applies it, so credentials created
    /// under an earlier policy stay usable.
    ///
    /// Characters are Unicode scalar values, the same unit the frontend counts
    /// with `[...password].length`. Uppercase, lowercase and digits are ASCII;
    /// a special character is any Unicode punctuation or symbol. The password
    /// is never trimmed, normalized or truncated.
    pub const ENROLLMENT: Self = Self {
        minimum_characters: 8,
        maximum_characters: 128,
        require_uppercase: true,
        require_lowercase: true,
        require_digit: true,
        require_special: true,
    };

    pub fn accepts(&self, secret: &str) -> bool {
        let count = secret.chars().count();
        secret.len() <= MAX_PASSWORD_BYTES
            && self.minimum_characters > 0
            && count >= self.minimum_characters
            && count <= self.maximum_characters
            && (!self.require_uppercase || secret.bytes().any(|b| b.is_ascii_uppercase()))
            && (!self.require_lowercase || secret.bytes().any(|b| b.is_ascii_lowercase()))
            && (!self.require_digit || secret.bytes().any(|b| b.is_ascii_digit()))
            && (!self.require_special
                || secret.chars().any(|c| {
                    matches!(
                        c.general_category_group(),
                        GeneralCategoryGroup::Punctuation | GeneralCategoryGroup::Symbol
                    )
                }))
    }
}

/// Local dataset adapters receive only a digest. Remote screening requires a separately reviewed adapter.
pub trait CompromisedPasswords: Sync {
    fn contains(&self, digest: &[u8; 32]) -> Result<bool, RegistrationError>;
}

impl<T: CompromisedPasswords + Send + ?Sized> CompromisedPasswords for std::sync::Arc<T> {
    fn contains(&self, digest: &[u8; 32]) -> Result<bool, RegistrationError> {
        (**self).contains(digest)
    }
}

/// Screening digests: the exact password and, when different, its lowercase
/// form, so a capitalized variant of a listed password is still refused. The
/// normalization is used only for this comparison, never for hashing.
pub fn screening_digests(password: &str) -> Vec<[u8; 32]> {
    let mut digests = vec![Sha256::digest(password.as_bytes()).into()];
    let folded = password.to_lowercase();
    if folded != password {
        digests.push(Sha256::digest(folded.as_bytes()).into());
    }
    digests
}

pub trait PasswordHasher: Sync {
    fn hash(
        &self,
        password: &str,
    ) -> impl Future<Output = Result<String, RegistrationError>> + Send;
}

/// A match proves only the password. The caller owns all further access checks.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[must_use]
pub struct VerifiedPassword {
    pub needs_rehash: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CredentialError {
    Rejected,
    Busy,
    Unavailable,
}

pub trait CredentialVerifier: Sync {
    /// Pass None when lookup found no credential. The outcome carries no secrets,
    /// and verification never writes a replacement hash.
    fn verify(
        &self,
        password: &str,
        stored_phc: Option<&str>,
    ) -> impl Future<Output = Result<VerifiedPassword, CredentialError>> + Send;
}

pub struct ScreenedPasswords<S, H> {
    pub policy: PasswordPolicy,
    pub screening: S,
    pub hasher: H,
}

impl<S: CompromisedPasswords, H: PasswordHasher> PasswordEnrollment for ScreenedPasswords<S, H> {
    fn enroll<'a>(&'a self, password: &'a str) -> EnrollmentFuture<'a> {
        Box::pin(async move {
            if !self.policy.accepts(password) {
                return Err(RegistrationError::InvalidInput);
            }
            for digest in screening_digests(password) {
                if self.screening.contains(&digest)? {
                    return Err(RegistrationError::InvalidInput);
                }
            }
            self.hasher.hash(password).await
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn enrollment_boundaries_preserve_unicode_spaces_and_never_truncate() {
        let p = PasswordPolicy::ENROLLMENT;
        for password in [
            "Aa1!xxx",          // 7 characters
            "lowercase1!",      // no uppercase
            "UPPERCASE1!",      // no lowercase
            "Uppercase!",       // no digit
            "Uppercase1",       // no special character
            "\u{391}a1!xxxxx",  // Greek capital is not an ASCII uppercase letter
            "Aa\u{ff11}!xxxxx", // fullwidth digit is not an ASCII digit
            "Aa1xxxxx\u{200b}", // a format character is not a symbol
        ] {
            assert!(!p.accepts(password), "{password:?}");
        }
        for password in [
            "Aa1!xxxx",
            "Aa1! \u{96ea}\u{96ea}\u{96ea}",
            "Aa1\u{2605}xxxx",
            " Aa1!xxx ",
        ] {
            assert!(p.accepts(password), "{password:?}");
        }
        // 128 characters is the ceiling, counted as Unicode scalar values (not bytes).
        let longest = format!("Aa1!{}", "\u{96ea}".repeat(124));
        assert_eq!(longest.chars().count(), 128);
        assert!(p.accepts(&longest));
        assert!(!p.accepts(&format!("{longest}x")));
    }

    #[test]
    fn screening_also_compares_the_lowercase_form_only() {
        let digests = screening_digests("Password1!");
        assert_eq!(digests.len(), 2);
        assert_eq!(digests[1], <[u8; 32]>::from(Sha256::digest(b"password1!")));
        assert_eq!(screening_digests("password1!").len(), 1);
    }
}
