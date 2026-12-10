-- Batch 3 account security (IMP-P3 completion): remember-me sessions,
-- authenticated password change, login activity and security notifications.
-- Forward-only: earlier authentication migrations are unchanged.
--
-- Every verifier capability keeps the existing design: SECURITY DEFINER,
-- owned by deypay_auth_owner (auth-grants.psql), executable only by
-- deypay_auth, and accepting a fresh HMAC assertion from the isolated
-- verifier. Internal helpers that reach credentials, audit history or the
-- outbox are owned by the migration administrator and executable only by
-- deypay_auth_owner, like identity.redeem_password_reset.

---------------------------------------------------------------------------
-- Remember-me (DEC-040). A release may allow persistent sessions; NULL keeps
-- them off. A persistent session ends at its own absolute deadline (the
-- remember window) but, once idle for the release's idle period, is accepted
-- again only through a token rotation (POST /api/v1/auth/refresh).
---------------------------------------------------------------------------
ALTER TABLE identity.auth_policy ADD COLUMN remember_seconds integer
    CHECK (remember_seconds IS NULL OR remember_seconds BETWEEN absolute_seconds AND 31536000);
ALTER TABLE identity.sessions ADD COLUMN persistent boolean NOT NULL DEFAULT false,
    ADD COLUMN device_label text CHECK (device_label ~ '^[A-Za-z0-9][A-Za-z0-9 .()/+-]{0,63}$');

DROP FUNCTION identity.auth_configuration(uuid,text,text);
CREATE FUNCTION identity.auth_configuration(r uuid,env text,nonce text) RETURNS TABLE(origin text,idle_seconds integer,
    absolute_seconds integer,memory_kib integer,passes integer,lanes integer,slots integer,key_check bytea,
    remember_seconds integer)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT p.origin,p.idle_seconds,p.absolute_seconds,p.memory_kib,p.passes,p.lanes,p.slots,
        auth_crypto.hmac(convert_to('ready'||chr(10)||p.id::text||chr(10)||nonce,'UTF8'),p.signing_key,'sha256'),
        p.remember_seconds
    FROM identity.auth_policy p WHERE p.id=r AND p.enabled AND p.environment=env AND nonce ~ '^[a-f0-9]{64}$'
        AND identity.auth_acl_ok() AND identity.auth_owner_ok()
$$;

DROP FUNCTION identity.auth_issue(uuid,uuid,text,text,text,text,bigint,bytea);
CREATE FUNCTION identity.auth_issue(r uuid,customer uuid,address text,fingerprint text,new_digest text,previous text,
    remember boolean,device text,issued bigint,tag bytea) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE p identity.auth_policy; fields text[]; stamp timestamptz; sid uuid; keep boolean; label text;
