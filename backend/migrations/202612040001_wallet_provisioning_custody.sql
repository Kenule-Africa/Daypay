-- Complete wallet functionality, part 1 (owner assignment of 2026-12-03,
-- branch feat/deypay-complete-wallet-onswitch):
--
--   1. Spending paths serialize with customer restrictions: the Phase 9
--      P9-REV-001 customer guard is taken by ledger reservations and internal
--      transfers, closing the race recorded in BLOCKERS.md before either is
--      activated.
--   2. Provider asset mapping (integrations.provider_assets): DEYPAY asset and
--      network, token contract and decimals bound to a provider's asset code,
--      network label and chain id, checked against the provider's live catalog.
--      Duplicated or conflicting catalog entries are never resolved silently.
--   3. Deposit-address routing follows the declared provider environment in a
--      sandbox database (Phase 8 capability decisions); production routing is
--      unchanged.
--   4. Custodial OnSwitch wallets (custody.provider_wallets): one provider
--      wallet per customer and environment, created by the isolated custody
--      signer so that the returned private key never leaves that process. An
--      address is attached to the customer's wallet only after the provider
--      confirmed it on a second authenticated read and its key was verified,
--      sealed and stored in the same transaction.
--   5. AES-256-GCM envelopes: new key records and data-key rotations use
--      AES-256-GCM under fresh 256-bit data keys; existing XChaCha20-Poly1305
--      records stay readable through their declared cipher until rotated.
--
-- Nothing here enables a network, token, provider capability, ledger
-- activation or custody signing activation; those stay with their owners.
--
-- Error codes: LE006 invalid request (ledger), WA0xx wallets, CU0xx custody.

---------------------------------------------------------------------------
-- 1. Spending paths and the customer eligibility guard
---------------------------------------------------------------------------
-- Takes the P9-REV-001 per-customer guard shared for the rest of the
-- transaction. A restriction or customer status change takes it exclusively
-- (wallets.serialize_customer_eligibility_change), so it either commits before
-- the decision's next statement reads it or waits until the decision commits.
-- Decisions run in READ COMMITTED, where each later statement sees what
-- committed before it.
CREATE FUNCTION ledger.lock_customer_eligibility(p_user uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'spending decisions run in READ COMMITTED transactions' USING ERRCODE = 'LE006';
    END IF;
    IF p_user IS NOT NULL THEN
        PERFORM pg_advisory_xact_lock_shared(wallets.customer_eligibility_guard(p_user));
    END IF;
END;
$$;

-- Unchanged rules, now decided after the guard: VOLATILE, so each check is a
-- new statement with a fresh READ COMMITTED snapshot.
CREATE OR REPLACE FUNCTION ledger.require_spend_eligibility(p_user uuid, p_wallet uuid, p_asset uuid) RETURNS void
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
BEGIN
    PERFORM ledger.lock_customer_eligibility(p_user);
    IF NOT EXISTS (SELECT 1 FROM identity.users u WHERE u.id = p_user AND u.status = 'KYC_APPROVED') THEN
        RAISE EXCEPTION 'customer is not approved for financial activity' USING ERRCODE = 'LE009';
    END IF;
    IF EXISTS (SELECT 1 FROM compliance.account_restrictions r WHERE r.user_id = p_user AND r.active) THEN
        RAISE EXCEPTION 'customer account is restricted' USING ERRCODE = 'LE009';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM wallets.wallet_profiles w WHERE w.id = p_wallet AND w.status = 'ACTIVE') THEN
        RAISE EXCEPTION 'customer wallet is not active' USING ERRCODE = 'LE009';
    END IF;
    IF EXISTS (SELECT 1 FROM ledger.asset_holds h WHERE h.asset_id = p_asset AND h.active) THEN
        RAISE EXCEPTION 'this asset is on hold pending reconciliation' USING ERRCODE = 'LE010';
    END IF;
END;
$$;

-- The Phase 5 transfer, unchanged except that both customers' guards are
-- taken (shared, in identifier order) before either customer is checked.
CREATE OR REPLACE FUNCTION ledger.transfer_between_customers(
    p_operation_key text, p_sender uuid, p_recipient uuid, p_asset uuid, p_amount text,
    p_source_transaction uuid, p_actor_type text, p_actor_id uuid, p_correlation uuid)
