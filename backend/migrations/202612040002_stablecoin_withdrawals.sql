-- Complete wallet functionality, part 2: Phase 10 external stablecoin
-- withdrawals (IMP-P10-001–012), configurable fees and limits, operator review
-- and custody reconciliation.
--
-- Lifecycle of one withdrawal (payments.withdrawals.status):
--
--   quote + WITHDRAWAL challenge ─confirm─▶ proof ─submit─▶ RESERVED
--   RESERVED ──executor re-checks, claims the provider operation──▶ SUBMITTING
--   SUBMITTING ──provider accepted (reference)──▶ SUBMITTED
--              ──outcome unknown / refused──▶ PENDING_RECONCILIATION
--   SUBMITTED ──provider: successful with hash──▶ CONFIRMING
--             ──provider: failed, no hash──▶ FAILED (reservation released)
--   CONFIRMING ──chain verifier: final transfer matches──▶ COMPLETED (settled)
--              ──chain: transaction failed and provider failed──▶ FAILED
--              ──contradiction──▶ UNDER_REVIEW
--   RESERVED ──customer cancels before submission──▶ CANCELLED (released)
--   RESERVED ──restriction found at execution──▶ UNDER_REVIEW (still reserved)
--   UNDER_REVIEW / PENDING_RECONCILIATION ──two operators──▶ RESERVED,
--       SUBMITTED, FAILED (released with evidence) or CANCELLED
--
-- Money rules:
--   * The customer's total (amount + network fee + service fee) is reserved
--     through ledger.reserve_funds (CUSTOMER_RESERVATION activation, ceiling,
--     spend eligibility under the customer guard, funds).
--   * A transfer is sent once. The provider operation is claimed and the
--     reservation marked SUBMITTED before any request leaves DEYPAY; an outcome
--     that may have reached the provider is never sent again and is resolved
--     by lookup or by two operators.
--   * Settlement requires final chain evidence of the exact transfer, recorded
--     by the chain verifier, and consumes the reservation into the custody
--     account (amount) and withdrawal fee revenue (fees). The provider's actual
--     network cost is a separate platform expense journal.
--   * Release requires the provider's definitive failure (with chain evidence
--     when a transaction hash exists), a cancellation before submission, or a
--     dual-controlled operator decision with recorded evidence.
--
-- Error codes (mapped in deypay-infrastructure):
--   WD001 invalid request            WD002 invalid amount
--   WD003 unsupported asset/network  WD004 invalid recipient address
--   WD005 recipient is a DEYPAY address
--   WD006 withdrawals not enabled    WD007 identity verification required
--   WD008 account restricted         WD009 authorization invalid
--   WD010 idempotency key reused     WD011 fees not configured
--   WD012 network fee unavailable    WD013 limits not configured
--   WD014 limit exceeded             WD016 insufficient balance
--   WD017 quote expired or unknown   WD018 below the minimum
--   WD019 cannot be cancelled        WD020 unknown withdrawal
--   WD021 no custodial wallet yet

INSERT INTO audit.admin_permissions(permission_code, description) VALUES
    ('WITHDRAWAL_REVIEW_REQUEST', 'Propose the resolution of a held or uncertain stablecoin withdrawal'),
    ('WITHDRAWAL_REVIEW_APPROVE', 'Approve another operator''s proposed stablecoin withdrawal resolution')
ON CONFLICT (permission_code) DO NOTHING;

CREATE SCHEMA withdrawals;

---------------------------------------------------------------------------
-- Operational configuration (database administrator, under change control)
---------------------------------------------------------------------------
-- IMP-P10-004: fee schedules. Nothing is seeded: without an approved,
-- current schedule every quote is refused (WD011). Rows are never edited; a
-- change retires a row and adds another. A zero-fee promotion is a schedule
-- with zero amounts and a validity window.
CREATE TABLE payments.fee_schedules (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    operation_type text NOT NULL CHECK (operation_type IN ('WITHDRAWAL')),
    asset_id uuid NOT NULL REFERENCES wallets.assets,
    network_id uuid REFERENCES wallets.networks,
    service_flat_minor numeric NOT NULL DEFAULT 0 CHECK (service_flat_minor >= 0
        AND service_flat_minor = trunc(service_flat_minor) AND service_flat_minor < 1e30),
    service_rate_bps integer NOT NULL DEFAULT 0 CHECK (service_rate_bps BETWEEN 0 AND 10000),
    service_min_minor numeric NOT NULL DEFAULT 0 CHECK (service_min_minor >= 0
        AND service_min_minor = trunc(service_min_minor) AND service_min_minor < 1e30),
    service_max_minor numeric CHECK (service_max_minor IS NULL OR (service_max_minor >= 0
        AND service_max_minor = trunc(service_max_minor) AND service_max_minor < 1e30)),
    network_fee_mode text NOT NULL CHECK (network_fee_mode IN ('FIXED','PROVIDER_ESTIMATE')),
    network_fee_fixed_minor numeric CHECK (network_fee_fixed_minor IS NULL OR (network_fee_fixed_minor >= 0
        AND network_fee_fixed_minor = trunc(network_fee_fixed_minor) AND network_fee_fixed_minor < 1e30)),
    network_fee_buffer_bps integer NOT NULL DEFAULT 0 CHECK (network_fee_buffer_bps BETWEEN 0 AND 10000),
    valid_from timestamptz NOT NULL DEFAULT now(),
    valid_until timestamptz,
    approval_reference text NOT NULL CHECK (length(approval_reference) BETWEEN 1 AND 256
        AND approval_reference !~ '[[:cntrl:]]' AND btrim(approval_reference) <> ''),
    created_by text NOT NULL DEFAULT session_user,
    created_at timestamptz NOT NULL DEFAULT now(),
    retired_at timestamptz,
    CHECK ((network_fee_mode = 'FIXED') = (network_fee_fixed_minor IS NOT NULL)),
    CHECK (service_max_minor IS NULL OR service_max_minor >= service_min_minor),
    CHECK (valid_until IS NULL OR valid_until > valid_from)
);
CREATE TRIGGER fee_schedule_history BEFORE UPDATE ON payments.fee_schedules FOR EACH ROW
    WHEN (OLD.retired_at IS NOT NULL OR NEW.retired_at IS NULL
          OR (OLD.id, OLD.operation_type, OLD.asset_id, OLD.network_id, OLD.service_flat_minor, OLD.service_rate_bps,
              OLD.service_min_minor, OLD.service_max_minor, OLD.network_fee_mode, OLD.network_fee_fixed_minor,
              OLD.network_fee_buffer_bps, OLD.valid_from, OLD.valid_until, OLD.approval_reference, OLD.created_by,
              OLD.created_at)
             IS DISTINCT FROM
             (NEW.id, NEW.operation_type, NEW.asset_id, NEW.network_id, NEW.service_flat_minor, NEW.service_rate_bps,
              NEW.service_min_minor, NEW.service_max_minor, NEW.network_fee_mode, NEW.network_fee_fixed_minor,
              NEW.network_fee_buffer_bps, NEW.valid_from, NEW.valid_until, NEW.approval_reference, NEW.created_by,
              NEW.created_at))
    EXECUTE FUNCTION audit.reject_mutation();
CREATE TRIGGER no_fee_schedule_delete BEFORE DELETE OR TRUNCATE ON payments.fee_schedules
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- IMP-P4-007 / P10: withdrawal limits per asset. Nothing is seeded: without
-- an approved per-transaction, 24-hour and 30-day limit, withdrawals are
-- refused (WD013). A minimum is optional.
CREATE TABLE payments.withdrawal_limits (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    asset_id uuid NOT NULL REFERENCES wallets.assets,
    scope text NOT NULL CHECK (scope IN ('MINIMUM','PER_TRANSACTION','ROLLING_24_HOURS','ROLLING_30_DAYS')),
    amount_minor numeric NOT NULL CHECK (amount_minor > 0 AND amount_minor = trunc(amount_minor) AND amount_minor < 1e30),
    approval_reference text NOT NULL CHECK (length(approval_reference) BETWEEN 1 AND 256
        AND approval_reference !~ '[[:cntrl:]]' AND btrim(approval_reference) <> ''),
    created_by text NOT NULL DEFAULT session_user,
    created_at timestamptz NOT NULL DEFAULT now(),
    retired_at timestamptz
);
CREATE UNIQUE INDEX one_active_withdrawal_limit ON payments.withdrawal_limits(asset_id, scope) WHERE retired_at IS NULL;
CREATE TRIGGER withdrawal_limit_history BEFORE UPDATE ON payments.withdrawal_limits FOR EACH ROW
    WHEN (OLD.retired_at IS NOT NULL OR NEW.retired_at IS NULL
          OR (OLD.id, OLD.asset_id, OLD.scope, OLD.amount_minor, OLD.approval_reference, OLD.created_by, OLD.created_at)
             IS DISTINCT FROM
             (NEW.id, NEW.asset_id, NEW.scope, NEW.amount_minor, NEW.approval_reference, NEW.created_by, NEW.created_at))
    EXECUTE FUNCTION audit.reject_mutation();
CREATE TRIGGER no_withdrawal_limit_delete BEFORE DELETE OR TRUNCATE ON payments.withdrawal_limits
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Provider execution of withdrawals on one token and network, with its
-- approval and per-withdrawal ceiling (like ledger.capability_activations).
-- Nothing is seeded. Switched off by deactivating the row.
CREATE TABLE payments.withdrawal_activations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    approval_reference text NOT NULL CHECK (length(approval_reference) BETWEEN 1 AND 256
        AND approval_reference !~ '[[:cntrl:]]' AND btrim(approval_reference) <> ''),
    max_operation_minor numeric NOT NULL CHECK (max_operation_minor > 0
        AND max_operation_minor = trunc(max_operation_minor) AND max_operation_minor < 1e30),
    activated_by text NOT NULL DEFAULT session_user,
    activated_at timestamptz NOT NULL DEFAULT now(),
    deactivated_by text,
    deactivated_at timestamptz,
    deactivation_reason text,
    CHECK ((deactivated_at IS NULL) = (deactivated_by IS NULL)),
    CHECK ((deactivated_at IS NULL) = (deactivation_reason IS NULL))
);
CREATE UNIQUE INDEX one_active_withdrawal_activation ON payments.withdrawal_activations(asset_network_id)
    WHERE deactivated_at IS NULL;
CREATE TRIGGER withdrawal_activation_history BEFORE UPDATE ON payments.withdrawal_activations FOR EACH ROW
    WHEN (OLD.deactivated_at IS NOT NULL
          OR (OLD.id, OLD.asset_network_id, OLD.approval_reference, OLD.max_operation_minor, OLD.activated_by,
              OLD.activated_at)
             IS DISTINCT FROM
             (NEW.id, NEW.asset_network_id, NEW.approval_reference, NEW.max_operation_minor, NEW.activated_by,
              NEW.activated_at))
    EXECUTE FUNCTION audit.reject_mutation();
CREATE TRIGGER no_withdrawal_activation_delete BEFORE DELETE OR TRUNCATE ON payments.withdrawal_activations
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Provider network-fee estimates (OnSwitch POST /wallet/fee, quoted in USD),
-- recorded by the withdrawal executor. A quote uses only an estimate younger
-- than ten minutes.
CREATE TABLE payments.network_fee_estimates (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    estimated_fee_usd numeric NOT NULL CHECK (estimated_fee_usd >= 0 AND estimated_fee_usd < 1e12),
    evidence_sha256 bytea NOT NULL CHECK (length(evidence_sha256) = 32),
    observed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX network_fee_estimates_latest ON payments.network_fee_estimates(asset_network_id, observed_at DESC);
CREATE TRIGGER immutable_network_fee_estimates BEFORE UPDATE OR DELETE OR TRUNCATE ON payments.network_fee_estimates
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

---------------------------------------------------------------------------
-- Quotes and withdrawals
---------------------------------------------------------------------------
-- IMP-P10-001: the terms shown to the customer, bound to one confirmation
-- challenge. A quote is honoured until it expires (five minutes) and is used
-- once.
CREATE TABLE payments.withdrawal_quotes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES identity.users,
    session_id uuid NOT NULL,
    wallet_profile_id uuid NOT NULL REFERENCES wallets.wallet_profiles,
    asset_id uuid NOT NULL REFERENCES wallets.assets,
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    network_id uuid NOT NULL REFERENCES wallets.networks,
    recipient text NOT NULL CHECK (length(recipient) BETWEEN 1 AND 128 AND recipient ~ '^[!-~]+$'),
    amount_minor numeric NOT NULL CHECK (amount_minor > 0 AND amount_minor = trunc(amount_minor)),
    network_fee_minor numeric NOT NULL CHECK (network_fee_minor >= 0 AND network_fee_minor = trunc(network_fee_minor)),
    service_fee_minor numeric NOT NULL CHECK (service_fee_minor >= 0 AND service_fee_minor = trunc(service_fee_minor)),
    total_minor numeric NOT NULL,
    fee_schedule_id uuid NOT NULL REFERENCES payments.fee_schedules,
    network_fee_estimate_id uuid REFERENCES payments.network_fee_estimates,
    challenge_id uuid NOT NULL UNIQUE REFERENCES identity.verification_challenges,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires_at timestamptz NOT NULL,
    used_at timestamptz,
    CHECK (total_minor = amount_minor + network_fee_minor + service_fee_minor),
    CHECK (expires_at > created_at)
);
CREATE INDEX withdrawal_quotes_customer ON payments.withdrawal_quotes(user_id, created_at DESC);
CREATE TRIGGER no_withdrawal_quote_delete BEFORE DELETE OR TRUNCATE ON payments.withdrawal_quotes
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

