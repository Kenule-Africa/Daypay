-- Explicit per-route approval and limit for receiving before full KYC.
CREATE TABLE wallets.deposit_first_limits (
    asset_network_id uuid PRIMARY KEY REFERENCES wallets.asset_networks,
    max_deposit_minor numeric NOT NULL CHECK(max_deposit_minor>0 AND max_deposit_minor=trunc(max_deposit_minor) AND max_deposit_minor<1e30),
    approval_reference text NOT NULL CHECK(length(btrim(approval_reference)) BETWEEN 1 AND 256),
    enabled boolean NOT NULL DEFAULT false
);
CREATE FUNCTION wallets.deposit_first_allowed(p_wallet uuid,p_route uuid,p_amount numeric) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT EXISTS(SELECT 1 FROM wallets.wallet_profiles w JOIN identity.users u ON u.id=w.user_id
        JOIN wallets.asset_networks an ON an.asset_id=w.asset_id
        LEFT JOIN wallets.deposit_first_limits l ON l.asset_network_id=an.id
        WHERE w.id=p_wallet AND an.id=p_route AND (u.status='KYC_APPROVED' OR
              (l.enabled AND u.email_verified_at IS NOT NULL AND u.status IN ('CONTACT_VERIFIED','KYC_REQUIRED','KYC_PENDING')
               AND (p_amount IS NULL OR p_amount BETWEEN 1 AND l.max_deposit_minor))))
$$;
REVOKE ALL ON FUNCTION wallets.deposit_first_allowed(uuid,uuid,numeric) FROM PUBLIC;

CREATE OR REPLACE FUNCTION wallets.deposit_blocker(p_wallet uuid, p_asset_network uuid) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE
        WHEN w.id IS NULL THEN 'WALLET_UNKNOWN'
        WHEN w.status NOT IN ('ACTIVE','RESTRICTED') THEN 'WALLET_NOT_RECEIVABLE'
        WHEN r.limits @> ARRAY['ACCOUNT_RESTRICTED'] THEN 'ACCOUNT_RESTRICTED'
        WHEN r.limits @> ARRAY['ASSET_UNAVAILABLE'] THEN 'ASSET_UNAVAILABLE'
        WHEN r.limits @> ARRAY['ASSET_ON_HOLD'] THEN 'ASSET_ON_HOLD'
        WHEN r.limits @> ARRAY['KYC_REQUIRED'] AND NOT wallets.deposit_first_allowed(p_wallet,p_asset_network,NULL) THEN 'KYC_REQUIRED'
        WHEN m.id IS NULL THEN 'NETWORK_UNAVAILABLE'
        WHEN NOT (m.deposit_enabled AND m.network_deposits) OR NOT c.activated @> ARRAY['CUSTOMER_CREDIT']
            THEN 'DEPOSITS_NOT_ENABLED'
    END
    FROM (SELECT 1) AS one
    LEFT JOIN wallets.wallet_profiles w ON w.id = p_wallet
    LEFT JOIN LATERAL (SELECT wallets.restrictions(w.id) AS limits) r ON w.id IS NOT NULL
    LEFT JOIN LATERAL (SELECT an.id, an.deposit_enabled, n.deposits_enabled AS network_deposits
                       FROM wallets.asset_networks an JOIN wallets.networks n ON n.id = an.network_id
                       WHERE an.id = p_asset_network AND an.asset_id = w.asset_id AND an.status = 'ENABLED'
                         AND an.verification_status = 'VERIFIED' AND n.enabled) m ON true
    LEFT JOIN LATERAL ledger.asset_controls(w.asset_id) c ON true;
$$;

