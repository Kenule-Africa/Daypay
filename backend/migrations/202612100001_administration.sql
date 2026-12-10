-- Batch 5 (IMP-P16-001, -002, -010, -011, -012): the administrative platform's
-- identity, sessions, operator binding, roles, dual control and emergency
-- controls. Decisions DEC-044 – DEC-048.
--
-- Administrators are identity.users rows (the existing operator identity
-- used by audit.admin_assignments, ledger.operator_logins and every operator
-- function) that carry an admin.administrators record. They never hold a
-- customer credential: customer sign-in needs identity.password_credentials,
-- which administrative provisioning never creates, and administrative
-- sign-in reads only admin.credentials.
--
-- Operator binding (DEC-045). Every operator function acts for
-- ledger.session_operator(). It now also accepts an operator established
-- for the current transaction by admin.bind(), which only the administrative
-- API login (a member of deypay_admin_gateway) may call and which derives the
-- operator from a valid, MFA-completed administrative session token. The
-- operator is never taken from a request.
--
-- Privilege model (infrastructure/postgres/admin-grants.psql): tables belong
-- to the migration owner; functions belong to the NOLOGIN deypay_admin_owner;
-- deypay_admin_gateway executes only the admin interface.
--
-- Error codes: AD401 no valid administrative session, AD403 refused,
-- AD404 unknown record, AD409 state conflict, AD422 invalid input,
-- AD423 account locked, AD428 recent MFA required, AD429 too many attempts.

CREATE SCHEMA admin;
REVOKE ALL ON SCHEMA admin FROM PUBLIC;

---------------------------------------------------------------------------
-- Permissions and operational roles (IMP-P16-002). Permission codes are the
-- existing audit.admin_permissions model; roles are groupings of them.
---------------------------------------------------------------------------
INSERT INTO audit.admin_permissions(permission_code, description) VALUES
    ('DASHBOARD_VIEW', 'View the administrative overview'),
    ('ADMIN_DIRECTORY_VIEW', 'View administrators, their roles and effective permissions'),
    ('ADMIN_PROVISION', 'Request, approve and reset administrative accounts (two people)'),
    ('ADMIN_ROLE_MANAGE', 'Request and approve role grants (two people) and remove roles'),
    ('ADMIN_STATUS_CONTROL', 'Suspend administrators and request or approve their reactivation'),
    ('ADMIN_SESSION_CONTROL', 'End other administrators'' sessions'),
    ('AUDIT_VIEW', 'View the administrative and financial audit log'),
    ('CUSTOMER_VIEW', 'View customer records with masked personal data'),
    ('CUSTOMER_PII_VIEW', 'Reveal unmasked customer contact and bank details (audited)'),
    ('CUSTOMER_RESTRICT', 'Restrict or suspend a customer account and request its restoration'),
    ('CUSTOMER_RESTRICTION_APPROVE', 'Approve another operator''s request to restore a restricted customer'),
    ('CUSTOMER_SESSION_REVOKE', 'End a customer''s sessions'),
    ('CUSTOMER_NOTE', 'Record internal notes on a customer'),
    ('COMPLIANCE_VIEW', 'View screening, restrictions, limits and compliance history'),
    ('TRANSACTION_VIEW', 'View transactions, deposits, withdrawals, payments and refunds'),
    ('TRANSACTION_EXPORT', 'Export bounded transaction reports (audited)'),
    ('LEDGER_VIEW', 'View ledger accounts, balances and journals'),
    ('TREASURY_VIEW', 'View custodial positions, wallet provisioning and balance observations'),
    ('PROVIDER_OPERATIONS_VIEW', 'View provider operations, webhooks and worker queues'),
    ('PROVIDER_OPERATIONS_RECOVER', 'Re-queue failed jobs and events that are explicitly safe to retry'),
    ('NOTIFICATION_VIEW', 'View notification and email delivery diagnostics'),
    ('CONFIGURATION_VIEW', 'View operational configuration without secrets'),
    ('EMERGENCY_SUSPEND', 'Suspend new financial operations immediately'),
    ('EMERGENCY_RESTORE', 'Request or approve the restoration of suspended financial operations (two people)')
ON CONFLICT (permission_code) DO NOTHING;

INSERT INTO audit.admin_roles(role_code, description) VALUES
    ('PLATFORM_ADMINISTRATION', 'Administrative accounts and roles; no financial authority'),
    ('SECURITY_OPERATIONS', 'Administrator security, sessions, audit and emergency controls'),
    ('COMPLIANCE_OPERATIONS', 'Identity review, restrictions, screening and compliance cases'),
    ('FINANCE_OPERATIONS', 'Transactions, reviews, refunds, corrections and reconciliation'),
    ('TREASURY_OPERATIONS', 'Custodial positions, revenue wallet, ledger accounts and reconciliation'),
    ('CUSTOMER_SUPPORT', 'Support cases and the minimum customer and transaction context'),
    ('READ_ONLY_AUDITOR', 'Read-only access to records and the audit log')
ON CONFLICT (role_code) DO NOTHING;

INSERT INTO audit.role_permissions(role_id, permission_id)
SELECT r.id, p.id
FROM (VALUES
    ('PLATFORM_ADMINISTRATION', ARRAY['DASHBOARD_VIEW','ADMIN_DIRECTORY_VIEW','ADMIN_PROVISION','ADMIN_ROLE_MANAGE',
        'ADMIN_STATUS_CONTROL','ADMIN_SESSION_CONTROL','AUDIT_VIEW','CONFIGURATION_VIEW']),
    ('SECURITY_OPERATIONS', ARRAY['DASHBOARD_VIEW','ADMIN_DIRECTORY_VIEW','ADMIN_STATUS_CONTROL','ADMIN_SESSION_CONTROL',
        'AUDIT_VIEW','CONFIGURATION_VIEW','EMERGENCY_SUSPEND','EMERGENCY_RESTORE','PROVIDER_OPERATIONS_VIEW',
        'NOTIFICATION_VIEW','CUSTOMER_VIEW','CUSTOMER_SESSION_REVOKE']),
    ('COMPLIANCE_OPERATIONS', ARRAY['DASHBOARD_VIEW','CUSTOMER_VIEW','CUSTOMER_PII_VIEW','CUSTOMER_RESTRICT',
        'CUSTOMER_RESTRICTION_APPROVE','CUSTOMER_SESSION_REVOKE','CUSTOMER_NOTE','COMPLIANCE_VIEW','KYC_REVIEW_VIEW',
        'KYC_REVIEW_DECIDE','DEPOSIT_SCREENING_DECIDE','TRANSACTION_VIEW','SUPPORT_CASE_VIEW','EMERGENCY_SUSPEND']),
    ('FINANCE_OPERATIONS', ARRAY['DASHBOARD_VIEW','CUSTOMER_VIEW','CUSTOMER_NOTE','TRANSACTION_VIEW',
        'TRANSACTION_EXPORT','LEDGER_VIEW','LEDGER_CORRECTION_REQUEST','LEDGER_CORRECTION_APPROVE',
        'RECONCILIATION_OPERATE','DEPOSIT_REVIEW_RESOLVE','WITHDRAWAL_REVIEW_REQUEST','WITHDRAWAL_REVIEW_APPROVE',
        'REVENUE_VIEW','TREASURY_VIEW','PROVIDER_OPERATIONS_VIEW','PROVIDER_OPERATIONS_RECOVER','SUPPORT_CASE_VIEW',
        'EMERGENCY_SUSPEND']),
    ('TREASURY_OPERATIONS', ARRAY['DASHBOARD_VIEW','TREASURY_VIEW','REVENUE_VIEW','LEDGER_VIEW',
        'RECONCILIATION_OPERATE','TRANSACTION_VIEW','PROVIDER_OPERATIONS_VIEW','EMERGENCY_SUSPEND']),
    ('CUSTOMER_SUPPORT', ARRAY['DASHBOARD_VIEW','CUSTOMER_VIEW','CUSTOMER_NOTE','TRANSACTION_VIEW',
        'SUPPORT_CASE_VIEW','SUPPORT_CASE_RESPOND','NOTIFICATION_VIEW']),
    ('READ_ONLY_AUDITOR', ARRAY['DASHBOARD_VIEW','AUDIT_VIEW','ADMIN_DIRECTORY_VIEW','CUSTOMER_VIEW',
        'COMPLIANCE_VIEW','TRANSACTION_VIEW','LEDGER_VIEW','REVENUE_VIEW','TREASURY_VIEW',
        'PROVIDER_OPERATIONS_VIEW','NOTIFICATION_VIEW','CONFIGURATION_VIEW','SUPPORT_CASE_VIEW','KYC_REVIEW_VIEW'])
) AS m(role_code, permissions)
JOIN audit.admin_roles r ON r.role_code = m.role_code
CROSS JOIN LATERAL unnest(m.permissions) AS code(permission_code)
JOIN audit.admin_permissions p ON p.permission_code = code.permission_code
ON CONFLICT DO NOTHING;

-- Role assignments are history: revoked, never deleted.
ALTER TABLE audit.admin_assignments ADD COLUMN assigned_by uuid REFERENCES identity.users,
    ADD COLUMN revoked_by uuid REFERENCES identity.users,
    ADD COLUMN approval_request_id uuid,
    ADD COLUMN revoke_reason text CHECK (revoke_reason IS NULL OR (btrim(revoke_reason) <> ''
        AND length(revoke_reason) <= 500 AND revoke_reason !~ '[[:cntrl:]]'));
CREATE TRIGGER no_assignment_delete BEFORE DELETE OR TRUNCATE ON audit.admin_assignments
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();
CREATE INDEX audit_events_time ON audit.audit_events(created_at DESC, id DESC);
CREATE INDEX audit_events_actor ON audit.audit_events(actor_id, created_at DESC) WHERE actor_id IS NOT NULL;
CREATE INDEX audit_events_action ON audit.audit_events(action, created_at DESC);

---------------------------------------------------------------------------
-- Administrators, credentials, MFA and sessions (IMP-P16-001, DEC-044)
---------------------------------------------------------------------------
CREATE TABLE admin.administrators (
    user_id uuid PRIMARY KEY REFERENCES identity.users,
    display_name text NOT NULL CHECK (length(btrim(display_name)) BETWEEN 2 AND 80 AND display_name !~ '[[:cntrl:]]'),
    -- INVITED until the invitation is accepted and MFA is enrolled.
    status text NOT NULL DEFAULT 'INVITED' CHECK (status IN ('INVITED','ACTIVE','SUSPENDED')),
    status_reason text CHECK (status_reason IS NULL OR (btrim(status_reason) <> '' AND length(status_reason) <= 500
        AND status_reason !~ '[[:cntrl:]]')),
    -- NULL only for an account created by the database administrator's
    -- bootstrap procedure (admin.bootstrap_administrator).
    provisioned_by uuid REFERENCES identity.users,
    provisioning_reference text NOT NULL CHECK (length(provisioning_reference) BETWEEN 1 AND 256
        AND provisioning_reference !~ '[[:cntrl:]]'),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    activated_at timestamptz,
    status_changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (status = 'INVITED' OR activated_at IS NOT NULL),
    CHECK (provisioned_by IS DISTINCT FROM user_id)
);
CREATE TRIGGER no_administrator_delete BEFORE DELETE OR TRUNCATE ON admin.administrators
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

CREATE TABLE admin.credentials (
    user_id uuid PRIMARY KEY REFERENCES admin.administrators,
    password_hash text NOT NULL CHECK (password_hash LIKE '$argon2id$%' AND octet_length(password_hash) <= 512),
    changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    failed_attempts integer NOT NULL DEFAULT 0 CHECK (failed_attempts >= 0),
    locked_until timestamptz
);

-- One-time onboarding and reset links. Only a SHA-256 digest is stored; the
-- token reaches the administrator out of band and is never logged.
CREATE TABLE admin.invitations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES admin.administrators,
    purpose text NOT NULL CHECK (purpose IN ('ONBOARDING','RESET')),
    token_sha256 bytea NOT NULL UNIQUE CHECK (length(token_sha256) = 32),
    issued_by uuid REFERENCES identity.users,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires_at timestamptz NOT NULL,
    consumed_at timestamptz,
    revoked_at timestamptz,
    CHECK (expires_at > created_at),
    CHECK (consumed_at IS NULL OR revoked_at IS NULL)
);
CREATE UNIQUE INDEX one_open_invitation ON admin.invitations(user_id) WHERE consumed_at IS NULL AND revoked_at IS NULL;