CREATE TABLE payments.withdrawals (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    transaction_id uuid NOT NULL UNIQUE,
    user_id uuid NOT NULL REFERENCES identity.users,
    wallet_profile_id uuid NOT NULL REFERENCES wallets.wallet_profiles,
    asset_id uuid NOT NULL REFERENCES wallets.assets,
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    network_id uuid NOT NULL REFERENCES wallets.networks,
    recipient text NOT NULL CHECK (length(recipient) BETWEEN 1 AND 128 AND recipient ~ '^[!-~]+$'),
    amount_minor numeric NOT NULL CHECK (amount_minor > 0 AND amount_minor = trunc(amount_minor)),
    network_fee_minor numeric NOT NULL CHECK (network_fee_minor >= 0),
    service_fee_minor numeric NOT NULL CHECK (service_fee_minor >= 0),
    total_minor numeric NOT NULL,
    quote_id uuid NOT NULL UNIQUE REFERENCES payments.withdrawal_quotes,
    authorization_proof_id uuid NOT NULL UNIQUE REFERENCES identity.transaction_proofs,
    reservation_id uuid NOT NULL UNIQUE REFERENCES ledger.reservations,
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    provider_wallet_id uuid NOT NULL REFERENCES custody.provider_wallets,
    provider_asset_code text NOT NULL,
    provider_operation_id uuid UNIQUE REFERENCES integrations.provider_operations,
    status text NOT NULL DEFAULT 'RESERVED' CHECK (status IN ('RESERVED','SUBMITTING','SUBMITTED','CONFIRMING',
        'PENDING_RECONCILIATION','UNDER_REVIEW','COMPLETED','FAILED','CANCELLED')),
    status_reason text CHECK (status_reason IS NULL OR status_reason ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    submitted_before boolean NOT NULL DEFAULT false,
    provider_reference text CHECK (provider_reference IS NULL OR provider_reference ~
        '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
    provider_status text CHECK (provider_status IS NULL OR provider_status ~ '^[a-z_]{1,32}$'),
    transaction_hash text CHECK (transaction_hash IS NULL OR (length(transaction_hash) BETWEEN 1 AND 128
        AND transaction_hash ~ '^[!-~]+$')),
    explorer_url text CHECK (explorer_url IS NULL OR (length(explorer_url) <= 512 AND explorer_url ~ '^https://[!-~]+$')),
    provider_fee jsonb CHECK (provider_fee IS NULL OR jsonb_typeof(provider_fee) = 'array'),
    actual_network_fee_minor numeric CHECK (actual_network_fee_minor IS NULL OR actual_network_fee_minor >= 0),
    transfer_index text,
    lease_token uuid,
    locked_until timestamptz,
    next_check_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    check_attempts integer NOT NULL DEFAULT 0 CHECK (check_attempts >= 0),
    submitted_at timestamptz,
    provider_observed_at timestamptz,
    chain_verified_at timestamptz,
    settlement_journal_id uuid REFERENCES ledger.journals,
    fee_journal_id uuid REFERENCES ledger.journals,
    release_journal_id uuid REFERENCES ledger.journals,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    completed_at timestamptz,
    FOREIGN KEY (user_id, transaction_id) REFERENCES payments.transactions(user_id, id),
    CHECK (total_minor = amount_minor + network_fee_minor + service_fee_minor),
    CHECK ((status = 'SUBMITTING') = (lease_token IS NOT NULL) AND (lease_token IS NULL) = (locked_until IS NULL)),
    CHECK (status NOT IN ('SUBMITTING','SUBMITTED','CONFIRMING','PENDING_RECONCILIATION') OR submitted_before),
    CHECK (status NOT IN ('SUBMITTED','CONFIRMING') OR provider_reference IS NOT NULL),
    CHECK (status <> 'CONFIRMING' OR transaction_hash IS NOT NULL),
    CHECK ((status = 'COMPLETED') = (settlement_journal_id IS NOT NULL)),
    CHECK (status <> 'COMPLETED' OR chain_verified_at IS NOT NULL),
    CHECK ((status IN ('FAILED','CANCELLED')) = (release_journal_id IS NOT NULL)),
    CHECK ((status IN ('COMPLETED','FAILED','CANCELLED')) = (completed_at IS NOT NULL)),
    CHECK (status <> 'CANCELLED' OR NOT submitted_before)
);
CREATE INDEX withdrawals_customer ON payments.withdrawals(user_id, created_at DESC, id DESC);
CREATE INDEX withdrawals_work ON payments.withdrawals(next_check_at)
    WHERE status IN ('RESERVED','SUBMITTED','PENDING_RECONCILIATION','SUBMITTING');
CREATE INDEX withdrawals_chain_work ON payments.withdrawals(next_check_at) WHERE status = 'CONFIRMING';
-- One transfer at a time leaves a provider wallet, so a submission whose
-- outcome was lost is identified unambiguously in the wallet's history.
CREATE UNIQUE INDEX one_submission_per_provider_wallet ON payments.withdrawals(provider_wallet_id)
    WHERE status = 'SUBMITTING' OR (status = 'PENDING_RECONCILIATION' AND provider_reference IS NULL);
CREATE UNIQUE INDEX one_withdrawal_per_provider_reference ON payments.withdrawals(provider_id, environment,
    provider_reference) WHERE provider_reference IS NOT NULL;
CREATE UNIQUE INDEX one_withdrawal_per_chain_transfer ON payments.withdrawals(network_id, transaction_hash,
    transfer_index) WHERE transfer_index IS NOT NULL;

CREATE FUNCTION withdrawals.transition_allowed(p_from text, p_to text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT (p_from, p_to) IN (
        ('RESERVED','SUBMITTING'), ('RESERVED','UNDER_REVIEW'), ('RESERVED','CANCELLED'),
        ('SUBMITTING','SUBMITTED'), ('SUBMITTING','PENDING_RECONCILIATION'), ('SUBMITTING','RESERVED'),
        ('SUBMITTED','CONFIRMING'), ('SUBMITTED','FAILED'), ('SUBMITTED','PENDING_RECONCILIATION'),
        ('SUBMITTED','UNDER_REVIEW'),
        ('CONFIRMING','COMPLETED'), ('CONFIRMING','FAILED'), ('CONFIRMING','UNDER_REVIEW'),
        ('PENDING_RECONCILIATION','SUBMITTED'), ('PENDING_RECONCILIATION','FAILED'),
        ('PENDING_RECONCILIATION','UNDER_REVIEW'),
        ('UNDER_REVIEW','RESERVED'), ('UNDER_REVIEW','SUBMITTED'), ('UNDER_REVIEW','FAILED'),
        ('UNDER_REVIEW','CONFIRMING'),
        ('UNDER_REVIEW','CANCELLED'), ('UNDER_REVIEW','PENDING_RECONCILIATION'));
$$;

CREATE FUNCTION withdrawals.guard_withdrawal() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'RESERVED' OR NEW.submitted_before THEN
            RAISE EXCEPTION 'a withdrawal starts reserved' USING ERRCODE = 'WD001';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.id, NEW.transaction_id, NEW.user_id, NEW.wallet_profile_id, NEW.asset_id, NEW.asset_network_id,
        NEW.network_id, NEW.recipient, NEW.amount_minor, NEW.network_fee_minor, NEW.service_fee_minor,
        NEW.total_minor, NEW.quote_id, NEW.authorization_proof_id, NEW.reservation_id, NEW.provider_id,
        NEW.environment, NEW.provider_wallet_id, NEW.provider_asset_code, NEW.created_at)
       IS DISTINCT FROM
       (OLD.id, OLD.transaction_id, OLD.user_id, OLD.wallet_profile_id, OLD.asset_id, OLD.asset_network_id,
        OLD.network_id, OLD.recipient, OLD.amount_minor, OLD.network_fee_minor, OLD.service_fee_minor,
        OLD.total_minor, OLD.quote_id, OLD.authorization_proof_id, OLD.reservation_id, OLD.provider_id,
        OLD.environment, OLD.provider_wallet_id, OLD.provider_asset_code, OLD.created_at) THEN
        RAISE EXCEPTION 'the authorized terms of a withdrawal never change' USING ERRCODE = '55000';
    END IF;
    IF OLD.status IN ('COMPLETED','FAILED','CANCELLED') THEN
        RAISE EXCEPTION 'a finished withdrawal never changes' USING ERRCODE = '55000';
    END IF;
    IF (OLD.provider_reference IS NOT NULL AND NEW.provider_reference IS DISTINCT FROM OLD.provider_reference)
       OR (OLD.provider_operation_id IS NOT NULL AND NEW.provider_operation_id IS DISTINCT FROM OLD.provider_operation_id)
       OR (OLD.transaction_hash IS NOT NULL AND NEW.transaction_hash IS DISTINCT FROM OLD.transaction_hash)
       OR (OLD.submitted_before AND NOT NEW.submitted_before) THEN
        RAISE EXCEPTION 'provider and chain references of a withdrawal are recorded once' USING ERRCODE = '55000';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT withdrawals.transition_allowed(OLD.status, NEW.status) THEN
        RAISE EXCEPTION 'a withdrawal cannot change from % to %', OLD.status, NEW.status USING ERRCODE = 'WD001';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_withdrawal BEFORE INSERT OR UPDATE ON payments.withdrawals
    FOR EACH ROW EXECUTE FUNCTION withdrawals.guard_withdrawal();
CREATE TRIGGER no_withdrawal_delete BEFORE DELETE OR TRUNCATE ON payments.withdrawals
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- The business transaction follows the withdrawal; every change is history.
CREATE FUNCTION withdrawals.transaction_status(p_status text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE p_status WHEN 'RESERVED' THEN 'RESERVED' WHEN 'SUBMITTING' THEN 'SUBMITTED'
        WHEN 'SUBMITTED' THEN 'PROCESSING' WHEN 'CONFIRMING' THEN 'PROCESSING'
        WHEN 'PENDING_RECONCILIATION' THEN 'PENDING_RECONCILIATION' WHEN 'UNDER_REVIEW' THEN 'UNDER_REVIEW'
        WHEN 'COMPLETED' THEN 'COMPLETED' WHEN 'FAILED' THEN 'FAILED' WHEN 'CANCELLED' THEN 'CANCELLED' END;
$$;

CREATE FUNCTION withdrawals.sync_transaction() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_previous text;
    v_next text := withdrawals.transaction_status(NEW.status);
BEGIN
    SELECT t.status INTO v_previous FROM payments.transactions t WHERE t.id = NEW.transaction_id;
    IF v_previous IS NOT DISTINCT FROM v_next THEN
        RETURN NULL;
    END IF;
    UPDATE payments.transactions t SET status = v_next, updated_at = greatest(clock_timestamp(), t.updated_at),
        completed_at = CASE WHEN v_next IN ('COMPLETED','FAILED','CANCELLED') THEN coalesce(t.completed_at,
            NEW.completed_at) ELSE t.completed_at END
    WHERE t.id = NEW.transaction_id;
    INSERT INTO payments.transaction_status_history(transaction_id, previous_status, new_status, reason_code,
        actor_type, actor_id)
    VALUES (NEW.transaction_id, v_previous, v_next, NEW.status_reason, 'SYSTEM', NULL);
    RETURN NULL;
END;
$$;
CREATE TRIGGER withdrawal_transaction_status AFTER INSERT OR UPDATE OF status ON payments.withdrawals
    FOR EACH ROW EXECUTE FUNCTION withdrawals.sync_transaction();

-- Dual-controlled operator resolutions of held or uncertain withdrawals.
CREATE TABLE payments.withdrawal_resolutions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    withdrawal_id uuid NOT NULL REFERENCES payments.withdrawals,
    resolution text NOT NULL CHECK (resolution IN ('RESUME','CANCEL','LINK_PROVIDER_REFERENCE','NOT_EXECUTED',
        'RETURN_TO_RECONCILIATION','RECHECK_CHAIN')),
    provider_reference text CHECK (provider_reference IS NULL OR provider_reference ~
        '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
    evidence_reference text CHECK (evidence_reference IS NULL OR (length(evidence_reference) BETWEEN 1 AND 512
        AND evidence_reference !~ '[[:cntrl:]]')),
    evidence_sha256 bytea CHECK (evidence_sha256 IS NULL OR length(evidence_sha256) = 32),
    reason text NOT NULL CHECK (btrim(reason) <> '' AND length(reason) <= 1000 AND reason !~ '[[:cntrl:]]'),
    withdrawal_status text NOT NULL,
    requested_by uuid NOT NULL REFERENCES identity.users,
    requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires_at timestamptz NOT NULL,
    status text NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','EXECUTED','REJECTED','EXPIRED')),
    decided_by uuid REFERENCES identity.users,
    decided_at timestamptz,
    CHECK ((resolution = 'LINK_PROVIDER_REFERENCE') = (provider_reference IS NOT NULL)),
    CHECK (resolution <> 'NOT_EXECUTED' OR (evidence_reference IS NOT NULL AND evidence_sha256 IS NOT NULL)),
    CHECK ((status = 'OPEN') = (decided_at IS NULL)),
    CHECK (decided_by IS NULL OR decided_by <> requested_by)
);
CREATE UNIQUE INDEX one_open_withdrawal_resolution ON payments.withdrawal_resolutions(withdrawal_id)
    WHERE status = 'OPEN';
CREATE TRIGGER no_withdrawal_resolution_delete BEFORE DELETE OR TRUNCATE ON payments.withdrawal_resolutions
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- On-chain custody balances of DEYPAY's provider wallets, read through the
-- approved chain source by the chain verifier (IMP-P10-012 / treasury).
CREATE TABLE payments.custody_balance_observations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_wallet_id uuid NOT NULL REFERENCES custody.provider_wallets,
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    address text NOT NULL,
    balance_base_units numeric NOT NULL CHECK (balance_base_units >= 0 AND balance_base_units = trunc(balance_base_units)),
    block_reference text NOT NULL CHECK (length(block_reference) BETWEEN 1 AND 128 AND block_reference ~ '^[!-~]+$'),
    evidence_reference text NOT NULL CHECK (length(evidence_reference) BETWEEN 1 AND 512
        AND evidence_reference !~ '[[:cntrl:]]'),
    evidence_sha256 bytea NOT NULL CHECK (length(evidence_sha256) = 32),
    observed_at timestamptz NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX custody_balance_latest ON payments.custody_balance_observations(provider_wallet_id, asset_network_id,
    observed_at DESC);
CREATE TRIGGER immutable_custody_balances BEFORE UPDATE OR DELETE OR TRUNCATE ON payments.custody_balance_observations
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

---------------------------------------------------------------------------
-- Generic provider status checks skip operations owned by a dedicated
-- workflow worker (the withdrawal executor looks its transfers up itself).
---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION integrations.schedule_provider_status_check(p_operation uuid, p_delay_seconds integer)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM integrations.provider_operations o
               WHERE o.id = p_operation AND o.operation_type = 'WALLET_TRANSFER') THEN
        RETURN;
    END IF;
    INSERT INTO integrations.jobs(job_type, execution_key, payload, max_attempts, available_at)
    VALUES ('PROVIDER_STATUS_CHECK', p_operation::text, jsonb_build_object('subject', p_operation), 40,
        clock_timestamp() + make_interval(secs => p_delay_seconds))
    ON CONFLICT (job_type, execution_key) DO NOTHING;
    UPDATE integrations.jobs j SET status = 'PENDING', attempts = 0, last_error = NULL,
        available_at = clock_timestamp() + make_interval(secs => p_delay_seconds)
    WHERE j.id = (SELECT f.id FROM integrations.jobs f
                  WHERE f.job_type = 'PROVIDER_STATUS_CHECK' AND f.execution_key = p_operation::text
                    AND f.status IN ('SUCCEEDED','DEAD_LETTER')
                  FOR UPDATE SKIP LOCKED);
END;
$$;

---------------------------------------------------------------------------
-- Ledger interface for withdrawals (owned by deypay_ledger_owner)
---------------------------------------------------------------------------
-- The platform accounts a withdrawal on one provider network needs: custody
-- (chart 1100/1110, instance `<provider>.<network>`), withdrawal fee revenue
-- (4110) and blockchain network expense (5100), all open.
CREATE FUNCTION ledger.withdrawal_accounts(p_asset uuid, p_custody_instance text)
RETURNS TABLE(custody_account uuid, revenue_account uuid, expense_account uuid)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT
        (SELECT a.id FROM ledger.accounts a JOIN wallets.assets s ON s.id = a.asset_id
         WHERE a.owner_type = 'PLATFORM' AND a.asset_id = p_asset AND a.instance_key = p_custody_instance
           AND a.status = 'OPEN' AND a.chart_code = CASE s.symbol WHEN 'USDC' THEN '1100' WHEN 'USDT' THEN '1110' END),
        (SELECT a.id FROM ledger.accounts a WHERE a.owner_type = 'PLATFORM' AND a.asset_id = p_asset
           AND a.chart_code = '4110' AND a.instance_key = 'primary' AND a.status = 'OPEN'),
        (SELECT a.id FROM ledger.accounts a WHERE a.owner_type = 'PLATFORM' AND a.asset_id = p_asset
           AND a.chart_code = '5100' AND a.instance_key = 'primary' AND a.status = 'OPEN');
$$;

-- Settles a withdrawal reservation against its authenticated EXECUTED
-- outcome: the amount leaves custody, the fees become revenue.
CREATE FUNCTION ledger.settle_withdrawal(p_reservation uuid, p_economic_key text, p_custody_instance text,
    p_amount text, p_fees text, p_evidence_reference text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_asset uuid;
    v_accounts record;
    v_posted record;
    v_fees numeric := ledger.parse_amount_or_zero(p_fees);
BEGIN
    SELECT r.asset_id INTO v_asset FROM ledger.reservations r WHERE r.id = p_reservation;
    SELECT * INTO v_accounts FROM ledger.withdrawal_accounts(v_asset, p_custody_instance);
    IF v_accounts.custody_account IS NULL OR (v_fees > 0 AND v_accounts.revenue_account IS NULL) THEN
        RAISE EXCEPTION 'the custody and fee revenue accounts must be open' USING ERRCODE = 'LE008';
    END IF;
    IF v_fees > 0 THEN
        SELECT * INTO v_posted FROM ledger.consume_reservation(p_reservation, p_economic_key, 'WITHDRAWAL_SETTLEMENT',
            'WITHDRAWAL_SETTLED', ARRAY[v_accounts.custody_account, v_accounts.revenue_account],
            ARRAY[p_amount, v_fees::text], p_evidence_reference, 'SYSTEM', NULL, NULL);
    ELSE
        SELECT * INTO v_posted FROM ledger.consume_reservation(p_reservation, p_economic_key, 'WITHDRAWAL_SETTLEMENT',
            'WITHDRAWAL_SETTLED', ARRAY[v_accounts.custody_account], ARRAY[p_amount], p_evidence_reference,
            'SYSTEM', NULL, NULL);
    END IF;
    RETURN v_posted.journal_id;
END;
$$;

CREATE FUNCTION ledger.parse_amount_or_zero(p_amount text) RETURNS numeric
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE WHEN p_amount = '0' THEN 0::numeric ELSE ledger.parse_amount(p_amount) END;
$$;

-- The network cost the provider actually charged, in the withdrawn token on
-- the same network: a platform expense paid out of custody.
CREATE FUNCTION ledger.record_withdrawal_network_cost(p_economic_key text, p_asset uuid, p_custody_instance text,
    p_amount text, p_transaction uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_accounts record;
    v_posted record;
BEGIN
    SELECT * INTO v_accounts FROM ledger.withdrawal_accounts(p_asset, p_custody_instance);
    IF v_accounts.custody_account IS NULL OR v_accounts.expense_account IS NULL THEN
        RAISE EXCEPTION 'the custody and network expense accounts must be open' USING ERRCODE = 'LE008';
    END IF;
    SELECT * INTO v_posted FROM ledger.post_journal('WITHDRAWAL_NETWORK_COST', p_economic_key, 'WITHDRAWAL_COST',
        p_transaction, ARRAY[v_accounts.expense_account, v_accounts.custody_account], ARRAY[p_asset, p_asset],
        ARRAY['DEBIT','CREDIT'], ARRAY[p_amount, p_amount], 'Provider network cost of a withdrawal', 'SYSTEM',
        NULL, NULL);
    RETURN v_posted.journal_id;
END;
$$;

---------------------------------------------------------------------------
-- Custody interface for provider-executed transfers (owned by
-- deypay_custody_owner; CUSTODY.md §6 route B)
---------------------------------------------------------------------------
-- Holds the custody freeze control shared until the caller's transaction
-- ends, as a signing decision does, and returns the earliest freeze covering
-- this customer, network or token (NULL when none). A freeze committed first
-- is seen; one placed later waits until the submission claim commits.
CREATE FUNCTION custody.lock_provider_execution(p_customer uuid, p_network uuid, p_asset_network uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
BEGIN
    PERFORM 1 FROM custody.signing_control c WHERE c.singleton FOR SHARE;
    RETURN custody.blocking_freeze(p_customer, NULL, p_network, p_asset_network);
END;
$$;

---------------------------------------------------------------------------
-- Wallet interface for spending (owned by deypay_wallet_owner)
---------------------------------------------------------------------------
-- The customer's wallet for an asset, locked for the rest of the transaction
-- behind the customer guard (P9-REV-001 order: guard, then wallet row), with
-- its restrictions read afterwards in a fresh statement.
CREATE FUNCTION wallets.lock_wallet_for_spending(p_customer uuid, p_asset uuid)
RETURNS TABLE(wallet_id uuid, wallet_status text, restrictions text[])
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_wallet uuid;
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'spending decisions run in READ COMMITTED transactions' USING ERRCODE = 'WA002';
    END IF;
    PERFORM pg_advisory_xact_lock_shared(wallets.customer_eligibility_guard(p_customer));
    SELECT w.id INTO v_wallet FROM wallets.wallet_profiles w WHERE w.user_id = p_customer AND w.asset_id = p_asset
    FOR SHARE;
    IF v_wallet IS NULL THEN
        RETURN;
    END IF;
    RETURN QUERY SELECT w.id, w.status, wallets.restrictions(w.id) FROM wallets.wallet_profiles w WHERE w.id = v_wallet;
END;
$$;

---------------------------------------------------------------------------
-- Withdrawal helpers
---------------------------------------------------------------------------
CREATE FUNCTION withdrawals.utc(p_time timestamptz) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT to_char(p_time AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"');
$$;

CREATE FUNCTION withdrawals.printable(p_text text, p_max integer) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT p_text IS NOT NULL AND btrim(p_text) <> '' AND length(p_text) <= p_max AND p_text !~ '[[:cntrl:]]';
$$;

-- Canonical chain identifiers (the Phase 9 forms): an EVM transaction hash
-- in lowercase or a Solana signature of 64 bytes; an EVM log index or a
-- Solana instruction path.
CREATE FUNCTION withdrawals.canonical_tx_hash(p_family text, p_hash text) RETURNS text
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF p_family = 'EVM' AND p_hash ~ '^0x[0-9a-fA-F]{64}$' THEN
        RETURN lower(p_hash);
    ELSIF p_family = 'SOLANA' AND p_hash ~ '^[1-9A-HJ-NP-Za-km-z]{64,88}$' AND wallets.base58_byte_length(p_hash) = 64 THEN
        RETURN p_hash;
    END IF;
    RETURN NULL;
END;
$$;

CREATE FUNCTION withdrawals.canonical_transfer_index(p_family text, p_index text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE
        WHEN p_family = 'EVM' AND p_index ~ '^log:(0|[1-9][0-9]{0,9})$' THEN p_index
        WHEN p_family = 'SOLANA' AND p_index ~ '^ix:(0|[1-9][0-9]{0,4})(\.(0|[1-9][0-9]{0,4}))?$' THEN p_index
    END;
$$;

CREATE FUNCTION withdrawals.audit(p_actor_type text, p_actor uuid, p_action text, p_withdrawal uuid, p_reason text,
    p_metadata jsonb) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
    VALUES (p_actor_type, p_actor, p_action, 'payments.withdrawal', p_withdrawal, p_reason,
        coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object('database_login', session_user::text));
$$;

-- Customer-facing events (no compliance reasons, no provider internals).
CREATE FUNCTION withdrawals.publish(p_withdrawal uuid, p_event text) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO integrations.outbox_events(aggregate_type, aggregate_id, event_type, payload)
    SELECT 'payments.withdrawal', w.id, p_event, jsonb_build_object(
        'withdrawal_id', w.id, 'transaction_id', w.transaction_id, 'customer_id', w.user_id,
        'asset_id', w.asset_id, 'network_id', w.network_id, 'amount_minor', w.amount_minor::text,
        'total_minor', w.total_minor::text, 'status', w.status)
    FROM payments.withdrawals w WHERE w.id = p_withdrawal;
$$;

-- The custody ledger instance of a provider network: `<provider>.<network>`.
CREATE FUNCTION withdrawals.custody_instance(p_provider uuid, p_network uuid) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT lower(p.provider_code) || '.' || n.code FROM integrations.providers p, wallets.networks n
    WHERE p.id = p_provider AND n.id = p_network;
$$;

-- Token base units of an accounting amount (the token may carry more decimals).
CREATE FUNCTION withdrawals.base_units(p_minor numeric, p_precision integer, p_decimals integer) RETURNS numeric
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT trunc(p_minor * (10::numeric ^ (p_decimals - p_precision)));
$$;

-- The one current fee schedule for an asset and network: a network-specific
-- schedule wins over an asset-wide one; two current schedules at the same
-- level are ambiguous and refused.
CREATE FUNCTION withdrawals.fee_schedule(p_asset uuid, p_network uuid) RETURNS payments.fee_schedules
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_schedule payments.fee_schedules%ROWTYPE;
    v_count integer;
BEGIN
    SELECT * INTO v_schedule FROM payments.fee_schedules f
    WHERE f.operation_type = 'WITHDRAWAL' AND f.asset_id = p_asset AND f.retired_at IS NULL
      AND f.valid_from <= clock_timestamp() AND (f.valid_until IS NULL OR f.valid_until > clock_timestamp())
      AND (f.network_id = p_network OR f.network_id IS NULL)
    ORDER BY (f.network_id IS NOT NULL) DESC, f.valid_from DESC
    LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'withdrawal fees are not configured for this asset and network' USING ERRCODE = 'WD011';
    END IF;
    SELECT count(*)::integer INTO v_count FROM payments.fee_schedules f
    WHERE f.operation_type = 'WITHDRAWAL' AND f.asset_id = p_asset AND f.retired_at IS NULL
      AND f.valid_from <= clock_timestamp() AND (f.valid_until IS NULL OR f.valid_until > clock_timestamp())
      AND f.network_id IS NOT DISTINCT FROM v_schedule.network_id;
    IF v_count > 1 THEN
        RAISE EXCEPTION 'more than one current withdrawal fee schedule applies' USING ERRCODE = 'WD011';
    END IF;
    RETURN v_schedule;
END;
$$;

-- IMP-P10-004: service fee = flat + rate (rounded up to the minor unit),
-- bounded by the minimum and maximum.
CREATE FUNCTION withdrawals.service_fee(p_schedule payments.fee_schedules, p_amount numeric) RETURNS numeric
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT least(coalesce(p_schedule.service_max_minor, 'Infinity'::numeric),
        greatest(p_schedule.service_min_minor,
            p_schedule.service_flat_minor + ceil(p_amount * p_schedule.service_rate_bps / 10000.0)));
$$;

-- IMP-P10-004: network fee charged to the customer, in accounting minor
-- units. FIXED uses the approved amount. PROVIDER_ESTIMATE converts the
-- provider's latest USD estimate (at most ten minutes old) at par, which the
-- approved schedule may only use for USD stablecoins, plus the approved
-- buffer, rounded up. The provider's actual cost is booked at settlement.
CREATE FUNCTION withdrawals.network_fee(p_schedule payments.fee_schedules, p_asset_network uuid, p_precision integer,
    OUT fee_minor numeric, OUT estimate_id uuid)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_usd numeric;
BEGIN
    IF p_schedule.network_fee_mode = 'FIXED' THEN
        fee_minor := p_schedule.network_fee_fixed_minor;
        estimate_id := NULL;
        RETURN;
    END IF;
    SELECT e.id, e.estimated_fee_usd INTO estimate_id, v_usd FROM payments.network_fee_estimates e
    WHERE e.asset_network_id = p_asset_network AND e.environment = integrations.declared_environment()
      AND e.observed_at > clock_timestamp() - interval '10 minutes'
    ORDER BY e.observed_at DESC LIMIT 1;
    IF estimate_id IS NULL THEN
        RAISE EXCEPTION 'a current network fee estimate is not available' USING ERRCODE = 'WD012';
    END IF;
    fee_minor := ceil(v_usd * (10::numeric ^ p_precision) * (10000 + p_schedule.network_fee_buffer_bps) / 10000.0);
END;
$$;

-- IMP-P10-002/003 and the shared checks of quoting, accepting and executing:
-- the asset and network, the canonical recipient, fees, limits, balance,
-- the execution activation and the customer's custodial provider wallet.
-- Raises the first reason the withdrawal cannot proceed.
CREATE FUNCTION withdrawals.prepare(p_customer uuid, p_asset text, p_network text, p_recipient text,
    p_amount_minor text)
RETURNS TABLE(asset_id uuid, symbol text, accounting_precision smallint, asset_network_id uuid, network_id uuid,
    network_code text, network_name text, chain_family text, token_contract text, token_decimals smallint,
    recipient text, amount numeric, fee_schedule_id uuid, service_fee numeric, network_fee numeric,
    network_fee_estimate_id uuid, total numeric, provider_id uuid, provider_wallet_id uuid, provider_asset_code text,
    wallet_id uuid)
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_environment constant text := integrations.declared_environment();
    v_amount numeric;
    v_asset record;
    v_net record;
    v_recipient text;
    v_schedule payments.fee_schedules%ROWTYPE;
    v_service numeric;
    v_fee record;
    v_total numeric;
    v_provider_wallet record;
    v_mapping record;
    v_ceiling numeric;
BEGIN
    IF p_customer IS NULL OR p_asset IS NULL OR p_network IS NULL OR p_recipient IS NULL THEN
        RAISE EXCEPTION 'asset, network, recipient and amount are required' USING ERRCODE = 'WD001';
    END IF;
    IF p_amount_minor IS NULL OR p_amount_minor !~ '^[1-9][0-9]{0,29}$' THEN
        RAISE EXCEPTION 'the amount must be a positive whole number of minor units' USING ERRCODE = 'WD002';
    END IF;
    v_amount := p_amount_minor::numeric;
    SELECT a.id, a.symbol, a.accounting_precision INTO v_asset FROM wallets.assets a
    WHERE a.symbol = p_asset AND a.symbol IN ('USDC','USDT') AND a.asset_type = 'STABLECOIN' AND a.enabled
      AND a.suspended_at IS NULL;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unsupported asset' USING ERRCODE = 'WD003';
    END IF;
    SELECT an.id AS asset_network_id, n.id AS network_id, n.code, n.name, n.chain_family, n.memo_required,
           an.token_contract::text AS token_contract, an.token_decimals,
           n.withdrawals_enabled AND an.withdrawal_enabled AS enabled INTO v_net
    FROM wallets.networks n JOIN wallets.asset_networks an ON an.network_id = n.id
    WHERE n.code = p_network AND n.enabled AND an.asset_id = v_asset.id AND an.status = 'ENABLED'
      AND an.verification_status = 'VERIFIED';
    IF NOT FOUND OR v_net.memo_required OR v_net.token_decimals < v_asset.accounting_precision THEN
        RAISE EXCEPTION 'this asset is not supported on that network' USING ERRCODE = 'WD003';
    END IF;
    IF NOT v_net.enabled THEN
        RAISE EXCEPTION 'withdrawals are not enabled for this asset and network' USING ERRCODE = 'WD006';
    END IF;
    v_recipient := wallets.canonical_address(v_net.chain_family, btrim(p_recipient));
    IF v_recipient IS NULL OR v_recipient = v_net.token_contract THEN
        RAISE EXCEPTION 'the recipient is not a valid % address', v_net.chain_family USING ERRCODE = 'WD004';
    END IF;
    IF EXISTS (SELECT 1 FROM wallets.wallet_addresses a WHERE a.network_id = v_net.network_id AND a.address = v_recipient)
       OR EXISTS (SELECT 1 FROM integrations.provider_networks pn
                  JOIN custody.provider_wallets pw ON pw.provider_id = pn.provider_id
                  WHERE pn.network_id = v_net.network_id AND pn.retired_at IS NULL
                    AND pw.addresses @> jsonb_build_object(upper(pn.provider_network_code), v_recipient)) THEN
        RAISE EXCEPTION 'the recipient is a DEYPAY address; send to DEYPAY customers by internal transfer'
            USING ERRCODE = 'WD005';
    END IF;
    -- The customer's own custodial provider wallet executes the transfer.
    SELECT pw.id, pw.provider_id INTO v_provider_wallet FROM custody.provider_wallets pw
    WHERE pw.customer_id = p_customer AND pw.environment = v_environment AND pw.status = 'CREATED'
    ORDER BY pw.completed_at LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'a custodial wallet is created with the first deposit address' USING ERRCODE = 'WD021';
    END IF;
    SELECT m.provider_asset_code INTO v_mapping FROM integrations.provider_assets m
    WHERE m.provider_id = v_provider_wallet.provider_id AND m.environment = v_environment
      AND m.asset_network_id = v_net.asset_network_id AND m.status = 'CATALOG_VERIFIED';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'the provider asset mapping is not verified' USING ERRCODE = 'WD006';
    END IF;
    SELECT x.max_operation_minor INTO v_ceiling FROM payments.withdrawal_activations x
    WHERE x.asset_network_id = v_net.asset_network_id AND x.deactivated_at IS NULL;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'withdrawals are not activated for this asset and network' USING ERRCODE = 'WD006';
    END IF;
    v_schedule := withdrawals.fee_schedule(v_asset.id, v_net.network_id);
    v_service := withdrawals.service_fee(v_schedule, v_amount);
    SELECT * INTO v_fee FROM withdrawals.network_fee(v_schedule, v_net.asset_network_id, v_asset.accounting_precision);
    v_total := v_amount + v_service + v_fee.fee_minor;
    IF v_total > v_ceiling THEN
        RAISE EXCEPTION 'the withdrawal exceeds the activated ceiling' USING ERRCODE = 'WD014';
    END IF;
    RETURN QUERY SELECT v_asset.id, v_asset.symbol, v_asset.accounting_precision, v_net.asset_network_id,
        v_net.network_id, v_net.code, v_net.name, v_net.chain_family, v_net.token_contract, v_net.token_decimals,
        v_recipient, v_amount, v_schedule.id, v_service, v_fee.fee_minor, v_fee.estimate_id, v_total,
        v_provider_wallet.provider_id, v_provider_wallet.id, v_mapping.provider_asset_code,
        (SELECT w.id FROM wallets.wallet_profiles w WHERE w.user_id = p_customer AND w.asset_id = v_asset.id);
END;
$$;

-- Limits (IMP-P4-007 foundation applied to withdrawals). Usage counts every
-- withdrawal that is not FAILED or CANCELLED. Called under the customer's
-- exclusive limit lock when accepting, so concurrent requests cannot both
-- fit under one limit.
CREATE FUNCTION withdrawals.check_limits(p_customer uuid, p_asset uuid, p_amount numeric) RETURNS void
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_limits record;
    v_day numeric;
    v_month numeric;
BEGIN
    SELECT max(l.amount_minor) FILTER (WHERE l.scope = 'MINIMUM') AS minimum,
           max(l.amount_minor) FILTER (WHERE l.scope = 'PER_TRANSACTION') AS per_transaction,
           max(l.amount_minor) FILTER (WHERE l.scope = 'ROLLING_24_HOURS') AS day,
           max(l.amount_minor) FILTER (WHERE l.scope = 'ROLLING_30_DAYS') AS month
    INTO v_limits FROM payments.withdrawal_limits l WHERE l.asset_id = p_asset AND l.retired_at IS NULL;
    IF v_limits.per_transaction IS NULL OR v_limits.day IS NULL OR v_limits.month IS NULL THEN
        RAISE EXCEPTION 'withdrawal limits are not configured for this asset' USING ERRCODE = 'WD013';
    END IF;
    IF v_limits.minimum IS NOT NULL AND p_amount < v_limits.minimum THEN
        RAISE EXCEPTION 'the amount is below the minimum withdrawal' USING ERRCODE = 'WD018';
    END IF;
    IF p_amount > v_limits.per_transaction THEN
        RAISE EXCEPTION 'the amount exceeds the per-withdrawal limit' USING ERRCODE = 'WD014';
    END IF;
    SELECT coalesce(sum(w.amount_minor) FILTER (WHERE w.created_at > clock_timestamp() - interval '24 hours'), 0),
           coalesce(sum(w.amount_minor), 0)
    INTO v_day, v_month FROM payments.withdrawals w
    WHERE w.user_id = p_customer AND w.asset_id = p_asset AND w.status NOT IN ('FAILED','CANCELLED')
      AND w.created_at > clock_timestamp() - interval '30 days';
    IF v_day + p_amount > v_limits.day OR v_month + p_amount > v_limits.month THEN
        RAISE EXCEPTION 'the amount exceeds the rolling withdrawal limit' USING ERRCODE = 'WD014';
    END IF;
END;
$$;

-- Eligibility from the locked wallet state.
CREATE FUNCTION withdrawals.require_eligible(p_state record) RETURNS void
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF p_state.wallet_id IS NULL OR p_state.restrictions && ARRAY['ASSET_UNAVAILABLE','ASSET_ON_HOLD'] THEN
        RAISE EXCEPTION 'this asset is temporarily unavailable' USING ERRCODE = 'WD006';
    END IF;
    IF p_state.restrictions @> ARRAY['ACCOUNT_RESTRICTED'] OR p_state.wallet_status <> 'ACTIVE' THEN
        RAISE EXCEPTION 'this account cannot withdraw funds' USING ERRCODE = 'WD008';
    END IF;
    IF p_state.restrictions @> ARRAY['KYC_REQUIRED'] THEN
        RAISE EXCEPTION 'identity verification is required to withdraw' USING ERRCODE = 'WD007';
    END IF;
    IF p_state.restrictions @> ARRAY['FINANCIAL_ACTIVITY_NOT_ENABLED'] THEN
        RAISE EXCEPTION 'withdrawals are not enabled for this asset' USING ERRCODE = 'WD006';
    END IF;
END;
$$;

CREATE FUNCTION withdrawals.available(p_customer uuid, p_asset uuid) RETURNS numeric
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT coalesce((SELECT b.available_minor::numeric FROM ledger.customer_balance(p_customer, p_asset) b), 0);
$$;

---------------------------------------------------------------------------
-- Customer interface (deypay_app), always with the authenticated customer
---------------------------------------------------------------------------
-- The customer's view of one withdrawal; compliance reasons are never shown.
CREATE FUNCTION withdrawals.view(p_customer uuid)
RETURNS TABLE(withdrawal_id uuid, reference text, status text, stage text, asset text, accounting_precision smallint,
    network_code text, network_name text, chain_family text, recipient text, amount_minor text,
    network_fee_minor text, service_fee_minor text, total_minor text, transaction_hash text, explorer_url text,
    failure_code text, cancellable boolean, created_at text, submitted_at text, completed_at text, updated_at text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT w.id, t.public_reference, w.status,
           CASE WHEN w.status = 'RESERVED' THEN 'pending'
                WHEN w.status IN ('SUBMITTING','SUBMITTED','CONFIRMING') THEN 'processing'
                WHEN w.status IN ('PENDING_RECONCILIATION','UNDER_REVIEW') THEN 'under_review'
                ELSE lower(w.status) END,
           a.symbol, a.accounting_precision, n.code, n.name, n.chain_family, w.recipient, w.amount_minor::text,
           w.network_fee_minor::text, w.service_fee_minor::text, w.total_minor::text, w.transaction_hash,
           CASE WHEN w.transaction_hash IS NOT NULL THEN w.explorer_url END,
           CASE WHEN w.status = 'FAILED' THEN 'NOT_EXECUTED' WHEN w.status = 'CANCELLED' THEN 'CANCELLED' END,
           w.status = 'RESERVED' AND NOT w.submitted_before,
           withdrawals.utc(w.created_at), withdrawals.utc(w.submitted_at), withdrawals.utc(w.completed_at),
           withdrawals.utc(w.updated_at)
    FROM payments.withdrawals w
    JOIN payments.transactions t ON t.id = w.transaction_id
    JOIN wallets.assets a ON a.id = w.asset_id
    JOIN wallets.networks n ON n.id = w.network_id
    WHERE w.user_id = p_customer;
$$;

-- IMP-P10-001–005: quotes the withdrawal and opens the confirmation
-- challenge bound to its exact terms (custody.signing_binding). Lifetime:
-- five minutes (engineering default, as for internal transfers).
CREATE FUNCTION withdrawals.quote_withdrawal(p_customer uuid, p_session_digest text, p_asset text, p_network text,
    p_recipient text, p_amount_minor text)
RETURNS TABLE(quote_id uuid, challenge_id uuid, expires_at text, asset text, accounting_precision smallint,
    network_code text, network_name text, chain_family text, recipient text, amount_minor text,
    network_fee_minor text, service_fee_minor text, total_minor text, receive_minor text, available_minor text,
    verification_method text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_terms record;
    v_state record;
    v_available numeric;
    v_expiry timestamptz := clock_timestamp() + interval '5 minutes';
    v_challenge uuid;
    v_quote uuid;
BEGIN
    SELECT * INTO v_terms FROM withdrawals.prepare(p_customer, p_asset, p_network, p_recipient, p_amount_minor);
    SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(p_customer, v_terms.asset_id);
    PERFORM withdrawals.require_eligible(v_state);
    PERFORM withdrawals.check_limits(p_customer, v_terms.asset_id, v_terms.amount);
    v_available := withdrawals.available(p_customer, v_terms.asset_id);
    IF v_available < v_terms.total THEN
        RAISE EXCEPTION 'the available balance does not cover the amount and fees' USING ERRCODE = 'WD016';
    END IF;
    UPDATE identity.verification_challenges c SET revoked_at = clock_timestamp()
    WHERE c.user_id = p_customer AND c.session_id = v_session AND c.operation_type = 'WITHDRAWAL'
      AND c.consumed_at IS NULL AND c.revoked_at IS NULL;
    INSERT INTO identity.verification_challenges(user_id, challenge_type, code_hash, session_id, operation_type,
        binding_version, binding_digest, expires_at)
    VALUES (p_customer, 'TRANSACTION_CONFIRMATION', 'none:explicit-confirmation', v_session, 'WITHDRAWAL', 1,
        custody.signing_binding('WITHDRAWAL', p_customer, v_state.wallet_id, v_terms.asset_network_id,
            v_terms.recipient, v_terms.amount, v_terms.network_fee + v_terms.service_fee), v_expiry)
    RETURNING id INTO v_challenge;
    INSERT INTO payments.withdrawal_quotes(user_id, session_id, wallet_profile_id, asset_id, asset_network_id,
        network_id, recipient, amount_minor, network_fee_minor, service_fee_minor, total_minor, fee_schedule_id,
        network_fee_estimate_id, challenge_id, expires_at)
    VALUES (p_customer, v_session, v_state.wallet_id, v_terms.asset_id, v_terms.asset_network_id, v_terms.network_id,
        v_terms.recipient, v_terms.amount, v_terms.network_fee, v_terms.service_fee, v_terms.total,
        v_terms.fee_schedule_id, v_terms.network_fee_estimate_id, v_challenge, v_expiry)
    RETURNING id INTO v_quote;
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('CUSTOMER', p_customer, 'TRANSACTION_AUTHORIZATION_REQUESTED', 'AUTHORIZATION_CHALLENGE', v_challenge,
        jsonb_build_object('operation_type', 'WITHDRAWAL', 'session_id', v_session, 'quote_id', v_quote));
    RETURN QUERY SELECT v_quote, v_challenge, withdrawals.utc(v_expiry), v_terms.symbol, v_terms.accounting_precision,
        v_terms.network_code, v_terms.network_name, v_terms.chain_family, v_terms.recipient, v_terms.amount::text,
        v_terms.network_fee::text, v_terms.service_fee::text, v_terms.total::text, v_terms.amount::text,
        v_available::text, 'CONFIRMATION'::text;
END;
$$;

-- IMP-P10-005: the customer confirms the displayed terms in the same session;
-- a single-use proof (two minutes, never beyond the session) is recorded.
CREATE FUNCTION withdrawals.confirm_withdrawal(p_customer uuid, p_session_digest text, p_challenge uuid,
    p_proof_digest text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_challenge identity.verification_challenges%ROWTYPE;
    v_stamp timestamptz := clock_timestamp();
    v_expiry timestamptz := clock_timestamp() + interval '2 minutes';
    v_proof uuid;
BEGIN
    IF p_proof_digest IS NULL OR p_proof_digest !~ '^[a-f0-9]{64}$' THEN
        RAISE EXCEPTION 'invalid proof digest' USING ERRCODE = 'WD001';
    END IF;
    SELECT * INTO v_challenge FROM identity.verification_challenges c
    WHERE c.id = p_challenge AND c.user_id = p_customer AND c.operation_type = 'WITHDRAWAL'
    FOR UPDATE;
    IF NOT FOUND OR v_challenge.session_id <> v_session OR v_challenge.consumed_at IS NOT NULL
       OR v_challenge.revoked_at IS NOT NULL OR v_stamp >= v_challenge.expires_at THEN
        RAISE EXCEPTION 'this authorization is no longer valid' USING ERRCODE = 'WD009';
    END IF;
    UPDATE identity.verification_challenges c SET consumed_at = v_stamp WHERE c.id = v_challenge.id;
    INSERT INTO identity.transaction_proofs(user_id, challenge_id, proof_hash, expires_at, challenge_completed_at)
    VALUES (p_customer, v_challenge.id, p_proof_digest, least(v_expiry, v_challenge.expires_at + interval '2 minutes'),
        v_stamp)
    RETURNING id INTO v_proof;
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('CUSTOMER', p_customer, 'TRANSACTION_AUTHORIZED', 'AUTHORIZATION_CHALLENGE', v_challenge.id,
        jsonb_build_object('operation_type', 'WITHDRAWAL', 'session_id', v_session, 'proof_id', v_proof,
            'binding_digest', v_challenge.binding_digest));
    RETURN withdrawals.utc(v_expiry);
END;
$$;

-- IMP-P10-005/006: accepts an authorized withdrawal in one transaction.
--   1. The idempotency key: an identical earlier request returns its
--      withdrawal; a different one under the same key is refused (WD010).
--   2. The quote (this customer, unused, unexpired) and the single-use proof
--      (this session, bound to exactly the quote's terms).
--   3. Under the customer guard and the locked wallet: eligibility, the
--      network, activation, provider wallet and recipient rules again, then,
--      under the customer's exclusive limit lock, limits and balance.
--   4. The transaction, the consumed proof, the reservation of the total
--      (ledger.reserve_funds), the withdrawal, the idempotent result and the
--      customer event. Any refusal rolls everything back.
CREATE FUNCTION withdrawals.submit_withdrawal(p_customer uuid, p_session_digest text, p_idempotency_key text,
    p_proof_digest text, p_quote uuid)
RETURNS TABLE(replayed boolean, withdrawal_id uuid, reference text, status text, stage text, asset text,
    accounting_precision smallint, network_code text, network_name text, chain_family text, recipient text,
    amount_minor text, network_fee_minor text, service_fee_minor text, total_minor text, transaction_hash text,
    explorer_url text, failure_code text, cancellable boolean, created_at text, submitted_at text,
    completed_at text, updated_at text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_fingerprint text;
    v_previous payments.idempotency_records%ROWTYPE;
    v_session uuid;
    v_quote payments.withdrawal_quotes%ROWTYPE;
    v_proof record;
    v_state record;
    v_terms record;
    v_symbol text;
    v_network text;
    v_stamp timestamptz := clock_timestamp();
    v_transaction uuid;
    v_reservation record;
    v_withdrawal uuid;
BEGIN
    IF p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9_.:-]{8,128}$' THEN
        RAISE EXCEPTION 'an idempotency key is 8–128 letters, digits or _.:-' USING ERRCODE = 'WD001';
    END IF;
    IF p_quote IS NULL THEN
        RAISE EXCEPTION 'a quote is required' USING ERRCODE = 'WD001';
    END IF;
    v_fingerprint := encode(sha256(convert_to(p_quote::text, 'UTF8')), 'hex');
    PERFORM pg_advisory_xact_lock(hashtextextended('deypay.payments.idempotency|WITHDRAWAL|'
        || p_customer::text || '|' || p_idempotency_key, 0));
    SELECT * INTO v_previous FROM payments.idempotency_records r
    WHERE r.user_id = p_customer AND r.operation_type = 'WITHDRAWAL' AND r.idempotency_key = p_idempotency_key;
    IF FOUND THEN
        IF v_previous.request_hash <> v_fingerprint THEN
            RAISE EXCEPTION 'this idempotency key was used for a different withdrawal' USING ERRCODE = 'WD010';
        END IF;
        RETURN QUERY SELECT true, v.* FROM withdrawals.view(p_customer) v
            WHERE v.withdrawal_id = (SELECT w.id FROM payments.withdrawals w
                                     WHERE w.transaction_id = v_previous.transaction_id);
        RETURN;
    END IF;

    v_session := payments.active_session(p_customer, p_session_digest);
    SELECT * INTO v_quote FROM payments.withdrawal_quotes q WHERE q.id = p_quote AND q.user_id = p_customer FOR UPDATE;
    IF NOT FOUND OR v_quote.used_at IS NOT NULL OR v_stamp >= v_quote.expires_at OR v_quote.session_id <> v_session THEN
        RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'WD017';
    END IF;
    IF p_proof_digest IS NULL OR p_proof_digest !~ '^[a-f0-9]{64}$' THEN
        RAISE EXCEPTION 'this authorization is no longer valid' USING ERRCODE = 'WD009';
    END IF;
    SELECT p.id, p.expires_at, p.consumed_at, p.revoked_at, c.id AS challenge, c.session_id, c.operation_type,
           c.binding_version, c.binding_digest INTO v_proof
    FROM identity.transaction_proofs p
    JOIN identity.verification_challenges c ON c.id = p.challenge_id AND c.user_id = p.user_id
    WHERE p.proof_hash = p_proof_digest AND p.user_id = p_customer
    FOR UPDATE OF p;
    IF NOT FOUND OR v_proof.operation_type IS DISTINCT FROM 'WITHDRAWAL' OR v_proof.session_id <> v_session
       OR v_proof.challenge <> v_quote.challenge_id
       OR v_proof.consumed_at IS NOT NULL OR v_proof.revoked_at IS NOT NULL OR v_stamp >= v_proof.expires_at
       OR v_proof.binding_version <> 1
       OR v_proof.binding_digest <> custody.signing_binding('WITHDRAWAL', p_customer, v_quote.wallet_profile_id,
           v_quote.asset_network_id, v_quote.recipient, v_quote.amount_minor,
           v_quote.network_fee_minor + v_quote.service_fee_minor) THEN
        RAISE EXCEPTION 'this authorization is no longer valid' USING ERRCODE = 'WD009';
    END IF;

    SELECT a.symbol INTO v_symbol FROM wallets.assets a WHERE a.id = v_quote.asset_id;
    SELECT n.code INTO v_network FROM wallets.networks n WHERE n.id = v_quote.network_id;
    SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(p_customer, v_quote.asset_id);
    IF v_state.wallet_id IS DISTINCT FROM v_quote.wallet_profile_id THEN
        RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'WD017';
    END IF;
    PERFORM withdrawals.require_eligible(v_state);
    -- The network, activation, provider wallet and recipient rules, now.
    SELECT * INTO v_terms FROM withdrawals.prepare(p_customer, v_symbol, v_network, v_quote.recipient,
        v_quote.amount_minor::text);
    PERFORM pg_advisory_xact_lock(hashtextextended('deypay.withdrawals.limits|' || p_customer::text || '|'
        || v_quote.asset_id::text, 0));
    PERFORM withdrawals.check_limits(p_customer, v_quote.asset_id, v_quote.amount_minor);
    IF withdrawals.available(p_customer, v_quote.asset_id) < v_quote.total_minor THEN
        RAISE EXCEPTION 'the available balance does not cover the amount and fees' USING ERRCODE = 'WD016';
    END IF;

    INSERT INTO payments.transactions(public_reference, user_id, transaction_type, status, source_asset_id,
        fee_asset_id, source_amount_minor, fee_amount_minor, created_at, updated_at)
    VALUES (payments.new_reference(), p_customer, 'WITHDRAWAL', 'AUTHORIZED', v_quote.asset_id, v_quote.asset_id,
        v_quote.amount_minor, v_quote.network_fee_minor + v_quote.service_fee_minor, v_stamp, v_stamp)
    RETURNING id INTO v_transaction;
    INSERT INTO payments.transaction_status_history(transaction_id, previous_status, new_status, reason_code,
        actor_type, actor_id, created_at)
    VALUES (v_transaction, NULL, 'CREATED', NULL, 'CUSTOMER', p_customer, v_stamp),
           (v_transaction, 'CREATED', 'VALIDATED', 'TERMS_VALIDATED', 'CUSTOMER', p_customer, v_stamp),
           (v_transaction, 'VALIDATED', 'AUTHORIZED', 'PROOF_ACCEPTED', 'CUSTOMER', p_customer, v_stamp);
    UPDATE identity.transaction_proofs p SET consumed_at = v_stamp, accepted_transaction_id = v_transaction
    WHERE p.id = v_proof.id;
    SELECT * INTO v_reservation FROM ledger.reserve_funds('withdrawal:' || v_transaction::text, p_customer,
        v_quote.asset_id, v_quote.total_minor::text, v_transaction, 'WITHDRAWAL_RESERVED', 'CUSTOMER', p_customer,
        NULL);
    INSERT INTO payments.withdrawals(transaction_id, user_id, wallet_profile_id, asset_id, asset_network_id,
        network_id, recipient, amount_minor, network_fee_minor, service_fee_minor, total_minor, quote_id,
        authorization_proof_id, reservation_id, provider_id, environment, provider_wallet_id, provider_asset_code,
        status_reason)
    VALUES (v_transaction, p_customer, v_quote.wallet_profile_id, v_quote.asset_id, v_quote.asset_network_id,
        v_quote.network_id, v_quote.recipient, v_quote.amount_minor, v_quote.network_fee_minor,
        v_quote.service_fee_minor, v_quote.total_minor, v_quote.id, v_proof.id, v_reservation.reservation_id,
        v_terms.provider_id, integrations.declared_environment(), v_terms.provider_wallet_id,
        v_terms.provider_asset_code, 'FUNDS_RESERVED')
    RETURNING id INTO v_withdrawal;
    UPDATE payments.withdrawal_quotes q SET used_at = v_stamp WHERE q.id = v_quote.id;
    INSERT INTO payments.idempotency_records(user_id, operation_type, idempotency_key, request_hash, transaction_id,
        response_status, response_body, status, created_at, expires_at)
    VALUES (p_customer, 'WITHDRAWAL', p_idempotency_key, v_fingerprint, v_transaction, 202,
        jsonb_build_object('withdrawal_id', v_withdrawal, 'status', 'RESERVED'), 'COMPLETED', v_stamp,
        v_stamp + interval '90 days');
    PERFORM withdrawals.publish(v_withdrawal, 'WITHDRAWAL_ACCEPTED');
    PERFORM withdrawals.audit('CUSTOMER', p_customer, 'WITHDRAWAL_ACCEPTED', v_withdrawal, NULL,
        jsonb_build_object('session_id', v_session, 'authorization_proof_id', v_proof.id,
            'reservation_id', v_reservation.reservation_id));
    RETURN QUERY SELECT false, v.* FROM withdrawals.view(p_customer) v WHERE v.withdrawal_id = v_withdrawal;
END;
$$;

-- Cancellation is possible only before the transfer was ever submitted: the
-- withdrawal row is locked before anything else (CUS-REV-001 order), so the
-- executor either claimed it first (and the cancellation is refused) or
-- waits and then finds it cancelled.
CREATE FUNCTION withdrawals.cancel_withdrawal(p_customer uuid, p_session_digest text, p_withdrawal uuid)
RETURNS TABLE(withdrawal_id uuid, reference text, status text, stage text, asset text,
    accounting_precision smallint, network_code text, network_name text, chain_family text, recipient text,
    amount_minor text, network_fee_minor text, service_fee_minor text, total_minor text, transaction_hash text,
    explorer_url text, failure_code text, cancellable boolean, created_at text, submitted_at text,
    completed_at text, updated_at text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_released record;
BEGIN
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal AND w.user_id = p_customer
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'WD020';
    END IF;
    IF v_withdrawal.status = 'CANCELLED' THEN
        RETURN QUERY SELECT v.* FROM withdrawals.view(p_customer) v WHERE v.withdrawal_id = p_withdrawal;
        RETURN;
    END IF;
    IF v_withdrawal.status <> 'RESERVED' OR v_withdrawal.submitted_before THEN
        RAISE EXCEPTION 'this withdrawal can no longer be cancelled' USING ERRCODE = 'WD019';
    END IF;
    SELECT * INTO v_released FROM ledger.release_reservation(v_withdrawal.reservation_id,
        'withdrawal-cancel:' || v_withdrawal.id::text, 'WITHDRAWAL_CANCELLATION', v_withdrawal.total_minor::text,
        'PERMITTED_CANCELLATION', 'customer-cancellation:' || v_withdrawal.id::text, 'CUSTOMER', p_customer, NULL);
    UPDATE payments.withdrawals w SET status = 'CANCELLED', status_reason = 'CUSTOMER_CANCELLED',
        release_journal_id = v_released.journal_id, completed_at = clock_timestamp()
    WHERE w.id = p_withdrawal;
    PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_CANCELLED');
    PERFORM withdrawals.audit('CUSTOMER', p_customer, 'WITHDRAWAL_CANCELLED', p_withdrawal, NULL,
        jsonb_build_object('session_id', v_session));
    RETURN QUERY SELECT v.* FROM withdrawals.view(p_customer) v WHERE v.withdrawal_id = p_withdrawal;
END;
$$;

-- IMP-P10-008: the customer's withdrawals, newest first, after an optional
-- cursor (the last withdrawal of the previous page).
CREATE FUNCTION withdrawals.customer_withdrawals(p_customer uuid, p_cursor uuid, p_limit integer)
RETURNS TABLE(withdrawal_id uuid, reference text, status text, stage text, asset text,
    accounting_precision smallint, network_code text, network_name text, chain_family text, recipient text,
    amount_minor text, network_fee_minor text, service_fee_minor text, total_minor text, transaction_hash text,
    explorer_url text, failure_code text, cancellable boolean, created_at text, submitted_at text,
    completed_at text, updated_at text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_after_time timestamptz;
    v_after_id uuid;
BEGIN
    IF p_customer IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN
        RAISE EXCEPTION 'invalid page request' USING ERRCODE = 'WD001';
    END IF;
    IF p_cursor IS NOT NULL THEN
        SELECT w.created_at, w.id INTO v_after_time, v_after_id FROM payments.withdrawals w
        WHERE w.id = p_cursor AND w.user_id = p_customer;
        IF v_after_id IS NULL THEN
            RAISE EXCEPTION 'unknown cursor' USING ERRCODE = 'WD001';
        END IF;
    END IF;
    RETURN QUERY
    SELECT v.* FROM withdrawals.view(p_customer) v
    JOIN payments.withdrawals w ON w.id = v.withdrawal_id
    WHERE v_after_id IS NULL OR (w.created_at, w.id) < (v_after_time, v_after_id)
    ORDER BY w.created_at DESC, w.id DESC
    LIMIT p_limit;
END;
$$;

CREATE FUNCTION withdrawals.customer_withdrawal(p_customer uuid, p_withdrawal uuid)
RETURNS TABLE(withdrawal_id uuid, reference text, status text, stage text, asset text,
    accounting_precision smallint, network_code text, network_name text, chain_family text, recipient text,
    amount_minor text, network_fee_minor text, service_fee_minor text, total_minor text, transaction_hash text,
    explorer_url text, failure_code text, cancellable boolean, created_at text, submitted_at text,
    completed_at text, updated_at text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT v.* FROM withdrawals.view(p_customer) v WHERE p_customer IS NOT NULL AND v.withdrawal_id = p_withdrawal;
$$;

-- Unified customer activity (IMP-P15): deposits, withdrawals and internal
-- transfers (sent and received), newest first, keyset-paginated on time and
-- identifier. Customer-safe fields only.
CREATE FUNCTION withdrawals.customer_activity(p_customer uuid, p_before timestamptz, p_before_id uuid,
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
    SELECT x.* FROM (
        -- Customer-facing stages only (as the deposit and withdrawal APIs show
        -- them): screening and review reasons are never revealed.
        SELECT d.id, 'DEPOSIT'::text, 'IN'::text, t.public_reference,
               CASE d.status WHEN 'SCREENING' THEN 'CHECKING' WHEN 'REORG_REVIEW' THEN 'UNDER_REVIEW'
                             WHEN 'REJECTED' THEN 'FAILED' ELSE d.status::text END,
               a.symbol, a.accounting_precision,
               n.code, d.amount_minor::text, '0'::text, NULL::text, d.blockchain_tx_hash, d.detected_at,
               withdrawals.utc(d.detected_at)
        FROM payments.deposits d
        JOIN payments.transactions t ON t.id = d.transaction_id
        JOIN wallets.assets a ON a.id = d.asset_id
        JOIN wallets.networks n ON n.id = d.network_id
        WHERE d.user_id = p_customer
        UNION ALL
        SELECT w.id, 'WITHDRAWAL', 'OUT', t.public_reference,
               CASE WHEN w.status = 'RESERVED' THEN 'PENDING'
                    WHEN w.status IN ('SUBMITTING','SUBMITTED','CONFIRMING') THEN 'PROCESSING'
                    WHEN w.status IN ('PENDING_RECONCILIATION','UNDER_REVIEW') THEN 'UNDER_REVIEW'
                    ELSE w.status END,
               a.symbol, a.accounting_precision, n.code,
               w.amount_minor::text, (w.network_fee_minor + w.service_fee_minor)::text, w.recipient,
               w.transaction_hash, w.created_at, withdrawals.utc(w.created_at)
        FROM payments.withdrawals w
        JOIN payments.transactions t ON t.id = w.transaction_id
        JOIN wallets.assets a ON a.id = w.asset_id
        JOIN wallets.networks n ON n.id = w.network_id
        WHERE w.user_id = p_customer
        UNION ALL
        SELECT i.transaction_id, 'INTERNAL_TRANSFER',
               CASE WHEN i.sender_user_id = p_customer THEN 'OUT' ELSE 'IN' END, t.public_reference, t.status::text,
               a.symbol, a.accounting_precision, NULL::text, i.amount_minor::text, i.fee_minor::text,
               (SELECT u.username::text FROM customers.usernames u
                WHERE u.is_active
                  AND u.user_id = CASE WHEN i.sender_user_id = p_customer THEN i.recipient_user_id
                                       ELSE i.sender_user_id END
                ORDER BY u.created_at DESC LIMIT 1),
               NULL::text, i.created_at, withdrawals.utc(i.created_at)
        FROM payments.internal_transfers i
        JOIN payments.transactions t ON t.id = i.transaction_id
        JOIN wallets.assets a ON a.id = i.asset_id
        WHERE i.sender_user_id = p_customer OR i.recipient_user_id = p_customer
    ) AS x(activity_id, kind, direction, reference, status, asset, accounting_precision, network_code, amount_minor,
           fee_minor, counterparty, transaction_hash, occurred_at, occurred_at_text)
    WHERE p_before IS NULL OR (x.occurred_at, x.activity_id) < (p_before, p_before_id)
    ORDER BY x.occurred_at DESC, x.activity_id DESC
    LIMIT p_limit;
END;
$$;

---------------------------------------------------------------------------
-- Withdrawal executor (deypay_withdrawal_executor): provider submission,
-- status lookups and network-fee estimates. It holds the provider key; it
-- never records chain evidence and never settles.
---------------------------------------------------------------------------
-- Work that is due: SUBMIT (reserved), LOOKUP (submitted, by reference) and
-- RECONCILE (submitted without a known reference). Oldest first.
CREATE FUNCTION withdrawals.executor_work(p_limit integer)
RETURNS TABLE(withdrawal_id uuid, kind text, external_wallet_id text, provider_asset_code text, chain_family text,
    recipient text, amount_minor text, accounting_precision smallint, network_fee_minor text, provider_reference text,
    provider_status text, submitted_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT w.id, CASE w.status WHEN 'RESERVED' THEN 'SUBMIT' WHEN 'SUBMITTED' THEN 'LOOKUP' ELSE 'RECONCILE' END,
           pw.external_wallet_id, w.provider_asset_code, n.chain_family, w.recipient, w.amount_minor::text,
           a.accounting_precision, w.network_fee_minor::text, w.provider_reference, w.provider_status, w.submitted_at
    FROM payments.withdrawals w
    JOIN custody.provider_wallets pw ON pw.id = w.provider_wallet_id
    JOIN wallets.assets a ON a.id = w.asset_id
    JOIN wallets.networks n ON n.id = w.network_id
    WHERE w.environment = integrations.declared_environment()
      AND w.next_check_at <= clock_timestamp()
      AND (w.status IN ('RESERVED','SUBMITTED')
           OR (w.status = 'PENDING_RECONCILIATION' AND w.provider_reference IS NULL)
           OR (w.status = 'SUBMITTING' AND w.locked_until <= clock_timestamp()))
    ORDER BY w.next_check_at, w.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 50);
$$;

CREATE FUNCTION withdrawals.reschedule(p_withdrawal uuid, p_seconds integer) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    UPDATE payments.withdrawals w SET check_attempts = w.check_attempts + 1,
        next_check_at = clock_timestamp() + make_interval(secs => greatest(5, least(p_seconds, 3600)))
    WHERE w.id = p_withdrawal;
$$;

-- Marks a lost submission lease uncertain: the transfer may have been sent.
CREATE FUNCTION withdrawals.expire_submission(p_withdrawal uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_withdrawal payments.withdrawals%ROWTYPE;
BEGIN
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF v_withdrawal.status = 'SUBMITTING' AND v_withdrawal.locked_until <= clock_timestamp() THEN
        UPDATE payments.withdrawals w SET status = 'PENDING_RECONCILIATION', status_reason = 'SUBMISSION_LEASE_EXPIRED',
            lease_token = NULL, locked_until = NULL, next_check_at = clock_timestamp() + interval '60 seconds'
        WHERE w.id = p_withdrawal;
        PERFORM ledger.record_execution_state(v_withdrawal.reservation_id, 'UNKNOWN',
            'withdrawal-lease-expired:' || p_withdrawal::text);
        PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_SUBMISSION_UNCERTAIN', p_withdrawal,
            'SUBMISSION_LEASE_EXPIRED', NULL);
    END IF;
END;
$$;

-- IMP-P10-007: decides whether a reserved withdrawal may be sent now, and if
-- so claims it (the provider operation's lease) and marks the reservation
-- SUBMITTED before the executor sends anything. Order: withdrawal row, then
-- customer guard and wallet, then custody freeze control (shared).
--   SUBMIT  send now, with the returned lease
--   WAIT    not now (reason); funds stay reserved
--   HOLD    moved to UNDER_REVIEW (reason); funds stay reserved
--   DONE    nothing to do
-- p_provider_balance_minor is the provider wallet's current balance of this
-- token on this network, read just before (NULL when it could not be read).
CREATE FUNCTION withdrawals.begin_submission(p_withdrawal uuid, p_provider_balance_minor text, p_lease_seconds integer)
RETURNS TABLE(decision text, reason text, lease uuid, external_wallet_id text, provider_asset_code text,
    recipient text, amount_minor text, accounting_precision smallint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_state record;
    v_reason text;
    v_hold boolean := false;
    v_freeze uuid;
    v_ceiling numeric;
    v_wallet record;
    v_precision smallint;
    v_operation record;
    v_claim record;
    v_accounts record;
BEGIN
    IF NOT coalesce(p_lease_seconds BETWEEN 30 AND 600, false)
       OR (p_provider_balance_minor IS NOT NULL AND p_provider_balance_minor !~ '^[0-9]{1,38}$') THEN
        RAISE EXCEPTION 'invalid submission request' USING ERRCODE = 'WD001';
    END IF;
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF NOT FOUND OR v_withdrawal.environment <> integrations.declared_environment() THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'WD020';
    END IF;
    IF v_withdrawal.status <> 'RESERVED' THEN
        RETURN QUERY SELECT 'DONE'::text, v_withdrawal.status, NULL::uuid, NULL::text, NULL::text, NULL::text,
            NULL::text, NULL::smallint;
        RETURN;
    END IF;
    SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(v_withdrawal.user_id, v_withdrawal.asset_id);
    IF v_state.wallet_id IS NULL OR v_state.wallet_status <> 'ACTIVE'
       OR v_state.restrictions && ARRAY['ACCOUNT_RESTRICTED','KYC_REQUIRED'] THEN
        v_reason := 'ACCOUNT_RESTRICTED';
        v_hold := true;
    END IF;
    v_freeze := custody.lock_provider_execution(v_withdrawal.user_id, v_withdrawal.network_id,
        v_withdrawal.asset_network_id);
    IF v_reason IS NULL THEN
        IF v_freeze IS NOT NULL THEN
            v_reason := 'CUSTODY_FREEZE';
        END IF;
    END IF;
    IF v_reason IS NULL AND v_state.restrictions && ARRAY['ASSET_UNAVAILABLE','ASSET_ON_HOLD'] THEN
        v_reason := 'ASSET_ON_HOLD';
    END IF;
    IF v_reason IS NULL THEN
        SELECT x.max_operation_minor INTO v_ceiling FROM payments.withdrawal_activations x
        WHERE x.asset_network_id = v_withdrawal.asset_network_id AND x.deactivated_at IS NULL;
        IF v_ceiling IS NULL OR v_withdrawal.total_minor > v_ceiling THEN
            v_reason := 'EXECUTION_NOT_ACTIVATED';
        ELSIF NOT EXISTS (SELECT 1 FROM wallets.networks n JOIN wallets.asset_networks an ON an.network_id = n.id
                          WHERE an.id = v_withdrawal.asset_network_id AND n.enabled AND n.withdrawals_enabled
                            AND an.withdrawal_enabled AND an.status = 'ENABLED') THEN
            v_reason := 'NETWORK_WITHDRAWALS_DISABLED';
        ELSIF NOT EXISTS (SELECT 1 FROM integrations.provider_assets m
                          WHERE m.provider_id = v_withdrawal.provider_id AND m.environment = v_withdrawal.environment
                            AND m.asset_network_id = v_withdrawal.asset_network_id
                            AND m.provider_asset_code = v_withdrawal.provider_asset_code
                            AND m.status = 'CATALOG_VERIFIED') THEN
            v_reason := 'PROVIDER_ASSET_NOT_VERIFIED';
        END IF;
    END IF;
    IF v_reason IS NULL THEN
        SELECT * INTO v_accounts FROM ledger.withdrawal_accounts(v_withdrawal.asset_id,
            withdrawals.custody_instance(v_withdrawal.provider_id, v_withdrawal.network_id));
        IF v_accounts.custody_account IS NULL OR v_accounts.expense_account IS NULL
           OR (v_withdrawal.network_fee_minor + v_withdrawal.service_fee_minor > 0
               AND v_accounts.revenue_account IS NULL) THEN
            v_reason := 'LEDGER_ACCOUNTS_NOT_OPEN';
        END IF;
    END IF;
    IF v_reason IS NULL THEN
        SELECT pw.status, pw.external_wallet_id INTO v_wallet FROM custody.provider_wallets pw
        WHERE pw.id = v_withdrawal.provider_wallet_id;
        IF v_wallet.status <> 'CREATED' THEN
            v_reason := 'PROVIDER_WALLET_UNAVAILABLE';
            v_hold := true;
        ELSIF EXISTS (SELECT 1 FROM payments.withdrawals o
                      WHERE o.provider_wallet_id = v_withdrawal.provider_wallet_id AND o.id <> p_withdrawal
                        AND (o.status = 'SUBMITTING'
                             OR (o.status = 'PENDING_RECONCILIATION' AND o.provider_reference IS NULL))) THEN
            v_reason := 'PROVIDER_WALLET_BUSY';
        ELSIF p_provider_balance_minor IS NULL THEN
            v_reason := 'PROVIDER_BALANCE_UNKNOWN';
        ELSIF p_provider_balance_minor::numeric < v_withdrawal.amount_minor + v_withdrawal.network_fee_minor THEN
            v_reason := 'PROVIDER_LIQUIDITY_INSUFFICIENT';
        END IF;
    END IF;
    IF v_reason IS NOT NULL THEN
        IF v_hold THEN
            UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = v_reason WHERE w.id = p_withdrawal;
            PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_HELD');
            PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_HELD', p_withdrawal, v_reason, NULL);
            RETURN QUERY SELECT 'HOLD'::text, v_reason, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::text,
                NULL::smallint;
        ELSE
            UPDATE payments.withdrawals w SET status_reason = v_reason WHERE w.id = p_withdrawal;
            PERFORM withdrawals.reschedule(p_withdrawal, 60 * (1 + least(v_withdrawal.check_attempts, 30)));
            RETURN QUERY SELECT 'WAIT'::text, v_reason, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::text,
                NULL::smallint;
        END IF;
        RETURN;
    END IF;
    -- The provider operation (Phase 8 lifecycle): one per withdrawal, claimed
    -- under the WALLET_TRANSFER capability decision of this environment.
    SELECT * INTO v_operation FROM integrations.create_provider_operation(
        (SELECT p.provider_code FROM integrations.providers p WHERE p.id = v_withdrawal.provider_id),
        v_withdrawal.environment, 'WALLET_TRANSFER', 'WITHDRAWAL', v_withdrawal.transaction_id, 1,
        'withdrawal:' || p_withdrawal::text, NULL, v_withdrawal.asset_id, v_withdrawal.network_id);
    PERFORM integrations.release_provider_operation(v_operation.operation_id);
    SELECT * INTO v_claim FROM integrations.claim_provider_submission(v_operation.operation_id, p_lease_seconds);
    IF v_claim.claim_outcome <> 'CLAIMED' THEN
        UPDATE payments.withdrawals w SET status_reason = 'PROVIDER_' || v_claim.claim_outcome,
            provider_operation_id = v_operation.operation_id
        WHERE w.id = p_withdrawal;
        PERFORM withdrawals.reschedule(p_withdrawal, 300);
        RETURN QUERY SELECT 'WAIT'::text, 'PROVIDER_' || v_claim.claim_outcome, NULL::uuid, NULL::text, NULL::text,
            NULL::text, NULL::text, NULL::smallint;
        RETURN;
    END IF;
    PERFORM ledger.record_execution_state(v_withdrawal.reservation_id, 'SUBMITTED',
        'provider-operation:' || v_operation.operation_id::text);
    UPDATE payments.withdrawals w SET status = 'SUBMITTING', status_reason = 'SUBMITTING', submitted_before = true,
        provider_operation_id = v_operation.operation_id, lease_token = v_claim.lease,
        locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds),
        submitted_at = coalesce(w.submitted_at, clock_timestamp())
    WHERE w.id = p_withdrawal;
    SELECT a.accounting_precision INTO v_precision FROM wallets.assets a WHERE a.id = v_withdrawal.asset_id;
    PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_SUBMISSION_CLAIMED', p_withdrawal, NULL,
        jsonb_build_object('provider_operation_id', v_operation.operation_id));
    RETURN QUERY SELECT 'SUBMIT'::text, NULL::text, v_claim.lease, v_wallet.external_wallet_id,
        v_withdrawal.provider_asset_code, v_withdrawal.recipient, v_withdrawal.amount_minor::text, v_precision;
END;
$$;

-- What the submitting executor learned:
--   ACCEPTED  the provider returned its reference (and status)
--   REFUSED   the provider answered with a definitive refusal (no reference)
--   UNKNOWN   the request may have reached the provider (timeout, 5xx, ...)
-- REFUSED and UNKNOWN both go to reconciliation: neither proves that no
-- transfer was made. A lost lease changes nothing.
CREATE FUNCTION withdrawals.record_submission(p_withdrawal uuid, p_lease uuid, p_result text,
    p_provider_reference text, p_provider_status text, p_transaction_hash text, p_explorer_url text,
    p_error_code text, p_evidence_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_recorded text;
BEGIN
    IF p_result IS NULL OR p_result NOT IN ('ACCEPTED','REFUSED','UNKNOWN')
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32
       OR (p_result = 'ACCEPTED' AND p_provider_reference IS NULL)
       OR NOT coalesce(p_error_code ~ '^[A-Z][A-Z0-9_]{1,63}$', true) THEN
        RAISE EXCEPTION 'invalid submission result' USING ERRCODE = 'WD001';
    END IF;
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'WD020';
    END IF;
    IF v_withdrawal.status <> 'SUBMITTING' OR v_withdrawal.lease_token IS DISTINCT FROM p_lease THEN
        RETURN 'LEASE_LOST';
    END IF;
    v_recorded := integrations.record_provider_submission(v_withdrawal.provider_operation_id, p_lease,
        CASE p_result WHEN 'ACCEPTED' THEN 'ACCEPTED' ELSE 'UNKNOWN' END, p_provider_reference,
        p_error_code, p_provider_status, p_evidence_sha256);
    IF v_recorded = 'LEASE_LOST' THEN
        RETURN 'LEASE_LOST';
    END IF;
    IF p_result = 'ACCEPTED' THEN
        UPDATE payments.withdrawals w SET status = 'SUBMITTED', status_reason = 'PROVIDER_ACCEPTED',
            lease_token = NULL, locked_until = NULL, provider_reference = p_provider_reference,
            provider_status = p_provider_status, transaction_hash = coalesce(w.transaction_hash, p_transaction_hash),
            explorer_url = coalesce(w.explorer_url, p_explorer_url), provider_observed_at = clock_timestamp(),
            next_check_at = clock_timestamp() + interval '15 seconds', check_attempts = 0
        WHERE w.id = p_withdrawal;
        PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_SUBMITTED');
    ELSE
        UPDATE payments.withdrawals w SET status = 'PENDING_RECONCILIATION',
            status_reason = CASE p_result WHEN 'REFUSED' THEN 'PROVIDER_REFUSED' ELSE 'SUBMISSION_UNCERTAIN' END,
            lease_token = NULL, locked_until = NULL, provider_status = CASE p_result WHEN 'REFUSED' THEN 'refused' END,
            provider_observed_at = clock_timestamp(), next_check_at = clock_timestamp() + interval '60 seconds',
            check_attempts = 0
        WHERE w.id = p_withdrawal;
        PERFORM ledger.record_execution_state(v_withdrawal.reservation_id, 'UNKNOWN',
            'withdrawal-submission:' || p_withdrawal::text);
    END IF;
    PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_SUBMISSION_' || p_result, p_withdrawal, p_error_code, NULL);
    RETURN p_result;
END;
$$;

-- Releases a reservation on established non-execution and fails the
-- withdrawal. The provider outcome is recorded against the withdrawal's
-- provider operation first (ledger.record_provider_outcome).
CREATE FUNCTION withdrawals.release_not_executed(p_withdrawal payments.withdrawals, p_evidence_reference text,
    p_evidence_sha256 bytea, p_reason text) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_released record;
BEGIN
    PERFORM ledger.record_provider_outcome(p_withdrawal.reservation_id, 'NOT_EXECUTED',
        p_withdrawal.provider_operation_id, coalesce(p_withdrawal.provider_reference, p_evidence_reference),
        p_evidence_sha256, clock_timestamp());
    SELECT * INTO v_released FROM ledger.release_reservation(p_withdrawal.reservation_id,
        'withdrawal-release:' || p_withdrawal.id::text, 'WITHDRAWAL_RELEASE', p_withdrawal.total_minor::text,
        'DEFINITIVE_NON_EXECUTION', p_evidence_reference, 'SYSTEM', NULL, NULL);
    UPDATE payments.withdrawals w SET status = 'FAILED', status_reason = p_reason,
        release_journal_id = v_released.journal_id, completed_at = clock_timestamp(), lease_token = NULL,
        locked_until = NULL
    WHERE w.id = p_withdrawal.id;
    PERFORM withdrawals.publish(p_withdrawal.id, 'WITHDRAWAL_FAILED');
    PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_FAILED', p_withdrawal.id, p_reason,
        jsonb_build_object('evidence_reference', p_evidence_reference));
END;
$$;

-- IMP-P10-008/009: a provider status lookup by reference
-- (GET /wallet/{wallet}/transaction/{reference}):
--   PROCESSING  still in progress: look again later
--   SUCCEEDED   the provider reports success with a transaction hash: the
--               chain verifier now establishes finality (CONFIRMING)
--   FAILED      the provider reports failure: without a hash the reservation
--               is released; with a hash the chain decides
--   NOT_FOUND   the provider does not know the reference (yet)
-- The provider's fee breakdown is kept for the settlement expense.
CREATE FUNCTION withdrawals.record_provider_status(p_withdrawal uuid, p_result text, p_provider_status text,
    p_transaction_hash text, p_explorer_url text, p_provider_fee jsonb, p_evidence_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_family text;
    v_hash text;
BEGIN
    IF p_result IS NULL OR p_result NOT IN ('PROCESSING','SUCCEEDED','FAILED','NOT_FOUND')
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32
       OR (p_provider_fee IS NOT NULL AND jsonb_typeof(p_provider_fee) <> 'array')
       OR NOT coalesce(p_provider_status ~ '^[a-z_]{1,32}$', true) THEN
        RAISE EXCEPTION 'invalid provider status' USING ERRCODE = 'WD001';
    END IF;
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'WD020';
    END IF;
    IF v_withdrawal.status <> 'SUBMITTED' THEN
        RETURN v_withdrawal.status;
    END IF;
    SELECT n.chain_family INTO v_family FROM wallets.networks n WHERE n.id = v_withdrawal.network_id;
    IF p_transaction_hash IS NOT NULL THEN
        v_hash := withdrawals.canonical_tx_hash(v_family, p_transaction_hash);
        IF v_hash IS NULL THEN
            PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'INDETERMINATE',
                p_provider_status, v_withdrawal.provider_reference, p_evidence_sha256, 'STATUS_LOOKUP');
            UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_HASH_INVALID'
            WHERE w.id = p_withdrawal;
            RETURN 'UNDER_REVIEW';
        END IF;
        IF v_withdrawal.transaction_hash IS NOT NULL AND v_withdrawal.transaction_hash <> v_hash THEN
            UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_HASH_CHANGED'
            WHERE w.id = p_withdrawal;
            RETURN 'UNDER_REVIEW';
        END IF;
    END IF;
    UPDATE payments.withdrawals w SET provider_status = coalesce(p_provider_status, w.provider_status),
        provider_observed_at = clock_timestamp(), transaction_hash = coalesce(w.transaction_hash, v_hash),
        explorer_url = coalesce(w.explorer_url, CASE WHEN p_explorer_url ~ '^https://[!-~]+$'
                                                      AND length(p_explorer_url) <= 512 THEN p_explorer_url END),
        provider_fee = coalesce(p_provider_fee, w.provider_fee)
    WHERE w.id = p_withdrawal;
    IF p_result = 'PROCESSING' OR (p_result = 'NOT_FOUND'
                                   AND v_withdrawal.submitted_at > clock_timestamp() - interval '10 minutes') THEN
        PERFORM withdrawals.reschedule(p_withdrawal, 15 * (1 << least(v_withdrawal.check_attempts, 7)));
        RETURN 'SUBMITTED';
    END IF;
    IF p_result = 'NOT_FOUND' THEN
        UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_REFERENCE_UNKNOWN'
        WHERE w.id = p_withdrawal;
        PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_HELD');
        RETURN 'UNDER_REVIEW';
    END IF;
    IF p_result = 'SUCCEEDED' AND v_hash IS NULL THEN
        PERFORM withdrawals.reschedule(p_withdrawal, 30);
        RETURN 'SUBMITTED';
    END IF;
    IF p_result = 'FAILED' AND v_hash IS NULL AND v_withdrawal.transaction_hash IS NULL THEN
        PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'FAILED',
            p_provider_status, v_withdrawal.provider_reference, p_evidence_sha256, 'STATUS_LOOKUP');
        SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal;
        PERFORM withdrawals.release_not_executed(v_withdrawal, 'onswitch:transaction:' || v_withdrawal.provider_reference,
            p_evidence_sha256, 'PROVIDER_FAILED');
        RETURN 'FAILED';
    END IF;
    -- A transaction exists: the chain verifier decides (success or failure).
    UPDATE payments.withdrawals w SET status = 'CONFIRMING',
        status_reason = CASE p_result WHEN 'SUCCEEDED' THEN 'PROVIDER_SUCCEEDED' ELSE 'PROVIDER_FAILED_WITH_HASH' END,
        next_check_at = clock_timestamp(), check_attempts = 0
    WHERE w.id = p_withdrawal;
    RETURN 'CONFIRMING';
END;
$$;

-- IMP-P10-009: reconciliation of a submission whose outcome was lost, from
-- the provider wallet's transaction history (newest first, the submission's
-- window): exactly one matching send (same token, recipient and amount, not
-- linked to another withdrawal) links its reference; none leaves it pending
-- (released automatically only after an explicit provider refusal and ten
-- minutes of absence); more than one goes to review.
CREATE FUNCTION withdrawals.record_reconciliation(p_withdrawal uuid, p_matches text[], p_evidence_sha256 bytea)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_free text[];
BEGIN
    IF p_matches IS NULL OR cardinality(p_matches) > 100 OR p_evidence_sha256 IS NULL
       OR length(p_evidence_sha256) <> 32
       OR EXISTS (SELECT 1 FROM unnest(p_matches) m
                  WHERE m !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') THEN
        RAISE EXCEPTION 'invalid reconciliation result' USING ERRCODE = 'WD001';
    END IF;
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'WD020';
    END IF;
    IF v_withdrawal.status <> 'PENDING_RECONCILIATION' OR v_withdrawal.provider_reference IS NOT NULL THEN
        RETURN v_withdrawal.status;
    END IF;
    v_free := ARRAY(SELECT DISTINCT m FROM unnest(p_matches) m
                    WHERE NOT EXISTS (SELECT 1 FROM payments.withdrawals o
                                      WHERE o.provider_id = v_withdrawal.provider_id
                                        AND o.environment = v_withdrawal.environment
                                        AND o.provider_reference = m));
    IF cardinality(v_free) = 1 THEN
        UPDATE payments.withdrawals w SET status = 'SUBMITTED', status_reason = 'RECONCILED_REFERENCE',
            provider_reference = v_free[1], next_check_at = clock_timestamp(), check_attempts = 0
        WHERE w.id = p_withdrawal;
        PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'IN_PROGRESS',
            'reconciled', v_free[1], p_evidence_sha256, 'STATUS_LOOKUP');
        PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_RECONCILED', p_withdrawal, NULL,
            jsonb_build_object('provider_reference', v_free[1]));
        RETURN 'SUBMITTED';
    ELSIF cardinality(v_free) > 1 THEN
        UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = 'AMBIGUOUS_PROVIDER_HISTORY'
        WHERE w.id = p_withdrawal;
        PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_HELD');
        RETURN 'UNDER_REVIEW';
    END IF;
    IF v_withdrawal.status_reason = 'PROVIDER_REFUSED'
       AND v_withdrawal.submitted_at <= clock_timestamp() - interval '10 minutes' THEN
        PERFORM withdrawals.release_not_executed(v_withdrawal, 'onswitch:refused-and-absent:' || p_withdrawal::text,
            p_evidence_sha256, 'PROVIDER_REFUSED');
        RETURN 'FAILED';
    END IF;
    IF v_withdrawal.submitted_at <= clock_timestamp() - interval '30 minutes' THEN
        UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = 'SUBMISSION_UNRESOLVED'
        WHERE w.id = p_withdrawal;
        PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_HELD');
        PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_HELD', p_withdrawal, 'SUBMISSION_UNRESOLVED', NULL);
        RETURN 'UNDER_REVIEW';
    END IF;
    PERFORM withdrawals.reschedule(p_withdrawal, 120);
    RETURN 'PENDING_RECONCILIATION';
END;
$$;

-- Network-fee estimates: what needs one, and recording it.
CREATE FUNCTION withdrawals.fee_estimate_targets()
RETURNS TABLE(asset_network_id uuid, provider_asset_code text, external_wallet_id text, reference_amount_minor text,
    accounting_precision smallint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT m.asset_network_id, m.provider_asset_code,
           (SELECT pw.external_wallet_id FROM custody.provider_wallets pw
            WHERE pw.provider_id = m.provider_id AND pw.environment = m.environment AND pw.status = 'CREATED'
            ORDER BY pw.completed_at DESC LIMIT 1),
           trunc(10::numeric ^ a.accounting_precision * 100)::text, a.accounting_precision
    FROM integrations.provider_assets m
    JOIN wallets.asset_networks an ON an.id = m.asset_network_id
    JOIN wallets.assets a ON a.id = an.asset_id
    WHERE m.environment = integrations.declared_environment() AND m.status = 'CATALOG_VERIFIED'
      AND EXISTS (SELECT 1 FROM payments.fee_schedules f
                  WHERE f.asset_id = an.asset_id AND f.network_fee_mode = 'PROVIDER_ESTIMATE' AND f.retired_at IS NULL
                    AND (f.network_id IS NULL OR f.network_id = an.network_id))
      AND NOT EXISTS (SELECT 1 FROM payments.network_fee_estimates e
                      WHERE e.asset_network_id = m.asset_network_id AND e.environment = m.environment
                        AND e.observed_at > clock_timestamp() - interval '5 minutes');
$$;

CREATE FUNCTION withdrawals.record_network_fee_estimate(p_asset_network uuid, p_fee_usd text, p_evidence_sha256 bytea)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_environment constant text := integrations.declared_environment();
    v_provider uuid;
    v_id uuid;
BEGIN
    IF p_fee_usd IS NULL OR p_fee_usd !~ '^[0-9]{1,12}(\.[0-9]{1,18})?$'
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32 THEN
        RAISE EXCEPTION 'invalid network fee estimate' USING ERRCODE = 'WD001';
    END IF;
    SELECT m.provider_id INTO v_provider FROM integrations.provider_assets m
    WHERE m.asset_network_id = p_asset_network AND m.environment = v_environment AND m.status = 'CATALOG_VERIFIED';
    IF v_provider IS NULL THEN
        RAISE EXCEPTION 'the provider asset mapping is not verified' USING ERRCODE = 'WD006';
    END IF;
    INSERT INTO payments.network_fee_estimates(provider_id, environment, asset_network_id, estimated_fee_usd,
        evidence_sha256)
    VALUES (v_provider, v_environment, p_asset_network, p_fee_usd::numeric, p_evidence_sha256)
    RETURNING id INTO v_id;
    RETURN v_id;
END;
$$;

---------------------------------------------------------------------------
-- Chain verifier (deypay_withdrawal_verifier): final chain evidence of the
-- exact transfer, settlement, and custody balance observations. It holds no
-- provider key.
---------------------------------------------------------------------------
CREATE FUNCTION withdrawals.chain_work(p_limit integer)
RETURNS TABLE(withdrawal_id uuid, network_code text, chain_family text, transaction_hash text, token_contract text,
    recipient text, amount_base_units text, source_address text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT w.id, n.code, n.chain_family, w.transaction_hash, an.token_contract::text, w.recipient,
           withdrawals.base_units(w.amount_minor, a.accounting_precision, an.token_decimals)::text,
           pw.addresses ->> upper(pn.provider_network_code)
    FROM payments.withdrawals w
    JOIN wallets.networks n ON n.id = w.network_id
    JOIN wallets.asset_networks an ON an.id = w.asset_network_id
    JOIN wallets.assets a ON a.id = w.asset_id
    JOIN custody.provider_wallets pw ON pw.id = w.provider_wallet_id
    LEFT JOIN integrations.provider_networks pn ON pn.provider_id = w.provider_id AND pn.network_id = w.network_id
        AND pn.retired_at IS NULL
    WHERE w.status = 'CONFIRMING' AND w.next_check_at <= clock_timestamp()
    ORDER BY w.next_check_at, w.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 50);
$$;

-- IMP-P10-010/011: records what the chain shows for the withdrawal's
-- transaction:
--   CONFIRMED  final, and it transfers exactly the amount of the token to the
--              recipient (p_transfer_index identifies that transfer): the
--              EXECUTED outcome is recorded and the reservation settled;
--              the provider's reported network cost is booked as expense
--   PENDING    included or seen but not final yet
--   FAILED     the transaction failed on chain
--   MISMATCH   final, but no matching transfer: never settled, reviewed
--   NOT_FOUND  the chain source does not have the transaction
CREATE FUNCTION withdrawals.record_chain_result(p_withdrawal uuid, p_result text, p_transfer_index text,
    p_block_reference text, p_evidence_reference text, p_evidence_sha256 bytea, p_observed_at timestamptz)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_family text;
    v_index text;
    v_instance text;
    v_settled uuid;
    v_fee_journal uuid;
    v_actual numeric;
    v_precision smallint;
BEGIN
    IF p_result IS NULL OR p_result NOT IN ('CONFIRMED','PENDING','FAILED','MISMATCH','NOT_FOUND')
       OR p_evidence_reference IS NULL OR NOT withdrawals.printable(p_evidence_reference, 512)
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32 OR p_observed_at IS NULL THEN
        RAISE EXCEPTION 'invalid chain result' USING ERRCODE = 'WD001';
    END IF;
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'WD020';
    END IF;
    IF v_withdrawal.status <> 'CONFIRMING' THEN
        RETURN v_withdrawal.status;
    END IF;
    IF p_result = 'PENDING' OR (p_result = 'NOT_FOUND'
                                AND v_withdrawal.provider_observed_at > clock_timestamp() - interval '1 hour') THEN
        PERFORM withdrawals.reschedule(p_withdrawal, 20 * (1 << least(v_withdrawal.check_attempts, 6)));
        RETURN 'CONFIRMING';
    END IF;
    IF p_result = 'FAILED' AND v_withdrawal.status_reason = 'PROVIDER_FAILED_WITH_HASH' THEN
        PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'FAILED',
            v_withdrawal.provider_status, v_withdrawal.provider_reference, p_evidence_sha256, 'STATUS_LOOKUP');
        SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal;
        PERFORM withdrawals.release_not_executed(v_withdrawal, p_evidence_reference, p_evidence_sha256,
            'CHAIN_TRANSACTION_FAILED');
        RETURN 'FAILED';
    END IF;
    IF p_result <> 'CONFIRMED' OR v_withdrawal.status_reason NOT IN ('PROVIDER_SUCCEEDED','OPERATOR_RECHECK') THEN
        UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW',
            status_reason = CASE p_result WHEN 'CONFIRMED' THEN 'PROVIDER_CHAIN_CONTRADICTION'
                WHEN 'FAILED' THEN 'PROVIDER_CHAIN_CONTRADICTION' WHEN 'MISMATCH' THEN 'CHAIN_TRANSFER_MISMATCH'
                ELSE 'CHAIN_TRANSACTION_MISSING' END
        WHERE w.id = p_withdrawal;
        PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_HELD');
        PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_HELD', p_withdrawal, p_result,
            jsonb_build_object('evidence_reference', p_evidence_reference));
        RETURN 'UNDER_REVIEW';
    END IF;
    SELECT n.chain_family INTO v_family FROM wallets.networks n WHERE n.id = v_withdrawal.network_id;
    v_index := withdrawals.canonical_transfer_index(v_family, p_transfer_index);
    IF v_index IS NULL OR p_block_reference IS NULL OR NOT withdrawals.printable(p_block_reference, 128) THEN
        RAISE EXCEPTION 'a confirmed transfer needs its index and block' USING ERRCODE = 'WD001';
    END IF;
    IF EXISTS (SELECT 1 FROM payments.deposits d WHERE d.network_id = v_withdrawal.network_id
               AND d.blockchain_tx_hash = v_withdrawal.transaction_hash AND d.transfer_index = v_index) THEN
        UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = 'CHAIN_TRANSFER_IS_A_DEPOSIT'
        WHERE w.id = p_withdrawal;
        RETURN 'UNDER_REVIEW';
    END IF;
    PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'SUCCEEDED',
        v_withdrawal.provider_status, v_withdrawal.provider_reference, p_evidence_sha256, 'STATUS_LOOKUP');
    PERFORM ledger.record_provider_outcome(v_withdrawal.reservation_id, 'EXECUTED',
        v_withdrawal.provider_operation_id, v_withdrawal.provider_reference, p_evidence_sha256, p_observed_at);
    v_instance := withdrawals.custody_instance(v_withdrawal.provider_id, v_withdrawal.network_id);
    v_settled := ledger.settle_withdrawal(v_withdrawal.reservation_id, 'withdrawal-settlement:' || p_withdrawal::text,
        v_instance, v_withdrawal.amount_minor::text,
        (v_withdrawal.network_fee_minor + v_withdrawal.service_fee_minor)::text, p_evidence_reference);
    -- The provider's actual cost in this token on this network, if reported.
    SELECT a.accounting_precision INTO v_precision FROM wallets.assets a WHERE a.id = v_withdrawal.asset_id;
    SELECT sum(ceil((f->>'amount')::numeric * (10::numeric ^ v_precision))) INTO v_actual
    FROM jsonb_array_elements(coalesce(v_withdrawal.provider_fee, '[]'::jsonb)) f
    WHERE f->>'id' = v_withdrawal.provider_asset_code AND (f->>'amount') ~ '^[0-9]{1,18}(\.[0-9]{1,18})?$';
    IF v_actual > 0 THEN
        -- The cost never blocks a verified settlement: when it cannot be
        -- booked (for example custody would go negative) it is left to
        -- reconciliation and audited.
        BEGIN
            v_fee_journal := ledger.record_withdrawal_network_cost('withdrawal-network-cost:' || p_withdrawal::text,
                v_withdrawal.asset_id, v_instance, v_actual::text, v_withdrawal.transaction_id);
        EXCEPTION WHEN SQLSTATE 'LE002' OR SQLSTATE 'LE008' OR SQLSTATE 'LE003' THEN
            v_fee_journal := NULL;
            PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_NETWORK_COST_UNBOOKED', p_withdrawal, SQLSTATE,
                jsonb_build_object('amount_minor', v_actual::text));
        END;
    END IF;
    UPDATE payments.withdrawals w SET status = 'COMPLETED', status_reason = 'SETTLED', transfer_index = v_index,
        chain_verified_at = clock_timestamp(), settlement_journal_id = v_settled, fee_journal_id = v_fee_journal,
        actual_network_fee_minor = v_actual, completed_at = clock_timestamp()
    WHERE w.id = p_withdrawal;
    PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_COMPLETED');
    PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_COMPLETED', p_withdrawal, NULL,
        jsonb_build_object('settlement_journal_id', v_settled, 'fee_journal_id', v_fee_journal,
            'block_reference', p_block_reference, 'evidence_reference', p_evidence_reference));
    RETURN 'COMPLETED';
END;
$$;

-- Custody balance observations: the addresses to read, and recording them.
CREATE FUNCTION withdrawals.custody_balance_targets(p_limit integer)
RETURNS TABLE(provider_wallet_id uuid, asset_network_id uuid, network_code text, chain_family text, address text,
    token_contract text, token_decimals smallint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT pw.id, an.id, n.code, n.chain_family, pw.addresses ->> upper(pn.provider_network_code),
           an.token_contract::text, an.token_decimals
    FROM custody.provider_wallets pw
    JOIN integrations.provider_networks pn ON pn.provider_id = pw.provider_id AND pn.retired_at IS NULL
    JOIN wallets.networks n ON n.id = pn.network_id
    JOIN wallets.asset_networks an ON an.network_id = n.id AND an.status = 'ENABLED'
    WHERE pw.status = 'CREATED' AND pw.environment = integrations.declared_environment()
      AND pw.addresses ? upper(pn.provider_network_code)
      AND NOT EXISTS (SELECT 1 FROM payments.custody_balance_observations o
                      WHERE o.provider_wallet_id = pw.id AND o.asset_network_id = an.id
                        AND o.observed_at > clock_timestamp() - interval '1 hour')
    ORDER BY pw.completed_at, an.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 200);
$$;

CREATE FUNCTION withdrawals.record_custody_balance(p_provider_wallet uuid, p_asset_network uuid,
    p_balance_base_units text, p_block_reference text, p_evidence_reference text, p_evidence_sha256 bytea,
    p_observed_at timestamptz) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_address text;
    v_id uuid;
BEGIN
    IF p_balance_base_units IS NULL OR p_balance_base_units !~ '^[0-9]{1,60}$'
       OR p_block_reference IS NULL OR NOT withdrawals.printable(p_block_reference, 128)
       OR p_evidence_reference IS NULL OR NOT withdrawals.printable(p_evidence_reference, 512)
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32 OR p_observed_at IS NULL THEN
        RAISE EXCEPTION 'invalid custody balance observation' USING ERRCODE = 'WD001';
    END IF;
    SELECT pw.addresses ->> upper(pn.provider_network_code) INTO v_address
    FROM custody.provider_wallets pw
    JOIN wallets.asset_networks an ON an.id = p_asset_network
    JOIN integrations.provider_networks pn ON pn.provider_id = pw.provider_id AND pn.network_id = an.network_id
        AND pn.retired_at IS NULL
    WHERE pw.id = p_provider_wallet AND pw.status = 'CREATED';
    IF v_address IS NULL THEN
        RAISE EXCEPTION 'unknown provider wallet address' USING ERRCODE = 'WD020';
    END IF;
    INSERT INTO payments.custody_balance_observations(provider_wallet_id, asset_network_id, address,
        balance_base_units, block_reference, evidence_reference, evidence_sha256, observed_at)
    VALUES (p_provider_wallet, p_asset_network, v_address, p_balance_base_units::numeric, p_block_reference,
        p_evidence_reference, p_evidence_sha256, p_observed_at)
    RETURNING id INTO v_id;
    RETURN v_id;
END;
$$;

---------------------------------------------------------------------------
-- Operators (deypay_ledger_controller, as the operator bound to the login)
---------------------------------------------------------------------------
-- Held, uncertain or slow withdrawals, oldest first.
CREATE FUNCTION withdrawals.review_queue(p_actor uuid)
RETURNS TABLE(withdrawal_id uuid, reference text, customer_id uuid, status text, status_reason text, asset text,
    network_code text, recipient text, amount_minor text, total_minor text, provider_reference text,
    provider_status text, transaction_hash text, submitted_before boolean, created_at timestamptz,
    updated_at timestamptz, open_resolution uuid)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
BEGIN
    PERFORM ledger.authenticated_operator(p_actor, 'WITHDRAWAL_REVIEW_REQUEST');
    RETURN QUERY
    SELECT w.id, t.public_reference, w.user_id, w.status, w.status_reason, a.symbol, n.code, w.recipient,
           w.amount_minor::text, w.total_minor::text, w.provider_reference, w.provider_status, w.transaction_hash,
           w.submitted_before, w.created_at, w.updated_at,
           (SELECT r.id FROM payments.withdrawal_resolutions r WHERE r.withdrawal_id = w.id AND r.status = 'OPEN')
    FROM payments.withdrawals w
    JOIN payments.transactions t ON t.id = w.transaction_id
    JOIN wallets.assets a ON a.id = w.asset_id
    JOIN wallets.networks n ON n.id = w.network_id
    WHERE w.status IN ('UNDER_REVIEW','PENDING_RECONCILIATION')
       OR (w.status IN ('RESERVED','SUBMITTED','CONFIRMING') AND w.updated_at < clock_timestamp() - interval '1 hour')
    ORDER BY w.created_at, w.id;
END;
$$;

-- Proposes a resolution; a second operator must approve it within an hour.
--   RESUME                    a held withdrawal never submitted returns to RESERVED
--   CANCEL                    a held withdrawal never submitted is cancelled and released
--   LINK_PROVIDER_REFERENCE   an uncertain submission is identified by the provider reference
--   NOT_EXECUTED              an uncertain or contradicted submission is established as not
--                             executed by recorded written evidence: released
--   RETURN_TO_RECONCILIATION  an uncertain submission goes back to automatic reconciliation
--   RECHECK_CHAIN             a held transaction with a provider reference and hash is checked
--                             on chain again; only final chain evidence can settle it
CREATE FUNCTION withdrawals.request_resolution(p_withdrawal uuid, p_resolution text, p_provider_reference text,
    p_evidence_reference text, p_evidence_sha256 bytea, p_reason text, p_actor uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_actor uuid := ledger.authenticated_operator(p_actor, 'WITHDRAWAL_REVIEW_REQUEST');
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_id uuid;
BEGIN
    IF p_reason IS NULL OR NOT withdrawals.printable(p_reason, 1000) THEN
        RAISE EXCEPTION 'a reason is required' USING ERRCODE = 'WD001';
    END IF;
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown withdrawal' USING ERRCODE = 'WD020';
    END IF;
    IF NOT ((p_resolution IN ('RESUME','CANCEL') AND v_withdrawal.status = 'UNDER_REVIEW'
             AND NOT v_withdrawal.submitted_before)
            OR (p_resolution IN ('LINK_PROVIDER_REFERENCE','RETURN_TO_RECONCILIATION')
                AND v_withdrawal.status IN ('UNDER_REVIEW','PENDING_RECONCILIATION') AND v_withdrawal.submitted_before
                AND v_withdrawal.provider_reference IS NULL)
            OR (p_resolution = 'NOT_EXECUTED' AND v_withdrawal.submitted_before
                AND v_withdrawal.status IN ('UNDER_REVIEW','PENDING_RECONCILIATION'))
            OR (p_resolution = 'RECHECK_CHAIN' AND v_withdrawal.status = 'UNDER_REVIEW'
                AND v_withdrawal.transaction_hash IS NOT NULL AND v_withdrawal.provider_reference IS NOT NULL)) THEN
        RAISE EXCEPTION 'this resolution does not apply to the withdrawal now' USING ERRCODE = 'WD019';
    END IF;
    UPDATE payments.withdrawal_resolutions r SET status = 'EXPIRED', decided_at = clock_timestamp()
    WHERE r.withdrawal_id = p_withdrawal AND r.status = 'OPEN' AND r.expires_at <= clock_timestamp();
    INSERT INTO payments.withdrawal_resolutions(withdrawal_id, resolution, provider_reference, evidence_reference,
        evidence_sha256, reason, withdrawal_status, requested_by, expires_at)
    VALUES (p_withdrawal, p_resolution, p_provider_reference, p_evidence_reference, p_evidence_sha256, p_reason,
        v_withdrawal.status, v_actor, clock_timestamp() + interval '1 hour')
    RETURNING id INTO v_id;
    PERFORM withdrawals.audit('ADMIN', v_actor, 'WITHDRAWAL_RESOLUTION_REQUESTED', p_withdrawal, p_reason,
        jsonb_build_object('resolution', p_resolution, 'resolution_id', v_id));
    RETURN v_id;
END;
$$;

-- Approves (and executes) or rejects another operator's proposal. The
-- withdrawal must still be in the state the proposal was made for.
CREATE FUNCTION withdrawals.decide_resolution(p_resolution uuid, p_approve boolean, p_actor uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_actor uuid := ledger.authenticated_operator(p_actor, 'WITHDRAWAL_REVIEW_APPROVE');
    v_proposal payments.withdrawal_resolutions%ROWTYPE;
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_released record;
BEGIN
    SELECT * INTO v_proposal FROM payments.withdrawal_resolutions r WHERE r.id = p_resolution;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown resolution' USING ERRCODE = 'WD020';
    END IF;
    -- Withdrawal first, then its resolution (the order of every withdrawal change).
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = v_proposal.withdrawal_id FOR UPDATE;
    SELECT * INTO v_proposal FROM payments.withdrawal_resolutions r WHERE r.id = p_resolution FOR UPDATE;
    IF v_proposal.status <> 'OPEN' OR v_proposal.expires_at <= clock_timestamp() THEN
        RAISE EXCEPTION 'this resolution is no longer open' USING ERRCODE = 'WD019';
    END IF;
    IF v_proposal.requested_by = v_actor THEN
        RAISE EXCEPTION 'another operator must decide this resolution' USING ERRCODE = 'LE016';
    END IF;
    IF v_withdrawal.status <> v_proposal.withdrawal_status THEN
        RAISE EXCEPTION 'the withdrawal changed since the resolution was proposed' USING ERRCODE = 'WD019';
    END IF;
    UPDATE payments.withdrawal_resolutions r SET status = CASE WHEN p_approve THEN 'EXECUTED' ELSE 'REJECTED' END,
        decided_by = v_actor, decided_at = clock_timestamp()
    WHERE r.id = p_resolution;
    PERFORM withdrawals.audit('ADMIN', v_actor,
        CASE WHEN p_approve THEN 'WITHDRAWAL_RESOLUTION_APPROVED' ELSE 'WITHDRAWAL_RESOLUTION_REJECTED' END,
        v_withdrawal.id, v_proposal.reason, jsonb_build_object('resolution', v_proposal.resolution,
            'resolution_id', p_resolution, 'requested_by', v_proposal.requested_by));
    IF NOT p_approve THEN
        RETURN 'REJECTED';
    END IF;
    IF v_proposal.resolution = 'RESUME' THEN
        UPDATE payments.withdrawals w SET status = 'RESERVED', status_reason = 'OPERATOR_RESUMED',
            next_check_at = clock_timestamp(), check_attempts = 0
        WHERE w.id = v_withdrawal.id;
    ELSIF v_proposal.resolution = 'CANCEL' THEN
        SELECT * INTO v_released FROM ledger.release_reservation(v_withdrawal.reservation_id,
            'withdrawal-cancel:' || v_withdrawal.id::text, 'WITHDRAWAL_CANCELLATION', v_withdrawal.total_minor::text,
            'PERMITTED_CANCELLATION', 'operator-resolution:' || p_resolution::text, 'SYSTEM', NULL, NULL);
        UPDATE payments.withdrawals w SET status = 'CANCELLED', status_reason = 'OPERATOR_CANCELLED',
            release_journal_id = v_released.journal_id, completed_at = clock_timestamp()
        WHERE w.id = v_withdrawal.id;
        PERFORM withdrawals.publish(v_withdrawal.id, 'WITHDRAWAL_CANCELLED');
    ELSIF v_proposal.resolution = 'LINK_PROVIDER_REFERENCE' THEN
        UPDATE payments.withdrawals w SET status = 'SUBMITTED', status_reason = 'OPERATOR_LINKED_REFERENCE',
            provider_reference = v_proposal.provider_reference, next_check_at = clock_timestamp(), check_attempts = 0
        WHERE w.id = v_withdrawal.id;
    ELSIF v_proposal.resolution = 'RECHECK_CHAIN' THEN
        UPDATE payments.withdrawals w SET status = 'CONFIRMING', status_reason = 'OPERATOR_RECHECK',
            next_check_at = clock_timestamp(), check_attempts = 0
        WHERE w.id = v_withdrawal.id;
    ELSIF v_proposal.resolution = 'RETURN_TO_RECONCILIATION' THEN
        UPDATE payments.withdrawals w SET status = 'PENDING_RECONCILIATION', status_reason = 'OPERATOR_RETURNED',
            next_check_at = clock_timestamp(), check_attempts = 0
        WHERE w.id = v_withdrawal.id;
    ELSE
        PERFORM withdrawals.release_not_executed(v_withdrawal, v_proposal.evidence_reference,
            v_proposal.evidence_sha256, 'OPERATOR_NOT_EXECUTED');
    END IF;
    RETURN v_proposal.resolution;
END;
$$;

---------------------------------------------------------------------------
-- IMP-P10-012: withdrawal and custody reconciliation (operator runs;
-- owned by deypay_ledger_owner like every operations routine)
---------------------------------------------------------------------------
-- Records, within the operator's run:
--   * every withdrawal completed in the period against its settlement journal
--     (the reserved total consumed, custody credited with the amount);
--   * WITHDRAWAL_SETTLED journals in the period that no withdrawal records;
--   * withdrawals under review, pending reconciliation, or older than
--     p_stale_after while still in progress.
CREATE FUNCTION operations.reconcile_withdrawals(p_run uuid, p_stale_after interval) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    run operations.reconciliation_runs%ROWTYPE := operations.running(p_run);
    item record;
    outcome text;
    found_count integer := 0;
BEGIN
    IF p_stale_after IS NULL OR p_stale_after < interval '0' THEN
        RAISE EXCEPTION 'a non-negative staleness threshold is required' USING ERRCODE = 'LE006';
    END IF;
    FOR item IN
        SELECT w.id, w.asset_id, w.amount_minor, w.total_minor, j.id AS journal, j.event_type,
               (SELECT sum(e.amount_minor) FROM ledger.entries e JOIN ledger.accounts a ON a.id = e.account_id
                WHERE e.journal_id = j.id AND e.direction = 'DEBIT' AND a.owner_type = 'CUSTOMER') AS debited,
               (SELECT sum(e.amount_minor) FROM ledger.entries e JOIN ledger.accounts a ON a.id = e.account_id
                WHERE e.journal_id = j.id AND e.direction = 'CREDIT' AND a.chart_code IN ('1100','1110')) AS custody
        FROM payments.withdrawals w
        LEFT JOIN ledger.journals j ON j.id = w.settlement_journal_id
        WHERE w.completed_at >= run.period_start AND w.completed_at < run.period_end AND w.status = 'COMPLETED'
        ORDER BY w.completed_at, w.id
    LOOP
        outcome := CASE WHEN item.journal IS NULL OR item.event_type <> 'WITHDRAWAL_SETTLED' THEN 'INTEGRITY_VIOLATION'
                        WHEN item.debited IS DISTINCT FROM item.total_minor
                             OR item.custody IS DISTINCT FROM item.amount_minor THEN 'AMOUNT_MISMATCH'
                        ELSE 'MATCHED' END;
        PERFORM operations.record_item(run.id, outcome,
            CASE outcome WHEN 'MATCHED' THEN NULL WHEN 'AMOUNT_MISMATCH' THEN 'WITHDRAWAL_SETTLEMENT_AMOUNT'
                         ELSE 'WITHDRAWAL_SETTLEMENT_JOURNAL' END,
            'CRITICAL', NULL, item.journal, 'withdrawal:' || item.id::text, NULL, now(), item.asset_id, item.debited,
            item.total_minor, jsonb_build_object('check', 'WITHDRAWAL_SETTLEMENT', 'withdrawal_id', item.id));
        IF outcome <> 'MATCHED' THEN
            found_count := found_count + 1;
        END IF;
    END LOOP;
    FOR item IN
        SELECT j.id AS journal, ev.economic_event_key
        FROM ledger.journals j JOIN ledger.accounting_events ev ON ev.id = j.accounting_event_id
        WHERE j.event_type = 'WITHDRAWAL_SETTLED' AND j.posted_at >= run.period_start AND j.posted_at < run.period_end
          AND NOT EXISTS (SELECT FROM payments.withdrawals w WHERE w.settlement_journal_id = j.id)
        ORDER BY j.posting_sequence
    LOOP
        PERFORM operations.record_item(run.id, 'MISSING_INTERNAL', 'SETTLEMENT_WITHOUT_WITHDRAWAL', 'CRITICAL', NULL,
            item.journal, item.economic_event_key, NULL, now(), NULL, NULL, NULL,
            jsonb_build_object('check', 'WITHDRAWAL_SETTLEMENT'));
        found_count := found_count + 1;
    END LOOP;
    FOR item IN
        SELECT w.id, w.status, w.status_reason, w.asset_id, w.total_minor, w.created_at, w.provider_reference
        FROM payments.withdrawals w
        WHERE w.status IN ('UNDER_REVIEW','PENDING_RECONCILIATION')
           OR (w.status IN ('RESERVED','SUBMITTING','SUBMITTED','CONFIRMING') AND w.created_at <= now() - p_stale_after)
        ORDER BY w.created_at, w.id
    LOOP
        PERFORM operations.record_item(run.id, 'MISSING_EXTERNAL',
            CASE item.status WHEN 'UNDER_REVIEW' THEN 'WITHDRAWAL_UNDER_REVIEW'
                             WHEN 'PENDING_RECONCILIATION' THEN 'WITHDRAWAL_OUTCOME_UNKNOWN'
                             ELSE 'WITHDRAWAL_STALLED' END,
            CASE item.status WHEN 'PENDING_RECONCILIATION' THEN 'CRITICAL' WHEN 'UNDER_REVIEW' THEN 'HIGH'
                             ELSE 'MEDIUM' END,
            NULL, NULL, 'withdrawal:' || item.id::text, NULL, item.created_at, item.asset_id, NULL, item.total_minor,
            jsonb_build_object('check', 'WITHDRAWAL_PROGRESS', 'withdrawal_id', item.id, 'status', item.status,
                'status_reason', item.status_reason, 'provider_reference', item.provider_reference));
        found_count := found_count + 1;
    END LOOP;
    RETURN found_count;
END;
$$;

-- Custody backing: for each provider network and token, the latest on-chain
-- balances of DEYPAY's provider wallets (each observed within p_max_age)
-- against the ledger custody account `<provider>.<network>`. Missing or stale
-- observations are discrepancies, never assumed zero.
CREATE FUNCTION operations.reconcile_custody_balances(p_run uuid, p_max_age interval) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    run operations.reconciliation_runs%ROWTYPE := operations.running(p_run);
    item record;
    found_count integer := 0;
    outcome text;
BEGIN
    IF p_max_age IS NULL OR p_max_age <= interval '0' THEN
        RAISE EXCEPTION 'a positive observation age is required' USING ERRCODE = 'LE006';
    END IF;
    FOR item IN
        WITH targets AS (
            SELECT pw.id AS wallet, pw.provider_id, an.id AS asset_network, an.asset_id, an.network_id,
                   an.token_decimals, s.accounting_precision, s.symbol
            FROM custody.provider_wallets pw
            JOIN integrations.provider_networks pn ON pn.provider_id = pw.provider_id AND pn.retired_at IS NULL
            JOIN wallets.asset_networks an ON an.network_id = pn.network_id AND an.status = 'ENABLED'
            JOIN wallets.assets s ON s.id = an.asset_id
            WHERE pw.status = 'CREATED'),
        latest AS (
            SELECT t.*, o.balance_base_units, o.observed_at
            FROM targets t
            LEFT JOIN LATERAL (SELECT b.balance_base_units, b.observed_at FROM payments.custody_balance_observations b
                               WHERE b.provider_wallet_id = t.wallet AND b.asset_network_id = t.asset_network
                               ORDER BY b.observed_at DESC LIMIT 1) o ON true)
        SELECT l.provider_id, l.network_id, l.asset_id, l.symbol,
               count(*) AS wallets,
               count(*) FILTER (WHERE l.observed_at IS NULL OR l.observed_at < now() - p_max_age) AS stale,
               sum(l.balance_base_units / (10::numeric ^ (l.token_decimals - l.accounting_precision))) AS observed,
               (SELECT b.balance_minor FROM ledger.accounts a JOIN ledger.balances b ON b.account_id = a.id
                WHERE a.owner_type = 'PLATFORM' AND a.asset_id = l.asset_id
                  AND a.chart_code = CASE l.symbol WHEN 'USDC' THEN '1100' WHEN 'USDT' THEN '1110' END
                  AND a.instance_key = (SELECT lower(p.provider_code) || '.' || n.code
                                        FROM integrations.providers p, wallets.networks n
                                        WHERE p.id = l.provider_id AND n.id = l.network_id)) AS ledger_balance,
               (SELECT a.id FROM ledger.accounts a
                WHERE a.owner_type = 'PLATFORM' AND a.asset_id = l.asset_id
                  AND a.chart_code = CASE l.symbol WHEN 'USDC' THEN '1100' WHEN 'USDT' THEN '1110' END
                  AND a.instance_key = (SELECT lower(p.provider_code) || '.' || n.code
                                        FROM integrations.providers p, wallets.networks n
                                        WHERE p.id = l.provider_id AND n.id = l.network_id)) AS account
        FROM latest l
        GROUP BY l.provider_id, l.network_id, l.asset_id, l.symbol
    LOOP
        outcome := CASE WHEN item.stale > 0 THEN 'MISSING_EXTERNAL'
                        WHEN item.ledger_balance IS NULL THEN 'MISSING_INTERNAL'
                        WHEN item.observed < item.ledger_balance THEN 'SHORTFALL'
                        WHEN item.observed > item.ledger_balance THEN 'SURPLUS'
                        ELSE 'MATCHED' END;
        PERFORM operations.record_item(run.id, outcome,
            CASE outcome WHEN 'MATCHED' THEN NULL WHEN 'MISSING_EXTERNAL' THEN 'CUSTODY_OBSERVATION_STALE'
                         WHEN 'MISSING_INTERNAL' THEN 'CUSTODY_ACCOUNT_MISSING' WHEN 'SHORTFALL' THEN 'CUSTODY_SHORTFALL'
                         ELSE 'CUSTODY_SURPLUS' END,
            CASE outcome WHEN 'SHORTFALL' THEN 'CRITICAL' WHEN 'SURPLUS' THEN 'MEDIUM' ELSE 'HIGH' END,
            item.account, NULL, 'custody:' || item.provider_id::text || ':' || item.network_id::text, NULL, now(),
            item.asset_id, CASE WHEN item.stale = 0 THEN trunc(item.observed) END, item.ledger_balance,
            jsonb_build_object('check', 'CUSTODY_BACKING', 'network_id', item.network_id, 'wallets', item.wallets,
                'stale_observations', item.stale));
        IF outcome <> 'MATCHED' THEN
            found_count := found_count + 1;
        END IF;
    END LOOP;
    RETURN found_count;
END;
$$;

REVOKE ALL ON FUNCTION
    integrations.schedule_provider_status_check(uuid,integer),
    ledger.withdrawal_accounts(uuid,text),
    ledger.settle_withdrawal(uuid,text,text,text,text,text),
    ledger.parse_amount_or_zero(text),
    ledger.record_withdrawal_network_cost(text,uuid,text,text,uuid),
    wallets.lock_wallet_for_spending(uuid,uuid),
    custody.lock_provider_execution(uuid,uuid,uuid),
    operations.reconcile_withdrawals(uuid,interval),
    operations.reconcile_custody_balances(uuid,interval)
FROM PUBLIC;
-- Withdrawal functions are granted explicitly by
-- infrastructure/postgres/withdrawal-grants.psql.
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA withdrawals FROM PUBLIC;
