-- DEC-061: external deposit reliability. Forward-only.
--
-- A provider amount is never accounting evidence. OnSwitch wallet webhooks
-- have carried token units ("amount": 1.010247 with "decimals": 6) although
-- webhook.md documents base units, and a plain integer cannot say which it
-- is. The adapter therefore sends every incoming transfer as a recovery hint
-- (network, transaction, recipient) and this migration queues that
-- transaction for chain inspection, which records each transfer with the
-- chain's own amount. A hint never credits: chain evidence alone binds a
-- deposit, and every credit still needs finality, compliance clearance and
-- the ledger's once-only credit key.

ALTER TABLE payments.deposit_recovery_hints DROP CONSTRAINT deposit_recovery_hints_source_check;
ALTER TABLE payments.deposit_recovery_hints ADD CONSTRAINT deposit_recovery_hints_source_check
    CHECK (source IN ('PROVIDER_HISTORY','INTERNAL_TRANSFER','PAYMENT_ORDER','PROVIDER_WEBHOOK','CHAIN_DISCOVERY',
        'OPERATOR'));

-- Queues one inspection of a transaction for transfers to one address.
-- Deduplication is per transfer: payments.deposits keeps one row per
-- (network, transaction, transfer index), and an inspection records every
-- transfer the chain shows to the address, matching those already known. A
-- deposit already indexed for one transfer of a transaction therefore never
-- stops the inspection that finds its other transfers (DEC-061). Returns
-- QUEUED (new), KNOWN (an inspection is pending or already covered the
-- transaction), REQUEUED (a resolved inspection is repeated) or INVALID.
-- A resolved inspection is repeated on new evidence only: an operator's
-- request, or a webhook or chain scan after an earlier inspection gave up
-- without finding the transaction.
CREATE OR REPLACE FUNCTION deposits.request_chain_recovery(p_network uuid, p_tx_hash text, p_recipient text,
    p_source text, p_withdrawal uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_family text;
    v_tx text;
    v_recipient text;
    v_hint payments.deposit_recovery_hints%ROWTYPE;
BEGIN
    IF p_source IS NULL OR p_source NOT IN ('PROVIDER_HISTORY','INTERNAL_TRANSFER','PAYMENT_ORDER','PROVIDER_WEBHOOK',
                                            'CHAIN_DISCOVERY','OPERATOR') THEN
        RAISE EXCEPTION 'invalid recovery source' USING ERRCODE = 'DP001';
    END IF;
    SELECT n.chain_family INTO v_family FROM wallets.networks n WHERE n.id = p_network;
    v_tx := deposits.canonical_tx_hash(v_family, p_tx_hash);
    v_recipient := wallets.canonical_address(v_family, p_recipient);
    IF v_family IS NULL OR v_tx IS NULL OR v_recipient IS NULL THEN
        RETURN 'INVALID';
    END IF;
    INSERT INTO payments.deposit_recovery_hints(network_id, tx_hash, recipient_address, source, withdrawal_id)
    VALUES (p_network, v_tx, v_recipient, p_source, p_withdrawal)
    ON CONFLICT (network_id, tx_hash, recipient_address) DO NOTHING;
    IF FOUND THEN
        RETURN 'QUEUED';
    END IF;
    SELECT h.* INTO v_hint FROM payments.deposit_recovery_hints h
    WHERE h.network_id = p_network AND h.tx_hash = v_tx AND h.recipient_address = v_recipient
    FOR UPDATE;
    IF v_hint.resolved_at IS NULL THEN
        RETURN 'KNOWN';
    END IF;
    IF p_source = 'OPERATOR'
       OR (p_source IN ('PROVIDER_WEBHOOK','CHAIN_DISCOVERY') AND v_hint.outcome = 'NOT_FOUND') THEN
        UPDATE payments.deposit_recovery_hints h SET outcome = NULL, resolved_at = NULL, attempts = 0,
            next_attempt_at = clock_timestamp()
        WHERE h.id = v_hint.id;
        RETURN 'REQUEUED';
    END IF;
    RETURN 'KNOWN';
END;
$$;

CREATE OR REPLACE FUNCTION deposits.record_provider_observation(p_webhook uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_event record;
    v_transfer jsonb;
    v_label text;
    v_network uuid;
    v_family text;
    v_decimals integer;
    v_external text;
    v_amount numeric;
    v_memo text;
    v_result record;
    v_recovery jsonb;
BEGIN
    SELECT w.id, w.provider_id, w.event_type, w.event_data, w.payload_hash, w.received_at, w.signature_verified
    INTO v_event FROM integrations.webhook_events w WHERE w.id = p_webhook;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown webhook' USING ERRCODE = 'DP001';
    END IF;
    IF NOT v_event.signature_verified OR v_event.event_type <> 'WALLET_RECEIVE' THEN
        RAISE EXCEPTION 'not a verified incoming wallet transfer' USING ERRCODE = 'DP001';
    END IF;
    IF EXISTS (SELECT FROM payments.deposit_observations o WHERE o.webhook_event_id = p_webhook) THEN
        RETURN 'DEPOSIT_ALREADY_RECORDED';
    END IF;
    -- DEC-061: an incoming transfer the adapter reported as a recovery hint.
    -- The chain supplies it: the transaction is queued for chain inspection,
    -- which records every transfer it finds through the same pipeline.
    v_recovery := v_event.event_data->'recovery';
    IF coalesce(jsonb_typeof(v_event.event_data->'transfer'), 'null') <> 'object'
       AND jsonb_typeof(v_recovery) = 'object' THEN
        v_label := CASE WHEN (v_recovery->>'network') ~ '^[a-z0-9][a-z0-9_-]{0,31}$' THEN v_recovery->>'network' END;
        SELECT pn.network_id INTO v_network
        FROM integrations.provider_networks pn
        WHERE pn.provider_id = v_event.provider_id AND pn.provider_network_code = v_label AND pn.retired_at IS NULL;
        IF v_network IS NULL THEN
            RETURN 'DEPOSIT_RECOVERY_UNMAPPED';
        END IF;
        RETURN 'DEPOSIT_RECOVERY_' || deposits.request_chain_recovery(v_network, v_recovery->>'tx_hash',
            v_recovery->>'recipient', 'PROVIDER_WEBHOOK', NULL);
    END IF;
    v_transfer := v_event.event_data->'transfer';
    IF jsonb_typeof(v_transfer) = 'object' THEN
        v_label := CASE WHEN (v_transfer->>'network') ~ '^[a-z0-9][a-z0-9_-]{0,31}$' THEN v_transfer->>'network' END;
        SELECT pn.network_id, n.chain_family INTO v_network, v_family
        FROM integrations.provider_networks pn JOIN wallets.networks n ON n.id = pn.network_id
        WHERE pn.provider_id = v_event.provider_id AND pn.provider_network_code = v_label AND pn.retired_at IS NULL;
        v_amount := CASE WHEN jsonb_typeof(v_transfer->'amount') = 'string'
                          AND (v_transfer->>'amount') ~ '^[1-9][0-9]{0,77}$' THEN (v_transfer->>'amount')::numeric END;
        v_decimals := CASE WHEN jsonb_typeof(v_transfer->'decimals') = 'number'
                            AND (v_transfer->>'decimals') ~ '^[0-9]{1,2}$' THEN (v_transfer->>'decimals')::integer END;
        -- PostgreSQL regular expressions allow at most 255 repetitions.
        v_external := CASE WHEN (v_transfer->>'external_wallet') ~ '^[!-~]+$'
                                AND length(v_transfer->>'external_wallet') <= 512
                           THEN v_transfer->>'external_wallet' END;
        v_memo := CASE WHEN jsonb_typeof(v_transfer->'memo') = 'string' AND deposits.printable(v_transfer->>'memo', 128)
                       THEN v_transfer->>'memo' END;
    END IF;
    SELECT * INTO v_result FROM deposits.observe_transfer('PROVIDER_WEBHOOK', v_event.provider_id, v_event.id,
        coalesce(v_label, CASE WHEN (v_transfer->>'network') ~ '^[!-~]{1,64}$' THEN v_transfer->>'network' END),
        v_network,
        deposits.canonical_tx_hash(v_family, v_transfer->>'tx_hash'), NULL,
        wallets.canonical_address(v_family, v_transfer->>'token'),
        wallets.canonical_address(v_family, v_transfer->>'recipient'), v_memo, v_amount, v_decimals, v_external,
        NULL, NULL, NULL, 'webhook:' || v_event.id::text, decode(v_event.payload_hash, 'hex'), v_event.received_at);
    RETURN CASE v_result.disposition WHEN 'NEW_DEPOSIT' THEN 'DEPOSIT_RECORDED' WHEN 'MATCHED_DEPOSIT' THEN 'DEPOSIT_MATCHED'
                                     WHEN 'INVALID' THEN 'DEPOSIT_INVALID' ELSE 'DEPOSIT_HELD' END;
END;
$$;

CREATE OR REPLACE FUNCTION integrations.process_provider_webhook(p_job uuid, p_lease uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_job integrations.jobs%ROWTYPE;
    v_event integrations.webhook_events%ROWTYPE;
    v_candidates uuid[];
    v_operation uuid;
    v_outcome text;
BEGIN
    SELECT j.* INTO v_job FROM integrations.jobs j
    WHERE j.id = p_job AND j.job_type = 'PROVIDER_WEBHOOK' AND j.status = 'RUNNING' AND j.lease_token = p_lease
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'LEASE_LOST';
    END IF;
    SELECT w.* INTO STRICT v_event FROM integrations.webhook_events w
    WHERE w.id = (v_job.payload->>'subject')::uuid FOR UPDATE;
    IF v_event.processing_status <> 'PENDING' THEN
        v_outcome := 'ALREADY_PROCESSED';
    ELSIF v_event.event_type = 'PAYMENT_STATUS' THEN
        SELECT array_agg(o.id) INTO v_candidates FROM integrations.provider_operations o
        WHERE o.provider_id = v_event.provider_id AND o.provider_account_scope = v_event.provider_account_scope
          AND (o.provider_request_reference = v_event.operation_reference
               OR o.external_reference = v_event.operation_reference);
        IF coalesce(cardinality(v_candidates), 0) = 0 THEN
            v_outcome := 'UNMATCHED';
        ELSIF cardinality(v_candidates) > 1 THEN
            v_outcome := 'AMBIGUOUS';
        ELSE
            v_operation := v_candidates[1];
            v_outcome := integrations.observe_provider_operation(v_operation, v_event.observation,
                v_event.observed_status, NULL, decode(v_event.payload_hash, 'hex'), 'WEBHOOK');
        END IF;
    ELSIF v_event.event_type = 'WALLET_RECEIVE' AND (jsonb_typeof(v_event.event_data->'transfer') = 'object'
                                                    OR jsonb_typeof(v_event.event_data->'recovery') = 'object') THEN
        v_outcome := deposits.record_provider_observation(v_event.id);
    ELSIF v_event.event_type = 'WALLET_RECEIVE' THEN
        v_outcome := 'DEPOSIT_TRANSFER_MISSING';
    ELSIF v_event.event_type = 'WALLET_SEND' THEN
        v_outcome := 'NO_AUTOMATED_HANDLER';
    ELSE
        v_outcome := 'UNRECOGNIZED_EVENT';
    END IF;

    IF v_outcome = 'DEFERRED' AND v_job.attempts < v_job.max_attempts THEN
        UPDATE integrations.jobs j SET status = 'PENDING', lease_token = NULL, locked_until = NULL,
            available_at = clock_timestamp() + interval '60 seconds', last_error = 'DEFERRED'
        WHERE j.id = p_job;
        RETURN 'DEFERRED';
    END IF;
    IF v_outcome = 'DEFERRED' THEN
        v_outcome := 'DEFERRAL_EXHAUSTED';
    END IF;
    IF v_outcome <> 'ALREADY_PROCESSED' THEN
        -- The deposit pipeline keeps its own review queue for held observations.
        UPDATE integrations.webhook_events w SET
            processing_status = CASE WHEN v_outcome IN ('APPLIED','UNCHANGED','REVIEW','DEPOSIT_RECORDED',
                'DEPOSIT_MATCHED','DEPOSIT_HELD','DEPOSIT_ALREADY_RECORDED','DEPOSIT_RECOVERY_QUEUED',
                'DEPOSIT_RECOVERY_KNOWN','DEPOSIT_RECOVERY_REQUEUED') THEN 'PROCESSED' ELSE 'UNDER_REVIEW' END,
            processed_at = CASE WHEN v_outcome IN ('APPLIED','UNCHANGED','REVIEW','DEPOSIT_RECORDED',
                'DEPOSIT_MATCHED','DEPOSIT_HELD','DEPOSIT_ALREADY_RECORDED','DEPOSIT_RECOVERY_QUEUED',
                'DEPOSIT_RECOVERY_KNOWN','DEPOSIT_RECOVERY_REQUEUED') THEN clock_timestamp() END,
            provider_operation_id = v_operation, processing_outcome = v_outcome
        WHERE w.id = v_event.id;
    END IF;
    UPDATE integrations.jobs j SET status = 'SUCCEEDED', lease_token = NULL, locked_until = NULL, last_error = NULL
    WHERE j.id = p_job;
    RETURN v_outcome;
END;
$$;

---------------------------------------------------------------------------
-- DEC-061: one asset's history for the asset details page. The deployed
-- nine-argument page stays unchanged for running releases; this overload adds
-- an exact asset-symbol filter applied before the page limit.
---------------------------------------------------------------------------
CREATE FUNCTION withdrawals.customer_activity_page(p_customer uuid, p_before timestamptz, p_before_id uuid,
    p_limit integer, p_kinds text[], p_statuses text[], p_from date, p_to date, p_search text, p_asset text)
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
       OR (v_search IS NOT NULL AND (length(v_search) > 64 OR v_search ~ '[[:cntrl:]]'))
       OR (p_asset IS NOT NULL AND p_asset !~ '^[A-Z0-9]{2,12}$') THEN
        RAISE EXCEPTION 'invalid page request' USING ERRCODE = 'WD001';
    END IF;
    RETURN QUERY
    SELECT x.* FROM withdrawals.activity_rows(p_customer) x
    WHERE (p_before IS NULL OR (x.occurred_at, x.activity_id) < (p_before, p_before_id))
      AND (p_kinds IS NULL OR x.kind = ANY (p_kinds))
      AND (p_statuses IS NULL OR x.status = ANY (p_statuses))
      AND (p_asset IS NULL OR x.asset = p_asset)
      AND (p_from IS NULL OR x.occurred_at >= p_from::timestamp AT TIME ZONE 'UTC')
      AND (p_to IS NULL OR x.occurred_at < (p_to + 1)::timestamp AT TIME ZONE 'UTC')
      AND (v_search IS NULL OR left(upper(x.reference), length(v_search)) = upper(v_search)
           OR strpos(lower(x.counterparty), lower(v_search)) > 0
           OR strpos(lower(x.counterparty_name), lower(v_search)) > 0)
    ORDER BY x.occurred_at DESC, x.activity_id DESC
    LIMIT p_limit;
END;
$$;

REVOKE ALL ON FUNCTION withdrawals.customer_activity_page(uuid, timestamptz, uuid, integer, text[], text[], date, date, text,
    text) FROM PUBLIC;

---------------------------------------------------------------------------
-- DEC-061: independent chain discovery (deypay_deposit_observer)
---------------------------------------------------------------------------
-- Deposits are found from the chain itself, without the provider: every
-- transaction that moves tokens to a DEYPAY address becomes a recovery hint,
-- and the existing inspection records each transfer with the chain's own
-- amount. Nothing here credits.
--
-- One durable cursor per scanned address:
--   * Polygon (EVM): the address itself; `checkpoint` is the last block fully
--     scanned with eth_getLogs (ERC-20 Transfer to the address, from the
--     network's deposit-enabled token contracts), finalized blocks only.
--   * Solana: each token account owned by a DEYPAY address (found with
--     getTokenAccountsByOwner for the network's deposit-enabled mints);
--     `checkpoint` is the newest finalized signature fully scanned. A pass
--     pages backwards with getSignaturesForAddress (`pass_before`) from the
--     newest signature (`pass_head`) down to the checkpoint, which advances
--     only when the pass completes.
-- A page's hints and the cursor move in one transaction, and only from the
-- position the cursor expects, so a crash or a duplicate worker can never
-- skip a range.
CREATE TABLE payments.deposit_discovery_owners (
    network_id uuid NOT NULL REFERENCES wallets.networks,
    owner_address text NOT NULL CHECK (owner_address ~ '^[1-9A-HJ-NP-Za-km-z]{32,44}$'),
    refreshed_at timestamptz,
    failures integer NOT NULL DEFAULT 0 CHECK (failures >= 0),
    next_attempt_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (network_id, owner_address)
);

CREATE TABLE payments.deposit_discovery_cursors (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    network_id uuid NOT NULL REFERENCES wallets.networks,
    scan_address text NOT NULL CHECK (scan_address ~ '^[!-~]{1,128}$'),
    owner_address text NOT NULL CHECK (owner_address ~ '^[!-~]{1,128}$'),
    checkpoint text CHECK (checkpoint ~ '^[0-9]{1,20}$|^[1-9A-HJ-NP-Za-km-z]{64,88}$'),
    pass_head text CHECK (pass_head ~ '^[1-9A-HJ-NP-Za-km-z]{64,88}$'),
    pass_before text CHECK (pass_before ~ '^[1-9A-HJ-NP-Za-km-z]{64,88}$'),
    pages bigint NOT NULL DEFAULT 0 CHECK (pages >= 0),
    hints bigint NOT NULL DEFAULT 0 CHECK (hints >= 0),
    failures integer NOT NULL DEFAULT 0 CHECK (failures >= 0),
    last_error text CHECK (last_error IN ('RATE_LIMITED','UNAVAILABLE','INVALID')),
    next_attempt_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    last_completed_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (network_id, scan_address),
    CHECK ((pass_before IS NULL) OR (pass_head IS NOT NULL))
);
CREATE INDEX deposit_discovery_due ON payments.deposit_discovery_cursors(next_attempt_at, id);
CREATE TRIGGER no_deposit_discovery_cursor_delete BEFORE DELETE OR TRUNCATE ON payments.deposit_discovery_cursors
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- The token contracts (EVM) or mints (Solana) deposits are accepted for.
CREATE FUNCTION deposits.discovery_tokens(p_network uuid) RETURNS text[]
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT coalesce(array_agg(DISTINCT an.token_contract ORDER BY an.token_contract), '{}')
    FROM wallets.asset_networks an
    WHERE an.network_id = p_network AND an.token_contract IS NOT NULL AND an.deposit_enabled
      AND an.status = 'ENABLED' AND an.verification_status = 'VERIFIED';
$$;

-- Registers every DEYPAY address on a deposit-enabled network and returns the
-- Solana owners whose token accounts are due a refresh, with the mints to ask
-- for. Every address gets a cursor of its own: an EVM address because token
-- transfers name it, a Solana owner because creating its token account (a
-- first deposit) names the owner. Later transfers name only the token
-- account, which gets its cursor from the refresh. A refresh is due every
-- p_refresh_seconds (60–86 400) and at once after the owner's own cursor
-- found a transaction (deposits.record_discovery_page).
CREATE FUNCTION deposits.discovery_owners(p_limit integer, p_refresh_seconds integer)
RETURNS TABLE(network_code text, owner_address text, mints text[])
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
BEGIN
    INSERT INTO payments.deposit_discovery_cursors(network_id, scan_address, owner_address)
    SELECT DISTINCT a.network_id, a.address, a.address
    FROM wallets.wallet_addresses a JOIN wallets.networks n ON n.id = a.network_id
    WHERE n.chain_family = 'EVM' AND n.enabled AND n.deposits_enabled AND a.status IN ('ACTIVE','SUSPENDED')
      AND a.address ~ '^0x[0-9a-f]{40}$'
    ON CONFLICT (network_id, scan_address) DO NOTHING;
    INSERT INTO payments.deposit_discovery_owners(network_id, owner_address)
    SELECT DISTINCT a.network_id, a.address
    FROM wallets.wallet_addresses a JOIN wallets.networks n ON n.id = a.network_id
    WHERE n.chain_family = 'SOLANA' AND n.enabled AND n.deposits_enabled AND a.status IN ('ACTIVE','SUSPENDED')
      AND a.address ~ '^[1-9A-HJ-NP-Za-km-z]{32,44}$'
    ON CONFLICT (network_id, owner_address) DO NOTHING;
    INSERT INTO payments.deposit_discovery_cursors(network_id, scan_address, owner_address)
    SELECT o.network_id, o.owner_address, o.owner_address FROM payments.deposit_discovery_owners o
    ON CONFLICT (network_id, scan_address) DO NOTHING;
    RETURN QUERY
    SELECT n.code, o.owner_address, deposits.discovery_tokens(n.id)
    FROM payments.deposit_discovery_owners o JOIN wallets.networks n ON n.id = o.network_id
    WHERE o.next_attempt_at <= clock_timestamp()
      AND (o.refreshed_at IS NULL OR o.refreshed_at < clock_timestamp() - make_interval(secs => greatest(60,
          least(coalesce(p_refresh_seconds, 900), 86400))))
      AND cardinality(deposits.discovery_tokens(n.id)) > 0
    ORDER BY o.refreshed_at NULLS FIRST, o.owner_address
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 50);
END;
$$;

-- The token accounts a Solana owner holds for the deposit mints: each gets a
-- cursor. Accounts are only ever added.
CREATE FUNCTION deposits.record_discovery_accounts(p_network_code text, p_owner text, p_accounts text[])
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_network uuid;
    v_added integer;
BEGIN
    SELECT n.id INTO v_network FROM wallets.networks n WHERE n.code = p_network_code AND n.chain_family = 'SOLANA';
    IF v_network IS NULL OR p_accounts IS NULL OR cardinality(p_accounts) > 100
       OR EXISTS (SELECT 1 FROM unnest(p_accounts) x WHERE x IS NULL OR x !~ '^[1-9A-HJ-NP-Za-km-z]{32,44}$')
       OR NOT EXISTS (SELECT 1 FROM payments.deposit_discovery_owners o
                      WHERE o.network_id = v_network AND o.owner_address = p_owner) THEN
        RAISE EXCEPTION 'invalid discovery accounts' USING ERRCODE = 'DP001';
    END IF;
    INSERT INTO payments.deposit_discovery_cursors(network_id, scan_address, owner_address)
    SELECT DISTINCT v_network, x, p_owner FROM unnest(p_accounts) x
    ON CONFLICT (network_id, scan_address) DO NOTHING;
    GET DIAGNOSTICS v_added = ROW_COUNT;
    UPDATE payments.deposit_discovery_owners o SET refreshed_at = clock_timestamp(), failures = 0,
        next_attempt_at = clock_timestamp()
    WHERE o.network_id = v_network AND o.owner_address = p_owner;
    RETURN v_added;
END;
$$;

-- A failed token-account lookup: back off 1, 2, 4 … 60 minutes.
CREATE FUNCTION deposits.record_discovery_owner_failure(p_network_code text, p_owner text) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    UPDATE payments.deposit_discovery_owners o SET failures = o.failures + 1,
        next_attempt_at = clock_timestamp() + make_interval(mins => least(60, 1 << least(o.failures, 6)))
    FROM wallets.networks n
    WHERE n.id = o.network_id AND n.code = p_network_code AND o.owner_address = p_owner;
$$;

-- Cursors due a page: a pass in progress first, then the longest waiting.
CREATE FUNCTION deposits.discovery_work(p_limit integer)
RETURNS TABLE(cursor_id uuid, network_code text, chain_family text, scan_address text, owner_address text,
    tokens text[], checkpoint text, pass_head text, pass_before text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT c.id, n.code, n.chain_family, c.scan_address, c.owner_address, deposits.discovery_tokens(n.id),
           c.checkpoint, c.pass_head, c.pass_before
    FROM payments.deposit_discovery_cursors c JOIN wallets.networks n ON n.id = c.network_id
    WHERE c.next_attempt_at <= clock_timestamp() AND n.enabled AND n.deposits_enabled
    ORDER BY c.pass_before IS NULL, c.next_attempt_at, c.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 50);
$$;

-- Records one page and moves the cursor in the same transaction, only from
-- the position it expects (STALE otherwise: nothing changes). Each
-- transaction becomes a CHAIN_DISCOVERY recovery hint for the owner. A
-- completed pass waits p_interval_seconds; a pass in progress continues at
-- once.
CREATE FUNCTION deposits.record_discovery_page(p_cursor uuid, p_expected_checkpoint text, p_expected_before text,
    p_transactions text[], p_checkpoint text, p_pass_head text, p_pass_before text, p_complete boolean,
    p_interval_seconds integer)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v payments.deposit_discovery_cursors%ROWTYPE;
    v_tx text;
    v_new integer := 0;
BEGIN
    IF p_cursor IS NULL OR p_complete IS NULL OR p_transactions IS NULL OR cardinality(p_transactions) > 1000
       OR (p_complete AND p_pass_before IS NOT NULL) THEN
        RAISE EXCEPTION 'invalid discovery page' USING ERRCODE = 'DP001';
    END IF;
    SELECT * INTO v FROM payments.deposit_discovery_cursors c WHERE c.id = p_cursor FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown discovery cursor' USING ERRCODE = 'DP002';
    END IF;
    IF v.checkpoint IS DISTINCT FROM p_expected_checkpoint OR v.pass_before IS DISTINCT FROM p_expected_before THEN
        RETURN 'STALE';
    END IF;
    FOREACH v_tx IN ARRAY p_transactions LOOP
        IF deposits.request_chain_recovery(v.network_id, v_tx, v.owner_address, 'CHAIN_DISCOVERY', NULL)
           IN ('QUEUED','REQUEUED') THEN
            v_new := v_new + 1;
        END IF;
    END LOOP;
    UPDATE payments.deposit_discovery_cursors c SET
        checkpoint = p_checkpoint,
        pass_head = CASE WHEN p_complete THEN NULL ELSE p_pass_head END,
        pass_before = CASE WHEN p_complete THEN NULL ELSE p_pass_before END,
        pages = c.pages + 1, hints = c.hints + v_new, failures = 0, last_error = NULL,
        last_completed_at = CASE WHEN p_complete THEN clock_timestamp() ELSE c.last_completed_at END,
        next_attempt_at = CASE WHEN p_complete
            THEN clock_timestamp() + make_interval(secs => greatest(15, least(coalesce(p_interval_seconds, 60), 3600)))
            ELSE clock_timestamp() END
    WHERE c.id = p_cursor;
    -- A new transaction on a Solana owner's own cursor may have created a
    -- token account: list the owner's accounts again on the next pass.
    IF v_new > 0 AND v.scan_address = v.owner_address THEN
        UPDATE payments.deposit_discovery_owners o SET refreshed_at = NULL
        WHERE o.network_id = v.network_id AND o.owner_address = v.owner_address;
    END IF;
    RETURN CASE WHEN p_complete THEN 'COMPLETE' ELSE 'CONTINUE' END;
END;
$$;

-- A page the node could not serve: back off (1, 2, 4 … 60 minutes) without
-- moving the cursor. RATE_LIMITED, UNAVAILABLE or INVALID.
CREATE FUNCTION deposits.record_discovery_failure(p_cursor uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF p_reason IS NULL OR p_reason NOT IN ('RATE_LIMITED','UNAVAILABLE','INVALID') THEN
        RAISE EXCEPTION 'invalid discovery failure' USING ERRCODE = 'DP001';
    END IF;
    UPDATE payments.deposit_discovery_cursors c SET failures = c.failures + 1, last_error = p_reason,
        next_attempt_at = clock_timestamp() + make_interval(mins => least(60, 1 << least(c.failures, 6)))
    WHERE c.id = p_cursor;
END;
$$;

REVOKE ALL ON FUNCTION deposits.discovery_tokens(uuid), deposits.discovery_owners(integer,integer),
    deposits.record_discovery_accounts(text,text,text[]), deposits.record_discovery_owner_failure(text,text),
    deposits.discovery_work(integer),
    deposits.record_discovery_page(uuid,text,text,text[],text,text,text,boolean,integer),
    deposits.record_discovery_failure(uuid,text) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- Provider history entitlement (DEC-061)
-- ---------------------------------------------------------------------------
-- OnSwitch answers wallet-history reads on its Free plan with HTTP 400 "API
-- access is unavailable on the Free plan". The restriction belongs to the
-- account, not to one wallet, so one refusal pauses every wallet's history
-- scan; a single probe every six hours checks whether the plan changed, and a
-- page recorded for any wallet lifts the pause. Webhooks and independent chain
-- discovery keep finding deposits meanwhile.
CREATE TABLE payments.deposit_history_entitlement (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    restricted_since timestamptz NOT NULL,
    last_checked_at timestamptz NOT NULL,
    next_check_at timestamptz NOT NULL,
    checks integer NOT NULL DEFAULT 1 CHECK (checks >= 1)
);

CREATE FUNCTION deposits.record_history_restricted(p_provider_wallet uuid, p_page integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_new boolean;
BEGIN
    IF p_provider_wallet IS NULL OR p_page IS NULL OR p_page < 1 THEN
        RAISE EXCEPTION 'invalid history restriction' USING ERRCODE = 'DP001';
    END IF;
    INSERT INTO payments.deposit_history_entitlement AS e(restricted_since, last_checked_at, next_check_at)
    VALUES (clock_timestamp(), clock_timestamp(), clock_timestamp() + interval '6 hours')
    ON CONFLICT (singleton) DO UPDATE SET last_checked_at = clock_timestamp(),
        next_check_at = clock_timestamp() + interval '6 hours', checks = e.checks + 1
    RETURNING (xmax = 0) INTO v_new;
    IF v_new THEN
        INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
        VALUES ('SYSTEM', NULL, 'DEPOSIT_HISTORY_RESTRICTED', 'custody.provider_wallet', p_provider_wallet,
            'PROVIDER_SUBSCRIPTION', jsonb_build_object('page', p_page));
    END IF;
END;
$$;

-- A history page recorded for any wallet proves the reads work again.
CREATE FUNCTION deposits.lift_history_restriction() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    DELETE FROM payments.deposit_history_entitlement;
    IF FOUND THEN
        INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
        VALUES ('SYSTEM', NULL, 'DEPOSIT_HISTORY_RESTORED', 'custody.provider_wallet', NEW.provider_wallet_id,
            'PROVIDER_SUBSCRIPTION', '{}'::jsonb);
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER deposit_history_restored AFTER UPDATE OF last_page_at ON payments.deposit_history_cursors
    FOR EACH ROW WHEN (NEW.last_page_at IS DISTINCT FROM OLD.last_page_at)
    EXECUTE FUNCTION deposits.lift_history_restriction();

-- The history targets: as before, except that while the account is
-- restricted nothing is due until the next check, which reads one page.
CREATE OR REPLACE FUNCTION deposits.history_targets(p_limit integer, p_interval_seconds integer)
RETURNS TABLE(provider_wallet_id uuid, external_wallet_id text, page integer)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT pw.id, pw.external_wallet_id, coalesce(c.next_page, 1)
    FROM custody.provider_wallets pw
    LEFT JOIN payments.deposit_history_cursors c ON c.provider_wallet_id = pw.id
    WHERE pw.status = 'CREATED' AND pw.environment = integrations.environment_status()
      AND pw.external_wallet_id IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM payments.deposit_history_entitlement e WHERE e.next_check_at > clock_timestamp())
      AND (c.provider_wallet_id IS NULL
           OR (c.next_attempt_at <= clock_timestamp()
               AND (c.next_page IS NOT NULL OR c.last_head_at IS NULL
                    OR c.last_head_at < clock_timestamp() - make_interval(secs => greatest(60,
                        least(coalesce(p_interval_seconds, 900), 86400))))))
    ORDER BY c.next_page IS NULL, c.last_head_at NULLS FIRST, pw.id
    LIMIT CASE WHEN EXISTS (SELECT 1 FROM payments.deposit_history_entitlement) THEN 1
               ELSE least(greatest(coalesce(p_limit, 1), 1), 50) END;
$$;

-- The operator recheck (admin.recheck_deposit_history) goes through this
-- routine so the administrative owner never writes a payments table.
CREATE FUNCTION deposits.request_history_recheck() RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    UPDATE payments.deposit_history_entitlement e SET next_check_at = clock_timestamp()
    WHERE e.next_check_at > clock_timestamp();
    RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION deposits.record_history_restricted(uuid,integer), deposits.lift_history_restriction(),
    deposits.request_history_recheck()
    FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- Operator-requested recovery (DEC-061)
-- ---------------------------------------------------------------------------
-- An administrator holding PROVIDER_OPERATIONS_RECOVER, confirmed with their
-- authenticator, can ask the chain observer to inspect one transaction for
-- transfers to one DEYPAY deposit address (a customer's transaction hash
-- from a support case, for example). It only queues an inspection: the
-- observer records each transfer with the chain's own amount, matching any
-- already recorded, and crediting keeps every finality, screening and
-- once-only rule. The request and its reason are audited.
CREATE FUNCTION admin.request_deposit_recovery(p_network text, p_tx_hash text, p_recipient text, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('PROVIDER_OPERATIONS_RECOVER');
    v_network uuid;
    v_family text;
    v_recipient text;
    v_outcome text;
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    SELECT n.id, n.chain_family INTO v_network, v_family FROM wallets.networks n WHERE n.code = p_network;
    PERFORM admin.require(v_network IS NOT NULL, 'AD404', 'unknown network');
    v_recipient := CASE WHEN v_family = 'EVM' THEN lower(btrim(p_recipient)) ELSE btrim(p_recipient) END;
    PERFORM admin.require(EXISTS (SELECT 1 FROM wallets.wallet_addresses a
                                  WHERE a.network_id = v_network AND a.address = v_recipient),
        'AD404', 'not a DEYPAY deposit address on this network');
    v_outcome := deposits.request_chain_recovery(v_network, btrim(p_tx_hash), v_recipient, 'OPERATOR', NULL);
    PERFORM admin.require(v_outcome <> 'INVALID', 'AD422', 'not a transaction hash on this network');
    PERFORM admin.audit(v_actor, 'DEPOSIT_RECOVERY_REQUESTED', 'wallets.network', v_network, btrim(p_reason),
        jsonb_build_object('tx_hash', btrim(p_tx_hash), 'outcome', v_outcome));
    RETURN jsonb_build_object('outcome', v_outcome, 'network', p_network);
END;
$$;

-- After a provider plan change: check wallet-history access now instead of
-- at the next six-hourly check.
CREATE FUNCTION admin.recheck_deposit_history(p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('PROVIDER_OPERATIONS_RECOVER');
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    PERFORM admin.require(deposits.request_history_recheck(), 'AD409', 'wallet history is not paused');
    PERFORM admin.audit(v_actor, 'DEPOSIT_HISTORY_RECHECK_REQUESTED', 'payments.deposit_history_entitlement', NULL,
        btrim(p_reason), '{}'::jsonb);
    RETURN jsonb_build_object('status', 'SCHEDULED');
END;
$$;

REVOKE ALL ON FUNCTION admin.request_deposit_recovery(text,text,text,text), admin.recheck_deposit_history(text)
    FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- Real-time wallet sync (DEC-061)
-- ---------------------------------------------------------------------------
-- Signals "this customer's committed state changed" on the
-- deypay_customer_sync channel: a transaction (deposit, withdrawal, transfer,
-- payment, conversion) or an in-app notification was recorded or changed, or
-- an internal transfer reached its recipient. PostgreSQL delivers a
-- notification only when the writing transaction commits, and once per
-- distinct payload per transaction, so a balance is never shown before the
-- ledger posting that changes it is durable. The payload is the customer's id
-- only; the API sends that customer an empty "change" event and the app
-- re-reads everything through its authenticated endpoints.
CREATE FUNCTION withdrawals.signal_customer_change() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_TABLE_NAME = 'internal_transfers' THEN
        PERFORM pg_catalog.pg_notify('deypay_customer_sync', NEW.sender_user_id::text);
        PERFORM pg_catalog.pg_notify('deypay_customer_sync', NEW.recipient_user_id::text);
    ELSE
        PERFORM pg_catalog.pg_notify('deypay_customer_sync', NEW.user_id::text);
    END IF;
    RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.signal_customer_change() FROM PUBLIC;
CREATE TRIGGER customer_sync AFTER INSERT OR UPDATE ON payments.transactions
    FOR EACH ROW EXECUTE FUNCTION withdrawals.signal_customer_change();
CREATE TRIGGER customer_sync AFTER INSERT OR UPDATE ON payments.internal_transfers
    FOR EACH ROW EXECUTE FUNCTION withdrawals.signal_customer_change();
CREATE TRIGGER customer_sync AFTER INSERT OR UPDATE ON notifications.notifications
    FOR EACH ROW EXECUTE FUNCTION withdrawals.signal_customer_change();

-- One deposit, one announcement. A deposit is credited once and publishes one
-- DEPOSIT_CREDITED event in the credit's transaction, and notifications are
-- unique per event. This guard also keeps a second announcement of the same
-- deposit (a republished or replayed event) from reaching the customer or
-- their inbox twice: the insert is skipped, so no email is queued either.
CREATE FUNCTION withdrawals.one_notice_per_deposit() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF NEW.kind IN ('DEPOSIT_CREDITED','PAYMENT_RECEIVED') AND NEW.link LIKE '/app/deposits/%' THEN
        PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('deypay_deposit_notice:' || NEW.link));
        IF EXISTS (SELECT 1 FROM notifications.notifications n
                   WHERE n.user_id = NEW.user_id AND n.link = NEW.link
                     AND n.kind IN ('DEPOSIT_CREDITED','PAYMENT_RECEIVED')) THEN
            RETURN NULL;
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.one_notice_per_deposit() FROM PUBLIC;
CREATE TRIGGER one_notice_per_deposit BEFORE INSERT ON notifications.notifications
    FOR EACH ROW EXECUTE FUNCTION withdrawals.one_notice_per_deposit();
