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
