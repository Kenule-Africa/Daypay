-- Batch 5 (IMP-P16-003 – IMP-P16-009, -011): the administrative platform's
-- read models and the administrative wrappers around existing operator
-- routines. Decisions DEC-044 – DEC-048.
--
-- Every function acts for admin.actor() (the operator admin.bind()
-- established from a verified administrative session) and checks a named
-- permission. Domain decisions are never reimplemented here: corrections,
-- withdrawal and payment resolutions, deposit decisions, KYC review, support
-- replies, reconciliation and revenue all call the existing routines, which
-- re-check the operator, the permission and every financial rule.
--
-- Amounts are minor units as text with their asset and precision; nothing
-- here adds amounts of different assets, and gross volume is never labelled
-- revenue. Personal data is masked unless the viewer holds CUSTOMER_PII_VIEW
-- and asks to reveal it, which is audited.

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
CREATE FUNCTION admin.page_limit(p_limit integer) RETURNS integer
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT least(greatest(coalesce(p_limit, 50), 1), 100);
$$;

CREATE FUNCTION admin.context_session() RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT c.session_id FROM admin.operator_contexts c
    WHERE c.backend_pid = pg_catalog.pg_backend_pid() AND c.xact = pg_catalog.pg_current_xact_id_if_assigned();
$$;

CREATE FUNCTION admin.asset_json(p_asset uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT jsonb_build_object('id', a.id, 'symbol', a.symbol, 'precision', a.accounting_precision, 'type', a.asset_type)
    FROM wallets.assets a WHERE a.id = p_asset;
$$;

CREATE FUNCTION admin.is_customer(p_user uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT EXISTS (SELECT 1 FROM identity.users u WHERE u.id = p_user)
       AND NOT EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = p_user);
$$;

CREATE FUNCTION admin.display_name(p_user uuid, p_reveal boolean) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE WHEN p_reveal THEN p.first_name || ' ' || p.last_name
                ELSE p.first_name || ' ' || left(p.last_name, 1) || '.' END
    FROM customers.profiles p WHERE p.user_id = p_user;
$$;

CREATE FUNCTION admin.username(p_user uuid) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT u.normalized_username FROM customers.usernames u WHERE u.user_id = p_user AND u.is_active LIMIT 1;
$$;

CREATE FUNCTION admin.operator_name(p_user uuid) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT a.display_name FROM admin.administrators a WHERE a.user_id = p_user;
$$;

CREATE FUNCTION admin.hex_digest(p_hex text) RETURNS bytea
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF p_hex IS NULL THEN
        RETURN NULL;
    END IF;
    IF p_hex !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'an evidence digest is 64 lowercase hexadecimal characters' USING ERRCODE = 'AD422';
    END IF;
    RETURN decode(p_hex, 'hex');
END;
$$;

-- A short summary of a customer for lists and context panels.
CREATE FUNCTION admin.customer_summary(p_user uuid, p_reveal boolean) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT jsonb_build_object('id', u.id, 'username', admin.username(u.id),
        'name', admin.display_name(u.id, p_reveal),
        'email', CASE WHEN p_reveal THEN u.email ELSE admin.mask_email(u.email) END,
        'status', u.status, 'created_at', u.created_at,
        'restricted', EXISTS (SELECT 1 FROM compliance.account_restrictions r WHERE r.user_id = u.id AND r.active))
    FROM identity.users u WHERE u.id = p_user;
$$;

---------------------------------------------------------------------------
-- Overview (IMP-P16-005 dashboard)
---------------------------------------------------------------------------
-- Each section appears only for a viewer holding its permission. Volumes
-- are completed gross amounts per asset and operation; revenue is only
-- operations.revenue_report's recognised developer fees; liabilities are
-- customer ledger balances; none of them is combined across assets.
CREATE FUNCTION admin.dashboard() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('DASHBOARD_VIEW');
    v jsonb;
    v_since timestamptz := clock_timestamp() - interval '24 hours';
    v_week timestamptz := clock_timestamp() - interval '7 days';
BEGIN
    v := jsonb_build_object('generated_at', clock_timestamp(),
        'suspensions', (SELECT count(*) FROM admin.financial_suspensions s WHERE s.lifted_at IS NULL),
        'approvals', jsonb_build_object(
            'administrative', (SELECT count(*) FROM admin.approval_requests r
                WHERE r.status = 'PENDING' AND r.expires_at > clock_timestamp()),
            'corrections', (SELECT count(*) FROM ledger.correction_requests c WHERE c.status IN ('PENDING','APPROVED')),
            'withdrawal_resolutions', (SELECT count(*) FROM payments.withdrawal_resolutions r
                WHERE r.status = 'OPEN' AND r.expires_at > clock_timestamp()),
            'payment_resolutions', (SELECT count(*) FROM payments.payment_resolutions r
                WHERE r.status = 'OPEN' AND r.expires_at > clock_timestamp()),
            'kyc_proposals', (SELECT count(*) FROM compliance.identity_verifications i
                WHERE i.status = 'MANUAL_REVIEW' AND i.proposed_decision IS NOT NULL)));

    IF admin.holds(v_actor, 'CUSTOMER_VIEW') THEN
        v := v || jsonb_build_object('customers', (SELECT jsonb_build_object(
            'total', count(*),
            'new_24h', count(*) FILTER (WHERE u.created_at >= v_since),
            'new_7d', count(*) FILTER (WHERE u.created_at >= v_week),
            'identity_verified', count(*) FILTER (WHERE u.status = 'KYC_APPROVED'),
            'suspended_or_closed', count(*) FILTER (WHERE u.status IN ('SUSPENDED','CLOSED')),
            'restricted', (SELECT count(DISTINCT r.user_id) FROM compliance.account_restrictions r WHERE r.active))
            FROM identity.users u WHERE NOT EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = u.id)));
    END IF;

    IF admin.holds(v_actor, 'KYC_REVIEW_VIEW') OR admin.holds(v_actor, 'COMPLIANCE_VIEW') THEN
        v := v || jsonb_build_object('identity_verification', (SELECT jsonb_build_object(
            'manual_review', count(*) FILTER (WHERE i.status = 'MANUAL_REVIEW'),
            'in_progress', count(*) FILTER (WHERE i.status IN ('REQUESTED','STARTED','IN_PROGRESS','IN_REVIEW')),
            'approved_7d', count(*) FILTER (WHERE i.status = 'APPROVED' AND i.decided_at >= v_week),
            'declined_7d', count(*) FILTER (WHERE i.status = 'DECLINED' AND i.decided_at >= v_week))
            FROM compliance.identity_verifications i));
    END IF;

    IF admin.holds(v_actor, 'TRANSACTION_VIEW') THEN
        v := v || jsonb_build_object(
            'volume', jsonb_build_object('label', 'Completed gross volume (not revenue)',
                'last_24h', coalesce((SELECT jsonb_agg(jsonb_build_object('type', x.transaction_type,
                    'asset', admin.asset_json(x.asset), 'count', x.n, 'amount_minor', admin.minor_text(x.amount))
                    ORDER BY x.transaction_type, x.asset)
                    FROM (SELECT t.transaction_type, coalesce(t.source_asset_id, t.destination_asset_id) AS asset,
                                 count(*) AS n, sum(coalesce(t.source_amount_minor, t.destination_amount_minor)) AS amount
                          FROM payments.transactions t
                          WHERE t.status = 'COMPLETED' AND t.completed_at >= v_since
                          GROUP BY 1, 2) x), '[]'),
                'last_7d', coalesce((SELECT jsonb_agg(jsonb_build_object('type', x.transaction_type,
                    'asset', admin.asset_json(x.asset), 'count', x.n, 'amount_minor', admin.minor_text(x.amount))
                    ORDER BY x.transaction_type, x.asset)
                    FROM (SELECT t.transaction_type, coalesce(t.source_asset_id, t.destination_asset_id) AS asset,
                                 count(*) AS n, sum(coalesce(t.source_amount_minor, t.destination_amount_minor)) AS amount
                          FROM payments.transactions t
                          WHERE t.status = 'COMPLETED' AND t.completed_at >= v_week
                          GROUP BY 1, 2) x), '[]')),
            'attention', jsonb_build_object(
                'deposits_under_review', (SELECT count(*) FROM payments.deposits d
                    WHERE d.status IN ('UNDER_REVIEW','REORG_REVIEW')),
                'deposits_awaiting_screening', (SELECT count(*) FROM payments.deposits d WHERE d.status = 'SCREENING'),
                'withdrawals_under_review', (SELECT count(*) FROM payments.withdrawals w
                    WHERE w.status IN ('UNDER_REVIEW','PENDING_RECONCILIATION')),
                'withdrawals_in_flight', (SELECT count(*) FROM payments.withdrawals w
                    WHERE w.status IN ('RESERVED','SUBMITTING','SUBMITTED','CONFIRMING')),
                'payment_orders_under_review', (SELECT count(*) FROM payments.payment_orders o
                    WHERE o.status IN ('UNDER_REVIEW','INITIATION_UNKNOWN')),
                'payment_orders_in_flight', (SELECT count(*) FROM payments.payment_orders o
                    WHERE o.status IN ('ACCEPTED','INITIATING','AWAITING_PAYMENT','FUNDING','PROCESSING','SETTLING')),
                'refunds_open', (SELECT count(*) FROM payments.payment_refunds r WHERE r.status <> 'RESOLVED'
                    AND r.status <> 'CREDITED'),
                'refunds_overdue', (SELECT count(*) FROM payments.payment_refunds r
                    WHERE r.status NOT IN ('CREDITED','RESOLVED') AND (r.status = 'OVERDUE' OR r.due_at < clock_timestamp()))));
    END IF;

    IF admin.holds(v_actor, 'LEDGER_VIEW') OR admin.holds(v_actor, 'TREASURY_VIEW') THEN
        v := v || jsonb_build_object('customer_liabilities', jsonb_build_object(
            'label', 'Customer balances held in the ledger (owed to customers, not company assets)',
            'assets', coalesce((SELECT jsonb_agg(jsonb_build_object('asset', admin.asset_json(x.asset_id),
                'available_minor', admin.minor_text(x.available), 'reserved_minor', admin.minor_text(x.reserved),
                'accounts', x.n) ORDER BY x.asset_id)
                FROM (SELECT a.asset_id, count(DISTINCT a.owner_id) AS n,
                             sum(b.balance_minor) FILTER (WHERE a.customer_role = 'AVAILABLE') AS available,
                             sum(b.balance_minor) FILTER (WHERE a.customer_role = 'RESERVED') AS reserved
                      FROM ledger.accounts a JOIN ledger.balances b ON b.account_id = a.id
                      WHERE a.owner_type = 'CUSTOMER' GROUP BY a.asset_id) x), '[]')));
    END IF;

    IF admin.holds(v_actor, 'REVENUE_VIEW') THEN
        v := v || jsonb_build_object('revenue', jsonb_build_object(
            'label', 'Developer fees recognised in the last 30 days, per operation and asset',
            'rows', coalesce((SELECT jsonb_agg(to_jsonb(r)) FROM operations.revenue_report(v_actor,
                clock_timestamp() - interval '30 days', clock_timestamp()) r), '[]')));
    END IF;

    IF admin.holds(v_actor, 'RECONCILIATION_OPERATE') OR admin.holds(v_actor, 'LEDGER_VIEW') THEN
        v := v || jsonb_build_object('reconciliation', jsonb_build_object(
            'open_cases', coalesce((SELECT jsonb_object_agg(x.severity, x.n) FROM (
                SELECT c.severity, count(*) AS n FROM operations.reconciliation_cases c
                WHERE c.status <> 'RESOLVED' GROUP BY c.severity) x), '{}'),
            'latest_runs', coalesce((SELECT jsonb_agg(jsonb_build_object('type', x.reconciliation_type,
                'status', x.status, 'started_at', x.started_at, 'completed_at', x.completed_at))
                FROM (SELECT DISTINCT ON (r.reconciliation_type) r.reconciliation_type, r.status, r.started_at,
                             r.completed_at
                      FROM operations.reconciliation_runs r ORDER BY r.reconciliation_type, r.started_at DESC) x), '[]'),
            'queued', (SELECT count(*) FROM admin.reconciliation_requests q WHERE q.status IN ('QUEUED','RUNNING'))));
    END IF;

    IF admin.holds(v_actor, 'SUPPORT_CASE_VIEW') THEN
        v := v || jsonb_build_object('support', (SELECT jsonb_build_object(
            'open', count(*) FILTER (WHERE c.status = 'OPEN'),
            'in_progress', count(*) FILTER (WHERE c.status = 'IN_PROGRESS'),
            'awaiting_customer', count(*) FILTER (WHERE c.status = 'AWAITING_CUSTOMER'),
            'high_priority_open', count(*) FILTER (WHERE c.priority = 'HIGH' AND c.status IN ('OPEN','IN_PROGRESS')),
            'oldest_open_at', min(c.created_at) FILTER (WHERE c.status IN ('OPEN','IN_PROGRESS')))
            FROM support.cases c WHERE c.status <> 'CLOSED'));
    END IF;

    IF admin.holds(v_actor, 'PROVIDER_OPERATIONS_VIEW') THEN
        v := v || jsonb_build_object('providers', jsonb_build_object(
            'failed_operations_24h', (SELECT count(*) FROM integrations.provider_operations o
                WHERE o.created_at >= v_since AND o.last_error_code IS NOT NULL),
            'dead_letter_jobs', (SELECT count(*) FROM integrations.jobs j WHERE j.status = 'DEAD_LETTER'),
            'webhooks_failed_24h', (SELECT count(*) FROM integrations.webhook_events w
                WHERE w.received_at >= v_since AND w.processing_status IN ('FAILED','REJECTED','UNDER_REVIEW'))));
    END IF;

    IF admin.holds(v_actor, 'NOTIFICATION_VIEW') THEN
        v := v || jsonb_build_object('email', (SELECT jsonb_build_object(
            'sent_24h', count(*) FILTER (WHERE e.status IN ('ACCEPTED','DELIVERED')),
            'failed_24h', count(*) FILTER (WHERE e.status IN ('FAILED','BOUNCED','EXPIRED')),
            'uncertain_24h', count(*) FILTER (WHERE e.status = 'UNCERTAIN'),
            'queued', count(*) FILTER (WHERE e.status IN ('PENDING','SENDING')))
            FROM notifications.email_deliveries e WHERE e.created_at >= v_since));
    END IF;

    IF admin.holds(v_actor, 'ADMIN_DIRECTORY_VIEW') OR admin.holds(v_actor, 'AUDIT_VIEW') THEN
        v := v || jsonb_build_object('security', jsonb_build_object(
            'alerts_24h', (SELECT count(*) FROM admin.auth_events e WHERE e.alert AND e.created_at >= v_since),
            'locked_administrators', (SELECT count(*) FROM admin.credentials c WHERE c.locked_until > clock_timestamp())));
    END IF;
    RETURN v;
