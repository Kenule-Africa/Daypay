use crate::credentials::passwords::CompromisedPasswords;
use crate::identity::registration::RegistrationError;
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime},
};

/// An operator supplies the trusted checksum (and, where the environment
/// requires one, a validity deadline) separately from the dataset.
pub struct LocalCompromisedPasswords {
    hashes: HashSet<[u8; 32]>,
    valid_until: Option<SystemTime>,
}

impl LocalCompromisedPasswords {
    pub fn load(
        data: &[u8],
        expected_sha256: [u8; 32],
        valid_until: Option<SystemTime>,
    ) -> Result<Self, RegistrationError> {
        if Sha256::digest(data)[..] != expected_sha256
            || valid_until.is_some_and(|until| until <= SystemTime::now())
        {
            return Err(RegistrationError::Unavailable);
        }
        let text = std::str::from_utf8(data).map_err(|_| RegistrationError::Unavailable)?;
        let mut hashes = HashSet::new();
        for line in text.lines() {
            if line.len() != 64 || !line.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(RegistrationError::Unavailable);
            }
            let mut digest = [0; 32];
            for (index, byte) in digest.iter_mut().enumerate() {
                *byte = u8::from_str_radix(&line[index * 2..index * 2 + 2], 16)
                    .map_err(|_| RegistrationError::Unavailable)?;
            }
            hashes.insert(digest);
        }
        if hashes.is_empty() {
            return Err(RegistrationError::Unavailable);
        }
        Ok(Self {
            hashes,
            valid_until,
        })
    }

    fn current(&self) -> bool {
        self.valid_until
            .is_none_or(|until| SystemTime::now() < until)
    }
}

impl CompromisedPasswords for LocalCompromisedPasswords {
    fn contains(&self, digest: &[u8; 32]) -> Result<bool, RegistrationError> {
        if !self.current() {
            return Err(RegistrationError::Unavailable);
        }
        Ok(self.hashes.contains(digest))
    }
}

/// How long a degraded dataset waits before the next reload attempt.
const RETRY: Duration = Duration::from_secs(5);

/// The configured screening dataset, verified against its pinned checksum.
///
/// A missing, corrupted or expired dataset never stops the process: the
/// password-enrollment operations that need it (registration and password
/// reset) refuse with `Unavailable` while every other route keeps serving.
/// Enrollment reloads the file at most every [`RETRY`] while degraded, so
/// restoring a valid dataset restores enrollment without a restart.
pub struct ScreeningDataset {
    path: PathBuf,
    expected_sha256: [u8; 32],
    valid_until: Option<SystemTime>,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    loaded: Option<Arc<LocalCompromisedPasswords>>,
    last_attempt: Option<Instant>,
    degraded: bool,
}

impl ScreeningDataset {
    pub fn open(
        path: impl Into<PathBuf>,
        expected_sha256: [u8; 32],
        valid_until: Option<SystemTime>,
    ) -> Self {
        let dataset = Self {
            path: path.into(),
            expected_sha256,
            valid_until,
            state: Mutex::default(),
        };
        dataset.current();
        dataset
    }

    /// Whether enrollment can screen passwords right now.
    pub fn available(&self) -> bool {
        self.current().is_some()
    }

    fn current(&self) -> Option<Arc<LocalCompromisedPasswords>> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(loaded) = &state.loaded {
            if loaded.current() {
                return Some(loaded.clone());
            }
            state.loaded = None;
        }
        if state.last_attempt.is_some_and(|at| at.elapsed() < RETRY) {
            return None;
        }
        state.last_attempt = Some(Instant::now());
        let loaded = fs::read(&self.path).ok().and_then(|data| {
            LocalCompromisedPasswords::load(&data, self.expected_sha256, self.valid_until).ok()
        });
        match loaded {
            Some(loaded) => {
                if state.degraded {
                    tracing::info!(
                        screening = "available",
                        "password screening dataset restored; enrollment enabled"
                    );
                }
                state.degraded = false;
                let loaded = Arc::new(loaded);
                state.loaded = Some(loaded.clone());
                Some(loaded)
            }
            None => {
                // No path, digest or content: the dataset is operator data, and
                // this event is for the operator's diagnostics only.
                tracing::warn!(
                    screening = "degraded",
                    "password screening dataset missing, corrupted or expired; registration and password reset refused"
                );
                state.degraded = true;
                None
            }
        }
    }
}

impl CompromisedPasswords for ScreeningDataset {
    fn contains(&self, digest: &[u8; 32]) -> Result<bool, RegistrationError> {
        self.current()
            .ok_or(RegistrationError::Unavailable)?
            .contains(digest)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::UNIX_EPOCH;

    fn dataset() -> (String, [u8; 32], [u8; 32]) {
        let digest: [u8; 32] = Sha256::digest(b"BlockedPassword1!").into();
        let data = format!("{:x}\n", Sha256::digest(b"BlockedPassword1!"));
        let checksum = Sha256::digest(data.as_bytes()).into();
        (data, digest, checksum)
    }

    #[test]
    fn dataset_requires_trusted_checksum_valid_rows_and_any_configured_deadline() {
        let until = SystemTime::now() + Duration::from_secs(3600);
        let (data, digest, checksum) = dataset();
        let mut screen =
            LocalCompromisedPasswords::load(data.as_bytes(), checksum, Some(until)).unwrap();
        assert_eq!(screen.contains(&digest), Ok(true));
        assert_eq!(screen.contains(&[0; 32]), Ok(false));
        for invalid in ["", "short", &"gg".repeat(32), &"+a".repeat(32)] {
            assert!(
                LocalCompromisedPasswords::load(
                    invalid.as_bytes(),
                    Sha256::digest(invalid).into(),
                    None
                )
                .is_err()
            );
        }
        assert!(LocalCompromisedPasswords::load(data.as_bytes(), [0; 32], None).is_err());
        assert!(
            LocalCompromisedPasswords::load(data.as_bytes(), checksum, Some(UNIX_EPOCH)).is_err()
        );
        screen.valid_until = Some(UNIX_EPOCH);
        assert_eq!(
            screen.contains(&digest),
            Err(RegistrationError::Unavailable)
        );
        // Without a deadline (local and test) the dataset does not expire.
        let local = LocalCompromisedPasswords::load(data.as_bytes(), checksum, None).unwrap();
        assert_eq!(local.contains(&digest), Ok(true));
    }

    #[test]
    fn degraded_dataset_refuses_then_recovers_when_restored() {
        let (data, digest, checksum) = dataset();
        let dir = std::env::temp_dir().join(format!("deypay-screening-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("passwords.sha256");
        fs::write(&path, b"corrupted\n").unwrap();
        let screen = ScreeningDataset::open(&path, checksum, None);
        assert!(!screen.available());
        assert_eq!(
            screen.contains(&digest),
            Err(RegistrationError::Unavailable)
        );
        fs::write(&path, data.as_bytes()).unwrap();
        // Still inside the retry interval: no reload yet.
        assert_eq!(
            screen.contains(&digest),
            Err(RegistrationError::Unavailable)
        );
        screen.state.lock().unwrap().last_attempt = Some(Instant::now() - RETRY);
        assert_eq!(screen.contains(&digest), Ok(true));
        assert!(screen.available());
        // A loaded, verified dataset stays in memory even if the file changes.
        fs::write(&path, b"corrupted\n").unwrap();
        assert_eq!(screen.contains(&[0; 32]), Ok(false));
        fs::remove_dir_all(&dir).unwrap();
    }
}