-- TOTP factors (RFC 6238, 30 s, 6 digits, SHA-1 as authenticator apps
-- implement it). The secret is AES-256-GCM ciphertext under ADMIN_MFA_KEY,
-- which only the administrative API process holds. last_step makes every
-- accepted code single-use: a code is accepted only for a later step.
CREATE TABLE admin.mfa_factors (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES admin.administrators,
    -- PENDING factors belong to the session that began enrollment.
    enrolling_session_id uuid,
    secret_ciphertext bytea NOT NULL CHECK (octet_length(secret_ciphertext) BETWEEN 28 AND 256),
    key_reference text NOT NULL CHECK (key_reference ~ '^[a-z0-9][a-z0-9:._-]{0,63}$'),
    status text NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING','ACTIVE','REVOKED')),
    last_step bigint NOT NULL DEFAULT 0 CHECK (last_step >= 0),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    activated_at timestamptz,
    revoked_at timestamptz,
    CHECK ((status = 'ACTIVE') = (activated_at IS NOT NULL AND revoked_at IS NULL)),
    CHECK ((status = 'REVOKED') = (revoked_at IS NOT NULL)),
    CHECK (status <> 'PENDING' OR enrolling_session_id IS NOT NULL)
);
CREATE UNIQUE INDEX one_active_factor ON admin.mfa_factors(user_id) WHERE status = 'ACTIVE';
CREATE UNIQUE INDEX one_pending_factor ON admin.mfa_factors(user_id) WHERE status = 'PENDING';

-- Single-use recovery codes, stored as SHA-256 of a 100-bit random code.
CREATE TABLE admin.recovery_codes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    factor_id uuid NOT NULL REFERENCES admin.mfa_factors,
    user_id uuid NOT NULL REFERENCES admin.administrators,
    code_sha256 bytea NOT NULL UNIQUE CHECK (length(code_sha256) = 32),
    consumed_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX recovery_codes_user ON admin.recovery_codes(user_id) WHERE consumed_at IS NULL;

-- Stages: PASSWORD (password verified, MFA outstanding), ENROLLING
-- (invitation accepted, factor not yet confirmed), ACTIVE (MFA completed).
-- Only ACTIVE sessions can be bound to operator actions.
CREATE TABLE admin.sessions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES admin.administrators,
    token_sha256 bytea NOT NULL UNIQUE CHECK (length(token_sha256) = 32),
    stage text NOT NULL CHECK (stage IN ('PASSWORD','ENROLLING','ACTIVE')),
    device_label text CHECK (device_label ~ '^[A-Za-z0-9][A-Za-z0-9 .()/+-]{0,63}$'),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    last_seen_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    idle_expires_at timestamptz NOT NULL,
    absolute_expires_at timestamptz NOT NULL,
    mfa_verified_at timestamptz,
    mfa_failures integer NOT NULL DEFAULT 0 CHECK (mfa_failures >= 0),
    rotated_at timestamptz,
    revoked_at timestamptz,
    revoke_reason text CHECK (revoke_reason ~ '^[A-Z][A-Z_]{1,40}$'),
    CHECK (idle_expires_at <= absolute_expires_at AND absolute_expires_at > created_at),
    CHECK ((stage = 'ACTIVE') = (mfa_verified_at IS NOT NULL)),
    CHECK ((revoked_at IS NULL) = (revoke_reason IS NULL))
);
CREATE INDEX admin_sessions_user ON admin.sessions(user_id) WHERE revoked_at IS NULL;
CREATE TRIGGER no_admin_session_delete BEFORE DELETE OR TRUNCATE ON admin.sessions
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Authentication history and security alerts (append-only). Never holds an
-- address, token, code or hash.
CREATE TABLE admin.auth_events (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id uuid REFERENCES admin.administrators,
    session_id uuid,
    event text NOT NULL CHECK (event ~ '^[A-Z][A-Z_]{2,48}$'),
    alert boolean NOT NULL DEFAULT false,
    detail jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(detail) = 'object'),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX admin_auth_events_user ON admin.auth_events(user_id, created_at DESC);
CREATE INDEX admin_auth_events_alerts ON admin.auth_events(created_at DESC) WHERE alert;
CREATE TRIGGER immutable_admin_auth_events BEFORE UPDATE OR DELETE OR TRUNCATE ON admin.auth_events
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Sign-in throttling per address digest and globally (minute buckets).
CREATE TABLE admin.login_windows (
    subject bytea NOT NULL CHECK (length(subject) = 32),
    window_start timestamptz NOT NULL,
    hits integer NOT NULL CHECK (hits > 0),
    PRIMARY KEY (subject, window_start)
);

-- The operator of the current transaction, established only by admin.bind()
-- or admin.claim_reconciliation() (unlogged: never needed after commit).
CREATE UNLOGGED TABLE admin.operator_contexts (
    backend_pid integer NOT NULL,
    xact xid8 NOT NULL,
    user_id uuid NOT NULL,
    session_id uuid,
    step_up boolean NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (backend_pid, xact)
);

---------------------------------------------------------------------------
-- Dual control for administrative actions (IMP-P16-010, DEC-046). Financial
-- dual control stays in its own routines (ledger corrections, withdrawal and
-- payment resolutions, KYC review, custody approvals); the approval queue
-- shows both.
---------------------------------------------------------------------------
CREATE TABLE admin.approval_requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    action text NOT NULL CHECK (action IN ('ADMIN_PROVISION','ROLE_GRANT','ADMIN_REACTIVATE','ADMIN_RESET',
        'CUSTOMER_RESTORE','EMERGENCY_RESTORE')),
    target_id uuid,
    payload jsonb NOT NULL CHECK (jsonb_typeof(payload) = 'object'),
    payload_sha256 bytea NOT NULL CHECK (length(payload_sha256) = 32),
    reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 10 AND 1000 AND reason !~ '[[:cntrl:]]'),
    requested_by uuid NOT NULL REFERENCES identity.users,
    requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires_at timestamptz NOT NULL,
    status text NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING','EXECUTED','REJECTED','CANCELLED','EXPIRED')),
    decided_by uuid REFERENCES identity.users,
    decided_at timestamptz,
    decision_reason text CHECK (decision_reason IS NULL OR (btrim(decision_reason) <> ''
        AND length(decision_reason) <= 1000 AND decision_reason !~ '[[:cntrl:]]')),
    result jsonb CHECK (result IS NULL OR jsonb_typeof(result) = 'object'),
    CHECK (expires_at > requested_at),
    CHECK ((status = 'PENDING') = (decided_at IS NULL)),
    CHECK (status NOT IN ('EXECUTED','REJECTED') OR decided_by IS NOT NULL),
    -- Nobody approves or rejects their own request (cancelling it is theirs).
    CHECK (status = 'CANCELLED' OR decided_by IS DISTINCT FROM requested_by)
);
CREATE INDEX approval_requests_pending ON admin.approval_requests(requested_at) WHERE status = 'PENDING';
CREATE UNIQUE INDEX one_pending_approval ON admin.approval_requests(action, payload_sha256) WHERE status = 'PENDING';
CREATE FUNCTION admin.guard_approval() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF OLD.status <> 'PENDING'
       OR (NEW.id, NEW.action, NEW.target_id, NEW.payload, NEW.payload_sha256, NEW.reason, NEW.requested_by,
           NEW.requested_at, NEW.expires_at)
          IS DISTINCT FROM
          (OLD.id, OLD.action, OLD.target_id, OLD.payload, OLD.payload_sha256, OLD.reason, OLD.requested_by,
           OLD.requested_at, OLD.expires_at) THEN
        RAISE EXCEPTION 'an approval request is decided once and its terms never change' USING ERRCODE = 'AD409';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_approval BEFORE UPDATE ON admin.approval_requests
    FOR EACH ROW EXECUTE FUNCTION admin.guard_approval();
CREATE TRIGGER no_approval_delete BEFORE DELETE OR TRUNCATE ON admin.approval_requests
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();
ALTER TABLE audit.admin_assignments ADD FOREIGN KEY (approval_request_id) REFERENCES admin.approval_requests;

---------------------------------------------------------------------------
-- Customer administration (IMP-P16-003)
---------------------------------------------------------------------------
ALTER TABLE compliance.account_restrictions
    ADD COLUMN note text CHECK (note IS NULL OR (btrim(note) <> '' AND length(note) <= 1000 AND note !~ '[[:cntrl:]]')),
    ADD COLUMN lifted_by uuid REFERENCES identity.users,
    ADD COLUMN lift_approval_id uuid REFERENCES admin.approval_requests;
CREATE INDEX account_restrictions_active ON compliance.account_restrictions(user_id) WHERE active;

CREATE TABLE admin.customer_notes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    customer_id uuid NOT NULL REFERENCES identity.users,
    author_id uuid NOT NULL REFERENCES identity.users,
    category text NOT NULL CHECK (category IN ('GENERAL','COMPLIANCE','FINANCE','SUPPORT','SECURITY')),
    body text NOT NULL CHECK (length(btrim(body)) BETWEEN 2 AND 2000 AND body !~ '[[:cntrl:]]'),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX customer_notes_customer ON admin.customer_notes(customer_id, created_at DESC);
CREATE TRIGGER immutable_customer_notes BEFORE UPDATE OR DELETE OR TRUNCATE ON admin.customer_notes
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

---------------------------------------------------------------------------
-- Emergency financial operation suspension (IMP-P16-012, DEC-047). A
-- suspension refuses new initiation (quotes and acceptances) in its scope.
-- It never cancels, releases or reverses anything: accepted and submitted
-- operations, deposits, refunds, settlement and reconciliation continue.
-- Lifting it restores only what was activated before; activations remain
-- the database administrator's.
---------------------------------------------------------------------------
CREATE TABLE admin.financial_suspensions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    scope text NOT NULL CHECK (scope IN ('ALL','EXTERNAL_WITHDRAWAL','INTERNAL_TRANSFER','ONRAMP','OFFRAMP',
        'PAY_ANYONE','CONVERSION')),
    network_id uuid REFERENCES wallets.networks,
    provider_id uuid REFERENCES integrations.providers,
    reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 10 AND 1000 AND reason !~ '[[:cntrl:]]'),
    suspended_by uuid NOT NULL REFERENCES identity.users,
    suspended_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    lifted_at timestamptz,
    lifted_by uuid REFERENCES identity.users,
    lift_approval_id uuid REFERENCES admin.approval_requests,
    CHECK ((lifted_at IS NULL) = (lifted_by IS NULL) AND (lifted_at IS NULL) = (lift_approval_id IS NULL))
);
CREATE UNIQUE INDEX one_active_suspension ON admin.financial_suspensions(scope,
    coalesce(network_id, '00000000-0000-0000-0000-000000000000'::uuid),
    coalesce(provider_id, '00000000-0000-0000-0000-000000000000'::uuid)) WHERE lifted_at IS NULL;
CREATE TRIGGER no_suspension_delete BEFORE DELETE OR TRUNCATE ON admin.financial_suspensions
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Shared with every initiation in the trigger below; a suspension takes the
-- lock exclusively, so it commits only after initiations already under way,
-- and every later initiation sees it.
CREATE FUNCTION admin.suspension_lock_key() RETURNS bigint
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT hashtextextended('deypay.admin.financial_suspension', 0);
$$;

CREATE FUNCTION admin.suspended(p_scope text, p_network uuid, p_provider uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT EXISTS (SELECT 1 FROM admin.financial_suspensions s
                   WHERE s.lifted_at IS NULL AND s.scope IN ('ALL', p_scope)
                     AND (s.network_id IS NULL OR s.network_id = p_network)
                     AND (s.provider_id IS NULL OR s.provider_id = p_provider));
$$;

CREATE FUNCTION admin.refuse_suspended_initiation() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_scope text;
    v_network uuid;
    v_provider uuid;
    v_code text;
BEGIN
    -- One branch per table, so no statement reads a field its row lacks.
    IF TG_TABLE_NAME = 'withdrawals' THEN
        -- A funding transfer of an accepted payment order is not a new initiation.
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
        SELECT an.network_id INTO v_network FROM wallets.asset_networks an
        WHERE an.id = coalesce(NEW.source_asset_network_id, NEW.destination_asset_network_id);
        v_provider := NEW.provider_id;
        v_code := 'PY005';
    ELSE
        v_scope := NEW.operation_type;
        SELECT an.network_id INTO v_network FROM payments.payment_quotes q
        JOIN wallets.asset_networks an ON an.id = coalesce(q.source_asset_network_id, q.destination_asset_network_id)
        WHERE q.id = NEW.quote_id;
        v_provider := NEW.provider_id;
        v_code := 'PY005';
    END IF;
    PERFORM pg_advisory_xact_lock_shared(admin.suspension_lock_key());
    IF admin.suspended(v_scope, v_network, v_provider) THEN
        RAISE EXCEPTION 'this service is temporarily suspended' USING ERRCODE = v_code;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER refuse_suspended_quote BEFORE INSERT ON payments.withdrawal_quotes
    FOR EACH ROW EXECUTE FUNCTION admin.refuse_suspended_initiation();
CREATE TRIGGER refuse_suspended_withdrawal BEFORE INSERT ON payments.withdrawals
    FOR EACH ROW EXECUTE FUNCTION admin.refuse_suspended_initiation();
CREATE TRIGGER refuse_suspended_payment_quote BEFORE INSERT ON payments.payment_quotes
    FOR EACH ROW EXECUTE FUNCTION admin.refuse_suspended_initiation();
CREATE TRIGGER refuse_suspended_payment_order BEFORE INSERT ON payments.payment_orders
    FOR EACH ROW EXECUTE FUNCTION admin.refuse_suspended_initiation();

---------------------------------------------------------------------------
-- Reconciliation requests (IMP-P16-007): queued by an operator, executed
-- outside the HTTP request by the administrative process's bounded worker
-- under the requesting operator's identity.
---------------------------------------------------------------------------
CREATE TABLE admin.reconciliation_requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    suite text NOT NULL CHECK (suite IN ('LEDGER','SETTLEMENT','CUSTODY')),
    period_start timestamptz NOT NULL,
    period_end timestamptz NOT NULL,
    requested_by uuid NOT NULL REFERENCES identity.users,
    status text NOT NULL DEFAULT 'QUEUED' CHECK (status IN ('QUEUED','RUNNING','COMPLETED','FAILED','CANCELLED')),
    run_ids uuid[] NOT NULL DEFAULT '{}',
    failure text CHECK (failure IS NULL OR failure ~ '^[A-Z0-9][A-Z0-9_]{1,63}$'),
    attempts integer NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 3),
    lease_token uuid,
    locked_until timestamptz,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    started_at timestamptz,
    finished_at timestamptz,
    CHECK (period_end > period_start AND period_end - period_start <= interval '93 days'),
    CHECK ((status = 'RUNNING') = (lease_token IS NOT NULL) AND (lease_token IS NULL) = (locked_until IS NULL)),
    CHECK ((status IN ('COMPLETED','FAILED','CANCELLED')) = (finished_at IS NOT NULL))
);
CREATE UNIQUE INDEX one_open_reconciliation ON admin.reconciliation_requests(suite)
    WHERE status IN ('QUEUED','RUNNING');
