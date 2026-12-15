-- DEC-055 Transaction PIN. Every customer confirmation of a money movement
-- (DeyPay transfer, crypto withdrawal, conversion, naira cash-out and bank
-- payment) presents a 4-digit transaction PIN in addition to the live session.
-- Forward-only: earlier authentication migrations are unchanged.
--
-- The design follows account security (202612090300):
-- * Only the isolated verifier (deypay_auth) handles a PIN. It stores an
--   Argon2id hash, never the PIN, and checks a PIN itself.
-- * Verifier capabilities are identity.auth_* functions owned by
--   deypay_auth_owner (auth-grants.psql) that accept a fresh HMAC assertion
--   and resolve the account from the session digest.
-- * Rows are reached only through internal helpers owned by the migration
--   administrator and executable only by deypay_auth_owner.
-- * Each guess is charged before the verifier checks it, so parallel
--   guesses cannot exceed the limit: after five wrong PINs in a row the PIN
--   pauses for 30 minutes.
-- * A forgotten PIN is replaced with a 6-digit code emailed to the account's
--   verified address by the reset-email worker; PostgreSQL stores only the
--   code's digest, the code works once, for 10 minutes, for 5 guesses.

CREATE TABLE identity.transaction_pins (
    user_id uuid PRIMARY KEY REFERENCES identity.users,
    pin_hash text NOT NULL CHECK (left(pin_hash,10)='$argon2id$' AND octet_length(pin_hash)<=128),
    failed_attempts integer NOT NULL DEFAULT 0 CHECK (failed_attempts BETWEEN 0 AND 5),
    locked_until timestamptz,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
REVOKE ALL ON identity.transaction_pins FROM PUBLIC;

CREATE INDEX transaction_pin_reset_challenges ON identity.verification_challenges(user_id, created_at DESC)
    WHERE challenge_type='TRANSACTION_PIN_RESET' AND consumed_at IS NULL AND revoked_at IS NULL;
CREATE INDEX transaction_pin_reset_intents ON integrations.outbox_events(aggregate_id, created_at DESC, id)
    WHERE event_type='TRANSACTION_PIN_RESET_REQUESTED' AND aggregate_type='CUSTOMER';

---------------------------------------------------------------------------
-- Internal helpers (owner: migration administrator; EXECUTE: deypay_auth_owner).
---------------------------------------------------------------------------

-- Whether the account has a PIN and, while it is paused, until when.
CREATE FUNCTION identity.transaction_pin_state(customer uuid)
RETURNS TABLE(configured boolean, locked_until timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT EXISTS (SELECT FROM identity.transaction_pins t WHERE t.user_id=customer),
        (SELECT t.locked_until FROM identity.transaction_pins t
          WHERE t.user_id=customer AND t.locked_until>clock_timestamp())
$$;

-- Charges one guess and returns the hash to check it against. Outcomes:
-- READY (with the hash and the guesses left after this one), LOCKED (with
-- the time the pause ends) or MISSING (no PIN yet).
CREATE FUNCTION identity.transaction_pin_attempt(customer uuid)
RETURNS TABLE(outcome text, pin_hash text, remaining integer, locked_until timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
#variable_conflict use_column
DECLARE pin identity.transaction_pins; stamp timestamptz := clock_timestamp(); failed integer; pause timestamptz;
BEGIN
    SELECT * INTO pin FROM identity.transaction_pins t WHERE t.user_id=customer FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'MISSING'::text, NULL::text, 0, NULL::timestamptz; RETURN;
    END IF;
    IF pin.locked_until>stamp THEN
        RETURN QUERY SELECT 'LOCKED'::text, NULL::text, 0, pin.locked_until; RETURN;
    END IF;
    -- A pause that has ended starts a fresh run of five guesses.
    failed := CASE WHEN pin.locked_until IS NOT NULL THEN 0 ELSE pin.failed_attempts END + 1;
    pause := CASE WHEN failed>=5 THEN stamp+interval '30 minutes' END;
    UPDATE identity.transaction_pins t SET failed_attempts=failed, locked_until=pause WHERE t.user_id=customer;
    IF pause IS NOT NULL THEN
        INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id)
        VALUES('CUSTOMER',customer,'TRANSACTION_PIN_LOCKED','CUSTOMER',customer);
    END IF;
    RETURN QUERY SELECT 'READY'::text, pin.pin_hash, 5-failed, pause;
END $$;

-- The verifier matched the PIN against the hash with this fingerprint:
-- the charged guess is refunded and the run of wrong guesses ends.
CREATE FUNCTION identity.transaction_pin_accept(customer uuid, fingerprint text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF fingerprint !~ '^[a-f0-9]{64}$' THEN RETURN false; END IF;
    UPDATE identity.transaction_pins SET failed_attempts=0, locked_until=NULL
    WHERE user_id=customer AND encode(sha256(convert_to(pin_hash,'UTF8')),'hex')=fingerprint;
    RETURN FOUND;
END $$;

-- Creates the first PIN (no fingerprint) or replaces the PIN whose hash the
-- verifier just checked (its fingerprint). Returns SET, CHANGED, EXISTS (a
-- PIN already exists), STALE (the PIN changed meanwhile) or INVALID.
CREATE FUNCTION identity.store_transaction_pin(customer uuid, fingerprint text, new_hash text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE stamp timestamptz := clock_timestamp();
BEGIN
    IF left(new_hash,10)<>'$argon2id$' OR octet_length(new_hash)>128
       OR (fingerprint IS NOT NULL AND fingerprint !~ '^[a-f0-9]{64}$') THEN RETURN 'INVALID'; END IF;
    IF fingerprint IS NULL THEN
        INSERT INTO identity.transaction_pins(user_id,pin_hash,created_at,updated_at)
        VALUES(customer,new_hash,stamp,stamp) ON CONFLICT (user_id) DO NOTHING;
        IF NOT FOUND THEN RETURN 'EXISTS'; END IF;
        INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id)
        VALUES('CUSTOMER',customer,'TRANSACTION_PIN_SET','CUSTOMER',customer);
        RETURN 'SET';
    END IF;
    UPDATE identity.transaction_pins SET pin_hash=new_hash, failed_attempts=0, locked_until=NULL, updated_at=stamp
    WHERE user_id=customer AND encode(sha256(convert_to(pin_hash,'UTF8')),'hex')=fingerprint AND pin_hash<>new_hash;
    IF NOT FOUND THEN RETURN 'STALE'; END IF;
    -- A pending reset code ends with the PIN it was meant to replace.
    UPDATE identity.verification_challenges SET revoked_at=stamp WHERE user_id=customer
      AND challenge_type='TRANSACTION_PIN_RESET' AND consumed_at IS NULL AND revoked_at IS NULL;
    INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id)
    VALUES('CUSTOMER',customer,'TRANSACTION_PIN_CHANGED','CUSTOMER',customer);
    RETURN 'CHANGED';
END $$;

-- Queues a reset-code email for an account with a PIN. Applies the
-- per-account cooldown and hourly cap and supersedes outstanding codes.
-- Returns QUEUED, THROTTLED, NOT_SET or INELIGIBLE.
CREATE FUNCTION identity.enqueue_transaction_pin_reset(customer uuid, allowed text[], cooldown integer, hourly integer)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE stamp timestamptz; recent bigint; latest timestamptz; event_id uuid; address text;
BEGIN
    IF cooldown NOT BETWEEN 1 AND 86400 OR hourly NOT BETWEEN 1 AND 100 OR cardinality(allowed)=0 THEN
        RETURN 'INELIGIBLE';
    END IF;
    SELECT u.email INTO address FROM identity.users u WHERE u.id=customer AND u.email_verified_at IS NOT NULL
        AND u.status=ANY(allowed) FOR NO KEY UPDATE;
    IF NOT FOUND THEN RETURN 'INELIGIBLE'; END IF;
    IF NOT EXISTS (SELECT FROM identity.transaction_pins t WHERE t.user_id=customer) THEN RETURN 'NOT_SET'; END IF;
    stamp := clock_timestamp();
    SELECT count(*) FILTER(WHERE created_at > stamp-interval '1 hour'),max(created_at)
      INTO recent,latest FROM integrations.outbox_events WHERE aggregate_id=customer AND aggregate_type='CUSTOMER'
      AND event_type='TRANSACTION_PIN_RESET_REQUESTED' AND created_at>=stamp-interval '1 day';
    IF latest>stamp-make_interval(secs=>cooldown) OR recent>=hourly THEN RETURN 'THROTTLED'; END IF;
    UPDATE identity.verification_challenges SET revoked_at=stamp WHERE user_id=customer
      AND challenge_type='TRANSACTION_PIN_RESET' AND consumed_at IS NULL AND revoked_at IS NULL;
    INSERT INTO integrations.outbox_events(aggregate_id,aggregate_type,event_type,payload,created_at)
      VALUES(customer,'CUSTOMER','TRANSACTION_PIN_RESET_REQUESTED',
        jsonb_build_object('address_digest',encode(sha256(convert_to(address,'UTF8')),'hex')),stamp)
      RETURNING id INTO event_id;
    INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id,correlation_id)
      VALUES('CUSTOMER',customer,'TRANSACTION_PIN_RESET_REQUESTED','CUSTOMER',customer,event_id);
    RETURN 'QUEUED';
END $$;

-- Redeems the account's newest reset code and sets the new PIN. A wrong code
-- spends one guess; the last guess ends the code. Returns RESET, REJECTED
-- (wrong code, guesses remain), EXPIRED (no usable code) or INVALID.
CREATE FUNCTION identity.redeem_transaction_pin_reset(customer uuid, code text, new_hash text, max_guesses integer)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE u identity.users; c identity.verification_challenges; stamp timestamptz; digest text;
BEGIN
    IF max_guesses NOT BETWEEN 1 AND 20 OR code !~ '^[0-9]{6}$' OR left(new_hash,10)<>'$argon2id$'
       OR octet_length(new_hash)>128 THEN RETURN 'INVALID'; END IF;
    SELECT * INTO u FROM identity.users WHERE id=customer AND email_verified_at IS NOT NULL FOR NO KEY UPDATE;
    IF NOT FOUND THEN RETURN 'EXPIRED'; END IF;
    SELECT * INTO c FROM identity.verification_challenges WHERE user_id=customer
      AND challenge_type='TRANSACTION_PIN_RESET' AND consumed_at IS NULL AND revoked_at IS NULL
      ORDER BY created_at DESC, id DESC LIMIT 1 FOR UPDATE;
    stamp := clock_timestamp();
    IF NOT FOUND OR c.destination IS DISTINCT FROM u.email OR stamp>=c.expires_at
       OR c.attempt_count>=max_guesses THEN RETURN 'EXPIRED'; END IF;
    -- Matches the worker's digest: SHA-256 of the domain, the challenge id and the code.
    digest := encode(sha256(convert_to('DEYPAY/transaction-pin-reset/v1'||chr(10)||c.id::text||chr(10)||code,'UTF8')),'hex');
    IF c.code_hash IS DISTINCT FROM digest THEN
        UPDATE identity.verification_challenges SET attempt_count=attempt_count+1,
            revoked_at=CASE WHEN attempt_count+1>=max_guesses THEN stamp END
        WHERE id=c.id;
        INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id)
        VALUES('CUSTOMER',customer,'TRANSACTION_PIN_RESET_REJECTED','CUSTOMER',customer);
        RETURN CASE WHEN c.attempt_count+1>=max_guesses THEN 'EXPIRED' ELSE 'REJECTED' END;
    END IF;
    UPDATE identity.verification_challenges SET consumed_at=stamp WHERE id=c.id;
    INSERT INTO identity.transaction_pins(user_id,pin_hash,created_at,updated_at) VALUES(customer,new_hash,stamp,stamp)
    ON CONFLICT (user_id) DO UPDATE SET pin_hash=EXCLUDED.pin_hash, failed_attempts=0, locked_until=NULL,
        updated_at=EXCLUDED.updated_at;
    INSERT INTO audit.audit_events(actor_type,actor_id,action,resource_type,resource_id)
    VALUES('CUSTOMER',customer,'TRANSACTION_PIN_RESET_COMPLETED','CUSTOMER',customer);
    RETURN 'RESET';
