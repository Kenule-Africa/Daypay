-- Only authenticated per-transfer evidence can authorize per-route settlement.
CREATE TABLE payments.withdrawal_provider_evidence (
    withdrawal_id uuid NOT NULL REFERENCES payments.withdrawals,
    evidence_sha256 bytea NOT NULL CHECK(length(evidence_sha256)=32),
    observed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    source text NOT NULL CHECK(source IN ('SUBMISSION','LOOKUP')),
    provider_reference text,
    provider_status text,
    transaction_hash text,
    details jsonb NOT NULL,
    PRIMARY KEY(withdrawal_id,source,evidence_sha256)
);
CREATE TRIGGER immutable_provider_evidence BEFORE UPDATE OR DELETE OR TRUNCATE ON payments.withdrawal_provider_evidence
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- True only for the single booked route and amount. Different or multiple inputs
-- need a separately approved liability/custody allocation before settlement.
CREATE FUNCTION withdrawals.evidence_matches(w payments.withdrawals, details jsonb) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT coalesce(details->>'reference'=w.provider_reference
        AND details->>'kind' IN ('send','transfer')
        AND wallets.canonical_address(n.chain_family, details->>'receiver')=w.recipient
        AND jsonb_array_length(details->'input')=1 AND jsonb_array_length(details->'output')=1
        AND details#>>'{input,0,id}'=w.provider_asset_code AND details#>>'{output,0,id}'=w.provider_asset_code
        AND withdrawals.decimal_minor(details#>>'{input,0,amount}',a.accounting_precision,'EXACT')=w.amount_minor
        AND withdrawals.decimal_minor(details#>>'{output,0,amount}',a.accounting_precision,'EXACT')=w.amount_minor
        AND (details->>'asset' IS NULL OR details->>'asset'=w.provider_asset_code)
        AND (details->>'amount' IS NULL OR withdrawals.decimal_minor(details->>'amount',a.accounting_precision,'EXACT')=w.amount_minor)
        AND CASE jsonb_array_length(details->'fee') WHEN 0 THEN
                withdrawals.decimal_minor(details->>'fee_total',a.accounting_precision,'EXACT')=0
            WHEN 1 THEN details#>>'{fee,0,id}'=w.provider_asset_code
                AND (details#>>'{fee,0,amount}') ~ '^[0-9]{1,18}(\.[0-9]{1,18})?$'
            ELSE false END, false)
    FROM wallets.assets a JOIN wallets.networks n ON n.id=w.network_id WHERE a.id=w.asset_id
$$;
REVOKE ALL ON FUNCTION withdrawals.evidence_matches(payments.withdrawals,jsonb) FROM PUBLIC;

CREATE OR REPLACE FUNCTION withdrawals.record_provider_status(p_withdrawal uuid, p_result text, p_provider_status text,
    p_transaction_hash text, p_explorer_url text, p_provider_fee jsonb, p_evidence_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_family text;
    v_hash text;
BEGIN
    IF p_result IS NULL OR p_result NOT IN ('PROCESSING','SUCCEEDED','FAILED','NOT_FOUND')
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32
       OR (p_provider_fee IS NOT NULL AND jsonb_typeof(p_provider_fee) NOT IN ('object','null','array'))
       OR NOT coalesce(p_provider_status ~ '^[a-z_]{1,32}$', true) THEN
        RAISE EXCEPTION 'invalid provider status' USING ERRCODE = 'WD001';
    END IF;
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'WD020';
    END IF;
    IF v_withdrawal.status <> 'SUBMITTED' THEN
        RETURN v_withdrawal.status;
    END IF;
    INSERT INTO payments.withdrawal_provider_evidence(withdrawal_id,source,evidence_sha256,provider_reference,
        provider_status,transaction_hash,details)
    VALUES(p_withdrawal,'LOOKUP',p_evidence_sha256,v_withdrawal.provider_reference,p_provider_status,p_transaction_hash,
        coalesce(p_provider_fee,'null'::jsonb)) ON CONFLICT DO NOTHING;
    SELECT n.chain_family INTO v_family FROM wallets.networks n WHERE n.id = v_withdrawal.network_id;
    IF p_transaction_hash IS NOT NULL THEN
        v_hash := withdrawals.canonical_tx_hash(v_family, p_transaction_hash);
        IF v_hash IS NULL THEN
            PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'INDETERMINATE',
                p_provider_status, v_withdrawal.provider_reference, p_evidence_sha256, 'STATUS_LOOKUP');
            UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_HASH_INVALID'
            WHERE w.id = p_withdrawal;
            RETURN 'UNDER_REVIEW';
        END IF;
        IF v_withdrawal.transaction_hash IS NOT NULL AND v_withdrawal.transaction_hash <> v_hash THEN
            UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_HASH_CHANGED'
            WHERE w.id = p_withdrawal;
            RETURN 'UNDER_REVIEW';
        END IF;
    END IF;
    UPDATE payments.withdrawals w SET provider_status = coalesce(p_provider_status, w.provider_status),
        provider_observed_at = clock_timestamp(), transaction_hash = coalesce(w.transaction_hash, v_hash),
        explorer_url = coalesce(w.explorer_url, CASE WHEN p_explorer_url ~ '^https://[!-~]+$'
                                                      AND length(p_explorer_url) <= 512 THEN p_explorer_url END),
        provider_fee = coalesce(p_provider_fee->'fee', w.provider_fee)
    WHERE w.id = p_withdrawal;
    IF p_result = 'PROCESSING' OR (p_result = 'NOT_FOUND'
                                   AND v_withdrawal.submitted_at > clock_timestamp() - interval '10 minutes') THEN
        PERFORM withdrawals.reschedule(p_withdrawal, 15 * (1 << least(v_withdrawal.check_attempts, 7)));
        RETURN 'SUBMITTED';
    END IF;
    IF p_result = 'NOT_FOUND' THEN
        UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_REFERENCE_UNKNOWN'
        WHERE w.id = p_withdrawal;
        PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_HELD');
        RETURN 'UNDER_REVIEW';
    END IF;
    IF p_result = 'SUCCEEDED' AND v_hash IS NULL THEN
        PERFORM withdrawals.reschedule(p_withdrawal, 30);
        RETURN 'SUBMITTED';
    END IF;
    IF p_result = 'FAILED' AND v_hash IS NULL AND v_withdrawal.transaction_hash IS NULL THEN
        PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'FAILED',
            p_provider_status, v_withdrawal.provider_reference, p_evidence_sha256, 'STATUS_LOOKUP');
        SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal;
        PERFORM withdrawals.release_not_executed(v_withdrawal, 'onswitch:transaction:' || v_withdrawal.provider_reference,
            p_evidence_sha256, 'PROVIDER_FAILED');
        RETURN 'FAILED';
    END IF;
    IF p_result='SUCCEEDED' AND withdrawals.evidence_matches(v_withdrawal,p_provider_fee) IS NOT TRUE THEN
        UPDATE payments.withdrawals SET status='UNDER_REVIEW', status_reason='TRANSFER_EVIDENCE_MISMATCH'
        WHERE id=p_withdrawal;
        PERFORM withdrawals.publish(p_withdrawal,'WITHDRAWAL_HELD');
        RETURN 'UNDER_REVIEW';
    END IF;
    -- A transaction exists: the chain verifier decides (success or failure).
    UPDATE payments.withdrawals w SET status = 'CONFIRMING',
        status_reason = CASE p_result WHEN 'SUCCEEDED' THEN 'PROVIDER_SUCCEEDED' ELSE 'PROVIDER_FAILED_WITH_HASH' END,
        next_check_at = clock_timestamp(), check_attempts = 0
    WHERE w.id = p_withdrawal;
    RETURN 'CONFIRMING';
END;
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
    WHERE f->>'id' = v_withdrawal.provider_asset_code AND (f->>'amount') ~ '^[0-9]{1,18}(\.[0-9]{1,18})?$';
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


CREATE FUNCTION withdrawals.record_submission(p_withdrawal uuid,p_lease uuid,p_result text,p_reference text,
    p_status text,p_hash text,p_explorer text,p_error text,p_digest bytea,p_details jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE result text;
BEGIN
    result := withdrawals.record_submission(p_withdrawal,p_lease,p_result,p_reference,p_status,p_hash,
        p_explorer,p_error,p_digest);
    IF result IN ('ACCEPTED','UNKNOWN') AND jsonb_typeof(p_details)='object' THEN
        INSERT INTO payments.withdrawal_provider_evidence(withdrawal_id,source,evidence_sha256,provider_reference,
            provider_status,transaction_hash,details)
        VALUES(p_withdrawal,'SUBMISSION',p_digest,p_reference,p_status,p_hash,p_details) ON CONFLICT DO NOTHING;
    END IF;
    RETURN result;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.record_submission(uuid,uuid,text,text,text,text,text,text,bytea,jsonb) FROM PUBLIC;
