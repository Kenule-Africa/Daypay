//! Account security capabilities of the isolated verifier (DEC-040): the
//! session owner's credential for checking a current password, the password
//! change itself and the account's own security history. Each call carries a
//! fresh assertion signed with the verifier key; PostgreSQL resolves the
//! account from the session digest and never returns a token or hash other
//! than the owner's own stored credential to this process.
use super::{PgSessions, session_error};
use crate::credentials::passwords::CredentialError;
use crate::sessions::service::{
    AccountSecurity, LoginCredential, PasswordChange, PasswordChangeResult, SecurityActivity,
};
use uuid::Uuid;

impl AccountSecurity for PgSessions {
    async fn session_credential(
        &self,
        digest: &str,
    ) -> Result<Option<LoginCredential>, CredentialError> {
        let (issued, tag) = self.proof("session_credential", &[digest]);
        let row: Option<(Uuid, String)> = sqlx::query_as(
            "SELECT customer_id,password_hash FROM identity.auth_session_credential($1,$2,$3,$4)
             WHERE octet_length(password_hash)<=$5",
        )
        .bind(self.release)
        .bind(digest)
        .bind(issued)
        .bind(tag)
        .bind(crate::credentials::hashing::MAX_PHC_BYTES as i32)
        .fetch_optional(&self.pool)
        .await
        .map_err(session_error)?;
        Ok(row.map(|(customer_id, password_hash)| LoginCredential {
            customer_id,
            password_hash,
        }))
    }

    async fn change_password(
        &self,
        digest: &str,
        replacement: &str,
        credential: Option<(&str, &str)>,
    ) -> Result<Option<PasswordChangeResult>, CredentialError> {
        let (fingerprint, new_hash) = credential.unzip();
        let (issued, tag) = self.proof(
            "change_password",
            &[
                digest,
                replacement,
                fingerprint.unwrap_or(""),
                &super::digest(new_hash.unwrap_or("")),
            ],
        );
        let row: Option<(String, bool, i64)> = sqlx::query_as(
            "SELECT outcome,persistent,
                greatest(0,floor(extract(epoch FROM absolute_expires_at-clock_timestamp())))::bigint
             FROM identity.auth_change_password($1,$2,$3,$4,$5,$6,$7)",
        )
        .bind(self.release)
        .bind(digest)
        .bind(replacement)
        .bind(fingerprint)
        .bind(new_hash)
        .bind(issued)
        .bind(tag)
        .fetch_optional(&self.pool)
        .await
        .map_err(session_error)?;
        let Some((outcome, persistent, remaining)) = row else {
            return Ok(None);
        };
        let outcome = match outcome.as_str() {
            "CHANGED" => PasswordChange::Changed,
            "REJECTED" => PasswordChange::Rejected,
            "LIMITED" => PasswordChange::Limited,
            "STALE" => PasswordChange::Stale,
            "INVALID" => PasswordChange::Invalid,
            _ => return Err(CredentialError::Unavailable),
        };
        Ok(Some(PasswordChangeResult {
            outcome,
            persistent,
            remaining_seconds: Some(remaining),
        }))
    }

    async fn security_activity(
        &self,
        digest: &str,
    ) -> Result<Option<Vec<SecurityActivity>>, CredentialError> {
        let (issued, tag) = self.proof("security_activity", &[digest]);
        type Row = (String, String, Option<String>, Option<String>, bool);
        let rows: Vec<Row> = sqlx::query_as(
            r#"SELECT to_char(occurred_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                activity,detail,device,is_current
               FROM identity.auth_security_activity($1,$2,$3,$4)"#,
        )
        .bind(self.release)
        .bind(digest)
        .bind(issued)
        .bind(tag)
        .fetch_all(&self.pool)
        .await
        .map_err(session_error)?;
        // An unauthenticated caller and an account with no history both
        // return no rows; the list endpoint authenticates separately.
        Ok(Some(
            rows.into_iter()
                .map(
                    |(occurred_at, activity, detail, device, is_current)| SecurityActivity {
                        occurred_at,
                        activity,
                        detail,
                        device,
                        is_current,
                    },
                )
                .collect(),
        ))
    }
}
