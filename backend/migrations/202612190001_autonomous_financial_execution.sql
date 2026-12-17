-- DEC-062: autonomous financial execution, settlement and recovery.
--
-- Ordinary authorized transactions and recoverable technical failures finish
-- without an administrator. A technical uncertainty (a malformed or changed
-- provider hash, a reference the provider cannot find yet, an unresolved
-- submission, a chain transaction not visible yet) keeps the transaction in
-- automatic investigation on a durable, jittered back-off instead of parking
-- it for a person. A genuine contradiction is escalated for investigation
-- (`escalated_at`), and investigation still continues. Nothing here resends a
-- transfer, releases a reservation on incomplete evidence, or settles without
-- chain evidence of the exact authorized transfer.

-- ---------------------------------------------------------------------------
-- Withdrawals: recovery bookkeeping and provisional chain identities
-- ---------------------------------------------------------------------------

ALTER TABLE payments.withdrawals
    ADD COLUMN recovery_since timestamptz,
    ADD COLUMN escalated_at timestamptz,
    ADD COLUMN last_failure_code text CHECK (last_failure_code IS NULL OR last_failure_code ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    ADD COLUMN last_failure_at timestamptz,
    ADD CONSTRAINT withdrawal_failure_pair CHECK ((last_failure_code IS NULL) = (last_failure_at IS NULL));

-- Every canonical transaction hash a provider has reported for a withdrawal.
-- The hash under chain verification is `payments.withdrawals.transaction_hash`;
-- it may move only between recorded candidates (see guard_withdrawal), and
-- only before settlement. Raw provider answers, valid or not, stay in
-- payments.withdrawal_provider_evidence. LEGACY rows are hashes recorded
-- before this release, kept without a new evidence digest.
CREATE TABLE payments.withdrawal_hash_candidates (
    withdrawal_id uuid NOT NULL REFERENCES payments.withdrawals,
    transaction_hash text NOT NULL CHECK (length(transaction_hash) BETWEEN 1 AND 128
        AND transaction_hash ~ '^[!-~]+$'),
    source text NOT NULL CHECK (source IN ('SUBMISSION','LOOKUP','LEGACY')),
    evidence_sha256 bytea CHECK (evidence_sha256 IS NULL OR length(evidence_sha256) = 32),
    observed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (withdrawal_id, transaction_hash),
    CHECK (source = 'LEGACY' OR evidence_sha256 IS NOT NULL)
);
CREATE TRIGGER immutable_withdrawal_hash_candidates BEFORE UPDATE OR DELETE OR TRUNCATE
    ON payments.withdrawal_hash_candidates FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();
REVOKE ALL ON payments.withdrawal_hash_candidates FROM PUBLIC;

INSERT INTO payments.withdrawal_hash_candidates(withdrawal_id, transaction_hash, source)
SELECT w.id, w.transaction_hash, 'LEGACY' FROM payments.withdrawals w WHERE w.transaction_hash IS NOT NULL;

CREATE INDEX withdrawals_recovery_work ON payments.withdrawals(next_check_at) WHERE status = 'UNDER_REVIEW';

-- Technical reasons that never need a person to resume: the workers keep
-- investigating. Reasons outside this list (an operator decision, a chain
-- transfer that is somebody's deposit) stay with an investigator.
CREATE FUNCTION withdrawals.recoverable_reason(p_reason text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT coalesce(p_reason IN ('PROVIDER_HASH_INVALID','PROVIDER_HASH_CHANGED','PROVIDER_REFERENCE_UNKNOWN',
        'SUBMISSION_UNRESOLVED','AMBIGUOUS_PROVIDER_HISTORY','TRANSFER_EVIDENCE_MISMATCH',
        'CHAIN_TRANSACTION_MISSING','PROVIDER_CHAIN_CONTRADICTION','CHAIN_TRANSFER_MISMATCH'), false);
$$;

-- Exponential back-off with ±20 % jitter, bounded to [p_base, p_cap] seconds.
CREATE FUNCTION withdrawals.recovery_delay(p_attempts integer, p_base integer, p_cap integer) RETURNS integer
LANGUAGE sql VOLATILE SET search_path = pg_catalog, pg_temp AS $$
    SELECT greatest(5, least(p_cap, (least(p_cap, p_base * (2 ^ least(greatest(p_attempts, 0), 12))::numeric)
        * (0.8 + random() * 0.4))::integer));
$$;

-- Keeps a withdrawal in automatic investigation: its working status and the
-- technical reason, the next check on the back-off, and one escalation for a
-- person after 24 hours without resolution. It never moves money.
CREATE FUNCTION withdrawals.recover(p_withdrawal uuid, p_status text, p_reason text, p_base integer, p_cap integer)
RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v payments.withdrawals%ROWTYPE;
BEGIN
    SELECT * INTO v FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    UPDATE payments.withdrawals w SET status = p_status, status_reason = p_reason,
        recovery_since = coalesce(w.recovery_since, clock_timestamp()),
        check_attempts = w.check_attempts + 1,
        next_check_at = clock_timestamp() + make_interval(secs => withdrawals.recovery_delay(w.check_attempts,
            p_base, p_cap)),
        escalated_at = CASE WHEN w.escalated_at IS NULL
                                 AND coalesce(w.recovery_since, clock_timestamp()) <= clock_timestamp() - interval '24 hours'
                            THEN clock_timestamp() ELSE w.escalated_at END
    WHERE w.id = p_withdrawal;
    IF v.status_reason IS DISTINCT FROM p_reason OR v.status IS DISTINCT FROM p_status THEN
        PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_RECOVERING', p_withdrawal, p_reason,
            jsonb_build_object('from_status', v.status, 'from_reason', v.status_reason, 'status', p_status));
    END IF;
    IF v.escalated_at IS NULL AND coalesce(v.recovery_since, clock_timestamp()) <= clock_timestamp() - interval '24 hours' THEN
        PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_RECOVERY_ESCALATED', p_withdrawal, p_reason, NULL);
    END IF;
    RETURN p_status;
END;
$$;

-- A worker could not read the provider or the chain for this withdrawal: the
-- next attempt waits on the back-off, so one failing withdrawal never holds
-- back the others, and the failure stays visible.
CREATE FUNCTION withdrawals.record_work_failure(p_withdrawal uuid, p_stage text, p_code text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v payments.withdrawals%ROWTYPE;
    v_applies boolean;
BEGIN
    IF p_stage IS NULL OR p_stage NOT IN ('LOOKUP','RECONCILE','CHAIN')
       OR p_code IS NULL OR p_code !~ '^[A-Z][A-Z0-9_]{1,63}$' THEN
        RAISE EXCEPTION 'invalid work failure' USING ERRCODE = 'WD001';
    END IF;
    SELECT * INTO v FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'WD020';
    END IF;
    v_applies := CASE p_stage
            WHEN 'CHAIN' THEN v.status = 'CONFIRMING'
            WHEN 'LOOKUP' THEN v.provider_reference IS NOT NULL AND (v.status = 'SUBMITTED'
                OR (v.status = 'UNDER_REVIEW' AND withdrawals.recoverable_reason(v.status_reason)))
            ELSE v.provider_reference IS NULL AND v.submitted_before AND (v.status = 'PENDING_RECONCILIATION'
                OR (v.status = 'UNDER_REVIEW' AND withdrawals.recoverable_reason(v.status_reason))) END;
    IF NOT coalesce(v_applies, false) THEN
        RETURN v.status;
    END IF;
    UPDATE payments.withdrawals w SET last_failure_code = p_code, last_failure_at = clock_timestamp(),
        check_attempts = w.check_attempts + 1,
        next_check_at = clock_timestamp() + make_interval(secs => withdrawals.recovery_delay(w.check_attempts,
            30, 1800))
    WHERE w.id = p_withdrawal;
    RETURN v.status;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.record_work_failure(uuid,text,text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION withdrawals.transition_allowed(p_from text, p_to text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT (p_from, p_to) IN (
        ('RESERVED','SUBMITTING'), ('RESERVED','UNDER_REVIEW'), ('RESERVED','CANCELLED'),
        ('SUBMITTING','SUBMITTED'), ('SUBMITTING','PENDING_RECONCILIATION'), ('SUBMITTING','RESERVED'),
        ('SUBMITTED','CONFIRMING'), ('SUBMITTED','FAILED'), ('SUBMITTED','PENDING_RECONCILIATION'),
        ('SUBMITTED','UNDER_REVIEW'),
        ('CONFIRMING','COMPLETED'), ('CONFIRMING','FAILED'), ('CONFIRMING','UNDER_REVIEW'),
        -- DEC-062: a chain answer that does not settle sends the withdrawal back
        -- to provider lookups instead of to a person.
        ('CONFIRMING','SUBMITTED'),
        ('PENDING_RECONCILIATION','SUBMITTED'), ('PENDING_RECONCILIATION','FAILED'),
        ('PENDING_RECONCILIATION','UNDER_REVIEW'),
        ('UNDER_REVIEW','RESERVED'), ('UNDER_REVIEW','SUBMITTED'), ('UNDER_REVIEW','FAILED'),
        ('UNDER_REVIEW','CONFIRMING'),
        ('UNDER_REVIEW','CANCELLED'), ('UNDER_REVIEW','PENDING_RECONCILIATION'));
$$;

-- The chain identity under verification may move to another recorded
-- candidate before settlement (a provider that rebroadcast, or a submission
-- hash that was not the final one). Every other provider and chain reference
-- is still recorded once.
CREATE OR REPLACE FUNCTION withdrawals.guard_withdrawal() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'RESERVED' OR NEW.submitted_before THEN
            RAISE EXCEPTION 'a withdrawal starts reserved' USING ERRCODE = 'WD001';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.id, NEW.transaction_id, NEW.user_id, NEW.wallet_profile_id, NEW.asset_id, NEW.asset_network_id,
        NEW.network_id, NEW.recipient, NEW.amount_minor, NEW.network_fee_minor, NEW.service_fee_minor,
        NEW.total_minor, NEW.quote_id, NEW.authorization_proof_id, NEW.reservation_id, NEW.provider_id,
        NEW.environment, NEW.provider_wallet_id, NEW.provider_asset_code, NEW.created_at)
       IS DISTINCT FROM
       (OLD.id, OLD.transaction_id, OLD.user_id, OLD.wallet_profile_id, OLD.asset_id, OLD.asset_network_id,
        OLD.network_id, OLD.recipient, OLD.amount_minor, OLD.network_fee_minor, OLD.service_fee_minor,
        OLD.total_minor, OLD.quote_id, OLD.authorization_proof_id, OLD.reservation_id, OLD.provider_id,
        OLD.environment, OLD.provider_wallet_id, OLD.provider_asset_code, OLD.created_at) THEN
        RAISE EXCEPTION 'the authorized terms of a withdrawal never change' USING ERRCODE = '55000';
    END IF;
    IF OLD.status IN ('COMPLETED','FAILED','CANCELLED') THEN
        RAISE EXCEPTION 'a finished withdrawal never changes' USING ERRCODE = '55000';
    END IF;
    IF (OLD.provider_reference IS NOT NULL AND NEW.provider_reference IS DISTINCT FROM OLD.provider_reference)
       OR (OLD.provider_operation_id IS NOT NULL AND NEW.provider_operation_id IS DISTINCT FROM OLD.provider_operation_id)
       OR (OLD.transaction_hash IS NOT NULL AND NEW.transaction_hash IS DISTINCT FROM OLD.transaction_hash
           AND NOT (NEW.transaction_hash IS NOT NULL AND NEW.transfer_index IS NULL
                    AND EXISTS (SELECT 1 FROM payments.withdrawal_hash_candidates c
                                WHERE c.withdrawal_id = OLD.id AND c.transaction_hash = OLD.transaction_hash)
                    AND EXISTS (SELECT 1 FROM payments.withdrawal_hash_candidates c
                                WHERE c.withdrawal_id = OLD.id AND c.transaction_hash = NEW.transaction_hash)))
       OR (OLD.submitted_before AND NOT NEW.submitted_before) THEN
        RAISE EXCEPTION 'provider and chain references of a withdrawal are recorded once' USING ERRCODE = '55000';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT withdrawals.transition_allowed(OLD.status, NEW.status) THEN
        RAISE EXCEPTION 'a withdrawal cannot change from % to %', OLD.status, NEW.status USING ERRCODE = 'WD001';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END;
$$;

-- Work for the executor. Withdrawals held for a technical reason are looked
-- up (they have a provider reference) or reconciled (they do not), on their
-- own back-off, never resubmitted.
CREATE OR REPLACE FUNCTION withdrawals.executor_work(p_limit integer)
RETURNS TABLE(withdrawal_id uuid, kind text, external_wallet_id text, provider_asset_code text, chain_family text,
    recipient text, amount_minor text, accounting_precision smallint, network_fee_minor text, provider_reference text,
    provider_status text, submitted_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT w.id,
           CASE WHEN w.status = 'RESERVED' THEN 'SUBMIT'
                WHEN w.status IN ('SUBMITTED','UNDER_REVIEW') AND w.provider_reference IS NOT NULL THEN 'LOOKUP'
                ELSE 'RECONCILE' END,
           pw.external_wallet_id, w.provider_asset_code, n.chain_family, w.recipient, w.amount_minor::text,
           a.accounting_precision, w.network_fee_minor::text, w.provider_reference, w.provider_status, w.submitted_at
    FROM payments.withdrawals w
    JOIN custody.provider_wallets pw ON pw.id = w.provider_wallet_id
    JOIN wallets.assets a ON a.id = w.asset_id
    JOIN wallets.networks n ON n.id = w.network_id
    WHERE w.environment = integrations.declared_environment()
      AND w.next_check_at <= clock_timestamp()
      AND (w.status IN ('RESERVED','SUBMITTED')
           OR (w.status = 'PENDING_RECONCILIATION' AND w.provider_reference IS NULL)
           OR (w.status = 'SUBMITTING' AND w.locked_until <= clock_timestamp())
           OR (w.status = 'UNDER_REVIEW' AND w.submitted_before AND withdrawals.recoverable_reason(w.status_reason)))
    ORDER BY w.next_check_at, w.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 50);
$$;

-- A submission answer's hash is provisional: it is kept only in canonical
-- form, as a candidate. A malformed one stays in the raw evidence only.
CREATE OR REPLACE FUNCTION withdrawals.record_submission(p_withdrawal uuid, p_lease uuid, p_result text,
    p_provider_reference text, p_provider_status text, p_transaction_hash text, p_explorer_url text,
    p_error_code text, p_evidence_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_recorded text;
    v_hash text;
BEGIN
    IF p_result IS NULL OR p_result NOT IN ('ACCEPTED','REFUSED','UNKNOWN')
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32
       OR (p_result = 'ACCEPTED' AND p_provider_reference IS NULL)
       OR NOT coalesce(p_error_code ~ '^[A-Z][A-Z0-9_]{1,63}$', true) THEN
        RAISE EXCEPTION 'invalid submission result' USING ERRCODE = 'WD001';
    END IF;
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'WD020';
    END IF;
    IF v_withdrawal.status <> 'SUBMITTING' OR v_withdrawal.lease_token IS DISTINCT FROM p_lease THEN
        RETURN 'LEASE_LOST';
    END IF;
    v_recorded := integrations.record_provider_submission(v_withdrawal.provider_operation_id, p_lease,
        CASE p_result WHEN 'ACCEPTED' THEN 'ACCEPTED' ELSE 'UNKNOWN' END, p_provider_reference,
        p_error_code, p_provider_status, p_evidence_sha256);
    IF v_recorded = 'LEASE_LOST' THEN
        RETURN 'LEASE_LOST';
    END IF;
    IF p_result = 'ACCEPTED' THEN
        v_hash := withdrawals.canonical_tx_hash((SELECT n.chain_family FROM wallets.networks n
                                                 WHERE n.id = v_withdrawal.network_id), p_transaction_hash);
        IF v_hash IS NOT NULL THEN
            INSERT INTO payments.withdrawal_hash_candidates(withdrawal_id, transaction_hash, source, evidence_sha256)
            VALUES (p_withdrawal, v_hash, 'SUBMISSION', p_evidence_sha256) ON CONFLICT DO NOTHING;
        END IF;
        UPDATE payments.withdrawals w SET status = 'SUBMITTED', status_reason = 'PROVIDER_ACCEPTED',
            lease_token = NULL, locked_until = NULL, provider_reference = p_provider_reference,
            provider_status = p_provider_status, transaction_hash = coalesce(w.transaction_hash, v_hash),
            explorer_url = coalesce(w.explorer_url, CASE WHEN v_hash IS NOT NULL AND p_explorer_url ~ '^https://[!-~]+$'
                                                              AND length(p_explorer_url) <= 512 THEN p_explorer_url END),
            provider_observed_at = clock_timestamp(),
            next_check_at = clock_timestamp() + interval '15 seconds', check_attempts = 0
        WHERE w.id = p_withdrawal;
        PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_SUBMITTED');
    ELSE
        UPDATE payments.withdrawals w SET status = 'PENDING_RECONCILIATION',
            status_reason = CASE p_result WHEN 'REFUSED' THEN 'PROVIDER_REFUSED' ELSE 'SUBMISSION_UNCERTAIN' END,
            lease_token = NULL, locked_until = NULL, provider_status = CASE p_result WHEN 'REFUSED' THEN 'refused' END,
            provider_observed_at = clock_timestamp(), next_check_at = clock_timestamp() + interval '60 seconds',
            check_attempts = 0
        WHERE w.id = p_withdrawal;
        PERFORM ledger.record_execution_state(v_withdrawal.reservation_id, 'UNKNOWN',
            'withdrawal-submission:' || p_withdrawal::text);
    END IF;
    PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_SUBMISSION_' || p_result, p_withdrawal, p_error_code, NULL);
    RETURN p_result;
END;
$$;

-- A provider status answer. Technical problems keep the withdrawal in
-- automatic lookups; only a valid hash with matching provider evidence moves
-- it to chain verification, and only an answered failure with no transaction
-- at all releases the reservation.
CREATE OR REPLACE FUNCTION withdrawals.record_provider_status(p_withdrawal uuid, p_result text, p_provider_status text,
    p_transaction_hash text, p_explorer_url text, p_provider_fee jsonb, p_evidence_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_family text;
    v_hash text;
    v_candidates boolean;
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
    IF NOT (v_withdrawal.status = 'SUBMITTED'
            OR (v_withdrawal.status = 'UNDER_REVIEW' AND v_withdrawal.provider_reference IS NOT NULL
                AND withdrawals.recoverable_reason(v_withdrawal.status_reason))) THEN
        RETURN v_withdrawal.status;
    END IF;
    INSERT INTO payments.withdrawal_provider_evidence(withdrawal_id,source,evidence_sha256,provider_reference,
        provider_status,transaction_hash,details)
    VALUES(p_withdrawal,'LOOKUP',p_evidence_sha256,v_withdrawal.provider_reference,p_provider_status,p_transaction_hash,
        coalesce(p_provider_fee,'null'::jsonb)) ON CONFLICT DO NOTHING;
    UPDATE payments.withdrawals w SET last_failure_code = NULL, last_failure_at = NULL WHERE w.id = p_withdrawal;
    SELECT n.chain_family INTO v_family FROM wallets.networks n WHERE n.id = v_withdrawal.network_id;
    IF p_transaction_hash IS NOT NULL THEN
        v_hash := withdrawals.canonical_tx_hash(v_family, p_transaction_hash);
        IF v_hash IS NULL THEN
            -- Not a transaction identity on this chain: kept as raw evidence
            -- only, never as the withdrawal's hash; lookups continue.
            PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'INDETERMINATE',
                p_provider_status, v_withdrawal.provider_reference, p_evidence_sha256, 'STATUS_LOOKUP');
            RETURN withdrawals.recover(p_withdrawal, 'SUBMITTED', 'PROVIDER_HASH_INVALID', 60, 3600);
        END IF;
        INSERT INTO payments.withdrawal_hash_candidates(withdrawal_id, transaction_hash, source, evidence_sha256)
        VALUES (p_withdrawal, v_hash, 'LOOKUP', p_evidence_sha256) ON CONFLICT DO NOTHING;
        IF v_withdrawal.transaction_hash IS NOT NULL AND v_withdrawal.transaction_hash <> v_hash THEN
            PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_HASH_SUPERSEDED', p_withdrawal, 'PROVIDER_HASH_CHANGED',
                jsonb_build_object('previous', v_withdrawal.transaction_hash, 'current', v_hash,
                    'evidence_sha256', encode(p_evidence_sha256, 'hex')));
        END IF;
    END IF;
    SELECT EXISTS (SELECT 1 FROM payments.withdrawal_hash_candidates c WHERE c.withdrawal_id = p_withdrawal)
    INTO v_candidates;
    UPDATE payments.withdrawals w SET status = 'SUBMITTED',
        provider_status = coalesce(p_provider_status, w.provider_status),
        provider_observed_at = clock_timestamp(), transaction_hash = coalesce(v_hash, w.transaction_hash),
        explorer_url = CASE WHEN v_hash IS NOT NULL AND p_explorer_url ~ '^https://[!-~]+$' AND length(p_explorer_url) <= 512
                            THEN p_explorer_url ELSE w.explorer_url END,
        provider_fee = coalesce(p_provider_fee->'fee', w.provider_fee)
    WHERE w.id = p_withdrawal;
    IF p_result = 'PROCESSING' OR (p_result = 'NOT_FOUND'
                                   AND v_withdrawal.submitted_at > clock_timestamp() - interval '10 minutes') THEN
        IF v_withdrawal.status = 'UNDER_REVIEW' THEN
            RETURN withdrawals.recover(p_withdrawal, 'SUBMITTED', 'PROVIDER_PROCESSING', 30, 900);
        END IF;
        PERFORM withdrawals.reschedule(p_withdrawal, 15 * (1 << least(v_withdrawal.check_attempts, 7)));
        RETURN 'SUBMITTED';
    END IF;
    IF p_result = 'NOT_FOUND' THEN
        -- The provider accepted this transfer and gave this reference: its
        -- absence from a lookup is not evidence that nothing was sent.
        RETURN withdrawals.recover(p_withdrawal, 'SUBMITTED', 'PROVIDER_REFERENCE_UNKNOWN', 300, 3600);
    END IF;
    IF p_result = 'SUCCEEDED' AND v_hash IS NULL THEN
        RETURN withdrawals.recover(p_withdrawal, 'SUBMITTED', 'PROVIDER_HASH_PENDING', 30, 900);
    END IF;
    IF p_result = 'FAILED' AND v_hash IS NULL AND NOT v_candidates THEN
        PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'FAILED',
            p_provider_status, v_withdrawal.provider_reference, p_evidence_sha256, 'STATUS_LOOKUP');
        SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal;
        PERFORM withdrawals.release_not_executed(v_withdrawal, 'onswitch:transaction:' || v_withdrawal.provider_reference,
            p_evidence_sha256, 'PROVIDER_FAILED');
        RETURN 'FAILED';
    END IF;
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal;
    IF p_result = 'SUCCEEDED' AND withdrawals.evidence_matches(v_withdrawal, p_provider_fee) IS NOT TRUE THEN
        -- Later provider evidence that matches the authorized transfer resumes it.
        RETURN withdrawals.recover(p_withdrawal, 'SUBMITTED', 'TRANSFER_EVIDENCE_MISMATCH', 120, 3600);
    END IF;
    -- A transaction exists: the chain verifier decides (success or failure).
    UPDATE payments.withdrawals w SET status = 'CONFIRMING',
        status_reason = CASE p_result WHEN 'SUCCEEDED' THEN 'PROVIDER_SUCCEEDED' ELSE 'PROVIDER_FAILED_WITH_HASH' END,
        -- A withdrawal in recovery keeps its back-off across the cycle.
        next_check_at = clock_timestamp(),
        check_attempts = CASE WHEN w.recovery_since IS NULL THEN 0 ELSE w.check_attempts END
    WHERE w.id = p_withdrawal;
    RETURN 'CONFIRMING';
END;
$$;

-- History reconciliation of a submission whose answer was lost. One
-- uncertain submission at a time leaves a provider wallet
-- (one_submission_per_provider_wallet), so a single unclaimed send of the
-- exact terms after it is that submission's candidate; it still settles only
-- through the provider's lookup by reference and chain evidence. Absence
-- proves nothing unless the history read was complete.
CREATE FUNCTION withdrawals.record_reconciliation(p_withdrawal uuid, p_matches text[], p_evidence_sha256 bytea,
    p_complete boolean)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_free text[];
BEGIN
    IF p_matches IS NULL OR cardinality(p_matches) > 100 OR p_evidence_sha256 IS NULL
       OR length(p_evidence_sha256) <> 32 OR p_complete IS NULL
       OR EXISTS (SELECT 1 FROM unnest(p_matches) m
                  WHERE m !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') THEN
        RAISE EXCEPTION 'invalid reconciliation result' USING ERRCODE = 'WD001';
    END IF;
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'WD020';
    END IF;
    IF v_withdrawal.provider_reference IS NOT NULL OR NOT v_withdrawal.submitted_before
       OR NOT (v_withdrawal.status = 'PENDING_RECONCILIATION'
               OR (v_withdrawal.status = 'UNDER_REVIEW' AND withdrawals.recoverable_reason(v_withdrawal.status_reason))) THEN
        RETURN v_withdrawal.status;
    END IF;
    UPDATE payments.withdrawals w SET last_failure_code = NULL, last_failure_at = NULL WHERE w.id = p_withdrawal;
    v_free := ARRAY(SELECT DISTINCT m FROM unnest(p_matches) m
                    WHERE NOT EXISTS (SELECT 1 FROM payments.withdrawals o
                                      WHERE o.provider_id = v_withdrawal.provider_id
                                        AND o.environment = v_withdrawal.environment
                                        AND o.provider_reference = m));
    IF cardinality(v_free) = 1 THEN
        UPDATE payments.withdrawals w SET status = 'SUBMITTED', status_reason = 'RECONCILED_REFERENCE',
            provider_reference = v_free[1], next_check_at = clock_timestamp(), check_attempts = 0
        WHERE w.id = p_withdrawal;
        PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'IN_PROGRESS',
            'reconciled', v_free[1], p_evidence_sha256, 'STATUS_LOOKUP');
        PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_RECONCILED', p_withdrawal, NULL,
            jsonb_build_object('provider_reference', v_free[1], 'complete_history', p_complete));
        RETURN 'SUBMITTED';
    ELSIF cardinality(v_free) > 1 THEN
        -- Several unclaimed sends fit: never chosen between. Escalated, and
        -- the history keeps being read (one may be claimed by its own
        -- withdrawal meanwhile).
        PERFORM withdrawals.recover(p_withdrawal, 'UNDER_REVIEW', 'AMBIGUOUS_PROVIDER_HISTORY', 300, 3600);
        UPDATE payments.withdrawals w SET escalated_at = coalesce(w.escalated_at, clock_timestamp())
        WHERE w.id = p_withdrawal;
        RETURN 'UNDER_REVIEW';
    END IF;
    -- An explicit refusal is the evidence of non-execution; a complete
    -- history read must agree before the reservation is released.
    IF v_withdrawal.provider_status = 'refused' AND p_complete
       AND v_withdrawal.submitted_at <= clock_timestamp() - interval '10 minutes' THEN
        PERFORM withdrawals.release_not_executed(v_withdrawal, 'onswitch:refused-and-absent:' || p_withdrawal::text,
            p_evidence_sha256, 'PROVIDER_REFUSED');
        RETURN 'FAILED';
    END IF;
    IF v_withdrawal.submitted_at <= clock_timestamp() - interval '30 minutes' THEN
        RETURN withdrawals.recover(p_withdrawal, 'UNDER_REVIEW', 'SUBMISSION_UNRESOLVED', 300, 3600);
    END IF;
    PERFORM withdrawals.reschedule(p_withdrawal, 120);
    RETURN v_withdrawal.status;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.record_reconciliation(uuid,text[],bytea,boolean) FROM PUBLIC;

-- The earlier form cannot say whether the history read was complete, so it
-- is treated as incomplete: it can link a reference, never release.
CREATE OR REPLACE FUNCTION withdrawals.record_reconciliation(p_withdrawal uuid, p_matches text[], p_evidence_sha256 bytea)
RETURNS text
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT withdrawals.record_reconciliation(p_withdrawal, p_matches, p_evidence_sha256, false);
$$;

-- Chain verification of the candidate under verification. Anything short of
-- a final, exact, provider-corroborated transfer goes back to provider
-- lookups on the back-off. Only a chain transfer that is somebody else's
-- deposit stays with an investigator.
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
    v_reason text;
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
    UPDATE payments.withdrawals w SET last_failure_code = NULL, last_failure_at = NULL WHERE w.id = p_withdrawal;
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
        v_reason := CASE p_result WHEN 'CONFIRMED' THEN 'PROVIDER_CHAIN_CONTRADICTION'
            WHEN 'FAILED' THEN 'PROVIDER_CHAIN_CONTRADICTION' WHEN 'MISMATCH' THEN 'CHAIN_TRANSFER_MISMATCH'
            ELSE 'CHAIN_TRANSACTION_MISSING' END;
        PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_CHAIN_UNSETTLED', p_withdrawal, v_reason,
            jsonb_build_object('result', p_result, 'transaction_hash', v_withdrawal.transaction_hash,
                'evidence_reference', p_evidence_reference));
        RETURN withdrawals.recover(p_withdrawal, 'SUBMITTED', v_reason, 120, 3600);
    END IF;
    -- Also covers an operator recheck and a withdrawal already CONFIRMING at upgrade.
    IF NOT EXISTS (SELECT 1 FROM payments.withdrawal_provider_evidence e WHERE e.withdrawal_id=p_withdrawal
        AND e.source='LOOKUP' AND e.provider_status='successful'
        AND withdrawals.canonical_tx_hash((SELECT n.chain_family FROM wallets.networks n WHERE n.id=v_withdrawal.network_id),
            e.transaction_hash)=v_withdrawal.transaction_hash
        AND withdrawals.evidence_matches(v_withdrawal,e.details)) THEN
        RETURN withdrawals.recover(p_withdrawal, 'SUBMITTED', 'TRANSFER_EVIDENCE_MISMATCH', 120, 3600);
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
        -- A genuine contradiction: this exact transfer is recorded as another
        -- customer's deposit. Held for an investigator, reservation intact.
        UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = 'CHAIN_TRANSFER_IS_A_DEPOSIT',
            escalated_at = coalesce(w.escalated_at, clock_timestamp())
        WHERE w.id = p_withdrawal;
        PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_HELD', p_withdrawal, 'CHAIN_TRANSFER_IS_A_DEPOSIT',
            jsonb_build_object('evidence_reference', p_evidence_reference));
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

