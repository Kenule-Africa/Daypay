-- Batch 3: identity verification with Didit (DEC-042).
--
-- The customer asks to verify; Core only queues the request. The KYC worker
-- (its own login, the only process holding DIDIT_API_KEY) creates the Didit
-- session and later fetches the decision. Webhooks only say "look again": a
-- decision is always re-fetched from Didit with the API key, and a browser
-- redirect is never evidence. Approval needs Didit's overall status Approved,
-- the ID document, liveness and face match checks each Approved, the session's
-- workflow and vendor reference matching ours, and the name on the document
-- matching the customer's profile. Anything contradictory or uncertain goes
-- to additional review and never grants eligibility.
--
-- Eligibility is the existing account status: approval moves a customer to
-- KYC_APPROVED, which the ledger, withdrawal, payment and transfer gates
-- already require. A restricted, suspended or closed account is never
-- changed by a verification result, and no result touches existing balances.
-- Only the outcome and per-check statuses are stored: no document images,
-- numbers, dates of birth or extracted personal data.

-- The KYC interface has its own schema and owner (deypay_compliance_owner,
-- compliance-grants.psql): no other module owner writes compliance records
-- or an account's status.
CREATE SCHEMA kyc;
REVOKE ALL ON SCHEMA kyc FROM PUBLIC;

INSERT INTO audit.admin_permissions(permission_code, description) VALUES
    ('KYC_REVIEW_VIEW', 'View identity verifications waiting for additional review'),
    ('KYC_REVIEW_DECIDE', 'Propose or confirm an identity verification review decision (two people)')
ON CONFLICT (permission_code) DO NOTHING;

-- Activation gate, written only by the database administrator. With no row,
-- or enabled false, customers are told verification is unavailable.
CREATE TABLE compliance.identity_verification_settings (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    enabled boolean NOT NULL,
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    max_requests_per_day integer NOT NULL DEFAULT 5 CHECK (max_requests_per_day BETWEEN 1 AND 20),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE compliance.identity_verifications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES identity.users,
    provider text NOT NULL DEFAULT 'didit' CHECK (provider = 'didit'),
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    -- REQUESTED queued for the worker; STARTED a session exists; IN_PROGRESS
    -- the customer is working through it; IN_REVIEW Didit is reviewing;
    -- MANUAL_REVIEW DeyPay must review; APPROVED, DECLINED, EXPIRED,
    -- ABANDONED final; FAILED no session could be created.
    status text NOT NULL CHECK (status IN ('REQUESTED','STARTED','IN_PROGRESS','IN_REVIEW','MANUAL_REVIEW',
        'APPROVED','DECLINED','EXPIRED','ABANDONED','FAILED')),
    review_reason text CHECK (review_reason IN ('CONTRADICTORY_RESULT','NAME_MISMATCH','SESSION_MISMATCH',
        'MISSING_CHECK')),
    workflow_id uuid,
    session_id uuid UNIQUE,
    session_url text CHECK (session_url ~ '^https://[!-~]+$' AND length(session_url) <= 500),
    url_expires_at timestamptz,
    provider_status text CHECK (provider_status ~ '^[A-Z_]{1,40}$'),
    id_document text CHECK (id_document ~ '^[A-Z_]{1,40}$'),
    liveness text CHECK (liveness ~ '^[A-Z_]{1,40}$'),
    face_match text CHECK (face_match ~ '^[A-Z_]{1,40}$'),
    returned_at timestamptz,
    attempts integer NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 50),
    checks integer NOT NULL DEFAULT 0 CHECK (checks >= 0),
    next_check_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    lease_token uuid,
    locked_until timestamptz,
    proposed_decision text CHECK (proposed_decision IN ('APPROVE','DECLINE')),
    proposed_by uuid,
    decided_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((lease_token IS NULL) = (locked_until IS NULL)),
    CHECK (status IN ('REQUESTED','FAILED') OR session_id IS NOT NULL),
    CHECK (status <> 'REQUESTED' OR session_id IS NULL),
    -- True only when the fetched decision named this verification's own
    -- workflow and vendor_data: only then are the check outcomes this
    -- customer's evidence. Nothing can approve without it.
    evidence_correlated boolean NOT NULL DEFAULT false,
    CHECK (status <> 'APPROVED' OR evidence_correlated),
    CHECK (evidence_correlated OR (id_document IS NULL AND liveness IS NULL AND face_match IS NULL)),
    CHECK ((status = 'MANUAL_REVIEW') = (review_reason IS NOT NULL)),
    CHECK ((status IN ('APPROVED','DECLINED','EXPIRED','ABANDONED','FAILED')) = (decided_at IS NOT NULL)),
    CHECK ((proposed_decision IS NULL) = (proposed_by IS NULL))
);
-- One open verification per customer.
CREATE UNIQUE INDEX identity_verifications_open ON compliance.identity_verifications(user_id)
    WHERE status IN ('REQUESTED','STARTED','IN_PROGRESS','IN_REVIEW','MANUAL_REVIEW');
