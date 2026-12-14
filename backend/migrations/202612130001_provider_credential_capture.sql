-- Forward only. Preserve original provider names, custody keys and address history.
ALTER TABLE custody.provider_wallets DROP CONSTRAINT provider_wallets_wallet_reference_check;
ALTER TABLE custody.provider_wallets ADD CONSTRAINT provider_wallets_wallet_reference_check
    CHECK (wallet_reference ~ '^deypay-wal-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
        OR wallet_reference ~ '^Dp[0-9a-f]{32}$') NOT VALID;
ALTER TABLE custody.provider_wallets VALIDATE CONSTRAINT provider_wallets_wallet_reference_check;

-- Only used for legacy pending identities first dispatched after this upgrade.
-- Keep the historical reference itself immutable.
ALTER TABLE custody.provider_wallets ADD COLUMN dispatch_name text CHECK (dispatch_name ~ '^Dp[0-9a-f]{32}$');

-- This envelope carries the provider's opaque creation credential. It cannot be
-- selected by any signing, spending or deposit authorization interface.
CREATE TABLE custody.provider_credentials (
    provider_wallet_id uuid PRIMARY KEY REFERENCES custody.provider_wallets,
    external_wallet_id text NOT NULL CHECK (external_wallet_id ~ '^[0-9a-f]{24}$'),
    address_digest bytea NOT NULL CHECK (length(address_digest) = 32),
    credential_type text NOT NULL DEFAULT 'ONSWITCH_CREATION_V1' CHECK (credential_type = 'ONSWITCH_CREATION_V1'),
    cipher text NOT NULL DEFAULT 'AES256GCM' CHECK (cipher = 'AES256GCM'),
    nonce bytea NOT NULL CHECK (length(nonce) = 12),
    ciphertext bytea NOT NULL CHECK (length(ciphertext) BETWEEN 17 AND 272),
    wrapped_dek bytea NOT NULL CHECK (length(wrapped_dek) BETWEEN 16 AND 4096),
    root_key_id uuid NOT NULL REFERENCES custody.root_keys,
    created_at timestamptz NOT NULL DEFAULT now()
);
-- Each database has one immutable declared provider environment. Scope the
-- external identity to the provider and environment even during capture.
ALTER TABLE custody.provider_wallets ADD CONSTRAINT provider_wallet_identity_scope
    UNIQUE (id, provider_id, environment);
ALTER TABLE custody.provider_credentials ADD COLUMN provider_id uuid NOT NULL,
    ADD COLUMN environment text NOT NULL,
    ADD FOREIGN KEY (provider_wallet_id, provider_id, environment)
        REFERENCES custody.provider_wallets (id, provider_id, environment),
    ADD UNIQUE (provider_id, environment, external_wallet_id);
CREATE TRIGGER no_provider_credential_delete BEFORE DELETE OR TRUNCATE ON custody.provider_credentials
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

CREATE FUNCTION custody.guard_captured_wallet_identity() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF (OLD.chosen_external_wallet_id IS NOT NULL AND NEW.chosen_external_wallet_id IS DISTINCT FROM OLD.chosen_external_wallet_id)
       OR EXISTS (SELECT 1 FROM custody.provider_credentials c WHERE c.provider_wallet_id = NEW.id
           AND ((NEW.chosen_external_wallet_id IS NOT NULL AND NEW.chosen_external_wallet_id <> c.external_wallet_id)
               OR (NEW.external_wallet_id IS NOT NULL AND NEW.external_wallet_id <> c.external_wallet_id))) THEN
        RAISE EXCEPTION 'retained provider wallet identity is immutable' USING ERRCODE = 'CU005';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_captured_wallet_identity BEFORE UPDATE OF chosen_external_wallet_id, external_wallet_id
    ON custody.provider_wallets FOR EACH ROW EXECUTE FUNCTION custody.guard_captured_wallet_identity();
REVOKE ALL ON FUNCTION custody.guard_captured_wallet_identity() FROM PUBLIC;

