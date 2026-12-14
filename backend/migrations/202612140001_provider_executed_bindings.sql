-- Provider address bindings, execution authorization and recovery are separate facts.
-- Terminal request history and encrypted credentials stay immutable.
CREATE TABLE wallets.provider_binding_reassessments (
    request_id uuid PRIMARY KEY REFERENCES wallets.wallet_provisioning_requests,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    recorded_by name NOT NULL DEFAULT session_user
);
CREATE TABLE custody.provider_binding_quarantines (
    provider_wallet_id uuid PRIMARY KEY REFERENCES custody.provider_wallets,
    customer_id uuid NOT NULL REFERENCES identity.users,
    request_id uuid NOT NULL REFERENCES wallets.wallet_provisioning_requests,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX provider_binding_quarantine_customer ON custody.provider_binding_quarantines(customer_id);

CREATE FUNCTION custody.captured_wallet_identity(p_wallet uuid,p_request uuid)
RETURNS TABLE(external_wallet_id text,address_digest bytea)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT c.external_wallet_id,c.address_digest FROM custody.provider_credentials c
    JOIN custody.provider_wallets pw ON pw.id=c.provider_wallet_id
    JOIN wallets.wallet_profiles w ON w.user_id=pw.customer_id
    JOIN wallets.wallet_provisioning_requests q ON q.wallet_profile_id=w.id AND q.provider_id=pw.provider_id
    WHERE c.provider_wallet_id=p_wallet AND q.id=p_request AND q.status IN ('SUBMITTED','UNKNOWN')
$$;
REVOKE ALL ON FUNCTION custody.captured_wallet_identity(uuid,uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION custody.begin_wallet_provisioning(p_request uuid, p_lease_seconds integer)
RETURNS TABLE(action text, provider_wallet_id uuid, wallet_reference text, external_wallet_id text,
    customer_id uuid, network_id uuid, network_code text, chain_family text, provider_address_key text,
    address text, key_in_custody boolean, lease uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_environment constant text := integrations.declared_environment();
    v_request record;
    v_step text;
    v_wallet custody.provider_wallets%ROWTYPE;
    v_label text;
    v_address text;
    v_lease uuid;
    v_action text;
    v_name text;
BEGIN
    IF NOT coalesce(p_lease_seconds BETWEEN 30 AND 600, false) THEN
        RAISE EXCEPTION 'invalid provisioning lease' USING ERRCODE = 'CU001';
    END IF;
    SELECT r.id, r.provider_id, r.status, w.user_id, an.network_id, n.code, n.chain_family INTO v_request
    FROM wallets.wallet_provisioning_requests r
    JOIN wallets.wallet_profiles w ON w.id = r.wallet_profile_id
    JOIN wallets.asset_networks an ON an.id = r.asset_network_id
    JOIN wallets.networks n ON n.id = an.network_id
    WHERE r.id = p_request;
    IF NOT FOUND OR NOT custody.key_issuing_provider(v_request.provider_id) THEN
        RAISE EXCEPTION 'not a custody-provisioned address request' USING ERRCODE = 'CU002';
    END IF;
    SELECT pn.provider_network_code INTO v_label FROM integrations.provider_networks pn
    WHERE pn.provider_id = v_request.provider_id AND pn.network_id = v_request.network_id AND pn.retired_at IS NULL;
    -- Revalidates a pending request (wallet, customer, KYC, holds, network,
    -- activation and provider eligibility) under the wallet lock and marks it
    -- SUBMITTED; a submitted request is only resolved, never re-checked.
    v_step := wallets.begin_provisioning(p_request);
    IF v_label IS NULL AND v_step <> 'DONE' THEN
        PERFORM custody.fail_wallet_provisioning(p_request,'NETWORK_MAPPING_UNAVAILABLE');
        v_step := 'DONE';
    END IF;
    IF v_step = 'DONE' THEN
        RETURN QUERY SELECT 'DONE'::text, NULL::uuid, NULL::text, NULL::text, v_request.user_id, v_request.network_id,
            v_request.code, v_request.chain_family, coalesce(upper(v_label),''), NULL::text, false, NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO custody.provider_wallets(provider_id, environment, customer_id, wallet_reference)
    VALUES (v_request.provider_id, v_environment, v_request.user_id, 'Dp' || replace(gen_random_uuid()::text, '-', ''))
    ON CONFLICT (provider_id, environment, customer_id) DO NOTHING;
    SELECT * INTO STRICT v_wallet FROM custody.provider_wallets pw
    WHERE pw.provider_id = v_request.provider_id AND pw.environment = v_environment
      AND pw.customer_id = v_request.user_id
    FOR UPDATE;
    IF v_wallet.status = 'CREATED' THEN
        v_address := v_wallet.addresses ->> upper(v_label);
        RETURN QUERY SELECT 'ATTACH'::text, v_wallet.id, v_wallet.wallet_reference, v_wallet.external_wallet_id,
            v_request.user_id, v_request.network_id, v_request.code, v_request.chain_family, upper(v_label),
            v_address, false, NULL::uuid;
        RETURN;
    END IF;
    IF v_wallet.status = 'REVIEW' THEN
        RETURN QUERY SELECT 'REVIEW'::text, v_wallet.id, NULL::text, NULL::text, v_request.user_id, v_request.network_id,
            v_request.code, v_request.chain_family, upper(v_label), NULL::text, false, NULL::uuid;
        RETURN;
    END IF;
    IF v_wallet.status = 'SUBMITTING' AND v_wallet.locked_until > clock_timestamp() THEN
        RETURN QUERY SELECT 'BUSY'::text, v_wallet.id, NULL::text, NULL::text, v_request.user_id, v_request.network_id,
            v_request.code, v_request.chain_family, upper(v_label), NULL::text, false, NULL::uuid;
        RETURN;
    END IF;
    -- An expired lease may have sent the creation: it is resolved by lookup.
    v_action := CASE WHEN v_wallet.status IN ('UNKNOWN','SUBMITTING') OR (v_wallet.wallet_reference LIKE 'deypay-wal-%' AND v_wallet.dispatch_name IS NULL AND v_wallet.dispatched_at IS NOT NULL) OR (v_wallet.status = 'PENDING' AND v_wallet.dispatched_at IS NOT NULL) THEN 'RECOVER' ELSE 'CREATE' END;
    IF v_action = 'CREATE' AND v_wallet.attempt_count >= 5 THEN
        PERFORM wallets.record_provisioning_result(p_request, 'FAILED', NULL, NULL, NULL,
            'PROVIDER_WALLET_ATTEMPTS_EXHAUSTED');
        RETURN QUERY SELECT 'DONE'::text, v_wallet.id, NULL::text, NULL::text, v_request.user_id, v_request.network_id,
            v_request.code, v_request.chain_family, upper(v_label), NULL::text, false, NULL::uuid;
        RETURN;
    END IF;
    v_name := coalesce(v_wallet.dispatch_name, v_wallet.wallet_reference);
    IF v_action = 'CREATE' AND v_name LIKE 'deypay-wal-%' THEN
        v_name := 'Dp' || replace(substr(v_name,12), '-', '');
        UPDATE custody.provider_wallets SET dispatch_name = v_name WHERE id = v_wallet.id;
    END IF;
    v_lease := gen_random_uuid();
    IF v_wallet.status = 'SUBMITTING' THEN
        -- Expired: record the uncertainty before leasing it again.
        UPDATE custody.provider_wallets pw SET status = 'UNKNOWN', lease_token = NULL, locked_until = NULL,
            last_error_code = 'LEASE_EXPIRED'
        WHERE pw.id = v_wallet.id;
    END IF;
    UPDATE custody.provider_wallets pw SET status = 'SUBMITTING', lease_token = v_lease,
        locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds),
        attempt_count = CASE WHEN v_action = 'CREATE' THEN pw.attempt_count + 1 ELSE pw.attempt_count END,
        dispatched_at = CASE WHEN v_action = 'CREATE' THEN clock_timestamp() ELSE pw.dispatched_at END
    WHERE pw.id = v_wallet.id;
    PERFORM custody.audit('SYSTEM', NULL, 'PROVIDER_WALLET_' || v_action, 'custody.provider_wallet', v_wallet.id,
        NULL, jsonb_build_object('component', 'custody-signer', 'request_id', p_request));
    RETURN QUERY SELECT v_action, v_wallet.id, v_name, v_wallet.chosen_external_wallet_id,
        v_request.user_id, v_request.network_id, v_request.code, v_request.chain_family, upper(v_label), NULL::text,
        false, v_lease;
END;
$$;

CREATE OR REPLACE FUNCTION custody.confirm_wallet_provisioning(p_request uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM wallets.wallet_addresses a
        JOIN wallets.wallet_profiles w ON w.id=a.wallet_profile_id
        JOIN custody.provider_wallets pw ON pw.customer_id=w.user_id AND pw.provider_id=a.provider_id
        JOIN integrations.provider_networks pn ON pn.provider_id=pw.provider_id AND pn.network_id=a.network_id
        WHERE a.provisioning_request_id=p_request AND a.status='ACTIVE' AND a.verification_status='VERIFIED'
          AND pw.environment=integrations.declared_environment() AND pw.status='CREATED' AND pn.retired_at IS NULL
          AND pw.addresses->>upper(pn.provider_network_code)=a.address
          AND a.evidence_reference='onswitch:GET /wallet/' || pw.external_wallet_id AND length(a.evidence_sha256)=32
          AND NOT EXISTS (SELECT 1 FROM custody.provider_binding_quarantines q WHERE q.provider_wallet_id=pw.id)) THEN
        RAISE EXCEPTION 'authenticated address binding required' USING ERRCODE='CU003';
    END IF;
    RETURN 'PROVISIONED';
END;
$$;

CREATE OR REPLACE FUNCTION custody.fail_wallet_provisioning(p_request uuid, p_error_code text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_status text;
BEGIN
    IF p_error_code IS NULL OR p_error_code !~ '^[A-Z][A-Z0-9_]{1,63}$' THEN
        RAISE EXCEPTION 'a failure code is required' USING ERRCODE = 'CU001';
    END IF;
    SELECT r.status INTO v_status FROM wallets.wallet_provisioning_requests r WHERE r.id = p_request;
    IF v_status NOT IN ('SUBMITTED','UNKNOWN') OR NOT custody.key_issuing_provider(
            (SELECT r.provider_id FROM wallets.wallet_provisioning_requests r WHERE r.id = p_request)) THEN
        RETURN coalesce(v_status, 'UNKNOWN_REQUEST');
    END IF;
    IF p_error_code='PROVIDER_WALLET_INCONSISTENT' THEN
        PERFORM 1 FROM custody.signing_control WHERE singleton FOR UPDATE;
        INSERT INTO custody.provider_binding_quarantines(provider_wallet_id,customer_id,request_id)
        SELECT pw.id,w.user_id,q.id FROM wallets.wallet_provisioning_requests q
        JOIN wallets.wallet_profiles w ON w.id=q.wallet_profile_id
        JOIN custody.provider_wallets pw ON pw.customer_id=w.user_id AND pw.provider_id=q.provider_id
        WHERE q.id=p_request AND pw.environment=integrations.declared_environment()
        ON CONFLICT DO NOTHING;
    END IF;
    PERFORM wallets.record_provisioning_result(p_request, 'FAILED', NULL, NULL, NULL, p_error_code);
    PERFORM custody.audit('SYSTEM', NULL, 'PROVIDER_ADDRESS_REFUSED', 'wallets.provisioning_request', p_request,
        NULL, jsonb_build_object('component', 'custody-signer', 'error', p_error_code));
    RETURN 'FAILED';
END;
$$;

CREATE FUNCTION custody.binding_quarantined(p_customer uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT EXISTS (SELECT 1 FROM custody.provider_binding_quarantines q WHERE q.customer_id=p_customer)
$$;
REVOKE ALL ON FUNCTION custody.binding_quarantined(uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION wallets.restrictions(p_wallet uuid) RETURNS text[]
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT array_remove(ARRAY[
        CASE w.status WHEN 'PROVISIONING' THEN 'WALLET_PROVISIONING' WHEN 'RESTRICTED' THEN 'WALLET_RESTRICTED'
                      WHEN 'SUSPENDED' THEN 'WALLET_SUSPENDED' WHEN 'CLOSED' THEN 'WALLET_CLOSED' END,
        CASE WHEN u.status IN ('RESTRICTED','SUSPENDED','CLOSED','KYC_REJECTED')
                  OR custody.binding_quarantined(u.id)
                  OR EXISTS (SELECT 1 FROM compliance.account_restrictions r WHERE r.user_id = u.id AND r.active)
             THEN 'ACCOUNT_RESTRICTED' END,
        CASE WHEN u.status <> 'KYC_APPROVED' THEN 'KYC_REQUIRED' END,
        CASE WHEN NOT a.enabled OR a.suspended_at IS NOT NULL THEN 'ASSET_UNAVAILABLE' END,
        CASE WHEN c.on_hold THEN 'ASSET_ON_HOLD' END,
        CASE WHEN NOT (c.activated @> ARRAY['CUSTOMER_TRANSFER'] OR c.activated @> ARRAY['CUSTOMER_RESERVATION'])
             THEN 'FINANCIAL_ACTIVITY_NOT_ENABLED' END
    ], NULL)
    FROM wallets.wallet_profiles w
    JOIN identity.users u ON u.id = w.user_id
    JOIN wallets.assets a ON a.id = w.asset_id
    CROSS JOIN LATERAL ledger.asset_controls(w.asset_id) c
    WHERE w.id = p_wallet;
$$;

CREATE OR REPLACE FUNCTION custody.lock_provider_execution(p_customer uuid, p_network uuid, p_asset_network uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
BEGIN
    PERFORM 1 FROM custody.signing_control c WHERE c.singleton FOR SHARE;
    RETURN coalesce(custody.blocking_freeze(p_customer, NULL, p_network, p_asset_network),
        (SELECT q.provider_wallet_id FROM custody.provider_binding_quarantines q WHERE q.customer_id=p_customer LIMIT 1));
END;
$$;

-- Explicit operator action. The normal worker opens fresh attempts; history survives.
CREATE FUNCTION custody.remediate_provider_bindings() RETURNS integer
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE fixed integer;
BEGIN
    WITH eligible AS (
        SELECT r.id,pw.id AS wallet FROM wallets.wallet_provisioning_requests r
        JOIN wallets.wallet_profiles w ON w.id=r.wallet_profile_id
        JOIN custody.provider_wallets pw ON pw.customer_id=w.user_id AND pw.provider_id=r.provider_id
        WHERE custody.key_issuing_provider(pw.provider_id) AND pw.environment=integrations.declared_environment()
          AND r.status='FAILED' AND (r.last_error_code IN
            ('KEY_DOES_NOT_CONTROL_ADDRESS','INDEPENDENT_CONTROL_UNVERIFIED','RECOVERY_UNAVAILABLE')
            OR (r.last_error_code='PROVIDER_WALLET_REVIEW' AND pw.last_error_code='RECOVERY_UNAVAILABLE'))
          AND (pw.status IN ('CREATED','UNKNOWN') OR (pw.status='REVIEW' AND pw.last_error_code='RECOVERY_UNAVAILABLE'))
          AND (coalesce(pw.external_wallet_id,pw.chosen_external_wallet_id) IS NOT NULL OR EXISTS
            (SELECT 1 FROM custody.provider_credentials c WHERE c.provider_wallet_id=pw.id))
          AND NOT EXISTS (SELECT 1 FROM custody.provider_binding_quarantines q WHERE q.provider_wallet_id=pw.id)
    ), added AS (
        INSERT INTO wallets.provider_binding_reassessments(request_id)
        SELECT id FROM eligible ON CONFLICT DO NOTHING RETURNING request_id
    )
    SELECT count(*) INTO fixed FROM added;
    UPDATE custody.provider_wallets pw SET status='UNKNOWN'
    WHERE pw.status='REVIEW' AND pw.last_error_code='RECOVERY_UNAVAILABLE' AND pw.chosen_external_wallet_id IS NOT NULL
      AND EXISTS (SELECT 1 FROM wallets.provider_binding_reassessments m
        JOIN wallets.wallet_provisioning_requests r ON r.id=m.request_id AND r.provider_id=pw.provider_id
        JOIN wallets.wallet_profiles w ON w.id=r.wallet_profile_id AND w.user_id=pw.customer_id);
    RETURN fixed;
END;
$$;
REVOKE ALL ON FUNCTION custody.remediate_provider_bindings() FROM PUBLIC;

CREATE OR REPLACE FUNCTION wallets.provisioning_retry(p_wallet uuid, p_asset_network uuid)
RETURNS TABLE(failures integer, retry_at timestamptz, exhausted boolean, unsupported boolean)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT f.failures,
           CASE WHEN f.failures BETWEEN 1 AND 4
                THEN f.last_failure + make_interval(mins => 5 * (2 ^ (f.failures - 1))::integer) END,
           f.failures >= 5 OR coalesce(f.permanent,false),
           f.unsupported
    FROM (SELECT count(*) FILTER (WHERE r.status = 'FAILED')::integer AS failures,
                 max(r.completed_at) FILTER (WHERE r.status = 'FAILED') AS last_failure,
                 bool_or(r.status = 'FAILED' AND r.last_error_code IN ('RECOVERY_UNAVAILABLE','PROVIDER_AUTHORIZATION','PROVIDER_REQUEST_REJECTED','PROVIDER_WALLET_REVIEW','DUPLICATE_PROVIDER_WALLETS','PROVIDER_WALLET_INCONSISTENT','INDEPENDENT_CONTROL_UNVERIFIED')) AS permanent,
                 bool_or(r.status = 'UNSUPPORTED') AS unsupported
          FROM wallets.wallet_provisioning_requests r
          WHERE r.wallet_profile_id = p_wallet AND r.asset_network_id = p_asset_network
            AND NOT EXISTS (SELECT 1 FROM wallets.provider_binding_reassessments m WHERE m.request_id=r.id)) f;
$$;

CREATE OR REPLACE FUNCTION custody.provider_credential(p_wallet uuid, p_scope uuid)
RETURNS TABLE(external_wallet_id text, address_digest bytea, nonce bytea, ciphertext bytea,
    wrapped_dek bytea, root_key_id uuid, protector text, key_reference text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT c.external_wallet_id,c.address_digest,c.nonce,c.ciphertext,c.wrapped_dek,r.id,r.protector,r.key_reference
    FROM custody.provider_credentials c JOIN custody.root_keys r ON r.id = c.root_key_id
    WHERE c.provider_wallet_id = p_wallet AND r.status IN ('ACTIVE','DECRYPT_ONLY')
        AND EXISTS (SELECT 1 FROM custody.approvals a WHERE a.id = p_scope AND a.action = 'REWRAP_ROOT_KEY'
            AND a.status = 'APPROVED' AND a.expires_at > statement_timestamp() AND a.target_id = c.root_key_id);
$$;
