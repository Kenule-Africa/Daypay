use crate::credentials::hashing::Argon2idHasher;
use crate::credentials::passwords::{PasswordPolicy, ScreenedPasswords};
use crate::credentials::screening::ScreeningDataset;
use crate::identity::routes::RegistrationSettings;
use deypay_shared::config::Environment;
use std::{
    env,
    num::NonZeroU32,
    sync::{Arc, OnceLock},
    time::{Duration, UNIX_EPOCH},
};

impl RegistrationSettings {
    pub fn from_env(environment: Environment) -> Result<Option<Self>, &'static str> {
        let hosted = matches!(environment, Environment::Staging | Environment::Production);
        match env::var("DEYPAY_REGISTRATION_MODE").as_deref() {
            Err(env::VarError::NotPresent) | Ok("off") => return Ok(None),
            Ok("sandbox") if !hosted => {}
            Ok("published") if hosted => {}
            Ok("sandbox") => return Err("Sandbox registration is not a hosted mode"),
            Ok("published") => return Err("Published registration is a hosted mode"),
            _ => return Err("Invalid registration mode"),
        }
        let screening = screening_from_env(environment)?;
        let hasher = sandbox_hasher()?;
        let attempts_per_minute =
            NonZeroU32::new(number("DEYPAY_REGISTRATION_ATTEMPTS_PER_MINUTE", 30)?)
                .ok_or("Invalid sandbox registration limit")?;
        Ok(Some(Self {
            passwords: Arc::new(ScreenedPasswords {
                policy: PasswordPolicy::ENROLLMENT,
                screening,
                hasher,
            }),
            attempts_per_minute,
        }))
    }
}

/// The configured compromised-password dataset. Registration and the recovery
/// verifier (IMP-P3-008) screen new passwords against the same dataset.
///
/// Only malformed configuration is a startup error. A missing, corrupted or
/// expired dataset leaves the process running with enrollment refused (see
/// [`ScreeningDataset`]). Local and test datasets have no validity deadline;
/// every hosted environment must configure one, so production keeps its
/// freshness requirement.
pub(crate) fn screening_from_env(
    environment: Environment,
) -> Result<ScreeningDataset, &'static str> {
    let path = env::var_os("DEYPAY_SCREENING_FILE").ok_or("Missing screening file setting")?;
    let checksum = env::var("DEYPAY_SCREENING_SHA256").map_err(|_| "Missing screening checksum")?;
    let digest = parse_digest(&checksum).ok_or("Invalid screening checksum")?;
    let expiry = if matches!(environment, Environment::Local | Environment::Test) {
        None
    } else {
        Some(
            env::var("DEYPAY_SCREENING_VALID_UNTIL_UNIX")
                .ok()
                .and_then(|v| v.parse().ok())
                .and_then(|seconds| UNIX_EPOCH.checked_add(Duration::from_secs(seconds)))
                .ok_or("Invalid screening validity deadline")?,
        )
    };
    Ok(ScreeningDataset::open(path, digest, expiry))
}

pub(crate) fn sandbox_hasher() -> Result<Argon2idHasher, &'static str> {
    // Both endpoints must use one process-wide work budget.
    static HASHER: OnceLock<Result<Argon2idHasher, &'static str>> = OnceLock::new();
    HASHER
        .get_or_init(|| {
            Argon2idHasher::new(
                number("DEYPAY_ARGON2_MEMORY_KIB", 19456)?,
                number("DEYPAY_ARGON2_ITERATIONS", 2)?,
                number("DEYPAY_ARGON2_LANES", 1)?,
                number("DEYPAY_HASH_CONCURRENCY", 2)? as usize,
            )
            .map_err(|_| "Invalid sandbox Argon2id profile")
        })
        .clone()
}

fn number(key: &str, default: u32) -> Result<u32, &'static str> {
    match env::var(key) {
        Ok(v) => v
            .parse()
            .map_err(|_| "Invalid sandbox registration setting"),
        Err(env::VarError::NotPresent) => Ok(default),
        Err(_) => Err("Invalid sandbox registration setting"),
    }
}
fn parse_digest(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let mut bytes = [0; 32];
    for (i, b) in bytes.iter_mut().enumerate() {
        *b = u8::from_str_radix(&s[i * 2..i * 2 + 2], 16).ok()?;
    }
    Some(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn hosted_registration_stays_closed_until_published() {
        for env in [Environment::Staging, Environment::Production] {
            assert!(RegistrationSettings::from_env(env).unwrap().is_none());
        }
        assert!(parse_digest(&"g".repeat(64)).is_none());
    }
}
