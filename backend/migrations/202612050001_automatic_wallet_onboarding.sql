-- Automatic wallet onboarding (owner assignment and decision of 2026-12-05,
-- branch feat/automatic-wallet-onboarding).
--
-- Customers never request a wallet or a deposit address. Once a customer's
-- email is verified and the account is eligible, the custody signer's sweep
-- creates the wallet profiles and opens one provisioning request per
-- configured route; the existing custodial provisioning (the signer, the
-- OnSwitch wallet client, AES-256-GCM sealing and address verification) does
-- the rest.
--
-- Owner decision (DECISIONS.md, 2026-12-05): the custodial wallet and its
-- addresses are CREATED after email verification without waiting for KYC,
-- but an address is SHOWN, and a deposit CREDITED, only when the existing
-- Phase 6/9 deposit gate allows (wallets.deposit_blocker: KYC approved,
-- deposits enabled, CUSTOMER_CREDIT activation). wallet_network_view already
-- hides a verified address of a wallet that may not receive.
--
-- Nothing here enables a network, token, provider capability or activation.

---------------------------------------------------------------------------
-- The creation gate
---------------------------------------------------------------------------
-- What must hold to create (not to show or credit) a custodial address: an
-- eligible, email-verified customer whose account and wallet are not
-- restricted, an available asset that is not on hold, and an enabled,
-- verified, deposit-enabled route. Unlike wallets.deposit_blocker it does not
-- require KYC approval or the CUSTOMER_CREDIT activation.
CREATE FUNCTION wallets.provisioning_blocker(p_wallet uuid, p_asset_network uuid) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE
        WHEN w.id IS NULL THEN 'WALLET_UNKNOWN'
        WHEN NOT wallets.customer_eligible(w.user_id) THEN 'CUSTOMER_NOT_ELIGIBLE'
        WHEN w.status NOT IN ('ACTIVE','RESTRICTED') THEN 'WALLET_NOT_RECEIVABLE'
        WHEN r.limits @> ARRAY['ACCOUNT_RESTRICTED'] THEN 'ACCOUNT_RESTRICTED'
        WHEN r.limits @> ARRAY['ASSET_UNAVAILABLE'] THEN 'ASSET_UNAVAILABLE'
        WHEN r.limits @> ARRAY['ASSET_ON_HOLD'] THEN 'ASSET_ON_HOLD'
        WHEN m.id IS NULL THEN 'NETWORK_UNAVAILABLE'
        WHEN NOT (m.deposit_enabled AND m.network_deposits) THEN 'DEPOSITS_NOT_ENABLED'
    END
    FROM (SELECT 1) AS one
    LEFT JOIN wallets.wallet_profiles w ON w.id = p_wallet
    LEFT JOIN LATERAL (SELECT wallets.restrictions(w.id) AS limits) r ON w.id IS NOT NULL
    LEFT JOIN LATERAL (SELECT an.id, an.deposit_enabled, n.deposits_enabled AS network_deposits
                       FROM wallets.asset_networks an JOIN wallets.networks n ON n.id = an.network_id
                       WHERE an.id = p_asset_network AND an.asset_id = w.asset_id AND an.status = 'ENABLED'
                         AND an.verification_status = 'VERIFIED' AND n.enabled) m ON true;
$$;

-- Automatic retries of a failed route: at most five failed requests, the
-- next one no sooner than 5, 10, 20, then 40 minutes after the last failure.
-- UNSUPPORTED (the provider refused the route) is never retried automatically.
CREATE FUNCTION wallets.provisioning_retry(p_wallet uuid, p_asset_network uuid)
RETURNS TABLE(failures integer, retry_at timestamptz, exhausted boolean, unsupported boolean)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT f.failures,
           CASE WHEN f.failures BETWEEN 1 AND 4
                THEN f.last_failure + make_interval(mins => 5 * (2 ^ (f.failures - 1))::integer) END,
           f.failures >= 5,
           f.unsupported
    FROM (SELECT count(*) FILTER (WHERE r.status = 'FAILED')::integer AS failures,
                 max(r.completed_at) FILTER (WHERE r.status = 'FAILED') AS last_failure,
                 bool_or(r.status = 'UNSUPPORTED') AS unsupported
          FROM wallets.wallet_provisioning_requests r
          WHERE r.wallet_profile_id = p_wallet AND r.asset_network_id = p_asset_network) f;
$$;