-- ---------------------------------------------------------------------------
-- Payment orders: funding coordination, investigation and delivery
-- ---------------------------------------------------------------------------

ALTER TABLE payments.payment_orders
    ADD COLUMN resume_status text CHECK (resume_status IS NULL OR resume_status IN ('AWAITING_PAYMENT','PROCESSING'));
CREATE INDEX payment_orders_followed ON payments.payment_orders(next_check_at) WHERE status IN ('FUNDING','SETTLING');

-- A late provider record is kept once per status and transaction hash, so a
-- corrected hash under an unchanged status is still recorded and acted on.
ALTER TABLE payments.payment_late_records DROP CONSTRAINT payment_late_records_order_id_provider_status_key;
CREATE UNIQUE INDEX payment_late_records_identity ON payments.payment_late_records(order_id, provider_status,
    coalesce(provider_hash, ''));

-- Held reasons the payment worker keeps investigating with the provider.
CREATE FUNCTION withdrawals.order_investigable(p_reason text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT coalesce(p_reason IN ('INITIATION_UNRESOLVED','DECLARED_PAYMENT_UNRECOGNIZED','PROVIDER_STATUS_REVERTED',
        'PROVIDER_RECORD_MISSING','PROVIDER_STATE_UNEXPECTED','FUNDING_UNDER_REVIEW'), false);
$$;

-- The order follows its funding transfer in every state. Technical
-- uncertainty of the transfer keeps the order FUNDING; only a funding
-- transfer held for a genuine contradiction holds the order. A funding
-- transfer that executes after the order ended opens the refund case: the
-- provider returns funds to the refund address, and nothing is recreated.
CREATE OR REPLACE FUNCTION withdrawals.follow_funding() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
    v_refund uuid;
    v_evidence bytea;
BEGIN
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = NEW.payment_order_id FOR UPDATE;
    IF NOT FOUND OR v_order.status = 'COMPLETED' THEN
        RETURN NULL;
    END IF;
    IF v_order.status IN ('FAILED','CANCELLED','EXPIRED') THEN
        IF NEW.status = 'COMPLETED' AND OLD.status IS DISTINCT FROM 'COMPLETED' THEN
            -- The refund case cites the provider's own record of the transfer.
            SELECT e.evidence_sha256 INTO v_evidence FROM payments.withdrawal_provider_evidence e
            WHERE e.withdrawal_id = NEW.id ORDER BY e.observed_at DESC, e.source LIMIT 1;
            IF v_evidence IS NOT NULL THEN
                v_refund := withdrawals.open_refund(v_order.id, 'FUNDED_AFTER_ORDER_ENDED', v_evidence);
            END IF;
            PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_FUNDED_AFTER_END', v_order.id, v_order.status,
                jsonb_build_object('funding_withdrawal_id', NEW.id, 'refund_id', v_refund));
        END IF;
        RETURN NULL;
    END IF;
    IF NEW.status = 'COMPLETED' AND v_order.status IN ('FUNDING','UNDER_REVIEW') THEN
        UPDATE payments.payment_orders o SET status = 'PROCESSING', status_reason = 'FUNDED',
            next_check_at = clock_timestamp(), check_attempts = 0
        WHERE o.id = v_order.id;
        PERFORM withdrawals.order_publish(v_order.id, 'PAYMENT_PROCESSING');
    ELSIF NEW.status IN ('FAILED','CANCELLED') THEN
        UPDATE payments.payment_orders o SET status = 'FAILED', status_reason = 'FUNDING_NOT_EXECUTED',
            completed_at = clock_timestamp()
        WHERE o.id = v_order.id;
        UPDATE payments.developer_fees f SET status = 'NOT_EARNED', status_reason = 'FUNDING_NOT_EXECUTED',
            updated_at = clock_timestamp()
        WHERE f.order_id = v_order.id AND f.status = 'AUTHORIZED';
        PERFORM withdrawals.order_publish(v_order.id, 'PAYMENT_FAILED');
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_FAILED', v_order.id, 'FUNDING_NOT_EXECUTED',
            jsonb_build_object('funding_withdrawal_id', NEW.id, 'funding_status', NEW.status));
    ELSIF NEW.status = 'UNDER_REVIEW' AND NOT withdrawals.recoverable_reason(NEW.status_reason)
          AND v_order.status = 'FUNDING' THEN
        UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'FUNDING_UNDER_REVIEW'
        WHERE o.id = v_order.id;
    ELSIF NEW.status IN ('RESERVED','SUBMITTED','CONFIRMING','PENDING_RECONCILIATION','UNDER_REVIEW') THEN
        IF v_order.status = 'UNDER_REVIEW' AND v_order.status_reason = 'FUNDING_UNDER_REVIEW' THEN
            UPDATE payments.payment_orders o SET status = 'FUNDING', status_reason = 'FUNDING_SUBMITTED'
            WHERE o.id = v_order.id;
        END IF;
        UPDATE payments.payment_orders o SET status_reason = CASE
                WHEN NEW.status IN ('PENDING_RECONCILIATION','UNDER_REVIEW') THEN 'FUNDING_RECOVERING'
                ELSE 'FUNDING_SUBMITTED' END
        WHERE o.id = v_order.id AND o.status = 'FUNDING';
    END IF;
    RETURN NULL;
