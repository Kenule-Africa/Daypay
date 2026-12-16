-- DEC-057 · Live quote reliability (forward-only).
--
-- Production customers saw "This is taking longer than usual" for every
-- quote problem: a provider failure of any kind, a provider answer DEYPAY
-- refuses, and no answer in time all looked the same. This migration keeps
-- why a provider request failed and gives each cause its own code, shares an
-- identical quote that is still waiting instead of asking the provider twice,
-- and bounds unanswered quotes per customer and overall.
--
-- Same signatures as 202612090002, so existing grants are unchanged.
--
-- New error codes (mapped in deypay-finops::payments):
--   PY015 the provider refused DEYPAY's access (authentication, plan)
--   PY016 the provider answered but its figures cannot be used
--   PY017 the provider did not answer in time
--   PY018 the shared quote queue is full
--   PY019 no worker picked the quote up in time (DEYPAY's own queue)
--   PY020 the provider has no rate for this route right now (its 404
--         "No onramp rate found", observed in production 2026-12-16)
-- PY011 now also covers the provider limiting requests; its DETAIL, when
-- present, is the provider's Retry-After in whole seconds.
--
-- Integration with DEC-056 (202612160001): the provider read cooldown lives
-- in one process (OnSwitch clones). Core admits quotes in another, so a
-- provider Retry-After is also kept here (retry_at) and admission refuses new
-- quotes until it passes. Queue wait (created_at -> claimed_at) and provider
-- time (claimed_at -> answered_at) are measured separately.
--
-- DEC-058 (amended here because this migration is not yet deployed):
-- OnSwitch fiat quotes requested with a developer fee price the fee into
-- the rate and amounts but return no fee field (production, 2026-12-16:
-- keys expiry, settlement, channel, rate, source, destination). Such a quote
-- is accepted with the policy's expected fee, marked POLICY_ESTIMATE; a fee
-- the provider does state is checked as before (PROVIDER_QUOTED). The
-- binding check of the actual fee, asset and recipient is at initiation
-- (202612170001), before anything is funded or any instruction is shown.
-- A conversion quote cannot carry the fee (the swap quote contract has no
-- developer fee field), so its receivable amount, or the amount to pay for
-- an exact output, is adjusted here by the expected fee at its ceiling and
-- the initiation answer must be at least as good.

ALTER TABLE payments.provider_requests ADD COLUMN failure_reason text
    CHECK (failure_reason IS NULL OR failure_reason IN ('RATE_LIMITED','SUBSCRIPTION','NOT_PERMITTED','TIMEOUT',
                                                        'UNAVAILABLE','INVALID_ANSWER','REFUSED',
                                                        'RATE_UNAVAILABLE'));
ALTER TABLE payments.provider_requests ADD CONSTRAINT provider_request_reason_only_on_failure
    CHECK (failure_reason IS NULL OR status IN ('FAILED','REJECTED'));
-- First claim by a worker; a reclaim after a lost lease keeps the first.
ALTER TABLE payments.provider_requests ADD COLUMN claimed_at timestamptz;
-- The provider's own Retry-After deadline, kept only for a rate limit.
ALTER TABLE payments.provider_requests ADD COLUMN retry_at timestamptz;
ALTER TABLE payments.provider_requests ADD CONSTRAINT provider_request_retry_only_when_limited
    CHECK (retry_at IS NULL OR failure_reason = 'RATE_LIMITED');
CREATE INDEX provider_requests_provider_pause ON payments.provider_requests(environment, retry_at)
    WHERE retry_at IS NOT NULL;
CREATE INDEX provider_requests_open_quotes ON payments.provider_requests(user_id)
    WHERE request_kind = 'QUOTE' AND status IN ('PENDING','CLAIMED');

-- How a quote's developer fee is known (DEC-058). NULL on quotes made before
-- this column, which were accepted only with a provider-stated fee.
ALTER TABLE payments.payment_quotes ADD COLUMN developer_fee_evidence text
    CHECK (developer_fee_evidence IS NULL OR developer_fee_evidence IN ('NONE','PROVIDER_QUOTED','POLICY_ESTIMATE'));
ALTER TABLE payments.payment_quotes ADD CONSTRAINT payment_quote_fee_evidence
    CHECK (developer_fee_evidence IS NULL OR (developer_fee_bps = 0) = (developer_fee_evidence = 'NONE'));

-- The most a provider may take for an expected fee of p_expected minor units:
-- 2% over it for the provider's rounding, plus one unit. Used to bound a
-- policy estimate at initiation and to adjust a conversion quote.
CREATE FUNCTION withdrawals.developer_fee_ceiling(p_expected numeric) RETURNS numeric
LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog, pg_temp AS $$
    SELECT ceil(p_expected * 1.02) + 1;
$$;
REVOKE ALL ON FUNCTION withdrawals.developer_fee_ceiling(numeric) FROM PUBLIC;

-- The developer fee the policy expects, in minor units of the fee asset (the
-- stablecoin side). An on-ramp fee comes out of the gross stablecoins, so
-- for d delivered it is d·r/(1-r); every other fee is a share of the
-- stablecoins paid, s·r. Rounded down: an estimate, never the binding figure.
CREATE FUNCTION withdrawals.expected_developer_fee(p_kind text, p_bps integer, p_source numeric,
    p_destination numeric) RETURNS numeric
LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE WHEN p_bps <= 0 THEN 0
                WHEN p_kind = 'ONRAMP' THEN floor(p_destination * p_bps / (10000 - p_bps)::numeric)
                ELSE floor(p_source * p_bps / 10000::numeric) END;
$$;
REVOKE ALL ON FUNCTION withdrawals.expected_developer_fee(text, integer, numeric, numeric) FROM PUBLIC;

CREATE OR REPLACE FUNCTION withdrawals.request_payment_quote(p_customer uuid, p_session_digest text, p_kind text,
    p_asset text, p_network text, p_to_asset text, p_amount text, p_side text, p_beneficiary uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_route record;
    v_to record;
    v_state record;
    v_policy payments.pricing_policies%ROWTYPE;
    v_recipient record;
    -- Copied out of the records above where they are assigned: a record
    -- that a kind never assigns can't be read, even in an unused branch.
    v_to_network uuid;
    v_to_code text;
    v_recipient_id uuid;
    v_recipient_address text;
    v_beneficiary payments.bank_beneficiaries%ROWTYPE;
    v_exact boolean;
    v_amount numeric;
    v_amount_precision integer;
    v_terms jsonb;
    v_payload jsonb;
    v_request uuid;
    v_paused_until timestamptz;
BEGIN
    IF p_kind IS NULL OR p_kind NOT IN ('ONRAMP','OFFRAMP','PAY_ANYONE','CONVERSION')
       OR p_side IS NULL OR p_side NOT IN ('SOURCE','DESTINATION') THEN
        RAISE EXCEPTION 'invalid quote request' USING ERRCODE = 'PY001';
    END IF;
    v_exact := p_side = 'DESTINATION';
    SELECT NULL::uuid AS asset_network_id INTO v_to;
    SELECT NULL::uuid AS recipient_id, NULL::text AS address INTO v_recipient;
    SELECT * INTO v_route FROM withdrawals.payment_route(p_customer, p_asset, p_network);
    SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(p_customer, v_route.asset_id);
    PERFORM withdrawals.require_eligible(v_state);
    PERFORM withdrawals.payment_ceiling(p_kind, v_route.asset_network_id);
    v_policy := withdrawals.pricing_policy(p_kind);
    IF p_kind = 'CONVERSION' THEN
        IF p_to_asset IS NULL OR p_to_asset = p_asset THEN
            RAISE EXCEPTION 'choose two different stablecoins' USING ERRCODE = 'PY003';
        END IF;
        SELECT * INTO v_to FROM withdrawals.payment_route(p_customer, p_to_asset, p_network);
        v_to_network := v_to.asset_network_id;
        v_to_code := v_to.provider_asset_code;
        SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(p_customer, v_to.asset_id);
        PERFORM withdrawals.require_eligible(v_state);
        IF wallets.lock_receive_blocker(v_to.wallet_id, v_to.asset_network_id) IS NOT NULL THEN
            RAISE EXCEPTION 'this wallet cannot receive the converted asset now' USING ERRCODE = 'PY005';
        END IF;
        v_amount_precision := CASE WHEN v_exact THEN v_to.accounting_precision ELSE v_route.accounting_precision END;
    ELSIF p_kind = 'ONRAMP' THEN
        IF wallets.lock_receive_blocker(v_route.wallet_id, v_route.asset_network_id) IS NOT NULL THEN
            RAISE EXCEPTION 'this wallet cannot receive this asset now' USING ERRCODE = 'PY005';
        END IF;
        v_amount_precision := CASE WHEN v_exact THEN v_route.accounting_precision ELSE 2 END;
    ELSE
        SELECT * INTO v_beneficiary FROM payments.bank_beneficiaries b
        WHERE b.id = p_beneficiary AND b.user_id = p_customer AND b.removed_at IS NULL;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'unknown beneficiary' USING ERRCODE = 'PY004';
        END IF;
        IF v_beneficiary.verified_at < clock_timestamp() - interval '30 days' THEN
            RAISE EXCEPTION 'verify this bank account again' USING ERRCODE = 'PY004';
        END IF;
        IF NOT withdrawals.routable_institution(withdrawals.payment_provider(), integrations.declared_environment(),
                                                v_beneficiary.bank_code) THEN
            RAISE EXCEPTION 'this bank is not available right now' USING ERRCODE = 'PY005';
        END IF;
        IF p_kind = 'OFFRAMP' AND v_beneficiary.relationship <> 'SELF' THEN
            RAISE EXCEPTION 'cash out goes to a bank account in your own name; use Pay Anyone for others'
                USING ERRCODE = 'PY004';
        END IF;
        v_amount_precision := CASE WHEN v_exact THEN 2 ELSE v_route.accounting_precision END;
    END IF;
    v_amount := withdrawals.entered_amount(p_amount, v_amount_precision);
    IF v_policy.developer_fee_bps > 0 THEN
        -- On-ramp fees arrive in the destination asset, off-ramp fees in the
        -- source asset: both are this route.
        SELECT * INTO v_recipient FROM withdrawals.revenue_recipient(v_route.asset_network_id, v_route.provider_id,
            true);
        v_recipient_id := v_recipient.recipient_id;
        v_recipient_address := v_recipient.address;
    END IF;
    v_terms := jsonb_build_object('kind', p_kind, 'session_id', v_session, 'side', p_side,
        'amount_minor', v_amount::text, 'amount_precision', v_amount_precision,
        'asset_network_id', v_route.asset_network_id, 'to_asset_network_id', v_to_network,
        'pricing_policy_id', v_policy.id, 'developer_fee_bps', v_policy.developer_fee_bps,
        'revenue_recipient_id', v_recipient_id, 'beneficiary_id', v_beneficiary.id);
    -- v_to is assigned only for a conversion, so it is read only there.
    IF p_kind = 'CONVERSION' THEN
        v_payload := jsonb_build_object('endpoint', 'swap/quote',
            'amount', withdrawals.minor_decimal(v_amount, v_amount_precision), 'from_asset', v_route.provider_asset_code,
            'to_asset', v_to_code, 'exact_output', v_exact);
    ELSE
        v_payload := jsonb_build_object('endpoint', CASE p_kind WHEN 'ONRAMP' THEN 'onramp/quote' ELSE 'offramp/quote' END,
            'amount', withdrawals.minor_decimal(v_amount, v_amount_precision), 'asset', v_route.provider_asset_code,
            'country', 'NG', 'currency', 'NGN', 'channel', 'BANK', 'exact_output', v_exact)
            || CASE WHEN v_policy.developer_fee_bps > 0 THEN jsonb_build_object(
                   'developer_fee', withdrawals.fee_percent(v_policy.developer_fee_bps),
                   'developer_recipient', v_recipient_address) ELSE '{}'::jsonb END;
    END IF;
    -- One admission at a time per customer, whatever the asset: tabs and
    -- concurrent requests cannot exceed the limits below together.
    PERFORM pg_advisory_xact_lock(hashtextextended('deypay.payments.quote_admission|' || p_customer::text, 0));
    -- An identical quote still waiting for the provider is shared, never
    -- asked twice (a repeated tap or a second tab), and before any limit:
    -- sharing adds no provider call. An answered one is not shared: each
    -- answered request builds its own single-use quote.
    SELECT r.id INTO v_request FROM payments.provider_requests r
    WHERE r.user_id = p_customer AND r.request_kind = 'QUOTE' AND r.status IN ('PENDING','CLAIMED')
      AND r.expires_at > clock_timestamp() + interval '15 seconds' AND r.terms = v_terms AND r.payload = v_payload
    ORDER BY r.created_at DESC LIMIT 1;
    IF v_request IS NOT NULL THEN
        RETURN v_request;
    END IF;
    -- The provider asked DEYPAY's key to wait (DEC-056 keeps that pause in the
    -- worker's process; the deadline is kept here for Core). No new quote is
    -- queued until it passes, whatever the customer's own quote lifetime.
    SELECT max(r.retry_at) INTO v_paused_until FROM payments.provider_requests r
    WHERE r.environment = integrations.declared_environment() AND r.retry_at > clock_timestamp();
    IF v_paused_until IS NOT NULL THEN
        RAISE EXCEPTION 'the provider is limiting requests; try again shortly' USING ERRCODE = 'PY011',
            DETAIL = greatest(1, ceil(extract(epoch FROM v_paused_until - clock_timestamp())))::integer::text;
    END IF;
    IF EXISTS (SELECT 1 FROM payments.provider_requests r WHERE r.user_id = p_customer
               AND r.request_kind = 'QUOTE' AND r.created_at > clock_timestamp() - interval '1 minute'
               HAVING count(*) >= 20) THEN
        RAISE EXCEPTION 'too many quotes; try again shortly' USING ERRCODE = 'PY011';
    END IF;
    -- DEC-057: at most three unanswered quotes per customer (exact, under the
    -- lock above), and a bounded shared queue so every customer's quotes stay
    -- answerable within the API's wait while the provider key is shared.
    -- These are DEYPAY's operational limits, not OnSwitch's (undocumented).
    IF (SELECT count(*) FROM payments.provider_requests r WHERE r.user_id = p_customer AND r.request_kind = 'QUOTE'
        AND r.status IN ('PENDING','CLAIMED') AND r.expires_at > clock_timestamp()) >= 3 THEN
        RAISE EXCEPTION 'too many quotes; try again shortly' USING ERRCODE = 'PY011';
    END IF;
    IF (SELECT count(*) FROM payments.provider_requests r WHERE r.request_kind = 'QUOTE'
        AND r.status IN ('PENDING','CLAIMED') AND r.expires_at > clock_timestamp()) >= 200 THEN
        RAISE EXCEPTION 'quotes are busy; try again shortly' USING ERRCODE = 'PY018';
    END IF;
    INSERT INTO payments.provider_requests(user_id, provider_id, environment, request_kind, terms, payload, expires_at)
    VALUES (p_customer, v_route.provider_id, integrations.declared_environment(), 'QUOTE', v_terms, v_payload,
        clock_timestamp() + interval '1 minute')
    RETURNING id INTO v_request;
    RETURN v_request;
END;
$$;

-- One more column (developer_fee_evidence), so both are recreated; the grant
-- scripts, reapplied on every deploy, grant the result function again.
DROP FUNCTION withdrawals.payment_quote_result(uuid, text, uuid);
DROP FUNCTION withdrawals.quote_view(uuid);

CREATE FUNCTION withdrawals.quote_view(p_quote uuid)
RETURNS TABLE(state text, quote_id uuid, challenge_id uuid, expires_at text, operation_type text,
    source_currency text, source_network text, source_precision smallint, source_amount_minor text,
    destination_currency text, destination_network text, destination_precision smallint,
    destination_amount_minor text, exact_output boolean, rate text, developer_fee_bps integer,
    developer_fee_minor text, developer_fee_currency text, provider_fee_minor text, execution_cost_minor text,
    total_debit_minor text, beneficiary_id uuid, bank_name text, account_number_masked text, account_name text,
    verification_method text, bank_code text, developer_fee_evidence text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT 'READY'::text, q.id, q.challenge_id, withdrawals.utc(q.expires_at), q.operation_type,
           q.source_currency, sn.code, q.source_precision, q.source_amount_minor::text,
           q.destination_currency, dn.code, q.destination_precision, q.destination_amount_minor::text,
           q.exact_output, q.rate, q.developer_fee_bps,
           CASE WHEN q.developer_fee_bps > 0 THEN q.developer_fee_minor::text END,
           CASE WHEN q.developer_fee_asset_network_id IS NOT NULL
                THEN (SELECT a.symbol FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
                      WHERE an.id = q.developer_fee_asset_network_id) END,
           q.provider_fee_minor::text, q.execution_cost_minor::text, q.total_debit_minor::text, q.beneficiary_id,
           b.bank_name, CASE WHEN b.id IS NOT NULL THEN withdrawals.masked_account(b.account_number) END,
           b.account_name,
           CASE WHEN q.challenge_id IS NOT NULL THEN 'CONFIRMATION' ELSE 'NONE' END, b.bank_code,
           coalesce(q.developer_fee_evidence, CASE WHEN q.developer_fee_bps > 0 THEN 'PROVIDER_QUOTED' ELSE 'NONE' END)
    FROM payments.payment_quotes q
    LEFT JOIN wallets.asset_networks san ON san.id = q.source_asset_network_id
    LEFT JOIN wallets.networks sn ON sn.id = san.network_id
    LEFT JOIN wallets.asset_networks dan ON dan.id = q.destination_asset_network_id
    LEFT JOIN wallets.networks dn ON dn.id = dan.network_id
    LEFT JOIN payments.bank_beneficiaries b ON b.id = q.beneficiary_id
    WHERE q.id = p_quote;
$$;
REVOKE ALL ON FUNCTION withdrawals.quote_view(uuid) FROM PUBLIC;

CREATE FUNCTION withdrawals.payment_quote_result(p_customer uuid, p_session_digest text, p_request uuid)
RETURNS TABLE(state text, quote_id uuid, challenge_id uuid, expires_at text, operation_type text,
    source_currency text, source_network text, source_precision smallint, source_amount_minor text,
    destination_currency text, destination_network text, destination_precision smallint,
    destination_amount_minor text, exact_output boolean, rate text, developer_fee_bps integer,
    developer_fee_minor text, developer_fee_currency text, provider_fee_minor text, execution_cost_minor text,
    total_debit_minor text, beneficiary_id uuid, bank_name text, account_number_masked text, account_name text,
    verification_method text, bank_code text, developer_fee_evidence text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_request payments.provider_requests%ROWTYPE;
    v_existing uuid;
    v_t jsonb;
    v_a jsonb;
    v_kind text;
    v_route record;
    v_to record;
    v_policy payments.pricing_policies%ROWTYPE;
    v_requested numeric;
    v_exact boolean;
    v_src_precision integer;
    v_dst_precision integer;
    v_src numeric;
    v_dst numeric;
    v_fee numeric := 0;
    v_fee_text text;
    v_fee_symbol text;
    v_fee_recipient text;
    v_fee_ceiling numeric;
    v_fee_evidence text := 'NONE';
    v_platform numeric := 0;
    v_provider_fee numeric := 0;
    v_cost record;
    v_total numeric;
    v_ceiling numeric;
    v_state record;
    v_expiry timestamptz := clock_timestamp() + interval '5 minutes';
    v_provider_expiry timestamptz;
    v_quote payments.payment_quotes%ROWTYPE;
    v_challenge uuid;
BEGIN
    SELECT * INTO v_request FROM payments.provider_requests r
    WHERE r.id = p_request AND r.user_id = p_customer AND r.request_kind = 'QUOTE' FOR UPDATE;
    IF NOT FOUND OR (v_request.terms ->> 'session_id')::uuid IS DISTINCT FROM v_session THEN
        RAISE EXCEPTION 'unknown quote request' USING ERRCODE = 'PY013';
    END IF;
    SELECT q.id INTO v_existing FROM payments.payment_quotes q WHERE q.provider_request_id = p_request;
    IF v_existing IS NOT NULL THEN
        RETURN QUERY SELECT v.* FROM withdrawals.quote_view(v_existing) v;
        RETURN;
    END IF;
    IF v_request.status IN ('PENDING','CLAIMED') AND v_request.expires_at > clock_timestamp() THEN
        RETURN QUERY SELECT 'PENDING'::text, NULL::uuid, NULL::uuid, NULL::text, v_request.terms ->> 'kind',
            NULL::text, NULL::text, NULL::smallint, NULL::text, NULL::text, NULL::text, NULL::smallint, NULL::text,
            NULL::boolean, NULL::text, NULL::integer, NULL::text, NULL::text, NULL::text, NULL::text, NULL::text,
            NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::text, NULL::text, NULL::text;
        RETURN;
    END IF;
    IF v_request.status = 'REJECTED' THEN
        RAISE EXCEPTION 'the provider cannot quote this payment' USING ERRCODE = 'PY009';
    END IF;
    -- DEC-057: say why there is no quote, never only "try again". A request
    -- no worker ever claimed waited in DEYPAY's queue; one that was claimed
    -- waited for the provider.
    IF (v_request.status = 'EXPIRED' OR v_request.status IN ('PENDING','CLAIMED')) AND v_request.claimed_at IS NULL THEN
        RAISE EXCEPTION 'the quote was not picked up in time' USING ERRCODE = 'PY019';
    END IF;
    IF v_request.status = 'EXPIRED' OR (v_request.status IN ('PENDING','CLAIMED')) THEN
        RAISE EXCEPTION 'the provider did not answer in time' USING ERRCODE = 'PY017';
    END IF;
    -- The provider's deadline is kept even when it outlasts this quote
    -- request. RAISE options cannot be NULL, hence two branches.
    IF v_request.status = 'FAILED' AND v_request.failure_reason = 'RATE_LIMITED'
       AND v_request.retry_at > clock_timestamp() THEN
        RAISE EXCEPTION 'the provider is limiting requests; try again shortly' USING ERRCODE = 'PY011',
            DETAIL = greatest(1, ceil(extract(epoch FROM v_request.retry_at - clock_timestamp())))::integer::text;
    END IF;
    IF v_request.status = 'FAILED' AND v_request.failure_reason = 'RATE_LIMITED' THEN
        RAISE EXCEPTION 'the provider is limiting requests; try again shortly' USING ERRCODE = 'PY011';
    END IF;
    IF v_request.status = 'FAILED' AND v_request.failure_reason IN ('NOT_PERMITTED','SUBSCRIPTION') THEN
        RAISE EXCEPTION 'the provider refused this account access' USING ERRCODE = 'PY015';
    END IF;
    IF v_request.status = 'FAILED' AND v_request.failure_reason = 'TIMEOUT' THEN
        RAISE EXCEPTION 'the provider did not answer in time' USING ERRCODE = 'PY017';
    END IF;
    IF v_request.status = 'FAILED' AND v_request.failure_reason = 'RATE_UNAVAILABLE' THEN
        RAISE EXCEPTION 'the provider has no rate for this route right now' USING ERRCODE = 'PY020';
    END IF;
    IF v_request.status = 'FAILED' AND v_request.failure_reason = 'INVALID_ANSWER' THEN
        RAISE EXCEPTION 'the provider answer is unusable' USING ERRCODE = 'PY016';
    END IF;
    IF v_request.status <> 'ANSWERED' THEN
        RAISE EXCEPTION 'quotes are temporarily unavailable' USING ERRCODE = 'PY010';
    END IF;
    IF v_request.answered_at < clock_timestamp() - interval '2 minutes' THEN
        RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'PY008';
    END IF;

    v_t := v_request.terms;
    v_a := v_request.answer;
    v_kind := v_t ->> 'kind';
    v_exact := v_t ->> 'side' = 'DESTINATION';
    v_requested := (v_t ->> 'amount_minor')::numeric;
    SELECT NULL::uuid AS fee_schedule_id, 0::numeric AS fee_minor, NULL::uuid AS estimate_id INTO v_cost;
    SELECT NULL::uuid AS asset_network_id, NULL::text AS symbol, NULL::smallint AS accounting_precision INTO v_to;
    SELECT an.id AS asset_network_id, a.id AS asset_id, a.symbol, a.accounting_precision, n.id AS network_id,
           n.code AS network_code INTO v_route
    FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id JOIN wallets.networks n ON n.id = an.network_id
    WHERE an.id = (v_t ->> 'asset_network_id')::uuid;
    IF v_kind = 'CONVERSION' THEN
        SELECT an.id AS asset_network_id, a.id AS asset_id, a.symbol, a.accounting_precision INTO v_to
        FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
        WHERE an.id = (v_t ->> 'to_asset_network_id')::uuid;
    END IF;
    SELECT * INTO v_policy FROM payments.pricing_policies p WHERE p.id = (v_t ->> 'pricing_policy_id')::uuid;
    IF v_policy.retired_at IS NOT NULL THEN
        RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'PY008';
    END IF;

    -- The provider's figures, at the precision of each side.
    v_src_precision := CASE WHEN v_kind = 'ONRAMP' THEN 2 ELSE v_route.accounting_precision END;
    v_dst_precision := CASE v_kind WHEN 'ONRAMP' THEN v_route.accounting_precision
                                   WHEN 'CONVERSION' THEN v_to.accounting_precision ELSE 2 END;
    v_src := withdrawals.decimal_minor(v_a #>> '{source,amount}', v_src_precision, 'CEIL');
    v_dst := withdrawals.decimal_minor(v_a #>> '{destination,amount}', v_dst_precision, 'FLOOR');
    IF v_src IS NULL OR v_dst IS NULL OR v_src <= 0 OR v_dst <= 0
       OR (v_a ->> 'rate') IS NULL OR (v_a ->> 'rate') !~ '^[0-9]{1,24}(\.[0-9]{1,18})?$'
       OR (NOT v_exact AND withdrawals.decimal_minor(v_a #>> '{source,amount}', v_src_precision, 'EXACT')
                           IS DISTINCT FROM v_requested)
       OR (v_exact AND withdrawals.decimal_minor(v_a #>> '{destination,amount}', v_dst_precision, 'EXACT')
                       IS DISTINCT FROM v_requested) THEN
        RAISE EXCEPTION 'the provider quote does not match the request' USING ERRCODE = 'PY016';
    END IF;
    IF v_policy.developer_fee_bps > 0 AND (v_a #>> '{developer_fee,amount}') IS NOT NULL THEN
        -- The provider states a fee: it must be the authorized one.
        v_fee_text := v_a #>> '{developer_fee,amount}';
        v_fee_symbol := upper(v_a #>> '{developer_fee,currency}');
        v_fee_recipient := v_a #>> '{developer_fee,recipient}';
        v_fee := withdrawals.decimal_minor(v_fee_text, v_route.accounting_precision, 'FLOOR');
        -- A quote may state the fee in NGN (documented example); it is paid
        -- in the stablecoin, so it is compared at the quoted rate. The
        -- initiation record states the fee in the stablecoin and is the
        -- binding check before anything moves.
        IF v_fee_symbol = 'NGN' AND withdrawals.decimal_minor(v_fee_text, 2, 'EXACT') IS NOT NULL
           AND (v_a ->> 'rate')::numeric > 0 THEN
            v_fee := floor(withdrawals.decimal_minor(v_fee_text, 2, 'EXACT') / 100.0 / (v_a ->> 'rate')::numeric
                           * (10::numeric ^ v_route.accounting_precision));
            v_fee_symbol := v_route.symbol;
        END IF;
        -- At most the policy's share of the gross fee-asset amount (on-ramp:
        -- the stablecoins delivered plus the fee; otherwise the stablecoins
        -- paid), with 2% tolerance for the provider's rounding.
        v_fee_ceiling := ceil((CASE WHEN v_kind = 'ONRAMP' THEN v_dst + coalesce(v_fee, 0) ELSE v_src END)
            * v_policy.developer_fee_bps / 10000.0 * 1.02) + 1;
        IF v_fee IS NULL OR v_fee <= 0 OR v_fee > v_fee_ceiling
           OR v_fee_symbol IS NULL OR v_fee_symbol NOT IN (v_route.symbol, v_route.symbol || '0')
           OR (v_fee_recipient IS NOT NULL AND v_fee_recipient IS DISTINCT FROM
               (SELECT r.address FROM payments.revenue_recipients r
                WHERE r.id = (v_t ->> 'revenue_recipient_id')::uuid)
               AND lower(v_fee_recipient) IS DISTINCT FROM
               (SELECT lower(r.address) FROM payments.revenue_recipients r
                WHERE r.id = (v_t ->> 'revenue_recipient_id')::uuid)) THEN
            RAISE EXCEPTION 'the provider quote states a developer fee DEYPAY did not authorize' USING ERRCODE = 'PY016';
        END IF;
        v_fee_evidence := 'PROVIDER_QUOTED';
    ELSIF v_policy.developer_fee_bps > 0 THEN
        -- No fee field (the observed fiat contract; and every swap quote,
        -- which cannot carry one). The expected fee is shown and authorized
        -- as an estimate; initiation confirms the actual fee before funding.
        IF v_kind = 'CONVERSION' THEN
            -- The swap was quoted without the fee: the platform fee is the
            -- whole stated fee when it is in the source asset.
            IF upper(v_a #>> '{fee,currency}') IN (v_route.symbol, v_route.symbol || '0') THEN
                v_platform := coalesce(withdrawals.decimal_minor(v_a #>> '{fee,total}', v_route.accounting_precision,
                    'CEIL'), 0);
            END IF;
            IF v_exact THEN
                -- The output is fixed; the fee is paid on top of the source,
                -- reserved at its ceiling and the unused part released.
                v_fee := ceil(v_src * v_policy.developer_fee_bps / (10000 - v_policy.developer_fee_bps)::numeric);
                v_src := v_src + withdrawals.developer_fee_ceiling(v_fee);
            ELSE
                -- The source is fixed; the fee comes out of it, so the
                -- receivable amount falls by the fee at the swap's own rate.
                v_fee := withdrawals.expected_developer_fee(v_kind, v_policy.developer_fee_bps, v_src, v_dst);
                v_dst := floor(v_dst - withdrawals.developer_fee_ceiling(v_fee) * v_dst
                               / greatest(v_src - v_platform, 1));
            END IF;
            IF v_dst <= 0 THEN
                RAISE EXCEPTION 'the amount is too small to convert after fees' USING ERRCODE = 'PY009';
            END IF;
        ELSE
            -- Fiat quotes were requested with the fee: their figures already
            -- include it, so nothing is added or deducted again.
            v_fee := withdrawals.expected_developer_fee(v_kind, v_policy.developer_fee_bps, v_src, v_dst);
        END IF;
        IF v_fee <= 0 THEN
            RAISE EXCEPTION 'the amount is too small for the authorized developer fee' USING ERRCODE = 'PY009';
        END IF;
        v_fee_evidence := 'POLICY_ESTIMATE';
    END IF;
    IF v_policy.developer_fee_bps > 0 THEN
        PERFORM withdrawals.revenue_recipient(v_route.asset_network_id, v_request.provider_id, true);
    END IF;
    IF v_kind = 'CONVERSION' AND (v_a #>> '{fee,total}') IS NOT NULL THEN
        -- The provider's own fee, without a developer fee it stated.
        v_provider_fee := greatest(coalesce(withdrawals.decimal_minor(v_a #>> '{fee,total}',
            v_route.accounting_precision, 'CEIL'), 0) - CASE WHEN v_fee_evidence = 'PROVIDER_QUOTED' THEN v_fee ELSE 0 END,
            0);
    END IF;
    IF (v_a ->> 'expires_at') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+(Z|[+-][0-9:]+)$' THEN
        BEGIN
            v_provider_expiry := (v_a ->> 'expires_at')::timestamptz;
        EXCEPTION WHEN OTHERS THEN
            v_provider_expiry := NULL;
        END;
        IF v_provider_expiry IS NOT NULL THEN
            v_expiry := least(v_expiry, v_provider_expiry);
        END IF;
        IF v_expiry <= clock_timestamp() + interval '30 seconds' THEN
            RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'PY008';
        END IF;
    END IF;

    -- DEYPAY's checks on the actual figures.
    SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(p_customer, v_route.asset_id);
    PERFORM withdrawals.require_eligible(v_state);
    v_ceiling := withdrawals.payment_ceiling(v_kind, v_route.asset_network_id);
    IF v_kind = 'ONRAMP' THEN
        IF v_dst > v_ceiling THEN
            RAISE EXCEPTION 'the payment exceeds the activated ceiling' USING ERRCODE = 'WD014';
        END IF;
        v_total := v_src;
    ELSE
        SELECT * INTO v_cost FROM withdrawals.funding_cost(v_route.asset_id, v_route.network_id,
            v_route.asset_network_id, v_route.accounting_precision);
        v_total := v_src + v_cost.fee_minor;
        IF v_total > v_ceiling THEN
            RAISE EXCEPTION 'the payment exceeds the activated ceiling' USING ERRCODE = 'WD014';
        END IF;
        PERFORM withdrawals.spending_gate(p_customer, v_route.asset_id, v_total);
        PERFORM withdrawals.check_limits(p_customer, v_route.asset_id, v_src);
        IF withdrawals.available(p_customer, v_route.asset_id) < v_total THEN
            RAISE EXCEPTION 'the available balance does not cover the amount and costs' USING ERRCODE = 'WD016';
        END IF;
    END IF;

    v_quote.id := gen_random_uuid();
    IF v_kind <> 'ONRAMP' THEN
        UPDATE identity.verification_challenges c SET revoked_at = clock_timestamp()
        WHERE c.user_id = p_customer AND c.session_id = v_session AND c.operation_type = v_kind
          AND c.consumed_at IS NULL AND c.revoked_at IS NULL;
        INSERT INTO identity.verification_challenges(user_id, challenge_type, code_hash, session_id, operation_type,
            binding_version, binding_digest, expires_at)
        VALUES (p_customer, 'TRANSACTION_CONFIRMATION', 'none:explicit-confirmation', v_session, v_kind, 1,
            withdrawals.payment_binding(v_kind, p_customer, v_quote.id, v_route.asset_network_id, v_src,
                coalesce(v_cost.fee_minor, 0),
                CASE v_kind WHEN 'CONVERSION' THEN v_to.symbol ELSE 'NGN' END, v_dst, v_fee,
                (v_t ->> 'revenue_recipient_id')::uuid, (v_t ->> 'beneficiary_id')::uuid, v_total), v_expiry)
        RETURNING id INTO v_challenge;
        INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
        VALUES ('CUSTOMER', p_customer, 'TRANSACTION_AUTHORIZATION_REQUESTED', 'AUTHORIZATION_CHALLENGE', v_challenge,
            jsonb_build_object('operation_type', v_kind, 'session_id', v_session, 'quote_id', v_quote.id));
    END IF;
    INSERT INTO payments.payment_quotes(id, provider_request_id, user_id, session_id, operation_type, provider_id,
        environment, wallet_profile_id, source_asset_network_id, source_currency, source_precision,
        source_amount_minor, destination_asset_network_id, destination_currency, destination_precision,
        destination_amount_minor, exact_output, rate, pricing_policy_id, developer_fee_bps, developer_fee_minor,
        developer_fee_asset_network_id, revenue_recipient_id, provider_fee_minor, execution_cost_minor,
        fee_schedule_id, network_fee_estimate_id, total_debit_minor, beneficiary_id, provider_quote,
        evidence_sha256, challenge_id, expires_at, developer_fee_evidence)
    VALUES (v_quote.id, p_request, p_customer, v_session, v_kind, v_request.provider_id, v_request.environment,
        v_state.wallet_id,
        CASE WHEN v_kind <> 'ONRAMP' THEN v_route.asset_network_id END,
        CASE WHEN v_kind = 'ONRAMP' THEN 'NGN' ELSE v_route.symbol END, v_src_precision, v_src,
        CASE v_kind WHEN 'ONRAMP' THEN v_route.asset_network_id WHEN 'CONVERSION' THEN v_to.asset_network_id END,
        CASE v_kind WHEN 'ONRAMP' THEN v_route.symbol WHEN 'CONVERSION' THEN v_to.symbol ELSE 'NGN' END,
        v_dst_precision, v_dst, v_exact, v_a ->> 'rate', v_policy.id, v_policy.developer_fee_bps, v_fee,
        CASE WHEN v_policy.developer_fee_bps > 0 THEN v_route.asset_network_id END,
        (v_t ->> 'revenue_recipient_id')::uuid, v_provider_fee, coalesce(v_cost.fee_minor, 0), v_cost.fee_schedule_id,
        v_cost.estimate_id, v_total, (v_t ->> 'beneficiary_id')::uuid, v_a, v_request.evidence_sha256, v_challenge,
        v_expiry, v_fee_evidence)
    RETURNING * INTO v_quote;
    RETURN QUERY SELECT v.* FROM withdrawals.quote_view(v_quote.id) v;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.payment_quote_result(uuid, text, uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION withdrawals.record_provider_answer(p_request uuid, p_lease uuid, p_outcome text, p_answer jsonb,
    p_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_request payments.provider_requests%ROWTYPE;
    v_lookup payments.account_lookups%ROWTYPE;
    v_stamp timestamptz := clock_timestamp();
    v_name text;
BEGIN
    IF p_outcome IS NULL OR p_outcome NOT IN ('ANSWERED','REJECTED','FAILED')
       OR (p_outcome = 'ANSWERED' AND (p_answer IS NULL OR jsonb_typeof(p_answer) NOT IN ('object','array')))
       OR (p_sha256 IS NOT NULL AND length(p_sha256) <> 32) THEN
        RAISE EXCEPTION 'invalid provider answer' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_request FROM payments.provider_requests r WHERE r.id = p_request FOR UPDATE;
    IF NOT FOUND OR v_request.status <> 'CLAIMED' OR v_request.lease_token IS DISTINCT FROM p_lease THEN
        RETURN 'STALE';
    END IF;
    -- DEC-057: a failure or refusal may carry {"reason": ...}; nothing else
    -- of a non-answer is kept.
    UPDATE payments.provider_requests r SET status = p_outcome, lease_token = NULL, locked_until = NULL,
        answer = CASE WHEN p_outcome = 'ANSWERED' THEN p_answer END, evidence_sha256 = p_sha256, answered_at = v_stamp,
        failure_reason = CASE WHEN p_outcome <> 'ANSWERED' AND jsonb_typeof(p_answer) = 'object'
                                   AND p_answer ->> 'reason' IN ('RATE_LIMITED','SUBSCRIPTION','NOT_PERMITTED',
                                       'TIMEOUT','UNAVAILABLE','INVALID_ANSWER','REFUSED','RATE_UNAVAILABLE')
                              THEN p_answer ->> 'reason' END,
        -- The provider's Retry-After (1 s to 1 h; 10 s when it gave none).
        retry_at = CASE WHEN p_outcome = 'FAILED' AND jsonb_typeof(p_answer) = 'object'
                             AND p_answer ->> 'reason' = 'RATE_LIMITED'
                        THEN v_stamp + make_interval(secs => CASE
                            WHEN p_answer ->> 'retry_after_seconds' ~ '^[0-9]{1,7}$'
                            THEN least(greatest((p_answer ->> 'retry_after_seconds')::integer, 1), 3600)
                            ELSE 10 END) END
    WHERE r.id = p_request;
    IF v_request.request_kind = 'ACCOUNT_LOOKUP' THEN
        SELECT * INTO v_lookup FROM payments.account_lookups l
        WHERE l.id = (v_request.terms ->> 'lookup_id')::uuid FOR UPDATE;
        v_name := btrim(p_answer ->> 'account_name');
        IF p_outcome = 'ANSWERED' AND v_name ~ '^[^[:cntrl:]]{1,128}$'
           AND p_answer ->> 'account_number' = v_lookup.account_number THEN
            UPDATE payments.account_lookups l SET status = 'VERIFIED', account_name = v_name,
                evidence_sha256 = p_sha256, resolved_at = v_stamp
            WHERE l.id = v_lookup.id;
        ELSIF p_outcome <> 'FAILED' THEN
            UPDATE payments.account_lookups l SET status = 'NOT_VERIFIED', evidence_sha256 = p_sha256,
                resolved_at = v_stamp
            WHERE l.id = v_lookup.id;
        END IF;
    ELSIF v_request.request_kind = 'INSTITUTIONS' AND p_outcome = 'ANSWERED' AND jsonb_typeof(p_answer) = 'array' THEN
        -- One row per code. A code returned for more than one institution
        -- (names differing beyond case and spacing) is kept as ambiguous,
        -- never resolved by picking one of its names.
        INSERT INTO payments.institutions(provider_id, environment, country, code, name, ambiguous, refreshed_at)
        SELECT v_request.provider_id, v_request.environment, 'NG', g.code,
               CASE WHEN g.identities = 1 THEN g.first_name ELSE left(g.names, 128) END, g.identities > 1, v_stamp
        FROM (SELECT e ->> 'code' AS code,
                     count(DISTINCT lower(regexp_replace(btrim(e ->> 'name'), '\s+', ' ', 'g'))) AS identities,
                     min(btrim(e ->> 'name')) AS first_name,
                     string_agg(DISTINCT btrim(e ->> 'name'), ' | ' ORDER BY btrim(e ->> 'name')) AS names
              FROM jsonb_array_elements(p_answer) e
              WHERE jsonb_typeof(e) = 'object' AND (e ->> 'code') ~ '^[A-Za-z0-9_-]{1,32}$'
                AND (e ->> 'name') ~ '^[^[:cntrl:]]{1,128}$'
              GROUP BY e ->> 'code') g
        ON CONFLICT (provider_id, environment, country, code)
        DO UPDATE SET name = EXCLUDED.name, ambiguous = EXCLUDED.ambiguous, refreshed_at = EXCLUDED.refreshed_at;
    END IF;
    RETURN p_outcome;
END;
$$;

-- Same signature and body as 202612090002, and it now records when a worker
-- first claimed each request, so queue wait and provider time are separate.
CREATE OR REPLACE FUNCTION withdrawals.provider_request_work(p_limit integer, p_lease_seconds integer)
RETURNS TABLE(request_id uuid, lease uuid, request_kind text, payload jsonb)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_environment text := integrations.declared_environment();
BEGIN
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_lease_seconds IS NULL
       OR p_lease_seconds NOT BETWEEN 5 AND 600 THEN
        RAISE EXCEPTION 'invalid work request' USING ERRCODE = 'PY001';
    END IF;
    UPDATE payments.provider_requests r SET status = 'EXPIRED', lease_token = NULL, locked_until = NULL
    WHERE r.status IN ('PENDING','CLAIMED') AND r.expires_at <= clock_timestamp();
    -- A read whose worker vanished is simply asked again: it changes nothing.
    UPDATE payments.provider_requests r SET status = 'PENDING', lease_token = NULL, locked_until = NULL
    WHERE r.status = 'CLAIMED' AND r.locked_until <= clock_timestamp();
    RETURN QUERY
    WITH due AS (
        SELECT r.id FROM payments.provider_requests r
        WHERE r.status = 'PENDING' AND r.environment = v_environment
        ORDER BY r.created_at LIMIT p_limit FOR UPDATE SKIP LOCKED)
    UPDATE payments.provider_requests r SET status = 'CLAIMED', lease_token = gen_random_uuid(),
        locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds),
        claimed_at = coalesce(r.claimed_at, clock_timestamp())
    FROM due WHERE r.id = due.id
    RETURNING r.id, r.lease_token, r.request_kind, r.payload;
END;
$$;

---------------------------------------------------------------------------
-- Customer activity: who a bank payment went to (DEC-057)
---------------------------------------------------------------------------
-- A Pay Anyone or Cash Out row now carries the verified account holder's
-- name, whether the account is the customer's own (SELF) or someone else's
-- (THIRD_PARTY), and the naira leg: the amount paid out (delivered, else
-- quoted) or, for an on-ramp, the amount to pay in. No transaction-time
-- snapshot of the holder exists; the beneficiary row is never deleted and
-- its name changes only when that same account number is verified again.
-- Only the customer's own rows are read; account numbers stay masked.
-- Same arguments, more columns: the functions are recreated and the grant
-- scripts (reapplied on every deploy) grant the page function again.
DROP FUNCTION withdrawals.customer_activity_page(uuid, timestamptz, uuid, integer, text[], text[], date, date, text);
DROP FUNCTION withdrawals.activity_rows(uuid);

CREATE FUNCTION withdrawals.activity_rows(p_customer uuid)
RETURNS TABLE(activity_id uuid, kind text, direction text, reference text, status text, asset text,
    accounting_precision smallint, network_code text, amount_minor text, fee_minor text, counterparty text,
    transaction_hash text, occurred_at timestamptz, occurred_at_text text, bank_code text,
    counterparty_name text, counterparty_relationship text, fiat_currency text, fiat_precision smallint,
    fiat_amount_minor text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT d.id, CASE WHEN src.id IS NULL THEN 'DEPOSIT' ELSE 'INTERNAL_RECEIPT' END, 'IN'::text,
           t.public_reference,
           CASE d.status WHEN 'SCREENING' THEN 'CHECKING' WHEN 'REORG_REVIEW' THEN 'UNDER_REVIEW'
                         WHEN 'REJECTED' THEN 'FAILED' ELSE d.status::text END,
           a.symbol, a.accounting_precision,
           n.code, d.amount_minor::text, '0'::text,
           CASE WHEN src.id IS NOT NULL THEN withdrawals.username(src.user_id) END,
           d.blockchain_tx_hash, d.detected_at, withdrawals.utc(d.detected_at), NULL::text, NULL::text, NULL::text, NULL::text, NULL::smallint, NULL::text
    FROM payments.deposits d
    JOIN payments.transactions t ON t.id = d.transaction_id
    JOIN wallets.assets a ON a.id = d.asset_id
    JOIN wallets.networks n ON n.id = d.network_id
    LEFT JOIN LATERAL (SELECT w.id, w.user_id FROM payments.withdrawals w
                       WHERE w.recipient_user_id = p_customer AND w.network_id = d.network_id
                         AND w.transaction_hash = d.blockchain_tx_hash AND w.recipient = d.recipient_address
                       LIMIT 1) src ON true
    WHERE d.user_id = p_customer
      AND NOT EXISTS (SELECT 1 FROM payments.payment_orders o JOIN payments.payment_quotes q ON q.id = o.quote_id
                      WHERE o.user_id = p_customer
                        AND (o.settlement_deposit_id = d.id
                             OR (o.provider_hash = d.blockchain_tx_hash
                                 AND q.destination_asset_network_id = d.asset_network_id)))
    UNION ALL
    SELECT w.id, CASE WHEN w.recipient_user_id IS NULL THEN 'WITHDRAWAL' ELSE 'INTERNAL_TRANSFER' END, 'OUT',
           t.public_reference,
           CASE WHEN w.status = 'RESERVED' THEN 'PENDING'
                WHEN w.status IN ('SUBMITTING','SUBMITTED','CONFIRMING') THEN 'PROCESSING'
                WHEN w.status IN ('PENDING_RECONCILIATION','UNDER_REVIEW') THEN 'UNDER_REVIEW'
                ELSE w.status END,
           a.symbol, a.accounting_precision, n.code,
           w.amount_minor::text,
           (coalesce(w.charged_network_fee_minor, w.network_fee_minor) + w.service_fee_minor)::text,
           CASE WHEN w.recipient_user_id IS NULL THEN w.recipient
                ELSE withdrawals.username(w.recipient_user_id) END,
           w.transaction_hash, w.created_at, withdrawals.utc(w.created_at), NULL::text, NULL::text, NULL::text, NULL::text, NULL::smallint, NULL::text
    FROM payments.withdrawals w
    JOIN payments.transactions t ON t.id = w.transaction_id
    JOIN wallets.assets a ON a.id = w.asset_id
    JOIN wallets.networks n ON n.id = w.network_id
    WHERE w.user_id = p_customer AND w.payment_order_id IS NULL
    UNION ALL
    SELECT w.id, 'INCOMING_TRANSFER', 'IN', t.public_reference, 'PROCESSING', a.symbol, a.accounting_precision,
           n.code, w.amount_minor::text, '0'::text, withdrawals.username(w.user_id), w.transaction_hash,
           w.created_at, withdrawals.utc(w.created_at), NULL::text, NULL::text, NULL::text, NULL::text, NULL::smallint, NULL::text
    FROM payments.withdrawals w
    JOIN payments.transactions t ON t.id = w.transaction_id
    JOIN wallets.assets a ON a.id = w.asset_id
    JOIN wallets.networks n ON n.id = w.network_id
    WHERE w.recipient_user_id = p_customer AND w.status IN ('SUBMITTED','CONFIRMING','COMPLETED')
      AND NOT EXISTS (SELECT 1 FROM payments.deposits d
                      WHERE d.user_id = p_customer AND d.network_id = w.network_id
                        AND d.blockchain_tx_hash = w.transaction_hash AND d.recipient_address = w.recipient)
    UNION ALL
    SELECT o.id, o.operation_type,
           CASE o.operation_type WHEN 'ONRAMP' THEN 'IN' WHEN 'CONVERSION' THEN 'SWAP' ELSE 'OUT' END,
           t.public_reference,
           CASE WHEN o.status IN ('ACCEPTED','INITIATING') THEN 'PENDING'
                WHEN o.status = 'AWAITING_PAYMENT' THEN 'AWAITING_PAYMENT'
                WHEN o.status IN ('FUNDING','PROCESSING') THEN 'PROCESSING'
                WHEN o.status = 'SETTLING' THEN 'FINALIZING'
                WHEN o.status IN ('INITIATION_UNKNOWN','UNDER_REVIEW') THEN 'UNDER_REVIEW'
                WHEN r.status = 'CREDITED' THEN 'REFUNDED'
                WHEN r.status = 'EXPECTED' THEN 'REFUND_EXPECTED'
                WHEN r.status IN ('DETECTED','VERIFYING') THEN 'REFUND_PROCESSING'
                WHEN r.status = 'PARTIAL' THEN 'REFUND_PARTIAL'
                WHEN r.status IN ('OVERDUE','MISMATCHED') THEN 'REFUND_OVERDUE'
                ELSE o.status END,
           a.symbol, a.accounting_precision, n.code,
           CASE WHEN o.operation_type = 'ONRAMP' THEN coalesce(o.delivered_amount_minor, q.destination_amount_minor)
                ELSE coalesce(o.deposit_amount_minor, q.source_amount_minor) END::text,
           (q.execution_cost_minor + q.developer_fee_minor)::text,
           CASE o.operation_type WHEN 'ONRAMP' THEN 'NGN bank transfer'
                WHEN 'CONVERSION' THEN q.destination_currency
                ELSE b.bank_name || ' ' || withdrawals.masked_account(b.account_number) END,
           o.provider_hash, o.created_at, withdrawals.utc(o.created_at), b.bank_code,
           b.account_name, b.relationship,
           CASE o.operation_type WHEN 'ONRAMP' THEN q.source_currency
                WHEN 'CONVERSION' THEN NULL ELSE q.destination_currency END,
           CASE o.operation_type WHEN 'ONRAMP' THEN q.source_precision
                WHEN 'CONVERSION' THEN NULL ELSE q.destination_precision END,
           CASE o.operation_type WHEN 'ONRAMP' THEN q.source_amount_minor
                WHEN 'CONVERSION' THEN NULL
                ELSE coalesce(o.delivered_amount_minor, q.destination_amount_minor) END::text
    FROM payments.payment_orders o
    JOIN payments.transactions t ON t.id = o.transaction_id
    JOIN payments.payment_quotes q ON q.id = o.quote_id
    JOIN wallets.asset_networks an ON an.id = coalesce(q.source_asset_network_id, q.destination_asset_network_id)
    JOIN wallets.assets a ON a.id = an.asset_id
    JOIN wallets.networks n ON n.id = an.network_id
    LEFT JOIN payments.bank_beneficiaries b ON b.id = q.beneficiary_id
    LEFT JOIN payments.payment_refunds r ON r.order_id = o.id
    WHERE o.user_id = p_customer
    UNION ALL
    SELECT i.transaction_id, 'LEDGER_TRANSFER',
           CASE WHEN i.sender_user_id = p_customer THEN 'OUT' ELSE 'IN' END, t.public_reference, t.status::text,
           a.symbol, a.accounting_precision, NULL::text, i.amount_minor::text, i.fee_minor::text,
           (SELECT u.username::text FROM customers.usernames u
            WHERE u.is_active
              AND u.user_id = CASE WHEN i.sender_user_id = p_customer THEN i.recipient_user_id
                                   ELSE i.sender_user_id END
            ORDER BY u.created_at DESC LIMIT 1),
           NULL::text, i.created_at, withdrawals.utc(i.created_at), NULL::text, NULL::text, NULL::text, NULL::text, NULL::smallint, NULL::text
    FROM payments.internal_transfers i
    JOIN payments.transactions t ON t.id = i.transaction_id
    JOIN wallets.assets a ON a.id = i.asset_id
    WHERE i.sender_user_id = p_customer OR i.recipient_user_id = p_customer;
$$;

CREATE FUNCTION withdrawals.customer_activity_page(p_customer uuid, p_before timestamptz, p_before_id uuid,
    p_limit integer, p_kinds text[], p_statuses text[], p_from date, p_to date, p_search text)
RETURNS TABLE(activity_id uuid, kind text, direction text, reference text, status text, asset text,
    accounting_precision smallint, network_code text, amount_minor text, fee_minor text, counterparty text,
    transaction_hash text, occurred_at timestamptz, occurred_at_text text, bank_code text,
    counterparty_name text, counterparty_relationship text, fiat_currency text, fiat_precision smallint,
    fiat_amount_minor text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_search text := nullif(btrim(p_search), '');
BEGIN
    IF p_customer IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
       OR (p_before IS NULL) <> (p_before_id IS NULL)
       OR coalesce(cardinality(p_kinds), 0) > 12 OR coalesce(cardinality(p_statuses), 0) > 20
       OR (p_from IS NOT NULL AND p_to IS NOT NULL AND p_to < p_from)
       OR (v_search IS NOT NULL AND (length(v_search) > 64 OR v_search ~ '[[:cntrl:]]')) THEN
        RAISE EXCEPTION 'invalid page request' USING ERRCODE = 'WD001';
    END IF;
    RETURN QUERY
    SELECT x.* FROM withdrawals.activity_rows(p_customer) x
    WHERE (p_before IS NULL OR (x.occurred_at, x.activity_id) < (p_before, p_before_id))
      AND (p_kinds IS NULL OR x.kind = ANY (p_kinds))
      AND (p_statuses IS NULL OR x.status = ANY (p_statuses))
      AND (p_from IS NULL OR x.occurred_at >= p_from::timestamp AT TIME ZONE 'UTC')
      AND (p_to IS NULL OR x.occurred_at < (p_to + 1)::timestamp AT TIME ZONE 'UTC')
      AND (v_search IS NULL OR left(upper(x.reference), length(v_search)) = upper(v_search)
           OR strpos(lower(x.counterparty), lower(v_search)) > 0
           OR strpos(lower(x.counterparty_name), lower(v_search)) > 0)
    ORDER BY x.occurred_at DESC, x.activity_id DESC
    LIMIT p_limit;
END;
$$;

REVOKE ALL ON FUNCTION withdrawals.activity_rows(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION withdrawals.customer_activity_page(uuid, timestamptz, uuid, integer, text[], text[], date, date, text)
    FROM PUBLIC;
