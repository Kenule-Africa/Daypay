//! Customer notification email (Batch 3 delivery of the Batch 4 queue).
//!
//! Runs in the `email` worker lane under a login that is a member of
//! `deypay_notification_mailer`. It claims due deliveries with
//! `withdrawals.claim_notification_emails`, renders each stored template with
//! [`deypay_shared::notifications::render`], sends it through the configured
//! adapter and records the outcome with `withdrawals.finish_notification_email`.
//! Settlement never waits on this worker: it only reads the queue that the
//! projector filled from committed events.
use crate::identity::registration::valid_email;
use crate::verification::delivery::email_delivery;
use deypay_providers::brevo::valid_reference;
use deypay_providers::resend::{Delivery, EmailDelivery, Message, SENDER, Stream};
use deypay_shared::config::Environment;
use deypay_shared::config::email::{number, scope};
use deypay_shared::notifications::admin::{ADMIN_BASE_URL, render_admin};
use deypay_shared::notifications::{AppOrigin, render};
use sqlx::{FromRow, PgPool};
use std::sync::Arc;
use uuid::Uuid;

#[derive(Clone)]
pub struct NotificationMailer {
    delivery: Arc<dyn EmailDelivery>,
    origin: AppOrigin,
    /// The console origin for administrative alert emails (DEC-060). Without
    /// it the administrative queue is not sent and stays durable until set.
    admin_origin: Option<AppOrigin>,
    batch: i32,
    lease: i32,
    backoff: i32,
}

#[derive(FromRow)]
struct Claim {
    delivery_id: Uuid,
    lease: Uuid,
    email: String,
    template_id: String,
    template_data: serde_json::Value,
    category: String,
    attempt: i32,
}

#[derive(FromRow)]
struct AdminClaim {
    delivery_id: Uuid,
    lease: Uuid,
    email: String,
    template_data: serde_json::Value,
    critical: bool,
    attempt: i32,
}

/// Security and account notices go out under the security sender; payment,
/// refund and support updates under the transactional sender.
pub fn stream_for(category: &str) -> Stream {
    match category {
        "SECURITY" | "ACCOUNT" => Stream::Security,
        _ => Stream::Transaction,
    }
}

