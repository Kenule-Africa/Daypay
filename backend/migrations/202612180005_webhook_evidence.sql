-- DEC-061: encrypted raw provider webhook evidence.
--
-- The webhook listener seals the exact signed body with AES-256-GCM under the
-- active, versioned evidence key, after verifying the provider's signature on
-- that body, and stores it here in the same transaction as the webhook record.
-- PostgreSQL never sees a key or a plaintext body: it keeps the key version,
-- the key's non-secret fingerprint, the sealed bytes (nonce || ciphertext and
-- tag) and two fingerprints: SHA-256 of the signed body (equal to the webhook
-- record's payload hash) and SHA-256 of the sealed bytes, enforced below.
-- Only the administrative process holds the key set that opens evidence, for a
-- permission-checked, step-up confirmed and audited inspection. Retention is a
-- policy the operator sets (nothing expires while it is unset); held evidence
-- is never deleted; deletion removes the sealed bytes and keeps the
-- fingerprints as a tombstone.

CREATE TABLE integrations.webhook_evidence (
    webhook_event_id uuid PRIMARY KEY REFERENCES integrations.webhook_events,
    key_version text NOT NULL CHECK (key_version ~ '^v[1-9][0-9]{0,5}$'),
    key_reference text NOT NULL CHECK (key_reference ~ '^aes256gcm:[0-9a-f]{16}$'),
    sealed bytea CHECK (sealed IS NULL OR octet_length(sealed) BETWEEN 28 AND 65564),
    sealed_sha256 bytea NOT NULL CHECK (octet_length(sealed_sha256) = 32),
    payload_sha256 bytea NOT NULL CHECK (octet_length(payload_sha256) = 32),
    byte_length integer NOT NULL CHECK (byte_length BETWEEN 0 AND 65536),
    stored_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    hold_reason text CHECK (hold_reason IS NULL OR length(hold_reason) BETWEEN 10 AND 500),
    held_by uuid,
    held_at timestamptz,
    deleted_at timestamptz,
    deleted_by uuid,
    deletion_reason text CHECK (deletion_reason IS NULL OR length(deletion_reason) BETWEEN 10 AND 500),
    CHECK (sealed IS NULL OR pg_catalog.sha256(sealed) = sealed_sha256),
    CHECK (sealed IS NULL OR octet_length(sealed) = byte_length + 28),
    CHECK ((sealed IS NULL) = (deleted_at IS NOT NULL)),
    CHECK ((deleted_at IS NULL) = (deletion_reason IS NULL)),
    CHECK ((hold_reason IS NULL) = (held_at IS NULL)),
    CHECK (deleted_at IS NULL OR hold_reason IS NULL)
);
CREATE INDEX webhook_evidence_expiry ON integrations.webhook_evidence(stored_at)
    WHERE sealed IS NOT NULL AND hold_reason IS NULL;

-- Evidence is never rewritten: its identity and fingerprints are fixed, the
-- sealed bytes can only be removed, and a deleted record stays as it is.
CREATE FUNCTION integrations.guard_webhook_evidence() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP <> 'UPDATE' THEN
        RAISE EXCEPTION 'webhook evidence is never removed, only its sealed bytes' USING ERRCODE = 'WE409';
    END IF;
    IF NEW.webhook_event_id IS DISTINCT FROM OLD.webhook_event_id OR NEW.key_version IS DISTINCT FROM OLD.key_version
       OR NEW.key_reference IS DISTINCT FROM OLD.key_reference OR NEW.sealed_sha256 IS DISTINCT FROM OLD.sealed_sha256
       OR NEW.payload_sha256 IS DISTINCT FROM OLD.payload_sha256 OR NEW.byte_length IS DISTINCT FROM OLD.byte_length
       OR NEW.stored_at IS DISTINCT FROM OLD.stored_at
       OR (NEW.sealed IS NOT NULL AND NEW.sealed IS DISTINCT FROM OLD.sealed)
       OR OLD.deleted_at IS NOT NULL THEN
        RAISE EXCEPTION 'webhook evidence is immutable' USING ERRCODE = 'WE409';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_webhook_evidence BEFORE UPDATE OR DELETE ON integrations.webhook_evidence
    FOR EACH ROW EXECUTE FUNCTION integrations.guard_webhook_evidence();
CREATE TRIGGER guard_webhook_evidence_truncate BEFORE TRUNCATE ON integrations.webhook_evidence
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Deliveries refused because evidence could not be sealed or stored. They
-- carry no payload; the provider delivers the webhook again.
CREATE TABLE integrations.webhook_evidence_failures (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_code text NOT NULL CHECK (provider_code ~ '^[A-Z][A-Z0-9_]{1,31}$'),
    reason text NOT NULL CHECK (reason IN ('SEAL_FAILED','STORE_FAILED')),
    occurred_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX webhook_evidence_failures_recent ON integrations.webhook_evidence_failures(occurred_at DESC);

-- The retention policy: one row. NULL keeps evidence until it is deleted by
-- an operator; a value expires unheld evidence that many days after storage.
CREATE TABLE integrations.webhook_evidence_policy (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    retention_days integer CHECK (retention_days BETWEEN 30 AND 3650),
    updated_by uuid,
    updated_at timestamptz
);
INSERT INTO integrations.webhook_evidence_policy(singleton) VALUES (true);

-- Called by the webhook listener with the record it has just written, in the
-- same transaction. STORED; KNOWN for a redelivery whose evidence is kept;
-- MISMATCH when the sealed body is not the body the record was made from
-- (nothing is stored). Raises for an unknown webhook.
CREATE FUNCTION integrations.record_webhook_evidence(p_webhook uuid, p_key_version text, p_key_reference text,
    p_sealed bytea, p_payload_sha256 bytea, p_byte_length integer)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_hash text;
BEGIN
    SELECT w.payload_hash INTO v_hash FROM integrations.webhook_events w WHERE w.id = p_webhook AND w.signature_verified;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown webhook' USING ERRCODE = 'WE404';
    END IF;
    IF p_payload_sha256 IS NULL OR v_hash IS DISTINCT FROM encode(p_payload_sha256, 'hex') THEN
        RETURN 'MISMATCH';
    END IF;
    INSERT INTO integrations.webhook_evidence(webhook_event_id, key_version, key_reference, sealed, sealed_sha256,
        payload_sha256, byte_length)
    VALUES (p_webhook, p_key_version, p_key_reference, p_sealed, sha256(p_sealed), p_payload_sha256, p_byte_length)
    ON CONFLICT (webhook_event_id) DO NOTHING;
    RETURN CASE WHEN FOUND THEN 'STORED' ELSE 'KNOWN' END;
END;
$$;

CREATE FUNCTION integrations.record_webhook_evidence_failure(p_provider text, p_reason text) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO integrations.webhook_evidence_failures(provider_code, reason) VALUES (p_provider, p_reason);
$$;
REVOKE ALL ON FUNCTION integrations.record_webhook_evidence(uuid,text,text,bytea,bytea,integer),
    integrations.record_webhook_evidence_failure(text,text), integrations.guard_webhook_evidence() FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- Administration
-- ---------------------------------------------------------------------------
INSERT INTO audit.admin_permissions(permission_code, description) VALUES
    ('WEBHOOK_EVIDENCE_VIEW', 'Open encrypted raw provider webhook evidence (audited)'),
    ('WEBHOOK_EVIDENCE_MANAGE', 'Hold, release or delete webhook evidence and set its retention (audited)')
ON CONFLICT (permission_code) DO NOTHING;
INSERT INTO audit.role_permissions(role_id, permission_id)
SELECT r.id, p.id
FROM (VALUES
    ('FINANCE_OPERATIONS', 'WEBHOOK_EVIDENCE_VIEW'),
    ('SECURITY_OPERATIONS', 'WEBHOOK_EVIDENCE_VIEW'),
    ('SECURITY_OPERATIONS', 'WEBHOOK_EVIDENCE_MANAGE')
) AS m(role_code, permission_code)
JOIN audit.admin_roles r ON r.role_code = m.role_code
JOIN audit.admin_permissions p ON p.permission_code = m.permission_code
ON CONFLICT DO NOTHING;

-- State only: what is kept, under which key version, holds and deletion.
CREATE FUNCTION admin.webhook_evidence_status(p_webhook uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('PROVIDER_OPERATIONS_VIEW');
    v_result jsonb;
BEGIN
    SELECT jsonb_build_object('webhook_id', w.id, 'provider', p.provider_code, 'event_type', w.event_type,
        'received_at', w.received_at,
        'evidence', CASE WHEN e.webhook_event_id IS NULL THEN 'NONE'
                         WHEN e.deleted_at IS NOT NULL THEN 'DELETED'
                         WHEN e.hold_reason IS NOT NULL THEN 'HELD' ELSE 'STORED' END,
        'key_version', e.key_version, 'byte_length', e.byte_length, 'stored_at', e.stored_at,
        'payload_sha256', encode(e.payload_sha256, 'hex'),
        'hold_reason', e.hold_reason, 'held_at', e.held_at, 'deleted_at', e.deleted_at,
        'expires_at', CASE WHEN e.sealed IS NOT NULL AND e.hold_reason IS NULL AND pol.retention_days IS NOT NULL
                           THEN e.stored_at + make_interval(days => pol.retention_days) END,
        'retention_days', pol.retention_days,
        'can_open', admin.holds(v_actor, 'WEBHOOK_EVIDENCE_VIEW'),
        'can_manage', admin.holds(v_actor, 'WEBHOOK_EVIDENCE_MANAGE'))
    INTO v_result
    FROM integrations.webhook_events w
    JOIN integrations.providers p ON p.id = w.provider_id
    CROSS JOIN integrations.webhook_evidence_policy pol
    LEFT JOIN integrations.webhook_evidence e ON e.webhook_event_id = w.id
    WHERE w.id = p_webhook;
    PERFORM admin.require(v_result IS NOT NULL, 'AD404', 'unknown webhook');
    RETURN v_result;
END;
$$;

-- The sealed record for the administrative process to open with its key set.
-- Every request is audited before anything is returned.
CREATE FUNCTION admin.open_webhook_evidence(p_webhook uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('WEBHOOK_EVIDENCE_VIEW');
    v_result jsonb;
    v_deleted boolean;
BEGIN
    SELECT jsonb_build_object('webhook_id', w.id, 'provider', p.provider_code, 'event_type', w.event_type,
        'received_at', w.received_at, 'key_version', e.key_version, 'key_reference', e.key_reference,
        'sealed', encode(e.sealed, 'hex'), 'payload_sha256', encode(e.payload_sha256, 'hex'),
        'byte_length', e.byte_length), e.deleted_at IS NOT NULL
    INTO v_result, v_deleted
    FROM integrations.webhook_evidence e
    JOIN integrations.webhook_events w ON w.id = e.webhook_event_id
    JOIN integrations.providers p ON p.id = w.provider_id
    WHERE e.webhook_event_id = p_webhook;
    PERFORM admin.require(v_result IS NOT NULL, 'AD404', 'no evidence is kept for this webhook');
    PERFORM admin.require(NOT v_deleted, 'AD410', 'this evidence was deleted');
    PERFORM admin.audit(v_actor, 'WEBHOOK_EVIDENCE_OPENED', 'integrations.webhook_event', p_webhook, NULL,
        jsonb_build_object('key_version', v_result->>'key_version'));
    RETURN v_result;
END;
$$;

CREATE FUNCTION admin.hold_webhook_evidence(p_webhook uuid, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('WEBHOOK_EVIDENCE_MANAGE');
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    UPDATE integrations.webhook_evidence e SET hold_reason = btrim(p_reason), held_by = v_actor,
        held_at = clock_timestamp()
    WHERE e.webhook_event_id = p_webhook AND e.deleted_at IS NULL AND e.hold_reason IS NULL;
    PERFORM admin.require(FOUND, 'AD409', 'no unheld evidence is kept for this webhook');
    PERFORM admin.audit(v_actor, 'WEBHOOK_EVIDENCE_HELD', 'integrations.webhook_event', p_webhook, btrim(p_reason),
        '{}'::jsonb);
    RETURN jsonb_build_object('evidence', 'HELD');
END;
$$;

CREATE FUNCTION admin.release_webhook_evidence(p_webhook uuid, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('WEBHOOK_EVIDENCE_MANAGE');
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    UPDATE integrations.webhook_evidence e SET hold_reason = NULL, held_by = NULL, held_at = NULL
    WHERE e.webhook_event_id = p_webhook AND e.hold_reason IS NOT NULL;
    PERFORM admin.require(FOUND, 'AD409', 'this evidence is not held');
    PERFORM admin.audit(v_actor, 'WEBHOOK_EVIDENCE_RELEASED', 'integrations.webhook_event', p_webhook, btrim(p_reason),
        '{}'::jsonb);
    RETURN jsonb_build_object('evidence', 'STORED');
END;
$$;

-- Controlled deletion: never while held; the fingerprints stay.
CREATE FUNCTION admin.delete_webhook_evidence(p_webhook uuid, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('WEBHOOK_EVIDENCE_MANAGE');
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    PERFORM admin.require(NOT EXISTS (SELECT 1 FROM integrations.webhook_evidence e
                                      WHERE e.webhook_event_id = p_webhook AND e.hold_reason IS NOT NULL),
        'AD409', 'held evidence cannot be deleted; release the hold first');
    UPDATE integrations.webhook_evidence e SET sealed = NULL, deleted_at = clock_timestamp(), deleted_by = v_actor,
        deletion_reason = btrim(p_reason)
    WHERE e.webhook_event_id = p_webhook AND e.deleted_at IS NULL;
    PERFORM admin.require(FOUND, 'AD404', 'no evidence is kept for this webhook');
    PERFORM admin.audit(v_actor, 'WEBHOOK_EVIDENCE_DELETED', 'integrations.webhook_event', p_webhook, btrim(p_reason),
        '{}'::jsonb);
    RETURN jsonb_build_object('evidence', 'DELETED');
END;
$$;

CREATE FUNCTION admin.set_webhook_evidence_retention(p_days integer, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('WEBHOOK_EVIDENCE_MANAGE');
    v_before integer;
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    PERFORM admin.require(p_days IS NULL OR p_days BETWEEN 30 AND 3650, 'AD422',
        'retention is 30 to 3650 days, or empty to keep evidence until it is deleted');
    SELECT pol.retention_days INTO v_before FROM integrations.webhook_evidence_policy pol FOR UPDATE;
    UPDATE integrations.webhook_evidence_policy SET retention_days = p_days, updated_by = v_actor,
        updated_at = clock_timestamp();
    PERFORM admin.audit(v_actor, 'WEBHOOK_EVIDENCE_RETENTION_SET', 'integrations.webhook_evidence_policy', NULL,
        btrim(p_reason), jsonb_build_object('before', v_before, 'after', p_days));
    RETURN jsonb_build_object('retention_days', p_days);
END;
$$;

-- Run by the administrative process on its alert cycle: expires unheld
-- evidence older than the retention policy. Nothing expires while the policy
-- is unset. Returns how many records expired.
CREATE FUNCTION admin.expire_webhook_evidence(p_limit integer) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_days integer;
    v_count integer;
BEGIN
    PERFORM admin.require(p_limit BETWEEN 1 AND 1000, 'AD422', 'invalid batch');
    SELECT pol.retention_days INTO v_days FROM integrations.webhook_evidence_policy pol;
    IF v_days IS NULL THEN
        RETURN 0;
    END IF;
    WITH due AS (
        SELECT e.webhook_event_id FROM integrations.webhook_evidence e
        WHERE e.sealed IS NOT NULL AND e.hold_reason IS NULL
          AND e.stored_at < clock_timestamp() - make_interval(days => v_days)
        ORDER BY e.stored_at LIMIT p_limit FOR UPDATE SKIP LOCKED)
    UPDATE integrations.webhook_evidence e SET sealed = NULL, deleted_at = clock_timestamp(),
        deletion_reason = 'Retention period of ' || v_days || ' days ended'
    FROM due WHERE e.webhook_event_id = due.webhook_event_id;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count > 0 THEN
        INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
        VALUES ('SYSTEM', NULL, 'WEBHOOK_EVIDENCE_EXPIRED', 'integrations.webhook_evidence_policy', NULL,
            'Retention period ended', jsonb_build_object('count', v_count, 'retention_days', v_days,
                'database_login', session_user::text));
    END IF;
    RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION admin.webhook_evidence_status(uuid), admin.open_webhook_evidence(uuid),
    admin.hold_webhook_evidence(uuid,text), admin.release_webhook_evidence(uuid,text),
    admin.delete_webhook_evidence(uuid,text), admin.set_webhook_evidence_retention(integer,text),
    admin.expire_webhook_evidence(integer) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- Operational alerts (DEC-061): the DEC-060 sources plus deposit recovery and
-- webhook evidence.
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
    -- Verified webhooks recorded without encrypted evidence: the key is not
    -- installed on the webhook listener, or storage is failing.
    SELECT 'WEBHOOK_EVIDENCE_MISSING:ALL', 'WEBHOOK_EVIDENCE_MISSING', 'OPERATIONS', 'ACTION',
        'PROVIDER_OPERATIONS_VIEW', true, NULL,
        'Webhook evidence is not being kept',
        count(*) || ' verified provider webhook(s) in the last 24 hours were recorded without encrypted evidence.',
        'Check that the webhook evidence key is installed on the webhook listener.', 'Open providers', NULL,
        '/admin/providers'
    FROM integrations.webhook_events w
    WHERE w.received_at > clock_timestamp() - interval '24 hours' AND w.signature_verified
      AND NOT EXISTS (SELECT 1 FROM integrations.webhook_evidence e WHERE e.webhook_event_id = w.id)
    HAVING count(*) > 0
    UNION ALL
    -- Deliveries refused because their evidence could not be sealed or stored
    -- (the provider delivers them again).
    SELECT 'WEBHOOK_EVIDENCE_FAILED:ALL', 'WEBHOOK_EVIDENCE_FAILED', 'OPERATIONS', 'CRITICAL',
        'PROVIDER_OPERATIONS_VIEW', true, NULL,
        'Webhook evidence could not be stored',
        count(*) || ' provider webhook delivery(ies) in the last hour were refused because their evidence could not be '
            || 'encrypted or stored.',
        'Check the webhook listener logs and database health. Providers deliver refused webhooks again.',
        'Open providers', NULL, '/admin/providers'
    FROM integrations.webhook_evidence_failures f
    WHERE f.occurred_at > clock_timestamp() - interval '1 hour'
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
