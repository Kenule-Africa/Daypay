-- Secure custody foundation (owner-directed assignment of 2026-12-02; security
-- SEC-CUS-002/004/006/007/009, SEC-TXN-001–007, SEC-ADM-004; architecture
-- §§26.5, 46.1). See docs/engineering/CUSTODY.md.
--
-- * Customer wallet keys are never stored in plain text. A key record holds an
--   XChaCha20-Poly1305 ciphertext under its own random data key (DEK), and the
--   DEK only wrapped by a root key that never enters this database: rows name
--   the root key by protector and reference, so backups hold no root key.
-- * An imported key never activates itself. Activation, resumption, rotation,
--   retirement, compromise, freeze lifts and recovery need two operators.
-- * The isolated custody signer signs only a transaction-bound, single-use
--   authorization made from the customer's consumed transaction proof. Every
--   check runs again inside the signer's transaction while it holds the
--   freeze lock, and the authorization is consumed in that transaction.
-- * Nothing here moves ledger value, changes a payment or reaches a provider.
--   No signing activation exists and no chain transaction builder is
--   implemented, so chain signing stays disabled.
--
-- Roles and grants: infrastructure/postgres/custody-roles.psql and
-- custody-grants.psql. Errors use SQLSTATE class CU:
--   CU001 invalid request        CU002 unknown record        CU003 lifecycle refused
--   CU004 import conflict        CU005 wallet binding        CU006 root key refused
--   CU007 customer authorization CU008 authorization conflict CU009 approval refused
--   CU010 work not claimed in this transaction
CREATE SCHEMA custody;

INSERT INTO audit.admin_permissions(permission_code, description) VALUES
    ('CUSTODY_PROTECT', 'Freeze custody signing, suspend key signing and revoke signing authorizations'),
    ('CUSTODY_REQUEST', 'Request dual-controlled custody key, freeze-lift, rotation and recovery actions'),
    ('CUSTODY_APPROVE', 'Approve, reject or revoke another operator''s dual-controlled custody action')
ON CONFLICT (permission_code) DO NOTHING;

---------------------------------------------------------------------------
-- Root keys: references only. The keys stay in their protector (KMS or HSM).
---------------------------------------------------------------------------
-- Registered by the database administrator in the bootstrap or rotation
-- runbook: one ACTIVE key wraps new data keys; DECRYPT_ONLY keys still unwrap
-- records awaiting a rewrap; a RETIRED key wraps nothing.
CREATE TABLE custody.root_keys (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    protector text NOT NULL CHECK (protector ~ '^[A-Z][A-Z0-9_]{2,63}$'),
    key_reference text NOT NULL CHECK (length(key_reference) BETWEEN 1 AND 512 AND key_reference ~ '^[!-~]+$'),
    status text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','DECRYPT_ONLY','RETIRED')),
    approval_reference text NOT NULL CHECK (length(approval_reference) BETWEEN 1 AND 256
        AND approval_reference !~ '[[:cntrl:]]' AND btrim(approval_reference) <> ''),
    registered_by text NOT NULL DEFAULT session_user,
    registered_at timestamptz NOT NULL DEFAULT now(),
    status_changed_at timestamptz,
    UNIQUE (protector, key_reference)
);
CREATE UNIQUE INDEX one_active_root_key ON custody.root_keys ((true)) WHERE status = 'ACTIVE';

---------------------------------------------------------------------------
-- The vault
---------------------------------------------------------------------------
-- One record per on-chain address on a network: the address and its tokens
-- belong to one customer and one provider for ever (Phase 6). The envelope is
-- absent while the import is pending and present, complete, from import on.
-- `encryption_version` is the key version bound into the ciphertext's
-- associated data; it grows by one with each data-key rotation.
CREATE TABLE custody.wallet_keys (
    id uuid PRIMARY KEY,
    customer_id uuid NOT NULL REFERENCES identity.users,
    network_id uuid NOT NULL REFERENCES wallets.networks,
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    address text NOT NULL CHECK (length(address) BETWEEN 1 AND 128 AND address ~ '^[!-~]+$'),
    algorithm text NOT NULL CHECK (algorithm IN ('ED25519','SECP256K1')),
    import_reference text NOT NULL UNIQUE CHECK (length(import_reference) BETWEEN 1 AND 128
        AND import_reference ~ '^[!-~]+$'),
    lifecycle text NOT NULL DEFAULT 'PENDING_IMPORT' CHECK (lifecycle IN ('PENDING_IMPORT','IMPORTED_ENCRYPTED',
        'ACTIVE','SIGNING_SUSPENDED','ROTATION_PENDING','RECOVERY_REQUIRED','RETIRED','COMPROMISED')),
    cipher text CHECK (cipher = 'XCHACHA20POLY1305'),
    encryption_version integer CHECK (encryption_version > 0),
    nonce bytea CHECK (length(nonce) = 24),
    -- A 32-byte Ed25519 seed or secp256k1 scalar and the 16-byte tag.
    ciphertext bytea CHECK (length(ciphertext) = 48),
    wrapped_dek bytea CHECK (length(wrapped_dek) BETWEEN 16 AND 4096),
    root_key_id uuid REFERENCES custody.root_keys,
    created_at timestamptz NOT NULL DEFAULT now(),
    imported_at timestamptz,
    lifecycle_changed_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (network_id, address),
    CHECK ((cipher IS NULL) = (encryption_version IS NULL) AND (cipher IS NULL) = (nonce IS NULL)
        AND (cipher IS NULL) = (ciphertext IS NULL) AND (cipher IS NULL) = (wrapped_dek IS NULL)
        AND (cipher IS NULL) = (root_key_id IS NULL) AND (cipher IS NULL) = (imported_at IS NULL)),
    CHECK (lifecycle <> 'PENDING_IMPORT' OR cipher IS NULL),
    CHECK (lifecycle IN ('PENDING_IMPORT','RETIRED','COMPROMISED') OR cipher IS NOT NULL)
);
CREATE INDEX wallet_keys_by_root ON custody.wallet_keys(root_key_id) WHERE root_key_id IS NOT NULL;
CREATE INDEX wallet_keys_by_customer ON custody.wallet_keys(customer_id);

CREATE TABLE custody.key_transitions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    wallet_key_id uuid NOT NULL REFERENCES custody.wallet_keys,
    from_lifecycle text,
    to_lifecycle text NOT NULL,
    actor_type text NOT NULL CHECK (actor_type IN ('ADMIN','CUSTODY_SIGNER','DATABASE')),
    actor_id uuid REFERENCES identity.users,
    approval_id uuid,
    reason text NOT NULL CHECK (btrim(reason) <> ''),
    database_login text NOT NULL DEFAULT session_user,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX key_transitions_history ON custody.key_transitions(wallet_key_id, created_at);
CREATE TRIGGER immutable_key_transitions BEFORE UPDATE OR DELETE OR TRUNCATE ON custody.key_transitions
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

---------------------------------------------------------------------------
-- Emergency freezes and the lock that serializes them with signing
---------------------------------------------------------------------------
-- Freezes, key suspensions, authorization revocations and dual-controlled
-- changes take this row exclusively; a signing decision holds it shared until
-- its transaction ends. A committed freeze is therefore seen by every later
-- decision, and no signature is recorded after it.
CREATE TABLE custody.signing_control (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    protection_generation bigint NOT NULL DEFAULT 0 CHECK (protection_generation >= 0),
    updated_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO custody.signing_control DEFAULT VALUES;
CREATE TRIGGER no_control_delete BEFORE DELETE OR TRUNCATE ON custody.signing_control
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- A freeze stays until two operators lift it; nothing lifts it automatically.
-- `placed_by` is empty only for the administrator's post-restore quarantine.
CREATE TABLE custody.freezes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    scope text NOT NULL CHECK (scope IN ('GLOBAL','CUSTOMER','WALLET_KEY','NETWORK','ASSET_NETWORK')),
    customer_id uuid REFERENCES identity.users,
    wallet_key_id uuid REFERENCES custody.wallet_keys,
    network_id uuid REFERENCES wallets.networks,
    asset_network_id uuid REFERENCES wallets.asset_networks,
    reason text NOT NULL CHECK (btrim(reason) <> '' AND length(reason) <= 1000 AND reason !~ '[[:cntrl:]]'),
    placed_by uuid REFERENCES identity.users,
    placed_by_login text NOT NULL DEFAULT session_user,
    placed_at timestamptz NOT NULL DEFAULT now(),
    lifted_at timestamptz,
    lifted_by uuid REFERENCES identity.users,
    lift_approval_id uuid,
    CHECK (num_nonnulls(customer_id, wallet_key_id, network_id, asset_network_id) = CASE scope WHEN 'GLOBAL' THEN 0 ELSE 1 END),
    CHECK (scope <> 'CUSTOMER' OR customer_id IS NOT NULL),
    CHECK (scope <> 'WALLET_KEY' OR wallet_key_id IS NOT NULL),
    CHECK (scope <> 'NETWORK' OR network_id IS NOT NULL),
    CHECK (scope <> 'ASSET_NETWORK' OR asset_network_id IS NOT NULL),
    CHECK ((lifted_at IS NULL) = (lifted_by IS NULL) AND (lifted_at IS NULL) = (lift_approval_id IS NULL)),
    CHECK (lifted_at >= placed_at)
);
CREATE UNIQUE INDEX one_active_freeze ON custody.freezes
    (scope, coalesce(customer_id, wallet_key_id, network_id, asset_network_id)) NULLS NOT DISTINCT
    WHERE lifted_at IS NULL;
CREATE TRIGGER freeze_history BEFORE UPDATE ON custody.freezes FOR EACH ROW
    WHEN (OLD.lifted_at IS NOT NULL
          OR (OLD.id, OLD.scope, OLD.customer_id, OLD.wallet_key_id, OLD.network_id, OLD.asset_network_id, OLD.reason,
              OLD.placed_by, OLD.placed_by_login, OLD.placed_at)
             IS DISTINCT FROM
             (NEW.id, NEW.scope, NEW.customer_id, NEW.wallet_key_id, NEW.network_id, NEW.asset_network_id, NEW.reason,
              NEW.placed_by, NEW.placed_by_login, NEW.placed_at))
    EXECUTE FUNCTION audit.reject_mutation();
CREATE TRIGGER no_freeze_delete BEFORE DELETE OR TRUNCATE ON custody.freezes
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

---------------------------------------------------------------------------
-- Signing activation (administrator-written release gate, like the ledger's
-- capability activations). Without a current row no signing decision passes.
---------------------------------------------------------------------------
CREATE TABLE custody.signing_activations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    operation_type text NOT NULL CHECK (operation_type IN ('WITHDRAWAL')),
    approval_reference text NOT NULL CHECK (length(approval_reference) BETWEEN 1 AND 256
        AND approval_reference !~ '[[:cntrl:]]' AND btrim(approval_reference) <> ''),
    max_operation_minor numeric NOT NULL CHECK (max_operation_minor > 0
        AND max_operation_minor = trunc(max_operation_minor) AND max_operation_minor < 1e38),
    activated_by text NOT NULL DEFAULT session_user,
    activated_at timestamptz NOT NULL DEFAULT now(),
    deactivated_by text,
    deactivated_at timestamptz,
    deactivation_reason text,
    CHECK ((deactivated_at IS NULL) = (deactivated_by IS NULL)
        AND (deactivated_at IS NULL) = (deactivation_reason IS NULL)),
    CHECK (deactivation_reason IS NULL OR (btrim(deactivation_reason) <> '' AND length(deactivation_reason) <= 500))
);
CREATE UNIQUE INDEX one_signing_activation ON custody.signing_activations(asset_network_id, operation_type)
    WHERE deactivated_at IS NULL;
CREATE TRIGGER signing_activation_history BEFORE UPDATE ON custody.signing_activations FOR EACH ROW
    WHEN (OLD.deactivated_at IS NOT NULL
          OR (OLD.id, OLD.asset_network_id, OLD.operation_type, OLD.approval_reference, OLD.max_operation_minor,
              OLD.activated_by, OLD.activated_at)
             IS DISTINCT FROM
             (NEW.id, NEW.asset_network_id, NEW.operation_type, NEW.approval_reference, NEW.max_operation_minor,
              NEW.activated_by, NEW.activated_at))
    EXECUTE FUNCTION audit.reject_mutation();