impl NotificationMailer {
    /// Enabled by `EMAIL_NOTIFICATIONS_ENABLED=true`. Uses the same provider
    /// selection as the verification and recovery workers.
    pub fn from_env(env: Environment) -> Result<Option<Self>, &'static str> {
        match std::env::var("EMAIL_NOTIFICATIONS_ENABLED").as_deref() {
            Ok("true") => {}
            Err(std::env::VarError::NotPresent) | Ok("false") => return Ok(None),
            _ => return Err("Invalid EMAIL_NOTIFICATIONS_ENABLED"),
        }
        let local = scope(env) == "sandbox";
        let timeout = number("EMAIL_TIMEOUT_SECONDS", 10, 1, 60)?;
        let admin_origin = match std::env::var(ADMIN_BASE_URL) {
            Err(std::env::VarError::NotPresent) => None,
            Ok(value) if value.trim().is_empty() => None,
            Ok(value) => Some(
                AppOrigin::parse(&value, local)
                    .map_err(|_| "Invalid NOTIFICATION_ADMIN_BASE_URL")?,
            ),
            Err(_) => return Err("Invalid NOTIFICATION_ADMIN_BASE_URL"),
        };
        Ok(Some(Self {
            delivery: email_delivery(local, timeout)?,
            origin: AppOrigin::from_env(local).map_err(|_| "Invalid NOTIFICATION_APP_BASE_URL")?,
            admin_origin,
            batch: number("EMAIL_NOTIFICATION_BATCH", 10, 1, 50)?,
            lease: (timeout + 20).max(30),
            backoff: number("EMAIL_RETRY_BASE_SECONDS", 5, 1, 300)?,
        }))
    }

    /// The explicit test harness: an in-process adapter and a fixed origin.
    pub fn sandbox(delivery: Arc<dyn EmailDelivery>, origin: AppOrigin) -> Self {
        Self {
            delivery,
            origin,
            admin_origin: None,
            batch: 10,
            lease: 30,
            backoff: 5,
        }
    }

    /// Claims and sends one batch. Returns whether anything was claimed.
    pub async fn tick(&self, pool: &PgPool) -> sqlx::Result<bool> {
        let claims = sqlx::query_as::<_, Claim>(
            "SELECT delivery_id, lease, email, template_id, template_data, category, attempt
             FROM withdrawals.claim_notification_emails($1,$2,$3)",
        )
        .bind(self.batch)
        .bind(self.lease)
        .bind(self.delivery.idempotency_seconds())
        .fetch_all(pool)
        .await?;
        let claimed = !claims.is_empty();
        for claim in claims {
            let (outcome, reference, delay) = self.send(&claim).await;
            let status = sqlx::query_scalar::<_, String>(
                "SELECT withdrawals.finish_notification_email($1,$2,$3,$4,$5)",
            )
            .bind(claim.delivery_id)
            .bind(claim.lease)
            .bind(outcome)
            .bind(reference)
            .bind(delay)
            .fetch_one(pool)
            .await;
            match status {
                Ok(status) => tracing::info!(
                    delivery_id = %claim.delivery_id,
                    attempt = claim.attempt,
                    outcome,
                    status,
                    "Notification email delivery"
                ),
                // The lease ran out while sending; the settler decides it.
                Err(sqlx::Error::Database(e)) if e.code().as_deref() == Some("NT409") => {
                    tracing::warn!(delivery_id = %claim.delivery_id, "Notification email lease lost")
                }
                Err(error) => return Err(error),
            }
        }
        Ok(claimed)
    }

    /// The explicit test harness for administrative alert emails.
    pub fn with_admin_origin(mut self, origin: AppOrigin) -> Self {
        self.admin_origin = Some(origin);
        self
    }

    /// Whether administrative alert emails can be sent (a console origin is set).
    pub fn sends_admin_alerts(&self) -> bool {
        self.admin_origin.is_some()
    }

    /// Claims and sends one batch of administrative alert emails (DEC-060)
    /// under the same lease, retry and idempotency rules as customer email.
    /// Returns whether anything was claimed.
    pub async fn admin_tick(&self, pool: &PgPool) -> sqlx::Result<bool> {
        let Some(origin) = &self.admin_origin else {
            return Ok(false);
        };
        let claims = sqlx::query_as::<_, AdminClaim>(
            "SELECT delivery_id, lease, email, template_data, critical, attempt
             FROM withdrawals.claim_admin_emails($1,$2,$3)",
        )
        .bind(self.batch)
        .bind(self.lease)
        .bind(self.delivery.idempotency_seconds())
        .fetch_all(pool)
        .await?;
        let claimed = !claims.is_empty();
        for claim in claims {
            let (outcome, reference, delay) = match render_admin(&claim.template_data, origin) {
                Ok(email) if valid_email(&claim.email) => {
                    let message = Message {
                        kind: "admin-alert",
                        stream: if claim.critical {
                            Stream::Security
                        } else {
                            Stream::Transaction
                        },
                        from: SENDER,
                        to: [claim.email.clone()],
                        subject: email.subject,
                        text: email.text,
                        html: email.html,
                    };
                    self.deliver(claim.delivery_id, claim.attempt, &message)
                        .await
                }
                Ok(_) => ("PERMANENT", None, None),
                Err(_) => {
                    tracing::error!(delivery_id = %claim.delivery_id, "Admin alert template refused");
                    ("PERMANENT", None, None)
                }
            };
            let status = sqlx::query_scalar::<_, String>(
                "SELECT withdrawals.finish_admin_email($1,$2,$3,$4,$5)",
            )
            .bind(claim.delivery_id)
            .bind(claim.lease)
            .bind(outcome)
            .bind(reference)
            .bind(delay)
            .fetch_one(pool)
            .await;
            match status {
                Ok(status) => tracing::info!(
                    delivery_id = %claim.delivery_id,
                    attempt = claim.attempt,
                    outcome,
                    status,
                    "Admin alert email delivery"
                ),
                Err(sqlx::Error::Database(e)) if e.code().as_deref() == Some("NT409") => {
                    tracing::warn!(delivery_id = %claim.delivery_id, "Admin alert email lease lost")
                }
                Err(error) => return Err(error),
            }
        }
        Ok(claimed)
    }

    async fn send(&self, claim: &Claim) -> (&'static str, Option<String>, Option<i32>) {
        if !valid_email(&claim.email) {
            return ("PERMANENT", None, None);
        }
        let Ok(email) = render(&claim.template_id, &claim.template_data, &self.origin) else {
            tracing::error!(delivery_id = %claim.delivery_id, template = %claim.template_id, "Notification template refused");
            return ("PERMANENT", None, None);
        };
        let message = Message {
            kind: "notification",
            stream: stream_for(&claim.category),
            from: SENDER,
            to: [claim.email.clone()],
            subject: email.subject,
            text: email.text,
            html: email.html,
        };
        self.deliver(claim.delivery_id, claim.attempt, &message)
            .await
    }

    /// Sends one message under its delivery's idempotency key and maps the
    /// adapter's answer to the queue's outcome and retry delay.
    async fn deliver(
        &self,
        delivery_id: Uuid,
        attempt: i32,
        message: &Message,
    ) -> (&'static str, Option<String>, Option<i32>) {
        let backoff = (self.backoff << (attempt - 1).clamp(0, 12)).min(900);
        match self.delivery.send(delivery_id, message).await {
            Delivery::Accepted(reference) => {
                // Local adapters give no reference; the delivery's own ID is
                // a stable stand-in that no provider report can match.
                let reference = reference
                    .filter(|r| valid_reference(r))
                    .unwrap_or_else(|| format!("local/{delivery_id}"));
                ("ACCEPTED", Some(reference), None)
            }
            Delivery::Permanent => ("PERMANENT", None, None),
            Delivery::Transient => ("TRANSIENT", None, Some(backoff)),
            Delivery::RateLimited(seconds) => (
                "RATE_LIMITED",
                None,
                Some(backoff.max(seconds.min(86_400) as i32)),
            ),
            Delivery::Uncertain => ("NO_ANSWER", None, Some(backoff)),
            // An earlier attempt with this delivery's key reached the
            // provider. Not proof of acceptance, and never resent.
            Delivery::Duplicate => ("DUPLICATE", None, None),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn security_and_account_notices_use_the_security_sender() {
        assert_eq!(stream_for("SECURITY"), Stream::Security);
        assert_eq!(stream_for("ACCOUNT"), Stream::Security);
        for category in ["PAYMENT_ACTIVITY", "STATUS_UPDATE", "REFUND", "SUPPORT"] {
            assert_eq!(stream_for(category), Stream::Transaction);
        }
    }
}
