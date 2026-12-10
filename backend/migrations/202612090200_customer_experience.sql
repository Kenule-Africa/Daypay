-- Batch 4: customer experience (DEC-036 – DEC-039).
--
-- * Activity: one unpaginated source of every customer-visible financial
--   record, with filters, the bank code of bank payments and the refund
--   lifecycle of failed funded payments.
-- * Notifications: durable in-app notifications and email delivery requests
--   projected from the financial outbox, never from a provider's answer or a
--   browser action. Each outbox event is projected once; the authoritative
--   record is re-read at projection and a stale event notifies nobody.
-- * Notification preferences: optional categories, explicit marketing topics
--   (off by default, effective only with marketing consent). Required
--   servicing messages cannot be switched off.
-- * Payment requests: a customer asks to be paid through an opaque link or QR
--   code; payment is an ordinary internal transfer (quote, confirmation,
--   submission), and a request is paid only when that transfer completes.
-- * Support cases: customer cases and conversations, optionally about one of
--   the customer's own transactions. A case never changes money.
--
-- Every routine belongs to deypay_withdrawals_owner (withdrawal-grants.psql),
-- which already owns customer activity and the payment order engine.

CREATE SCHEMA notifications;
CREATE SCHEMA support;

---------------------------------------------------------------------------
-- Tables
---------------------------------------------------------------------------
CREATE TABLE notifications.preferences (
    user_id uuid PRIMARY KEY REFERENCES identity.users,
    payment_activity boolean NOT NULL DEFAULT true,
    receipts boolean NOT NULL DEFAULT true,
    status_updates boolean NOT NULL DEFAULT true,
    market_updates boolean NOT NULL DEFAULT false,
    product_news boolean NOT NULL DEFAULT false,
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- Every outbox event the projector has decided, with its outcome.
CREATE TABLE notifications.projected_events (
    event_id uuid PRIMARY KEY REFERENCES integrations.outbox_events,
    outcome text NOT NULL CHECK (outcome IN ('NOTIFIED','IGNORED','STALE')),
    projected_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- Durable discovery: a trigger queues every relevant outbox event in the
-- transaction that writes it, so an event becomes visible to the projector
-- exactly when it commits, however late, and stays queued through any
-- projector downtime. A row leaves the queue only when its decision is
-- recorded. An event that keeps failing backs off and is parked after five
-- attempts for operators (Batch 5), without holding up any other event.
CREATE TABLE notifications.pending_events (
    event_id uuid PRIMARY KEY REFERENCES integrations.outbox_events,
    queued_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    attempts integer NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 5),
    available_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    last_error text CHECK (last_error ~ '^[0-9A-Z]{5}$'),
    parked_at timestamptz,
    CHECK (parked_at IS NULL OR attempts = 5)
);
CREATE INDEX pending_events_due ON notifications.pending_events(available_at, event_id) WHERE parked_at IS NULL;

CREATE TABLE notifications.notifications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES identity.users,
    source_event_id uuid NOT NULL REFERENCES integrations.outbox_events,
    kind text NOT NULL CHECK (kind ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    category text NOT NULL CHECK (category IN ('PAYMENT_ACTIVITY','STATUS_UPDATE','REFUND','SUPPORT')),
    required boolean NOT NULL,
    tone text NOT NULL CHECK (tone IN ('positive','neutral','caution','danger')),
    title text NOT NULL CHECK (length(title) BETWEEN 1 AND 120),
    body text NOT NULL CHECK (length(body) BETWEEN 1 AND 400),
    link text CHECK (link ~ '^/app/[a-z0-9_/-]{1,200}$'),
    transaction_reference text CHECK (transaction_reference ~ '^[!-~]{1,64}$'),
    template_id text NOT NULL CHECK (template_id IN ('transaction_success','transaction_update','refund',
        'support')),
    template_data jsonb NOT NULL CHECK (jsonb_typeof(template_data) = 'object'),
    occurred_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    read_at timestamptz,
    UNIQUE (source_event_id, user_id),
    CHECK (read_at IS NULL OR read_at >= created_at)
);
CREATE INDEX notifications_by_customer ON notifications.notifications(user_id, created_at DESC, id DESC);
CREATE INDEX notifications_unread ON notifications.notifications(user_id) WHERE read_at IS NULL;

-- Email delivery requests for the shared email worker (Batch 3). The worker
-- claims, renders the named template and records the provider's outcome.
CREATE TABLE notifications.email_deliveries (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    notification_id uuid NOT NULL UNIQUE REFERENCES notifications.notifications,
    user_id uuid NOT NULL REFERENCES identity.users,
    category text NOT NULL,
    required boolean NOT NULL,
    -- PENDING queued (or waiting to retry after a temporary failure), SENDING
    -- leased to a worker, ACCEPTED by the provider, DELIVERED or BOUNCED as the
    -- provider later reports, FAILED permanently or after the last attempt,
    -- UNCERTAIN when the provider's answer was lost and the email cannot be
    -- resent under its idempotency key (an optional email is then never
    -- resent), or when the provider reported the key as already processed;
    -- SKIPPED by preference, EXPIRED before it could be sent.
    status text NOT NULL CHECK (status IN ('PENDING','SENDING','ACCEPTED','DELIVERED','BOUNCED','FAILED',
        'UNCERTAIN','SKIPPED','EXPIRED')),
    skip_reason text CHECK (skip_reason IN ('PREFERENCE','NO_VERIFIED_EMAIL','ACCOUNT_CLOSED')),
    failure_reason text CHECK (failure_reason IN ('PERMANENT','EXHAUSTED','HARD_BOUNCE','BLOCKED','INVALID_ADDRESS',
        'COMPLAINT','LEASE_EXPIRED','NO_ANSWER','ALREADY_PROCESSED')),
    last_outcome text CHECK (last_outcome IN ('ACCEPTED','TRANSIENT','RATE_LIMITED','PERMANENT','NO_ANSWER',
        'LEASE_EXPIRED','DUPLICATE')),
    attempts integer NOT NULL DEFAULT 0,
    max_attempts integer NOT NULL DEFAULT 6 CHECK (max_attempts BETWEEN 1 AND 8),
    available_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    lease_token uuid,
    locked_until timestamptz,
    provider_reference text CHECK (provider_reference ~ '^[!-~]{1,200}$'),
    expires_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    accepted_at timestamptz,
    delivered_at timestamptz,
    bounced_at timestamptz,
    -- Every attempt sends the delivery's id as the provider's idempotency key.
    -- idempotent_until is when the provider's guarantee that a resend with
    -- that key sends nothing new stops being relied on; it is fixed at the
    -- first attempt and equals first_attempt_at when there is no guarantee.
    first_attempt_at timestamptz,
    idempotent_until timestamptz,
    CHECK ((attempts = 0) = (first_attempt_at IS NULL)),
    CHECK ((first_attempt_at IS NULL) = (idempotent_until IS NULL)),
    CHECK (idempotent_until >= first_attempt_at),
    CHECK (attempts BETWEEN 0 AND max_attempts),
    CHECK ((status = 'SENDING') = (lease_token IS NOT NULL) AND (status = 'SENDING') = (locked_until IS NOT NULL)),
    CHECK ((status = 'SKIPPED') = (skip_reason IS NOT NULL)),
    CHECK ((status IN ('ACCEPTED','DELIVERED','BOUNCED')) = (accepted_at IS NOT NULL)),
    CHECK (accepted_at IS NULL OR provider_reference IS NOT NULL),
    CHECK ((status = 'DELIVERED') = (delivered_at IS NOT NULL)),
    CHECK ((status = 'BOUNCED') = (bounced_at IS NOT NULL)),
    CHECK ((status IN ('FAILED','UNCERTAIN','BOUNCED')) = (failure_reason IS NOT NULL))
);
CREATE UNIQUE INDEX email_deliveries_by_reference ON notifications.email_deliveries(provider_reference)
    WHERE provider_reference IS NOT NULL;
CREATE INDEX email_deliveries_due ON notifications.email_deliveries(available_at, id) WHERE status = 'PENDING';
CREATE INDEX email_deliveries_leased ON notifications.email_deliveries(locked_until) WHERE status = 'SENDING';

-- Payment requests (DEC-038). The token is the link's capability: random,
-- 256 bits, looked up by its SHA-256. It grants no access to any account.
CREATE TABLE payments.payment_requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES identity.users,
    token text NOT NULL UNIQUE CHECK (token ~ '^[A-Za-z0-9_-]{43}$'),
    token_sha256 bytea NOT NULL UNIQUE CHECK (length(token_sha256) = 32),
    asset_id uuid NOT NULL REFERENCES wallets.assets,
    amount_minor numeric CHECK (amount_minor IS NULL OR (amount_minor > 0 AND amount_minor = trunc(amount_minor))),
    description text CHECK (description IS NULL OR (length(description) BETWEEN 1 AND 140
        AND description !~ '[[:cntrl:]]')),
    status text NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','CANCELLED')),
    expires_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    cancelled_at timestamptz,
    CHECK ((status = 'CANCELLED') = (cancelled_at IS NOT NULL)),
    CHECK (expires_at > created_at)
);
CREATE INDEX payment_requests_by_customer ON payments.payment_requests(user_id, created_at DESC, id DESC);

-- Each quote taken to pay a request. A quote pays at most one request.
CREATE TABLE payments.payment_request_quotes (
    quote_id uuid PRIMARY KEY REFERENCES payments.withdrawal_quotes,
    request_id uuid NOT NULL REFERENCES payments.payment_requests,
    payer_id uuid NOT NULL REFERENCES identity.users,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX payment_request_quotes_by_request ON payments.payment_request_quotes(request_id);

-- Support cases (DEC-039).
CREATE TABLE support.cases (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    reference text NOT NULL UNIQUE CHECK (reference ~ '^SUP-[0-9A-F]{10}$'),
    user_id uuid NOT NULL REFERENCES identity.users,
    category text NOT NULL CHECK (category IN ('DEPOSIT_NOT_RECEIVED','WITHDRAWAL_PROBLEM','BANK_PAYMENT_PROBLEM',
        'CONVERSION_PROBLEM','PENDING_TRANSACTION','FAILED_TRANSACTION','REFUND_NOT_RECEIVED',
        'INCORRECT_PAYMENT_DETAILS','ACCOUNT_SECURITY','GENERAL')),
    subject text NOT NULL CHECK (length(subject) BETWEEN 3 AND 120 AND subject !~ '[[:cntrl:]]'),
    priority text NOT NULL CHECK (priority IN ('NORMAL','HIGH')),
    status text NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','IN_PROGRESS','AWAITING_CUSTOMER','RESOLVED',
        'CLOSED')),
    transaction_id uuid REFERENCES payments.transactions,
    idempotency_key text NOT NULL CHECK (idempotency_key ~ '^[A-Za-z0-9_.:-]{8,128}$'),
    assigned_to uuid,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    resolved_at timestamptz,
    closed_at timestamptz,
    UNIQUE (user_id, idempotency_key),
    CHECK ((status = 'CLOSED') = (closed_at IS NOT NULL))
);
CREATE INDEX support_cases_by_customer ON support.cases(user_id, created_at DESC, id DESC);
CREATE INDEX support_cases_queue ON support.cases(status, priority, updated_at) WHERE status <> 'CLOSED';

CREATE TABLE support.messages (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    case_id uuid NOT NULL REFERENCES support.cases,
    author_type text NOT NULL CHECK (author_type IN ('CUSTOMER','AGENT')),
    author_id uuid NOT NULL,
    body text NOT NULL CHECK (length(body) BETWEEN 1 AND 4000),
    internal_only boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (author_type = 'AGENT' OR NOT internal_only)
);
CREATE INDEX support_messages_by_case ON support.messages(case_id, created_at, id);
CREATE INDEX support_messages_by_author ON support.messages(author_id, created_at) WHERE author_type = 'CUSTOMER';

CREATE TRIGGER immutable_support_messages BEFORE UPDATE OR DELETE OR TRUNCATE ON support.messages
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();
CREATE TRIGGER immutable_request_quotes BEFORE UPDATE OR DELETE OR TRUNCATE ON payments.payment_request_quotes
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();
CREATE TRIGGER immutable_projected_events BEFORE UPDATE OR DELETE OR TRUNCATE ON notifications.projected_events
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- A notification's content never changes; only its read time is recorded once.
CREATE FUNCTION withdrawals.guard_notification() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'DELETE' OR (NEW.id, NEW.user_id, NEW.source_event_id, NEW.kind, NEW.category, NEW.required, NEW.tone,
        NEW.title, NEW.body, NEW.link, NEW.transaction_reference, NEW.template_id, NEW.template_data,
        NEW.occurred_at, NEW.created_at)
       IS DISTINCT FROM (OLD.id, OLD.user_id, OLD.source_event_id, OLD.kind, OLD.category, OLD.required, OLD.tone,
        OLD.title, OLD.body, OLD.link, OLD.transaction_reference, OLD.template_id, OLD.template_data,
        OLD.occurred_at, OLD.created_at)
       OR (OLD.read_at IS NOT NULL AND NEW.read_at IS DISTINCT FROM OLD.read_at) THEN
        RAISE EXCEPTION 'notifications are immutable' USING ERRCODE = 'NT001';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_notification BEFORE UPDATE OR DELETE ON notifications.notifications
    FOR EACH ROW EXECUTE FUNCTION withdrawals.guard_notification();

INSERT INTO audit.admin_permissions(permission_code, description) VALUES
    ('SUPPORT_CASE_VIEW', 'View customer support cases and their conversations'),
    ('SUPPORT_CASE_RESPOND', 'Reply to customer support cases, add internal notes and change case status')
ON CONFLICT (permission_code) DO NOTHING;

-- Queue each relevant outbox event for projection in the transaction that
-- writes it (see notifications.pending_events).
CREATE FUNCTION withdrawals.queue_notification_event() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    INSERT INTO notifications.pending_events(event_id) VALUES (NEW.id) ON CONFLICT (event_id) DO NOTHING;
    RETURN NULL;