END;
$$;

-- Applies the funding rule to an order held before this release.
CREATE FUNCTION withdrawals.resync_funding(p_order uuid) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
    v_funding payments.withdrawals%ROWTYPE;
BEGIN
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE SKIP LOCKED;
    IF NOT FOUND OR v_order.status <> 'UNDER_REVIEW' OR v_order.status_reason <> 'FUNDING_UNDER_REVIEW' THEN
        RETURN NULL;
    END IF;
    SELECT * INTO v_funding FROM payments.withdrawals w WHERE w.id = v_order.funding_withdrawal_id;
    IF NOT FOUND OR (v_funding.status = 'UNDER_REVIEW' AND NOT withdrawals.recoverable_reason(v_funding.status_reason)) THEN
        RETURN v_order.status;
    END IF;
    IF v_funding.status IN ('COMPLETED','FAILED','CANCELLED') THEN
        -- The trigger missed nothing for these; replay its rule once.
        UPDATE payments.payment_orders o SET status = CASE WHEN v_funding.status = 'COMPLETED' THEN 'PROCESSING' ELSE 'FAILED' END,
            status_reason = CASE WHEN v_funding.status = 'COMPLETED' THEN 'FUNDED' ELSE 'FUNDING_NOT_EXECUTED' END,
            completed_at = CASE WHEN v_funding.status = 'COMPLETED' THEN NULL ELSE clock_timestamp() END,
            next_check_at = clock_timestamp(), check_attempts = 0
        WHERE o.id = p_order;
        IF v_funding.status <> 'COMPLETED' THEN
            UPDATE payments.developer_fees f SET status = 'NOT_EARNED', status_reason = 'FUNDING_NOT_EXECUTED',
                updated_at = clock_timestamp()
            WHERE f.order_id = p_order AND f.status = 'AUTHORIZED';
        END IF;
    ELSE
        UPDATE payments.payment_orders o SET status = 'FUNDING', status_reason = 'FUNDING_RECOVERING',
            next_check_at = clock_timestamp()
        WHERE o.id = p_order;
    END IF;
    PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_FUNDING_RESYNCED', p_order, v_funding.status,
        jsonb_build_object('funding_withdrawal_id', v_funding.id, 'funding_reason', v_funding.status_reason));
    RETURN v_order.status;
