//! Reset-email delivery (IMP-P3-008). Mirrors the verification worker: the
//! link secret is derived from a dedicated key, PostgreSQL stores only its
//! SHA-256 digest, and a retry resends byte-identical content. The verifier
//! redeems links; this worker never sees a password.
use crate::identity::registration::valid_email;
use crate::verification::delivery::email_delivery;
use crate::verification::proof::EmailProof;
use deypay_providers::resend::{
    DUPLICATE_HOLD_SECONDS, Delivery, EmailDelivery, Message, password_reset_message,
    transaction_pin_reset_message,
};
use deypay_shared::config::Environment;
use deypay_shared::config::email::{number, scope};
use hmac::{Hmac, Mac};
use reqwest::Url;
use sha2::{Digest, Sha256};
use sqlx::{FromRow, PgPool};
use std::sync::Arc;
use uuid::Uuid;
use zeroize::Zeroizing;

/// Owner-approved default link lifetime (2026-11-25).
pub const DEFAULT_TTL_SECONDS: i32 = 1800;
/// DEC-055: a transaction PIN reset code lives 10 minutes.
pub const PIN_CODE_TTL_SECONDS: i32 = 600;

/// The leased SQL operations of one reset-email flow.
struct Flow {
    name: &'static str,
    dispatch: &'static str,
    claim: &'static str,
    prepare: &'static str,
    finish: &'static str,
}

const PASSWORD: Flow = Flow {
    name: "Password reset",
    dispatch: "SELECT integrations.dispatch_password_reset_email($1)",
    claim: "SELECT *,to_char(to_timestamp(expiry) AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS') AS display_expiry
             FROM integrations.claim_password_reset_email($1,$2,$3)",
    prepare: "SELECT integrations.prepare_password_reset_email($1,$2,$3,$4)",
    finish: "SELECT integrations.finish_password_reset_email($1,$2,$3,$4,$5)",
};

const PIN: Flow = Flow {
    name: "Transaction PIN reset",
    dispatch: "SELECT integrations.dispatch_transaction_pin_reset_email($1)",
    claim: "SELECT *,to_char(to_timestamp(expiry) AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS') AS display_expiry
             FROM integrations.claim_transaction_pin_reset_email($1,$2,$3)",
    prepare: "SELECT integrations.prepare_transaction_pin_reset_email($1,$2,$3,$4)",
    finish: "SELECT integrations.finish_transaction_pin_reset_email($1,$2,$3,$4,$5)",
};

/// The 6-digit code for one reset message: derived from the worker key, so a
/// retry sends the same code, and stored only as the digest PostgreSQL
/// recomputes in identity.redeem_transaction_pin_reset.
pub fn pin_reset_code(
    key: &[u8; 32],
    message: Uuid,
    customer: Uuid,
    address: &str,
) -> (Zeroizing<String>, String) {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("fixed HMAC key");
    mac.update(b"DEYPAY/transaction-pin-reset/v1\0");
    mac.update(message.as_bytes());
    mac.update(customer.as_bytes());
    mac.update(address.as_bytes());
    let bytes = mac.finalize().into_bytes();
    let mut head = [0u8; 8];
    head.copy_from_slice(&bytes[..8]);
    let code = Zeroizing::new(format!("{:06}", u64::from_be_bytes(head) % 1_000_000));
    let digest = hex::encode(Sha256::digest(
        format!(
            "DEYPAY/transaction-pin-reset/v1\n{message}\n{}",
            code.as_str()
        )
        .as_bytes(),
    ));
    (code, digest)
}

pub struct RecoveryWorker {
    delivery: Arc<dyn EmailDelivery>,
    secret: Zeroizing<[u8; 32]>,
    base_url: Url,
    scope: &'static str,
    ttl: i32,
    tries: i32,
    lease: i32,
    backoff: i32,
}

/// `PASSWORD_RECOVERY_ENABLED` gates both the worker and the verifier routes.
pub fn recovery_enabled() -> Result<bool, &'static str> {
    match std::env::var("PASSWORD_RECOVERY_ENABLED").as_deref() {
        Ok("true") => Ok(true),
        Err(std::env::VarError::NotPresent) | Ok("false") => Ok(false),
        _ => Err("Invalid PASSWORD_RECOVERY_ENABLED"),
    }
}

