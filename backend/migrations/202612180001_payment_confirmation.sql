-- DEC-059 · Payment confirmation, settlement recovery and provider outages.
--
-- The first live on-ramp (16 December 2026) showed that the provider can
-- answer POST /payment/confirm with PROCESSING and then report
-- AWAITING_DEPOSIT again, that no payment callback had been registered, and
-- that an earlier release moved an on-ramp to PROCESSING ("payment
-- received") on the provider's word alone. This migration:
--   1. records the customer's own report that they paid (a declaration),
--      apart from any settlement evidence, with a durable, leased provider
--      confirmation request that is never sent again once its outcome is
--      uncertain;
--   2. lets a customer report an unrecognised transfer as a support case;
--   3. schedules provider status lookups adaptively, fastest while a
--      declared payment is being verified;
--   4. keeps an on-ramp awaiting payment while the provider says
--      PROCESSING, and holds a declared payment for investigation instead
--      of expiring it when its instructions lapse;
--   5. gives operators an investigation view, audited rechecks and payment
--      indicators;
--   6. adds customer-facing service notices to the emergency suspension,
--      ended and announced only when an approved restoration lifts it.
-- Nothing here credits a customer or recognises revenue: settlement still
-- requires the provider's completion and the deposit pipeline's credit of
-- verified chain evidence.

---------------------------------------------------------------------------
-- 1. Customer payment declarations and provider confirmation requests
---------------------------------------------------------------------------
CREATE TABLE payments.payment_declarations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id uuid NOT NULL UNIQUE REFERENCES payments.payment_orders,
    user_id uuid NOT NULL REFERENCES identity.users,
    -- CUSTOMER: "I've made the payment"; ISSUE_REPORT: implied by a report.
    source text NOT NULL CHECK (source IN ('CUSTOMER','ISSUE_REPORT')),
    declared_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    -- The provider confirmation request (OnSwitch POST /payment/confirm):
    -- QUEUED, DISPATCHED under a lease, then ACKNOWLEDGED (the provider
    -- answered; not proof of payment), REFUSED, UNCERTAIN (no usable answer;
    -- never sent again) or NOT_ELIGIBLE (the order moved on first).
    confirmation_status text NOT NULL CHECK (confirmation_status IN ('QUEUED','DISPATCHED','ACKNOWLEDGED','REFUSED',
        'UNCERTAIN','NOT_ELIGIBLE')),
    confirmation_attempts integer NOT NULL DEFAULT 0 CHECK (confirmation_attempts BETWEEN 0 AND 10),
    confirmation_next_at timestamptz,
    lease_token uuid,
    locked_until timestamptz,
    dispatched_at timestamptz,
    answered_at timestamptz,
    provider_status text CHECK (provider_status IS NULL OR provider_status ~ '^[A-Z_]{1,32}$'),
    failure_reason text CHECK (failure_reason IS NULL OR failure_reason ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    evidence_sha256 bytea CHECK (evidence_sha256 IS NULL OR length(evidence_sha256) = 32),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((confirmation_status = 'DISPATCHED') = (lease_token IS NOT NULL)
           AND (lease_token IS NULL) = (locked_until IS NULL)),
    CHECK ((confirmation_status = 'QUEUED') = (confirmation_next_at IS NOT NULL))
);
CREATE INDEX payment_declarations_due ON payments.payment_declarations(confirmation_next_at)
    WHERE confirmation_status = 'QUEUED';
CREATE INDEX payment_declarations_leased ON payments.payment_declarations(locked_until)
    WHERE confirmation_status = 'DISPATCHED';
CREATE INDEX payment_declarations_customer ON payments.payment_declarations(user_id, declared_at DESC);

CREATE FUNCTION withdrawals.guard_payment_declaration() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF (NEW.id, NEW.order_id, NEW.user_id, NEW.source, NEW.declared_at)
       IS DISTINCT FROM (OLD.id, OLD.order_id, OLD.user_id, OLD.source, OLD.declared_at) THEN
        RAISE EXCEPTION 'a payment declaration is recorded once' USING ERRCODE = '55000';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.guard_payment_declaration() FROM PUBLIC;
CREATE TRIGGER guard_payment_declaration BEFORE UPDATE ON payments.payment_declarations
    FOR EACH ROW EXECUTE FUNCTION withdrawals.guard_payment_declaration();
CREATE TRIGGER no_payment_declaration_delete BEFORE DELETE OR TRUNCATE ON payments.payment_declarations
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Whether an on-ramp may still be confirmed with the provider: awaiting
-- payment, held for review, or expired and still watched for a late record.
CREATE FUNCTION withdrawals.confirmation_eligible(p_kind text, p_status text, p_instructions jsonb,
    p_watch_until timestamptz) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT p_kind = 'ONRAMP' AND p_instructions IS NOT NULL
       AND (p_status IN ('AWAITING_PAYMENT','UNDER_REVIEW')
            OR (p_status = 'EXPIRED' AND p_watch_until > clock_timestamp()));
$$;
REVOKE ALL ON FUNCTION withdrawals.confirmation_eligible(text, text, jsonb, timestamptz) FROM PUBLIC;

-- Records a declaration with its confirmation request queued, and makes
-- the order due for an authoritative lookup now (on the fast schedule).
CREATE FUNCTION withdrawals.record_declaration(p_order uuid, p_customer uuid, p_source text)
RETURNS payments.payment_declarations
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v payments.payment_declarations%ROWTYPE;
    v_order payments.payment_orders%ROWTYPE;
BEGIN
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order;
    INSERT INTO payments.payment_declarations(order_id, user_id, source, confirmation_status, confirmation_next_at)
    VALUES (p_order, p_customer, p_source, 'QUEUED', clock_timestamp())
    RETURNING * INTO v;
    UPDATE payments.payment_orders o SET next_check_at = clock_timestamp(), check_attempts = 0 WHERE o.id = p_order;
    PERFORM withdrawals.order_publish(p_order, 'PAYMENT_DECLARED');
    PERFORM withdrawals.order_audit('CUSTOMER', p_customer, 'PAYMENT_DECLARED', p_order, p_source,
        jsonb_build_object('order_status', v_order.status, 'provider_status', v_order.provider_status));
    RETURN v;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.record_declaration(uuid, uuid, text) FROM PUBLIC;

-- "I've made the payment". Idempotent per order: a repeated report returns
-- the first. Only the customer's own on-ramp, while it can still settle.
CREATE FUNCTION withdrawals.declare_payment(p_customer uuid, p_session_digest text, p_order uuid)
RETURNS TABLE(replayed boolean, declared_at text, confirmation_status text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_order payments.payment_orders%ROWTYPE;
    v_existing payments.payment_declarations%ROWTYPE;
    v payments.payment_declarations%ROWTYPE;
BEGIN
    PERFORM payments.active_session(p_customer, p_session_digest);
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order AND o.user_id = p_customer FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown order' USING ERRCODE = 'PY013';
    END IF;
    SELECT * INTO v_existing FROM payments.payment_declarations d WHERE d.order_id = p_order;
    IF FOUND THEN
        RETURN QUERY SELECT true, withdrawals.utc(v_existing.declared_at), v_existing.confirmation_status;
        RETURN;
    END IF;
    IF NOT withdrawals.confirmation_eligible(v_order.operation_type, v_order.status, v_order.payment_instructions,
                                             v_order.watch_until) THEN
        RAISE EXCEPTION 'this payment cannot be reported as sent now' USING ERRCODE = 'PY023';
    END IF;
    IF (SELECT count(*) FROM payments.payment_declarations d WHERE d.user_id = p_customer
        AND d.declared_at > clock_timestamp() - interval '24 hours') >= 20 THEN
        RAISE EXCEPTION 'too many payment reports today' USING ERRCODE = 'PY011';
    END IF;
    v := withdrawals.record_declaration(p_order, p_customer, 'CUSTOMER');
    RETURN QUERY SELECT false, withdrawals.utc(v.declared_at), v.confirmation_status;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.declare_payment(uuid, text, uuid) FROM PUBLIC;

-- Confirmation requests due now, each leased once. A request whose lease
-- ran out may or may not have reached the provider: it becomes UNCERTAIN,
-- is never sent again, and the order is looked up at once.
CREATE FUNCTION withdrawals.payment_confirmation_work(p_limit integer, p_lease_seconds integer)
RETURNS TABLE(declaration_id uuid, lease uuid, reference uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_environment text := integrations.declared_environment();
    v_row record;
    v_lease uuid;
BEGIN
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 50 OR p_lease_seconds IS NULL
       OR p_lease_seconds NOT BETWEEN 5 AND 600 THEN
        RAISE EXCEPTION 'invalid work request' USING ERRCODE = 'PY001';
    END IF;
    FOR v_row IN
        UPDATE payments.payment_declarations d SET confirmation_status = 'UNCERTAIN',
            failure_reason = 'CONFIRMATION_ANSWER_LOST', lease_token = NULL, locked_until = NULL,
            answered_at = clock_timestamp()
        WHERE d.confirmation_status = 'DISPATCHED' AND d.locked_until <= clock_timestamp()
        RETURNING d.order_id
    LOOP
        UPDATE payments.payment_orders o SET next_check_at = clock_timestamp() WHERE o.id = v_row.order_id;
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_CONFIRMATION_UNCERTAIN', v_row.order_id,
            'CONFIRMATION_ANSWER_LOST', NULL);
    END LOOP;
    FOR v_row IN
        SELECT d.id, o.provider_reference, o.status, o.operation_type, o.payment_instructions, o.watch_until
        FROM payments.payment_declarations d JOIN payments.payment_orders o ON o.id = d.order_id
        WHERE d.confirmation_status = 'QUEUED' AND d.confirmation_next_at <= clock_timestamp()
          AND o.environment = v_environment
        ORDER BY d.confirmation_next_at, d.id LIMIT p_limit
        FOR UPDATE OF d SKIP LOCKED
    LOOP
        IF NOT withdrawals.confirmation_eligible(v_row.operation_type, v_row.status, v_row.payment_instructions,
                                                 v_row.watch_until) THEN
            UPDATE payments.payment_declarations d SET confirmation_status = 'NOT_ELIGIBLE', confirmation_next_at = NULL,
                failure_reason = 'ORDER_' || v_row.status
            WHERE d.id = v_row.id;
            CONTINUE;
        END IF;
        v_lease := gen_random_uuid();
        UPDATE payments.payment_declarations d SET confirmation_status = 'DISPATCHED', confirmation_next_at = NULL,
            lease_token = v_lease, locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds),
            dispatched_at = clock_timestamp(), confirmation_attempts = d.confirmation_attempts + 1
        WHERE d.id = v_row.id;
        RETURN QUERY SELECT v_row.id, v_lease, v_row.provider_reference;
    END LOOP;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.payment_confirmation_work(integer, integer) FROM PUBLIC;

-- The answer to a confirmation request: ACKNOWLEDGED (the provider's
-- answer and its reported status), REFUSED (a definitive refusal),
-- NOT_SENT (provably never left DEYPAY, or refused by the provider's rate
-- limit: queued again, at most three attempts) or UNCERTAIN. Whatever the
-- answer, the order is looked up now: an acknowledgement, even PROCESSING,
-- is never proof that the customer's money arrived.
CREATE FUNCTION withdrawals.record_payment_confirmation(p_declaration uuid, p_lease uuid, p_result text,
    p_provider_status text, p_sha256 bytea, p_retry_seconds integer) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v payments.payment_declarations%ROWTYPE;
    v_status text := upper(p_provider_status);
    v_next text;
BEGIN
    IF p_result IS NULL OR p_result NOT IN ('ACKNOWLEDGED','REFUSED','NOT_SENT','UNCERTAIN')
       OR (p_sha256 IS NOT NULL AND length(p_sha256) <> 32)
       OR (p_result = 'ACKNOWLEDGED' AND (v_status IS NULL OR v_status !~ '^[A-Z_]{1,32}$' OR p_sha256 IS NULL)) THEN
        RAISE EXCEPTION 'invalid confirmation result' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v FROM payments.payment_declarations d WHERE d.id = p_declaration FOR UPDATE;
    IF NOT FOUND OR v.confirmation_status <> 'DISPATCHED' OR v.lease_token IS DISTINCT FROM p_lease THEN
        RETURN 'STALE';
    END IF;
    IF p_result = 'NOT_SENT' AND v.confirmation_attempts < 3 THEN
        UPDATE payments.payment_declarations d SET confirmation_status = 'QUEUED', lease_token = NULL,
            locked_until = NULL, failure_reason = 'PROVIDER_UNAVAILABLE',
            confirmation_next_at = clock_timestamp() + make_interval(secs => least(3600,
                greatest(coalesce(p_retry_seconds, 0), 30 * v.confirmation_attempts)))
        WHERE d.id = p_declaration;
        RETURN 'QUEUED';
    END IF;
    v_next := CASE p_result WHEN 'ACKNOWLEDGED' THEN 'ACKNOWLEDGED' WHEN 'UNCERTAIN' THEN 'UNCERTAIN'
                            ELSE 'REFUSED' END;
    UPDATE payments.payment_declarations d SET confirmation_status = v_next, lease_token = NULL, locked_until = NULL,
        answered_at = clock_timestamp(),
        provider_status = CASE WHEN p_result = 'ACKNOWLEDGED' THEN v_status END,
        failure_reason = CASE p_result WHEN 'REFUSED' THEN 'PROVIDER_REFUSED' WHEN 'NOT_SENT' THEN 'PROVIDER_UNAVAILABLE'
                                       WHEN 'UNCERTAIN' THEN 'CONFIRMATION_UNCERTAIN' END,
        evidence_sha256 = p_sha256
    WHERE d.id = p_declaration;
    UPDATE payments.payment_orders o SET next_check_at = clock_timestamp(), check_attempts = 0
    WHERE o.id = v.order_id;
    PERFORM withdrawals.order_publish(v.order_id, 'PAYMENT_CONFIRMATION_' || v_next);
    PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_CONFIRMATION_' || v_next, v.order_id, v_status,
        jsonb_build_object('attempts', v.confirmation_attempts,
            'evidence_sha256', CASE WHEN p_sha256 IS NOT NULL THEN encode(p_sha256, 'hex') END));
    RETURN v_next;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.record_payment_confirmation(uuid, uuid, text, text, bytea, integer) FROM PUBLIC;