END;
$$;

-- The credited deposits that can settle a delivery. A delivery settles only
-- when exactly one qualifies; several are never chosen between.
CREATE FUNCTION withdrawals.delivery_candidates(p_order uuid) RETURNS uuid[]
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT coalesce(array_agg(d.id ORDER BY d.id), '{}') FROM payments.payment_orders o
    JOIN payments.payment_quotes q ON q.id = o.quote_id
    JOIN payments.deposits d ON d.user_id = o.user_id AND d.blockchain_tx_hash = o.provider_hash
         AND d.asset_network_id = q.destination_asset_network_id AND d.status = 'CREDITED'
         AND (o.delivered_amount_minor IS NULL OR d.amount_minor = o.delivered_amount_minor)
    WHERE o.id = p_order AND o.status = 'SETTLING' AND o.provider_hash IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM payments.payment_orders x WHERE x.settlement_deposit_id = d.id)
      AND NOT EXISTS (SELECT 1 FROM payments.payment_refund_deposits l WHERE l.deposit_id = d.id);
$$;

CREATE OR REPLACE FUNCTION withdrawals.delivery_deposit(p_order uuid) RETURNS uuid
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE WHEN cardinality(x.ids) = 1 THEN x.ids[1] END FROM withdrawals.delivery_candidates(p_order) AS x(ids);
$$;

-- A settling delivery: a hash reported after completion is adopted (once)
-- and handed to the deposit pipeline, which credits on chain evidence; the
-- order settles on exactly one matching credit.
CREATE FUNCTION withdrawals.follow_delivery(p_order uuid, p_answer jsonb, p_sha256 bytea) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
    v_quote payments.payment_quotes%ROWTYPE;
    v_destination record;
    v_hash text;
    v_candidates uuid[];
BEGIN
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE;
    IF v_order.status <> 'SETTLING' THEN
        RETURN v_order.status;
    END IF;
    SELECT * INTO v_quote FROM payments.payment_quotes q WHERE q.id = v_order.quote_id;
    SELECT an.network_id, n.chain_family INTO v_destination FROM wallets.asset_networks an
    JOIN wallets.networks n ON n.id = an.network_id
    WHERE an.id = coalesce(v_quote.destination_asset_network_id, v_quote.source_asset_network_id);
    UPDATE payments.payment_orders o SET last_evidence_sha256 = p_sha256 WHERE o.id = p_order;
    IF v_order.provider_hash IS NULL THEN
        v_hash := deposits.canonical_tx_hash(v_destination.chain_family, p_answer ->> 'hash');
        IF v_hash IS NOT NULL THEN
            UPDATE payments.payment_orders o SET provider_hash = v_hash, status_reason = 'AWAITING_DELIVERY_CREDIT'
            WHERE o.id = p_order;
            PERFORM deposits.request_chain_recovery(v_destination.network_id, v_hash,
                (SELECT a.address FROM wallets.wallet_addresses a
                 WHERE a.wallet_profile_id = (SELECT w.id FROM wallets.wallet_profiles w JOIN wallets.asset_networks an
                                                ON an.asset_id = w.asset_id
                                              WHERE w.user_id = v_order.user_id AND an.id = v_quote.destination_asset_network_id)
                   AND a.asset_network_id = v_quote.destination_asset_network_id AND a.status = 'ACTIVE'
                 ORDER BY a.created_at LIMIT 1),
                'PAYMENT_ORDER', NULL);
            PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_DELIVERY_HASH_RECORDED', p_order, NULL,
                jsonb_build_object('transaction_hash', v_hash, 'evidence_sha256', encode(p_sha256, 'hex')));
        END IF;
    END IF;
    v_candidates := withdrawals.delivery_candidates(p_order);
    IF cardinality(v_candidates) = 1 THEN
        RETURN withdrawals.settle_order(p_order, v_candidates[1], 'DELIVERY_CREDITED');
    ELSIF cardinality(v_candidates) > 1 AND v_order.status_reason IS DISTINCT FROM 'DELIVERY_AMBIGUOUS' THEN
        UPDATE payments.payment_orders o SET status_reason = 'DELIVERY_AMBIGUOUS' WHERE o.id = p_order;
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_DELIVERY_AMBIGUOUS', p_order, NULL,
            jsonb_build_object('deposits', to_jsonb(v_candidates)));
    END IF;
    RETURN 'SETTLING';
END;
$$;

CREATE OR REPLACE FUNCTION withdrawals.order_check_delay(p_status text, p_reason text, p_attempts integer,
    p_declared_at timestamptz) RETURNS interval
LANGUAGE sql VOLATILE SET search_path = pg_catalog, pg_temp AS $$
    SELECT make_interval(secs => d.base * (1 + random() * 0.2)) FROM (SELECT CASE
        WHEN p_status IN ('CANCELLED','EXPIRED') THEN 3600
        WHEN p_status = 'UNDER_REVIEW'
             AND p_reason IN ('DECLARED_PAYMENT_UNRECOGNIZED','PROVIDER_STATUS_REVERTED') THEN
            CASE WHEN p_declared_at < clock_timestamp() - interval '7 days' THEN 21600
                 ELSE least(60 * (1 << least(p_attempts, 5)), 1800) END
        WHEN p_status = 'UNDER_REVIEW' AND p_reason IN ('PROVIDER_RECORD_MISSING','PROVIDER_STATE_UNEXPECTED') THEN
            least(120 * (1 << least(p_attempts, 5)), 3600)
        WHEN p_status = 'UNDER_REVIEW' THEN 3600
        WHEN p_status = 'FUNDING' THEN least(60 * (1 << least(p_attempts, 4)), 900)
        WHEN p_status = 'SETTLING' THEN least(30 * (1 << least(p_attempts, 6)), 1800)
        WHEN p_declared_at IS NOT NULL AND p_status IN ('AWAITING_PAYMENT','PROCESSING') THEN
            CASE WHEN p_declared_at > clock_timestamp() - interval '10 minutes' THEN 10
                 WHEN p_declared_at > clock_timestamp() - interval '1 hour' THEN 30
                 WHEN p_declared_at > clock_timestamp() - interval '6 hours' THEN 60
                 ELSE least(120 * (1 << least(p_attempts, 3)), 900) END
        WHEN p_status = 'PROCESSING' OR p_reason = 'PROVIDER_PROCESSING' THEN
            CASE WHEN p_attempts < 120 THEN least(15 * (1 << least(p_attempts, 2)), 60) ELSE 300 END
        ELSE least(20 * (1 << least(p_attempts, 5)), 600) END AS base) d;
$$;

CREATE OR REPLACE FUNCTION withdrawals.record_payment_status(p_order uuid, p_result text, p_answer jsonb, p_sha256 bytea)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
    v_status text := upper(p_answer ->> 'status');
    v_hash text := p_answer ->> 'hash';
    v_recipient text;
    v_network uuid;
    v_family text;
    v_late uuid;
