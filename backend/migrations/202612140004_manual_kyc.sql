-- Manual intake is closed until an approved, versioned policy is installed.
CREATE TABLE compliance.manual_kyc_policies (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    enabled boolean NOT NULL DEFAULT false,
    document_types text[] NOT NULL CHECK (cardinality(document_types)>0 AND array_position(document_types,NULL) IS NULL),
    review_checks text[] NOT NULL CHECK (cardinality(review_checks)>0 AND array_position(review_checks,NULL) IS NULL),
    minimum_age integer NOT NULL CHECK (minimum_age BETWEEN 1 AND 120),
    retention_years integer NOT NULL CHECK (retention_years BETWEEN 1 AND 100),
    schedule_reference text NOT NULL CHECK (length(btrim(schedule_reference)) BETWEEN 1 AND 200),
    compliance_approval text NOT NULL CHECK (length(btrim(compliance_approval)) BETWEEN 1 AND 200),
    legal_approval text NOT NULL CHECK (length(btrim(legal_approval)) BETWEEN 1 AND 200),
    public_key bytea NOT NULL CHECK(octet_length(public_key)=32 AND public_key<>decode(repeat('00',32),'hex'))
);
CREATE UNIQUE INDEX manual_kyc_current_policy ON compliance.manual_kyc_policies(enabled) WHERE enabled;
ALTER TABLE compliance.kyc_cases
    ADD COLUMN manual_policy_id uuid REFERENCES compliance.manual_kyc_policies,
    ADD COLUMN legal_hold boolean NOT NULL DEFAULT false;
CREATE UNIQUE INDEX one_open_manual_case ON compliance.kyc_cases(user_id)
    WHERE manual_policy_id IS NOT NULL AND status IN ('SUBMITTED','MANUAL_REVIEW');