END;
$$;
CREATE TRIGGER queue_notification_event AFTER INSERT ON integrations.outbox_events FOR EACH ROW
    WHEN (NEW.aggregate_type IN ('payments.deposit','payments.withdrawal','payments.transaction',
        'payments.payment_order','payments.payment_refund','support.case'))
    EXECUTE FUNCTION withdrawals.queue_notification_event();

-- Historical onboarding: events written in the seven days before this
-- migration are queued once and decided against their current records; older
-- events never notify. Nothing earlier was ever notified, so no history changes.
INSERT INTO notifications.pending_events(event_id)
SELECT e.id FROM integrations.outbox_events e
WHERE e.aggregate_type IN ('payments.deposit','payments.withdrawal','payments.transaction',
        'payments.payment_order','payments.payment_refund','support.case')
  AND e.created_at > clock_timestamp() - interval '7 days';

---------------------------------------------------------------------------
-- Shared helpers
---------------------------------------------------------------------------
-- An exact amount for people: every significant digit, at least two decimals.
CREATE FUNCTION withdrawals.display_amount(p_minor numeric, p_precision integer) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE WHEN v IS NULL THEN NULL WHEN scale(v) < 2 THEN round(v, 2)::text ELSE v::text END
    FROM (SELECT trim_scale(round(p_minor / (10::numeric ^ p_precision), greatest(p_precision, 0))) AS v) x;
$$;

