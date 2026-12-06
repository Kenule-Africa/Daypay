//! DEYPAY secure custody foundation (docs/engineering/CUSTODY.md).
//!
//! * [`keys`]: the restricted key-import formats and the key-to-address check.
//! * [`envelope`]: per-record AES-256-GCM sealing bound to the record (older
//!   XChaCha20-Poly1305 records still open under their declared cipher).
//! * [`protector`]: the root-key protector boundary and the production
//!   software KEK protector (AES-256-GCM, versioned, signer-only file).
//! * [`vault`]: import, approved custody jobs and the transaction-bound
//!   signing gate over the PostgreSQL custody interface.
//! * [`onswitch`] and [`provisioning`]: custodial OnSwitch wallets created by
//!   this process, so their private keys are sealed where they arrive.
//!
//! This crate is used only by the `deypay-custody-signer` process. The public
//! API and the worker do not depend on it.

pub mod database;
pub mod envelope;
pub mod keys;
pub mod onswitch;
pub mod policy;
pub mod protector;
pub mod provisioning;
pub mod secret;
#[cfg(any(test, feature = "test-key-protector"))]
pub mod testing;
pub mod vault;

/// True only in test builds that compiled the test-only software protector;
/// the signer binary refuses to run when it is set.
pub const TEST_PROTECTOR_COMPILED: bool = cfg!(feature = "test-key-protector");

/// The idle pause between polls: `CUSTODY_POLL_SECONDS`, 1 to 60, default 5.
pub fn poll_interval(value: Option<&str>) -> Result<std::time::Duration, &'static str> {
    value
        .unwrap_or("5")
        .parse::<u64>()
        .ok()
        .filter(|seconds| (1..=60).contains(seconds))
        .map(std::time::Duration::from_secs)
        .ok_or("CUSTODY_POLL_SECONDS must be between 1 and 60")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_poll_interval_is_bounded() {
        assert_eq!(poll_interval(None), Ok(std::time::Duration::from_secs(5)));
        assert_eq!(
            poll_interval(Some("60")),
            Ok(std::time::Duration::from_secs(60))
        );
        for value in ["0", "61", "-1", "five", ""] {
            assert!(poll_interval(Some(value)).is_err(), "{value}");
        }
    }
}
