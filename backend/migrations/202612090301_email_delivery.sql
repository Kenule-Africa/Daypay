-- Batch 3: email delivery reports and security notifications (DEC-041).
--
-- 1. Delivery reports. The webhook listener records what the email provider
--    later reports about an accepted email (delivered, bounced, blocked,
--    invalid address, complaint). Acceptance is not delivery: only a report
--    moves a delivery to DELIVERED or BOUNCED. Reports are idempotent and may
--    arrive out of order: a bounce or complaint is final and a later
--    "delivered" never overrides it.
-- 2. Security and account notifications. The identity.security outbox events
--    (202612090300) and the compliance.kyc events (202612090302) are projected
--    into in-app notifications with an email in the SECURITY or ACCOUNT
--    category, sent under the security sender. Required notices (password
--    changed, password reset, reset link locked, identity verification
--    decisions and restrictions) ignore optional email preferences; sign-in
--    and session notices follow the customer's email preference.

ALTER TABLE notifications.notifications DROP CONSTRAINT notifications_category_check;
ALTER TABLE notifications.notifications ADD CONSTRAINT notifications_category_check
    CHECK (category IN ('PAYMENT_ACTIVITY','STATUS_UPDATE','REFUND','SUPPORT','SECURITY','ACCOUNT'));
ALTER TABLE notifications.notifications DROP CONSTRAINT notifications_template_id_check;
ALTER TABLE notifications.notifications ADD CONSTRAINT notifications_template_id_check
    CHECK (template_id IN ('transaction_success','transaction_update','refund','support','security','account'));

-- Provider delivery reports, kept as evidence. One row per distinct report.
CREATE TABLE notifications.email_events (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    provider_reference text NOT NULL CHECK (provider_reference ~ '^[!-~]{1,200}$'),
    outcome text NOT NULL CHECK (outcome IN ('DELIVERED','HARD_BOUNCE','BLOCKED','INVALID_ADDRESS','COMPLAINT')),
    occurred_at timestamptz,
    delivery_id uuid REFERENCES notifications.email_deliveries,
    effect text NOT NULL CHECK (effect IN ('APPLIED','IGNORED','UNKNOWN')),
    received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (provider_reference, outcome)
);
CREATE TRIGGER immutable_email_events BEFORE UPDATE OR DELETE OR TRUNCATE ON notifications.email_events
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Records one report. Returns APPLIED (the delivery changed), IGNORED (a
-- repeat, or a report that cannot change a final state), UNKNOWN (no
-- notification email has this reference: verification and reset emails, or a
-- reference from another system).
CREATE FUNCTION withdrawals.record_email_event(p_reference text, p_outcome text, p_occurred_at timestamptz)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_delivery notifications.email_deliveries%ROWTYPE;
    v_at timestamptz;
    v_effect text := 'IGNORED';
BEGIN
    IF p_reference IS NULL OR p_reference !~ '^[!-~]{1,200}$'
       OR p_outcome IS NULL OR p_outcome NOT IN ('DELIVERED','HARD_BOUNCE','BLOCKED','INVALID_ADDRESS','COMPLAINT') THEN
        RAISE EXCEPTION 'invalid email event' USING ERRCODE = 'NT400';
    END IF;
    IF EXISTS (SELECT 1 FROM notifications.email_events e
               WHERE e.provider_reference = p_reference AND e.outcome = p_outcome) THEN
        RETURN 'IGNORED';
    END IF;
    SELECT * INTO v_delivery FROM notifications.email_deliveries d
    WHERE d.provider_reference = p_reference FOR UPDATE;
    IF NOT FOUND THEN
        INSERT INTO notifications.email_events(provider_reference, outcome, occurred_at, effect)
        VALUES (p_reference, p_outcome, p_occurred_at, 'UNKNOWN')
        ON CONFLICT (provider_reference, outcome) DO NOTHING;
        RETURN 'UNKNOWN';
    END IF;
    -- A provider clock is evidence, not authority: keep it within acceptance
    -- and now.
    v_at := least(greatest(coalesce(p_occurred_at, clock_timestamp()), v_delivery.accepted_at), clock_timestamp());
    IF p_outcome = 'DELIVERED' AND v_delivery.status = 'ACCEPTED' THEN
        UPDATE notifications.email_deliveries d SET status = 'DELIVERED', delivered_at = v_at,
            updated_at = clock_timestamp()
        WHERE d.id = v_delivery.id;
        v_effect := 'APPLIED';
    ELSIF p_outcome IN ('HARD_BOUNCE','BLOCKED','INVALID_ADDRESS') AND v_delivery.status = 'ACCEPTED'
          OR p_outcome = 'COMPLAINT' AND v_delivery.status IN ('ACCEPTED','DELIVERED') THEN
        UPDATE notifications.email_deliveries d SET status = 'BOUNCED', bounced_at = v_at, delivered_at = NULL,
            failure_reason = p_outcome, updated_at = clock_timestamp()
        WHERE d.id = v_delivery.id;
        v_effect := 'APPLIED';
    END IF;
    INSERT INTO notifications.email_events(provider_reference, outcome, occurred_at, delivery_id, effect)
    VALUES (p_reference, p_outcome, p_occurred_at, v_delivery.id, v_effect)
    ON CONFLICT (provider_reference, outcome) DO NOTHING;
    RETURN v_effect;