-- Execution-time revalidation uses the creation gate: an address may be
-- created for a customer who cannot yet receive; it stays hidden until the
-- deposit gate allows. Everything else is unchanged from migration
-- 202611261401 (wallet lock first, SUBMITTED/UNKNOWN only looked up).
CREATE OR REPLACE FUNCTION wallets.begin_provisioning(p_request uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    request wallets.wallet_provisioning_requests%ROWTYPE;
    blocker text;
BEGIN
    PERFORM 1 FROM wallets.wallet_profiles w
    WHERE w.id = (SELECT r.wallet_profile_id FROM wallets.wallet_provisioning_requests r WHERE r.id = p_request)
    FOR SHARE;
    SELECT * INTO request FROM wallets.wallet_provisioning_requests r WHERE r.id = p_request FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provisioning request' USING ERRCODE = 'WA004';
    END IF;
    IF request.status IN ('SUBMITTED','UNKNOWN') THEN
        RETURN 'LOOKUP';
    END IF;
    IF request.status <> 'PENDING' THEN
        RETURN 'DONE';
    END IF;
    blocker := wallets.provisioning_blocker(request.wallet_profile_id, request.asset_network_id);
    IF blocker IS NULL AND NOT EXISTS (SELECT 1 FROM wallets.eligible_address_providers(request.asset_network_id) e
                                       WHERE e.provider_id = request.provider_id) THEN
        blocker := 'PROVIDER_NOT_SELECTABLE';
    END IF;
    IF blocker IS NOT NULL THEN
        UPDATE wallets.wallet_provisioning_requests r SET status = 'FAILED', last_error_code = blocker,
            completed_at = now() WHERE r.id = p_request;
        RETURN 'DONE';
    END IF;
    UPDATE wallets.wallet_provisioning_requests r SET status = 'SUBMITTED', attempt_count = r.attempt_count + 1,
        submitted_at = now(), last_error_code = NULL
    WHERE r.id = p_request;
    RETURN 'SUBMIT';
END;
$$;

---------------------------------------------------------------------------
-- The sweep (run by the custody signer through custody.enqueue_automatic_provisioning)
---------------------------------------------------------------------------
-- 1. Creates the USDC and USDT wallet profiles of eligible customers who have
--    none yet (FR-WAL-001), up to p_limit customers.
-- 2. Opens one provisioning request per route that has no verified or pending
--    address and no open request, whose creation gate is clear, whose retry
--    time has come and that has an eligible provider; up to p_limit requests.
-- Idempotent and safe under concurrency: wallet rows are locked with SKIP
-- LOCKED, and the one_open_provisioning index admits one open request per
-- route, so repeated or concurrent sweeps never duplicate a request.
-- Returns the number of requests opened.
CREATE FUNCTION wallets.enqueue_automatic_provisioning(p_limit integer) RETURNS integer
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

---------------------------------------------------------------------------
-- The customer's setup progress (deypay_app; the authenticated customer)
---------------------------------------------------------------------------
-- Derived only from durable state, never from time:
--   UNAVAILABLE  nothing to set up for this customer now (email unverified,
--                account restricted, or no route configured with a provider)
--   ACCOUNT      eligible, wallet profiles not created yet
--   WALLET       routes to provision, no address verified yet
--   ADDRESSES    some, not all, routes have a verified address
--   RETRYING     a route failed and will be retried automatically
--   ATTENTION    a route exhausted its automatic retries (support)
--   READY        every route has a verified, persisted address
-- addresses_visible: whether the customer may see them now (the deposit
-- gate: KYC approved, deposits enabled, credit activation).
CREATE FUNCTION wallets.customer_wallet_setup(p_customer uuid)
RETURNS TABLE(stage text, required_routes integer, ready_routes integer, addresses_visible boolean,
    retry_at text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_profiles integer;
    v_required integer;
    v_ready integer;
    v_open integer;
    v_exhausted integer;
    v_retry timestamptz;
    v_visible boolean;
BEGIN
    IF p_customer IS NULL THEN
        RAISE EXCEPTION 'a customer is required' USING ERRCODE = 'WA002';
    END IF;
    IF NOT wallets.customer_eligible(p_customer)
       OR EXISTS (SELECT 1 FROM identity.users u WHERE u.id = p_customer
                    AND (u.status IN ('RESTRICTED','SUSPENDED','CLOSED','KYC_REJECTED')
                         OR EXISTS (SELECT 1 FROM compliance.account_restrictions x
                                    WHERE x.user_id = u.id AND x.active))) THEN
        RETURN QUERY SELECT 'UNAVAILABLE'::text, 0, 0, false, NULL::text;
        RETURN;
    END IF;
    SELECT count(*) INTO v_profiles FROM wallets.wallet_profiles w
    WHERE w.user_id = p_customer AND w.provisioning_status = 'COMPLETE';
    IF v_profiles = 0 THEN
        -- Profiles come first; is there anything they could be provisioned on?
        IF EXISTS (SELECT 1 FROM wallets.asset_networks an
                   JOIN wallets.assets a ON a.id = an.asset_id AND a.symbol IN ('USDC','USDT') AND a.enabled
                       AND a.suspended_at IS NULL
                   JOIN wallets.networks n ON n.id = an.network_id AND n.enabled AND n.deposits_enabled
                   WHERE an.status = 'ENABLED' AND an.verification_status = 'VERIFIED' AND an.deposit_enabled
                     AND EXISTS (SELECT 1 FROM wallets.select_address_provider(an.id))) THEN
            RETURN QUERY SELECT 'ACCOUNT'::text, 0, 0, false, NULL::text;
        ELSE
            RETURN QUERY SELECT 'UNAVAILABLE'::text, 0, 0, false, NULL::text;
        END IF;
        RETURN;
    END IF;
    WITH routes AS (
        SELECT w.id AS wallet_id, an.id AS asset_network_id,
               EXISTS (SELECT 1 FROM wallets.wallet_addresses a
                       WHERE a.wallet_profile_id = w.id AND a.asset_network_id = an.id AND a.status = 'ACTIVE'
                         AND a.verification_status = 'VERIFIED') AS ready,
               EXISTS (SELECT 1 FROM wallets.wallet_provisioning_requests r
                       WHERE r.wallet_profile_id = w.id AND r.asset_network_id = an.id
                         AND r.status IN ('PENDING','SUBMITTED','UNKNOWN')) AS open,
               -- Exhausted retries, a route the provider refused, or an address
               -- that was provisioned and later rejected or retired: an
               -- operator decides (no automatic re-provisioning).
               retry.exhausted OR coalesce(retry.unsupported, false)
                   OR EXISTS (SELECT 1 FROM wallets.wallet_provisioning_requests r
                              WHERE r.wallet_profile_id = w.id AND r.asset_network_id = an.id
                                AND r.status = 'PROVISIONED') AS exhausted,
               retry.retry_at,
               wallets.deposit_blocker(w.id, an.id) IS NULL AS visible
        FROM wallets.wallet_profiles w
        JOIN wallets.asset_networks an ON an.asset_id = w.asset_id AND an.status = 'ENABLED'
            AND an.verification_status = 'VERIFIED'
        JOIN wallets.networks n ON n.id = an.network_id AND n.enabled
        CROSS JOIN LATERAL wallets.provisioning_retry(w.id, an.id) retry
        WHERE w.user_id = p_customer AND w.provisioning_status = 'COMPLETE'
          AND wallets.provisioning_blocker(w.id, an.id) IS NULL
          AND EXISTS (SELECT 1 FROM wallets.select_address_provider(an.id)))
    SELECT count(*)::integer,
           count(*) FILTER (WHERE ready)::integer,
           count(*) FILTER (WHERE NOT ready AND open)::integer,
           count(*) FILTER (WHERE NOT ready AND NOT open AND exhausted)::integer,
           min(retry_at) FILTER (WHERE NOT ready AND NOT open AND NOT exhausted),
           coalesce(bool_or(ready AND visible), false)
    INTO v_required, v_ready, v_open, v_exhausted, v_retry, v_visible
    FROM routes;
    RETURN QUERY SELECT
        CASE WHEN v_required = 0 THEN 'UNAVAILABLE'
             WHEN v_ready = v_required THEN 'READY'
             WHEN v_exhausted > 0 THEN 'ATTENTION'
             WHEN v_retry IS NOT NULL AND v_open = 0 THEN 'RETRYING'
             WHEN v_ready = 0 THEN 'WALLET'
             ELSE 'ADDRESSES' END,
        v_required, v_ready, v_visible,
        CASE WHEN v_retry IS NOT NULL THEN to_char(v_retry AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') END;
END;
$$;

---------------------------------------------------------------------------
-- Custody interface: the signer runs the sweep before its provisioning pass
---------------------------------------------------------------------------
CREATE FUNCTION custody.enqueue_automatic_provisioning(p_limit integer) RETURNS integer
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT wallets.enqueue_automatic_provisioning(p_limit);
$$;

REVOKE ALL ON FUNCTION
    wallets.provisioning_blocker(uuid,uuid),
    wallets.provisioning_retry(uuid,uuid),
    wallets.enqueue_automatic_provisioning(integer),
    wallets.customer_wallet_setup(uuid),
    custody.enqueue_automatic_provisioning(integer)
FROM PUBLIC;