CREATE OR REPLACE FUNCTION wallets.wallet_network_view(p_wallet uuid)
RETURNS TABLE(asset_network_id uuid, network_code text, network_name text, chain_family text,
    token_contract text, token_decimals smallint, memo_required boolean, required_confirmations integer,
    deposits_enabled boolean, deposit_available boolean, withdrawal_available boolean,
    address_status text, address text, memo text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    WITH wallet AS (
        SELECT w.id, w.asset_id, w.status, r.restrictions,
               w.status IN ('ACTIVE','RESTRICTED')
               AND NOT r.restrictions && ARRAY['ACCOUNT_RESTRICTED','ASSET_UNAVAILABLE','ASSET_ON_HOLD']
               AND c.activated @> ARRAY['CUSTOMER_CREDIT'] AS can_receive
        FROM wallets.wallet_profiles w
        CROSS JOIN LATERAL (SELECT wallets.restrictions(w.id) AS restrictions) r
        CROSS JOIN LATERAL ledger.asset_controls(w.asset_id) c
        WHERE w.id = p_wallet)
    SELECT an.id, n.code, n.name, n.chain_family, an.token_contract::text, an.token_decimals, n.memo_required,
           n.required_confirmations, (n.deposits_enabled AND an.deposit_enabled),
           f.receivable AND (live.address IS NOT NULL OR EXISTS (SELECT 1 FROM wallets.select_address_provider(an.id))),
           cardinality(v.restrictions) = 0 AND n.withdrawals_enabled AND an.withdrawal_enabled,
           -- A verified address is shown only while the wallet may receive on it.
           CASE WHEN live.address IS NOT NULL AND f.receivable THEN 'ACTIVE'
                WHEN live.address IS NOT NULL THEN 'HIDDEN'
                WHEN open.id IS NOT NULL THEN 'PENDING'
                ELSE 'NONE' END,
           CASE WHEN f.receivable THEN live.address END,
           CASE WHEN f.receivable THEN live.memo_tag END
    FROM wallet v
    JOIN wallets.asset_networks an ON an.asset_id = v.asset_id AND an.status = 'ENABLED'
    JOIN wallets.networks n ON n.id = an.network_id AND n.enabled
    CROSS JOIN LATERAL (SELECT v.can_receive AND n.deposits_enabled AND an.deposit_enabled
        AND (NOT v.restrictions @> ARRAY['KYC_REQUIRED'] OR wallets.deposit_first_allowed(v.id,an.id,NULL)) AS receivable) f
    LEFT JOIN LATERAL (SELECT a.address, a.memo_tag FROM wallets.wallet_addresses a
                       WHERE a.wallet_profile_id = v.id AND a.asset_network_id = an.id AND a.status = 'ACTIVE'
                         AND a.verification_status = 'VERIFIED') live ON true
    -- In progress: an open request, or an assigned address awaiting verification.
    LEFT JOIN LATERAL (SELECT r.id FROM wallets.wallet_provisioning_requests r
                       WHERE r.wallet_profile_id = v.id AND r.asset_network_id = an.id
                         AND r.status IN ('PENDING','SUBMITTED','UNKNOWN')
                       UNION ALL
                       SELECT a.id FROM wallets.wallet_addresses a
                       WHERE a.wallet_profile_id = v.id AND a.asset_network_id = an.id
                         AND a.status = 'PENDING_VERIFICATION'
                       LIMIT 1) open ON true
    ORDER BY n.code;
$$;

CREATE OR REPLACE FUNCTION deposits.credit_deposit(p_deposit uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_wallet uuid;
    v_asset_network uuid;
    v payments.deposits%ROWTYPE;
    v_blocker text;
    v_instance text;
    v_posted record;
    v_hold text;
BEGIN
    SELECT d.wallet_profile_id, d.asset_network_id INTO v_wallet, v_asset_network
    FROM payments.deposits d WHERE d.id = p_deposit;
    IF v_wallet IS NULL THEN
        RAISE EXCEPTION 'unknown deposit' USING ERRCODE = 'DP002';
    END IF;
    v_blocker := wallets.lock_receive_blocker(v_wallet, v_asset_network);
    SELECT d.* INTO v FROM payments.deposits d WHERE d.id = p_deposit FOR UPDATE;
    IF v.credit_journal_id IS NOT NULL THEN
        RETURN 'ALREADY_CREDITED';
    END IF;
    IF v.status <> 'SCREENING' OR v.finality_status <> 'FINAL' OR v.screening_status <> 'CLEARED'
       OR v.transfer_index IS NULL OR v.amount_minor IS NULL THEN
        RETURN 'NOT_READY';
    END IF;
    IF v_blocker IS NULL
        AND NOT wallets.deposit_first_allowed(v_wallet,v_asset_network,v.amount_minor) THEN
        v_blocker := 'PRE_KYC_DEPOSIT_LIMIT';
    END IF;
    IF v_blocker IN ('WALLET_UNKNOWN','WALLET_NOT_RECEIVABLE','ACCOUNT_RESTRICTED','KYC_REQUIRED','PRE_KYC_DEPOSIT_LIMIT') THEN
        v_hold := v_blocker;
    ELSIF v_blocker IS NOT NULL THEN
        UPDATE payments.deposits d SET credit_blocker = v_blocker, credit_attempts = d.credit_attempts + 1,
            next_credit_attempt_at = clock_timestamp()
                + make_interval(secs => least(3600, 60 * (1 << least(d.credit_attempts, 6))))
        WHERE d.id = v.id;
        RETURN 'WAITING:' || v_blocker;
    ELSE
        SELECT lower(p.provider_code) || '.' || n.code INTO v_instance
        FROM integrations.providers p, wallets.networks n WHERE p.id = v.provider_id AND n.id = v.network_id;
        BEGIN
            SELECT * INTO STRICT v_posted FROM ledger.credit_deposit(v.credit_event_key, v.user_id, v.asset_id,
                v.amount_minor::text, v_instance, v.transaction_id, v.id);
        EXCEPTION
            WHEN SQLSTATE 'LE008' THEN
                UPDATE payments.deposits d SET credit_blocker = 'CUSTODY_ACCOUNT_MISSING',
                    credit_attempts = d.credit_attempts + 1,
                    next_credit_attempt_at = clock_timestamp()
                        + make_interval(secs => least(3600, 60 * (1 << least(d.credit_attempts, 6))))
                WHERE d.id = v.id;
                RETURN 'WAITING:CUSTODY_ACCOUNT_MISSING';
            WHEN SQLSTATE 'LE014' THEN
                v_hold := 'CREDIT_NOT_PERMITTED';
            WHEN SQLSTATE 'LE003' THEN
                v_hold := 'LEDGER_ACCOUNT_UNAVAILABLE';
            WHEN SQLSTATE 'LE004' THEN
                v_hold := 'LEDGER_EVENT_CONFLICT';
            -- Deterministic refusals: retrying would only repeat them.
            WHEN SQLSTATE 'LE001' OR SQLSTATE 'LE006' OR SQLSTATE 'LE011' OR SQLSTATE 'LE012' THEN
                v_hold := 'LEDGER_POSTING_REFUSED';
        END;
    END IF;
    IF v_hold IS NOT NULL THEN
        UPDATE payments.deposits d SET status = 'UNDER_REVIEW', review_reason = v_hold, credit_blocker = NULL,
            next_credit_attempt_at = NULL, status_reason = v_hold, status_actor_type = 'SYSTEM', status_actor_id = NULL
        WHERE d.id = v.id;
        PERFORM deposits.publish(v.id, 'DEPOSIT_REVIEW_REQUIRED', v_hold);
        RETURN 'REVIEW:' || v_hold;
    END IF;
    UPDATE payments.deposits d SET status = 'CREDITED', credit_journal_id = v_posted.journal_id,
        credited_at = greatest(v_posted.posted_at, d.detected_at), credit_blocker = NULL,
        next_credit_attempt_at = NULL,
        status_reason = CASE WHEN v_posted.replayed THEN 'LEDGER_REPLAY' ELSE 'LEDGER_CREDIT' END,
        status_actor_type = 'SYSTEM', status_actor_id = NULL
    WHERE d.id = v.id;
    PERFORM deposits.publish(v.id, 'DEPOSIT_CREDITED', NULL);
    RETURN CASE WHEN v_posted.replayed THEN 'ALREADY_CREDITED' ELSE 'CREDITED' END;
END;
$$;
