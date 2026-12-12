-- Forward controls for hosted registration, specialist customer data,
-- suspension of both networks on a quote, risk cases, access reviews and
-- database-administrator recovery. Previously applied migrations are unchanged.

CREATE TABLE customers.registration_activation (
    id boolean PRIMARY KEY DEFAULT true CHECK (id),
    scope text NOT NULL CHECK (scope IN ('sandbox','published'))
);
INSERT INTO customers.registration_activation(scope) VALUES ('sandbox');
REVOKE ALL ON customers.registration_activation FROM PUBLIC;

CREATE OR REPLACE FUNCTION identity.register_customer(
    p_email text, p_phone text, p_username text, p_password_hash text,
    p_first_name text, p_last_name text, p_country_code text,
    p_terms_version text, p_privacy_version text, p_accept_terms boolean, p_ack_privacy boolean
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    new_user uuid;
    request_id uuid := gen_random_uuid();
    selected customers.registration_legal_releases%ROWTYPE;
BEGIN
    SELECT r.* INTO selected
    FROM customers.registration_activation a
    JOIN customers.current_registration_release c ON c.scope = a.scope
    JOIN customers.registration_legal_releases r ON r.id = c.release_id AND r.scope = a.scope
    FOR SHARE OF c;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='DP503', MESSAGE='Registration unavailable'; END IF;
    IF p_phone IS NULL OR p_accept_terms IS NOT TRUE OR p_ack_privacy IS NOT TRUE
       OR selected.terms_version IS DISTINCT FROM p_terms_version
       OR selected.privacy_version IS DISTINCT FROM p_privacy_version THEN
        RAISE EXCEPTION USING ERRCODE='DP422', MESSAGE='Invalid registration request';
    END IF;
    IF EXISTS (SELECT FROM identity.users WHERE phone_e164 = p_phone AND phone_verified_at IS NOT NULL) THEN
        RETURN;
    END IF;
    INSERT INTO identity.users (email, phone_e164, status)
        VALUES (lower(btrim(p_email)), p_phone, 'CONTACT_UNVERIFIED')
        ON CONFLICT (email) DO NOTHING RETURNING id INTO new_user;
    IF new_user IS NULL THEN RETURN; END IF;
    BEGIN
        INSERT INTO customers.usernames (user_id, username) VALUES (new_user, p_username);
    EXCEPTION WHEN unique_violation OR foreign_key_violation THEN
        RAISE EXCEPTION USING ERRCODE = 'DP001', MESSAGE = 'registration conflict';
    END;
    INSERT INTO customers.profiles (user_id, first_name, last_name, country_code)
        VALUES (new_user, p_first_name, p_last_name, p_country_code);
    INSERT INTO identity.password_credentials (user_id, password_hash) VALUES (new_user, p_password_hash);
    INSERT INTO customers.registration_consents (user_id, terms_version, privacy_version, accepted_at)
        VALUES (new_user, p_terms_version, p_privacy_version, statement_timestamp());
    INSERT INTO customers.registration_consent_evidence
        (user_id,terms_version,privacy_version,release_id,terms_accepted,privacy_acknowledged,request_id,channel)
        VALUES (new_user,p_terms_version,p_privacy_version,selected.id,p_accept_terms,p_ack_privacy,request_id,'REGISTRATION_API');
    INSERT INTO audit.audit_events (actor_type, actor_id, action, resource_type, resource_id, correlation_id)
        VALUES ('CUSTOMER', new_user, 'CUSTOMER_REGISTERED', 'CUSTOMER', new_user, request_id);
    INSERT INTO integrations.outbox_events (aggregate_type, aggregate_id, event_type, payload)
        VALUES ('CUSTOMER', new_user, 'EMAIL_VERIFICATION_REQUESTED', '{}');
    RETURN;
EXCEPTION WHEN SQLSTATE 'DP001' THEN
    RETURN;
END;
$$;

-- Specialist fields are empty unless the caller holds the matching permission.
-- CUSTOMER_VIEW remains the masked summary. Unmasked contact stays on reveal.
CREATE OR REPLACE FUNCTION admin.customer_detail(p_customer uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('CUSTOMER_VIEW');
    v jsonb;
BEGIN
    PERFORM admin.require(admin.is_customer(p_customer), 'AD404', 'unknown customer');
    SELECT admin.customer_summary(u.id, false) || jsonb_build_object(
        'email_verified', u.email_verified_at IS NOT NULL,
        'phone', CASE WHEN admin.holds(v_actor, 'CUSTOMER_PII_VIEW') THEN admin.mask_tail(u.phone_e164, 3) END,
        'phone_verified', u.phone_verified_at IS NOT NULL,
        'country', p.country_code, 'updated_at', u.updated_at, 'closed_at', u.closed_at,
        'active_sessions', (SELECT count(*) FROM identity.sessions s WHERE s.user_id = u.id AND s.revoked_at IS NULL),
        'balances', CASE WHEN admin.holds(v_actor, 'LEDGER_VIEW') THEN coalesce((SELECT jsonb_agg(jsonb_build_object(
            'asset', admin.asset_json(x.asset_id), 'available_minor', admin.minor_text(x.available),
            'reserved_minor', admin.minor_text(x.reserved), 'account_status', x.status) ORDER BY x.asset_id)
            FROM (SELECT a.asset_id, max(a.status) AS status,
                         sum(b.balance_minor) FILTER (WHERE a.customer_role = 'AVAILABLE') AS available,
                         sum(b.balance_minor) FILTER (WHERE a.customer_role = 'RESERVED') AS reserved
                  FROM ledger.accounts a JOIN ledger.balances b ON b.account_id = a.id
                  WHERE a.owner_type = 'CUSTOMER' AND a.owner_id = u.id GROUP BY a.asset_id) x), '[]')
            ELSE '[]'::jsonb END,
        'wallets', CASE WHEN admin.holds(v_actor, 'TREASURY_VIEW') THEN coalesce((SELECT jsonb_agg(jsonb_build_object(
            'asset', w.asset_symbol, 'status', w.status,
            'addresses', coalesce((SELECT jsonb_agg(jsonb_build_object('network', n.code, 'address', wa.address, 'status', wa.status)
                ORDER BY n.code) FROM wallets.wallet_addresses wa JOIN wallets.networks n ON n.id = wa.network_id
                WHERE wa.wallet_profile_id = w.id AND wa.status IN ('ACTIVE','SUSPENDED')), '[]'))
            ORDER BY w.asset_symbol) FROM wallets.wallet_profiles w WHERE w.user_id = u.id), '[]') ELSE '[]'::jsonb END,
        'identity_verifications', CASE WHEN admin.holds(v_actor, 'COMPLIANCE_VIEW') OR admin.holds(v_actor, 'KYC_REVIEW_VIEW')
            THEN coalesce((SELECT jsonb_agg(jsonb_build_object('id', i.id, 'status', i.status, 'review_reason', i.review_reason,
                'provider_status', i.provider_status, 'id_document', i.id_document, 'liveness', i.liveness,
                'face_match', i.face_match, 'evidence_correlated', i.evidence_correlated,
                'proposed_decision', i.proposed_decision, 'created_at', i.created_at, 'decided_at', i.decided_at)
                ORDER BY i.created_at DESC) FROM compliance.identity_verifications i WHERE i.user_id = u.id), '[]')
            ELSE '[]'::jsonb END,
        'restrictions', CASE WHEN admin.holds(v_actor, 'COMPLIANCE_VIEW') THEN coalesce((SELECT jsonb_agg(jsonb_build_object(
            'id', r.id, 'type', r.restriction_type, 'reason_code', r.reason_code, 'note', r.note, 'active', r.active,
            'created_at', r.created_at, 'created_by', admin.operator_name(r.created_by), 'lifted_at', r.lifted_at,
            'lifted_by', admin.operator_name(r.lifted_by),
            'restore_request', (SELECT q.id FROM admin.approval_requests q WHERE q.action = 'CUSTOMER_RESTORE'
                AND q.target_id = u.id AND q.status = 'PENDING' AND q.payload->>'restriction_id' = r.id::text LIMIT 1))
            ORDER BY r.active DESC, r.created_at DESC) FROM compliance.account_restrictions r WHERE r.user_id = u.id), '[]')
            ELSE '[]'::jsonb END,
        'beneficiaries', CASE WHEN admin.holds(v_actor, 'CUSTOMER_PII_VIEW') THEN coalesce((SELECT jsonb_agg(jsonb_build_object(
            'id', b.id, 'bank_name', b.bank_name, 'account_number', admin.mask_tail(b.account_number, 4),
            'relationship', b.relationship, 'removed', b.removed_at IS NOT NULL) ORDER BY b.created_at DESC)
            FROM payments.bank_beneficiaries b WHERE b.user_id = u.id), '[]') ELSE '[]'::jsonb END,
        'recent_transactions', CASE WHEN admin.holds(v_actor, 'TRANSACTION_VIEW') THEN coalesce((SELECT jsonb_agg(
            jsonb_build_object('id', t.id, 'reference', t.public_reference, 'type', t.transaction_type, 'status', t.status,
            'asset', admin.asset_json(coalesce(t.source_asset_id, t.destination_asset_id)),
            'amount_minor', admin.minor_text(coalesce(t.source_amount_minor, t.destination_amount_minor)),
            'created_at', t.created_at) ORDER BY t.created_at DESC)
            FROM (SELECT * FROM payments.transactions t WHERE t.user_id = u.id ORDER BY t.created_at DESC, t.id DESC LIMIT 20) t), '[]')
            ELSE '[]'::jsonb END,
        'support_cases', CASE WHEN admin.holds(v_actor, 'SUPPORT_CASE_VIEW') THEN coalesce((SELECT jsonb_agg(
            jsonb_build_object('id', c.id, 'reference', c.reference, 'category', c.category, 'status', c.status,
                'priority', c.priority, 'created_at', c.created_at) ORDER BY c.created_at DESC)
            FROM (SELECT * FROM support.cases c WHERE c.user_id = u.id ORDER BY c.created_at DESC LIMIT 20) c), '[]')
            ELSE '[]'::jsonb END,
        'notes', CASE WHEN admin.holds(v_actor, 'CUSTOMER_NOTE') THEN coalesce((SELECT jsonb_agg(jsonb_build_object(
            'id', n.id, 'category', n.category, 'body', n.body, 'author', admin.operator_name(n.author_id),
            'created_at', n.created_at) ORDER BY n.created_at DESC)
            FROM (SELECT * FROM admin.customer_notes n WHERE n.customer_id = u.id ORDER BY n.created_at DESC LIMIT 50) n), '[]')
            ELSE '[]'::jsonb END,
        'permissions', jsonb_build_object(
            'reveal', admin.holds(v_actor, 'CUSTOMER_PII_VIEW'),
            'restrict', admin.holds(v_actor, 'CUSTOMER_RESTRICT'),
            'end_sessions', admin.holds(v_actor, 'CUSTOMER_SESSION_REVOKE'),
            'note', admin.holds(v_actor, 'CUSTOMER_NOTE'),
            'balances', admin.holds(v_actor, 'LEDGER_VIEW'),
            'wallets', admin.holds(v_actor, 'TREASURY_VIEW'),
            'compliance', admin.holds(v_actor, 'COMPLIANCE_VIEW') OR admin.holds(v_actor, 'KYC_REVIEW_VIEW'),
            'transactions', admin.holds(v_actor, 'TRANSACTION_VIEW')))
    INTO v
    FROM identity.users u LEFT JOIN customers.profiles p ON p.user_id = u.id WHERE u.id = p_customer;
    RETURN v;
END;
$$;

-- A quote or order is refused when either of its networks is suspended for
-- that operation. Inserts only: in-flight settlement is not rewritten.
CREATE OR REPLACE FUNCTION admin.refuse_suspended_initiation() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_scope text;
    v_network uuid;
    v_provider uuid;
    v_code text;
    v_source uuid;
    v_destination uuid;
BEGIN
    IF TG_TABLE_NAME = 'withdrawals' THEN
        IF NEW.payment_order_id IS NOT NULL THEN
            RETURN NEW;
        END IF;
        v_scope := CASE WHEN NEW.recipient_user_id IS NULL THEN 'EXTERNAL_WITHDRAWAL' ELSE 'INTERNAL_TRANSFER' END;
        v_network := NEW.network_id;
        v_provider := NEW.provider_id;
        v_code := 'WD006';
    ELSIF TG_TABLE_NAME = 'withdrawal_quotes' THEN
        v_scope := CASE WHEN NEW.recipient_user_id IS NULL THEN 'EXTERNAL_WITHDRAWAL' ELSE 'INTERNAL_TRANSFER' END;
        v_network := NEW.network_id;
        v_code := 'WD006';
    ELSIF TG_TABLE_NAME = 'payment_quotes' THEN
        v_scope := NEW.operation_type;
        v_provider := NEW.provider_id;
        v_code := 'PY005';
        SELECT an.network_id INTO v_source FROM wallets.asset_networks an WHERE an.id = NEW.source_asset_network_id;
        SELECT an.network_id INTO v_destination FROM wallets.asset_networks an WHERE an.id = NEW.destination_asset_network_id;
    ELSE
        v_scope := NEW.operation_type;
        v_provider := NEW.provider_id;
        v_code := 'PY005';
        SELECT q.operation_type, src.network_id, dst.network_id
        INTO v_scope, v_source, v_destination
        FROM payments.payment_quotes q
        LEFT JOIN wallets.asset_networks src ON src.id = q.source_asset_network_id
        LEFT JOIN wallets.asset_networks dst ON dst.id = q.destination_asset_network_id
        WHERE q.id = NEW.quote_id;
    END IF;
    PERFORM pg_advisory_xact_lock_shared(admin.suspension_lock_key());
    IF admin.suspended(v_scope, v_network, v_provider)
       OR admin.suspended(v_scope, v_source, v_provider)
       OR admin.suspended(v_scope, v_destination, v_provider) THEN
        RAISE EXCEPTION 'this service is temporarily suspended' USING ERRCODE = v_code;
    END IF;
    RETURN NEW;
END;
$$;

INSERT INTO audit.admin_permissions(permission_code, description) VALUES
    ('RISK_CASE_VIEW', 'View internal risk cases and their notes'),
    ('RISK_CASE_MANAGE', 'Open, assign and resolve internal risk cases')
ON CONFLICT (permission_code) DO NOTHING;

INSERT INTO audit.role_permissions(role_id, permission_id)
SELECT r.id, p.id
FROM (VALUES
    ('COMPLIANCE_OPERATIONS', ARRAY['RISK_CASE_VIEW','RISK_CASE_MANAGE']),
    ('FINANCE_OPERATIONS', ARRAY['RISK_CASE_VIEW']),
    ('READ_ONLY_AUDITOR', ARRAY['RISK_CASE_VIEW'])
) AS m(role_code, permissions)
JOIN audit.admin_roles r ON r.role_code = m.role_code
CROSS JOIN LATERAL unnest(m.permissions) AS code(permission_code)
JOIN audit.admin_permissions p ON p.permission_code = code.permission_code
ON CONFLICT DO NOTHING;

CREATE TABLE admin.risk_cases (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    customer_id uuid REFERENCES identity.users,
    transaction_id uuid REFERENCES payments.transactions,
    category text NOT NULL CHECK (category ~ '^[A-Z][A-Z0-9_]{2,40}$'),
    severity text NOT NULL CHECK (severity IN ('LOW','MEDIUM','HIGH','CRITICAL')),
    status text NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','INVESTIGATING','ESCALATED','RESOLVED')),
    summary text NOT NULL CHECK (length(btrim(summary)) BETWEEN 10 AND 2000 AND summary !~ '[[:cntrl:]]'),
    assigned_to uuid REFERENCES admin.administrators,
    created_by uuid NOT NULL REFERENCES identity.users,
    resolution text CHECK (resolution IS NULL OR (length(btrim(resolution)) BETWEEN 10 AND 2000 AND resolution !~ '[[:cntrl:]]')),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (customer_id IS NOT NULL OR transaction_id IS NOT NULL),
    CHECK ((status = 'RESOLVED') = (resolution IS NOT NULL))
);
CREATE TABLE admin.risk_case_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    case_id uuid NOT NULL REFERENCES admin.risk_cases,
    actor_id uuid NOT NULL REFERENCES identity.users,
    kind text NOT NULL CHECK (kind IN ('OPENED','NOTE','ASSIGNED','STATUS')),
    body text NOT NULL CHECK (length(btrim(body)) BETWEEN 1 AND 2000 AND body !~ '[[:cntrl:]]'),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER no_risk_event_delete BEFORE DELETE OR TRUNCATE ON admin.risk_case_events
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

CREATE FUNCTION admin.open_risk_case(p_customer uuid, p_transaction uuid, p_category text, p_severity text, p_summary text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_actor uuid := admin.actor('RISK_CASE_MANAGE'); v_id uuid;
BEGIN
    PERFORM admin.require(p_customer IS NOT NULL OR p_transaction IS NOT NULL, 'AD422', 'a customer or a transaction is required');
    INSERT INTO admin.risk_cases(customer_id, transaction_id, category, severity, summary, created_by)
    VALUES (p_customer, p_transaction, p_category, p_severity, btrim(p_summary), v_actor) RETURNING id INTO v_id;
    INSERT INTO admin.risk_case_events(case_id, actor_id, kind, body) VALUES (v_id, v_actor, 'OPENED', btrim(p_summary));
    PERFORM admin.audit(v_actor, 'RISK_CASE_OPENED', 'admin.risk_case', v_id, p_category, '{}');
    RETURN v_id;
END $$;

CREATE FUNCTION admin.transition_risk_case(p_case uuid, p_status text, p_note text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_actor uuid := admin.actor('RISK_CASE_MANAGE'); v_current text;
BEGIN
    SELECT status INTO v_current FROM admin.risk_cases WHERE id = p_case FOR UPDATE;
    PERFORM admin.require(v_current IS NOT NULL, 'AD404', 'unknown risk case');
    PERFORM admin.require(v_current <> 'RESOLVED', 'AD409', 'a resolved risk case stays resolved');
    PERFORM admin.require(p_status IN ('INVESTIGATING','ESCALATED','RESOLVED'), 'AD422', 'invalid risk-case status');
    UPDATE admin.risk_cases SET status = p_status,
        resolution = CASE WHEN p_status = 'RESOLVED' THEN btrim(p_note) END,
        updated_at = clock_timestamp() WHERE id = p_case;
    INSERT INTO admin.risk_case_events(case_id, actor_id, kind, body) VALUES (p_case, v_actor, 'STATUS', btrim(p_note));
    PERFORM admin.audit(v_actor, 'RISK_CASE_UPDATED', 'admin.risk_case', p_case, p_status, '{}');
    RETURN jsonb_build_object('status', p_status);
END $$;

CREATE TABLE admin.access_review_policy (
    id boolean PRIMARY KEY DEFAULT true CHECK (id),
    interval_days integer NOT NULL DEFAULT 90 CHECK (interval_days BETWEEN 30 AND 365)
);
INSERT INTO admin.access_review_policy(interval_days) VALUES (90);

CREATE TABLE admin.access_reviews (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    subject_id uuid NOT NULL REFERENCES admin.administrators,
    due_at timestamptz NOT NULL,
    reviewer_id uuid REFERENCES admin.administrators,
    decision text CHECK (decision IN ('RETAIN','MODIFY','REVOKE')),
    note text CHECK (note IS NULL OR (length(btrim(note)) BETWEEN 10 AND 1000 AND note !~ '[[:cntrl:]]')),
    decided_at timestamptz,
    CHECK ((decided_at IS NULL) = (decision IS NULL)),
    CHECK (reviewer_id IS NULL OR reviewer_id <> subject_id)
);
CREATE UNIQUE INDEX one_open_access_review ON admin.access_reviews(subject_id) WHERE decided_at IS NULL;

CREATE FUNCTION admin.prepare_access_reviews() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_actor uuid := admin.actor('ADMIN_DIRECTORY_VIEW'); v_days integer; v_count integer;
BEGIN
    SELECT interval_days INTO v_days FROM admin.access_review_policy;
    INSERT INTO admin.access_reviews(subject_id, due_at)
    SELECT a.user_id, clock_timestamp()
    FROM admin.administrators a
    WHERE a.status = 'ACTIVE'
      AND NOT EXISTS (SELECT 1 FROM admin.access_reviews r WHERE r.subject_id = a.user_id AND r.decided_at IS NULL)
      AND NOT EXISTS (SELECT 1 FROM admin.access_reviews r WHERE r.subject_id = a.user_id
                      AND r.decided_at > clock_timestamp() - make_interval(days => v_days));
    GET DIAGNOSTICS v_count = ROW_COUNT;
    PERFORM admin.audit(v_actor, 'ACCESS_REVIEWS_PREPARED', 'admin.access_review', NULL, v_count::text, '{}');
    RETURN v_count;
END $$;

CREATE FUNCTION admin.decide_access_review(p_review uuid, p_decision text, p_note text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_actor uuid := admin.actor('ADMIN_DIRECTORY_VIEW'); v_subject uuid;
BEGIN
    PERFORM admin.require(admin.holds(v_actor, 'ADMIN_STATUS_CONTROL') OR admin.holds(v_actor, 'ADMIN_ROLE_MANAGE'),
        'AD403', 'access reviews require status or role authority');
    SELECT subject_id INTO v_subject FROM admin.access_reviews WHERE id = p_review AND decided_at IS NULL FOR UPDATE;
    PERFORM admin.require(v_subject IS NOT NULL, 'AD404', 'unknown open access review');
    PERFORM admin.require(v_actor <> v_subject, 'AD403', 'an administrator cannot review their own access');
    PERFORM admin.require(p_decision IN ('RETAIN','MODIFY','REVOKE'), 'AD422', 'invalid access-review decision');
    UPDATE admin.access_reviews SET reviewer_id = v_actor, decision = p_decision, note = btrim(p_note),
        decided_at = clock_timestamp() WHERE id = p_review;
    PERFORM admin.audit(v_actor, 'ACCESS_REVIEW_DECIDED', 'admin.access_review', p_review, p_decision, '{}');
    RETURN jsonb_build_object('decision', p_decision);
END $$;

-- DBA-only. The service login is not a superuser, so it cannot call this.
CREATE TABLE admin.emergency_recoveries (
    approval_reference text PRIMARY KEY CHECK (approval_reference ~ '^[[:graph:]]{8,128}$'),
    administrator_id uuid NOT NULL REFERENCES admin.administrators,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER no_emergency_recovery_delete BEFORE DELETE OR TRUNCATE ON admin.emergency_recoveries
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

CREATE FUNCTION admin.emergency_replace_access(p_email text, p_approval text, p_token_sha256 bytea) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_user uuid; v_email text := lower(btrim(p_email));
BEGIN
    PERFORM admin.require(EXISTS (SELECT 1 FROM pg_roles WHERE rolname = session_user AND rolsuper),
        'AD403', 'recovery is a database-administrator action');
    PERFORM admin.require(length(p_token_sha256) = 32, 'AD422', 'invalid invitation digest');
    SELECT a.user_id INTO v_user FROM admin.administrators a
    JOIN identity.users u ON u.id = a.user_id WHERE u.email = v_email FOR UPDATE OF a;
    PERFORM admin.require(v_user IS NOT NULL, 'AD404', 'unknown administrator');
    INSERT INTO admin.emergency_recoveries(approval_reference, administrator_id) VALUES (p_approval, v_user);
    UPDATE identity.sessions SET revoked_at = clock_timestamp() WHERE user_id = v_user AND revoked_at IS NULL;
    UPDATE admin.invitations SET revoked_at = clock_timestamp()
        WHERE user_id = v_user AND consumed_at IS NULL AND revoked_at IS NULL;
    UPDATE admin.mfa_factors SET status = 'REVOKED', revoked_at = clock_timestamp()
        WHERE user_id = v_user AND status <> 'REVOKED';
    DELETE FROM admin.credentials WHERE user_id = v_user;
    UPDATE admin.administrators SET status = 'INVITED', status_reason = 'EMERGENCY_RECOVERY',
        status_changed_at = clock_timestamp() WHERE user_id = v_user;
    INSERT INTO admin.invitations(user_id, purpose, token_sha256, expires_at)
    VALUES (v_user, 'RESET', p_token_sha256, clock_timestamp() + make_interval(secs => admin.policy('invitation_seconds')));
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason)
    VALUES ('SYSTEM', NULL, 'ADMIN_EMERGENCY_RECOVERY', 'admin.administrator', v_user, p_approval);
    RETURN v_user;
END $$;
REVOKE ALL ON FUNCTION admin.emergency_replace_access(text, text, bytea) FROM PUBLIC;

CREATE TABLE admin.risk_case_evidence (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    case_id uuid NOT NULL REFERENCES admin.risk_cases,
    source text NOT NULL CHECK (source IN ('PROVIDER','OPERATOR')),
    reference text NOT NULL CHECK (length(btrim(reference)) BETWEEN 2 AND 200 AND reference !~ '[[:cntrl:]]'),
    note text NOT NULL CHECK (length(btrim(note)) BETWEEN 10 AND 2000 AND note !~ '[[:cntrl:]]'),
    recorded_by uuid NOT NULL REFERENCES identity.users,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER no_risk_evidence_delete BEFORE DELETE OR TRUNCATE ON admin.risk_case_evidence
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

CREATE FUNCTION admin.risk_case_queue(p_status text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_actor uuid := admin.actor('RISK_CASE_VIEW');
BEGIN
    RETURN jsonb_build_object('can_manage', admin.holds(v_actor, 'RISK_CASE_MANAGE'),
        'cases', coalesce((SELECT jsonb_agg(jsonb_build_object(
            'id', c.id, 'customer_id', c.customer_id, 'transaction_id', c.transaction_id,
            'category', c.category, 'severity', c.severity, 'status', c.status,
            'summary', c.summary, 'assigned_to', c.assigned_to, 'created_at', c.created_at)
            ORDER BY c.created_at DESC)
            FROM admin.risk_cases c
            WHERE p_status IS NULL OR c.status = p_status), '[]'));
END $$;

CREATE FUNCTION admin.risk_case_detail(p_case uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_actor uuid := admin.actor('RISK_CASE_VIEW'); v jsonb;
BEGIN
    SELECT jsonb_build_object(
        'id', c.id, 'customer_id', c.customer_id, 'transaction_id', c.transaction_id,
        'category', c.category, 'severity', c.severity, 'status', c.status,
        'summary', c.summary, 'resolution', c.resolution, 'assigned_to', c.assigned_to,
        'created_by', c.created_by, 'created_at', c.created_at, 'updated_at', c.updated_at,
        'can_manage', admin.holds(v_actor, 'RISK_CASE_MANAGE'),
        'events', coalesce((SELECT jsonb_agg(jsonb_build_object(
            'kind', e.kind, 'body', e.body, 'actor_id', e.actor_id, 'created_at', e.created_at)
            ORDER BY e.created_at) FROM admin.risk_case_events e WHERE e.case_id = c.id), '[]'),
        'evidence', coalesce((SELECT jsonb_agg(jsonb_build_object(
            'source', v.source, 'reference', v.reference, 'note', v.note,
            'recorded_by', v.recorded_by, 'created_at', v.created_at) ORDER BY v.created_at)
            FROM admin.risk_case_evidence v WHERE v.case_id = c.id), '[]'))
    INTO v FROM admin.risk_cases c WHERE c.id = p_case;
    PERFORM admin.require(v IS NOT NULL, 'AD404', 'unknown risk case');
    RETURN v;
END $$;

CREATE FUNCTION admin.assign_risk_case(p_case uuid, p_assignee uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_actor uuid := admin.actor('RISK_CASE_MANAGE');
BEGIN
    PERFORM admin.require(EXISTS (SELECT 1 FROM admin.risk_cases c WHERE c.id = p_case AND c.status <> 'RESOLVED'),
        'AD404', 'unknown open risk case');
    PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = p_assignee AND a.status = 'ACTIVE'),
        'AD422', 'assign a risk case to an active administrator');
    UPDATE admin.risk_cases SET assigned_to = p_assignee, updated_at = clock_timestamp() WHERE id = p_case;
    INSERT INTO admin.risk_case_events(case_id, actor_id, kind, body)
    VALUES (p_case, v_actor, 'ASSIGNED', 'Assigned to ' || p_assignee::text);
    PERFORM admin.audit(v_actor, 'RISK_CASE_ASSIGNED', 'admin.risk_case', p_case, p_assignee::text, '{}');
    RETURN jsonb_build_object('assigned_to', p_assignee);
END $$;

CREATE FUNCTION admin.annotate_risk_case(p_case uuid, p_note text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_actor uuid := admin.actor('RISK_CASE_MANAGE');
BEGIN
    PERFORM admin.require(EXISTS (SELECT 1 FROM admin.risk_cases c WHERE c.id = p_case), 'AD404', 'unknown risk case');
    INSERT INTO admin.risk_case_events(case_id, actor_id, kind, body) VALUES (p_case, v_actor, 'NOTE', btrim(p_note));
    PERFORM admin.audit(v_actor, 'RISK_CASE_NOTED', 'admin.risk_case', p_case, NULL, '{}');
    RETURN '{}'::jsonb;
END $$;

CREATE FUNCTION admin.attach_risk_evidence(p_case uuid, p_source text, p_reference text, p_note text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_actor uuid := admin.actor('RISK_CASE_MANAGE'); v_id uuid;
BEGIN
    PERFORM admin.require(EXISTS (SELECT 1 FROM admin.risk_cases c WHERE c.id = p_case), 'AD404', 'unknown risk case');
    PERFORM admin.require(p_source IN ('PROVIDER','OPERATOR'), 'AD422', 'evidence is provider evidence or an operator observation');
    INSERT INTO admin.risk_case_evidence(case_id, source, reference, note, recorded_by)
    VALUES (p_case, p_source, btrim(p_reference), btrim(p_note), v_actor) RETURNING id INTO v_id;
    PERFORM admin.audit(v_actor, 'RISK_CASE_EVIDENCE', 'admin.risk_case', p_case, p_source, '{}');
    RETURN v_id;
END $$;

CREATE FUNCTION admin.access_review_queue() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_actor uuid := admin.actor('ADMIN_DIRECTORY_VIEW'); v_days integer;
BEGIN
    SELECT interval_days INTO v_days FROM admin.access_review_policy;
    RETURN jsonb_build_object('interval_days', v_days,
        'can_decide', admin.holds(v_actor, 'ADMIN_STATUS_CONTROL') OR admin.holds(v_actor, 'ADMIN_ROLE_MANAGE'),
        'reviews', coalesce((SELECT jsonb_agg(jsonb_build_object(
            'id', a.user_id, 'display_name', a.display_name, 'email', u.email, 'status', a.status,
            'roles', coalesce((SELECT jsonb_agg(r.role_code ORDER BY r.role_code) FROM audit.admin_assignments s
                JOIN audit.admin_roles r ON r.id = s.role_id WHERE s.user_id = a.user_id AND s.revoked_at IS NULL), '[]'),
            'review_id', open.id, 'due_at', open.due_at,
            'overdue', open.due_at IS NOT NULL AND open.due_at <= clock_timestamp(),
            'last_decision', last.decision, 'last_decided_at', last.decided_at,
            'is_self', a.user_id = v_actor) ORDER BY a.created_at)
            FROM admin.administrators a
            JOIN identity.users u ON u.id = a.user_id
            LEFT JOIN admin.access_reviews open ON open.subject_id = a.user_id AND open.decided_at IS NULL
            LEFT JOIN LATERAL (SELECT r.decision, r.decided_at FROM admin.access_reviews r
                WHERE r.subject_id = a.user_id AND r.decided_at IS NOT NULL
                ORDER BY r.decided_at DESC LIMIT 1) last ON true), '[]'));
END $$;

CREATE FUNCTION admin.set_access_review_interval(p_days integer) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_actor uuid := admin.actor('ADMIN_ROLE_MANAGE');
BEGIN
    PERFORM admin.require(p_days BETWEEN 30 AND 365, 'AD422', 'the review interval is 30 to 365 days');
    UPDATE admin.access_review_policy SET interval_days = p_days;
    PERFORM admin.audit(v_actor, 'ACCESS_REVIEW_INTERVAL', 'admin.access_review', NULL, p_days::text, '{}');
    RETURN jsonb_build_object('interval_days', p_days);
END $$;
