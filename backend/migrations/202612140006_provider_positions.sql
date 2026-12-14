-- A unified wallet backs one customer liability per stablecoin across its mapped routes.
CREATE FUNCTION withdrawals.funding_codes(p_withdrawal uuid) RETURNS text[]
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT ARRAY(SELECT m.provider_asset_code FROM payments.withdrawals w
        JOIN custody.provider_wallets pw ON pw.id=w.provider_wallet_id AND pw.customer_id=w.user_id
        JOIN integrations.provider_assets m ON m.provider_id=w.provider_id AND m.environment=w.environment
        JOIN wallets.asset_networks an ON an.id=m.asset_network_id AND an.asset_id=w.asset_id
        WHERE w.id=p_withdrawal AND pw.status='CREATED' AND pw.environment=integrations.declared_environment()
          AND m.status='CATALOG_VERIFIED' AND an.status='ENABLED'
          AND pw.addresses ? upper(m.provider_network_code))
$$;
REVOKE ALL ON FUNCTION withdrawals.funding_codes(uuid) FROM PUBLIC;

-- Use one complete read. Repeated identical responses may have identical evidence digests.
CREATE FUNCTION withdrawals.provider_position(p_wallet uuid,p_asset uuid)
RETURNS TABLE(amount numeric,observed_at timestamptz) LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT sum(trunc(b.balance_base_units / (10::numeric ^ (an.token_decimals - a.accounting_precision)))),s.synced_at
    FROM payments.provider_balance_syncs s JOIN custody.provider_wallets pw ON pw.id=s.provider_wallet_id
    JOIN integrations.provider_assets m ON m.provider_id=pw.provider_id AND m.environment=pw.environment
        AND m.status='CATALOG_VERIFIED' AND pw.addresses ? upper(m.provider_network_code)
    JOIN wallets.asset_networks an ON an.id=m.asset_network_id AND an.asset_id=p_asset
    JOIN wallets.assets a ON a.id=an.asset_id
    JOIN LATERAL (SELECT o.balance_base_units FROM payments.provider_balance_observations o
        WHERE o.provider_wallet_id=s.provider_wallet_id AND o.asset_network_id=an.id
          AND o.provider_asset_code=m.provider_asset_code AND o.evidence_sha256=s.evidence_sha256
        ORDER BY o.observed_at DESC LIMIT 1) b ON true
    WHERE s.provider_wallet_id=p_wallet GROUP BY s.synced_at