RETURNS TABLE(journal_id uuid, accounting_event_id uuid, posted_at timestamptz, replayed boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    amount numeric := ledger.parse_amount(p_amount);
    sender record;
    recipient record;
    request bytea;
    existing uuid;
BEGIN
    IF p_sender IS NULL OR p_recipient IS NULL OR p_asset IS NULL OR p_sender = p_recipient THEN
        RAISE EXCEPTION 'a transfer needs two different customers and an asset' USING ERRCODE = 'LE006';
    END IF;
    IF p_actor_type = 'CUSTOMER' AND p_actor_id IS DISTINCT FROM p_sender THEN
        RAISE EXCEPTION 'a customer can only move their own funds' USING ERRCODE = 'LE006';
    END IF;
    request := ledger.fingerprint('transfer', p_sender::text, p_recipient::text, p_asset::text, amount::text,
        coalesce(p_source_transaction::text, ''));
    existing := ledger.claim_event(p_operation_key, 'TRANSFER', request);
    IF existing IS NOT NULL THEN
        RETURN QUERY SELECT j.id, j.accounting_event_id, j.posted_at, true FROM ledger.journals j WHERE j.id = existing;
        RETURN;
    END IF;
    PERFORM ledger.require_capability('CUSTOMER_TRANSFER', p_asset, amount);
    PERFORM ledger.lock_customer_eligibility(least(p_sender, p_recipient));
    PERFORM ledger.lock_customer_eligibility(greatest(p_sender, p_recipient));
    SELECT * INTO sender FROM ledger.customer_accounts(p_sender, p_asset);
    SELECT * INTO recipient FROM ledger.customer_accounts(p_recipient, p_asset);
    PERFORM ledger.require_spend_eligibility(p_sender, sender.wallet_profile_id, p_asset);
    IF NOT EXISTS (SELECT 1 FROM identity.users u JOIN wallets.wallet_profiles w ON w.user_id = u.id
                   WHERE u.id = p_recipient AND w.id = recipient.wallet_profile_id
                     AND u.status NOT IN ('SUSPENDED','CLOSED') AND w.status NOT IN ('SUSPENDED','CLOSED')) THEN
        RAISE EXCEPTION 'recipient cannot receive funds' USING ERRCODE = 'LE009';
    END IF;
    RETURN QUERY
    SELECT r.journal_id, r.accounting_event_id, r.posted_at, r.replayed
    FROM ledger.apply_journal('CUSTOMER_TRANSFER', 'INTERNAL_TRANSFER_EXECUTED', p_operation_key, 'TRANSFER', request,
        p_source_transaction, NULL, ARRAY[sender.available_account_id, recipient.available_account_id],
        ARRAY[p_asset, p_asset], ARRAY['DEBIT','CREDIT'], ARRAY[amount, amount], NULL,
        p_actor_type, p_actor_id, p_correlation, false) r;
END;
$$;

---------------------------------------------------------------------------
-- 2. Provider asset mapping
---------------------------------------------------------------------------
-- One row binds a DEYPAY token on a network to one provider asset code in one
-- environment. The token contract and decimals must equal the DEYPAY mapping;
-- the provider's live catalog (GET /asset for OnSwitch) is checked against
-- every field by integrations.reconcile_provider_catalog. Only a
-- CATALOG_VERIFIED row can be used to move funds.
CREATE TABLE integrations.provider_assets (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    provider_asset_code text NOT NULL
        CHECK (provider_asset_code ~ '^[a-z0-9][a-z0-9_-]{0,31}:[a-z0-9][a-z0-9_-]{0,31}$'),
    provider_network_code text NOT NULL CHECK (provider_network_code ~ '^[a-z0-9][a-z0-9_-]{0,31}$'),
    provider_chain_id text NOT NULL CHECK (provider_chain_id ~ '^[0-9]{1,20}$'),
    token_contract text NOT NULL CHECK (length(token_contract) BETWEEN 1 AND 128 AND token_contract ~ '^[!-~]+$'),
    token_decimals smallint NOT NULL CHECK (token_decimals BETWEEN 0 AND 36),
    status text NOT NULL DEFAULT 'DOCUMENTED'
        CHECK (status IN ('DOCUMENTED','CATALOG_VERIFIED','CATALOG_MISMATCH','CATALOG_AMBIGUOUS','RETIRED')),
    evidence_reference text NOT NULL CHECK (length(evidence_reference) BETWEEN 1 AND 256
        AND evidence_reference !~ '[[:cntrl:]]'),
    catalog_detail text CHECK (catalog_detail IS NULL OR catalog_detail ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    catalog_checked_at timestamptz,
    catalog_evidence_sha256 bytea CHECK (catalog_evidence_sha256 IS NULL OR length(catalog_evidence_sha256) = 32),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    retired_at timestamptz,
    CHECK ((status = 'RETIRED') = (retired_at IS NOT NULL)),
    CHECK (status = 'DOCUMENTED' OR status = 'RETIRED'
        OR (catalog_checked_at IS NOT NULL AND catalog_evidence_sha256 IS NOT NULL))
);
CREATE UNIQUE INDEX provider_asset_target ON integrations.provider_assets(provider_id, environment, asset_network_id)
    WHERE status <> 'RETIRED';
CREATE UNIQUE INDEX provider_asset_code ON integrations.provider_assets(provider_id, environment, provider_asset_code)
    WHERE status <> 'RETIRED';

CREATE FUNCTION integrations.guard_provider_asset() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_contract text;
    v_decimals smallint;
    v_family text;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF (NEW.id, NEW.provider_id, NEW.environment, NEW.asset_network_id, NEW.provider_asset_code,
            NEW.provider_network_code, NEW.provider_chain_id, NEW.token_contract, NEW.token_decimals,
            NEW.evidence_reference, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.provider_id, OLD.environment, OLD.asset_network_id, OLD.provider_asset_code,
            OLD.provider_network_code, OLD.provider_chain_id, OLD.token_contract, OLD.token_decimals,
            OLD.evidence_reference, OLD.created_at) THEN
            RAISE EXCEPTION 'a provider asset mapping is immutable; retire it and add another' USING ERRCODE = '55000';
        END IF;
        IF OLD.status = 'RETIRED' THEN
            RAISE EXCEPTION 'a retired provider asset mapping cannot return' USING ERRCODE = '55000';
        END IF;
        NEW.updated_at := now();
        RETURN NEW;
    END IF;
    SELECT an.token_contract, an.token_decimals, n.chain_family INTO v_contract, v_decimals, v_family
    FROM wallets.asset_networks an JOIN wallets.networks n ON n.id = an.network_id
    WHERE an.id = NEW.asset_network_id;
    IF NOT FOUND OR wallets.canonical_address(v_family, NEW.token_contract) IS DISTINCT FROM v_contract
       OR NEW.token_decimals <> v_decimals THEN
        RAISE EXCEPTION 'the provider asset must name the same token contract and decimals' USING ERRCODE = 'WA002';
    END IF;
    NEW.token_contract := v_contract;
    IF NEW.status NOT IN ('DOCUMENTED') THEN
        RAISE EXCEPTION 'a provider asset mapping starts as documented' USING ERRCODE = 'WA002';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_provider_asset BEFORE INSERT OR UPDATE ON integrations.provider_assets
    FOR EACH ROW EXECUTE FUNCTION integrations.guard_provider_asset();
CREATE TRIGGER provider_asset_history AFTER INSERT OR UPDATE ON integrations.provider_assets
    FOR EACH ROW EXECUTE FUNCTION wallets.record_registry_change();
CREATE TRIGGER no_provider_asset_delete BEFORE DELETE OR TRUNCATE ON integrations.provider_assets
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Checks every live mapping of a provider in the declared environment against
-- the provider's authenticated catalog (a JSON array of {id, address,
-- decimals, chain_id, wallet_supported}). An entry is matched by asset code;
-- identical duplicates are accepted and reported, conflicting duplicates make
-- the mapping CATALOG_AMBIGUOUS, and any difference in contract, decimals,
-- chain or wallet support makes it CATALOG_MISMATCH. No mapping is created or
-- chosen here: the mapping is DEYPAY's, the catalog only confirms it.
CREATE FUNCTION integrations.reconcile_provider_catalog(p_provider_code text, p_catalog jsonb,
    p_evidence_sha256 bytea)