END;
$$;

-- The device label is shown only as the browser and system the session
-- recorded (202612090300); nothing else from the request is kept.
CREATE FUNCTION withdrawals.project_account_event(p_event integrations.outbox_events) RETURNS text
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

-- The projector dispatches account events to their own decision; payment and
-- support events keep withdrawals.project_event unchanged.
CREATE OR REPLACE FUNCTION withdrawals.project_notifications(p_limit integer) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '2s' AS $$
DECLARE
    v_pending record;
    v_event integrations.outbox_events%ROWTYPE;
    v_count integer := 0;
    v_state text;
BEGIN
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 500 THEN
        RAISE EXCEPTION 'invalid batch' USING ERRCODE = 'NT400';
    END IF;
    FOR v_pending IN
        SELECT p.event_id FROM notifications.pending_events p
        WHERE p.parked_at IS NULL AND p.available_at <= clock_timestamp()
        ORDER BY p.available_at, p.event_id
        LIMIT p_limit
        FOR UPDATE SKIP LOCKED
    LOOP
        BEGIN
            IF NOT EXISTS (SELECT 1 FROM notifications.projected_events x WHERE x.event_id = v_pending.event_id) THEN
                SELECT * INTO STRICT v_event FROM integrations.outbox_events e WHERE e.id = v_pending.event_id;
                INSERT INTO notifications.projected_events(event_id, outcome)
                VALUES (v_event.id, CASE WHEN v_event.aggregate_type IN ('identity.security','compliance.kyc')
                                         THEN withdrawals.project_account_event(v_event)
                                         ELSE withdrawals.project_event(v_event) END);
            END IF;
            DELETE FROM notifications.pending_events p WHERE p.event_id = v_pending.event_id;
            v_count := v_count + 1;
        EXCEPTION WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE;
            UPDATE notifications.pending_events p
            SET attempts = p.attempts + 1, last_error = v_state,
                available_at = clock_timestamp() + make_interval(secs => 30 * (1 << (2 * p.attempts))),
                parked_at = CASE WHEN p.attempts + 1 = 5 THEN clock_timestamp() END
            WHERE p.event_id = v_pending.event_id;
        END;
    END LOOP;
    PERFORM withdrawals.settle_notification_emails();
    RETURN v_count;
END;
$$;

DROP TRIGGER queue_notification_event ON integrations.outbox_events;
CREATE TRIGGER queue_notification_event AFTER INSERT ON integrations.outbox_events FOR EACH ROW
    WHEN (NEW.aggregate_type IN ('payments.deposit','payments.withdrawal','payments.transaction',
        'payments.payment_order','payments.payment_refund','support.case','identity.security','compliance.kyc'))
    EXECUTE FUNCTION withdrawals.queue_notification_event();

REVOKE ALL ON FUNCTION withdrawals.record_email_event(text,text,timestamptz),
    withdrawals.project_account_event(integrations.outbox_events) FROM PUBLIC;
REVOKE ALL ON notifications.email_events FROM PUBLIC;