CREATE TRIGGER no_signing_activation_delete BEFORE DELETE OR TRUNCATE ON custody.signing_activations
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

---------------------------------------------------------------------------
-- Transaction-bound signing authorizations
---------------------------------------------------------------------------
-- Made from a customer withdrawal whose funds are reserved and whose
-- transaction proof was consumed in accepting it (SEC-TXN-004). It expires
-- with that proof (SEC-TXN-003) and is consumed exactly once.
CREATE TABLE custody.signing_authorizations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    operation_type text NOT NULL CHECK (operation_type IN ('WITHDRAWAL')),
    transaction_id uuid NOT NULL UNIQUE,
    customer_proof_id uuid NOT NULL UNIQUE REFERENCES identity.transaction_proofs,
    customer_id uuid NOT NULL REFERENCES identity.users,
    wallet_profile_id uuid NOT NULL REFERENCES wallets.wallet_profiles,
    wallet_key_id uuid NOT NULL REFERENCES custody.wallet_keys,
    network_id uuid NOT NULL REFERENCES wallets.networks,
    asset_id uuid NOT NULL REFERENCES wallets.assets,
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    source_address text NOT NULL CHECK (length(source_address) BETWEEN 1 AND 128 AND source_address ~ '^[!-~]+$'),
    recipient_address text NOT NULL CHECK (length(recipient_address) BETWEEN 1 AND 128
        AND recipient_address ~ '^[!-~]+$'),
    amount_minor numeric NOT NULL CHECK (amount_minor > 0 AND amount_minor = trunc(amount_minor) AND amount_minor < 1e38),
    fee_minor numeric NOT NULL CHECK (fee_minor >= 0 AND fee_minor = trunc(fee_minor) AND fee_minor < 1e38),
    binding_digest text NOT NULL CHECK (binding_digest ~ '^[0-9a-f]{64}$'),
    status text NOT NULL DEFAULT 'AUTHORIZED'
        CHECK (status IN ('AUTHORIZED','SIGNED','REFUSED','EXPIRED','REVOKED')),
    expires_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    decided_at timestamptz,
    decision_reason text,
    signed_payload bytea CHECK (length(signed_payload) BETWEEN 1 AND 65536),
    signed_payload_sha256 bytea CHECK (length(signed_payload_sha256) = 32),
    signed_by_login text,
    revoked_by uuid REFERENCES identity.users,
    FOREIGN KEY (customer_id, transaction_id) REFERENCES payments.transactions(user_id, id),
    CHECK (expires_at > created_at),
    CHECK ((status = 'AUTHORIZED') = (decided_at IS NULL) AND (decided_at IS NULL) = (decision_reason IS NULL)),
    CHECK ((status = 'SIGNED') = (signed_payload IS NOT NULL) AND (status = 'SIGNED') = (signed_payload_sha256 IS NOT NULL)
        AND (status = 'SIGNED') = (signed_by_login IS NOT NULL)),
    CHECK (revoked_by IS NULL OR status = 'REVOKED'),
    CHECK (decided_at >= created_at)
);
CREATE INDEX signing_work ON custody.signing_authorizations(created_at, id) WHERE status = 'AUTHORIZED';

---------------------------------------------------------------------------
-- Dual control
---------------------------------------------------------------------------
-- A request records the exact target state (`parameters`) and its digest. The
-- approver must name that digest, must not be the requester, must decide
-- before expiry, and the target must still match. Key, freeze and lifecycle
-- actions execute on approval; data-key rotation, root-key rewrap and recovery
-- verification are executed afterwards by the custody signer.
CREATE TABLE custody.approvals (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    action text NOT NULL CHECK (action IN ('ACTIVATE_KEY','RESUME_KEY','BEGIN_KEY_ROTATION','RETIRE_KEY',
        'MARK_COMPROMISED','LIFT_FREEZE','ROTATE_DATA_KEY','REWRAP_ROOT_KEY','VERIFY_RECOVERY')),
    target_id uuid NOT NULL,
    parameters jsonb NOT NULL CHECK (jsonb_typeof(parameters) = 'object'),
    parameters_digest text NOT NULL CHECK (parameters_digest ~ '^[0-9a-f]{64}$'),
    reason text NOT NULL CHECK (btrim(reason) <> '' AND length(reason) <= 1000 AND reason !~ '[[:cntrl:]]'),
    requested_by uuid NOT NULL REFERENCES identity.users,
    requested_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    status text NOT NULL DEFAULT 'PENDING'
        CHECK (status IN ('PENDING','APPROVED','REJECTED','REVOKED','EXPIRED','EXECUTED','FAILED')),
    decided_by uuid REFERENCES identity.users,
    decided_at timestamptz,
    decision_reason text CHECK (decision_reason IS NULL
        OR (btrim(decision_reason) <> '' AND length(decision_reason) <= 1000 AND decision_reason !~ '[[:cntrl:]]')),
    closed_by uuid REFERENCES identity.users,
    closed_at timestamptz,
    closing_reason text CHECK (closing_reason IS NULL OR (btrim(closing_reason) <> '' AND length(closing_reason) <= 1000)),
    CHECK (decided_by IS DISTINCT FROM requested_by),
    CHECK (expires_at > requested_at AND expires_at <= requested_at + interval '24 hours'),
    CHECK ((decided_at IS NULL) = (decided_by IS NULL) AND (decided_at IS NULL) = (decision_reason IS NULL)),
    CHECK ((decided_at IS NOT NULL) = (status IN ('APPROVED','REJECTED','EXECUTED','FAILED')
        OR (status = 'REVOKED' AND decided_at IS NOT NULL))),
    CHECK ((closed_at IS NULL) = (status IN ('PENDING','APPROVED')) AND (closed_at IS NULL) = (closing_reason IS NULL)),
    CHECK (closed_by IS NULL OR status IN ('REVOKED','EXECUTED')),
    CHECK (decided_at >= requested_at AND closed_at >= requested_at)
);
CREATE UNIQUE INDEX one_open_custody_request ON custody.approvals(action, target_id)
    WHERE status IN ('PENDING','APPROVED');
CREATE INDEX approved_custody_work ON custody.approvals(decided_at, id) WHERE status = 'APPROVED';
ALTER TABLE custody.key_transitions ADD FOREIGN KEY (approval_id) REFERENCES custody.approvals;
ALTER TABLE custody.freezes ADD FOREIGN KEY (lift_approval_id) REFERENCES custody.approvals;

---------------------------------------------------------------------------
-- Guards and history (owned by deypay_custody_owner; never granted)
---------------------------------------------------------------------------
-- Mirrors deypay_domain::custody::KeyLifecycle::allows.
CREATE FUNCTION custody.key_transition_allowed(p_from text, p_to text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT (p_from, p_to) IN (
        ('PENDING_IMPORT', 'IMPORTED_ENCRYPTED'), ('PENDING_IMPORT', 'RETIRED'),
        ('IMPORTED_ENCRYPTED', 'ACTIVE'), ('IMPORTED_ENCRYPTED', 'RECOVERY_REQUIRED'),
        ('IMPORTED_ENCRYPTED', 'RETIRED'), ('IMPORTED_ENCRYPTED', 'COMPROMISED'),
        ('ACTIVE', 'SIGNING_SUSPENDED'), ('ACTIVE', 'ROTATION_PENDING'), ('ACTIVE', 'RECOVERY_REQUIRED'),
        ('ACTIVE', 'RETIRED'), ('ACTIVE', 'COMPROMISED'),
        ('SIGNING_SUSPENDED', 'ACTIVE'), ('SIGNING_SUSPENDED', 'ROTATION_PENDING'),
        ('SIGNING_SUSPENDED', 'RECOVERY_REQUIRED'), ('SIGNING_SUSPENDED', 'RETIRED'),
        ('SIGNING_SUSPENDED', 'COMPROMISED'),
        ('ROTATION_PENDING', 'RECOVERY_REQUIRED'), ('ROTATION_PENDING', 'RETIRED'), ('ROTATION_PENDING', 'COMPROMISED'),
        ('RECOVERY_REQUIRED', 'IMPORTED_ENCRYPTED'), ('RECOVERY_REQUIRED', 'RETIRED'),
        ('RECOVERY_REQUIRED', 'COMPROMISED'),
        ('RETIRED', 'COMPROMISED'));
$$;

CREATE FUNCTION custody.guard_root_key() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'ACTIVE' THEN
            RAISE EXCEPTION 'a root key is registered as the active key' USING ERRCODE = 'CU006';
        END IF;
        NEW.status_changed_at := NULL;
        RETURN NEW;
    END IF;
    IF (NEW.id, NEW.protector, NEW.key_reference, NEW.approval_reference, NEW.registered_by, NEW.registered_at)
       IS DISTINCT FROM
       (OLD.id, OLD.protector, OLD.key_reference, OLD.approval_reference, OLD.registered_by, OLD.registered_at) THEN
        RAISE EXCEPTION 'root key identity is immutable' USING ERRCODE = '55000';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status THEN
        IF NOT ((OLD.status = 'ACTIVE' AND NEW.status IN ('DECRYPT_ONLY','RETIRED'))
                OR (OLD.status = 'DECRYPT_ONLY' AND NEW.status = 'RETIRED')) THEN
            RAISE EXCEPTION 'root key cannot change from % to %', OLD.status, NEW.status USING ERRCODE = 'CU006';
        END IF;
        IF NEW.status = 'RETIRED' AND EXISTS (SELECT 1 FROM custody.wallet_keys k WHERE k.root_key_id = NEW.id) THEN
            RAISE EXCEPTION 'a root key that still wraps data keys cannot retire' USING ERRCODE = 'CU006';
        END IF;
        NEW.status_changed_at := now();
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_root_key BEFORE INSERT OR UPDATE ON custody.root_keys
    FOR EACH ROW EXECUTE FUNCTION custody.guard_root_key();
CREATE TRIGGER no_root_key_delete BEFORE DELETE OR TRUNCATE ON custody.root_keys
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- The binding never changes; the lifecycle follows key_transition_allowed;
-- key material is recorded once by the import and then changes only by a
-- root-key rewrap (same ciphertext) or a data-key rotation (next version).
CREATE FUNCTION custody.guard_wallet_key() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.lifecycle <> 'PENDING_IMPORT' OR NEW.cipher IS NOT NULL THEN
            RAISE EXCEPTION 'a wallet key starts as a pending import without key material' USING ERRCODE = 'CU003';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.id, NEW.customer_id, NEW.network_id, NEW.provider_id, NEW.address, NEW.algorithm, NEW.import_reference,
        NEW.created_at)
       IS DISTINCT FROM
       (OLD.id, OLD.customer_id, OLD.network_id, OLD.provider_id, OLD.address, OLD.algorithm, OLD.import_reference,
        OLD.created_at) THEN
        RAISE EXCEPTION 'a wallet key binding is immutable' USING ERRCODE = '55000';
    END IF;
    IF NEW.lifecycle IS DISTINCT FROM OLD.lifecycle THEN
        IF NOT custody.key_transition_allowed(OLD.lifecycle, NEW.lifecycle) THEN
            RAISE EXCEPTION 'a wallet key cannot change from % to %', OLD.lifecycle, NEW.lifecycle USING ERRCODE = 'CU003';
        END IF;
        NEW.lifecycle_changed_at := now();
    END IF;
    IF OLD.cipher IS NULL THEN
        IF NEW.cipher IS NOT NULL AND NOT (OLD.lifecycle = 'PENDING_IMPORT' AND NEW.lifecycle = 'IMPORTED_ENCRYPTED'
                                           AND NEW.encryption_version = 1) THEN
            RAISE EXCEPTION 'key material is recorded only by completing its import' USING ERRCODE = 'CU003';
        END IF;
    ELSIF (NEW.cipher, NEW.encryption_version, NEW.nonce, NEW.ciphertext, NEW.wrapped_dek, NEW.root_key_id,
           NEW.imported_at)
          IS DISTINCT FROM
          (OLD.cipher, OLD.encryption_version, OLD.nonce, OLD.ciphertext, OLD.wrapped_dek, OLD.root_key_id,
           OLD.imported_at) THEN
        IF NEW.cipher IS DISTINCT FROM OLD.cipher OR NEW.imported_at IS DISTINCT FROM OLD.imported_at
           OR NOT ((NEW.encryption_version = OLD.encryption_version AND NEW.nonce = OLD.nonce
                    AND NEW.ciphertext = OLD.ciphertext AND NEW.root_key_id <> OLD.root_key_id)
                   OR (NEW.encryption_version = OLD.encryption_version + 1 AND NEW.nonce <> OLD.nonce
                       AND NEW.ciphertext <> OLD.ciphertext AND NEW.wrapped_dek <> OLD.wrapped_dek)) THEN
            RAISE EXCEPTION 'key material changes only by a root-key rewrap or a data-key rotation'
                USING ERRCODE = 'CU003';
        END IF;
    END IF;
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_wallet_key BEFORE INSERT OR UPDATE ON custody.wallet_keys
    FOR EACH ROW EXECUTE FUNCTION custody.guard_wallet_key();