END;
$$;

---------------------------------------------------------------------------
-- Customers (IMP-P16-003)
---------------------------------------------------------------------------
-- Search: an exact id, username, verified phone number or e-mail address,
-- or an e-mail prefix of at least three characters. Keyset pagination on
-- (created_at, id).
CREATE FUNCTION admin.customers(p_query text, p_status text, p_before timestamptz, p_before_id uuid,
    p_limit integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('CUSTOMER_VIEW');
    v_query text := nullif(btrim(coalesce(p_query, '')), '');
    v_id uuid;
    v_limit integer := admin.page_limit(p_limit);
    v_rows jsonb;
BEGIN
    PERFORM admin.require(v_query IS NULL OR (length(v_query) <= 254 AND v_query !~ '[[:cntrl:]]'), 'AD422', 'invalid search');
    IF v_query ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        v_id := v_query::uuid;
    END IF;
    SELECT coalesce(jsonb_agg(admin.customer_summary(x.id, false) || jsonb_build_object(
            'identity_verified', x.status = 'KYC_APPROVED') ORDER BY x.created_at DESC, x.id DESC), '[]')
    INTO v_rows
    FROM (SELECT u.id, u.created_at, u.status FROM identity.users u
          WHERE NOT EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = u.id)
            AND (p_status IS NULL OR u.status = p_status
                 OR (p_status = 'RESTRICTED_ACTIVE' AND EXISTS (SELECT 1 FROM compliance.account_restrictions r
                     WHERE r.user_id = u.id AND r.active)))
            AND (v_query IS NULL
                 OR u.id = v_id
                 OR u.email = lower(v_query)
                 OR (length(v_query) >= 3 AND v_query !~ '[%_\\]' AND u.email LIKE lower(v_query) || '%')
                 OR (u.phone_e164 = v_query AND u.phone_verified_at IS NOT NULL)
                 OR EXISTS (SELECT 1 FROM customers.usernames n WHERE n.user_id = u.id
                            AND n.normalized_username = lower(ltrim(v_query, '@'))))
            AND (p_before IS NULL OR (u.created_at, u.id) < (p_before, coalesce(p_before_id,
                'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid)))
          ORDER BY u.created_at DESC, u.id DESC LIMIT v_limit) x;
    RETURN jsonb_build_object('customers', v_rows, 'limit', v_limit,
        'can_reveal', admin.holds(v_actor, 'CUSTOMER_PII_VIEW'));
END;
$$;

CREATE FUNCTION admin.customer_detail(p_customer uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('CUSTOMER_VIEW');
    v jsonb;
BEGIN
    PERFORM admin.require(admin.is_customer(p_customer), 'AD404', 'unknown customer');
    SELECT admin.customer_summary(u.id, false) || jsonb_build_object(
        'email_verified', u.email_verified_at IS NOT NULL,
        'phone', admin.mask_tail(u.phone_e164, 3), 'phone_verified', u.phone_verified_at IS NOT NULL,
        'country', p.country_code, 'updated_at', u.updated_at, 'closed_at', u.closed_at,
        'active_sessions', (SELECT count(*) FROM identity.sessions s WHERE s.user_id = u.id AND s.revoked_at IS NULL),
        'balances', coalesce((SELECT jsonb_agg(jsonb_build_object('asset', admin.asset_json(x.asset_id),
            'available_minor', admin.minor_text(x.available), 'reserved_minor', admin.minor_text(x.reserved),
            'account_status', x.status) ORDER BY x.asset_id)
            FROM (SELECT a.asset_id, max(a.status) AS status,
                         sum(b.balance_minor) FILTER (WHERE a.customer_role = 'AVAILABLE') AS available,
                         sum(b.balance_minor) FILTER (WHERE a.customer_role = 'RESERVED') AS reserved
                  FROM ledger.accounts a JOIN ledger.balances b ON b.account_id = a.id
                  WHERE a.owner_type = 'CUSTOMER' AND a.owner_id = u.id GROUP BY a.asset_id) x), '[]'),
        'wallets', coalesce((SELECT jsonb_agg(jsonb_build_object('asset', w.asset_symbol, 'status', w.status,
            'addresses', coalesce((SELECT jsonb_agg(jsonb_build_object('network', n.code, 'address', wa.address,
                'status', wa.status) ORDER BY n.code)
                FROM wallets.wallet_addresses wa JOIN wallets.networks n ON n.id = wa.network_id
                WHERE wa.wallet_profile_id = w.id AND wa.status IN ('ACTIVE','SUSPENDED')), '[]'))
            ORDER BY w.asset_symbol) FROM wallets.wallet_profiles w WHERE w.user_id = u.id), '[]'),
        'identity_verifications', coalesce((SELECT jsonb_agg(jsonb_build_object('id', i.id, 'status', i.status,
            'review_reason', i.review_reason, 'provider_status', i.provider_status, 'id_document', i.id_document,
            'liveness', i.liveness, 'face_match', i.face_match, 'evidence_correlated', i.evidence_correlated,
            'proposed_decision', i.proposed_decision, 'created_at', i.created_at, 'decided_at', i.decided_at)
            ORDER BY i.created_at DESC) FROM compliance.identity_verifications i WHERE i.user_id = u.id), '[]'),
        'restrictions', coalesce((SELECT jsonb_agg(jsonb_build_object('id', r.id, 'type', r.restriction_type,
            'reason_code', r.reason_code, 'note', r.note, 'active', r.active, 'created_at', r.created_at,
            'created_by', admin.operator_name(r.created_by), 'lifted_at', r.lifted_at,
            'lifted_by', admin.operator_name(r.lifted_by),
            'restore_request', (SELECT q.id FROM admin.approval_requests q WHERE q.action = 'CUSTOMER_RESTORE'
                AND q.target_id = u.id AND q.status = 'PENDING' AND q.payload->>'restriction_id' = r.id::text LIMIT 1))
            ORDER BY r.active DESC, r.created_at DESC) FROM compliance.account_restrictions r WHERE r.user_id = u.id), '[]'),
        'beneficiaries', coalesce((SELECT jsonb_agg(jsonb_build_object('id', b.id, 'bank_name', b.bank_name,
            'account_number', admin.mask_tail(b.account_number, 4), 'relationship', b.relationship,
            'removed', b.removed_at IS NOT NULL) ORDER BY b.created_at DESC)
            FROM payments.bank_beneficiaries b WHERE b.user_id = u.id), '[]'),
        'recent_transactions', coalesce((SELECT jsonb_agg(jsonb_build_object('id', t.id, 'reference', t.public_reference,
            'type', t.transaction_type, 'status', t.status,
            'asset', admin.asset_json(coalesce(t.source_asset_id, t.destination_asset_id)),
            'amount_minor', admin.minor_text(coalesce(t.source_amount_minor, t.destination_amount_minor)),
            'created_at', t.created_at) ORDER BY t.created_at DESC)
            FROM (SELECT * FROM payments.transactions t WHERE t.user_id = u.id
                  ORDER BY t.created_at DESC, t.id DESC LIMIT 20) t), '[]'),
        'support_cases', CASE WHEN admin.holds(v_actor, 'SUPPORT_CASE_VIEW') THEN coalesce((SELECT jsonb_agg(
            jsonb_build_object('id', c.id, 'reference', c.reference, 'category', c.category, 'status', c.status,
                'priority', c.priority, 'created_at', c.created_at) ORDER BY c.created_at DESC)
            FROM (SELECT * FROM support.cases c WHERE c.user_id = u.id ORDER BY c.created_at DESC LIMIT 20) c), '[]') END,
        'notes', coalesce((SELECT jsonb_agg(jsonb_build_object('id', n.id, 'category', n.category, 'body', n.body,
            'author', admin.operator_name(n.author_id), 'created_at', n.created_at) ORDER BY n.created_at DESC)
            FROM (SELECT * FROM admin.customer_notes n WHERE n.customer_id = u.id
                  ORDER BY n.created_at DESC LIMIT 50) n), '[]'),
        'permissions', jsonb_build_object(
            'reveal', admin.holds(v_actor, 'CUSTOMER_PII_VIEW'),
            'restrict', admin.holds(v_actor, 'CUSTOMER_RESTRICT'),
            'end_sessions', admin.holds(v_actor, 'CUSTOMER_SESSION_REVOKE'),
            'note', admin.holds(v_actor, 'CUSTOMER_NOTE')))
    INTO v
    FROM identity.users u LEFT JOIN customers.profiles p ON p.user_id = u.id WHERE u.id = p_customer;
    RETURN v;
END;
$$;

-- Reveals a customer's unmasked contact and bank details: recent MFA, a
-- reason, and an audit record every time.
CREATE FUNCTION admin.reveal_customer(p_customer uuid, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('CUSTOMER_PII_VIEW');
    v jsonb;
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    PERFORM admin.require(admin.is_customer(p_customer), 'AD404', 'unknown customer');
    SELECT jsonb_build_object('id', u.id, 'email', u.email, 'phone', u.phone_e164,
        'name', admin.display_name(u.id, true), 'date_of_birth', p.date_of_birth,
        'beneficiaries', coalesce((SELECT jsonb_agg(jsonb_build_object('id', b.id, 'bank_name', b.bank_name,
            'account_number', b.account_number, 'account_name', b.account_name) ORDER BY b.created_at DESC)
            FROM payments.bank_beneficiaries b WHERE b.user_id = u.id AND b.removed_at IS NULL), '[]'))
    INTO v FROM identity.users u LEFT JOIN customers.profiles p ON p.user_id = u.id WHERE u.id = p_customer;
    PERFORM admin.audit(v_actor, 'CUSTOMER_PII_REVEALED', 'identity.user', p_customer, btrim(p_reason), '{}');
    RETURN v;
END;
$$;

---------------------------------------------------------------------------
-- Transactions (IMP-P16-005)
---------------------------------------------------------------------------
CREATE FUNCTION admin.transaction_row(p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT jsonb_build_object('id', t.id, 'reference', t.public_reference, 'type', t.transaction_type,
        'status', t.status, 'customer', admin.customer_summary(t.user_id, false),
        'source_asset', admin.asset_json(t.source_asset_id), 'source_amount_minor', admin.minor_text(t.source_amount_minor),
        'destination_asset', admin.asset_json(t.destination_asset_id),
        'destination_amount_minor', admin.minor_text(t.destination_amount_minor),
        'fee_asset', admin.asset_json(t.fee_asset_id), 'fee_amount_minor', admin.minor_text(t.fee_amount_minor),
        'created_at', t.created_at, 'updated_at', t.updated_at, 'completed_at', t.completed_at)
    FROM payments.transactions t WHERE t.id = p_id;
$$;

-- Search: transaction id or reference, chain transaction hash, or provider
-- reference, exactly.
CREATE FUNCTION admin.transactions(p_query text, p_type text, p_status text, p_customer uuid,
    p_before timestamptz, p_before_id uuid, p_limit integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('TRANSACTION_VIEW');
    v_query text := nullif(btrim(coalesce(p_query, '')), '');
    v_id uuid;
    v_limit integer := admin.page_limit(p_limit);
    v_ids uuid[];
    v_rows jsonb;
BEGIN
    PERFORM admin.require(v_query IS NULL OR v_query ~ '^[!-~]{1,128}$', 'AD422', 'invalid search');
    IF v_query ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        v_id := lower(v_query)::uuid;
    END IF;
    IF v_query IS NOT NULL THEN
        v_ids := ARRAY(
            SELECT t.id FROM payments.transactions t WHERE t.id = v_id OR t.public_reference = v_query
            UNION SELECT d.transaction_id FROM payments.deposits d WHERE d.blockchain_tx_hash = v_query
            UNION SELECT w.transaction_id FROM payments.withdrawals w
                WHERE w.transaction_hash = v_query OR w.provider_reference = lower(v_query)
            UNION SELECT o.transaction_id FROM payments.payment_orders o
                WHERE o.provider_hash = v_query OR o.provider_reference = v_id OR o.id = v_id
            UNION SELECT w.transaction_id FROM payments.withdrawals w WHERE w.id = v_id
            UNION SELECT d.transaction_id FROM payments.deposits d WHERE d.id = v_id);
    END IF;
    SELECT coalesce(jsonb_agg(admin.transaction_row(x.id) ORDER BY x.created_at DESC, x.id DESC), '[]') INTO v_rows
    FROM (SELECT t.id, t.created_at FROM payments.transactions t
          WHERE (v_query IS NULL OR t.id = ANY (v_ids))
            AND (p_type IS NULL OR t.transaction_type = p_type)
            AND (p_status IS NULL OR t.status = p_status)
            AND (p_customer IS NULL OR t.user_id = p_customer)
            AND (p_before IS NULL OR (t.created_at, t.id) < (p_before, coalesce(p_before_id,
                'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid)))
          ORDER BY t.created_at DESC, t.id DESC LIMIT v_limit) x;
    RETURN jsonb_build_object('transactions', v_rows, 'limit', v_limit);
END;
$$;

CREATE FUNCTION admin.transaction_detail(p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('TRANSACTION_VIEW');
    v jsonb := admin.transaction_row(p_id);
    v_order uuid;
BEGIN
    PERFORM admin.require(v IS NOT NULL, 'AD404', 'unknown transaction');
    SELECT o.id INTO v_order FROM payments.payment_orders o WHERE o.transaction_id = p_id;
    v := v || jsonb_build_object(
        'status_history', coalesce((SELECT jsonb_agg(jsonb_build_object('from', h.previous_status, 'to', h.new_status,
            'reason', h.reason_code, 'actor_type', h.actor_type, 'at', h.created_at) ORDER BY h.created_at, h.id)
            FROM payments.transaction_status_history h WHERE h.transaction_id = p_id), '[]'),
        'deposit', (SELECT to_jsonb(d) - 'finality_evidence_sha256' - 'credit_event_key'
            || jsonb_build_object('network', n.code, 'amount_minor', admin.minor_text(d.amount_minor))
            FROM payments.deposits d JOIN wallets.networks n ON n.id = d.network_id WHERE d.transaction_id = p_id),
        'withdrawal', (SELECT to_jsonb(w) - 'lease_token' - 'locked_until'
            || jsonb_build_object('network', n.code, 'amount_minor', admin.minor_text(w.amount_minor),
                'total_minor', admin.minor_text(w.total_minor), 'network_fee_minor', admin.minor_text(w.network_fee_minor),
                'service_fee_minor', admin.minor_text(w.service_fee_minor),
                'recipient_customer', CASE WHEN w.recipient_user_id IS NOT NULL
                    THEN admin.customer_summary(w.recipient_user_id, false) END)
            FROM payments.withdrawals w JOIN wallets.networks n ON n.id = w.network_id WHERE w.transaction_id = p_id),
        'payment_order', (SELECT to_jsonb(o) - 'lease_token' - 'locked_until' - 'payment_instructions'
            - 'last_evidence_sha256'
            || jsonb_build_object('has_payment_instructions', o.payment_instructions IS NOT NULL,
                'provider', (SELECT p.provider_code FROM integrations.providers p WHERE p.id = o.provider_id))
            FROM payments.payment_orders o WHERE o.id = v_order),
        'refund', (SELECT to_jsonb(r) - 'failure_evidence_sha256'
            || jsonb_build_object('expected_minor', admin.minor_text(r.expected_minor),
                'credited_minor', admin.minor_text(r.credited_minor), 'overdue', r.status NOT IN ('CREDITED','RESOLVED')
                    AND r.due_at < clock_timestamp())
            FROM payments.payment_refunds r WHERE r.order_id = v_order),
        'developer_fee', (SELECT jsonb_build_object('status', f.status, 'fee_bps', f.fee_bps,
            'asset', admin.asset_json(f.asset_id), 'authorized_minor', admin.minor_text(f.authorized_minor),
            'earned_minor', admin.minor_text(f.earned_minor), 'earned_at', f.earned_at, 'collected_at', f.collected_at)
            FROM payments.developer_fees f WHERE f.order_id = v_order),
        'provider_operations', coalesce((SELECT jsonb_agg(jsonb_build_object('id', o.id, 'provider', p.provider_code,
            'operation_type', o.operation_type, 'leg', o.leg, 'attempt', o.authorized_attempt, 'status', o.status,
            'external_reference', o.external_reference, 'last_error_code', o.last_error_code,
            'created_at', o.created_at, 'updated_at', o.updated_at) ORDER BY o.created_at)
            FROM integrations.provider_operations o JOIN integrations.providers p ON p.id = o.provider_id
            WHERE o.transaction_id = p_id), '[]'),
        'support_cases', coalesce((SELECT jsonb_agg(jsonb_build_object('id', c.id, 'reference', c.reference,
            'status', c.status, 'category', c.category, 'created_at', c.created_at) ORDER BY c.created_at DESC)
            FROM support.cases c WHERE c.transaction_id = p_id), '[]'),
        'journals', CASE WHEN admin.holds(v_actor, 'LEDGER_VIEW') THEN coalesce((SELECT jsonb_agg(
            admin.journal_json(j.id) ORDER BY j.posting_sequence)
            FROM ledger.journals j WHERE j.source_transaction_id = p_id), '[]') END);
    RETURN v;
END;
$$;

-- Deposits, withdrawals, payment orders and refunds, newest first.
CREATE FUNCTION admin.operations_list(p_kind text, p_status text, p_before timestamptz, p_before_id uuid,
    p_limit integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('TRANSACTION_VIEW');
    v_limit integer := admin.page_limit(p_limit);
    v_before_id uuid := coalesce(p_before_id, 'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid);
    v_rows jsonb;
BEGIN
    PERFORM admin.require(p_kind IN ('DEPOSIT','WITHDRAWAL','PAYMENT_ORDER','REFUND'), 'AD422', 'unknown kind');
    IF p_kind = 'DEPOSIT' THEN
        SELECT coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'transaction_id', d.transaction_id,
            'customer', admin.customer_summary(d.user_id, false), 'asset', admin.asset_json(d.asset_id),
            'network', n.code, 'amount_minor', admin.minor_text(d.amount_minor), 'status', d.status,
            'review_reason', d.review_reason, 'screening_status', d.screening_status, 'finality', d.finality_status,
            'confirmations', d.confirmations, 'hash', d.blockchain_tx_hash, 'created_at', d.detected_at,
            'credited_at', d.credited_at) ORDER BY d.detected_at DESC, d.id DESC), '[]') INTO v_rows
        FROM (SELECT * FROM payments.deposits d WHERE (p_status IS NULL OR d.status = p_status)
                AND (p_before IS NULL OR (d.detected_at, d.id) < (p_before, v_before_id))
              ORDER BY d.detected_at DESC, d.id DESC LIMIT v_limit) d JOIN wallets.networks n ON n.id = d.network_id;
    ELSIF p_kind = 'WITHDRAWAL' THEN
        SELECT coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'transaction_id', w.transaction_id,
            'customer', admin.customer_summary(w.user_id, false), 'asset', admin.asset_json(w.asset_id),
            'network', n.code, 'internal', w.recipient_user_id IS NOT NULL, 'funding_order', w.payment_order_id,
            'amount_minor', admin.minor_text(w.amount_minor), 'total_minor', admin.minor_text(w.total_minor),
            'status', w.status, 'status_reason', w.status_reason, 'hash', w.transaction_hash,
            'provider_status', w.provider_status, 'created_at', w.created_at, 'completed_at', w.completed_at)
            ORDER BY w.created_at DESC, w.id DESC), '[]') INTO v_rows
        FROM (SELECT * FROM payments.withdrawals w WHERE (p_status IS NULL OR w.status = p_status)
                AND (p_before IS NULL OR (w.created_at, w.id) < (p_before, v_before_id))
              ORDER BY w.created_at DESC, w.id DESC LIMIT v_limit) w JOIN wallets.networks n ON n.id = w.network_id;
    ELSIF p_kind = 'PAYMENT_ORDER' THEN
        SELECT coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'transaction_id', o.transaction_id,
            'customer', admin.customer_summary(o.user_id, false), 'operation_type', o.operation_type,
            'status', o.status, 'status_reason', o.status_reason, 'provider_status', o.provider_status,
            'provider', p.provider_code, 'environment', o.environment,
            'transaction', admin.transaction_row(o.transaction_id), 'created_at', o.created_at,
            'completed_at', o.completed_at) ORDER BY o.created_at DESC, o.id DESC), '[]') INTO v_rows
        FROM (SELECT * FROM payments.payment_orders o WHERE (p_status IS NULL OR o.status = p_status)
                AND (p_before IS NULL OR (o.created_at, o.id) < (p_before, v_before_id))
              ORDER BY o.created_at DESC, o.id DESC LIMIT v_limit) o
        JOIN integrations.providers p ON p.id = o.provider_id;
    ELSE
        SELECT coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'order_id', r.order_id,
            'transaction_id', o.transaction_id, 'customer', admin.customer_summary(r.user_id, false),
            'operation_type', o.operation_type, 'network', n.code,
            'asset', admin.asset_json(an.asset_id), 'expected_minor', admin.minor_text(r.expected_minor),
            'credited_minor', admin.minor_text(r.credited_minor), 'status', r.status, 'status_reason', r.status_reason,
            'due_at', r.due_at, 'overdue', r.status NOT IN ('CREDITED','RESOLVED') AND r.due_at < clock_timestamp(),
            'resolution_outcome', r.resolution_outcome, 'created_at', r.created_at)
            ORDER BY r.created_at DESC, r.id DESC), '[]') INTO v_rows
        FROM (SELECT * FROM payments.payment_refunds r
              WHERE (p_status IS NULL OR r.status = p_status
                     OR (p_status = 'OVERDUE_OR_LATE' AND r.status NOT IN ('CREDITED','RESOLVED')
                         AND (r.status = 'OVERDUE' OR r.due_at < clock_timestamp())))
                AND (p_before IS NULL OR (r.created_at, r.id) < (p_before, v_before_id))
              ORDER BY r.created_at DESC, r.id DESC LIMIT v_limit) r
        JOIN payments.payment_orders o ON o.id = r.order_id
        JOIN wallets.asset_networks an ON an.id = r.asset_network_id JOIN wallets.networks n ON n.id = an.network_id;
    END IF;
    RETURN jsonb_build_object('kind', p_kind, 'rows', v_rows, 'limit', v_limit);
END;
$$;

-- A bounded export of transaction rows for an explicit period (≤ 31 days,
-- ≤ 5,000 rows), audited with its filters.
CREATE FUNCTION admin.export_transactions(p_from timestamptz, p_to timestamptz, p_type text, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('TRANSACTION_EXPORT');
    v_rows jsonb;
    v_count integer;
BEGIN
    PERFORM admin.require(p_from IS NOT NULL AND p_to > p_from AND p_to - p_from <= interval '31 days', 'AD422',
        'an export covers at most 31 days');
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    SELECT coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'reference', t.public_reference,
        'type', t.transaction_type, 'status', t.status, 'customer_id', t.user_id,
        'source_asset', (SELECT a.symbol FROM wallets.assets a WHERE a.id = t.source_asset_id),
        'source_amount_minor', admin.minor_text(t.source_amount_minor),
        'destination_asset', (SELECT a.symbol FROM wallets.assets a WHERE a.id = t.destination_asset_id),
        'destination_amount_minor', admin.minor_text(t.destination_amount_minor),
        'fee_asset', (SELECT a.symbol FROM wallets.assets a WHERE a.id = t.fee_asset_id),
        'fee_amount_minor', admin.minor_text(t.fee_amount_minor),
        'created_at', t.created_at, 'completed_at', t.completed_at) ORDER BY t.created_at, t.id), '[]'), count(*)
    INTO v_rows, v_count
    FROM (SELECT * FROM payments.transactions t WHERE t.created_at >= p_from AND t.created_at < p_to
            AND (p_type IS NULL OR t.transaction_type = p_type)
          ORDER BY t.created_at, t.id LIMIT 5000) t;
    PERFORM admin.audit(v_actor, 'TRANSACTIONS_EXPORTED', 'payments.transaction', NULL, btrim(p_reason),
        jsonb_build_object('from', p_from, 'to', p_to, 'type', p_type, 'rows', v_count));
    RETURN jsonb_build_object('rows', v_rows, 'count', v_count, 'truncated', v_count = 5000);