BEGIN
    p:=identity.auth_active(r);
    fields:=ARRAY[customer::text,identity.auth_hex(address),fingerprint,new_digest,coalesce(previous,''),
        coalesce(remember,false)::text,coalesce(device,'')];
    PERFORM identity.auth_check(p,'issue',issued,fields,tag);
    IF new_digest !~ '^[a-f0-9]{64}$' OR fingerprint !~ '^[a-f0-9]{64}$'
        OR (previous IS NOT NULL AND (previous=new_digest OR previous !~ '^[a-f0-9]{64}$')) THEN RETURN false; END IF;
    -- The device label is a coarse, self-reported description for the
    -- customer's own session list; it is never security evidence.
    label:=CASE WHEN device ~ '^[A-Za-z0-9][A-Za-z0-9 .()/+-]{0,63}$' THEN device END;
    keep:=coalesce(remember,false) AND p.remember_seconds IS NOT NULL;
    PERFORM FROM identity.users u WHERE u.id=customer AND u.email=lower(btrim(address))
        AND u.email_verified_at IS NOT NULL AND u.status=ANY(p.allowed_states) FOR SHARE;
    IF FOUND THEN
        PERFORM FROM identity.password_credentials c WHERE c.user_id=customer
            AND octet_length(c.password_hash)<=128 AND identity.auth_hex(c.password_hash)=fingerprint FOR SHARE;
    END IF;
    IF NOT FOUND THEN
        INSERT INTO audit.audit_events(actor_type,action,resource_type,resource_id)
            VALUES('SYSTEM','LOGIN_REJECTED','CUSTOMER',customer);
        RETURN false;
    END IF;
    INSERT INTO identity.auth_receipt VALUES(r,new_digest,to_timestamp(issued)+make_interval(secs=>p.assertion_seconds))
        ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN RETURN false; END IF;
    WITH retired AS (UPDATE identity.sessions SET revoked_at=greatest(created_at,clock_timestamp())
        WHERE token_hash=previous AND revoked_at IS NULL RETURNING id,user_id)
    INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id,reason)
        SELECT 'SYSTEM',user_id,'SESSION_REVOKED','SESSION',id,'LOGIN_REPLACED' FROM retired;
    -- Recheck freshness after every potentially blocking lock, before committing effects.
    PERFORM identity.auth_check(p,'issue',issued,fields,tag);
    stamp:=clock_timestamp();
    INSERT INTO identity.sessions(auth_release,user_id,token_hash,created_at,last_activity_at,expires_at,
        absolute_expires_at,persistent,device_label)
    VALUES(r,customer,new_digest,stamp,stamp,
        CASE WHEN keep THEN stamp+make_interval(secs=>p.remember_seconds) ELSE stamp+make_interval(secs=>p.idle_seconds) END,
        stamp+make_interval(secs=>CASE WHEN keep THEN p.remember_seconds ELSE p.absolute_seconds END),keep,label)
    RETURNING id INTO sid;
    INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id)
        VALUES('CUSTOMER',customer,'LOGIN_SUCCEEDED','SESSION',sid),('CUSTOMER',customer,'SESSION_ISSUED','SESSION',sid);
    RETURN true;
END $$;

CREATE OR REPLACE FUNCTION identity.auth_session(p identity.auth_policy, digest text, replacement text)
RETURNS TABLE(customer_id uuid,account_status text) LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE customer uuid; state text; selected identity.sessions; stamp timestamptz;
BEGIN
    IF digest IS NULL OR digest !~ '^[a-f0-9]{64}$' OR (replacement IS NOT NULL AND
        (replacement=digest OR replacement !~ '^[a-f0-9]{64}$')) THEN RETURN; END IF;
    SELECT s.user_id INTO customer FROM identity.sessions s WHERE s.auth_release=p.id AND s.token_hash=digest;
    IF NOT FOUND THEN RETURN; END IF;
    SELECT u.status INTO state FROM identity.users u WHERE u.id=customer AND u.email_verified_at IS NOT NULL
        AND u.status=ANY(p.allowed_states) FOR SHARE;
    IF NOT FOUND THEN RETURN; END IF;
    SELECT s.* INTO selected FROM identity.sessions s WHERE s.auth_release=p.id AND s.user_id=customer
        AND s.token_hash=digest FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;
    stamp:=clock_timestamp();
    IF selected.revoked_at IS NOT NULL OR selected.created_at>stamp OR selected.expires_at<=stamp
        OR selected.absolute_expires_at<=stamp OR (selected.refresh_required AND replacement IS NULL)
        -- An idle remembered session continues only by rotating its token.
        OR (selected.persistent AND replacement IS NULL
            AND selected.last_activity_at+make_interval(secs=>p.idle_seconds)<=stamp) THEN RETURN; END IF;
    UPDATE identity.sessions SET token_hash=coalesce(replacement,digest),refresh_required=false,last_activity_at=stamp,
        expires_at=CASE WHEN selected.persistent THEN selected.absolute_expires_at
                        ELSE least(selected.absolute_expires_at,stamp+make_interval(secs=>p.idle_seconds)) END
    WHERE id=selected.id;
    IF replacement IS NOT NULL THEN
        INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id)
        VALUES('CUSTOMER',customer,'SESSION_REFRESHED','SESSION',selected.id);
    END IF;
    RETURN QUERY SELECT customer,state;
END $$;

