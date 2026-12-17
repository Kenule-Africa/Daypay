-- DEC-061 review corrections: a recipient verified for one payment is never
-- saved, and a bank payout keeps the provider's NIP session reference.

-- ---------------------------------------------------------------------------
-- Recipients verified for one payment
-- ---------------------------------------------------------------------------
-- A customer paying someone new chooses whether to keep the account. The
-- choice is recorded with the account, in the same call that verifies it: a
-- recipient that is not kept is never listed as a saved account, whether the
-- payment is abandoned, refused, refreshed away or completed. The row stays,
-- unlisted, because quotes and orders reference the verified account it holds.
ALTER TABLE payments.bank_beneficiaries ADD COLUMN saved boolean NOT NULL DEFAULT true;

CREATE OR REPLACE FUNCTION withdrawals.customer_beneficiaries(p_customer uuid)
RETURNS TABLE(beneficiary_id uuid, relationship text, bank_code text, bank_name text, account_number_masked text,
    account_name text, holder_type text, display_label text, verified_at text, verification_current boolean,
    created_at text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT v.* FROM withdrawals.beneficiary_view(p_customer) v
    JOIN payments.bank_beneficiaries b ON b.id = v.beneficiary_id
    WHERE p_customer IS NOT NULL AND b.saved
    ORDER BY v.created_at DESC, v.beneficiary_id DESC LIMIT 200;
$$;

-- Verifies an account (from a lookup at most 30 minutes old) as a recipient.
-- p_save false keeps it for this payment only. An account already saved
-- stays saved; one verified earlier for a single payment becomes saved when
-- the customer now asks to keep it.
CREATE FUNCTION withdrawals.create_beneficiary(p_customer uuid, p_session_digest text, p_lookup uuid,
    p_display_label text, p_holder_type text, p_save boolean)
RETURNS TABLE(beneficiary_id uuid, relationship text, bank_code text, bank_name text, account_number_masked text,
    account_name text, holder_type text, display_label text, verified_at text, verification_current boolean,
    created_at text, saved boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_lookup payments.account_lookups%ROWTYPE;
    v_bank text;
    v_holder text := coalesce(p_holder_type, 'INDIVIDUAL');
    v_label text := nullif(btrim(p_display_label), '');
    v_id uuid;
    v_saved boolean;
BEGIN
    IF p_save IS NULL OR v_holder NOT IN ('INDIVIDUAL','BUSINESS')
       OR (v_label IS NOT NULL AND (length(v_label) > 64 OR v_label ~ '[[:cntrl:]]')) THEN
        RAISE EXCEPTION 'invalid beneficiary details' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_lookup FROM payments.account_lookups l WHERE l.id = p_lookup AND l.user_id = p_customer;
    IF NOT FOUND OR v_lookup.status <> 'VERIFIED' OR v_lookup.resolved_at < clock_timestamp() - interval '30 minutes' THEN
        RAISE EXCEPTION 'verify the account again' USING ERRCODE = 'PY012';
    END IF;
    IF NOT withdrawals.routable_institution(withdrawals.payment_provider(), integrations.declared_environment(),
                                            v_lookup.bank_code) THEN
        RAISE EXCEPTION 'this bank is not available right now' USING ERRCODE = 'PY005';
    END IF;
    SELECT i.name INTO v_bank FROM payments.institutions i WHERE i.code = v_lookup.bank_code AND i.country = 'NG'
    ORDER BY i.refreshed_at DESC LIMIT 1;
    PERFORM pg_advisory_xact_lock(hashtextextended('deypay.payments.beneficiary|' || p_customer::text, 0));
    SELECT b.id INTO v_id FROM payments.bank_beneficiaries b
    WHERE b.user_id = p_customer AND b.bank_code = v_lookup.bank_code AND b.account_number = v_lookup.account_number
      AND b.removed_at IS NULL FOR UPDATE;
    IF v_id IS NULL THEN
        INSERT INTO payments.bank_beneficiaries(user_id, relationship, bank_code, bank_name, account_number,
            account_name, holder_type, display_label, lookup_id, verified_at, saved)
        VALUES (p_customer, withdrawals.beneficiary_relationship(p_customer, v_lookup.account_name),
            v_lookup.bank_code, coalesce(v_bank, v_lookup.bank_code), v_lookup.account_number, v_lookup.account_name,
            v_holder, v_label, v_lookup.id, v_lookup.resolved_at, p_save)
        RETURNING id, saved INTO v_id, v_saved;
    ELSE
        UPDATE payments.bank_beneficiaries b SET account_name = v_lookup.account_name,
            relationship = withdrawals.beneficiary_relationship(p_customer, v_lookup.account_name),
            bank_name = coalesce(v_bank, b.bank_name), holder_type = v_holder,
            display_label = coalesce(v_label, b.display_label), lookup_id = v_lookup.id,
            verified_at = v_lookup.resolved_at, saved = b.saved OR p_save, updated_at = clock_timestamp()
        WHERE b.id = v_id
        RETURNING b.saved INTO v_saved;
    END IF;
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('CUSTOMER', p_customer, CASE WHEN v_saved THEN 'BENEFICIARY_SAVED' ELSE 'BENEFICIARY_VERIFIED_FOR_PAYMENT' END,
        'BANK_BENEFICIARY', v_id, jsonb_build_object('session_id', v_session, 'lookup_id', v_lookup.id));
    RETURN QUERY SELECT v.*, v_saved FROM withdrawals.beneficiary_view(p_customer) v WHERE v.beneficiary_id = v_id;
END;
$$;

-- The earlier five-argument form saves, as it always did.
CREATE OR REPLACE FUNCTION withdrawals.create_beneficiary(p_customer uuid, p_session_digest text, p_lookup uuid,
    p_display_label text, p_holder_type text)
RETURNS TABLE(beneficiary_id uuid, relationship text, bank_code text, bank_name text, account_number_masked text,
    account_name text, holder_type text, display_label text, verified_at text, verification_current boolean,
    created_at text)
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT c.beneficiary_id, c.relationship, c.bank_code, c.bank_name, c.account_number_masked, c.account_name,
           c.holder_type, c.display_label, c.verified_at, c.verification_current, c.created_at
    FROM withdrawals.create_beneficiary(p_customer, p_session_digest, p_lookup, p_display_label, p_holder_type, true) c;
$$;

REVOKE ALL ON FUNCTION withdrawals.create_beneficiary(uuid,text,uuid,text,text,boolean) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- NIP session references on bank payouts
-- ---------------------------------------------------------------------------
-- OnSwitch's payment record carries `meta.session_id`, the NIP session
-- reference of the bank transfer, once the payout reaches the bank. It is
-- kept from the provider's own record (with the digest of the answer it came
-- from) on Cash Out and Pay orders only. The first value is kept; a later,
-- different value is audited and never replaces it. Nothing is inferred when
-- the provider gives none.
ALTER TABLE payments.payment_orders
    ADD COLUMN bank_session_id text CHECK (bank_session_id ~ '^[0-9]{12,64}$'),
    ADD COLUMN bank_session_evidence_sha256 bytea CHECK (length(bank_session_evidence_sha256) = 32),
    ADD COLUMN bank_session_recorded_at timestamptz,
    ADD CONSTRAINT bank_session_complete CHECK ((bank_session_id IS NULL) = (bank_session_evidence_sha256 IS NULL)
        AND (bank_session_id IS NULL) = (bank_session_recorded_at IS NULL));

-- Recorded once, like the order's other provider references.
CREATE FUNCTION withdrawals.guard_bank_session() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF OLD.bank_session_id IS NOT NULL
       AND (NEW.bank_session_id, NEW.bank_session_evidence_sha256, NEW.bank_session_recorded_at)
           IS DISTINCT FROM (OLD.bank_session_id, OLD.bank_session_evidence_sha256, OLD.bank_session_recorded_at) THEN
        RAISE EXCEPTION 'provider references of an order are recorded once' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_bank_session BEFORE UPDATE OF bank_session_id, bank_session_evidence_sha256,
    bank_session_recorded_at ON payments.payment_orders
    FOR EACH ROW EXECUTE FUNCTION withdrawals.guard_bank_session();

-- Called by the executor after each status lookup that stated a session.
-- RECORDED, KNOWN, MISMATCH, NOT_APPLICABLE or INVALID.
CREATE FUNCTION withdrawals.record_bank_session(p_order uuid, p_reference text, p_session text, p_sha256 bytea)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
BEGIN
    IF p_order IS NULL OR p_sha256 IS NULL OR length(p_sha256) <> 32 THEN
        RAISE EXCEPTION 'invalid bank session' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown order' USING ERRCODE = 'PY013';
    END IF;
    IF lower(p_reference) IS DISTINCT FROM v_order.provider_reference::text THEN
        RAISE EXCEPTION 'the session belongs to another payment' USING ERRCODE = 'PY001';
    END IF;
    IF v_order.operation_type NOT IN ('OFFRAMP','PAY_ANYONE') THEN
        RETURN 'NOT_APPLICABLE';
    END IF;
    IF p_session IS NULL OR p_session !~ '^[0-9]{12,64}$' THEN
        RETURN 'INVALID';
    END IF;
    IF v_order.bank_session_id = p_session THEN
        RETURN 'KNOWN';
    END IF;
    IF v_order.bank_session_id IS NOT NULL THEN
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_BANK_SESSION_MISMATCH', p_order, NULL,
            jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex')));
        RETURN 'MISMATCH';
    END IF;
    UPDATE payments.payment_orders o SET bank_session_id = p_session, bank_session_evidence_sha256 = p_sha256,
        bank_session_recorded_at = clock_timestamp()
    WHERE o.id = p_order;
    PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_BANK_SESSION_RECORDED', p_order, NULL,
        jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex')));
    RETURN 'RECORDED';
END;
$$;

-- The customer's own order's session reference, or NULL when none is known.
CREATE FUNCTION withdrawals.customer_order_bank_session(p_customer uuid, p_order uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT o.bank_session_id FROM payments.payment_orders o
    WHERE p_customer IS NOT NULL AND o.id = p_order AND o.user_id = p_customer
      AND o.operation_type IN ('OFFRAMP','PAY_ANYONE');
$$;

REVOKE ALL ON FUNCTION withdrawals.record_bank_session(uuid,text,text,bytea),
    withdrawals.customer_order_bank_session(uuid,uuid), withdrawals.guard_bank_session() FROM PUBLIC;
