//! Transaction PIN capabilities of the isolated verifier (DEC-055). Each call
//! carries a fresh assertion signed with the verifier key; PostgreSQL resolves
//! the account from the session digest and returns no hash other than the
//! session owner's own PIN hash to this process.
use super::{PgSessions, session_error};
use crate::credentials::passwords::CredentialError;
use crate::sessions::service::{
    PinAttempt, PinReset, PinResetRequest, PinStatus, PinStored, TransactionPins,
};

impl TransactionPins for PgSessions {
    async fn pin_status(&self, digest: &str) -> Result<Option<PinStatus>, CredentialError> {
        let (issued, tag) = self.proof("pin_status", &[digest]);
        let row: Option<(bool, Option<String>)> = sqlx::query_as(
            r#"SELECT configured,to_char(locked_until AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"')
               FROM identity.auth_pin_status($1,$2,$3,$4)"#,
        )
        .bind(self.release)
        .bind(digest)
        .bind(issued)
        .bind(tag)
        .fetch_optional(&self.pool)
        .await
        .map_err(session_error)?;
        Ok(row.map(|(configured, locked_until)| PinStatus {
            configured,
            locked_until,
        }))
    }

    async fn pin_attempt(&self, digest: &str) -> Result<Option<PinAttempt>, CredentialError> {
        let (issued, tag) = self.proof("pin_attempt", &[digest]);
        let row: Option<(String, Option<String>, i32, Option<String>)> = sqlx::query_as(
            r#"SELECT outcome,pin_hash,remaining,
                    to_char(locked_until AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"')
                   FROM identity.auth_pin_attempt($1,$2,$3,$4)
                   WHERE pin_hash IS NULL OR octet_length(pin_hash)<=$5"#,
        )
        .bind(self.release)
        .bind(digest)
        .bind(issued)
        .bind(tag)
        .bind(crate::credentials::hashing::MAX_PHC_BYTES as i32)
        .fetch_optional(&self.pool)
        .await
        .map_err(session_error)?;
        let Some((outcome, hash, remaining, until)) = row else {
            return Ok(None);
        };
        Ok(Some(match (outcome.as_str(), hash, until) {
            ("READY", Some(hash), _) => PinAttempt::Ready { hash, remaining },
            ("LOCKED", _, Some(until)) => PinAttempt::Locked { until },
            ("MISSING", _, _) => PinAttempt::Missing,
            _ => return Err(CredentialError::Unavailable),
        }))
    }

    async fn pin_accept(&self, digest: &str, fingerprint: &str) -> Result<bool, CredentialError> {
        let (issued, tag) = self.proof("pin_accept", &[digest, fingerprint]);
        let accepted: Option<bool> =
            sqlx::query_scalar("SELECT identity.auth_pin_accept($1,$2,$3,$4,$5)")
                .bind(self.release)
                .bind(digest)
                .bind(fingerprint)
                .bind(issued)
                .bind(tag)
                .fetch_one(&self.pool)
                .await
                .map_err(session_error)?;
        Ok(accepted.unwrap_or(false))
    }

    async fn set_pin(
        &self,
        digest: &str,
        fingerprint: Option<&str>,
        new_hash: &str,
    ) -> Result<Option<PinStored>, CredentialError> {
        let (issued, tag) = self.proof(
            "set_pin",
            &[digest, fingerprint.unwrap_or(""), &super::digest(new_hash)],
        );
        let outcome: Option<String> =
            sqlx::query_scalar("SELECT identity.auth_set_pin($1,$2,$3,$4,$5,$6)")
                .bind(self.release)
                .bind(digest)
                .bind(fingerprint)
                .bind(new_hash)
                .bind(issued)
                .bind(tag)
                .fetch_one(&self.pool)
                .await
                .map_err(session_error)?;
        outcome
            .map(|outcome| match outcome.as_str() {
                "SET" => Ok(PinStored::Set),
                "CHANGED" => Ok(PinStored::Changed),
                "EXISTS" => Ok(PinStored::Exists),
                "STALE" => Ok(PinStored::Stale),
                "INVALID" => Ok(PinStored::Invalid),
                _ => Err(CredentialError::Unavailable),
            })
            .transpose()
    }

    async fn request_pin_reset(
        &self,
        digest: &str,
        cooldown_seconds: i32,
        requests_per_hour: i32,
    ) -> Result<Option<PinResetRequest>, CredentialError> {
        let (cooldown, hourly) = (cooldown_seconds.to_string(), requests_per_hour.to_string());
        let (issued, tag) = self.proof("request_pin_reset", &[digest, &cooldown, &hourly]);
        let outcome: Option<String> =
            sqlx::query_scalar("SELECT identity.auth_request_pin_reset($1,$2,$3,$4,$5,$6)")
                .bind(self.release)
                .bind(digest)
                .bind(cooldown_seconds)
                .bind(requests_per_hour)
                .bind(issued)
                .bind(tag)
                .fetch_one(&self.pool)
                .await
                .map_err(session_error)?;
        outcome
            .map(|outcome| match outcome.as_str() {
                "QUEUED" => Ok(PinResetRequest::Queued),
                "THROTTLED" => Ok(PinResetRequest::Throttled),
                "NOT_SET" => Ok(PinResetRequest::NotSet),
                "INELIGIBLE" => Ok(PinResetRequest::Ineligible),
                _ => Err(CredentialError::Unavailable),
            })
            .transpose()
    }

    async fn reset_pin(
        &self,
        digest: &str,
        code: &str,
        new_hash: &str,
        guesses: i32,
    ) -> Result<Option<PinReset>, CredentialError> {
        let count = guesses.to_string();
        let (issued, tag) = self.proof(
            "reset_pin",
            &[digest, code, &super::digest(new_hash), &count],
        );
        let outcome: Option<String> =
            sqlx::query_scalar("SELECT identity.auth_reset_pin($1,$2,$3,$4,$5,$6,$7)")
                .bind(self.release)
                .bind(digest)
                .bind(code)
                .bind(new_hash)
                .bind(guesses)
                .bind(issued)
                .bind(tag)
                .fetch_one(&self.pool)
                .await
                .map_err(session_error)?;
        outcome
            .map(|outcome| match outcome.as_str() {
                "RESET" => Ok(PinReset::Reset),
                "REJECTED" => Ok(PinReset::Rejected),
                "EXPIRED" => Ok(PinReset::Expired),
                "INVALID" => Ok(PinReset::Invalid),
                _ => Err(CredentialError::Unavailable),
            })
            .transpose()
    }
}
