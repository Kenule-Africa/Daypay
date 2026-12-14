-- An explicit policy version can authorize one reviewer for ordinary decisions.
ALTER TABLE compliance.manual_kyc_policies ADD COLUMN single_reviewer_approval text
    CHECK (length(btrim(single_reviewer_approval)) BETWEEN 1 AND 200);

CREATE OR REPLACE FUNCTION kyc.manual_queue(p_actor uuid,p_after uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM ledger.authenticated_operator(p_actor,'KYC_REVIEW_VIEW');
    RETURN coalesce((SELECT jsonb_agg(to_jsonb(q) ORDER BY q.id) FROM (SELECT c.id,c.user_id AS customer_id,c.status,
        c.submitted_at,p.review_checks, (p.enabled AND p.single_reviewer_approval IS NOT NULL) AS single_reviewer,d.document_type, c.rejection_reason_code,
        (SELECT jsonb_agg(jsonb_build_object('decision',r.action,'reviewer_id',r.actor,'reason',r.reason,'at',r.created_at) ORDER BY r.id)
         FROM compliance.manual_kyc_reviews r WHERE r.case_id=c.id AND r.action<>'VIEW') AS history
        FROM compliance.kyc_cases c JOIN compliance.manual_kyc_policies p ON p.id=c.manual_policy_id
        JOIN compliance.kyc_documents d ON d.kyc_case_id=c.id WHERE (p_after IS NULL OR c.id>p_after) ORDER BY c.id LIMIT 50) q),'[]');
END $$;

CREATE OR REPLACE FUNCTION kyc.manual_decision(p_actor uuid,p_case uuid,p_decision text,p_reason text,p_checks jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE c compliance.kyc_cases%ROWTYPE; prior compliance.manual_kyc_reviews%ROWTYPE; required text[]; target text; user_state text; single_allowed boolean;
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
    SELECT review_checks, enabled AND single_reviewer_approval IS NOT NULL
        INTO required, single_allowed FROM compliance.manual_kyc_policies WHERE id=c.manual_policy_id;
    IF p_checks IS NULL OR jsonb_typeof(p_checks)<>'object' OR EXISTS(
        SELECT FROM jsonb_each(p_checks) e WHERE NOT e.key=ANY(required) OR e.value NOT IN ('true','false'))
        OR (p_decision='APPROVE' AND EXISTS(SELECT FROM unnest(required) chk WHERE p_checks->chk IS DISTINCT FROM 'true'::jsonb))
        THEN RAISE EXCEPTION 'incomplete checks' USING ERRCODE='KY422'; END IF;
    SELECT * INTO prior FROM compliance.manual_kyc_reviews WHERE case_id=c.id AND action LIKE 'PROPOSE_%' ORDER BY id DESC LIMIT 1;
    IF (p_decision='REVOKE' OR single_allowed IS NOT TRUE)
        AND (prior.actor IS NULL OR prior.actor=p_actor OR prior.action<>'PROPOSE_'||p_decision OR prior.reason<>p_reason) THEN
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