impl RecoveryWorker {
    pub fn from_env(env: Environment) -> Result<Option<Self>, &'static str> {
        if !recovery_enabled()? {
            return Ok(None);
        }
        let local = scope(env) == "sandbox";
        let timeout = number("EMAIL_TIMEOUT_SECONDS", 10, 1, 60)?;
        let delivery = email_delivery(local, timeout)?;
        let encoded = Zeroizing::new(
            std::env::var("PASSWORD_RESET_TOKEN_KEY")
                .map_err(|_| "Missing PASSWORD_RESET_TOKEN_KEY")?,
        );
        if std::env::var("EMAIL_VERIFY_TOKEN_KEY")
            .is_ok_and(|other| other.trim().eq_ignore_ascii_case(encoded.trim()))
        {
            return Err("PASSWORD_RESET_TOKEN_KEY must differ from EMAIL_VERIFY_TOKEN_KEY");
        }
        let mut key = Zeroizing::new([0u8; 32]);
        hex::decode_to_slice(encoded.trim(), key.as_mut())
            .map_err(|_| "Invalid PASSWORD_RESET_TOKEN_KEY")?;
        let url = std::env::var("PASSWORD_RESET_BASE_URL")
            .map_err(|_| "Missing PASSWORD_RESET_BASE_URL")?;
        Ok(Some(Self {
            delivery,
            secret: key,
            base_url: reset_url(&url, local)?,
            scope: scope(env),
            ttl: number("PASSWORD_RESET_TTL_SECONDS", DEFAULT_TTL_SECONDS, 60, 3600)?,
            tries: number("EMAIL_MAX_ATTEMPTS", 5, 1, 20)?,
            lease: timeout + 15,
            backoff: number("EMAIL_RETRY_BASE_SECONDS", 5, 1, 300)?,
        }))
    }

    /// Explicit local harness. Hosted processes can select only the Resend adapter.
    pub fn sandbox(
        delivery: Arc<dyn EmailDelivery>,
        key: [u8; 32],
        url: &str,
    ) -> Result<Self, &'static str> {
        Ok(Self {
            delivery,
            secret: Zeroizing::new(key),
            base_url: reset_url(url, true)?,
            scope: "sandbox",
            ttl: DEFAULT_TTL_SECONDS,
            tries: 5,
            lease: 25,
            backoff: 5,
        })
    }

    /// Publishes pending intents and handles at most one reset-link email and
    /// one transaction-PIN reset-code email.
    pub async fn tick(&self, pool: &PgPool) -> sqlx::Result<bool> {
        let link = self.tick_flow(pool, &PASSWORD).await?;
        let code = self.tick_flow(pool, &PIN).await?;
        Ok(link || code)
    }

    async fn tick_flow(&self, pool: &PgPool, flow: &Flow) -> sqlx::Result<bool> {
        sqlx::query(flow.dispatch)
            .bind(self.tries)
            .execute(pool)
            .await?;
        let mut tx = pool.begin().await?;
        let ttl = if flow.name == PIN.name {
            PIN_CODE_TTL_SECONDS
        } else {
            self.ttl
        };
        let claim = sqlx::query_as::<_, Claim>(flow.claim)
            .bind(self.scope)
            .bind(ttl)
            .bind(self.lease)
            .fetch_optional(&mut *tx)
            .await?;
        let Some(claim) = claim else {
            tx.commit().await?;
            return Ok(false);
        };
        if !valid_email(&claim.address) {
            tx.commit().await?;
            self.finish(pool, flow, &claim, "INVALID_ADDRESS", 0, None)
                .await?;
            return Ok(true);
        }
        let (message, digest) = if flow.name == PIN.name {
            let (code, digest) = pin_reset_code(
                &self.secret,
                claim.message_id,
                claim.customer,
                &claim.address,
            );
            (
                transaction_pin_reset_message(&claim.address, &code, &claim.display_expiry),
                digest,
            )
        } else {
            self.reset_link(&claim)
        };
        let bytes = serde_json::to_vec(&message).expect("string-only email message");
        let fingerprint = hex::encode(Sha256::digest(bytes));
        let ready = sqlx::query_scalar::<_, bool>(flow.prepare)
            .bind(claim.message_id)
            .bind(claim.lease)
            .bind(digest)
            .bind(fingerprint)
            .fetch_one(&mut *tx)
            .await?;
        tx.commit().await?;
        self.deliver(pool, flow, &claim, &message, ready).await
    }

    /// Deterministic per message, so a retry sends the same link.
    fn reset_link(&self, claim: &Claim) -> (Message, String) {
        let mut mac =
            Hmac::<Sha256>::new_from_slice(self.secret.as_slice()).expect("fixed HMAC key");
        mac.update(b"DEYPAY/password-reset/v1\0");
        mac.update(claim.message_id.as_bytes());
        mac.update(claim.customer.as_bytes());
        mac.update(claim.address.as_bytes());
        let secret = Zeroizing::new(<[u8; 32]>::from(mac.finalize().into_bytes()));
        let digest = EmailProof::digest(&secret);
        let mut link = self.base_url.clone();
        link.set_fragment(Some(&format!(
            "{}.{}",
            claim.message_id,
            hex::encode(secret.as_slice())
        )));
        let message = password_reset_message(&claim.address, &link, &claim.display_expiry);
        (message, digest)
    }

    async fn deliver(
        &self,
        pool: &PgPool,
        flow: &Flow,
        claim: &Claim,
        message: &Message,
        ready: bool,
    ) -> sqlx::Result<bool> {
        let backoff = (i64::from(self.backoff) << (claim.attempt - 1).min(16)).min(900);
        let (outcome, delay, receipt) = if ready {
            match self.delivery.send(claim.message_id, message).await {
                // Resend references are UUIDs; other providers' references
                // are not kept for these link emails.
                Delivery::Accepted(receipt) => (
                    "ACCEPTED",
                    0,
                    receipt.and_then(|r| Uuid::parse_str(&r).ok()),
                ),
                Delivery::Permanent => ("PERMANENT", 0, None),
                // The link is deterministic per message, so a second copy
                // after a lost answer carries the same single-use link.
                Delivery::Transient | Delivery::Uncertain => ("TRANSIENT", backoff, None),
                // An earlier attempt with this message's key reached the
                // provider (not proof of acceptance). Resending inside its key
                // retention would only be refused again, so wait it out; a
                // link that expires meanwhile is not resent.
                Delivery::Duplicate => ("TRANSIENT", backoff.max(DUPLICATE_HOLD_SECONDS), None),
                Delivery::RateLimited(secs) => {
                    ("RATE_LIMITED", backoff.max(secs.min(86400) as i64), None)
                }
            }
        } else {
            ("MESSAGE_CHANGED", 0, None)
        };
        self.finish(pool, flow, claim, outcome, delay, receipt)
            .await?;
        Ok(true)
    }

    async fn finish(
        &self,
        pool: &PgPool,
        flow: &Flow,
        claim: &Claim,
        outcome: &'static str,
        delay: i64,
        receipt: Option<Uuid>,
    ) -> sqlx::Result<()> {
        let updated = sqlx::query_scalar::<_, bool>(flow.finish)
            .bind(claim.message_id)
            .bind(claim.lease)
            .bind(outcome)
            .bind(delay)
            .bind(receipt)
            .fetch_one(pool)
            .await?;
        if updated {
            tracing::info!(message_id=%claim.message_id,attempt=claim.attempt,outcome,flow=flow.name,"Reset email delivery");
        }
        Ok(())
    }
}