---------------------------------------------------------------------------
-- 2. Customer payment issue reports (investigation evidence, never credit)
---------------------------------------------------------------------------
CREATE TABLE payments.payment_issue_reports (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id uuid NOT NULL REFERENCES payments.payment_orders,
    user_id uuid NOT NULL REFERENCES identity.users,
    support_case_id uuid NOT NULL UNIQUE REFERENCES support.cases,
    transferred_at timestamptz NOT NULL,
    originating_bank text NOT NULL CHECK (length(originating_bank) BETWEEN 2 AND 80
        AND originating_bank !~ '[[:cntrl:]]'),
    -- Kobo, as the customer reports it.
    amount_minor numeric NOT NULL CHECK (amount_minor > 0 AND amount_minor = trunc(amount_minor)
        AND amount_minor < 1e15),
    bank_reference text CHECK (bank_reference IS NULL OR bank_reference ~ '^[A-Za-z0-9/_.:-]{4,64}$'),
    nip_session_id text CHECK (nip_session_id IS NULL OR nip_session_id ~ '^[0-9]{10,40}$'),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX payment_issue_reports_order ON payments.payment_issue_reports(order_id, created_at DESC);
CREATE TRIGGER immutable_payment_issue_reports BEFORE UPDATE OR DELETE OR TRUNCATE ON payments.payment_issue_reports
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Reports an unrecognised transfer as a high-priority support case
-- (DEPOSIT_NOT_RECEIVED) linked to the order, with the details the
-- customer gave. No banking passwords, card details, PINs or one-time
-- codes are asked for or accepted. One open report per order; a repeat
-- with the same idempotency key returns the first.
CREATE FUNCTION withdrawals.report_payment_issue(p_customer uuid, p_session_digest text, p_order uuid,
    p_idempotency_key text, p_transferred_at timestamptz, p_bank text, p_amount text, p_bank_reference text,
    p_nip_session text, p_note text)
RETURNS TABLE(replayed boolean, report_id uuid, case_reference text, case_status text, reported_at text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_order payments.payment_orders%ROWTYPE;
    v_bank text := btrim(p_bank);
    v_reference text := nullif(btrim(p_bank_reference), '');
    v_session text := nullif(btrim(p_nip_session), '');
    v_note text := nullif(btrim(p_note), '');
    v_existing record;
    v_case record;
    v_public text;
    v_body text;
    v_id uuid;
BEGIN
    PERFORM payments.active_session(p_customer, p_session_digest);
    IF p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9_.:-]{8,128}$' THEN
        RAISE EXCEPTION 'an idempotency key is required' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order AND o.user_id = p_customer FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown order' USING ERRCODE = 'PY013';
    END IF;
    SELECT i.id, c.reference, c.status, i.created_at INTO v_existing FROM payments.payment_issue_reports i
    JOIN support.cases c ON c.id = i.support_case_id
    WHERE i.order_id = p_order AND c.idempotency_key = p_idempotency_key;
    IF FOUND THEN
        RETURN QUERY SELECT true, v_existing.id, v_existing.reference, v_existing.status,
            withdrawals.utc(v_existing.created_at);
        RETURN;
    END IF;
    IF v_order.operation_type <> 'ONRAMP' OR v_order.payment_instructions IS NULL
       OR v_order.status IN ('SETTLING','COMPLETED') THEN
        RAISE EXCEPTION 'this payment cannot be reported now' USING ERRCODE = 'PY023';
    END IF;
    IF v_bank IS NULL OR length(v_bank) NOT BETWEEN 2 AND 80 OR v_bank ~ '[[:cntrl:]]'
       OR p_amount IS NULL OR p_amount !~ '^[0-9]{1,12}(\.[0-9]{1,2})?$' OR p_amount::numeric <= 0
       OR (v_reference IS NOT NULL AND v_reference !~ '^[A-Za-z0-9/_.:-]{4,64}$')
       OR (v_session IS NOT NULL AND v_session !~ '^[0-9]{10,40}$')
       OR (v_note IS NOT NULL AND (length(v_note) > 1000 OR replace(v_note, E'\n', ' ') ~ '[[:cntrl:]]'))
       OR p_transferred_at IS NULL OR p_transferred_at < v_order.created_at - interval '1 hour'
       OR p_transferred_at > clock_timestamp() + interval '10 minutes' THEN
        RAISE EXCEPTION 'invalid payment issue' USING ERRCODE = 'PY001';
    END IF;
    IF EXISTS (SELECT 1 FROM payments.payment_issue_reports i JOIN support.cases c ON c.id = i.support_case_id
               WHERE i.order_id = p_order AND c.status NOT IN ('RESOLVED','CLOSED')) THEN
        RAISE EXCEPTION 'an issue is already open for this payment' USING ERRCODE = 'PY024';
    END IF;
    SELECT t.public_reference INTO v_public FROM payments.transactions t WHERE t.id = v_order.transaction_id;
    v_body := 'Bank transfer not recognised for ' || v_public || '. Sent '
        || to_char(p_transferred_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI') || ' UTC from ' || v_bank
        || ', NGN ' || to_char(p_amount::numeric, 'FM999999999990.00') || '.'
        || coalesce(' Bank reference: ' || v_reference || '.', '')
        || coalesce(' NIP session ID: ' || v_session || '.', '')
        || coalesce(E'\n\n' || v_note, '');
    SELECT c.case_id, c.reference, c.status INTO v_case
    FROM withdrawals.create_support_case(p_customer, p_idempotency_key, 'DEPOSIT_NOT_RECEIVED',
        'Bank transfer not recognised', v_body, v_public) c;
    INSERT INTO payments.payment_issue_reports(order_id, user_id, support_case_id, transferred_at, originating_bank,
        amount_minor, bank_reference, nip_session_id)
    VALUES (p_order, p_customer, v_case.case_id, p_transferred_at, v_bank, p_amount::numeric * 100, v_reference,
        v_session)
    RETURNING id INTO v_id;
    IF NOT EXISTS (SELECT 1 FROM payments.payment_declarations d WHERE d.order_id = p_order)
       AND withdrawals.confirmation_eligible(v_order.operation_type, v_order.status, v_order.payment_instructions,
                                             v_order.watch_until) THEN
        PERFORM withdrawals.record_declaration(p_order, p_customer, 'ISSUE_REPORT');
    ELSE
        UPDATE payments.payment_orders o SET next_check_at = clock_timestamp()
        WHERE o.id = p_order AND (o.status IN ('AWAITING_PAYMENT','UNDER_REVIEW') OR o.watch_until IS NOT NULL);
    END IF;
    PERFORM withdrawals.order_publish(p_order, 'PAYMENT_ISSUE_REPORTED');
    PERFORM withdrawals.order_audit('CUSTOMER', p_customer, 'PAYMENT_ISSUE_REPORTED', p_order, NULL,
        jsonb_build_object('support_case', v_case.reference, 'report_id', v_id));
    RETURN QUERY SELECT false, v_id, v_case.reference, v_case.status, withdrawals.utc(clock_timestamp());
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.report_payment_issue(uuid, text, uuid, text, timestamptz, text, text, text, text,
    text) FROM PUBLIC;

-- What the customer sees of their own order's verification: their report,
-- the confirmation request, the latest lookup, whether it is delayed or
-- under investigation, and their issue report.
CREATE FUNCTION withdrawals.customer_payment_progress(p_customer uuid, p_order uuid)
RETURNS TABLE(declared_at text, confirmation_status text, confirmation_provider_status text,
    confirmation_answered_at text, status_reason text, last_checked_at text, delayed boolean,
    under_investigation boolean, watch_until text, issue_reference text, issue_status text, issue_reported_at text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT withdrawals.utc(d.declared_at), d.confirmation_status, d.provider_status, withdrawals.utc(d.answered_at),
           o.status_reason, withdrawals.utc(o.last_checked_at),
           d.declared_at IS NOT NULL AND o.status IN ('AWAITING_PAYMENT','UNDER_REVIEW')
               AND d.declared_at < clock_timestamp() - interval '30 minutes',
           o.status = 'UNDER_REVIEW' OR coalesce(r.case_status NOT IN ('RESOLVED','CLOSED'), false),
           withdrawals.utc(o.watch_until), r.reference, r.case_status, withdrawals.utc(r.created_at)
    FROM payments.payment_orders o
    LEFT JOIN payments.payment_declarations d ON d.order_id = o.id
    LEFT JOIN LATERAL (SELECT c.reference, c.status AS case_status, i.created_at
                       FROM payments.payment_issue_reports i JOIN support.cases c ON c.id = i.support_case_id
                       WHERE i.order_id = o.id ORDER BY i.created_at DESC LIMIT 1) r ON true
    WHERE p_customer IS NOT NULL AND o.id = p_order AND o.user_id = p_customer;
$$;
REVOKE ALL ON FUNCTION withdrawals.customer_payment_progress(uuid, uuid) FROM PUBLIC;

---------------------------------------------------------------------------
-- 3. Adaptive status lookups
---------------------------------------------------------------------------
-- The delay before an order's next provider lookup, with up to 20 % jitter
-- so lookups do not bunch. Fastest while a customer's report is fresh;
-- held and expired orders back off; nothing is ever faster than every ten
-- seconds per order, and the executor's batch and the provider's rate-limit
-- pause still bound the total.
CREATE FUNCTION withdrawals.order_check_delay(p_status text, p_reason text, p_attempts integer,
    p_declared_at timestamptz) RETURNS interval
LANGUAGE sql VOLATILE SET search_path = pg_catalog, pg_temp AS $$
    SELECT make_interval(secs => d.base * (1 + random() * 0.2)) FROM (SELECT CASE
        WHEN p_status IN ('CANCELLED','EXPIRED') THEN 3600
        WHEN p_status = 'UNDER_REVIEW'
             AND p_reason IN ('DECLARED_PAYMENT_UNRECOGNIZED','PROVIDER_STATUS_REVERTED') THEN
            CASE WHEN p_declared_at < clock_timestamp() - interval '7 days' THEN 21600
                 ELSE least(60 * (1 << least(p_attempts, 5)), 1800) END
        WHEN p_status = 'UNDER_REVIEW' THEN 3600
        WHEN p_declared_at IS NOT NULL AND p_status IN ('AWAITING_PAYMENT','PROCESSING') THEN
            CASE WHEN p_declared_at > clock_timestamp() - interval '10 minutes' THEN 10
                 WHEN p_declared_at > clock_timestamp() - interval '1 hour' THEN 30
                 WHEN p_declared_at > clock_timestamp() - interval '6 hours' THEN 60
                 ELSE least(120 * (1 << least(p_attempts, 3)), 900) END
        WHEN p_status = 'PROCESSING' OR p_reason = 'PROVIDER_PROCESSING' THEN
            CASE WHEN p_attempts < 120 THEN least(15 * (1 << least(p_attempts, 2)), 60) ELSE 300 END
        ELSE least(20 * (1 << least(p_attempts, 5)), 600) END AS base) d;
$$;
REVOKE ALL ON FUNCTION withdrawals.order_check_delay(text, text, integer, timestamptz) FROM PUBLIC;

---------------------------------------------------------------------------
-- 5. Operator rechecks, investigation and indicators
---------------------------------------------------------------------------
CREATE TABLE payments.status_rechecks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id uuid NOT NULL REFERENCES payments.payment_orders,
    requested_by uuid NOT NULL REFERENCES identity.users,
    reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 10 AND 500 AND reason !~ '[[:cntrl:]]'),
    requested_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX status_rechecks_order ON payments.status_rechecks(order_id, requested_at DESC);
CREATE INDEX status_rechecks_recent ON payments.status_rechecks(requested_at DESC);
CREATE TRIGGER immutable_status_rechecks BEFORE UPDATE OR DELETE OR TRUNCATE ON payments.status_rechecks
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- A fresh provider lookup of an order that is still looked up, through the
-- executor's own schedule (never a provider call from here). At most one a
-- minute per order and thirty a minute in all.
CREATE FUNCTION withdrawals.request_order_recheck(p_actor uuid, p_order uuid, p_reason text) RETURNS text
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
    IF NOT (v_order.status IN ('INITIATION_UNKNOWN','AWAITING_PAYMENT','PROCESSING')
            OR (v_order.status = 'UNDER_REVIEW' AND v_order.status_reason IN ('INITIATION_UNRESOLVED',
                'DECLARED_PAYMENT_UNRECOGNIZED','PROVIDER_STATUS_REVERTED'))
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
REVOKE ALL ON FUNCTION withdrawals.request_order_recheck(uuid, uuid, text) FROM PUBLIC;

CREATE FUNCTION admin.request_payment_recheck(p_order uuid, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('PROVIDER_OPERATIONS_RECOVER');
    v_result text;
BEGIN
    v_result := withdrawals.request_order_recheck(v_actor, p_order, p_reason);
    PERFORM admin.audit(v_actor, 'PAYMENT_STATUS_RECHECK_REQUESTED', 'payments.payment_order', p_order,
        btrim(p_reason), '{}');
    RETURN jsonb_build_object('order_id', p_order, 'status', v_result);
END;
$$;

-- Everything an operator needs to investigate one payment order, without
-- secrets, full bank account numbers or provider payloads.
CREATE FUNCTION admin.payment_investigation(p_order uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('TRANSACTION_VIEW');
    v payments.payment_orders%ROWTYPE;
    v_quote record;
BEGIN
    SELECT * INTO v FROM payments.payment_orders o WHERE o.id = p_order;
    PERFORM admin.require(FOUND, 'AD404', 'unknown payment order');
    SELECT q.source_currency, q.source_precision, q.source_amount_minor, q.destination_currency,
           q.destination_precision, q.destination_amount_minor, q.rate, q.developer_fee_bps, q.developer_fee_minor,
           q.exact_output, q.expires_at, src.code AS source_network, dst.code AS destination_network
    INTO v_quote FROM payments.payment_quotes q
    LEFT JOIN wallets.asset_networks san ON san.id = q.source_asset_network_id
    LEFT JOIN wallets.networks src ON src.id = san.network_id
    LEFT JOIN wallets.asset_networks dan ON dan.id = q.destination_asset_network_id
    LEFT JOIN wallets.networks dst ON dst.id = dan.network_id
    WHERE q.id = v.quote_id;
    RETURN jsonb_build_object(
        'order', jsonb_build_object('id', v.id, 'reference', (SELECT t.public_reference FROM payments.transactions t
                WHERE t.id = v.transaction_id),
            'provider_reference', v.provider_reference, 'operation_type', v.operation_type, 'customer_id', v.user_id,
            'status', v.status, 'status_reason', v.status_reason, 'provider_status', v.provider_status,
            'environment', v.environment, 'created_at', v.created_at, 'initiated_at', v.initiated_at,
            'instructions_expire_at', v.instructions_expire_at, 'watch_until', v.watch_until,
            'provider_completed_at', v.provider_completed_at, 'settled_at', v.settled_at,
            'completed_at', v.completed_at, 'bank_name', v.payment_instructions ->> 'bank_name',
            'account_number_masked', CASE WHEN v.payment_instructions ? 'account_number'
                THEN '••••' || right(v.payment_instructions ->> 'account_number', 4) END),
        'amounts', jsonb_build_object('source_currency', v_quote.source_currency,
            'source_network', v_quote.source_network,
            'source_amount_minor', admin.minor_text(v_quote.source_amount_minor),
            'source_precision', v_quote.source_precision,
            'destination_currency', v_quote.destination_currency, 'destination_network', v_quote.destination_network,
            'destination_amount_minor', admin.minor_text(v_quote.destination_amount_minor),
            'destination_precision', v_quote.destination_precision,
            'delivered_amount_minor', admin.minor_text(v.delivered_amount_minor),
            'developer_fee_bps', v_quote.developer_fee_bps,
            'developer_fee_minor', admin.minor_text(v_quote.developer_fee_minor),
            'rate', v_quote.rate, 'exact_output', v_quote.exact_output, 'quote_expired_at', v_quote.expires_at),
        'lookups', jsonb_build_object('last_checked_at', v.last_checked_at, 'next_check_at', v.next_check_at,
            'attempts', v.check_attempts,
            'provider_paused_until', (SELECT max(r.retry_at) FROM payments.provider_requests r
                                      WHERE r.retry_at > clock_timestamp()),
            'rechecks', coalesce((SELECT jsonb_agg(jsonb_build_object('requested_at', r.requested_at,
                    'requested_by', r.requested_by, 'reason', r.reason) ORDER BY r.requested_at DESC)
                FROM (SELECT * FROM payments.status_rechecks r WHERE r.order_id = v.id
                      ORDER BY r.requested_at DESC LIMIT 10) r), '[]'::jsonb)),
        'declaration', (SELECT jsonb_build_object('declared_at', d.declared_at, 'source', d.source,
                'confirmation_status', d.confirmation_status, 'attempts', d.confirmation_attempts,
                'dispatched_at', d.dispatched_at, 'answered_at', d.answered_at, 'provider_status', d.provider_status,
                'failure_reason', d.failure_reason)
            FROM payments.payment_declarations d WHERE d.order_id = v.id),
        'webhooks', coalesce((SELECT jsonb_agg(jsonb_build_object('event_type', w.event_type,
                'signature_verified', w.signature_verified, 'processing_status', w.processing_status,
                'received_at', w.received_at, 'processed_at', w.processed_at) ORDER BY w.received_at DESC)
            FROM (SELECT * FROM integrations.webhook_events w WHERE w.operation_reference = v.provider_reference::text
                  ORDER BY w.received_at DESC LIMIT 20) w), '[]'::jsonb),
        'delivery', jsonb_build_object('transaction_hash', v.provider_hash, 'explorer_url', v.explorer_url,
            'settlement_deposit_id', v.settlement_deposit_id,
            'deposit_status', (SELECT dp.status FROM payments.deposits dp WHERE dp.id = v.settlement_deposit_id)),
        'developer_fee', (SELECT jsonb_build_object('status', f.status, 'status_reason', f.status_reason,
                'fee_bps', f.fee_bps, 'authorized_minor', f.authorized_minor::text, 'earned_minor', f.earned_minor::text,
                'earned_at', f.earned_at, 'collected_at', f.collected_at)
            FROM payments.developer_fees f WHERE f.order_id = v.id),
        'late_records', coalesce((SELECT jsonb_agg(jsonb_build_object('provider_status', l.provider_status,
                'order_status', l.order_status, 'transaction_hash', l.provider_hash))
            FROM payments.payment_late_records l WHERE l.order_id = v.id), '[]'::jsonb),
        'refunds', coalesce((SELECT jsonb_agg(jsonb_build_object('id', r.id, 'status', r.status,
                'due_at', r.due_at)) FROM payments.payment_refunds r WHERE r.order_id = v.id), '[]'::jsonb),
        'issue_reports', coalesce((SELECT jsonb_agg(jsonb_build_object('reported_at', i.created_at,
                'transferred_at', i.transferred_at, 'originating_bank', i.originating_bank,
                'amount_kobo', admin.minor_text(i.amount_minor), 'bank_reference', i.bank_reference,
                'nip_session_id', i.nip_session_id, 'support_case', c.reference, 'support_status', c.status)
                ORDER BY i.created_at DESC)
            FROM payments.payment_issue_reports i JOIN support.cases c ON c.id = i.support_case_id
            WHERE i.order_id = v.id), '[]'::jsonb),
        'audit', coalesce((SELECT jsonb_agg(jsonb_build_object('at', e.created_at, 'actor_type', e.actor_type,
                'action', e.action, 'reason', e.reason) ORDER BY e.created_at DESC)
            FROM (SELECT * FROM audit.audit_events e WHERE e.resource_id = v.id
                  ORDER BY e.created_at DESC LIMIT 50) e), '[]'::jsonb));
END;
$$;

-- Payment-processing indicators for the console: work waiting on the
-- provider, on customers, on the chain or on operators.
CREATE FUNCTION admin.payment_indicators() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('TRANSACTION_VIEW');
BEGIN
    RETURN jsonb_build_object(
        'pending_onramps', (SELECT count(*) FROM payments.payment_orders o
            WHERE o.operation_type = 'ONRAMP' AND o.status = 'AWAITING_PAYMENT'),
        'declared_awaiting_verification', (SELECT count(*) FROM payments.payment_declarations d
            JOIN payments.payment_orders o ON o.id = d.order_id WHERE o.status IN ('AWAITING_PAYMENT','UNDER_REVIEW')),
        'declared_delayed', (SELECT count(*) FROM payments.payment_declarations d
            JOIN payments.payment_orders o ON o.id = d.order_id WHERE o.status IN ('AWAITING_PAYMENT','UNDER_REVIEW')
              AND d.declared_at < clock_timestamp() - interval '30 minutes'),
        'confirmations_uncertain', (SELECT count(*) FROM payments.payment_declarations d
            JOIN payments.payment_orders o ON o.id = d.order_id
            WHERE d.confirmation_status = 'UNCERTAIN' AND o.status IN ('AWAITING_PAYMENT','UNDER_REVIEW')),
        'lookups_overdue', (SELECT count(*) FROM payments.payment_orders o
            WHERE (o.status IN ('INITIATION_UNKNOWN','AWAITING_PAYMENT','PROCESSING')
                   OR (o.status = 'UNDER_REVIEW' AND o.status_reason IN ('INITIATION_UNRESOLVED',
                       'DECLARED_PAYMENT_UNRECOGNIZED','PROVIDER_STATUS_REVERTED')))
              AND o.next_check_at < clock_timestamp() - interval '15 minutes'),
        'webhook_failures_24h', (SELECT count(*) FROM integrations.webhook_events w
            WHERE w.processing_status IN ('FAILED','REJECTED','UNDER_REVIEW')
              AND w.received_at > clock_timestamp() - interval '24 hours'),
        'delivery_hash_missing', (SELECT count(*) FROM payments.payment_orders o
            WHERE o.status = 'SETTLING' AND o.status_reason = 'DELIVERY_HASH_MISSING'),
        'awaiting_wallet_credit', (SELECT count(*) FROM payments.payment_orders o WHERE o.status = 'SETTLING'),
        'under_investigation', (SELECT count(*) FROM payments.payment_orders o WHERE o.status = 'UNDER_REVIEW'),
        'open_issue_reports', (SELECT count(*) FROM payments.payment_issue_reports i
            JOIN support.cases c ON c.id = i.support_case_id WHERE c.status NOT IN ('RESOLVED','CLOSED')),
        'refunds_expected', (SELECT count(*) FROM payments.payment_refunds r WHERE r.status = 'EXPECTED'),
        'refunds_overdue', (SELECT count(*) FROM payments.payment_refunds r WHERE r.status = 'OVERDUE'),
        'revenue_uncollected', (SELECT count(*) FROM payments.developer_fees f WHERE f.status = 'EARNED'),
        'revenue_under_review', (SELECT count(*) FROM payments.developer_fees f WHERE f.status = 'UNDER_REVIEW'),
        'late_provider_records', (SELECT count(*) FROM payments.payment_late_records l
            JOIN payments.payment_orders o ON o.id = l.order_id WHERE o.watch_until IS NOT NULL));
END;
$$;

---------------------------------------------------------------------------
-- 6. Service notices for provider outages and maintenance
---------------------------------------------------------------------------
-- What customers are told while a product is suspended or degraded. A
-- notice never suspends or restores anything by itself: new orders are
-- refused by the emergency suspension (admin.financial_suspensions), and a
-- suspension is lifted only by the dual-approved restoration, which ends
-- its notices and tells the affected customers. A provider answering again
-- restores nothing.
CREATE TABLE payments.service_notices (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    scope text NOT NULL CHECK (scope IN ('ALL','EXTERNAL_WITHDRAWAL','INTERNAL_TRANSFER','ONRAMP','OFFRAMP',
        'PAY_ANYONE','CONVERSION')),
    provider_id uuid REFERENCES integrations.providers,
    -- The emergency suspension it explains (admin.financial_suspensions),
    -- checked by the administrative function that publishes it.
    suspension_id uuid,
    severity text NOT NULL CHECK (severity IN ('MAINTENANCE','DEGRADED','OUTAGE')),
    title text NOT NULL CHECK (length(btrim(title)) BETWEEN 3 AND 80 AND title !~ '[[:cntrl:]]'),
    message text NOT NULL CHECK (length(btrim(message)) BETWEEN 10 AND 400 AND message !~ '[[:cntrl:]]'),
    published_by uuid NOT NULL REFERENCES identity.users,
    published_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    ended_at timestamptz,
    ended_by uuid REFERENCES identity.users,
    end_reason text CHECK (end_reason IN ('ENDED','RESTORED')),
    customers_notified integer CHECK (customers_notified IS NULL OR customers_notified >= 0),
    CHECK ((ended_at IS NULL) = (ended_by IS NULL) AND (ended_at IS NULL) = (end_reason IS NULL))
);
CREATE UNIQUE INDEX one_active_service_notice ON payments.service_notices(scope,
    coalesce(provider_id, '00000000-0000-0000-0000-000000000000'::uuid)) WHERE ended_at IS NULL;

CREATE FUNCTION withdrawals.guard_service_notice() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF OLD.ended_at IS NOT NULL
       OR (NEW.id, NEW.scope, NEW.provider_id, NEW.suspension_id, NEW.severity, NEW.title, NEW.message,
           NEW.published_by, NEW.published_at)
          IS DISTINCT FROM
          (OLD.id, OLD.scope, OLD.provider_id, OLD.suspension_id, OLD.severity, OLD.title, OLD.message,
           OLD.published_by, OLD.published_at) THEN
        RAISE EXCEPTION 'a published notice only ends' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.guard_service_notice() FROM PUBLIC;
CREATE TRIGGER guard_service_notice BEFORE UPDATE ON payments.service_notices
    FOR EACH ROW EXECUTE FUNCTION withdrawals.guard_service_notice();
CREATE TRIGGER no_service_notice_delete BEFORE DELETE OR TRUNCATE ON payments.service_notices
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

CREATE FUNCTION withdrawals.scope_label(p_scope text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE p_scope WHEN 'ONRAMP' THEN 'Add Money' WHEN 'OFFRAMP' THEN 'Cash Out'
        WHEN 'PAY_ANYONE' THEN 'Pay Anyone' WHEN 'CONVERSION' THEN 'Convert'
        WHEN 'EXTERNAL_WITHDRAWAL' THEN 'Send to a wallet' WHEN 'INTERNAL_TRANSFER' THEN 'Send to a DeyPay user'
        ELSE 'DeyPay payments' END;
$$;
REVOKE ALL ON FUNCTION withdrawals.scope_label(text) FROM PUBLIC;

-- Published by an administrator (admin.publish_service_notice).
CREATE FUNCTION withdrawals.publish_service_notice(p_actor uuid, p_scope text, p_provider text, p_suspension uuid,
    p_severity text, p_title text, p_message text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_provider uuid;
    v_id uuid;
BEGIN
    IF p_provider IS NOT NULL THEN
        SELECT p.id INTO v_provider FROM integrations.providers p WHERE p.provider_code = p_provider;
        IF v_provider IS NULL THEN
            RAISE EXCEPTION 'unknown provider' USING ERRCODE = 'AD422';
        END IF;
    END IF;
    INSERT INTO payments.service_notices(scope, provider_id, suspension_id, severity, title, message, published_by)
    VALUES (p_scope, v_provider, p_suspension, p_severity, btrim(p_title), btrim(p_message), p_actor)
    RETURNING id INTO v_id;
    RETURN v_id;
EXCEPTION
    WHEN unique_violation THEN
        RAISE EXCEPTION 'a notice is already published for this service' USING ERRCODE = 'AD409';
    WHEN check_violation THEN
        RAISE EXCEPTION 'a scope, severity, a 3–80 character title and a 10–400 character message are required'
            USING ERRCODE = 'AD422';
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.publish_service_notice(uuid, text, text, uuid, text, text, text) FROM PUBLIC;

-- Ends one notice. RESTORED (from an approved restoration) also tells the
-- customers it affected: those with an order of its scope still open, or
-- started from a day before it was published.
CREATE FUNCTION withdrawals.end_service_notice(p_actor uuid, p_notice uuid, p_restored boolean) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v payments.service_notices%ROWTYPE;
    v_event uuid;
    v_customer uuid;
    v_count integer := 0;
    v_label text;
BEGIN
    SELECT * INTO v FROM payments.service_notices n WHERE n.id = p_notice FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown notice' USING ERRCODE = 'AD404';
    END IF;
    IF v.ended_at IS NOT NULL THEN
        RAISE EXCEPTION 'the notice has already ended' USING ERRCODE = 'AD409';
    END IF;
    IF p_restored THEN
        v_label := withdrawals.scope_label(v.scope);
        INSERT INTO integrations.outbox_events(aggregate_type, aggregate_id, event_type, payload)
        VALUES ('payments.service_notice', v.id, 'SERVICE_RESTORED', jsonb_build_object('notice_id', v.id,
            'scope', v.scope))
        RETURNING id INTO v_event;
        FOR v_customer IN
            SELECT DISTINCT o.user_id FROM payments.payment_orders o
            WHERE (v.scope = 'ALL' OR o.operation_type = v.scope)
              AND (o.provider_id = v.provider_id OR v.provider_id IS NULL)
              AND (o.status NOT IN ('COMPLETED','FAILED','CANCELLED','EXPIRED') OR o.watch_until IS NOT NULL
                   OR o.created_at > v.published_at - interval '1 day')
            LIMIT 10000
        LOOP
            PERFORM withdrawals.notify(v_event, v_customer, 'SERVICE_RESTORED', 'STATUS_UPDATE', false, 'positive',
                v_label || ' is available again',
                'The service interruption affecting ' || v_label || ' has ended. Payments already in progress '
                    || 'continue as normal; you don''t need to send money again.',
                CASE WHEN v.scope = 'ONRAMP' THEN '/app/add-money' ELSE '/app/activity' END, NULL,
                'transaction_update', '{}'::jsonb, clock_timestamp());
            v_count := v_count + 1;
        END LOOP;
    END IF;
    UPDATE payments.service_notices n SET ended_at = clock_timestamp(), ended_by = p_actor,
        end_reason = CASE WHEN p_restored THEN 'RESTORED' ELSE 'ENDED' END,
        customers_notified = CASE WHEN p_restored THEN v_count END
    WHERE n.id = p_notice;
    RETURN v_count;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.end_service_notice(uuid, uuid, boolean) FROM PUBLIC;

-- Called by the approved restoration of a suspension (admin.decide_approval).
CREATE FUNCTION withdrawals.end_suspension_notices(p_suspension uuid, p_actor uuid) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_notice uuid;
    v_count integer := 0;
BEGIN
    FOR v_notice IN SELECT n.id FROM payments.service_notices n
                    WHERE n.suspension_id = p_suspension AND n.ended_at IS NULL LOOP
        PERFORM withdrawals.end_service_notice(p_actor, v_notice, true);
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.end_suspension_notices(uuid, uuid) FROM PUBLIC;

-- The notices in force, for every customer (no personal data).
CREATE FUNCTION withdrawals.current_service_notices()
RETURNS TABLE(notice_id uuid, scope text, provider_code text, severity text, title text, message text,
    published_at text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT n.id, n.scope, p.provider_code, n.severity, n.title, n.message, withdrawals.utc(n.published_at)
    FROM payments.service_notices n LEFT JOIN integrations.providers p ON p.id = n.provider_id
    WHERE n.ended_at IS NULL ORDER BY n.published_at DESC LIMIT 20;
$$;
REVOKE ALL ON FUNCTION withdrawals.current_service_notices() FROM PUBLIC;

CREATE FUNCTION admin.publish_service_notice(p_scope text, p_provider text, p_suspension uuid, p_severity text,
    p_title text, p_message text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('EMERGENCY_SUSPEND');
    v_id uuid;
BEGIN
    IF p_suspension IS NOT NULL THEN
        PERFORM admin.require(EXISTS (SELECT 1 FROM admin.financial_suspensions s WHERE s.id = p_suspension
            AND s.lifted_at IS NULL AND s.scope IN ('ALL', p_scope)), 'AD422',
            'the suspension must be active and cover this service');
    END IF;
    v_id := withdrawals.publish_service_notice(v_actor, p_scope, p_provider, p_suspension, p_severity, p_title,
        p_message);
    PERFORM admin.audit(v_actor, 'SERVICE_NOTICE_PUBLISHED', 'payments.service_notice', v_id, btrim(p_title),
        jsonb_build_object('scope', p_scope, 'provider', p_provider, 'suspension_id', p_suspension,
            'severity', p_severity));
    RETURN jsonb_build_object('notice_id', v_id);
END;
$$;

-- Ends a notice without restoring anything (for example a maintenance
-- window that ended); a suspension's notice ends with its restoration.
CREATE FUNCTION admin.end_service_notice(p_notice uuid, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('EMERGENCY_SUSPEND');
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 1000), 'AD422', 'a reason of 10–1000 characters is required');
    PERFORM withdrawals.end_service_notice(v_actor, p_notice, false);
    PERFORM admin.audit(v_actor, 'SERVICE_NOTICE_ENDED', 'payments.service_notice', p_notice, btrim(p_reason), '{}');
    RETURN jsonb_build_object('notice_id', p_notice, 'ended', true);
END;
$$;

CREATE FUNCTION admin.service_notices() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('DASHBOARD_VIEW');
BEGIN
    RETURN jsonb_build_object(
        'active', coalesce((SELECT jsonb_agg(jsonb_build_object('id', n.id, 'scope', n.scope,
                'provider', p.provider_code, 'suspension_id', n.suspension_id, 'severity', n.severity,
                'title', n.title, 'message', n.message, 'published_at', n.published_at) ORDER BY n.published_at DESC)
            FROM payments.service_notices n LEFT JOIN integrations.providers p ON p.id = n.provider_id
            WHERE n.ended_at IS NULL), '[]'::jsonb),
        'history', coalesce((SELECT jsonb_agg(jsonb_build_object('id', n.id, 'scope', n.scope,
                'severity', n.severity, 'title', n.title, 'published_at', n.published_at, 'ended_at', n.ended_at,
                'end_reason', n.end_reason, 'customers_notified', n.customers_notified) ORDER BY n.published_at DESC)
            FROM (SELECT * FROM payments.service_notices n WHERE n.ended_at IS NOT NULL
                  ORDER BY n.published_at DESC LIMIT 50) n), '[]'::jsonb));
END;
$$;

-- 3. Status lookups: adaptive schedule, held on-ramps watched (copied
-- from 202612090002 with the DEC-059 changes marked in place).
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
    WHERE (o.status IN ('INITIATION_UNKNOWN','AWAITING_PAYMENT','PROCESSING')
           OR (o.status = 'UNDER_REVIEW' AND o.status_reason IN ('INITIATION_UNRESOLVED','DECLARED_PAYMENT_UNRECOGNIZED','PROVIDER_STATUS_REVERTED'))
           OR o.watch_until IS NOT NULL)
      AND o.next_check_at > clock_timestamp()
      AND EXISTS (SELECT 1 FROM integrations.webhook_events e
                  WHERE e.operation_reference = o.provider_reference::text AND e.signature_verified
                    AND e.received_at > coalesce(o.last_checked_at, o.created_at));

    FOR v_row IN
        SELECT o.id, o.status FROM payments.payment_orders o
        WHERE o.environment = v_environment AND o.next_check_at <= clock_timestamp()
          AND (o.status IN ('ACCEPTED','INITIATION_UNKNOWN','AWAITING_PAYMENT','PROCESSING')
               OR (o.status = 'UNDER_REVIEW' AND o.status_reason IN ('INITIATION_UNRESOLVED','DECLARED_PAYMENT_UNRECOGNIZED','PROVIDER_STATUS_REVERTED'))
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

REVOKE ALL ON FUNCTION withdrawals.payment_order_work(integer, integer) FROM PUBLIC;

CREATE OR REPLACE FUNCTION withdrawals.record_payment_history_page(p_page integer, p_references text[], p_more boolean,
    p_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_cursor payments.payment_history_cursors%ROWTYPE;
BEGIN
    IF p_page IS NULL OR p_more IS NULL OR p_sha256 IS NULL OR length(p_sha256) <> 32 OR p_references IS NULL THEN
        RAISE EXCEPTION 'invalid history page' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_cursor FROM payments.payment_history_cursors c
    WHERE c.provider_id = withdrawals.payment_provider() AND c.environment = integrations.declared_environment()
    FOR UPDATE;
    IF NOT FOUND OR v_cursor.next_page <> p_page THEN
        RETURN 'STALE';
    END IF;
    UPDATE payments.payment_orders o SET next_check_at = clock_timestamp()
    WHERE o.provider_reference::text = ANY (SELECT lower(r) FROM unnest(p_references) r)
      AND (o.status IN ('INITIATION_UNKNOWN','AWAITING_PAYMENT','PROCESSING')
           OR (o.status = 'UNDER_REVIEW' AND o.status_reason IN ('INITIATION_UNRESOLVED','DECLARED_PAYMENT_UNRECOGNIZED','PROVIDER_STATUS_REVERTED'))
           OR o.watch_until IS NOT NULL);
    IF p_more AND p_page < 2000 THEN
        UPDATE payments.payment_history_cursors c SET next_page = p_page + 1,
            pass_started_at = coalesce(c.pass_started_at, clock_timestamp()), failures = 0,
            last_evidence_sha256 = p_sha256, next_attempt_at = clock_timestamp()
        WHERE c.provider_id = v_cursor.provider_id AND c.environment = v_cursor.environment;
        RETURN 'CONTINUE';
    END IF;
    UPDATE payments.payment_history_cursors c SET next_page = 1, pass_started_at = NULL,
        last_complete_at = clock_timestamp(), failures = 0, last_evidence_sha256 = p_sha256,
        next_attempt_at = clock_timestamp() + interval '15 minutes'
    WHERE c.provider_id = v_cursor.provider_id AND c.environment = v_cursor.environment;
    RETURN 'COMPLETE';
END;
$$;

REVOKE ALL ON FUNCTION withdrawals.record_payment_history_page(integer, text[], boolean, bytea) FROM PUBLIC;

-- 4. Provider status: PROCESSING is not receipt; declared payments are held, not expired.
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
            ON CONFLICT (order_id, provider_status) DO NOTHING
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
    IF p_result = 'NOT_FOUND' THEN
        IF v_order.status IN ('AWAITING_PAYMENT','PROCESSING')
           AND v_order.initiated_at < clock_timestamp() - interval '1 hour' THEN
            UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_RECORD_MISSING',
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
        UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_STATE_UNEXPECTED'
        WHERE o.id = p_order;
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_UNDER_REVIEW');
        RETURN 'UNDER_REVIEW';
    END IF;
    RETURN v_order.status;
END;
$$;

REVOKE ALL ON FUNCTION withdrawals.record_payment_status(uuid, text, jsonb, bytea) FROM PUBLIC;

-- 9. Restoring a suspension ends its notices (copied from 202612100001).
CREATE OR REPLACE FUNCTION admin.decide_approval(p_request uuid, p_approve boolean, p_reason text, p_secret_sha256 bytea)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v admin.approval_requests%ROWTYPE;
    v_actor uuid;
    v_user uuid;
    v_result jsonb := '{}'::jsonb;
    v_restriction compliance.account_restrictions%ROWTYPE;
BEGIN
    SELECT * INTO v FROM admin.approval_requests r WHERE r.id = p_request FOR UPDATE;
    PERFORM admin.require(FOUND, 'AD404', 'unknown request');
    v_actor := admin.sensitive_actor(admin.approval_permission(v.action));
    PERFORM admin.require(v.status = 'PENDING', 'AD409', 'the request is no longer pending');
    PERFORM admin.require(admin.text_ok(p_reason, 3, 1000), 'AD422', 'a reason is required');
    IF v.expires_at <= clock_timestamp() THEN
        UPDATE admin.approval_requests r SET status = 'EXPIRED', decided_at = clock_timestamp() WHERE r.id = p_request;
        PERFORM admin.audit(v_actor, 'APPROVAL_EXPIRED', 'admin.approval_request', p_request, NULL,
            jsonb_build_object('action', v.action));
        RETURN jsonb_build_object('status', 'EXPIRED');
    END IF;
    PERFORM admin.require(v.requested_by <> v_actor, 'AD403', 'a request is decided by someone other than its requester');
    PERFORM admin.require(v.target_id IS DISTINCT FROM v_actor, 'AD403', 'you cannot decide a request about your own account');
    PERFORM admin.require(v.payload_sha256 = sha256(convert_to(v.action || '|' || coalesce(v.target_id::text, '') || '|'
        || v.payload::text, 'UTF8')), 'AD409', 'the request terms do not match their digest');
    IF NOT p_approve THEN
        UPDATE admin.approval_requests r SET status = 'REJECTED', decided_by = v_actor, decided_at = clock_timestamp(),
            decision_reason = btrim(p_reason) WHERE r.id = p_request;
        PERFORM admin.audit(v_actor, 'APPROVAL_REJECTED', 'admin.approval_request', p_request, btrim(p_reason),
            jsonb_build_object('action', v.action, 'requested_by', v.requested_by));
        RETURN jsonb_build_object('status', 'REJECTED');
    END IF;

    CASE v.action
    WHEN 'ADMIN_PROVISION' THEN
        PERFORM admin.require(length(p_secret_sha256) = 32, 'AD422', 'an invitation digest is required');
        PERFORM admin.require(NOT EXISTS (SELECT 1 FROM identity.users u WHERE u.email = v.payload->>'email'), 'AD409',
            'this address already belongs to an account');
        INSERT INTO identity.users(email, status) VALUES (v.payload->>'email', 'REGISTERED') RETURNING id INTO v_user;
        INSERT INTO admin.administrators(user_id, display_name, provisioned_by, provisioning_reference)
        VALUES (v_user, v.payload->>'display_name', v.requested_by, 'approval:' || v.id::text);
        INSERT INTO audit.admin_assignments(user_id, role_id, assigned_by, approval_request_id)
        SELECT v_user, r.id, v_actor, v.id FROM audit.admin_roles r
        WHERE r.role_code IN (SELECT jsonb_array_elements_text(v.payload->'roles'));
        INSERT INTO admin.invitations(user_id, purpose, token_sha256, issued_by, expires_at)
        VALUES (v_user, 'ONBOARDING', p_secret_sha256, v_actor,
            clock_timestamp() + make_interval(secs => admin.policy('invitation_seconds')));
        PERFORM admin.event(v_user, NULL, 'ACCOUNT_PROVISIONED', true, jsonb_build_object('approved_by', v_actor));
        v_result := jsonb_build_object('administrator_id', v_user, 'invitation', true);
    WHEN 'ADMIN_RESET' THEN
        PERFORM admin.require(length(p_secret_sha256) = 32, 'AD422', 'an invitation digest is required');
        PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = v.target_id
            AND a.status <> 'SUSPENDED'), 'AD409', 'the administrator is suspended');
        UPDATE admin.mfa_factors f SET status = 'REVOKED', revoked_at = clock_timestamp()
        WHERE f.user_id = v.target_id AND f.status IN ('ACTIVE','PENDING');
        DELETE FROM admin.credentials c WHERE c.user_id = v.target_id;
        PERFORM admin.revoke_sessions(v.target_id, 'ACCOUNT_RESET', NULL);
        UPDATE admin.invitations i SET revoked_at = clock_timestamp()
        WHERE i.user_id = v.target_id AND i.consumed_at IS NULL AND i.revoked_at IS NULL;
        UPDATE admin.administrators a SET status = 'INVITED', status_changed_at = clock_timestamp(),
            status_reason = 'Reset approved: ' || left(v.reason, 400)
        WHERE a.user_id = v.target_id;
        INSERT INTO admin.invitations(user_id, purpose, token_sha256, issued_by, expires_at)
        VALUES (v.target_id, 'RESET', p_secret_sha256, v_actor,
            clock_timestamp() + make_interval(secs => admin.policy('invitation_seconds')));
        PERFORM admin.event(v.target_id, NULL, 'ACCOUNT_RESET', true, jsonb_build_object('approved_by', v_actor));
        v_result := jsonb_build_object('administrator_id', v.target_id, 'invitation', true);
    WHEN 'ROLE_GRANT' THEN
        PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = v.target_id
            AND a.status <> 'SUSPENDED'), 'AD409', 'the administrator is suspended');
        INSERT INTO audit.admin_assignments(user_id, role_id, assigned_by, approval_request_id)
        SELECT v.target_id, r.id, v_actor, v.id FROM audit.admin_roles r WHERE r.role_code = v.payload->>'role'
        ON CONFLICT DO NOTHING;
        PERFORM admin.event(v.target_id, NULL, 'ROLE_GRANTED', true,
            jsonb_build_object('role', v.payload->>'role', 'requested_by', v.requested_by, 'approved_by', v_actor));
        v_result := jsonb_build_object('role', v.payload->>'role');
    WHEN 'ADMIN_REACTIVATE' THEN
        PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = v.target_id
            AND a.status = 'SUSPENDED'), 'AD409', 'the administrator is not suspended');
        UPDATE admin.administrators a SET
            status = CASE WHEN EXISTS (SELECT 1 FROM admin.mfa_factors f WHERE f.user_id = a.user_id AND f.status = 'ACTIVE')
                          AND EXISTS (SELECT 1 FROM admin.credentials c WHERE c.user_id = a.user_id)
                          AND a.activated_at IS NOT NULL THEN 'ACTIVE' ELSE 'INVITED' END,
            status_reason = NULL, status_changed_at = clock_timestamp()
        WHERE a.user_id = v.target_id;
        UPDATE identity.users u SET status = 'REGISTERED', updated_at = clock_timestamp() WHERE u.id = v.target_id;
        PERFORM admin.event(v.target_id, NULL, 'ACCOUNT_REACTIVATED', true, jsonb_build_object('approved_by', v_actor));
        v_result := jsonb_build_object('administrator_id', v.target_id);
    WHEN 'CUSTOMER_RESTORE' THEN
        SELECT * INTO v_restriction FROM compliance.account_restrictions r
        WHERE r.id = (v.payload->>'restriction_id')::uuid AND r.user_id = v.target_id FOR UPDATE;
        PERFORM admin.require(FOUND AND v_restriction.active, 'AD409', 'the restriction is no longer active');
        UPDATE compliance.account_restrictions r SET active = false, lifted_at = clock_timestamp(), lifted_by = v_actor,
            lift_approval_id = v.id
        WHERE r.id = v_restriction.id;
        v_result := jsonb_build_object('customer_id', v.target_id, 'restriction_id', v_restriction.id,
            'remaining_restrictions', (SELECT count(*) FROM compliance.account_restrictions r
                WHERE r.user_id = v.target_id AND r.active));
    WHEN 'EMERGENCY_RESTORE' THEN
        PERFORM pg_advisory_xact_lock(admin.suspension_lock_key());
        UPDATE admin.financial_suspensions s SET lifted_at = clock_timestamp(), lifted_by = v_actor, lift_approval_id = v.id
        WHERE s.id = v.target_id AND s.lifted_at IS NULL;
        PERFORM admin.require(FOUND, 'AD409', 'the suspension is no longer active');
        -- DEC-059: the suspension's service notices end and the customers
        -- they affected are told the service is available again.
        v_result := jsonb_build_object('suspension_id', v.target_id,
            'notices_ended', withdrawals.end_suspension_notices(v.target_id, v_actor));
    END CASE;
    UPDATE admin.approval_requests r SET status = 'EXECUTED', decided_by = v_actor, decided_at = clock_timestamp(),
        decision_reason = btrim(p_reason), result = v_result WHERE r.id = p_request;
    PERFORM admin.audit(v_actor, 'APPROVAL_EXECUTED', 'admin.approval_request', p_request, btrim(p_reason),
        jsonb_build_object('action', v.action, 'requested_by', v.requested_by, 'target_id', v.target_id,
            'result', v_result));
    RETURN jsonb_build_object('status', 'EXECUTED', 'action', v.action) || v_result;
END;
$$;

REVOKE ALL ON FUNCTION admin.decide_approval(uuid, boolean, text, bytea) FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA admin FROM PUBLIC;
