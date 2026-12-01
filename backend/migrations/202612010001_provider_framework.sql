-- Phase 8 provider integration framework (IMP-P8-001–012). Forward-only.
--
-- Extends the Phase 2 integration tables in place instead of adding parallel
-- ones: provider operations gain an enforced lifecycle, correlation identities
-- and recovery metadata; verified webhooks gain a minimized inbox record and a
-- durable processing job in integrations.jobs. Nothing here approves or
-- enables a provider or a capability, and nothing here writes to the ledger.
-- Function ownership and grants are in infrastructure/postgres/provider-roles.psql
-- and provider-grants.psql.

---------------------------------------------------------------------------
-- Provider environment of this database
---------------------------------------------------------------------------
-- Sandbox and production use separate databases. The database administrator
-- declares once which one this is. Every provider function refuses to work
-- until it is declared, and refuses callers configured for the other one, so a
-- sandbox process can never resolve production records (or the reverse).
CREATE TABLE integrations.provider_environment (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    declared_by text NOT NULL DEFAULT session_user,
    declared_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER immutable_provider_environment BEFORE UPDATE OR DELETE OR TRUNCATE
    ON integrations.provider_environment FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

CREATE FUNCTION integrations.declared_environment() RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_declared text;
BEGIN
    SELECT e.environment INTO v_declared FROM integrations.provider_environment e;
    IF v_declared IS NULL THEN
        RAISE EXCEPTION 'the provider environment of this database has not been declared' USING ERRCODE = 'PV001';
    END IF;
    RETURN v_declared;
END;
$$;

CREATE FUNCTION integrations.require_environment(p_environment text) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_declared constant text := integrations.declared_environment();
BEGIN
    IF p_environment IS DISTINCT FROM v_declared THEN
        RAISE EXCEPTION 'a % caller cannot use this % database', p_environment, v_declared USING ERRCODE = 'PV002';
    END IF;
    RETURN v_declared;
END;
$$;

-- Owner decision of 2026-11-29 (DECISIONS: OnSwitch-first and real-sandbox
-- integration): OnSwitch is the first intended infrastructure provider. It is
-- registered as a candidate only: not approved, not enabled, no capability.
INSERT INTO integrations.providers(provider_code, provider_name, provider_type, enabled)
VALUES ('ONSWITCH', 'OnSwitch', 'INFRASTRUCTURE', false)
ON CONFLICT (provider_code) DO NOTHING;

---------------------------------------------------------------------------
-- IMP-P8-003/006/007: provider operation lifecycle, correlation and recovery
---------------------------------------------------------------------------
-- id is DEYPAY's operation identifier and idempotency_reference its internal
-- idempotency key (both Phase 2). provider_request_reference is the reference
-- DEYPAY sends to the provider, external_reference the provider's own
-- identifier and correlation_id the trace identifier in DEYPAY logs. Once
-- recorded, none of them ever changes.
ALTER TABLE integrations.provider_operations
    ADD COLUMN correlation_id uuid NOT NULL DEFAULT gen_random_uuid(),
    ADD COLUMN provider_request_reference varchar(512),
    ADD COLUMN asset_id uuid REFERENCES wallets.assets,
    ADD COLUMN network_id uuid REFERENCES wallets.networks,
    ADD COLUMN transition_cause text NOT NULL DEFAULT 'CREATION',
    ADD COLUMN submission_attempts integer NOT NULL DEFAULT 0,
    ADD COLUMN lease_token uuid,
    ADD COLUMN locked_until timestamptz,
    ADD COLUMN observed_status varchar(64),
    ADD COLUMN observed_at timestamptz,
    ADD COLUMN evidence_sha256 bytea,
    ADD COLUMN review_reason text,
    ADD COLUMN terminal_at timestamptz,
    ADD CONSTRAINT provider_operation_status CHECK (status IN ('CREATED','VALIDATED','READY','SUBMITTING',
        'SUBMITTED','PENDING','UNKNOWN','CONFIRMED','FAILED','REJECTED')),
    ADD CONSTRAINT provider_operation_type_format CHECK (operation_type ~ '^[A-Z][A-Z0-9_]{2,63}$'),
    ADD CONSTRAINT provider_request_reference_format CHECK (provider_request_reference IS NULL
        OR provider_request_reference ~ '^[!-~]+$'),
    ADD CONSTRAINT provider_last_error_format CHECK (last_error_code IS NULL OR last_error_code ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    ADD CONSTRAINT provider_transition_cause CHECK (transition_cause IN ('CREATION','VALIDATION','RELEASE',
        'CANCELLATION','DISPATCH','SUBMISSION','LEASE_EXPIRY','STATUS_LOOKUP','WEBHOOK')),
    ADD CONSTRAINT provider_submission_attempts CHECK (submission_attempts BETWEEN 0 AND 5),
    ADD CONSTRAINT provider_submission_lease CHECK ((status = 'SUBMITTING') = (lease_token IS NOT NULL)
        AND (lease_token IS NULL) = (locked_until IS NULL)),
    ADD CONSTRAINT provider_observed_status_format CHECK (observed_status IS NULL
        OR observed_status ~ '^[A-Za-z0-9_ -]{1,64}$'),
    ADD CONSTRAINT provider_evidence_digest CHECK (evidence_sha256 IS NULL OR length(evidence_sha256) = 32),
    ADD CONSTRAINT provider_review_reason CHECK (review_reason IS NULL OR review_reason IN ('CONTRADICTION',
        'REVERSAL','INDETERMINATE_STATUS','UNEXPECTED_OBSERVATION','REFERENCE_MISMATCH','STATUS_UNRESOLVED',
        'STATUS_LOOKUP_UNSUPPORTED')),
    ADD CONSTRAINT provider_operation_terminal CHECK ((status IN ('CONFIRMED','FAILED','REJECTED')) = (terminal_at IS NOT NULL));
-- One provider operation per reference in each direction: a provider that
-- returns one reference for two DEYPAY operations is refused, not merged.
CREATE UNIQUE INDEX provider_operations_request_reference
    ON integrations.provider_operations(provider_id, provider_account_scope, provider_request_reference)
    WHERE provider_request_reference IS NOT NULL;
CREATE UNIQUE INDEX provider_operations_external_reference
    ON integrations.provider_operations(provider_id, provider_account_scope, external_reference)
    WHERE external_reference IS NOT NULL;
CREATE INDEX provider_operations_leases ON integrations.provider_operations(locked_until) WHERE status = 'SUBMITTING';
CREATE INDEX provider_operations_review ON integrations.provider_operations(provider_id, updated_at)
    WHERE review_reason IS NOT NULL;

-- Append-only history: every status change and every review flag.
CREATE TABLE integrations.provider_operation_transitions (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    provider_operation_id uuid NOT NULL REFERENCES integrations.provider_operations,
    previous_status text,
    new_status text NOT NULL,
    cause text NOT NULL CHECK (cause IN ('CREATION','VALIDATION','RELEASE','CANCELLATION','DISPATCH',
        'SUBMISSION','LEASE_EXPIRY','STATUS_LOOKUP','WEBHOOK')),
    error_code text CHECK (error_code IS NULL OR error_code ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    observed_status varchar(64),
    evidence_sha256 bytea CHECK (evidence_sha256 IS NULL OR length(evidence_sha256) = 32),
    database_login text NOT NULL DEFAULT session_user,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX provider_operation_transitions_operation
    ON integrations.provider_operation_transitions(provider_operation_id, id);
CREATE TRIGGER immutable_provider_operation_transitions BEFORE UPDATE OR DELETE OR TRUNCATE
    ON integrations.provider_operation_transitions FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- The lifecycle (mirrors deypay_domain::provider::OperationState::allows; a
-- PostgreSQL test compares both over every pair). Terminal states have no exit.
-- SUBMITTING returns to READY only when the provider certainly did not receive
-- the request; an outcome that may have reached the provider becomes UNKNOWN
-- and is resolved by lookup, never by a second submission.
CREATE FUNCTION integrations.provider_transition_allowed(p_from text, p_to text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT (p_from, p_to) IN (
        ('CREATED','VALIDATED'),
        ('VALIDATED','READY'), ('VALIDATED','REJECTED'),
        ('READY','SUBMITTING'), ('READY','REJECTED'),
        ('SUBMITTING','READY'), ('SUBMITTING','SUBMITTED'), ('SUBMITTING','PENDING'), ('SUBMITTING','UNKNOWN'),
        ('SUBMITTING','CONFIRMED'), ('SUBMITTING','FAILED'), ('SUBMITTING','REJECTED'),
        ('SUBMITTED','PENDING'), ('SUBMITTED','CONFIRMED'), ('SUBMITTED','FAILED'),
        ('PENDING','CONFIRMED'), ('PENDING','FAILED'),
        ('UNKNOWN','SUBMITTED'), ('UNKNOWN','PENDING'), ('UNKNOWN','CONFIRMED'), ('UNKNOWN','FAILED'))
$$;

-- What a provider observation does (mirrors deypay_domain::provider::decide).
-- next_status is NULL when the state stays; review_reason flags the operation
-- without changing it; deferred asks to observe again once it is no longer in
-- flight. Weaker or contradicting information never replaces what is recorded.
CREATE FUNCTION integrations.provider_observation_decision(p_status text, p_observation text,
    OUT next_status text, OUT review_reason text, OUT deferred boolean)
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    deferred := false;
    IF p_observation IS NULL OR p_observation NOT IN ('IN_PROGRESS','SUCCEEDED','FAILED','REVERSED',
            'INDETERMINATE','NOT_FOUND') THEN
        RAISE EXCEPTION 'unknown provider observation %', p_observation USING ERRCODE = 'PV003';
    END IF;
    IF p_status = 'SUBMITTING' THEN
        deferred := true;
    ELSIF p_status IN ('CREATED','VALIDATED','READY') THEN
        IF p_observation <> 'NOT_FOUND' THEN
            review_reason := 'UNEXPECTED_OBSERVATION';
        END IF;
    ELSIF p_status IN ('SUBMITTED','PENDING','UNKNOWN') THEN
        CASE p_observation
            WHEN 'IN_PROGRESS' THEN
                next_status := CASE WHEN p_status = 'PENDING' THEN NULL ELSE 'PENDING' END;
            WHEN 'SUCCEEDED' THEN next_status := 'CONFIRMED';
            WHEN 'FAILED' THEN next_status := 'FAILED';
            WHEN 'REVERSED' THEN review_reason := 'REVERSAL';
            WHEN 'INDETERMINATE' THEN review_reason := 'INDETERMINATE_STATUS';
            ELSE NULL; -- NOT_FOUND is weaker than anything already recorded
        END CASE;
    ELSIF p_status = 'CONFIRMED' THEN
        CASE p_observation
            WHEN 'FAILED' THEN review_reason := 'CONTRADICTION';
            WHEN 'REVERSED' THEN review_reason := 'REVERSAL';
            WHEN 'INDETERMINATE' THEN review_reason := 'INDETERMINATE_STATUS';
            ELSE NULL; -- consistent, stale or weaker
        END CASE;
    ELSIF p_status = 'FAILED' THEN
        CASE p_observation
            WHEN 'SUCCEEDED' THEN review_reason := 'CONTRADICTION';
            WHEN 'REVERSED' THEN review_reason := 'REVERSAL';
            WHEN 'INDETERMINATE' THEN review_reason := 'INDETERMINATE_STATUS';
            ELSE NULL;
        END CASE;
    ELSIF p_status = 'REJECTED' THEN
        IF p_observation <> 'NOT_FOUND' THEN
            review_reason := 'CONTRADICTION';
        END IF;
    ELSE
        RAISE EXCEPTION 'unknown provider operation status %', p_status USING ERRCODE = 'PV003';
    END IF;
END;
$$;

CREATE FUNCTION integrations.guard_provider_operation() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF (NEW.correlation_id, NEW.asset_id, NEW.network_id) IS DISTINCT FROM (OLD.correlation_id, OLD.asset_id, OLD.network_id)
       OR (OLD.provider_request_reference IS NOT NULL
           AND NEW.provider_request_reference IS DISTINCT FROM OLD.provider_request_reference)
       OR (OLD.external_reference IS NOT NULL AND NEW.external_reference IS DISTINCT FROM OLD.external_reference) THEN
        RAISE EXCEPTION 'provider operation references are immutable once recorded' USING ERRCODE = '55000';
    END IF;
    IF OLD.review_reason IS NOT NULL AND NEW.review_reason IS DISTINCT FROM OLD.review_reason THEN
        RAISE EXCEPTION 'a provider operation review flag is kept until an operator review resolves it'
            USING ERRCODE = '55000';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status THEN
        IF NOT coalesce(integrations.provider_transition_allowed(OLD.status, NEW.status), false) THEN
            RAISE EXCEPTION 'provider operation cannot move from % to %', OLD.status, NEW.status USING ERRCODE = 'PV010';
        END IF;
        NEW.terminal_at := CASE WHEN NEW.status IN ('CONFIRMED','FAILED','REJECTED') THEN clock_timestamp() END;
    END IF;
    IF NEW.status <> 'SUBMITTING' THEN
        NEW.lease_token := NULL;
        NEW.locked_until := NULL;
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_provider_operation BEFORE UPDATE ON integrations.provider_operations
    FOR EACH ROW EXECUTE FUNCTION integrations.guard_provider_operation();

CREATE FUNCTION integrations.record_provider_operation_transition() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO integrations.provider_operation_transitions(provider_operation_id, previous_status, new_status,
            cause, error_code, observed_status, evidence_sha256)
        VALUES (NEW.id, NULL, NEW.status, NEW.transition_cause, NEW.last_error_code, NEW.observed_status,
            NEW.evidence_sha256);
    ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
        INSERT INTO integrations.provider_operation_transitions(provider_operation_id, previous_status, new_status,
            cause, error_code, observed_status, evidence_sha256)
        VALUES (NEW.id, OLD.status, NEW.status, NEW.transition_cause, NEW.last_error_code, NEW.observed_status,
            NEW.evidence_sha256);
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER record_provider_operation_transition AFTER INSERT OR UPDATE ON integrations.provider_operations
    FOR EACH ROW EXECUTE FUNCTION integrations.record_provider_operation_transition();

-- Flags an operation for review without changing its state, keeping the first
-- reason, and records the observation that caused it.
CREATE FUNCTION integrations.flag_provider_operation(p_operation uuid, p_reason text, p_cause text,
    p_observed_status text, p_evidence bytea) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_status text;
    v_flagged text;
BEGIN
    SELECT o.status, o.review_reason INTO v_status, v_flagged
    FROM integrations.provider_operations o WHERE o.id = p_operation FOR UPDATE;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    IF v_flagged IS NULL THEN
        UPDATE integrations.provider_operations o SET review_reason = p_reason WHERE o.id = p_operation;
    END IF;
    INSERT INTO integrations.provider_operation_transitions(provider_operation_id, previous_status, new_status,
        cause, error_code, observed_status, evidence_sha256)
    VALUES (p_operation, v_status, v_status, p_cause, p_reason, p_observed_status, p_evidence);
END;
$$;

-- Arms the operation's status check, or re-arms a finished one. A check that
-- is queued or running keeps its schedule. This never waits for a job row a
-- worker holds (it may itself be waiting for the operation's row), so a
-- webhook and a status check of one operation cannot deadlock.
CREATE FUNCTION integrations.schedule_provider_status_check(p_operation uuid, p_delay_seconds integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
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
-- IMP-P8-001: capability eligibility and restriction-first provider selection
---------------------------------------------------------------------------
-- Generalizes the Phase 6 precedence to every service and to the declared
-- environment. Only rows without corridor or country scope apply here.
--   UNSUPPORTED            an applicable row says UNSUPPORTED (permanent)
--   RESTRICTED             an applicable row is not operational (temporary)
--   PROVIDER_UNAVAILABLE   the provider is suspended or retired, or, in
--                          production, not APPROVED and enabled
--   NOT_ENABLED            no row, or the most specific rows are not all enabled
--                          for this environment (production: PRODUCTION_ENABLED
--                          and approved; sandbox: any evidenced stage)
--   ENABLED                otherwise
CREATE FUNCTION integrations.capability_decision(p_provider uuid, p_service text, p_asset uuid, p_network uuid)
RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_environment constant text := integrations.declared_environment();
    v_lifecycle text;
    v_enabled boolean;
    v_deciding integer;
BEGIN
    SELECT p.lifecycle_status, p.enabled INTO v_lifecycle, v_enabled
    FROM integrations.providers p WHERE p.id = p_provider;
    IF NOT FOUND OR v_lifecycle IN ('SUSPENDED','RETIRED')
       OR (v_environment = 'production' AND NOT (v_enabled AND v_lifecycle = 'APPROVED')) THEN
        RETURN 'PROVIDER_UNAVAILABLE';
    END IF;
    IF EXISTS (SELECT FROM integrations.provider_capabilities c
               WHERE c.provider_id = p_provider AND c.service = p_service AND c.environment = v_environment
                 AND c.currency_corridor IS NULL AND c.country_code IS NULL
                 AND (c.asset_id IS NULL OR c.asset_id = p_asset) AND (c.network_id IS NULL OR c.network_id = p_network)
                 AND c.verification_level = 'UNSUPPORTED') THEN
        RETURN 'UNSUPPORTED';
    END IF;
    IF EXISTS (SELECT FROM integrations.provider_capabilities c
               WHERE c.provider_id = p_provider AND c.service = p_service AND c.environment = v_environment
                 AND c.currency_corridor IS NULL AND c.country_code IS NULL
                 AND (c.asset_id IS NULL OR c.asset_id = p_asset) AND (c.network_id IS NULL OR c.network_id = p_network)
                 AND NOT c.operational) THEN
        RETURN 'RESTRICTED';
    END IF;
    SELECT max((c.asset_id IS NOT NULL)::integer + (c.network_id IS NOT NULL)::integer) INTO v_deciding
    FROM integrations.provider_capabilities c
    WHERE c.provider_id = p_provider AND c.service = p_service AND c.environment = v_environment
      AND c.currency_corridor IS NULL AND c.country_code IS NULL
      AND (c.asset_id IS NULL OR c.asset_id = p_asset) AND (c.network_id IS NULL OR c.network_id = p_network);
    IF v_deciding IS NULL THEN
        RETURN 'NOT_ENABLED';
    END IF;
    IF EXISTS (SELECT FROM integrations.provider_capabilities c
               WHERE c.provider_id = p_provider AND c.service = p_service AND c.environment = v_environment
                 AND c.currency_corridor IS NULL AND c.country_code IS NULL
                 AND (c.asset_id IS NULL OR c.asset_id = p_asset) AND (c.network_id IS NULL OR c.network_id = p_network)
                 AND (c.asset_id IS NOT NULL)::integer + (c.network_id IS NOT NULL)::integer = v_deciding
                 AND NOT (c.available AND CASE WHEN v_environment = 'production'
                     THEN c.verification_level = 'PRODUCTION_ENABLED' AND c.production_approved
                     ELSE c.verification_level IN ('DOCUMENTED','TECHNICALLY_VERIFIED','SANDBOX_TESTED',
                         'CONTRACTUALLY_APPROVED','PRODUCTION_ENABLED') END)) THEN
        RETURN 'NOT_ENABLED';
    END IF;
    RETURN 'ENABLED';
END;
$$;

-- Providers that may serve a new operation, best first: lowest routing
-- priority among each provider's deciding rows, then provider code.
CREATE FUNCTION integrations.eligible_providers(p_service text, p_asset uuid, p_network uuid)
RETURNS TABLE(provider_id uuid, provider_code text, routing_priority integer)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_environment constant text := integrations.declared_environment();
BEGIN
    RETURN QUERY
    WITH applicable AS (
        SELECT c.provider_id AS candidate, c.routing_priority AS priority,
               (c.asset_id IS NOT NULL)::integer + (c.network_id IS NOT NULL)::integer AS specificity
        FROM integrations.provider_capabilities c
        WHERE c.service = p_service AND c.environment = v_environment
          AND c.currency_corridor IS NULL AND c.country_code IS NULL
          AND (c.asset_id IS NULL OR c.asset_id = p_asset) AND (c.network_id IS NULL OR c.network_id = p_network)),
    deciding AS (
        SELECT a.candidate, min(a.priority) AS best FROM applicable a
        WHERE a.specificity = (SELECT max(b.specificity) FROM applicable b WHERE b.candidate = a.candidate)
        GROUP BY a.candidate)
    SELECT p.id, p.provider_code, d.best
    FROM deciding d JOIN integrations.providers p ON p.id = d.candidate
    WHERE integrations.capability_decision(p.id, p_service, p_asset, p_network) = 'ENABLED'
    ORDER BY d.best, p.provider_code;
END;
$$;

---------------------------------------------------------------------------
-- IMP-P8-006/007: creating, releasing and cancelling operations
---------------------------------------------------------------------------
-- A retry with the same idempotency reference returns the original operation:
-- a timeout never creates a second economic operation. Reusing the reference
-- for a different request is refused, and so is a second operation for the
-- same transaction leg and authorized attempt (Phase 2 unique key).
CREATE FUNCTION integrations.create_provider_operation(
    p_provider_code text, p_account_scope text, p_operation_type text, p_leg text,
    p_transaction uuid, p_authorized_attempt integer, p_idempotency_reference text,
    p_request_reference text, p_asset uuid, p_network uuid)
RETURNS TABLE(operation_id uuid, operation_status text, correlation_id uuid, replayed boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_environment constant text := integrations.declared_environment();
    v_provider uuid;
    v_existing integrations.provider_operations%ROWTYPE;
    v_id uuid;
BEGIN
    -- PostgreSQL regular expressions bound repetitions at 255: lengths are checked separately.
    IF NOT coalesce(p_account_scope ~ '^[!-~]+$' AND length(p_account_scope) <= 512
            AND p_leg ~ '^[!-~]{1,64}$'
            AND p_idempotency_reference ~ '^[!-~]+$' AND length(p_idempotency_reference) <= 512
            AND p_authorized_attempt > 0
            AND p_operation_type ~ '^[A-Z][A-Z0-9_]{2,63}$'
            AND (p_request_reference IS NULL
                 OR (p_request_reference ~ '^[!-~]+$' AND length(p_request_reference) <= 512)), false) THEN
        RAISE EXCEPTION 'invalid provider operation request' USING ERRCODE = 'PV006';
    END IF;
    SELECT p.id INTO v_provider FROM integrations.providers p
    WHERE p.provider_code = p_provider_code AND p.lifecycle_status IN ('CANDIDATE','APPROVED');
    IF v_provider IS NULL THEN
        RAISE EXCEPTION 'provider % does not accept new operations in this % database', p_provider_code, v_environment
            USING ERRCODE = 'PV004';
    END IF;
    INSERT INTO integrations.provider_operations(provider_id, provider_account_scope, transaction_id, is_financial,
        operation_type, leg, authorized_attempt, idempotency_reference, provider_request_reference, asset_id,
        network_id, status, transition_cause)
    VALUES (v_provider, p_account_scope, p_transaction, p_transaction IS NOT NULL, p_operation_type, p_leg,
        p_authorized_attempt, p_idempotency_reference, p_request_reference, p_asset, p_network, 'CREATED', 'CREATION')
    ON CONFLICT (provider_id, provider_account_scope, idempotency_reference) DO NOTHING
    RETURNING id INTO v_id;
    IF v_id IS NULL THEN
        SELECT o.* INTO STRICT v_existing FROM integrations.provider_operations o
        WHERE o.provider_id = v_provider AND o.provider_account_scope = p_account_scope
          AND o.idempotency_reference = p_idempotency_reference;
        IF (v_existing.operation_type, v_existing.leg, v_existing.transaction_id, v_existing.authorized_attempt,
            v_existing.provider_request_reference::text, v_existing.asset_id, v_existing.network_id)
           IS DISTINCT FROM (p_operation_type, p_leg, p_transaction, p_authorized_attempt, p_request_reference,
            p_asset, p_network) THEN
            RAISE EXCEPTION 'idempotency reference already used for a different provider operation'
                USING ERRCODE = 'PV005';
        END IF;
        RETURN QUERY SELECT v_existing.id, v_existing.status, v_existing.correlation_id, true;
        RETURN;
    END IF;
    -- The constraints and references above have validated the request.
    UPDATE integrations.provider_operations o SET status = 'VALIDATED', transition_cause = 'VALIDATION'
    WHERE o.id = v_id;
    RETURN QUERY SELECT o.id, o.status, o.correlation_id, false FROM integrations.provider_operations o
    WHERE o.id = v_id;
END;
$$;

-- The owning workflow releases a validated operation once its own
-- preconditions (for example a reservation) hold.
CREATE FUNCTION integrations.release_provider_operation(p_operation uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_environment constant text := integrations.declared_environment();
    v_status text;
BEGIN
    SELECT o.status INTO v_status FROM integrations.provider_operations o WHERE o.id = p_operation FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provider operation in this % database', v_environment USING ERRCODE = 'PV007';
    END IF;
    IF v_status = 'VALIDATED' THEN
        UPDATE integrations.provider_operations o SET status = 'READY', transition_cause = 'RELEASE'
        WHERE o.id = p_operation;
        RETURN 'READY';
    END IF;
    RETURN v_status;
END;
$$;

-- Cancelling is possible only before submission: afterwards only the provider
-- can establish the outcome.
CREATE FUNCTION integrations.cancel_provider_operation(p_operation uuid, p_reason text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_environment constant text := integrations.declared_environment();
    v_status text;
BEGIN
    IF NOT coalesce(p_reason ~ '^[A-Z][A-Z0-9_]{1,63}$', false) THEN
        RAISE EXCEPTION 'invalid cancellation reason' USING ERRCODE = 'PV006';
    END IF;
    SELECT o.status INTO v_status FROM integrations.provider_operations o WHERE o.id = p_operation FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provider operation in this % database', v_environment USING ERRCODE = 'PV007';
    END IF;
    IF v_status IN ('VALIDATED','READY') THEN
        UPDATE integrations.provider_operations o SET status = 'REJECTED', transition_cause = 'CANCELLATION',
            last_error_code = p_reason
        WHERE o.id = p_operation;
        RETURN 'REJECTED';
    ELSIF v_status = 'REJECTED' THEN
        RETURN 'REJECTED';
    END IF;
    RAISE EXCEPTION 'a % provider operation can no longer be cancelled', v_status USING ERRCODE = 'PV008';
END;
$$;

---------------------------------------------------------------------------
-- IMP-P8-003/006: submission claims, results and crash recovery
---------------------------------------------------------------------------
-- One worker at a time may submit, and only while the capability is enabled
-- for this environment. The claim is recorded before any network I/O.
CREATE FUNCTION integrations.claim_provider_submission(p_operation uuid, p_lease_seconds integer)
RETURNS TABLE(claim_outcome text, lease uuid, attempt integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_operation integrations.provider_operations%ROWTYPE;
    v_decision text;
    v_lease uuid;
BEGIN
    IF NOT coalesce(p_lease_seconds BETWEEN 10 AND 600, false) THEN
        RAISE EXCEPTION 'invalid submission lease' USING ERRCODE = 'PV006';
    END IF;
    PERFORM integrations.declared_environment();
    SELECT o.* INTO v_operation FROM integrations.provider_operations o WHERE o.id = p_operation FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provider operation' USING ERRCODE = 'PV007';
    END IF;
    IF v_operation.status <> 'READY' THEN
        RETURN QUERY SELECT 'NOT_READY'::text, NULL::uuid, v_operation.submission_attempts;
        RETURN;
    END IF;
    v_decision := integrations.capability_decision(v_operation.provider_id, v_operation.operation_type,
        v_operation.asset_id, v_operation.network_id);
    IF v_decision = 'UNSUPPORTED' OR v_operation.submission_attempts >= 5 THEN
        UPDATE integrations.provider_operations o SET status = 'REJECTED', transition_cause = 'DISPATCH',
            last_error_code = CASE WHEN v_decision = 'UNSUPPORTED' THEN 'CAPABILITY_UNSUPPORTED'
                ELSE 'SUBMISSION_ATTEMPTS_EXHAUSTED' END
        WHERE o.id = p_operation;
        RETURN QUERY SELECT 'REJECTED'::text, NULL::uuid, v_operation.submission_attempts;
        RETURN;
    ELSIF v_decision <> 'ENABLED' THEN
        RETURN QUERY SELECT v_decision, NULL::uuid, v_operation.submission_attempts;
        RETURN;
    END IF;
    v_lease := gen_random_uuid();
    UPDATE integrations.provider_operations o SET status = 'SUBMITTING', transition_cause = 'DISPATCH',
        submission_attempts = o.submission_attempts + 1, lease_token = v_lease,
        locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds), last_error_code = NULL
    WHERE o.id = p_operation;
    RETURN QUERY SELECT 'CLAIMED'::text, v_lease, v_operation.submission_attempts + 1;
END;
$$;

-- Records what the submitting worker learned. NOT_RECEIVED is accepted only
-- when the request certainly never reached the provider; anything that may
-- have reached it is UNKNOWN. A worker whose lease was lost changes nothing.
CREATE FUNCTION integrations.record_provider_submission(p_operation uuid, p_lease uuid, p_result text,
    p_external_reference text, p_error_code text, p_observed_status text, p_evidence bytea)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_operation integrations.provider_operations%ROWTYPE;
    v_next text;
BEGIN
    v_next := CASE p_result WHEN 'NOT_RECEIVED' THEN 'READY' WHEN 'ACCEPTED' THEN 'SUBMITTED'
        WHEN 'IN_PROGRESS' THEN 'PENDING' WHEN 'SUCCEEDED' THEN 'CONFIRMED' WHEN 'FAILED' THEN 'FAILED'
        WHEN 'REJECTED' THEN 'REJECTED' WHEN 'UNKNOWN' THEN 'UNKNOWN' END;
    IF v_next IS NULL OR NOT coalesce(
            (p_error_code IS NULL OR p_error_code ~ '^[A-Z][A-Z0-9_]{1,63}$')
            AND (p_evidence IS NULL OR length(p_evidence) = 32)
            AND (p_observed_status IS NULL OR p_observed_status ~ '^[A-Za-z0-9_ -]{1,64}$')
            AND (p_external_reference IS NULL
                 OR (p_external_reference ~ '^[!-~]+$' AND length(p_external_reference) <= 512)), false) THEN
        RAISE EXCEPTION 'invalid provider submission result' USING ERRCODE = 'PV006';
    END IF;
    SELECT o.* INTO v_operation FROM integrations.provider_operations o WHERE o.id = p_operation FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provider operation' USING ERRCODE = 'PV007';
    END IF;
    IF v_operation.status <> 'SUBMITTING' OR v_operation.lease_token IS DISTINCT FROM p_lease THEN
        RETURN 'LEASE_LOST';
    END IF;
    UPDATE integrations.provider_operations o SET status = v_next, transition_cause = 'SUBMISSION',
        external_reference = coalesce(o.external_reference, p_external_reference), last_error_code = p_error_code,
        observed_status = coalesce(p_observed_status, o.observed_status),
        observed_at = CASE WHEN p_observed_status IS NULL THEN o.observed_at ELSE clock_timestamp() END,
        evidence_sha256 = coalesce(p_evidence, o.evidence_sha256)
    WHERE o.id = p_operation;
    IF v_next IN ('SUBMITTED','PENDING','UNKNOWN') THEN
        PERFORM integrations.schedule_provider_status_check(p_operation,
            CASE WHEN v_next = 'UNKNOWN' THEN 0 ELSE 30 END);
    END IF;
    RETURN v_next;
END;
$$;

-- A worker that crashed or stalled after claiming a submission may already
-- have sent it: the operation becomes UNKNOWN and is resolved by lookup.
CREATE FUNCTION integrations.expire_provider_submissions(p_limit integer) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_id uuid;
    v_count integer := 0;
BEGIN
    IF NOT coalesce(p_limit BETWEEN 1 AND 1000, false) THEN
        RAISE EXCEPTION 'invalid expiry batch' USING ERRCODE = 'PV006';
    END IF;
    PERFORM integrations.declared_environment();
    FOR v_id IN SELECT o.id FROM integrations.provider_operations o
                WHERE o.status = 'SUBMITTING' AND o.locked_until <= clock_timestamp()
                ORDER BY o.locked_until LIMIT p_limit FOR UPDATE SKIP LOCKED LOOP
        UPDATE integrations.provider_operations o SET status = 'UNKNOWN', transition_cause = 'LEASE_EXPIRY',
            last_error_code = 'SUBMISSION_LEASE_EXPIRED'
        WHERE o.id = v_id;
        PERFORM integrations.schedule_provider_status_check(v_id, 0);
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END;
$$;

---------------------------------------------------------------------------
-- IMP-P8-012: applying provider observations (status lookups and webhooks)
---------------------------------------------------------------------------
-- Returns APPLIED (state moved), UNCHANGED, REVIEW (flagged, state kept) or
-- DEFERRED (still being submitted; observe again later).
CREATE FUNCTION integrations.observe_provider_operation(p_operation uuid, p_observation text,
    p_observed_status text, p_external_reference text, p_evidence bytea, p_cause text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_operation integrations.provider_operations%ROWTYPE;
    v_next text;
    v_review text;
    v_deferred boolean;
BEGIN
    SELECT o.* INTO v_operation FROM integrations.provider_operations o WHERE o.id = p_operation FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provider operation' USING ERRCODE = 'PV007';
    END IF;
    SELECT d.next_status, d.review_reason, d.deferred INTO v_next, v_review, v_deferred
    FROM integrations.provider_observation_decision(v_operation.status, p_observation) d;
    IF v_deferred THEN
        RETURN 'DEFERRED';
    END IF;
    IF v_review IS NULL AND p_external_reference IS NOT NULL AND v_operation.external_reference IS NOT NULL
       AND p_external_reference <> v_operation.external_reference THEN
        v_review := 'REFERENCE_MISMATCH';
    END IF;
    IF v_review IS NOT NULL THEN
        PERFORM integrations.flag_provider_operation(p_operation, v_review, p_cause, p_observed_status, p_evidence);
        RETURN 'REVIEW';
    END IF;
    IF v_next IS NULL THEN
        RETURN 'UNCHANGED';
    END IF;
    UPDATE integrations.provider_operations o SET status = v_next, transition_cause = p_cause,
        external_reference = coalesce(o.external_reference, p_external_reference), last_error_code = NULL,
        observed_status = p_observed_status, observed_at = clock_timestamp(),
        evidence_sha256 = coalesce(p_evidence, o.evidence_sha256)
    WHERE o.id = p_operation;
    IF v_next = 'PENDING' THEN
        PERFORM integrations.schedule_provider_status_check(p_operation, 60);
    END IF;
    RETURN 'APPLIED';
END;
$$;

---------------------------------------------------------------------------
-- IMP-P8-008–010: verified webhook inbox
---------------------------------------------------------------------------
-- Only authenticated events are recorded. event_data holds allow-listed,
-- non-personal fields kept as reconciliation evidence; payload_hash is the
-- SHA-256 of the exact signed body.
ALTER TABLE integrations.webhook_events
    ADD COLUMN operation_reference varchar(512),
    ADD COLUMN observed_status varchar(64),
    ADD COLUMN observation text,
    ADD COLUMN event_data jsonb,
    ADD COLUMN provider_operation_id uuid REFERENCES integrations.provider_operations,
    ADD COLUMN processing_outcome text,
    ADD CONSTRAINT webhook_operation_reference CHECK (operation_reference IS NULL
        OR operation_reference ~ '^[!-~]+$'),
    ADD CONSTRAINT webhook_observed_status CHECK (observed_status IS NULL OR observed_status ~ '^[A-Za-z0-9_ -]{1,64}$'),
    ADD CONSTRAINT webhook_observation CHECK (observation IS NULL OR observation IN ('IN_PROGRESS','SUCCEEDED',
        'FAILED','REVERSED','INDETERMINATE','NOT_FOUND')),
    ADD CONSTRAINT webhook_event_data CHECK (event_data IS NULL OR jsonb_typeof(event_data) = 'object'),
    ADD CONSTRAINT webhook_processing_outcome CHECK (processing_outcome IS NULL
        OR processing_outcome ~ '^[A-Z][A-Z0-9_]{1,63}$');
CREATE INDEX webhook_events_operation_reference
    ON integrations.webhook_events(provider_id, provider_account_scope, operation_reference)
    WHERE operation_reference IS NOT NULL;

-- Records an authenticated webhook once per approved event identity and queues
-- its processing in the same transaction. A duplicate delivery returns the
-- original record; nothing is queued twice.
CREATE FUNCTION integrations.record_provider_webhook(
    p_environment text, p_provider_code text, p_event_identity text, p_event_type text,
    p_payload_sha256 text, p_operation_reference text, p_observed_status text, p_observation text,
    p_event_data jsonb)
RETURNS TABLE(webhook_id uuid, duplicate boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_environment constant text := integrations.require_environment(p_environment);
    v_provider uuid;
    v_id uuid;
BEGIN
    IF NOT coalesce(p_event_identity ~ '^[!-~]+$' AND length(p_event_identity) <= 512
            AND p_payload_sha256 ~ '^[0-9a-f]{64}$'
            AND p_event_type IN ('PAYMENT_STATUS','WALLET_RECEIVE','WALLET_SEND','UNRECOGNIZED')
            AND (p_operation_reference IS NULL
                 OR (p_operation_reference ~ '^[!-~]+$' AND length(p_operation_reference) <= 512))
            AND (p_observed_status IS NULL OR p_observed_status ~ '^[A-Za-z0-9_ -]{1,64}$')
            AND (p_observation IS NULL OR p_observation IN ('IN_PROGRESS','SUCCEEDED','FAILED','REVERSED',
                'INDETERMINATE','NOT_FOUND'))
            AND (p_event_type <> 'PAYMENT_STATUS' OR (p_operation_reference IS NOT NULL AND p_observation IS NOT NULL))
            AND jsonb_typeof(p_event_data) = 'object' AND octet_length(p_event_data::text) <= 16384, false) THEN
        RAISE EXCEPTION 'invalid provider webhook record' USING ERRCODE = 'PV006';
    END IF;
    SELECT p.id INTO v_provider FROM integrations.providers p
    WHERE p.provider_code = p_provider_code AND p.lifecycle_status IN ('CANDIDATE','APPROVED');
    IF v_provider IS NULL THEN
        RAISE EXCEPTION 'provider % does not accept webhooks', p_provider_code USING ERRCODE = 'PV004';
    END IF;
    INSERT INTO integrations.webhook_events(provider_id, provider_account_scope, approved_fallback_key, event_type,
        payload_hash, signature_verified, processing_status, operation_reference, observed_status, observation,
        event_data)
    VALUES (v_provider, v_environment, p_event_identity, p_event_type, p_payload_sha256, true, 'PENDING',
        p_operation_reference, p_observed_status, p_observation, p_event_data)
    ON CONFLICT (provider_id, provider_account_scope, approved_fallback_key)
        WHERE signature_verified AND approved_fallback_key IS NOT NULL DO NOTHING
    RETURNING id INTO v_id;
    IF v_id IS NULL THEN
        SELECT w.id INTO STRICT v_id FROM integrations.webhook_events w
        WHERE w.provider_id = v_provider AND w.provider_account_scope = v_environment
          AND w.approved_fallback_key = p_event_identity AND w.signature_verified;
        RETURN QUERY SELECT v_id, true;
        RETURN;
    END IF;
    INSERT INTO integrations.jobs(job_type, execution_key, payload, max_attempts, available_at)
    VALUES ('PROVIDER_WEBHOOK', v_id::text, jsonb_build_object('subject', v_id), 10, clock_timestamp());
    RETURN QUERY SELECT v_id, false;
END;
$$;

---------------------------------------------------------------------------
-- IMP-P8-011/012: durable provider jobs (webhook processing, status checks)
---------------------------------------------------------------------------
-- After exhausting its attempts a job's subject goes to review: an event
-- stays retained, an operation is flagged STATUS_UNRESOLVED.
CREATE FUNCTION integrations.abandon_provider_job(p_job_type text, p_subject uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF p_job_type = 'PROVIDER_WEBHOOK' THEN
        UPDATE integrations.webhook_events w SET processing_status = 'UNDER_REVIEW',
            processing_outcome = 'ATTEMPTS_EXHAUSTED'
        WHERE w.id = p_subject AND w.processing_status = 'PENDING';
    ELSIF EXISTS (SELECT FROM integrations.provider_operations o
                  WHERE o.id = p_subject AND o.status IN ('SUBMITTED','PENDING','UNKNOWN')) THEN
        PERFORM integrations.flag_provider_operation(p_subject, 'STATUS_UNRESOLVED', 'STATUS_LOOKUP', NULL, NULL);
    END IF;
END;
$$;

-- Claims one due provider job for a worker serving p_providers. An expired
-- lease (crashed worker) makes the job claimable again; the attempt counter
-- bounds every job.
CREATE FUNCTION integrations.claim_provider_job(p_environment text, p_providers text[], p_lease_seconds integer)
RETURNS TABLE(job_id uuid, job_kind text, lease uuid, attempt integer, subject uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_environment constant text := integrations.require_environment(p_environment);
    v_job integrations.jobs%ROWTYPE;
    v_subject uuid;
    v_scanned integer := 0;
BEGIN
    IF NOT coalesce(p_lease_seconds BETWEEN 10 AND 600 AND cardinality(p_providers) > 0, false) THEN
        RAISE EXCEPTION 'invalid provider job claim in this % database', v_environment USING ERRCODE = 'PV006';
    END IF;
    LOOP
        v_scanned := v_scanned + 1;
        EXIT WHEN v_scanned > 20;
        SELECT j.* INTO v_job FROM integrations.jobs j
        WHERE j.job_type IN ('PROVIDER_WEBHOOK','PROVIDER_STATUS_CHECK')
          AND ((j.status = 'PENDING' AND j.available_at <= clock_timestamp())
               OR (j.status = 'RUNNING' AND j.locked_until <= clock_timestamp()))
          AND ((j.job_type = 'PROVIDER_WEBHOOK' AND EXISTS (
                    SELECT FROM integrations.webhook_events w JOIN integrations.providers p ON p.id = w.provider_id
                    WHERE w.id = (j.payload->>'subject')::uuid AND p.provider_code = ANY (p_providers)))
               OR (j.job_type = 'PROVIDER_STATUS_CHECK' AND EXISTS (
                    SELECT FROM integrations.provider_operations o JOIN integrations.providers p ON p.id = o.provider_id
                    WHERE o.id = (j.payload->>'subject')::uuid AND p.provider_code = ANY (p_providers))))
        ORDER BY j.available_at, j.id LIMIT 1 FOR UPDATE OF j SKIP LOCKED;
        IF NOT FOUND THEN
            RETURN;
        END IF;
        v_subject := (v_job.payload->>'subject')::uuid;
        IF v_job.attempts >= v_job.max_attempts THEN
            UPDATE integrations.jobs j SET status = 'DEAD_LETTER', lease_token = NULL, locked_until = NULL,
                last_error = 'ATTEMPTS_EXHAUSTED'
            WHERE j.id = v_job.id;
            PERFORM integrations.abandon_provider_job(v_job.job_type, v_subject);
            CONTINUE;
        END IF;
        UPDATE integrations.jobs j SET status = 'RUNNING', attempts = j.attempts + 1, lease_token = gen_random_uuid(),
            locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds)
        WHERE j.id = v_job.id
        RETURNING j.* INTO v_job;
        RETURN QUERY SELECT v_job.id, v_job.job_type, v_job.lease_token, v_job.attempts, v_subject;
        RETURN;
    END LOOP;
END;
$$;

-- Processes a claimed webhook entirely inside PostgreSQL: a payment status
-- event is matched to exactly one operation by reference and applied as an
-- observation. Events without an automated handler in this phase (wallet
-- movements, unrecognized events), unmatched and ambiguous events are kept
-- for review. Nothing here posts to the ledger.
CREATE FUNCTION integrations.process_provider_webhook(p_job uuid, p_lease uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_job integrations.jobs%ROWTYPE;
    v_event integrations.webhook_events%ROWTYPE;
    v_candidates uuid[];
    v_operation uuid;
    v_outcome text;
BEGIN
    SELECT j.* INTO v_job FROM integrations.jobs j
    WHERE j.id = p_job AND j.job_type = 'PROVIDER_WEBHOOK' AND j.status = 'RUNNING' AND j.lease_token = p_lease
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'LEASE_LOST';
    END IF;
    SELECT w.* INTO STRICT v_event FROM integrations.webhook_events w
    WHERE w.id = (v_job.payload->>'subject')::uuid FOR UPDATE;
    IF v_event.processing_status <> 'PENDING' THEN
        v_outcome := 'ALREADY_PROCESSED';
    ELSIF v_event.event_type = 'PAYMENT_STATUS' THEN
        SELECT array_agg(o.id) INTO v_candidates FROM integrations.provider_operations o
        WHERE o.provider_id = v_event.provider_id AND o.provider_account_scope = v_event.provider_account_scope
          AND (o.provider_request_reference = v_event.operation_reference
               OR o.external_reference = v_event.operation_reference);
        IF coalesce(cardinality(v_candidates), 0) = 0 THEN
            v_outcome := 'UNMATCHED';
        ELSIF cardinality(v_candidates) > 1 THEN
            v_outcome := 'AMBIGUOUS';
        ELSE
            v_operation := v_candidates[1];
            v_outcome := integrations.observe_provider_operation(v_operation, v_event.observation,
                v_event.observed_status, NULL, decode(v_event.payload_hash, 'hex'), 'WEBHOOK');
        END IF;
    ELSIF v_event.event_type IN ('WALLET_RECEIVE','WALLET_SEND') THEN
        v_outcome := 'NO_AUTOMATED_HANDLER';
    ELSE
        v_outcome := 'UNRECOGNIZED_EVENT';
    END IF;

    IF v_outcome = 'DEFERRED' AND v_job.attempts < v_job.max_attempts THEN
        UPDATE integrations.jobs j SET status = 'PENDING', lease_token = NULL, locked_until = NULL,
            available_at = clock_timestamp() + interval '60 seconds', last_error = 'DEFERRED'
        WHERE j.id = p_job;
        RETURN 'DEFERRED';
    END IF;
    IF v_outcome = 'DEFERRED' THEN
        v_outcome := 'DEFERRAL_EXHAUSTED';
    END IF;
    IF v_outcome <> 'ALREADY_PROCESSED' THEN
        UPDATE integrations.webhook_events w SET
            processing_status = CASE WHEN v_outcome IN ('APPLIED','UNCHANGED','REVIEW') THEN 'PROCESSED'
                ELSE 'UNDER_REVIEW' END,
            processed_at = CASE WHEN v_outcome IN ('APPLIED','UNCHANGED','REVIEW') THEN clock_timestamp() END,
            provider_operation_id = v_operation, processing_outcome = v_outcome
        WHERE w.id = v_event.id;
    END IF;
    UPDATE integrations.jobs j SET status = 'SUCCEEDED', lease_token = NULL, locked_until = NULL, last_error = NULL
    WHERE j.id = p_job;
    RETURN v_outcome;
END;
$$;

-- What a claimed status check must look up.
CREATE FUNCTION integrations.provider_status_target(p_job uuid, p_lease uuid)
RETURNS TABLE(operation_id uuid, provider_code text, account_scope text, operation_type text,
    request_reference text, external_reference text, correlation_id uuid, operation_status text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
BEGIN
    RETURN QUERY
    SELECT o.id, p.provider_code::text, o.provider_account_scope::text, o.operation_type::text,
        o.provider_request_reference::text, o.external_reference::text, o.correlation_id, o.status::text
    FROM integrations.jobs j
    JOIN integrations.provider_operations o ON o.id = (j.payload->>'subject')::uuid
    JOIN integrations.providers p ON p.id = o.provider_id
    WHERE j.id = p_job AND j.job_type = 'PROVIDER_STATUS_CHECK' AND j.status = 'RUNNING' AND j.lease_token = p_lease;
END;
$$;

-- Records a status check: an observation is applied through the same rules as
-- a webhook. The check is rescheduled with bounded exponential backoff (at
-- least the provider's requested delay) until the operation is final or its
-- attempts are exhausted, when the operation goes to review.
CREATE FUNCTION integrations.record_provider_status_check(p_job uuid, p_lease uuid, p_result text,
    p_observed_status text, p_external_reference text, p_evidence bytea, p_min_delay integer)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_job integrations.jobs%ROWTYPE;
    v_operation uuid;
    v_outcome text;
    v_status text;
    v_delay integer;
BEGIN
    IF NOT coalesce(p_result IN ('IN_PROGRESS','SUCCEEDED','FAILED','REVERSED','INDETERMINATE','NOT_FOUND',
                'LOOKUP_FAILED','UNSUPPORTED')
            AND p_min_delay BETWEEN 0 AND 86400
            AND (p_evidence IS NULL OR length(p_evidence) = 32)
            AND (p_observed_status IS NULL OR p_observed_status ~ '^[A-Za-z0-9_ -]{1,64}$')
            AND (p_external_reference IS NULL
                 OR (p_external_reference ~ '^[!-~]+$' AND length(p_external_reference) <= 512)), false) THEN
        RAISE EXCEPTION 'invalid provider status check' USING ERRCODE = 'PV006';
    END IF;
    SELECT j.* INTO v_job FROM integrations.jobs j
    WHERE j.id = p_job AND j.job_type = 'PROVIDER_STATUS_CHECK' AND j.status = 'RUNNING' AND j.lease_token = p_lease
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'LEASE_LOST';
    END IF;
    v_operation := (v_job.payload->>'subject')::uuid;
    IF p_result = 'UNSUPPORTED' THEN
        PERFORM integrations.flag_provider_operation(v_operation, 'STATUS_LOOKUP_UNSUPPORTED', 'STATUS_LOOKUP',
            NULL, NULL);
        UPDATE integrations.jobs j SET status = 'DEAD_LETTER', lease_token = NULL, locked_until = NULL,
            last_error = 'UNSUPPORTED'
        WHERE j.id = p_job;
        RETURN 'UNSUPPORTED';
    END IF;
    IF p_result = 'LOOKUP_FAILED' THEN
        v_outcome := 'LOOKUP_FAILED';
    ELSE
        v_outcome := integrations.observe_provider_operation(v_operation, p_result, p_observed_status,
            p_external_reference, p_evidence, 'STATUS_LOOKUP');
    END IF;
    SELECT o.status INTO v_status FROM integrations.provider_operations o WHERE o.id = v_operation;
    IF v_status IN ('CONFIRMED','FAILED','REJECTED') THEN
        UPDATE integrations.jobs j SET status = 'SUCCEEDED', lease_token = NULL, locked_until = NULL, last_error = NULL
        WHERE j.id = p_job;
    ELSIF v_job.attempts >= v_job.max_attempts THEN
        UPDATE integrations.jobs j SET status = 'DEAD_LETTER', lease_token = NULL, locked_until = NULL,
            last_error = 'ATTEMPTS_EXHAUSTED'
        WHERE j.id = p_job;
        PERFORM integrations.abandon_provider_job('PROVIDER_STATUS_CHECK', v_operation);
    ELSE
        v_delay := greatest(p_min_delay, least(3600, 30 * (1 << least(v_job.attempts - 1, 7))));
        UPDATE integrations.jobs j SET status = 'PENDING', lease_token = NULL, locked_until = NULL,
            available_at = clock_timestamp() + make_interval(secs => v_delay),
            last_error = CASE WHEN v_outcome = 'LOOKUP_FAILED' THEN 'LOOKUP_FAILED' END
        WHERE j.id = p_job;
    END IF;
    RETURN v_outcome;
END;
$$;

REVOKE ALL ON FUNCTION
    integrations.declared_environment(),
    integrations.require_environment(text),
    integrations.provider_transition_allowed(text,text),
    integrations.provider_observation_decision(text,text),
    integrations.guard_provider_operation(),
    integrations.record_provider_operation_transition(),
    integrations.flag_provider_operation(uuid,text,text,text,bytea),
    integrations.schedule_provider_status_check(uuid,integer),
    integrations.capability_decision(uuid,text,uuid,uuid),
    integrations.eligible_providers(text,uuid,uuid),
    integrations.create_provider_operation(text,text,text,text,uuid,integer,text,text,uuid,uuid),
    integrations.release_provider_operation(uuid),
    integrations.cancel_provider_operation(uuid,text),
    integrations.claim_provider_submission(uuid,integer),
    integrations.record_provider_submission(uuid,uuid,text,text,text,text,bytea),
    integrations.expire_provider_submissions(integer),
    integrations.observe_provider_operation(uuid,text,text,text,bytea,text),
    integrations.record_provider_webhook(text,text,text,text,text,text,text,text,jsonb),
    integrations.abandon_provider_job(text,uuid),
    integrations.claim_provider_job(text,text[],integer),
    integrations.process_provider_webhook(uuid,uuid),
    integrations.provider_status_target(uuid,uuid),
    integrations.record_provider_status_check(uuid,uuid,text,text,text,bytea,integer)
FROM PUBLIC;