-- Validation also reports whether the session is remembered, so a rotation
-- re-issues a persistent cookie for the remaining remember window.
DROP FUNCTION identity.auth_validate(uuid,text,text,bigint,bytea);
CREATE FUNCTION identity.auth_validate(r uuid,digest text,replacement text,issued bigint,tag bytea)
RETURNS TABLE(customer_id uuid,account_status text,persistent boolean,absolute_expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE p identity.auth_policy; customer uuid; state text;
BEGIN
    p:=identity.auth_active(r);
    PERFORM identity.auth_check(p,'validate',issued,ARRAY[digest,coalesce(replacement,'')],tag);
    IF replacement IS NOT NULL THEN PERFORM identity.require_session_admission('refresh',true); END IF;
    SELECT a.customer_id,a.account_status INTO customer,state FROM identity.auth_session(p,digest,replacement) a;
    IF NOT FOUND THEN RETURN; END IF;
    RETURN QUERY SELECT customer,state,s.persistent,s.absolute_expires_at FROM identity.sessions s
        WHERE s.auth_release=r AND s.token_hash=coalesce(replacement,digest);
END $$;

---------------------------------------------------------------------------
-- Authenticated password change (DEC-040). The verifier reads the session
-- owner's current hash, verifies the current password with Argon2id, and
-- presents the fingerprint of the hash it checked with the new hash. The
-- change commits only if that hash is still current; every other session is
-- revoked and the caller's own session rotates to a new token. Five wrong
-- current passwords in 15 minutes pause further changes for the account.
---------------------------------------------------------------------------
CREATE FUNCTION identity.change_password_credential(customer uuid, fingerprint text, new_hash text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE stamp timestamptz := clock_timestamp(); failures bigint;
BEGIN
    SELECT count(*) INTO failures FROM audit.audit_events a
    WHERE a.resource_type='CUSTOMER' AND a.resource_id=customer AND a.action='PASSWORD_CHANGE_REJECTED'
      AND a.created_at>stamp-interval '15 minutes';
    IF failures>=5 THEN RETURN 'LIMITED'; END IF;
    IF fingerprint IS NULL OR new_hash IS NULL THEN
        INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id)
        VALUES('CUSTOMER',customer,'PASSWORD_CHANGE_REJECTED','CUSTOMER',customer);
        RETURN 'REJECTED';
    END IF;
    IF fingerprint !~ '^[a-f0-9]{64}$' OR left(new_hash,10)<>'$argon2id$' OR octet_length(new_hash)>128 THEN
        RETURN 'INVALID';
    END IF;
    UPDATE identity.password_credentials SET password_hash=new_hash,password_updated_at=stamp
    WHERE user_id=customer AND octet_length(password_hash)<=128
      AND encode(sha256(convert_to(password_hash,'UTF8')),'hex')=fingerprint
      AND password_hash<>new_hash;
    IF NOT FOUND THEN RETURN 'STALE'; END IF;
    -- Like recovery (SEC-REC-004): outstanding reset links and financial
    -- challenges end with the old password.
    UPDATE identity.verification_challenges SET revoked_at=stamp WHERE user_id=customer
      AND consumed_at IS NULL AND revoked_at IS NULL AND (challenge_type='PASSWORD_RESET' OR is_financial);
    INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id)
    VALUES('CUSTOMER',customer,'PASSWORD_CHANGED','CUSTOMER',customer);
    RETURN 'CHANGED';
END $$;

CREATE FUNCTION identity.auth_session_credential(r uuid,digest text,issued bigint,tag bytea)
RETURNS TABLE(customer_id uuid,password_hash text) LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE p identity.auth_policy; customer uuid;
BEGIN
    p:=identity.auth_active(r);
    PERFORM identity.auth_check(p,'session_credential',issued,ARRAY[digest],tag);
    SELECT a.customer_id INTO customer FROM identity.auth_session(p,digest,NULL) a;
    IF NOT FOUND THEN RETURN; END IF;
    RETURN QUERY SELECT c.user_id,c.password_hash FROM identity.password_credentials c
        WHERE c.user_id=customer AND octet_length(c.password_hash)<=128;
END $$;