RETURNS TABLE(provider_asset_code text, status text, detail text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_environment constant text := integrations.declared_environment();
    v_mapping record;
    v_entries integer;
    v_variants integer;
    v_entry jsonb;
    v_status text;
    v_detail text;
BEGIN
    IF p_catalog IS NULL OR jsonb_typeof(p_catalog) <> 'array' OR jsonb_array_length(p_catalog) > 5000
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32 THEN
        RAISE EXCEPTION 'a catalog is an array with its SHA-256 evidence digest' USING ERRCODE = 'PV006';
    END IF;
    FOR v_mapping IN
        SELECT m.id, m.provider_asset_code AS code, m.provider_chain_id, m.token_contract, m.token_decimals,
               n.chain_family
        FROM integrations.provider_assets m
        JOIN integrations.providers p ON p.id = m.provider_id
        JOIN wallets.asset_networks an ON an.id = m.asset_network_id
        JOIN wallets.networks n ON n.id = an.network_id
        WHERE p.provider_code = p_provider_code AND m.environment = v_environment AND m.status <> 'RETIRED'
        ORDER BY m.provider_asset_code
        FOR UPDATE OF m
    LOOP
        SELECT count(*)::integer, count(DISTINCT jsonb_build_array(lower(e->>'address'), e->'decimals',
                   e->'chain_id', e->'wallet_supported'))::integer, min(e::text)::jsonb
        INTO v_entries, v_variants, v_entry
        FROM jsonb_array_elements(p_catalog) e WHERE e->>'id' = v_mapping.code;
        v_detail := NULL;
        IF v_entries = 0 THEN
            v_status := 'CATALOG_MISMATCH';
            v_detail := 'ABSENT_FROM_CATALOG';
        ELSIF v_variants > 1 THEN
            v_status := 'CATALOG_AMBIGUOUS';
            v_detail := 'CONFLICTING_DUPLICATES';
        ELSIF wallets.canonical_address(v_mapping.chain_family, v_entry->>'address')
              IS DISTINCT FROM v_mapping.token_contract THEN
            v_status := 'CATALOG_MISMATCH';
            v_detail := 'CONTRACT_DIFFERS';
        ELSIF (v_entry->>'decimals') IS DISTINCT FROM v_mapping.token_decimals::text THEN
            v_status := 'CATALOG_MISMATCH';
            v_detail := 'DECIMALS_DIFFER';
        ELSIF (v_entry->>'chain_id') IS DISTINCT FROM v_mapping.provider_chain_id THEN
            v_status := 'CATALOG_MISMATCH';
            v_detail := 'CHAIN_DIFFERS';
        ELSIF (v_entry->>'wallet_supported') IS DISTINCT FROM 'true' THEN
            v_status := 'CATALOG_MISMATCH';
            v_detail := 'WALLET_UNSUPPORTED';
        ELSE
            v_status := 'CATALOG_VERIFIED';
            v_detail := CASE WHEN v_entries > 1 THEN 'IDENTICAL_DUPLICATES' END;
        END IF;
        UPDATE integrations.provider_assets m SET status = v_status, catalog_detail = v_detail,
            catalog_checked_at = clock_timestamp(), catalog_evidence_sha256 = p_evidence_sha256
        WHERE m.id = v_mapping.id;
        RETURN QUERY SELECT v_mapping.code, v_status, v_detail;
    END LOOP;
END;
$$;

---------------------------------------------------------------------------
-- 3. Deposit-address routing in a sandbox database
---------------------------------------------------------------------------
-- A database declared 'sandbox' routes address requests through the Phase 8
-- environment-aware capability decision (sandbox rows with any evidenced
-- stage). Production databases, and databases with no declaration, keep the
-- Phase 6 production-only rule exactly.
CREATE OR REPLACE FUNCTION wallets.eligible_address_providers(p_asset_network uuid)
RETURNS TABLE(provider_id uuid, provider_code text, routing_priority integer)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_environment text;
    v_asset uuid;
    v_network uuid;
BEGIN
    SELECT e.environment INTO v_environment FROM integrations.provider_environment e;
    IF v_environment = 'sandbox' THEN
        SELECT an.asset_id, an.network_id INTO v_asset, v_network FROM wallets.asset_networks an
        WHERE an.id = p_asset_network;
        IF NOT FOUND THEN
            RETURN;
        END IF;
        RETURN QUERY SELECT e.provider_id, e.provider_code, e.routing_priority
            FROM integrations.eligible_providers('DEPOSIT_ADDRESS_PROVISIONING', v_asset, v_network) e;
        RETURN;
    END IF;
    RETURN QUERY
    WITH target AS (
        SELECT an.asset_id, an.network_id FROM wallets.asset_networks an WHERE an.id = p_asset_network),
    applicable AS (
        SELECT c.provider_id, c.verification_level, c.production_approved, c.available, c.operational,
               c.routing_priority, (c.asset_id IS NOT NULL)::integer + (c.network_id IS NOT NULL)::integer AS scope
        FROM integrations.provider_capabilities c CROSS JOIN target t
        WHERE c.service = 'DEPOSIT_ADDRESS_PROVISIONING' AND c.environment = 'production'
          AND c.currency_corridor IS NULL AND c.country_code IS NULL
          AND (c.asset_id IS NULL OR c.asset_id = t.asset_id)
          AND (c.network_id IS NULL OR c.network_id = t.network_id)),
    deciding AS (
        SELECT a.* FROM applicable a
        WHERE a.scope = (SELECT max(b.scope) FROM applicable b WHERE b.provider_id = a.provider_id))
    SELECT p.id, p.provider_code, min(d.routing_priority)::integer
    FROM deciding d JOIN integrations.providers p ON p.id = d.provider_id
    WHERE p.enabled AND p.lifecycle_status = 'APPROVED'
      AND NOT EXISTS (SELECT 1 FROM applicable x WHERE x.provider_id = d.provider_id
                      AND (x.verification_level = 'UNSUPPORTED' OR NOT x.operational))
    GROUP BY p.id, p.provider_code
    HAVING bool_and(d.verification_level = 'PRODUCTION_ENABLED' AND d.production_approved AND d.available)
    ORDER BY min(d.routing_priority), p.provider_code;
END;
$$;

---------------------------------------------------------------------------
-- 4. Custodial provider wallets, created by the custody signer
---------------------------------------------------------------------------
-- One OnSwitch wallet per customer and environment carries the customer's
-- EVM address (shared by every EVM chain) and Solana address. The wallet's
-- name at the provider is wallet_reference, DEYPAY's durable identity for the
-- creation request: a creation whose outcome was lost is recovered by looking
-- that name up, never by creating blindly. Provider identifiers are never
-- customer-facing and never DEYPAY's identifiers.
--
--   PENDING ──claim──▶ SUBMITTING ──▶ CREATED (terminal)
--                         │  ├──▶ FAILED (the provider refused; nothing exists) ──claim──▶ SUBMITTING
--                         │  └──▶ UNKNOWN (may exist) ──claim (lookup)──▶ SUBMITTING
--                         └ lease expiry is UNKNOWN
--   UNKNOWN or SUBMITTING ──lookup found none, 5 min after dispatch──▶ PENDING
--   lookup found several wallets with the name ──▶ REVIEW ──operator choice──▶ UNKNOWN
CREATE TABLE custody.provider_wallets (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    customer_id uuid NOT NULL REFERENCES identity.users,
    wallet_reference text NOT NULL UNIQUE CHECK (wallet_reference ~
        '^deypay-wal-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
    status text NOT NULL DEFAULT 'PENDING'
        CHECK (status IN ('PENDING','SUBMITTING','UNKNOWN','CREATED','FAILED','REVIEW')),
    attempt_count integer NOT NULL DEFAULT 0 CHECK (attempt_count BETWEEN 0 AND 5),
    lease_token uuid,
    locked_until timestamptz,
    dispatched_at timestamptz,
    chosen_external_wallet_id text CHECK (chosen_external_wallet_id IS NULL
        OR chosen_external_wallet_id ~ '^[a-f0-9]{24}$'),
    external_wallet_id text CHECK (external_wallet_id IS NULL OR external_wallet_id ~ '^[a-f0-9]{24}$'),
    addresses jsonb CHECK (addresses IS NULL OR jsonb_typeof(addresses) = 'object'),
    evidence_sha256 bytea CHECK (evidence_sha256 IS NULL OR length(evidence_sha256) = 32),
    last_error_code text CHECK (last_error_code IS NULL OR last_error_code ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    completed_at timestamptz,
    CHECK ((status = 'SUBMITTING') = (lease_token IS NOT NULL) AND (lease_token IS NULL) = (locked_until IS NULL)),
    CHECK ((status = 'CREATED') = (external_wallet_id IS NOT NULL AND addresses IS NOT NULL
        AND evidence_sha256 IS NOT NULL AND completed_at IS NOT NULL))
);
CREATE UNIQUE INDEX one_provider_wallet_per_customer
    ON custody.provider_wallets(provider_id, environment, customer_id);
CREATE UNIQUE INDEX one_customer_per_provider_wallet
    ON custody.provider_wallets(provider_id, environment, external_wallet_id) WHERE external_wallet_id IS NOT NULL;
CREATE INDEX provider_wallets_by_external ON custody.provider_wallets(external_wallet_id)
    WHERE external_wallet_id IS NOT NULL;
-- Recipient checks look an on-chain address up among every provider wallet.
CREATE INDEX provider_wallet_addresses ON custody.provider_wallets USING gin (addresses jsonb_path_ops);

CREATE FUNCTION custody.guard_provider_wallet() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PENDING' OR NEW.external_wallet_id IS NOT NULL THEN
            RAISE EXCEPTION 'a provider wallet starts pending' USING ERRCODE = 'CU003';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.id, NEW.provider_id, NEW.environment, NEW.customer_id, NEW.wallet_reference, NEW.created_at)
       IS DISTINCT FROM (OLD.id, OLD.provider_id, OLD.environment, OLD.customer_id, OLD.wallet_reference,
                         OLD.created_at) THEN
        RAISE EXCEPTION 'a provider wallet keeps its provider, customer and reference' USING ERRCODE = '55000';
    END IF;
    IF OLD.status = 'CREATED' AND (NEW.status, NEW.external_wallet_id, NEW.addresses, NEW.evidence_sha256,
            NEW.completed_at) IS DISTINCT FROM (OLD.status, OLD.external_wallet_id, OLD.addresses,
            OLD.evidence_sha256, OLD.completed_at) THEN
        RAISE EXCEPTION 'a created provider wallet never changes' USING ERRCODE = '55000';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT (
        (OLD.status IN ('PENDING','FAILED','UNKNOWN') AND NEW.status = 'SUBMITTING')
        OR (OLD.status = 'SUBMITTING' AND NEW.status IN ('CREATED','FAILED','UNKNOWN','PENDING','REVIEW'))
        OR (OLD.status = 'UNKNOWN' AND NEW.status IN ('CREATED','PENDING','REVIEW'))
        OR (OLD.status = 'REVIEW' AND NEW.status = 'UNKNOWN')) THEN
        RAISE EXCEPTION 'a provider wallet cannot change from % to %', OLD.status, NEW.status USING ERRCODE = 'CU003';
    END IF;
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_provider_wallet BEFORE INSERT OR UPDATE ON custody.provider_wallets
    FOR EACH ROW EXECUTE FUNCTION custody.guard_provider_wallet();
CREATE TRIGGER no_provider_wallet_delete BEFORE DELETE OR TRUNCATE ON custody.provider_wallets
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Providers whose wallet creation returns key material: only the custody
-- signer provisions their addresses (never the general provider worker).
CREATE FUNCTION custody.key_issuing_provider(p_provider uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT EXISTS (SELECT 1 FROM integrations.providers p WHERE p.id = p_provider AND p.provider_code = 'ONSWITCH');
$$;

-- Address-provisioning requests the custody signer serves, oldest first.
CREATE FUNCTION custody.provisioning_candidates(p_limit integer) RETURNS SETOF uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT r.id FROM wallets.wallet_provisioning_requests r
    WHERE r.status IN ('PENDING','SUBMITTED','UNKNOWN') AND custody.key_issuing_provider(r.provider_id)
    ORDER BY r.created_at, r.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 50);
$$;

-- Starts the signer's work on one address request (see the state diagram
-- above). Returns what the signer must do now:
--   ATTACH   the customer's provider wallet exists: confirm it with the
--            provider and attach this network's address (and seal its key if
--            this network's key is not in custody yet)
--   CREATE   create the provider wallet named wallet_reference (leased)
--   RECOVER  a creation may have happened: look the name up (leased)
--   BUSY     another request holds the wallet's lease; try later
--   DONE     nothing to do (the request was settled or failed revalidation)
CREATE FUNCTION custody.begin_wallet_provisioning(p_request uuid, p_lease_seconds integer)
RETURNS TABLE(action text, provider_wallet_id uuid, wallet_reference text, external_wallet_id text,
    customer_id uuid, network_id uuid, network_code text, chain_family text, provider_address_key text,
    address text, key_in_custody boolean, lease uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_environment constant text := integrations.declared_environment();
    v_request record;
    v_step text;
    v_wallet custody.provider_wallets%ROWTYPE;
    v_label text;
    v_address text;
    v_lease uuid;
    v_action text;
BEGIN
    IF NOT coalesce(p_lease_seconds BETWEEN 30 AND 600, false) THEN
        RAISE EXCEPTION 'invalid provisioning lease' USING ERRCODE = 'CU001';
    END IF;
    SELECT r.id, r.provider_id, r.status, w.user_id, an.network_id, n.code, n.chain_family INTO v_request
    FROM wallets.wallet_provisioning_requests r
    JOIN wallets.wallet_profiles w ON w.id = r.wallet_profile_id
    JOIN wallets.asset_networks an ON an.id = r.asset_network_id
    JOIN wallets.networks n ON n.id = an.network_id
    WHERE r.id = p_request;
    IF NOT FOUND OR NOT custody.key_issuing_provider(v_request.provider_id) THEN
        RAISE EXCEPTION 'not a custody-provisioned address request' USING ERRCODE = 'CU002';
    END IF;
    SELECT pn.provider_network_code INTO v_label FROM integrations.provider_networks pn
    WHERE pn.provider_id = v_request.provider_id AND pn.network_id = v_request.network_id AND pn.retired_at IS NULL;
    IF v_label IS NULL THEN
        RAISE EXCEPTION 'the provider network label of this network is not mapped' USING ERRCODE = 'CU002';
    END IF;
    -- Revalidates a pending request (wallet, customer, KYC, holds, network,
    -- activation and provider eligibility) under the wallet lock and marks it
    -- SUBMITTED; a submitted request is only resolved, never re-checked.
    v_step := wallets.begin_provisioning(p_request);
    IF v_step = 'DONE' THEN
        RETURN QUERY SELECT 'DONE'::text, NULL::uuid, NULL::text, NULL::text, v_request.user_id, v_request.network_id,
            v_request.code, v_request.chain_family, upper(v_label), NULL::text, false, NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO custody.provider_wallets(provider_id, environment, customer_id, wallet_reference)
    VALUES (v_request.provider_id, v_environment, v_request.user_id, 'deypay-wal-' || gen_random_uuid()::text)
    ON CONFLICT (provider_id, environment, customer_id) DO NOTHING;
    SELECT * INTO STRICT v_wallet FROM custody.provider_wallets pw
    WHERE pw.provider_id = v_request.provider_id AND pw.environment = v_environment
      AND pw.customer_id = v_request.user_id
    FOR UPDATE;
    IF v_wallet.status = 'CREATED' THEN
        v_address := v_wallet.addresses ->> upper(v_label);
        RETURN QUERY SELECT 'ATTACH'::text, v_wallet.id, v_wallet.wallet_reference, v_wallet.external_wallet_id,
            v_request.user_id, v_request.network_id, v_request.code, v_request.chain_family, upper(v_label),
            v_address,
            EXISTS (SELECT 1 FROM custody.wallet_keys k
                    WHERE k.network_id = v_request.network_id AND k.address = v_address
                      AND k.customer_id = v_request.user_id AND k.cipher IS NOT NULL),
            NULL::uuid;
        RETURN;
    END IF;
    IF v_wallet.status = 'REVIEW' OR (v_wallet.status = 'SUBMITTING' AND v_wallet.locked_until > clock_timestamp()) THEN
        RETURN QUERY SELECT 'BUSY'::text, v_wallet.id, NULL::text, NULL::text, v_request.user_id, v_request.network_id,
            v_request.code, v_request.chain_family, upper(v_label), NULL::text, false, NULL::uuid;
        RETURN;
    END IF;
    -- An expired lease may have sent the creation: it is resolved by lookup.
    v_action := CASE WHEN v_wallet.status IN ('UNKNOWN','SUBMITTING') THEN 'RECOVER' ELSE 'CREATE' END;
    IF v_action = 'CREATE' AND v_wallet.attempt_count >= 5 THEN
        PERFORM wallets.record_provisioning_result(p_request, 'FAILED', NULL, NULL, NULL,
            'PROVIDER_WALLET_ATTEMPTS_EXHAUSTED');
        RETURN QUERY SELECT 'DONE'::text, v_wallet.id, NULL::text, NULL::text, v_request.user_id, v_request.network_id,
            v_request.code, v_request.chain_family, upper(v_label), NULL::text, false, NULL::uuid;
        RETURN;
    END IF;
    v_lease := gen_random_uuid();
    IF v_wallet.status = 'SUBMITTING' THEN
        -- Expired: record the uncertainty before leasing it again.
        UPDATE custody.provider_wallets pw SET status = 'UNKNOWN', lease_token = NULL, locked_until = NULL,
            last_error_code = 'LEASE_EXPIRED'
        WHERE pw.id = v_wallet.id;
    END IF;
    UPDATE custody.provider_wallets pw SET status = 'SUBMITTING', lease_token = v_lease,
        locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds),
        attempt_count = CASE WHEN v_action = 'CREATE' THEN pw.attempt_count + 1 ELSE pw.attempt_count END,
        dispatched_at = CASE WHEN v_action = 'CREATE' THEN clock_timestamp() ELSE pw.dispatched_at END
    WHERE pw.id = v_wallet.id;
    PERFORM custody.audit('SYSTEM', NULL, 'PROVIDER_WALLET_' || v_action, 'custody.provider_wallet', v_wallet.id,
        NULL, jsonb_build_object('component', 'custody-signer', 'request_id', p_request));
    RETURN QUERY SELECT v_action, v_wallet.id, v_wallet.wallet_reference, v_wallet.chosen_external_wallet_id,
        v_request.user_id, v_request.network_id, v_request.code, v_request.chain_family, upper(v_label), NULL::text,
        false, v_lease;
END;
$$;

-- Records a creation or lookup that did not produce a wallet:
--   UNKNOWN     the request may have reached the provider (timeout, 5xx, ...)
--   REFUSED     the provider definitively refused the creation (nothing exists)
--   ABSENT      the lookup found no wallet with the name; accepted only five
--               minutes after the last creation was sent
--   AMBIGUOUS   several provider wallets carry the name: an operator chooses
-- A worker whose lease was lost changes nothing.
CREATE FUNCTION custody.record_provider_wallet_outcome(p_provider_wallet uuid, p_lease uuid, p_outcome text,
    p_error_code text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_wallet custody.provider_wallets%ROWTYPE;
    v_next text;
BEGIN
    v_next := CASE p_outcome WHEN 'UNKNOWN' THEN 'UNKNOWN' WHEN 'REFUSED' THEN 'FAILED' WHEN 'ABSENT' THEN 'PENDING'
        WHEN 'AMBIGUOUS' THEN 'REVIEW' END;
    IF v_next IS NULL OR NOT coalesce(p_error_code ~ '^[A-Z][A-Z0-9_]{1,63}$', true) THEN
        RAISE EXCEPTION 'invalid provider wallet outcome' USING ERRCODE = 'CU001';
    END IF;
    SELECT * INTO v_wallet FROM custody.provider_wallets pw WHERE pw.id = p_provider_wallet FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provider wallet' USING ERRCODE = 'CU002';
    END IF;
    IF v_wallet.status <> 'SUBMITTING' OR v_wallet.lease_token IS DISTINCT FROM p_lease THEN
        RETURN 'LEASE_LOST';
    END IF;
    IF p_outcome = 'ABSENT' AND (v_wallet.dispatched_at IS NOT NULL
                                 AND v_wallet.dispatched_at > clock_timestamp() - interval '5 minutes') THEN
        v_next := 'UNKNOWN';
        p_error_code := 'LOOKUP_TOO_EARLY';
    END IF;
    IF p_outcome = 'REFUSED' AND v_wallet.chosen_external_wallet_id IS NOT NULL THEN
        v_next := 'REVIEW';
    END IF;
    UPDATE custody.provider_wallets pw SET status = v_next, lease_token = NULL, locked_until = NULL,
        last_error_code = coalesce(p_error_code, p_outcome)
    WHERE pw.id = p_provider_wallet;
    PERFORM custody.audit('SYSTEM', NULL, 'PROVIDER_WALLET_' || p_outcome, 'custody.provider_wallet',
        p_provider_wallet, NULL, jsonb_build_object('component', 'custody-signer', 'error', p_error_code));
    RETURN v_next;
END;
$$;

-- Records the provider wallet on its first completion (CREATED, under the
-- caller's lease), or checks that the provider still reports exactly the
-- recorded wallet. The identifier and addresses must be well formed; the
-- signer passes them only after a second authenticated read of the wallet
-- (GET /wallet/{id}) returned exactly these values, whose digest is the
-- evidence. Only the addresses of mapped provider networks are kept, in
-- canonical form. Returns them.
CREATE FUNCTION custody.record_provider_wallet(p_provider_wallet uuid, p_lease uuid, p_external_wallet_id text,
    p_addresses jsonb, p_evidence_sha256 bytea) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_wallet custody.provider_wallets%ROWTYPE;
    v_label text;
    v_family text;
    v_address text;
    v_canonical jsonb := '{}'::jsonb;
BEGIN
    IF p_external_wallet_id IS NULL OR p_external_wallet_id !~ '^[a-f0-9]{24}$'
       OR p_addresses IS NULL OR jsonb_typeof(p_addresses) <> 'object'
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32 THEN
        RAISE EXCEPTION 'a provider wallet needs its identifier, addresses and evidence digest' USING ERRCODE = 'CU001';
    END IF;
    SELECT * INTO v_wallet FROM custody.provider_wallets pw WHERE pw.id = p_provider_wallet FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provider wallet' USING ERRCODE = 'CU002';
    END IF;
    FOR v_label, v_family IN
        SELECT upper(pn.provider_network_code), n.chain_family FROM integrations.provider_networks pn
        JOIN wallets.networks n ON n.id = pn.network_id
        WHERE pn.provider_id = v_wallet.provider_id AND pn.retired_at IS NULL
    LOOP
        v_address := p_addresses ->> v_label;
        IF v_address IS NOT NULL THEN
            IF wallets.canonical_address(v_family, v_address) IS NULL THEN
                RAISE EXCEPTION 'the provider returned an invalid % address', v_family USING ERRCODE = 'CU001';
            END IF;
            v_canonical := v_canonical || jsonb_build_object(v_label, wallets.canonical_address(v_family, v_address));
        END IF;
    END LOOP;
    IF v_wallet.status = 'CREATED' THEN
        IF v_wallet.external_wallet_id <> p_external_wallet_id OR NOT (v_canonical @> v_wallet.addresses) THEN
            RAISE EXCEPTION 'the provider returned a different wallet than the one recorded' USING ERRCODE = 'CU004';
        END IF;
        RETURN v_wallet.addresses;
    END IF;
    IF v_wallet.status <> 'SUBMITTING' OR v_wallet.lease_token IS DISTINCT FROM p_lease THEN
        RAISE EXCEPTION 'the provider wallet lease was lost' USING ERRCODE = 'CU003';
    END IF;
    IF v_wallet.chosen_external_wallet_id IS NOT NULL AND v_wallet.chosen_external_wallet_id <> p_external_wallet_id THEN
        RAISE EXCEPTION 'the operator chose another provider wallet' USING ERRCODE = 'CU004';
    END IF;
    IF EXISTS (SELECT 1 FROM custody.provider_wallets pw
               WHERE pw.provider_id = v_wallet.provider_id AND pw.environment = v_wallet.environment
                 AND pw.external_wallet_id = p_external_wallet_id AND pw.id <> v_wallet.id) THEN
        RAISE EXCEPTION 'this provider wallet belongs to another customer' USING ERRCODE = 'CU004';
    END IF;
    UPDATE custody.provider_wallets pw SET status = 'CREATED', lease_token = NULL, locked_until = NULL,
        external_wallet_id = p_external_wallet_id, addresses = v_canonical, evidence_sha256 = p_evidence_sha256,
        completed_at = clock_timestamp(), last_error_code = NULL
    WHERE pw.id = v_wallet.id;
    PERFORM custody.audit('SYSTEM', NULL, 'PROVIDER_WALLET_CREATED', 'custody.provider_wallet', v_wallet.id, NULL,
        jsonb_build_object('component', 'custody-signer'));
    RETURN v_canonical;
END;
$$;

-- Records the provider wallet (custody.record_provider_wallet) and attaches
-- the request's network address to the customer's wallet through the Phase 6
-- functions, so every ownership rule applies (one customer and provider per
-- address). The signer seals and stores this network's key in the same
-- transaction (custody.begin_key_import / complete_key_import_v2) and then
-- calls custody.confirm_wallet_provisioning, which refuses to commit an
-- address whose key is not in custody.
CREATE FUNCTION custody.complete_wallet_provisioning(p_request uuid, p_provider_wallet uuid, p_lease uuid,
    p_external_wallet_id text, p_addresses jsonb, p_evidence_sha256 bytea)
RETURNS TABLE(address_id uuid, network_id uuid, address text, key_in_custody boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_request record;
    v_wallet custody.provider_wallets%ROWTYPE;
    v_addresses jsonb;
    v_key text;
    v_address text;
    v_recorded uuid;
BEGIN
    SELECT r.id, r.status, r.provider_id, w.user_id, an.network_id INTO v_request
    FROM wallets.wallet_provisioning_requests r
    JOIN wallets.wallet_profiles w ON w.id = r.wallet_profile_id
    JOIN wallets.asset_networks an ON an.id = r.asset_network_id
    WHERE r.id = p_request;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provisioning request' USING ERRCODE = 'CU002';
    END IF;
    SELECT * INTO v_wallet FROM custody.provider_wallets pw WHERE pw.id = p_provider_wallet;
    IF NOT FOUND OR v_wallet.customer_id <> v_request.user_id OR v_wallet.provider_id <> v_request.provider_id THEN
        RAISE EXCEPTION 'the provider wallet does not belong to this request''s customer' USING ERRCODE = 'CU005';
    END IF;
    v_addresses := custody.record_provider_wallet(p_provider_wallet, p_lease, p_external_wallet_id, p_addresses,
        p_evidence_sha256);
    IF v_request.status NOT IN ('SUBMITTED','UNKNOWN') THEN
        RAISE EXCEPTION 'provisioning request is %', lower(v_request.status) USING ERRCODE = 'WA009';
    END IF;
    SELECT upper(pn.provider_network_code) INTO v_key FROM integrations.provider_networks pn
    WHERE pn.provider_id = v_wallet.provider_id AND pn.network_id = v_request.network_id AND pn.retired_at IS NULL;
    v_address := v_addresses ->> v_key;
    IF v_address IS NULL THEN
        PERFORM wallets.record_provisioning_result(p_request, 'FAILED', p_external_wallet_id, NULL, NULL,
            'PROVIDER_ADDRESS_MISSING');
        RETURN;
    END IF;
    v_recorded := wallets.record_provisioning_result(p_request, 'PROVISIONED', p_external_wallet_id, v_address,
        NULL, NULL);
    PERFORM wallets.verify_deposit_address(v_recorded, 'onswitch:GET /wallet/' || p_external_wallet_id,
        p_evidence_sha256);
    RETURN QUERY SELECT v_recorded, v_request.network_id, v_address,
        EXISTS (SELECT 1 FROM custody.wallet_keys k WHERE k.network_id = v_request.network_id AND k.address = v_address
                  AND k.customer_id = v_request.user_id AND k.cipher IS NOT NULL);
END;
$$;

-- The last call of a provisioning transaction: the attached address must
-- have its key sealed in custody, or nothing commits.
CREATE FUNCTION custody.confirm_wallet_provisioning(p_request uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_address record;
BEGIN
    SELECT a.network_id, a.address, w.user_id INTO v_address
    FROM wallets.wallet_addresses a JOIN wallets.wallet_profiles w ON w.id = a.wallet_profile_id
    WHERE a.provisioning_request_id = p_request AND a.status = 'ACTIVE';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'no address was attached for this request' USING ERRCODE = 'CU003';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM custody.wallet_keys k
                   WHERE k.network_id = v_address.network_id AND k.address = v_address.address
                     AND k.customer_id = v_address.user_id AND k.cipher IS NOT NULL) THEN
        RAISE EXCEPTION 'an address is attached only with its key sealed in custody' USING ERRCODE = 'CU003';
    END IF;
    RETURN 'PROVISIONED';
END;
$$;

-- The signer could not complete this request (for example the returned key
-- does not control this network's address): the request fails with the
-- reason and nothing is attached. A created provider wallet stays recorded.
CREATE FUNCTION custody.fail_wallet_provisioning(p_request uuid, p_error_code text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_status text;
BEGIN
    IF p_error_code IS NULL OR p_error_code !~ '^[A-Z][A-Z0-9_]{1,63}$' THEN
        RAISE EXCEPTION 'a failure code is required' USING ERRCODE = 'CU001';
    END IF;
    SELECT r.status INTO v_status FROM wallets.wallet_provisioning_requests r WHERE r.id = p_request;
    IF v_status NOT IN ('SUBMITTED','UNKNOWN') OR NOT custody.key_issuing_provider(
            (SELECT r.provider_id FROM wallets.wallet_provisioning_requests r WHERE r.id = p_request)) THEN
        RETURN coalesce(v_status, 'UNKNOWN_REQUEST');
    END IF;
    PERFORM wallets.record_provisioning_result(p_request, 'FAILED', NULL, NULL, NULL, p_error_code);
    PERFORM custody.audit('SYSTEM', NULL, 'PROVIDER_ADDRESS_REFUSED', 'wallets.provisioning_request', p_request,
        NULL, jsonb_build_object('component', 'custody-signer', 'error', p_error_code));
    RETURN 'FAILED';
END;
$$;

-- Operator resolution of a wallet name that matched several provider
-- wallets: the authenticated operator (CUSTODY_APPROVE) names the provider
-- wallet that is DEYPAY's; the signer then completes with exactly that one.
CREATE FUNCTION custody.choose_provider_wallet(p_provider_wallet uuid, p_external_wallet_id text, p_reason text,
    p_actor uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_actor uuid := ledger.authenticated_operator(p_actor, 'CUSTODY_APPROVE');
    v_status text;
BEGIN
    IF p_external_wallet_id IS NULL OR p_external_wallet_id !~ '^[a-f0-9]{24}$'
       OR p_reason IS NULL OR NOT custody.printable(p_reason, 500) THEN
        RAISE EXCEPTION 'a provider wallet identifier and a reason are required' USING ERRCODE = 'CU001';
    END IF;
    SELECT pw.status INTO v_status FROM custody.provider_wallets pw WHERE pw.id = p_provider_wallet FOR UPDATE;
    IF v_status IS DISTINCT FROM 'REVIEW' THEN
        RAISE EXCEPTION 'only a provider wallet under review can be chosen' USING ERRCODE = 'CU003';
    END IF;
    UPDATE custody.provider_wallets pw SET status = 'UNKNOWN', chosen_external_wallet_id = p_external_wallet_id,
        last_error_code = 'OPERATOR_CHOSEN'
    WHERE pw.id = p_provider_wallet;
    PERFORM custody.audit('ADMIN', v_actor, 'PROVIDER_WALLET_CHOSEN', 'custody.provider_wallet', p_provider_wallet,
        p_reason, jsonb_build_object('external_wallet_id', p_external_wallet_id));
    RETURN 'UNKNOWN';
END;
$$;

---------------------------------------------------------------------------
-- 5. AES-256-GCM envelopes
---------------------------------------------------------------------------
-- The record cipher is declared per row. XChaCha20-Poly1305 records (24-byte
-- nonce) keep opening under their own cipher; AES-256-GCM records carry a
-- 96-bit nonce. Each data key seals exactly one record version, so no
-- AES-GCM key ever sees two nonces.
ALTER TABLE custody.wallet_keys DROP CONSTRAINT wallet_keys_cipher_check;
ALTER TABLE custody.wallet_keys DROP CONSTRAINT wallet_keys_nonce_check;
ALTER TABLE custody.wallet_keys ADD CONSTRAINT wallet_key_envelope CHECK (cipher IS NULL
    OR (cipher = 'XCHACHA20POLY1305' AND length(nonce) = 24)
    OR (cipher = 'AES256GCM' AND length(nonce) = 12));

-- Unchanged rules, except that the import may record either cipher and a
-- data-key rotation may move a record from XChaCha20-Poly1305 to AES-256-GCM
-- (never back).
CREATE OR REPLACE FUNCTION custody.guard_wallet_key() RETURNS trigger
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
        IF NEW.imported_at IS DISTINCT FROM OLD.imported_at
           OR NOT ((NEW.cipher = OLD.cipher AND NEW.encryption_version = OLD.encryption_version
                    AND NEW.nonce = OLD.nonce AND NEW.ciphertext = OLD.ciphertext
                    AND NEW.root_key_id <> OLD.root_key_id)
                   OR (NEW.encryption_version = OLD.encryption_version + 1 AND NEW.nonce <> OLD.nonce
                       AND NEW.ciphertext <> OLD.ciphertext AND NEW.wrapped_dek <> OLD.wrapped_dek
                       AND (NEW.cipher = OLD.cipher
                            OR (OLD.cipher = 'XCHACHA20POLY1305' AND NEW.cipher = 'AES256GCM')))) THEN
            RAISE EXCEPTION 'key material changes only by a root-key rewrap or a data-key rotation'
                USING ERRCODE = 'CU003';
        END IF;
    END IF;
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

-- complete_key_import with the declared record cipher.
CREATE FUNCTION custody.complete_key_import_v2(p_key uuid, p_cipher text, p_nonce bytea, p_ciphertext bytea,
    p_wrapped_dek bytea, p_root_key uuid)
RETURNS TABLE(lifecycle text, replayed boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    wallet_key custody.wallet_keys%ROWTYPE;
    root_status text;
BEGIN
    IF p_cipher IS NULL OR p_cipher NOT IN ('AES256GCM','XCHACHA20POLY1305') THEN
        RAISE EXCEPTION 'unknown record cipher' USING ERRCODE = 'CU001';
    END IF;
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
    UPDATE custody.wallet_keys k SET lifecycle = 'IMPORTED_ENCRYPTED', cipher = p_cipher,
        encryption_version = 1, nonce = p_nonce, ciphertext = p_ciphertext, wrapped_dek = p_wrapped_dek,
        root_key_id = p_root_key, imported_at = now()
    WHERE k.id = p_key;
    PERFORM custody.audit('SYSTEM', NULL, 'CUSTODY_KEY_IMPORTED', 'custody.wallet_key', p_key, NULL,
        jsonb_build_object('root_key_id', p_root_key, 'encryption_version', 1, 'cipher', p_cipher,
            'component', 'custody-signer'));
    RETURN QUERY SELECT 'IMPORTED_ENCRYPTED'::text, false;
END;
$$;

-- complete_data_key_rotation with the declared record cipher.
CREATE FUNCTION custody.complete_data_key_rotation_v2(p_approval uuid, p_encryption_version integer,
    p_cipher text, p_nonce bytea, p_ciphertext bytea, p_wrapped_dek bytea, p_root_key uuid) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    job custody.approvals%ROWTYPE := custody.claimed_job(p_approval, ARRAY['ROTATE_DATA_KEY']);
    current_version integer;
    root_status text;
BEGIN
    IF p_cipher IS NULL OR p_cipher NOT IN ('AES256GCM','XCHACHA20POLY1305') THEN
        RAISE EXCEPTION 'unknown record cipher' USING ERRCODE = 'CU001';
    END IF;
    SELECT k.encryption_version INTO current_version FROM custody.wallet_keys k WHERE k.id = job.target_id FOR UPDATE;
    IF current_version IS NULL OR p_encryption_version IS DISTINCT FROM current_version + 1
       OR (job.parameters ->> 'encryption_version')::integer IS DISTINCT FROM current_version THEN
        RAISE EXCEPTION 'the rotation must produce the next encryption version' USING ERRCODE = 'CU003';
    END IF;
    SELECT r.status INTO root_status FROM custody.root_keys r WHERE r.id = p_root_key FOR SHARE;
    IF root_status IS DISTINCT FROM 'ACTIVE' THEN
        RAISE EXCEPTION 'a rotated data key must be wrapped by the active root key' USING ERRCODE = 'CU006';
    END IF;
    UPDATE custody.wallet_keys k SET encryption_version = p_encryption_version, cipher = p_cipher, nonce = p_nonce,
        ciphertext = p_ciphertext, wrapped_dek = p_wrapped_dek, root_key_id = p_root_key
    WHERE k.id = job.target_id;
    PERFORM custody.close_job(job, 'EXECUTED', 'data key rotated to encryption version ' || p_encryption_version
        || ' (' || p_cipher || ')');
    RETURN p_encryption_version;
END;
$$;

-- The key material of a claimed job, with its declared cipher.
CREATE FUNCTION custody.job_key_envelope(p_approval uuid)
RETURNS TABLE(wallet_key_id uuid, customer_id uuid, network_id uuid, address text, algorithm text,
              lifecycle text, cipher text, encryption_version integer, nonce bytea, ciphertext bytea,
              wrapped_dek bytea, root_key_id uuid, protector text, key_reference text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    job custody.approvals%ROWTYPE := custody.claimed_job(p_approval, ARRAY['ROTATE_DATA_KEY','VERIFY_RECOVERY']);
BEGIN
    RETURN QUERY
    SELECT k.id, k.customer_id, k.network_id, k.address, k.algorithm, k.lifecycle, k.cipher, k.encryption_version,
           k.nonce, k.ciphertext, k.wrapped_dek, k.root_key_id, r.protector, r.key_reference
    FROM custody.wallet_keys k JOIN custody.root_keys r ON r.id = k.root_key_id
    WHERE k.id = job.target_id
    FOR UPDATE OF k;
END;
$$;

REVOKE ALL ON FUNCTION
    ledger.lock_customer_eligibility(uuid),
    integrations.guard_provider_asset(),
    integrations.reconcile_provider_catalog(text,jsonb,bytea),
    custody.guard_provider_wallet(),
    custody.key_issuing_provider(uuid),
    custody.provisioning_candidates(integer),
    custody.begin_wallet_provisioning(uuid,integer),
    custody.record_provider_wallet_outcome(uuid,uuid,text,text),
    custody.record_provider_wallet(uuid,uuid,text,jsonb,bytea),
    custody.complete_wallet_provisioning(uuid,uuid,uuid,text,jsonb,bytea),
    custody.confirm_wallet_provisioning(uuid),
    custody.fail_wallet_provisioning(uuid,text),
    custody.choose_provider_wallet(uuid,text,text,uuid),
    custody.complete_key_import_v2(uuid,text,bytea,bytea,bytea,uuid),
    custody.complete_data_key_rotation_v2(uuid,integer,text,bytea,bytea,bytea,uuid),
    custody.job_key_envelope(uuid)
FROM PUBLIC;