CREATE FUNCTION custody.capture_provider_credential(p_wallet uuid, p_lease uuid, p_external text,
    p_digest bytea, p_nonce bytea, p_ciphertext bytea, p_wrapped bytea, p_root uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE w custody.provider_wallets%ROWTYPE;
BEGIN
    SELECT * INTO STRICT w FROM custody.provider_wallets WHERE id = p_wallet FOR UPDATE;
    IF ((w.status = 'SUBMITTING' AND w.lease_token = p_lease
                AND (w.chosen_external_wallet_id IS NULL OR w.chosen_external_wallet_id = p_external))
            OR (w.status = 'CREATED' AND w.external_wallet_id = p_external))
        IS NOT TRUE THEN
        RAISE EXCEPTION 'wallet capture no longer authorized' USING ERRCODE = 'CU005';
    END IF;
    PERFORM 1 FROM custody.root_keys WHERE id = p_root AND status = 'ACTIVE' FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'inactive root' USING ERRCODE = 'CU006'; END IF;
    IF EXISTS (SELECT 1 FROM custody.provider_wallets pw WHERE pw.provider_id = w.provider_id
        AND pw.environment = w.environment AND pw.external_wallet_id = p_external AND pw.id <> w.id) THEN
        RAISE EXCEPTION 'external wallet already bound' USING ERRCODE = 'CU004';
    END IF;
    INSERT INTO custody.provider_credentials(provider_wallet_id,provider_id,environment,external_wallet_id,
        address_digest,nonce,ciphertext,wrapped_dek,root_key_id)
    VALUES (p_wallet,w.provider_id,w.environment,p_external,p_digest,p_nonce,p_ciphertext,p_wrapped,p_root)
    ON CONFLICT (provider_wallet_id) DO NOTHING;
    IF NOT FOUND THEN
        IF NOT EXISTS (SELECT 1 FROM custody.provider_credentials WHERE provider_wallet_id = p_wallet
                AND external_wallet_id = p_external AND address_digest = p_digest) THEN
            RAISE EXCEPTION 'conflicting wallet capture' USING ERRCODE = 'CU005';
        END IF;
        RETURN;
    END IF;
    PERFORM custody.audit('SYSTEM',NULL,'PROVIDER_CREDENTIAL_CAPTURED','custody.provider_wallet',p_wallet,NULL,'{}');
END;
$$;

CREATE FUNCTION custody.provider_credential(p_wallet uuid, p_scope uuid)
RETURNS TABLE(external_wallet_id text, address_digest bytea, nonce bytea, ciphertext bytea,
    wrapped_dek bytea, root_key_id uuid, protector text, key_reference text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT c.external_wallet_id,c.address_digest,c.nonce,c.ciphertext,c.wrapped_dek,r.id,r.protector,r.key_reference
    FROM custody.provider_credentials c JOIN custody.root_keys r ON r.id = c.root_key_id
    WHERE c.provider_wallet_id = p_wallet AND r.status IN ('ACTIVE','DECRYPT_ONLY')
        AND (EXISTS (SELECT 1 FROM wallets.wallet_provisioning_requests q
            JOIN wallets.wallet_profiles w ON w.id = q.wallet_profile_id
            JOIN custody.provider_wallets pw ON pw.customer_id = w.user_id AND pw.provider_id = q.provider_id
            WHERE q.id = p_scope AND pw.id = p_wallet AND q.status IN ('SUBMITTED','UNKNOWN'))
        OR EXISTS (SELECT 1 FROM custody.approvals a WHERE a.id = p_scope AND a.action = 'REWRAP_ROOT_KEY'
            AND a.status = 'APPROVED' AND a.expires_at > statement_timestamp() AND a.target_id = c.root_key_id));
$$;

CREATE FUNCTION custody.credential_rewrap_batch(p_approval uuid, p_limit integer) RETURNS SETOF uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE job custody.approvals%ROWTYPE := custody.claimed_job(p_approval, ARRAY['REWRAP_ROOT_KEY']);
BEGIN
    RETURN QUERY SELECT c.provider_wallet_id FROM custody.provider_credentials c
        WHERE c.root_key_id = job.target_id ORDER BY c.provider_wallet_id
        LIMIT least(greatest(p_limit,1),50) FOR UPDATE SKIP LOCKED;
END;
$$;

CREATE FUNCTION custody.record_credential_rewrap(p_approval uuid, p_wallet uuid, p_wrapped bytea) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE job custody.approvals%ROWTYPE := custody.claimed_job(p_approval, ARRAY['REWRAP_ROOT_KEY']);
    target uuid := (job.parameters ->> 'to_root_key_id')::uuid;
BEGIN
    PERFORM 1 FROM custody.root_keys WHERE id = target AND status = 'ACTIVE' FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'inactive rewrap target' USING ERRCODE = 'CU006'; END IF;
    UPDATE custody.provider_credentials SET root_key_id = target, wrapped_dek = p_wrapped
    WHERE provider_wallet_id = p_wallet AND root_key_id = job.target_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'unexpected credential root' USING ERRCODE = 'CU006'; END IF;
END;
$$;

REVOKE ALL ON FUNCTION custody.capture_provider_credential(uuid,uuid,text,bytea,bytea,bytea,bytea,uuid),
    custody.provider_credential(uuid,uuid),custody.credential_rewrap_batch(uuid,integer),
    custody.record_credential_rewrap(uuid,uuid,bytea) FROM PUBLIC;

CREATE OR REPLACE FUNCTION custody.finish_root_rewrap(p_approval uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    job custody.approvals%ROWTYPE := custody.claimed_job(p_approval, ARRAY['REWRAP_ROOT_KEY']);
BEGIN
    IF EXISTS (SELECT 1 FROM custody.wallet_keys k WHERE k.root_key_id = job.target_id)
       OR EXISTS (SELECT 1 FROM custody.provider_credentials c WHERE c.root_key_id = job.target_id) THEN
        RETURN false;
    END IF;
    UPDATE custody.root_keys r SET status = 'RETIRED' WHERE r.id = job.target_id;
    PERFORM custody.close_job(job, 'EXECUTED', 'every data key is wrapped by the active root key; the old root key retired');
    RETURN true;
END;
$$;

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
    v_has_key boolean;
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
        SELECT EXISTS (SELECT 1 FROM custody.wallet_keys k
            WHERE k.customer_id = v_request.user_id AND k.network_id = v_request.network_id
              AND k.address = v_address AND k.cipher IS NOT NULL) INTO v_has_key;
        v_action := CASE WHEN NOT v_has_key AND v_wallet.last_error_code = 'RECOVERY_UNAVAILABLE'
                AND NOT EXISTS (SELECT 1 FROM custody.provider_credentials c WHERE c.provider_wallet_id = v_wallet.id)
            THEN 'KEY_UNAVAILABLE' ELSE 'ATTACH' END;
        RETURN QUERY SELECT v_action, v_wallet.id, v_wallet.wallet_reference, v_wallet.external_wallet_id,
            v_request.user_id, v_request.network_id, v_request.code, v_request.chain_family, upper(v_label),
            v_address, v_has_key, NULL::uuid;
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

CREATE OR REPLACE FUNCTION custody.record_provider_wallet_outcome(p_provider_wallet uuid, p_lease uuid, p_outcome text,
    p_error_code text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_wallet custody.provider_wallets%ROWTYPE;
    v_next text;
BEGIN
    v_next := CASE p_outcome WHEN 'UNKNOWN' THEN 'UNKNOWN' WHEN 'REFUSED' THEN 'FAILED' WHEN 'ABSENT' THEN 'UNKNOWN'
        WHEN 'PERMANENT' THEN 'REVIEW' WHEN 'AMBIGUOUS' THEN 'REVIEW' END;
    IF v_next IS NULL OR NOT coalesce(p_error_code ~ '^[A-Z][A-Z0-9_]{1,63}$', true) THEN
        RAISE EXCEPTION 'invalid provider wallet outcome' USING ERRCODE = 'CU001';
    END IF;
    SELECT * INTO v_wallet FROM custody.provider_wallets pw WHERE pw.id = p_provider_wallet FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provider wallet' USING ERRCODE = 'CU002';
    END IF;
    IF v_wallet.status <> 'SUBMITTING' OR v_wallet.lease_token IS DISTINCT FROM p_lease THEN
        RETURN 'LEASE_LOST';
    END IF;
    IF p_outcome = 'ABSENT' AND (v_wallet.dispatched_at IS NOT NULL
                                 AND v_wallet.dispatched_at > clock_timestamp() - interval '5 minutes') THEN
        v_next := 'UNKNOWN';
        p_error_code := 'LOOKUP_TOO_EARLY';
    END IF;
    IF p_outcome = 'REFUSED' AND v_wallet.chosen_external_wallet_id IS NOT NULL THEN
        v_next := 'REVIEW';
    END IF;
    UPDATE custody.provider_wallets pw SET status = v_next, lease_token = NULL, locked_until = NULL,
        last_error_code = coalesce(p_error_code, p_outcome)
    WHERE pw.id = p_provider_wallet;
    PERFORM custody.audit('SYSTEM', NULL, 'PROVIDER_WALLET_' || p_outcome, 'custody.provider_wallet',
        p_provider_wallet, NULL, jsonb_build_object('component', 'custody-signer', 'error', p_error_code));
    RETURN v_next;
END;
$$;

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
          WHERE r.wallet_profile_id = p_wallet AND r.asset_network_id = p_asset_network) f;
$$;

CREATE OR REPLACE FUNCTION custody.provisioning_candidates(p_limit integer) RETURNS SETOF uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT r.id FROM wallets.wallet_provisioning_requests r
    WHERE r.status IN ('PENDING','SUBMITTED','UNKNOWN') AND custody.key_issuing_provider(r.provider_id)
      AND NOT EXISTS (SELECT 1 FROM wallets.wallet_profiles w JOIN custody.provider_wallets pw
          ON pw.customer_id = w.user_id AND pw.provider_id = r.provider_id
          WHERE w.id = r.wallet_profile_id AND pw.environment = integrations.declared_environment()
            AND pw.status = 'SUBMITTING' AND pw.locked_until > statement_timestamp())
    ORDER BY r.created_at, r.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 50);
$$;

-- Remember definitive legacy export refusal once for all routes of the wallet.
CREATE FUNCTION custody.record_recovery_unavailable(p_wallet uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    UPDATE custody.provider_wallets pw SET last_error_code = 'RECOVERY_UNAVAILABLE'
    WHERE pw.id = p_wallet AND pw.status = 'CREATED' AND pw.last_error_code IS DISTINCT FROM 'RECOVERY_UNAVAILABLE'
      AND NOT EXISTS (SELECT 1 FROM custody.provider_credentials c WHERE c.provider_wallet_id = pw.id);
    IF FOUND THEN
        PERFORM custody.audit('SYSTEM',NULL,'PROVIDER_RECOVERY_UNAVAILABLE','custody.provider_wallet',p_wallet,NULL,'{}');
    END IF;
END;
$$;
REVOKE ALL ON FUNCTION custody.record_recovery_unavailable(uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION custody.guard_root_key() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'ACTIVE' THEN
            RAISE EXCEPTION 'a root key is registered as the active key' USING ERRCODE = 'CU006';
        END IF;
        NEW.status_changed_at := NULL;
        RETURN NEW;
    END IF;
    IF (NEW.id, NEW.protector, NEW.key_reference, NEW.approval_reference, NEW.registered_by, NEW.registered_at)
       IS DISTINCT FROM
       (OLD.id, OLD.protector, OLD.key_reference, OLD.approval_reference, OLD.registered_by, OLD.registered_at) THEN
        RAISE EXCEPTION 'root key identity is immutable' USING ERRCODE = '55000';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status THEN
        IF NOT ((OLD.status = 'ACTIVE' AND NEW.status IN ('DECRYPT_ONLY','RETIRED'))
                OR (OLD.status = 'DECRYPT_ONLY' AND NEW.status = 'RETIRED')) THEN
            RAISE EXCEPTION 'root key cannot change from % to %', OLD.status, NEW.status USING ERRCODE = 'CU006';
        END IF;
        IF NEW.status = 'RETIRED' AND (EXISTS (SELECT 1 FROM custody.wallet_keys k WHERE k.root_key_id = NEW.id)
            OR EXISTS (SELECT 1 FROM custody.provider_credentials c WHERE c.root_key_id = NEW.id)) THEN
            RAISE EXCEPTION 'a root key that still wraps data keys cannot retire' USING ERRCODE = 'CU006';
        END IF;
        NEW.status_changed_at := now();
    END IF;
    RETURN NEW;
END;
$$;

-- Apply provider eligibility before limiting the sweep. Unroutable wallets
-- must not repeatedly occupy all enqueue slots.
CREATE OR REPLACE FUNCTION wallets.enqueue_automatic_provisioning(p_limit integer) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_limit constant integer := least(greatest(coalesce(p_limit, 1), 1), 100);
    v_customer uuid;
    v_target record;
    v_provider record;
    v_request uuid;
    v_opened integer := 0;
BEGIN
    FOR v_customer IN
        SELECT u.id FROM identity.users u
        WHERE u.email_verified_at IS NOT NULL
          AND u.status IN ('CONTACT_VERIFIED','KYC_REQUIRED','KYC_PENDING','KYC_APPROVED')
          AND EXISTS (SELECT 1 FROM wallets.assets a
                      WHERE a.asset_type = 'STABLECOIN' AND a.symbol IN ('USDC','USDT') AND a.enabled
                        AND a.suspended_at IS NULL
                        AND NOT EXISTS (SELECT 1 FROM wallets.wallet_profiles w
                                        WHERE w.user_id = u.id AND w.asset_id = a.id))
        ORDER BY u.id
        LIMIT v_limit
    LOOP
        PERFORM wallets.initialize_customer_wallets(v_customer);
    END LOOP;

    FOR v_target IN
        SELECT w.id AS wallet_id, w.user_id, an.id AS asset_network_id, n.code AS network_code
        FROM wallets.wallet_profiles w
        JOIN wallets.asset_networks an ON an.asset_id = w.asset_id AND an.status = 'ENABLED'
            AND an.verification_status = 'VERIFIED'
        JOIN wallets.networks n ON n.id = an.network_id AND n.enabled
        CROSS JOIN LATERAL wallets.provisioning_retry(w.id, an.id) retry
        WHERE w.status IN ('ACTIVE','RESTRICTED')
          AND NOT EXISTS (SELECT 1 FROM wallets.wallet_addresses a
                          WHERE a.wallet_profile_id = w.id AND a.asset_network_id = an.id
                            AND a.status IN ('ACTIVE','PENDING_VERIFICATION'))
          AND NOT EXISTS (SELECT 1 FROM wallets.wallet_provisioning_requests r
                          WHERE r.wallet_profile_id = w.id AND r.asset_network_id = an.id
                            AND r.status IN ('PENDING','SUBMITTED','UNKNOWN','PROVISIONED'))
          AND NOT retry.exhausted AND NOT coalesce(retry.unsupported, false)
          AND (retry.retry_at IS NULL OR retry.retry_at <= clock_timestamp())
          AND wallets.provisioning_blocker(w.id, an.id) IS NULL
          AND EXISTS (SELECT 1 FROM wallets.select_address_provider(an.id))
        ORDER BY w.created_at, w.id, an.id
        LIMIT v_limit
        FOR UPDATE OF w SKIP LOCKED
    LOOP
        SELECT * INTO v_provider FROM wallets.select_address_provider(v_target.asset_network_id);
        CONTINUE WHEN NOT FOUND;
        INSERT INTO wallets.wallet_provisioning_requests(wallet_profile_id, provider_id, request_reference, status,
            asset_network_id)
        VALUES (v_target.wallet_id, v_provider.provider_id, 'deypay-addr-' || gen_random_uuid()::text, 'PENDING',
            v_target.asset_network_id)
        ON CONFLICT DO NOTHING
        RETURNING id INTO v_request;
        IF v_request IS NOT NULL THEN
            PERFORM wallets.audit('SYSTEM', NULL, 'DEPOSIT_ADDRESS_AUTO_REQUESTED', v_target.wallet_id, NULL,
                jsonb_build_object('network', v_target.network_code, 'provider', v_provider.provider_code,
                    'request_id', v_request, 'customer_id', v_target.user_id));
            v_opened := v_opened + 1;
        END IF;
        v_request := NULL;
    END LOOP;
    RETURN v_opened;
END;
$$;

-- Remember a unique matched identity without making a wallet financially eligible.
CREATE FUNCTION custody.remember_wallet_lookup(p_wallet uuid, p_lease uuid, p_external text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    UPDATE custody.provider_wallets w SET chosen_external_wallet_id = p_external
    WHERE w.id = p_wallet AND w.status = 'SUBMITTING' AND w.lease_token = p_lease
      AND p_external ~ '^[a-f0-9]{24}$'
      AND (w.chosen_external_wallet_id IS NULL OR w.chosen_external_wallet_id = p_external)
      AND NOT EXISTS (SELECT 1 FROM custody.provider_wallets other_wallet
        WHERE other_wallet.provider_id = w.provider_id AND other_wallet.environment = w.environment
          AND other_wallet.id <> p_wallet AND other_wallet.external_wallet_id = p_external);
    IF NOT FOUND THEN RAISE EXCEPTION 'wallet lookup conflict' USING ERRCODE = 'CU005'; END IF;
    PERFORM custody.audit('SYSTEM',NULL,'PROVIDER_WALLET_IDENTIFIED','custody.provider_wallet',p_wallet,NULL,'{}');
END;
$$;
REVOKE ALL ON FUNCTION custody.remember_wallet_lookup(uuid,uuid,text) FROM PUBLIC;