-- Returns CHANGED, REJECTED (wrong current password), LIMITED, STALE (the
-- password changed meanwhile) or INVALID, with whether the caller's session is
-- remembered and its absolute deadline; no row when the session is not live.
CREATE FUNCTION identity.auth_change_password(r uuid,digest text,replacement text,fingerprint text,new_hash text,
    issued bigint,tag bytea) RETURNS TABLE(outcome text,persistent boolean,absolute_expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
#variable_conflict use_variable
DECLARE p identity.auth_policy; fields text[]; customer uuid; sid uuid; result text; stamp timestamptz;
    selected identity.sessions;
BEGIN
    p:=identity.auth_active(r);
    fields:=ARRAY[digest,coalesce(replacement,''),coalesce(fingerprint,''),identity.auth_hex(coalesce(new_hash,''))];
    PERFORM identity.auth_check(p,'change_password',issued,fields,tag);
    SELECT s.* INTO selected FROM identity.sessions s
        WHERE s.auth_release=r AND s.token_hash=digest AND s.revoked_at IS NULL;
    IF NOT FOUND THEN RETURN; END IF;
    customer:=selected.user_id; sid:=selected.id;
    IF replacement IS NULL OR replacement !~ '^[a-f0-9]{64}$' OR replacement=digest THEN
        RETURN QUERY SELECT 'INVALID'::text,selected.persistent,selected.absolute_expires_at; RETURN;
    END IF;
    PERFORM FROM identity.users u WHERE u.id=customer FOR NO KEY UPDATE;
    PERFORM FROM identity.auth_session(p,digest,NULL);
    IF NOT FOUND THEN RETURN; END IF;
    result:=identity.change_password_credential(customer,fingerprint,new_hash);
    IF result<>'CHANGED' THEN
        RETURN QUERY SELECT result,selected.persistent,selected.absolute_expires_at; RETURN;
    END IF;
    PERFORM identity.auth_check(p,'change_password',issued,fields,tag);
    stamp:=clock_timestamp();
    WITH retired AS (UPDATE identity.sessions SET revoked_at=greatest(created_at,stamp)
        WHERE user_id=customer AND revoked_at IS NULL AND id<>sid RETURNING identity.sessions.id)
    INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id,reason)
        SELECT 'CUSTOMER',customer,'SESSION_REVOKED','SESSION',id,'PASSWORD_CHANGED' FROM retired;
    UPDATE identity.sessions SET token_hash=replacement,last_activity_at=stamp WHERE id=sid;
    INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id)
        VALUES('CUSTOMER',customer,'SESSION_REFRESHED','SESSION',sid);
    RETURN QUERY SELECT 'CHANGED'::text,selected.persistent,selected.absolute_expires_at;
END $$;