BEGIN
    IF p_result IS NULL OR p_result NOT IN ('FOUND','NOT_FOUND') OR p_sha256 IS NULL OR length(p_sha256) <> 32
       OR (p_result = 'FOUND' AND (p_answer IS NULL OR v_status IS NULL OR v_status !~ '^[A-Z_]{1,32}$')) THEN
        RAISE EXCEPTION 'invalid status result' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown order' USING ERRCODE = 'PY013';
    END IF;
    IF p_result = 'FOUND' AND lower(p_answer ->> 'reference') IS DISTINCT FROM v_order.provider_reference::text THEN
        RAISE EXCEPTION 'the status belongs to another payment' USING ERRCODE = 'PY001';
    END IF;

    -- A finished order is never funded, completed or reopened by a late
    -- record: the record is kept for review, and a late on-ramp or
    -- conversion delivery is queued for the deposit pipeline, which credits
    -- the customer's own address on chain evidence.
    IF v_order.status IN ('CANCELLED','EXPIRED') THEN
        IF p_result = 'FOUND' AND (v_order.status = 'CANCELLED' OR v_status <> 'AWAITING_DEPOSIT') THEN
            INSERT INTO payments.payment_late_records(order_id, order_status, provider_status, provider_hash,
                evidence_sha256)
            VALUES (p_order, v_order.status, v_status,
                    CASE WHEN v_hash ~ '^[!-~]{1,128}$' THEN v_hash END, p_sha256)
            ON CONFLICT DO NOTHING
            RETURNING id INTO v_late;
            IF v_late IS NOT NULL THEN
                PERFORM withdrawals.order_publish(p_order, 'PAYMENT_LATE_PROVIDER_RECORD');
                PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_LATE_PROVIDER_RECORD', p_order, v_status,
                    jsonb_build_object('late_record_id', v_late, 'evidence_sha256', encode(p_sha256, 'hex')));
                IF v_status = 'COMPLETED' AND v_order.operation_type IN ('ONRAMP','CONVERSION') THEN
                    SELECT an.network_id, n.chain_family, a.address INTO v_network, v_family, v_recipient
                    FROM payments.payment_quotes q
                    JOIN wallets.asset_networks an ON an.id = q.destination_asset_network_id
                    JOIN wallets.networks n ON n.id = an.network_id
                    LEFT JOIN LATERAL (SELECT wa.address FROM wallets.wallet_addresses wa
                                       JOIN wallets.wallet_profiles wp ON wp.id = wa.wallet_profile_id
                                       WHERE wp.user_id = v_order.user_id AND wa.asset_network_id = an.id
                                         AND wa.status = 'ACTIVE'
                                       ORDER BY wa.created_at LIMIT 1) a ON true
                    WHERE q.id = v_order.quote_id;
                    IF v_hash IS NOT NULL AND v_recipient IS NOT NULL THEN
                        PERFORM deposits.request_chain_recovery(v_network, v_hash, v_recipient, 'PAYMENT_ORDER', NULL);
                    END IF;
                END IF;
            END IF;
        END IF;
        RETURN v_order.status;
    END IF;

    IF v_order.status = 'INITIATION_UNKNOWN'
       OR (v_order.status = 'UNDER_REVIEW' AND v_order.status_reason = 'INITIATION_UNRESOLVED') THEN
        IF p_result = 'NOT_FOUND' THEN
            IF v_order.status = 'INITIATION_UNKNOWN' AND v_order.check_attempts >= 12
               AND v_order.created_at <= clock_timestamp() - interval '2 hours' THEN
                UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'INITIATION_UNRESOLVED',
                    last_evidence_sha256 = p_sha256, next_check_at = clock_timestamp() + interval '1 hour'
                WHERE o.id = p_order;
                PERFORM withdrawals.order_publish(p_order, 'PAYMENT_UNDER_REVIEW');
                PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_INITIATION_UNRESOLVED', p_order,
                    'INITIATION_UNRESOLVED', jsonb_build_object('lookups', v_order.check_attempts,
                        'evidence_sha256', encode(p_sha256, 'hex')));
                RETURN 'UNDER_REVIEW';
            END IF;
            RETURN v_order.status;
        END IF;
        -- The provider created it (perhaps after an earlier absence): it
        -- proceeds exactly once, under the quoted terms only.
        IF v_order.status = 'UNDER_REVIEW' THEN
            PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_PROVIDER_RECORD_FOUND_LATE', p_order, v_status,
                jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex')));
        END IF;
        RETURN withdrawals.apply_initiation(p_order, p_answer, p_sha256);
    END IF;
    -- DEC-062: while the funding transfer is unresolved, provider lookups are
    -- evidence only; the funding transfer's outcome moves the order.
    IF v_order.status = 'FUNDING'
       OR (v_order.status = 'UNDER_REVIEW' AND v_order.status_reason = 'FUNDING_UNDER_REVIEW') THEN
        IF p_result = 'FOUND' THEN
            UPDATE payments.payment_orders o SET provider_status = left(v_status, 32), last_evidence_sha256 = p_sha256
            WHERE o.id = p_order;
        END IF;
        RETURN v_order.status;
    END IF;
    -- DEC-062: a provider record that was missing or in an unknown state is
    -- followed again once it shows a known state, under the original terms.
    IF v_order.status = 'UNDER_REVIEW' AND v_order.status_reason IN ('PROVIDER_RECORD_MISSING','PROVIDER_STATE_UNEXPECTED') THEN
        IF p_result = 'NOT_FOUND'
           OR v_status NOT IN ('AWAITING_DEPOSIT','PROCESSING','SCHEDULED','COMPLETED','FAILED','REVERSED') THEN
            RETURN v_order.status;
        END IF;
        -- Orders held before this release carry no resume state: an on-ramp
        -- the provider still awaits is awaiting payment; every other order
        -- was funded (or paid) before it was held.
        UPDATE payments.payment_orders o SET status = coalesce(o.resume_status,
                CASE WHEN o.operation_type = 'ONRAMP' AND v_status = 'AWAITING_DEPOSIT'
                     THEN 'AWAITING_PAYMENT' ELSE 'PROCESSING' END),
            status_reason = 'PROVIDER_RECORD_RECOVERED', resume_status = NULL, check_attempts = 0
        WHERE o.id = p_order;
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_PROVIDER_RECORD_RECOVERED', p_order,
            v_order.status_reason, jsonb_build_object('provider_status', v_status,
                'evidence_sha256', encode(p_sha256, 'hex')));
        RETURN withdrawals.record_payment_status(p_order, p_result, p_answer, p_sha256);
    END IF;
    -- DEC-062: a settling delivery keeps being followed until it is credited.
    IF v_order.status = 'SETTLING' THEN
        IF p_result = 'FOUND' THEN
            RETURN withdrawals.follow_delivery(p_order, p_answer, p_sha256);
        END IF;
        RETURN v_order.status;
    END IF;
    IF p_result = 'NOT_FOUND' THEN
        IF v_order.status IN ('AWAITING_PAYMENT','PROCESSING')
           AND v_order.initiated_at < clock_timestamp() - interval '1 hour' THEN
            UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_RECORD_MISSING', resume_status = o.status,
                last_evidence_sha256 = p_sha256
            WHERE o.id = p_order;
            PERFORM withdrawals.order_publish(p_order, 'PAYMENT_UNDER_REVIEW');
            RETURN 'UNDER_REVIEW';
        END IF;
        RETURN v_order.status;
    END IF;
    UPDATE payments.payment_orders o SET provider_status = left(v_status, 32), last_evidence_sha256 = p_sha256
    WHERE o.id = p_order;
    -- DEC-059: an on-ramp held because the customer reported paying, or
    -- because the provider went back to awaiting a deposit, still settles
    -- only on the provider's completion and the deposit pipeline's credit;
    -- a provider failure ends it (the provider alone returns naira).
    IF v_order.status = 'UNDER_REVIEW'
       AND v_order.status_reason IN ('DECLARED_PAYMENT_UNRECOGNIZED','PROVIDER_STATUS_REVERTED') THEN
        IF v_status = 'COMPLETED' THEN
            PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_COMPLETED_AFTER_REVIEW', p_order, v_status,
                jsonb_build_object('held_for', v_order.status_reason, 'evidence_sha256', encode(p_sha256, 'hex')));
            RETURN withdrawals.complete_order(p_order, p_answer, p_sha256);
        ELSIF v_status IN ('FAILED','REVERSED') THEN
            UPDATE payments.payment_orders o SET status = 'FAILED', status_reason = 'PROVIDER_FAILED_AFTER_DECLARATION',
                completed_at = clock_timestamp()
            WHERE o.id = p_order;
            UPDATE payments.developer_fees f SET status = 'NOT_EARNED', status_reason = 'PROVIDER_FAILED',
                updated_at = clock_timestamp()
            WHERE f.order_id = p_order AND f.status = 'AUTHORIZED';
            PERFORM withdrawals.order_publish(p_order, 'PAYMENT_FAILED');
            PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_FAILED', p_order, 'PROVIDER_FAILED_AFTER_DECLARATION',
                jsonb_build_object('provider_status', v_status, 'evidence_sha256', encode(p_sha256, 'hex')));
            RETURN 'FAILED';
        END IF;
        RETURN v_order.status;
    END IF;
    IF v_order.status NOT IN ('AWAITING_PAYMENT','PROCESSING') THEN
        RETURN v_order.status;
    END IF;
    IF v_status = 'COMPLETED' THEN
        RETURN withdrawals.complete_order(p_order, p_answer, p_sha256);
    ELSIF v_status IN ('FAILED','REVERSED') THEN
        IF v_order.status = 'AWAITING_PAYMENT' THEN
            -- Failed before any funds reached the provider.
            PERFORM withdrawals.end_unfunded_order(p_order, 'FAILED', 'PROVIDER_FAILED');
            RETURN 'FAILED';
        END IF;
        -- Failed after funding: the provider returns funded stablecoins to the
        -- refund address (the customer's own custodial address); the deposit
        -- pipeline credits them and the refund case tracks them. An on-ramp's
        -- customer paid NGN to the provider, which alone can return it.
        UPDATE payments.payment_orders o SET status = 'FAILED',
            status_reason = CASE WHEN o.operation_type = 'ONRAMP' THEN 'PROVIDER_FAILED_AFTER_PAYMENT'
                                 ELSE 'PROVIDER_FAILED_REFUND_EXPECTED' END,
            completed_at = clock_timestamp()
        WHERE o.id = p_order;
        UPDATE payments.developer_fees f SET status = 'NOT_EARNED', status_reason = 'PROVIDER_FAILED',
            updated_at = clock_timestamp()
        WHERE f.order_id = p_order AND f.status = 'AUTHORIZED';
        IF v_order.operation_type <> 'ONRAMP' THEN
            PERFORM withdrawals.open_refund(p_order, v_status, p_sha256);
        END IF;
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_FAILED');
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_FAILED', p_order, 'PROVIDER_FAILED',
            jsonb_build_object('provider_status', v_status, 'evidence_sha256', encode(p_sha256, 'hex')));
        RETURN 'FAILED';
    ELSIF v_status IN ('PROCESSING','SCHEDULED') AND v_order.status = 'AWAITING_PAYMENT' THEN
        -- DEC-059: an on-ramp's provider PROCESSING is not proof that the
        -- bank transfer arrived (production: PROCESSING after a confirmation
        -- request, then AWAITING_DEPOSIT again). The order keeps awaiting
        -- payment and does not expire while the provider processes; only a
        -- completion, credited by the deposit pipeline, moves it on.
        IF v_order.status_reason IS DISTINCT FROM 'PROVIDER_PROCESSING' THEN
            UPDATE payments.payment_orders o SET status_reason = 'PROVIDER_PROCESSING', check_attempts = 0,
                next_check_at = clock_timestamp() + interval '15 seconds'
            WHERE o.id = p_order;
            PERFORM withdrawals.order_publish(p_order, 'PAYMENT_PROVIDER_PROCESSING');
            PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_PROVIDER_PROCESSING', p_order, v_status,
                jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex')));
        END IF;
        RETURN 'AWAITING_PAYMENT';
    ELSIF v_status = 'AWAITING_DEPOSIT' AND v_order.status = 'PROCESSING' AND v_order.operation_type = 'ONRAMP' THEN
        -- An on-ramp an earlier release moved to PROCESSING on the provider's
        -- word alone, now awaiting a deposit again: held and watched.
        UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_STATUS_REVERTED',
            check_attempts = 0, next_check_at = clock_timestamp() + interval '60 seconds'
        WHERE o.id = p_order;
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_UNDER_REVIEW');
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_PROVIDER_STATUS_REVERTED', p_order, v_status,
            jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex')));
        RETURN 'UNDER_REVIEW';
    ELSIF v_status = 'AWAITING_DEPOSIT' AND v_order.status = 'AWAITING_PAYMENT'
          AND v_order.instructions_expire_at < clock_timestamp() - interval '30 minutes'
          AND EXISTS (SELECT 1 FROM payments.payment_declarations d WHERE d.order_id = p_order) THEN
        -- DEC-059: the customer reported paying. Expired instructions are not
        -- proof that nothing was sent: the order is held for investigation
        -- and watched, its fee still only authorized, never expired.
        UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'DECLARED_PAYMENT_UNRECOGNIZED',
            check_attempts = 0, next_check_at = clock_timestamp() + interval '60 seconds'
        WHERE o.id = p_order;
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_UNDER_REVIEW');
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_DECLARED_UNRECOGNIZED', p_order, v_status,
            jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex')));
        RETURN 'UNDER_REVIEW';
    ELSIF v_status = 'AWAITING_DEPOSIT' AND v_order.status = 'AWAITING_PAYMENT'
          AND v_order.instructions_expire_at < clock_timestamp() - interval '30 minutes' THEN
        -- The customer may still pay late: the provider record is watched
        -- for a week, and a late payment is recorded, never completed here.
        UPDATE payments.payment_orders o SET status = 'EXPIRED', status_reason = 'PAYMENT_NOT_RECEIVED',
            completed_at = clock_timestamp(), watch_until = clock_timestamp() + interval '7 days',
            next_check_at = clock_timestamp() + interval '1 hour'
        WHERE o.id = p_order;
        UPDATE payments.developer_fees f SET status = 'NOT_EARNED', status_reason = 'PAYMENT_NOT_RECEIVED',
            updated_at = clock_timestamp()
        WHERE f.order_id = p_order AND f.status = 'AUTHORIZED';
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_EXPIRED');
        RETURN 'EXPIRED';
    ELSIF v_status = 'AWAITING_DEPOSIT' AND v_order.status = 'AWAITING_PAYMENT'
          AND v_order.status_reason = 'PROVIDER_PROCESSING' THEN
        UPDATE payments.payment_orders o SET status_reason = 'PROVIDER_STATUS_REVERTED' WHERE o.id = p_order;
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_PROVIDER_STATUS_REVERTED');
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_PROVIDER_STATUS_REVERTED', p_order, v_status,
            jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex')));
        RETURN 'AWAITING_PAYMENT';
    ELSIF v_status NOT IN ('AWAITING_DEPOSIT','PROCESSING','SCHEDULED') THEN
        UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_STATE_UNEXPECTED', resume_status = o.status
        WHERE o.id = p_order;
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_UNDER_REVIEW');
        RETURN 'UNDER_REVIEW';
    END IF;
    RETURN v_order.status;
END;
$$;

CREATE OR REPLACE FUNCTION withdrawals.payment_order_work(p_limit integer, p_lease_seconds integer)
RETURNS TABLE(order_id uuid, lease uuid, action text, instruction jsonb)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_environment text := integrations.declared_environment();
    v_row record;
    v_quote payments.payment_quotes%ROWTYPE;
    v_route record;
    v_to record;
    v_beneficiary payments.bank_beneficiaries%ROWTYPE;
    v_name text;
    v_lease uuid;
    v_count integer := 0;
    v_amount text;
    v_instruction jsonb;
    v_recipient record;
    v_refund uuid;