CREATE FUNCTION withdrawals.network_label(p_code text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE p_code WHEN 'polygon' THEN 'Polygon' WHEN 'solana' THEN 'Solana' ELSE initcap(p_code) END;
$$;

CREATE FUNCTION withdrawals.short_address(p_address text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE WHEN length(p_address) <= 14 THEN p_address
                ELSE left(p_address, 6) || '…' || right(p_address, 4) END;
$$;

-- The transaction a customer may refer to by its public reference: their own,
-- or one they received. NULL for anything else.
CREATE FUNCTION withdrawals.customer_transaction(p_customer uuid, p_reference text) RETURNS uuid
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT t.id FROM payments.transactions t
    WHERE t.public_reference = upper(btrim(p_reference))
      AND (t.user_id = p_customer
           OR EXISTS (SELECT 1 FROM payments.withdrawals w
                      WHERE w.transaction_id = t.id AND w.recipient_user_id = p_customer)
           OR EXISTS (SELECT 1 FROM payments.internal_transfers i
                      WHERE i.transaction_id = t.id AND i.recipient_user_id = p_customer)
           OR EXISTS (SELECT 1 FROM payments.deposits d WHERE d.transaction_id = t.id AND d.user_id = p_customer))
    LIMIT 1;
$$;

---------------------------------------------------------------------------
-- Activity (IMP-P15-001/002/004)
---------------------------------------------------------------------------
-- Every customer-visible financial record, newest first. A failed funded
-- payment shows its refund's progress; it is REFUNDED only once the refund is
-- credited by the deposit pipeline.
CREATE FUNCTION withdrawals.activity_rows(p_customer uuid)
RETURNS TABLE(activity_id uuid, kind text, direction text, reference text, status text, asset text,
    accounting_precision smallint, network_code text, amount_minor text, fee_minor text, counterparty text,
    transaction_hash text, occurred_at timestamptz, occurred_at_text text, bank_code text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT d.id, CASE WHEN src.id IS NULL THEN 'DEPOSIT' ELSE 'INTERNAL_RECEIPT' END, 'IN'::text,
           t.public_reference,
           CASE d.status WHEN 'SCREENING' THEN 'CHECKING' WHEN 'REORG_REVIEW' THEN 'UNDER_REVIEW'
                         WHEN 'REJECTED' THEN 'FAILED' ELSE d.status::text END,
           a.symbol, a.accounting_precision,
           n.code, d.amount_minor::text, '0'::text,
           CASE WHEN src.id IS NOT NULL THEN withdrawals.username(src.user_id) END,
           d.blockchain_tx_hash, d.detected_at, withdrawals.utc(d.detected_at), NULL::text
    FROM payments.deposits d
    JOIN payments.transactions t ON t.id = d.transaction_id
    JOIN wallets.assets a ON a.id = d.asset_id
    JOIN wallets.networks n ON n.id = d.network_id
    LEFT JOIN LATERAL (SELECT w.id, w.user_id FROM payments.withdrawals w
                       WHERE w.recipient_user_id = p_customer AND w.network_id = d.network_id
                         AND w.transaction_hash = d.blockchain_tx_hash AND w.recipient = d.recipient_address
                       LIMIT 1) src ON true
    WHERE d.user_id = p_customer
      AND NOT EXISTS (SELECT 1 FROM payments.payment_orders o JOIN payments.payment_quotes q ON q.id = o.quote_id
                      WHERE o.user_id = p_customer
                        AND (o.settlement_deposit_id = d.id
                             OR (o.provider_hash = d.blockchain_tx_hash
                                 AND q.destination_asset_network_id = d.asset_network_id)))
    UNION ALL
    SELECT w.id, CASE WHEN w.recipient_user_id IS NULL THEN 'WITHDRAWAL' ELSE 'INTERNAL_TRANSFER' END, 'OUT',
           t.public_reference,
           CASE WHEN w.status = 'RESERVED' THEN 'PENDING'
                WHEN w.status IN ('SUBMITTING','SUBMITTED','CONFIRMING') THEN 'PROCESSING'
                WHEN w.status IN ('PENDING_RECONCILIATION','UNDER_REVIEW') THEN 'UNDER_REVIEW'
                ELSE w.status END,
           a.symbol, a.accounting_precision, n.code,
           w.amount_minor::text,
           (coalesce(w.charged_network_fee_minor, w.network_fee_minor) + w.service_fee_minor)::text,
           CASE WHEN w.recipient_user_id IS NULL THEN w.recipient
                ELSE withdrawals.username(w.recipient_user_id) END,
           w.transaction_hash, w.created_at, withdrawals.utc(w.created_at), NULL::text
    FROM payments.withdrawals w
    JOIN payments.transactions t ON t.id = w.transaction_id
    JOIN wallets.assets a ON a.id = w.asset_id
    JOIN wallets.networks n ON n.id = w.network_id
    WHERE w.user_id = p_customer AND w.payment_order_id IS NULL
    UNION ALL
    SELECT w.id, 'INCOMING_TRANSFER', 'IN', t.public_reference, 'PROCESSING', a.symbol, a.accounting_precision,
           n.code, w.amount_minor::text, '0'::text, withdrawals.username(w.user_id), w.transaction_hash,
           w.created_at, withdrawals.utc(w.created_at), NULL::text
    FROM payments.withdrawals w
    JOIN payments.transactions t ON t.id = w.transaction_id
    JOIN wallets.assets a ON a.id = w.asset_id
    JOIN wallets.networks n ON n.id = w.network_id
    WHERE w.recipient_user_id = p_customer AND w.status IN ('SUBMITTED','CONFIRMING','COMPLETED')
      AND NOT EXISTS (SELECT 1 FROM payments.deposits d
                      WHERE d.user_id = p_customer AND d.network_id = w.network_id
                        AND d.blockchain_tx_hash = w.transaction_hash AND d.recipient_address = w.recipient)
    UNION ALL
    SELECT o.id, o.operation_type,
           CASE o.operation_type WHEN 'ONRAMP' THEN 'IN' WHEN 'CONVERSION' THEN 'SWAP' ELSE 'OUT' END,
           t.public_reference,
           CASE WHEN o.status IN ('ACCEPTED','INITIATING') THEN 'PENDING'
                WHEN o.status = 'AWAITING_PAYMENT' THEN 'AWAITING_PAYMENT'
                WHEN o.status IN ('FUNDING','PROCESSING') THEN 'PROCESSING'
                WHEN o.status = 'SETTLING' THEN 'FINALIZING'
                WHEN o.status IN ('INITIATION_UNKNOWN','UNDER_REVIEW') THEN 'UNDER_REVIEW'
                WHEN r.status = 'CREDITED' THEN 'REFUNDED'
                WHEN r.status = 'EXPECTED' THEN 'REFUND_EXPECTED'
                WHEN r.status IN ('DETECTED','VERIFYING') THEN 'REFUND_PROCESSING'
                WHEN r.status = 'PARTIAL' THEN 'REFUND_PARTIAL'
                WHEN r.status IN ('OVERDUE','MISMATCHED') THEN 'REFUND_OVERDUE'
                ELSE o.status END,
           a.symbol, a.accounting_precision, n.code,
           CASE WHEN o.operation_type = 'ONRAMP' THEN coalesce(o.delivered_amount_minor, q.destination_amount_minor)
                ELSE coalesce(o.deposit_amount_minor, q.source_amount_minor) END::text,
           (q.execution_cost_minor + q.developer_fee_minor)::text,
           CASE o.operation_type WHEN 'ONRAMP' THEN 'NGN bank transfer'
                WHEN 'CONVERSION' THEN q.destination_currency
                ELSE b.bank_name || ' ' || withdrawals.masked_account(b.account_number) END,
           o.provider_hash, o.created_at, withdrawals.utc(o.created_at), b.bank_code
    FROM payments.payment_orders o
    JOIN payments.transactions t ON t.id = o.transaction_id
    JOIN payments.payment_quotes q ON q.id = o.quote_id
    JOIN wallets.asset_networks an ON an.id = coalesce(q.source_asset_network_id, q.destination_asset_network_id)
    JOIN wallets.assets a ON a.id = an.asset_id
    JOIN wallets.networks n ON n.id = an.network_id
    LEFT JOIN payments.bank_beneficiaries b ON b.id = q.beneficiary_id
    LEFT JOIN payments.payment_refunds r ON r.order_id = o.id
    WHERE o.user_id = p_customer
    UNION ALL
    SELECT i.transaction_id, 'LEDGER_TRANSFER',
           CASE WHEN i.sender_user_id = p_customer THEN 'OUT' ELSE 'IN' END, t.public_reference, t.status::text,
           a.symbol, a.accounting_precision, NULL::text, i.amount_minor::text, i.fee_minor::text,
           (SELECT u.username::text FROM customers.usernames u
            WHERE u.is_active
              AND u.user_id = CASE WHEN i.sender_user_id = p_customer THEN i.recipient_user_id
                                   ELSE i.sender_user_id END
            ORDER BY u.created_at DESC LIMIT 1),
           NULL::text, i.created_at, withdrawals.utc(i.created_at), NULL::text
    FROM payments.internal_transfers i
    JOIN payments.transactions t ON t.id = i.transaction_id
    JOIN wallets.assets a ON a.id = i.asset_id
    WHERE i.sender_user_id = p_customer OR i.recipient_user_id = p_customer;
$$;

-- The Batch 1/2 interface keeps its shape and now reads the same rows.
CREATE OR REPLACE FUNCTION withdrawals.customer_activity(p_customer uuid, p_before timestamptz, p_before_id uuid,
    p_limit integer)
RETURNS TABLE(activity_id uuid, kind text, direction text, reference text, status text, asset text,
    accounting_precision smallint, network_code text, amount_minor text, fee_minor text, counterparty text,
    transaction_hash text, occurred_at timestamptz, occurred_at_text text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
BEGIN
    IF p_customer IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
       OR (p_before IS NULL) <> (p_before_id IS NULL) THEN
        RAISE EXCEPTION 'invalid page request' USING ERRCODE = 'WD001';
    END IF;
    RETURN QUERY
    SELECT x.activity_id, x.kind, x.direction, x.reference, x.status, x.asset, x.accounting_precision,
           x.network_code, x.amount_minor, x.fee_minor, x.counterparty, x.transaction_hash, x.occurred_at,
           x.occurred_at_text
    FROM withdrawals.activity_rows(p_customer) x
    WHERE p_before IS NULL OR (x.occurred_at, x.activity_id) < (p_before, p_before_id)
    ORDER BY x.occurred_at DESC, x.activity_id DESC
    LIMIT p_limit;
END;
$$;

-- Filtered activity (IMP-P15-002): kinds and statuses as the API's values in
-- upper case, an inclusive UTC date range and a reference or counterparty
-- search. Every filter is optional.
CREATE FUNCTION withdrawals.customer_activity_page(p_customer uuid, p_before timestamptz, p_before_id uuid,
    p_limit integer, p_kinds text[], p_statuses text[], p_from date, p_to date, p_search text)
RETURNS TABLE(activity_id uuid, kind text, direction text, reference text, status text, asset text,
    accounting_precision smallint, network_code text, amount_minor text, fee_minor text, counterparty text,
    transaction_hash text, occurred_at timestamptz, occurred_at_text text, bank_code text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_search text := nullif(btrim(p_search), '');
BEGIN
    IF p_customer IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
       OR (p_before IS NULL) <> (p_before_id IS NULL)
       OR coalesce(cardinality(p_kinds), 0) > 12 OR coalesce(cardinality(p_statuses), 0) > 20
       OR (p_from IS NOT NULL AND p_to IS NOT NULL AND p_to < p_from)
       OR (v_search IS NOT NULL AND (length(v_search) > 64 OR v_search ~ '[[:cntrl:]]')) THEN
        RAISE EXCEPTION 'invalid page request' USING ERRCODE = 'WD001';
    END IF;
    RETURN QUERY
    SELECT x.* FROM withdrawals.activity_rows(p_customer) x
    WHERE (p_before IS NULL OR (x.occurred_at, x.activity_id) < (p_before, p_before_id))
      AND (p_kinds IS NULL OR x.kind = ANY (p_kinds))
      AND (p_statuses IS NULL OR x.status = ANY (p_statuses))
      AND (p_from IS NULL OR x.occurred_at >= p_from::timestamp AT TIME ZONE 'UTC')
      AND (p_to IS NULL OR x.occurred_at < (p_to + 1)::timestamp AT TIME ZONE 'UTC')
      AND (v_search IS NULL OR left(upper(x.reference), length(v_search)) = upper(v_search)
           OR strpos(lower(x.counterparty), lower(v_search)) > 0)
    ORDER BY x.occurred_at DESC, x.activity_id DESC
    LIMIT p_limit;
END;
$$;

---------------------------------------------------------------------------
-- Notification preferences (IMP-P15-010)
---------------------------------------------------------------------------
CREATE FUNCTION withdrawals.notification_preferences(p_customer uuid)
RETURNS TABLE(payment_activity boolean, receipts boolean, status_updates boolean, market_updates boolean,
    product_news boolean, email_notifications boolean, marketing_consent boolean, updated_at text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT coalesce(n.payment_activity, true), coalesce(n.receipts, true), coalesce(n.status_updates, true),
           coalesce(n.market_updates, false), coalesce(n.product_news, false),
           coalesce(c.email_notifications, true), coalesce(c.marketing_consent, false),
           withdrawals.utc(n.updated_at)
    FROM identity.users u
    LEFT JOIN notifications.preferences n ON n.user_id = u.id
    LEFT JOIN customers.preferences c ON c.user_id = u.id
    WHERE u.id = p_customer;
$$;

-- Each argument NULL leaves that setting unchanged. Marketing topics can be
-- switched on only while the customer's marketing consent stands (NT422);
-- they can always be switched off.
CREATE FUNCTION withdrawals.update_notification_preferences(p_customer uuid, p_payment_activity boolean,
    p_receipts boolean, p_status_updates boolean, p_market_updates boolean, p_product_news boolean)
RETURNS TABLE(payment_activity boolean, receipts boolean, status_updates boolean, market_updates boolean,
    product_news boolean, email_notifications boolean, marketing_consent boolean, updated_at text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_before notifications.preferences%ROWTYPE;
    v_after notifications.preferences%ROWTYPE;
BEGIN
    IF p_customer IS NULL OR NOT EXISTS (SELECT 1 FROM identity.users u WHERE u.id = p_customer)
       OR num_nonnulls(p_payment_activity, p_receipts, p_status_updates, p_market_updates, p_product_news) = 0 THEN
        RAISE EXCEPTION 'invalid preferences' USING ERRCODE = 'NT400';
    END IF;
    IF (p_market_updates OR p_product_news)
       AND NOT coalesce((SELECT c.marketing_consent FROM customers.preferences c WHERE c.user_id = p_customer),
                        false) THEN
        RAISE EXCEPTION 'marketing consent is required' USING ERRCODE = 'NT422';
    END IF;
    INSERT INTO notifications.preferences(user_id) VALUES (p_customer) ON CONFLICT (user_id) DO NOTHING;
    SELECT * INTO v_before FROM notifications.preferences n WHERE n.user_id = p_customer FOR UPDATE;
    UPDATE notifications.preferences n SET
        payment_activity = coalesce(p_payment_activity, n.payment_activity),
        receipts = coalesce(p_receipts, n.receipts),
        status_updates = coalesce(p_status_updates, n.status_updates),
        market_updates = coalesce(p_market_updates, n.market_updates),
        product_news = coalesce(p_product_news, n.product_news),
        updated_at = clock_timestamp()
    WHERE n.user_id = p_customer
    RETURNING * INTO v_after;
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('CUSTOMER', p_customer, 'NOTIFICATION_PREFERENCES_UPDATED', 'NOTIFICATION_PREFERENCES', p_customer,
        jsonb_build_object('before', jsonb_build_object('payment_activity', v_before.payment_activity,
                'receipts', v_before.receipts, 'status_updates', v_before.status_updates,
                'market_updates', v_before.market_updates, 'product_news', v_before.product_news),
            'after', jsonb_build_object('payment_activity', v_after.payment_activity,
                'receipts', v_after.receipts, 'status_updates', v_after.status_updates,
                'market_updates', v_after.market_updates, 'product_news', v_after.product_news)));
    RETURN QUERY SELECT * FROM withdrawals.notification_preferences(p_customer);
END;
$$;

-- Why an email must not be sent now, or NULL. Required messages ignore
-- optional preferences; nothing goes to an unverified or closed account.
CREATE FUNCTION withdrawals.email_blocker(p_customer uuid, p_category text, p_required boolean) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE
        WHEN u.id IS NULL OR u.email_verified_at IS NULL THEN 'NO_VERIFIED_EMAIL'
        WHEN u.status = 'CLOSED' THEN 'ACCOUNT_CLOSED'
        WHEN p_required THEN NULL
        WHEN NOT coalesce(c.email_notifications, true) THEN 'PREFERENCE'
        WHEN p_category = 'PAYMENT_ACTIVITY' AND NOT coalesce(n.payment_activity, true) THEN 'PREFERENCE'
        WHEN p_category = 'STATUS_UPDATE' AND NOT coalesce(n.status_updates, true) THEN 'PREFERENCE'
        END
    FROM (SELECT p_customer AS id) k
    LEFT JOIN identity.users u ON u.id = k.id
    LEFT JOIN customers.preferences c ON c.user_id = k.id
    LEFT JOIN notifications.preferences n ON n.user_id = k.id;
$$;

---------------------------------------------------------------------------
-- Notification projection (IMP-P15-006/007)
---------------------------------------------------------------------------
-- Records one notification and its email delivery request. Optional emails a
-- customer has switched off are recorded as SKIPPED; emails for events older
-- than a day are never sent late.
CREATE FUNCTION withdrawals.notify(p_event uuid, p_customer uuid, p_kind text, p_category text, p_required boolean,
    p_tone text, p_title text, p_body text, p_link text, p_reference text, p_template text, p_data jsonb,
    p_occurred_at timestamptz) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_id uuid;
    v_blocker text;
    v_receipts boolean;
BEGIN
    SELECT coalesce(n.receipts, true) INTO v_receipts FROM (SELECT p_customer AS id) k
    LEFT JOIN notifications.preferences n ON n.user_id = k.id;
    INSERT INTO notifications.notifications(user_id, source_event_id, kind, category, required, tone, title, body,
        link, transaction_reference, template_id, template_data, occurred_at)
    VALUES (p_customer, p_event, p_kind, p_category, p_required, p_tone, p_title, p_body, p_link, p_reference,
        p_template, p_data || jsonb_build_object('title', p_title, 'summary', p_body, 'reference', p_reference,
            'action_path', p_link, 'tone', p_tone, 'include_details', v_receipts OR p_category <> 'PAYMENT_ACTIVITY'),
        p_occurred_at)
    ON CONFLICT (source_event_id, user_id) DO NOTHING
    RETURNING id INTO v_id;
    IF v_id IS NULL THEN
        RETURN;
    END IF;
    v_blocker := withdrawals.email_blocker(p_customer, p_category, p_required);
    INSERT INTO notifications.email_deliveries(notification_id, user_id, category, required, status, skip_reason,
        expires_at)
    VALUES (v_id, p_customer, p_category, p_required,
        CASE WHEN v_blocker IS NOT NULL THEN 'SKIPPED'
             WHEN p_occurred_at < clock_timestamp() - interval '24 hours' THEN 'EXPIRED' ELSE 'PENDING' END,
        v_blocker, greatest(p_occurred_at + interval '24 hours', clock_timestamp() + interval '1 hour'));
END;
$$;

-- Decides one outbox event. Returns NOTIFIED, IGNORED (not customer news) or
-- STALE (the record no longer is what the event announced).
CREATE FUNCTION withdrawals.project_event(p_event integrations.outbox_events) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_deposit record;
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_order payments.payment_orders%ROWTYPE;
    v_quote payments.payment_quotes%ROWTYPE;
    v_refund payments.payment_refunds%ROWTYPE;
    v_transfer record;
    v_case support.cases%ROWTYPE;
    v_reference text;
    v_symbol text;
    v_precision integer;
    v_network text;
    v_amount text;
    v_sender uuid;
    v_counterparty text;
    v_bank text;
    v_kind_label text;
    v_path text;
    v_suffix text;
    v_rows jsonb;
BEGIN
    IF p_event.aggregate_type = 'payments.deposit' THEN
        IF p_event.event_type <> 'DEPOSIT_CREDITED' THEN
            RETURN 'IGNORED';
        END IF;
        SELECT d.id, d.user_id, d.status, d.transaction_id, d.asset_id, d.network_id, d.amount_minor,
               d.blockchain_tx_hash, d.asset_network_id, d.recipient_address
        INTO v_deposit FROM payments.deposits d WHERE d.id = p_event.aggregate_id;
        IF NOT FOUND OR v_deposit.status <> 'CREDITED' THEN
            RETURN 'STALE';
        END IF;
        -- Settlement of an order or a refund: the order or refund announces it.
        IF EXISTS (SELECT 1 FROM payments.payment_orders o JOIN payments.payment_quotes q ON q.id = o.quote_id
                   WHERE o.user_id = v_deposit.user_id
                     AND (o.settlement_deposit_id = v_deposit.id
                          OR (o.provider_hash = v_deposit.blockchain_tx_hash
                              AND q.destination_asset_network_id = v_deposit.asset_network_id)))
           OR EXISTS (SELECT 1 FROM payments.payment_refund_deposits l WHERE l.deposit_id = v_deposit.id) THEN
            RETURN 'IGNORED';
        END IF;
        SELECT a.symbol, a.accounting_precision INTO v_symbol, v_precision FROM wallets.assets a
        WHERE a.id = v_deposit.asset_id;
        SELECT n.code INTO v_network FROM wallets.networks n WHERE n.id = v_deposit.network_id;
        SELECT t.public_reference INTO v_reference FROM payments.transactions t WHERE t.id = v_deposit.transaction_id;
        v_amount := withdrawals.display_amount(v_deposit.amount_minor, v_precision);
        SELECT w.user_id INTO v_sender FROM payments.withdrawals w
        WHERE w.recipient_user_id = v_deposit.user_id AND w.network_id = v_deposit.network_id
          AND w.transaction_hash = v_deposit.blockchain_tx_hash AND w.recipient = v_deposit.recipient_address
        LIMIT 1;
        v_rows := jsonb_build_array(jsonb_build_array('Network', withdrawals.network_label(v_network)));
        IF v_sender IS NOT NULL THEN
            v_counterparty := withdrawals.username(v_sender);
            PERFORM withdrawals.notify(p_event.id, v_deposit.user_id, 'PAYMENT_RECEIVED', 'PAYMENT_ACTIVITY', false,
                'positive', 'Payment received',
                v_amount || ' ' || v_symbol || ' from ' || coalesce('@' || v_counterparty, 'a DeyPay customer')
                    || ' is in your wallet.',
                '/app/deposits/' || v_deposit.id, v_reference, 'transaction_success',
                jsonb_build_object('amount', v_amount, 'asset', v_symbol,
                    'rows', v_rows || jsonb_build_array(jsonb_build_array('From',
                        coalesce('@' || v_counterparty, 'A DeyPay customer')))),
                p_event.created_at);
        ELSE
            PERFORM withdrawals.notify(p_event.id, v_deposit.user_id, 'DEPOSIT_CREDITED', 'PAYMENT_ACTIVITY', false,
                'positive', 'Deposit received',
                v_amount || ' ' || v_symbol || ' arrived on ' || withdrawals.network_label(v_network)
                    || ' and is in your wallet.',
                '/app/deposits/' || v_deposit.id, v_reference, 'transaction_success',
                jsonb_build_object('amount', v_amount, 'asset', v_symbol, 'rows', v_rows), p_event.created_at);
        END IF;
        RETURN 'NOTIFIED';

    ELSIF p_event.aggregate_type = 'payments.withdrawal' THEN
        SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_event.aggregate_id;
        IF NOT FOUND THEN
            RETURN 'STALE';
        END IF;
        IF v_withdrawal.payment_order_id IS NOT NULL
           OR p_event.event_type NOT IN ('WITHDRAWAL_COMPLETED','WITHDRAWAL_FAILED','WITHDRAWAL_CANCELLED') THEN
            RETURN 'IGNORED';
        END IF;
        IF v_withdrawal.status <> substr(p_event.event_type, 12) THEN
            RETURN 'STALE';
        END IF;
        SELECT a.symbol, a.accounting_precision INTO v_symbol, v_precision FROM wallets.assets a
        WHERE a.id = v_withdrawal.asset_id;
        SELECT n.code INTO v_network FROM wallets.networks n WHERE n.id = v_withdrawal.network_id;
        SELECT t.public_reference INTO v_reference FROM payments.transactions t
        WHERE t.id = v_withdrawal.transaction_id;
        v_amount := withdrawals.display_amount(v_withdrawal.amount_minor, v_precision);
        v_counterparty := CASE WHEN v_withdrawal.recipient_user_id IS NOT NULL
                               THEN coalesce('@' || withdrawals.username(v_withdrawal.recipient_user_id),
                                             'a DeyPay customer')
                               ELSE withdrawals.short_address(v_withdrawal.recipient) END;
        v_rows := jsonb_build_array(
            jsonb_build_array('To', v_counterparty),
            jsonb_build_array('Network', withdrawals.network_label(v_network)),
            jsonb_build_array('Fees', withdrawals.display_amount(coalesce(v_withdrawal.charged_network_fee_minor,
                v_withdrawal.network_fee_minor) + v_withdrawal.service_fee_minor, v_precision) || ' ' || v_symbol));
        v_path := '/app/withdrawals/' || v_withdrawal.id;
        IF p_event.event_type = 'WITHDRAWAL_COMPLETED' THEN
            PERFORM withdrawals.notify(p_event.id, v_withdrawal.user_id,
                CASE WHEN v_withdrawal.recipient_user_id IS NULL THEN 'WITHDRAWAL_COMPLETED' ELSE 'PAYMENT_SENT' END,
                'PAYMENT_ACTIVITY', false, 'positive',
                CASE WHEN v_withdrawal.recipient_user_id IS NULL THEN 'Withdrawal sent' ELSE 'Payment sent' END,
                'You sent ' || v_amount || ' ' || v_symbol || ' to ' || v_counterparty || '.',
                v_path, v_reference, 'transaction_success',
                jsonb_build_object('amount', v_amount, 'asset', v_symbol, 'rows', v_rows), p_event.created_at);
        ELSE
            PERFORM withdrawals.notify(p_event.id, v_withdrawal.user_id,
                CASE WHEN p_event.event_type = 'WITHDRAWAL_FAILED' THEN 'PAYMENT_FAILED' ELSE 'PAYMENT_CANCELLED' END,
                'STATUS_UPDATE', false, CASE WHEN p_event.event_type = 'WITHDRAWAL_FAILED' THEN 'danger' ELSE 'neutral' END,
                CASE WHEN p_event.event_type = 'WITHDRAWAL_FAILED' THEN 'Payment didn''t go through'
                     ELSE 'Payment cancelled' END,
                'Your ' || v_amount || ' ' || v_symbol || ' payment to ' || v_counterparty
                    || ' was not sent. The reserved amount is available in your wallet again.',
                v_path, v_reference, 'transaction_update',
                jsonb_build_object('amount', v_amount, 'asset', v_symbol, 'rows', v_rows), p_event.created_at);
        END IF;
        RETURN 'NOTIFIED';

    ELSIF p_event.aggregate_type = 'payments.transaction' THEN
        IF p_event.event_type <> 'INTERNAL_TRANSFER_COMPLETED' THEN
            RETURN 'IGNORED';
        END IF;
        SELECT i.transaction_id, i.sender_user_id, i.recipient_user_id, i.asset_id, i.amount_minor
        INTO v_transfer FROM payments.internal_transfers i WHERE i.transaction_id = p_event.aggregate_id;
        IF NOT FOUND THEN
            RETURN 'STALE';
        END IF;
        SELECT a.symbol, a.accounting_precision INTO v_symbol, v_precision FROM wallets.assets a
        WHERE a.id = v_transfer.asset_id;
        SELECT t.public_reference INTO v_reference FROM payments.transactions t WHERE t.id = v_transfer.transaction_id;
        v_amount := withdrawals.display_amount(v_transfer.amount_minor, v_precision);
        v_path := '/app/payments/' || v_transfer.transaction_id;
        PERFORM withdrawals.notify(p_event.id, v_transfer.sender_user_id, 'PAYMENT_SENT', 'PAYMENT_ACTIVITY', false,
            'positive', 'Payment sent', 'You sent ' || v_amount || ' ' || v_symbol || ' to '
                || coalesce('@' || withdrawals.username(v_transfer.recipient_user_id), 'a DeyPay customer') || '.',
            v_path, v_reference, 'transaction_success',
            jsonb_build_object('amount', v_amount, 'asset', v_symbol, 'rows', '[]'::jsonb), p_event.created_at);
        PERFORM withdrawals.notify(p_event.id, v_transfer.recipient_user_id, 'PAYMENT_RECEIVED', 'PAYMENT_ACTIVITY',
            false, 'positive', 'Payment received', v_amount || ' ' || v_symbol || ' from '
                || coalesce('@' || withdrawals.username(v_transfer.sender_user_id), 'a DeyPay customer')
                || ' is in your wallet.',
            v_path, v_reference, 'transaction_success',
            jsonb_build_object('amount', v_amount, 'asset', v_symbol, 'rows', '[]'::jsonb), p_event.created_at);
        RETURN 'NOTIFIED';

    ELSIF p_event.aggregate_type IN ('payments.payment_order','payments.payment_refund') THEN
        IF p_event.aggregate_type = 'payments.payment_refund' THEN
            SELECT * INTO v_refund FROM payments.payment_refunds r WHERE r.id = p_event.aggregate_id;
            IF NOT FOUND THEN
                RETURN 'STALE';
            END IF;
            SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = v_refund.order_id;
        ELSE
            SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_event.aggregate_id;
            IF NOT FOUND THEN
                RETURN 'STALE';
            END IF;
            SELECT * INTO v_refund FROM payments.payment_refunds r WHERE r.order_id = v_order.id;
        END IF;
        SELECT * INTO v_quote FROM payments.payment_quotes q WHERE q.id = v_order.quote_id;
        SELECT t.public_reference INTO v_reference FROM payments.transactions t WHERE t.id = v_order.transaction_id;
        SELECT b.bank_name || ' ' || withdrawals.masked_account(b.account_number) INTO v_bank
        FROM payments.bank_beneficiaries b WHERE b.id = v_quote.beneficiary_id;
        v_kind_label := CASE v_order.operation_type WHEN 'ONRAMP' THEN 'Add Money' WHEN 'OFFRAMP' THEN 'Cash Out'
                             WHEN 'PAY_ANYONE' THEN 'Pay Anyone' ELSE 'conversion' END;
        v_path := '/app/orders/' || CASE v_order.operation_type WHEN 'ONRAMP' THEN 'onramp'
                                        WHEN 'OFFRAMP' THEN 'offramp' WHEN 'PAY_ANYONE' THEN 'bank_payment'
                                        ELSE 'conversion' END || '/' || v_order.id;

        IF p_event.aggregate_type = 'payments.payment_refund' THEN
            v_suffix := substr(p_event.event_type, 16);
            IF v_suffix NOT IN ('EXPECTED','DETECTED','VERIFYING','CREDITED','PARTIAL','OVERDUE','MISMATCHED',
                                'RESOLVED') THEN
                RETURN 'IGNORED';
            END IF;
            SELECT a.symbol, a.accounting_precision INTO v_symbol, v_precision
            FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
            WHERE an.id = v_refund.asset_network_id;
            v_amount := withdrawals.display_amount(v_refund.expected_minor, v_precision);
            v_rows := jsonb_build_array(jsonb_build_array('Payment', initcap(v_kind_label)),
                jsonb_build_array('Due back', v_amount || ' ' || v_symbol),
                jsonb_build_array('Returned so far',
                    withdrawals.display_amount(v_refund.credited_minor, v_precision) || ' ' || v_symbol));
            -- Credited means credited by the deposit pipeline now, not announced.
            IF v_suffix = 'CREDITED' AND v_refund.status <> 'CREDITED' THEN
                RETURN 'STALE';
            END IF;
            PERFORM withdrawals.notify(p_event.id, v_order.user_id, 'REFUND_' || v_suffix,
                CASE WHEN v_suffix IN ('DETECTED','VERIFYING','RESOLVED') THEN 'STATUS_UPDATE' ELSE 'REFUND' END,
                v_suffix NOT IN ('DETECTED','VERIFYING','RESOLVED'),
                CASE v_suffix WHEN 'CREDITED' THEN 'positive' WHEN 'RESOLVED' THEN 'neutral'
                              WHEN 'OVERDUE' THEN 'danger' WHEN 'MISMATCHED' THEN 'danger' ELSE 'caution' END,
                CASE v_suffix WHEN 'EXPECTED' THEN 'Refund expected'
                              WHEN 'DETECTED' THEN 'Refund on its way' WHEN 'VERIFYING' THEN 'Refund on its way'
                              WHEN 'CREDITED' THEN 'Refund credited' WHEN 'PARTIAL' THEN 'Part of your refund arrived'
                              WHEN 'RESOLVED' THEN 'Refund case closed'
                              ELSE 'Your refund needs our attention' END,
                CASE v_suffix
                    WHEN 'EXPECTED' THEN 'Your ' || v_kind_label || ' didn''t go through. We expect ' || v_amount
                        || ' ' || v_symbol || ' back in your wallet and will tell you when it arrives.'
                    WHEN 'CREDITED' THEN v_amount || ' ' || v_symbol || ' from your ' || v_kind_label
                        || ' is back in your wallet.'
                    WHEN 'PARTIAL' THEN withdrawals.display_amount(v_refund.credited_minor, v_precision) || ' of '
                        || v_amount || ' ' || v_symbol || ' has been returned. We are following up on the rest.'
                    WHEN 'RESOLVED' THEN 'Our team has closed the refund case for your ' || v_kind_label
                        || '. Check the receipt for details.'
                    WHEN 'DETECTED' THEN 'We have seen a refund for your ' || v_kind_label
                        || ' and are confirming it.'
                    WHEN 'VERIFYING' THEN 'We have seen a refund for your ' || v_kind_label
                        || ' and are confirming it.'
                    ELSE 'The refund for your ' || v_kind_label || ' is taking longer than expected. Our team is'
                        || ' investigating; you can contact support from the receipt.' END,
                v_path, v_reference, 'refund',
                jsonb_build_object('amount', v_amount, 'asset', v_symbol, 'rows', v_rows), p_event.created_at);
            RETURN 'NOTIFIED';
        END IF;

        -- Order events.
        IF p_event.event_type = 'PAYMENT_COMPLETED' THEN
            IF v_order.status <> 'COMPLETED'
               OR (v_order.operation_type IN ('ONRAMP','CONVERSION') AND v_order.settlement_deposit_id IS NULL) THEN
                RETURN 'STALE';
            END IF;
        ELSIF p_event.event_type IN ('PAYMENT_FAILED','PAYMENT_EXPIRED','PAYMENT_CANCELLED','PAYMENT_UNDER_REVIEW') THEN
            IF v_order.status <> substr(p_event.event_type, 9) THEN
                RETURN 'STALE';
            END IF;
            -- A funded failure is announced by its refund case.
            IF p_event.event_type = 'PAYMENT_FAILED' AND v_refund.id IS NOT NULL THEN
                RETURN 'IGNORED';
            END IF;
        ELSE
            RETURN 'IGNORED';
        END IF;
        SELECT a.symbol, a.accounting_precision, n.code INTO v_symbol, v_precision, v_network
        FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
        JOIN wallets.networks n ON n.id = an.network_id
        WHERE an.id = coalesce(v_quote.source_asset_network_id, v_quote.destination_asset_network_id);
        IF v_order.operation_type = 'ONRAMP' THEN
            SELECT a.symbol, a.accounting_precision INTO v_symbol, v_precision
            FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
            WHERE an.id = v_quote.destination_asset_network_id;
            v_amount := withdrawals.display_amount(coalesce(v_order.delivered_amount_minor,
                v_quote.destination_amount_minor), v_precision);
        ELSE
            v_amount := withdrawals.display_amount(coalesce(v_order.deposit_amount_minor, v_quote.source_amount_minor),
                v_precision);
        END IF;
        v_rows := jsonb_build_array(jsonb_build_array('Network', withdrawals.network_label(v_network)));
        IF v_bank IS NOT NULL THEN
            v_rows := v_rows || jsonb_build_array(jsonb_build_array('To', v_bank));
        END IF;
        IF v_order.operation_type = 'CONVERSION' THEN
            v_rows := v_rows || jsonb_build_array(jsonb_build_array('Received',
                withdrawals.display_amount(coalesce(v_order.delivered_amount_minor, v_quote.destination_amount_minor),
                    v_quote.destination_precision) || ' ' || v_quote.destination_currency));
        ELSIF v_order.operation_type = 'ONRAMP' THEN
            v_rows := v_rows || jsonb_build_array(jsonb_build_array('Paid',
                withdrawals.display_amount(v_quote.source_amount_minor, v_quote.source_precision) || ' '
                    || v_quote.source_currency));
        END IF;
        IF p_event.event_type = 'PAYMENT_COMPLETED' THEN
            PERFORM withdrawals.notify(p_event.id, v_order.user_id, v_order.operation_type || '_COMPLETED',
                'PAYMENT_ACTIVITY', false, 'positive',
                CASE v_order.operation_type WHEN 'ONRAMP' THEN 'Money added' WHEN 'OFFRAMP' THEN 'Cash out complete'
                     WHEN 'PAY_ANYONE' THEN 'Bank payment complete' ELSE 'Conversion complete' END,
                CASE v_order.operation_type
                    WHEN 'ONRAMP' THEN v_amount || ' ' || v_symbol || ' is in your wallet.'
                    WHEN 'CONVERSION' THEN v_amount || ' ' || v_symbol || ' was converted to '
                        || withdrawals.display_amount(coalesce(v_order.delivered_amount_minor,
                            v_quote.destination_amount_minor), v_quote.destination_precision) || ' '
                        || v_quote.destination_currency || ', now in your wallet.'
                    ELSE 'Your ' || v_amount || ' ' || v_symbol || ' payment to ' || coalesce(v_bank, 'your bank')
                        || ' is complete.' END,
                v_path, v_reference, 'transaction_success',
                jsonb_build_object('amount', v_amount, 'asset', v_symbol, 'rows', v_rows), p_event.created_at);
        ELSE
            v_suffix := substr(p_event.event_type, 9);
            PERFORM withdrawals.notify(p_event.id, v_order.user_id, 'PAYMENT_' || v_suffix,
                'STATUS_UPDATE',
                -- An on-ramp the customer paid that the provider then failed needs them.
                v_suffix = 'FAILED' AND v_order.status_reason = 'PROVIDER_FAILED_AFTER_PAYMENT',
                CASE v_suffix WHEN 'FAILED' THEN 'danger' WHEN 'UNDER_REVIEW' THEN 'caution' ELSE 'neutral' END,
                CASE v_suffix WHEN 'FAILED' THEN 'Payment didn''t go through' WHEN 'EXPIRED' THEN 'Payment expired'
                     WHEN 'CANCELLED' THEN 'Payment cancelled' ELSE 'Payment under review' END,
                CASE WHEN v_suffix = 'FAILED' AND v_order.status_reason = 'PROVIDER_FAILED_AFTER_PAYMENT'
                         THEN 'Your ' || v_kind_label || ' could not be completed after your bank payment. Our team'
                             || ' is investigating; contact support from the receipt if you need help.'
                     WHEN v_suffix = 'EXPIRED' AND v_order.operation_type = 'ONRAMP'
                         THEN 'Your Add Money instructions expired. If you already sent money, contact support'
                             || ' from the receipt.'
                     WHEN v_suffix = 'UNDER_REVIEW'
                         THEN 'Your ' || v_kind_label || ' is being checked. Any reserved amount stays reserved'
                             || ' until it is settled.'
                     ELSE 'Your ' || v_kind_label || ' of ' || v_amount || ' ' || v_symbol
                         || ' was not completed. Nothing was taken from your balance.' END,
                v_path, v_reference, 'transaction_update',
                jsonb_build_object('amount', v_amount, 'asset', v_symbol, 'rows', v_rows), p_event.created_at);
        END IF;
        RETURN 'NOTIFIED';

    ELSIF p_event.aggregate_type = 'support.case' THEN
        SELECT * INTO v_case FROM support.cases c WHERE c.id = p_event.aggregate_id;
        IF NOT FOUND OR p_event.event_type NOT IN ('SUPPORT_AGENT_REPLIED','SUPPORT_CASE_RESOLVED') THEN
            RETURN 'IGNORED';
        END IF;
        PERFORM withdrawals.notify(p_event.id, v_case.user_id, p_event.event_type, 'SUPPORT', true,
            CASE WHEN p_event.event_type = 'SUPPORT_CASE_RESOLVED' THEN 'positive' ELSE 'neutral' END,
            CASE WHEN p_event.event_type = 'SUPPORT_CASE_RESOLVED' THEN 'Support case resolved'
                 ELSE 'DeyPay support replied' END,
            CASE WHEN p_event.event_type = 'SUPPORT_CASE_RESOLVED'
                 THEN 'We marked case ' || v_case.reference || ' as resolved. Reply if you still need help.'
                 ELSE 'There is a new reply on case ' || v_case.reference || '.' END,
            '/app/support/' || v_case.id, v_case.reference, 'support',
            jsonb_build_object('rows', jsonb_build_array(jsonb_build_array('Case', v_case.reference),
                jsonb_build_array('Subject', v_case.subject))), p_event.created_at);
        RETURN 'NOTIFIED';
    END IF;
    RETURN 'IGNORED';
END;
$$;

-- The projector (withdrawal lane): decides up to p_limit queued events.
-- Projectors may run concurrently: each claims different queued rows. Every
-- event is decided in its own subtransaction together with the record of its
-- decision, so a notification exists exactly when its event left the queue.
-- A failing event backs off (30 s, 2, 8, 32 min) and is parked on the fifth
-- failure; the others continue. It also settles email leases and deadlines.
CREATE FUNCTION withdrawals.project_notifications(p_limit integer) RETURNS integer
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
                VALUES (v_event.id, withdrawals.project_event(v_event));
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

-- Email deadlines and abandoned leases. A delivery past its deadline expires.
-- A lease that ran out means the worker stopped mid-send and the provider may
-- or may not have accepted the email. While its idempotency window is open it
-- is offered again (no sooner than its backoff allows, no later than 30
-- seconds before the window closes), because a resend under the same key
-- cannot produce a second email. Once the window has closed an optional email
-- is recorded as UNCERTAIN and never resent, and an optional email still
-- waiting to retry an unanswered attempt is closed the same way; a required
-- email is still offered while attempts remain (at least once, accepting a
-- possible second copy). A delivery whose attempts are spent fails as
-- EXHAUSTED, or is UNCERTAIN if optional. Nothing here exceeds max_attempts.
CREATE FUNCTION withdrawals.settle_notification_emails() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    UPDATE notifications.email_deliveries d SET status = 'EXPIRED', updated_at = clock_timestamp()
    WHERE d.status = 'PENDING' AND d.expires_at <= clock_timestamp();
    UPDATE notifications.email_deliveries d
    SET status = 'UNCERTAIN', failure_reason = d.last_outcome, updated_at = clock_timestamp()
    WHERE d.status = 'PENDING' AND NOT d.required AND d.last_outcome IN ('NO_ANSWER','LEASE_EXPIRED')
      AND d.idempotent_until <= clock_timestamp();
    UPDATE notifications.email_deliveries d
    SET status = CASE WHEN NOT d.required AND (NOT w.window_open OR d.attempts >= d.max_attempts) THEN 'UNCERTAIN'
                      WHEN d.attempts >= d.max_attempts THEN 'FAILED'
                      WHEN d.expires_at <= w.due THEN 'EXPIRED'
                      ELSE 'PENDING' END,
        failure_reason = CASE WHEN NOT d.required AND (NOT w.window_open OR d.attempts >= d.max_attempts)
                                   THEN 'LEASE_EXPIRED'
                              WHEN d.attempts >= d.max_attempts THEN 'EXHAUSTED' END,
        last_outcome = 'LEASE_EXPIRED', lease_token = NULL, locked_until = NULL,
        available_at = w.due, updated_at = clock_timestamp()
    FROM (SELECT x.id, x.idempotent_until - interval '30 seconds' > clock_timestamp() AS window_open,
                 CASE WHEN x.idempotent_until - interval '30 seconds' > clock_timestamp()
                      THEN least(clock_timestamp() + make_interval(secs => least(900, 30 * (1 << least(x.attempts, 5)))),
                                 x.idempotent_until - interval '30 seconds')
                      ELSE clock_timestamp() + make_interval(secs => least(900, 30 * (1 << least(x.attempts, 5))))
                 END AS due
          FROM notifications.email_deliveries x
          WHERE x.status = 'SENDING' AND x.locked_until <= clock_timestamp()) w
    WHERE d.id = w.id;
END;
$$;

---------------------------------------------------------------------------
-- Email delivery interface for the shared email worker (Batch 3)
---------------------------------------------------------------------------
-- Claims due deliveries. Preferences are evaluated again: an optional email
-- switched off after it was queued is skipped. The address is the customer's
-- current verified email. p_idempotency_seconds is how long the worker's
-- provider guarantees that a resend with the delivery's id as its key sends
-- nothing new (0 for none); it fixes the delivery's window at its first claim.
CREATE FUNCTION withdrawals.claim_notification_emails(p_limit integer, p_lease_seconds integer,
    p_idempotency_seconds integer DEFAULT 0)
RETURNS TABLE(delivery_id uuid, lease uuid, email text, template_id text, template_data jsonb, category text,
    required boolean, attempt integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_row record;
    v_blocker text;
    v_lease uuid;
    v_now timestamptz;
BEGIN
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 50 OR p_lease_seconds IS NULL
       OR p_lease_seconds NOT BETWEEN 30 AND 900 OR p_idempotency_seconds IS NULL
       OR p_idempotency_seconds NOT BETWEEN 0 AND 1800 THEN
        RAISE EXCEPTION 'invalid claim' USING ERRCODE = 'NT400';
    END IF;
    PERFORM withdrawals.settle_notification_emails();
    FOR v_row IN
        SELECT d.id, d.user_id, d.category, d.required, d.attempts FROM notifications.email_deliveries d
        WHERE d.status = 'PENDING' AND d.available_at <= clock_timestamp() AND d.expires_at > clock_timestamp()
          AND d.attempts < d.max_attempts
          AND (d.required OR d.last_outcome IS NULL OR d.last_outcome NOT IN ('NO_ANSWER','LEASE_EXPIRED')
               OR d.idempotent_until > clock_timestamp())
        ORDER BY d.available_at, d.id
        LIMIT p_limit
        FOR UPDATE SKIP LOCKED
    LOOP
        v_blocker := withdrawals.email_blocker(v_row.user_id, v_row.category, v_row.required);
        IF v_blocker IS NOT NULL THEN
            UPDATE notifications.email_deliveries d SET status = 'SKIPPED', skip_reason = v_blocker,
                updated_at = clock_timestamp()
            WHERE d.id = v_row.id;
            CONTINUE;
        END IF;
        v_lease := gen_random_uuid();
        v_now := clock_timestamp();
        UPDATE notifications.email_deliveries d SET status = 'SENDING', lease_token = v_lease,
            locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds), attempts = d.attempts + 1,
            first_attempt_at = coalesce(d.first_attempt_at, v_now),
            idempotent_until = coalesce(d.idempotent_until, v_now + make_interval(secs => p_idempotency_seconds)),
            updated_at = clock_timestamp()
        WHERE d.id = v_row.id;
        RETURN QUERY
        SELECT v_row.id, v_lease, u.email, n.template_id, n.template_data, v_row.category, v_row.required,
               v_row.attempts + 1
        FROM notifications.email_deliveries d
        JOIN notifications.notifications n ON n.id = d.notification_id
        JOIN identity.users u ON u.id = d.user_id
        WHERE d.id = v_row.id;
    END LOOP;
END;
$$;

-- Records the worker's outcome under its lease and returns the resulting
-- status:
--   ACCEPTED   the provider accepted the email (its message reference); not
--              yet delivered, which only the provider's later report shows.
--   TRANSIENT, RATE_LIMITED  retry after p_retry_seconds while attempts
--              remain, otherwise FAILED (EXHAUSTED).
--   PERMANENT  the provider refused it: FAILED.
--   NO_ANSWER  the request may have reached the provider. While the
--              delivery's idempotency window is open it is retried under the
--              same key, due no later than 30 seconds before the window closes.
--              Outside it an optional email becomes UNCERTAIN and is not
--              resent; a required one is retried while attempts remain.
--   DUPLICATE  the provider refused the key as already processed: an earlier
--              attempt reached it, but neither acceptance nor delivery is
--              confirmed. UNCERTAIN (ALREADY_PROCESSED); never resent, even
--              when required, since a resend would be a second copy.
CREATE FUNCTION withdrawals.finish_notification_email(p_delivery uuid, p_lease uuid, p_outcome text,
    p_provider_reference text, p_retry_seconds integer) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_delivery notifications.email_deliveries%ROWTYPE;
    v_status text;
    v_reason text;
    v_open boolean;
    v_due timestamptz;
BEGIN
    IF p_outcome IS NULL
       OR p_outcome NOT IN ('ACCEPTED','TRANSIENT','RATE_LIMITED','PERMANENT','NO_ANSWER','DUPLICATE')
       OR (p_outcome = 'ACCEPTED' AND (p_provider_reference IS NULL OR p_provider_reference !~ '^[!-~]{1,200}$'))
       OR (p_outcome IN ('TRANSIENT','RATE_LIMITED','NO_ANSWER')
           AND (p_retry_seconds IS NULL OR p_retry_seconds NOT BETWEEN 1 AND 86400)) THEN
        RAISE EXCEPTION 'invalid outcome' USING ERRCODE = 'NT400';
    END IF;
    SELECT * INTO v_delivery FROM notifications.email_deliveries d WHERE d.id = p_delivery FOR UPDATE;
    IF NOT FOUND OR v_delivery.status <> 'SENDING' OR v_delivery.lease_token IS DISTINCT FROM p_lease THEN
        RAISE EXCEPTION 'the lease is no longer held' USING ERRCODE = 'NT409';
    END IF;
    v_open := v_delivery.idempotent_until - interval '30 seconds' > clock_timestamp();
    v_due := clock_timestamp() + make_interval(secs => coalesce(p_retry_seconds, 0));
    IF p_outcome = 'NO_ANSWER' AND v_open THEN
        v_due := least(v_due, v_delivery.idempotent_until - interval '30 seconds');
    END IF;
    IF p_outcome = 'ACCEPTED' THEN
        v_status := 'ACCEPTED';
    ELSIF p_outcome = 'PERMANENT' THEN
        v_status := 'FAILED'; v_reason := 'PERMANENT';
    ELSIF p_outcome = 'DUPLICATE' THEN
        v_status := 'UNCERTAIN'; v_reason := 'ALREADY_PROCESSED';
    ELSIF p_outcome = 'NO_ANSWER' AND NOT v_delivery.required
          AND (NOT v_open OR v_delivery.attempts >= v_delivery.max_attempts) THEN
        v_status := 'UNCERTAIN'; v_reason := 'NO_ANSWER';
    ELSIF v_delivery.attempts >= v_delivery.max_attempts THEN
        v_status := 'FAILED'; v_reason := 'EXHAUSTED';
    ELSIF v_delivery.expires_at <= v_due THEN
        v_status := 'EXPIRED';
    ELSE
        v_status := 'PENDING';
    END IF;
    UPDATE notifications.email_deliveries d SET status = v_status, failure_reason = v_reason,
        last_outcome = p_outcome, lease_token = NULL, locked_until = NULL,
        provider_reference = CASE WHEN v_status = 'ACCEPTED' THEN p_provider_reference END,
        accepted_at = CASE WHEN v_status = 'ACCEPTED' THEN clock_timestamp() END,
        available_at = CASE WHEN v_status = 'PENDING' THEN v_due ELSE d.available_at END,
        updated_at = clock_timestamp()
    WHERE d.id = p_delivery;
    RETURN v_status;
END;
$$;

---------------------------------------------------------------------------
-- In-app notifications (IMP-P15-009)
---------------------------------------------------------------------------
CREATE FUNCTION withdrawals.customer_notifications(p_customer uuid, p_before timestamptz, p_before_id uuid,
    p_limit integer, p_unread_only boolean)
RETURNS TABLE(notification_id uuid, kind text, category text, tone text, title text, body text, link text,
    transaction_reference text, required boolean, email_status text, created_at timestamptz, created_at_text text,
    read_at text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
BEGIN
    IF p_customer IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
       OR (p_before IS NULL) <> (p_before_id IS NULL) THEN
        RAISE EXCEPTION 'invalid page request' USING ERRCODE = 'NT400';
    END IF;
    RETURN QUERY
    SELECT n.id, n.kind, n.category, n.tone, n.title, n.body, n.link, n.transaction_reference, n.required,
           d.status, n.created_at, withdrawals.utc(n.created_at), withdrawals.utc(n.read_at)
    FROM notifications.notifications n
    LEFT JOIN notifications.email_deliveries d ON d.notification_id = n.id
    WHERE n.user_id = p_customer
      AND (NOT coalesce(p_unread_only, false) OR n.read_at IS NULL)
      AND (p_before IS NULL OR (n.created_at, n.id) < (p_before, p_before_id))
    ORDER BY n.created_at DESC, n.id DESC
    LIMIT p_limit;
END;
$$;

CREATE FUNCTION withdrawals.unread_notifications(p_customer uuid) RETURNS integer
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT least(count(*), 1000)::integer FROM notifications.notifications n
    WHERE n.user_id = p_customer AND n.read_at IS NULL;
$$;

-- Marks one of the customer's notifications read (idempotent). NT404 for any
-- other notification, including another customer's.
CREATE FUNCTION withdrawals.read_notification(p_customer uuid, p_notification uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_read timestamptz;
BEGIN
    UPDATE notifications.notifications n SET read_at = coalesce(n.read_at, clock_timestamp())
    WHERE n.id = p_notification AND n.user_id = p_customer
    RETURNING n.read_at INTO v_read;
    IF v_read IS NULL THEN
        RAISE EXCEPTION 'notification not found' USING ERRCODE = 'NT404';
    END IF;
    RETURN withdrawals.utc(v_read);
END;
$$;

CREATE FUNCTION withdrawals.read_all_notifications(p_customer uuid) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_count integer;
BEGIN
    UPDATE notifications.notifications n SET read_at = clock_timestamp()
    WHERE n.user_id = p_customer AND n.read_at IS NULL;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$;

---------------------------------------------------------------------------
-- Payment requests (DEC-038)
---------------------------------------------------------------------------
-- A request's state, derived from its payments: PAID once a linked internal
-- transfer completed; PROCESSING while its transfer is under way (even past
-- expiry, as a payment submitted in time still settles) or, before expiry,
-- while a linked quote is still usable; otherwise CANCELLED, EXPIRED or OPEN.
CREATE FUNCTION withdrawals.payment_request_state(p_request uuid)
RETURNS TABLE(status text, transaction_id uuid, live_quote uuid, live_payer uuid, live_submitted boolean)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE WHEN paid.transaction_id IS NOT NULL THEN 'PAID'
                WHEN r.status = 'CANCELLED' THEN 'CANCELLED'
                WHEN live.quote_id IS NOT NULL THEN 'PROCESSING'
                WHEN r.expires_at <= clock_timestamp() THEN 'EXPIRED'
                ELSE 'OPEN' END,
           coalesce(paid.transaction_id, live.transaction_id), live.quote_id, live.payer_id, live.submitted
    FROM payments.payment_requests r
    LEFT JOIN LATERAL (SELECT w.transaction_id FROM payments.payment_request_quotes l
                       JOIN payments.withdrawals w ON w.quote_id = l.quote_id
                       WHERE l.request_id = r.id AND w.status = 'COMPLETED' LIMIT 1) paid ON true
    LEFT JOIN LATERAL (SELECT l.quote_id, l.payer_id, w.transaction_id, w.id IS NOT NULL AS submitted
                       FROM payments.payment_request_quotes l
                       JOIN payments.withdrawal_quotes q ON q.id = l.quote_id
                       LEFT JOIN payments.withdrawals w ON w.quote_id = l.quote_id
                       WHERE l.request_id = r.id
                         AND ((w.id IS NULL AND q.used_at IS NULL AND q.expires_at > clock_timestamp()
                               AND r.expires_at > clock_timestamp()
                               AND EXISTS (SELECT 1 FROM identity.verification_challenges c
                                           WHERE c.id = q.challenge_id AND c.revoked_at IS NULL))
                              OR (w.id IS NOT NULL AND w.status NOT IN ('COMPLETED','FAILED','CANCELLED')))
                       ORDER BY l.created_at DESC LIMIT 1) live ON true
    WHERE r.id = p_request;
$$;

CREATE FUNCTION withdrawals.payment_request_view(p_request uuid)
RETURNS TABLE(request_id uuid, token text, asset text, accounting_precision smallint, amount_minor text,
    description text, status text, transaction_reference text, expires_at text, created_at timestamptz,
    created_at_text text, requester_username text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT r.id, r.token, a.symbol, a.accounting_precision, r.amount_minor::text, r.description, s.status,
           (SELECT t.public_reference FROM payments.transactions t WHERE t.id = s.transaction_id),
           withdrawals.utc(r.expires_at), r.created_at, withdrawals.utc(r.created_at), withdrawals.username(r.user_id)
    FROM payments.payment_requests r
    JOIN wallets.assets a ON a.id = r.asset_id
    CROSS JOIN LATERAL withdrawals.payment_request_state(r.id) s
    WHERE r.id = p_request;
$$;

-- Creates a request to be paid in USDC or USDT, optionally of an exact
-- amount. The requester needs an active username (payers see it) and an
-- unrestricted account. At most 20 open requests and 50 new ones a day.
CREATE FUNCTION withdrawals.create_payment_request(p_customer uuid, p_token text, p_asset text, p_amount text,
    p_description text, p_expires_in_hours integer)
RETURNS TABLE(request_id uuid, token text, asset text, accounting_precision smallint, amount_minor text,
    description text, status text, transaction_reference text, expires_at text, created_at timestamptz,
    created_at_text text, requester_username text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_asset record;
    v_amount numeric;
    v_description text := nullif(btrim(p_description), '');
    v_id uuid;
BEGIN
    IF p_customer IS NULL OR p_token !~ '^[A-Za-z0-9_-]{43}$' OR p_expires_in_hours IS NULL
       OR p_expires_in_hours NOT BETWEEN 1 AND 720
       OR (v_description IS NOT NULL AND (length(v_description) > 140 OR v_description ~ '[[:cntrl:]]')) THEN
        RAISE EXCEPTION 'invalid payment request' USING ERRCODE = 'WD001';
    END IF;
    -- Only the granted columns: the owner reads wallets.assets column by column.
    SELECT a.id, a.symbol, a.accounting_precision INTO v_asset
    FROM wallets.assets a WHERE a.symbol = p_asset AND a.symbol IN ('USDC','USDT');
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unsupported asset' USING ERRCODE = 'WD003';
    END IF;
    IF p_amount IS NOT NULL THEN
        v_amount := withdrawals.decimal_minor(p_amount, v_asset.accounting_precision, 'EXACT');
        IF v_amount IS NULL OR v_amount <= 0 OR v_amount >= 10::numeric ^ 24 THEN
            RAISE EXCEPTION 'invalid amount' USING ERRCODE = 'WD002';
        END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('deypay.payment_requests'), hashtext(p_customer::text));
    IF EXISTS (SELECT 1 FROM identity.users u WHERE u.id = p_customer
               AND u.status IN ('RESTRICTED','SUSPENDED','CLOSED'))
       OR EXISTS (SELECT 1 FROM compliance.account_restrictions x WHERE x.user_id = p_customer AND x.active) THEN
        RAISE EXCEPTION 'the account cannot receive payments now' USING ERRCODE = 'WD008';
    END IF;
    IF withdrawals.username(p_customer) IS NULL THEN
        RAISE EXCEPTION 'a username is required' USING ERRCODE = 'PR003';
    END IF;
    IF (SELECT count(*) FROM payments.payment_requests r CROSS JOIN LATERAL withdrawals.payment_request_state(r.id) s
        WHERE r.user_id = p_customer AND r.status = 'OPEN' AND r.expires_at > clock_timestamp()
          AND s.status IN ('OPEN','PROCESSING')) >= 20
       OR (SELECT count(*) FROM payments.payment_requests r
           WHERE r.user_id = p_customer AND r.created_at > clock_timestamp() - interval '24 hours') >= 50 THEN
        RAISE EXCEPTION 'too many payment requests' USING ERRCODE = 'PR429';
    END IF;
    INSERT INTO payments.payment_requests(user_id, token, token_sha256, asset_id, amount_minor, description,
        expires_at)
    VALUES (p_customer, p_token, sha256(convert_to(p_token, 'UTF8')), v_asset.id, v_amount, v_description,
        clock_timestamp() + make_interval(hours => p_expires_in_hours))
    RETURNING id INTO v_id;
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('CUSTOMER', p_customer, 'PAYMENT_REQUEST_CREATED', 'PAYMENT_REQUEST', v_id,
        jsonb_build_object('asset', v_asset.symbol, 'amount_minor', v_amount::text,
            'expires_in_hours', p_expires_in_hours));
    RETURN QUERY SELECT * FROM withdrawals.payment_request_view(v_id);
END;
$$;

CREATE FUNCTION withdrawals.customer_payment_requests(p_customer uuid, p_before timestamptz, p_before_id uuid,
    p_limit integer)
RETURNS TABLE(request_id uuid, token text, asset text, accounting_precision smallint, amount_minor text,
    description text, status text, transaction_reference text, expires_at text, created_at timestamptz,
    created_at_text text, requester_username text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
BEGIN
    IF p_customer IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
       OR (p_before IS NULL) <> (p_before_id IS NULL) THEN
        RAISE EXCEPTION 'invalid page request' USING ERRCODE = 'WD001';
    END IF;
    RETURN QUERY
    SELECT v.* FROM payments.payment_requests r CROSS JOIN LATERAL withdrawals.payment_request_view(r.id) v
    WHERE r.user_id = p_customer
      AND (p_before IS NULL OR (r.created_at, r.id) < (p_before, p_before_id))
    ORDER BY r.created_at DESC, r.id DESC
    LIMIT p_limit;
END;
$$;

CREATE FUNCTION withdrawals.customer_payment_request(p_customer uuid, p_request uuid)
RETURNS TABLE(request_id uuid, token text, asset text, accounting_precision smallint, amount_minor text,
    description text, status text, transaction_reference text, expires_at text, created_at timestamptz,
    created_at_text text, requester_username text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT v.* FROM payments.payment_requests r CROSS JOIN LATERAL withdrawals.payment_request_view(r.id) v
    WHERE r.id = p_request AND r.user_id = p_customer;
$$;

-- Cancels an open request. Refused (PR002) while a payment of it is under
-- way, and (PR001) once it is paid, expired or cancelled.
CREATE FUNCTION withdrawals.cancel_payment_request(p_customer uuid, p_request uuid)
RETURNS TABLE(request_id uuid, token text, asset text, accounting_precision smallint, amount_minor text,
    description text, status text, transaction_reference text, expires_at text, created_at timestamptz,
    created_at_text text, requester_username text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_state text;
BEGIN
    PERFORM 1 FROM payments.payment_requests r WHERE r.id = p_request AND r.user_id = p_customer FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'payment request not found' USING ERRCODE = 'WD020';
    END IF;
    SELECT s.status INTO v_state FROM withdrawals.payment_request_state(p_request) s;
    IF v_state = 'PROCESSING' THEN
        RAISE EXCEPTION 'a payment of this request is under way' USING ERRCODE = 'PR002';
    ELSIF v_state <> 'OPEN' THEN
        RAISE EXCEPTION 'the payment request is no longer open' USING ERRCODE = 'PR001';
    END IF;
    UPDATE payments.payment_requests r SET status = 'CANCELLED', cancelled_at = clock_timestamp()
    WHERE r.id = p_request;
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('CUSTOMER', p_customer, 'PAYMENT_REQUEST_CANCELLED', 'PAYMENT_REQUEST', p_request, '{}'::jsonb);
    RETURN QUERY SELECT * FROM withdrawals.payment_request_view(p_request);
END;
$$;

-- What anyone holding the link may see: the requester's username, the asset,
-- the amount and description, and whether the request can be paid. Nothing
-- about the requester's account, wallets or payer.
CREATE FUNCTION withdrawals.resolve_payment_request(p_token text)
RETURNS TABLE(requester_username text, asset text, accounting_precision smallint, amount_minor text,
    description text, status text, expires_at text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT v.requester_username, v.asset, v.accounting_precision, v.amount_minor, v.description,
           CASE WHEN v.status = 'PROCESSING' THEN 'OPEN' ELSE v.status END, v.expires_at
    FROM payments.payment_requests r CROSS JOIN LATERAL withdrawals.payment_request_view(r.id) v
    WHERE p_token ~ '^[A-Za-z0-9_-]{43}$' AND r.token_sha256 = sha256(convert_to(p_token, 'UTF8'));
$$;

-- Quotes the internal transfer that pays a request, through the ordinary
-- internal transfer quote (eligibility, limits, holdings and confirmation
-- challenge unchanged). Only one payment of a request can be under way: a
-- payer's own unconfirmed earlier quote is withdrawn, anyone else's live
-- payment refuses the quote (PR002). The payer confirms and submits the
-- returned quote exactly like any other internal transfer.
CREATE FUNCTION withdrawals.quote_payment_request(p_customer uuid, p_session_digest text, p_token text,
    p_network text, p_amount text)
RETURNS TABLE(quote_id uuid, challenge_id uuid, expires_at text, asset text, accounting_precision smallint,
    network_code text, network_name text, chain_family text, recipient_username text, amount_minor text,
    network_fee_minor text, service_fee_minor text, total_minor text, receive_minor text, available_minor text,
    verification_method text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_request payments.payment_requests%ROWTYPE;
    v_state record;
    v_symbol text;
    v_precision integer;
    v_amount numeric;
    v_quote record;
BEGIN
    IF p_token IS NULL OR p_token !~ '^[A-Za-z0-9_-]{43}$' THEN
        RAISE EXCEPTION 'payment request not found' USING ERRCODE = 'PR001';
    END IF;
    PERFORM payments.active_session(p_customer, p_session_digest);
    SELECT * INTO v_request FROM payments.payment_requests r
    WHERE r.token_sha256 = sha256(convert_to(p_token, 'UTF8')) FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'payment request not found' USING ERRCODE = 'PR001';
    END IF;
    IF v_request.user_id = p_customer THEN
        RAISE EXCEPTION 'a customer cannot pay their own request' USING ERRCODE = 'WD027';
    END IF;
    SELECT * INTO v_state FROM withdrawals.payment_request_state(v_request.id) s;
    IF v_state.status = 'PROCESSING' AND v_state.live_payer = p_customer AND NOT v_state.live_submitted THEN
        -- The payer's own earlier quote: withdraw it if it is not yet confirmed.
        UPDATE identity.verification_challenges c SET revoked_at = clock_timestamp()
        FROM payments.withdrawal_quotes q
        WHERE q.id = v_state.live_quote AND c.id = q.challenge_id AND c.consumed_at IS NULL AND c.revoked_at IS NULL;
        SELECT * INTO v_state FROM withdrawals.payment_request_state(v_request.id) s;
    END IF;
    IF v_state.status = 'PROCESSING' THEN
        RAISE EXCEPTION 'a payment of this request is under way' USING ERRCODE = 'PR002';
    ELSIF v_state.status <> 'OPEN' THEN
        RAISE EXCEPTION 'the payment request is no longer open' USING ERRCODE = 'PR001';
    END IF;
    SELECT a.symbol, a.accounting_precision INTO v_symbol, v_precision FROM wallets.assets a
    WHERE a.id = v_request.asset_id;
    v_amount := withdrawals.decimal_minor(p_amount, v_precision, 'EXACT');
    IF v_request.amount_minor IS NOT NULL THEN
        IF p_amount IS NOT NULL AND v_amount IS DISTINCT FROM v_request.amount_minor THEN
            RAISE EXCEPTION 'the amount is fixed by the request' USING ERRCODE = 'WD002';
        END IF;
        v_amount := v_request.amount_minor;
    ELSIF v_amount IS NULL OR v_amount <= 0 OR v_amount >= 10::numeric ^ 24 THEN
        RAISE EXCEPTION 'an amount is required' USING ERRCODE = 'WD002';
    END IF;
    SELECT * INTO v_quote FROM withdrawals.quote_internal_transfer(p_customer, p_session_digest, v_request.user_id,
        v_symbol, p_network, v_amount::text) x;
    INSERT INTO payments.payment_request_quotes(quote_id, request_id, payer_id)
    VALUES (v_quote.quote_id, v_request.id, p_customer);
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('CUSTOMER', p_customer, 'PAYMENT_REQUEST_QUOTED', 'PAYMENT_REQUEST', v_request.id,
        jsonb_build_object('quote_id', v_quote.quote_id));
    RETURN QUERY SELECT v_quote.quote_id, v_quote.challenge_id, v_quote.expires_at, v_quote.asset,
        v_quote.accounting_precision, v_quote.network_code, v_quote.network_name, v_quote.chain_family,
        v_quote.recipient_username, v_quote.amount_minor, v_quote.network_fee_minor, v_quote.service_fee_minor,
        v_quote.total_minor, v_quote.receive_minor, v_quote.available_minor, v_quote.verification_method;
END;
$$;

-- The financial submission boundary. A quote taken for a payment request is
-- an ordinary internal-transfer quote, and withdrawals.submit_withdrawal
-- accepts it with its usual checks (session, proof, eligibility, limits,
-- balance). This trigger adds the request's own rules inside that same
-- transaction, under the request's row lock, which quoting and cancelling
-- also take; so cancellation, expiry and a competing payer cannot race the
-- submission. A replayed submission returns its first result before any
-- insert, so an idempotent retry after expiry is unaffected, and a transfer
-- accepted before expiry settles normally.
CREATE FUNCTION withdrawals.guard_payment_request_submission() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_link payments.payment_request_quotes%ROWTYPE;
    v_request payments.payment_requests%ROWTYPE;
BEGIN
    SELECT * INTO v_link FROM payments.payment_request_quotes l WHERE l.quote_id = NEW.quote_id;
    IF NOT FOUND THEN
        RETURN NEW;
    END IF;
    SELECT * INTO v_request FROM payments.payment_requests r WHERE r.id = v_link.request_id FOR UPDATE;
    -- The quote pays exactly this request, from its payer, to its requester.
    IF v_link.payer_id <> NEW.user_id OR NEW.recipient_user_id IS DISTINCT FROM v_request.user_id
       OR NEW.asset_id <> v_request.asset_id
       OR (v_request.amount_minor IS NOT NULL AND NEW.amount_minor <> v_request.amount_minor) THEN
        RAISE EXCEPTION 'this quote does not match the payment request' USING ERRCODE = 'PR004';
    END IF;
    IF EXISTS (SELECT 1 FROM payments.payment_request_quotes l
               JOIN payments.withdrawals w ON w.quote_id = l.quote_id
               WHERE l.request_id = v_request.id AND w.status = 'COMPLETED')
       OR v_request.status <> 'OPEN' OR v_request.expires_at <= clock_timestamp() THEN
        RAISE EXCEPTION 'the payment request is no longer open' USING ERRCODE = 'PR001';
    END IF;
    IF EXISTS (SELECT 1 FROM payments.payment_request_quotes l
               JOIN payments.withdrawals w ON w.quote_id = l.quote_id
               WHERE l.request_id = v_request.id AND w.status NOT IN ('FAILED','CANCELLED')) THEN
        RAISE EXCEPTION 'a payment of this request is under way' USING ERRCODE = 'PR002';
    END IF;
    -- Only the request's latest quote may be submitted.
    IF EXISTS (SELECT 1 FROM payments.payment_request_quotes l
               WHERE l.request_id = v_request.id AND l.quote_id <> v_link.quote_id
                 AND (l.created_at, l.quote_id) > (v_link.created_at, v_link.quote_id)) THEN
        RAISE EXCEPTION 'this quote was replaced by a newer one' USING ERRCODE = 'PR005';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_payment_request_submission BEFORE INSERT ON payments.withdrawals
    FOR EACH ROW EXECUTE FUNCTION withdrawals.guard_payment_request_submission();

---------------------------------------------------------------------------
-- Support cases (DEC-039)
---------------------------------------------------------------------------
CREATE FUNCTION withdrawals.support_publish(p_case uuid, p_event text) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO integrations.outbox_events(aggregate_type, aggregate_id, event_type, payload)
    SELECT 'support.case', c.id, p_event, jsonb_build_object('case_id', c.id, 'customer_id', c.user_id,
        'reference', c.reference, 'status', c.status, 'category', c.category)
    FROM support.cases c WHERE c.id = p_case;
$$;

CREATE FUNCTION withdrawals.support_case_view(p_case uuid)
RETURNS TABLE(case_id uuid, reference text, category text, subject text, status text, priority text,
    transaction_reference text, created_at timestamptz, created_at_text text, updated_at text, messages jsonb)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT c.id, c.reference, c.category, c.subject, c.status, c.priority,
           (SELECT t.public_reference FROM payments.transactions t WHERE t.id = c.transaction_id),
           c.created_at, withdrawals.utc(c.created_at), withdrawals.utc(c.updated_at),
           coalesce((SELECT jsonb_agg(jsonb_build_object('id', m.id, 'author',
                         CASE m.author_type WHEN 'CUSTOMER' THEN 'customer' ELSE 'support' END,
                         'body', m.body, 'created_at', withdrawals.utc(m.created_at)) ORDER BY m.created_at, m.id)
                     FROM support.messages m WHERE m.case_id = c.id AND NOT m.internal_only), '[]'::jsonb)
    FROM support.cases c WHERE c.id = p_case;
$$;

-- Opens a case (idempotent on the customer's key). A transaction reference
-- must be one of the customer's own transactions (SP404). Rate limits: at most
-- 10 cases a day and 10 unresolved at once (SP429).
CREATE FUNCTION withdrawals.create_support_case(p_customer uuid, p_idempotency_key text, p_category text,
    p_subject text, p_description text, p_transaction_reference text)
RETURNS TABLE(replayed boolean, case_id uuid, reference text, category text, subject text, status text,
    priority text, transaction_reference text, created_at timestamptz, created_at_text text, updated_at text,
    messages jsonb)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_existing support.cases%ROWTYPE;
    v_transaction uuid;
    v_subject text := btrim(p_subject);
    v_body text := btrim(p_description);
    v_id uuid;
BEGIN
    IF p_customer IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9_.:-]{8,128}$'
       OR p_category NOT IN ('DEPOSIT_NOT_RECEIVED','WITHDRAWAL_PROBLEM','BANK_PAYMENT_PROBLEM',
           'CONVERSION_PROBLEM','PENDING_TRANSACTION','FAILED_TRANSACTION','REFUND_NOT_RECEIVED',
           'INCORRECT_PAYMENT_DETAILS','ACCOUNT_SECURITY','GENERAL')
       OR v_subject IS NULL OR length(v_subject) NOT BETWEEN 3 AND 120 OR v_subject ~ '[[:cntrl:]]'
       OR v_body IS NULL OR length(v_body) NOT BETWEEN 10 AND 4000 THEN
        RAISE EXCEPTION 'invalid support case' USING ERRCODE = 'SP400';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('deypay.support_cases'), hashtext(p_customer::text));
    SELECT * INTO v_existing FROM support.cases c WHERE c.user_id = p_customer AND c.idempotency_key = p_idempotency_key;
    IF FOUND THEN
        IF v_existing.category <> p_category OR v_existing.subject <> v_subject THEN
            RAISE EXCEPTION 'the key was used for another case' USING ERRCODE = 'WD010';
        END IF;
        RETURN QUERY SELECT true, v.* FROM withdrawals.support_case_view(v_existing.id) v;
        RETURN;
    END IF;
    IF nullif(btrim(p_transaction_reference), '') IS NOT NULL THEN
        IF length(p_transaction_reference) > 64 THEN
            RAISE EXCEPTION 'invalid support case' USING ERRCODE = 'SP400';
        END IF;
        v_transaction := withdrawals.customer_transaction(p_customer, p_transaction_reference);
        IF v_transaction IS NULL THEN
            RAISE EXCEPTION 'transaction not found' USING ERRCODE = 'SP404';
        END IF;
    END IF;
    IF (SELECT count(*) FROM support.cases c WHERE c.user_id = p_customer
        AND c.created_at > clock_timestamp() - interval '24 hours') >= 10
       OR (SELECT count(*) FROM support.cases c WHERE c.user_id = p_customer
           AND c.status NOT IN ('RESOLVED','CLOSED')) >= 10 THEN
        RAISE EXCEPTION 'too many support cases' USING ERRCODE = 'SP429';
    END IF;
    INSERT INTO support.cases(reference, user_id, category, subject, priority, transaction_id, idempotency_key)
    VALUES ('SUP-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10)), p_customer, p_category,
        v_subject, CASE WHEN p_category IN ('REFUND_NOT_RECEIVED','ACCOUNT_SECURITY','DEPOSIT_NOT_RECEIVED')
                        THEN 'HIGH' ELSE 'NORMAL' END,
        v_transaction, p_idempotency_key)
    RETURNING id INTO v_id;
    INSERT INTO support.messages(case_id, author_type, author_id, body) VALUES (v_id, 'CUSTOMER', p_customer, v_body);
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('CUSTOMER', p_customer, 'SUPPORT_CASE_CREATED', 'SUPPORT_CASE', v_id,
        jsonb_build_object('category', p_category, 'transaction_id', v_transaction));
    PERFORM withdrawals.support_publish(v_id, 'SUPPORT_CASE_CREATED');
    RETURN QUERY SELECT false, v.* FROM withdrawals.support_case_view(v_id) v;
END;
$$;

CREATE FUNCTION withdrawals.customer_support_cases(p_customer uuid, p_before timestamptz, p_before_id uuid,
    p_limit integer)
RETURNS TABLE(case_id uuid, reference text, category text, subject text, status text, priority text,
    transaction_reference text, created_at timestamptz, created_at_text text, updated_at text, messages jsonb)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
BEGIN
    IF p_customer IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
       OR (p_before IS NULL) <> (p_before_id IS NULL) THEN
        RAISE EXCEPTION 'invalid page request' USING ERRCODE = 'SP400';
    END IF;
    RETURN QUERY
    SELECT v.case_id, v.reference, v.category, v.subject, v.status, v.priority, v.transaction_reference,
           v.created_at, v.created_at_text, v.updated_at, '[]'::jsonb
    FROM support.cases c CROSS JOIN LATERAL withdrawals.support_case_view(c.id) v
    WHERE c.user_id = p_customer AND (p_before IS NULL OR (c.created_at, c.id) < (p_before, p_before_id))
    ORDER BY c.created_at DESC, c.id DESC
    LIMIT p_limit;
END;
$$;

-- One of the customer's own cases with its customer-visible conversation.
-- Internal notes are never returned.
CREATE FUNCTION withdrawals.customer_support_case(p_customer uuid, p_case uuid)
RETURNS TABLE(case_id uuid, reference text, category text, subject text, status text, priority text,
    transaction_reference text, created_at timestamptz, created_at_text text, updated_at text, messages jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT v.* FROM support.cases c CROSS JOIN LATERAL withdrawals.support_case_view(c.id) v
    WHERE c.id = p_case AND c.user_id = p_customer;
$$;

-- Adds the customer's reply. A closed case takes no replies (SP409); a reply
-- reopens a resolved case or one awaiting the customer. At most 20 replies
-- an hour per customer (SP429).
CREATE FUNCTION withdrawals.reply_support_case(p_customer uuid, p_case uuid, p_body text)
RETURNS TABLE(case_id uuid, reference text, category text, subject text, status text, priority text,
    transaction_reference text, created_at timestamptz, created_at_text text, updated_at text, messages jsonb)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_case support.cases%ROWTYPE;
    v_body text := btrim(p_body);
BEGIN
    IF v_body IS NULL OR length(v_body) NOT BETWEEN 1 AND 4000 THEN
        RAISE EXCEPTION 'invalid reply' USING ERRCODE = 'SP400';
    END IF;
    SELECT * INTO v_case FROM support.cases c WHERE c.id = p_case AND c.user_id = p_customer FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'support case not found' USING ERRCODE = 'SP404';
    END IF;
    IF v_case.status = 'CLOSED' THEN
        RAISE EXCEPTION 'the case is closed' USING ERRCODE = 'SP409';
    END IF;
    IF (SELECT count(*) FROM support.messages m WHERE m.author_type = 'CUSTOMER' AND m.author_id = p_customer
        AND m.created_at > clock_timestamp() - interval '1 hour') >= 20 THEN
        RAISE EXCEPTION 'too many replies' USING ERRCODE = 'SP429';
    END IF;
    INSERT INTO support.messages(case_id, author_type, author_id, body)
    VALUES (p_case, 'CUSTOMER', p_customer, v_body);
    UPDATE support.cases c SET status = CASE WHEN c.status IN ('RESOLVED','AWAITING_CUSTOMER') THEN 'OPEN'
                                             ELSE c.status END,
        resolved_at = CASE WHEN c.status = 'RESOLVED' THEN NULL ELSE c.resolved_at END,
        updated_at = clock_timestamp()
    WHERE c.id = p_case;
    PERFORM withdrawals.support_publish(p_case, 'SUPPORT_CUSTOMER_REPLIED');
    RETURN QUERY SELECT * FROM withdrawals.support_case_view(p_case);
END;
$$;

-- The customer closes their own case. Closing is final.
CREATE FUNCTION withdrawals.close_support_case(p_customer uuid, p_case uuid)
RETURNS TABLE(case_id uuid, reference text, category text, subject text, status text, priority text,
    transaction_reference text, created_at timestamptz, created_at_text text, updated_at text, messages jsonb)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    UPDATE support.cases c SET status = 'CLOSED', closed_at = clock_timestamp(), updated_at = clock_timestamp()
    WHERE c.id = p_case AND c.user_id = p_customer AND c.status <> 'CLOSED';
    IF NOT FOUND THEN
        IF EXISTS (SELECT 1 FROM support.cases c WHERE c.id = p_case AND c.user_id = p_customer) THEN
            RAISE EXCEPTION 'the case is closed' USING ERRCODE = 'SP409';
        END IF;
        RAISE EXCEPTION 'support case not found' USING ERRCODE = 'SP404';
    END IF;
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('CUSTOMER', p_customer, 'SUPPORT_CASE_CLOSED', 'SUPPORT_CASE', p_case, '{}'::jsonb);
    PERFORM withdrawals.support_publish(p_case, 'SUPPORT_CASE_CLOSED');
    RETURN QUERY SELECT * FROM withdrawals.support_case_view(p_case);
END;
$$;

-- Operator interface for Batch 5 (deypay_ledger_controller): the queue, a
-- case with its internal notes and the customer's transaction context, and
-- replies or status changes. None of these can change money.
CREATE FUNCTION withdrawals.support_queue(p_actor uuid, p_status text)
RETURNS TABLE(case_id uuid, reference text, customer_id uuid, category text, subject text, status text,
    priority text, transaction_reference text, created_at text, updated_at text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_actor uuid := ledger.authenticated_operator(p_actor, 'SUPPORT_CASE_VIEW');
BEGIN
    RETURN QUERY
    SELECT c.id, c.reference, c.user_id, c.category, c.subject, c.status, c.priority,
           (SELECT t.public_reference FROM payments.transactions t WHERE t.id = c.transaction_id),
           withdrawals.utc(c.created_at), withdrawals.utc(c.updated_at)
    FROM support.cases c
    WHERE (p_status IS NULL AND c.status <> 'CLOSED') OR c.status = p_status
    ORDER BY CASE c.priority WHEN 'HIGH' THEN 0 ELSE 1 END, c.updated_at
    LIMIT 200;
END;
$$;

CREATE FUNCTION withdrawals.support_case_detail(p_actor uuid, p_case uuid)
RETURNS TABLE(case_id uuid, reference text, customer_id uuid, category text, subject text, status text,
    priority text, transaction_reference text, transaction_status text, refund_status text, messages jsonb)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_actor uuid := ledger.authenticated_operator(p_actor, 'SUPPORT_CASE_VIEW');
BEGIN
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('ADMIN', v_actor, 'SUPPORT_CASE_VIEWED', 'SUPPORT_CASE', p_case, '{}'::jsonb);
    RETURN QUERY
    SELECT c.id, c.reference, c.user_id, c.category, c.subject, c.status, c.priority, t.public_reference,
           t.status::text,
           (SELECT r.status FROM payments.payment_orders o JOIN payments.payment_refunds r ON r.order_id = o.id
            WHERE o.transaction_id = t.id),
           coalesce((SELECT jsonb_agg(jsonb_build_object('id', m.id, 'author_type', m.author_type,
                         'author_id', m.author_id, 'body', m.body, 'internal_only', m.internal_only,
                         'created_at', withdrawals.utc(m.created_at)) ORDER BY m.created_at, m.id)
                     FROM support.messages m WHERE m.case_id = c.id), '[]'::jsonb)
    FROM support.cases c LEFT JOIN payments.transactions t ON t.id = c.transaction_id
    WHERE c.id = p_case;
END;
$$;

CREATE FUNCTION withdrawals.support_respond(p_actor uuid, p_case uuid, p_body text, p_internal_only boolean,
    p_status text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := ledger.authenticated_operator(p_actor, 'SUPPORT_CASE_RESPOND');
    v_case support.cases%ROWTYPE;
    v_body text := nullif(btrim(p_body), '');
BEGIN
    IF (v_body IS NULL AND p_status IS NULL) OR length(v_body) > 4000
       OR p_status NOT IN ('IN_PROGRESS','AWAITING_CUSTOMER','RESOLVED','CLOSED') THEN
        RAISE EXCEPTION 'invalid response' USING ERRCODE = 'SP400';
    END IF;
    SELECT * INTO v_case FROM support.cases c WHERE c.id = p_case FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'support case not found' USING ERRCODE = 'SP404';
    ELSIF v_case.status = 'CLOSED' THEN
        RAISE EXCEPTION 'the case is closed' USING ERRCODE = 'SP409';
    END IF;
    IF v_body IS NOT NULL THEN
        INSERT INTO support.messages(case_id, author_type, author_id, body, internal_only)
        VALUES (p_case, 'AGENT', v_actor, v_body, coalesce(p_internal_only, false));
    END IF;
    UPDATE support.cases c SET status = coalesce(p_status, CASE WHEN c.status = 'OPEN' AND v_body IS NOT NULL
                                                                     AND NOT coalesce(p_internal_only, false)
                                                                THEN 'IN_PROGRESS' ELSE c.status END),
        assigned_to = coalesce(c.assigned_to, v_actor),
        resolved_at = CASE WHEN p_status = 'RESOLVED' THEN clock_timestamp() ELSE c.resolved_at END,
        closed_at = CASE WHEN p_status = 'CLOSED' THEN clock_timestamp() ELSE c.closed_at END,
        updated_at = clock_timestamp()
    WHERE c.id = p_case
    RETURNING * INTO v_case;
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('ADMIN', v_actor, 'SUPPORT_CASE_RESPONDED', 'SUPPORT_CASE', p_case,
        jsonb_build_object('internal_only', coalesce(p_internal_only, false), 'status', v_case.status,
            'replied', v_body IS NOT NULL));
    IF v_body IS NOT NULL AND NOT coalesce(p_internal_only, false) THEN
        PERFORM withdrawals.support_publish(p_case, 'SUPPORT_AGENT_REPLIED');
    END IF;
    IF p_status = 'RESOLVED' THEN
        PERFORM withdrawals.support_publish(p_case, 'SUPPORT_CASE_RESOLVED');
    END IF;
    RETURN v_case.status;
END;
$$;

---------------------------------------------------------------------------
-- Every routine is reachable only through withdrawal-grants.psql.
---------------------------------------------------------------------------
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA withdrawals FROM PUBLIC;
REVOKE ALL ON SCHEMA notifications, support FROM PUBLIC;

---------------------------------------------------------------------------
-- Correction to 202612090002: PostgreSQL limits regular-expression
-- repetition counts to 255, so the 500-character explorer URL bound was an
-- invalid pattern that failed every completion reporting an explorer URL. The
-- bound is now a length check; nothing else in the function changes.
---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION withdrawals.complete_order(p_order uuid, p_answer jsonb, p_sha256 bytea) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
    v_quote payments.payment_quotes%ROWTYPE;
    v_fee payments.developer_fees%ROWTYPE;
    v_hash text := p_answer ->> 'hash';
    v_destination record;
    v_family text;
    v_reported numeric;
    v_symbol text;
    v_instance text;
    v_journal uuid;
    v_settles boolean;
    v_deposit uuid;
BEGIN
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE;
    SELECT * INTO v_quote FROM payments.payment_quotes q WHERE q.id = v_order.quote_id;
    v_settles := v_order.operation_type IN ('ONRAMP','CONVERSION');
    SELECT an.network_id, n.chain_family INTO v_destination FROM wallets.asset_networks an
    JOIN wallets.networks n ON n.id = an.network_id
    WHERE an.id = coalesce(v_quote.destination_asset_network_id, v_quote.source_asset_network_id);
    -- The deposit pipeline's own canonical form: lower-case hex on Polygon,
    -- the exact 64-byte base58 signature on Solana. Anything else is no hash.
    v_hash := deposits.canonical_tx_hash(v_destination.chain_family, v_hash);
    UPDATE payments.payment_orders o SET status = CASE WHEN v_settles THEN 'SETTLING' ELSE 'COMPLETED' END,
        status_reason = CASE WHEN v_settles AND v_hash IS NULL THEN 'DELIVERY_HASH_MISSING'
                             WHEN v_settles THEN 'AWAITING_DELIVERY_CREDIT' ELSE 'PROVIDER_COMPLETED' END,
        provider_status = 'COMPLETED', provider_hash = coalesce(o.provider_hash, v_hash),
        provider_completed_at = clock_timestamp(),
        explorer_url = CASE WHEN (p_answer ->> 'explorer_url') ~ '^https://[!-~]+$'
                                AND length(p_answer ->> 'explorer_url') <= 500
                            THEN p_answer ->> 'explorer_url' ELSE o.explorer_url END,
        delivered_amount_minor = withdrawals.decimal_minor(p_answer #>> '{destination,amount}',
            v_quote.destination_precision, 'FLOOR'),
        last_evidence_sha256 = p_sha256, lease_token = NULL, locked_until = NULL,
        completed_at = CASE WHEN v_settles THEN NULL ELSE clock_timestamp() END
    WHERE o.id = p_order;
    IF v_settles AND v_hash IS NOT NULL THEN
        PERFORM deposits.request_chain_recovery(v_destination.network_id, v_hash,
            (SELECT a.address FROM wallets.wallet_addresses a
             WHERE a.wallet_profile_id = (SELECT w.id FROM wallets.wallet_profiles w JOIN wallets.asset_networks an
                                            ON an.asset_id = w.asset_id
                                          WHERE w.user_id = v_order.user_id AND an.id = v_quote.destination_asset_network_id)
               AND a.asset_network_id = v_quote.destination_asset_network_id AND a.status = 'ACTIVE'
             ORDER BY a.created_at LIMIT 1),
            'PAYMENT_ORDER', NULL);
    END IF;
    SELECT * INTO v_fee FROM payments.developer_fees f WHERE f.order_id = p_order FOR UPDATE;
    IF FOUND AND v_fee.status = 'AUTHORIZED' THEN
        SELECT a.accounting_precision, a.symbol INTO v_reported, v_symbol FROM wallets.assets a WHERE a.id = v_fee.asset_id;
        v_reported := withdrawals.decimal_minor(p_answer #>> '{developer_fee,amount}', v_reported::integer, 'FLOOR');
        IF v_reported IS NULL OR v_reported <= 0 OR v_reported > v_fee.authorized_minor
           OR upper(coalesce(p_answer #>> '{developer_fee,currency}', v_symbol)) NOT IN (v_symbol, v_symbol || '0') THEN
            UPDATE payments.developer_fees f SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_FEE_DIFFERS',
                updated_at = clock_timestamp()
            WHERE f.id = v_fee.id;
        ELSE
            SELECT 'revenue.' || lower(p.provider_code) || '.' || n.code INTO v_instance
            FROM integrations.providers p, wallets.asset_networks an JOIN wallets.networks n ON n.id = an.network_id
            WHERE p.id = v_order.provider_id AND an.id = v_fee.asset_network_id;
            BEGIN
                v_journal := ledger.recognize_developer_fee('developer-fee-earned:' || v_fee.id::text, v_fee.asset_id,
                    v_instance, v_reported::text, CASE WHEN v_order.operation_type = 'ONRAMP' THEN '4120' ELSE '4130' END,
                    v_order.transaction_id);
                UPDATE payments.developer_fees f SET status = 'EARNED', earned_minor = v_reported,
                    earned_journal_id = v_journal, earned_at = clock_timestamp(),
                    status_reason = CASE WHEN v_reported < v_fee.authorized_minor THEN 'FEE_BELOW_AUTHORIZED' END,
                    updated_at = clock_timestamp()
                WHERE f.id = v_fee.id;
                PERFORM withdrawals.match_revenue(v_fee.id);
            EXCEPTION WHEN SQLSTATE 'LE008' OR SQLSTATE 'LE002' OR SQLSTATE 'LE003' THEN
                UPDATE payments.developer_fees f SET status = 'UNDER_REVIEW', status_reason = 'REVENUE_ACCOUNTS_NOT_OPEN',
                    updated_at = clock_timestamp()
                WHERE f.id = v_fee.id;
            END;
        END IF;
    END IF;
    PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_PROVIDER_COMPLETED', p_order, NULL,
        jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex'), 'transaction_hash', v_hash));
    IF NOT v_settles THEN
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_COMPLETED');
        RETURN 'COMPLETED';
    END IF;
    PERFORM withdrawals.order_publish(p_order, 'PAYMENT_SETTLING');
    -- The deposit pipeline may already have credited the delivery.
    v_deposit := withdrawals.delivery_deposit(p_order);
    IF v_deposit IS NOT NULL THEN
        RETURN withdrawals.settle_order(p_order, v_deposit, 'DELIVERY_CREDITED');
    END IF;
    RETURN 'SETTLING';
END;
$$;