ALTER TABLE compliance.kyc_documents ADD COLUMN sealed_evidence bytea;
CREATE TABLE compliance.manual_kyc_reviews (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    case_id uuid NOT NULL REFERENCES compliance.kyc_cases,
    actor uuid NOT NULL REFERENCES identity.users,
    action text NOT NULL, reason text, checks jsonb,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX manual_review_history ON compliance.manual_kyc_reviews(case_id,id DESC);

CREATE FUNCTION kyc.manual_status(p_customer uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT jsonb_build_object('status',c.status,'case_id',c.id,'reason',c.rejection_reason_code,
        'updated_at',c.updated_at,'policy_id',p.id,'document_types',coalesce(to_jsonb(p.document_types),'[]'),
        'eligible', u.email_verified_at IS NOT NULL AND u.status IN ('CONTACT_VERIFIED','KYC_REQUIRED','KYC_PENDING')
        AND p.id IS NOT NULL AND coalesce(c.status,'') NOT IN ('SUBMITTED','MANUAL_REVIEW')
        AND NOT EXISTS (SELECT FROM compliance.identity_verifications v WHERE v.user_id=u.id
            AND v.status IN ('REQUESTED','STARTED','IN_PROGRESS','IN_REVIEW','MANUAL_REVIEW')),
        'public_key',encode(p.public_key,'hex'),'latest_birth_date',to_char(current_date-make_interval(years=>p.minimum_age),'YYYY-MM-DD'))
    FROM identity.users u LEFT JOIN compliance.manual_kyc_policies p ON p.enabled
    LEFT JOIN LATERAL (SELECT k.* FROM compliance.kyc_cases k WHERE k.user_id=u.id AND k.manual_policy_id IS NOT NULL
        ORDER BY k.created_at DESC,k.id LIMIT 1) c ON true WHERE u.id=p_customer
$$;

CREATE FUNCTION kyc.manual_submit(p_customer uuid,p_id uuid,p_policy uuid,p_doc text,p_packet bytea) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE pol compliance.manual_kyc_policies%ROWTYPE; active uuid;
BEGIN
    PERFORM 1 FROM identity.users WHERE id=p_customer AND email_verified_at IS NOT NULL
        AND status IN ('CONTACT_VERIFIED','KYC_REQUIRED','KYC_PENDING') FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'account unavailable' USING ERRCODE='KY403'; END IF;
    SELECT id INTO active FROM compliance.kyc_cases WHERE user_id=p_customer AND manual_policy_id IS NOT NULL
        AND status IN ('SUBMITTED','MANUAL_REVIEW');
    IF FOUND THEN RETURN active; END IF;
    SELECT * INTO pol FROM compliance.manual_kyc_policies WHERE id=p_policy AND enabled;
    IF NOT FOUND THEN RAISE EXCEPTION 'intake closed' USING ERRCODE='KY503'; END IF;
    IF p_doc IS NULL OR NOT p_doc=ANY(pol.document_types) OR p_packet IS NULL OR octet_length(p_packet) NOT BETWEEN 49 AND 2300000
        THEN RAISE EXCEPTION 'invalid submission' USING ERRCODE='KY400'; END IF;
    IF EXISTS(SELECT FROM compliance.identity_verifications WHERE user_id=p_customer AND status IN
        ('REQUESTED','STARTED','IN_PROGRESS','IN_REVIEW','MANUAL_REVIEW')) THEN RAISE EXCEPTION 'open verification' USING ERRCODE='KY409'; END IF;
    IF (SELECT count(*) FROM compliance.kyc_cases WHERE user_id=p_customer AND submitted_at>now()-interval '1 day')>=3
        THEN RAISE EXCEPTION 'daily limit' USING ERRCODE='KY429'; END IF;
    INSERT INTO compliance.kyc_cases(id,user_id,status,manual_policy_id,submitted_at)
        VALUES(p_id,p_customer,'SUBMITTED',pol.id,clock_timestamp());
    INSERT INTO compliance.kyc_documents(kyc_case_id,document_type,storage_reference,verification_status,sealed_evidence)
        VALUES(p_id,p_doc,p_id::text,'SUBMITTED',p_packet);
    PERFORM kyc.apply_status(p_customer,'KYC_PENDING');
    INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id)
        VALUES('CUSTOMER',p_customer,'MANUAL_KYC_SUBMITTED','KYC_CASE',p_id);
    INSERT INTO integrations.outbox_events(aggregate_type,aggregate_id,event_type,payload)
        VALUES('compliance.kyc',p_customer,'KYC_IN_REVIEW',jsonb_build_object('verification_id',p_id));
    RETURN p_id;
END $$;

CREATE FUNCTION kyc.manual_queue(p_actor uuid,p_after uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM ledger.authenticated_operator(p_actor,'KYC_REVIEW_VIEW');
    RETURN coalesce((SELECT jsonb_agg(to_jsonb(q) ORDER BY q.id) FROM (SELECT c.id,c.user_id AS customer_id,c.status,
        c.submitted_at,p.review_checks,d.document_type, c.rejection_reason_code,
        (SELECT jsonb_agg(jsonb_build_object('decision',r.action,'reviewer_id',r.actor,'reason',r.reason,'at',r.created_at) ORDER BY r.id)
         FROM compliance.manual_kyc_reviews r WHERE r.case_id=c.id AND r.action<>'VIEW') AS history
        FROM compliance.kyc_cases c JOIN compliance.manual_kyc_policies p ON p.id=c.manual_policy_id
        JOIN compliance.kyc_documents d ON d.kyc_case_id=c.id WHERE (p_after IS NULL OR c.id>p_after) ORDER BY c.id LIMIT 50) q),'[]');
END $$;

CREATE FUNCTION kyc.manual_evidence(p_actor uuid,p_case uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE packet jsonb;
BEGIN
    PERFORM ledger.authenticated_operator(p_actor,'KYC_REVIEW_VIEW');
    SELECT jsonb_build_object('case_id',c.id,'customer',c.user_id,'public_key',encode(p.public_key,'hex'),
        'packet',encode(d.sealed_evidence,'base64')) INTO STRICT packet
        FROM compliance.kyc_cases c JOIN compliance.kyc_documents d ON d.kyc_case_id=c.id
        JOIN compliance.manual_kyc_policies p ON p.id=c.manual_policy_id WHERE c.id=p_case AND d.sealed_evidence IS NOT NULL;
    INSERT INTO compliance.manual_kyc_reviews(case_id,actor,action) VALUES(p_case,p_actor,'VIEW');
    INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id)
        VALUES('OPERATOR',p_actor,'MANUAL_KYC_EVIDENCE_ACCESSED','KYC_CASE',p_case);
    RETURN packet;
END $$;

CREATE FUNCTION kyc.manual_decision(p_actor uuid,p_case uuid,p_decision text,p_reason text,p_checks jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE c compliance.kyc_cases%ROWTYPE; prior compliance.manual_kyc_reviews%ROWTYPE; required text[]; target text; user_state text;
BEGIN
    PERFORM ledger.authenticated_operator(p_actor,'KYC_REVIEW_DECIDE');
    SELECT u.status INTO user_state FROM identity.users u JOIN compliance.kyc_cases k ON k.user_id=u.id
        WHERE k.id=p_case FOR UPDATE OF u;
    SELECT * INTO c FROM compliance.kyc_cases WHERE id=p_case AND manual_policy_id IS NOT NULL FOR UPDATE;
    IF NOT FOUND OR p_decision IS NULL OR p_decision NOT IN ('APPROVE','REJECT','CORRECTIONS','REVOKE')
        THEN RAISE EXCEPTION 'invalid review' USING ERRCODE='KY400'; END IF;
    IF p_reason IS NULL OR NOT p_reason=ANY(CASE p_decision WHEN 'APPROVE' THEN ARRAY['CHECKS_PASSED']
        WHEN 'CORRECTIONS' THEN ARRAY['UNREADABLE_DOCUMENT','SELFIE_REQUIRED','DETAILS_INCOMPLETE','DOCUMENT_EXPIRED']
        ELSE ARRAY['IDENTITY_UNVERIFIED','DOCUMENT_INVALID','COMPLIANCE_REVIEW'] END)
        THEN RAISE EXCEPTION 'invalid review reason' USING ERRCODE='KY400'; END IF;
    IF (p_decision='REVOKE' AND (c.status<>'APPROVED' OR user_state<>'KYC_APPROVED'))
        OR (p_decision<>'REVOKE' AND (c.status NOT IN ('SUBMITTED','MANUAL_REVIEW') OR user_state<>'KYC_PENDING'))
        THEN RAISE EXCEPTION 'case is not actionable' USING ERRCODE='KY409'; END IF;
    IF NOT EXISTS(SELECT FROM compliance.manual_kyc_reviews WHERE case_id=p_case AND actor=p_actor AND action='VIEW')
        THEN RAISE EXCEPTION 'review evidence first' USING ERRCODE='KY422'; END IF;
    SELECT review_checks INTO required FROM compliance.manual_kyc_policies WHERE id=c.manual_policy_id;
    IF p_checks IS NULL OR jsonb_typeof(p_checks)<>'object' OR EXISTS(
        SELECT FROM jsonb_each(p_checks) e WHERE NOT e.key=ANY(required) OR e.value NOT IN ('true','false'))
        OR (p_decision='APPROVE' AND EXISTS(SELECT FROM unnest(required) chk WHERE p_checks->chk IS DISTINCT FROM 'true'::jsonb))
        THEN RAISE EXCEPTION 'incomplete checks' USING ERRCODE='KY422'; END IF;
    SELECT * INTO prior FROM compliance.manual_kyc_reviews WHERE case_id=c.id AND action LIKE 'PROPOSE_%' ORDER BY id DESC LIMIT 1;
    IF prior.actor IS NULL OR prior.actor=p_actor OR prior.action<>'PROPOSE_'||p_decision OR prior.reason<>p_reason THEN
        INSERT INTO compliance.manual_kyc_reviews(case_id,actor,action,reason,checks)
            VALUES(c.id,p_actor,'PROPOSE_'||p_decision,p_reason,p_checks);
        INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id,reason)
            VALUES('OPERATOR',p_actor,'MANUAL_KYC_PROPOSED_'||p_decision,'KYC_CASE',c.id,p_reason);
        RETURN 'PROPOSED';
    END IF;
    target := CASE p_decision WHEN 'APPROVE' THEN 'APPROVED' WHEN 'CORRECTIONS' THEN 'INFORMATION_REQUESTED'
        WHEN 'REVOKE' THEN 'EXPIRED' ELSE 'REJECTED' END;
    UPDATE compliance.kyc_cases SET status=target,reviewer_id=p_actor,reviewed_at=clock_timestamp(),updated_at=clock_timestamp(),
        rejection_reason_code=CASE WHEN p_decision<>'APPROVE' THEN p_reason END WHERE id=c.id;
    IF p_decision='REVOKE' THEN UPDATE identity.users SET status='KYC_REQUIRED',updated_at=clock_timestamp() WHERE id=c.user_id;
    ELSE PERFORM kyc.apply_status(c.user_id,CASE WHEN p_decision='APPROVE' THEN 'KYC_APPROVED' ELSE 'KYC_REQUIRED' END); END IF;
    INSERT INTO compliance.manual_kyc_reviews(case_id,actor,action,reason,checks) VALUES(c.id,p_actor,target,p_reason,p_checks);
    INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id,reason)
        VALUES('OPERATOR',p_actor,'MANUAL_KYC_'||target,'KYC_CASE',c.id,p_reason);
    INSERT INTO integrations.outbox_events(aggregate_type,aggregate_id,event_type,payload)
        VALUES('compliance.kyc',c.user_id,CASE WHEN target='APPROVED' THEN 'KYC_APPROVED' ELSE 'KYC_DECLINED' END,
        jsonb_build_object('verification_id',c.id));
    RETURN target;
END $$;

CREATE FUNCTION admin.manual_kyc_queue(p_after uuid) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$ SELECT jsonb_build_object('items',kyc.manual_queue(admin.actor('KYC_REVIEW_VIEW'),p_after)) $$;
CREATE FUNCTION admin.manual_kyc_evidence(p_case uuid) RETURNS jsonb LANGUAGE sql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$ SELECT kyc.manual_evidence(admin.sensitive_actor('KYC_REVIEW_VIEW'),p_case) $$;
CREATE FUNCTION admin.manual_kyc_decision(p_case uuid,p_decision text,p_reason text,p_checks jsonb) RETURNS jsonb
    LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT jsonb_build_object('result',kyc.manual_decision(admin.sensitive_actor('KYC_REVIEW_DECIDE'),p_case,p_decision,p_reason,p_checks)) $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA kyc,admin FROM PUBLIC;

CREATE OR REPLACE FUNCTION kyc.request_verification(p_customer uuid)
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
    IF EXISTS(SELECT FROM compliance.kyc_cases k WHERE k.user_id=p_customer AND k.manual_policy_id IS NOT NULL
        AND k.status IN ('SUBMITTED','MANUAL_REVIEW')) THEN RAISE EXCEPTION 'manual review pending' USING ERRCODE='KY409'; END IF;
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

-- Freeze the review criteria and key for submissions already tied to a policy version.
CREATE FUNCTION compliance.protect_manual_policy() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF (to_jsonb(NEW)-'enabled') IS DISTINCT FROM (to_jsonb(OLD)-'enabled') THEN
        RAISE EXCEPTION 'install a new policy version'; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER immutable_manual_policy BEFORE UPDATE ON compliance.manual_kyc_policies FOR EACH ROW
    EXECUTE FUNCTION compliance.protect_manual_policy();
REVOKE ALL ON FUNCTION compliance.protect_manual_policy() FROM PUBLIC;

-- Owner-run disposal. Lock cases against concurrent hold changes and recheck termination.
CREATE FUNCTION compliance.dispose_manual_kyc(p_limit integer,p_authorization text) RETURNS integer
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE disposed integer;
BEGIN
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 500 OR p_authorization IS NULL
        OR length(btrim(p_authorization)) NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'invalid disposal approval'; END IF;
    WITH eligible AS MATERIALIZED (SELECT c.id FROM compliance.kyc_cases c
        JOIN compliance.manual_kyc_policies p ON p.id=c.manual_policy_id JOIN identity.users u ON u.id=c.user_id
        JOIN compliance.kyc_documents d ON d.kyc_case_id=c.id
        WHERE NOT c.legal_hold AND u.status='CLOSED' AND u.closed_at+make_interval(years=>p.retention_years)<=now()
          AND d.sealed_evidence IS NOT NULL ORDER BY c.id LIMIT p_limit FOR UPDATE OF c,u,d SKIP LOCKED),
    removed AS (UPDATE compliance.kyc_documents d SET sealed_evidence=NULL FROM eligible e WHERE e.id=d.kyc_case_id RETURNING e.id)
    INSERT INTO audit.audit_events(actor_type,action,resource_type,resource_id,reason)
        SELECT 'SYSTEM','MANUAL_KYC_EVIDENCE_DISPOSED','KYC_CASE',id,p_authorization FROM removed;
    GET DIAGNOSTICS disposed=ROW_COUNT;
    RETURN disposed;
END $$;
REVOKE ALL ON FUNCTION compliance.dispose_manual_kyc(integer,text) FROM PUBLIC;