BEGIN
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_lease_seconds IS NULL
       OR p_lease_seconds NOT BETWEEN 5 AND 600 THEN
        RAISE EXCEPTION 'invalid work request' USING ERRCODE = 'PY001';
    END IF;
    SELECT NULL::uuid AS recipient_id, NULL::text AS address INTO v_recipient;
    UPDATE payments.payment_orders o SET status = 'INITIATION_UNKNOWN', status_reason = 'INITIATION_ANSWER_LOST',
        lease_token = NULL, locked_until = NULL, next_check_at = clock_timestamp()
    WHERE o.status = 'INITIATING' AND o.locked_until <= clock_timestamp();
    -- DEC-062: an order parked as FUNDING_UNDER_REVIEW only because its funding
    -- transfer was uncertain goes back to FUNDING; the funding transfer's own
    -- recovery decides it.
    PERFORM withdrawals.resync_funding(o.id) FROM payments.payment_orders o
    WHERE o.status = 'UNDER_REVIEW' AND o.status_reason = 'FUNDING_UNDER_REVIEW';
    -- A finished order's watch for late provider records ends after its window.
    UPDATE payments.payment_orders o SET watch_until = NULL
    WHERE o.watch_until IS NOT NULL AND o.watch_until <= clock_timestamp();
    -- A refund nothing has been linked to within its window is overdue and
    -- goes to investigation (it stays open across reconciliation periods).
    FOR v_refund IN
        UPDATE payments.payment_refunds r SET status = 'OVERDUE', status_reason = 'NO_LINKED_REFUND',
            updated_at = clock_timestamp()
        WHERE r.status = 'EXPECTED' AND r.due_at <= clock_timestamp()
        RETURNING r.id
    LOOP
        PERFORM withdrawals.refund_publish(v_refund, 'PAYMENT_REFUND_OVERDUE');
    END LOOP;
    UPDATE payments.payment_orders o SET next_check_at = clock_timestamp()
    WHERE (o.status IN ('INITIATION_UNKNOWN','AWAITING_PAYMENT','PROCESSING','FUNDING')
               OR (o.status = 'SETTLING' AND o.settlement_deposit_id IS NULL)
           OR (o.status = 'UNDER_REVIEW' AND withdrawals.order_investigable(o.status_reason))
           OR o.watch_until IS NOT NULL)
      AND o.next_check_at > clock_timestamp()
      AND EXISTS (SELECT 1 FROM integrations.webhook_events e
                  WHERE e.operation_reference = o.provider_reference::text AND e.signature_verified
                    AND e.received_at > coalesce(o.last_checked_at, o.created_at));

    FOR v_row IN
        SELECT o.id, o.status FROM payments.payment_orders o
        WHERE o.environment = v_environment AND o.next_check_at <= clock_timestamp()
          AND (o.status IN ('ACCEPTED','INITIATION_UNKNOWN','AWAITING_PAYMENT','PROCESSING','FUNDING')
               OR (o.status = 'SETTLING' AND o.settlement_deposit_id IS NULL)
               OR (o.status = 'UNDER_REVIEW' AND withdrawals.order_investigable(o.status_reason))
               OR o.watch_until IS NOT NULL)
        ORDER BY o.next_check_at, o.id LIMIT p_limit FOR UPDATE SKIP LOCKED
    LOOP
        IF v_row.status <> 'ACCEPTED' THEN
            -- Held and finished orders are looked up hourly; the rest on a
            -- back-off of at most ten minutes.
            -- DEC-059: an adaptive, jittered schedule (order_check_delay).
            UPDATE payments.payment_orders o SET last_checked_at = clock_timestamp(),
                check_attempts = o.check_attempts + 1,
                next_check_at = clock_timestamp() + withdrawals.order_check_delay(o.status, o.status_reason,
                    o.check_attempts, (SELECT d.declared_at FROM payments.payment_declarations d
                                       WHERE d.order_id = o.id))
            WHERE o.id = v_row.id;
            RETURN QUERY SELECT v_row.id, NULL::uuid, 'STATUS'::text,
                jsonb_build_object('reference', o.provider_reference) FROM payments.payment_orders o WHERE o.id = v_row.id;
            CONTINUE;
        END IF;
        SELECT q.* INTO v_quote FROM payments.payment_quotes q JOIN payments.payment_orders o ON o.quote_id = q.id
        WHERE o.id = v_row.id;
        -- The authorized recipient must still be current and verified.
        IF v_quote.revenue_recipient_id IS NOT NULL THEN
            SELECT * INTO v_recipient FROM withdrawals.revenue_recipient(v_quote.developer_fee_asset_network_id,
                v_quote.provider_id, false);
            IF v_recipient.recipient_id IS DISTINCT FROM v_quote.revenue_recipient_id THEN
                PERFORM withdrawals.end_unfunded_order(v_row.id, 'CANCELLED', 'REVENUE_RECIPIENT_UNAVAILABLE');
                CONTINUE;
            END IF;
        END IF;
        SELECT an.id, m.provider_asset_code, a.address INTO v_route
        FROM wallets.asset_networks an
        JOIN payments.payment_orders o ON o.id = v_row.id
        JOIN integrations.provider_assets m ON m.asset_network_id = an.id AND m.provider_id = o.provider_id
             AND m.environment = o.environment AND m.status = 'CATALOG_VERIFIED'
        LEFT JOIN LATERAL (SELECT wa.address FROM wallets.wallet_addresses wa
                           JOIN wallets.wallet_profiles wp ON wp.id = wa.wallet_profile_id
                           WHERE wp.user_id = o.user_id AND wa.asset_network_id = an.id AND wa.status = 'ACTIVE'
                             AND wa.provider_id = o.provider_id
                           ORDER BY wa.created_at LIMIT 1) a ON true
        WHERE an.id = coalesce(v_quote.source_asset_network_id, v_quote.destination_asset_network_id);
        SELECT an.id, m.provider_asset_code, a.address INTO v_to
        FROM wallets.asset_networks an
        JOIN payments.payment_orders o ON o.id = v_row.id
        LEFT JOIN integrations.provider_assets m ON m.asset_network_id = an.id AND m.provider_id = o.provider_id
             AND m.environment = o.environment AND m.status = 'CATALOG_VERIFIED'
        LEFT JOIN LATERAL (SELECT wa.address FROM wallets.wallet_addresses wa
                           JOIN wallets.wallet_profiles wp ON wp.id = wa.wallet_profile_id
                           WHERE wp.user_id = o.user_id AND wa.asset_network_id = an.id AND wa.status = 'ACTIVE'
                             AND wa.provider_id = o.provider_id
                           ORDER BY wa.created_at LIMIT 1) a ON true
        WHERE an.id = v_quote.destination_asset_network_id;
        IF v_route.provider_asset_code IS NULL OR v_route.address IS NULL
           OR (v_quote.operation_type = 'CONVERSION' AND (v_to.provider_asset_code IS NULL OR v_to.address IS NULL)) THEN
            PERFORM withdrawals.end_unfunded_order(v_row.id, 'CANCELLED', 'ROUTE_UNAVAILABLE');
            CONTINUE;
        END IF;
        SELECT p.first_name || ' ' || p.last_name INTO v_name FROM customers.profiles p
        JOIN payments.payment_orders o ON o.user_id = p.user_id WHERE o.id = v_row.id;
        v_amount := CASE WHEN v_quote.exact_output
                         THEN withdrawals.minor_decimal(v_quote.destination_amount_minor, v_quote.destination_precision)
                         ELSE withdrawals.minor_decimal(v_quote.source_amount_minor, v_quote.source_precision) END;
        IF v_quote.operation_type IN ('OFFRAMP','PAY_ANYONE') THEN
            SELECT * INTO v_beneficiary FROM payments.bank_beneficiaries b WHERE b.id = v_quote.beneficiary_id;
            -- Nothing is sent to a code the latest directory no longer names
            -- unambiguously; the order is unfunded, so nothing is reversed.
            IF NOT withdrawals.routable_institution(v_quote.provider_id, v_quote.environment,
                                                    v_beneficiary.bank_code) THEN
                PERFORM withdrawals.end_unfunded_order(v_row.id, 'CANCELLED', 'BANK_UNAVAILABLE');
                CONTINUE;
            END IF;
        END IF;
        v_lease := gen_random_uuid();
        UPDATE payments.payment_orders o SET status = 'INITIATING', status_reason = 'INITIATION_SENT',
            lease_token = v_lease, locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds),
            last_checked_at = clock_timestamp(),
            refund_address = CASE WHEN v_quote.operation_type <> 'ONRAMP' THEN v_route.address END
        WHERE o.id = v_row.id;
        v_instruction := CASE v_quote.operation_type
            WHEN 'ONRAMP' THEN jsonb_build_object('endpoint', 'onramp/initiate', 'amount', v_amount,
                'exact_output', v_quote.exact_output, 'asset', v_route.provider_asset_code, 'country', 'NG',
                'currency', 'NGN', 'channel', 'BANK',
                'beneficiary', jsonb_build_object('holder_type', 'INDIVIDUAL', 'holder_name', coalesce(v_name, ''),
                    'wallet_address', v_route.address))
            WHEN 'CONVERSION' THEN jsonb_build_object('endpoint', 'swap/initiate', 'amount', v_amount,
                'exact_output', v_quote.exact_output, 'from_asset', v_route.provider_asset_code,
                'to_asset', v_to.provider_asset_code,
                'beneficiary', jsonb_build_object('wallet_address', v_to.address), 'refund_address', v_route.address)
            ELSE jsonb_build_object('endpoint', 'offramp/initiate', 'amount', v_amount,
                'exact_output', v_quote.exact_output, 'asset', v_route.provider_asset_code, 'country', 'NG',
                'currency', 'NGN', 'channel', 'BANK',
                'beneficiary', jsonb_build_object('holder_type', v_beneficiary.holder_type,
                    'holder_name', v_beneficiary.account_name, 'account_number', v_beneficiary.account_number,
                    'bank_code', v_beneficiary.bank_code),
                'refund_address', v_route.address)
                || CASE WHEN v_quote.operation_type = 'PAY_ANYONE' AND v_name IS NOT NULL
                        THEN jsonb_build_object('sender_name', v_name) ELSE '{}'::jsonb END
            END
            || jsonb_build_object('reference', (SELECT o.provider_reference FROM payments.payment_orders o
                                                WHERE o.id = v_row.id))
            || CASE WHEN v_quote.developer_fee_bps > 0 THEN jsonb_build_object(
                   'developer_fee', withdrawals.fee_percent(v_quote.developer_fee_bps),
                   'developer_recipient', v_recipient.address) ELSE '{}'::jsonb END;
        RETURN QUERY SELECT v_row.id, v_lease, 'INITIATE'::text, v_instruction;
    END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION withdrawals.recoverable_reason(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION withdrawals.recovery_delay(integer, integer, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION withdrawals.recover(uuid, text, text, integer, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION withdrawals.record_reconciliation(uuid, text[], bytea) FROM PUBLIC;
REVOKE ALL ON FUNCTION withdrawals.order_investigable(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION withdrawals.resync_funding(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION withdrawals.delivery_candidates(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION withdrawals.follow_delivery(uuid, jsonb, bytea) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- Settlement integrity: chain-aware address comparison
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION withdrawals.apply_initiation(p_order uuid, p_answer jsonb, p_sha256 bytea) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
    v_quote payments.payment_quotes%ROWTYPE;
    v_route record;
    v_precision integer;
    v_deposit numeric;
    v_destination numeric;
    v_fee numeric;
    v_fee_text text;
    v_fee_symbol text;
    v_fee_recipient text;
    v_fee_address text;
    v_fee_family text;
    v_fee_limit numeric;
    v_fee_asset record;
    v_address text;
    v_expiry timestamptz;
    v_withdrawal_quote uuid;
    v_withdrawal uuid;
    v_reason text;
    v_status text := upper(p_answer ->> 'status');
BEGIN
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE;
    SELECT * INTO v_quote FROM payments.payment_quotes q WHERE q.id = v_order.quote_id;
    IF lower(p_answer ->> 'reference') IS DISTINCT FROM v_order.provider_reference::text THEN
        v_reason := 'PROVIDER_REFERENCE_MISMATCH';
    ELSIF v_status = 'FAILED' THEN
        v_reason := 'PROVIDER_REFUSED';
    ELSIF v_status IS DISTINCT FROM 'AWAITING_DEPOSIT' THEN
        -- Nothing was funded, so the provider cannot have progressed it.
        UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_STATE_UNEXPECTED',
            provider_status = left(v_status, 32), last_evidence_sha256 = p_sha256, lease_token = NULL,
            locked_until = NULL
        WHERE o.id = p_order;
        RETURN 'UNDER_REVIEW';
    END IF;
    v_destination := withdrawals.decimal_minor(p_answer #>> '{destination,amount}', v_quote.destination_precision,
        'FLOOR');
    IF v_reason IS NULL AND (v_destination IS NULL OR v_destination < v_quote.destination_amount_minor) THEN
        v_reason := 'PROVIDER_TERMS_CHANGED';
    END IF;
    -- DEC-058: the binding fee check. A quote's fee may be only an estimate
    -- (POLICY_ESTIMATE); the initiation record must state the actual fee, in
    -- the fee asset, to the authorized recipient, within what was authorized.
    -- Otherwise the order ends here, before any funding or instruction. The
    -- destination check above already holds the customer's receivable amount.
    IF v_reason IS NULL AND v_quote.developer_fee_bps > 0 THEN
        SELECT a.accounting_precision, a.symbol INTO v_fee_asset
        FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
        WHERE an.id = v_quote.developer_fee_asset_network_id;
        SELECT r.address INTO v_fee_address FROM payments.revenue_recipients r WHERE r.id = v_quote.revenue_recipient_id;
        SELECT n.chain_family INTO v_fee_family FROM wallets.asset_networks an
        JOIN wallets.networks n ON n.id = an.network_id WHERE an.id = v_quote.developer_fee_asset_network_id;
        v_fee_text := p_answer #>> '{developer_fee,amount}';
        v_fee := withdrawals.decimal_minor(v_fee_text, v_fee_asset.accounting_precision, 'FLOOR');
        v_fee_symbol := upper(p_answer #>> '{developer_fee,currency}');
        v_fee_recipient := btrim(p_answer #>> '{developer_fee,recipient}');
        v_fee_limit := CASE WHEN v_quote.developer_fee_evidence = 'POLICY_ESTIMATE'
                            THEN withdrawals.developer_fee_ceiling(v_quote.developer_fee_minor)
                            ELSE v_quote.developer_fee_minor END;
        IF v_fee_text IS NULL THEN
            v_reason := 'PROVIDER_FEE_UNDISCLOSED';
        ELSIF v_fee IS NULL OR v_fee <= 0 THEN
            v_reason := 'PROVIDER_FEE_NOT_APPLIED';
        ELSIF v_fee > v_fee_limit THEN
            v_reason := 'PROVIDER_FEE_EXCEEDS_AUTHORIZED';
        ELSIF v_fee_symbol IS NOT NULL AND v_fee_symbol NOT IN (v_fee_asset.symbol, v_fee_asset.symbol || '0') THEN
            v_reason := 'PROVIDER_FEE_ASSET_MISMATCH';
        -- DEC-062: compared in the chain's canonical form. EVM addresses are
        -- case-insensitive; Solana base58 addresses are not, so a recipient
        -- differing only in letter case is another address.
        ELSIF v_fee_recipient IS NOT NULL
              AND (wallets.canonical_address(v_fee_family, v_fee_recipient) IS NULL
                   OR wallets.canonical_address(v_fee_family, v_fee_recipient)
                      IS DISTINCT FROM wallets.canonical_address(v_fee_family, v_fee_address)) THEN
            v_reason := 'PROVIDER_FEE_RECIPIENT_MISMATCH';
        ELSE
            UPDATE payments.developer_fees f SET confirmed_minor = v_fee, confirmed_at = clock_timestamp(),
                evidence = 'PROVIDER_INITIATION', updated_at = clock_timestamp()
            WHERE f.order_id = p_order AND f.status = 'AUTHORIZED';
        END IF;
    END IF;

    IF v_order.operation_type = 'ONRAMP' THEN
        v_deposit := withdrawals.decimal_minor(p_answer #>> '{deposit,amount}', 2, 'CEIL');
        BEGIN
            v_expiry := (p_answer #>> '{deposit,expires_at}')::timestamptz;
        EXCEPTION WHEN OTHERS THEN
            v_expiry := NULL;
        END;
        IF v_reason IS NULL AND (v_deposit IS NULL OR v_deposit <> v_quote.source_amount_minor
               OR coalesce(p_answer #>> '{deposit,account_number}', '') !~ '^[0-9]{6,20}$'
               OR coalesce(p_answer #>> '{deposit,bank_name}', '') !~ '^[^[:cntrl:]]{1,128}$'
               OR coalesce(p_answer #>> '{deposit,account_name}', '') !~ '^[^[:cntrl:]]{1,128}$'
               OR v_expiry IS NULL OR v_expiry <= clock_timestamp()) THEN
            v_reason := coalesce(v_reason, 'PROVIDER_TERMS_CHANGED');
        END IF;
        IF v_reason IS NOT NULL THEN
            PERFORM withdrawals.end_unfunded_order(p_order, 'CANCELLED', v_reason);
            RETURN 'CANCELLED';
        END IF;
        UPDATE payments.payment_orders o SET status = 'AWAITING_PAYMENT', status_reason = 'AWAITING_PAYMENT',
            payment_instructions = jsonb_build_object('account_number', p_answer #>> '{deposit,account_number}',
                'account_name', p_answer #>> '{deposit,account_name}', 'bank_name', p_answer #>> '{deposit,bank_name}',
                'bank_code', p_answer #>> '{deposit,bank_code}', 'amount_minor', v_deposit::text, 'currency', 'NGN',
                'precision', 2),
            instructions_expire_at = v_expiry, provider_status = 'AWAITING_DEPOSIT', initiated_at = clock_timestamp(),
            last_evidence_sha256 = p_sha256, lease_token = NULL, locked_until = NULL,
            next_check_at = clock_timestamp() + interval '1 minute', check_attempts = 0
        WHERE o.id = p_order;
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_AWAITING_FUNDS');
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_INITIATED', p_order, NULL,
            jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex')));
        RETURN 'AWAITING_PAYMENT';
    END IF;

    SELECT an.id, an.asset_id, a.accounting_precision, n.id AS network_id, n.chain_family, m.provider_asset_code
    INTO v_route
    FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
    JOIN wallets.networks n ON n.id = an.network_id
    JOIN integrations.provider_assets m ON m.asset_network_id = an.id AND m.provider_id = v_order.provider_id
         AND m.environment = v_order.environment AND m.status = 'CATALOG_VERIFIED'
    WHERE an.id = v_quote.source_asset_network_id;
    v_precision := v_route.accounting_precision;
    v_deposit := withdrawals.decimal_minor(p_answer #>> '{deposit,amount}', v_precision, 'EXACT');
    v_address := wallets.canonical_address(v_route.chain_family, btrim(p_answer #>> '{deposit,address}'));
    IF v_reason IS NULL AND (v_route.provider_asset_code IS NULL OR v_deposit IS NULL OR v_deposit <= 0
            OR v_address IS NULL OR lower(p_answer #>> '{deposit,asset}') IS DISTINCT FROM v_route.provider_asset_code
            OR (NOT v_quote.exact_output AND v_deposit <> v_quote.source_amount_minor)
            OR (v_quote.exact_output AND v_deposit > v_quote.source_amount_minor)
            OR EXISTS (SELECT 1 FROM wallets.wallet_addresses w WHERE w.address = v_address)
            OR EXISTS (SELECT 1 FROM payments.revenue_recipients r WHERE r.address = v_address)) THEN
        v_reason := 'PROVIDER_TERMS_CHANGED';
    END IF;
    IF v_reason IS NOT NULL THEN
        PERFORM withdrawals.end_unfunded_order(p_order, 'CANCELLED', v_reason);
        RETURN 'CANCELLED';
    END IF;
    -- An exact-output payment may need less than quoted: the difference
    -- returns to the customer before anything is submitted.
    IF v_deposit < v_quote.source_amount_minor THEN
        PERFORM ledger.release_reservation(v_order.reservation_id, 'payment-release-unneeded:' || p_order::text,
            'PAYMENT_RELEASE', (v_quote.source_amount_minor - v_deposit)::text, 'PERMITTED_CANCELLATION',
            'payment-initiated:' || p_order::text, 'SYSTEM', NULL, NULL);
    END IF;
    INSERT INTO payments.withdrawal_quotes(user_id, session_id, wallet_profile_id, asset_id, asset_network_id,
        network_id, recipient, amount_minor, network_fee_minor, service_fee_minor, total_minor, fee_schedule_id,
        network_fee_estimate_id, challenge_id, expires_at, used_at)
    VALUES (v_order.user_id, v_quote.session_id, v_quote.wallet_profile_id, v_route.asset_id, v_route.id,
        v_route.network_id, v_address, v_deposit, v_quote.execution_cost_minor, 0,
        v_deposit + v_quote.execution_cost_minor, v_quote.fee_schedule_id, v_quote.network_fee_estimate_id,
        v_quote.challenge_id, clock_timestamp() + interval '5 minutes', clock_timestamp())
    RETURNING id INTO v_withdrawal_quote;
    INSERT INTO payments.withdrawals(transaction_id, user_id, wallet_profile_id, asset_id, asset_network_id,
        network_id, recipient, amount_minor, network_fee_minor, service_fee_minor, total_minor, quote_id,
        authorization_proof_id, reservation_id, provider_id, environment, provider_wallet_id, provider_asset_code,
        status_reason, payment_order_id)
    VALUES (v_order.transaction_id, v_order.user_id, v_quote.wallet_profile_id, v_route.asset_id, v_route.id,
        v_route.network_id, v_address, v_deposit, v_quote.execution_cost_minor, 0,
        v_deposit + v_quote.execution_cost_minor, v_withdrawal_quote, v_order.authorization_proof_id,
        v_order.reservation_id, v_order.provider_id, v_order.environment, v_order.provider_wallet_id,
        v_route.provider_asset_code, 'FUNDS_RESERVED', p_order)
    RETURNING id INTO v_withdrawal;
    UPDATE payments.payment_orders o SET status = 'FUNDING', status_reason = 'FUNDING_SUBMITTED',
        funding_withdrawal_id = v_withdrawal, deposit_address = v_address, deposit_amount_minor = v_deposit,
        provider_status = 'AWAITING_DEPOSIT', initiated_at = clock_timestamp(), last_evidence_sha256 = p_sha256,
        lease_token = NULL, locked_until = NULL, check_attempts = 0
    WHERE o.id = p_order;
    PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_INITIATED', p_order, NULL,
        jsonb_build_object('funding_withdrawal_id', v_withdrawal, 'evidence_sha256', encode(p_sha256, 'hex')));
    RETURN 'FUNDING';
END;
$$;

-- Revenue at completion (DEC-058): s;

-- ---------------------------------------------------------------------------
-- Administration: single-operator evidence refresh (no dual control)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION withdrawals.request_order_recheck(p_actor uuid, p_order uuid, p_reason text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
BEGIN
    IF p_actor IS NULL OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 10 AND 500
       OR p_reason ~ '[[:cntrl:]]' THEN
        RAISE EXCEPTION 'a reason of 10–500 characters is required' USING ERRCODE = 'AD422';
    END IF;
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown payment order' USING ERRCODE = 'AD404';
    END IF;
    -- DEC-062: every order the worker follows can be rechecked, including
    -- funding, settling and investigated orders.
    IF NOT (v_order.status IN ('INITIATION_UNKNOWN','AWAITING_PAYMENT','PROCESSING','FUNDING','SETTLING')
            OR (v_order.status = 'UNDER_REVIEW' AND withdrawals.order_investigable(v_order.status_reason))
            OR v_order.watch_until IS NOT NULL) THEN
        RAISE EXCEPTION 'this order is not looked up with the provider any more' USING ERRCODE = 'AD409';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('deypay.payments.status_rechecks'));
    IF EXISTS (SELECT 1 FROM payments.status_rechecks r WHERE r.order_id = p_order
               AND r.requested_at > clock_timestamp() - interval '1 minute')
       OR (SELECT count(*) FROM payments.status_rechecks r
           WHERE r.requested_at > clock_timestamp() - interval '1 minute') >= 30 THEN
        RAISE EXCEPTION 'a recheck was requested moments ago; try again in a minute' USING ERRCODE = 'AD429';
    END IF;
    INSERT INTO payments.status_rechecks(order_id, requested_by, reason) VALUES (p_order, p_actor, btrim(p_reason));
    UPDATE payments.payment_orders o SET next_check_at = clock_timestamp() WHERE o.id = p_order;
    PERFORM withdrawals.order_audit('ADMINISTRATOR', p_actor, 'PAYMENT_STATUS_RECHECK_REQUESTED', p_order,
        btrim(p_reason), NULL);
    RETURN 'QUEUED';
END;
$$;

-- A fresh provider lookup, history read or chain inspection of a withdrawal
-- the workers are still investigating, through the workers' own schedule
-- (never a provider call from here). It moves no money and decides nothing,
-- so one operator may request it: at most one a minute per withdrawal and
-- thirty a minute in all, each recorded with its reason.
CREATE TABLE payments.withdrawal_rechecks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    withdrawal_id uuid NOT NULL REFERENCES payments.withdrawals,
    requested_by uuid NOT NULL REFERENCES identity.users,
    reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 10 AND 500 AND reason !~ '[[:cntrl:]]'),
    requested_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX withdrawal_rechecks_withdrawal ON payments.withdrawal_rechecks(withdrawal_id, requested_at DESC);
CREATE INDEX withdrawal_rechecks_recent ON payments.withdrawal_rechecks(requested_at DESC);
CREATE TRIGGER immutable_withdrawal_rechecks BEFORE UPDATE OR DELETE OR TRUNCATE ON payments.withdrawal_rechecks
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();
REVOKE ALL ON payments.withdrawal_rechecks FROM PUBLIC;

CREATE FUNCTION withdrawals.request_withdrawal_recheck(p_actor uuid, p_withdrawal uuid, p_reason text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v payments.withdrawals%ROWTYPE;
BEGIN
    IF p_actor IS NULL OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 10 AND 500
       OR p_reason ~ '[[:cntrl:]]' THEN
        RAISE EXCEPTION 'a reason of 10 to 500 characters is required' USING ERRCODE = 'AD422';
    END IF;
    SELECT * INTO v FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'AD404';
    END IF;
    IF NOT (v.status IN ('SUBMITTED','CONFIRMING')
            OR (v.status = 'PENDING_RECONCILIATION' AND v.provider_reference IS NULL AND v.submitted_before)
            OR (v.status = 'UNDER_REVIEW' AND v.submitted_before AND withdrawals.recoverable_reason(v.status_reason))) THEN
        RAISE EXCEPTION 'this withdrawal is not being investigated automatically' USING ERRCODE = 'AD409';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('deypay.payments.withdrawal_rechecks'));
    IF EXISTS (SELECT 1 FROM payments.withdrawal_rechecks r WHERE r.withdrawal_id = p_withdrawal
               AND r.requested_at > clock_timestamp() - interval '1 minute')
       OR (SELECT count(*) FROM payments.withdrawal_rechecks r
           WHERE r.requested_at > clock_timestamp() - interval '1 minute') >= 30 THEN
        RAISE EXCEPTION 'a recheck was requested moments ago; try again in a minute' USING ERRCODE = 'AD429';
    END IF;
    INSERT INTO payments.withdrawal_rechecks(withdrawal_id, requested_by, reason)
    VALUES (p_withdrawal, p_actor, btrim(p_reason));
    UPDATE payments.withdrawals w SET next_check_at = clock_timestamp() WHERE w.id = p_withdrawal;
    PERFORM withdrawals.audit('ADMINISTRATOR', p_actor, 'WITHDRAWAL_RECHECK_REQUESTED', p_withdrawal,
        btrim(p_reason), jsonb_build_object('status', v.status, 'status_reason', v.status_reason));
    RETURN 'QUEUED';
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.request_withdrawal_recheck(uuid, uuid, text) FROM PUBLIC;

CREATE FUNCTION admin.request_withdrawal_recheck(p_withdrawal uuid, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('PROVIDER_OPERATIONS_RECOVER');
    v_result text;
BEGIN
    v_result := withdrawals.request_withdrawal_recheck(v_actor, p_withdrawal, p_reason);
    PERFORM admin.audit(v_actor, 'WITHDRAWAL_RECHECK_REQUESTED', 'payments.withdrawal', p_withdrawal,
        btrim(p_reason), '{}');
    RETURN jsonb_build_object('withdrawal_id', p_withdrawal, 'status', v_result);
END;
$$;
REVOKE ALL ON FUNCTION admin.request_withdrawal_recheck(uuid, text) FROM PUBLIC;

-- The review list marks withdrawals the workers are still investigating
-- (an operator may only request a fresh check of those) and shows escalated
-- cases first.
CREATE OR REPLACE FUNCTION admin.withdrawal_reviews() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('TRANSACTION_VIEW');
BEGIN
    RETURN jsonb_build_object(
        'withdrawals', CASE WHEN admin.holds(v_actor, 'WITHDRAWAL_REVIEW_REQUEST')
            OR admin.holds(v_actor, 'WITHDRAWAL_REVIEW_APPROVE') THEN coalesce((SELECT jsonb_agg(to_jsonb(q)
            || jsonb_build_object('resolution', (SELECT jsonb_build_object('id', r.id, 'resolution', r.resolution,
                'reason', r.reason, 'requested_by', admin.operator_name(r.requested_by),
                'mine', r.requested_by = v_actor, 'expires_at', r.expires_at)
                FROM payments.withdrawal_resolutions r WHERE r.id = q.open_resolution))
            -- DEC-062: whether the workers are still investigating it, and
            -- what they last saw; escalated cases are shown first.
            || (SELECT jsonb_build_object(
                'automatic_recovery', w.status IN ('SUBMITTED','CONFIRMING')
                    OR (w.status = 'PENDING_RECONCILIATION' AND w.provider_reference IS NULL AND w.submitted_before)
                    OR (w.status = 'UNDER_REVIEW' AND w.submitted_before
                        AND withdrawals.recoverable_reason(w.status_reason)),
                'recovering_since', w.recovery_since, 'escalated_at', w.escalated_at,
                'next_check_at', w.next_check_at, 'check_attempts', w.check_attempts,
                'last_failure_code', w.last_failure_code, 'last_failure_at', w.last_failure_at)
                FROM payments.withdrawals w WHERE w.id = q.withdrawal_id)
            ORDER BY (SELECT w.escalated_at IS NULL FROM payments.withdrawals w WHERE w.id = q.withdrawal_id),
                     q.created_at)
            FROM withdrawals.review_queue(v_actor) q), '[]') END,
        'payments', CASE WHEN admin.holds(v_actor, 'WITHDRAWAL_REVIEW_REQUEST')
            OR admin.holds(v_actor, 'WITHDRAWAL_REVIEW_APPROVE') THEN coalesce((SELECT jsonb_agg(to_jsonb(q)
            || jsonb_build_object('resolution', (SELECT jsonb_build_object('id', r.id, 'resolution', r.resolution,
                'reason', r.reason, 'outcome', r.outcome, 'requested_by', admin.operator_name(r.requested_by),
                'mine', r.requested_by = v_actor, 'expires_at', r.expires_at)
                FROM payments.payment_resolutions r WHERE r.id = q.open_resolution)))
            FROM withdrawals.payment_review_queue(v_actor) q), '[]') END,
        'deposits', CASE WHEN admin.holds(v_actor, 'DEPOSIT_REVIEW_RESOLVE')
            OR admin.holds(v_actor, 'DEPOSIT_SCREENING_DECIDE') THEN coalesce((SELECT jsonb_agg(jsonb_build_object(
            'id', d.id, 'transaction_id', d.transaction_id, 'customer', admin.customer_summary(d.user_id, false),
            'asset', admin.asset_json(d.asset_id), 'amount_minor', admin.minor_text(d.amount_minor),
            'status', d.status, 'review_reason', d.review_reason, 'screening_status', d.screening_status,
            'finality', d.finality_status, 'hash', d.blockchain_tx_hash, 'detected_at', d.detected_at)
            ORDER BY d.detected_at)
            FROM payments.deposits d WHERE d.status IN ('SCREENING','UNDER_REVIEW','REORG_REVIEW')), '[]') END,
        'permissions', jsonb_build_object(
            'withdrawal_request', admin.holds(v_actor, 'WITHDRAWAL_REVIEW_REQUEST'),
            'withdrawal_approve', admin.holds(v_actor, 'WITHDRAWAL_REVIEW_APPROVE'),
            'deposit_screening', admin.holds(v_actor, 'DEPOSIT_SCREENING_DECIDE'),
            'deposit_review', admin.holds(v_actor, 'DEPOSIT_REVIEW_RESOLVE'),
            'provider_recover', admin.holds(v_actor, 'PROVIDER_OPERATIONS_RECOVER')));
END;
$$;

-- Customer stages (DEC-062): processing, confirming, recovering, delayed,
-- under review (a genuine hold), completed, failed, cancelled.
CREATE OR REPLACE FUNCTION withdrawals.view(p_customer uuid)
RETURNS TABLE(withdrawal_id uuid, reference text, status text, stage text, asset text, accounting_precision smallint,
    network_code text, network_name text, chain_family text, recipient text, amount_minor text,
    network_fee_minor text, service_fee_minor text, total_minor text, transaction_hash text, explorer_url text,
    failure_code text, cancellable boolean, created_at text, submitted_at text, completed_at text, updated_at text,
    kind text, counterparty_username text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT w.id, t.public_reference, w.status,
           -- DEC-062: the customer sees what is happening, never why: sent,
           -- awaiting the network, recovering automatically (or delayed,
           -- after an hour), or held. Success is shown only once settled.
           CASE WHEN w.status = 'RESERVED' THEN 'pending'
                WHEN w.status = 'CONFIRMING' THEN 'confirming'
                WHEN w.status = 'UNDER_REVIEW' AND NOT (w.submitted_before
                     AND withdrawals.recoverable_reason(w.status_reason)) THEN 'under_review'
                WHEN w.status IN ('PENDING_RECONCILIATION','UNDER_REVIEW')
                     OR (w.status = 'SUBMITTED' AND w.recovery_since IS NOT NULL) THEN
                    CASE WHEN w.escalated_at IS NOT NULL
                              OR coalesce(w.recovery_since, w.submitted_at) < clock_timestamp() - interval '1 hour'
                         THEN 'delayed' ELSE 'recovering' END
                WHEN w.status IN ('SUBMITTING','SUBMITTED') THEN 'processing'
                ELSE lower(w.status) END,
           a.symbol, a.accounting_precision, n.code, n.name, n.chain_family, w.recipient, w.amount_minor::text,
           w.network_fee_minor::text, w.service_fee_minor::text, w.total_minor::text, w.transaction_hash,
           CASE WHEN w.transaction_hash IS NOT NULL THEN w.explorer_url END,
           CASE WHEN w.status = 'FAILED' THEN 'NOT_EXECUTED' WHEN w.status = 'CANCELLED' THEN 'CANCELLED' END,
           w.status = 'RESERVED' AND NOT w.submitted_before,
           withdrawals.utc(w.created_at), withdrawals.utc(w.submitted_at), withdrawals.utc(w.completed_at),
           withdrawals.utc(w.updated_at),
           CASE WHEN w.recipient_user_id IS NULL THEN 'WITHDRAWAL' ELSE 'INTERNAL_TRANSFER' END,
           CASE WHEN w.recipient_user_id IS NOT NULL THEN withdrawals.username(w.recipient_user_id) END
    FROM payments.withdrawals w
    JOIN payments.transactions t ON t.id = w.transaction_id
    JOIN wallets.assets a ON a.id = w.asset_id
    JOIN wallets.networks n ON n.id = w.network_id
    WHERE w.user_id = p_customer AND w.payment_order_id IS NULL;
$$;