CREATE INDEX reconciliation_requests_recent ON admin.reconciliation_requests(created_at DESC);

-- Indexes for bounded administrative queries on existing tables.
CREATE INDEX transactions_created ON payments.transactions(created_at DESC, id DESC);
CREATE INDEX transactions_type_created ON payments.transactions(transaction_type, created_at DESC);
CREATE INDEX users_created ON identity.users(created_at DESC, id DESC);
CREATE INDEX deposits_detected ON payments.deposits(detected_at DESC, id DESC);
CREATE INDEX deposits_hash ON payments.deposits(blockchain_tx_hash);
CREATE INDEX withdrawals_created ON payments.withdrawals(created_at DESC, id DESC);
CREATE INDEX withdrawals_hash ON payments.withdrawals(transaction_hash) WHERE transaction_hash IS NOT NULL;
CREATE INDEX withdrawals_provider_reference ON payments.withdrawals(provider_reference) WHERE provider_reference IS NOT NULL;
CREATE INDEX payment_orders_created ON payments.payment_orders(created_at DESC, id DESC);
CREATE INDEX payment_orders_provider_hash ON payments.payment_orders(provider_hash) WHERE provider_hash IS NOT NULL;
CREATE INDEX payment_refunds_status ON payments.payment_refunds(status, due_at);
CREATE INDEX support_cases_created ON support.cases(created_at DESC, id DESC);
CREATE INDEX email_deliveries_created ON notifications.email_deliveries(created_at DESC, id DESC);
CREATE INDEX email_deliveries_problem ON notifications.email_deliveries(status, created_at DESC)
    WHERE status IN ('FAILED','BOUNCED','UNCERTAIN','EXPIRED');
CREATE INDEX provider_operations_created ON integrations.provider_operations(created_at DESC, id DESC);
CREATE INDEX webhook_events_received ON integrations.webhook_events(received_at DESC, id DESC);
CREATE INDEX jobs_dead ON integrations.jobs(created_at DESC) WHERE status = 'DEAD_LETTER';
CREATE INDEX reconciliation_runs_recent ON operations.reconciliation_runs(started_at DESC, id DESC);
CREATE INDEX identity_verifications_user ON compliance.identity_verifications(user_id, created_at DESC);

---------------------------------------------------------------------------
-- Operator binding (DEC-045)
---------------------------------------------------------------------------
-- The bound operator of this session's login, or the operator that
-- admin.bind() established for this transaction on the administrative API's
-- login. Neither SET ROLE nor SECURITY DEFINER changes session_user. Only
-- ledger routines (owned by deypay_ledger_owner) call it, so that owner alone
-- reads admin.operator_contexts (admin-grants.psql).
CREATE OR REPLACE FUNCTION ledger.session_operator() RETURNS uuid
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    bound uuid;
BEGIN
    SELECT o.user_id INTO bound FROM ledger.operator_logins o
    WHERE o.login_name = session_user::text AND o.revoked_at IS NULL;
    -- A superuser is a member of every role; it is never the gateway.
    IF bound IS NULL
       AND EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.rolname = 'deypay_admin_gateway')
       AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.rolname = session_user AND r.rolsuper)
       AND pg_catalog.pg_has_role(session_user, 'deypay_admin_gateway', 'MEMBER') THEN
        SELECT c.user_id INTO bound FROM admin.operator_contexts c
        WHERE c.backend_pid = pg_catalog.pg_backend_pid() AND c.xact = pg_catalog.pg_current_xact_id_if_assigned();
    END IF;
    IF bound IS NULL THEN
        RAISE EXCEPTION 'no operator is bound to this database login' USING ERRCODE = 'LE016';
    END IF;
    RETURN bound;
END;
$$;

---------------------------------------------------------------------------
-- Internal helpers (owned by deypay_admin_owner; never granted)
---------------------------------------------------------------------------
CREATE FUNCTION admin.policy(p_name text) RETURNS integer
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    -- Conservative engineering defaults (DEC-044), stricter than the
    -- customer's 15-minute idle and 8-hour absolute sessions.
    SELECT CASE p_name
        WHEN 'idle_seconds' THEN 600            -- 10 minutes without activity
        WHEN 'absolute_seconds' THEN 28800      -- 8 hours, never extended
        WHEN 'pending_seconds' THEN 300         -- password verified, MFA outstanding
        WHEN 'enrolling_seconds' THEN 900       -- invitation accepted, MFA not confirmed
        WHEN 'step_up_seconds' THEN 300         -- recent MFA for sensitive actions
        WHEN 'invitation_seconds' THEN 86400    -- one-time link lifetime
        WHEN 'lock_threshold' THEN 5            -- failures before a lock
        WHEN 'lock_seconds' THEN 900            -- lock duration
        WHEN 'approval_seconds' THEN 86400      -- dual-control request lifetime
        WHEN 'address_per_window' THEN 10       -- sign-in attempts per address per 15 minutes
        WHEN 'global_per_minute' THEN 120       -- sign-in attempts per minute overall
    END;
$$;

CREATE FUNCTION admin.require(p_condition boolean, p_code text, p_message text) RETURNS void
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF p_condition IS NOT TRUE THEN
        RAISE EXCEPTION '%', p_message USING ERRCODE = p_code;
    END IF;
END;
$$;

CREATE FUNCTION admin.text_ok(p_value text, p_min integer, p_max integer) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT p_value IS NOT NULL AND length(btrim(p_value)) BETWEEN p_min AND p_max AND p_value !~ '[[:cntrl:]]';
$$;

CREATE FUNCTION admin.require_gateway() RETURNS void
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.rolname = 'deypay_admin_gateway')
       OR NOT pg_catalog.pg_has_role(session_user, 'deypay_admin_gateway', 'MEMBER') THEN
        RAISE EXCEPTION 'only the administrative API may establish an operator' USING ERRCODE = 'AD403';
    END IF;
END;
$$;

CREATE FUNCTION admin.event(p_user uuid, p_session uuid, p_event text, p_alert boolean, p_detail jsonb) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO admin.auth_events(user_id, session_id, event, alert, detail)
    VALUES (p_user, p_session, p_event, p_alert, coalesce(p_detail, '{}'::jsonb));
$$;

-- Audit records written by the administrative API; the database login is
-- always recorded, and a failure to write aborts the action.
CREATE FUNCTION admin.audit(p_actor uuid, p_action text, p_resource_type text, p_resource uuid, p_reason text,
    p_metadata jsonb) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
    VALUES ('ADMIN', p_actor, p_action, p_resource_type, p_resource, p_reason,
        coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object('database_login', session_user::text));
$$;

-- The operator of this transaction holding p_permission (LE016/LE013 otherwise).
CREATE FUNCTION admin.actor(p_permission text) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid;
BEGIN
    SELECT c.user_id INTO v_actor FROM admin.operator_contexts c
    WHERE c.backend_pid = pg_catalog.pg_backend_pid() AND c.xact = pg_catalog.pg_current_xact_id_if_assigned();
    IF v_actor IS NULL THEN
        RAISE EXCEPTION 'no administrative session is bound to this request' USING ERRCODE = 'LE016';
    END IF;
    PERFORM ledger.require_permission(v_actor, p_permission);
    RETURN v_actor;
END;
$$;

-- As admin.actor, for sensitive actions that need MFA within the last five minutes.
CREATE FUNCTION admin.sensitive_actor(p_permission text) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor(p_permission);
BEGIN
    IF NOT EXISTS (SELECT 1 FROM admin.operator_contexts c
                   WHERE c.backend_pid = pg_catalog.pg_backend_pid()
                     AND c.xact = pg_catalog.pg_current_xact_id_if_assigned() AND c.step_up) THEN
        RAISE EXCEPTION 'confirm with your authenticator before this action' USING ERRCODE = 'AD428';
    END IF;
    RETURN v_actor;
END;
$$;

