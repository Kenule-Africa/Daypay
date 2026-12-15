-- DEC-030: compare provider evidence using the same chain-specific rules as
-- recipient registration. Retain the reported values and digest unchanged.
CREATE OR REPLACE FUNCTION withdrawals.record_revenue_wallet(p_wallet uuid, p_external_wallet_id text, p_addresses jsonb,
    p_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_wallet payments.revenue_wallets%ROWTYPE;
    v_status text;
    v_normalized jsonb;
BEGIN
    IF p_addresses IS NULL OR jsonb_typeof(p_addresses) <> 'object' OR p_sha256 IS NULL OR length(p_sha256) <> 32 THEN
        RAISE EXCEPTION 'invalid wallet record' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_wallet FROM payments.revenue_wallets w WHERE w.id = p_wallet AND w.retired_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'UNKNOWN';
    END IF;
    SELECT coalesce(jsonb_object_agg(upper(e.key), e.value), '{}'::jsonb) INTO v_normalized
    FROM jsonb_each_text(p_addresses) e
    WHERE e.key ~ '^[A-Za-z0-9_-]{1,32}$' AND e.value ~ '^[!-~]{1,128}$';
    v_status := CASE
        WHEN p_external_wallet_id IS DISTINCT FROM v_wallet.external_wallet_id THEN 'MISMATCH'
        WHEN NOT EXISTS (SELECT 1 FROM payments.revenue_recipients r WHERE r.revenue_wallet_id = p_wallet
                         AND r.retired_at IS NULL) THEN 'MISMATCH'
        WHEN EXISTS (SELECT 1 FROM payments.revenue_recipients r
                     JOIN wallets.asset_networks an ON an.id = r.asset_network_id
                     LEFT JOIN wallets.networks n ON n.id = an.network_id
                     LEFT JOIN integrations.provider_networks pn ON pn.network_id = an.network_id
                          AND pn.provider_id = v_wallet.provider_id AND pn.retired_at IS NULL
                     WHERE r.revenue_wallet_id = p_wallet AND r.retired_at IS NULL
                       AND (pn.id IS NULL OR wallets.canonical_address(n.chain_family,
                            v_normalized ->> upper(pn.provider_network_code)) IS DISTINCT FROM r.address))
            THEN 'MISMATCH'
        ELSE 'VERIFIED' END;
    UPDATE payments.revenue_wallets w SET verification_status = v_status, reported_addresses = v_normalized,
        verification_sha256 = p_sha256, verified_at = clock_timestamp()
    WHERE w.id = p_wallet;
    IF v_status IS DISTINCT FROM v_wallet.verification_status THEN
        INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
        VALUES ('SYSTEM', NULL, 'REVENUE_WALLET_' || v_status, 'REVENUE_WALLET', p_wallet, NULL,
            jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex')));
    END IF;
    RETURN v_status;
END;
$$;

CREATE OR REPLACE FUNCTION withdrawals.revenue_recipient(p_asset_network uuid, p_provider uuid, p_required boolean)
RETURNS TABLE(recipient_id uuid, address text, revenue_wallet_id uuid)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_found record;
BEGIN
    SELECT r.id, r.address, w.id AS wallet INTO v_found
    FROM payments.revenue_recipients r
    JOIN payments.revenue_wallets w ON w.id = r.revenue_wallet_id
    JOIN wallets.asset_networks an ON an.id = r.asset_network_id
    JOIN wallets.networks n ON n.id = an.network_id
    JOIN integrations.provider_networks pn ON pn.network_id = an.network_id AND pn.provider_id = w.provider_id
         AND pn.retired_at IS NULL
    WHERE r.asset_network_id = p_asset_network AND r.retired_at IS NULL AND w.retired_at IS NULL
      AND w.provider_id = p_provider AND w.environment = integrations.declared_environment()
      AND w.verification_status = 'VERIFIED' AND w.verified_at > clock_timestamp() - interval '2 days'
      AND wallets.canonical_address(n.chain_family, w.reported_addresses ->> upper(pn.provider_network_code)) = r.address;
    IF NOT FOUND THEN
        IF p_required THEN
            RAISE EXCEPTION 'the revenue recipient for this route is not configured and verified'
                USING ERRCODE = 'PY007';
        END IF;
        RETURN;
    END IF;
    RETURN QUERY SELECT v_found.id, v_found.address, v_found.wallet;
END;
$$;
