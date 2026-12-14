-- A DBA queues a single authorized recovery attempt. A lost response needs a fresh authorization.
CREATE TABLE custody.provider_export_requests (
    approval_reference text PRIMARY KEY CHECK(length(btrim(approval_reference)) BETWEEN 1 AND 160),
    provider_wallet_id uuid NOT NULL REFERENCES custody.provider_wallets,
    requested_by name NOT NULL DEFAULT session_user,
    requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    attempted_at timestamptz
);
CREATE UNIQUE INDEX one_pending_export ON custody.provider_export_requests(provider_wallet_id) WHERE attempted_at IS NULL;
CREATE FUNCTION custody.claim_provider_export() RETURNS TABLE(wallet uuid,external_id text,address_map jsonb)
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    WITH candidate AS (
        SELECT r.approval_reference,w.id,w.external_wallet_id,w.addresses
        FROM custody.provider_export_requests r JOIN custody.provider_wallets w ON w.id=r.provider_wallet_id
        WHERE r.attempted_at IS NULL AND r.requested_at>clock_timestamp()-interval '15 minutes'
          AND w.environment=integrations.declared_environment() AND w.status='CREATED'
          AND custody.key_issuing_provider(w.provider_id)
          AND NOT EXISTS(SELECT FROM custody.provider_binding_quarantines q WHERE q.provider_wallet_id=w.id)
          AND NOT EXISTS(SELECT FROM custody.provider_credentials c WHERE c.provider_wallet_id=w.id)
          AND NOT EXISTS(SELECT FROM custody.wallet_keys k WHERE k.customer_id=w.customer_id AND k.provider_id=w.provider_id
              AND k.algorithm='SECP256K1')
        ORDER BY r.requested_at LIMIT 1 FOR UPDATE OF r SKIP LOCKED)
    UPDATE custody.provider_export_requests r SET attempted_at=clock_timestamp() FROM candidate c
        WHERE r.approval_reference=c.approval_reference RETURNING c.id,c.external_wallet_id,c.addresses
$$;
REVOKE ALL ON FUNCTION custody.claim_provider_export() FROM PUBLIC;