CREATE FUNCTION admin.holds(p_user uuid, p_permission text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT ledger.holds_permission(p_user, p_permission);
$$;

CREATE FUNCTION admin.revoke_sessions(p_user uuid, p_reason text, p_except uuid) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_count integer;
BEGIN
    UPDATE admin.sessions s SET revoked_at = clock_timestamp(), revoke_reason = p_reason
    WHERE s.user_id = p_user AND s.revoked_at IS NULL AND s.id IS DISTINCT FROM p_except;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$;

-- Masks an e-mail address for viewers without CUSTOMER_PII_VIEW.
CREATE FUNCTION admin.mask_email(p_email text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE WHEN p_email IS NULL THEN NULL
                ELSE left(split_part(p_email, '@', 1), 1) || '•••@' || split_part(p_email, '@', 2) END;
$$;

CREATE FUNCTION admin.mask_tail(p_value text, p_visible integer) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE WHEN p_value IS NULL THEN NULL
                WHEN length(p_value) <= p_visible THEN repeat('•', length(p_value))
                ELSE repeat('•', least(length(p_value) - p_visible, 8)) || right(p_value, p_visible) END;
$$;

CREATE FUNCTION admin.minor_text(p_amount numeric) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE WHEN p_amount IS NULL THEN NULL ELSE trunc(p_amount)::text END;
$$;

---------------------------------------------------------------------------
-- Bootstrap (database administrator only; never granted to a runtime role)
---------------------------------------------------------------------------
-- Creates an INVITED administrator with its roles and a one-time onboarding
-- invitation whose SHA-256 digest is supplied (the token itself is generated
-- and shown once by `deypay-admin bootstrap`). Use under change control for
-- the first two administrators; later accounts are provisioned in the
-- application with two-person approval.
CREATE FUNCTION admin.bootstrap_administrator(p_email text, p_display_name text, p_roles text[],
    p_approval_reference text, p_token_sha256 bytea) RETURNS uuid
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_user uuid;
    v_email text := lower(btrim(p_email));
BEGIN
    PERFORM admin.require(v_email ~ '^[^@[:space:]]{1,64}@[^@[:space:]]{1,190}\.[a-z]{2,}$', 'AD422', 'invalid email');
    PERFORM admin.require(admin.text_ok(p_display_name, 2, 80), 'AD422', 'invalid display name');
    PERFORM admin.require(admin.text_ok(p_approval_reference, 1, 256), 'AD422', 'an approval reference is required');
    PERFORM admin.require(length(p_token_sha256) = 32, 'AD422', 'invalid invitation digest');
    PERFORM admin.require(cardinality(p_roles) BETWEEN 1 AND 7 AND NOT EXISTS (
        SELECT 1 FROM unnest(p_roles) r WHERE NOT EXISTS (SELECT 1 FROM audit.admin_roles a WHERE a.role_code = r)),
        'AD422', 'unknown role');
    PERFORM admin.require(NOT EXISTS (SELECT 1 FROM identity.users u WHERE u.email = v_email), 'AD409',
        'this address already belongs to an account');
    INSERT INTO identity.users(email, status) VALUES (v_email, 'REGISTERED') RETURNING id INTO v_user;
    INSERT INTO admin.administrators(user_id, display_name, provisioning_reference)
    VALUES (v_user, btrim(p_display_name), p_approval_reference);
    INSERT INTO audit.admin_assignments(user_id, role_id)
    SELECT v_user, r.id FROM audit.admin_roles r WHERE r.role_code = ANY (p_roles);
    INSERT INTO admin.invitations(user_id, purpose, token_sha256, expires_at)
    VALUES (v_user, 'ONBOARDING', p_token_sha256, clock_timestamp() + make_interval(secs => admin.policy('invitation_seconds')));
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
    VALUES ('SYSTEM', NULL, 'ADMIN_BOOTSTRAPPED', 'admin.administrator', v_user, p_approval_reference,
        jsonb_build_object('roles', to_jsonb(p_roles), 'database_login', session_user::text));
    PERFORM admin.event(v_user, NULL, 'ACCOUNT_BOOTSTRAPPED', true, jsonb_build_object('roles', to_jsonb(p_roles)));
    RETURN v_user;
END;
$$;

---------------------------------------------------------------------------
-- Authentication interface (administrative API login only)
---------------------------------------------------------------------------
-- Admits a sign-in attempt: at most address_per_window per address digest
-- per 15 minutes and global_per_minute overall.
CREATE FUNCTION admin.admit_login(p_subject bytea) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_minute timestamptz := date_trunc('minute', clock_timestamp());
    v_global bytea := sha256(convert_to('deypay.admin.login.global', 'UTF8'));
    v_hits integer;
BEGIN
    PERFORM admin.require_gateway();
    PERFORM admin.require(length(p_subject) = 32, 'AD422', 'invalid subject');
    DELETE FROM admin.login_windows w WHERE w.window_start < clock_timestamp() - interval '1 hour';
    INSERT INTO admin.login_windows AS w(subject, window_start, hits) VALUES (v_global, v_minute, 1)
    ON CONFLICT (subject, window_start) DO UPDATE SET hits = w.hits + 1 RETURNING w.hits INTO v_hits;
    IF v_hits > admin.policy('global_per_minute') THEN
        RETURN false;
    END IF;
    INSERT INTO admin.login_windows AS w(subject, window_start, hits) VALUES (p_subject, v_minute, 1)
    ON CONFLICT (subject, window_start) DO UPDATE SET hits = w.hits + 1;
    SELECT sum(w.hits) INTO v_hits FROM admin.login_windows w
    WHERE w.subject = p_subject AND w.window_start > clock_timestamp() - interval '15 minutes';
    RETURN v_hits <= admin.policy('address_per_window');
END;
$$;

-- The credential to verify, or no row. A locked or suspended account still
-- returns its row (with flags) so the caller spends the same hashing work.
CREATE FUNCTION admin.login_material(p_email text)
RETURNS TABLE(user_id uuid, password_hash text, status text, locked boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
BEGIN
    PERFORM admin.require_gateway();
    RETURN QUERY
    SELECT a.user_id, c.password_hash, a.status, coalesce(c.locked_until > clock_timestamp(), false)
    FROM identity.users u JOIN admin.administrators a ON a.user_id = u.id
    JOIN admin.credentials c ON c.user_id = a.user_id
    WHERE u.email = lower(btrim(p_email));
END;
$$;

CREATE FUNCTION admin.record_login_failure(p_user uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_failures integer;
BEGIN
    PERFORM admin.require_gateway();
    IF p_user IS NULL THEN
        RETURN;
    END IF;
    UPDATE admin.credentials c SET failed_attempts = c.failed_attempts + 1,
        locked_until = CASE WHEN c.failed_attempts + 1 >= admin.policy('lock_threshold')
            THEN clock_timestamp() + make_interval(secs => admin.policy('lock_seconds')) ELSE c.locked_until END
    WHERE c.user_id = p_user
    RETURNING c.failed_attempts INTO v_failures;
    PERFORM admin.event(p_user, NULL, 'SIGN_IN_REFUSED', v_failures >= admin.policy('lock_threshold'),
        jsonb_build_object('reason', p_reason, 'failures', v_failures));
    IF v_failures = admin.policy('lock_threshold') THEN
        PERFORM admin.event(p_user, NULL, 'ACCOUNT_LOCKED', true, jsonb_build_object('cause', 'PASSWORD'));
    END IF;
END;
$$;

-- Opens a PASSWORD-stage session after a verified password. The hash that
-- was verified must still be current (a concurrent change wins).
CREATE FUNCTION admin.open_session(p_user uuid, p_checked_hash text, p_token_sha256 bytea, p_device text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_session uuid;
BEGIN
    PERFORM admin.require_gateway();
    PERFORM admin.require(length(p_token_sha256) = 32, 'AD422', 'invalid token');
    PERFORM 1 FROM admin.credentials c WHERE c.user_id = p_user FOR UPDATE;
    PERFORM admin.require(EXISTS (
        SELECT 1 FROM admin.administrators a JOIN admin.credentials c ON c.user_id = a.user_id
        JOIN identity.users u ON u.id = a.user_id
        WHERE a.user_id = p_user AND a.status = 'ACTIVE' AND u.status NOT IN ('SUSPENDED','CLOSED')
          AND c.password_hash = p_checked_hash AND (c.locked_until IS NULL OR c.locked_until <= clock_timestamp())),
        'AD401', 'sign-in refused');
    PERFORM admin.require(EXISTS (SELECT 1 FROM admin.mfa_factors f WHERE f.user_id = p_user AND f.status = 'ACTIVE'),
        'AD401', 'sign-in refused');
    UPDATE admin.credentials c SET failed_attempts = 0, locked_until = NULL WHERE c.user_id = p_user;
    INSERT INTO admin.sessions(user_id, token_sha256, stage, device_label, idle_expires_at, absolute_expires_at)
    VALUES (p_user, p_token_sha256, 'PASSWORD',
        CASE WHEN p_device ~ '^[A-Za-z0-9][A-Za-z0-9 .()/+-]{0,63}$' THEN p_device END,
        clock_timestamp() + make_interval(secs => admin.policy('pending_seconds')),
        clock_timestamp() + make_interval(secs => admin.policy('pending_seconds')))
    RETURNING id INTO v_session;
    PERFORM admin.event(p_user, v_session, 'PASSWORD_VERIFIED', false, '{}');
    RETURN v_session;
END;
$$;

-- The live session for a token digest, or AD401.
CREATE FUNCTION admin.live_session(p_token_sha256 bytea) RETURNS admin.sessions
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v admin.sessions%ROWTYPE;
BEGIN
    SELECT * INTO v FROM admin.sessions s WHERE s.token_sha256 = p_token_sha256 FOR UPDATE;
    IF NOT FOUND OR v.revoked_at IS NOT NULL OR v.idle_expires_at <= clock_timestamp()
       OR v.absolute_expires_at <= clock_timestamp()
       OR NOT EXISTS (SELECT 1 FROM admin.administrators a JOIN identity.users u ON u.id = a.user_id
                      WHERE a.user_id = v.user_id AND a.status IN ('INVITED','ACTIVE')
                        AND u.status NOT IN ('SUSPENDED','CLOSED')) THEN
        RAISE EXCEPTION 'administrative session is not valid' USING ERRCODE = 'AD401';
    END IF;
    RETURN v;
END;
$$;

-- The active factor's material for a session waiting for MFA (PASSWORD) or
-- an ACTIVE session confirming a sensitive action.
CREATE FUNCTION admin.mfa_material(p_token_sha256 bytea)
RETURNS TABLE(factor_id uuid, secret_ciphertext bytea, key_reference text, last_step bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v admin.sessions%ROWTYPE;
BEGIN
    PERFORM admin.require_gateway();
    v := admin.live_session(p_token_sha256);
    PERFORM admin.require(v.stage IN ('PASSWORD','ACTIVE'), 'AD409', 'no factor to verify for this session');
    RETURN QUERY SELECT f.id, f.secret_ciphertext, f.key_reference, f.last_step FROM admin.mfa_factors f
    WHERE f.user_id = v.user_id AND f.status = 'ACTIVE';
END;
$$;

-- A wrong code. Five in one session end it and lock the account.
CREATE FUNCTION admin.record_mfa_failure(p_token_sha256 bytea) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v admin.sessions%ROWTYPE;
BEGIN
    PERFORM admin.require_gateway();
    v := admin.live_session(p_token_sha256);
    UPDATE admin.sessions s SET mfa_failures = s.mfa_failures + 1 WHERE s.id = v.id RETURNING * INTO v;
    PERFORM admin.event(v.user_id, v.id, 'MFA_REFUSED', v.mfa_failures >= admin.policy('lock_threshold'),
        jsonb_build_object('failures', v.mfa_failures));
    IF v.mfa_failures >= admin.policy('lock_threshold') THEN
        UPDATE admin.sessions s SET revoked_at = clock_timestamp(), revoke_reason = 'MFA_FAILURES' WHERE s.id = v.id;
        UPDATE admin.credentials c SET locked_until = clock_timestamp() + make_interval(secs => admin.policy('lock_seconds'))
        WHERE c.user_id = v.user_id;
        PERFORM admin.event(v.user_id, v.id, 'ACCOUNT_LOCKED', true, jsonb_build_object('cause', 'MFA'));
        RETURN false;
    END IF;
    RETURN true;
END;
$$;

-- Completes MFA with a verified TOTP step, which must be later than every
-- step accepted before (replay is refused), and rotates the session token.
-- Used for sign-in (PASSWORD → ACTIVE) and step-up (ACTIVE → ACTIVE).
CREATE FUNCTION admin.complete_mfa(p_token_sha256 bytea, p_new_token_sha256 bytea, p_factor uuid, p_step bigint)
RETURNS TABLE(session_id uuid, idle_expires_at timestamptz, absolute_expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v admin.sessions%ROWTYPE;
    v_used integer;
    v_was text;
BEGIN
    PERFORM admin.require_gateway();
    PERFORM admin.require(length(p_new_token_sha256) = 32 AND p_new_token_sha256 <> p_token_sha256, 'AD422', 'invalid token');
    v := admin.live_session(p_token_sha256);
    PERFORM admin.require(v.stage IN ('PASSWORD','ACTIVE'), 'AD409', 'no factor to verify for this session');
    UPDATE admin.mfa_factors f SET last_step = p_step
    WHERE f.id = p_factor AND f.user_id = v.user_id AND f.status = 'ACTIVE' AND f.last_step < p_step;
    GET DIAGNOSTICS v_used = ROW_COUNT;
    IF v_used = 0 THEN
        PERFORM admin.event(v.user_id, v.id, 'MFA_REPLAY_REFUSED', true, '{}');
        RAISE EXCEPTION 'this code was already used' USING ERRCODE = 'AD409';
    END IF;
    v_was := v.stage;
    UPDATE admin.sessions s SET token_sha256 = p_new_token_sha256, stage = 'ACTIVE', mfa_verified_at = clock_timestamp(),
        mfa_failures = 0, rotated_at = clock_timestamp(), last_seen_at = clock_timestamp(),
        absolute_expires_at = CASE WHEN v_was = 'PASSWORD'
            THEN clock_timestamp() + make_interval(secs => admin.policy('absolute_seconds')) ELSE s.absolute_expires_at END,
        idle_expires_at = least(clock_timestamp() + make_interval(secs => admin.policy('idle_seconds')),
            CASE WHEN v_was = 'PASSWORD'
                 THEN clock_timestamp() + make_interval(secs => admin.policy('absolute_seconds'))
                 ELSE s.absolute_expires_at END)
    WHERE s.id = v.id RETURNING * INTO v;
    PERFORM admin.event(v.user_id, v.id, CASE WHEN v_was = 'PASSWORD' THEN 'SIGNED_IN' ELSE 'STEP_UP_CONFIRMED' END,
        false, '{}');
    RETURN QUERY SELECT v.id, v.idle_expires_at, v.absolute_expires_at;
END;
$$;

-- Completes sign-in with a single-use recovery code instead of a TOTP code.
CREATE FUNCTION admin.redeem_recovery_code(p_token_sha256 bytea, p_new_token_sha256 bytea, p_code_sha256 bytea)
RETURNS TABLE(session_id uuid, remaining integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v admin.sessions%ROWTYPE;
    v_code uuid;
    v_left integer;
BEGIN
    PERFORM admin.require_gateway();
    PERFORM admin.require(length(p_new_token_sha256) = 32 AND p_new_token_sha256 <> p_token_sha256, 'AD422', 'invalid token');
    v := admin.live_session(p_token_sha256);
    PERFORM admin.require(v.stage = 'PASSWORD', 'AD409', 'recovery codes complete a sign-in only');
    UPDATE admin.recovery_codes r SET consumed_at = clock_timestamp()
    WHERE r.code_sha256 = p_code_sha256 AND r.user_id = v.user_id AND r.consumed_at IS NULL
      AND EXISTS (SELECT 1 FROM admin.mfa_factors f WHERE f.id = r.factor_id AND f.status = 'ACTIVE')
    RETURNING r.id INTO v_code;
    IF v_code IS NULL THEN
        RETURN;  -- the caller records the failure
    END IF;
    SELECT count(*) INTO v_left FROM admin.recovery_codes r JOIN admin.mfa_factors f ON f.id = r.factor_id
    WHERE r.user_id = v.user_id AND r.consumed_at IS NULL AND f.status = 'ACTIVE';
    UPDATE admin.sessions s SET token_sha256 = p_new_token_sha256, stage = 'ACTIVE', mfa_verified_at = clock_timestamp(),
        mfa_failures = 0, rotated_at = clock_timestamp(), last_seen_at = clock_timestamp(),
        absolute_expires_at = clock_timestamp() + make_interval(secs => admin.policy('absolute_seconds')),
        idle_expires_at = clock_timestamp() + make_interval(secs => admin.policy('idle_seconds'))
    WHERE s.id = v.id;
    PERFORM admin.event(v.user_id, v.id, 'RECOVERY_CODE_USED', true, jsonb_build_object('remaining', v_left));
    RETURN QUERY SELECT v.id, v_left;
END;
$$;

-- Accepts a one-time invitation: sets the password and opens an ENROLLING
-- session in which only MFA enrollment is possible. A RESET invitation has
-- already revoked the previous password, factors and sessions.
CREATE FUNCTION admin.accept_invitation(p_invitation_sha256 bytea, p_password_hash text, p_token_sha256 bytea,
    p_device text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v admin.invitations%ROWTYPE;
    v_session uuid;
BEGIN
    PERFORM admin.require_gateway();
    PERFORM admin.require(p_password_hash LIKE '$argon2id$%' AND length(p_token_sha256) = 32, 'AD422', 'invalid input');
    SELECT * INTO v FROM admin.invitations i WHERE i.token_sha256 = p_invitation_sha256 FOR UPDATE;
    IF NOT FOUND OR v.consumed_at IS NOT NULL OR v.revoked_at IS NOT NULL OR v.expires_at <= clock_timestamp()
       OR NOT EXISTS (SELECT 1 FROM admin.administrators a JOIN identity.users u ON u.id = a.user_id
                      WHERE a.user_id = v.user_id AND a.status = 'INVITED' AND u.status NOT IN ('SUSPENDED','CLOSED')) THEN
        RAISE EXCEPTION 'this invitation is not valid' USING ERRCODE = 'AD401';
    END IF;
    UPDATE admin.invitations i SET consumed_at = clock_timestamp() WHERE i.id = v.id;
    INSERT INTO admin.credentials(user_id, password_hash) VALUES (v.user_id, p_password_hash)
    ON CONFLICT (user_id) DO UPDATE SET password_hash = EXCLUDED.password_hash, changed_at = clock_timestamp(),
        failed_attempts = 0, locked_until = NULL;
    INSERT INTO admin.sessions(user_id, token_sha256, stage, device_label, idle_expires_at, absolute_expires_at)
    VALUES (v.user_id, p_token_sha256, 'ENROLLING',
        CASE WHEN p_device ~ '^[A-Za-z0-9][A-Za-z0-9 .()/+-]{0,63}$' THEN p_device END,
        clock_timestamp() + make_interval(secs => admin.policy('enrolling_seconds')),
        clock_timestamp() + make_interval(secs => admin.policy('enrolling_seconds')))
    RETURNING id INTO v_session;
    PERFORM admin.event(v.user_id, v_session, 'INVITATION_ACCEPTED', false, jsonb_build_object('purpose', v.purpose));
    RETURN v_session;
END;
$$;

-- Begins enrollment of a new factor: from the invitation's ENROLLING
-- session, or (to replace a factor) from an ACTIVE session with recent MFA.
CREATE FUNCTION admin.begin_enrollment(p_token_sha256 bytea, p_secret_ciphertext bytea, p_key_reference text)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v admin.sessions%ROWTYPE;
    v_email text;
BEGIN
    PERFORM admin.require_gateway();
    v := admin.live_session(p_token_sha256);
    PERFORM admin.require(v.stage = 'ENROLLING' OR (v.stage = 'ACTIVE'
        AND v.mfa_verified_at > clock_timestamp() - make_interval(secs => admin.policy('step_up_seconds'))),
        'AD428', 'confirm with your current authenticator first');
    UPDATE admin.mfa_factors f SET status = 'REVOKED', revoked_at = clock_timestamp()
    WHERE f.user_id = v.user_id AND f.status = 'PENDING';
    INSERT INTO admin.mfa_factors(user_id, enrolling_session_id, secret_ciphertext, key_reference)
    VALUES (v.user_id, v.id, p_secret_ciphertext, p_key_reference);
    PERFORM admin.event(v.user_id, v.id, 'MFA_ENROLLMENT_STARTED', false, '{}');
    SELECT u.email INTO v_email FROM identity.users u WHERE u.id = v.user_id;
    RETURN v_email;
END;
$$;

CREATE FUNCTION admin.pending_factor(p_token_sha256 bytea)
RETURNS TABLE(factor_id uuid, secret_ciphertext bytea, key_reference text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v admin.sessions%ROWTYPE;
BEGIN
    PERFORM admin.require_gateway();
    v := admin.live_session(p_token_sha256);
    RETURN QUERY SELECT f.id, f.secret_ciphertext, f.key_reference FROM admin.mfa_factors f
    WHERE f.user_id = v.user_id AND f.status = 'PENDING' AND f.enrolling_session_id = v.id;
END;
$$;

-- Confirms enrollment with a verified code for the pending factor: the
-- factor becomes the only active one with fresh recovery codes, an INVITED
-- administrator becomes ACTIVE, every other session ends, and this session
-- rotates to ACTIVE.
CREATE FUNCTION admin.confirm_enrollment(p_token_sha256 bytea, p_new_token_sha256 bytea, p_factor uuid,
    p_step bigint, p_recovery_sha256 bytea[]) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v admin.sessions%ROWTYPE;
    v_first boolean;
BEGIN
    PERFORM admin.require_gateway();
    PERFORM admin.require(length(p_new_token_sha256) = 32 AND p_new_token_sha256 <> p_token_sha256, 'AD422', 'invalid token');
    PERFORM admin.require(cardinality(p_recovery_sha256) = 10 AND NOT EXISTS (
        SELECT 1 FROM unnest(p_recovery_sha256) c WHERE c IS NULL OR length(c) <> 32), 'AD422', 'invalid recovery codes');
    v := admin.live_session(p_token_sha256);
    PERFORM admin.require(EXISTS (SELECT 1 FROM admin.mfa_factors f WHERE f.id = p_factor AND f.user_id = v.user_id
        AND f.status = 'PENDING' AND f.enrolling_session_id = v.id), 'AD409', 'no enrollment to confirm');
    UPDATE admin.mfa_factors f SET status = 'REVOKED', revoked_at = clock_timestamp()
    WHERE f.user_id = v.user_id AND f.status = 'ACTIVE';
    UPDATE admin.mfa_factors f SET status = 'ACTIVE', activated_at = clock_timestamp(), last_step = p_step,
        enrolling_session_id = NULL
    WHERE f.id = p_factor;
    INSERT INTO admin.recovery_codes(factor_id, user_id, code_sha256)
    SELECT p_factor, v.user_id, c FROM unnest(p_recovery_sha256) AS c;
    SELECT a.status = 'INVITED' INTO v_first FROM admin.administrators a WHERE a.user_id = v.user_id FOR UPDATE;
    IF v_first THEN
        UPDATE admin.administrators a SET status = 'ACTIVE', activated_at = coalesce(a.activated_at, clock_timestamp()),
            status_changed_at = clock_timestamp()
        WHERE a.user_id = v.user_id;
    END IF;
    PERFORM admin.revoke_sessions(v.user_id, 'MFA_CHANGED', v.id);
    UPDATE admin.sessions s SET token_sha256 = p_new_token_sha256, stage = 'ACTIVE', mfa_verified_at = clock_timestamp(),
        rotated_at = clock_timestamp(), last_seen_at = clock_timestamp(),
        absolute_expires_at = CASE WHEN s.stage = 'ENROLLING'
            THEN clock_timestamp() + make_interval(secs => admin.policy('absolute_seconds')) ELSE s.absolute_expires_at END,
        idle_expires_at = least(clock_timestamp() + make_interval(secs => admin.policy('idle_seconds')),
            CASE WHEN s.stage = 'ENROLLING'
                 THEN clock_timestamp() + make_interval(secs => admin.policy('absolute_seconds'))
                 ELSE s.absolute_expires_at END)
    WHERE s.id = v.id;
    PERFORM admin.event(v.user_id, v.id, CASE WHEN v_first THEN 'ACCOUNT_ACTIVATED' ELSE 'MFA_REPLACED' END, true, '{}');
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
    VALUES ('ADMIN', v.user_id, 'ADMIN_MFA_ENROLLED', 'admin.administrator', v.user_id, NULL,
        jsonb_build_object('first_enrollment', v_first, 'database_login', session_user::text));
    RETURN v.id;
END;
$$;

-- Establishes the operator of the current transaction from an ACTIVE
-- session (refreshing its idle deadline). With p_step_up, refuses unless
-- MFA was completed within the step-up window.
CREATE FUNCTION admin.bind(p_token_sha256 bytea, p_step_up boolean)
RETURNS TABLE(operator_id uuid, session_id uuid, step_up boolean, idle_expires_at timestamptz,
    absolute_expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v admin.sessions%ROWTYPE;
    v_recent boolean;
BEGIN
    PERFORM admin.require_gateway();
    v := admin.live_session(p_token_sha256);
    IF v.stage <> 'ACTIVE' THEN
        RAISE EXCEPTION 'administrative session is not valid' USING ERRCODE = 'AD401';
    END IF;
    PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = v.user_id AND a.status = 'ACTIVE'),
        'AD401', 'administrative session is not valid');
    v_recent := v.mfa_verified_at > clock_timestamp() - make_interval(secs => admin.policy('step_up_seconds'));
    IF p_step_up AND NOT v_recent THEN
        RAISE EXCEPTION 'confirm with your authenticator before this action' USING ERRCODE = 'AD428';
    END IF;
    UPDATE admin.sessions s SET last_seen_at = clock_timestamp(),
        idle_expires_at = least(clock_timestamp() + make_interval(secs => admin.policy('idle_seconds')), s.absolute_expires_at)
    WHERE s.id = v.id RETURNING * INTO v;
    PERFORM pg_catalog.pg_current_xact_id();
    DELETE FROM admin.operator_contexts c WHERE c.backend_pid = pg_catalog.pg_backend_pid();
    INSERT INTO admin.operator_contexts(backend_pid, xact, user_id, session_id, step_up)
    VALUES (pg_catalog.pg_backend_pid(), pg_catalog.pg_current_xact_id(), v.user_id, v.id, v_recent);
    RETURN QUERY SELECT v.user_id, v.id, v_recent, v.idle_expires_at, v.absolute_expires_at;
END;
$$;

-- The caller's own account, roles and effective permissions.
CREATE FUNCTION admin.me() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid;
    v_session uuid;
    v_step boolean;
BEGIN
    SELECT c.user_id, c.session_id, c.step_up INTO v_actor, v_session, v_step FROM admin.operator_contexts c
    WHERE c.backend_pid = pg_catalog.pg_backend_pid() AND c.xact = pg_catalog.pg_current_xact_id_if_assigned();
    PERFORM admin.require(v_actor IS NOT NULL, 'LE016', 'no administrative session');
    RETURN (SELECT jsonb_build_object(
        'id', a.user_id, 'display_name', a.display_name, 'email', u.email, 'status', a.status,
        'session_id', v_session, 'step_up', v_step,
        'session_expires_at', (SELECT s.idle_expires_at FROM admin.sessions s WHERE s.id = v_session),
        'session_absolute_expires_at', (SELECT s.absolute_expires_at FROM admin.sessions s WHERE s.id = v_session),
        'roles', coalesce((SELECT jsonb_agg(r.role_code ORDER BY r.role_code) FROM audit.admin_assignments s
            JOIN audit.admin_roles r ON r.id = s.role_id WHERE s.user_id = a.user_id AND s.revoked_at IS NULL), '[]'),
        'permissions', coalesce((SELECT jsonb_agg(DISTINCT p.permission_code) FROM audit.admin_assignments s
            JOIN audit.role_permissions rp ON rp.role_id = s.role_id JOIN audit.admin_permissions p ON p.id = rp.permission_id
            WHERE s.user_id = a.user_id AND s.revoked_at IS NULL), '[]'),
        'recovery_codes_remaining', (SELECT count(*) FROM admin.recovery_codes r JOIN admin.mfa_factors f ON f.id = r.factor_id
            WHERE r.user_id = a.user_id AND r.consumed_at IS NULL AND f.status = 'ACTIVE'))
    FROM admin.administrators a JOIN identity.users u ON u.id = a.user_id WHERE a.user_id = v_actor);
END;
$$;

-- Session state for the sign-in flow (any live stage), without binding.
CREATE FUNCTION admin.session_state(p_token_sha256 bytea) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v admin.sessions%ROWTYPE;
BEGIN
    PERFORM admin.require_gateway();
    v := admin.live_session(p_token_sha256);
    RETURN jsonb_build_object('stage', v.stage, 'expires_at', v.idle_expires_at,
        'display_name', (SELECT a.display_name FROM admin.administrators a WHERE a.user_id = v.user_id));
END;
$$;

CREATE FUNCTION admin.sign_out(p_token_sha256 bytea) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_user uuid;
    v_session uuid;
BEGIN
    PERFORM admin.require_gateway();
    UPDATE admin.sessions s SET revoked_at = clock_timestamp(), revoke_reason = 'SIGNED_OUT'
    WHERE s.token_sha256 = p_token_sha256 AND s.revoked_at IS NULL
    RETURNING s.user_id, s.id INTO v_user, v_session;
    IF v_user IS NOT NULL THEN
        PERFORM admin.event(v_user, v_session, 'SIGNED_OUT', false, '{}');
    END IF;
END;
$$;

-- Password change from an ACTIVE session with recent MFA. The verified
-- current hash must still be current; every other session ends.
CREATE FUNCTION admin.change_password(p_checked_hash text, p_new_hash text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid;
    v_session uuid;
    v_changed integer;
BEGIN
    SELECT c.user_id, c.session_id INTO v_actor, v_session FROM admin.operator_contexts c
    WHERE c.backend_pid = pg_catalog.pg_backend_pid() AND c.xact = pg_catalog.pg_current_xact_id_if_assigned() AND c.step_up;
    PERFORM admin.require(v_actor IS NOT NULL, 'AD428', 'confirm with your authenticator first');
    PERFORM admin.require(p_new_hash LIKE '$argon2id$%' AND octet_length(p_new_hash) <= 512, 'AD422', 'invalid hash');
    UPDATE admin.credentials c SET password_hash = p_new_hash, changed_at = clock_timestamp()
    WHERE c.user_id = v_actor AND c.password_hash = p_checked_hash;
    GET DIAGNOSTICS v_changed = ROW_COUNT;
    PERFORM admin.require(v_changed = 1, 'AD409', 'the password changed meanwhile');
    PERFORM admin.revoke_sessions(v_actor, 'PASSWORD_CHANGED', v_session);
    PERFORM admin.event(v_actor, v_session, 'PASSWORD_CHANGED', true, '{}');
    PERFORM admin.audit(v_actor, 'ADMIN_PASSWORD_CHANGED', 'admin.administrator', v_actor, NULL, '{}');
END;
$$;

CREATE FUNCTION admin.current_password_hash() RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid;
BEGIN
    SELECT c.user_id INTO v_actor FROM admin.operator_contexts c
    WHERE c.backend_pid = pg_catalog.pg_backend_pid() AND c.xact = pg_catalog.pg_current_xact_id_if_assigned();
    PERFORM admin.require(v_actor IS NOT NULL, 'LE016', 'no administrative session');
    RETURN (SELECT c.password_hash FROM admin.credentials c WHERE c.user_id = v_actor);
END;
$$;

-- The caller's own sessions and authentication history.
CREATE FUNCTION admin.my_security() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid;
    v_session uuid;
BEGIN
    SELECT c.user_id, c.session_id INTO v_actor, v_session FROM admin.operator_contexts c
    WHERE c.backend_pid = pg_catalog.pg_backend_pid() AND c.xact = pg_catalog.pg_current_xact_id_if_assigned();
    PERFORM admin.require(v_actor IS NOT NULL, 'LE016', 'no administrative session');
    RETURN jsonb_build_object(
        'sessions', coalesce((SELECT jsonb_agg(jsonb_build_object('id', s.id, 'device', s.device_label,
            'created_at', s.created_at, 'last_seen_at', s.last_seen_at, 'expires_at', s.idle_expires_at,
            'current', s.id = v_session) ORDER BY s.created_at DESC)
            FROM admin.sessions s WHERE s.user_id = v_actor AND s.revoked_at IS NULL AND s.stage = 'ACTIVE'
              AND s.idle_expires_at > clock_timestamp()), '[]'),
        'activity', coalesce((SELECT jsonb_agg(jsonb_build_object('event', e.event, 'alert', e.alert,
            'at', e.created_at, 'detail', e.detail) ORDER BY e.id DESC)
            FROM (SELECT * FROM admin.auth_events e WHERE e.user_id = v_actor ORDER BY e.id DESC LIMIT 50) e), '[]'));
END;
$$;

CREATE FUNCTION admin.end_my_session(p_session uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid;
    v_count integer;
BEGIN
    SELECT c.user_id INTO v_actor FROM admin.operator_contexts c
    WHERE c.backend_pid = pg_catalog.pg_backend_pid() AND c.xact = pg_catalog.pg_current_xact_id_if_assigned();
    PERFORM admin.require(v_actor IS NOT NULL, 'LE016', 'no administrative session');
    UPDATE admin.sessions s SET revoked_at = clock_timestamp(), revoke_reason = 'ENDED_BY_OWNER'
    WHERE s.id = p_session AND s.user_id = v_actor AND s.revoked_at IS NULL;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count > 0 THEN
        PERFORM admin.event(v_actor, p_session, 'SESSION_ENDED', false, '{}');
    END IF;
    RETURN v_count > 0;
END;
$$;

---------------------------------------------------------------------------
-- Administrator management (IMP-P16-002)
---------------------------------------------------------------------------
CREATE FUNCTION admin.administrators_list() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('ADMIN_DIRECTORY_VIEW');
BEGIN
    RETURN jsonb_build_object(
        'administrators', coalesce((SELECT jsonb_agg(jsonb_build_object(
            'id', a.user_id, 'display_name', a.display_name, 'email', u.email, 'status', a.status,
            'status_reason', a.status_reason, 'created_at', a.created_at, 'activated_at', a.activated_at,
            'mfa_enrolled', EXISTS (SELECT 1 FROM admin.mfa_factors f WHERE f.user_id = a.user_id AND f.status = 'ACTIVE'),
            'active_sessions', (SELECT count(*) FROM admin.sessions s WHERE s.user_id = a.user_id AND s.revoked_at IS NULL
                AND s.stage = 'ACTIVE' AND s.idle_expires_at > clock_timestamp()),
            'last_sign_in', (SELECT max(e.created_at) FROM admin.auth_events e WHERE e.user_id = a.user_id AND e.event = 'SIGNED_IN'),
            'roles', coalesce((SELECT jsonb_agg(r.role_code ORDER BY r.role_code) FROM audit.admin_assignments s
                JOIN audit.admin_roles r ON r.id = s.role_id WHERE s.user_id = a.user_id AND s.revoked_at IS NULL), '[]'),
            'is_self', a.user_id = v_actor) ORDER BY a.created_at)
            FROM admin.administrators a JOIN identity.users u ON u.id = a.user_id), '[]'),
        'roles', (SELECT jsonb_agg(jsonb_build_object('code', r.role_code, 'description', r.description,
            'permissions', coalesce((SELECT jsonb_agg(p.permission_code ORDER BY p.permission_code)
                FROM audit.role_permissions rp JOIN audit.admin_permissions p ON p.id = rp.permission_id
                WHERE rp.role_id = r.id), '[]')) ORDER BY r.role_code) FROM audit.admin_roles r),
        'permissions', (SELECT jsonb_agg(jsonb_build_object('code', p.permission_code, 'description', p.description)
            ORDER BY p.permission_code) FROM audit.admin_permissions p));
END;
$$;

CREATE FUNCTION admin.administrator_detail(p_user uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('ADMIN_DIRECTORY_VIEW');
BEGIN
    PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = p_user), 'AD404', 'unknown administrator');
    RETURN (SELECT jsonb_build_object(
        'id', a.user_id, 'display_name', a.display_name, 'email', u.email, 'status', a.status,
        'status_reason', a.status_reason, 'provisioning_reference', a.provisioning_reference,
        'provisioned_by', a.provisioned_by, 'created_at', a.created_at, 'activated_at', a.activated_at,
        'mfa_enrolled', EXISTS (SELECT 1 FROM admin.mfa_factors f WHERE f.user_id = a.user_id AND f.status = 'ACTIVE'),
        'recovery_codes_remaining', (SELECT count(*) FROM admin.recovery_codes r JOIN admin.mfa_factors f ON f.id = r.factor_id
            WHERE r.user_id = a.user_id AND r.consumed_at IS NULL AND f.status = 'ACTIVE'),
        'assignments', coalesce((SELECT jsonb_agg(jsonb_build_object('role', r.role_code, 'assigned_at', s.assigned_at,
            'assigned_by', s.assigned_by, 'revoked_at', s.revoked_at, 'revoked_by', s.revoked_by,
            'revoke_reason', s.revoke_reason) ORDER BY s.assigned_at DESC)
            FROM audit.admin_assignments s JOIN audit.admin_roles r ON r.id = s.role_id WHERE s.user_id = a.user_id), '[]'),
        'effective_permissions', coalesce((SELECT jsonb_agg(DISTINCT p.permission_code) FROM audit.admin_assignments s
            JOIN audit.role_permissions rp ON rp.role_id = s.role_id JOIN audit.admin_permissions p ON p.id = rp.permission_id
            WHERE s.user_id = a.user_id AND s.revoked_at IS NULL), '[]'),
        'sessions', coalesce((SELECT jsonb_agg(jsonb_build_object('id', s.id, 'device', s.device_label,
            'created_at', s.created_at, 'last_seen_at', s.last_seen_at) ORDER BY s.created_at DESC)
            FROM admin.sessions s WHERE s.user_id = a.user_id AND s.revoked_at IS NULL AND s.stage = 'ACTIVE'
              AND s.idle_expires_at > clock_timestamp()), '[]'),
        'activity', coalesce((SELECT jsonb_agg(jsonb_build_object('event', e.event, 'alert', e.alert, 'at', e.created_at,
            'detail', e.detail) ORDER BY e.id DESC)
            FROM (SELECT * FROM admin.auth_events e WHERE e.user_id = a.user_id ORDER BY e.id DESC LIMIT 50) e), '[]'))
    FROM admin.administrators a JOIN identity.users u ON u.id = a.user_id WHERE a.user_id = p_user);
END;
$$;

-- Suspends an administrator at once: sessions end and every permission
-- check fails (identity status SUSPENDED is excluded by holds_permission).
CREATE FUNCTION admin.suspend_administrator(p_user uuid, p_reason text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('ADMIN_STATUS_CONTROL');
    v_status text;
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    PERFORM admin.require(p_user <> v_actor, 'AD403', 'you cannot suspend your own account');
    SELECT a.status INTO v_status FROM admin.administrators a WHERE a.user_id = p_user FOR UPDATE;
    PERFORM admin.require(v_status IS NOT NULL, 'AD404', 'unknown administrator');
    PERFORM admin.require(v_status <> 'SUSPENDED', 'AD409', 'already suspended');
    UPDATE admin.administrators a SET status = 'SUSPENDED', status_reason = btrim(p_reason),
        status_changed_at = clock_timestamp() WHERE a.user_id = p_user;
    UPDATE identity.users u SET status = 'SUSPENDED', updated_at = clock_timestamp() WHERE u.id = p_user;
    PERFORM admin.revoke_sessions(p_user, 'SUSPENDED', NULL);
    UPDATE admin.invitations i SET revoked_at = clock_timestamp()
    WHERE i.user_id = p_user AND i.consumed_at IS NULL AND i.revoked_at IS NULL;
    PERFORM admin.event(p_user, NULL, 'ACCOUNT_SUSPENDED', true, jsonb_build_object('by', v_actor));
    PERFORM admin.audit(v_actor, 'ADMIN_SUSPENDED', 'admin.administrator', p_user, btrim(p_reason),
        jsonb_build_object('previous_status', v_status));
    RETURN 'SUSPENDED';
END;
$$;

CREATE FUNCTION admin.end_administrator_sessions(p_user uuid, p_reason text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('ADMIN_SESSION_CONTROL');
    v_count integer;
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = p_user), 'AD404', 'unknown administrator');
    v_count := admin.revoke_sessions(p_user, 'ENDED_BY_OPERATOR',
        CASE WHEN p_user = v_actor THEN (SELECT c.session_id FROM admin.operator_contexts c
            WHERE c.backend_pid = pg_catalog.pg_backend_pid() AND c.xact = pg_catalog.pg_current_xact_id_if_assigned()) END);
    PERFORM admin.event(p_user, NULL, 'SESSIONS_ENDED', true, jsonb_build_object('by', v_actor, 'count', v_count));
    PERFORM admin.audit(v_actor, 'ADMIN_SESSIONS_ENDED', 'admin.administrator', p_user, btrim(p_reason),
        jsonb_build_object('count', v_count));
    RETURN v_count;
END;
$$;

-- Removing a role takes effect at once and ends the holder's sessions
-- (so cached navigation never outlives the permission).
CREATE FUNCTION admin.remove_role(p_user uuid, p_role text, p_reason text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('ADMIN_ROLE_MANAGE');
    v_assignment uuid;
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    SELECT s.id INTO v_assignment FROM audit.admin_assignments s JOIN audit.admin_roles r ON r.id = s.role_id
    WHERE s.user_id = p_user AND r.role_code = p_role AND s.revoked_at IS NULL FOR UPDATE OF s;
    PERFORM admin.require(v_assignment IS NOT NULL, 'AD404', 'the administrator does not hold this role');
    UPDATE audit.admin_assignments s SET revoked_at = clock_timestamp(), revoked_by = v_actor, revoke_reason = btrim(p_reason)
    WHERE s.id = v_assignment;
    PERFORM admin.revoke_sessions(p_user, 'PERMISSIONS_CHANGED',
        CASE WHEN p_user = v_actor THEN (SELECT c.session_id FROM admin.operator_contexts c
            WHERE c.backend_pid = pg_catalog.pg_backend_pid() AND c.xact = pg_catalog.pg_current_xact_id_if_assigned()) END);
    PERFORM admin.event(p_user, NULL, 'ROLE_REMOVED', true, jsonb_build_object('role', p_role, 'by', v_actor));
    PERFORM admin.audit(v_actor, 'ADMIN_ROLE_REMOVED', 'admin.administrator', p_user, btrim(p_reason),
        jsonb_build_object('role', p_role));
    RETURN 'REMOVED';
END;
$$;

---------------------------------------------------------------------------
-- Dual-control requests (DEC-046)
---------------------------------------------------------------------------
CREATE FUNCTION admin.approval_permission(p_action text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE p_action
        WHEN 'ADMIN_PROVISION' THEN 'ADMIN_PROVISION'
        WHEN 'ADMIN_RESET' THEN 'ADMIN_PROVISION'
        WHEN 'ROLE_GRANT' THEN 'ADMIN_ROLE_MANAGE'
        WHEN 'ADMIN_REACTIVATE' THEN 'ADMIN_STATUS_CONTROL'
        WHEN 'CUSTOMER_RESTORE' THEN 'CUSTOMER_RESTRICTION_APPROVE'
        WHEN 'EMERGENCY_RESTORE' THEN 'EMERGENCY_RESTORE'
    END;
$$;

CREATE FUNCTION admin.request_permission(p_action text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE p_action WHEN 'CUSTOMER_RESTORE' THEN 'CUSTOMER_RESTRICT' ELSE admin.approval_permission(p_action) END;
$$;

-- Records a request; the terms are fixed by their digest. The requester may
-- never be the subject of an administrator-targeted request.
CREATE FUNCTION admin.request_approval(p_action text, p_target uuid, p_payload jsonb, p_reason text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid;
    v_payload jsonb := coalesce(p_payload, '{}'::jsonb);
    v_id uuid;
BEGIN
    PERFORM admin.require(admin.request_permission(p_action) IS NOT NULL, 'AD422', 'unknown action');
    v_actor := admin.sensitive_actor(admin.request_permission(p_action));
    PERFORM admin.require(admin.text_ok(p_reason, 10, 1000), 'AD422', 'a reason of 10–1000 characters is required');
    PERFORM admin.require(jsonb_typeof(v_payload) = 'object', 'AD422', 'invalid terms');
    PERFORM admin.require(p_target IS DISTINCT FROM v_actor, 'AD403', 'you cannot request this for your own account');
    CASE p_action
    WHEN 'ADMIN_PROVISION' THEN
        PERFORM admin.require(p_target IS NULL
            AND lower(btrim(v_payload->>'email')) ~ '^[^@[:space:]]{1,64}@[^@[:space:]]{1,190}\.[a-z]{2,}$'
            AND admin.text_ok(v_payload->>'display_name', 2, 80)
            AND jsonb_typeof(v_payload->'roles') = 'array' AND jsonb_array_length(v_payload->'roles') BETWEEN 1 AND 7
            AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_payload->'roles') r
                            WHERE NOT EXISTS (SELECT 1 FROM audit.admin_roles a WHERE a.role_code = r)),
            'AD422', 'an address, a display name and known roles are required');
        PERFORM admin.require(NOT EXISTS (SELECT 1 FROM identity.users u WHERE u.email = lower(btrim(v_payload->>'email'))),
            'AD409', 'this address already belongs to an account');
        v_payload := jsonb_build_object('email', lower(btrim(v_payload->>'email')),
            'display_name', btrim(v_payload->>'display_name'), 'roles', v_payload->'roles');
    WHEN 'ROLE_GRANT' THEN
        PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = p_target AND a.status <> 'SUSPENDED'),
            'AD404', 'unknown or suspended administrator');
        PERFORM admin.require(EXISTS (SELECT 1 FROM audit.admin_roles r WHERE r.role_code = v_payload->>'role'), 'AD422', 'unknown role');
        PERFORM admin.require(NOT EXISTS (SELECT 1 FROM audit.admin_assignments s JOIN audit.admin_roles r ON r.id = s.role_id
            WHERE s.user_id = p_target AND r.role_code = v_payload->>'role' AND s.revoked_at IS NULL), 'AD409', 'already held');
        v_payload := jsonb_build_object('role', v_payload->>'role');
    WHEN 'ADMIN_REACTIVATE' THEN
        PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = p_target AND a.status = 'SUSPENDED'),
            'AD409', 'only a suspended administrator can be reactivated');
        v_payload := '{}'::jsonb;
    WHEN 'ADMIN_RESET' THEN
        PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = p_target AND a.status <> 'SUSPENDED'),
            'AD404', 'unknown or suspended administrator');
        v_payload := '{}'::jsonb;
    WHEN 'CUSTOMER_RESTORE' THEN
        PERFORM admin.require(EXISTS (SELECT 1 FROM compliance.account_restrictions r
            WHERE r.id = (v_payload->>'restriction_id')::uuid AND r.user_id = p_target AND r.active), 'AD404',
            'no such active restriction');
        v_payload := jsonb_build_object('restriction_id', v_payload->>'restriction_id');
    WHEN 'EMERGENCY_RESTORE' THEN
        PERFORM admin.require(p_target IS NOT NULL AND EXISTS (SELECT 1 FROM admin.financial_suspensions s
            WHERE s.id = p_target AND s.lifted_at IS NULL), 'AD404', 'no such active suspension');
        v_payload := '{}'::jsonb;
    END CASE;
    INSERT INTO admin.approval_requests(action, target_id, payload, payload_sha256, reason, requested_by, expires_at)
    VALUES (p_action, p_target, v_payload,
        sha256(convert_to(p_action || '|' || coalesce(p_target::text, '') || '|' || v_payload::text, 'UTF8')),
        btrim(p_reason), v_actor, clock_timestamp() + make_interval(secs => admin.policy('approval_seconds')))
    RETURNING id INTO v_id;
    PERFORM admin.audit(v_actor, 'APPROVAL_REQUESTED', 'admin.approval_request', v_id, btrim(p_reason),
        jsonb_build_object('action', p_action, 'target_id', p_target, 'terms', v_payload));
    RETURN v_id;
EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'an identical request is already waiting for approval' USING ERRCODE = 'AD409';
END;
$$;

CREATE FUNCTION admin.cancel_approval(p_request uuid, p_reason text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v admin.approval_requests%ROWTYPE;
    v_actor uuid;
BEGIN
    SELECT * INTO v FROM admin.approval_requests r WHERE r.id = p_request FOR UPDATE;
    PERFORM admin.require(FOUND, 'AD404', 'unknown request');
    v_actor := admin.actor(admin.request_permission(v.action));
    PERFORM admin.require(v.requested_by = v_actor, 'AD403', 'only the requester can cancel a request');
    PERFORM admin.require(v.status = 'PENDING', 'AD409', 'the request is no longer pending');
    PERFORM admin.require(admin.text_ok(p_reason, 3, 1000), 'AD422', 'a reason is required');
    UPDATE admin.approval_requests r SET status = 'CANCELLED', decided_by = v_actor, decided_at = clock_timestamp(),
        decision_reason = btrim(p_reason) WHERE r.id = p_request;
    PERFORM admin.audit(v_actor, 'APPROVAL_CANCELLED', 'admin.approval_request', p_request, btrim(p_reason),
        jsonb_build_object('action', v.action));
    RETURN 'CANCELLED';
END;
$$;

-- Decides a request. Approval executes it in the same transaction under the
-- request row's lock, so it runs exactly once. p_secret_sha256 is the digest
-- of a fresh invitation token for ADMIN_PROVISION and ADMIN_RESET.
CREATE FUNCTION admin.decide_approval(p_request uuid, p_approve boolean, p_reason text, p_secret_sha256 bytea)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v admin.approval_requests%ROWTYPE;
    v_actor uuid;
    v_user uuid;
    v_result jsonb := '{}'::jsonb;
    v_restriction compliance.account_restrictions%ROWTYPE;
BEGIN
    SELECT * INTO v FROM admin.approval_requests r WHERE r.id = p_request FOR UPDATE;
    PERFORM admin.require(FOUND, 'AD404', 'unknown request');
    v_actor := admin.sensitive_actor(admin.approval_permission(v.action));
    PERFORM admin.require(v.status = 'PENDING', 'AD409', 'the request is no longer pending');
    PERFORM admin.require(admin.text_ok(p_reason, 3, 1000), 'AD422', 'a reason is required');
    IF v.expires_at <= clock_timestamp() THEN
        UPDATE admin.approval_requests r SET status = 'EXPIRED', decided_at = clock_timestamp() WHERE r.id = p_request;
        PERFORM admin.audit(v_actor, 'APPROVAL_EXPIRED', 'admin.approval_request', p_request, NULL,
            jsonb_build_object('action', v.action));
        RETURN jsonb_build_object('status', 'EXPIRED');
    END IF;
    PERFORM admin.require(v.requested_by <> v_actor, 'AD403', 'a request is decided by someone other than its requester');
    PERFORM admin.require(v.target_id IS DISTINCT FROM v_actor, 'AD403', 'you cannot decide a request about your own account');
    PERFORM admin.require(v.payload_sha256 = sha256(convert_to(v.action || '|' || coalesce(v.target_id::text, '') || '|'
        || v.payload::text, 'UTF8')), 'AD409', 'the request terms do not match their digest');
    IF NOT p_approve THEN
        UPDATE admin.approval_requests r SET status = 'REJECTED', decided_by = v_actor, decided_at = clock_timestamp(),
            decision_reason = btrim(p_reason) WHERE r.id = p_request;
        PERFORM admin.audit(v_actor, 'APPROVAL_REJECTED', 'admin.approval_request', p_request, btrim(p_reason),
            jsonb_build_object('action', v.action, 'requested_by', v.requested_by));
        RETURN jsonb_build_object('status', 'REJECTED');
    END IF;

    CASE v.action
    WHEN 'ADMIN_PROVISION' THEN
        PERFORM admin.require(length(p_secret_sha256) = 32, 'AD422', 'an invitation digest is required');
        PERFORM admin.require(NOT EXISTS (SELECT 1 FROM identity.users u WHERE u.email = v.payload->>'email'), 'AD409',
            'this address already belongs to an account');
        INSERT INTO identity.users(email, status) VALUES (v.payload->>'email', 'REGISTERED') RETURNING id INTO v_user;
        INSERT INTO admin.administrators(user_id, display_name, provisioned_by, provisioning_reference)
        VALUES (v_user, v.payload->>'display_name', v.requested_by, 'approval:' || v.id::text);
        INSERT INTO audit.admin_assignments(user_id, role_id, assigned_by, approval_request_id)
        SELECT v_user, r.id, v_actor, v.id FROM audit.admin_roles r
        WHERE r.role_code IN (SELECT jsonb_array_elements_text(v.payload->'roles'));
        INSERT INTO admin.invitations(user_id, purpose, token_sha256, issued_by, expires_at)
        VALUES (v_user, 'ONBOARDING', p_secret_sha256, v_actor,
            clock_timestamp() + make_interval(secs => admin.policy('invitation_seconds')));
        PERFORM admin.event(v_user, NULL, 'ACCOUNT_PROVISIONED', true, jsonb_build_object('approved_by', v_actor));
        v_result := jsonb_build_object('administrator_id', v_user, 'invitation', true);
    WHEN 'ADMIN_RESET' THEN
        PERFORM admin.require(length(p_secret_sha256) = 32, 'AD422', 'an invitation digest is required');
        PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = v.target_id
            AND a.status <> 'SUSPENDED'), 'AD409', 'the administrator is suspended');
        UPDATE admin.mfa_factors f SET status = 'REVOKED', revoked_at = clock_timestamp()
        WHERE f.user_id = v.target_id AND f.status IN ('ACTIVE','PENDING');
        DELETE FROM admin.credentials c WHERE c.user_id = v.target_id;
        PERFORM admin.revoke_sessions(v.target_id, 'ACCOUNT_RESET', NULL);
        UPDATE admin.invitations i SET revoked_at = clock_timestamp()
        WHERE i.user_id = v.target_id AND i.consumed_at IS NULL AND i.revoked_at IS NULL;
        UPDATE admin.administrators a SET status = 'INVITED', status_changed_at = clock_timestamp(),
            status_reason = 'Reset approved: ' || left(v.reason, 400)
        WHERE a.user_id = v.target_id;
        INSERT INTO admin.invitations(user_id, purpose, token_sha256, issued_by, expires_at)
        VALUES (v.target_id, 'RESET', p_secret_sha256, v_actor,
            clock_timestamp() + make_interval(secs => admin.policy('invitation_seconds')));
        PERFORM admin.event(v.target_id, NULL, 'ACCOUNT_RESET', true, jsonb_build_object('approved_by', v_actor));
        v_result := jsonb_build_object('administrator_id', v.target_id, 'invitation', true);
    WHEN 'ROLE_GRANT' THEN
        PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = v.target_id
            AND a.status <> 'SUSPENDED'), 'AD409', 'the administrator is suspended');
        INSERT INTO audit.admin_assignments(user_id, role_id, assigned_by, approval_request_id)
        SELECT v.target_id, r.id, v_actor, v.id FROM audit.admin_roles r WHERE r.role_code = v.payload->>'role'
        ON CONFLICT DO NOTHING;
        PERFORM admin.event(v.target_id, NULL, 'ROLE_GRANTED', true,
            jsonb_build_object('role', v.payload->>'role', 'requested_by', v.requested_by, 'approved_by', v_actor));
        v_result := jsonb_build_object('role', v.payload->>'role');
    WHEN 'ADMIN_REACTIVATE' THEN
        PERFORM admin.require(EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = v.target_id
            AND a.status = 'SUSPENDED'), 'AD409', 'the administrator is not suspended');
        UPDATE admin.administrators a SET
            status = CASE WHEN EXISTS (SELECT 1 FROM admin.mfa_factors f WHERE f.user_id = a.user_id AND f.status = 'ACTIVE')
                          AND EXISTS (SELECT 1 FROM admin.credentials c WHERE c.user_id = a.user_id)
                          AND a.activated_at IS NOT NULL THEN 'ACTIVE' ELSE 'INVITED' END,
            status_reason = NULL, status_changed_at = clock_timestamp()
        WHERE a.user_id = v.target_id;
        UPDATE identity.users u SET status = 'REGISTERED', updated_at = clock_timestamp() WHERE u.id = v.target_id;
        PERFORM admin.event(v.target_id, NULL, 'ACCOUNT_REACTIVATED', true, jsonb_build_object('approved_by', v_actor));
        v_result := jsonb_build_object('administrator_id', v.target_id);
    WHEN 'CUSTOMER_RESTORE' THEN
        SELECT * INTO v_restriction FROM compliance.account_restrictions r
        WHERE r.id = (v.payload->>'restriction_id')::uuid AND r.user_id = v.target_id FOR UPDATE;
        PERFORM admin.require(FOUND AND v_restriction.active, 'AD409', 'the restriction is no longer active');
        UPDATE compliance.account_restrictions r SET active = false, lifted_at = clock_timestamp(), lifted_by = v_actor,
            lift_approval_id = v.id
        WHERE r.id = v_restriction.id;
        v_result := jsonb_build_object('customer_id', v.target_id, 'restriction_id', v_restriction.id,
            'remaining_restrictions', (SELECT count(*) FROM compliance.account_restrictions r
                WHERE r.user_id = v.target_id AND r.active));
    WHEN 'EMERGENCY_RESTORE' THEN
        PERFORM pg_advisory_xact_lock(admin.suspension_lock_key());
        UPDATE admin.financial_suspensions s SET lifted_at = clock_timestamp(), lifted_by = v_actor, lift_approval_id = v.id
        WHERE s.id = v.target_id AND s.lifted_at IS NULL;
        PERFORM admin.require(FOUND, 'AD409', 'the suspension is no longer active');
        v_result := jsonb_build_object('suspension_id', v.target_id);
    END CASE;
    UPDATE admin.approval_requests r SET status = 'EXECUTED', decided_by = v_actor, decided_at = clock_timestamp(),
        decision_reason = btrim(p_reason), result = v_result WHERE r.id = p_request;
    PERFORM admin.audit(v_actor, 'APPROVAL_EXECUTED', 'admin.approval_request', p_request, btrim(p_reason),
        jsonb_build_object('action', v.action, 'requested_by', v.requested_by, 'target_id', v.target_id,
            'result', v_result));
    RETURN jsonb_build_object('status', 'EXECUTED', 'action', v.action) || v_result;
END;
$$;

---------------------------------------------------------------------------
-- Customer actions (IMP-P16-003)
---------------------------------------------------------------------------
-- Restricting never moves money: every spending path already refuses an
-- active restriction (ledger.require_spend_eligibility, wallets.customer_
-- eligible); incoming deposits follow the existing receiving rules for an
-- ineligible customer; in-flight operations, refunds and reconciliation
-- continue. ACCOUNT_SUSPENDED also ends the customer's sessions.
CREATE FUNCTION admin.restrict_customer(p_customer uuid, p_type text, p_reason_code text, p_note text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('CUSTOMER_RESTRICT');
    v_id uuid;
    v_sessions integer := 0;
BEGIN
    PERFORM admin.require(p_type IN ('FINANCIAL_HOLD','COMPLIANCE_REVIEW','ACCOUNT_SUSPENDED'), 'AD422', 'unknown restriction');
    PERFORM admin.require(p_reason_code IN ('SUSPECTED_FRAUD','SANCTIONS_REVIEW','AML_REVIEW','ACCOUNT_TAKEOVER',
        'CUSTOMER_REQUEST','LEGAL_ORDER','CHARGEBACK_RISK','OTHER'), 'AD422', 'unknown reason');
    PERFORM admin.require(admin.text_ok(p_note, 10, 1000), 'AD422', 'a note of 10–1000 characters is required');
    PERFORM admin.require(EXISTS (SELECT 1 FROM identity.users u WHERE u.id = p_customer)
        AND NOT EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = p_customer), 'AD404', 'unknown customer');
    PERFORM admin.require(NOT EXISTS (SELECT 1 FROM compliance.account_restrictions r
        WHERE r.user_id = p_customer AND r.active AND r.restriction_type = p_type), 'AD409', 'already in place');
    INSERT INTO compliance.account_restrictions(user_id, restriction_type, reason_code, active, created_by, note)
    VALUES (p_customer, p_type, p_reason_code, true, v_actor, btrim(p_note)) RETURNING id INTO v_id;
    IF p_type = 'ACCOUNT_SUSPENDED' THEN
        UPDATE identity.sessions s SET revoked_at = clock_timestamp()
        WHERE s.user_id = p_customer AND s.revoked_at IS NULL;
        GET DIAGNOSTICS v_sessions = ROW_COUNT;
    END IF;
    PERFORM admin.audit(v_actor, 'CUSTOMER_RESTRICTED', 'identity.user', p_customer, btrim(p_note),
        jsonb_build_object('restriction_id', v_id, 'restriction_type', p_type, 'reason_code', p_reason_code,
            'sessions_ended', v_sessions));
    RETURN v_id;
END;
$$;

CREATE FUNCTION admin.end_customer_sessions(p_customer uuid, p_reason text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('CUSTOMER_SESSION_REVOKE');
    v_count integer;
BEGIN
    PERFORM admin.require(admin.text_ok(p_reason, 10, 500), 'AD422', 'a reason of 10–500 characters is required');
    PERFORM admin.require(EXISTS (SELECT 1 FROM identity.users u WHERE u.id = p_customer)
        AND NOT EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = p_customer), 'AD404', 'unknown customer');
    UPDATE identity.sessions s SET revoked_at = clock_timestamp() WHERE s.user_id = p_customer AND s.revoked_at IS NULL;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    PERFORM admin.audit(v_actor, 'CUSTOMER_SESSIONS_ENDED', 'identity.user', p_customer, btrim(p_reason),
        jsonb_build_object('count', v_count));
    RETURN v_count;
END;
$$;

CREATE FUNCTION admin.add_customer_note(p_customer uuid, p_category text, p_body text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('CUSTOMER_NOTE');
    v_id uuid;
BEGIN
    PERFORM admin.require(EXISTS (SELECT 1 FROM identity.users u WHERE u.id = p_customer)
        AND NOT EXISTS (SELECT 1 FROM admin.administrators a WHERE a.user_id = p_customer), 'AD404', 'unknown customer');
    PERFORM admin.require(p_category IN ('GENERAL','COMPLIANCE','FINANCE','SUPPORT','SECURITY'), 'AD422', 'unknown category');
    PERFORM admin.require(admin.text_ok(p_body, 2, 2000), 'AD422', 'a note of 2–2000 characters is required');
    INSERT INTO admin.customer_notes(customer_id, author_id, category, body)
    VALUES (p_customer, v_actor, p_category, btrim(p_body)) RETURNING id INTO v_id;
    PERFORM admin.audit(v_actor, 'CUSTOMER_NOTE_ADDED', 'identity.user', p_customer, NULL,
        jsonb_build_object('note_id', v_id, 'category', p_category));
    RETURN v_id;
END;
$$;

---------------------------------------------------------------------------
-- Emergency suspension (IMP-P16-012)
---------------------------------------------------------------------------
CREATE FUNCTION admin.suspend_operations(p_scope text, p_network text, p_provider text, p_reason text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('EMERGENCY_SUSPEND');
    v_network uuid;
    v_provider uuid;
    v_id uuid;
BEGIN
    PERFORM admin.require(p_scope IN ('ALL','EXTERNAL_WITHDRAWAL','INTERNAL_TRANSFER','ONRAMP','OFFRAMP','PAY_ANYONE',
        'CONVERSION'), 'AD422', 'unknown scope');
    PERFORM admin.require(admin.text_ok(p_reason, 10, 1000), 'AD422', 'a reason of 10–1000 characters is required');
    IF p_network IS NOT NULL THEN
        SELECT n.id INTO v_network FROM wallets.networks n WHERE n.code = p_network;
        PERFORM admin.require(v_network IS NOT NULL, 'AD422', 'unknown network');
    END IF;
    IF p_provider IS NOT NULL THEN
        SELECT p.id INTO v_provider FROM integrations.providers p WHERE p.provider_code = p_provider;
        PERFORM admin.require(v_provider IS NOT NULL, 'AD422', 'unknown provider');
    END IF;
    PERFORM pg_advisory_xact_lock(admin.suspension_lock_key());
    INSERT INTO admin.financial_suspensions(scope, network_id, provider_id, reason, suspended_by)
    VALUES (p_scope, v_network, v_provider, btrim(p_reason), v_actor) RETURNING id INTO v_id;
    PERFORM admin.audit(v_actor, 'FINANCIAL_OPERATIONS_SUSPENDED', 'admin.financial_suspension', v_id, btrim(p_reason),
        jsonb_build_object('scope', p_scope, 'network', p_network, 'provider', p_provider));
    RETURN v_id;
EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'this scope is already suspended' USING ERRCODE = 'AD409';
END;
$$;

CREATE FUNCTION admin.suspensions() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('DASHBOARD_VIEW');
BEGIN
    RETURN jsonb_build_object(
        'active', coalesce((SELECT jsonb_agg(jsonb_build_object('id', s.id, 'scope', s.scope, 'network', n.code,
            'provider', p.provider_code, 'reason', s.reason, 'suspended_by', s.suspended_by,
            'suspended_by_name', a.display_name, 'suspended_at', s.suspended_at,
            'restore_request', (SELECT r.id FROM admin.approval_requests r WHERE r.action = 'EMERGENCY_RESTORE'
                AND r.target_id = s.id AND r.status = 'PENDING' LIMIT 1)) ORDER BY s.suspended_at DESC)
            FROM admin.financial_suspensions s LEFT JOIN wallets.networks n ON n.id = s.network_id
            LEFT JOIN integrations.providers p ON p.id = s.provider_id
            LEFT JOIN admin.administrators a ON a.user_id = s.suspended_by WHERE s.lifted_at IS NULL), '[]'),
        'history', coalesce((SELECT jsonb_agg(jsonb_build_object('id', s.id, 'scope', s.scope, 'network', n.code,
            'provider', p.provider_code, 'reason', s.reason, 'suspended_at', s.suspended_at, 'lifted_at', s.lifted_at,
            'lift_approval_id', s.lift_approval_id) ORDER BY s.suspended_at DESC)
            FROM (SELECT * FROM admin.financial_suspensions s WHERE s.lifted_at IS NOT NULL
                  ORDER BY s.suspended_at DESC LIMIT 50) s
            LEFT JOIN wallets.networks n ON n.id = s.network_id LEFT JOIN integrations.providers p ON p.id = s.provider_id), '[]'),
        'networks', (SELECT coalesce(jsonb_agg(n.code ORDER BY n.code), '[]') FROM wallets.networks n),
        'providers', (SELECT coalesce(jsonb_agg(p.provider_code ORDER BY p.provider_code), '[]') FROM integrations.providers p));
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA admin FROM PUBLIC;