CREATE INDEX identity_verifications_by_customer ON compliance.identity_verifications(user_id, created_at DESC);
CREATE INDEX identity_verifications_due ON compliance.identity_verifications(next_check_at)
    WHERE status IN ('REQUESTED','STARTED','IN_PROGRESS','IN_REVIEW');

-- Append-only history: customer requests, worker results, webhook notices
-- (deduplicated by Didit's event_id) and operator decisions.
CREATE TABLE compliance.identity_verification_events (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    verification_id uuid NOT NULL REFERENCES compliance.identity_verifications,
    source text NOT NULL CHECK (source IN ('CUSTOMER','WORKER','WEBHOOK','OPERATOR')),
    event text NOT NULL CHECK (event ~ '^[A-Z_]{1,40}$'),
    status text CHECK (status ~ '^[A-Z_]{1,40}$'),
    provider_event_id text CHECK (provider_event_id ~ '^[!-~]{1,128}$'),
    actor_id uuid,
    -- Non-identifying facts behind the event (correlation flags, the
    -- evidence an operator decided on). Never names or document data.
    detail jsonb CHECK (detail IS NULL OR jsonb_typeof(detail) = 'object'),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (verification_id, provider_event_id)
);
CREATE TRIGGER immutable_identity_verification_events BEFORE UPDATE OR DELETE OR TRUNCATE
    ON compliance.identity_verification_events FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Didit's status words, upper-cased with spaces as underscores.
CREATE FUNCTION kyc.word(p_value text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT nullif(left(regexp_replace(upper(btrim(coalesce(p_value, ''))), '[^A-Z]+', '_', 'g'), 40), '');
$$;

-- Moves the customer's account status for a verification outcome. Only the
-- onboarding statuses change; restricted, suspended and closed accounts and
-- KYC_REJECTED (which ends sign-in) are never set or changed here.
CREATE FUNCTION kyc.apply_status(p_customer uuid, p_target text) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF p_target NOT IN ('KYC_REQUIRED','KYC_PENDING','KYC_APPROVED') THEN
        RAISE EXCEPTION 'invalid account status' USING ERRCODE = 'KY400';
    END IF;
    UPDATE identity.users u SET status = p_target, updated_at = greatest(clock_timestamp(), u.created_at)
    WHERE u.id = p_customer AND u.status <> p_target
      AND (u.status IN ('CONTACT_VERIFIED','KYC_REQUIRED','KYC_PENDING')
           AND NOT (p_target = 'KYC_REQUIRED' AND u.status = 'CONTACT_VERIFIED'));
END;
$$;

CREATE FUNCTION kyc.publish(p_verification compliance.identity_verifications, p_event text)
RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    INSERT INTO integrations.outbox_events(aggregate_type, aggregate_id, event_type, payload)
    VALUES ('compliance.kyc', p_verification.user_id, p_event,
        jsonb_build_object('verification_id', p_verification.id));
    INSERT INTO audit.audit_events(actor_type, action, resource_type, resource_id, metadata)
    VALUES ('SYSTEM', p_event, 'IDENTITY_VERIFICATION', p_verification.id,
        jsonb_build_object('customer_id', p_verification.user_id, 'status', p_verification.status,
            'review_reason', p_verification.review_reason));
END;
$$;

---------------------------------------------------------------------------
-- Customer interface (Core, deypay_app)
---------------------------------------------------------------------------
-- The customer-facing state: NOT_STARTED, IN_PROGRESS, SUBMITTED,
-- PENDING_REVIEW, APPROVED, UNSUCCESSFUL, EXPIRED, ADDITIONAL_REVIEW, or
-- UNAVAILABLE when verification is not switched on. session_url is returned
-- only while the customer can still use it.
CREATE FUNCTION kyc.customer_status(p_customer uuid)
RETURNS TABLE(state text, verification_id uuid, session_url text, url_expires_at timestamptz, can_start boolean,
    account_status text, updated_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_user identity.users%ROWTYPE;
    v_row compliance.identity_verifications%ROWTYPE;
    v_enabled boolean;
    v_state text;
BEGIN
    SELECT u.id, u.email_verified_at, u.status, u.updated_at
        INTO v_user.id, v_user.email_verified_at, v_user.status, v_user.updated_at
        FROM identity.users u WHERE u.id = p_customer;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    SELECT s.enabled INTO v_enabled FROM compliance.identity_verification_settings s;
    SELECT * INTO v_row FROM compliance.identity_verifications v
    WHERE v.user_id = p_customer ORDER BY v.created_at DESC, v.id LIMIT 1;
    v_state := CASE
        WHEN v_user.status = 'KYC_APPROVED' THEN 'APPROVED'
        WHEN v_row.id IS NULL OR v_row.status = 'FAILED' THEN
            CASE WHEN coalesce(v_enabled, false) THEN 'NOT_STARTED' ELSE 'UNAVAILABLE' END
        WHEN v_row.status IN ('REQUESTED','STARTED','IN_PROGRESS') AND v_row.returned_at IS NOT NULL THEN 'SUBMITTED'
        WHEN v_row.status IN ('REQUESTED','STARTED','IN_PROGRESS') THEN 'IN_PROGRESS'
        WHEN v_row.status = 'IN_REVIEW' THEN 'PENDING_REVIEW'
        WHEN v_row.status = 'MANUAL_REVIEW' THEN 'ADDITIONAL_REVIEW'
        WHEN v_row.status = 'APPROVED' THEN 'APPROVED'
        WHEN v_row.status = 'DECLINED' THEN 'UNSUCCESSFUL'
        ELSE 'EXPIRED' END;
    RETURN QUERY SELECT v_state, v_row.id,
        CASE WHEN v_row.status IN ('STARTED','IN_PROGRESS') AND v_row.url_expires_at > clock_timestamp()
             THEN v_row.session_url END,
        CASE WHEN v_row.status IN ('STARTED','IN_PROGRESS') THEN v_row.url_expires_at END,
        coalesce(v_enabled, false) AND v_user.email_verified_at IS NOT NULL
            AND v_user.status IN ('CONTACT_VERIFIED','KYC_REQUIRED','KYC_PENDING')
            AND v_state IN ('NOT_STARTED','UNSUCCESSFUL','EXPIRED'),
        v_user.status, coalesce(v_row.updated_at, v_user.updated_at);
END;
$$;

-- Queues a verification, or returns the open one. Errors: KY503 not
-- available, KY403 the account cannot verify, KY409 already approved,
-- KY412 no profile, KY429 too many requests today.
CREATE FUNCTION kyc.request_verification(p_customer uuid)
RETURNS TABLE(verification_id uuid, replayed boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_user identity.users%ROWTYPE;
    v_settings compliance.identity_verification_settings%ROWTYPE;
    v_open uuid;
    v_id uuid;
BEGIN
    SELECT * INTO v_settings FROM compliance.identity_verification_settings s;
    IF NOT FOUND OR NOT v_settings.enabled THEN
        RAISE EXCEPTION 'identity verification is not available' USING ERRCODE = 'KY503';
    END IF;
    SELECT u.id, u.email_verified_at, u.status, u.updated_at
        INTO v_user.id, v_user.email_verified_at, v_user.status, v_user.updated_at
        FROM identity.users u WHERE u.id = p_customer FOR UPDATE;
    IF NOT FOUND OR v_user.email_verified_at IS NULL
       OR v_user.status NOT IN ('CONTACT_VERIFIED','KYC_REQUIRED','KYC_PENDING','KYC_APPROVED') THEN
        RAISE EXCEPTION 'the account cannot verify' USING ERRCODE = 'KY403';
    END IF;
    IF v_user.status = 'KYC_APPROVED' THEN
        RAISE EXCEPTION 'already verified' USING ERRCODE = 'KY409';
    END IF;
    SELECT v.id INTO v_open FROM compliance.identity_verifications v
    WHERE v.user_id = p_customer AND v.status IN ('REQUESTED','STARTED','IN_PROGRESS','IN_REVIEW','MANUAL_REVIEW');
    IF v_open IS NOT NULL THEN
        RETURN QUERY SELECT v_open, true;
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM customers.profiles p WHERE p.user_id = p_customer) THEN
        RAISE EXCEPTION 'profile required' USING ERRCODE = 'KY412';
    END IF;
    IF (SELECT count(*) FROM compliance.identity_verifications v
        WHERE v.user_id = p_customer AND v.created_at > clock_timestamp() - interval '24 hours')
       >= v_settings.max_requests_per_day THEN
        RAISE EXCEPTION 'too many verification requests' USING ERRCODE = 'KY429';
    END IF;
    INSERT INTO compliance.identity_verifications(user_id, environment, status)
    VALUES (p_customer, v_settings.environment, 'REQUESTED') RETURNING id INTO v_id;
    INSERT INTO compliance.identity_verification_events(verification_id, source, event, status, actor_id)
    VALUES (v_id, 'CUSTOMER', 'REQUESTED', 'REQUESTED', p_customer);
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id)
    VALUES ('CUSTOMER', p_customer, 'IDENTITY_VERIFICATION_REQUESTED', 'IDENTITY_VERIFICATION', v_id);
    RETURN QUERY SELECT v_id, false;
END;
$$;

-- The customer came back from Didit. Not evidence of anything: it only shows
-- "submitted" and asks the worker to look now.
CREATE FUNCTION kyc.customer_returned(p_customer uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    UPDATE compliance.identity_verifications v
    SET returned_at = coalesce(v.returned_at, clock_timestamp()), next_check_at = clock_timestamp(),
        updated_at = clock_timestamp()
    WHERE v.user_id = p_customer AND v.status IN ('STARTED','IN_PROGRESS');
    RETURN FOUND;
END;
$$;

---------------------------------------------------------------------------
-- KYC worker interface (deypay_kyc_worker)
---------------------------------------------------------------------------
-- Claims due work in the worker's environment: CREATE for queued requests,
-- CHECK for open sessions. Returns the profile name for the name comparison;
-- the worker keeps it only in memory.
CREATE FUNCTION kyc.work(p_environment text, p_limit integer, p_lease_seconds integer)
RETURNS TABLE(verification_id uuid, lease uuid, action text, session_id uuid, first_name text, last_name text,
    attempt integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_row record;
    v_lease uuid;
BEGIN
    IF p_environment NOT IN ('sandbox','production') OR p_limit NOT BETWEEN 1 AND 50
       OR p_lease_seconds NOT BETWEEN 30 AND 600 THEN
        RAISE EXCEPTION 'invalid claim' USING ERRCODE = 'KY400';
    END IF;
    -- A request nobody could serve for a day ends; the customer may ask again.
    UPDATE compliance.identity_verifications v SET status = 'FAILED', decided_at = clock_timestamp(),
        lease_token = NULL, locked_until = NULL, updated_at = clock_timestamp()
    WHERE v.status = 'REQUESTED' AND v.created_at < clock_timestamp() - interval '24 hours'
      AND (v.locked_until IS NULL OR v.locked_until <= clock_timestamp());
    FOR v_row IN
        SELECT v.id, v.status, v.session_id, v.attempts, v.checks, v.user_id
        FROM compliance.identity_verifications v
        WHERE v.environment = p_environment
          AND v.status IN ('REQUESTED','STARTED','IN_PROGRESS','IN_REVIEW')
          AND v.next_check_at <= clock_timestamp()
          AND (v.locked_until IS NULL OR v.locked_until <= clock_timestamp())
        ORDER BY v.next_check_at, v.id
        LIMIT p_limit
        FOR UPDATE SKIP LOCKED
    LOOP
        v_lease := gen_random_uuid();
        UPDATE compliance.identity_verifications v
        SET lease_token = v_lease, locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds),
            attempts = CASE WHEN v_row.status = 'REQUESTED' THEN v.attempts + 1 ELSE v.attempts END,
            checks = CASE WHEN v_row.status = 'REQUESTED' THEN v.checks ELSE v.checks + 1 END,
            updated_at = clock_timestamp()
        WHERE v.id = v_row.id;
        RETURN QUERY SELECT v_row.id, v_lease,
            CASE WHEN v_row.status = 'REQUESTED' THEN 'CREATE' ELSE 'CHECK' END, v_row.session_id,
            p.first_name, p.last_name,
            CASE WHEN v_row.status = 'REQUESTED' THEN v_row.attempts + 1 ELSE v_row.checks + 1 END
        FROM (SELECT v_row.user_id AS id) k LEFT JOIN customers.profiles p ON p.user_id = k.id;
    END LOOP;
END;
$$;

CREATE FUNCTION kyc.lease(p_verification uuid, p_lease uuid)
RETURNS compliance.identity_verifications
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_row compliance.identity_verifications%ROWTYPE;
BEGIN
    SELECT * INTO v_row FROM compliance.identity_verifications v WHERE v.id = p_verification FOR UPDATE;
    IF NOT FOUND OR v_row.lease_token IS DISTINCT FROM p_lease THEN
        RAISE EXCEPTION 'the lease is no longer held' USING ERRCODE = 'KY409';
    END IF;
    RETURN v_row;
END;
$$;

-- Records the session Didit created for a queued request.
CREATE FUNCTION kyc.record_session(p_verification uuid, p_lease uuid, p_workflow uuid,
    p_session uuid, p_url text, p_expires_at timestamptz) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_row compliance.identity_verifications%ROWTYPE := kyc.lease(p_verification, p_lease);
BEGIN
    IF v_row.status <> 'REQUESTED' OR p_workflow IS NULL OR p_session IS NULL
       OR p_url IS NULL OR p_url !~ '^https://[!-~]+$' OR length(p_url) > 500 THEN
        RAISE EXCEPTION 'invalid session' USING ERRCODE = 'KY400';
    END IF;
    UPDATE compliance.identity_verifications v
    SET status = 'STARTED', workflow_id = p_workflow, session_id = p_session, session_url = p_url,
        url_expires_at = least(coalesce(p_expires_at, clock_timestamp() + interval '7 days'),
                               clock_timestamp() + interval '28 days'),
        next_check_at = clock_timestamp() + interval '15 minutes',
        lease_token = NULL, locked_until = NULL, updated_at = clock_timestamp()
    WHERE v.id = p_verification;
    INSERT INTO compliance.identity_verification_events(verification_id, source, event, status)
    VALUES (p_verification, 'WORKER', 'SESSION_CREATED', 'STARTED');
    RETURN 'STARTED';
END;
$$;

-- Records a failed provider call. TRANSIENT retries with backoff; PERMANENT
-- (or the fifth failed creation) ends a queued request as FAILED. A failed
-- check never decides anything: it is retried later.
CREATE FUNCTION kyc.record_failure(p_verification uuid, p_lease uuid, p_outcome text,
    p_retry_seconds integer) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_row compliance.identity_verifications%ROWTYPE := kyc.lease(p_verification, p_lease);
    v_final boolean;
BEGIN
    IF p_outcome NOT IN ('TRANSIENT','PERMANENT') OR p_retry_seconds NOT BETWEEN 1 AND 86400 THEN
        RAISE EXCEPTION 'invalid outcome' USING ERRCODE = 'KY400';
    END IF;
    v_final := v_row.status = 'REQUESTED' AND (p_outcome = 'PERMANENT' OR v_row.attempts >= 5);
    UPDATE compliance.identity_verifications v
    SET status = CASE WHEN v_final THEN 'FAILED' ELSE v.status END,
        decided_at = CASE WHEN v_final THEN clock_timestamp() END,
        next_check_at = clock_timestamp() + make_interval(secs => p_retry_seconds),
        lease_token = NULL, locked_until = NULL, updated_at = clock_timestamp()
    WHERE v.id = p_verification;
    INSERT INTO compliance.identity_verification_events(verification_id, source, event, status)
    VALUES (p_verification, 'WORKER', 'PROVIDER_' || p_outcome,
        CASE WHEN v_final THEN 'FAILED' ELSE v_row.status END);
    RETURN CASE WHEN v_final THEN 'FAILED' ELSE v_row.status END;
END;
$$;

-- Evaluates a decision fetched from Didit. p_vendor_data and p_workflow are
-- as Didit returned them; check statuses are the per-feature statuses
-- (NULL when Didit returned none); p_name_matches is the worker's comparison
-- of the document name with the profile (NULL when no name was returned).
-- Final states never change again.
CREATE FUNCTION kyc.record_decision(p_verification uuid, p_lease uuid, p_workflow uuid,
    p_vendor_data text, p_status text, p_id_document text, p_liveness text, p_face_match text,
    p_name_matches boolean) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_row compliance.identity_verifications%ROWTYPE := kyc.lease(p_verification, p_lease);
    v_status text := kyc.word(p_status);
    v_doc text := kyc.word(p_id_document);
    v_live text := kyc.word(p_liveness);
    v_face text := kyc.word(p_face_match);
    v_next text;
    v_reason text;
    v_delay interval := interval '15 minutes';
    v_workflow_ok boolean := p_workflow IS NOT DISTINCT FROM v_row.workflow_id;
    v_vendor_ok boolean := p_vendor_data IS NOT DISTINCT FROM v_row.id::text;
BEGIN
    IF v_row.status NOT IN ('STARTED','IN_PROGRESS','IN_REVIEW') THEN
        UPDATE compliance.identity_verifications v SET lease_token = NULL, locked_until = NULL
        WHERE v.id = p_verification;
        RETURN v_row.status;
    END IF;
    IF NOT (v_workflow_ok AND v_vendor_ok) THEN
        -- The decision belongs to another workflow or verification. Its
        -- outcomes are not this customer's evidence and are not kept; review
        -- can only decline, and the customer starts a new verification.
        v_next := 'MANUAL_REVIEW'; v_reason := 'SESSION_MISMATCH';
        v_status := NULL; v_doc := NULL; v_live := NULL; v_face := NULL;
    ELSIF v_status = 'APPROVED' THEN
        IF v_doc IS NULL OR v_live IS NULL OR v_face IS NULL THEN
            v_next := 'MANUAL_REVIEW'; v_reason := 'MISSING_CHECK';
        ELSIF v_doc <> 'APPROVED' OR v_live <> 'APPROVED' OR v_face <> 'APPROVED' THEN
            v_next := 'MANUAL_REVIEW'; v_reason := 'CONTRADICTORY_RESULT';
        ELSIF p_name_matches IS NOT TRUE THEN
            v_next := 'MANUAL_REVIEW'; v_reason := 'NAME_MISMATCH';
        ELSE
            v_next := 'APPROVED';
        END IF;
    ELSIF v_status = 'DECLINED' THEN
        v_next := 'DECLINED';
    ELSIF v_status = 'IN_REVIEW' THEN
        v_next := 'IN_REVIEW'; v_delay := interval '30 minutes';
    ELSIF v_status IN ('EXPIRED','KYC_EXPIRED') THEN
        v_next := 'EXPIRED';
    ELSIF v_status = 'ABANDONED' THEN
        v_next := 'ABANDONED';
    ELSIF v_row.url_expires_at < clock_timestamp() - interval '1 day' AND v_status IN ('NOT_STARTED') THEN
        v_next := 'EXPIRED';
    ELSE
        -- Not Started, In Progress, Awaiting User, Resubmitted or a word we do
        -- not know: nothing is decided; look again later.
        v_next := CASE WHEN v_status = 'NOT_STARTED' THEN 'STARTED' ELSE 'IN_PROGRESS' END;
        v_delay := make_interval(mins => least(240, 15 * (1 + v_row.checks / 4)));
    END IF;
    UPDATE compliance.identity_verifications v
    SET status = v_next, review_reason = v_reason, provider_status = v_status,
        id_document = v_doc, liveness = v_live, face_match = v_face,
        evidence_correlated = v_workflow_ok AND v_vendor_ok,
        decided_at = CASE WHEN v_next IN ('APPROVED','DECLINED','EXPIRED','ABANDONED') THEN clock_timestamp() END,
        next_check_at = clock_timestamp() + v_delay,
        lease_token = NULL, locked_until = NULL, updated_at = clock_timestamp()
    WHERE v.id = p_verification
    RETURNING * INTO v_row;
    INSERT INTO compliance.identity_verification_events(verification_id, source, event, status, detail)
    VALUES (p_verification, 'WORKER', 'DECISION_FETCHED', v_next,
        jsonb_build_object('workflow_matches', v_workflow_ok, 'vendor_data_matches', v_vendor_ok));
    IF v_next = 'APPROVED' THEN
        PERFORM kyc.apply_status(v_row.user_id, 'KYC_APPROVED');
        PERFORM kyc.publish(v_row, 'KYC_APPROVED');
    ELSIF v_next IN ('IN_REVIEW','MANUAL_REVIEW') THEN
        PERFORM kyc.apply_status(v_row.user_id, 'KYC_PENDING');
        IF NOT EXISTS (SELECT 1 FROM compliance.identity_verification_events e
                       WHERE e.verification_id = p_verification AND e.event = 'REVIEW_NOTICE') THEN
            INSERT INTO compliance.identity_verification_events(verification_id, source, event, status)
            VALUES (p_verification, 'WORKER', 'REVIEW_NOTICE', v_next);
            PERFORM kyc.publish(v_row, 'KYC_IN_REVIEW');
        END IF;
    ELSIF v_next IN ('DECLINED','EXPIRED','ABANDONED') THEN
        PERFORM kyc.apply_status(v_row.user_id, 'KYC_REQUIRED');
        PERFORM kyc.publish(v_row, CASE v_next WHEN 'DECLINED' THEN 'KYC_DECLINED' ELSE 'KYC_EXPIRED' END);
    END IF;
    RETURN v_next;
END;
$$;

---------------------------------------------------------------------------
-- Webhook notice (deypay_provider_webhooks)
---------------------------------------------------------------------------
-- An authenticated Didit webhook asks the worker to fetch the decision now.
-- Returns QUEUED, DUPLICATE (event already seen), FINAL (nothing left to
-- decide) or UNKNOWN (no verification has this session).
CREATE FUNCTION kyc.record_webhook(p_session uuid, p_event_id text, p_status text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_row compliance.identity_verifications%ROWTYPE;
BEGIN
    IF p_session IS NULL OR p_event_id IS NULL OR p_event_id !~ '^[!-~]{1,128}$' THEN
        RAISE EXCEPTION 'invalid webhook' USING ERRCODE = 'KY400';
    END IF;
    SELECT * INTO v_row FROM compliance.identity_verifications v WHERE v.session_id = p_session FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'UNKNOWN';
    END IF;
    INSERT INTO compliance.identity_verification_events(verification_id, source, event, status, provider_event_id)
    VALUES (v_row.id, 'WEBHOOK', 'NOTICE', kyc.word(p_status), p_event_id)
    ON CONFLICT (verification_id, provider_event_id) DO NOTHING;
    IF NOT FOUND THEN
        RETURN 'DUPLICATE';
    END IF;
    IF v_row.status NOT IN ('STARTED','IN_PROGRESS','IN_REVIEW') THEN
        RETURN 'FINAL';
    END IF;
    UPDATE compliance.identity_verifications v SET next_check_at = clock_timestamp(), updated_at = clock_timestamp()
    WHERE v.id = v_row.id;
    RETURN 'QUEUED';
END;
$$;

---------------------------------------------------------------------------
-- Operator review foundations (Batch 5 builds the interface)
---------------------------------------------------------------------------
CREATE FUNCTION kyc.review_queue(p_actor uuid)
RETURNS TABLE(verification_id uuid, customer_id uuid, review_reason text, provider_status text,
    id_document text, liveness text, face_match text, evidence_correlated boolean, proposed_decision text,
    proposed_by uuid, created_at timestamptz, updated_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_actor uuid := ledger.authenticated_operator(p_actor, 'KYC_REVIEW_VIEW');
BEGIN
    RETURN QUERY
    SELECT v.id, v.user_id, v.review_reason, v.provider_status, v.id_document, v.liveness, v.face_match,
           v.evidence_correlated, v.proposed_decision, v.proposed_by, v.created_at, v.updated_at
    FROM compliance.identity_verifications v WHERE v.status = 'MANUAL_REVIEW'
    ORDER BY v.updated_at LIMIT 200;
END;
$$;

-- Two-person decision: the first operator proposes APPROVE or DECLINE; a
-- different operator confirming the same decision makes it final. A
-- different decision replaces the proposal. Returns PROPOSED or the final
-- status. Approval is only possible for evidence correlated with this very
-- verification (its workflow and vendor_data; KY424 otherwise) that Didit
-- itself approved on all three checks (KY422 otherwise), and only to resolve
-- a name discrepancy: a review can never approve another session's
-- evidence, or a failed, missing or contradictory check. Every proposal and
-- decision records the evidence it was made on.
CREATE FUNCTION kyc.review_verification(p_actor uuid, p_verification uuid, p_decision text,
    p_reason text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := ledger.authenticated_operator(p_actor, 'KYC_REVIEW_DECIDE');
    v_row compliance.identity_verifications%ROWTYPE;
    v_final text;
    v_evidence jsonb;
BEGIN
    IF p_decision NOT IN ('APPROVE','DECLINE') OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 10 AND 500 THEN
        RAISE EXCEPTION 'invalid review' USING ERRCODE = 'KY400';
    END IF;
    SELECT * INTO v_row FROM compliance.identity_verifications v WHERE v.id = p_verification FOR UPDATE;
    IF NOT FOUND OR v_row.status <> 'MANUAL_REVIEW' THEN
        RAISE EXCEPTION 'not awaiting review' USING ERRCODE = 'KY409';
    END IF;
    IF p_decision = 'APPROVE' AND (NOT v_row.evidence_correlated OR v_row.review_reason = 'SESSION_MISMATCH'
        OR v_row.workflow_id IS NULL OR v_row.session_id IS NULL) THEN
        RAISE EXCEPTION 'the evidence does not belong to this verification' USING ERRCODE = 'KY424';
    END IF;
    IF p_decision = 'APPROVE' AND (v_row.review_reason IS DISTINCT FROM 'NAME_MISMATCH'
        OR v_row.provider_status IS DISTINCT FROM 'APPROVED'
        OR v_row.id_document IS DISTINCT FROM 'APPROVED' OR v_row.liveness IS DISTINCT FROM 'APPROVED'
        OR v_row.face_match IS DISTINCT FROM 'APPROVED') THEN
        RAISE EXCEPTION 'the checks did not pass' USING ERRCODE = 'KY422';
    END IF;
    v_evidence := jsonb_build_object('decision', p_decision, 'review_reason', v_row.review_reason,
        'evidence_correlated', v_row.evidence_correlated, 'workflow_id', v_row.workflow_id,
        'session_id', v_row.session_id, 'provider_status', v_row.provider_status,
        'id_document', v_row.id_document, 'liveness', v_row.liveness, 'face_match', v_row.face_match);
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
    VALUES ('OPERATOR', v_actor, 'IDENTITY_VERIFICATION_REVIEWED', 'IDENTITY_VERIFICATION', v_row.id, p_reason,
        v_evidence);
    IF v_row.proposed_decision IS DISTINCT FROM p_decision OR v_row.proposed_by = v_actor THEN
        UPDATE compliance.identity_verifications v SET proposed_decision = p_decision, proposed_by = v_actor,
            updated_at = clock_timestamp()
        WHERE v.id = v_row.id;
        INSERT INTO compliance.identity_verification_events(verification_id, source, event, status, actor_id, detail)
        VALUES (v_row.id, 'OPERATOR', 'REVIEW_PROPOSED_' || p_decision, 'MANUAL_REVIEW', v_actor, v_evidence);
        RETURN 'PROPOSED';
    END IF;
    v_final := CASE p_decision WHEN 'APPROVE' THEN 'APPROVED' ELSE 'DECLINED' END;
    UPDATE compliance.identity_verifications v SET status = v_final, review_reason = NULL,
        proposed_decision = NULL, proposed_by = NULL, decided_at = clock_timestamp(),
        updated_at = clock_timestamp()
    WHERE v.id = v_row.id
    RETURNING * INTO v_row;
    INSERT INTO compliance.identity_verification_events(verification_id, source, event, status, actor_id, detail)
    VALUES (v_row.id, 'OPERATOR', 'REVIEW_CONFIRMED', v_final, v_actor, v_evidence);
    PERFORM kyc.apply_status(v_row.user_id,
        CASE v_final WHEN 'APPROVED' THEN 'KYC_APPROVED' ELSE 'KYC_REQUIRED' END);
    PERFORM kyc.publish(v_row, CASE v_final WHEN 'APPROVED' THEN 'KYC_APPROVED' ELSE 'KYC_DECLINED' END);
    RETURN v_final;
END;
$$;

---------------------------------------------------------------------------
-- Customer notifications for verification outcomes (ACCOUNT category); the
-- projector (withdrawals lane) reads only the outbox event.
---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION withdrawals.project_account_event(p_event integrations.outbox_events) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_device text := nullif(p_event.payload ->> 'device', '');
    v_when text := to_char(p_event.created_at AT TIME ZONE 'UTC', 'DD Mon YYYY, HH24:MI') || ' UTC';
    v_rows jsonb;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM identity.users u WHERE u.id = p_event.aggregate_id) THEN
        RETURN 'IGNORED';
    END IF;
    v_rows := jsonb_build_array(jsonb_build_array('Time', v_when));
    IF v_device IS NOT NULL THEN
        v_rows := v_rows || jsonb_build_array(jsonb_build_array('Device', v_device));
    END IF;
    IF p_event.aggregate_type = 'compliance.kyc' THEN
        CASE p_event.event_type
        WHEN 'KYC_APPROVED' THEN
            PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'KYC_APPROVED', 'ACCOUNT', true, 'positive',
                'Your identity is verified',
                'Your identity verification was approved. You can now add money, send and cash out within your limits.',
                '/app/verification', NULL, 'account', jsonb_build_object('rows', v_rows), p_event.created_at);
        WHEN 'KYC_IN_REVIEW' THEN
            PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'KYC_IN_REVIEW', 'ACCOUNT', true, 'neutral',
                'Your verification is being reviewed',
                'We are reviewing your identity verification. We will let you know when it is complete; you do not need to do anything now.',
                '/app/verification', NULL, 'account', jsonb_build_object('rows', v_rows), p_event.created_at);
        WHEN 'KYC_DECLINED' THEN
            PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'KYC_DECLINED', 'ACCOUNT', true, 'caution',
                'Identity verification unsuccessful',
                'We could not verify your identity. You can try again with a valid ID document in good light. Money already in your account is not affected.',
                '/app/verification', NULL, 'account', jsonb_build_object('rows', v_rows), p_event.created_at);
        WHEN 'KYC_EXPIRED' THEN
            PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'KYC_EXPIRED', 'ACCOUNT', false, 'neutral',
                'Identity verification expired',
                'Your verification session ended before it was completed. You can start a new one at any time.',
                '/app/verification', NULL, 'account', jsonb_build_object('rows', v_rows), p_event.created_at);
        ELSE
            RETURN 'IGNORED';
        END CASE;
        RETURN 'NOTIFIED';
    END IF;
    IF p_event.aggregate_type <> 'identity.security' THEN
        RETURN 'IGNORED';
    END IF;
    CASE p_event.event_type
    WHEN 'SIGN_IN' THEN
        PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'SIGN_IN', 'SECURITY', false, 'neutral',
            'New sign-in to your account',
            'Your DeyPay account was signed in' || coalesce(' on ' || v_device, '')
                || '. If this was not you, change your password and sign out your other sessions.',
            '/app/security', NULL, 'security', jsonb_build_object('rows', v_rows), p_event.created_at);
    WHEN 'PASSWORD_CHANGED' THEN
        PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'PASSWORD_CHANGED', 'SECURITY', true, 'caution',
            'Your password was changed',
            'Your DeyPay password was changed and your other sessions were signed out. If you did not do this, reset your password now.',
            '/app/security', NULL, 'security', jsonb_build_object('rows', v_rows), p_event.created_at);
    WHEN 'PASSWORD_RESET_COMPLETED' THEN
        PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'PASSWORD_RESET_COMPLETED', 'SECURITY', true,
            'caution', 'Your password was reset',
            'Your DeyPay password was reset and every session was signed out. If you did not do this, contact support.',
            '/app/security', NULL, 'security', jsonb_build_object('rows', v_rows), p_event.created_at);
    WHEN 'SESSION_ENDED' THEN
        PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'SESSION_ENDED', 'SECURITY', false, 'neutral',
            'A session was signed out',
            'You signed out a session' || coalesce(' on ' || v_device, '') || ' from your security settings.',
            '/app/security', NULL, 'security', jsonb_build_object('rows', v_rows), p_event.created_at);
    WHEN 'RESET_LINK_LOCKED' THEN
        PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'RESET_LINK_LOCKED', 'SECURITY', true, 'danger',
            'Password reset link locked',
            'Too many attempts were made with your password reset link, so it no longer works. Request a new link if you still need one.',
            '/app/security', NULL, 'security', jsonb_build_object('rows', v_rows), p_event.created_at);
    ELSE
        RETURN 'IGNORED';
    END CASE;
    RETURN 'NOTIFIED';
END;
$$;

REVOKE ALL ON compliance.identity_verification_settings, compliance.identity_verifications,
    compliance.identity_verification_events FROM PUBLIC;
REVOKE ALL ON FUNCTION kyc.word(text), kyc.apply_status(uuid,text),
    kyc.publish(compliance.identity_verifications,text),
    kyc.customer_status(uuid), kyc.request_verification(uuid),
    kyc.customer_returned(uuid), kyc.work(text,integer,integer),
    kyc.lease(uuid,uuid), kyc.record_session(uuid,uuid,uuid,uuid,text,timestamptz),
    kyc.record_failure(uuid,uuid,text,integer),
    kyc.record_decision(uuid,uuid,uuid,text,text,text,text,text,boolean),
    kyc.record_webhook(uuid,text,text), kyc.review_queue(uuid),
    kyc.review_verification(uuid,uuid,text,text) FROM PUBLIC;