END $$;

---------------------------------------------------------------------------
-- Verifier capabilities (owner: deypay_auth_owner; EXECUTE: deypay_auth).
---------------------------------------------------------------------------

CREATE FUNCTION identity.auth_pin_status(r uuid, digest text, issued bigint, tag bytea)
RETURNS TABLE(configured boolean, locked_until timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE p identity.auth_policy; customer uuid;
BEGIN
    p:=identity.auth_active(r);
    PERFORM identity.auth_check(p,'pin_status',issued,ARRAY[digest],tag);
    SELECT a.customer_id INTO customer FROM identity.auth_session(p,digest,NULL) a;
    IF NOT FOUND THEN RETURN; END IF;
    RETURN QUERY SELECT * FROM identity.transaction_pin_state(customer);
END $$;

CREATE FUNCTION identity.auth_pin_attempt(r uuid, digest text, issued bigint, tag bytea)
RETURNS TABLE(outcome text, pin_hash text, remaining integer, locked_until timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE p identity.auth_policy; customer uuid;
BEGIN
    p:=identity.auth_active(r);
    PERFORM identity.auth_check(p,'pin_attempt',issued,ARRAY[digest],tag);
    SELECT a.customer_id INTO customer FROM identity.auth_session(p,digest,NULL) a;
    IF NOT FOUND THEN RETURN; END IF;
    PERFORM identity.auth_check(p,'pin_attempt',issued,ARRAY[digest],tag);
    RETURN QUERY SELECT * FROM identity.transaction_pin_attempt(customer);
END $$;

CREATE FUNCTION identity.auth_pin_accept(r uuid, digest text, fingerprint text, issued bigint, tag bytea)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE p identity.auth_policy; customer uuid;
BEGIN
    p:=identity.auth_active(r);
    PERFORM identity.auth_check(p,'pin_accept',issued,ARRAY[digest,coalesce(fingerprint,'')],tag);
    SELECT a.customer_id INTO customer FROM identity.auth_session(p,digest,NULL) a;
    IF NOT FOUND THEN RETURN false; END IF;
    RETURN identity.transaction_pin_accept(customer,fingerprint);
END $$;

CREATE FUNCTION identity.auth_set_pin(r uuid, digest text, fingerprint text, new_hash text, issued bigint, tag bytea)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE p identity.auth_policy; fields text[]; customer uuid; result text;
BEGIN
    p:=identity.auth_active(r);
    fields:=ARRAY[digest,coalesce(fingerprint,''),identity.auth_hex(coalesce(new_hash,''))];
    PERFORM identity.auth_check(p,'set_pin',issued,fields,tag);
    SELECT a.customer_id INTO customer FROM identity.auth_session(p,digest,NULL) a;
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM identity.auth_check(p,'set_pin',issued,fields,tag);
    result:=identity.store_transaction_pin(customer,fingerprint,new_hash);
    RETURN result;
END $$;

CREATE FUNCTION identity.auth_request_pin_reset(r uuid, digest text, cooldown integer, hourly integer,
    issued bigint, tag bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE p identity.auth_policy; customer uuid;
BEGIN
    p:=identity.auth_active(r);
    PERFORM identity.auth_check(p,'request_pin_reset',issued,ARRAY[digest,cooldown::text,hourly::text],tag);
    SELECT a.customer_id INTO customer FROM identity.auth_session(p,digest,NULL) a;
    IF NOT FOUND THEN RETURN NULL; END IF;
    RETURN identity.enqueue_transaction_pin_reset(customer,p.allowed_states,cooldown,hourly);
END $$;

CREATE FUNCTION identity.auth_reset_pin(r uuid, digest text, code text, new_hash text, guesses integer,
    issued bigint, tag bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE p identity.auth_policy; fields text[]; customer uuid;
BEGIN
    p:=identity.auth_active(r);
    fields:=ARRAY[digest,coalesce(code,''),identity.auth_hex(coalesce(new_hash,'')),guesses::text];
    PERFORM identity.auth_check(p,'reset_pin',issued,fields,tag);
    SELECT a.customer_id INTO customer FROM identity.auth_session(p,digest,NULL) a;
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM identity.auth_check(p,'reset_pin',issued,fields,tag);
    RETURN identity.redeem_transaction_pin_reset(customer,code,new_hash,guesses);
END $$;

---------------------------------------------------------------------------
-- Reset-code emails: leased worker operations mirroring the password-reset
-- email functions. Codes and reset links share the security sender and its
-- provider rate limit. Only the worker contacts the provider; only the
-- code's digest is stored.
---------------------------------------------------------------------------
CREATE INDEX transaction_pin_reset_email_retry_after ON integrations.jobs(available_at)
    WHERE job_type='TRANSACTION_PIN_RESET_EMAIL' AND last_error='RATE_LIMITED';

CREATE FUNCTION integrations.dispatch_transaction_pin_reset_email(max_tries integer) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    WITH picked AS (SELECT id FROM integrations.outbox_events WHERE status='PENDING'
      AND aggregate_type='CUSTOMER' AND event_type='TRANSACTION_PIN_RESET_REQUESTED'
      AND max_tries BETWEEN 1 AND 20 ORDER BY created_at,id LIMIT 1 FOR UPDATE SKIP LOCKED),
    published AS (UPDATE integrations.outbox_events e SET status='PUBLISHED',published_at=clock_timestamp()
      FROM picked WHERE e.id=picked.id RETURNING e.id)
    INSERT INTO integrations.jobs(id,job_type,execution_key,outbox_event_id,payload,max_attempts,available_at)
      SELECT id,'TRANSACTION_PIN_RESET_EMAIL',id::text,id,'{}',max_tries,clock_timestamp() FROM published;
$$;

CREATE FUNCTION integrations.claim_transaction_pin_reset_email(wanted_scope text, ttl integer, lease_seconds integer)
RETURNS TABLE(message_id uuid, lease uuid, customer uuid, address text, expiry bigint, attempt integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE j integrations.jobs; e integrations.outbox_events; u identity.users; c identity.verification_challenges;
    stamp timestamptz; until_epoch bigint; failure text;
BEGIN
    IF ttl NOT BETWEEN 60 AND 3600 OR lease_seconds NOT BETWEEN 10 AND 180 THEN RETURN; END IF;
    IF EXISTS (SELECT FROM integrations.jobs WHERE job_type IN ('TRANSACTION_PIN_RESET_EMAIL','RESET_PASSWORD_EMAIL',
        'VERIFY_EMAIL') AND last_error='RATE_LIMITED' AND available_at>clock_timestamp()) THEN RETURN; END IF;
    SELECT * INTO j FROM integrations.jobs WHERE job_type='TRANSACTION_PIN_RESET_EMAIL' AND
      ((status='PENDING' AND available_at<=clock_timestamp()) OR (status='RUNNING' AND locked_until<=clock_timestamp()))
      AND NOT EXISTS (SELECT FROM integrations.outbox_events intent JOIN customers.email_verification_eligibility eligibility
          ON eligibility.user_id=intent.aggregate_id WHERE intent.id=jobs.outbox_event_id AND eligibility.scope<>wanted_scope)
      ORDER BY available_at,id LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN RETURN; END IF;
    SELECT * INTO STRICT e FROM integrations.outbox_events WHERE id=j.outbox_event_id;
    SELECT owner.* INTO u FROM identity.users owner JOIN customers.email_verification_eligibility r ON r.user_id=owner.id
      WHERE owner.id=e.aggregate_id AND r.scope=wanted_scope FOR NO KEY UPDATE OF owner;
    SELECT * INTO c FROM identity.verification_challenges WHERE id=e.id;
    stamp := clock_timestamp();
    until_epoch := coalesce((j.payload->>'expiry')::bigint, floor(extract(epoch FROM stamp))::bigint+ttl);
    IF j.attempts>=j.max_attempts THEN failure:='RETRY_EXHAUSTED';
    ELSIF u.id IS NULL OR u.email_verified_at IS NULL
      OR u.status NOT IN ('CONTACT_VERIFIED','KYC_REQUIRED','KYC_PENDING','KYC_APPROVED')
      OR e.payload->>'address_digest' IS DISTINCT FROM encode(sha256(convert_to(u.email,'UTF8')),'hex')
      OR c.consumed_at IS NOT NULL OR c.revoked_at IS NOT NULL OR until_epoch<=extract(epoch FROM stamp)
      OR EXISTS (SELECT FROM integrations.outbox_events newer WHERE newer.aggregate_type='CUSTOMER'
        AND newer.aggregate_id=e.aggregate_id AND newer.event_type=e.event_type
        AND (newer.created_at,newer.id)>(e.created_at,e.id)) THEN failure:='INELIGIBLE';
    END IF;
    IF failure IS NOT NULL THEN
        UPDATE integrations.jobs SET status='DEAD_LETTER',last_error=failure,lease_token=NULL,locked_until=NULL WHERE id=j.id;
        RETURN;
    END IF;
    UPDATE integrations.jobs SET status='RUNNING',attempts=attempts+1,lease_token=gen_random_uuid(),
      locked_until=stamp+make_interval(secs=>lease_seconds),payload=payload||jsonb_build_object('expiry',until_epoch)
      WHERE id=j.id RETURNING * INTO j;
    RETURN QUERY SELECT j.id,j.lease_token,u.id,u.email,until_epoch,j.attempts;
END $$;

-- Called in the claim transaction before I/O. Only the digest and the expiry survive a crash.
CREATE FUNCTION integrations.prepare_transaction_pin_reset_email(msg uuid, ownership uuid, digest_hex text, fingerprint text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE j integrations.jobs; u identity.users;
BEGIN
    SELECT * INTO j FROM integrations.jobs WHERE id=msg AND job_type='TRANSACTION_PIN_RESET_EMAIL' AND status='RUNNING'
      AND lease_token=ownership FOR UPDATE;
    IF NOT FOUND OR digest_hex !~ '^[0-9a-f]{64}$' OR fingerprint !~ '^[0-9a-f]{64}$' THEN RETURN false; END IF;
    IF j.payload ? 'fingerprint' THEN RETURN j.payload->>'fingerprint'=fingerprint; END IF;
    SELECT owner.* INTO STRICT u FROM identity.users owner JOIN integrations.outbox_events e ON e.aggregate_id=owner.id WHERE e.id=msg;
    INSERT INTO identity.verification_challenges(id,user_id,challenge_type,destination,code_hash,expires_at)
      VALUES(msg,u.id,'TRANSACTION_PIN_RESET',u.email,digest_hex,to_timestamp((j.payload->>'expiry')::bigint));
    UPDATE integrations.jobs SET payload=payload||jsonb_build_object('fingerprint',fingerprint) WHERE id=msg;
    RETURN true;
END $$;

CREATE FUNCTION integrations.finish_transaction_pin_reset_email(msg uuid, ownership uuid, outcome text,
    delay_seconds bigint, receipt uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE j integrations.jobs;
BEGIN
    IF outcome IS NULL OR delay_seconds IS NULL OR (receipt IS NOT NULL AND outcome <> 'ACCEPTED')
      OR outcome NOT IN ('ACCEPTED','TRANSIENT','RATE_LIMITED','PERMANENT','MESSAGE_CHANGED','INVALID_ADDRESS')
      OR delay_seconds NOT BETWEEN 0 AND 86400 THEN RETURN false; END IF;
    UPDATE integrations.jobs SET
      status=CASE WHEN outcome='ACCEPTED' THEN 'SUCCEEDED'
        WHEN outcome IN ('TRANSIENT','RATE_LIMITED') AND attempts<max_attempts
         AND (payload->>'expiry')::bigint>extract(epoch FROM clock_timestamp())+delay_seconds THEN 'PENDING'
        ELSE 'DEAD_LETTER' END,
      available_at=clock_timestamp()+make_interval(secs=>delay_seconds::integer),lease_token=NULL,locked_until=NULL,
      payload=CASE WHEN receipt IS NULL THEN payload ELSE payload||jsonb_build_object('provider_message_id',receipt) END,
      last_error=CASE WHEN outcome<>'ACCEPTED' THEN outcome END
      WHERE id=msg AND job_type='TRANSACTION_PIN_RESET_EMAIL' AND status='RUNNING' AND lease_token=ownership
      RETURNING * INTO j;
    IF NOT FOUND THEN RETURN false; END IF;
    IF j.status IN ('SUCCEEDED','DEAD_LETTER') THEN
        INSERT INTO audit.audit_events(actor_type,action,resource_type,resource_id,correlation_id)
          VALUES('SYSTEM',CASE WHEN j.status='SUCCEEDED' THEN 'TRANSACTION_PIN_RESET_EMAIL_ACCEPTED'
            ELSE 'TRANSACTION_PIN_RESET_EMAIL_FAILED' END,'EMAIL_DELIVERY',msg,msg);
    END IF;
    RETURN true;
END $$;

ALTER FUNCTION identity.transaction_pin_state(uuid) STRICT;
ALTER FUNCTION identity.transaction_pin_attempt(uuid) STRICT;
ALTER FUNCTION identity.transaction_pin_accept(uuid,text) STRICT;
ALTER FUNCTION identity.enqueue_transaction_pin_reset(uuid,text[],integer,integer) STRICT;
ALTER FUNCTION identity.redeem_transaction_pin_reset(uuid,text,text,integer) STRICT;
ALTER FUNCTION integrations.dispatch_transaction_pin_reset_email(integer) STRICT;
ALTER FUNCTION integrations.claim_transaction_pin_reset_email(text,integer,integer) STRICT;
ALTER FUNCTION integrations.prepare_transaction_pin_reset_email(uuid,uuid,text,text) STRICT;

REVOKE ALL ON FUNCTION identity.transaction_pin_state(uuid), identity.transaction_pin_attempt(uuid),
    identity.transaction_pin_accept(uuid,text), identity.store_transaction_pin(uuid,text,text),
    identity.enqueue_transaction_pin_reset(uuid,text[],integer,integer),
    identity.redeem_transaction_pin_reset(uuid,text,text,integer),
    identity.auth_pin_status(uuid,text,bigint,bytea), identity.auth_pin_attempt(uuid,text,bigint,bytea),
    identity.auth_pin_accept(uuid,text,text,bigint,bytea), identity.auth_set_pin(uuid,text,text,text,bigint,bytea),
    identity.auth_request_pin_reset(uuid,text,integer,integer,bigint,bytea),
    identity.auth_reset_pin(uuid,text,text,text,integer,bigint,bytea),
    integrations.dispatch_transaction_pin_reset_email(integer),
    integrations.claim_transaction_pin_reset_email(text,integer,integer),
    integrations.prepare_transaction_pin_reset_email(uuid,uuid,text,text),
    integrations.finish_transaction_pin_reset_email(uuid,uuid,text,bigint,uuid) FROM PUBLIC;

-- Preserve every ownership, search-path and privilege check. The verifier's
-- allowlist gains the six PIN capabilities; neither runtime role reaches the
-- PIN table or the internal helpers.
CREATE OR REPLACE FUNCTION identity.auth_acl_ok() RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT (SELECT count(*)=2 AND bool_and(NOT(rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls))
        FROM pg_roles WHERE rolname IN ('deypay_auth','deypay_app'))
    AND NOT pg_has_role('deypay_app','deypay_auth','MEMBER')
    AND NOT pg_has_role('deypay_auth','deypay_app','MEMBER')
    AND NOT EXISTS (SELECT FROM (VALUES ('deypay_app'),('deypay_auth')) roles(who)
        CROSS JOIN (VALUES ('identity.auth_policy'),('identity.auth_window'),('identity.auth_identifier_window'),
            ('identity.auth_receipt'),('identity.password_credentials'),('identity.transaction_pins')) tables(rel)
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
            OR has_function_privilege(who,'identity.security_activity(uuid,uuid)','EXECUTE')
            OR has_function_privilege(who,'identity.transaction_pin_state(uuid)','EXECUTE')
            OR has_function_privilege(who,'identity.transaction_pin_attempt(uuid)','EXECUTE')
            OR has_function_privilege(who,'identity.transaction_pin_accept(uuid,text)','EXECUTE')
            OR has_function_privilege(who,'identity.store_transaction_pin(uuid,text,text)','EXECUTE')
            OR has_function_privilege(who,'identity.enqueue_transaction_pin_reset(uuid,text[],integer,integer)','EXECUTE')
            OR has_function_privilege(who,'identity.redeem_transaction_pin_reset(uuid,text,text,integer)','EXECUTE'))
    AND to_regprocedure('identity.auth_logout(uuid,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_list_sessions(uuid,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_revoke_session(uuid,text,uuid,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_request_reset(uuid,text,integer,integer,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_reset_password(uuid,uuid,text,text,integer,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_session_credential(uuid,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_change_password(uuid,text,text,text,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_security_activity(uuid,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_pin_status(uuid,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_pin_attempt(uuid,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_pin_accept(uuid,text,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_set_pin(uuid,text,text,text,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_request_pin_reset(uuid,text,integer,integer,bigint,bytea)') IS NOT NULL
    AND to_regprocedure('identity.auth_reset_pin(uuid,text,text,text,integer,bigint,bytea)') IS NOT NULL
    AND (SELECT bool_and(
        pr.proowner=(SELECT relowner FROM pg_class WHERE oid='identity.auth_policy'::regclass)
        AND pr.proconfig @> ARRAY['search_path=pg_catalog, pg_temp']
        AND NOT EXISTS (SELECT FROM aclexplode(coalesce(pr.proacl,acldefault('f',pr.proowner))) a
            WHERE a.grantee=0 AND a.privilege_type='EXECUTE')
        AND has_function_privilege('deypay_auth',pr.oid,'EXECUTE') =
            (pr.proname IN ('auth_admit','auth_ready','auth_configuration','auth_credential','auth_reject','auth_issue',
                'auth_validate','auth_logout','auth_list_sessions','auth_revoke_session','auth_request_reset',
                'auth_reset_password','auth_session_credential','auth_change_password','auth_security_activity',
                'auth_pin_status','auth_pin_attempt','auth_pin_accept','auth_set_pin','auth_request_pin_reset',
                'auth_reset_pin'))
        AND has_function_privilege('deypay_app',pr.oid,'EXECUTE') = (pr.proname IN ('auth_reader_ready','auth_principal')))
        FROM pg_proc pr WHERE pr.pronamespace='identity'::regnamespace
        AND (left(pr.proname,5)='auth_' OR pr.proname='protect_auth_audit'))
$$;

---------------------------------------------------------------------------
-- Security notifications (DEC-041): PIN set, changed, reset and paused are
-- published like password changes, so an unexpected change is noticed.
---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION identity.publish_security_event() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE customer uuid; kind text; data jsonb := '{}';
BEGIN
    IF NEW.action='LOGIN_SUCCEEDED' THEN
        SELECT s.user_id, jsonb_build_object('device', s.device_label, 'remembered', s.persistent)
          INTO customer, data FROM identity.sessions s WHERE s.id=NEW.resource_id;
        kind:='SIGN_IN';
    ELSIF NEW.action IN ('PASSWORD_CHANGED','PASSWORD_RESET_COMPLETED','TRANSACTION_PIN_SET',
        'TRANSACTION_PIN_CHANGED','TRANSACTION_PIN_RESET_COMPLETED','TRANSACTION_PIN_LOCKED')
        AND NEW.resource_type='CUSTOMER' THEN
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
DROP TRIGGER publish_security_event ON audit.audit_events;
CREATE TRIGGER publish_security_event AFTER INSERT ON audit.audit_events FOR EACH ROW
    WHEN (NEW.action IN ('LOGIN_SUCCEEDED','PASSWORD_CHANGED','PASSWORD_RESET_COMPLETED','SESSION_REVOKED',
        'PASSWORD_RESET_ATTEMPTS_EXHAUSTED','TRANSACTION_PIN_SET','TRANSACTION_PIN_CHANGED',
        'TRANSACTION_PIN_RESET_COMPLETED','TRANSACTION_PIN_LOCKED'))
    EXECUTE FUNCTION identity.publish_security_event();

-- The account-event projector turns the PIN events into security notices.
-- Copied from 202612090302_identity_verification.sql with four added kinds.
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
    WHEN 'TRANSACTION_PIN_SET' THEN
        PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'TRANSACTION_PIN_SET', 'SECURITY', false, 'neutral',
            'Transaction PIN created',
            'You will enter this PIN to confirm payments. If you did not do this, change your password now.',
            '/app/security', NULL, 'security', jsonb_build_object('rows', v_rows), p_event.created_at);
    WHEN 'TRANSACTION_PIN_CHANGED' THEN
        PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'TRANSACTION_PIN_CHANGED', 'SECURITY', true, 'caution',
            'Your transaction PIN was changed',
            'If you did not do this, change your password and reset your PIN now.',
            '/app/security', NULL, 'security', jsonb_build_object('rows', v_rows), p_event.created_at);
    WHEN 'TRANSACTION_PIN_RESET_COMPLETED' THEN
        PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'TRANSACTION_PIN_RESET_COMPLETED', 'SECURITY', true,
            'caution', 'Your transaction PIN was reset',
            'Your PIN was reset with a code sent to your email. If you did not do this, contact support.',
            '/app/security', NULL, 'security', jsonb_build_object('rows', v_rows), p_event.created_at);
    WHEN 'TRANSACTION_PIN_LOCKED' THEN
        PERFORM withdrawals.notify(p_event.id, p_event.aggregate_id, 'TRANSACTION_PIN_LOCKED', 'SECURITY', true, 'danger',
            'Transaction PIN paused',
            'Too many wrong PINs were entered, so payments are paused for 30 minutes. If this was not you, change your password.',
            '/app/security', NULL, 'security', jsonb_build_object('rows', v_rows), p_event.created_at);
    ELSE
        RETURN 'IGNORED';
    END CASE;
    RETURN 'NOTIFIED';
END;
$$;