END;
$$;

---------------------------------------------------------------------------
-- Ledger and treasury (IMP-P16-006)
---------------------------------------------------------------------------
CREATE FUNCTION admin.journal_json(p_journal uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT jsonb_build_object('id', j.id, 'reference', j.journal_reference, 'sequence', j.posting_sequence,
        'event_type', j.event_type, 'transaction_id', j.source_transaction_id,
        'reversal_of', j.reversal_of_journal_id, 'description', j.description, 'posted_at', j.posted_at,
        'actor_type', ev.actor_type, 'purpose', ev.posting_purpose,
        'entries', (SELECT jsonb_agg(jsonb_build_object('line', e.line_number, 'account_id', e.account_id,
            'chart_code', a.chart_code, 'chart_name', c.name, 'owner_type', a.owner_type, 'customer_id', a.owner_id,
            'customer_role', a.customer_role, 'direction', e.direction, 'asset', admin.asset_json(e.asset_id),
            'amount_minor', admin.minor_text(e.amount_minor)) ORDER BY e.line_number)
            FROM ledger.entries e JOIN ledger.accounts a ON a.id = e.account_id
            JOIN ledger.chart_accounts c ON c.code = a.chart_code WHERE e.journal_id = j.id))
    FROM ledger.journals j JOIN ledger.accounting_events ev ON ev.id = j.accounting_event_id WHERE j.id = p_journal;
$$;

CREATE FUNCTION admin.ledger_overview() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('LEDGER_VIEW');
BEGIN
    RETURN jsonb_build_object(
        'platform_accounts', coalesce((SELECT jsonb_agg(jsonb_build_object('id', a.id, 'chart_code', a.chart_code,
            'name', c.name, 'account_type', a.account_type, 'normal_balance', a.normal_balance,
            'instance', a.instance_key, 'status', a.status, 'asset', admin.asset_json(a.asset_id),
            'balance_minor', admin.minor_text(b.balance_minor), 'updated_at', b.updated_at)
            ORDER BY a.chart_code, a.asset_id, a.instance_key)
            FROM ledger.accounts a JOIN ledger.chart_accounts c ON c.code = a.chart_code
            LEFT JOIN ledger.balances b ON b.account_id = a.id WHERE a.owner_type = 'PLATFORM'), '[]'),
        'customer_liabilities', coalesce((SELECT jsonb_agg(jsonb_build_object('asset', admin.asset_json(x.asset_id),
            'chart_code', x.chart_code, 'role', x.customer_role, 'accounts', x.n,
            'balance_minor', admin.minor_text(x.total)) ORDER BY x.asset_id, x.chart_code, x.customer_role)
            FROM (SELECT a.asset_id, a.chart_code, a.customer_role, count(*) AS n, sum(b.balance_minor) AS total
                  FROM ledger.accounts a JOIN ledger.balances b ON b.account_id = a.id
                  WHERE a.owner_type = 'CUSTOMER' GROUP BY 1, 2, 3) x), '[]'),
        'active_holds', coalesce((SELECT jsonb_agg(jsonb_build_object('id', h.id, 'asset', admin.asset_json(h.asset_id),
            'reason', h.reason, 'case_id', h.reconciliation_case_id, 'created_at', h.created_at) ORDER BY h.created_at)
            FROM ledger.asset_holds h WHERE h.active), '[]'),
        'open_reservations', coalesce((SELECT jsonb_agg(jsonb_build_object('asset', admin.asset_json(x.asset_id),
            'count', x.n, 'remaining_minor', admin.minor_text(x.remaining), 'oldest', x.oldest))
            FROM (SELECT r.asset_id, count(*) AS n, sum(r.remaining_minor) AS remaining, min(r.created_at) AS oldest
                  FROM ledger.reservations r WHERE r.status = 'ACTIVE' GROUP BY r.asset_id) x), '[]'),
        'recovery_cases_open', (SELECT count(*) FROM ledger.recovery_cases r WHERE r.status = 'OPEN'));
END;
$$;

CREATE FUNCTION admin.journals(p_event_type text, p_account uuid, p_before_sequence bigint, p_limit integer)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('LEDGER_VIEW');
    v_limit integer := admin.page_limit(p_limit);
BEGIN
    RETURN jsonb_build_object('limit', v_limit, 'journals', coalesce((SELECT jsonb_agg(admin.journal_json(j.id)
        ORDER BY j.posting_sequence DESC)
        FROM (SELECT j.id, j.posting_sequence FROM ledger.journals j
              WHERE (p_event_type IS NULL OR j.event_type = p_event_type)
                AND (p_account IS NULL OR EXISTS (SELECT 1 FROM ledger.entries e WHERE e.journal_id = j.id
                     AND e.account_id = p_account))
                AND (p_before_sequence IS NULL OR j.posting_sequence < p_before_sequence)
              ORDER BY j.posting_sequence DESC LIMIT v_limit) j), '[]'));
END;
$$;

CREATE FUNCTION admin.journal_detail(p_journal uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('LEDGER_VIEW');
    v jsonb := admin.journal_json(p_journal);
BEGIN
    PERFORM admin.require(v IS NOT NULL, 'AD404', 'unknown journal');
    RETURN v || jsonb_build_object('reversed_by', (SELECT r.id FROM ledger.journals r
        WHERE r.reversal_of_journal_id = p_journal));
END;
$$;

-- Custodial positions as last observed on chain, beside the ledger's
-- customer liabilities for the same asset. Observations are evidence, not
-- ledger balances; the difference is shown, never posted.
CREATE FUNCTION admin.treasury() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('TREASURY_VIEW');
    v jsonb;
BEGIN
    v := jsonb_build_object(
        'custody', coalesce((SELECT jsonb_agg(jsonb_build_object('asset', admin.asset_json(x.asset_id),
            'network', x.network, 'token_decimals', x.token_decimals, 'wallets_observed', x.wallets,
            'observed_base_units', x.observed::text, 'oldest_observation', x.oldest, 'newest_observation', x.newest)
            ORDER BY x.asset_id, x.network)
            FROM (SELECT an.asset_id, n.code AS network, an.token_decimals, count(*) AS wallets,
                         sum(o.balance_base_units) AS observed, min(o.observed_at) AS oldest, max(o.observed_at) AS newest
                  FROM (SELECT DISTINCT ON (c.provider_wallet_id, c.asset_network_id) c.*
                        FROM payments.custody_balance_observations c
                        ORDER BY c.provider_wallet_id, c.asset_network_id, c.observed_at DESC) o
                  JOIN wallets.asset_networks an ON an.id = o.asset_network_id
                  JOIN wallets.networks n ON n.id = an.network_id
                  GROUP BY an.asset_id, n.code, an.token_decimals) x), '[]'),
        'customer_liabilities', coalesce((SELECT jsonb_agg(jsonb_build_object('asset', admin.asset_json(x.asset_id),
            'balance_minor', admin.minor_text(x.total)) ORDER BY x.asset_id)
            FROM (SELECT a.asset_id, sum(b.balance_minor) AS total FROM ledger.accounts a
                  JOIN ledger.balances b ON b.account_id = a.id WHERE a.owner_type = 'CUSTOMER'
                  GROUP BY a.asset_id) x), '[]'),
        'provider_wallets', coalesce((SELECT jsonb_object_agg(x.status, x.n)
            FROM (SELECT w.status, count(*) AS n FROM custody.provider_wallets w GROUP BY w.status) x), '{}'),
        'wallet_profiles', coalesce((SELECT jsonb_object_agg(x.status, x.n)
            FROM (SELECT w.status, count(*) AS n FROM wallets.wallet_profiles w GROUP BY w.status) x), '{}'));
    IF admin.holds(v_actor, 'REVENUE_VIEW') THEN
        v := v || jsonb_build_object('revenue_wallet', coalesce((SELECT jsonb_agg(to_jsonb(r))
            FROM operations.revenue_wallet_position(v_actor) r), '[]'));
    END IF;
    RETURN v;
END;
$$;

CREATE FUNCTION admin.revenue(p_from timestamptz, p_to timestamptz) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('REVENUE_VIEW');
BEGIN
    PERFORM admin.require(p_from IS NOT NULL AND p_to > p_from AND p_to - p_from <= interval '366 days', 'AD422',
        'a period of at most one year is required');
    RETURN jsonb_build_object('from', p_from, 'to', p_to,
        'report', coalesce((SELECT jsonb_agg(to_jsonb(r)) FROM operations.revenue_report(v_actor, p_from, p_to) r), '[]'),
        'wallet', coalesce((SELECT jsonb_agg(to_jsonb(r)) FROM operations.revenue_wallet_position(v_actor) r), '[]'),
        'fees_under_review', coalesce((SELECT jsonb_agg(jsonb_build_object('id', f.id, 'order_id', f.order_id,
            'operation_type', f.operation_type, 'asset', admin.asset_json(f.asset_id),
            'authorized_minor', admin.minor_text(f.authorized_minor), 'status_reason', f.status_reason,
            'created_at', f.created_at) ORDER BY f.created_at)
            FROM payments.developer_fees f WHERE f.status = 'UNDER_REVIEW'), '[]'),
        'unmatched_receipts', coalesce((SELECT jsonb_agg(jsonb_build_object('id', r.id, 'network', n.code,
            'tx_hash', r.tx_hash, 'amount_minor', admin.minor_text(r.amount_minor), 'match_status', r.match_status,
            'chain_status', r.chain_status, 'observed_at', r.observed_at) ORDER BY r.observed_at DESC)
            FROM (SELECT * FROM payments.revenue_receipts r WHERE r.match_status <> 'MATCHED'
                  ORDER BY r.observed_at DESC LIMIT 50) r JOIN wallets.networks n ON n.id = r.network_id), '[]'));
END;
$$;

---------------------------------------------------------------------------
-- Financial adjustments (IMP-P16-009): ledger corrections, maker-checker.
-- An approval older than 72 hours is refused; the request must be raised
-- again with current evidence.
---------------------------------------------------------------------------
CREATE FUNCTION admin.corrections(p_status text, p_limit integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('LEDGER_VIEW');
    v_limit integer := admin.page_limit(p_limit);
BEGIN
    RETURN jsonb_build_object('corrections', coalesce((SELECT jsonb_agg(jsonb_build_object('id', c.id,
        'type', c.correction_type, 'target_journal', CASE WHEN c.target_journal_id IS NOT NULL
            THEN admin.journal_json(c.target_journal_id) END,
        'lines', c.lines, 'reason', c.reason, 'evidence_reference', c.evidence_reference, 'status', c.status,
        'requested_by', admin.operator_name(c.requested_by), 'requested_by_id', c.requested_by,
        'decided_by', admin.operator_name(c.decided_by), 'decision_reason', c.decision_reason,
        'executed_by', admin.operator_name(c.executed_by), 'result_journal_id', c.result_journal_id,
        'recovery_case_id', c.recovery_case_id, 'created_at', c.created_at, 'decided_at', c.decided_at,
        'executed_at', c.executed_at,
        'stale', c.status = 'PENDING' AND c.created_at < clock_timestamp() - interval '72 hours',
        'can_decide', c.status = 'PENDING' AND c.requested_by <> v_actor
            AND c.created_at >= clock_timestamp() - interval '72 hours'
            AND admin.holds(v_actor, 'LEDGER_CORRECTION_APPROVE'),
        'can_execute', c.status = 'APPROVED' AND admin.holds(v_actor, 'LEDGER_CORRECTION_APPROVE'))
        ORDER BY c.created_at DESC)
        FROM (SELECT * FROM ledger.correction_requests c WHERE (p_status IS NULL OR c.status = p_status)
              ORDER BY c.created_at DESC LIMIT v_limit) c), '[]'),
        'can_request', admin.holds(v_actor, 'LEDGER_CORRECTION_REQUEST'));
END;
$$;

CREATE FUNCTION admin.request_correction(p_type text, p_target_journal uuid, p_lines jsonb, p_reason text,
    p_evidence_reference text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('LEDGER_CORRECTION_REQUEST');
    v_id uuid;
BEGIN
    v_id := ledger.request_correction(p_type, p_target_journal, p_lines, p_reason, p_evidence_reference, v_actor);
    PERFORM admin.audit(v_actor, 'CORRECTION_REQUESTED', 'ledger.correction_request', v_id, p_reason,
        jsonb_build_object('type', p_type, 'target_journal', p_target_journal));
    RETURN v_id;
END;
$$;

CREATE FUNCTION admin.decide_correction(p_request uuid, p_approve boolean, p_reason text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('LEDGER_CORRECTION_APPROVE');
    v_created timestamptz;
BEGIN
    SELECT c.created_at INTO v_created FROM ledger.correction_requests c WHERE c.id = p_request;
    PERFORM admin.require(v_created IS NOT NULL, 'AD404', 'unknown correction');
    PERFORM admin.require(NOT p_approve OR v_created >= clock_timestamp() - interval '72 hours', 'AD409',
        'this request is older than 72 hours; reject it and raise a new one with current evidence');
    PERFORM ledger.decide_correction(p_request, v_actor, p_approve, p_reason);
    PERFORM admin.audit(v_actor, CASE WHEN p_approve THEN 'CORRECTION_APPROVED' ELSE 'CORRECTION_REJECTED' END,
        'ledger.correction_request', p_request, p_reason, '{}');
    RETURN CASE WHEN p_approve THEN 'APPROVED' ELSE 'REJECTED' END;
END;
$$;

CREATE FUNCTION admin.execute_correction(p_request uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('LEDGER_CORRECTION_APPROVE');
    v_status text;
BEGIN
    PERFORM ledger.execute_correction(p_request, v_actor);
    SELECT c.status INTO v_status FROM ledger.correction_requests c WHERE c.id = p_request;
    PERFORM admin.audit(v_actor, 'CORRECTION_EXECUTED', 'ledger.correction_request', p_request, NULL,
        jsonb_build_object('status', v_status));
    RETURN jsonb_build_object('status', v_status, 'journal_id',
        (SELECT c.result_journal_id FROM ledger.correction_requests c WHERE c.id = p_request),
        'recovery_case_id', (SELECT c.recovery_case_id FROM ledger.correction_requests c WHERE c.id = p_request));
END;
$$;

---------------------------------------------------------------------------
-- Reviews: deposits, withdrawals and payment orders (existing routines)
---------------------------------------------------------------------------
CREATE FUNCTION admin.decide_deposit_screening(p_deposit uuid, p_decision text, p_reason text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('DEPOSIT_SCREENING_DECIDE');
BEGIN
    RETURN deposits.decide_screening(p_deposit, p_decision, p_reason, v_actor);
END;
$$;

CREATE FUNCTION admin.resolve_deposit_review(p_deposit uuid, p_resolution text, p_reason text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('DEPOSIT_REVIEW_RESOLVE');
BEGIN
    RETURN deposits.resolve_review(p_deposit, p_resolution, p_reason, v_actor);
END;
$$;

CREATE FUNCTION admin.withdrawal_reviews() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('TRANSACTION_VIEW');
BEGIN
    RETURN jsonb_build_object(
        'withdrawals', CASE WHEN admin.holds(v_actor, 'WITHDRAWAL_REVIEW_REQUEST')
            OR admin.holds(v_actor, 'WITHDRAWAL_REVIEW_APPROVE') THEN coalesce((SELECT jsonb_agg(to_jsonb(q)
            || jsonb_build_object('resolution', (SELECT jsonb_build_object('id', r.id, 'resolution', r.resolution,
                'reason', r.reason, 'requested_by', admin.operator_name(r.requested_by),
                'mine', r.requested_by = v_actor, 'expires_at', r.expires_at)
                FROM payments.withdrawal_resolutions r WHERE r.id = q.open_resolution)))
            FROM withdrawals.review_queue(v_actor) q), '[]') END,
        'payments', CASE WHEN admin.holds(v_actor, 'WITHDRAWAL_REVIEW_REQUEST')
            OR admin.holds(v_actor, 'WITHDRAWAL_REVIEW_APPROVE') THEN coalesce((SELECT jsonb_agg(to_jsonb(q)
            || jsonb_build_object('resolution', (SELECT jsonb_build_object('id', r.id, 'resolution', r.resolution,
                'reason', r.reason, 'outcome', r.outcome, 'requested_by', admin.operator_name(r.requested_by),
                'mine', r.requested_by = v_actor, 'expires_at', r.expires_at)
                FROM payments.payment_resolutions r WHERE r.id = q.open_resolution)))
            FROM withdrawals.payment_review_queue(v_actor) q), '[]') END,
        'deposits', CASE WHEN admin.holds(v_actor, 'DEPOSIT_REVIEW_RESOLVE')
            OR admin.holds(v_actor, 'DEPOSIT_SCREENING_DECIDE') THEN coalesce((SELECT jsonb_agg(jsonb_build_object(
            'id', d.id, 'transaction_id', d.transaction_id, 'customer', admin.customer_summary(d.user_id, false),
            'asset', admin.asset_json(d.asset_id), 'amount_minor', admin.minor_text(d.amount_minor),
            'status', d.status, 'review_reason', d.review_reason, 'screening_status', d.screening_status,
            'finality', d.finality_status, 'hash', d.blockchain_tx_hash, 'detected_at', d.detected_at)
            ORDER BY d.detected_at)
            FROM payments.deposits d WHERE d.status IN ('SCREENING','UNDER_REVIEW','REORG_REVIEW')), '[]') END,
        'permissions', jsonb_build_object(
            'withdrawal_request', admin.holds(v_actor, 'WITHDRAWAL_REVIEW_REQUEST'),
            'withdrawal_approve', admin.holds(v_actor, 'WITHDRAWAL_REVIEW_APPROVE'),
            'deposit_screening', admin.holds(v_actor, 'DEPOSIT_SCREENING_DECIDE'),
            'deposit_review', admin.holds(v_actor, 'DEPOSIT_REVIEW_RESOLVE')));
END;
$$;

CREATE FUNCTION admin.request_withdrawal_resolution(p_withdrawal uuid, p_resolution text, p_provider_reference text,
    p_evidence_reference text, p_evidence_sha256 text, p_reason text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('WITHDRAWAL_REVIEW_REQUEST');
BEGIN
    RETURN withdrawals.request_resolution(p_withdrawal, p_resolution, p_provider_reference, p_evidence_reference,
        admin.hex_digest(p_evidence_sha256), p_reason, v_actor);
END;
$$;

CREATE FUNCTION admin.decide_withdrawal_resolution(p_resolution uuid, p_approve boolean) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('WITHDRAWAL_REVIEW_APPROVE');
BEGIN
    RETURN withdrawals.decide_resolution(p_resolution, p_approve, v_actor);
END;
$$;

CREATE FUNCTION admin.request_payment_resolution(p_order uuid, p_resolution text, p_refund uuid, p_late_record uuid,
    p_deposit uuid, p_outcome text, p_evidence_reference text, p_evidence_sha256 text, p_reason text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('WITHDRAWAL_REVIEW_REQUEST');
BEGIN
    RETURN withdrawals.request_payment_resolution(p_order, p_resolution, p_refund, p_late_record, p_deposit, p_outcome,
        p_evidence_reference, admin.hex_digest(p_evidence_sha256), p_reason, v_actor);
END;
$$;

CREATE FUNCTION admin.decide_payment_resolution(p_resolution uuid, p_approve boolean) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('WITHDRAWAL_REVIEW_APPROVE');
BEGIN
    RETURN withdrawals.decide_payment_resolution(p_resolution, p_approve, v_actor);
END;
$$;

---------------------------------------------------------------------------
-- Identity verification review (IMP-P16-004). kyc.review_verification keeps
-- every rule: one-time verification (DEC-043), approval only of a
-- NAME_MISMATCH with correlated evidence and every check APPROVED (KY424,
-- KY422), and two different operators. The queue explains which decisions
-- the rules allow; it never offers an approval they refuse.
---------------------------------------------------------------------------
CREATE FUNCTION admin.kyc_queue() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('KYC_REVIEW_VIEW');
    v_decide boolean := admin.holds(v_actor, 'KYC_REVIEW_DECIDE');
BEGIN
    RETURN jsonb_build_object('can_decide', v_decide, 'verifications', coalesce((SELECT jsonb_agg(to_jsonb(q)
        || jsonb_build_object('customer', admin.customer_summary(q.customer_id, false),
            'proposed_by_name', admin.operator_name(q.proposed_by), 'proposed_by_me', q.proposed_by = v_actor,
            'approvable', q.review_reason = 'NAME_MISMATCH' AND q.evidence_correlated
                AND q.provider_status = 'APPROVED' AND q.id_document = 'APPROVED' AND q.liveness = 'APPROVED'
                AND q.face_match = 'APPROVED',
            'approval_blockers', to_jsonb(array_remove(ARRAY[
                CASE WHEN q.review_reason IS DISTINCT FROM 'NAME_MISMATCH' THEN 'REVIEW_REASON_NOT_NAME_MISMATCH' END,
                CASE WHEN NOT q.evidence_correlated THEN 'EVIDENCE_NOT_CORRELATED' END,
                CASE WHEN q.provider_status IS DISTINCT FROM 'APPROVED' THEN 'PROVIDER_DID_NOT_APPROVE' END,
                CASE WHEN q.id_document IS DISTINCT FROM 'APPROVED' THEN 'ID_DOCUMENT_NOT_APPROVED' END,
                CASE WHEN q.liveness IS DISTINCT FROM 'APPROVED' THEN 'LIVENESS_NOT_APPROVED' END,
                CASE WHEN q.face_match IS DISTINCT FROM 'APPROVED' THEN 'FACE_MATCH_NOT_APPROVED' END], NULL)),
            'next_step', CASE WHEN q.proposed_decision IS NULL THEN 'PROPOSE'
                WHEN q.proposed_by = v_actor THEN 'AWAITING_SECOND_REVIEWER' ELSE 'CONFIRM_OR_COUNTER' END)
        ORDER BY q.created_at) FROM kyc.review_queue(v_actor) q), '[]'));
END;
$$;

CREATE FUNCTION admin.kyc_decide(p_verification uuid, p_decision text, p_reason text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('KYC_REVIEW_DECIDE');
BEGIN
    RETURN kyc.review_verification(v_actor, p_verification, p_decision, p_reason);
END;
$$;

---------------------------------------------------------------------------
-- Support and disputes (existing routines; internal notes stay internal)
---------------------------------------------------------------------------
CREATE FUNCTION admin.support_queue(p_status text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('SUPPORT_CASE_VIEW');
BEGIN
    RETURN jsonb_build_object('can_respond', admin.holds(v_actor, 'SUPPORT_CASE_RESPOND'),
        'cases', coalesce((SELECT jsonb_agg(to_jsonb(q) || jsonb_build_object('customer',
            admin.customer_summary(q.customer_id, false))) FROM withdrawals.support_queue(v_actor, p_status) q), '[]'));
END;
$$;

CREATE FUNCTION admin.support_case(p_case uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('SUPPORT_CASE_VIEW');
    v jsonb;
    v_transaction uuid;
BEGIN
    SELECT to_jsonb(q) || jsonb_build_object('customer', admin.customer_summary(q.customer_id, false))
    INTO v FROM withdrawals.support_case_detail(v_actor, p_case) q;
    PERFORM admin.require(v IS NOT NULL, 'AD404', 'unknown case');
    SELECT c.transaction_id INTO v_transaction FROM support.cases c WHERE c.id = p_case;
    IF v_transaction IS NOT NULL AND admin.holds(v_actor, 'TRANSACTION_VIEW') THEN
        v := v || jsonb_build_object('transaction', admin.transaction_row(v_transaction));
    END IF;
    RETURN v || jsonb_build_object('can_respond', admin.holds(v_actor, 'SUPPORT_CASE_RESPOND'));
END;
$$;

CREATE FUNCTION admin.support_respond(p_case uuid, p_body text, p_internal_only boolean, p_status text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('SUPPORT_CASE_RESPOND');
BEGIN
    RETURN withdrawals.support_respond(v_actor, p_case, p_body, p_internal_only, p_status);
END;
$$;

---------------------------------------------------------------------------
-- Reconciliation (IMP-P16-007, -008)
---------------------------------------------------------------------------
CREATE FUNCTION admin.reconciliation_overview(p_limit integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('RECONCILIATION_OPERATE');
    v_limit integer := admin.page_limit(p_limit);
BEGIN
    RETURN jsonb_build_object(
        'requests', coalesce((SELECT jsonb_agg(jsonb_build_object('id', q.id, 'suite', q.suite,
            'period_start', q.period_start, 'period_end', q.period_end, 'status', q.status, 'failure', q.failure,
            'attempts', q.attempts, 'run_ids', to_jsonb(q.run_ids), 'requested_by', admin.operator_name(q.requested_by),
            'created_at', q.created_at, 'started_at', q.started_at, 'finished_at', q.finished_at)
            ORDER BY q.created_at DESC)
            FROM (SELECT * FROM admin.reconciliation_requests q ORDER BY q.created_at DESC LIMIT 20) q), '[]'),
        'runs', coalesce((SELECT jsonb_agg(jsonb_build_object('id', r.id, 'type', r.reconciliation_type,
            'provider', (SELECT p.provider_code FROM integrations.providers p WHERE p.id = r.provider_id),
            'period_start', r.period_start, 'period_end', r.period_end, 'status', r.status,
            'started_by', admin.operator_name(r.started_by), 'started_at', r.started_at, 'completed_at', r.completed_at,
            'items', (SELECT count(*) FROM operations.reconciliation_items i WHERE i.reconciliation_run_id = r.id),
            'discrepancies', (SELECT count(*) FROM operations.reconciliation_items i
                WHERE i.reconciliation_run_id = r.id AND i.match_status <> 'MATCHED'))
            ORDER BY r.started_at DESC)
            FROM (SELECT * FROM operations.reconciliation_runs r ORDER BY r.started_at DESC, r.id DESC LIMIT v_limit) r), '[]'),
        'cases', coalesce((SELECT jsonb_agg(admin.case_json(c.id) ORDER BY
            CASE c.severity WHEN 'CRITICAL' THEN 0 WHEN 'HIGH' THEN 1 WHEN 'MEDIUM' THEN 2 ELSE 3 END, c.created_at)
            FROM (SELECT * FROM operations.reconciliation_cases c WHERE c.status <> 'RESOLVED'
                  ORDER BY c.created_at LIMIT 200) c), '[]'),
        'operators', coalesce((SELECT jsonb_agg(jsonb_build_object('id', a.user_id, 'name', a.display_name)
            ORDER BY a.display_name) FROM admin.administrators a
            WHERE a.status = 'ACTIVE' AND admin.holds(a.user_id, 'RECONCILIATION_OPERATE')), '[]'));
END;
$$;

CREATE FUNCTION admin.case_json(p_case uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT jsonb_build_object('id', c.id, 'severity', c.severity, 'status', c.status,
        'asset', admin.asset_json(c.impact_asset_id), 'impact_minor', admin.minor_text(c.financial_impact_minor),
        'assigned_to', c.assigned_to, 'assigned_to_name', admin.operator_name(c.assigned_to),
        'notes', c.resolution_notes, 'evidence', c.resolution_evidence, 'created_at', c.created_at,
        'updated_at', c.updated_at, 'resolved_at', c.resolved_at,
        'item', jsonb_build_object('id', i.id, 'run_id', i.reconciliation_run_id, 'match_status', i.match_status,
            'discrepancy', i.discrepancy_type, 'transaction_id', i.internal_transaction_id, 'journal_id', i.journal_id,
            'account_id', i.ledger_account_id, 'provider_operation_id', i.provider_operation_id,
            'evidence_reference', i.external_evidence_reference, 'observed_asset', admin.asset_json(i.observed_asset_id),
            'observed_minor', admin.minor_text(i.observed_amount_minor),
            'expected_minor', admin.minor_text(i.expected_amount_minor), 'details', i.details),
        'run_type', r.reconciliation_type,
        'holds', coalesce((SELECT jsonb_agg(jsonb_build_object('id', h.id, 'active', h.active, 'reason', h.reason))
            FROM ledger.asset_holds h WHERE h.reconciliation_case_id = c.id), '[]'))
    FROM operations.reconciliation_cases c JOIN operations.reconciliation_items i ON i.id = c.reconciliation_item_id
    JOIN operations.reconciliation_runs r ON r.id = i.reconciliation_run_id WHERE c.id = p_case;
$$;

CREATE FUNCTION admin.reconciliation_run(p_run uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('RECONCILIATION_OPERATE');
    v jsonb;
BEGIN
    SELECT jsonb_build_object('id', r.id, 'type', r.reconciliation_type, 'status', r.status,
        'period_start', r.period_start, 'period_end', r.period_end, 'started_by', admin.operator_name(r.started_by),
        'started_at', r.started_at, 'completed_at', r.completed_at,
        'items', coalesce((SELECT jsonb_agg(jsonb_build_object('id', i.id, 'match_status', i.match_status,
            'discrepancy', i.discrepancy_type, 'transaction_id', i.internal_transaction_id, 'journal_id', i.journal_id,
            'account_id', i.ledger_account_id, 'observed_asset', admin.asset_json(i.observed_asset_id),
            'observed_minor', admin.minor_text(i.observed_amount_minor),
            'expected_minor', admin.minor_text(i.expected_amount_minor), 'details', i.details,
            'case_id', (SELECT c.id FROM operations.reconciliation_cases c WHERE c.reconciliation_item_id = i.id))
            ORDER BY (i.match_status = 'MATCHED'), i.created_at)
            FROM (SELECT * FROM operations.reconciliation_items i WHERE i.reconciliation_run_id = r.id
                  ORDER BY (i.match_status = 'MATCHED'), i.created_at LIMIT 500) i), '[]'))
    INTO v FROM operations.reconciliation_runs r WHERE r.id = p_run;
    PERFORM admin.require(v IS NOT NULL, 'AD404', 'unknown run');
    RETURN v;
END;
$$;

CREATE FUNCTION admin.update_case(p_case uuid, p_status text, p_assigned_to uuid, p_note text, p_evidence text)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('RECONCILIATION_OPERATE');
BEGIN
    PERFORM admin.require(p_assigned_to IS NULL OR EXISTS (SELECT 1 FROM admin.administrators a
        WHERE a.user_id = p_assigned_to AND a.status = 'ACTIVE'), 'AD422', 'cases are assigned to active administrators');
    RETURN operations.update_case(p_case, p_status, p_assigned_to, p_note, p_evidence, v_actor);
END;
$$;

-- Queues a reconciliation suite for the worker; one open request per suite.
CREATE FUNCTION admin.request_reconciliation(p_suite text, p_period_start timestamptz, p_period_end timestamptz)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('RECONCILIATION_OPERATE');
    v_id uuid;
BEGIN
    PERFORM admin.require(p_suite IN ('LEDGER','SETTLEMENT','CUSTODY'), 'AD422', 'unknown suite');
    PERFORM admin.require(p_period_start IS NOT NULL AND p_period_end > p_period_start
        AND p_period_end <= clock_timestamp() + interval '1 minute'
        AND p_period_end - p_period_start <= interval '93 days', 'AD422', 'a past period of at most 93 days is required');
    INSERT INTO admin.reconciliation_requests(suite, period_start, period_end, requested_by)
    VALUES (p_suite, p_period_start, p_period_end, v_actor) RETURNING id INTO v_id;
    PERFORM admin.audit(v_actor, 'RECONCILIATION_REQUESTED', 'admin.reconciliation_request', v_id, NULL,
        jsonb_build_object('suite', p_suite, 'period_start', p_period_start, 'period_end', p_period_end));
    RETURN v_id;
EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'this suite is already queued or running' USING ERRCODE = 'AD409';
END;
$$;

-- Worker: claims the oldest queued request (or one whose lease lapsed).
CREATE FUNCTION admin.claim_reconciliation(p_lease_seconds integer)
RETURNS TABLE(request_id uuid, lease_token uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v admin.reconciliation_requests%ROWTYPE;
    v_lease uuid := gen_random_uuid();
BEGIN
    PERFORM admin.require_gateway();
    PERFORM admin.require(p_lease_seconds BETWEEN 30 AND 900, 'AD422', 'invalid lease');
    -- A lapsed lease returns to the queue, or fails after its last attempt.
    UPDATE admin.reconciliation_requests q SET
        status = CASE WHEN q.attempts >= 3 THEN 'FAILED' ELSE 'QUEUED' END,
        failure = CASE WHEN q.attempts >= 3 THEN 'LEASE_EXPIRED' ELSE q.failure END,
        finished_at = CASE WHEN q.attempts >= 3 THEN clock_timestamp() END,
        lease_token = NULL, locked_until = NULL
    WHERE q.status = 'RUNNING' AND q.locked_until < clock_timestamp();
    SELECT * INTO v FROM admin.reconciliation_requests q WHERE q.status = 'QUEUED'
    ORDER BY q.created_at LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    UPDATE admin.reconciliation_requests q SET status = 'RUNNING', lease_token = v_lease,
        locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds), attempts = q.attempts + 1,
        started_at = coalesce(q.started_at, clock_timestamp())
    WHERE q.id = v.id;
    RETURN QUERY SELECT v.id, v_lease;
END;
$$;

-- Worker: runs a claimed request in one transaction, as the operator who
-- requested it (who must still hold RECONCILIATION_OPERATE). Every step is
-- an existing reconciliation routine; discrepancies become items and cases.
CREATE FUNCTION admin.run_reconciliation(p_request uuid, p_lease uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v admin.reconciliation_requests%ROWTYPE;
    v_run uuid;
    v_runs uuid[] := '{}';
    v_asset uuid;
    v_status text;
    v_statuses jsonb := '{}'::jsonb;
BEGIN
    PERFORM admin.require_gateway();
    SELECT * INTO v FROM admin.reconciliation_requests q WHERE q.id = p_request FOR UPDATE;
    PERFORM admin.require(FOUND AND v.status = 'RUNNING' AND v.lease_token = p_lease
        AND v.locked_until > clock_timestamp(), 'AD409', 'the lease is no longer held');
    PERFORM pg_catalog.pg_current_xact_id();
    DELETE FROM admin.operator_contexts c WHERE c.backend_pid = pg_catalog.pg_backend_pid();
    INSERT INTO admin.operator_contexts(backend_pid, xact, user_id, session_id, step_up)
    VALUES (pg_catalog.pg_backend_pid(), pg_catalog.pg_current_xact_id(), v.requested_by, NULL, false);
    PERFORM ledger.require_permission(v.requested_by, 'RECONCILIATION_OPERATE');

    IF v.suite = 'LEDGER' THEN
        v_run := operations.start_reconciliation('LEDGER_INTEGRITY', NULL, v.period_start, v.period_end, v.requested_by);
        PERFORM operations.reconcile_ledger_integrity(v_run);
        v_status := operations.complete_reconciliation(v_run, NULL, NULL);
        v_runs := v_runs || v_run;
        v_statuses := v_statuses || jsonb_build_object('LEDGER_INTEGRITY', v_status);
        v_run := operations.start_reconciliation('CUSTOMER_LIABILITY', NULL, v.period_start, v.period_end, v.requested_by);
        FOR v_asset IN SELECT DISTINCT a.asset_id FROM ledger.accounts a WHERE a.owner_type = 'CUSTOMER' ORDER BY 1 LOOP
            PERFORM operations.reconcile_customer_liabilities(v_run, v_asset);
        END LOOP;
        v_status := operations.complete_reconciliation(v_run, NULL, NULL);
        v_runs := v_runs || v_run;
        v_statuses := v_statuses || jsonb_build_object('CUSTOMER_LIABILITY', v_status);
    ELSIF v.suite = 'SETTLEMENT' THEN
        v_run := operations.start_reconciliation('SETTLEMENT', NULL, v.period_start, v.period_end, v.requested_by);
        PERFORM operations.reconcile_deposits(v_run, interval '1 hour');
        PERFORM operations.reconcile_withdrawals(v_run, interval '1 hour');
        PERFORM operations.reconcile_payment_orders(v_run, interval '1 hour');
        PERFORM operations.reconcile_revenue(v_run, interval '24 hours');
        v_status := operations.complete_reconciliation(v_run, NULL, NULL);
        v_runs := v_runs || v_run;
        v_statuses := v_statuses || jsonb_build_object('SETTLEMENT', v_status);
    ELSE
        v_run := operations.start_reconciliation('PROVIDER_BALANCE', NULL, v.period_start, v.period_end, v.requested_by);
        PERFORM operations.reconcile_custody_balances(v_run, interval '24 hours');
        PERFORM operations.reconcile_customer_custody(v_run, interval '24 hours');
        v_status := operations.complete_reconciliation(v_run, NULL, NULL);
        v_runs := v_runs || v_run;
        v_statuses := v_statuses || jsonb_build_object('PROVIDER_BALANCE', v_status);
    END IF;

    UPDATE admin.reconciliation_requests q SET status = 'COMPLETED', run_ids = v_runs, finished_at = clock_timestamp(),
        lease_token = NULL, locked_until = NULL, failure = NULL
    WHERE q.id = v.id;
    PERFORM admin.audit(v.requested_by, 'RECONCILIATION_COMPLETED', 'admin.reconciliation_request', v.id, NULL,
        jsonb_build_object('suite', v.suite, 'runs', to_jsonb(v_runs), 'statuses', v_statuses, 'worker', true));
    DELETE FROM admin.operator_contexts c WHERE c.backend_pid = pg_catalog.pg_backend_pid();
    RETURN jsonb_build_object('runs', to_jsonb(v_runs), 'statuses', v_statuses);
END;
$$;

-- Worker: records a failed attempt (in a new transaction after the run's
-- rolled back): back to the queue, or FAILED after the third attempt.
CREATE FUNCTION admin.release_reconciliation(p_request uuid, p_lease uuid, p_failure text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_status text;
BEGIN
    PERFORM admin.require_gateway();
    PERFORM admin.require(p_failure ~ '^[A-Z0-9][A-Z0-9_]{1,63}$', 'AD422', 'invalid failure code');
    UPDATE admin.reconciliation_requests q SET
        status = CASE WHEN q.attempts >= 3 OR p_failure IN ('LE013','LE016','PERMISSION') THEN 'FAILED' ELSE 'QUEUED' END,
        failure = p_failure,
        finished_at = CASE WHEN q.attempts >= 3 OR p_failure IN ('LE013','LE016','PERMISSION') THEN clock_timestamp() END,
        lease_token = NULL, locked_until = NULL
    WHERE q.id = p_request AND q.status = 'RUNNING' AND q.lease_token = p_lease
    RETURNING q.status INTO v_status;
    IF v_status = 'FAILED' THEN
        INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
        VALUES ('SYSTEM', NULL, 'RECONCILIATION_FAILED', 'admin.reconciliation_request', p_request, NULL,
            jsonb_build_object('failure', p_failure, 'database_login', session_user::text));
    END IF;
    RETURN v_status;
END;
$$;

---------------------------------------------------------------------------
-- Approval queue (IMP-P16-010): administrative requests beside the
-- financial domains' own dual-control queues.
---------------------------------------------------------------------------
CREATE FUNCTION admin.approval_queue() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('DASHBOARD_VIEW');
    v jsonb;
BEGIN
    -- Lapsed requests are closed as EXPIRED so they never look decidable.
    UPDATE admin.approval_requests r SET status = 'EXPIRED', decided_at = clock_timestamp()
    WHERE r.status = 'PENDING' AND r.expires_at <= clock_timestamp();
    v := jsonb_build_object(
        'administrative', coalesce((SELECT jsonb_agg(jsonb_build_object('id', r.id, 'action', r.action,
            'target_id', r.target_id,
            'target_name', coalesce(admin.operator_name(r.target_id),
                CASE WHEN r.action = 'CUSTOMER_RESTORE' THEN admin.display_name(r.target_id, false) END,
                CASE WHEN r.action = 'EMERGENCY_RESTORE' THEN (SELECT s.scope FROM admin.financial_suspensions s
                    WHERE s.id = r.target_id) END),
            'terms', r.payload, 'reason', r.reason, 'requested_by', admin.operator_name(r.requested_by),
            'mine', r.requested_by = v_actor, 'requested_at', r.requested_at, 'expires_at', r.expires_at,
            'can_decide', r.requested_by <> v_actor AND r.target_id IS DISTINCT FROM v_actor
                AND admin.holds(v_actor, admin.approval_permission(r.action)))
            ORDER BY r.requested_at)
            FROM admin.approval_requests r WHERE r.status = 'PENDING'
              AND (r.requested_by = v_actor OR admin.holds(v_actor, admin.approval_permission(r.action))
                   OR admin.holds(v_actor, 'AUDIT_VIEW'))), '[]'),
        'recent', coalesce((SELECT jsonb_agg(jsonb_build_object('id', r.id, 'action', r.action, 'status', r.status,
            'requested_by', admin.operator_name(r.requested_by), 'decided_by', admin.operator_name(r.decided_by),
            'decision_reason', r.decision_reason, 'requested_at', r.requested_at, 'decided_at', r.decided_at)
            ORDER BY r.decided_at DESC)
            FROM (SELECT * FROM admin.approval_requests r WHERE r.status <> 'PENDING'
                    AND (r.requested_by = v_actor OR r.decided_by = v_actor OR admin.holds(v_actor, 'AUDIT_VIEW'))
                  ORDER BY r.decided_at DESC LIMIT 50) r), '[]'));
    IF admin.holds(v_actor, 'LEDGER_CORRECTION_APPROVE') OR admin.holds(v_actor, 'LEDGER_CORRECTION_REQUEST') THEN
        v := v || jsonb_build_object('corrections', coalesce((SELECT jsonb_agg(jsonb_build_object('id', c.id,
            'type', c.correction_type, 'status', c.status, 'reason', c.reason,
            'requested_by', admin.operator_name(c.requested_by), 'mine', c.requested_by = v_actor,
            'created_at', c.created_at,
            'stale', c.status = 'PENDING' AND c.created_at < clock_timestamp() - interval '72 hours') ORDER BY c.created_at)
            FROM ledger.correction_requests c WHERE c.status IN ('PENDING','APPROVED')), '[]'));
    END IF;
    IF admin.holds(v_actor, 'WITHDRAWAL_REVIEW_APPROVE') OR admin.holds(v_actor, 'WITHDRAWAL_REVIEW_REQUEST') THEN
        v := v || jsonb_build_object(
            'withdrawal_resolutions', coalesce((SELECT jsonb_agg(jsonb_build_object('id', r.id,
                'withdrawal_id', r.withdrawal_id, 'resolution', r.resolution, 'reason', r.reason,
                'requested_by', admin.operator_name(r.requested_by), 'mine', r.requested_by = v_actor,
                'requested_at', r.requested_at, 'expires_at', r.expires_at) ORDER BY r.requested_at)
                FROM payments.withdrawal_resolutions r WHERE r.status = 'OPEN' AND r.expires_at > clock_timestamp()), '[]'),
            'payment_resolutions', coalesce((SELECT jsonb_agg(jsonb_build_object('id', r.id, 'order_id', r.order_id,
                'resolution', r.resolution, 'outcome', r.outcome, 'reason', r.reason,
                'requested_by', admin.operator_name(r.requested_by), 'mine', r.requested_by = v_actor,
                'requested_at', r.requested_at, 'expires_at', r.expires_at) ORDER BY r.requested_at)
                FROM payments.payment_resolutions r WHERE r.status = 'OPEN' AND r.expires_at > clock_timestamp()), '[]'));
    END IF;
    IF admin.holds(v_actor, 'KYC_REVIEW_DECIDE') THEN
        v := v || jsonb_build_object('kyc_proposals', coalesce((SELECT jsonb_agg(jsonb_build_object('id', i.id,
            'customer', admin.customer_summary(i.user_id, false), 'proposed_decision', i.proposed_decision,
            'proposed_by', admin.operator_name(i.proposed_by), 'mine', i.proposed_by = v_actor,
            'review_reason', i.review_reason, 'updated_at', i.updated_at) ORDER BY i.updated_at)
            FROM compliance.identity_verifications i
            WHERE i.status = 'MANUAL_REVIEW' AND i.proposed_decision IS NOT NULL), '[]'));
    END IF;
    RETURN v;
END;
$$;

---------------------------------------------------------------------------
-- Providers, workers and notifications (diagnostics; secrets never shown)
---------------------------------------------------------------------------
CREATE FUNCTION admin.provider_activity(p_section text, p_status text, p_before timestamptz, p_limit integer)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('PROVIDER_OPERATIONS_VIEW');
    v_limit integer := admin.page_limit(p_limit);
    v_rows jsonb;
BEGIN
    PERFORM admin.require(p_section IN ('SUMMARY','OPERATIONS','WEBHOOKS','JOBS'), 'AD422', 'unknown section');
    IF p_section = 'SUMMARY' THEN
        RETURN jsonb_build_object(
            'providers', coalesce((SELECT jsonb_agg(jsonb_build_object('code', p.provider_code, 'name', p.provider_name,
                'type', p.provider_type, 'enabled', p.enabled,
                'operations_24h', (SELECT count(*) FROM integrations.provider_operations o
                    WHERE o.provider_id = p.id AND o.created_at >= clock_timestamp() - interval '24 hours'),
                'errors_24h', (SELECT count(*) FROM integrations.provider_operations o WHERE o.provider_id = p.id
                    AND o.last_error_code IS NOT NULL AND o.updated_at >= clock_timestamp() - interval '24 hours'),
                'webhooks_24h', (SELECT count(*) FROM integrations.webhook_events w WHERE w.provider_id = p.id
                    AND w.received_at >= clock_timestamp() - interval '24 hours'),
                'last_webhook_at', (SELECT max(w.received_at) FROM integrations.webhook_events w WHERE w.provider_id = p.id))
                ORDER BY p.provider_code) FROM integrations.providers p), '[]'),
            'jobs', coalesce((SELECT jsonb_agg(jsonb_build_object('type', x.job_type, 'status', x.status, 'count', x.n,
                'oldest', x.oldest) ORDER BY x.job_type, x.status)
                FROM (SELECT j.job_type, j.status, count(*) AS n, min(j.created_at) AS oldest FROM integrations.jobs j
                      WHERE j.status <> 'SUCCEEDED' OR j.created_at >= clock_timestamp() - interval '24 hours'
                      GROUP BY 1, 2) x), '[]'),
            'can_recover', admin.holds(v_actor, 'PROVIDER_OPERATIONS_RECOVER'));
    ELSIF p_section = 'OPERATIONS' THEN
        SELECT coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'provider', p.provider_code,
            'operation_type', o.operation_type, 'leg', o.leg, 'attempt', o.authorized_attempt, 'financial', o.is_financial,
            'status', o.status, 'last_error_code', o.last_error_code, 'transaction_id', o.transaction_id,
            'external_reference', o.external_reference, 'created_at', o.created_at, 'updated_at', o.updated_at,
            'transitions', coalesce((SELECT jsonb_agg(jsonb_build_object('from', t.previous_status, 'to', t.new_status,
                'cause', t.cause, 'error_code', t.error_code, 'observed', t.observed_status, 'at', t.created_at)
                ORDER BY t.id) FROM integrations.provider_operation_transitions t
                WHERE t.provider_operation_id = o.id), '[]')) ORDER BY o.created_at DESC), '[]') INTO v_rows
        FROM (SELECT * FROM integrations.provider_operations o
              WHERE (p_status IS NULL OR o.status = p_status OR (p_status = 'ERRORS' AND o.last_error_code IS NOT NULL))
                AND (p_before IS NULL OR o.created_at < p_before)
              ORDER BY o.created_at DESC, o.id DESC LIMIT v_limit) o
        JOIN integrations.providers p ON p.id = o.provider_id;
    ELSIF p_section = 'WEBHOOKS' THEN
        -- Payloads and signatures are never returned; only what was decided.
        SELECT coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'provider', p.provider_code,
            'event_type', w.event_type, 'external_event_id', w.external_event_id,
            'signature_verified', w.signature_verified, 'status', w.processing_status,
            'received_at', w.received_at, 'processed_at', w.processed_at) ORDER BY w.received_at DESC), '[]') INTO v_rows
        FROM (SELECT * FROM integrations.webhook_events w WHERE (p_status IS NULL OR w.processing_status = p_status)
                AND (p_before IS NULL OR w.received_at < p_before)
              ORDER BY w.received_at DESC, w.id DESC LIMIT v_limit) w
        JOIN integrations.providers p ON p.id = w.provider_id;
    ELSE
        -- Job payloads may hold personal data and are never returned.
        SELECT coalesce(jsonb_agg(jsonb_build_object('id', j.id, 'type', j.job_type, 'status', j.status,
            'attempts', j.attempts, 'max_attempts', j.max_attempts, 'available_at', j.available_at,
            'last_error', left(j.last_error, 200), 'created_at', j.created_at,
            'recoverable', j.status = 'DEAD_LETTER' AND j.job_type = 'PROVIDER_STATUS_CHECK') ORDER BY j.created_at DESC), '[]')
        INTO v_rows
        FROM (SELECT * FROM integrations.jobs j WHERE (p_status IS NULL OR j.status = p_status)
                AND (p_before IS NULL OR j.created_at < p_before)
              ORDER BY j.created_at DESC, j.id DESC LIMIT v_limit) j;
    END IF;
    RETURN jsonb_build_object('section', p_section, 'rows', v_rows, 'limit', v_limit);
END;
$$;

-- Re-queues a dead-lettered provider status lookup: a read-only question to
-- the provider whose answer is applied by the existing observation rules,
-- so asking again cannot move money. No other job or webhook is re-queued
-- from here; those are resolved through their review workflows.
CREATE FUNCTION admin.requeue_job(p_job uuid, p_reason text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('PROVIDER_OPERATIONS_RECOVER');
    v integrations.jobs%ROWTYPE;
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    SELECT * INTO v FROM integrations.jobs j WHERE j.id = p_job FOR UPDATE;
    PERFORM admin.require(FOUND, 'AD404', 'unknown job');
    PERFORM admin.require(v.status = 'DEAD_LETTER' AND v.job_type = 'PROVIDER_STATUS_CHECK', 'AD409',
        'only a dead-lettered provider status lookup can be re-queued');
    UPDATE integrations.jobs j SET status = 'PENDING', attempts = 0, available_at = clock_timestamp(),
        lease_token = NULL, locked_until = NULL
    WHERE j.id = p_job;
    PERFORM admin.audit(v_actor, 'JOB_REQUEUED', 'integrations.job', p_job, btrim(p_reason),
        jsonb_build_object('job_type', v.job_type, 'previous_attempts', v.attempts,
            'previous_error', left(v.last_error, 200)));
    RETURN 'PENDING';
END;
$$;

CREATE FUNCTION admin.email_deliveries(p_status text, p_before timestamptz, p_limit integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('NOTIFICATION_VIEW');
    v_limit integer := admin.page_limit(p_limit);
BEGIN
    RETURN jsonb_build_object(
        'counts_24h', coalesce((SELECT jsonb_object_agg(x.status, x.n) FROM (SELECT e.status, count(*) AS n
            FROM notifications.email_deliveries e WHERE e.created_at >= clock_timestamp() - interval '24 hours'
            GROUP BY e.status) x), '{}'),
        'counts_7d', coalesce((SELECT jsonb_object_agg(x.status, x.n) FROM (SELECT e.status, count(*) AS n
            FROM notifications.email_deliveries e WHERE e.created_at >= clock_timestamp() - interval '7 days'
            GROUP BY e.status) x), '{}'),
        'deliveries', coalesce((SELECT jsonb_agg(jsonb_build_object('id', e.id, 'customer_id', e.user_id,
            'kind', n.kind, 'category', e.category, 'required', e.required, 'status', e.status,
            'skip_reason', e.skip_reason, 'failure_reason', e.failure_reason, 'last_outcome', e.last_outcome,
            'attempts', e.attempts, 'max_attempts', e.max_attempts, 'created_at', e.created_at,
            'accepted_at', e.accepted_at, 'delivered_at', e.delivered_at, 'bounced_at', e.bounced_at,
            'expires_at', e.expires_at) ORDER BY e.created_at DESC)
            FROM (SELECT * FROM notifications.email_deliveries e
                  WHERE (p_status IS NULL OR e.status = p_status
                         OR (p_status = 'PROBLEMS' AND e.status IN ('FAILED','BOUNCED','UNCERTAIN','EXPIRED')))
                    AND (p_before IS NULL OR e.created_at < p_before)
                  ORDER BY e.created_at DESC, e.id DESC LIMIT v_limit) e
            JOIN notifications.notifications n ON n.id = e.notification_id), '[]'),
        'provider_events', coalesce((SELECT jsonb_agg(jsonb_build_object('outcome', x.outcome, 'effect', x.effect,
            'received_at', x.received_at) ORDER BY x.received_at DESC)
            FROM (SELECT * FROM notifications.email_events v ORDER BY v.id DESC LIMIT 20) x), '[]'),
        'limit', v_limit);
END;
$$;

---------------------------------------------------------------------------
-- Audit log (IMP-P16-011)
---------------------------------------------------------------------------
CREATE FUNCTION admin.audit_log(p_actor uuid, p_action text, p_resource_type text, p_resource uuid,
    p_from timestamptz, p_to timestamptz, p_before timestamptz, p_before_id uuid, p_limit integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('AUDIT_VIEW');
    v_limit integer := admin.page_limit(p_limit);
BEGIN
    PERFORM admin.require(p_action IS NULL OR p_action ~ '^[A-Z][A-Z0-9_]{1,63}$', 'AD422', 'invalid action');
    PERFORM admin.require(p_resource_type IS NULL OR p_resource_type ~ '^[a-z_]+\.[a-z_]+$', 'AD422',
        'invalid resource type');
    RETURN jsonb_build_object('limit', v_limit, 'events', coalesce((SELECT jsonb_agg(jsonb_build_object(
        'id', e.id, 'actor_type', e.actor_type, 'actor_id', e.actor_id,
        'actor_name', coalesce(admin.operator_name(e.actor_id), CASE WHEN e.actor_type = 'CUSTOMER' THEN 'Customer' END),
        'action', e.action, 'resource_type', e.resource_type, 'resource_id', e.resource_id, 'reason', e.reason,
        'correlation_id', e.correlation_id, 'metadata', e.metadata, 'created_at', e.created_at)
        ORDER BY e.created_at DESC, e.id DESC)
        FROM (SELECT * FROM audit.audit_events e
              WHERE (p_actor IS NULL OR e.actor_id = p_actor) AND (p_action IS NULL OR e.action = p_action)
                AND (p_resource_type IS NULL OR e.resource_type = p_resource_type)
                AND (p_resource IS NULL OR e.resource_id = p_resource)
                AND (p_from IS NULL OR e.created_at >= p_from) AND (p_to IS NULL OR e.created_at < p_to)
                AND (p_before IS NULL OR (e.created_at, e.id) < (p_before, coalesce(p_before_id,
                    'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid)))
              ORDER BY e.created_at DESC, e.id DESC LIMIT v_limit) e), '[]'),
        'security_alerts', coalesce((SELECT jsonb_agg(jsonb_build_object('user_id', a.user_id,
            'name', admin.operator_name(a.user_id), 'event', a.event, 'detail', a.detail, 'at', a.created_at)
            ORDER BY a.id DESC)
            FROM (SELECT * FROM admin.auth_events a WHERE a.alert ORDER BY a.id DESC LIMIT 50) a), '[]'));
END;
$$;

---------------------------------------------------------------------------
-- Configuration (read-only; no secrets). Activations, limits and the bank
-- directory stay with the database administrator.
---------------------------------------------------------------------------
CREATE FUNCTION admin.configuration() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('CONFIGURATION_VIEW');
BEGIN
    RETURN jsonb_build_object(
        'assets', coalesce((SELECT jsonb_agg(jsonb_build_object('symbol', a.symbol, 'name', a.name, 'type', a.asset_type,
            'precision', a.accounting_precision, 'enabled', a.enabled, 'suspended', a.suspended_at IS NOT NULL,
            'suspension_reason', a.suspension_reason) ORDER BY a.symbol) FROM wallets.assets a), '[]'),
        'networks', coalesce((SELECT jsonb_agg(jsonb_build_object('code', n.code, 'name', n.name,
            'family', n.chain_family, 'enabled', n.enabled, 'deposits', n.deposits_enabled,
            'withdrawals', n.withdrawals_enabled, 'confirmations', n.required_confirmations) ORDER BY n.code)
            FROM wallets.networks n), '[]'),
        'asset_networks', coalesce((SELECT jsonb_agg(jsonb_build_object('asset', a.symbol, 'network', n.code,
            'contract', an.token_contract, 'decimals', an.token_decimals, 'status', an.status,
            'verification', an.verification_status, 'deposits', an.deposit_enabled, 'withdrawals', an.withdrawal_enabled,
            'withdrawal_activation', (SELECT jsonb_build_object('max_operation_minor', admin.minor_text(w.max_operation_minor),
                'approval_reference', w.approval_reference, 'activated_at', w.activated_at)
                FROM payments.withdrawal_activations w WHERE w.asset_network_id = an.id AND w.deactivated_at IS NULL
                ORDER BY w.activated_at DESC LIMIT 1),
            'internal_transfer_activation', (SELECT jsonb_build_object('max_operation_minor',
                admin.minor_text(t.max_operation_minor), 'approval_reference', t.approval_reference,
                'activated_at', t.activated_at)
                FROM payments.internal_transfer_activations t WHERE t.asset_network_id = an.id
                  AND t.deactivated_at IS NULL ORDER BY t.activated_at DESC LIMIT 1),
            'payment_activations', coalesce((SELECT jsonb_agg(jsonb_build_object('operation', p.operation_type,
                'max_operation_minor', admin.minor_text(p.max_operation_minor), 'approval_reference', p.approval_reference,
                'activated_at', p.activated_at) ORDER BY p.operation_type)
                FROM payments.payment_activations p WHERE p.asset_network_id = an.id AND p.deactivated_at IS NULL), '[]'))
            ORDER BY a.symbol, n.code)
            FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
            JOIN wallets.networks n ON n.id = an.network_id), '[]'),
        'ledger_capabilities', coalesce((SELECT jsonb_agg(jsonb_build_object('capability', c.capability,
            'asset', a.symbol, 'max_operation_minor', admin.minor_text(c.max_operation_minor),
            'approval_reference', c.approval_reference, 'activated_at', c.activated_at) ORDER BY c.capability, a.symbol)
            FROM ledger.capability_activations c JOIN wallets.assets a ON a.id = c.asset_id
            WHERE c.deactivated_at IS NULL), '[]'),
        'providers', coalesce((SELECT jsonb_agg(jsonb_build_object('code', p.provider_code, 'name', p.provider_name,
            'type', p.provider_type, 'enabled', p.enabled) ORDER BY p.provider_code) FROM integrations.providers p), '[]'),
        'blocked_institutions', coalesce((SELECT jsonb_agg(jsonb_build_object('code', i.code, 'names', i.name,
            'environment', i.environment, 'refreshed_at', i.refreshed_at) ORDER BY i.code)
            FROM payments.institutions i WHERE i.ambiguous), '[]'),
        'administrative_sessions', jsonb_build_object('idle_seconds', admin.policy('idle_seconds'),
            'absolute_seconds', admin.policy('absolute_seconds'), 'step_up_seconds', admin.policy('step_up_seconds'),
            'lock_threshold', admin.policy('lock_threshold'), 'lock_seconds', admin.policy('lock_seconds'),
            'invitation_seconds', admin.policy('invitation_seconds'), 'approval_seconds', admin.policy('approval_seconds')),
        'suspensions', (SELECT count(*) FROM admin.financial_suspensions s WHERE s.lifted_at IS NULL));
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA admin FROM PUBLIC;
