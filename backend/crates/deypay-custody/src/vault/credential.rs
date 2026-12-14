//! Opaque provider credentials never enter the signing-key inventory.
use super::{CustodyError, RootKey, Vault};
use crate::envelope::{self, EnvelopeError};
use crate::protector::KeyProtector;
use crate::secret::{DataKey, SecretText};
use aes_gcm::Aes256Gcm;
use aes_gcm::aead::{AeadInPlace, KeyInit};
use sqlx::{Postgres, Row, Transaction};
use uuid::Uuid;
use zeroize::Zeroizing;

pub(crate) struct CaptureKey {
    dek: DataKey,
    wrapped: Vec<u8>,
    root: Uuid,
}

fn wrap_context(wallet: Uuid, root: Uuid) -> Vec<u8> {
    [
        b"deypay/onswitch/credential-dek/v1".as_slice(),
        wallet.as_bytes(),
        root.as_bytes(),
    ]
    .concat()
}

fn credential_context(wallet: Uuid, external: &str, digest: &[u8]) -> Vec<u8> {
    // The immutable internal wallet UUID identifies one provider, environment and customer.
    [
        b"deypay/onswitch/creation-credential/aes256gcm/v1".as_slice(),
        wallet.as_bytes(),
        external.as_bytes(),
        digest,
    ]
    .concat()
}

pub(crate) struct CapturedCredential {
    pub external: String,
    pub digest: Vec<u8>,
    pub secret: SecretText,
}

impl<P: KeyProtector> Vault<P> {
    pub(crate) async fn prepare_capture(&self, wallet: Uuid) -> Result<CaptureKey, CustodyError> {
        let root = self.active_root(self.pool()).await?;
        let dek = DataKey::generate()?;
        let context = wrap_context(wallet, root.id.get());
        let wrapped = self.protector.wrap(&root.reference, &dek, &context).await?;
        let checked = self
            .protector
            .unwrap(&root.reference, &wrapped, &context)
            .await?;
        if checked.expose() != dek.expose() {
            return Err(EnvelopeError::Authentication.into());
        }
        Ok(CaptureKey {
            dek,
            wrapped,
            root: root.id.get(),
        })
    }

    pub(crate) async fn capture(
        &self,
        wallet: Uuid,
        lease: Option<Uuid>,
        external: &str,
        digest: &[u8],
        secret: &SecretText,
        key: CaptureKey,
    ) -> Result<(), CustodyError> {
        let sealed = envelope::seal_bytes(
            &key.dek,
            &credential_context(wallet, external, digest),
            secret.expose().as_bytes(),
        )?;
        sqlx::query("SELECT custody.capture_provider_credential($1,$2,$3,$4,$5,$6,$7,$8)")
            .bind(wallet)
            .bind(lease)
            .bind(external)
            .bind(digest)
            .bind(sealed.nonce)
            .bind(sealed.ciphertext)
            .bind(key.wrapped)
            .bind(key.root)
            .execute(self.pool())
            .await?;
        Ok(())
    }

    pub(crate) async fn captured(
        &self,
        wallet: Uuid,
        request: Uuid,
    ) -> Result<Option<CapturedCredential>, CustodyError> {
        let mut tx = self.begin().await?;
        let saved = self.open_credential(&mut tx, wallet, request).await?;
        tx.commit().await?;
        Ok(saved.map(|(credential, _)| credential))
    }

    async fn open_credential(
        &self,
        tx: &mut Transaction<'_, Postgres>,
        wallet: Uuid,
        scope: Uuid,
    ) -> Result<Option<(CapturedCredential, DataKey)>, CustodyError> {
        let row = sqlx::query("SELECT * FROM custody.provider_credential($1,$2)")
            .bind(wallet)
            .bind(scope)
            .fetch_optional(&mut **tx)
            .await?;
        let Some(row) = row else { return Ok(None) };
        if row.try_get::<&str, _>("protector")? != self.protector.kind() {
            return Err(CustodyError::RootKey);
        }
        let dek = self
            .protector
            .unwrap(
                row.try_get("key_reference")?,
                row.try_get("wrapped_dek")?,
                &wrap_context(wallet, row.try_get("root_key_id")?),
            )
            .await?;
        let nonce: &[u8] = row.try_get("nonce")?;
        if nonce.len() != 12 {
            return Err(EnvelopeError::Malformed.into());
        }
        let external: String = row.try_get("external_wallet_id")?;
        let digest: Vec<u8> = row.try_get("address_digest")?;
        let mut bytes = Zeroizing::new(row.try_get::<Vec<u8>, _>("ciphertext")?);
        Aes256Gcm::new(dek.expose().into())
            .decrypt_in_place(
                aes_gcm::Nonce::from_slice(nonce),
                &credential_context(wallet, &external, &digest),
                &mut *bytes,
            )
            .map_err(|_| EnvelopeError::Authentication)?;
        let text = std::str::from_utf8(&bytes).map_err(|_| EnvelopeError::Malformed)?;
        let secret =
            SecretText::new(Zeroizing::new(text.to_owned())).ok_or(EnvelopeError::Malformed)?;
        Ok(Some((
            CapturedCredential {
                external,
                digest,
                secret,
            },
            dek,
        )))
    }

    pub(super) async fn rewrap_credentials(
        &self,
        tx: &mut Transaction<'_, Postgres>,
        approval: Uuid,
        root: &RootKey,
    ) -> Result<usize, CustodyError> {
        let wallets: Vec<Uuid> =
            sqlx::query_scalar("SELECT custody.credential_rewrap_batch($1,$2)")
                .bind(approval)
                .bind(super::REWRAP_BATCH)
                .fetch_all(&mut **tx)
                .await?;
        for wallet in &wallets {
            let (_, dek) = self
                .open_credential(tx, *wallet, approval)
                .await?
                .ok_or(CustodyError::RootKey)?;
            let context = wrap_context(*wallet, root.id.get());
            let wrapped = self.protector.wrap(&root.reference, &dek, &context).await?;
            let check = self
                .protector
                .unwrap(&root.reference, &wrapped, &context)
                .await?;
            if check.expose() != dek.expose() {
                return Err(EnvelopeError::Authentication.into());
            }
            sqlx::query("SELECT custody.record_credential_rewrap($1,$2,$3)")
                .bind(approval)
                .bind(wallet)
                .bind(wrapped)
                .execute(&mut **tx)
                .await?;
        }
        Ok(wallets.len())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_provider_credential_authenticates_its_wallet_id_and_address_map() {
        let wallet = Uuid::from_u128(1);
        let id = "123456789012345678901234";
        let digest = [3; 32];
        let dek = DataKey::generate().unwrap();
        let context = credential_context(wallet, id, &digest);
        let sealed = envelope::seal_bytes(&dek, &context, b"test-provider-credential").unwrap();
        let cipher = Aes256Gcm::new(dek.expose().into());
        for other in [
            credential_context(Uuid::from_u128(2), id, &digest),
            credential_context(wallet, "223456789012345678901234", &digest),
            credential_context(wallet, id, &[0; 32]),
        ] {
            assert!(
                cipher
                    .decrypt_in_place(
                        aes_gcm::Nonce::from_slice(&sealed.nonce),
                        &other,
                        &mut sealed.ciphertext.clone()
                    )
                    .is_err()
            );
        }
        let mut opened = sealed.ciphertext;
        cipher
            .decrypt_in_place(
                aes_gcm::Nonce::from_slice(&sealed.nonce),
                &context,
                &mut opened,
            )
            .unwrap();
        assert_eq!(opened, b"test-provider-credential");
    }
}