CREATE TRIGGER no_wallet_key_delete BEFORE DELETE OR TRUNCATE ON custody.wallet_keys
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Every lifecycle change is recorded with the actor its function declared;
-- a change made directly by an administrator is recorded as DATABASE.
CREATE FUNCTION custody.record_key_transition() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' OR NEW.lifecycle IS DISTINCT FROM OLD.lifecycle THEN
        INSERT INTO custody.key_transitions(wallet_key_id, from_lifecycle, to_lifecycle, actor_type, actor_id,
            approval_id, reason)
        VALUES (NEW.id, CASE WHEN TG_OP = 'UPDATE' THEN OLD.lifecycle END, NEW.lifecycle,
            coalesce(nullif(current_setting('custody.actor_type', true), ''), 'DATABASE'),
            nullif(current_setting('custody.actor_id', true), '')::uuid,
            nullif(current_setting('custody.approval_id', true), '')::uuid,
            coalesce(nullif(current_setting('custody.reason', true), ''), 'changed directly in the database'));
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER key_transition_history AFTER INSERT OR UPDATE ON custody.wallet_keys
    FOR EACH ROW EXECUTE FUNCTION custody.record_key_transition();

CREATE FUNCTION custody.guard_signing_authorization() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'AUTHORIZED' THEN
            RAISE EXCEPTION 'a signing authorization starts authorized' USING ERRCODE = 'CU008';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'AUTHORIZED'
       OR (NEW.id, NEW.operation_type, NEW.transaction_id, NEW.customer_proof_id, NEW.customer_id, NEW.wallet_profile_id,
           NEW.wallet_key_id, NEW.network_id, NEW.asset_id, NEW.asset_network_id, NEW.source_address,
           NEW.recipient_address, NEW.amount_minor, NEW.fee_minor, NEW.binding_digest, NEW.expires_at, NEW.created_at)
          IS DISTINCT FROM
          (OLD.id, OLD.operation_type, OLD.transaction_id, OLD.customer_proof_id, OLD.customer_id, OLD.wallet_profile_id,
           OLD.wallet_key_id, OLD.network_id, OLD.asset_id, OLD.asset_network_id, OLD.source_address,
           OLD.recipient_address, OLD.amount_minor, OLD.fee_minor, OLD.binding_digest, OLD.expires_at, OLD.created_at) THEN
        RAISE EXCEPTION 'a signing authorization is decided once and never rewritten' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_signing_authorization BEFORE INSERT OR UPDATE ON custody.signing_authorizations
    FOR EACH ROW EXECUTE FUNCTION custody.guard_signing_authorization();
CREATE TRIGGER no_signing_authorization_delete BEFORE DELETE OR TRUNCATE ON custody.signing_authorizations
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

CREATE FUNCTION custody.guard_approval() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PENDING' THEN
            RAISE EXCEPTION 'a custody request starts pending' USING ERRCODE = 'CU009';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.id, NEW.action, NEW.target_id, NEW.parameters, NEW.parameters_digest, NEW.reason, NEW.requested_by,
        NEW.requested_at, NEW.expires_at)
       IS DISTINCT FROM
       (OLD.id, OLD.action, OLD.target_id, OLD.parameters, OLD.parameters_digest, OLD.reason, OLD.requested_by,
        OLD.requested_at, OLD.expires_at)
       OR (OLD.decided_at IS NOT NULL AND (NEW.decided_by, NEW.decided_at, NEW.decision_reason)
                                           IS DISTINCT FROM (OLD.decided_by, OLD.decided_at, OLD.decision_reason))
       OR (NEW.status IS DISTINCT FROM OLD.status AND NOT (
            (OLD.status = 'PENDING' AND NEW.status IN ('APPROVED','REJECTED','REVOKED','EXPIRED','EXECUTED'))
            OR (OLD.status = 'APPROVED' AND NEW.status IN ('EXECUTED','FAILED','REVOKED'))))
       OR (NEW.status IS NOT DISTINCT FROM OLD.status AND OLD.status NOT IN ('PENDING','APPROVED')) THEN
        RAISE EXCEPTION 'a custody request moves forward once and is never rewritten' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_approval BEFORE INSERT OR UPDATE ON custody.approvals
    FOR EACH ROW EXECUTE FUNCTION custody.guard_approval();
CREATE TRIGGER no_approval_delete BEFORE DELETE OR TRUNCATE ON custody.approvals
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