---------------------------------------------------------------------------
-- Login activity: the account's own sign-ins, refused sign-ins, password
-- events and session endings of the last 90 days, newest first. No address,
-- token or hash is ever returned; the device is the coarse session label.
---------------------------------------------------------------------------
CREATE FUNCTION identity.security_activity(customer uuid, current_session uuid)
RETURNS TABLE(occurred_at timestamptz, activity text, detail text, device text, is_current boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT a.created_at, a.action,
           CASE WHEN a.action='SESSION_REVOKED' THEN a.reason END,
           s.device_label, s.id IS NOT DISTINCT FROM current_session AND s.id IS NOT NULL
    FROM audit.audit_events a
    LEFT JOIN identity.sessions s ON a.resource_type='SESSION' AND s.id=a.resource_id
    WHERE a.created_at>clock_timestamp()-interval '90 days'
      AND a.action IN ('LOGIN_SUCCEEDED','LOGIN_REJECTED','PASSWORD_CHANGED','PASSWORD_CHANGE_REJECTED',
                       'PASSWORD_RESET_COMPLETED','SESSION_REVOKED')
      AND ((a.resource_type='CUSTOMER' AND a.resource_id=customer)
           OR (a.resource_type='SESSION' AND s.user_id=customer))
      AND NOT (a.action='SESSION_REVOKED' AND a.reason IN ('LOGIN_REPLACED','RELEASE_RETIRED','AUTHORITY_UPGRADE'))
    ORDER BY a.created_at DESC, a.id DESC
    LIMIT 50
$$;

CREATE FUNCTION identity.auth_security_activity(r uuid,digest text,issued bigint,tag bytea)
RETURNS TABLE(occurred_at timestamptz,activity text,detail text,device text,is_current boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE p identity.auth_policy; customer uuid; sid uuid;
BEGIN
    p:=identity.auth_active(r);
    PERFORM identity.auth_check(p,'security_activity',issued,ARRAY[digest],tag);
    PERFORM identity.require_session_admission('session_list',true);
    SELECT a.customer_id INTO customer FROM identity.auth_session(p,digest,NULL) a;
    IF NOT FOUND THEN RETURN; END IF;
    SELECT s.id INTO sid FROM identity.sessions s WHERE s.auth_release=r AND s.token_hash=digest;
    RETURN QUERY SELECT * FROM identity.security_activity(customer,sid);
END $$;

-- Session listing also reports whether a session is remembered and its
-- coarse device label.
DROP FUNCTION identity.auth_list_sessions(uuid,text,bigint,bytea);
CREATE FUNCTION identity.auth_list_sessions(r uuid, digest text, issued bigint, tag bytea)
RETURNS TABLE(session_id uuid,is_current boolean,created_at timestamptz,expires_at timestamptz,
    last_active_at timestamptz,persistent boolean,device text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE p identity.auth_policy; customer uuid; stamp timestamptz;
BEGIN
    p:=identity.auth_active(r);
    PERFORM identity.auth_check(p,'list_sessions',issued,ARRAY[digest],tag);
    PERFORM identity.require_session_admission('session_list',true);
    SELECT a.customer_id INTO customer FROM identity.auth_session(p,digest,NULL) a;
    IF NOT FOUND THEN RETURN; END IF;
    stamp:=clock_timestamp();
    RETURN QUERY SELECT s.id,s.token_hash=digest,s.created_at,least(s.expires_at,s.absolute_expires_at),
            s.last_activity_at,s.persistent,s.device_label
        FROM identity.sessions s WHERE s.auth_release=r AND s.user_id=customer AND s.revoked_at IS NULL
        AND s.created_at<=stamp AND least(s.expires_at,s.absolute_expires_at)>stamp
        ORDER BY s.created_at DESC,s.id;
END $$;

DO $$ DECLARE routine regprocedure;
BEGIN
    FOR routine IN SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace='identity'::regnamespace
        AND (left(p.proname,5)='auth_' OR p.proname IN ('change_password_credential','security_activity'))
    LOOP
        EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC',routine);
    END LOOP;
END $$;

-- Preserve every ownership, search-path and privilege check. The verifier's
-- allowlist gains the password change, its credential read and login
-- activity; neither runtime role reaches the internal helpers.
CREATE OR REPLACE FUNCTION identity.auth_acl_ok() RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT (SELECT count(*)=2 AND bool_and(NOT(rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls))
        FROM pg_roles WHERE rolname IN ('deypay_auth','deypay_app'))
    AND NOT pg_has_role('deypay_app','deypay_auth','MEMBER')
    AND NOT pg_has_role('deypay_auth','deypay_app','MEMBER')
    AND NOT EXISTS (SELECT FROM (VALUES ('deypay_app'),('deypay_auth')) roles(who)
        CROSS JOIN (VALUES ('identity.auth_policy'),('identity.auth_window'),('identity.auth_identifier_window'),
            ('identity.auth_receipt'),('identity.password_credentials')) tables(rel)
        WHERE has_any_column_privilege(who,rel,'SELECT,INSERT,UPDATE')
           OR has_table_privilege(who,rel,'DELETE,TRUNCATE,TRIGGER'))
    AND NOT EXISTS (SELECT FROM (VALUES ('deypay_app'),('deypay_auth')) roles(who)
        WHERE has_column_privilege(who,'identity.sessions','token_hash','SELECT')
            OR has_column_privilege(who,'identity.sessions','logout_previous_digest','SELECT')
            OR has_any_column_privilege(who,'identity.sessions','INSERT,UPDATE')
            OR has_table_privilege(who,'identity.sessions','DELETE,TRUNCATE,TRIGGER')
            OR has_any_column_privilege(who,'identity.users','UPDATE')
            OR has_schema_privilege(who,'identity','CREATE') OR has_schema_privilege(who,'auth_crypto','CREATE')
            OR has_function_privilege(who,'identity.enqueue_password_reset(uuid,text[],integer,integer)','EXECUTE')
            OR has_function_privilege(who,'identity.redeem_password_reset(uuid,text,text,integer,text[])','EXECUTE')
            OR has_function_privilege(who,'identity.change_password_credential(uuid,text,text)','EXECUTE')
            OR has_function_privilege(who,'identity.security_activity(uuid,uuid)','EXECUTE'))
    AND to_regprocedure('identity.auth_logout(uuid,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_list_sessions(uuid,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_revoke_session(uuid,text,uuid,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_request_reset(uuid,text,integer,integer,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_reset_password(uuid,uuid,text,text,integer,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_session_credential(uuid,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_change_password(uuid,text,text,text,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_security_activity(uuid,text,bigint,bytea)') IS NOT NULL
    AND (SELECT bool_and(
        pr.proowner=(SELECT relowner FROM pg_class WHERE oid='identity.auth_policy'::regclass)
        AND pr.proconfig @> ARRAY['search_path=pg_catalog, pg_temp']
        AND NOT EXISTS (SELECT FROM aclexplode(coalesce(pr.proacl,acldefault('f',pr.proowner))) a
            WHERE a.grantee=0 AND a.privilege_type='EXECUTE')
        AND has_function_privilege('deypay_auth',pr.oid,'EXECUTE') =
            (pr.proname IN ('auth_admit','auth_ready','auth_configuration','auth_credential','auth_reject','auth_issue',
                'auth_validate','auth_logout','auth_list_sessions','auth_revoke_session','auth_request_reset',
                'auth_reset_password','auth_session_credential','auth_change_password','auth_security_activity'))
        AND has_function_privilege('deypay_app',pr.oid,'EXECUTE') = (pr.proname IN ('auth_reader_ready','auth_principal')))
        FROM pg_proc pr WHERE pr.pronamespace='identity'::regnamespace
        AND (left(pr.proname,5)='auth_' OR pr.proname='protect_auth_audit'))
$$;

---------------------------------------------------------------------------
-- Security notifications (DEC-041). Each security-relevant audit event of a
-- customer is published to the outbox as an 'identity.security' event in the
-- same transaction; the notification projector turns it into a required
-- in-app notice and email. Email delivery never decides or reverses the event.
---------------------------------------------------------------------------
CREATE FUNCTION identity.publish_security_event() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE customer uuid; kind text; data jsonb := '{}';
BEGIN
    IF NEW.action='LOGIN_SUCCEEDED' THEN
        SELECT s.user_id, jsonb_build_object('device', s.device_label, 'remembered', s.persistent)
          INTO customer, data FROM identity.sessions s WHERE s.id=NEW.resource_id;
        kind:='SIGN_IN';
    ELSIF NEW.action IN ('PASSWORD_CHANGED','PASSWORD_RESET_COMPLETED') AND NEW.resource_type='CUSTOMER' THEN
        customer:=NEW.resource_id; kind:=NEW.action;
    ELSIF NEW.action='SESSION_REVOKED' AND NEW.reason='CUSTOMER_REVOKED' THEN
        SELECT s.user_id, jsonb_build_object('device', s.device_label)
          INTO customer, data FROM identity.sessions s WHERE s.id=NEW.resource_id;
        kind:='SESSION_ENDED';
    ELSIF NEW.action='PASSWORD_RESET_ATTEMPTS_EXHAUSTED' AND NEW.resource_type='CUSTOMER' THEN
        customer:=NEW.resource_id; kind:='RESET_LINK_LOCKED';
    END IF;
    IF customer IS NOT NULL AND kind IS NOT NULL THEN
        INSERT INTO integrations.outbox_events(aggregate_id,aggregate_type,event_type,payload)
        VALUES(customer,'identity.security',kind,jsonb_strip_nulls(data));
    END IF;
    RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION identity.publish_security_event() FROM PUBLIC;
CREATE TRIGGER publish_security_event AFTER INSERT ON audit.audit_events FOR EACH ROW
    WHEN (NEW.action IN ('LOGIN_SUCCEEDED','PASSWORD_CHANGED','PASSWORD_RESET_COMPLETED','SESSION_REVOKED',
        'PASSWORD_RESET_ATTEMPTS_EXHAUSTED'))
    EXECUTE FUNCTION identity.publish_security_event();
