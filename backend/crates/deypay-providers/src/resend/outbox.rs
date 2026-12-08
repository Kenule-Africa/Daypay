//! Workstation-only delivery for the sandbox scope (`APP_ENV` local or test).
//!
//! The email workload writes each verification or reset message into a
//! directory that only its own operating-system identity can open. Nothing is
//! sent over the network. Workers in hosted environments can select only the
//! Resend adapter, and the runtime supervisor refuses this adapter there.
//!
//! Each file is named after the durable message ID, so no message content can
//! influence a path. A message is staged under a private temporary name, flushed,
//! then published with a hard link that never replaces an existing file. A retry
//! of the same job regenerates byte-identical content and is accepted without
//! writing a second copy. Different content under an existing ID is refused.
use super::{Delivery, EmailDelivery, Message, SendResult};
use std::{
    fs::{self, File, OpenOptions},
    io::{ErrorKind, Write},
    path::{Path, PathBuf},
};
use uuid::Uuid;

pub struct LocalOutbox {
    dir: PathBuf,
}

impl LocalOutbox {
    /// Opens an existing absolute directory that is private to this process.
    pub fn open(dir: impl Into<PathBuf>) -> Result<Self, &'static str> {
        let dir = dir.into();
        if !dir.is_absolute() {
            return Err("The local email outbox must be an absolute directory");
        }
        let meta = fs::symlink_metadata(&dir).map_err(|_| "Local email outbox unavailable")?;
        if !meta.is_dir() {
            return Err("The local email outbox must be a directory");
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            // Messages carry single-use secrets: no group or other access.
            if meta.mode() & 0o077 != 0 {
                return Err("The local email outbox must be private to the email workload");
            }
        }
        // Prove this identity can publish into it before claiming any job.
        let probe = dir.join(format!(".outbox-check-{}", std::process::id()));
        let _ = fs::remove_file(&probe);
        create_private(&probe).map_err(|_| "The local email outbox is not writable")?;
        fs::remove_file(&probe).map_err(|_| "The local email outbox is not writable")?;
        Ok(Self { dir })
    }

    pub fn store(&self, id: Uuid, message: &Message) -> Delivery {
        let body = render(message);
        let name = id.hyphenated().to_string();
        let target = self.dir.join(format!("{name}.txt"));
        let staging = self.dir.join(format!(".{name}.tmp"));
        // A leftover staging file can only come from an interrupted attempt for this ID.
        match fs::remove_file(&staging) {
            Ok(()) => {}
            Err(e) if e.kind() == ErrorKind::NotFound => {}
            Err(_) => return Delivery::Transient,
        }
        let staged = create_private(&staging).and_then(|mut file| {
            file.write_all(body.as_bytes())?;
            file.sync_all()
        });
        if staged.is_err() {
            let _ = fs::remove_file(&staging);
            return Delivery::Transient;
        }
        let outcome = match fs::hard_link(&staging, &target) {
            Ok(()) => match sync_directory(&self.dir) {
                Ok(()) => Delivery::Accepted(None),
                // The published file is identical on retry, which then succeeds.
                Err(_) => Delivery::Transient,
            },
            Err(e) if e.kind() == ErrorKind::AlreadyExists => match fs::read(&target) {
                Ok(existing) if existing == body.as_bytes() => Delivery::Accepted(None),
                Ok(_) => Delivery::Permanent,
                Err(_) => Delivery::Transient,
            },
            Err(_) => Delivery::Transient,
        };
        let _ = fs::remove_file(&staging);
        outcome
    }
}

fn render(message: &Message) -> String {
    format!(
        "From: {}\nTo: {}\nSubject: {}\n\n{}\n",
        message.from, message.to[0], message.subject, message.text
    )
}

fn create_private(path: &Path) -> std::io::Result<File> {
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)
}

#[cfg(unix)]
fn sync_directory(dir: &Path) -> std::io::Result<()> {
    File::open(dir)?.sync_all()
}

#[cfg(not(unix))]
fn sync_directory(_: &Path) -> std::io::Result<()> {
    Ok(())
}

impl EmailDelivery for LocalOutbox {
    fn send<'a>(&'a self, id: Uuid, message: &'a Message) -> SendResult<'a> {
        Box::pin(async move { self.store(id, message) })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::resend::{password_reset_message, verification_message};
    use reqwest::Url;

    fn scratch(name: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "deypay-outbox-{name}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir(&dir).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        }
        dir
    }

    fn files(dir: &Path) -> Vec<String> {
        let mut names: Vec<_> = fs::read_dir(dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect();
        names.sort();
        names
    }

    #[test]
    fn requires_an_existing_absolute_private_directory() {
        assert!(LocalOutbox::open("relative/outbox").is_err());
        let dir = scratch("checks");
        assert!(LocalOutbox::open(dir.join("missing")).is_err());
        fs::write(dir.join("file"), b"").unwrap();
        assert!(LocalOutbox::open(dir.join("file")).is_err());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o750)).unwrap();
            assert!(LocalOutbox::open(&dir).is_err());
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
            let link = dir.with_extension("link");
            std::os::unix::fs::symlink(&dir, &link).unwrap();
            assert!(LocalOutbox::open(&link).is_err(), "a symlink is refused");
            fs::remove_file(link).unwrap();
        }
        assert!(LocalOutbox::open(&dir).is_ok());
        assert_eq!(files(&dir), ["file"], "the write probe is removed");
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn publishes_each_message_once_with_private_permissions() {
        let dir = scratch("store");
        let outbox = LocalOutbox::open(&dir).unwrap();
        let link = Url::parse("https://localhost:8443/verify-email#fixture").unwrap();
        let message = verification_message("one@example.test", &link, "2030-05-20 09:15:30");
        let id = Uuid::from_u128(1);
        assert_eq!(outbox.store(id, &message), Delivery::Accepted(None));
        let path = dir.join(format!("{id}.txt"));
        let saved = fs::read_to_string(&path).unwrap();
        assert!(saved.starts_with(
            "From: DEYPAY <deypay@kenuleafrica.xyz>\nTo: one@example.test\nSubject: Verify your DEYPAY email address\n\n"
        ));
        assert!(saved.contains(link.as_str()));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(&path).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
        // A retried job carries identical content and is accepted without a copy.
        assert_eq!(outbox.store(id, &message), Delivery::Accepted(None));
        // Different content can never replace a published message.
        let other = verification_message("two@example.test", &link, "2030-05-20 09:15:30");
        assert_eq!(outbox.store(id, &other), Delivery::Permanent);
        assert_eq!(fs::read_to_string(&path).unwrap(), saved);
        // An interrupted earlier attempt leaves only a staging file, which is replaced.
        let reset = Url::parse("https://localhost:8443/reset-password#fixture").unwrap();
        let message = password_reset_message("one@example.test", &reset, "2030-05-20 09:15:30");
        let id2 = Uuid::from_u128(2);
        fs::write(dir.join(format!(".{id2}.tmp")), b"partial").unwrap();
        assert_eq!(outbox.store(id2, &message), Delivery::Accepted(None));
        let saved = fs::read_to_string(dir.join(format!("{id2}.txt"))).unwrap();
        assert!(saved.contains("Subject: Reset your DEYPAY password\n"));
        assert!(saved.contains(reset.as_str()));
        assert_eq!(files(&dir), [format!("{id}.txt"), format!("{id2}.txt")]);
        fs::remove_dir_all(dir).unwrap();
    }
}