$$;
REVOKE ALL ON FUNCTION withdrawals.provider_position(uuid,uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION withdrawals.network_holdings(p_provider_wallet uuid, p_asset_network uuid, p_max_age interval)
RETURNS TABLE(holdings_minor numeric, observed_at timestamptz, newer_credits boolean)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    WITH unified AS (SELECT customer_id FROM custody.provider_wallets WHERE id=p_provider_wallet
        AND addresses ?& ARRAY['POLYGON','SOLANA']),
    latest AS (
        SELECT b.balance_base_units, b.observed_at, b.address
        FROM payments.custody_balance_observations b
        WHERE b.provider_wallet_id = p_provider_wallet AND b.asset_network_id = p_asset_network
        ORDER BY b.observed_at DESC LIMIT 1),
    token AS (
        SELECT an.token_decimals, s.accounting_precision
        FROM wallets.asset_networks an JOIN wallets.assets s ON s.id = an.asset_id WHERE an.id = p_asset_network)
    SELECT trunc(l.balance_base_units / (10::numeric ^ (t.token_decimals - t.accounting_precision)))
           - coalesce((SELECT sum(w.amount_minor + w.network_fee_minor) FROM payments.withdrawals w
                       WHERE w.provider_wallet_id = p_provider_wallet AND w.asset_network_id = p_asset_network
                         AND (w.status IN ('RESERVED','SUBMITTING','SUBMITTED','CONFIRMING','PENDING_RECONCILIATION',
                                           'UNDER_REVIEW')
                              OR (w.status = 'COMPLETED' AND w.chain_verified_at > l.observed_at))), 0),
           l.observed_at,
           EXISTS (SELECT 1 FROM payments.deposits d
                   WHERE d.asset_network_id = p_asset_network AND d.recipient_address = l.address
                     AND d.credited_at > l.observed_at)
    FROM latest l, token t
    WHERE l.observed_at > clock_timestamp() - p_max_age AND NOT EXISTS(SELECT FROM unified)
    UNION ALL
    SELECT p.amount-coalesce((SELECT sum(w.amount_minor+w.network_fee_minor) FROM payments.withdrawals w
        WHERE w.provider_wallet_id=p_provider_wallet AND w.asset_id=an.asset_id
        AND (w.status IN ('RESERVED','SUBMITTING','SUBMITTED','CONFIRMING','PENDING_RECONCILIATION','UNDER_REVIEW')
             OR (w.status='COMPLETED' AND w.chain_verified_at>p.observed_at))),0),p.observed_at,
        EXISTS(SELECT FROM payments.deposits d WHERE d.user_id=u.customer_id AND d.asset_id=an.asset_id
            AND d.credited_at>p.observed_at)
    FROM unified u CROSS JOIN wallets.asset_networks an
    CROSS JOIN LATERAL withdrawals.provider_position(p_provider_wallet,an.asset_id) p
    WHERE an.id=p_asset_network AND p.observed_at>clock_timestamp()-p_max_age;
$$;

CREATE OR REPLACE FUNCTION withdrawals.evaluate_custody_position(p_customer uuid, p_asset uuid) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_wallet uuid;
    v_position record;
    v_ledger numeric;
    v_inflight numeric;
    v_uncollected numeric;
    v_expected numeric;
BEGIN
    SELECT pw.id INTO v_wallet FROM custody.provider_wallets pw
    WHERE pw.customer_id = p_customer AND pw.status = 'CREATED'
      AND pw.environment = integrations.environment_status()
    ORDER BY pw.completed_at LIMIT 1;
    IF v_wallet IS NULL THEN
        RETURN 'NO_WALLET';
    END IF;
    IF EXISTS(SELECT FROM custody.provider_wallets WHERE id=v_wallet AND addresses ?& ARRAY['POLYGON','SOLANA']) THEN
        SELECT 1 AS networks,0 AS stale,p.amount AS observed,
            coalesce((SELECT sum(d.amount_minor) FROM payments.deposits d
                WHERE d.user_id=p_customer AND d.asset_id=p_asset AND d.credited_at>p.observed_at),0) AS late_credits
        INTO v_position FROM withdrawals.provider_position(v_wallet,p_asset) p
        WHERE p.observed_at>clock_timestamp()-interval '30 minutes';
        IF NOT FOUND THEN RETURN 'STALE'; END IF;
    ELSE
        SELECT count(*) AS networks,
               count(*) FILTER (WHERE o.observed_at IS NULL OR o.observed_at <= clock_timestamp() - interval '30 minutes')
                   AS stale,
               coalesce(sum(trunc(o.balance_base_units / (10::numeric ^ (an.token_decimals - s.accounting_precision)))), 0)
                   AS observed,
               coalesce(sum(lc.amount), 0) AS late_credits
        INTO v_position
        FROM custody.provider_wallets pw
        JOIN integrations.provider_networks pn ON pn.provider_id = pw.provider_id AND pn.retired_at IS NULL
        JOIN wallets.asset_networks an ON an.network_id = pn.network_id AND an.asset_id = p_asset AND an.status = 'ENABLED'
        JOIN wallets.assets s ON s.id = an.asset_id
        LEFT JOIN LATERAL (SELECT b.balance_base_units, b.observed_at, b.address
                           FROM payments.custody_balance_observations b
                           WHERE b.provider_wallet_id = pw.id AND b.asset_network_id = an.id
                           ORDER BY b.observed_at DESC LIMIT 1) o ON true
        LEFT JOIN LATERAL (SELECT coalesce(sum(d.amount_minor), 0) AS amount FROM payments.deposits d
                           WHERE d.asset_network_id = an.id AND d.recipient_address = o.address
                             AND d.user_id = p_customer AND d.credited_at > o.observed_at) lc ON true
        WHERE pw.id = v_wallet AND pw.addresses ? upper(pn.provider_network_code);
    END IF;
    IF v_position.networks = 0 THEN
        RETURN 'NO_WALLET';
    END IF;
    IF v_position.stale > 0 THEN
        RETURN 'STALE';
    END IF;
    SELECT coalesce((SELECT b.total_minor::numeric FROM ledger.customer_balance(p_customer, p_asset) b), 0)
    INTO v_ledger;
    SELECT coalesce(sum(w.total_minor), 0) INTO v_inflight FROM payments.withdrawals w
    WHERE w.user_id = p_customer AND w.asset_id = p_asset AND w.submitted_before
      AND w.status IN ('SUBMITTING','SUBMITTED','CONFIRMING','PENDING_RECONCILIATION','UNDER_REVIEW');
    -- Fees earned on this wallet's settled transfers stay in it, uncollected
    -- (net of the network cost they paid): the chain must hold them too.
    SELECT coalesce(sum(CASE WHEN w.charged_network_fee_minor IS NULL
        THEN w.network_fee_minor + w.service_fee_minor
             - least(coalesce(w.actual_network_fee_minor, 0), w.network_fee_minor + w.service_fee_minor)
        ELSE w.service_fee_minor - least(greatest(coalesce(w.actual_network_fee_minor, 0)
             - w.charged_network_fee_minor, 0), w.service_fee_minor) END), 0)
    INTO v_uncollected FROM payments.withdrawals w
    WHERE w.provider_wallet_id = v_wallet AND w.asset_id = p_asset AND w.status = 'COMPLETED';
    v_expected := v_ledger - v_inflight - v_position.late_credits + v_uncollected;
    IF v_position.observed < v_expected THEN
        UPDATE payments.custody_shortfalls s SET expected_minor = v_expected, observed_minor = v_position.observed,
            last_evaluated_at = clock_timestamp()
        WHERE s.user_id = p_customer AND s.asset_id = p_asset AND s.resolved_at IS NULL;
        IF NOT FOUND THEN
            INSERT INTO payments.custody_shortfalls(user_id, asset_id, expected_minor, observed_minor)
            VALUES (p_customer, p_asset, v_expected, v_position.observed);
            INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
            VALUES ('SYSTEM', NULL, 'CUSTODY_SHORTFALL_DETECTED', 'identity.user', p_customer, 'CUSTODY_SHORTFALL',
                jsonb_build_object('asset_id', p_asset, 'expected_minor', v_expected::text,
                    'observed_minor', v_position.observed::text, 'database_login', session_user::text));
        END IF;
        RETURN 'SHORTFALL';
    END IF;
    UPDATE payments.custody_shortfalls s SET resolved_at = clock_timestamp(), last_evaluated_at = clock_timestamp()
    WHERE s.user_id = p_customer AND s.asset_id = p_asset AND s.resolved_at IS NULL;
    RETURN 'MATCHED';
END;
$$;

CREATE OR REPLACE FUNCTION withdrawals.record_provider_balances(p_provider_wallet uuid, p_entries jsonb,
    p_evidence_sha256 bytea) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_wallet record;
    v_entry record;
    v_base numeric;
    v_count integer := 0;
BEGIN
    IF p_entries IS NULL OR jsonb_typeof(p_entries) <> 'array' OR jsonb_array_length(p_entries) > 200
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32 THEN
        RAISE EXCEPTION 'invalid provider balance' USING ERRCODE = 'WD001';
    END IF;
    IF EXISTS (SELECT FROM jsonb_array_elements(p_entries) e GROUP BY e->>'id' HAVING count(*)>1) THEN
        RAISE EXCEPTION 'duplicate balance entry' USING ERRCODE='WD001';
    END IF;
    SELECT pw.id, pw.provider_id, pw.environment, pw.customer_id,pw.addresses INTO v_wallet FROM custody.provider_wallets pw
    WHERE pw.id = p_provider_wallet AND pw.status = 'CREATED' AND pw.environment = integrations.declared_environment();
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provider wallet' USING ERRCODE = 'WD020';
    END IF;
    FOR v_entry IN
        SELECT m.asset_network_id, m.provider_asset_code, an.token_decimals, e.value ->> 'balance' AS balance
        FROM jsonb_array_elements(p_entries) e
        JOIN integrations.provider_assets m ON m.provider_id = v_wallet.provider_id
            AND m.environment = v_wallet.environment AND m.provider_asset_code = e.value ->> 'id'
            AND m.status = 'CATALOG_VERIFIED'
        JOIN wallets.asset_networks an ON an.id = m.asset_network_id
        WHERE jsonb_typeof(e.value) = 'object' AND (e.value ->> 'balance') ~ '^[0-9]{1,30}(\.[0-9]{1,36})?$'
    LOOP
        v_base := v_entry.balance::numeric * (10::numeric ^ v_entry.token_decimals);
        IF v_base <> trunc(v_base) THEN
            CONTINUE;
        END IF;
        INSERT INTO payments.provider_balance_observations(provider_wallet_id, asset_network_id, provider_asset_code,
            balance_base_units, evidence_sha256)
        VALUES (p_provider_wallet, v_entry.asset_network_id, v_entry.provider_asset_code, trunc(v_base),
            p_evidence_sha256);
        v_count := v_count + 1;
    END LOOP;
    INSERT INTO payments.provider_balance_syncs(provider_wallet_id, synced_at, evidence_sha256)
    VALUES (p_provider_wallet, clock_timestamp(), p_evidence_sha256)
    ON CONFLICT (provider_wallet_id) DO UPDATE SET synced_at = EXCLUDED.synced_at,
        evidence_sha256 = EXCLUDED.evidence_sha256;
    IF v_wallet.addresses ?& ARRAY['POLYGON','SOLANA'] THEN
        PERFORM withdrawals.evaluate_custody_position(v_wallet.customer_id,a.asset_id)
        FROM (SELECT DISTINCT asset_id FROM wallets.wallet_profiles WHERE user_id=v_wallet.customer_id) a;
    END IF;
    RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION withdrawals.evidence_matches(w payments.withdrawals, details jsonb) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT coalesce(details->>'reference'=w.provider_reference
        AND details->>'kind' IN ('send','transfer')
        AND wallets.canonical_address(n.chain_family, details->>'receiver')=w.recipient
        AND jsonb_array_length(details->'input')=1 AND jsonb_array_length(details->'output')=1
        AND (details#>>'{input,0,id}')=ANY(withdrawals.funding_codes(w.id)) AND details#>>'{output,0,id}'=w.provider_asset_code
        AND withdrawals.decimal_minor(details#>>'{input,0,amount}',a.accounting_precision,'EXACT')=w.amount_minor
        AND withdrawals.decimal_minor(details#>>'{output,0,amount}',a.accounting_precision,'EXACT')=w.amount_minor
        AND (details->>'input_total' IS NULL OR withdrawals.decimal_minor(details->>'input_total',a.accounting_precision,'EXACT')=w.amount_minor)
        AND (details->>'output_total' IS NULL OR withdrawals.decimal_minor(details->>'output_total',a.accounting_precision,'EXACT')=w.amount_minor)
        AND (details->>'asset' IS NULL OR details->>'asset'=w.provider_asset_code)
        AND (details->>'amount' IS NULL OR withdrawals.decimal_minor(details->>'amount',a.accounting_precision,'EXACT')=w.amount_minor)
        AND CASE jsonb_array_length(details->'fee') WHEN 0 THEN
                withdrawals.decimal_minor(details->>'fee_total',a.accounting_precision,'EXACT')=0
            WHEN 1 THEN (details#>>'{fee,0,id}')=ANY(withdrawals.funding_codes(w.id))
                AND (details->>'fee_total' IS NULL OR (details->>'fee_total')::numeric=(details#>>'{fee,0,amount}')::numeric)
                AND (details#>>'{fee,0,amount}') ~ '^[0-9]{1,18}(\.[0-9]{1,18})?$'
            ELSE false END, false)
    FROM wallets.assets a JOIN wallets.networks n ON n.id=w.network_id WHERE a.id=w.asset_id
$$;

CREATE OR REPLACE FUNCTION withdrawals.record_chain_result(p_withdrawal uuid, p_result text, p_transfer_index text,
    p_block_reference text, p_evidence_reference text, p_evidence_sha256 bytea, p_observed_at timestamptz)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_family text;
    v_index text;
    v_instance text;
    v_settled uuid;
    v_fee_journal uuid;
    v_actual numeric;
    v_precision smallint;
    v_charged numeric;
    v_remainder record;
BEGIN
    SELECT NULL::uuid AS journal_id INTO v_remainder;
    IF p_result IS NULL OR p_result NOT IN ('CONFIRMED','PENDING','FAILED','MISMATCH','NOT_FOUND')
       OR p_evidence_reference IS NULL OR NOT withdrawals.printable(p_evidence_reference, 512)
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32 OR p_observed_at IS NULL THEN
        RAISE EXCEPTION 'invalid chain result' USING ERRCODE = 'WD001';
    END IF;
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'WD020';
    END IF;
    IF v_withdrawal.status <> 'CONFIRMING' THEN
        RETURN v_withdrawal.status;
    END IF;
    IF p_result = 'PENDING' OR (p_result = 'NOT_FOUND'
                                AND v_withdrawal.provider_observed_at > clock_timestamp() - interval '1 hour') THEN
        PERFORM withdrawals.reschedule(p_withdrawal, 20 * (1 << least(v_withdrawal.check_attempts, 6)));
        RETURN 'CONFIRMING';
    END IF;
    IF p_result = 'FAILED' AND v_withdrawal.status_reason = 'PROVIDER_FAILED_WITH_HASH' THEN
        PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'FAILED',
            v_withdrawal.provider_status, v_withdrawal.provider_reference, p_evidence_sha256, 'STATUS_LOOKUP');
        SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal;
        PERFORM withdrawals.release_not_executed(v_withdrawal, p_evidence_reference, p_evidence_sha256,
            'CHAIN_TRANSACTION_FAILED');
        RETURN 'FAILED';
    END IF;
    IF p_result <> 'CONFIRMED' OR v_withdrawal.status_reason NOT IN ('PROVIDER_SUCCEEDED','OPERATOR_RECHECK') THEN
        UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW',
            status_reason = CASE p_result WHEN 'CONFIRMED' THEN 'PROVIDER_CHAIN_CONTRADICTION'
                WHEN 'FAILED' THEN 'PROVIDER_CHAIN_CONTRADICTION' WHEN 'MISMATCH' THEN 'CHAIN_TRANSFER_MISMATCH'
                ELSE 'CHAIN_TRANSACTION_MISSING' END
        WHERE w.id = p_withdrawal;
        PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_HELD');
        PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_HELD', p_withdrawal, p_result,
            jsonb_build_object('evidence_reference', p_evidence_reference));
        RETURN 'UNDER_REVIEW';
    END IF;
    -- Also covers an operator recheck and a withdrawal already CONFIRMING at upgrade.
    IF NOT EXISTS (SELECT 1 FROM payments.withdrawal_provider_evidence e WHERE e.withdrawal_id=p_withdrawal
        AND e.source='LOOKUP' AND e.provider_status='successful'
        AND withdrawals.canonical_tx_hash((SELECT n.chain_family FROM wallets.networks n WHERE n.id=v_withdrawal.network_id),
            e.transaction_hash)=v_withdrawal.transaction_hash
        AND withdrawals.evidence_matches(v_withdrawal,e.details)) THEN
        UPDATE payments.withdrawals SET status='UNDER_REVIEW',status_reason='TRANSFER_EVIDENCE_MISMATCH'
        WHERE id=p_withdrawal;
        PERFORM withdrawals.publish(p_withdrawal,'WITHDRAWAL_HELD');
        RETURN 'UNDER_REVIEW';
    END IF;
    SELECT n.chain_family INTO v_family FROM wallets.networks n WHERE n.id = v_withdrawal.network_id;
    v_index := withdrawals.canonical_transfer_index(v_family, p_transfer_index);
    IF v_index IS NULL OR p_block_reference IS NULL OR NOT withdrawals.printable(p_block_reference, 128) THEN
        RAISE EXCEPTION 'a confirmed transfer needs its index and block' USING ERRCODE = 'WD001';
    END IF;
    IF EXISTS (SELECT 1 FROM payments.deposits d WHERE d.network_id = v_withdrawal.network_id
               AND d.blockchain_tx_hash = v_withdrawal.transaction_hash AND d.transfer_index = v_index
               AND NOT (v_withdrawal.recipient_user_id IS NOT NULL
                        AND d.user_id = v_withdrawal.recipient_user_id
                        AND d.recipient_address = v_withdrawal.recipient)) THEN
        UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = 'CHAIN_TRANSFER_IS_A_DEPOSIT'
        WHERE w.id = p_withdrawal;
        RETURN 'UNDER_REVIEW';
    END IF;
    PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'SUCCEEDED',
        v_withdrawal.provider_status, v_withdrawal.provider_reference, p_evidence_sha256, 'STATUS_LOOKUP');
    PERFORM ledger.record_provider_outcome(v_withdrawal.reservation_id, 'EXECUTED',
        v_withdrawal.provider_operation_id, v_withdrawal.provider_reference, p_evidence_sha256, p_observed_at);
    v_instance := withdrawals.custody_instance(v_withdrawal.provider_id, v_withdrawal.network_id);
    SELECT a.accounting_precision INTO v_precision FROM wallets.assets a WHERE a.id = v_withdrawal.asset_id;
    SELECT sum(ceil((f->>'amount')::numeric * (10::numeric ^ v_precision))) INTO v_actual
    FROM jsonb_array_elements(coalesce(v_withdrawal.provider_fee, '[]'::jsonb)) f
    WHERE (f->>'id')=ANY(withdrawals.funding_codes(p_withdrawal)) AND (f->>'amount') ~ '^[0-9]{1,18}(\.[0-9]{1,18})?$';
    -- Execution cost recovery (DEC-031): the customer bears the actual
    -- provider cost up to the quoted maximum; the unused remainder returns
    -- to them; a cost above the maximum is DEYPAY's expense. An unreported
    -- cost charges nothing.
    v_charged := least(coalesce(v_actual, 0), v_withdrawal.network_fee_minor);
    v_settled := ledger.settle_custodial_transfer(v_withdrawal.reservation_id,
        'withdrawal-settlement:' || p_withdrawal::text, v_instance, (v_withdrawal.amount_minor + v_charged)::text,
        v_withdrawal.service_fee_minor::text,
        CASE WHEN v_withdrawal.recipient_user_id IS NULL THEN '4110' ELSE '4100' END, p_evidence_reference);
    IF v_withdrawal.network_fee_minor > v_charged THEN
        SELECT * INTO v_remainder FROM ledger.release_reservation(v_withdrawal.reservation_id,
            'withdrawal-cost-remainder:' || p_withdrawal::text, 'WITHDRAWAL_COST_REMAINDER',
            (v_withdrawal.network_fee_minor - v_charged)::text, 'SETTLEMENT_REMAINDER', p_evidence_reference,
            'SYSTEM', NULL, NULL);
    END IF;
    IF coalesce(v_actual, 0) > v_charged THEN
        BEGIN
            v_fee_journal := ledger.record_custodial_network_cost('withdrawal-network-cost:' || p_withdrawal::text,
                v_withdrawal.asset_id, v_instance, (v_actual - v_charged)::text,
                v_withdrawal.service_fee_minor::text, v_withdrawal.transaction_id);
        EXCEPTION WHEN SQLSTATE 'LE002' OR SQLSTATE 'LE008' OR SQLSTATE 'LE003' THEN
            v_fee_journal := NULL;
            PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_NETWORK_COST_UNBOOKED', p_withdrawal, SQLSTATE,
                jsonb_build_object('amount_minor', (v_actual - v_charged)::text));
        END;
    END IF;
    UPDATE payments.withdrawals w SET status = 'COMPLETED', status_reason = 'SETTLED', transfer_index = v_index,
        chain_verified_at = clock_timestamp(), settlement_journal_id = v_settled, fee_journal_id = v_fee_journal,
        actual_network_fee_minor = v_actual, charged_network_fee_minor = v_charged,
        cost_release_journal_id = v_remainder.journal_id, completed_at = clock_timestamp()
    WHERE w.id = p_withdrawal;
    IF v_withdrawal.recipient_user_id IS NOT NULL THEN
        PERFORM deposits.request_chain_recovery(v_withdrawal.network_id, v_withdrawal.transaction_hash,
            v_withdrawal.recipient, 'INTERNAL_TRANSFER', p_withdrawal);
    END IF;
    PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_COMPLETED');
    PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_COMPLETED', p_withdrawal, NULL,
        jsonb_build_object('settlement_journal_id', v_settled, 'fee_journal_id', v_fee_journal,
            'block_reference', p_block_reference, 'evidence_reference', p_evidence_reference));
    RETURN 'COMPLETED';
END;
$$;

CREATE OR REPLACE FUNCTION withdrawals.custody_status(p_customer uuid)
RETURNS TABLE(asset text, network_code text, observed_at text, synchronized boolean, under_review boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT s.symbol, n.code, withdrawals.utc(o.observed_at),
           coalesce(o.observed_at > clock_timestamp() - interval '30 minutes', false),
           EXISTS (SELECT 1 FROM payments.custody_shortfalls f
                   WHERE f.user_id = p_customer AND f.asset_id = s.id AND f.resolved_at IS NULL)
    FROM custody.provider_wallets pw
    JOIN integrations.provider_networks pn ON pn.provider_id = pw.provider_id AND pn.retired_at IS NULL
    JOIN wallets.networks n ON n.id = pn.network_id
    JOIN wallets.asset_networks an ON an.network_id = n.id AND an.status = 'ENABLED'
    JOIN wallets.assets s ON s.id = an.asset_id
    LEFT JOIN LATERAL (SELECT CASE WHEN pw.addresses ?& ARRAY['POLYGON','SOLANA']
                       THEN (SELECT p.observed_at FROM withdrawals.provider_position(pw.id,s.id) p)
                       ELSE (SELECT max(b.observed_at) FROM payments.custody_balance_observations b
                             WHERE b.provider_wallet_id=pw.id AND b.asset_network_id=an.id) END AS observed_at) o ON true
    WHERE p_customer IS NOT NULL AND pw.customer_id = p_customer AND pw.status = 'CREATED'
      AND pw.environment = integrations.environment_status() AND pw.addresses ? upper(pn.provider_network_code)
    ORDER BY s.symbol, n.code;
$$;