#[derive(FromRow)]
struct Claim {
    message_id: Uuid,
    lease: Uuid,
    customer: Uuid,
    address: String,
    display_expiry: String,
    attempt: i32,
}

fn reset_url(value: &str, local: bool) -> Result<Url, &'static str> {
    let url = Url::parse(value).map_err(|_| "Invalid PASSWORD_RESET_BASE_URL")?;
    let loopback = matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
    if url.host().is_none()
        || !(url.scheme() == "https" || local && loopback && url.scheme() == "http")
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || url.path() != "/reset-password"
    {
        return Err("Invalid PASSWORD_RESET_BASE_URL");
    }
    Ok(url)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_configured_reset_page_can_receive_links() {
        assert!(reset_url("https://app.example.test/reset-password", false).is_ok());
        assert!(reset_url("http://127.0.0.1:8000/reset-password", true).is_ok());
        for url in [
            "http://app.example.test/reset-password",
            "http://localhost/reset-password",
            "https://user:pass@app.example.test/reset-password",
            "https://app.example.test/verify-email",
            "https://app.example.test/reset-password?next=elsewhere",
            "https://app.example.test/reset-password#old",
        ] {
            assert!(reset_url(url, false).is_err(), "{url}");
        }
    }

    #[test]
    fn pin_reset_codes_are_six_digits_stable_per_message_and_stored_only_as_a_digest() {
        let key = [7u8; 32];
        let (message, customer) = (Uuid::from_u128(1), Uuid::from_u128(2));
        let (code, digest) = pin_reset_code(&key, message, customer, "ada@example.test");
        assert_eq!(code.len(), 6);
        assert!(code.bytes().all(|b| b.is_ascii_digit()));
        assert_eq!(
            pin_reset_code(&key, message, customer, "ada@example.test").0,
            code
        );
        assert_ne!(
            pin_reset_code(&key, Uuid::from_u128(3), customer, "ada@example.test").1,
            digest
        );
        let expected = hex::encode(Sha256::digest(
            format!(
                "DEYPAY/transaction-pin-reset/v1\n{message}\n{}",
                code.as_str()
            )
            .as_bytes(),
        ));
        assert_eq!(digest, expected);
        assert!(!digest.contains(code.as_str()) || digest.len() == 64);
    }

    #[test]
    fn pin_reset_emails_carry_the_code_and_a_warning() {
        let message =
            transaction_pin_reset_message("ada@example.test", "482913", "2030-05-20 09:15:30");
        assert_eq!(message.kind, "reset-transaction-pin");
        assert!(message.subject.starts_with("482913"));
        assert!(message.text.contains("482913"));
        assert!(message.text.contains("did not ask to reset"));
        assert_eq!(message.html.matches("482913").count(), 1);
    }

    #[test]
    fn reset_emails_carry_the_link_once_and_no_tracking_or_account_data() {
        let link = Url::parse("https://app.example.test/reset-password#sel.secret").unwrap();
        let message = password_reset_message("ada@example.test", &link, "2030-05-20 09:15:30");
        assert_eq!(message.kind, "reset-password");
        assert_eq!(message.to, ["ada@example.test".to_owned()]);
        assert!(message.text.contains(link.as_str()));
        assert!(message.text.contains("signs you out on every device"));
        assert!(message.text.contains("did not ask to reset"));
        assert_eq!(message.html.matches(link.as_str()).count(), 1);
        let wire = serde_json::to_value(&message).unwrap();
        assert!(wire.get("kind").is_none());
    }
}
