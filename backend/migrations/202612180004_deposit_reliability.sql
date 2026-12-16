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

-- Registers every DEYPAY address on a deposit-enabled network (EVM addresses
-- get their cursor directly) and returns the Solana owners whose token
-- accounts are due a refresh (hourly by default), with the mints to ask for.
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
    RETURN QUERY
    SELECT n.code, o.owner_address, deposits.discovery_tokens(n.id)
    FROM payments.deposit_discovery_owners o JOIN wallets.networks n ON n.id = o.network_id
    WHERE o.next_attempt_at <= clock_timestamp()
      AND (o.refreshed_at IS NULL OR o.refreshed_at < clock_timestamp() - make_interval(secs => greatest(300,
          least(coalesce(p_refresh_seconds, 3600), 86400))))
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

REVOKE ALL ON FUNCTION deposits.record_history_restricted(uuid,integer), deposits.lift_history_restriction()
    FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- Operational alerts (DEC-061): the DEC-060 sources plus deposit recovery.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION admin.alert_sources()
RETURNS TABLE(dedup_key text, kind text, category text, priority text, permission text, condition boolean,
    exclude_user uuid, title text, body text, action text, button text, reference text, link text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    -- Identity verification needing a person.
    SELECT 'KYC_REVIEW:' || i.id, 'KYC_REVIEW_REQUIRED', 'KYC', 'ACTION', 'KYC_REVIEW_DECIDE', false, NULL::uuid,
        'New KYC review required',
        'A customer''s identity verification needs a manual review ('
            || lower(replace(coalesce(i.review_reason, 'review'), '_', ' ')) || ').',
        'Review the verification request.', 'Review KYC', upper(left(i.id::text, 8)), '/admin/kyc'
    FROM compliance.identity_verifications i WHERE i.status = 'MANUAL_REVIEW'
    UNION ALL
    SELECT 'KYC_MANUAL:' || k.id, 'KYC_REVIEW_REQUIRED', 'KYC', 'ACTION', 'KYC_REVIEW_DECIDE', false, NULL,
        'New KYC review required',
        'A customer has submitted identity documents for manual review.',
        'Review the verification request.', 'Review KYC', upper(left(k.id::text, 8)), '/admin/kyc'
    FROM compliance.kyc_cases k WHERE k.manual_policy_id IS NOT NULL AND k.status IN ('SUBMITTED','MANUAL_REVIEW')
    UNION ALL
    SELECT 'KYC_FAILURE:' || i.id, 'KYC_VERIFICATION_FAILED', 'KYC', 'ACTION', 'COMPLIANCE_VIEW', false, NULL,
        'Identity verification failed',
        'A customer''s identity verification ended in an error and may need investigation.',
        'Check the verification and the customer''s status.', 'Open identity review', upper(left(i.id::text, 8)),
        '/admin/kyc'
    FROM compliance.identity_verifications i
    WHERE i.status = 'FAILED' AND i.updated_at > clock_timestamp() - interval '24 hours'
    UNION ALL
    -- Customer support.
    SELECT 'SUPPORT_CASE:' || c.id, 'SUPPORT_TICKET_NEW', 'SUPPORT', 'ACTION', 'SUPPORT_CASE_RESPOND', false, NULL,
        CASE WHEN c.priority = 'HIGH' THEN 'New high-priority support ticket' ELSE 'New support ticket' END,
        'Ticket ' || c.reference || ' (' || lower(replace(c.category, '_', ' '))
            || ') is waiting for a first response.',
        'Respond to the customer.', 'Open ticket', c.reference, '/admin/support/' || c.id
    FROM support.cases c
    WHERE c.status = 'OPEN'
      AND NOT EXISTS (SELECT 1 FROM support.messages m WHERE m.case_id = c.id AND m.author_type = 'AGENT')
    UNION ALL
    SELECT 'SUPPORT_REPLY:' || m.id, 'SUPPORT_TICKET_REPLY', 'SUPPORT', 'ACTION', 'SUPPORT_CASE_RESPOND', false, NULL,
        'Customer replied to a support ticket',
        'The customer replied on ticket ' || c.reference || '.',
        'Read the reply and respond.', 'Open ticket', c.reference, '/admin/support/' || c.id
    FROM support.cases c
    JOIN LATERAL (SELECT m.id, m.author_type FROM support.messages m WHERE m.case_id = c.id AND NOT m.internal_only
                  ORDER BY m.created_at DESC, m.id DESC LIMIT 1) m ON m.author_type = 'CUSTOMER'
    WHERE c.status NOT IN ('RESOLVED','CLOSED')
      AND EXISTS (SELECT 1 FROM support.messages a WHERE a.case_id = c.id AND a.author_type = 'AGENT')
    UNION ALL
    -- Payment disputes, refunds and delayed or held transactions.
    SELECT 'PAYMENT_ISSUE:' || r.id, 'PAYMENT_DISPUTE', 'PAYMENTS', 'ACTION', 'DEPOSIT_REVIEW_RESOLVE', false, NULL,
        'Payment issue reported',
        'A customer reported a bank transfer that has not been recognised (ticket ' || c.reference || ').',
        'Investigate the payment with its provider evidence.', 'Investigate payment', c.reference,
        '/admin/support/' || c.id
    FROM payments.payment_issue_reports r JOIN support.cases c ON c.id = r.support_case_id
    WHERE c.status NOT IN ('RESOLVED','CLOSED')
    UNION ALL
    SELECT 'REFUND:' || f.id, 'REFUND_ATTENTION', 'PAYMENTS', 'ACTION', 'DEPOSIT_REVIEW_RESOLVE', false, NULL,
        CASE WHEN f.status IN ('PARTIAL','MISMATCHED') THEN 'Refund needs resolution' ELSE 'Refund overdue' END,
        'Refund for payment ' || t.public_reference || ' is ' || lower(f.status) || '.',
        'Review the refund evidence.', 'Review refund', t.public_reference, '/admin/operations/reviews'
    FROM payments.payment_refunds f
    JOIN payments.payment_orders o ON o.id = f.order_id JOIN payments.transactions t ON t.id = o.transaction_id
    WHERE f.status IN ('OVERDUE','PARTIAL','MISMATCHED')
       OR (f.status NOT IN ('CREDITED','RESOLVED') AND f.due_at < clock_timestamp())
    UNION ALL
    SELECT 'PAYMENT_REVIEW:' || o.id, 'TRANSACTION_UNDER_REVIEW', 'PAYMENTS', 'ACTION', 'DEPOSIT_REVIEW_RESOLVE', false,
        NULL, 'Payment held for review',
        lower(replace(o.operation_type, '_', ' ')) || ' ' || t.public_reference || ' is '
            || lower(replace(o.status, '_', ' ')) || coalesce(' (' || lower(replace(o.status_reason, '_', ' ')) || ')', '')
            || '.',
        'Investigate the payment before it can be resolved.', 'Investigate payment', t.public_reference,
        '/admin/transactions/' || o.transaction_id
    FROM payments.payment_orders o JOIN payments.transactions t ON t.id = o.transaction_id
    WHERE o.status IN ('UNDER_REVIEW','INITIATION_UNKNOWN')
    UNION ALL
    SELECT 'PAYMENT_DELAYED:' || o.id, 'TRANSACTION_DELAYED', 'PAYMENTS', 'ACTION', 'DEPOSIT_REVIEW_RESOLVE', false,
        NULL, 'Payment delayed',
        lower(replace(o.operation_type, '_', ' ')) || ' ' || t.public_reference || ' has been '
            || lower(o.status) || ' for over two hours.',
        'Check the provider status and settlement evidence.', 'Investigate payment', t.public_reference,
        '/admin/transactions/' || o.transaction_id
    FROM payments.payment_orders o JOIN payments.transactions t ON t.id = o.transaction_id
    WHERE o.status IN ('INITIATING','FUNDING','PROCESSING','SETTLING')
      AND o.updated_at < clock_timestamp() - interval '2 hours'
    UNION ALL
    SELECT 'WITHDRAWAL_REVIEW:' || w.id, 'TRANSACTION_UNDER_REVIEW', 'PAYMENTS', 'ACTION', 'WITHDRAWAL_REVIEW_REQUEST',
        false, NULL, 'Withdrawal held for review',
        'Withdrawal ' || t.public_reference || ' is ' || lower(replace(w.status, '_', ' ')) || '.',
        'Resolve the withdrawal with its chain and provider evidence.', 'Review withdrawal', t.public_reference,
        '/admin/operations/reviews'
    FROM payments.withdrawals w JOIN payments.transactions t ON t.id = w.transaction_id
    WHERE w.status IN ('UNDER_REVIEW','PENDING_RECONCILIATION')
    UNION ALL
    SELECT 'WITHDRAWAL_DELAYED:' || w.id, 'TRANSACTION_DELAYED', 'PAYMENTS', 'ACTION', 'WITHDRAWAL_REVIEW_REQUEST',
        false, NULL, 'Withdrawal delayed',
        'Withdrawal ' || t.public_reference || ' has been ' || lower(w.status) || ' for over two hours.',
        'Check the provider and the chain.', 'Open transaction', t.public_reference,
        '/admin/transactions/' || w.transaction_id
    FROM payments.withdrawals w JOIN payments.transactions t ON t.id = w.transaction_id
    WHERE w.status IN ('SUBMITTING','SUBMITTED','CONFIRMING') AND w.updated_at < clock_timestamp() - interval '2 hours'
    UNION ALL
    SELECT 'DEPOSIT_REVIEW:' || d.id, 'TRANSACTION_UNDER_REVIEW', 'PAYMENTS', 'ACTION', 'DEPOSIT_REVIEW_RESOLVE', false,
        NULL, 'Deposit held for review',
        'Deposit ' || t.public_reference || ' is ' || lower(replace(d.status::text, '_', ' ')) || '.',
        'Resolve the deposit review.', 'Review deposit', t.public_reference, '/admin/operations/reviews'
    FROM payments.deposits d JOIN payments.transactions t ON t.id = d.transaction_id
    WHERE d.status IN ('UNDER_REVIEW','REORG_REVIEW')
    UNION ALL
    -- Compliance.
    SELECT 'DEPOSIT_SCREENING:' || d.id, 'SCREENING_DECISION_REQUIRED', 'COMPLIANCE', 'ACTION',
        'DEPOSIT_SCREENING_DECIDE', false, NULL, 'Deposit awaiting screening decision',
        'Deposit ' || t.public_reference || ' is held for a screening decision.',
        'Decide the screening outcome.', 'Review deposit', t.public_reference, '/admin/operations/reviews'
    FROM payments.deposits d JOIN payments.transactions t ON t.id = d.transaction_id
    WHERE d.status = 'SCREENING'
    UNION ALL
    SELECT 'RISK_CASE:' || r.id, 'COMPLIANCE_ALERT', 'COMPLIANCE',
        CASE WHEN r.severity = 'CRITICAL' THEN 'CRITICAL' ELSE 'ACTION' END, 'RISK_CASE_VIEW', false, NULL,
        'Compliance case ' || lower(r.status),
        initcap(lower(r.severity)) || ' ' || lower(replace(r.category, '_', ' ')) || ' case is '
            || lower(r.status) || '.',
        'Investigate the case.', 'Open case', upper(left(r.id::text, 8)), '/admin/risk-cases/' || r.id
    FROM admin.risk_cases r WHERE r.status IN ('OPEN','ESCALATED')
    UNION ALL
    -- Approvals and administrator access. The requester is never told to approve their own request.
    SELECT 'APPROVAL:' || q.id,
        CASE WHEN q.action = 'EMERGENCY_RESTORE' THEN 'RESTORATION_REQUESTED'
             WHEN q.action IN ('ADMIN_PROVISION','ROLE_GRANT','ADMIN_REACTIVATE','ADMIN_RESET') THEN 'ACCESS_APPROVAL_PENDING'
             ELSE 'APPROVAL_PENDING' END,
        CASE WHEN q.action = 'EMERGENCY_RESTORE' THEN 'SECURITY'
             WHEN q.action IN ('ADMIN_PROVISION','ROLE_GRANT','ADMIN_REACTIVATE','ADMIN_RESET') THEN 'ACCESS'
             ELSE 'APPROVALS' END,
        CASE WHEN q.action = 'EMERGENCY_RESTORE' THEN 'CRITICAL' ELSE 'ACTION' END,
        coalesce(admin.approval_permission(q.action), 'ADMIN_ROLE_MANAGE'), false, q.requested_by,
        CASE WHEN q.action = 'EMERGENCY_RESTORE' THEN 'Restoration request awaiting approval'
             ELSE 'Approval required' END,
        'A ' || lower(replace(q.action, '_', ' ')) || ' request is waiting for a second administrator. It expires '
            || admin.alert_time(q.expires_at) || '.',
        'Review the request in the console. Nothing can be approved from email.', 'Review request',
        upper(left(q.id::text, 8)), '/admin/approvals'
    FROM admin.approval_requests q WHERE q.status = 'PENDING' AND q.expires_at > clock_timestamp()
    UNION ALL
    SELECT 'CORRECTION:' || r.id, 'APPROVAL_PENDING', 'APPROVALS', 'ACTION', 'LEDGER_CORRECTION_APPROVE', false, NULL,
        'Ledger correction awaiting approval',
        'A ledger ' || lower(r.correction_type) || ' request is waiting for approval.',
        'Review the correction and its evidence.', 'Review correction', upper(left(r.id::text, 8)),
        '/admin/ledger/corrections'
    FROM ledger.correction_requests r WHERE r.status = 'PENDING'
    UNION ALL
    SELECT 'ACCESS_REVIEW:' || r.id, 'ACCESS_REVIEW_DUE', 'ACCESS', 'ACTION', 'ADMIN_DIRECTORY_VIEW', false, r.subject_id,
        'Administrator access review due',
        'An administrator''s access review was due ' || admin.alert_time(r.due_at) || '.',
        'Retain, modify or revoke the access.', 'Open access reviews', upper(left(r.id::text, 8)), '/admin/access-reviews'
    FROM admin.access_reviews r WHERE r.decided_at IS NULL AND r.due_at < clock_timestamp()
    UNION ALL
    -- Reconciliation and custody.
    SELECT 'RECON_CASE:' || c.id, 'RECONCILIATION_CASE_OPEN', 'RECONCILIATION',
        CASE WHEN c.severity IN ('HIGH','CRITICAL') THEN 'CRITICAL' ELSE 'ACTION' END, 'RECONCILIATION_OPERATE', false,
        NULL, initcap(lower(c.severity)) || ' reconciliation case open',
        'A reconciliation case is ' || lower(c.status) || '.',
        'Investigate and resolve it with evidence.', 'Open reconciliation', upper(left(c.id::text, 8)),
        '/admin/reconciliation'
    FROM operations.reconciliation_cases c WHERE c.status <> 'RESOLVED'
    UNION ALL
    SELECT 'CUSTODY_SHORTFALL:' || a.symbol, 'CUSTODY_DISCREPANCY', 'CUSTODY', 'CRITICAL', 'TREASURY_VIEW', true, NULL,
        'Custody balance discrepancy: ' || a.symbol,
        count(*) || ' customer ' || a.symbol || ' position(s) show less held at the provider than the ledger owes.',
        'Investigate the custody positions before releasing funds.', 'Open treasury', a.symbol, '/admin/treasury'
    FROM payments.custody_shortfalls s JOIN wallets.assets a ON a.id = s.asset_id
    WHERE s.resolved_at IS NULL GROUP BY a.symbol
    UNION ALL
    -- Emergency controls and service disruption.
    SELECT 'SUSPENSION:' || s.id, 'EMERGENCY_SUSPENSION', 'SECURITY', 'CRITICAL', 'EMERGENCY_SUSPEND', true, NULL,
        'Emergency suspension in force: ' || lower(replace(s.scope, '_', ' ')),
        'New ' || lower(replace(s.scope, '_', ' ')) || ' operations have been suspended since '
            || admin.alert_time(s.suspended_at) || '. Restoration needs two administrators.',
        'Follow the incident and request restoration only when safe.', 'Open emergency controls',
        upper(left(s.id::text, 8)), '/admin/emergency'
    FROM admin.financial_suspensions s WHERE s.lifted_at IS NULL
    UNION ALL
    SELECT 'SERVICE_NOTICE:' || n.id, 'SERVICE_DISRUPTION', 'OPERATIONS',
        CASE WHEN n.severity = 'OUTAGE' THEN 'CRITICAL' ELSE 'INFO' END, 'PROVIDER_OPERATIONS_VIEW', true, NULL,
        'Service ' || lower(n.severity) || ': ' || lower(replace(n.scope, '_', ' ')),
        'Customers are seeing the notice "' || left(n.title, 80) || '".',
        'Follow the provider and keep the notice accurate.', 'Open emergency controls', upper(left(n.id::text, 8)),
        '/admin/emergency'
    FROM payments.service_notices n WHERE n.ended_at IS NULL
    UNION ALL
    SELECT 'PROVIDER_FAILURES:' || p.provider_code, 'PROVIDER_OUTAGE', 'OPERATIONS', 'CRITICAL',
        'PROVIDER_OPERATIONS_VIEW', true, NULL, 'Provider failures: ' || p.provider_code,
        count(*) || ' ' || p.provider_code || ' operations failed in the last 15 minutes.',
        'Check the provider and consider a service notice or suspension.', 'Open providers', p.provider_code,
        '/admin/providers'
    FROM integrations.provider_operations o JOIN integrations.providers p ON p.id = o.provider_id
    WHERE o.updated_at > clock_timestamp() - interval '15 minutes' AND o.last_error_code IS NOT NULL
    GROUP BY p.provider_code HAVING count(*) >= 5
    UNION ALL
    SELECT 'WEBHOOK_FAILURES:ALL', 'WEBHOOK_PROCESSING_FAILING', 'OPERATIONS', 'ACTION', 'PROVIDER_OPERATIONS_VIEW',
        true, NULL, 'Provider webhooks failing',
        count(*) || ' provider webhooks failed or were rejected in the last hour.',
        'Check webhook processing.', 'Open providers', NULL, '/admin/providers'
    FROM integrations.webhook_events w
    WHERE w.received_at > clock_timestamp() - interval '1 hour' AND w.processing_status IN ('FAILED','REJECTED')
    HAVING count(*) >= 5
    UNION ALL
    -- Critical system failures: work that stopped moving.
    SELECT 'DEAD_LETTER:ALL', 'BACKGROUND_JOBS_FAILED', 'SYSTEM', 'CRITICAL', 'PROVIDER_OPERATIONS_VIEW', true, NULL,
        'Background jobs failed permanently',
        count(*) || ' background job(s) are dead-lettered and will not run again on their own.',
        'Investigate and requeue them from the console.', 'Open providers & jobs', NULL, '/admin/providers'
    FROM integrations.jobs j WHERE j.status = 'DEAD_LETTER' HAVING count(*) > 0
    UNION ALL
    SELECT 'STATUS_CHECKS_BEHIND:ALL', 'WORKER_STALLED', 'SYSTEM', 'CRITICAL', 'PROVIDER_OPERATIONS_VIEW', true, NULL,
        'Payment status checks are behind',
        count(*) || ' payment(s) are more than 15 minutes past their scheduled status check. The payments worker may be down.',
        'Check the finops worker and its logs.', 'Open providers & jobs', NULL, '/admin/providers'
    FROM payments.payment_orders o
    WHERE o.status IN ('INITIATION_UNKNOWN','AWAITING_PAYMENT','FUNDING','PROCESSING','SETTLING')
      AND o.next_check_at < clock_timestamp() - interval '15 minutes'
    HAVING count(*) > 0
    UNION ALL
    SELECT 'EMAIL_QUEUE_BEHIND:ALL', 'WORKER_STALLED', 'SYSTEM', 'CRITICAL', 'NOTIFICATION_VIEW', true, NULL,
        'Customer emails are not being sent',
        count(*) || ' customer email(s) have waited over 15 minutes. The email worker may be down.',
        'Check the email worker and the email provider.', 'Open email delivery', NULL, '/admin/notifications'
    FROM notifications.email_deliveries e
    WHERE e.status = 'PENDING' AND e.available_at < clock_timestamp() - interval '15 minutes'
      AND e.expires_at > clock_timestamp()
    HAVING count(*) > 0
    UNION ALL
    SELECT 'EMAIL_FAILURES:ALL', 'EMAIL_DELIVERY_FAILING', 'SYSTEM', 'ACTION', 'NOTIFICATION_VIEW', true, NULL,
        'Customer emails failing',
        count(*) || ' customer email(s) failed or bounced in the last hour.',
        'Check the email provider and sender configuration.', 'Open email delivery', NULL, '/admin/notifications'
    FROM notifications.email_deliveries e
    WHERE e.updated_at > clock_timestamp() - interval '1 hour' AND e.status IN ('FAILED','BOUNCED')
    HAVING count(*) >= 10
    UNION ALL
    SELECT 'NOTIFICATIONS_PARKED:ALL', 'NOTIFICATION_PROJECTION_FAILED', 'SYSTEM', 'CRITICAL', 'NOTIFICATION_VIEW', true,
        NULL, 'Customer notifications stopped for some events',
        count(*) || ' event(s) could not be turned into customer notifications after five attempts.',
        'Investigate the parked events.', 'Open email delivery', NULL, '/admin/notifications'
    FROM notifications.pending_events p WHERE p.parked_at IS NOT NULL HAVING count(*) > 0
    UNION ALL
    -- Security.
    -- A refused MFA replay or an administrator created outside the console is
    -- critical; recovery-code use, lockouts, factor changes and suspensions
    -- need a look; routine account events are informational.
    SELECT 'SECURITY_EVENT:' || e.event, 'SECURITY_INCIDENT', 'SECURITY',
        CASE WHEN e.event IN ('MFA_REPLAY_REFUSED','ACCOUNT_BOOTSTRAPPED') THEN 'CRITICAL'
             WHEN e.event IN ('ACCOUNT_LOCKED','RECOVERY_CODE_USED','MFA_REPLACED','ACCOUNT_SUSPENDED') THEN 'ACTION'
             ELSE 'INFO' END,
        'ADMIN_SESSION_CONTROL', true,
        NULL, 'Administrator security alert: ' || lower(replace(e.event, '_', ' ')),
        count(*) || ' ' || lower(replace(e.event, '_', ' ')) || ' alert(s) in the last 24 hours.',
        'Review the audit log and administrator sessions.', 'Open audit log', NULL, '/admin/audit'
    FROM admin.auth_events e WHERE e.alert AND e.created_at > clock_timestamp() - interval '24 hours'
    GROUP BY e.event
    UNION ALL
    SELECT 'ADMIN_LOCKED:' || c.user_id, 'ADMINISTRATOR_LOCKED', 'SECURITY', 'ACTION', 'ADMIN_SESSION_CONTROL', true,
        NULL, 'Administrator account locked',
        'An administrator account is locked after repeated failed sign-ins until ' || admin.alert_time(c.locked_until)
            || '.',
        'Confirm with the administrator that these attempts were theirs.', 'Open administrators', NULL,
        '/admin/administrators/' || c.user_id
    FROM admin.credentials c WHERE c.locked_until > clock_timestamp()
    UNION ALL
    -- Deposit recovery (DEC-061).
    SELECT 'DEPOSIT_HISTORY_RESTRICTED:ALL', 'PROVIDER_HISTORY_RESTRICTED', 'OPERATIONS', 'ACTION',
        'PROVIDER_OPERATIONS_VIEW', true, NULL, 'Provider wallet history unavailable on the current plan',
        'The provider has refused wallet-history reads since ' || admin.alert_time(e.restricted_since)
            || '. History recovery is paused and re-checked every six hours; webhooks and chain discovery still find deposits.',
        'Review the provider plan, or confirm that chain discovery is running.', 'Open providers', NULL,
        '/admin/providers'
    FROM payments.deposit_history_entitlement e
    UNION ALL
    SELECT 'DEPOSIT_DISCOVERY_FAILING:' || n.code, 'DEPOSIT_DISCOVERY_FAILING', 'OPERATIONS', 'ACTION',
        'PROVIDER_OPERATIONS_VIEW', true, NULL, 'Deposit discovery failing on ' || n.name,
        count(*) || ' deposit address scan(s) on ' || n.name || ' failed at least three times in a row ('
            || coalesce(string_agg(DISTINCT lower(replace(c.last_error, '_', ' ')), ', '), 'no error recorded') || ').',
        'Check the chain node, its plan limits and the chain worker.', 'Open providers', n.code, '/admin/providers'
    FROM payments.deposit_discovery_cursors c JOIN wallets.networks n ON n.id = c.network_id
    WHERE c.failures >= 3
    GROUP BY n.code, n.name
    UNION ALL
    SELECT 'DEPOSIT_RECOVERY_STUCK:ALL', 'DEPOSIT_RECOVERY_STUCK', 'OPERATIONS', 'ACTION', 'DEPOSIT_REVIEW_RESOLVE',
        true, NULL, 'Deposit inspections are waiting',
        count(*) || ' transaction(s) queued for chain inspection have waited more than 30 minutes.',
        'Check the chain worker and its node.', 'Open providers & jobs', NULL, '/admin/providers'
    FROM payments.deposit_recovery_hints h
    WHERE h.resolved_at IS NULL AND h.created_at < clock_timestamp() - interval '30 minutes'
    HAVING count(*) > 0
    UNION ALL
    SELECT 'DEPOSIT_RECOVERY_FAILED:ALL', 'DEPOSIT_RECOVERY_FAILED', 'OPERATIONS', 'ACTION', 'DEPOSIT_REVIEW_RESOLVE',
        true, NULL, 'Deposit inspections gave up',
        count(*) || ' transaction(s) could not be inspected on chain in the last 24 hours.',
        'Inspect them and request a recovery from the console when the transaction exists.', 'Open providers', NULL,
        '/admin/providers'
    FROM payments.deposit_recovery_hints h
    WHERE h.outcome IN ('FAILED','NOT_FOUND') AND h.resolved_at > clock_timestamp() - interval '24 hours'
    HAVING count(*) > 0
    UNION ALL
    SELECT 'WEBHOOK_REVIEW:ALL', 'WEBHOOK_UNRECOGNIZED', 'OPERATIONS', 'ACTION', 'PROVIDER_OPERATIONS_VIEW', true, NULL,
        'Provider webhooks need review',
        count(*) || ' verified provider webhook(s) in the last 24 hours could not be processed automatically.',
        'Review their recorded shape; chain discovery still finds the deposits they describe.', 'Open providers', NULL,
        '/admin/providers'
    FROM integrations.webhook_events w
    WHERE w.received_at > clock_timestamp() - interval '24 hours' AND w.processing_status = 'UNDER_REVIEW'
    HAVING count(*) > 0
    UNION ALL
    -- Overdue action items reach the escalation recipients as one summary.
    SELECT 'OVERDUE_ACTIONS:ALL', 'OVERDUE_ACTIONS', 'APPROVALS', 'ACTION', 'ESCALATION', true, NULL,
        'Overdue administrative actions',
        count(*) || ' action item(s) have been open for more than ' || round(s.escalation_minutes / 60.0, 1) || ' hours.',
        'Check that each one has an owner.', 'Open notifications', NULL, '/admin/inbox'
    FROM admin.alerts a CROSS JOIN admin.alert_settings s
    WHERE a.resolved_at IS NULL AND a.priority IN ('ACTION','CRITICAL') AND a.permission <> 'ESCALATION'
      AND a.opened_at < clock_timestamp() - make_interval(mins => s.escalation_minutes)
    GROUP BY s.escalation_minutes;
$$;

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
    UPDATE payments.deposit_history_entitlement e SET next_check_at = clock_timestamp()
    WHERE e.next_check_at > clock_timestamp();
    PERFORM admin.require(FOUND, 'AD409', 'wallet history is not paused');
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