---------------------------------------------------------------------------
-- Payments interface for execution decisions (owned by deypay_payments_owner
-- after payments-grants.psql; granted to deypay_custody_owner by
-- custody-grants.psql). The payments owner already updates both rows.
---------------------------------------------------------------------------
-- CUS-REV-001. Locks the financial transaction, then the customer proof
-- accepted for it, FOR SHARE until the caller's transaction ends, and returns
-- their state. Any change to either row (a proof revocation, a status change
-- such as a withdrawal cancellation) is an UPDATE, which conflicts with these
-- locks: it waits until the caller's decision commits or rolls back, and a
-- decision that locks after such a change committed reads its result. Code
-- that changes both rows must lock the transaction before the proof, as here.
CREATE FUNCTION payments.lock_execution_authorization(p_transaction uuid, p_proof uuid)
RETURNS TABLE(transaction_user_id uuid, transaction_type text, transaction_status text, source_asset_id uuid,
              source_amount_minor numeric, fee_asset_id uuid, fee_amount_minor numeric, proof_user_id uuid,
              proof_revoked_at timestamptz, proof_consumed_at timestamptz, proof_expires_at timestamptz,
              accepted_transaction_id uuid, operation_type text, binding_version integer, binding_digest text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    payment record;
    proof record;
BEGIN
    SELECT t.user_id, t.transaction_type, t.status::text AS status, t.source_asset_id,
           t.source_amount_minor::numeric AS source_amount_minor, t.fee_asset_id,
           t.fee_amount_minor::numeric AS fee_amount_minor INTO payment
    FROM payments.transactions t WHERE t.id = p_transaction FOR SHARE OF t;
    SELECT p.user_id, p.revoked_at, p.consumed_at, p.expires_at, p.accepted_transaction_id, c.operation_type,
           c.binding_version, c.binding_digest INTO proof
    FROM identity.transaction_proofs p JOIN identity.verification_challenges c ON c.id = p.challenge_id
    WHERE p.id = p_proof FOR SHARE OF p;
    RETURN QUERY SELECT payment.user_id, payment.transaction_type, payment.status, payment.source_asset_id,
        payment.source_amount_minor, payment.fee_asset_id, payment.fee_amount_minor, proof.user_id,
        proof.revoked_at, proof.consumed_at, proof.expires_at, proof.accepted_transaction_id, proof.operation_type,
        proof.binding_version, proof.binding_digest;
END;
$$;
REVOKE ALL ON FUNCTION payments.lock_execution_authorization(uuid,uuid) FROM PUBLIC;

---------------------------------------------------------------------------
-- Internal helpers (owned by deypay_custody_owner; never granted)
---------------------------------------------------------------------------
-- Declares who performs this transaction's lifecycle changes, for the history.
CREATE FUNCTION custody.set_actor(p_type text, p_actor uuid, p_approval uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM set_config('custody.actor_type', p_type, true);
    PERFORM set_config('custody.actor_id', coalesce(p_actor::text, ''), true);
    PERFORM set_config('custody.approval_id', coalesce(p_approval::text, ''), true);
    PERFORM set_config('custody.reason', coalesce(p_reason, ''), true);
END;
$$;

CREATE FUNCTION custody.audit(p_actor_type text, p_actor uuid, p_action text, p_resource_type text, p_resource uuid,
    p_reason text, p_metadata jsonb) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
    VALUES (p_actor_type, p_actor, p_action, p_resource_type, p_resource, p_reason,
        coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object('database_login', session_user::text));
$$;

CREATE FUNCTION custody.printable(p_text text, p_max integer) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT p_text IS NOT NULL AND btrim(p_text) <> '' AND length(p_text) <= p_max AND p_text !~ '[[:cntrl:]]';
$$;

-- Taken exclusively by every protective or dual-controlled change: waits for
-- signing decisions in flight and is seen by every later one.
CREATE FUNCTION custody.lock_for_protection() RETURNS bigint
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    UPDATE custody.signing_control c SET protection_generation = c.protection_generation + 1, updated_at = now()
    WHERE c.singleton RETURNING c.protection_generation;
$$;

-- The earliest current freeze covering this customer, key, network or token.
CREATE FUNCTION custody.blocking_freeze(p_customer uuid, p_wallet_key uuid, p_network uuid, p_asset_network uuid)
RETURNS uuid
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT f.id FROM custody.freezes f
    WHERE f.lifted_at IS NULL
      AND (f.scope = 'GLOBAL' OR f.customer_id = p_customer OR f.wallet_key_id = p_wallet_key
           OR f.network_id = p_network OR f.asset_network_id = p_asset_network)
    ORDER BY f.placed_at, f.id LIMIT 1;
$$;

-- The customer-facing terms a withdrawal proof is bound to (SEC-TXN-002):
-- operation, customer, wallet, token on its network (asset, network and
-- contract), canonical recipient, amount and fee. Binding version 1 carries no
-- memo: networks that need one are refused.
CREATE FUNCTION custody.signing_binding(p_operation text, p_customer uuid, p_wallet uuid, p_asset_network uuid,
    p_recipient text, p_amount numeric, p_fee numeric) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT encode(sha256(convert_to(jsonb_build_array(p_operation, 1, p_customer::text, p_wallet::text,
        p_asset_network::text, p_recipient, trunc(p_amount)::text, trunc(p_fee)::text)::text, 'UTF8')), 'hex');
$$;

-- The state a dual-controlled action applies to, or an error when it does not
-- apply now. The request stores it; the approval requires it unchanged.
CREATE FUNCTION custody.approval_target(p_action text, p_target uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    wallet_key custody.wallet_keys%ROWTYPE;
    lift_target custody.freezes%ROWTYPE;
    source_root custody.root_keys%ROWTYPE;
    target_root custody.root_keys%ROWTYPE;
    allowed boolean;
BEGIN
    IF p_action = 'LIFT_FREEZE' THEN
        SELECT * INTO lift_target FROM custody.freezes f WHERE f.id = p_target;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'unknown freeze' USING ERRCODE = 'CU002';
        END IF;
        IF lift_target.lifted_at IS NOT NULL THEN
            RAISE EXCEPTION 'this freeze was already lifted' USING ERRCODE = 'CU009';
        END IF;
        RETURN jsonb_build_object('freeze_id', lift_target.id, 'scope', lift_target.scope, 'customer_id', lift_target.customer_id,
            'wallet_key_id', lift_target.wallet_key_id, 'network_id', lift_target.network_id,
            'asset_network_id', lift_target.asset_network_id, 'reason', lift_target.reason);
    ELSIF p_action = 'REWRAP_ROOT_KEY' THEN
        SELECT * INTO source_root FROM custody.root_keys r WHERE r.id = p_target;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'unknown root key' USING ERRCODE = 'CU002';
        END IF;
        SELECT * INTO target_root FROM custody.root_keys r WHERE r.status = 'ACTIVE';
        IF source_root.status <> 'DECRYPT_ONLY' OR target_root.id IS NULL THEN
            RAISE EXCEPTION 'only a decrypt-only root key is rewrapped, to the active root key' USING ERRCODE = 'CU006';
        END IF;
        RETURN jsonb_build_object('from_root_key_id', source_root.id, 'from_protector', source_root.protector,
            'from_key_reference', source_root.key_reference, 'to_root_key_id', target_root.id,
            'to_protector', target_root.protector, 'to_key_reference', target_root.key_reference);
    ELSIF p_action IN ('ACTIVATE_KEY','RESUME_KEY','BEGIN_KEY_ROTATION','RETIRE_KEY','MARK_COMPROMISED',
                       'ROTATE_DATA_KEY','VERIFY_RECOVERY') THEN
        SELECT * INTO wallet_key FROM custody.wallet_keys k WHERE k.id = p_target;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'unknown wallet key' USING ERRCODE = 'CU002';
        END IF;
        allowed := CASE p_action
            WHEN 'ACTIVATE_KEY' THEN wallet_key.lifecycle = 'IMPORTED_ENCRYPTED'
            WHEN 'RESUME_KEY' THEN wallet_key.lifecycle = 'SIGNING_SUSPENDED'
            WHEN 'BEGIN_KEY_ROTATION' THEN wallet_key.lifecycle IN ('ACTIVE','SIGNING_SUSPENDED')
            WHEN 'RETIRE_KEY' THEN custody.key_transition_allowed(wallet_key.lifecycle, 'RETIRED')
            WHEN 'MARK_COMPROMISED' THEN custody.key_transition_allowed(wallet_key.lifecycle, 'COMPROMISED')
            WHEN 'ROTATE_DATA_KEY' THEN wallet_key.lifecycle IN ('IMPORTED_ENCRYPTED','ACTIVE','SIGNING_SUSPENDED',
                                                                 'ROTATION_PENDING')
            WHEN 'VERIFY_RECOVERY' THEN wallet_key.lifecycle = 'RECOVERY_REQUIRED' AND wallet_key.cipher IS NOT NULL
        END;
        IF NOT allowed THEN
            RAISE EXCEPTION '% does not apply to a % key', p_action, wallet_key.lifecycle USING ERRCODE = 'CU003';
        END IF;
        RETURN jsonb_build_object('wallet_key_id', wallet_key.id, 'customer_id', wallet_key.customer_id,
            'network_id', wallet_key.network_id, 'address', wallet_key.address, 'algorithm', wallet_key.algorithm,
            'lifecycle', wallet_key.lifecycle, 'encryption_version', wallet_key.encryption_version,
            'root_key_id', wallet_key.root_key_id);
    END IF;
    RAISE EXCEPTION 'unsupported custody action' USING ERRCODE = 'CU001';
END;
$$;

CREATE FUNCTION custody.approval_digest(p_action text, p_target uuid, p_parameters jsonb) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT encode(sha256(convert_to(jsonb_build_array('CUSTODY_APPROVAL', 1, p_action, p_target::text,
        p_parameters)::text, 'UTF8')), 'hex');
$$;

-- An approved custody-signer job of one of these actions, locked until the
-- caller's transaction ends. Its approved status is the only key to the work.
CREATE FUNCTION custody.claimed_job(p_approval uuid, p_actions text[]) RETURNS custody.approvals
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    job custody.approvals%ROWTYPE;
BEGIN
    SELECT * INTO job FROM custody.approvals a WHERE a.id = p_approval FOR UPDATE;
    IF NOT FOUND OR job.status <> 'APPROVED' OR NOT (job.action = ANY (p_actions)) THEN
        RAISE EXCEPTION 'this custody job is not an approved %', array_to_string(p_actions, ' or ')
            USING ERRCODE = 'CU010';
    END IF;
    RETURN job;
END;
$$;

CREATE FUNCTION custody.close_job(p_job custody.approvals, p_status text, p_reason text) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    UPDATE custody.approvals a SET status = p_status, closed_at = now(), closing_reason = p_reason
    WHERE a.id = p_job.id;
    PERFORM custody.audit('SYSTEM', NULL, 'CUSTODY_' || p_job.action || '_' || p_status, 'custody.approval', p_job.id,
        p_reason, jsonb_build_object('target_id', p_job.target_id, 'component', 'custody-signer'));
END;
$$;

---------------------------------------------------------------------------
-- Custody signer interface (deypay_custody_signer)
---------------------------------------------------------------------------
CREATE FUNCTION custody.active_root_key() RETURNS TABLE(root_key_id uuid, protector text, key_reference text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT r.id, r.protector, r.key_reference FROM custody.root_keys r WHERE r.status = 'ACTIVE';
$$;

-- Starts (or resumes) the import of the key controlling a customer's own
-- deposit address. The signer has already verified that the key controls the
-- address; the database verifies that the address is that customer's current,
-- memo-free deposit address on that network and binds the record to it.
-- Idempotent on the address and import reference; any mismatch is a conflict.
CREATE FUNCTION custody.begin_key_import(p_customer uuid, p_network uuid, p_address text, p_algorithm text,
    p_import_reference text)
RETURNS TABLE(wallet_key_id uuid, lifecycle text, replayed boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    family text;
    canonical text;
    provider uuid;
    existing custody.wallet_keys%ROWTYPE;
    created uuid;
BEGIN
    IF p_customer IS NULL OR p_network IS NULL OR p_address IS NULL OR p_algorithm IS NULL
       OR p_import_reference IS NULL OR length(p_import_reference) NOT BETWEEN 1 AND 128
       OR p_import_reference !~ '^[!-~]+$' THEN
        RAISE EXCEPTION 'a customer, network, address, algorithm and import reference are required'
            USING ERRCODE = 'CU001';
    END IF;
    SELECT n.chain_family INTO family FROM wallets.networks n WHERE n.id = p_network;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown network' USING ERRCODE = 'CU002';
    END IF;
    IF p_algorithm IS DISTINCT FROM (CASE family WHEN 'SOLANA' THEN 'ED25519' WHEN 'EVM' THEN 'SECP256K1' END) THEN
        RAISE EXCEPTION 'a % network does not use % keys', family, p_algorithm USING ERRCODE = 'CU001';
    END IF;
    canonical := wallets.canonical_address(family, p_address);
    IF canonical IS DISTINCT FROM p_address THEN
        RAISE EXCEPTION 'not a canonical % address', family USING ERRCODE = 'CU001';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('deypay.custody.key|' || p_network::text || '|' || canonical, 0));
    SELECT * INTO existing FROM custody.wallet_keys k WHERE k.network_id = p_network AND k.address = canonical;
    IF FOUND THEN
        IF existing.customer_id <> p_customer OR existing.algorithm <> p_algorithm
           OR existing.import_reference <> p_import_reference THEN
            RAISE EXCEPTION 'this address already has a different custody record' USING ERRCODE = 'CU004';
        END IF;
        RETURN QUERY SELECT existing.id, existing.lifecycle, true;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM custody.wallet_keys k WHERE k.import_reference = p_import_reference) THEN
        RAISE EXCEPTION 'this import reference belongs to another key' USING ERRCODE = 'CU004';
    END IF;
    IF EXISTS (SELECT 1 FROM wallets.wallet_addresses a JOIN wallets.wallet_profiles w ON w.id = a.wallet_profile_id
               WHERE a.network_id = p_network AND a.address = canonical
                 AND (w.user_id <> p_customer OR a.memo_tag IS NOT NULL)) THEN
        RAISE EXCEPTION 'the address is shared or belongs to another customer' USING ERRCODE = 'CU005';
    END IF;
    SELECT a.provider_id INTO provider
    FROM wallets.wallet_addresses a JOIN wallets.wallet_profiles w ON w.id = a.wallet_profile_id
    WHERE a.network_id = p_network AND a.address = canonical AND w.user_id = p_customer
      AND a.status IN ('PENDING_VERIFICATION','ACTIVE','SUSPENDED')
    ORDER BY a.created_at, a.id LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'the address is not a current deposit address of this customer' USING ERRCODE = 'CU005';
    END IF;
    created := gen_random_uuid();
    PERFORM custody.set_actor('CUSTODY_SIGNER', NULL, NULL, 'key import started');
    INSERT INTO custody.wallet_keys(id, customer_id, network_id, provider_id, address, algorithm, import_reference)
    VALUES (created, p_customer, p_network, provider, canonical, p_algorithm, p_import_reference);
    PERFORM custody.audit('SYSTEM', NULL, 'CUSTODY_KEY_IMPORT_STARTED', 'custody.wallet_key', created, NULL,
        jsonb_build_object('network_id', p_network, 'address', canonical, 'algorithm', p_algorithm,
            'component', 'custody-signer'));
    RETURN QUERY SELECT created, 'PENDING_IMPORT'::text, false;
END;
$$;

-- Records the sealed key under the active root key: PENDING_IMPORT becomes
-- IMPORTED_ENCRYPTED, never ACTIVE. Replays of a completed import change nothing.
CREATE FUNCTION custody.complete_key_import(p_key uuid, p_nonce bytea, p_ciphertext bytea, p_wrapped_dek bytea,
    p_root_key uuid)
RETURNS TABLE(lifecycle text, replayed boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    wallet_key custody.wallet_keys%ROWTYPE;
    root_status text;
BEGIN
    SELECT * INTO wallet_key FROM custody.wallet_keys k WHERE k.id = p_key FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown wallet key' USING ERRCODE = 'CU002';
    END IF;
    IF wallet_key.lifecycle <> 'PENDING_IMPORT' THEN
        IF wallet_key.cipher IS NOT NULL THEN
            RETURN QUERY SELECT wallet_key.lifecycle, true;
            RETURN;
        END IF;
        RAISE EXCEPTION 'this import was abandoned' USING ERRCODE = 'CU003';
    END IF;
    SELECT r.status INTO root_status FROM custody.root_keys r WHERE r.id = p_root_key FOR SHARE;
    IF root_status IS DISTINCT FROM 'ACTIVE' THEN
        RAISE EXCEPTION 'key material must be wrapped by the active root key' USING ERRCODE = 'CU006';
    END IF;
    PERFORM custody.set_actor('CUSTODY_SIGNER', NULL, NULL, 'key material sealed and recorded');
    UPDATE custody.wallet_keys k SET lifecycle = 'IMPORTED_ENCRYPTED', cipher = 'XCHACHA20POLY1305',
        encryption_version = 1, nonce = p_nonce, ciphertext = p_ciphertext, wrapped_dek = p_wrapped_dek,
        root_key_id = p_root_key, imported_at = now()
    WHERE k.id = p_key;
    PERFORM custody.audit('SYSTEM', NULL, 'CUSTODY_KEY_IMPORTED', 'custody.wallet_key', p_key, NULL,
        jsonb_build_object('root_key_id', p_root_key, 'encryption_version', 1, 'component', 'custody-signer'));
    RETURN QUERY SELECT 'IMPORTED_ENCRYPTED'::text, false;
END;
$$;

-- Claims one approved data-key rotation, root-key rewrap or recovery
-- verification for this transaction. The row lock is the lease: it lasts
-- until the transaction ends, a crashed signer's session releases it, and
-- only committed work is kept.
CREATE FUNCTION custody.claim_custody_job()
RETURNS TABLE(approval_id uuid, action text, target_id uuid, parameters jsonb)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    job custody.approvals%ROWTYPE;
BEGIN
    SELECT * INTO job FROM custody.approvals a
    WHERE a.status = 'APPROVED' AND a.action IN ('ROTATE_DATA_KEY','REWRAP_ROOT_KEY','VERIFY_RECOVERY')
    ORDER BY a.decided_at, a.id LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    RETURN QUERY SELECT job.id, job.action, job.target_id, job.parameters;
END;
$$;

-- The sealed key a claimed data-key rotation or recovery verification works
-- on, locked for this transaction. Nothing else releases key material.
CREATE FUNCTION custody.job_key_material(p_approval uuid)
RETURNS TABLE(wallet_key_id uuid, customer_id uuid, network_id uuid, address text, algorithm text,
              lifecycle text, encryption_version integer, nonce bytea, ciphertext bytea, wrapped_dek bytea,
              root_key_id uuid, protector text, key_reference text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    job custody.approvals%ROWTYPE := custody.claimed_job(p_approval, ARRAY['ROTATE_DATA_KEY','VERIFY_RECOVERY']);
BEGIN
    RETURN QUERY
    SELECT k.id, k.customer_id, k.network_id, k.address, k.algorithm, k.lifecycle, k.encryption_version, k.nonce,
           k.ciphertext, k.wrapped_dek, k.root_key_id, r.protector, r.key_reference
    FROM custody.wallet_keys k JOIN custody.root_keys r ON r.id = k.root_key_id
    WHERE k.id = job.target_id
    FOR UPDATE OF k;
END;
$$;

-- Replaces a key's data key: the same key re-sealed under a fresh DEK with
-- the next encryption version, wrapped by the active root key.
CREATE FUNCTION custody.complete_data_key_rotation(p_approval uuid, p_encryption_version integer, p_nonce bytea,
    p_ciphertext bytea, p_wrapped_dek bytea, p_root_key uuid) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    job custody.approvals%ROWTYPE := custody.claimed_job(p_approval, ARRAY['ROTATE_DATA_KEY']);
    current_version integer;
    root_status text;
BEGIN
    SELECT k.encryption_version INTO current_version FROM custody.wallet_keys k WHERE k.id = job.target_id FOR UPDATE;
    IF current_version IS NULL OR p_encryption_version IS DISTINCT FROM current_version + 1
       OR (job.parameters ->> 'encryption_version')::integer IS DISTINCT FROM current_version THEN
        RAISE EXCEPTION 'the rotation must produce the next encryption version' USING ERRCODE = 'CU003';
    END IF;
    SELECT r.status INTO root_status FROM custody.root_keys r WHERE r.id = p_root_key FOR SHARE;
    IF root_status IS DISTINCT FROM 'ACTIVE' THEN
        RAISE EXCEPTION 'a rotated data key must be wrapped by the active root key' USING ERRCODE = 'CU006';
    END IF;
    UPDATE custody.wallet_keys k SET encryption_version = p_encryption_version, nonce = p_nonce,
        ciphertext = p_ciphertext, wrapped_dek = p_wrapped_dek, root_key_id = p_root_key
    WHERE k.id = job.target_id;
    PERFORM custody.close_job(job, 'EXECUTED', 'data key rotated to encryption version ' || p_encryption_version);
    RETURN p_encryption_version;
END;
$$;

-- The custody signer decrypted the key and re-derived its address: the
-- record returns to IMPORTED_ENCRYPTED and needs a new dual-controlled
-- activation before it signs again.
CREATE FUNCTION custody.complete_recovery_verification(p_approval uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    job custody.approvals%ROWTYPE := custody.claimed_job(p_approval, ARRAY['VERIFY_RECOVERY']);
BEGIN
    PERFORM custody.set_actor('CUSTODY_SIGNER', NULL, job.id, 'recovery verified: the key decrypts and controls its address');
    UPDATE custody.wallet_keys k SET lifecycle = 'IMPORTED_ENCRYPTED' WHERE k.id = job.target_id;
    PERFORM custody.close_job(job, 'EXECUTED', 'key verified; activation requires a new dual-controlled approval');
    RETURN 'IMPORTED_ENCRYPTED';
END;
$$;

-- Closes a claimed job that cannot succeed. A key that failed authentication
-- or its address check is moved to RECOVERY_REQUIRED where that is allowed.
CREATE FUNCTION custody.fail_custody_job(p_approval uuid, p_failure text, p_failed_key uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    job custody.approvals%ROWTYPE :=
        custody.claimed_job(p_approval, ARRAY['ROTATE_DATA_KEY','REWRAP_ROOT_KEY','VERIFY_RECOVERY']);
    failed_lifecycle text;
BEGIN
    IF NOT custody.printable(p_failure, 500) THEN
        RAISE EXCEPTION 'a failure description is required' USING ERRCODE = 'CU001';
    END IF;
    IF p_failed_key IS NOT NULL THEN
        SELECT k.lifecycle INTO failed_lifecycle FROM custody.wallet_keys k WHERE k.id = p_failed_key FOR UPDATE;
        IF failed_lifecycle IS NULL THEN
            RAISE EXCEPTION 'unknown wallet key' USING ERRCODE = 'CU002';
        END IF;
        -- Moving away from signing needs no freeze lock: a signing decision
        -- waits for this key's row lock and then sees the new lifecycle.
        IF custody.key_transition_allowed(failed_lifecycle, 'RECOVERY_REQUIRED') THEN
            PERFORM custody.set_actor('CUSTODY_SIGNER', NULL, job.id, p_failure);
            UPDATE custody.wallet_keys k SET lifecycle = 'RECOVERY_REQUIRED' WHERE k.id = p_failed_key;
        END IF;
    END IF;
    PERFORM custody.close_job(job, 'FAILED', p_failure);
    RETURN 'FAILED';
END;
$$;

-- Up to p_limit keys still wrapped by the decrypt-only root key of a claimed
-- rewrap, locked; keys locked elsewhere wait for a later batch.
CREATE FUNCTION custody.rewrap_batch(p_approval uuid, p_limit integer)
RETURNS TABLE(wallet_key_id uuid, customer_id uuid, network_id uuid, address text, algorithm text,
              lifecycle text, encryption_version integer, nonce bytea, ciphertext bytea, wrapped_dek bytea,
              root_key_id uuid, protector text, key_reference text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    job custody.approvals%ROWTYPE := custody.claimed_job(p_approval, ARRAY['REWRAP_ROOT_KEY']);
BEGIN
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 500 THEN
        RAISE EXCEPTION 'a batch holds 1 to 500 keys' USING ERRCODE = 'CU001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM custody.root_keys r
                   WHERE r.id = (job.parameters ->> 'to_root_key_id')::uuid AND r.status = 'ACTIVE') THEN
        RAISE EXCEPTION 'the rewrap target is no longer the active root key' USING ERRCODE = 'CU006';
    END IF;
    RETURN QUERY
    SELECT k.id, k.customer_id, k.network_id, k.address, k.algorithm, k.lifecycle, k.encryption_version, k.nonce,
           k.ciphertext, k.wrapped_dek, k.root_key_id, r.protector, r.key_reference
    FROM custody.wallet_keys k JOIN custody.root_keys r ON r.id = k.root_key_id
    WHERE k.root_key_id = job.target_id
    ORDER BY k.id LIMIT p_limit
    FOR UPDATE OF k SKIP LOCKED;
END;
$$;

CREATE FUNCTION custody.record_rewrap(p_approval uuid, p_key uuid, p_wrapped_dek bytea) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    job custody.approvals%ROWTYPE := custody.claimed_job(p_approval, ARRAY['REWRAP_ROOT_KEY']);
    target_root uuid := (job.parameters ->> 'to_root_key_id')::uuid;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM custody.root_keys r WHERE r.id = target_root AND r.status = 'ACTIVE') THEN
        RAISE EXCEPTION 'the rewrap target is no longer the active root key' USING ERRCODE = 'CU006';
    END IF;
    UPDATE custody.wallet_keys k SET wrapped_dek = p_wrapped_dek, root_key_id = target_root
    WHERE k.id = p_key AND k.root_key_id = job.target_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'this key is not wrapped by the root key being retired' USING ERRCODE = 'CU006';
    END IF;
END;
$$;

-- Completes a rewrap once no key still uses the old root key, which retires.
CREATE FUNCTION custody.finish_root_rewrap(p_approval uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    job custody.approvals%ROWTYPE := custody.claimed_job(p_approval, ARRAY['REWRAP_ROOT_KEY']);
BEGIN
    IF EXISTS (SELECT 1 FROM custody.wallet_keys k WHERE k.root_key_id = job.target_id) THEN
        RETURN false;
    END IF;
    UPDATE custody.root_keys r SET status = 'RETIRED' WHERE r.id = job.target_id;
    PERFORM custody.close_job(job, 'EXECUTED', 'every data key is wrapped by the active root key; the old root key retired');
    RETURN true;
END;
$$;

-- Authorizations awaiting a signing decision on the chain families this
-- signer build can sign. Expired ones are included so the gate closes them.
CREATE FUNCTION custody.signing_candidates(p_chain_families text[], p_limit integer) RETURNS SETOF uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT s.id FROM custody.signing_authorizations s JOIN wallets.networks n ON n.id = s.network_id
    WHERE s.status = 'AUTHORIZED' AND n.chain_family = ANY (coalesce(p_chain_families, '{}'::text[]))
    ORDER BY s.created_at, s.id
    LIMIT least(greatest(coalesce(p_limit, 0), 0), 100);
$$;

-- Every signing check (checks 1–13 and 15; the callers check 14, duplicate
-- consumption) for an authorization the caller has locked while holding the
-- freeze lock: SIGN, DEFER (blocked for now: retried until the authorization
-- expires), REFUSED or EXPIRED, with the reason.
CREATE FUNCTION custody.signing_verdict(p_request custody.signing_authorizations)
RETURNS TABLE(verdict text, verdict_reason text)
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    request custody.signing_authorizations%ROWTYPE := p_request;
    wallet_key custody.wallet_keys%ROWTYPE;
    authorization_state record;
    network record;
    mapping record;
    ceiling_minor numeric;
    frozen uuid;
    held boolean;
    restricted text[];
    outcome text;
    explanation text;
BEGIN
    -- 13 expiry
    IF request.expires_at <= clock_timestamp() THEN
        outcome := 'EXPIRED';
        explanation := 'the authorization expired before signing';
    END IF;
    -- 1 operation, 7 amount, 8 fee, 6 recipient: the stored intent still carries its binding.
    IF outcome IS NULL AND (request.operation_type <> 'WITHDRAWAL'
        OR custody.signing_binding(request.operation_type, request.customer_id, request.wallet_profile_id,
               request.asset_network_id, request.recipient_address, request.amount_minor, request.fee_minor)
           <> request.binding_digest) THEN
        outcome := 'REFUSED';
        explanation := 'the authorization no longer matches its binding';
    END IF;
    -- 9 customer authorization, 12 revocation, and 3 customer, 1 operation, 7 amount and 8 fee:
    -- the reserved withdrawal and its customer proof, locked FOR SHARE until this transaction
    -- ends, so no revocation or cancellation commits between this read and the decision's
    -- commit (CUS-REV-001).
    IF outcome IS NULL THEN
        SELECT * INTO authorization_state
        FROM payments.lock_execution_authorization(request.transaction_id, request.customer_proof_id);
        IF authorization_state.proof_user_id IS NULL OR authorization_state.proof_user_id <> request.customer_id
           OR authorization_state.proof_consumed_at IS NULL
           OR authorization_state.accepted_transaction_id IS DISTINCT FROM request.transaction_id
           OR authorization_state.operation_type IS DISTINCT FROM request.operation_type
           OR authorization_state.binding_version IS DISTINCT FROM 1
           OR authorization_state.binding_digest IS DISTINCT FROM request.binding_digest THEN
            outcome := 'REFUSED';
            explanation := 'the customer authorization does not match';
        ELSIF authorization_state.proof_revoked_at IS NOT NULL THEN
            outcome := 'REFUSED';
            explanation := 'the customer authorization was revoked';
        ELSIF authorization_state.transaction_user_id IS NULL
           OR authorization_state.transaction_user_id <> request.customer_id
           OR authorization_state.transaction_type <> request.operation_type
           OR authorization_state.source_asset_id IS DISTINCT FROM request.asset_id
           OR authorization_state.source_amount_minor IS DISTINCT FROM request.amount_minor
           OR coalesce(authorization_state.fee_amount_minor, 0) <> request.fee_minor
           OR (authorization_state.fee_asset_id IS NOT NULL AND authorization_state.fee_asset_id <> request.asset_id) THEN
            outcome := 'REFUSED';
            explanation := 'the financial transaction does not match the authorization';
        ELSIF authorization_state.transaction_status <> 'RESERVED' THEN
            outcome := 'REFUSED';
            explanation := 'the withdrawal is no longer awaiting signing';
        END IF;
    END IF;
    -- 15 key lifecycle and 2 wallet binding
    IF outcome IS NULL THEN
        SELECT * INTO wallet_key FROM custody.wallet_keys k WHERE k.id = request.wallet_key_id FOR SHARE;
        IF wallet_key.customer_id <> request.customer_id OR wallet_key.network_id <> request.network_id
           OR wallet_key.address <> request.source_address THEN
            outcome := 'REFUSED';
            explanation := 'the key is not bound to this wallet';
        ELSIF wallet_key.lifecycle IN ('RETIRED','COMPROMISED') THEN
            outcome := 'REFUSED';
            explanation := 'the key is ' || lower(wallet_key.lifecycle);
        ELSIF wallet_key.lifecycle <> 'ACTIVE' THEN
            outcome := 'DEFER';
            explanation := 'the key is not active: ' || lower(wallet_key.lifecycle);
        ELSIF NOT EXISTS (SELECT 1 FROM wallets.wallet_addresses a
                          WHERE a.wallet_profile_id = request.wallet_profile_id AND a.network_id = request.network_id
                            AND a.asset_network_id = request.asset_network_id
                            AND a.address = request.source_address AND a.status = 'ACTIVE') THEN
            outcome := 'DEFER';
            explanation := 'the source address is not an active address of this wallet';
        END IF;
    END IF;
    -- 2 wallet and 3 customer restrictions (wallet status, account status and restrictions, KYC)
    IF outcome IS NULL THEN
        restricted := wallets.restrictions(request.wallet_profile_id);
        IF cardinality(restricted) > 0 THEN
            outcome := 'DEFER';
            explanation := 'the wallet or customer is restricted: ' || array_to_string(restricted, ', ');
        END IF;
    END IF;
    -- 4 network, 5 asset and 6 recipient
    IF outcome IS NULL THEN
        SELECT n.chain_family, n.enabled, n.withdrawals_enabled, n.memo_required INTO network
        FROM wallets.networks n WHERE n.id = request.network_id;
        SELECT m.asset_id, m.network_id, m.status, m.withdrawal_enabled INTO mapping
        FROM wallets.asset_networks m WHERE m.id = request.asset_network_id;
        IF mapping.asset_id <> request.asset_id OR mapping.network_id <> request.network_id
           OR wallets.canonical_address(network.chain_family, request.recipient_address)
              IS DISTINCT FROM request.recipient_address THEN
            outcome := 'REFUSED';
            explanation := 'the token, network or recipient is not valid for this withdrawal';
        ELSIF network.memo_required THEN
            outcome := 'REFUSED';
            explanation := 'networks that need a memo are not supported';
        ELSIF NOT (network.enabled AND network.withdrawals_enabled AND mapping.status = 'ENABLED'
                   AND mapping.withdrawal_enabled) THEN
            outcome := 'DEFER';
            explanation := 'withdrawals are not enabled for this token on this network';
        END IF;
    END IF;
    -- 10 policy: reconciliation holds and the administrator's signing activation and ceiling
    IF outcome IS NULL THEN
        SELECT c.on_hold INTO held FROM ledger.asset_controls(request.asset_id) c;
        SELECT a.max_operation_minor INTO ceiling_minor FROM custody.signing_activations a
        WHERE a.asset_network_id = request.asset_network_id AND a.operation_type = request.operation_type
          AND a.deactivated_at IS NULL;
        IF held THEN
            outcome := 'DEFER';
            explanation := 'the asset is on hold pending reconciliation';
        ELSIF ceiling_minor IS NULL THEN
            outcome := 'DEFER';
            explanation := 'signing is not activated for this token on this network';
        ELSIF request.amount_minor > ceiling_minor THEN
            outcome := 'REFUSED';
            explanation := 'the amount exceeds the activated per-operation ceiling';
        END IF;
    END IF;
    -- 11 freezes
    IF outcome IS NULL THEN
        frozen := custody.blocking_freeze(request.customer_id, request.wallet_key_id, request.network_id,
                                          request.asset_network_id);
        IF frozen IS NOT NULL THEN
            outcome := 'DEFER';
            explanation := 'signing is frozen';
        END IF;
    END IF;

    RETURN QUERY SELECT coalesce(outcome, 'SIGN'), explanation;
END;
$$;

-- The authorization, locked until the caller's transaction ends together with
-- the freeze lock, if it may be signed now; raises otherwise. Every function
-- that releases key material or records a signature passes through here, so
-- none relies on what an earlier call in the transaction decided.
CREATE FUNCTION custody.signable(p_authorization uuid) RETURNS custody.signing_authorizations
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    request custody.signing_authorizations%ROWTYPE;
    decided text;
BEGIN
    PERFORM 1 FROM custody.signing_control c WHERE c.singleton FOR SHARE;
    SELECT * INTO request FROM custody.signing_authorizations s WHERE s.id = p_authorization FOR UPDATE;
    IF NOT FOUND OR request.status <> 'AUTHORIZED' THEN
        RAISE EXCEPTION 'this authorization is not awaiting signing' USING ERRCODE = 'CU010';
    END IF;
    SELECT v.verdict INTO decided FROM custody.signing_verdict(request) v;
    IF decided IS DISTINCT FROM 'SIGN' THEN
        RAISE EXCEPTION 'this authorization may not be signed now' USING ERRCODE = 'CU010';
    END IF;
    RETURN request;
END;
$$;

-- The signing decision. It holds the freeze lock shared and the authorization
-- exclusively until the caller's transaction ends, so a freeze, suspension or
-- revocation cannot commit before the signature is recorded in the same
-- transaction. Returns SIGN, DEFER, REFUSED or EXPIRED (both recorded as
-- final) or UNAVAILABLE (unknown, already decided, or being decided by
-- another signer).
CREATE FUNCTION custody.begin_signing(p_authorization uuid) RETURNS TABLE(decision text, reason text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    request custody.signing_authorizations%ROWTYPE;
    outcome text;
    explanation text;
BEGIN
    -- Serialize with freezes, suspensions, revocations and dual-controlled changes.
    PERFORM 1 FROM custody.signing_control c WHERE c.singleton FOR SHARE;
    SELECT * INTO request FROM custody.signing_authorizations s WHERE s.id = p_authorization FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'UNAVAILABLE'::text, 'unknown or being decided by another signer'::text;
        RETURN;
    END IF;
    -- 14 duplicate consumption
    IF request.status <> 'AUTHORIZED' THEN
        RETURN QUERY SELECT 'UNAVAILABLE'::text, ('already ' || lower(request.status))::text;
        RETURN;
    END IF;
    SELECT v.verdict, v.verdict_reason INTO outcome, explanation FROM custody.signing_verdict(request) v;
    IF outcome IN ('REFUSED','EXPIRED') THEN
        UPDATE custody.signing_authorizations s SET status = outcome, decided_at = now(), decision_reason = explanation
        WHERE s.id = request.id;
        PERFORM custody.audit('SYSTEM', NULL, 'CUSTODY_SIGNING_' || outcome, 'custody.signing_authorization',
            request.id, explanation, jsonb_build_object('transaction_id', request.transaction_id,
                'component', 'custody-signer'));
    END IF;
    RETURN QUERY SELECT outcome, explanation;
END;
$$;

-- The intent and sealed key of an authorization that may be signed now (every
-- check re-run in this transaction); nothing else is ever released.
CREATE FUNCTION custody.signing_material(p_authorization uuid)
RETURNS TABLE(transaction_id uuid, operation_type text, chain_family text, chain_identifier text,
              token_contract text, token_decimals smallint, source_address text, recipient_address text,
              amount_minor text, fee_minor text, binding_digest text, wallet_key_id uuid, customer_id uuid,
              network_id uuid, algorithm text, encryption_version integer, nonce bytea, ciphertext bytea,
              wrapped_dek bytea, root_key_id uuid, protector text, key_reference text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    request custody.signing_authorizations%ROWTYPE := custody.signable(p_authorization);
BEGIN
    RETURN QUERY
    SELECT s.transaction_id, s.operation_type, n.chain_family, n.chain_identifier::text, m.token_contract::text,
           m.token_decimals, s.source_address, s.recipient_address, s.amount_minor::text, s.fee_minor::text,
           s.binding_digest, k.id, k.customer_id, k.network_id, k.algorithm, k.encryption_version, k.nonce,
           k.ciphertext, k.wrapped_dek, k.root_key_id, r.protector, r.key_reference
    FROM custody.signing_authorizations s
    JOIN custody.wallet_keys k ON k.id = s.wallet_key_id
    JOIN custody.root_keys r ON r.id = k.root_key_id
    JOIN wallets.networks n ON n.id = s.network_id
    JOIN wallets.asset_networks m ON m.id = s.asset_network_id
    WHERE s.id = request.id;
END;
$$;

-- Consumes the authorization with the payload the signer built from its
-- intent, once, and only if it may still be signed: every check runs again in
-- this transaction, under the freeze lock.
CREATE FUNCTION custody.record_signature(p_authorization uuid, p_signed_payload bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    request custody.signing_authorizations%ROWTYPE;
BEGIN
    IF p_signed_payload IS NULL OR length(p_signed_payload) NOT BETWEEN 1 AND 65536 THEN
        RAISE EXCEPTION 'a signed payload is required' USING ERRCODE = 'CU001';
    END IF;
    request := custody.signable(p_authorization);
    UPDATE custody.signing_authorizations s SET status = 'SIGNED', decided_at = now(), decision_reason = 'signed',
        signed_payload = p_signed_payload, signed_payload_sha256 = sha256(p_signed_payload),
        signed_by_login = session_user
    WHERE s.id = request.id;
    PERFORM custody.audit('SYSTEM', NULL, 'CUSTODY_SIGNED', 'custody.signing_authorization', request.id, NULL,
        jsonb_build_object('signed_payload_sha256', encode(sha256(p_signed_payload), 'hex'),
            'component', 'custody-signer'));
    RETURN 'SIGNED';
END;
$$;

-- The key of an authorization being signed failed authentication or no
-- longer controls its address: it stops signing and needs recovery. The
-- authorization stays undecided and expires unless the key is recovered.
CREATE FUNCTION custody.report_signing_key_failure(p_authorization uuid, p_failure text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    request custody.signing_authorizations%ROWTYPE;
    failed_lifecycle text;
BEGIN
    IF NOT custody.printable(p_failure, 500) THEN
        RAISE EXCEPTION 'a failure description is required' USING ERRCODE = 'CU001';
    END IF;
    request := custody.signable(p_authorization);
    SELECT k.lifecycle INTO failed_lifecycle FROM custody.wallet_keys k WHERE k.id = request.wallet_key_id FOR UPDATE;
    IF custody.key_transition_allowed(failed_lifecycle, 'RECOVERY_REQUIRED') THEN
        PERFORM custody.set_actor('CUSTODY_SIGNER', NULL, NULL, p_failure);
        UPDATE custody.wallet_keys k SET lifecycle = 'RECOVERY_REQUIRED' WHERE k.id = request.wallet_key_id;
        failed_lifecycle := 'RECOVERY_REQUIRED';
    END IF;
    PERFORM custody.audit('SYSTEM', NULL, 'CUSTODY_KEY_INTEGRITY_FAILURE', 'custody.wallet_key', request.wallet_key_id,
        p_failure, jsonb_build_object('authorization_id', request.id, 'component', 'custody-signer'));
    RETURN failed_lifecycle;
END;
$$;

---------------------------------------------------------------------------
-- Withdrawal workflow interface (granted with the workflow that uses it)
---------------------------------------------------------------------------
-- Creates the signing authorization for an accepted withdrawal whose funds are
-- reserved: the customer's proof must have been consumed accepting exactly
-- this transaction, for exactly these terms. Idempotent on the transaction.
CREATE FUNCTION custody.authorize_signing(p_transaction uuid, p_proof uuid, p_operation text, p_customer uuid,
    p_wallet uuid, p_asset_network uuid, p_recipient text, p_amount_minor numeric, p_fee_minor numeric)
RETURNS TABLE(authorization_id uuid, authorization_status text, replayed boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    digest text;
    existing custody.signing_authorizations%ROWTYPE;
    authorization_state record;
    wallet record;
    mapping record;
    recipient_network record;
    wallet_key custody.wallet_keys%ROWTYPE;
    created uuid;
BEGIN
    IF p_operation IS DISTINCT FROM 'WITHDRAWAL' THEN
        RAISE EXCEPTION 'only withdrawals are signed' USING ERRCODE = 'CU001';
    END IF;
    IF p_transaction IS NULL OR p_proof IS NULL OR p_customer IS NULL OR p_wallet IS NULL OR p_asset_network IS NULL
       OR p_recipient IS NULL OR p_amount_minor IS NULL OR p_fee_minor IS NULL OR p_amount_minor <= 0
       OR p_amount_minor <> trunc(p_amount_minor) OR p_amount_minor >= 1e38 OR p_fee_minor < 0
       OR p_fee_minor <> trunc(p_fee_minor) OR p_fee_minor >= 1e38 THEN
        RAISE EXCEPTION 'a complete withdrawal intent is required' USING ERRCODE = 'CU001';
    END IF;
    digest := custody.signing_binding(p_operation, p_customer, p_wallet, p_asset_network, p_recipient,
        p_amount_minor, p_fee_minor);
    PERFORM pg_advisory_xact_lock(hashtextextended('deypay.custody.authorization|' || p_transaction::text, 0));
    SELECT * INTO existing FROM custody.signing_authorizations s WHERE s.transaction_id = p_transaction;
    IF FOUND THEN
        IF existing.binding_digest <> digest OR existing.customer_proof_id <> p_proof
           OR existing.customer_id <> p_customer THEN
            RAISE EXCEPTION 'this transaction already has a different signing authorization' USING ERRCODE = 'CU008';
        END IF;
        RETURN QUERY SELECT existing.id, existing.status, true;
        RETURN;
    END IF;
    -- The reserved withdrawal and the customer's proof, locked FOR SHARE until this transaction
    -- ends (CUS-REV-001): consumed accepting this transaction, bound to these terms, not revoked.
    SELECT * INTO authorization_state FROM payments.lock_execution_authorization(p_transaction, p_proof);
    IF authorization_state.proof_user_id IS NULL OR authorization_state.proof_user_id <> p_customer
       OR authorization_state.proof_consumed_at IS NULL
       OR authorization_state.accepted_transaction_id IS DISTINCT FROM p_transaction
       OR authorization_state.proof_revoked_at IS NOT NULL
       OR authorization_state.operation_type IS DISTINCT FROM p_operation
       OR authorization_state.binding_version IS DISTINCT FROM 1
       OR authorization_state.binding_digest IS DISTINCT FROM digest THEN
        RAISE EXCEPTION 'the customer did not authorize exactly this withdrawal' USING ERRCODE = 'CU007';
    END IF;
    IF authorization_state.proof_expires_at <= clock_timestamp() THEN
        RAISE EXCEPTION 'the customer authorization has expired' USING ERRCODE = 'CU007';
    END IF;
    -- The reserved withdrawal itself.
    SELECT w.id, w.user_id, w.asset_id INTO wallet FROM wallets.wallet_profiles w WHERE w.id = p_wallet;
    SELECT m.id, m.asset_id, m.network_id INTO mapping FROM wallets.asset_networks m WHERE m.id = p_asset_network;
    IF wallet.id IS NULL OR wallet.user_id <> p_customer OR mapping.id IS NULL OR mapping.asset_id <> wallet.asset_id THEN
        RAISE EXCEPTION 'the wallet and token do not match' USING ERRCODE = 'CU001';
    END IF;
    IF authorization_state.transaction_user_id IS NULL OR authorization_state.transaction_user_id <> p_customer
       OR authorization_state.transaction_type <> p_operation
       OR authorization_state.source_asset_id IS DISTINCT FROM wallet.asset_id
       OR authorization_state.source_amount_minor IS DISTINCT FROM p_amount_minor
       OR coalesce(authorization_state.fee_amount_minor, 0) <> p_fee_minor
       OR (authorization_state.fee_asset_id IS NOT NULL AND authorization_state.fee_asset_id <> wallet.asset_id) THEN
        RAISE EXCEPTION 'the transaction does not match the withdrawal intent' USING ERRCODE = 'CU007';
    END IF;
    IF authorization_state.transaction_status <> 'RESERVED' THEN
        RAISE EXCEPTION 'only a withdrawal with reserved funds is signed' USING ERRCODE = 'CU007';
    END IF;
    -- The recipient is a canonical address on the token's network, which takes no memo.
    SELECT n.chain_family, n.memo_required INTO recipient_network FROM wallets.networks n WHERE n.id = mapping.network_id;
    IF recipient_network.memo_required OR wallets.canonical_address(recipient_network.chain_family, p_recipient) IS DISTINCT FROM p_recipient THEN
        RAISE EXCEPTION 'not a canonical recipient address on a supported network' USING ERRCODE = 'CU001';
    END IF;
    -- The customer's own active key for the wallet's current address on that network.
    SELECT k.* INTO wallet_key
    FROM wallets.wallet_addresses a
    JOIN custody.wallet_keys k ON k.network_id = a.network_id AND k.address = a.address
    WHERE a.wallet_profile_id = p_wallet AND a.asset_network_id = p_asset_network AND a.status = 'ACTIVE'
      AND k.customer_id = p_customer;
    IF wallet_key.id IS NULL OR wallet_key.lifecycle <> 'ACTIVE' THEN
        RAISE EXCEPTION 'the wallet has no active custody key on this network' USING ERRCODE = 'CU005';
    END IF;
    INSERT INTO custody.signing_authorizations(operation_type, transaction_id, customer_proof_id, customer_id,
        wallet_profile_id, wallet_key_id, network_id, asset_id, asset_network_id, source_address, recipient_address,
        amount_minor, fee_minor, binding_digest, expires_at)
    VALUES (p_operation, p_transaction, p_proof, p_customer, p_wallet, wallet_key.id, mapping.network_id,
        wallet.asset_id, p_asset_network, wallet_key.address, p_recipient, p_amount_minor, p_fee_minor, digest,
        authorization_state.proof_expires_at)
    RETURNING id INTO created;
    PERFORM custody.audit('SYSTEM', NULL, 'CUSTODY_SIGNING_AUTHORIZED', 'custody.signing_authorization', created, NULL,
        jsonb_build_object('transaction_id', p_transaction, 'wallet_key_id', wallet_key.id,
            'binding_digest', digest));
    RETURN QUERY SELECT created, 'AUTHORIZED'::text, false;
END;
$$;

---------------------------------------------------------------------------
-- Operator interface (deypay_custody_controller), always as the operator bound
-- to the authenticated login (ledger.authenticated_operator)
---------------------------------------------------------------------------
-- Places an emergency freeze at once (one operator). Idempotent per scope.
CREATE FUNCTION custody.place_freeze(p_scope text, p_target uuid, p_reason text, p_actor uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    acting uuid := ledger.authenticated_operator(p_actor, 'CUSTODY_PROTECT');
    existing uuid;
    created uuid;
    target_known boolean;
BEGIN
    IF p_scope IS NULL OR p_scope NOT IN ('GLOBAL','CUSTOMER','WALLET_KEY','NETWORK','ASSET_NETWORK')
       OR (p_scope = 'GLOBAL') <> (p_target IS NULL) OR NOT custody.printable(p_reason, 1000) THEN
        RAISE EXCEPTION 'a scope, its target and a reason are required' USING ERRCODE = 'CU001';
    END IF;
    target_known := CASE p_scope
        WHEN 'GLOBAL' THEN true
        WHEN 'CUSTOMER' THEN EXISTS (SELECT 1 FROM identity.users u WHERE u.id = p_target)
        WHEN 'WALLET_KEY' THEN EXISTS (SELECT 1 FROM custody.wallet_keys k WHERE k.id = p_target)
        WHEN 'NETWORK' THEN EXISTS (SELECT 1 FROM wallets.networks n WHERE n.id = p_target)
        WHEN 'ASSET_NETWORK' THEN EXISTS (SELECT 1 FROM wallets.asset_networks m WHERE m.id = p_target)
    END;
    IF NOT target_known THEN
        RAISE EXCEPTION 'unknown freeze target' USING ERRCODE = 'CU002';
    END IF;
    PERFORM custody.lock_for_protection();
    SELECT f.id INTO existing FROM custody.freezes f
    WHERE f.lifted_at IS NULL AND f.scope = p_scope
      AND coalesce(f.customer_id, f.wallet_key_id, f.network_id, f.asset_network_id) IS NOT DISTINCT FROM p_target;
    IF existing IS NOT NULL THEN
        RETURN existing;
    END IF;
    INSERT INTO custody.freezes(scope, customer_id, wallet_key_id, network_id, asset_network_id, reason, placed_by)
    VALUES (p_scope, CASE WHEN p_scope = 'CUSTOMER' THEN p_target END, CASE WHEN p_scope = 'WALLET_KEY' THEN p_target END,
        CASE WHEN p_scope = 'NETWORK' THEN p_target END, CASE WHEN p_scope = 'ASSET_NETWORK' THEN p_target END,
        p_reason, acting)
    RETURNING id INTO created;
    PERFORM custody.audit('ADMIN', acting, 'CUSTODY_FREEZE_PLACED', 'custody.freeze', created, p_reason,
        jsonb_build_object('scope', p_scope, 'target_id', p_target));
    RETURN created;
END;
$$;

-- Stops a key signing at once (one operator); resuming needs two.
CREATE FUNCTION custody.suspend_key_signing(p_key uuid, p_reason text, p_actor uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    acting uuid := ledger.authenticated_operator(p_actor, 'CUSTODY_PROTECT');
    current_lifecycle text;
BEGIN
    IF NOT custody.printable(p_reason, 1000) THEN
        RAISE EXCEPTION 'a reason is required' USING ERRCODE = 'CU001';
    END IF;
    PERFORM custody.lock_for_protection();
    SELECT k.lifecycle INTO current_lifecycle FROM custody.wallet_keys k WHERE k.id = p_key FOR UPDATE;
    IF current_lifecycle IS NULL THEN
        RAISE EXCEPTION 'unknown wallet key' USING ERRCODE = 'CU002';
    END IF;
    IF current_lifecycle = 'SIGNING_SUSPENDED' THEN
        RETURN current_lifecycle;
    END IF;
    IF current_lifecycle <> 'ACTIVE' THEN
        RAISE EXCEPTION 'only an active key is suspended; this key is %', lower(current_lifecycle) USING ERRCODE = 'CU003';
    END IF;
    PERFORM custody.set_actor('ADMIN', acting, NULL, p_reason);
    UPDATE custody.wallet_keys k SET lifecycle = 'SIGNING_SUSPENDED' WHERE k.id = p_key;
    PERFORM custody.audit('ADMIN', acting, 'CUSTODY_KEY_SUSPENDED', 'custody.wallet_key', p_key, p_reason, NULL);
    RETURN 'SIGNING_SUSPENDED';
END;
$$;

-- Revokes an authorization not yet signed (one operator). Waits for a signing
-- decision in flight; a signature already recorded is reported, not undone.
CREATE FUNCTION custody.revoke_signing_authorization(p_authorization uuid, p_reason text, p_actor uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    acting uuid := ledger.authenticated_operator(p_actor, 'CUSTODY_PROTECT');
    current_status text;
BEGIN
    IF NOT custody.printable(p_reason, 1000) THEN
        RAISE EXCEPTION 'a reason is required' USING ERRCODE = 'CU001';
    END IF;
    PERFORM custody.lock_for_protection();
    SELECT s.status INTO current_status FROM custody.signing_authorizations s WHERE s.id = p_authorization FOR UPDATE;
    IF current_status IS NULL THEN
        RAISE EXCEPTION 'unknown signing authorization' USING ERRCODE = 'CU002';
    END IF;
    IF current_status <> 'AUTHORIZED' THEN
        RETURN current_status;
    END IF;
    UPDATE custody.signing_authorizations s SET status = 'REVOKED', decided_at = now(), decision_reason = p_reason,
        revoked_by = acting
    WHERE s.id = p_authorization;
    PERFORM custody.audit('ADMIN', acting, 'CUSTODY_SIGNING_REVOKED', 'custody.signing_authorization',
        p_authorization, p_reason, NULL);
    RETURN 'REVOKED';
END;
$$;

-- Requests a dual-controlled action; returns the parameters and digest the
-- second operator must review and name.
CREATE FUNCTION custody.request_approval(p_action text, p_target uuid, p_reason text, p_valid_minutes integer,
    p_actor uuid)
RETURNS TABLE(approval_id uuid, parameters jsonb, parameters_digest text, expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    acting uuid := ledger.authenticated_operator(p_actor, 'CUSTODY_REQUEST');
    snapshot jsonb;
    digest text;
    expiry timestamptz;
    created uuid;
BEGIN
    IF p_target IS NULL OR NOT custody.printable(p_reason, 1000) OR p_valid_minutes IS NULL
       OR p_valid_minutes NOT BETWEEN 5 AND 1440 THEN
        RAISE EXCEPTION 'a target, a reason and a validity of 5 to 1440 minutes are required' USING ERRCODE = 'CU001';
    END IF;
    snapshot := custody.approval_target(p_action, p_target);
    digest := custody.approval_digest(p_action, p_target, snapshot);
    PERFORM pg_advisory_xact_lock(hashtextextended('deypay.custody.approval|' || p_action || '|' || p_target::text, 0));
    UPDATE custody.approvals a SET status = 'EXPIRED', closed_at = now(), closing_reason = 'expired before a decision'
    WHERE a.action = p_action AND a.target_id = p_target AND a.status = 'PENDING' AND a.expires_at <= now();
    IF EXISTS (SELECT 1 FROM custody.approvals a WHERE a.action = p_action AND a.target_id = p_target
               AND a.status IN ('PENDING','APPROVED')) THEN
        RAISE EXCEPTION 'this action is already requested for this target' USING ERRCODE = 'CU009';
    END IF;
    expiry := now() + make_interval(mins => p_valid_minutes);
    INSERT INTO custody.approvals(action, target_id, parameters, parameters_digest, reason, requested_by, expires_at)
    VALUES (p_action, p_target, snapshot, digest, p_reason, acting, expiry)
    RETURNING id INTO created;
    PERFORM custody.audit('ADMIN', acting, 'CUSTODY_APPROVAL_REQUESTED', 'custody.approval', created, p_reason,
        jsonb_build_object('action', p_action, 'target_id', p_target, 'parameters_digest', digest));
    RETURN QUERY SELECT created, snapshot, digest, expiry;
END;
$$;

-- The second operator's decision. Approving executes key, lifecycle and
-- freeze actions in the same transaction; the custody signer executes
-- data-key rotations, root-key rewraps and recovery verifications.
CREATE FUNCTION custody.decide_approval(p_approval uuid, p_approve boolean, p_parameters_digest text, p_reason text,
    p_actor uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    acting uuid := ledger.authenticated_operator(p_actor, 'CUSTODY_APPROVE');
    request custody.approvals%ROWTYPE;
    next_lifecycle text;
BEGIN
    IF p_approve IS NULL OR NOT custody.printable(p_reason, 1000) THEN
        RAISE EXCEPTION 'a decision and a reason are required' USING ERRCODE = 'CU001';
    END IF;
    PERFORM custody.lock_for_protection();
    SELECT * INTO request FROM custody.approvals a WHERE a.id = p_approval FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown custody request' USING ERRCODE = 'CU002';
    END IF;
    IF request.status <> 'PENDING' THEN
        RAISE EXCEPTION 'this custody request is already %', lower(request.status) USING ERRCODE = 'CU009';
    END IF;
    IF request.requested_by = acting THEN
        RAISE EXCEPTION 'the requester cannot decide their own custody request' USING ERRCODE = 'CU009';
    END IF;
    IF request.expires_at <= now() THEN
        UPDATE custody.approvals a SET status = 'EXPIRED', closed_at = now(), closing_reason = 'expired before a decision'
        WHERE a.id = p_approval;
        RETURN 'EXPIRED';
    END IF;
    IF p_parameters_digest IS DISTINCT FROM request.parameters_digest THEN
        RAISE EXCEPTION 'the reviewed parameters are not the requested ones' USING ERRCODE = 'CU009';
    END IF;
    IF NOT p_approve THEN
        UPDATE custody.approvals a SET status = 'REJECTED', decided_by = acting, decided_at = now(),
            decision_reason = p_reason, closed_at = now(), closing_reason = p_reason
        WHERE a.id = p_approval;
        PERFORM custody.audit('ADMIN', acting, 'CUSTODY_APPROVAL_REJECTED', 'custody.approval', p_approval, p_reason,
            jsonb_build_object('action', request.action, 'requested_by', request.requested_by));
        RETURN 'REJECTED';
    END IF;
    IF custody.approval_target(request.action, request.target_id) IS DISTINCT FROM request.parameters THEN
        RAISE EXCEPTION 'the target changed after the request; request again' USING ERRCODE = 'CU009';
    END IF;
    UPDATE custody.approvals a SET status = 'APPROVED', decided_by = acting, decided_at = now(),
        decision_reason = p_reason
    WHERE a.id = p_approval;
    PERFORM custody.audit('ADMIN', acting, 'CUSTODY_APPROVAL_APPROVED', 'custody.approval', p_approval, p_reason,
        jsonb_build_object('action', request.action, 'requested_by', request.requested_by,
            'parameters_digest', request.parameters_digest));
    IF request.action IN ('ROTATE_DATA_KEY','REWRAP_ROOT_KEY','VERIFY_RECOVERY') THEN
        RETURN 'APPROVED';
    END IF;

    IF request.action = 'LIFT_FREEZE' THEN
        UPDATE custody.freezes f SET lifted_at = now(), lifted_by = acting, lift_approval_id = request.id
        WHERE f.id = request.target_id;
        PERFORM custody.audit('ADMIN', acting, 'CUSTODY_FREEZE_LIFTED', 'custody.freeze', request.target_id,
            request.reason, jsonb_build_object('approval_id', request.id, 'requested_by', request.requested_by));
    ELSE
        next_lifecycle := CASE request.action
            WHEN 'ACTIVATE_KEY' THEN 'ACTIVE'
            WHEN 'RESUME_KEY' THEN 'ACTIVE'
            WHEN 'BEGIN_KEY_ROTATION' THEN 'ROTATION_PENDING'
            WHEN 'RETIRE_KEY' THEN 'RETIRED'
            WHEN 'MARK_COMPROMISED' THEN 'COMPROMISED'
        END;
        PERFORM 1 FROM custody.wallet_keys k WHERE k.id = request.target_id FOR UPDATE;
        PERFORM custody.set_actor('ADMIN', acting, request.id, request.reason);
        UPDATE custody.wallet_keys k SET lifecycle = next_lifecycle WHERE k.id = request.target_id;
        IF next_lifecycle IN ('RETIRED','COMPROMISED') THEN
            UPDATE custody.signing_authorizations s SET status = 'REVOKED', decided_at = now(),
                decision_reason = 'the key was ' || lower(next_lifecycle)
            WHERE s.wallet_key_id = request.target_id AND s.status = 'AUTHORIZED';
        END IF;
        PERFORM custody.audit('ADMIN', acting, 'CUSTODY_KEY_' || next_lifecycle, 'custody.wallet_key',
            request.target_id, request.reason,
            jsonb_build_object('approval_id', request.id, 'requested_by', request.requested_by));
    END IF;
    UPDATE custody.approvals a SET status = 'EXECUTED', closed_by = acting, closed_at = now(),
        closing_reason = 'executed on approval'
    WHERE a.id = p_approval;
    RETURN 'EXECUTED';
END;
$$;

-- Withdraws a request before it executes: by its requester, or by any approver.
CREATE FUNCTION custody.revoke_approval(p_approval uuid, p_reason text, p_actor uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    acting uuid;
    approver boolean := true;
    request custody.approvals%ROWTYPE;
BEGIN
    BEGIN
        acting := ledger.authenticated_operator(p_actor, 'CUSTODY_APPROVE');
    EXCEPTION WHEN SQLSTATE 'LE013' THEN
        acting := ledger.authenticated_operator(p_actor, 'CUSTODY_REQUEST');
        approver := false;
    END;
    IF NOT custody.printable(p_reason, 1000) THEN
        RAISE EXCEPTION 'a reason is required' USING ERRCODE = 'CU001';
    END IF;
    PERFORM custody.lock_for_protection();
    SELECT * INTO request FROM custody.approvals a WHERE a.id = p_approval FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown custody request' USING ERRCODE = 'CU002';
    END IF;
    IF NOT approver AND request.requested_by <> acting THEN
        RAISE EXCEPTION 'only the requester or an approver can revoke a custody request' USING ERRCODE = 'CU009';
    END IF;
    IF request.status NOT IN ('PENDING','APPROVED') THEN
        RETURN request.status;
    END IF;
    UPDATE custody.approvals a SET status = 'REVOKED', closed_by = acting, closed_at = now(), closing_reason = p_reason
    WHERE a.id = p_approval;
    PERFORM custody.audit('ADMIN', acting, 'CUSTODY_APPROVAL_REVOKED', 'custody.approval', p_approval, p_reason,
        jsonb_build_object('action', request.action, 'previous_status', request.status));
    RETURN 'REVOKED';
END;
$$;

-- Open requests with the parameters and digest an approver reviews. No key
-- material is ever listed.
CREATE FUNCTION custody.open_approvals(p_actor uuid)
RETURNS TABLE(approval_id uuid, action text, target_id uuid, parameters jsonb, parameters_digest text, reason text,
              requested_by uuid, requested_at timestamptz, expires_at timestamptz, status text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    acting uuid := ledger.authenticated_operator(p_actor, 'CUSTODY_APPROVE');
BEGIN
    RETURN QUERY
    SELECT a.id, a.action, a.target_id, a.parameters, a.parameters_digest, a.reason, a.requested_by, a.requested_at,
           a.expires_at, a.status
    FROM custody.approvals a WHERE a.status IN ('PENDING','APPROVED') AND acting IS NOT NULL
    ORDER BY a.requested_at, a.id;
END;
$$;

---------------------------------------------------------------------------
-- Database-administrator interface (never granted)
---------------------------------------------------------------------------
-- Run by the restore runbook before any custody signer connects to a restored
-- database: a global freeze, every signing-capable key to RECOVERY_REQUIRED,
-- every open authorization and custody request revoked. Lifting the freeze
-- and reactivating each key then need two operators.
CREATE FUNCTION custody.quarantine_after_restore(p_reason text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    quarantined integer;
BEGIN
    IF NOT custody.printable(p_reason, 1000) THEN
        RAISE EXCEPTION 'a reason is required' USING ERRCODE = 'CU001';
    END IF;
    PERFORM custody.lock_for_protection();
    IF NOT EXISTS (SELECT 1 FROM custody.freezes f WHERE f.scope = 'GLOBAL' AND f.lifted_at IS NULL) THEN
        INSERT INTO custody.freezes(scope, reason) VALUES ('GLOBAL', p_reason);
    END IF;
    PERFORM custody.set_actor('DATABASE', NULL, NULL, p_reason);
    UPDATE custody.wallet_keys k SET lifecycle = 'RECOVERY_REQUIRED'
    WHERE k.lifecycle IN ('ACTIVE','SIGNING_SUSPENDED','ROTATION_PENDING');
    GET DIAGNOSTICS quarantined = ROW_COUNT;
    UPDATE custody.signing_authorizations s SET status = 'REVOKED', decided_at = now(), decision_reason = p_reason
    WHERE s.status = 'AUTHORIZED';
    UPDATE custody.approvals a SET status = 'REVOKED', closed_at = now(), closing_reason = p_reason
    WHERE a.status IN ('PENDING','APPROVED');
    PERFORM custody.audit('SYSTEM', NULL, 'CUSTODY_RESTORE_QUARANTINE', 'custody.vault', NULL, p_reason,
        jsonb_build_object('keys_quarantined', quarantined));
    RETURN quarantined;
END;
$$;

-- PostgreSQL grants EXECUTE to PUBLIC by default; custody functions are
-- granted explicitly by infrastructure/postgres/custody-grants.psql.
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA custody FROM PUBLIC;
