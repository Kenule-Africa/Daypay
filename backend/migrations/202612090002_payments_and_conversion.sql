-- Batch 2: NGN on-ramp, USDC↔USDT conversion, NGN off-ramp, Pay Anyone,
-- bank verification, beneficiaries, unified quotes and pricing, native
-- OnSwitch developer fees collected into the company revenue wallet, and
-- execution-cost recovery for every custodial transfer (DEC-030, DEC-031).
--
-- One order engine serves the four products (`payments.payment_orders`):
--
--   quote ─▶ the withdrawals lane asks the provider (payments.provider_requests;
--            Core has no provider credential and no network) ─▶ immutable
--            quote evidence (payments.payment_quotes) bound to a confirmation
--            challenge (Auth issues the proof) ─▶ submit: funds reserved ─▶
--   ACCEPTED ─executor: /…/initiate with DEYPAY's reference─▶
--            ONRAMP: AWAITING_PAYMENT (bank instructions) ─▶ PROCESSING ─▶
--                    COMPLETED: the stablecoins reach the customer's own
--                    custodial address and are credited once, by the deposit
--                    pipeline only (chain finality, screening, CUSTOMER_CREDIT)
--            spend:  FUNDING: one custodial transfer of the exact provider
--                    deposit amount to the transaction-specific deposit
--                    address, executed and settled by the existing withdrawal
--                    executor and chain verifier (a payments.withdrawals row
--                    linked to the order, holding the order's reservation and
--                    proof) ─▶ PROCESSING ─▶ COMPLETED (payout or swap
--                    delivered; a swap's output is credited by the deposit
--                    pipeline like an on-ramp)
--   An initiation whose answer was lost is never sent again: the order is
--   looked up by its reference (INITIATION_UNKNOWN) and, if the provider
--   never created it, cancelled with the reservation released (no funds left
--   the wallet: funding starts only after a confirmed initiation).
--
-- Revenue (OnSwitch, confirmed 2026-12-09): developer fees exist only for
-- on-ramp and off-ramp (Pay Anyone is an off-ramp); they are paid in real
-- time to `developer_recipient`, an address of the company's OnSwitch revenue
-- wallet, in the destination asset (on-ramp) or the source asset (off-ramp).
-- There is no accumulated balance and no swap fee. DEYPAY records the fee
-- quoted and authorized, recognizes it as earned (Dr 1180 / Cr 4120 or 4130)
-- when the provider reports the payment completed, and as collected
-- (Dr 1150 / Cr 1180) only when a receipt in the revenue wallet that is bound
-- to the payment is confirmed final on chain.
--
-- New error codes (mapped in deypay-finops::payments):
--   PY001 invalid request          PY009 the provider refused the quote
--   PY002 invalid amount           PY010 the provider answer is unusable
--   PY003 unsupported route/pair   PY011 lookup limit reached
--   PY004 beneficiary problem      PY012 account not verified
--   PY005 not activated            PY013 unknown order or request
--   PY006 pricing not configured   PY014 idempotency conflict
--   PY007 revenue recipient missing or unverified
--   PY008 quote no longer valid

---------------------------------------------------------------------------
-- Configuration (database administrator, change control). Nothing seeded.
---------------------------------------------------------------------------
ALTER TABLE payments.fee_schedules DROP CONSTRAINT fee_schedules_operation_type_check;
ALTER TABLE payments.fee_schedules ADD CONSTRAINT fee_schedules_operation_type_check
    CHECK (operation_type IN ('WITHDRAWAL','INTERNAL_TRANSFER','PAYMENT_FUNDING'));

-- The DEYPAY fee of each payment product, in basis points of the payment
-- (sent to OnSwitch as a percentage: 50 bps is `0.5`). Conversion carries no
-- developer fee (OnSwitch swaps do not support one). Rows are never edited:
-- a change retires a row and adds another, so a quote keeps its policy.
CREATE TABLE payments.pricing_policies (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    operation_type text NOT NULL CHECK (operation_type IN ('ONRAMP','OFFRAMP','PAY_ANYONE','CONVERSION')),
    developer_fee_bps integer NOT NULL CHECK (developer_fee_bps BETWEEN 0 AND 10000),
    valid_from timestamptz NOT NULL DEFAULT now(),
    valid_until timestamptz,
    approval_reference text NOT NULL CHECK (length(approval_reference) BETWEEN 1 AND 256
        AND approval_reference !~ '[[:cntrl:]]' AND btrim(approval_reference) <> ''),
    created_by text NOT NULL DEFAULT session_user,
    created_at timestamptz NOT NULL DEFAULT now(),
    retired_at timestamptz,
    CHECK (operation_type <> 'CONVERSION' OR developer_fee_bps = 0),
    CHECK (valid_until IS NULL OR valid_until > valid_from)
);
CREATE TRIGGER pricing_policy_history BEFORE UPDATE ON payments.pricing_policies FOR EACH ROW
    WHEN (OLD.retired_at IS NOT NULL OR NEW.retired_at IS NULL
          OR (OLD.id, OLD.operation_type, OLD.developer_fee_bps, OLD.valid_from, OLD.valid_until,
              OLD.approval_reference, OLD.created_by, OLD.created_at)
             IS DISTINCT FROM
             (NEW.id, NEW.operation_type, NEW.developer_fee_bps, NEW.valid_from, NEW.valid_until,
              NEW.approval_reference, NEW.created_by, NEW.created_at))
    EXECUTE FUNCTION audit.reject_mutation();
CREATE TRIGGER no_pricing_policy_delete BEFORE DELETE OR TRUNCATE ON payments.pricing_policies
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Execution approval of each product per stablecoin route, with a
-- per-operation ceiling in the stablecoin's accounting units (the source for
-- conversion and off-ramp, the destination for on-ramp).
CREATE TABLE payments.payment_activations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    operation_type text NOT NULL CHECK (operation_type IN ('ONRAMP','OFFRAMP','PAY_ANYONE','CONVERSION')),
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    max_operation_minor numeric NOT NULL CHECK (max_operation_minor > 0
        AND max_operation_minor = trunc(max_operation_minor) AND max_operation_minor < 1e30),
    approval_reference text NOT NULL CHECK (length(approval_reference) BETWEEN 1 AND 256
        AND approval_reference !~ '[[:cntrl:]]' AND btrim(approval_reference) <> ''),
    activated_by text NOT NULL DEFAULT session_user,
    activated_at timestamptz NOT NULL DEFAULT now(),
    deactivated_at timestamptz
);
CREATE UNIQUE INDEX one_payment_activation ON payments.payment_activations(operation_type, asset_network_id)
    WHERE deactivated_at IS NULL;
CREATE TRIGGER no_payment_activation_delete BEFORE DELETE OR TRUNCATE ON payments.payment_activations
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Bank-account lookups per customer and window (anti-enumeration). Without
-- a policy row every lookup is refused.
CREATE TABLE payments.account_lookup_policy (
    id boolean PRIMARY KEY DEFAULT true CHECK (id),
    window_seconds integer NOT NULL CHECK (window_seconds BETWEEN 60 AND 86400),
    lookups_per_window integer NOT NULL CHECK (lookups_per_window BETWEEN 1 AND 1000),
    lookups_per_day integer NOT NULL CHECK (lookups_per_day BETWEEN 1 AND 10000),
    approval_reference text NOT NULL CHECK (length(approval_reference) BETWEEN 1 AND 256
        AND approval_reference !~ '[[:cntrl:]]'),
    recorded_by text NOT NULL DEFAULT session_user,
    recorded_at timestamptz NOT NULL DEFAULT now()
);

---------------------------------------------------------------------------
-- The company revenue wallet (one OnSwitch wallet, never a customer's)
---------------------------------------------------------------------------
-- Configured by the database administrator from the owner's production
-- setup; never created by DEYPAY. The executor verifies it against the
-- provider (GET /wallet/{id}) before any fee-bearing quote may name it.
CREATE TABLE payments.revenue_wallets (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    external_wallet_id text NOT NULL CHECK (external_wallet_id ~ '^[a-f0-9]{24}$'),
    approval_reference text NOT NULL CHECK (length(approval_reference) BETWEEN 1 AND 256
        AND approval_reference !~ '[[:cntrl:]]' AND btrim(approval_reference) <> ''),
    configured_by text NOT NULL DEFAULT session_user,
    configured_at timestamptz NOT NULL DEFAULT now(),
    verification_status text NOT NULL DEFAULT 'UNVERIFIED'
        CHECK (verification_status IN ('UNVERIFIED','VERIFIED','MISMATCH')),
    reported_addresses jsonb CHECK (reported_addresses IS NULL OR jsonb_typeof(reported_addresses) = 'object'),
    verification_sha256 bytea CHECK (verification_sha256 IS NULL OR length(verification_sha256) = 32),
    verified_at timestamptz,
    history_checked_at timestamptz,
    retired_at timestamptz,
    CHECK ((verification_status = 'UNVERIFIED') = (verified_at IS NULL))
);
CREATE UNIQUE INDEX one_revenue_wallet ON payments.revenue_wallets(provider_id, environment) WHERE retired_at IS NULL;
CREATE UNIQUE INDEX revenue_wallet_identity ON payments.revenue_wallets(provider_id, external_wallet_id);

-- The receiving address per approved route (USDC and USDT on Solana and
-- Polygon). It must be an address the revenue wallet reports, on the
-- route's network, and never a customer address.
CREATE TABLE payments.revenue_recipients (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    revenue_wallet_id uuid NOT NULL REFERENCES payments.revenue_wallets,
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    address text NOT NULL CHECK (address ~ '^[!-~]{1,128}$'),
    approval_reference text NOT NULL CHECK (length(approval_reference) BETWEEN 1 AND 256
        AND approval_reference !~ '[[:cntrl:]]' AND btrim(approval_reference) <> ''),
    configured_by text NOT NULL DEFAULT session_user,
    configured_at timestamptz NOT NULL DEFAULT now(),
    retired_at timestamptz
);
CREATE UNIQUE INDEX one_revenue_recipient ON payments.revenue_recipients(asset_network_id) WHERE retired_at IS NULL;

CREATE FUNCTION payments.guard_revenue_configuration() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_family text;
    v_network uuid;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF TG_TABLE_NAME = 'revenue_recipients' THEN
            IF OLD.retired_at IS NOT NULL OR NEW.retired_at IS NULL
               OR (NEW.id, NEW.revenue_wallet_id, NEW.asset_network_id, NEW.address, NEW.approval_reference,
                   NEW.configured_by, NEW.configured_at)
                  IS DISTINCT FROM (OLD.id, OLD.revenue_wallet_id, OLD.asset_network_id, OLD.address,
                   OLD.approval_reference, OLD.configured_by, OLD.configured_at) THEN
                RAISE EXCEPTION 'a revenue recipient is only ever retired' USING ERRCODE = '55000';
            END IF;
        ELSIF (NEW.id, NEW.provider_id, NEW.environment, NEW.external_wallet_id, NEW.approval_reference,
               NEW.configured_by, NEW.configured_at)
              IS DISTINCT FROM (OLD.id, OLD.provider_id, OLD.environment, OLD.external_wallet_id,
               OLD.approval_reference, OLD.configured_by, OLD.configured_at)
              OR (OLD.retired_at IS NOT NULL AND NEW.retired_at IS DISTINCT FROM OLD.retired_at) THEN
            RAISE EXCEPTION 'a revenue wallet''s identity never changes' USING ERRCODE = '55000';
        END IF;
        RETURN NEW;
    END IF;
    IF TG_TABLE_NAME = 'revenue_wallets' THEN
        IF EXISTS (SELECT 1 FROM custody.provider_wallets pw
                   WHERE pw.external_wallet_id = NEW.external_wallet_id
                      OR pw.chosen_external_wallet_id = NEW.external_wallet_id) THEN
            RAISE EXCEPTION 'a customer custodial wallet cannot receive revenue' USING ERRCODE = 'PY007';
        END IF;
        RETURN NEW;
    END IF;
    SELECT n.chain_family, n.id INTO v_family, v_network
    FROM wallets.asset_networks an JOIN wallets.networks n ON n.id = an.network_id
    JOIN wallets.assets a ON a.id = an.asset_id
    WHERE an.id = NEW.asset_network_id AND a.symbol IN ('USDC','USDT') AND an.verification_status = 'VERIFIED';
    IF v_family IS NULL OR wallets.canonical_address(v_family, NEW.address) IS DISTINCT FROM NEW.address THEN
        RAISE EXCEPTION 'the revenue address is not a canonical address of a verified stablecoin route'
            USING ERRCODE = 'PY007';
    END IF;
    IF EXISTS (SELECT 1 FROM wallets.wallet_addresses w WHERE w.asset_network_id IN
                   (SELECT an.id FROM wallets.asset_networks an WHERE an.network_id = v_network)
                 AND w.address = NEW.address)
       OR EXISTS (SELECT 1 FROM custody.provider_wallets pw, jsonb_each_text(coalesce(pw.addresses, '{}')) e
                  WHERE e.value = NEW.address) THEN
        RAISE EXCEPTION 'a customer address cannot receive revenue' USING ERRCODE = 'PY007';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM payments.revenue_wallets r WHERE r.id = NEW.revenue_wallet_id
                   AND r.retired_at IS NULL) THEN
        RAISE EXCEPTION 'the revenue wallet is not current' USING ERRCODE = 'PY007';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_revenue_wallet BEFORE INSERT OR UPDATE ON payments.revenue_wallets
    FOR EACH ROW EXECUTE FUNCTION payments.guard_revenue_configuration();
CREATE TRIGGER guard_revenue_recipient BEFORE INSERT OR UPDATE ON payments.revenue_recipients
    FOR EACH ROW EXECUTE FUNCTION payments.guard_revenue_configuration();
CREATE TRIGGER no_revenue_wallet_delete BEFORE DELETE OR TRUNCATE ON payments.revenue_wallets
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();
CREATE TRIGGER no_revenue_recipient_delete BEFORE DELETE OR TRUNCATE ON payments.revenue_recipients
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- A customer address can never become a revenue address afterwards either:
-- revenue receipts must stay outside the deposit-crediting pipeline.
CREATE FUNCTION payments.refuse_revenue_address() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM payments.revenue_recipients r
               JOIN wallets.asset_networks a ON a.id = r.asset_network_id
               JOIN wallets.asset_networks b ON b.network_id = a.network_id AND b.id = NEW.asset_network_id
               WHERE r.address = NEW.address) THEN
        RAISE EXCEPTION 'this address receives company revenue' USING ERRCODE = 'PY007';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER refuse_revenue_address BEFORE INSERT OR UPDATE OF address ON wallets.wallet_addresses
    FOR EACH ROW EXECUTE FUNCTION payments.refuse_revenue_address();

-- Provider-reported revenue wallet balances (GET /wallet/{id}/balance),
-- compared with ledger 1150 by reconciliation; never posted.
CREATE TABLE payments.revenue_balance_observations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    revenue_wallet_id uuid NOT NULL REFERENCES payments.revenue_wallets,
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    balance_minor numeric NOT NULL CHECK (balance_minor >= 0 AND balance_minor = trunc(balance_minor)),
    evidence_sha256 bytea NOT NULL CHECK (length(evidence_sha256) = 32),
    observed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX revenue_balance_latest ON payments.revenue_balance_observations(revenue_wallet_id, asset_network_id,
    observed_at DESC);
CREATE TRIGGER immutable_revenue_balances BEFORE UPDATE OR DELETE OR TRUNCATE
    ON payments.revenue_balance_observations FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

---------------------------------------------------------------------------
-- Bank directory, account verification and beneficiaries
---------------------------------------------------------------------------
CREATE TABLE payments.institutions (
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    country text NOT NULL CHECK (country ~ '^[A-Z]{2}$'),
    code text NOT NULL CHECK (code ~ '^[A-Za-z0-9_-]{1,32}$'),
    name text NOT NULL CHECK (length(name) BETWEEN 1 AND 128 AND name !~ '[[:cntrl:]]'),
    -- The provider returned this code for more than one institution in the
    -- same directory (e.g. 090567, 100010 on 2026-12-09). Which institution
    -- a payment would reach can't be established, so the code is neither
    -- offered, verified nor paid to until the provider resolves it; `name`
    -- then records every name it returned, for operators.
    ambiguous boolean NOT NULL DEFAULT false,
    refreshed_at timestamptz NOT NULL,
    PRIMARY KEY (provider_id, environment, country, code)
);

-- One account-name verification. The account number is kept only to
-- create the beneficiary the customer confirms; responses show its last
-- four digits.
CREATE TABLE payments.account_lookups (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES identity.users,
    bank_code text NOT NULL CHECK (bank_code ~ '^[A-Za-z0-9_-]{1,32}$'),
    account_number text NOT NULL CHECK (account_number ~ '^[0-9]{10}$'),
    status text NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING','VERIFIED','NOT_VERIFIED')),
    account_name text CHECK (account_name IS NULL OR (length(account_name) BETWEEN 1 AND 128
        AND account_name !~ '[[:cntrl:]]')),
    evidence_sha256 bytea CHECK (evidence_sha256 IS NULL OR length(evidence_sha256) = 32),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    resolved_at timestamptz,
    CHECK ((status = 'VERIFIED') = (account_name IS NOT NULL)),
    CHECK ((status = 'PENDING') = (resolved_at IS NULL))
);
CREATE INDEX account_lookups_usage ON payments.account_lookups(user_id, created_at DESC);

-- DEYPAY's own record of a bank recipient: provider-independent, owned by
-- one customer. SELF when the verified account name matches the customer's
-- profile name (cash out to own bank); any verified account may be paid
-- through Pay Anyone. A verification older than 30 days must be renewed
-- before a quote.
CREATE TABLE payments.bank_beneficiaries (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES identity.users,
    relationship text NOT NULL CHECK (relationship IN ('SELF','THIRD_PARTY')),
    country text NOT NULL DEFAULT 'NG' CHECK (country = 'NG'),
    currency text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
    bank_code text NOT NULL CHECK (bank_code ~ '^[A-Za-z0-9_-]{1,32}$'),
    bank_name text NOT NULL CHECK (length(bank_name) BETWEEN 1 AND 128 AND bank_name !~ '[[:cntrl:]]'),
    account_number text NOT NULL CHECK (account_number ~ '^[0-9]{10}$'),
    account_name text NOT NULL CHECK (length(account_name) BETWEEN 1 AND 128 AND account_name !~ '[[:cntrl:]]'),
    holder_type text NOT NULL DEFAULT 'INDIVIDUAL' CHECK (holder_type IN ('INDIVIDUAL','BUSINESS')),
    display_label text CHECK (display_label IS NULL OR (length(display_label) BETWEEN 1 AND 64
        AND display_label !~ '[[:cntrl:]]')),
    lookup_id uuid NOT NULL REFERENCES payments.account_lookups,
    verified_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    removed_at timestamptz
);
CREATE UNIQUE INDEX one_bank_beneficiary ON payments.bank_beneficiaries(user_id, bank_code, account_number)
    WHERE removed_at IS NULL;
CREATE INDEX bank_beneficiaries_customer ON payments.bank_beneficiaries(user_id, created_at DESC, id DESC);
CREATE TRIGGER no_bank_beneficiary_delete BEFORE DELETE OR TRUNCATE ON payments.bank_beneficiaries
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

---------------------------------------------------------------------------
-- Provider requests: Core asks, the withdrawals lane answers
---------------------------------------------------------------------------
-- Core runs without a provider credential or network, so a live quote, an
-- account lookup or a directory refresh is a durable request the executor
-- answers within seconds. Nothing in a request moves money.
CREATE TABLE payments.provider_requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid REFERENCES identity.users,
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    request_kind text NOT NULL CHECK (request_kind IN ('QUOTE','ACCOUNT_LOOKUP','INSTITUTIONS')),
    terms jsonb NOT NULL CHECK (jsonb_typeof(terms) = 'object'),
    payload jsonb NOT NULL CHECK (jsonb_typeof(payload) = 'object'),
    status text NOT NULL DEFAULT 'PENDING'
        CHECK (status IN ('PENDING','CLAIMED','ANSWERED','REJECTED','FAILED','EXPIRED')),
    lease_token uuid,
    locked_until timestamptz,
    answer jsonb CHECK (answer IS NULL OR jsonb_typeof(answer) IN ('object','array')),
    evidence_sha256 bytea CHECK (evidence_sha256 IS NULL OR length(evidence_sha256) = 32),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires_at timestamptz NOT NULL,
    answered_at timestamptz,
    CHECK ((status = 'CLAIMED') = (lease_token IS NOT NULL) AND (lease_token IS NULL) = (locked_until IS NULL)),
    CHECK ((status = 'ANSWERED') = (answer IS NOT NULL))
);
CREATE INDEX provider_requests_work ON payments.provider_requests(created_at) WHERE status IN ('PENDING','CLAIMED');
CREATE INDEX provider_requests_customer ON payments.provider_requests(user_id, created_at DESC);

---------------------------------------------------------------------------
-- Quotes and orders
---------------------------------------------------------------------------
-- The terms shown to the customer, with the provider's own quote and its
-- digest. Immutable except for its single use; the pricing policy, fee and
-- revenue recipient are fixed here, so a later policy change never alters
-- an authorized quote.
CREATE TABLE payments.payment_quotes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_request_id uuid NOT NULL UNIQUE REFERENCES payments.provider_requests,
    user_id uuid NOT NULL REFERENCES identity.users,
    session_id uuid NOT NULL,
    operation_type text NOT NULL CHECK (operation_type IN ('ONRAMP','OFFRAMP','PAY_ANYONE','CONVERSION')),
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    wallet_profile_id uuid NOT NULL REFERENCES wallets.wallet_profiles,
    source_asset_network_id uuid REFERENCES wallets.asset_networks,
    source_currency text NOT NULL CHECK (source_currency IN ('NGN','USDC','USDT')),
    source_precision smallint NOT NULL CHECK (source_precision BETWEEN 0 AND 18),
    source_amount_minor numeric NOT NULL CHECK (source_amount_minor > 0 AND source_amount_minor = trunc(source_amount_minor)),
    destination_asset_network_id uuid REFERENCES wallets.asset_networks,
    destination_currency text NOT NULL CHECK (destination_currency IN ('NGN','USDC','USDT')),
    destination_precision smallint NOT NULL CHECK (destination_precision BETWEEN 0 AND 18),
    destination_amount_minor numeric NOT NULL CHECK (destination_amount_minor > 0
        AND destination_amount_minor = trunc(destination_amount_minor)),
    exact_output boolean NOT NULL,
    rate text NOT NULL CHECK (rate ~ '^[0-9]{1,24}(\.[0-9]{1,18})?$'),
    pricing_policy_id uuid NOT NULL REFERENCES payments.pricing_policies,
    developer_fee_bps integer NOT NULL CHECK (developer_fee_bps BETWEEN 0 AND 10000),
    developer_fee_minor numeric NOT NULL CHECK (developer_fee_minor >= 0 AND developer_fee_minor = trunc(developer_fee_minor)),
    developer_fee_asset_network_id uuid REFERENCES wallets.asset_networks,
    revenue_recipient_id uuid REFERENCES payments.revenue_recipients,
    provider_fee_minor numeric NOT NULL DEFAULT 0 CHECK (provider_fee_minor >= 0
        AND provider_fee_minor = trunc(provider_fee_minor)),
    execution_cost_minor numeric NOT NULL DEFAULT 0 CHECK (execution_cost_minor >= 0
        AND execution_cost_minor = trunc(execution_cost_minor)),
    fee_schedule_id uuid REFERENCES payments.fee_schedules,
    network_fee_estimate_id uuid REFERENCES payments.network_fee_estimates,
    total_debit_minor numeric NOT NULL CHECK (total_debit_minor > 0),
    beneficiary_id uuid REFERENCES payments.bank_beneficiaries,
    provider_quote jsonb NOT NULL CHECK (jsonb_typeof(provider_quote) = 'object'),
    evidence_sha256 bytea NOT NULL CHECK (length(evidence_sha256) = 32),
    challenge_id uuid UNIQUE REFERENCES identity.verification_challenges,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires_at timestamptz NOT NULL,
    used_at timestamptz,
    CHECK (expires_at > created_at),
    CHECK ((developer_fee_bps = 0) = (developer_fee_minor = 0 AND revenue_recipient_id IS NULL)),
    CHECK ((revenue_recipient_id IS NULL) = (developer_fee_asset_network_id IS NULL)),
    CHECK ((operation_type = 'ONRAMP') = (source_asset_network_id IS NULL)),
    CHECK ((operation_type IN ('OFFRAMP','PAY_ANYONE')) = (destination_asset_network_id IS NULL)),
    CHECK ((operation_type IN ('OFFRAMP','PAY_ANYONE')) = (beneficiary_id IS NOT NULL)),
    CHECK ((operation_type = 'ONRAMP') = (challenge_id IS NULL)),
    CHECK (operation_type = 'ONRAMP' OR total_debit_minor = source_amount_minor + execution_cost_minor)
);
CREATE INDEX payment_quotes_customer ON payments.payment_quotes(user_id, created_at DESC);
CREATE FUNCTION payments.guard_payment_quote() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF OLD.used_at IS NOT NULL OR NEW.used_at IS NULL
       OR (to_jsonb(NEW) - 'used_at') IS DISTINCT FROM (to_jsonb(OLD) - 'used_at') THEN
        RAISE EXCEPTION 'a payment quote is used once and never changes' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_payment_quote BEFORE UPDATE ON payments.payment_quotes
    FOR EACH ROW EXECUTE FUNCTION payments.guard_payment_quote();
CREATE TRIGGER no_payment_quote_delete BEFORE DELETE OR TRUNCATE ON payments.payment_quotes
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

CREATE TABLE payments.payment_orders (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    transaction_id uuid NOT NULL UNIQUE,
    user_id uuid NOT NULL REFERENCES identity.users,
    operation_type text NOT NULL CHECK (operation_type IN ('ONRAMP','OFFRAMP','PAY_ANYONE','CONVERSION')),
    quote_id uuid NOT NULL UNIQUE REFERENCES payments.payment_quotes,
    authorization_proof_id uuid UNIQUE REFERENCES identity.transaction_proofs,
    reservation_id uuid UNIQUE REFERENCES ledger.reservations,
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    provider_wallet_id uuid NOT NULL REFERENCES custody.provider_wallets,
    -- DEYPAY's reference, sent as the provider's `reference`; the only key
    -- by which a lost initiation is ever looked up.
    provider_reference uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    -- SETTLING: the provider reports an on-ramp or conversion complete; the
    -- order completes only when the deposit pipeline has credited the
    -- delivered stablecoins (settlement_deposit_id).
    status text NOT NULL DEFAULT 'ACCEPTED' CHECK (status IN ('ACCEPTED','INITIATING','INITIATION_UNKNOWN',
        'AWAITING_PAYMENT','FUNDING','PROCESSING','SETTLING','COMPLETED','FAILED','CANCELLED','EXPIRED',
        'UNDER_REVIEW')),
    status_reason text CHECK (status_reason IS NULL OR status_reason ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    lease_token uuid,
    locked_until timestamptz,
    next_check_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    check_attempts integer NOT NULL DEFAULT 0 CHECK (check_attempts >= 0),
    last_checked_at timestamptz,
    initiated_at timestamptz,
    deposit_address text CHECK (deposit_address IS NULL OR deposit_address ~ '^[!-~]{1,128}$'),
    deposit_amount_minor numeric CHECK (deposit_amount_minor IS NULL OR (deposit_amount_minor > 0
        AND deposit_amount_minor = trunc(deposit_amount_minor))),
    payment_instructions jsonb CHECK (payment_instructions IS NULL OR jsonb_typeof(payment_instructions) = 'object'),
    instructions_expire_at timestamptz,
    funding_withdrawal_id uuid UNIQUE REFERENCES payments.withdrawals,
    provider_status text CHECK (provider_status IS NULL OR provider_status ~ '^[A-Z_]{1,32}$'),
    provider_hash text CHECK (provider_hash IS NULL OR provider_hash ~ '^[!-~]{1,128}$'),
    explorer_url text CHECK (explorer_url IS NULL OR (length(explorer_url) <= 512 AND explorer_url ~ '^https://[!-~]+$')),
    delivered_amount_minor numeric CHECK (delivered_amount_minor IS NULL OR delivered_amount_minor >= 0),
    last_evidence_sha256 bytea CHECK (last_evidence_sha256 IS NULL OR length(last_evidence_sha256) = 32),
    release_journal_id uuid REFERENCES ledger.journals,
    -- The customer's own custodial address sent as the provider's
    -- refund_address (spending products), recorded at initiation.
    refund_address text CHECK (refund_address IS NULL OR refund_address ~ '^[!-~]{1,128}$'),
    -- When the provider first reported the payment COMPLETED (its own
    -- status stays in provider_status), and the credited deposit that
    -- settled an on-ramp or conversion.
    provider_completed_at timestamptz,
    settlement_deposit_id uuid UNIQUE REFERENCES payments.deposits,
    settled_at timestamptz,
    -- A finished order that may still exist at the provider (expired
    -- on-ramp, cancelled unresolved initiation) is looked up until then, so
    -- a late provider record is recorded, never acted on.
    watch_until timestamptz,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    completed_at timestamptz,
    FOREIGN KEY (user_id, transaction_id) REFERENCES payments.transactions(user_id, id),
    CHECK (status <> 'SETTLING' OR (operation_type IN ('ONRAMP','CONVERSION') AND provider_completed_at IS NOT NULL)),
    CHECK (status <> 'COMPLETED' OR provider_completed_at IS NOT NULL),
    CHECK (status <> 'COMPLETED' OR operation_type NOT IN ('ONRAMP','CONVERSION') OR settlement_deposit_id IS NOT NULL),
    CHECK ((settlement_deposit_id IS NULL) = (settled_at IS NULL)),
    CHECK (watch_until IS NULL OR status IN ('CANCELLED','EXPIRED')),
    CHECK ((status = 'INITIATING') = (lease_token IS NOT NULL) AND (lease_token IS NULL) = (locked_until IS NULL)),
    CHECK ((operation_type = 'ONRAMP') = (reservation_id IS NULL)),
    CHECK ((operation_type = 'ONRAMP') = (authorization_proof_id IS NULL)),
    CHECK (status <> 'AWAITING_PAYMENT' OR (operation_type = 'ONRAMP' AND payment_instructions IS NOT NULL)),
    CHECK (status NOT IN ('FUNDING') OR (operation_type <> 'ONRAMP' AND funding_withdrawal_id IS NOT NULL
        AND deposit_address IS NOT NULL)),
    CHECK ((status IN ('COMPLETED','FAILED','CANCELLED','EXPIRED')) = (completed_at IS NOT NULL))
);
CREATE INDEX payment_orders_customer ON payments.payment_orders(user_id, created_at DESC, id DESC);
CREATE INDEX payment_orders_work ON payments.payment_orders(next_check_at)
    WHERE status IN ('ACCEPTED','INITIATING','INITIATION_UNKNOWN','AWAITING_PAYMENT','PROCESSING','UNDER_REVIEW')
       OR watch_until IS NOT NULL;
CREATE INDEX payment_orders_settling ON payments.payment_orders(provider_completed_at) WHERE status = 'SETTLING';
CREATE INDEX payment_orders_hash ON payments.payment_orders(provider_hash) WHERE provider_hash IS NOT NULL;
CREATE TRIGGER no_payment_order_delete BEFORE DELETE OR TRUNCATE ON payments.payment_orders
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

CREATE FUNCTION withdrawals.order_transition_allowed(p_from text, p_to text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT (p_from, p_to) IN (
        ('ACCEPTED','INITIATING'), ('ACCEPTED','CANCELLED'), ('ACCEPTED','UNDER_REVIEW'),
        ('INITIATING','ACCEPTED'), ('INITIATING','INITIATION_UNKNOWN'), ('INITIATING','AWAITING_PAYMENT'),
        ('INITIATING','FUNDING'), ('INITIATING','CANCELLED'), ('INITIATING','FAILED'), ('INITIATING','UNDER_REVIEW'),
        ('INITIATION_UNKNOWN','AWAITING_PAYMENT'), ('INITIATION_UNKNOWN','FUNDING'),
        ('INITIATION_UNKNOWN','CANCELLED'), ('INITIATION_UNKNOWN','FAILED'), ('INITIATION_UNKNOWN','UNDER_REVIEW'),
        ('AWAITING_PAYMENT','PROCESSING'), ('AWAITING_PAYMENT','COMPLETED'), ('AWAITING_PAYMENT','EXPIRED'),
        ('AWAITING_PAYMENT','FAILED'), ('AWAITING_PAYMENT','UNDER_REVIEW'),
        ('FUNDING','PROCESSING'), ('FUNDING','FAILED'), ('FUNDING','UNDER_REVIEW'),
        ('AWAITING_PAYMENT','SETTLING'),
        ('PROCESSING','COMPLETED'), ('PROCESSING','SETTLING'), ('PROCESSING','FAILED'),
        ('PROCESSING','UNDER_REVIEW'),
        ('SETTLING','COMPLETED'),
        ('UNDER_REVIEW','FUNDING'), ('UNDER_REVIEW','PROCESSING'), ('UNDER_REVIEW','COMPLETED'),
        ('UNDER_REVIEW','SETTLING'), ('UNDER_REVIEW','FAILED'), ('UNDER_REVIEW','CANCELLED'),
        ('UNDER_REVIEW','AWAITING_PAYMENT'), ('UNDER_REVIEW','INITIATION_UNKNOWN'));
$$;

CREATE FUNCTION withdrawals.guard_payment_order() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'ACCEPTED' THEN
            RAISE EXCEPTION 'an order starts accepted' USING ERRCODE = 'PY001';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.id, NEW.transaction_id, NEW.user_id, NEW.operation_type, NEW.quote_id, NEW.authorization_proof_id,
        NEW.reservation_id, NEW.provider_id, NEW.environment, NEW.provider_wallet_id, NEW.provider_reference,
        NEW.created_at)
       IS DISTINCT FROM
       (OLD.id, OLD.transaction_id, OLD.user_id, OLD.operation_type, OLD.quote_id, OLD.authorization_proof_id,
        OLD.reservation_id, OLD.provider_id, OLD.environment, OLD.provider_wallet_id, OLD.provider_reference,
        OLD.created_at) THEN
        RAISE EXCEPTION 'the authorized terms of an order never change' USING ERRCODE = '55000';
    END IF;
    IF OLD.status IN ('COMPLETED','FAILED','CANCELLED','EXPIRED')
       AND (NEW.status IS DISTINCT FROM OLD.status OR NEW.completed_at IS DISTINCT FROM OLD.completed_at) THEN
        RAISE EXCEPTION 'a finished order never changes status' USING ERRCODE = '55000';
    END IF;
    IF (OLD.funding_withdrawal_id IS NOT NULL AND NEW.funding_withdrawal_id IS DISTINCT FROM OLD.funding_withdrawal_id)
       OR (OLD.deposit_address IS NOT NULL AND NEW.deposit_address IS DISTINCT FROM OLD.deposit_address)
       OR (OLD.deposit_amount_minor IS NOT NULL AND NEW.deposit_amount_minor IS DISTINCT FROM OLD.deposit_amount_minor)
       OR (OLD.provider_hash IS NOT NULL AND NEW.provider_hash IS DISTINCT FROM OLD.provider_hash)
       OR (OLD.refund_address IS NOT NULL AND NEW.refund_address IS DISTINCT FROM OLD.refund_address)
       OR (OLD.provider_completed_at IS NOT NULL
           AND NEW.provider_completed_at IS DISTINCT FROM OLD.provider_completed_at)
       OR (OLD.settlement_deposit_id IS NOT NULL
           AND NEW.settlement_deposit_id IS DISTINCT FROM OLD.settlement_deposit_id)
       OR (OLD.payment_instructions IS NOT NULL
           AND NEW.payment_instructions IS DISTINCT FROM OLD.payment_instructions) THEN
        RAISE EXCEPTION 'provider references of an order are recorded once' USING ERRCODE = '55000';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT withdrawals.order_transition_allowed(OLD.status, NEW.status) THEN
        RAISE EXCEPTION 'an order cannot change from % to %', OLD.status, NEW.status USING ERRCODE = 'PY001';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_payment_order BEFORE INSERT OR UPDATE ON payments.payment_orders
    FOR EACH ROW EXECUTE FUNCTION withdrawals.guard_payment_order();

CREATE FUNCTION withdrawals.order_transaction_status(p_kind text, p_status text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE p_status WHEN 'ACCEPTED' THEN CASE WHEN p_kind = 'ONRAMP' THEN 'VALIDATED' ELSE 'RESERVED' END
        WHEN 'INITIATING' THEN 'SUBMITTED' WHEN 'INITIATION_UNKNOWN' THEN 'PENDING_RECONCILIATION'
        WHEN 'AWAITING_PAYMENT' THEN 'AWAITING_FUNDS' WHEN 'FUNDING' THEN 'PROCESSING'
        WHEN 'PROCESSING' THEN CASE p_kind WHEN 'CONVERSION' THEN 'CONVERTING' WHEN 'ONRAMP' THEN 'PROCESSING'
                                           ELSE 'PAYOUT_PROCESSING' END
        WHEN 'SETTLING' THEN 'CONFIRMING'
        WHEN 'UNDER_REVIEW' THEN 'UNDER_REVIEW' ELSE p_status END;
$$;

CREATE FUNCTION withdrawals.sync_order_transaction() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_previous text;
    v_next text := withdrawals.order_transaction_status(NEW.operation_type, NEW.status);
BEGIN
    SELECT t.status INTO v_previous FROM payments.transactions t WHERE t.id = NEW.transaction_id;
    IF v_previous IS NOT DISTINCT FROM v_next THEN
        RETURN NULL;
    END IF;
    UPDATE payments.transactions t SET status = v_next, updated_at = greatest(clock_timestamp(), t.updated_at),
        completed_at = CASE WHEN v_next IN ('COMPLETED','FAILED','CANCELLED','EXPIRED') THEN coalesce(t.completed_at,
            NEW.completed_at) ELSE t.completed_at END
    WHERE t.id = NEW.transaction_id;
    INSERT INTO payments.transaction_status_history(transaction_id, previous_status, new_status, reason_code,
        actor_type, actor_id)
    VALUES (NEW.transaction_id, v_previous, v_next, NEW.status_reason, 'SYSTEM', NULL);
    RETURN NULL;
END;
$$;
CREATE TRIGGER payment_order_transaction_status AFTER INSERT OR UPDATE OF status ON payments.payment_orders
    FOR EACH ROW EXECUTE FUNCTION withdrawals.sync_order_transaction();

-- The funding leg is a custodial transfer like any other, linked to its
-- order. Its business transaction is the order's.
ALTER TABLE payments.withdrawals ADD COLUMN payment_order_id uuid UNIQUE REFERENCES payments.payment_orders;
CREATE FUNCTION withdrawals.guard_funding_link() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF NEW.payment_order_id IS DISTINCT FROM OLD.payment_order_id THEN
        RAISE EXCEPTION 'a funding transfer belongs to one order' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_funding_link BEFORE UPDATE ON payments.withdrawals
    FOR EACH ROW EXECUTE FUNCTION withdrawals.guard_funding_link();

---------------------------------------------------------------------------
-- Developer fees and revenue wallet receipts
---------------------------------------------------------------------------
-- One fee-bearing order's developer fee, from quote to collection:
--   AUTHORIZED  quoted, authorized and sent with the initiation
--   EARNED      the provider reported the payment completed with the fee
--               (Dr 1180 pending settlement / Cr revenue)
--   COLLECTED   a receipt in the revenue wallet bound to this payment is
--               final on chain (Dr 1150 / Cr 1180)
--   NOT_EARNED  the payment failed or expired before completion
--   UNDER_REVIEW the provider's fee differs from the authorized fee
CREATE TABLE payments.developer_fees (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id uuid NOT NULL UNIQUE REFERENCES payments.payment_orders,
    operation_type text NOT NULL CHECK (operation_type IN ('ONRAMP','OFFRAMP','PAY_ANYONE')),
    asset_id uuid NOT NULL REFERENCES wallets.assets,
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    revenue_recipient_id uuid NOT NULL REFERENCES payments.revenue_recipients,
    recipient_address text NOT NULL,
    fee_bps integer NOT NULL CHECK (fee_bps BETWEEN 1 AND 10000),
    authorized_minor numeric NOT NULL CHECK (authorized_minor >= 0 AND authorized_minor = trunc(authorized_minor)),
    earned_minor numeric CHECK (earned_minor IS NULL OR (earned_minor >= 0 AND earned_minor = trunc(earned_minor))),
    status text NOT NULL DEFAULT 'AUTHORIZED'
        CHECK (status IN ('AUTHORIZED','EARNED','COLLECTED','NOT_EARNED','UNDER_REVIEW')),
    status_reason text CHECK (status_reason IS NULL OR status_reason ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    earned_journal_id uuid UNIQUE REFERENCES ledger.journals,
    collected_journal_id uuid UNIQUE REFERENCES ledger.journals,
    earned_at timestamptz,
    collected_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((status IN ('EARNED','COLLECTED')) = (earned_journal_id IS NOT NULL AND earned_minor IS NOT NULL)),
    CHECK ((status = 'COLLECTED') = (collected_journal_id IS NOT NULL))
);
CREATE INDEX developer_fees_pending ON payments.developer_fees(asset_network_id, status) WHERE status = 'EARNED';
CREATE TRIGGER no_developer_fee_delete BEFORE DELETE OR TRUNCATE ON payments.developer_fees
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Incoming transfers to the revenue wallet, from its provider history. A
-- receipt is bound to a developer fee only by the payment's own transaction
-- hash or provider reference, never by amount alone; anything else stays
-- UNMATCHED for reconciliation, and a receipt that more than one payment
-- could claim (or a payment more than one receipt could) is held AMBIGUOUS
-- for reconciliation, never bound by order. Every receipt is verified on chain.
CREATE TABLE payments.revenue_receipts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    revenue_wallet_id uuid NOT NULL REFERENCES payments.revenue_wallets,
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    network_id uuid NOT NULL REFERENCES wallets.networks,
    recipient_address text NOT NULL,
    tx_hash text NOT NULL CHECK (tx_hash ~ '^[0-9A-Za-z]{64,88}$|^0x[0-9a-f]{64}$'),
    provider_reference text CHECK (provider_reference IS NULL OR provider_reference ~ '^[!-~]{1,128}$'),
    amount_minor numeric NOT NULL CHECK (amount_minor > 0 AND amount_minor = trunc(amount_minor)),
    developer_fee_id uuid UNIQUE REFERENCES payments.developer_fees,
    match_status text NOT NULL DEFAULT 'UNMATCHED' CHECK (match_status IN ('UNMATCHED','MATCHED','AMBIGUOUS')),
    chain_status text NOT NULL DEFAULT 'PENDING' CHECK (chain_status IN ('PENDING','CONFIRMED','MISMATCH','FAILED')),
    transfer_index text,
    block_reference text,
    chain_evidence_reference text,
    chain_evidence_sha256 bytea CHECK (chain_evidence_sha256 IS NULL OR length(chain_evidence_sha256) = 32),
    evidence_sha256 bytea NOT NULL CHECK (length(evidence_sha256) = 32),
    check_attempts integer NOT NULL DEFAULT 0 CHECK (check_attempts >= 0),
    next_check_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    observed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    verified_at timestamptz,
    CHECK ((match_status = 'MATCHED') = (developer_fee_id IS NOT NULL)),
    CHECK ((chain_status = 'CONFIRMED') = (verified_at IS NOT NULL AND transfer_index IS NOT NULL)),
    UNIQUE (network_id, tx_hash, recipient_address, amount_minor)
);
CREATE INDEX revenue_receipts_chain_work ON payments.revenue_receipts(next_check_at) WHERE chain_status = 'PENDING';
CREATE TRIGGER no_revenue_receipt_delete BEFORE DELETE OR TRUNCATE ON payments.revenue_receipts
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

---------------------------------------------------------------------------
-- Refunds of funded payments the provider failed (DEC-035)
---------------------------------------------------------------------------
-- A funded off-ramp, Pay Anyone or conversion that the provider reports
-- FAILED (or REVERSED) has already spent the customer's stablecoins on the
-- funding transfer; the provider documents only that it returns the deposit
-- to the refund_address sent with the initiation (the customer's own
-- custodial address). It documents no refund reference, hash, amount or
-- timing, so a returned transfer is never matched to a payment by amount,
-- address or time: the deposit pipeline credits it as an ordinary deposit,
-- and the case stays open until verified evidence links the deposit to the
-- refund (a dual-controlled operator resolution). The case then follows the
-- linked deposit through the deposit pipeline:
--   EXPECTED    funded failure recorded, nothing linked yet
--   DETECTED    a linked deposit is observed, not yet final
--   VERIFYING   a linked deposit is being finalised or screened
--   CREDITED    linked credited deposits equal the funded amount (final)
--   PARTIAL     linked credited deposits are less than the funded amount
--   MISMATCHED  more than the funded amount, or a linked deposit failed
--   OVERDUE     nothing linked within the expected window (investigation)
--   RESOLVED    closed by a dual-controlled resolution with evidence (final)
CREATE TABLE payments.payment_refunds (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id uuid NOT NULL UNIQUE REFERENCES payments.payment_orders,
    user_id uuid NOT NULL REFERENCES identity.users,
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    refund_address text NOT NULL CHECK (refund_address ~ '^[!-~]{1,128}$'),
    expected_minor numeric NOT NULL CHECK (expected_minor > 0 AND expected_minor = trunc(expected_minor)),
    credited_minor numeric NOT NULL DEFAULT 0 CHECK (credited_minor >= 0 AND credited_minor = trunc(credited_minor)),
    status text NOT NULL DEFAULT 'EXPECTED' CHECK (status IN ('EXPECTED','DETECTED','VERIFYING','CREDITED',
        'PARTIAL','MISMATCHED','OVERDUE','RESOLVED')),
    status_reason text CHECK (status_reason IS NULL OR status_reason ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    provider_status text CHECK (provider_status IS NULL OR provider_status ~ '^[A-Z_]{1,32}$'),
    failure_evidence_sha256 bytea NOT NULL CHECK (length(failure_evidence_sha256) = 32),
    due_at timestamptz NOT NULL,
    resolution_outcome text CHECK (resolution_outcome IS NULL
        OR resolution_outcome IN ('SHORTFALL_ACCEPTED','DISCREPANCY_EXPLAINED')),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    credited_at timestamptz,
    resolved_at timestamptz,
    CHECK ((status = 'CREDITED') = (credited_at IS NOT NULL AND resolved_at IS NULL)),
    CHECK (status <> 'CREDITED' OR credited_minor = expected_minor),
    CHECK ((status = 'RESOLVED') = (resolved_at IS NOT NULL)),
    CHECK ((status = 'RESOLVED') = (resolution_outcome IS NOT NULL))
);
CREATE INDEX payment_refunds_open ON payments.payment_refunds(due_at)
    WHERE status NOT IN ('CREDITED','RESOLVED');
CREATE TRIGGER no_payment_refund_delete BEFORE DELETE OR TRUNCATE ON payments.payment_refunds
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- The deposits verified evidence links to a refund; one deposit serves at
-- most one refund, and never also settles an order.
CREATE TABLE payments.payment_refund_deposits (
    refund_id uuid NOT NULL REFERENCES payments.payment_refunds,
    deposit_id uuid NOT NULL UNIQUE REFERENCES payments.deposits,
    resolution_id uuid NOT NULL,
    linked_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (refund_id, deposit_id)
);
CREATE TRIGGER no_payment_refund_deposit_change BEFORE UPDATE OR DELETE OR TRUNCATE
    ON payments.payment_refund_deposits FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- A provider record found for an order DEYPAY had already finished
-- (cancelled or expired): recorded with its evidence, never acted on. An
-- order that finished is never funded or completed again; a late on-ramp
-- delivery to the customer's own address is credited by the deposit pipeline.
CREATE TABLE payments.payment_late_records (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id uuid NOT NULL REFERENCES payments.payment_orders,
    order_status text NOT NULL CHECK (order_status IN ('CANCELLED','EXPIRED')),
    provider_status text NOT NULL CHECK (provider_status ~ '^[A-Z_]{1,32}$'),
    provider_hash text CHECK (provider_hash IS NULL OR provider_hash ~ '^[!-~]{1,128}$'),
    evidence_sha256 bytea NOT NULL CHECK (length(evidence_sha256) = 32),
    status text NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','RESOLVED')),
    observed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    resolved_at timestamptz,
    CHECK ((status = 'RESOLVED') = (resolved_at IS NOT NULL)),
    UNIQUE (order_id, provider_status)
);
CREATE TRIGGER no_payment_late_record_delete BEFORE DELETE OR TRUNCATE ON payments.payment_late_records
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Dual-controlled operator resolutions of payment cases. Every one names
-- recorded evidence; a second operator approves within an hour, and only
-- while the case is still in the state it was proposed for.
--   NOT_CREATED              an unresolved initiation is established, by the
--                            provider's written confirmation, as never
--                            created: cancelled and released, then watched
--   RESUME_LOOKUP            an unresolved initiation returns to lookups
--   LINK_SETTLEMENT_DEPOSIT  the credited deposit that delivered a settling
--                            on-ramp or conversion (when its hash differs)
--   LINK_REFUND_DEPOSIT      a deposit the evidence shows is the refund
--   CLOSE_REFUND             a partial, mismatched or overdue refund closed
--   CLOSE_LATE_RECORD        a late provider record explained and closed
CREATE TABLE payments.payment_resolutions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id uuid NOT NULL REFERENCES payments.payment_orders,
    resolution text NOT NULL CHECK (resolution IN ('NOT_CREATED','RESUME_LOOKUP','LINK_SETTLEMENT_DEPOSIT',
        'LINK_REFUND_DEPOSIT','CLOSE_REFUND','CLOSE_LATE_RECORD')),
    refund_id uuid REFERENCES payments.payment_refunds,
    late_record_id uuid REFERENCES payments.payment_late_records,
    deposit_id uuid REFERENCES payments.deposits,
    outcome text CHECK (outcome IS NULL OR outcome IN ('SHORTFALL_ACCEPTED','DISCREPANCY_EXPLAINED')),
    evidence_reference text NOT NULL CHECK (length(evidence_reference) BETWEEN 1 AND 512
        AND evidence_reference !~ '[[:cntrl:]]'),
    evidence_sha256 bytea NOT NULL CHECK (length(evidence_sha256) = 32),
    reason text NOT NULL CHECK (btrim(reason) <> '' AND length(reason) <= 1000 AND reason !~ '[[:cntrl:]]'),
    subject_state text NOT NULL,
    requested_by uuid NOT NULL REFERENCES identity.users,
    requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires_at timestamptz NOT NULL,
    status text NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','EXECUTED','REJECTED','EXPIRED')),
    decided_by uuid REFERENCES identity.users,
    decided_at timestamptz,
    CHECK ((resolution IN ('LINK_SETTLEMENT_DEPOSIT','LINK_REFUND_DEPOSIT')) = (deposit_id IS NOT NULL)),
    CHECK ((resolution IN ('LINK_REFUND_DEPOSIT','CLOSE_REFUND')) = (refund_id IS NOT NULL)),
    CHECK ((resolution = 'CLOSE_LATE_RECORD') = (late_record_id IS NOT NULL)),
    CHECK ((resolution = 'CLOSE_REFUND') = (outcome IS NOT NULL)),
    CHECK ((status = 'OPEN') = (decided_at IS NULL)),
    CHECK (decided_by IS NULL OR decided_by <> requested_by)
);
CREATE UNIQUE INDEX one_open_payment_resolution ON payments.payment_resolutions(order_id) WHERE status = 'OPEN';
CREATE TRIGGER no_payment_resolution_delete BEFORE DELETE OR TRUNCATE ON payments.payment_resolutions
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Paged recovery of OnSwitch's payment history (GET /payment/history,
-- page and limit 100, order undocumented): every page is read to the end,
-- resuming at the checkpoint; each DEYPAY reference found is looked up by
-- reference, so a missed webhook never leaves an order behind.
CREATE TABLE payments.payment_history_cursors (
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    environment text NOT NULL CHECK (environment IN ('sandbox','production')),
    next_page integer NOT NULL DEFAULT 1 CHECK (next_page BETWEEN 1 AND 2000),
    pass_started_at timestamptz,
    last_complete_at timestamptz,
    failures integer NOT NULL DEFAULT 0 CHECK (failures >= 0),
    next_attempt_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    last_evidence_sha256 bytea CHECK (last_evidence_sha256 IS NULL OR length(last_evidence_sha256) = 32),
    PRIMARY KEY (provider_id, environment)
);

---------------------------------------------------------------------------
-- Shared helpers
---------------------------------------------------------------------------
-- Exact decimal text to whole minor units: FLOOR, CEIL or EXACT (NULL when
-- the text has more places than the precision allows). NULL for anything
-- that is not plain non-negative decimal text.
CREATE FUNCTION withdrawals.decimal_minor(p_text text, p_precision integer, p_mode text) RETURNS numeric
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_scaled numeric;
BEGIN
    IF p_text IS NULL OR p_text !~ '^[0-9]{1,30}(\.[0-9]{1,30})?$' OR p_precision IS NULL
       OR p_precision NOT BETWEEN 0 AND 18 THEN
        RETURN NULL;
    END IF;
    v_scaled := p_text::numeric * (10::numeric ^ p_precision);
    RETURN CASE p_mode WHEN 'FLOOR' THEN floor(v_scaled) WHEN 'CEIL' THEN ceil(v_scaled)
        WHEN 'EXACT' THEN CASE WHEN v_scaled = trunc(v_scaled) THEN trunc(v_scaled) END END;
END;
$$;

-- Minor units as exact decimal text without trailing zeros (provider requests).
CREATE FUNCTION withdrawals.minor_decimal(p_minor numeric, p_precision integer) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT trim_scale(p_minor / (10::numeric ^ p_precision))::text;
$$;

-- A customer-entered decimal amount as minor units at the given precision.
CREATE FUNCTION withdrawals.entered_amount(p_text text, p_precision integer) RETURNS numeric
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_minor numeric := withdrawals.decimal_minor(p_text, p_precision, 'EXACT');
BEGIN
    IF v_minor IS NULL OR v_minor <= 0 OR v_minor >= 1e30 THEN
        RAISE EXCEPTION 'enter a positive amount with no more decimal places than allowed' USING ERRCODE = 'PY002';
    END IF;
    RETURN v_minor;
END;
$$;

-- The developer fee percentage OnSwitch expects (50 bps is 0.5).
CREATE FUNCTION withdrawals.fee_percent(p_bps integer) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT trim_scale(p_bps::numeric / 100)::text;
$$;

CREATE FUNCTION withdrawals.masked_account(p_account text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT '******' || right(p_account, 4);
$$;

-- The customer's custodial route for one stablecoin on one network: the
-- verified asset network, the customer's provider wallet and its verified
-- provider asset code, and the customer's own active receiving address.
CREATE FUNCTION withdrawals.payment_route(p_customer uuid, p_asset text, p_network text)
RETURNS TABLE(asset_id uuid, symbol text, accounting_precision smallint, asset_network_id uuid, network_id uuid,
    network_code text, network_name text, chain_family text, token_contract text, token_decimals smallint,
    provider_id uuid, provider_wallet_id uuid, provider_asset_code text, wallet_id uuid, address text)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_environment constant text := integrations.declared_environment();
    v_asset record;
    v_net record;
    v_wallet record;
    v_code text;
    v_profile uuid;
    v_address text;
BEGIN
    SELECT a.id, a.symbol, a.accounting_precision INTO v_asset FROM wallets.assets a
    WHERE a.symbol = p_asset AND a.symbol IN ('USDC','USDT') AND a.asset_type = 'STABLECOIN' AND a.enabled
      AND a.suspended_at IS NULL;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unsupported asset' USING ERRCODE = 'PY003';
    END IF;
    SELECT an.id AS asset_network_id, n.id AS network_id, n.code, n.name, n.chain_family,
           an.token_contract::text AS token_contract, an.token_decimals INTO v_net
    FROM wallets.networks n JOIN wallets.asset_networks an ON an.network_id = n.id
    WHERE n.code = p_network AND n.enabled AND NOT n.memo_required AND an.asset_id = v_asset.id
      AND an.status = 'ENABLED' AND an.verification_status = 'VERIFIED'
      AND an.token_decimals >= v_asset.accounting_precision;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'this asset is not supported on that network' USING ERRCODE = 'PY003';
    END IF;
    SELECT pw.id, pw.provider_id INTO v_wallet FROM custody.provider_wallets pw
    WHERE pw.customer_id = p_customer AND pw.environment = v_environment AND pw.status = 'CREATED'
    ORDER BY pw.completed_at LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'a custodial wallet is created with the first deposit address' USING ERRCODE = 'WD021';
    END IF;
    SELECT m.provider_asset_code INTO v_code FROM integrations.provider_assets m
    WHERE m.provider_id = v_wallet.provider_id AND m.environment = v_environment
      AND m.asset_network_id = v_net.asset_network_id AND m.status = 'CATALOG_VERIFIED';
    IF v_code IS NULL THEN
        RAISE EXCEPTION 'the provider asset mapping is not verified' USING ERRCODE = 'PY005';
    END IF;
    SELECT w.id INTO v_profile FROM wallets.wallet_profiles w WHERE w.user_id = p_customer AND w.asset_id = v_asset.id;
    SELECT a.address INTO v_address FROM wallets.wallet_addresses a
    WHERE a.wallet_profile_id = v_profile AND a.asset_network_id = v_net.asset_network_id
      AND a.provider_id = v_wallet.provider_id AND a.status = 'ACTIVE'
    ORDER BY a.created_at LIMIT 1;
    IF v_profile IS NULL OR v_address IS NULL THEN
        RAISE EXCEPTION 'open a deposit address for this asset and network first' USING ERRCODE = 'WD021';
    END IF;
    RETURN QUERY SELECT v_asset.id, v_asset.symbol, v_asset.accounting_precision, v_net.asset_network_id,
        v_net.network_id, v_net.code, v_net.name, v_net.chain_family, v_net.token_contract, v_net.token_decimals,
        v_wallet.provider_id, v_wallet.id, v_code, v_profile, v_address;
END;
$$;

-- The activated per-operation ceiling of a product on a stablecoin route.
CREATE FUNCTION withdrawals.payment_ceiling(p_kind text, p_asset_network uuid) RETURNS numeric
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_ceiling numeric;
BEGIN
    SELECT x.max_operation_minor INTO v_ceiling FROM payments.payment_activations x
    WHERE x.operation_type = p_kind AND x.asset_network_id = p_asset_network AND x.deactivated_at IS NULL;
    IF v_ceiling IS NULL THEN
        RAISE EXCEPTION 'this service is not activated for this asset and network' USING ERRCODE = 'PY005';
    END IF;
    RETURN v_ceiling;
END;
$$;

-- The one current pricing policy of a product.
CREATE FUNCTION withdrawals.pricing_policy(p_kind text) RETURNS payments.pricing_policies
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_policy payments.pricing_policies%ROWTYPE;
    v_count integer;
BEGIN
    SELECT count(*)::integer INTO v_count FROM payments.pricing_policies p
    WHERE p.operation_type = p_kind AND p.retired_at IS NULL AND p.valid_from <= clock_timestamp()
      AND (p.valid_until IS NULL OR p.valid_until > clock_timestamp());
    IF v_count <> 1 THEN
        RAISE EXCEPTION 'pricing is not configured for this service' USING ERRCODE = 'PY006';
    END IF;
    SELECT * INTO v_policy FROM payments.pricing_policies p
    WHERE p.operation_type = p_kind AND p.retired_at IS NULL AND p.valid_from <= clock_timestamp()
      AND (p.valid_until IS NULL OR p.valid_until > clock_timestamp());
    RETURN v_policy;
END;
$$;

-- The usable revenue recipient of a stablecoin route: current, in the
-- current, verified revenue wallet of the declared environment and of the
-- given provider, and reported by the provider for that wallet. NULL when
-- there is none; p_required raises PY007 instead.
CREATE FUNCTION withdrawals.revenue_recipient(p_asset_network uuid, p_provider uuid, p_required boolean)
RETURNS TABLE(recipient_id uuid, address text, revenue_wallet_id uuid)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_found record;
BEGIN
    SELECT r.id, r.address, w.id AS wallet INTO v_found
    FROM payments.revenue_recipients r
    JOIN payments.revenue_wallets w ON w.id = r.revenue_wallet_id
    JOIN wallets.asset_networks an ON an.id = r.asset_network_id
    JOIN integrations.provider_networks pn ON pn.network_id = an.network_id AND pn.provider_id = w.provider_id
         AND pn.retired_at IS NULL
    WHERE r.asset_network_id = p_asset_network AND r.retired_at IS NULL AND w.retired_at IS NULL
      AND w.provider_id = p_provider AND w.environment = integrations.declared_environment()
      AND w.verification_status = 'VERIFIED' AND w.verified_at > clock_timestamp() - interval '2 days'
      AND w.reported_addresses ->> upper(pn.provider_network_code) = r.address;
    IF NOT FOUND THEN
        IF p_required THEN
            RAISE EXCEPTION 'the revenue recipient for this route is not configured and verified'
                USING ERRCODE = 'PY007';
        END IF;
        RETURN;
    END IF;
    RETURN QUERY SELECT v_found.id, v_found.address, v_found.wallet;
END;
$$;

-- The execution cost of funding a provider address from the customer's
-- custodial wallet: the PAYMENT_FUNDING network fee (FIXED or a buffered
-- provider estimate), charged at most and settled at the actual cost.
-- DEYPAY charges no service fee on a funding transfer (DEC-031).
CREATE FUNCTION withdrawals.funding_cost(p_asset uuid, p_network uuid, p_asset_network uuid, p_precision integer,
    OUT fee_schedule_id uuid, OUT fee_minor numeric, OUT estimate_id uuid)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_schedule payments.fee_schedules%ROWTYPE;
    v_fee record;
BEGIN
    v_schedule := withdrawals.operation_fee_schedule('PAYMENT_FUNDING', p_asset, p_network);
    IF v_schedule.service_flat_minor <> 0 OR v_schedule.service_rate_bps <> 0 OR v_schedule.service_min_minor <> 0 THEN
        RAISE EXCEPTION 'a funding transfer carries no service fee' USING ERRCODE = 'WD011';
    END IF;
    SELECT * INTO v_fee FROM withdrawals.network_fee(v_schedule, p_asset_network, p_precision);
    fee_schedule_id := v_schedule.id;
    fee_minor := v_fee.fee_minor;
    estimate_id := v_fee.estimate_id;
END;
$$;

-- The binding of a payment authorization to its exact terms (SEC-TXN-002).
CREATE FUNCTION withdrawals.payment_binding(p_kind text, p_customer uuid, p_quote uuid, p_source_network uuid,
    p_source numeric, p_cost numeric, p_destination_currency text, p_destination numeric, p_fee numeric,
    p_recipient uuid, p_beneficiary uuid, p_total numeric) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT encode(sha256(convert_to(jsonb_build_array(p_kind, 1, p_customer::text, p_quote::text,
        p_source_network::text, p_source::text, p_cost::text, p_destination_currency, p_destination::text,
        p_fee::text, p_recipient::text, p_beneficiary::text, p_total::text)::text, 'UTF8')), 'hex');
$$;

CREATE FUNCTION withdrawals.order_audit(p_actor_type text, p_actor uuid, p_action text, p_order uuid,
    p_reason text, p_metadata jsonb) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
    VALUES (p_actor_type, p_actor, p_action, 'PAYMENT_ORDER', p_order, p_reason, coalesce(p_metadata, '{}'));
$$;

CREATE FUNCTION withdrawals.order_publish(p_order uuid, p_event text) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO integrations.outbox_events(aggregate_type, aggregate_id, event_type, payload)
    SELECT 'payments.payment_order', o.id, p_event, jsonb_build_object('order_id', o.id,
        'transaction_id', o.transaction_id, 'customer_id', o.user_id, 'kind', o.operation_type, 'status', o.status)
    FROM payments.payment_orders o WHERE o.id = p_order;
$$;

-- Durable refund events (Batch 4 notifications read the outbox).
CREATE FUNCTION withdrawals.refund_publish(p_refund uuid, p_event text) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO integrations.outbox_events(aggregate_type, aggregate_id, event_type, payload)
    SELECT 'payments.payment_refund', r.id, p_event, jsonb_build_object('refund_id', r.id, 'order_id', r.order_id,
        'transaction_id', o.transaction_id, 'customer_id', r.user_id, 'kind', o.operation_type, 'status', r.status,
        'expected_minor', r.expected_minor::text, 'credited_minor', r.credited_minor::text)
    FROM payments.payment_refunds r JOIN payments.payment_orders o ON o.id = r.order_id WHERE r.id = p_refund;
$$;

-- Opens the refund case of a funded payment the provider failed: the
-- funded amount on the funding network, to the order's refund address.
CREATE FUNCTION withdrawals.open_refund(p_order uuid, p_provider_status text, p_sha256 bytea) RETURNS uuid
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_id uuid;
BEGIN
    INSERT INTO payments.payment_refunds(order_id, user_id, asset_network_id, refund_address, expected_minor,
        provider_status, failure_evidence_sha256, due_at)
    SELECT o.id, o.user_id, q.source_asset_network_id, coalesce(o.refund_address, w.recipient_address),
           o.deposit_amount_minor, left(p_provider_status, 32), p_sha256, clock_timestamp() + interval '72 hours'
    FROM payments.payment_orders o
    JOIN payments.payment_quotes q ON q.id = o.quote_id
    LEFT JOIN LATERAL (SELECT a.address AS recipient_address FROM wallets.wallet_addresses a
                       JOIN wallets.wallet_profiles p ON p.id = a.wallet_profile_id
                       WHERE p.user_id = o.user_id AND a.asset_network_id = q.source_asset_network_id
                         AND a.provider_id = o.provider_id AND a.status = 'ACTIVE'
                       ORDER BY a.created_at LIMIT 1) w ON true
    WHERE o.id = p_order AND o.funding_withdrawal_id IS NOT NULL
    ON CONFLICT (order_id) DO NOTHING
    RETURNING id INTO v_id;
    IF v_id IS NOT NULL THEN
        PERFORM withdrawals.refund_publish(v_id, 'PAYMENT_REFUND_EXPECTED');
    END IF;
    RETURN v_id;
END;
$$;

-- Recomputes a refund from its linked deposits, as the deposit pipeline
-- moves them. Only credited deposits count; a resolved case never changes.
CREATE FUNCTION withdrawals.refresh_refund(p_refund uuid) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_refund payments.payment_refunds%ROWTYPE;
    v_credited numeric;
    v_detected boolean;
    v_pending boolean;
    v_linked boolean;
    v_status text;
    v_reason text;
BEGIN
    SELECT * INTO v_refund FROM payments.payment_refunds r WHERE r.id = p_refund FOR UPDATE;
    IF NOT FOUND OR v_refund.status = 'RESOLVED' THEN
        RETURN v_refund.status;
    END IF;
    SELECT coalesce(sum(d.amount_minor) FILTER (WHERE d.status = 'CREDITED'), 0),
           coalesce(bool_or(d.status = 'DETECTED'), false),
           coalesce(bool_or(d.status IN ('DETECTED','CONFIRMING','SCREENING','UNDER_REVIEW')), false),
           count(*) > 0
    INTO v_credited, v_detected, v_pending, v_linked
    FROM payments.payment_refund_deposits l JOIN payments.deposits d ON d.id = l.deposit_id
    WHERE l.refund_id = p_refund;
    IF NOT v_linked THEN
        RETURN v_refund.status;
    ELSIF v_credited = v_refund.expected_minor THEN
        v_status := 'CREDITED';
    ELSIF v_credited > v_refund.expected_minor THEN
        v_status := 'MISMATCHED';
        v_reason := 'CREDITED_ABOVE_FUNDED';
    ELSIF v_pending THEN
        v_status := CASE WHEN v_detected THEN 'DETECTED' ELSE 'VERIFYING' END;
    ELSIF v_credited > 0 THEN
        v_status := 'PARTIAL';
        v_reason := 'CREDITED_BELOW_FUNDED';
    ELSE
        v_status := 'MISMATCHED';
        v_reason := 'LINKED_DEPOSIT_NOT_CREDITED';
    END IF;
    IF v_status IS DISTINCT FROM v_refund.status OR v_credited <> v_refund.credited_minor THEN
        UPDATE payments.payment_refunds r SET status = v_status, status_reason = v_reason,
            credited_minor = v_credited,
            credited_at = CASE WHEN v_status = 'CREDITED' THEN coalesce(r.credited_at, clock_timestamp()) END,
            updated_at = clock_timestamp()
        WHERE r.id = p_refund;
        IF v_status IS DISTINCT FROM v_refund.status THEN
            PERFORM withdrawals.refund_publish(p_refund, 'PAYMENT_REFUND_' || v_status);
            PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_REFUND_' || v_status, v_refund.order_id,
                v_reason, jsonb_build_object('refund_id', p_refund, 'credited_minor', v_credited::text));
        END IF;
    END IF;
    RETURN v_status;
END;
$$;

-- Completes a settling on-ramp or conversion with the credited deposit
-- that delivered it. Nothing is credited here: the deposit pipeline already
-- credited the customer; this records that the delivery is in the ledger.
CREATE FUNCTION withdrawals.settle_order(p_order uuid, p_deposit uuid, p_reason text) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
BEGIN
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE;
    IF NOT FOUND OR v_order.status <> 'SETTLING' THEN
        RETURN v_order.status;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM payments.deposits d WHERE d.id = p_deposit AND d.status = 'CREDITED')
       OR EXISTS (SELECT 1 FROM payments.payment_refund_deposits l WHERE l.deposit_id = p_deposit) THEN
        RAISE EXCEPTION 'only an uncommitted credited deposit settles an order' USING ERRCODE = 'PY001';
    END IF;
    UPDATE payments.payment_orders o SET status = 'COMPLETED', status_reason = p_reason,
        settlement_deposit_id = p_deposit, settled_at = clock_timestamp(), completed_at = clock_timestamp(),
        next_check_at = clock_timestamp()
    WHERE o.id = p_order;
    PERFORM withdrawals.order_publish(p_order, 'PAYMENT_COMPLETED');
    PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_SETTLED', p_order, p_reason,
        jsonb_build_object('deposit_id', p_deposit));
    RETURN 'COMPLETED';
END;
$$;

-- The credited deposit of a settling order: the delivery the provider
-- reported (its transaction hash), to this customer, on the destination
-- network, at the reported amount, credited by the deposit pipeline.
CREATE FUNCTION withdrawals.delivery_deposit(p_order uuid) RETURNS uuid
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT d.id FROM payments.payment_orders o
    JOIN payments.payment_quotes q ON q.id = o.quote_id
    JOIN payments.deposits d ON d.user_id = o.user_id AND d.blockchain_tx_hash = o.provider_hash
         AND d.asset_network_id = q.destination_asset_network_id AND d.status = 'CREDITED'
         AND (o.delivered_amount_minor IS NULL OR d.amount_minor = o.delivered_amount_minor)
    WHERE o.id = p_order AND o.status = 'SETTLING' AND o.provider_hash IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM payments.payment_orders x WHERE x.settlement_deposit_id = d.id)
      AND NOT EXISTS (SELECT 1 FROM payments.payment_refund_deposits l WHERE l.deposit_id = d.id)
    ORDER BY d.credited_at, d.id LIMIT 1;
$$;

-- The deposit pipeline's credits drive settlement and linked refunds.
CREATE FUNCTION withdrawals.follow_deposit() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_order uuid;
    v_deposit uuid;
    v_refund uuid;
BEGIN
    IF NEW.status = 'CREDITED' THEN
        FOR v_order IN
            SELECT o.id FROM payments.payment_orders o JOIN payments.payment_quotes q ON q.id = o.quote_id
            WHERE o.status = 'SETTLING' AND o.user_id = NEW.user_id AND o.provider_hash = NEW.blockchain_tx_hash
              AND q.destination_asset_network_id = NEW.asset_network_id
            ORDER BY o.provider_completed_at, o.id
        LOOP
            v_deposit := withdrawals.delivery_deposit(v_order);
            IF v_deposit IS NOT NULL THEN
                PERFORM withdrawals.settle_order(v_order, v_deposit, 'DELIVERY_CREDITED');
            END IF;
        END LOOP;
    END IF;
    FOR v_refund IN SELECT l.refund_id FROM payments.payment_refund_deposits l WHERE l.deposit_id = NEW.id LOOP
        PERFORM withdrawals.refresh_refund(v_refund);
    END LOOP;
    RETURN NULL;
END;
$$;
CREATE TRIGGER follow_deposit AFTER UPDATE OF status ON payments.deposits
    FOR EACH ROW WHEN (NEW.status IS DISTINCT FROM OLD.status) EXECUTE FUNCTION withdrawals.follow_deposit();

-- The OnSwitch provider of the declared environment (the only payment
-- provider today; requests and cursors carry the provider explicitly).
CREATE FUNCTION withdrawals.payment_provider() RETURNS uuid
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT p.id FROM integrations.providers p WHERE p.provider_code = 'ONSWITCH';
$$;

---------------------------------------------------------------------------
-- Bank directory and account verification (Core asks; the executor answers)
---------------------------------------------------------------------------
-- Whether payments can be routed to this institution code: it is in the
-- provider's latest Nigerian directory and names exactly one institution.
CREATE FUNCTION withdrawals.routable_institution(p_provider uuid, p_environment text, p_code text)
RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT EXISTS (
        SELECT 1 FROM payments.institutions i
        WHERE i.provider_id = p_provider AND i.environment = p_environment AND i.country = 'NG'
          AND i.code = p_code AND NOT i.ambiguous
          AND i.refreshed_at = (SELECT max(l.refreshed_at) FROM payments.institutions l
                                WHERE l.provider_id = p_provider AND l.environment = p_environment
                                  AND l.country = 'NG'));
$$;

-- Nigerian banks from the latest directory refresh. A directory older than
-- a day (or missing) queues one refresh; Core waits briefly for it.
CREATE FUNCTION withdrawals.list_institutions(p_customer uuid)
RETURNS TABLE(code text, name text, refreshed_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_provider uuid := withdrawals.payment_provider();
    v_environment text := integrations.declared_environment();
    v_latest timestamptz;
BEGIN
    IF p_customer IS NULL THEN
        RAISE EXCEPTION 'a customer is required' USING ERRCODE = 'PY001';
    END IF;
    IF v_provider IS NULL OR v_environment IS NULL THEN
        RAISE EXCEPTION 'the bank directory is unavailable' USING ERRCODE = 'PY005';
    END IF;
    SELECT max(i.refreshed_at) INTO v_latest FROM payments.institutions i
    WHERE i.provider_id = v_provider AND i.environment = v_environment AND i.country = 'NG';
    IF (v_latest IS NULL OR v_latest < clock_timestamp() - interval '1 day')
       AND NOT EXISTS (SELECT 1 FROM payments.provider_requests r WHERE r.request_kind = 'INSTITUTIONS'
                       AND r.status IN ('PENDING','CLAIMED') AND r.expires_at > clock_timestamp()) THEN
        INSERT INTO payments.provider_requests(user_id, provider_id, environment, request_kind, terms, payload,
            expires_at)
        VALUES (NULL, v_provider, v_environment, 'INSTITUTIONS', jsonb_build_object('country', 'NG'),
            jsonb_build_object('endpoint', 'institution', 'country', 'NG', 'currency', 'NGN', 'channel', 'BANK'),
            clock_timestamp() + interval '2 minutes');
    END IF;
    RETURN QUERY SELECT i.code, i.name, i.refreshed_at FROM payments.institutions i
    WHERE i.provider_id = v_provider AND i.environment = v_environment AND i.country = 'NG'
      AND i.refreshed_at = v_latest AND NOT i.ambiguous
    ORDER BY i.name, i.code;
END;
$$;

-- Queues one account-name verification under the customer's lookup limits
-- (payments.account_lookup_policy). Returns the lookup.
CREATE FUNCTION withdrawals.request_account_lookup(p_customer uuid, p_session_digest text, p_bank_code text,
    p_account_number text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_policy payments.account_lookup_policy%ROWTYPE;
    v_provider uuid := withdrawals.payment_provider();
    v_environment text := integrations.declared_environment();
    v_window integer;
    v_day integer;
    v_lookup uuid;
BEGIN
    IF p_bank_code IS NULL OR p_bank_code !~ '^[A-Za-z0-9_-]{1,32}$'
       OR p_account_number IS NULL OR p_account_number !~ '^[0-9]{10}$' THEN
        RAISE EXCEPTION 'a bank and a 10-digit account number are required' USING ERRCODE = 'PY001';
    END IF;
    IF NOT withdrawals.routable_institution(v_provider, v_environment, p_bank_code) THEN
        RAISE EXCEPTION 'unknown bank' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_policy FROM payments.account_lookup_policy;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'account verification is not available' USING ERRCODE = 'PY005';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('deypay.payments.account_lookup|' || p_customer::text, 0));
    SELECT count(*) FILTER (WHERE l.created_at > clock_timestamp() - make_interval(secs => v_policy.window_seconds)),
           count(*) FILTER (WHERE l.created_at > clock_timestamp() - interval '1 day')
    INTO v_window, v_day
    FROM payments.account_lookups l
    WHERE l.user_id = p_customer AND l.created_at > clock_timestamp() - interval '1 day';
    IF v_window >= v_policy.lookups_per_window OR v_day >= v_policy.lookups_per_day THEN
        RAISE EXCEPTION 'too many account verifications; try again later' USING ERRCODE = 'PY011';
    END IF;
    INSERT INTO payments.account_lookups(user_id, bank_code, account_number)
    VALUES (p_customer, p_bank_code, p_account_number) RETURNING id INTO v_lookup;
    INSERT INTO payments.provider_requests(user_id, provider_id, environment, request_kind, terms, payload, expires_at)
    VALUES (p_customer, v_provider, v_environment, 'ACCOUNT_LOOKUP',
        jsonb_build_object('lookup_id', v_lookup, 'session_id', v_session),
        jsonb_build_object('endpoint', 'institution/lookup', 'country', 'NG', 'bank_code', p_bank_code,
            'account_number', p_account_number),
        clock_timestamp() + interval '1 minute');
    RETURN v_lookup;
END;
$$;

-- PENDING while the provider has not answered; VERIFIED with the account
-- name. Every other outcome is the same refusal (PY012), so a lookup tells
-- nothing beyond whether this exact account can be verified now.
CREATE FUNCTION withdrawals.account_lookup_result(p_customer uuid, p_lookup uuid)
RETURNS TABLE(state text, bank_code text, bank_name text, account_number_masked text, account_name text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_lookup payments.account_lookups%ROWTYPE;
    v_request text;
BEGIN
    SELECT * INTO v_lookup FROM payments.account_lookups l WHERE l.id = p_lookup AND l.user_id = p_customer;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown lookup' USING ERRCODE = 'PY013';
    END IF;
    SELECT r.status INTO v_request FROM payments.provider_requests r
    WHERE r.request_kind = 'ACCOUNT_LOOKUP' AND r.terms ->> 'lookup_id' = p_lookup::text;
    IF v_lookup.status = 'PENDING' AND v_request IN ('PENDING','CLAIMED') THEN
        RETURN QUERY SELECT 'PENDING'::text, v_lookup.bank_code, NULL::text, NULL::text, NULL::text;
        RETURN;
    END IF;
    IF v_lookup.status = 'PENDING' AND v_request = 'FAILED' THEN
        RAISE EXCEPTION 'account verification is temporarily unavailable' USING ERRCODE = 'PY010';
    END IF;
    IF v_lookup.status <> 'VERIFIED' THEN
        RAISE EXCEPTION 'this account could not be verified' USING ERRCODE = 'PY012';
    END IF;
    RETURN QUERY SELECT 'VERIFIED'::text, v_lookup.bank_code,
        (SELECT i.name FROM payments.institutions i WHERE i.code = v_lookup.bank_code AND i.country = 'NG'
         ORDER BY i.refreshed_at DESC LIMIT 1),
        withdrawals.masked_account(v_lookup.account_number), v_lookup.account_name;
END;
$$;

-- SELF when every word of the customer's first and last names appears in
-- the verified account name (order and case ignored).
CREATE FUNCTION withdrawals.beneficiary_relationship(p_customer uuid, p_account_name text) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE WHEN p.user_id IS NOT NULL
        AND NOT EXISTS (
            SELECT 1 FROM regexp_split_to_table(lower(p.first_name || ' ' || p.last_name), '[^[:alnum:]]+') w(word)
            WHERE w.word <> ''
              AND NOT w.word = ANY (regexp_split_to_array(lower(p_account_name), '[^[:alnum:]]+')))
        THEN 'SELF' ELSE 'THIRD_PARTY' END
    FROM (SELECT 1) one LEFT JOIN customers.profiles p ON p.user_id = p_customer;
$$;

CREATE FUNCTION withdrawals.beneficiary_view(p_customer uuid)
RETURNS TABLE(beneficiary_id uuid, relationship text, bank_code text, bank_name text, account_number_masked text,
    account_name text, holder_type text, display_label text, verified_at text, verification_current boolean,
    created_at text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT b.id, b.relationship, b.bank_code, b.bank_name, withdrawals.masked_account(b.account_number),
           b.account_name, b.holder_type, b.display_label, withdrawals.utc(b.verified_at),
           b.verified_at > clock_timestamp() - interval '30 days', withdrawals.utc(b.created_at)
    FROM payments.bank_beneficiaries b
    WHERE b.user_id = p_customer AND b.removed_at IS NULL;
$$;

-- Saves a verified account (from a lookup at most 30 minutes old) as the
-- customer's beneficiary, or renews the verification of the same account.
CREATE FUNCTION withdrawals.create_beneficiary(p_customer uuid, p_session_digest text, p_lookup uuid,
    p_display_label text, p_holder_type text)
RETURNS TABLE(beneficiary_id uuid, relationship text, bank_code text, bank_name text, account_number_masked text,
    account_name text, holder_type text, display_label text, verified_at text, verification_current boolean,
    created_at text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_lookup payments.account_lookups%ROWTYPE;
    v_bank text;
    v_holder text := coalesce(p_holder_type, 'INDIVIDUAL');
    v_label text := nullif(btrim(p_display_label), '');
    v_id uuid;
BEGIN
    IF v_holder NOT IN ('INDIVIDUAL','BUSINESS')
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
            account_name, holder_type, display_label, lookup_id, verified_at)
        VALUES (p_customer, withdrawals.beneficiary_relationship(p_customer, v_lookup.account_name),
            v_lookup.bank_code, coalesce(v_bank, v_lookup.bank_code), v_lookup.account_number, v_lookup.account_name,
            v_holder, v_label, v_lookup.id, v_lookup.resolved_at)
        RETURNING id INTO v_id;
    ELSE
        UPDATE payments.bank_beneficiaries b SET account_name = v_lookup.account_name,
            relationship = withdrawals.beneficiary_relationship(p_customer, v_lookup.account_name),
            bank_name = coalesce(v_bank, b.bank_name), holder_type = v_holder,
            display_label = coalesce(v_label, b.display_label), lookup_id = v_lookup.id,
            verified_at = v_lookup.resolved_at, updated_at = clock_timestamp()
        WHERE b.id = v_id;
    END IF;
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('CUSTOMER', p_customer, 'BENEFICIARY_SAVED', 'BANK_BENEFICIARY', v_id,
        jsonb_build_object('session_id', v_session, 'lookup_id', v_lookup.id));
    RETURN QUERY SELECT v.* FROM withdrawals.beneficiary_view(p_customer) v WHERE v.beneficiary_id = v_id;
END;
$$;

CREATE FUNCTION withdrawals.customer_beneficiaries(p_customer uuid)
RETURNS TABLE(beneficiary_id uuid, relationship text, bank_code text, bank_name text, account_number_masked text,
    account_name text, holder_type text, display_label text, verified_at text, verification_current boolean,
    created_at text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT v.* FROM withdrawals.beneficiary_view(p_customer) v WHERE p_customer IS NOT NULL
    ORDER BY v.created_at DESC, v.beneficiary_id DESC LIMIT 200;
$$;

-- Renames (p_remove false) or removes (true) one of the customer's beneficiaries.
CREATE FUNCTION withdrawals.update_beneficiary(p_customer uuid, p_session_digest text, p_beneficiary uuid,
    p_display_label text, p_remove boolean)
RETURNS TABLE(beneficiary_id uuid, relationship text, bank_code text, bank_name text, account_number_masked text,
    account_name text, holder_type text, display_label text, verified_at text, verification_current boolean,
    created_at text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_label text := nullif(btrim(p_display_label), '');
BEGIN
    IF p_remove IS NULL OR (v_label IS NOT NULL AND (length(v_label) > 64 OR v_label ~ '[[:cntrl:]]')) THEN
        RAISE EXCEPTION 'invalid beneficiary details' USING ERRCODE = 'PY001';
    END IF;
    RETURN QUERY SELECT v.* FROM withdrawals.beneficiary_view(p_customer) v WHERE v.beneficiary_id = p_beneficiary;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown beneficiary' USING ERRCODE = 'PY004';
    END IF;
    UPDATE payments.bank_beneficiaries b SET
        display_label = CASE WHEN p_remove THEN b.display_label ELSE v_label END,
        removed_at = CASE WHEN p_remove THEN clock_timestamp() END, updated_at = clock_timestamp()
    WHERE b.id = p_beneficiary AND b.user_id = p_customer AND b.removed_at IS NULL;
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('CUSTOMER', p_customer, CASE WHEN p_remove THEN 'BENEFICIARY_REMOVED' ELSE 'BENEFICIARY_RENAMED' END,
        'BANK_BENEFICIARY', p_beneficiary, jsonb_build_object('session_id', v_session));
    IF NOT p_remove THEN
        RETURN QUERY SELECT v.* FROM withdrawals.beneficiary_view(p_customer) v WHERE v.beneficiary_id = p_beneficiary;
    END IF;
END;
$$;

---------------------------------------------------------------------------
-- Quotes
---------------------------------------------------------------------------
-- Validates a quote request and queues it for the provider. p_amount is the
-- customer's decimal amount on p_side: SOURCE (what is paid) or
-- DESTINATION (what is received, sent as exact_output). Returns the request.
--   ONRAMP      NGN ─▶ p_asset on p_network (credited to the customer)
--   CONVERSION  p_asset ─▶ p_to_asset, both on p_network
--   OFFRAMP     p_asset on p_network ─▶ NGN to the customer's own bank
--   PAY_ANYONE  p_asset on p_network ─▶ NGN to any verified bank account
CREATE FUNCTION withdrawals.request_payment_quote(p_customer uuid, p_session_digest text, p_kind text,
    p_asset text, p_network text, p_to_asset text, p_amount text, p_side text, p_beneficiary uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_route record;
    v_to record;
    v_state record;
    v_policy payments.pricing_policies%ROWTYPE;
    v_recipient record;
    -- Copied out of the records above where they are assigned: a record
    -- that a kind never assigns can't be read, even in an unused branch.
    v_to_network uuid;
    v_to_code text;
    v_recipient_id uuid;
    v_recipient_address text;
    v_beneficiary payments.bank_beneficiaries%ROWTYPE;
    v_exact boolean;
    v_amount numeric;
    v_amount_precision integer;
    v_terms jsonb;
    v_payload jsonb;
    v_request uuid;
BEGIN
    IF p_kind IS NULL OR p_kind NOT IN ('ONRAMP','OFFRAMP','PAY_ANYONE','CONVERSION')
       OR p_side IS NULL OR p_side NOT IN ('SOURCE','DESTINATION') THEN
        RAISE EXCEPTION 'invalid quote request' USING ERRCODE = 'PY001';
    END IF;
    v_exact := p_side = 'DESTINATION';
    SELECT NULL::uuid AS asset_network_id INTO v_to;
    SELECT NULL::uuid AS recipient_id, NULL::text AS address INTO v_recipient;
    SELECT * INTO v_route FROM withdrawals.payment_route(p_customer, p_asset, p_network);
    SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(p_customer, v_route.asset_id);
    PERFORM withdrawals.require_eligible(v_state);
    PERFORM withdrawals.payment_ceiling(p_kind, v_route.asset_network_id);
    v_policy := withdrawals.pricing_policy(p_kind);
    IF EXISTS (SELECT 1 FROM payments.provider_requests r WHERE r.user_id = p_customer
               AND r.request_kind = 'QUOTE' AND r.created_at > clock_timestamp() - interval '1 minute'
               HAVING count(*) >= 20) THEN
        RAISE EXCEPTION 'too many quotes; try again shortly' USING ERRCODE = 'PY011';
    END IF;
    IF p_kind = 'CONVERSION' THEN
        IF p_to_asset IS NULL OR p_to_asset = p_asset THEN
            RAISE EXCEPTION 'choose two different stablecoins' USING ERRCODE = 'PY003';
        END IF;
        SELECT * INTO v_to FROM withdrawals.payment_route(p_customer, p_to_asset, p_network);
        v_to_network := v_to.asset_network_id;
        v_to_code := v_to.provider_asset_code;
        SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(p_customer, v_to.asset_id);
        PERFORM withdrawals.require_eligible(v_state);
        IF wallets.lock_receive_blocker(v_to.wallet_id, v_to.asset_network_id) IS NOT NULL THEN
            RAISE EXCEPTION 'this wallet cannot receive the converted asset now' USING ERRCODE = 'PY005';
        END IF;
        v_amount_precision := CASE WHEN v_exact THEN v_to.accounting_precision ELSE v_route.accounting_precision END;
    ELSIF p_kind = 'ONRAMP' THEN
        IF wallets.lock_receive_blocker(v_route.wallet_id, v_route.asset_network_id) IS NOT NULL THEN
            RAISE EXCEPTION 'this wallet cannot receive this asset now' USING ERRCODE = 'PY005';
        END IF;
        v_amount_precision := CASE WHEN v_exact THEN v_route.accounting_precision ELSE 2 END;
    ELSE
        SELECT * INTO v_beneficiary FROM payments.bank_beneficiaries b
        WHERE b.id = p_beneficiary AND b.user_id = p_customer AND b.removed_at IS NULL;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'unknown beneficiary' USING ERRCODE = 'PY004';
        END IF;
        IF v_beneficiary.verified_at < clock_timestamp() - interval '30 days' THEN
            RAISE EXCEPTION 'verify this bank account again' USING ERRCODE = 'PY004';
        END IF;
        IF NOT withdrawals.routable_institution(withdrawals.payment_provider(), integrations.declared_environment(),
                                                v_beneficiary.bank_code) THEN
            RAISE EXCEPTION 'this bank is not available right now' USING ERRCODE = 'PY005';
        END IF;
        IF p_kind = 'OFFRAMP' AND v_beneficiary.relationship <> 'SELF' THEN
            RAISE EXCEPTION 'cash out goes to a bank account in your own name; use Pay Anyone for others'
                USING ERRCODE = 'PY004';
        END IF;
        v_amount_precision := CASE WHEN v_exact THEN 2 ELSE v_route.accounting_precision END;
    END IF;
    v_amount := withdrawals.entered_amount(p_amount, v_amount_precision);
    IF v_policy.developer_fee_bps > 0 THEN
        -- On-ramp fees arrive in the destination asset, off-ramp fees in the
        -- source asset: both are this route.
        SELECT * INTO v_recipient FROM withdrawals.revenue_recipient(v_route.asset_network_id, v_route.provider_id,
            true);
        v_recipient_id := v_recipient.recipient_id;
        v_recipient_address := v_recipient.address;
    END IF;
    v_terms := jsonb_build_object('kind', p_kind, 'session_id', v_session, 'side', p_side,
        'amount_minor', v_amount::text, 'amount_precision', v_amount_precision,
        'asset_network_id', v_route.asset_network_id, 'to_asset_network_id', v_to_network,
        'pricing_policy_id', v_policy.id, 'developer_fee_bps', v_policy.developer_fee_bps,
        'revenue_recipient_id', v_recipient_id, 'beneficiary_id', v_beneficiary.id);
    -- v_to is assigned only for a conversion, so it is read only there.
    IF p_kind = 'CONVERSION' THEN
        v_payload := jsonb_build_object('endpoint', 'swap/quote',
            'amount', withdrawals.minor_decimal(v_amount, v_amount_precision), 'from_asset', v_route.provider_asset_code,
            'to_asset', v_to_code, 'exact_output', v_exact);
    ELSE
        v_payload := jsonb_build_object('endpoint', CASE p_kind WHEN 'ONRAMP' THEN 'onramp/quote' ELSE 'offramp/quote' END,
            'amount', withdrawals.minor_decimal(v_amount, v_amount_precision), 'asset', v_route.provider_asset_code,
            'country', 'NG', 'currency', 'NGN', 'channel', 'BANK', 'exact_output', v_exact)
            || CASE WHEN v_policy.developer_fee_bps > 0 THEN jsonb_build_object(
                   'developer_fee', withdrawals.fee_percent(v_policy.developer_fee_bps),
                   'developer_recipient', v_recipient_address) ELSE '{}'::jsonb END;
    END IF;
    INSERT INTO payments.provider_requests(user_id, provider_id, environment, request_kind, terms, payload, expires_at)
    VALUES (p_customer, v_route.provider_id, integrations.declared_environment(), 'QUOTE', v_terms, v_payload,
        clock_timestamp() + interval '1 minute')
    RETURNING id INTO v_request;
    RETURN v_request;
END;
$$;

CREATE FUNCTION withdrawals.quote_view(p_quote uuid)
RETURNS TABLE(state text, quote_id uuid, challenge_id uuid, expires_at text, operation_type text,
    source_currency text, source_network text, source_precision smallint, source_amount_minor text,
    destination_currency text, destination_network text, destination_precision smallint,
    destination_amount_minor text, exact_output boolean, rate text, developer_fee_bps integer,
    developer_fee_minor text, developer_fee_currency text, provider_fee_minor text, execution_cost_minor text,
    total_debit_minor text, beneficiary_id uuid, bank_name text, account_number_masked text, account_name text,
    verification_method text, bank_code text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT 'READY'::text, q.id, q.challenge_id, withdrawals.utc(q.expires_at), q.operation_type,
           q.source_currency, sn.code, q.source_precision, q.source_amount_minor::text,
           q.destination_currency, dn.code, q.destination_precision, q.destination_amount_minor::text,
           q.exact_output, q.rate, q.developer_fee_bps,
           CASE WHEN q.developer_fee_bps > 0 THEN q.developer_fee_minor::text END,
           CASE WHEN q.developer_fee_asset_network_id IS NOT NULL
                THEN (SELECT a.symbol FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
                      WHERE an.id = q.developer_fee_asset_network_id) END,
           q.provider_fee_minor::text, q.execution_cost_minor::text, q.total_debit_minor::text, q.beneficiary_id,
           b.bank_name, CASE WHEN b.id IS NOT NULL THEN withdrawals.masked_account(b.account_number) END,
           b.account_name,
           CASE WHEN q.challenge_id IS NOT NULL THEN 'CONFIRMATION' ELSE 'NONE' END, b.bank_code
    FROM payments.payment_quotes q
    LEFT JOIN wallets.asset_networks san ON san.id = q.source_asset_network_id
    LEFT JOIN wallets.networks sn ON sn.id = san.network_id
    LEFT JOIN wallets.asset_networks dan ON dan.id = q.destination_asset_network_id
    LEFT JOIN wallets.networks dn ON dn.id = dan.network_id
    LEFT JOIN payments.bank_beneficiaries b ON b.id = q.beneficiary_id
    WHERE q.id = p_quote;
$$;

-- PENDING while the provider has not answered. Once it has, builds the
-- immutable quote exactly once from the provider's own figures, checked
-- against the request, and binds a confirmation challenge to its terms.
CREATE FUNCTION withdrawals.payment_quote_result(p_customer uuid, p_session_digest text, p_request uuid)
RETURNS TABLE(state text, quote_id uuid, challenge_id uuid, expires_at text, operation_type text,
    source_currency text, source_network text, source_precision smallint, source_amount_minor text,
    destination_currency text, destination_network text, destination_precision smallint,
    destination_amount_minor text, exact_output boolean, rate text, developer_fee_bps integer,
    developer_fee_minor text, developer_fee_currency text, provider_fee_minor text, execution_cost_minor text,
    total_debit_minor text, beneficiary_id uuid, bank_name text, account_number_masked text, account_name text,
    verification_method text, bank_code text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_request payments.provider_requests%ROWTYPE;
    v_existing uuid;
    v_t jsonb;
    v_a jsonb;
    v_kind text;
    v_route record;
    v_to record;
    v_policy payments.pricing_policies%ROWTYPE;
    v_requested numeric;
    v_exact boolean;
    v_src_precision integer;
    v_dst_precision integer;
    v_src numeric;
    v_dst numeric;
    v_fee numeric := 0;
    v_fee_text text;
    v_fee_symbol text;
    v_fee_recipient text;
    v_fee_ceiling numeric;
    v_provider_fee numeric := 0;
    v_cost record;
    v_total numeric;
    v_ceiling numeric;
    v_state record;
    v_expiry timestamptz := clock_timestamp() + interval '5 minutes';
    v_provider_expiry timestamptz;
    v_quote payments.payment_quotes%ROWTYPE;
    v_challenge uuid;
BEGIN
    SELECT * INTO v_request FROM payments.provider_requests r
    WHERE r.id = p_request AND r.user_id = p_customer AND r.request_kind = 'QUOTE' FOR UPDATE;
    IF NOT FOUND OR (v_request.terms ->> 'session_id')::uuid IS DISTINCT FROM v_session THEN
        RAISE EXCEPTION 'unknown quote request' USING ERRCODE = 'PY013';
    END IF;
    SELECT q.id INTO v_existing FROM payments.payment_quotes q WHERE q.provider_request_id = p_request;
    IF v_existing IS NOT NULL THEN
        RETURN QUERY SELECT v.* FROM withdrawals.quote_view(v_existing) v;
        RETURN;
    END IF;
    IF v_request.status IN ('PENDING','CLAIMED') AND v_request.expires_at > clock_timestamp() THEN
        RETURN QUERY SELECT 'PENDING'::text, NULL::uuid, NULL::uuid, NULL::text, v_request.terms ->> 'kind',
            NULL::text, NULL::text, NULL::smallint, NULL::text, NULL::text, NULL::text, NULL::smallint, NULL::text,
            NULL::boolean, NULL::text, NULL::integer, NULL::text, NULL::text, NULL::text, NULL::text, NULL::text,
            NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::text, NULL::text;
        RETURN;
    END IF;
    IF v_request.status = 'REJECTED' THEN
        RAISE EXCEPTION 'the provider cannot quote this payment' USING ERRCODE = 'PY009';
    END IF;
    IF v_request.status <> 'ANSWERED' THEN
        RAISE EXCEPTION 'quotes are temporarily unavailable' USING ERRCODE = 'PY010';
    END IF;
    IF v_request.answered_at < clock_timestamp() - interval '2 minutes' THEN
        RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'PY008';
    END IF;

    v_t := v_request.terms;
    v_a := v_request.answer;
    v_kind := v_t ->> 'kind';
    v_exact := v_t ->> 'side' = 'DESTINATION';
    v_requested := (v_t ->> 'amount_minor')::numeric;
    SELECT NULL::uuid AS fee_schedule_id, 0::numeric AS fee_minor, NULL::uuid AS estimate_id INTO v_cost;
    SELECT NULL::uuid AS asset_network_id, NULL::text AS symbol, NULL::smallint AS accounting_precision INTO v_to;
    SELECT an.id AS asset_network_id, a.id AS asset_id, a.symbol, a.accounting_precision, n.id AS network_id,
           n.code AS network_code INTO v_route
    FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id JOIN wallets.networks n ON n.id = an.network_id
    WHERE an.id = (v_t ->> 'asset_network_id')::uuid;
    IF v_kind = 'CONVERSION' THEN
        SELECT an.id AS asset_network_id, a.id AS asset_id, a.symbol, a.accounting_precision INTO v_to
        FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
        WHERE an.id = (v_t ->> 'to_asset_network_id')::uuid;
    END IF;
    SELECT * INTO v_policy FROM payments.pricing_policies p WHERE p.id = (v_t ->> 'pricing_policy_id')::uuid;
    IF v_policy.retired_at IS NOT NULL THEN
        RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'PY008';
    END IF;

    -- The provider's figures, at the precision of each side.
    v_src_precision := CASE WHEN v_kind = 'ONRAMP' THEN 2 ELSE v_route.accounting_precision END;
    v_dst_precision := CASE v_kind WHEN 'ONRAMP' THEN v_route.accounting_precision
                                   WHEN 'CONVERSION' THEN v_to.accounting_precision ELSE 2 END;
    v_src := withdrawals.decimal_minor(v_a #>> '{source,amount}', v_src_precision, 'CEIL');
    v_dst := withdrawals.decimal_minor(v_a #>> '{destination,amount}', v_dst_precision, 'FLOOR');
    IF v_src IS NULL OR v_dst IS NULL OR v_src <= 0 OR v_dst <= 0
       OR (v_a ->> 'rate') IS NULL OR (v_a ->> 'rate') !~ '^[0-9]{1,24}(\.[0-9]{1,18})?$'
       OR (NOT v_exact AND withdrawals.decimal_minor(v_a #>> '{source,amount}', v_src_precision, 'EXACT')
                           IS DISTINCT FROM v_requested)
       OR (v_exact AND withdrawals.decimal_minor(v_a #>> '{destination,amount}', v_dst_precision, 'EXACT')
                       IS DISTINCT FROM v_requested) THEN
        RAISE EXCEPTION 'the provider quote does not match the request' USING ERRCODE = 'PY010';
    END IF;
    IF v_policy.developer_fee_bps > 0 THEN
        v_fee_text := v_a #>> '{developer_fee,amount}';
        v_fee_symbol := upper(v_a #>> '{developer_fee,currency}');
        v_fee_recipient := v_a #>> '{developer_fee,recipient}';
        v_fee := withdrawals.decimal_minor(v_fee_text, v_route.accounting_precision, 'FLOOR');
        -- A quote may state the fee in NGN (documented example); it is paid
        -- in the stablecoin, so it is compared at the quoted rate. The
        -- initiation record states the fee in the stablecoin and is the
        -- binding check before anything moves.
        IF v_fee_symbol = 'NGN' AND withdrawals.decimal_minor(v_fee_text, 2, 'EXACT') IS NOT NULL
           AND (v_a ->> 'rate')::numeric > 0 THEN
            v_fee := floor(withdrawals.decimal_minor(v_fee_text, 2, 'EXACT') / 100.0 / (v_a ->> 'rate')::numeric
                           * (10::numeric ^ v_route.accounting_precision));
            v_fee_symbol := v_route.symbol;
        END IF;
        -- At most the policy's share of the gross fee-asset amount (on-ramp:
        -- the stablecoins delivered plus the fee; off-ramp: the stablecoins
        -- paid), with 2% tolerance for the provider's rounding.
        v_fee_ceiling := ceil((CASE WHEN v_kind = 'ONRAMP' THEN v_dst + coalesce(v_fee, 0) ELSE v_src END)
            * v_policy.developer_fee_bps / 10000.0 * 1.02) + 1;
        IF v_fee IS NULL OR v_fee <= 0 OR v_fee > v_fee_ceiling
           OR v_fee_symbol IS NULL OR v_fee_symbol NOT IN (v_route.symbol, v_route.symbol || '0')
           OR (v_fee_recipient IS NOT NULL AND v_fee_recipient IS DISTINCT FROM
               (SELECT r.address FROM payments.revenue_recipients r
                WHERE r.id = (v_t ->> 'revenue_recipient_id')::uuid)
               AND lower(v_fee_recipient) IS DISTINCT FROM
               (SELECT lower(r.address) FROM payments.revenue_recipients r
                WHERE r.id = (v_t ->> 'revenue_recipient_id')::uuid)) THEN
            RAISE EXCEPTION 'the provider quote does not disclose the authorized developer fee' USING ERRCODE = 'PY010';
        END IF;
        PERFORM withdrawals.revenue_recipient(v_route.asset_network_id, v_request.provider_id, true);
    END IF;
    IF v_kind = 'CONVERSION' AND (v_a #>> '{fee,total}') IS NOT NULL THEN
        v_provider_fee := coalesce(withdrawals.decimal_minor(v_a #>> '{fee,total}', v_route.accounting_precision,
            'CEIL'), 0);
    END IF;
    IF (v_a ->> 'expires_at') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+(Z|[+-][0-9:]+)$' THEN
        BEGIN
            v_provider_expiry := (v_a ->> 'expires_at')::timestamptz;
        EXCEPTION WHEN OTHERS THEN
            v_provider_expiry := NULL;
        END;
        IF v_provider_expiry IS NOT NULL THEN
            v_expiry := least(v_expiry, v_provider_expiry);
        END IF;
        IF v_expiry <= clock_timestamp() + interval '30 seconds' THEN
            RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'PY008';
        END IF;
    END IF;

    -- DEYPAY's checks on the actual figures.
    SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(p_customer, v_route.asset_id);
    PERFORM withdrawals.require_eligible(v_state);
    v_ceiling := withdrawals.payment_ceiling(v_kind, v_route.asset_network_id);
    IF v_kind = 'ONRAMP' THEN
        IF v_dst > v_ceiling THEN
            RAISE EXCEPTION 'the payment exceeds the activated ceiling' USING ERRCODE = 'WD014';
        END IF;
        v_total := v_src;
    ELSE
        SELECT * INTO v_cost FROM withdrawals.funding_cost(v_route.asset_id, v_route.network_id,
            v_route.asset_network_id, v_route.accounting_precision);
        v_total := v_src + v_cost.fee_minor;
        IF v_total > v_ceiling THEN
            RAISE EXCEPTION 'the payment exceeds the activated ceiling' USING ERRCODE = 'WD014';
        END IF;
        PERFORM withdrawals.spending_gate(p_customer, v_route.asset_id, v_total);
        PERFORM withdrawals.check_limits(p_customer, v_route.asset_id, v_src);
        IF withdrawals.available(p_customer, v_route.asset_id) < v_total THEN
            RAISE EXCEPTION 'the available balance does not cover the amount and costs' USING ERRCODE = 'WD016';
        END IF;
    END IF;

    v_quote.id := gen_random_uuid();
    IF v_kind <> 'ONRAMP' THEN
        UPDATE identity.verification_challenges c SET revoked_at = clock_timestamp()
        WHERE c.user_id = p_customer AND c.session_id = v_session AND c.operation_type = v_kind
          AND c.consumed_at IS NULL AND c.revoked_at IS NULL;
        INSERT INTO identity.verification_challenges(user_id, challenge_type, code_hash, session_id, operation_type,
            binding_version, binding_digest, expires_at)
        VALUES (p_customer, 'TRANSACTION_CONFIRMATION', 'none:explicit-confirmation', v_session, v_kind, 1,
            withdrawals.payment_binding(v_kind, p_customer, v_quote.id, v_route.asset_network_id, v_src,
                coalesce(v_cost.fee_minor, 0),
                CASE v_kind WHEN 'CONVERSION' THEN v_to.symbol ELSE 'NGN' END, v_dst, v_fee,
                (v_t ->> 'revenue_recipient_id')::uuid, (v_t ->> 'beneficiary_id')::uuid, v_total), v_expiry)
        RETURNING id INTO v_challenge;
        INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
        VALUES ('CUSTOMER', p_customer, 'TRANSACTION_AUTHORIZATION_REQUESTED', 'AUTHORIZATION_CHALLENGE', v_challenge,
            jsonb_build_object('operation_type', v_kind, 'session_id', v_session, 'quote_id', v_quote.id));
    END IF;
    INSERT INTO payments.payment_quotes(id, provider_request_id, user_id, session_id, operation_type, provider_id,
        environment, wallet_profile_id, source_asset_network_id, source_currency, source_precision,
        source_amount_minor, destination_asset_network_id, destination_currency, destination_precision,
        destination_amount_minor, exact_output, rate, pricing_policy_id, developer_fee_bps, developer_fee_minor,
        developer_fee_asset_network_id, revenue_recipient_id, provider_fee_minor, execution_cost_minor,
        fee_schedule_id, network_fee_estimate_id, total_debit_minor, beneficiary_id, provider_quote,
        evidence_sha256, challenge_id, expires_at)
    VALUES (v_quote.id, p_request, p_customer, v_session, v_kind, v_request.provider_id, v_request.environment,
        v_state.wallet_id,
        CASE WHEN v_kind <> 'ONRAMP' THEN v_route.asset_network_id END,
        CASE WHEN v_kind = 'ONRAMP' THEN 'NGN' ELSE v_route.symbol END, v_src_precision, v_src,
        CASE v_kind WHEN 'ONRAMP' THEN v_route.asset_network_id WHEN 'CONVERSION' THEN v_to.asset_network_id END,
        CASE v_kind WHEN 'ONRAMP' THEN v_route.symbol WHEN 'CONVERSION' THEN v_to.symbol ELSE 'NGN' END,
        v_dst_precision, v_dst, v_exact, v_a ->> 'rate', v_policy.id, v_policy.developer_fee_bps, v_fee,
        CASE WHEN v_policy.developer_fee_bps > 0 THEN v_route.asset_network_id END,
        (v_t ->> 'revenue_recipient_id')::uuid, v_provider_fee, coalesce(v_cost.fee_minor, 0), v_cost.fee_schedule_id,
        v_cost.estimate_id, v_total, (v_t ->> 'beneficiary_id')::uuid, v_a, v_request.evidence_sha256, v_challenge,
        v_expiry)
    RETURNING * INTO v_quote;
    RETURN QUERY SELECT v.* FROM withdrawals.quote_view(v_quote.id) v;
END;
$$;

---------------------------------------------------------------------------
-- Authorization: Auth issues the proof for payment challenges too
---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION withdrawals.confirm_withdrawal(p_customer uuid, p_session_digest text, p_challenge uuid,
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
    WHERE c.id = p_challenge AND c.user_id = p_customer
      AND c.operation_type IN ('WITHDRAWAL','CONVERSION','OFFRAMP','PAY_ANYONE')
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
        jsonb_build_object('operation_type', v_challenge.operation_type, 'session_id', v_session, 'proof_id', v_proof,
            'binding_digest', v_challenge.binding_digest));
    RETURN withdrawals.utc(v_expiry);
END;
$$;

---------------------------------------------------------------------------
-- Orders: customer view
---------------------------------------------------------------------------
CREATE FUNCTION withdrawals.order_view(p_customer uuid)
RETURNS TABLE(order_id uuid, reference text, operation_type text, status text, stage text,
    source_currency text, source_network text, source_precision smallint, source_amount_minor text,
    destination_currency text, destination_network text, destination_precision smallint,
    destination_amount_minor text, delivered_amount_minor text, rate text, developer_fee_bps integer,
    developer_fee_minor text, developer_fee_currency text, execution_cost_minor text,
    actual_execution_cost_minor text, total_debit_minor text, bank_name text, account_number_masked text,
    account_name text, payment_instructions jsonb, instructions_expire_at text, transaction_hash text,
    explorer_url text, credited boolean, failure_code text, created_at text, completed_at text, updated_at text,
    bank_code text, provider_status text, settlement_status text, refund_status text, refund_expected_minor text,
    refund_credited_minor text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT o.id, t.public_reference, o.operation_type, o.status,
           CASE WHEN o.status IN ('ACCEPTED','INITIATING') THEN 'pending'
                WHEN o.status = 'AWAITING_PAYMENT' THEN 'awaiting_payment'
                WHEN o.status IN ('FUNDING','PROCESSING') THEN 'processing'
                WHEN o.status = 'SETTLING' THEN 'finalizing'
                WHEN o.status IN ('INITIATION_UNKNOWN','UNDER_REVIEW') THEN 'under_review'
                ELSE lower(o.status) END,
           q.source_currency, sn.code, q.source_precision, q.source_amount_minor::text,
           q.destination_currency, dn.code, q.destination_precision, q.destination_amount_minor::text,
           o.delivered_amount_minor::text, q.rate, q.developer_fee_bps,
           CASE WHEN q.developer_fee_bps > 0 THEN q.developer_fee_minor::text END,
           CASE WHEN q.developer_fee_asset_network_id IS NOT NULL
                THEN (SELECT a.symbol FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
                      WHERE an.id = q.developer_fee_asset_network_id) END,
           q.execution_cost_minor::text,
           CASE WHEN w.status = 'COMPLETED' THEN least(coalesce(w.actual_network_fee_minor, 0), w.network_fee_minor)::text END,
           CASE WHEN w.status = 'COMPLETED'
                THEN (coalesce(o.deposit_amount_minor, q.source_amount_minor)
                      + least(coalesce(w.actual_network_fee_minor, 0), w.network_fee_minor))::text
                ELSE q.total_debit_minor::text END,
           b.bank_name, CASE WHEN b.id IS NOT NULL THEN withdrawals.masked_account(b.account_number) END,
           b.account_name,
           CASE WHEN o.status = 'AWAITING_PAYMENT' THEN o.payment_instructions END,
           CASE WHEN o.status = 'AWAITING_PAYMENT' THEN withdrawals.utc(o.instructions_expire_at) END,
           o.provider_hash, o.explorer_url,
           CASE WHEN o.operation_type IN ('ONRAMP','CONVERSION') THEN o.settlement_deposit_id IS NOT NULL END,
           CASE WHEN o.status IN ('FAILED','CANCELLED','EXPIRED') THEN o.status_reason END,
           withdrawals.utc(o.created_at), withdrawals.utc(o.completed_at), withdrawals.utc(o.updated_at), b.bank_code,
           -- The provider's own status, apart from DEYPAY's settlement.
           lower(o.provider_status),
           CASE WHEN o.operation_type NOT IN ('ONRAMP','CONVERSION') OR o.provider_completed_at IS NULL THEN NULL
                WHEN o.settlement_deposit_id IS NOT NULL THEN 'credited'
                WHEN o.provider_completed_at < clock_timestamp() - interval '24 hours' THEN 'delayed'
                ELSE 'awaiting_credit' END,
           -- Whether funds spent on a failed payment have come back.
           CASE WHEN r.id IS NOT NULL THEN
                    CASE r.status WHEN 'EXPECTED' THEN 'expected' WHEN 'DETECTED' THEN 'detected'
                                  WHEN 'VERIFYING' THEN 'verifying' WHEN 'CREDITED' THEN 'credited'
                                  WHEN 'PARTIAL' THEN 'partial' WHEN 'RESOLVED' THEN 'resolved'
                                  ELSE 'under_investigation' END
                WHEN o.status IN ('FAILED','CANCELLED','EXPIRED') AND o.operation_type <> 'ONRAMP' THEN 'not_required'
                END,
           r.expected_minor::text, r.credited_minor::text
    FROM payments.payment_orders o
    LEFT JOIN payments.payment_refunds r ON r.order_id = o.id
    JOIN payments.transactions t ON t.id = o.transaction_id
    JOIN payments.payment_quotes q ON q.id = o.quote_id
    LEFT JOIN payments.withdrawals w ON w.id = o.funding_withdrawal_id
    LEFT JOIN wallets.asset_networks san ON san.id = q.source_asset_network_id
    LEFT JOIN wallets.networks sn ON sn.id = san.network_id
    LEFT JOIN wallets.asset_networks dan ON dan.id = q.destination_asset_network_id
    LEFT JOIN wallets.networks dn ON dn.id = dan.network_id
    LEFT JOIN payments.bank_beneficiaries b ON b.id = q.beneficiary_id
    WHERE o.user_id = p_customer;
$$;

CREATE FUNCTION withdrawals.customer_payment_orders(p_customer uuid, p_kinds text[], p_cursor uuid, p_limit integer)
RETURNS TABLE(order_id uuid, reference text, operation_type text, status text, stage text,
    source_currency text, source_network text, source_precision smallint, source_amount_minor text,
    destination_currency text, destination_network text, destination_precision smallint,
    destination_amount_minor text, delivered_amount_minor text, rate text, developer_fee_bps integer,
    developer_fee_minor text, developer_fee_currency text, execution_cost_minor text,
    actual_execution_cost_minor text, total_debit_minor text, bank_name text, account_number_masked text,
    account_name text, payment_instructions jsonb, instructions_expire_at text, transaction_hash text,
    explorer_url text, credited boolean, failure_code text, created_at text, completed_at text, updated_at text,
    bank_code text, provider_status text, settlement_status text, refund_status text, refund_expected_minor text,
    refund_credited_minor text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_after_time timestamptz;
    v_after_id uuid;
BEGIN
    IF p_customer IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_kinds IS NULL
       OR NOT p_kinds <@ ARRAY['ONRAMP','OFFRAMP','PAY_ANYONE','CONVERSION'] THEN
        RAISE EXCEPTION 'invalid page request' USING ERRCODE = 'PY001';
    END IF;
    IF p_cursor IS NOT NULL THEN
        SELECT o.created_at, o.id INTO v_after_time, v_after_id FROM payments.payment_orders o
        WHERE o.id = p_cursor AND o.user_id = p_customer;
        IF v_after_id IS NULL THEN
            RAISE EXCEPTION 'unknown cursor' USING ERRCODE = 'PY001';
        END IF;
    END IF;
    RETURN QUERY
    SELECT v.* FROM withdrawals.order_view(p_customer) v
    JOIN payments.payment_orders o ON o.id = v.order_id
    WHERE o.operation_type = ANY (p_kinds)
      AND (v_after_id IS NULL OR (o.created_at, o.id) < (v_after_time, v_after_id))
    ORDER BY o.created_at DESC, o.id DESC
    LIMIT p_limit;
END;
$$;

CREATE FUNCTION withdrawals.customer_payment_order(p_customer uuid, p_order uuid)
RETURNS TABLE(order_id uuid, reference text, operation_type text, status text, stage text,
    source_currency text, source_network text, source_precision smallint, source_amount_minor text,
    destination_currency text, destination_network text, destination_precision smallint,
    destination_amount_minor text, delivered_amount_minor text, rate text, developer_fee_bps integer,
    developer_fee_minor text, developer_fee_currency text, execution_cost_minor text,
    actual_execution_cost_minor text, total_debit_minor text, bank_name text, account_number_masked text,
    account_name text, payment_instructions jsonb, instructions_expire_at text, transaction_hash text,
    explorer_url text, credited boolean, failure_code text, created_at text, completed_at text, updated_at text,
    bank_code text, provider_status text, settlement_status text, refund_status text, refund_expected_minor text,
    refund_credited_minor text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT v.* FROM withdrawals.order_view(p_customer) v WHERE p_customer IS NOT NULL AND v.order_id = p_order;
$$;

---------------------------------------------------------------------------
-- Orders: acceptance
---------------------------------------------------------------------------
-- Accepts a quote in one transaction: the idempotency key; the quote (this
-- customer and session, unused, unexpired); for spending products the
-- single-use proof bound to exactly the quoted terms, eligibility, limits,
-- balance and the reservation of the total; the revenue recipient still
-- current; the business transaction and the order. On-ramp spends nothing,
-- so it needs no proof and reserves nothing.
CREATE FUNCTION withdrawals.submit_payment(p_customer uuid, p_session_digest text, p_idempotency_key text,
    p_proof_digest text, p_quote uuid)
RETURNS TABLE(replayed boolean, order_id uuid, reference text, operation_type text, status text, stage text,
    source_currency text, source_network text, source_precision smallint, source_amount_minor text,
    destination_currency text, destination_network text, destination_precision smallint,
    destination_amount_minor text, delivered_amount_minor text, rate text, developer_fee_bps integer,
    developer_fee_minor text, developer_fee_currency text, execution_cost_minor text,
    actual_execution_cost_minor text, total_debit_minor text, bank_name text, account_number_masked text,
    account_name text, payment_instructions jsonb, instructions_expire_at text, transaction_hash text,
    explorer_url text, credited boolean, failure_code text, created_at text, completed_at text, updated_at text,
    bank_code text, provider_status text, settlement_status text, refund_status text, refund_expected_minor text,
    refund_credited_minor text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_fingerprint text;
    v_previous payments.idempotency_records%ROWTYPE;
    v_session uuid;
    v_quote payments.payment_quotes%ROWTYPE;
    v_proof record;
    v_state record;
    v_asset uuid;
    v_dest_asset uuid;
    v_fee_asset uuid;
    v_provider_wallet uuid;
    v_stamp timestamptz := clock_timestamp();
    v_transaction uuid;
    v_reservation record;
    v_order uuid;
    v_recipient record;
BEGIN
    SELECT NULL::uuid AS id INTO v_proof;
    SELECT NULL::uuid AS reservation_id INTO v_reservation;
    IF p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9_.:-]{8,128}$' OR p_quote IS NULL THEN
        RAISE EXCEPTION 'an idempotency key and a quote are required' USING ERRCODE = 'PY001';
    END IF;
    v_fingerprint := encode(sha256(convert_to(p_quote::text, 'UTF8')), 'hex');
    PERFORM pg_advisory_xact_lock(hashtextextended('deypay.payments.idempotency|PAYMENT_ORDER|'
        || p_customer::text || '|' || p_idempotency_key, 0));
    SELECT * INTO v_previous FROM payments.idempotency_records r
    WHERE r.user_id = p_customer AND r.operation_type = 'PAYMENT_ORDER' AND r.idempotency_key = p_idempotency_key;
    IF FOUND THEN
        IF v_previous.request_hash <> v_fingerprint THEN
            RAISE EXCEPTION 'this idempotency key was used for a different payment' USING ERRCODE = 'PY014';
        END IF;
        RETURN QUERY SELECT true, v.* FROM withdrawals.order_view(p_customer) v
            WHERE v.order_id = (SELECT o.id FROM payments.payment_orders o
                                WHERE o.transaction_id = v_previous.transaction_id);
        RETURN;
    END IF;

    v_session := payments.active_session(p_customer, p_session_digest);
    SELECT * INTO v_quote FROM payments.payment_quotes q WHERE q.id = p_quote AND q.user_id = p_customer FOR UPDATE;
    IF NOT FOUND OR v_quote.used_at IS NOT NULL OR v_stamp >= v_quote.expires_at OR v_quote.session_id <> v_session THEN
        RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'PY008';
    END IF;
    IF v_quote.operation_type <> 'ONRAMP' THEN
        IF p_proof_digest IS NULL OR p_proof_digest !~ '^[a-f0-9]{64}$' THEN
            RAISE EXCEPTION 'this authorization is no longer valid' USING ERRCODE = 'WD009';
        END IF;
        SELECT p.id, p.expires_at, p.consumed_at, p.revoked_at, c.id AS challenge, c.session_id, c.operation_type,
               c.binding_version, c.binding_digest INTO v_proof
        FROM identity.transaction_proofs p
        JOIN identity.verification_challenges c ON c.id = p.challenge_id AND c.user_id = p.user_id
        WHERE p.proof_hash = p_proof_digest AND p.user_id = p_customer
        FOR UPDATE OF p;
        IF NOT FOUND OR v_proof.operation_type IS DISTINCT FROM v_quote.operation_type
           OR v_proof.session_id <> v_session OR v_proof.challenge IS DISTINCT FROM v_quote.challenge_id
           OR v_proof.consumed_at IS NOT NULL OR v_proof.revoked_at IS NOT NULL OR v_stamp >= v_proof.expires_at
           OR v_proof.binding_version <> 1
           OR v_proof.binding_digest <> withdrawals.payment_binding(v_quote.operation_type, p_customer, v_quote.id,
               v_quote.source_asset_network_id, v_quote.source_amount_minor, v_quote.execution_cost_minor,
               v_quote.destination_currency, v_quote.destination_amount_minor, v_quote.developer_fee_minor,
               v_quote.revenue_recipient_id, v_quote.beneficiary_id, v_quote.total_debit_minor) THEN
            RAISE EXCEPTION 'this authorization is no longer valid' USING ERRCODE = 'WD009';
        END IF;
    ELSIF p_proof_digest IS NOT NULL THEN
        RAISE EXCEPTION 'an on-ramp order needs no authorization token' USING ERRCODE = 'PY001';
    END IF;

    SELECT an.asset_id INTO v_asset FROM wallets.asset_networks an
    WHERE an.id = coalesce(v_quote.source_asset_network_id, v_quote.destination_asset_network_id);
    SELECT an.asset_id INTO v_dest_asset FROM wallets.asset_networks an WHERE an.id = v_quote.destination_asset_network_id;
    SELECT an.asset_id INTO v_fee_asset FROM wallets.asset_networks an WHERE an.id = v_quote.developer_fee_asset_network_id;
    SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(p_customer, v_asset);
    IF v_state.wallet_id IS DISTINCT FROM v_quote.wallet_profile_id THEN
        RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'PY008';
    END IF;
    PERFORM withdrawals.require_eligible(v_state);
    PERFORM withdrawals.payment_ceiling(v_quote.operation_type,
        coalesce(v_quote.source_asset_network_id, v_quote.destination_asset_network_id));
    -- The authorized recipient must still be the current, verified one: it
    -- is never substituted after authorization.
    IF v_quote.revenue_recipient_id IS NOT NULL THEN
        SELECT * INTO v_recipient FROM withdrawals.revenue_recipient(v_quote.developer_fee_asset_network_id,
            v_quote.provider_id, false);
        IF v_recipient.recipient_id IS DISTINCT FROM v_quote.revenue_recipient_id THEN
            RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'PY008';
        END IF;
    END IF;
    IF v_quote.beneficiary_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM payments.bank_beneficiaries b
            WHERE b.id = v_quote.beneficiary_id AND b.user_id = p_customer AND b.removed_at IS NULL) THEN
        RAISE EXCEPTION 'unknown beneficiary' USING ERRCODE = 'PY004';
    END IF;
    IF v_quote.beneficiary_id IS NOT NULL AND NOT withdrawals.routable_institution(v_quote.provider_id,
            v_quote.environment, (SELECT b.bank_code FROM payments.bank_beneficiaries b
                                  WHERE b.id = v_quote.beneficiary_id)) THEN
        RAISE EXCEPTION 'this bank is not available right now' USING ERRCODE = 'PY005';
    END IF;
    SELECT pw.id INTO v_provider_wallet FROM custody.provider_wallets pw
    WHERE pw.customer_id = p_customer AND pw.provider_id = v_quote.provider_id AND pw.environment = v_quote.environment
      AND pw.status = 'CREATED' ORDER BY pw.completed_at LIMIT 1;
    IF v_provider_wallet IS NULL THEN
        RAISE EXCEPTION 'a custodial wallet is created with the first deposit address' USING ERRCODE = 'WD021';
    END IF;
    IF v_quote.operation_type <> 'ONRAMP' THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('deypay.withdrawals.limits|' || p_customer::text || '|'
            || v_asset::text, 0));
        PERFORM withdrawals.spending_gate(p_customer, v_asset, v_quote.total_debit_minor);
        -- Accepted orders not yet funded count against the limits as well.
        PERFORM withdrawals.check_limits(p_customer, v_asset, v_quote.source_amount_minor
            + coalesce((SELECT sum(q.source_amount_minor) FROM payments.payment_orders o
                        JOIN payments.payment_quotes q ON q.id = o.quote_id
                        JOIN wallets.asset_networks an ON an.id = q.source_asset_network_id
                        WHERE o.user_id = p_customer AND an.asset_id = v_asset
                          AND o.status IN ('ACCEPTED','INITIATING','INITIATION_UNKNOWN')), 0));
        IF withdrawals.available(p_customer, v_asset) < v_quote.total_debit_minor THEN
            RAISE EXCEPTION 'the available balance does not cover the amount and costs' USING ERRCODE = 'WD016';
        END IF;
    END IF;

    INSERT INTO payments.transactions(public_reference, user_id, transaction_type, status, source_asset_id,
        destination_asset_id, fee_asset_id, source_amount_minor, destination_amount_minor, fee_amount_minor,
        created_at, updated_at)
    VALUES (payments.new_reference(), p_customer,
        CASE v_quote.operation_type WHEN 'ONRAMP' THEN 'FUNDING_ORDER' WHEN 'CONVERSION' THEN 'CONVERSION'
                                    WHEN 'OFFRAMP' THEN 'BANK_WITHDRAWAL' ELSE 'BANK_PAYMENT' END,
        CASE WHEN v_quote.operation_type = 'ONRAMP' THEN 'VALIDATED' ELSE 'AUTHORIZED' END,
        CASE WHEN v_quote.operation_type <> 'ONRAMP' THEN v_asset END, v_dest_asset,
        coalesce(v_fee_asset, CASE WHEN v_quote.operation_type <> 'ONRAMP' THEN v_asset END),
        CASE WHEN v_quote.operation_type <> 'ONRAMP' THEN v_quote.source_amount_minor END,
        CASE WHEN v_dest_asset IS NOT NULL THEN v_quote.destination_amount_minor END,
        CASE WHEN coalesce(v_fee_asset, CASE WHEN v_quote.operation_type <> 'ONRAMP' THEN v_asset END) IS NOT NULL
             THEN v_quote.execution_cost_minor + v_quote.developer_fee_minor END,
        v_stamp, v_stamp)
    RETURNING id INTO v_transaction;
    INSERT INTO payments.transaction_status_history(transaction_id, previous_status, new_status, reason_code,
        actor_type, actor_id, created_at)
    VALUES (v_transaction, NULL, 'CREATED', NULL, 'CUSTOMER', p_customer, v_stamp),
           (v_transaction, 'CREATED', 'QUOTED', 'QUOTE_ACCEPTED', 'CUSTOMER', p_customer, v_stamp),
           (v_transaction, 'QUOTED', CASE WHEN v_quote.operation_type = 'ONRAMP' THEN 'VALIDATED' ELSE 'AUTHORIZED' END,
            CASE WHEN v_quote.operation_type = 'ONRAMP' THEN 'TERMS_VALIDATED' ELSE 'PROOF_ACCEPTED' END,
            'CUSTOMER', p_customer, v_stamp);
    IF v_quote.operation_type <> 'ONRAMP' THEN
        UPDATE identity.transaction_proofs p SET consumed_at = v_stamp, accepted_transaction_id = v_transaction
        WHERE p.id = v_proof.id;
        SELECT * INTO v_reservation FROM ledger.reserve_funds('payment:' || v_transaction::text, p_customer, v_asset,
            v_quote.total_debit_minor::text, v_transaction, 'PAYMENT_RESERVED', 'CUSTOMER', p_customer, NULL);
    END IF;
    INSERT INTO payments.payment_orders(transaction_id, user_id, operation_type, quote_id, authorization_proof_id,
        reservation_id, provider_id, environment, provider_wallet_id, status_reason)
    VALUES (v_transaction, p_customer, v_quote.operation_type, v_quote.id, v_proof.id, v_reservation.reservation_id,
        v_quote.provider_id, v_quote.environment, v_provider_wallet,
        CASE WHEN v_quote.operation_type = 'ONRAMP' THEN 'ORDER_ACCEPTED' ELSE 'FUNDS_RESERVED' END)
    RETURNING id INTO v_order;
    IF v_quote.developer_fee_bps > 0 THEN
        INSERT INTO payments.developer_fees(order_id, operation_type, asset_id, asset_network_id, revenue_recipient_id,
            recipient_address, fee_bps, authorized_minor)
        SELECT v_order, v_quote.operation_type, an.asset_id, v_quote.developer_fee_asset_network_id, r.id, r.address,
               v_quote.developer_fee_bps, v_quote.developer_fee_minor
        FROM payments.revenue_recipients r JOIN wallets.asset_networks an ON an.id = r.asset_network_id
        WHERE r.id = v_quote.revenue_recipient_id;
    END IF;
    UPDATE payments.payment_quotes q SET used_at = v_stamp WHERE q.id = v_quote.id;
    INSERT INTO payments.idempotency_records(user_id, operation_type, idempotency_key, request_hash, transaction_id,
        response_status, response_body, status, created_at, expires_at)
    VALUES (p_customer, 'PAYMENT_ORDER', p_idempotency_key, v_fingerprint, v_transaction, 202,
        jsonb_build_object('order_id', v_order, 'status', 'ACCEPTED'), 'COMPLETED', v_stamp,
        v_stamp + interval '90 days');
    PERFORM withdrawals.order_publish(v_order, 'PAYMENT_ACCEPTED');
    PERFORM withdrawals.order_audit('CUSTOMER', p_customer, 'PAYMENT_ACCEPTED', v_order, NULL,
        jsonb_build_object('session_id', v_session, 'authorization_proof_id', v_proof.id,
            'reservation_id', v_reservation.reservation_id, 'operation_type', v_quote.operation_type,
            'quote_id', v_quote.id));
    RETURN QUERY SELECT false, v.* FROM withdrawals.order_view(p_customer) v WHERE v.order_id = v_order;
END;
$$;

---------------------------------------------------------------------------
-- Orders: internal transitions
---------------------------------------------------------------------------
-- Ends an order that never funded anything: releases the whole reservation
-- (nothing was submitted for it) and marks the developer fee not earned.
CREATE FUNCTION withdrawals.end_unfunded_order(p_order uuid, p_status text, p_reason text) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
    v_total numeric;
    v_released record;
BEGIN
    SELECT NULL::uuid AS journal_id INTO v_released;
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE;
    IF v_order.funding_withdrawal_id IS NOT NULL THEN
        RAISE EXCEPTION 'a funded order ends with its funding transfer' USING ERRCODE = 'PY001';
    END IF;
    IF v_order.reservation_id IS NOT NULL THEN
        SELECT q.total_debit_minor INTO v_total FROM payments.payment_quotes q WHERE q.id = v_order.quote_id;
        SELECT * INTO v_released FROM ledger.release_reservation(v_order.reservation_id,
            'payment-release:' || p_order::text, 'PAYMENT_RELEASE', v_total::text, 'PERMITTED_CANCELLATION',
            'payment-not-funded:' || p_order::text, 'SYSTEM', NULL, NULL);
    END IF;
    UPDATE payments.payment_orders o SET status = p_status, status_reason = p_reason,
        release_journal_id = v_released.journal_id, completed_at = clock_timestamp(), lease_token = NULL,
        locked_until = NULL
    WHERE o.id = p_order;
    UPDATE payments.developer_fees f SET status = 'NOT_EARNED', status_reason = p_reason, updated_at = clock_timestamp()
    WHERE f.order_id = p_order AND f.status = 'AUTHORIZED';
    PERFORM withdrawals.order_publish(p_order, 'PAYMENT_' || p_status);
    PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_' || p_status, p_order, p_reason, NULL);
END;
$$;

-- Applies the provider's record of a newly created payment (from the
-- initiation answer, or from a status lookup after a lost answer). The
-- provider's terms must be the quoted ones; anything else is refused before
-- a single unit moves. A spending order then gets its funding transfer: the
-- exact provider deposit amount to the provider's deposit address, through
-- the withdrawal executor, holding the order's reservation and proof.
CREATE FUNCTION withdrawals.apply_initiation(p_order uuid, p_answer jsonb, p_sha256 bytea) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
    v_quote payments.payment_quotes%ROWTYPE;
    v_route record;
    v_precision integer;
    v_deposit numeric;
    v_destination numeric;
    v_fee numeric;
    v_address text;
    v_expiry timestamptz;
    v_withdrawal_quote uuid;
    v_withdrawal uuid;
    v_reason text;
    v_status text := upper(p_answer ->> 'status');
BEGIN
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE;
    SELECT * INTO v_quote FROM payments.payment_quotes q WHERE q.id = v_order.quote_id;
    IF lower(p_answer ->> 'reference') IS DISTINCT FROM v_order.provider_reference::text THEN
        v_reason := 'PROVIDER_REFERENCE_MISMATCH';
    ELSIF v_status = 'FAILED' THEN
        v_reason := 'PROVIDER_REFUSED';
    ELSIF v_status IS DISTINCT FROM 'AWAITING_DEPOSIT' THEN
        -- Nothing was funded, so the provider cannot have progressed it.
        UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_STATE_UNEXPECTED',
            provider_status = left(v_status, 32), last_evidence_sha256 = p_sha256, lease_token = NULL,
            locked_until = NULL
        WHERE o.id = p_order;
        RETURN 'UNDER_REVIEW';
    END IF;
    v_destination := withdrawals.decimal_minor(p_answer #>> '{destination,amount}', v_quote.destination_precision,
        'FLOOR');
    IF v_reason IS NULL AND (v_destination IS NULL OR v_destination < v_quote.destination_amount_minor) THEN
        v_reason := 'PROVIDER_TERMS_CHANGED';
    END IF;
    IF v_reason IS NULL AND v_quote.developer_fee_bps > 0 THEN
        v_fee := withdrawals.decimal_minor(p_answer #>> '{developer_fee,amount}',
            (SELECT a.accounting_precision FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
             WHERE an.id = v_quote.developer_fee_asset_network_id), 'FLOOR');
        IF v_fee IS NULL OR v_fee > v_quote.developer_fee_minor THEN
            v_reason := 'PROVIDER_TERMS_CHANGED';
        END IF;
    END IF;

    IF v_order.operation_type = 'ONRAMP' THEN
        v_deposit := withdrawals.decimal_minor(p_answer #>> '{deposit,amount}', 2, 'CEIL');
        BEGIN
            v_expiry := (p_answer #>> '{deposit,expires_at}')::timestamptz;
        EXCEPTION WHEN OTHERS THEN
            v_expiry := NULL;
        END;
        IF v_reason IS NULL AND (v_deposit IS NULL OR v_deposit <> v_quote.source_amount_minor
               OR coalesce(p_answer #>> '{deposit,account_number}', '') !~ '^[0-9]{6,20}$'
               OR coalesce(p_answer #>> '{deposit,bank_name}', '') !~ '^[^[:cntrl:]]{1,128}$'
               OR coalesce(p_answer #>> '{deposit,account_name}', '') !~ '^[^[:cntrl:]]{1,128}$'
               OR v_expiry IS NULL OR v_expiry <= clock_timestamp()) THEN
            v_reason := coalesce(v_reason, 'PROVIDER_TERMS_CHANGED');
        END IF;
        IF v_reason IS NOT NULL THEN
            PERFORM withdrawals.end_unfunded_order(p_order, 'CANCELLED', v_reason);
            RETURN 'CANCELLED';
        END IF;
        UPDATE payments.payment_orders o SET status = 'AWAITING_PAYMENT', status_reason = 'AWAITING_PAYMENT',
            payment_instructions = jsonb_build_object('account_number', p_answer #>> '{deposit,account_number}',
                'account_name', p_answer #>> '{deposit,account_name}', 'bank_name', p_answer #>> '{deposit,bank_name}',
                'bank_code', p_answer #>> '{deposit,bank_code}', 'amount_minor', v_deposit::text, 'currency', 'NGN',
                'precision', 2),
            instructions_expire_at = v_expiry, provider_status = 'AWAITING_DEPOSIT', initiated_at = clock_timestamp(),
            last_evidence_sha256 = p_sha256, lease_token = NULL, locked_until = NULL,
            next_check_at = clock_timestamp() + interval '1 minute', check_attempts = 0
        WHERE o.id = p_order;
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_AWAITING_FUNDS');
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_INITIATED', p_order, NULL,
            jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex')));
        RETURN 'AWAITING_PAYMENT';
    END IF;

    SELECT an.id, an.asset_id, a.accounting_precision, n.id AS network_id, n.chain_family, m.provider_asset_code
    INTO v_route
    FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
    JOIN wallets.networks n ON n.id = an.network_id
    JOIN integrations.provider_assets m ON m.asset_network_id = an.id AND m.provider_id = v_order.provider_id
         AND m.environment = v_order.environment AND m.status = 'CATALOG_VERIFIED'
    WHERE an.id = v_quote.source_asset_network_id;
    v_precision := v_route.accounting_precision;
    v_deposit := withdrawals.decimal_minor(p_answer #>> '{deposit,amount}', v_precision, 'EXACT');
    v_address := wallets.canonical_address(v_route.chain_family, btrim(p_answer #>> '{deposit,address}'));
    IF v_reason IS NULL AND (v_route.provider_asset_code IS NULL OR v_deposit IS NULL OR v_deposit <= 0
            OR v_address IS NULL OR lower(p_answer #>> '{deposit,asset}') IS DISTINCT FROM v_route.provider_asset_code
            OR (NOT v_quote.exact_output AND v_deposit <> v_quote.source_amount_minor)
            OR (v_quote.exact_output AND v_deposit > v_quote.source_amount_minor)
            OR EXISTS (SELECT 1 FROM wallets.wallet_addresses w WHERE w.address = v_address)
            OR EXISTS (SELECT 1 FROM payments.revenue_recipients r WHERE r.address = v_address)) THEN
        v_reason := 'PROVIDER_TERMS_CHANGED';
    END IF;
    IF v_reason IS NOT NULL THEN
        PERFORM withdrawals.end_unfunded_order(p_order, 'CANCELLED', v_reason);
        RETURN 'CANCELLED';
    END IF;
    -- An exact-output payment may need less than quoted: the difference
    -- returns to the customer before anything is submitted.
    IF v_deposit < v_quote.source_amount_minor THEN
        PERFORM ledger.release_reservation(v_order.reservation_id, 'payment-release-unneeded:' || p_order::text,
            'PAYMENT_RELEASE', (v_quote.source_amount_minor - v_deposit)::text, 'PERMITTED_CANCELLATION',
            'payment-initiated:' || p_order::text, 'SYSTEM', NULL, NULL);
    END IF;
    INSERT INTO payments.withdrawal_quotes(user_id, session_id, wallet_profile_id, asset_id, asset_network_id,
        network_id, recipient, amount_minor, network_fee_minor, service_fee_minor, total_minor, fee_schedule_id,
        network_fee_estimate_id, challenge_id, expires_at, used_at)
    VALUES (v_order.user_id, v_quote.session_id, v_quote.wallet_profile_id, v_route.asset_id, v_route.id,
        v_route.network_id, v_address, v_deposit, v_quote.execution_cost_minor, 0,
        v_deposit + v_quote.execution_cost_minor, v_quote.fee_schedule_id, v_quote.network_fee_estimate_id,
        v_quote.challenge_id, clock_timestamp() + interval '5 minutes', clock_timestamp())
    RETURNING id INTO v_withdrawal_quote;
    INSERT INTO payments.withdrawals(transaction_id, user_id, wallet_profile_id, asset_id, asset_network_id,
        network_id, recipient, amount_minor, network_fee_minor, service_fee_minor, total_minor, quote_id,
        authorization_proof_id, reservation_id, provider_id, environment, provider_wallet_id, provider_asset_code,
        status_reason, payment_order_id)
    VALUES (v_order.transaction_id, v_order.user_id, v_quote.wallet_profile_id, v_route.asset_id, v_route.id,
        v_route.network_id, v_address, v_deposit, v_quote.execution_cost_minor, 0,
        v_deposit + v_quote.execution_cost_minor, v_withdrawal_quote, v_order.authorization_proof_id,
        v_order.reservation_id, v_order.provider_id, v_order.environment, v_order.provider_wallet_id,
        v_route.provider_asset_code, 'FUNDS_RESERVED', p_order)
    RETURNING id INTO v_withdrawal;
    UPDATE payments.payment_orders o SET status = 'FUNDING', status_reason = 'FUNDING_SUBMITTED',
        funding_withdrawal_id = v_withdrawal, deposit_address = v_address, deposit_amount_minor = v_deposit,
        provider_status = 'AWAITING_DEPOSIT', initiated_at = clock_timestamp(), last_evidence_sha256 = p_sha256,
        lease_token = NULL, locked_until = NULL, check_attempts = 0
    WHERE o.id = p_order;
    PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_INITIATED', p_order, NULL,
        jsonb_build_object('funding_withdrawal_id', v_withdrawal, 'evidence_sha256', encode(p_sha256, 'hex')));
    RETURN 'FUNDING';
END;
$$;

-- The provider reports the payment final and successful: record delivery
-- and recognize the developer fee as earned from the provider's own report
-- (revenue is recognized at provider completion, once). A bank payout is
-- then complete. An on-ramp or conversion is only SETTLING: the delivered
-- stablecoins are queued for the deposit pipeline, which alone credits the
-- customer, and the order completes when that credit exists (at once if the
-- pipeline was first). Nothing is credited from the provider's answer.
CREATE FUNCTION withdrawals.complete_order(p_order uuid, p_answer jsonb, p_sha256 bytea) RETURNS text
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
        explorer_url = CASE WHEN (p_answer ->> 'explorer_url') ~ '^https://[!-~]{1,500}$'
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

-- The funding transfer drives its order (it holds the order's reservation).
CREATE FUNCTION withdrawals.follow_funding() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
BEGIN
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = NEW.payment_order_id FOR UPDATE;
    IF NOT FOUND OR v_order.status IN ('COMPLETED','FAILED','CANCELLED','EXPIRED') THEN
        RETURN NULL;
    END IF;
    IF NEW.status = 'COMPLETED' AND v_order.status IN ('FUNDING','UNDER_REVIEW') THEN
        UPDATE payments.payment_orders o SET status = 'PROCESSING', status_reason = 'FUNDED',
            next_check_at = clock_timestamp(), check_attempts = 0
        WHERE o.id = v_order.id;
        PERFORM withdrawals.order_publish(v_order.id, 'PAYMENT_PROCESSING');
    ELSIF NEW.status = 'FAILED' THEN
        UPDATE payments.payment_orders o SET status = 'FAILED', status_reason = 'FUNDING_NOT_EXECUTED',
            completed_at = clock_timestamp()
        WHERE o.id = v_order.id;
        UPDATE payments.developer_fees f SET status = 'NOT_EARNED', status_reason = 'FUNDING_NOT_EXECUTED',
            updated_at = clock_timestamp()
        WHERE f.order_id = v_order.id AND f.status = 'AUTHORIZED';
        PERFORM withdrawals.order_publish(v_order.id, 'PAYMENT_FAILED');
    ELSIF NEW.status IN ('UNDER_REVIEW','PENDING_RECONCILIATION') AND v_order.status = 'FUNDING' THEN
        UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'FUNDING_UNDER_REVIEW'
        WHERE o.id = v_order.id;
    ELSIF NEW.status IN ('RESERVED','SUBMITTED','CONFIRMING') AND v_order.status = 'UNDER_REVIEW'
          AND v_order.status_reason = 'FUNDING_UNDER_REVIEW' THEN
        UPDATE payments.payment_orders o SET status = 'FUNDING', status_reason = 'FUNDING_SUBMITTED'
        WHERE o.id = v_order.id;
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER follow_funding AFTER UPDATE OF status ON payments.withdrawals
    FOR EACH ROW WHEN (NEW.payment_order_id IS NOT NULL AND NEW.status IS DISTINCT FROM OLD.status)
    EXECUTE FUNCTION withdrawals.follow_funding();

-- A funding transfer's business transaction is its order's.
CREATE OR REPLACE FUNCTION withdrawals.sync_transaction() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_previous text;
    v_next text := withdrawals.transaction_status(NEW.status);
BEGIN
    IF NEW.payment_order_id IS NOT NULL THEN
        RETURN NULL;
    END IF;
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

CREATE OR REPLACE FUNCTION withdrawals.publish(p_withdrawal uuid, p_event text) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO integrations.outbox_events(aggregate_type, aggregate_id, event_type, payload)
    SELECT 'payments.withdrawal', w.id, p_event, jsonb_build_object(
        'withdrawal_id', w.id, 'transaction_id', w.transaction_id, 'customer_id', w.user_id,
        'asset_id', w.asset_id, 'network_id', w.network_id, 'amount_minor', w.amount_minor::text,
        'total_minor', w.total_minor::text, 'status', w.status,
        'kind', CASE WHEN w.payment_order_id IS NOT NULL THEN 'PAYMENT_FUNDING'
                     WHEN w.recipient_user_id IS NULL THEN 'WITHDRAWAL' ELSE 'INTERNAL_TRANSFER' END,
        'payment_order_id', w.payment_order_id)
    FROM payments.withdrawals w WHERE w.id = p_withdrawal;
$$;

-- Funding transfers belong to their orders: they are neither listed nor
-- cancellable as withdrawals.
CREATE OR REPLACE FUNCTION withdrawals.view(p_customer uuid)
RETURNS TABLE(withdrawal_id uuid, reference text, status text, stage text, asset text, accounting_precision smallint,
    network_code text, network_name text, chain_family text, recipient text, amount_minor text,
    network_fee_minor text, service_fee_minor text, total_minor text, transaction_hash text, explorer_url text,
    failure_code text, cancellable boolean, created_at text, submitted_at text, completed_at text, updated_at text,
    kind text, counterparty_username text)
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
           withdrawals.utc(w.updated_at),
           CASE WHEN w.recipient_user_id IS NULL THEN 'WITHDRAWAL' ELSE 'INTERNAL_TRANSFER' END,
           CASE WHEN w.recipient_user_id IS NOT NULL THEN withdrawals.username(w.recipient_user_id) END
    FROM payments.withdrawals w
    JOIN payments.transactions t ON t.id = w.transaction_id
    JOIN wallets.assets a ON a.id = w.asset_id
    JOIN wallets.networks n ON n.id = w.network_id
    WHERE w.user_id = p_customer AND w.payment_order_id IS NULL;
$$;

CREATE OR REPLACE FUNCTION withdrawals.cancel_withdrawal(p_customer uuid, p_session_digest text, p_withdrawal uuid)
RETURNS TABLE(withdrawal_id uuid, reference text, status text, stage text, asset text,
    accounting_precision smallint, network_code text, network_name text, chain_family text, recipient text,
    amount_minor text, network_fee_minor text, service_fee_minor text, total_minor text, transaction_hash text,
    explorer_url text, failure_code text, cancellable boolean, created_at text, submitted_at text,
    completed_at text, updated_at text, kind text, counterparty_username text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_withdrawal payments.withdrawals%ROWTYPE;
    v_released record;
BEGIN
    SELECT * INTO v_withdrawal FROM payments.withdrawals w WHERE w.id = p_withdrawal AND w.user_id = p_customer
      AND w.payment_order_id IS NULL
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

-- Unified activity, now with payment orders. A funding transfer appears as
-- its order; the deposit that credits an on-ramp or conversion appears as
-- that order (with its credited state), not as a second entry.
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
    SELECT x.* FROM (
        SELECT d.id, CASE WHEN src.id IS NULL THEN 'DEPOSIT' ELSE 'INTERNAL_RECEIPT' END, 'IN'::text,
               t.public_reference,
               CASE d.status WHEN 'SCREENING' THEN 'CHECKING' WHEN 'REORG_REVIEW' THEN 'UNDER_REVIEW'
                             WHEN 'REJECTED' THEN 'FAILED' ELSE d.status::text END,
               a.symbol, a.accounting_precision,
               n.code, d.amount_minor::text, '0'::text,
               CASE WHEN src.id IS NOT NULL THEN withdrawals.username(src.user_id) END,
               d.blockchain_tx_hash, d.detected_at, withdrawals.utc(d.detected_at)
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
               w.transaction_hash, w.created_at, withdrawals.utc(w.created_at)
        FROM payments.withdrawals w
        JOIN payments.transactions t ON t.id = w.transaction_id
        JOIN wallets.assets a ON a.id = w.asset_id
        JOIN wallets.networks n ON n.id = w.network_id
        WHERE w.user_id = p_customer AND w.payment_order_id IS NULL
        UNION ALL
        SELECT w.id, 'INCOMING_TRANSFER', 'IN', t.public_reference, 'PROCESSING', a.symbol, a.accounting_precision,
               n.code, w.amount_minor::text, '0'::text, withdrawals.username(w.user_id), w.transaction_hash,
               w.created_at, withdrawals.utc(w.created_at)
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
                    WHEN r.status IS NOT NULL AND r.status <> 'RESOLVED' THEN 'REFUND_PENDING'
                    ELSE o.status END,
               a.symbol, a.accounting_precision, n.code,
               CASE WHEN o.operation_type = 'ONRAMP' THEN coalesce(o.delivered_amount_minor, q.destination_amount_minor)
                    ELSE coalesce(o.deposit_amount_minor, q.source_amount_minor) END::text,
               (q.execution_cost_minor + q.developer_fee_minor)::text,
               CASE o.operation_type WHEN 'ONRAMP' THEN 'NGN bank transfer'
                    WHEN 'CONVERSION' THEN q.destination_currency
                    ELSE b.bank_name || ' ' || withdrawals.masked_account(b.account_number) END,
               o.provider_hash, o.created_at, withdrawals.utc(o.created_at)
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
-- Executor: provider requests
---------------------------------------------------------------------------
CREATE FUNCTION withdrawals.provider_request_work(p_limit integer, p_lease_seconds integer)
RETURNS TABLE(request_id uuid, lease uuid, request_kind text, payload jsonb)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_environment text := integrations.declared_environment();
BEGIN
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_lease_seconds IS NULL
       OR p_lease_seconds NOT BETWEEN 5 AND 600 THEN
        RAISE EXCEPTION 'invalid work request' USING ERRCODE = 'PY001';
    END IF;
    UPDATE payments.provider_requests r SET status = 'EXPIRED', lease_token = NULL, locked_until = NULL
    WHERE r.status IN ('PENDING','CLAIMED') AND r.expires_at <= clock_timestamp();
    -- A read whose worker vanished is simply asked again: it changes nothing.
    UPDATE payments.provider_requests r SET status = 'PENDING', lease_token = NULL, locked_until = NULL
    WHERE r.status = 'CLAIMED' AND r.locked_until <= clock_timestamp();
    RETURN QUERY
    WITH due AS (
        SELECT r.id FROM payments.provider_requests r
        WHERE r.status = 'PENDING' AND r.environment = v_environment
        ORDER BY r.created_at LIMIT p_limit FOR UPDATE SKIP LOCKED)
    UPDATE payments.provider_requests r SET status = 'CLAIMED', lease_token = gen_random_uuid(),
        locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds)
    FROM due WHERE r.id = due.id
    RETURNING r.id, r.lease_token, r.request_kind, r.payload;
END;
$$;

-- Records the provider's answer: ANSWERED (with the normalized answer),
-- REJECTED (the provider refused the request) or FAILED (no usable answer).
CREATE FUNCTION withdrawals.record_provider_answer(p_request uuid, p_lease uuid, p_outcome text, p_answer jsonb,
    p_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_request payments.provider_requests%ROWTYPE;
    v_lookup payments.account_lookups%ROWTYPE;
    v_stamp timestamptz := clock_timestamp();
    v_name text;
BEGIN
    IF p_outcome IS NULL OR p_outcome NOT IN ('ANSWERED','REJECTED','FAILED')
       OR (p_outcome = 'ANSWERED' AND (p_answer IS NULL OR jsonb_typeof(p_answer) NOT IN ('object','array')))
       OR (p_sha256 IS NOT NULL AND length(p_sha256) <> 32) THEN
        RAISE EXCEPTION 'invalid provider answer' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_request FROM payments.provider_requests r WHERE r.id = p_request FOR UPDATE;
    IF NOT FOUND OR v_request.status <> 'CLAIMED' OR v_request.lease_token IS DISTINCT FROM p_lease THEN
        RETURN 'STALE';
    END IF;
    UPDATE payments.provider_requests r SET status = p_outcome, lease_token = NULL, locked_until = NULL,
        answer = CASE WHEN p_outcome = 'ANSWERED' THEN p_answer END, evidence_sha256 = p_sha256, answered_at = v_stamp
    WHERE r.id = p_request;
    IF v_request.request_kind = 'ACCOUNT_LOOKUP' THEN
        SELECT * INTO v_lookup FROM payments.account_lookups l
        WHERE l.id = (v_request.terms ->> 'lookup_id')::uuid FOR UPDATE;
        v_name := btrim(p_answer ->> 'account_name');
        IF p_outcome = 'ANSWERED' AND v_name ~ '^[^[:cntrl:]]{1,128}$'
           AND p_answer ->> 'account_number' = v_lookup.account_number THEN
            UPDATE payments.account_lookups l SET status = 'VERIFIED', account_name = v_name,
                evidence_sha256 = p_sha256, resolved_at = v_stamp
            WHERE l.id = v_lookup.id;
        ELSIF p_outcome <> 'FAILED' THEN
            UPDATE payments.account_lookups l SET status = 'NOT_VERIFIED', evidence_sha256 = p_sha256,
                resolved_at = v_stamp
            WHERE l.id = v_lookup.id;
        END IF;
    ELSIF v_request.request_kind = 'INSTITUTIONS' AND p_outcome = 'ANSWERED' AND jsonb_typeof(p_answer) = 'array' THEN
        -- One row per code. A code returned for more than one institution
        -- (names differing beyond case and spacing) is kept as ambiguous,
        -- never resolved by picking one of its names.
        INSERT INTO payments.institutions(provider_id, environment, country, code, name, ambiguous, refreshed_at)
        SELECT v_request.provider_id, v_request.environment, 'NG', g.code,
               CASE WHEN g.identities = 1 THEN g.first_name ELSE left(g.names, 128) END, g.identities > 1, v_stamp
        FROM (SELECT e ->> 'code' AS code,
                     count(DISTINCT lower(regexp_replace(btrim(e ->> 'name'), '\s+', ' ', 'g'))) AS identities,
                     min(btrim(e ->> 'name')) AS first_name,
                     string_agg(DISTINCT btrim(e ->> 'name'), ' | ' ORDER BY btrim(e ->> 'name')) AS names
              FROM jsonb_array_elements(p_answer) e
              WHERE jsonb_typeof(e) = 'object' AND (e ->> 'code') ~ '^[A-Za-z0-9_-]{1,32}$'
                AND (e ->> 'name') ~ '^[^[:cntrl:]]{1,128}$'
              GROUP BY e ->> 'code') g
        ON CONFLICT (provider_id, environment, country, code)
        DO UPDATE SET name = EXCLUDED.name, ambiguous = EXCLUDED.ambiguous, refreshed_at = EXCLUDED.refreshed_at;
    END IF;
    RETURN p_outcome;
END;
$$;

---------------------------------------------------------------------------
-- Executor: orders
---------------------------------------------------------------------------
-- The orders due a provider call, claimed under a lease:
--   INITIATE  an accepted order (sent once; a lease that lapses without an
--             answer makes the outcome unknown, never a second send)
--   STATUS    a lookup by DEYPAY's reference: lost initiations, on-ramps
--             awaiting payment, funded payments awaiting completion, and any
--             order with a newer authenticated webhook (a hint only: the
--             lookup is the evidence)
CREATE FUNCTION withdrawals.payment_order_work(p_limit integer, p_lease_seconds integer)
RETURNS TABLE(order_id uuid, lease uuid, action text, instruction jsonb)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_environment text := integrations.declared_environment();
    v_row record;
    v_quote payments.payment_quotes%ROWTYPE;
    v_route record;
    v_to record;
    v_beneficiary payments.bank_beneficiaries%ROWTYPE;
    v_name text;
    v_lease uuid;
    v_count integer := 0;
    v_amount text;
    v_instruction jsonb;
    v_recipient record;
    v_refund uuid;
BEGIN
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_lease_seconds IS NULL
       OR p_lease_seconds NOT BETWEEN 5 AND 600 THEN
        RAISE EXCEPTION 'invalid work request' USING ERRCODE = 'PY001';
    END IF;
    SELECT NULL::uuid AS recipient_id, NULL::text AS address INTO v_recipient;
    UPDATE payments.payment_orders o SET status = 'INITIATION_UNKNOWN', status_reason = 'INITIATION_ANSWER_LOST',
        lease_token = NULL, locked_until = NULL, next_check_at = clock_timestamp()
    WHERE o.status = 'INITIATING' AND o.locked_until <= clock_timestamp();
    -- A finished order's watch for late provider records ends after its window.
    UPDATE payments.payment_orders o SET watch_until = NULL
    WHERE o.watch_until IS NOT NULL AND o.watch_until <= clock_timestamp();
    -- A refund nothing has been linked to within its window is overdue and
    -- goes to investigation (it stays open across reconciliation periods).
    FOR v_refund IN
        UPDATE payments.payment_refunds r SET status = 'OVERDUE', status_reason = 'NO_LINKED_REFUND',
            updated_at = clock_timestamp()
        WHERE r.status = 'EXPECTED' AND r.due_at <= clock_timestamp()
        RETURNING r.id
    LOOP
        PERFORM withdrawals.refund_publish(v_refund, 'PAYMENT_REFUND_OVERDUE');
    END LOOP;
    UPDATE payments.payment_orders o SET next_check_at = clock_timestamp()
    WHERE (o.status IN ('INITIATION_UNKNOWN','AWAITING_PAYMENT','PROCESSING')
           OR (o.status = 'UNDER_REVIEW' AND o.status_reason = 'INITIATION_UNRESOLVED')
           OR o.watch_until IS NOT NULL)
      AND o.next_check_at > clock_timestamp()
      AND EXISTS (SELECT 1 FROM integrations.webhook_events e
                  WHERE e.operation_reference = o.provider_reference::text AND e.signature_verified
                    AND e.received_at > coalesce(o.last_checked_at, o.created_at));

    FOR v_row IN
        SELECT o.id, o.status FROM payments.payment_orders o
        WHERE o.environment = v_environment AND o.next_check_at <= clock_timestamp()
          AND (o.status IN ('ACCEPTED','INITIATION_UNKNOWN','AWAITING_PAYMENT','PROCESSING')
               OR (o.status = 'UNDER_REVIEW' AND o.status_reason = 'INITIATION_UNRESOLVED')
               OR o.watch_until IS NOT NULL)
        ORDER BY o.next_check_at, o.id LIMIT p_limit FOR UPDATE SKIP LOCKED
    LOOP
        IF v_row.status <> 'ACCEPTED' THEN
            -- Held and finished orders are looked up hourly; the rest on a
            -- back-off of at most ten minutes.
            UPDATE payments.payment_orders o SET last_checked_at = clock_timestamp(),
                check_attempts = o.check_attempts + 1,
                next_check_at = clock_timestamp() + CASE
                    WHEN o.status IN ('UNDER_REVIEW','CANCELLED','EXPIRED') THEN interval '1 hour'
                    ELSE make_interval(secs => least(20 * (1 << least(o.check_attempts, 5)), 600)) END
            WHERE o.id = v_row.id;
            RETURN QUERY SELECT v_row.id, NULL::uuid, 'STATUS'::text,
                jsonb_build_object('reference', o.provider_reference) FROM payments.payment_orders o WHERE o.id = v_row.id;
            CONTINUE;
        END IF;
        SELECT q.* INTO v_quote FROM payments.payment_quotes q JOIN payments.payment_orders o ON o.quote_id = q.id
        WHERE o.id = v_row.id;
        -- The authorized recipient must still be current and verified.
        IF v_quote.revenue_recipient_id IS NOT NULL THEN
            SELECT * INTO v_recipient FROM withdrawals.revenue_recipient(v_quote.developer_fee_asset_network_id,
                v_quote.provider_id, false);
            IF v_recipient.recipient_id IS DISTINCT FROM v_quote.revenue_recipient_id THEN
                PERFORM withdrawals.end_unfunded_order(v_row.id, 'CANCELLED', 'REVENUE_RECIPIENT_UNAVAILABLE');
                CONTINUE;
            END IF;
        END IF;
        SELECT an.id, m.provider_asset_code, a.address INTO v_route
        FROM wallets.asset_networks an
        JOIN payments.payment_orders o ON o.id = v_row.id
        JOIN integrations.provider_assets m ON m.asset_network_id = an.id AND m.provider_id = o.provider_id
             AND m.environment = o.environment AND m.status = 'CATALOG_VERIFIED'
        LEFT JOIN LATERAL (SELECT wa.address FROM wallets.wallet_addresses wa
                           JOIN wallets.wallet_profiles wp ON wp.id = wa.wallet_profile_id
                           WHERE wp.user_id = o.user_id AND wa.asset_network_id = an.id AND wa.status = 'ACTIVE'
                             AND wa.provider_id = o.provider_id
                           ORDER BY wa.created_at LIMIT 1) a ON true
        WHERE an.id = coalesce(v_quote.source_asset_network_id, v_quote.destination_asset_network_id);
        SELECT an.id, m.provider_asset_code, a.address INTO v_to
        FROM wallets.asset_networks an
        JOIN payments.payment_orders o ON o.id = v_row.id
        LEFT JOIN integrations.provider_assets m ON m.asset_network_id = an.id AND m.provider_id = o.provider_id
             AND m.environment = o.environment AND m.status = 'CATALOG_VERIFIED'
        LEFT JOIN LATERAL (SELECT wa.address FROM wallets.wallet_addresses wa
                           JOIN wallets.wallet_profiles wp ON wp.id = wa.wallet_profile_id
                           WHERE wp.user_id = o.user_id AND wa.asset_network_id = an.id AND wa.status = 'ACTIVE'
                             AND wa.provider_id = o.provider_id
                           ORDER BY wa.created_at LIMIT 1) a ON true
        WHERE an.id = v_quote.destination_asset_network_id;
        IF v_route.provider_asset_code IS NULL OR v_route.address IS NULL
           OR (v_quote.operation_type = 'CONVERSION' AND (v_to.provider_asset_code IS NULL OR v_to.address IS NULL)) THEN
            PERFORM withdrawals.end_unfunded_order(v_row.id, 'CANCELLED', 'ROUTE_UNAVAILABLE');
            CONTINUE;
        END IF;
        SELECT p.first_name || ' ' || p.last_name INTO v_name FROM customers.profiles p
        JOIN payments.payment_orders o ON o.user_id = p.user_id WHERE o.id = v_row.id;
        v_amount := CASE WHEN v_quote.exact_output
                         THEN withdrawals.minor_decimal(v_quote.destination_amount_minor, v_quote.destination_precision)
                         ELSE withdrawals.minor_decimal(v_quote.source_amount_minor, v_quote.source_precision) END;
        IF v_quote.operation_type IN ('OFFRAMP','PAY_ANYONE') THEN
            SELECT * INTO v_beneficiary FROM payments.bank_beneficiaries b WHERE b.id = v_quote.beneficiary_id;
            -- Nothing is sent to a code the latest directory no longer names
            -- unambiguously; the order is unfunded, so nothing is reversed.
            IF NOT withdrawals.routable_institution(v_quote.provider_id, v_quote.environment,
                                                    v_beneficiary.bank_code) THEN
                PERFORM withdrawals.end_unfunded_order(v_row.id, 'CANCELLED', 'BANK_UNAVAILABLE');
                CONTINUE;
            END IF;
        END IF;
        v_lease := gen_random_uuid();
        UPDATE payments.payment_orders o SET status = 'INITIATING', status_reason = 'INITIATION_SENT',
            lease_token = v_lease, locked_until = clock_timestamp() + make_interval(secs => p_lease_seconds),
            last_checked_at = clock_timestamp(),
            refund_address = CASE WHEN v_quote.operation_type <> 'ONRAMP' THEN v_route.address END
        WHERE o.id = v_row.id;
        v_instruction := CASE v_quote.operation_type
            WHEN 'ONRAMP' THEN jsonb_build_object('endpoint', 'onramp/initiate', 'amount', v_amount,
                'exact_output', v_quote.exact_output, 'asset', v_route.provider_asset_code, 'country', 'NG',
                'currency', 'NGN', 'channel', 'BANK',
                'beneficiary', jsonb_build_object('holder_type', 'INDIVIDUAL', 'holder_name', coalesce(v_name, ''),
                    'wallet_address', v_route.address))
            WHEN 'CONVERSION' THEN jsonb_build_object('endpoint', 'swap/initiate', 'amount', v_amount,
                'exact_output', v_quote.exact_output, 'from_asset', v_route.provider_asset_code,
                'to_asset', v_to.provider_asset_code,
                'beneficiary', jsonb_build_object('wallet_address', v_to.address), 'refund_address', v_route.address)
            ELSE jsonb_build_object('endpoint', 'offramp/initiate', 'amount', v_amount,
                'exact_output', v_quote.exact_output, 'asset', v_route.provider_asset_code, 'country', 'NG',
                'currency', 'NGN', 'channel', 'BANK',
                'beneficiary', jsonb_build_object('holder_type', v_beneficiary.holder_type,
                    'holder_name', v_beneficiary.account_name, 'account_number', v_beneficiary.account_number,
                    'bank_code', v_beneficiary.bank_code),
                'refund_address', v_route.address)
                || CASE WHEN v_quote.operation_type = 'PAY_ANYONE' AND v_name IS NOT NULL
                        THEN jsonb_build_object('sender_name', v_name) ELSE '{}'::jsonb END
            END
            || jsonb_build_object('reference', (SELECT o.provider_reference FROM payments.payment_orders o
                                                WHERE o.id = v_row.id))
            || CASE WHEN v_quote.developer_fee_bps > 0 THEN jsonb_build_object(
                   'developer_fee', withdrawals.fee_percent(v_quote.developer_fee_bps),
                   'developer_recipient', v_recipient.address) ELSE '{}'::jsonb END;
        RETURN QUERY SELECT v_row.id, v_lease, 'INITIATE'::text, v_instruction;
    END LOOP;
END;
$$;

-- The answer to an initiation: ACCEPTED (the provider's payment record),
-- REJECTED (a definitive refusal: nothing was created), NOT_SENT (the request
-- provably never left DEYPAY: retried with backoff, then cancelled) or
-- UNCERTAIN (no usable answer: looked up by reference, never sent again).
CREATE FUNCTION withdrawals.record_payment_initiation(p_order uuid, p_lease uuid, p_result text, p_answer jsonb,
    p_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
BEGIN
    IF p_result IS NULL OR p_result NOT IN ('ACCEPTED','REJECTED','NOT_SENT','UNCERTAIN')
       OR (p_result = 'ACCEPTED' AND (p_answer IS NULL OR p_sha256 IS NULL OR length(p_sha256) <> 32)) THEN
        RAISE EXCEPTION 'invalid initiation result' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE;
    IF NOT FOUND OR v_order.status <> 'INITIATING' OR v_order.lease_token IS DISTINCT FROM p_lease THEN
        RETURN 'STALE';
    END IF;
    IF p_result = 'UNCERTAIN' THEN
        UPDATE payments.payment_orders o SET status = 'INITIATION_UNKNOWN', status_reason = 'INITIATION_UNCERTAIN',
            lease_token = NULL, locked_until = NULL, next_check_at = clock_timestamp() + interval '20 seconds',
            check_attempts = 0
        WHERE o.id = p_order;
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_INITIATION_UNCERTAIN', p_order, NULL, NULL);
        RETURN 'INITIATION_UNKNOWN';
    END IF;
    IF p_result = 'NOT_SENT' THEN
        IF v_order.check_attempts >= 4 THEN
            PERFORM withdrawals.end_unfunded_order(p_order, 'CANCELLED', 'PROVIDER_UNAVAILABLE');
            RETURN 'CANCELLED';
        END IF;
        UPDATE payments.payment_orders o SET status = 'ACCEPTED', status_reason = 'PROVIDER_UNAVAILABLE',
            lease_token = NULL, locked_until = NULL, check_attempts = o.check_attempts + 1,
            next_check_at = clock_timestamp() + make_interval(secs => 15 * (1 << least(o.check_attempts, 4)))
        WHERE o.id = p_order;
        RETURN 'ACCEPTED';
    END IF;
    IF p_result = 'REJECTED' THEN
        PERFORM withdrawals.end_unfunded_order(p_order, 'CANCELLED', 'PROVIDER_REFUSED');
        RETURN 'CANCELLED';
    END IF;
    RETURN withdrawals.apply_initiation(p_order, p_answer, p_sha256);
END;
$$;

-- A status lookup by reference: FOUND (the provider's payment record) or
-- NOT_FOUND (the provider does not know the reference, now).
--
-- NOT_FOUND is never proof that an uncertain initiation was not accepted:
-- OnSwitch documents no guarantee that a payment it created is visible by
-- reference at once. An uncertain initiation is looked up on a bounded
-- back-off; after at least 12 lookups and 2 hours without a record it is
-- held UNDER_REVIEW (INITIATION_UNRESOLVED) with its reservation, still
-- looked up, until a provider record appears (then it proceeds exactly once,
-- as from the initiation answer) or dual-controlled operators establish from
-- the provider's written confirmation that it was never created. Funding
-- needs a confirmed initiation, so nothing is ever funded twice.
CREATE FUNCTION withdrawals.record_payment_status(p_order uuid, p_result text, p_answer jsonb, p_sha256 bytea)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
    v_status text := upper(p_answer ->> 'status');
    v_hash text := p_answer ->> 'hash';
    v_recipient text;
    v_network uuid;
    v_family text;
    v_late uuid;
BEGIN
    IF p_result IS NULL OR p_result NOT IN ('FOUND','NOT_FOUND') OR p_sha256 IS NULL OR length(p_sha256) <> 32
       OR (p_result = 'FOUND' AND (p_answer IS NULL OR v_status IS NULL OR v_status !~ '^[A-Z_]{1,32}$')) THEN
        RAISE EXCEPTION 'invalid status result' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown order' USING ERRCODE = 'PY013';
    END IF;
    IF p_result = 'FOUND' AND lower(p_answer ->> 'reference') IS DISTINCT FROM v_order.provider_reference::text THEN
        RAISE EXCEPTION 'the status belongs to another payment' USING ERRCODE = 'PY001';
    END IF;

    -- A finished order is never funded, completed or reopened by a late
    -- record: the record is kept for review, and a late on-ramp or
    -- conversion delivery is queued for the deposit pipeline, which credits
    -- the customer's own address on chain evidence.
    IF v_order.status IN ('CANCELLED','EXPIRED') THEN
        IF p_result = 'FOUND' AND (v_order.status = 'CANCELLED' OR v_status <> 'AWAITING_DEPOSIT') THEN
            INSERT INTO payments.payment_late_records(order_id, order_status, provider_status, provider_hash,
                evidence_sha256)
            VALUES (p_order, v_order.status, v_status,
                    CASE WHEN v_hash ~ '^[!-~]{1,128}$' THEN v_hash END, p_sha256)
            ON CONFLICT (order_id, provider_status) DO NOTHING
            RETURNING id INTO v_late;
            IF v_late IS NOT NULL THEN
                PERFORM withdrawals.order_publish(p_order, 'PAYMENT_LATE_PROVIDER_RECORD');
                PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_LATE_PROVIDER_RECORD', p_order, v_status,
                    jsonb_build_object('late_record_id', v_late, 'evidence_sha256', encode(p_sha256, 'hex')));
                IF v_status = 'COMPLETED' AND v_order.operation_type IN ('ONRAMP','CONVERSION') THEN
                    SELECT an.network_id, n.chain_family, a.address INTO v_network, v_family, v_recipient
                    FROM payments.payment_quotes q
                    JOIN wallets.asset_networks an ON an.id = q.destination_asset_network_id
                    JOIN wallets.networks n ON n.id = an.network_id
                    LEFT JOIN LATERAL (SELECT wa.address FROM wallets.wallet_addresses wa
                                       JOIN wallets.wallet_profiles wp ON wp.id = wa.wallet_profile_id
                                       WHERE wp.user_id = v_order.user_id AND wa.asset_network_id = an.id
                                         AND wa.status = 'ACTIVE'
                                       ORDER BY wa.created_at LIMIT 1) a ON true
                    WHERE q.id = v_order.quote_id;
                    IF v_hash IS NOT NULL AND v_recipient IS NOT NULL THEN
                        PERFORM deposits.request_chain_recovery(v_network, v_hash, v_recipient, 'PAYMENT_ORDER', NULL);
                    END IF;
                END IF;
            END IF;
        END IF;
        RETURN v_order.status;
    END IF;

    IF v_order.status = 'INITIATION_UNKNOWN'
       OR (v_order.status = 'UNDER_REVIEW' AND v_order.status_reason = 'INITIATION_UNRESOLVED') THEN
        IF p_result = 'NOT_FOUND' THEN
            IF v_order.status = 'INITIATION_UNKNOWN' AND v_order.check_attempts >= 12
               AND v_order.created_at <= clock_timestamp() - interval '2 hours' THEN
                UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'INITIATION_UNRESOLVED',
                    last_evidence_sha256 = p_sha256, next_check_at = clock_timestamp() + interval '1 hour'
                WHERE o.id = p_order;
                PERFORM withdrawals.order_publish(p_order, 'PAYMENT_UNDER_REVIEW');
                PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_INITIATION_UNRESOLVED', p_order,
                    'INITIATION_UNRESOLVED', jsonb_build_object('lookups', v_order.check_attempts,
                        'evidence_sha256', encode(p_sha256, 'hex')));
                RETURN 'UNDER_REVIEW';
            END IF;
            RETURN v_order.status;
        END IF;
        -- The provider created it (perhaps after an earlier absence): it
        -- proceeds exactly once, under the quoted terms only.
        IF v_order.status = 'UNDER_REVIEW' THEN
            PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_PROVIDER_RECORD_FOUND_LATE', p_order, v_status,
                jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex')));
        END IF;
        RETURN withdrawals.apply_initiation(p_order, p_answer, p_sha256);
    END IF;
    IF p_result = 'NOT_FOUND' THEN
        IF v_order.status IN ('AWAITING_PAYMENT','PROCESSING')
           AND v_order.initiated_at < clock_timestamp() - interval '1 hour' THEN
            UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_RECORD_MISSING',
                last_evidence_sha256 = p_sha256
            WHERE o.id = p_order;
            PERFORM withdrawals.order_publish(p_order, 'PAYMENT_UNDER_REVIEW');
            RETURN 'UNDER_REVIEW';
        END IF;
        RETURN v_order.status;
    END IF;
    UPDATE payments.payment_orders o SET provider_status = left(v_status, 32), last_evidence_sha256 = p_sha256
    WHERE o.id = p_order;
    IF v_order.status NOT IN ('AWAITING_PAYMENT','PROCESSING') THEN
        RETURN v_order.status;
    END IF;
    IF v_status = 'COMPLETED' THEN
        RETURN withdrawals.complete_order(p_order, p_answer, p_sha256);
    ELSIF v_status IN ('FAILED','REVERSED') THEN
        IF v_order.status = 'AWAITING_PAYMENT' THEN
            -- Failed before any funds reached the provider.
            PERFORM withdrawals.end_unfunded_order(p_order, 'FAILED', 'PROVIDER_FAILED');
            RETURN 'FAILED';
        END IF;
        -- Failed after funding: the provider returns funded stablecoins to the
        -- refund address (the customer's own custodial address); the deposit
        -- pipeline credits them and the refund case tracks them. An on-ramp's
        -- customer paid NGN to the provider, which alone can return it.
        UPDATE payments.payment_orders o SET status = 'FAILED',
            status_reason = CASE WHEN o.operation_type = 'ONRAMP' THEN 'PROVIDER_FAILED_AFTER_PAYMENT'
                                 ELSE 'PROVIDER_FAILED_REFUND_EXPECTED' END,
            completed_at = clock_timestamp()
        WHERE o.id = p_order;
        UPDATE payments.developer_fees f SET status = 'NOT_EARNED', status_reason = 'PROVIDER_FAILED',
            updated_at = clock_timestamp()
        WHERE f.order_id = p_order AND f.status = 'AUTHORIZED';
        IF v_order.operation_type <> 'ONRAMP' THEN
            PERFORM withdrawals.open_refund(p_order, v_status, p_sha256);
        END IF;
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_FAILED');
        PERFORM withdrawals.order_audit('SYSTEM', NULL, 'PAYMENT_FAILED', p_order, 'PROVIDER_FAILED',
            jsonb_build_object('provider_status', v_status, 'evidence_sha256', encode(p_sha256, 'hex')));
        RETURN 'FAILED';
    ELSIF v_status = 'PROCESSING' AND v_order.status = 'AWAITING_PAYMENT' THEN
        UPDATE payments.payment_orders o SET status = 'PROCESSING', status_reason = 'PAYMENT_RECEIVED',
            check_attempts = 0, next_check_at = clock_timestamp() + interval '20 seconds'
        WHERE o.id = p_order;
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_PROCESSING');
        RETURN 'PROCESSING';
    ELSIF v_status = 'AWAITING_DEPOSIT' AND v_order.status = 'AWAITING_PAYMENT'
          AND v_order.instructions_expire_at < clock_timestamp() - interval '30 minutes' THEN
        -- The customer may still pay late: the provider record is watched
        -- for a week, and a late payment is recorded, never completed here.
        UPDATE payments.payment_orders o SET status = 'EXPIRED', status_reason = 'PAYMENT_NOT_RECEIVED',
            completed_at = clock_timestamp(), watch_until = clock_timestamp() + interval '7 days',
            next_check_at = clock_timestamp() + interval '1 hour'
        WHERE o.id = p_order;
        UPDATE payments.developer_fees f SET status = 'NOT_EARNED', status_reason = 'PAYMENT_NOT_RECEIVED',
            updated_at = clock_timestamp()
        WHERE f.order_id = p_order AND f.status = 'AUTHORIZED';
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_EXPIRED');
        RETURN 'EXPIRED';
    ELSIF v_status NOT IN ('AWAITING_DEPOSIT','PROCESSING','SCHEDULED') THEN
        UPDATE payments.payment_orders o SET status = 'UNDER_REVIEW', status_reason = 'PROVIDER_STATE_UNEXPECTED'
        WHERE o.id = p_order;
        PERFORM withdrawals.order_publish(p_order, 'PAYMENT_UNDER_REVIEW');
        RETURN 'UNDER_REVIEW';
    END IF;
    RETURN v_order.status;
END;
$$;

-- Payment history recovery: the page to read, if a pass is due.
CREATE FUNCTION withdrawals.payment_history_target() RETURNS TABLE(provider_code text, page integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_provider uuid := withdrawals.payment_provider();
    v_environment text := integrations.declared_environment();
BEGIN
    IF v_provider IS NULL OR v_environment IS NULL
       OR NOT EXISTS (SELECT 1 FROM payments.payment_orders o WHERE o.environment = v_environment) THEN
        RETURN;
    END IF;
    INSERT INTO payments.payment_history_cursors(provider_id, environment) VALUES (v_provider, v_environment)
    ON CONFLICT DO NOTHING;
    RETURN QUERY SELECT p.provider_code, c.next_page FROM payments.payment_history_cursors c
    JOIN integrations.providers p ON p.id = c.provider_id
    WHERE c.provider_id = v_provider AND c.environment = v_environment AND c.next_attempt_at <= clock_timestamp();
END;
$$;

-- Records one history page: each DEYPAY reference on it that belongs to an
-- unfinished order (or one finished within a day) is looked up now. The
-- checkpoint advances only from the page it expects.
CREATE FUNCTION withdrawals.record_payment_history_page(p_page integer, p_references text[], p_more boolean,
    p_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_cursor payments.payment_history_cursors%ROWTYPE;
BEGIN
    IF p_page IS NULL OR p_more IS NULL OR p_sha256 IS NULL OR length(p_sha256) <> 32 OR p_references IS NULL THEN
        RAISE EXCEPTION 'invalid history page' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_cursor FROM payments.payment_history_cursors c
    WHERE c.provider_id = withdrawals.payment_provider() AND c.environment = integrations.declared_environment()
    FOR UPDATE;
    IF NOT FOUND OR v_cursor.next_page <> p_page THEN
        RETURN 'STALE';
    END IF;
    UPDATE payments.payment_orders o SET next_check_at = clock_timestamp()
    WHERE o.provider_reference::text = ANY (SELECT lower(r) FROM unnest(p_references) r)
      AND (o.status IN ('INITIATION_UNKNOWN','AWAITING_PAYMENT','PROCESSING')
           OR (o.status = 'UNDER_REVIEW' AND o.status_reason = 'INITIATION_UNRESOLVED')
           OR o.watch_until IS NOT NULL);
    IF p_more AND p_page < 2000 THEN
        UPDATE payments.payment_history_cursors c SET next_page = p_page + 1,
            pass_started_at = coalesce(c.pass_started_at, clock_timestamp()), failures = 0,
            last_evidence_sha256 = p_sha256, next_attempt_at = clock_timestamp()
        WHERE c.provider_id = v_cursor.provider_id AND c.environment = v_cursor.environment;
        RETURN 'CONTINUE';
    END IF;
    UPDATE payments.payment_history_cursors c SET next_page = 1, pass_started_at = NULL,
        last_complete_at = clock_timestamp(), failures = 0, last_evidence_sha256 = p_sha256,
        next_attempt_at = clock_timestamp() + interval '15 minutes'
    WHERE c.provider_id = v_cursor.provider_id AND c.environment = v_cursor.environment;
    RETURN 'COMPLETE';
END;
$$;

CREATE FUNCTION withdrawals.record_payment_history_failure(p_page integer) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    UPDATE payments.payment_history_cursors c SET failures = c.failures + 1,
        next_attempt_at = clock_timestamp() + make_interval(secs => least(60 * (1 << least(c.failures, 6)), 3600))
    WHERE c.provider_id = withdrawals.payment_provider() AND c.environment = integrations.declared_environment()
      AND c.next_page = p_page;
$$;

---------------------------------------------------------------------------
-- Delivered stablecoins are credited only by the deposit pipeline
---------------------------------------------------------------------------
ALTER TABLE payments.deposit_recovery_hints DROP CONSTRAINT deposit_recovery_hints_source_check;
ALTER TABLE payments.deposit_recovery_hints ADD CONSTRAINT deposit_recovery_hints_source_check
    CHECK (source IN ('PROVIDER_HISTORY','INTERNAL_TRANSFER','PAYMENT_ORDER'));

CREATE OR REPLACE FUNCTION deposits.request_chain_recovery(p_network uuid, p_tx_hash text, p_recipient text,
    p_source text, p_withdrawal uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_family text;
    v_tx text;
    v_recipient text;
BEGIN
    IF p_source IS NULL OR p_source NOT IN ('PROVIDER_HISTORY','INTERNAL_TRANSFER','PAYMENT_ORDER') THEN
        RAISE EXCEPTION 'invalid recovery source' USING ERRCODE = 'DP001';
    END IF;
    SELECT n.chain_family INTO v_family FROM wallets.networks n WHERE n.id = p_network;
    v_tx := deposits.canonical_tx_hash(v_family, p_tx_hash);
    v_recipient := wallets.canonical_address(v_family, p_recipient);
    IF v_family IS NULL OR v_tx IS NULL OR v_recipient IS NULL THEN
        RETURN 'INVALID';
    END IF;
    IF EXISTS (SELECT 1 FROM payments.deposits d WHERE d.network_id = p_network AND d.blockchain_tx_hash = v_tx
               AND d.recipient_address = v_recipient AND d.transfer_index IS NOT NULL) THEN
        RETURN 'KNOWN';
    END IF;
    INSERT INTO payments.deposit_recovery_hints(network_id, tx_hash, recipient_address, source, withdrawal_id)
    VALUES (p_network, v_tx, v_recipient, p_source, p_withdrawal)
    ON CONFLICT (network_id, tx_hash, recipient_address) DO NOTHING;
    IF NOT FOUND THEN
        RETURN 'KNOWN';
    END IF;
    RETURN 'QUEUED';
END;
$$;

---------------------------------------------------------------------------
-- Execution-cost recovery for every custodial transfer (decision 7)
---------------------------------------------------------------------------
-- A transfer reserves at most its quoted execution cost (network_fee_minor).
-- At settlement the customer is charged the provider's actual token cost up
-- to that maximum (charged_network_fee_minor, which leaves custody with the
-- amount); the unused remainder returns to the customer; a cost above the
-- maximum is DEYPAY's expense (5100), paid from the transfer's service fee
-- (1170) first. The execution cost is never revenue.
ALTER TABLE payments.withdrawals
    ADD COLUMN charged_network_fee_minor numeric CHECK (charged_network_fee_minor IS NULL
        OR (charged_network_fee_minor >= 0 AND charged_network_fee_minor = trunc(charged_network_fee_minor)
            AND charged_network_fee_minor <= network_fee_minor)),
    ADD COLUMN cost_release_journal_id uuid UNIQUE REFERENCES ledger.journals;

---------------------------------------------------------------------------
-- Developer fee accounting (deypay_ledger_owner)
---------------------------------------------------------------------------
-- 1180 holds developer fees the provider reported as paid (earned) until
-- the receipt in the company revenue wallet is final on chain; collection
-- moves them into treasury (1150). Both are kept per revenue instance
-- (`revenue.<provider>.<network>`); revenue accounts use `primary`.
INSERT INTO ledger.chart_accounts
    (code, name, account_type, normal_balance, negative_allowed, customer_role, asset_symbols, reconciliation_role)
VALUES ('1180','Developer Fees Pending Settlement','ASSET','DEBIT',false,NULL,'{USDC,USDT}',NULL);

INSERT INTO audit.admin_permissions(permission_code, description) VALUES
    ('REVENUE_VIEW', 'View revenue, developer fee and execution-cost reports')
ON CONFLICT (permission_code) DO NOTHING;

CREATE FUNCTION ledger.revenue_accounts(p_asset uuid, p_instance text, p_revenue_chart text)
RETURNS TABLE(treasury_account uuid, pending_account uuid, revenue_account uuid)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT (SELECT a.id FROM ledger.accounts a WHERE a.owner_type = 'PLATFORM' AND a.asset_id = p_asset
              AND a.chart_code = '1150' AND a.instance_key = p_instance AND a.status = 'OPEN'),
           (SELECT a.id FROM ledger.accounts a WHERE a.owner_type = 'PLATFORM' AND a.asset_id = p_asset
              AND a.chart_code = '1180' AND a.instance_key = p_instance AND a.status = 'OPEN'),
           (SELECT a.id FROM ledger.accounts a WHERE a.owner_type = 'PLATFORM' AND a.asset_id = p_asset
              AND p_revenue_chart IN ('4120','4130') AND a.chart_code = p_revenue_chart
              AND a.instance_key = 'primary' AND a.status = 'OPEN');
$$;

-- Earned: Dr 1180 / Cr 4120 (on-ramp) or 4130 (off-ramp, Pay Anyone).
CREATE FUNCTION ledger.recognize_developer_fee(p_economic_key text, p_asset uuid, p_instance text, p_amount text,
    p_revenue_chart text, p_transaction uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_accounts record;
    v_posted record;
BEGIN
    IF p_revenue_chart IS NULL OR p_revenue_chart NOT IN ('4120','4130') THEN
        RAISE EXCEPTION 'developer fees are on-ramp or bank payment revenue' USING ERRCODE = 'LE006';
    END IF;
    SELECT * INTO v_accounts FROM ledger.revenue_accounts(p_asset, p_instance, p_revenue_chart);
    IF v_accounts.pending_account IS NULL OR v_accounts.revenue_account IS NULL THEN
        RAISE EXCEPTION 'the pending settlement and revenue accounts must be open' USING ERRCODE = 'LE008';
    END IF;
    SELECT * INTO v_posted FROM ledger.post_journal('DEVELOPER_FEE_EARNED', p_economic_key, 'DEVELOPER_FEE_EARNED',
        p_transaction, ARRAY[v_accounts.pending_account, v_accounts.revenue_account], ARRAY[p_asset, p_asset],
        ARRAY['DEBIT','CREDIT'], ARRAY[p_amount, p_amount],
        'Developer fee reported paid by the provider, pending settlement evidence', 'SYSTEM', NULL, NULL);
    RETURN v_posted.journal_id;
END;
$$;

-- Collected: Dr 1150 / Cr 1180, on a chain-final receipt bound to the payment.
CREATE FUNCTION ledger.collect_developer_fee(p_economic_key text, p_asset uuid, p_instance text, p_amount text,
    p_transaction uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_accounts record;
    v_posted record;
BEGIN
    SELECT * INTO v_accounts FROM ledger.revenue_accounts(p_asset, p_instance, '4130');
    IF v_accounts.pending_account IS NULL OR v_accounts.treasury_account IS NULL THEN
        RAISE EXCEPTION 'the treasury and pending settlement accounts must be open' USING ERRCODE = 'LE008';
    END IF;
    SELECT * INTO v_posted FROM ledger.post_journal('DEVELOPER_FEE_COLLECTED', p_economic_key,
        'DEVELOPER_FEE_COLLECTED', p_transaction, ARRAY[v_accounts.treasury_account, v_accounts.pending_account],
        ARRAY[p_asset, p_asset], ARRAY['DEBIT','CREDIT'], ARRAY[p_amount, p_amount],
        'Developer fee received in the company revenue wallet, final on chain', 'SYSTEM', NULL, NULL);
    RETURN v_posted.journal_id;
END;
$$;

---------------------------------------------------------------------------
-- Revenue receipts: binding and collection
---------------------------------------------------------------------------
-- Collects a matched fee once its receipt is final on chain.
CREATE FUNCTION withdrawals.settle_revenue(p_receipt uuid) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_receipt payments.revenue_receipts%ROWTYPE;
    v_fee payments.developer_fees%ROWTYPE;
    v_instance text;
    v_transaction uuid;
    v_journal uuid;
BEGIN
    SELECT * INTO v_receipt FROM payments.revenue_receipts r WHERE r.id = p_receipt FOR UPDATE;
    IF NOT FOUND OR v_receipt.match_status <> 'MATCHED' OR v_receipt.chain_status <> 'CONFIRMED' THEN
        RETURN 'WAITING';
    END IF;
    SELECT * INTO v_fee FROM payments.developer_fees f WHERE f.id = v_receipt.developer_fee_id FOR UPDATE;
    IF v_fee.status = 'COLLECTED' THEN
        RETURN 'COLLECTED';
    END IF;
    IF v_fee.status <> 'EARNED' THEN
        RETURN 'WAITING';
    END IF;
    IF v_receipt.amount_minor <> v_fee.earned_minor THEN
        UPDATE payments.developer_fees f SET status = 'UNDER_REVIEW', status_reason = 'RECEIPT_AMOUNT_DIFFERS',
            updated_at = clock_timestamp()
        WHERE f.id = v_fee.id;
        RETURN 'UNDER_REVIEW';
    END IF;
    SELECT 'revenue.' || lower(p.provider_code) || '.' || n.code, o.transaction_id INTO v_instance, v_transaction
    FROM payments.payment_orders o JOIN integrations.providers p ON p.id = o.provider_id,
         wallets.networks n
    WHERE o.id = v_fee.order_id AND n.id = v_receipt.network_id;
    BEGIN
        v_journal := ledger.collect_developer_fee('developer-fee-collected:' || v_fee.id::text, v_fee.asset_id,
            v_instance, v_fee.earned_minor::text, v_transaction);
    EXCEPTION WHEN SQLSTATE 'LE008' OR SQLSTATE 'LE002' OR SQLSTATE 'LE003' THEN
        RETURN 'ACCOUNTS_NOT_OPEN';
    END;
    UPDATE payments.developer_fees f SET status = 'COLLECTED', collected_journal_id = v_journal,
        collected_at = clock_timestamp(), updated_at = clock_timestamp()
    WHERE f.id = v_fee.id;
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('SYSTEM', NULL, 'DEVELOPER_FEE_COLLECTED', 'DEVELOPER_FEE', v_fee.id,
        jsonb_build_object('receipt_id', v_receipt.id, 'journal_id', v_journal, 'tx_hash', v_receipt.tx_hash));
    RETURN 'COLLECTED';
END;
$$;

-- Binds an unmatched receipt to the earned fee of the payment it belongs to:
-- the same route and recipient address, and the payment's own transaction
-- hash or DEYPAY reference. An amount alone never binds, and neither does
-- an order: a receipt more than one payment could claim is held AMBIGUOUS
-- for reconciliation. A fee the payment never earned (failed, expired,
-- refunded) is never a candidate, so it is never collected.
CREATE FUNCTION withdrawals.bind_receipt(p_receipt uuid) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_receipt payments.revenue_receipts%ROWTYPE;
    v_fees uuid[];
    v_fee uuid;
BEGIN
    SELECT * INTO v_receipt FROM payments.revenue_receipts r WHERE r.id = p_receipt FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'UNKNOWN';
    END IF;
    IF v_receipt.match_status = 'AMBIGUOUS' THEN
        RETURN 'AMBIGUOUS';
    END IF;
    IF v_receipt.match_status = 'UNMATCHED' THEN
        SELECT array_agg(f.id ORDER BY f.id) INTO v_fees FROM payments.developer_fees f
        JOIN payments.payment_orders o ON o.id = f.order_id
        WHERE f.asset_network_id = v_receipt.asset_network_id AND f.recipient_address = v_receipt.recipient_address
          AND f.status IN ('EARNED','UNDER_REVIEW')
          AND NOT EXISTS (SELECT 1 FROM payments.revenue_receipts x WHERE x.developer_fee_id = f.id)
          AND (o.provider_hash = v_receipt.tx_hash
               OR (v_receipt.provider_reference IS NOT NULL
                   AND o.provider_reference::text = lower(v_receipt.provider_reference)));
        IF coalesce(cardinality(v_fees), 0) = 0 THEN
            RETURN 'UNMATCHED';
        ELSIF cardinality(v_fees) > 1 THEN
            UPDATE payments.revenue_receipts r SET match_status = 'AMBIGUOUS' WHERE r.id = p_receipt;
            RETURN 'AMBIGUOUS';
        END IF;
        SELECT f.id INTO v_fee FROM payments.developer_fees f WHERE f.id = v_fees[1] FOR UPDATE;
        UPDATE payments.revenue_receipts r SET match_status = 'MATCHED', developer_fee_id = v_fee WHERE r.id = p_receipt;
    END IF;
    RETURN withdrawals.settle_revenue(p_receipt);
END;
$$;

-- A newly earned fee looks for a receipt already observed. More than one
-- candidate receipt holds them all for reconciliation.
CREATE FUNCTION withdrawals.match_revenue(p_fee uuid) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_receipts uuid[];
BEGIN
    SELECT array_agg(r.id ORDER BY r.id) INTO v_receipts FROM payments.revenue_receipts r
    JOIN payments.developer_fees f ON f.id = p_fee
    JOIN payments.payment_orders o ON o.id = f.order_id
    WHERE r.match_status = 'UNMATCHED' AND r.asset_network_id = f.asset_network_id
      AND r.recipient_address = f.recipient_address
      AND (r.tx_hash = o.provider_hash
           OR (r.provider_reference IS NOT NULL AND lower(r.provider_reference) = o.provider_reference::text));
    IF coalesce(cardinality(v_receipts), 0) = 0 THEN
        RETURN 'UNMATCHED';
    ELSIF cardinality(v_receipts) > 1 THEN
        UPDATE payments.revenue_receipts r SET match_status = 'AMBIGUOUS' WHERE r.id = ANY (v_receipts);
        RETURN 'AMBIGUOUS';
    END IF;
    RETURN withdrawals.bind_receipt(v_receipts[1]);
END;
$$;

---------------------------------------------------------------------------
-- Executor: the company revenue wallet (read-only provider calls)
---------------------------------------------------------------------------
-- What is due for the current revenue wallet: VERIFY (GET /wallet/{id},
-- every 12 hours), BALANCE (GET /wallet/{id}/balance, every 10 minutes) and
-- HISTORY (GET /wallet/{id}/transactions, page 1 every 5 minutes).
CREATE FUNCTION withdrawals.revenue_wallet_work()
RETURNS TABLE(revenue_wallet_id uuid, external_wallet_id text, verify_due boolean, balance_due boolean,
    history_due boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT w.id, w.external_wallet_id,
           w.verified_at IS NULL OR w.verified_at < clock_timestamp() - interval '12 hours'
               OR w.verification_status <> 'VERIFIED',
           w.verification_status = 'VERIFIED' AND coalesce((SELECT max(o.observed_at)
               FROM payments.revenue_balance_observations o WHERE o.revenue_wallet_id = w.id), '-infinity')
               < clock_timestamp() - interval '10 minutes',
           w.verification_status = 'VERIFIED'
               AND coalesce(w.history_checked_at, '-infinity') < clock_timestamp() - interval '5 minutes'
    FROM payments.revenue_wallets w
    WHERE w.retired_at IS NULL AND w.provider_id = withdrawals.payment_provider()
      AND w.environment = integrations.declared_environment();
$$;

-- The provider's own record of the wallet: its addresses keyed by provider
-- network code. VERIFIED only when every current recipient address is one
-- the wallet reports on that recipient's network.
CREATE FUNCTION withdrawals.record_revenue_wallet(p_wallet uuid, p_external_wallet_id text, p_addresses jsonb,
    p_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_wallet payments.revenue_wallets%ROWTYPE;
    v_status text;
    v_normalized jsonb;
BEGIN
    IF p_addresses IS NULL OR jsonb_typeof(p_addresses) <> 'object' OR p_sha256 IS NULL OR length(p_sha256) <> 32 THEN
        RAISE EXCEPTION 'invalid wallet record' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_wallet FROM payments.revenue_wallets w WHERE w.id = p_wallet AND w.retired_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'UNKNOWN';
    END IF;
    SELECT coalesce(jsonb_object_agg(upper(e.key), e.value), '{}'::jsonb) INTO v_normalized
    FROM jsonb_each_text(p_addresses) e
    WHERE e.key ~ '^[A-Za-z0-9_-]{1,32}$' AND e.value ~ '^[!-~]{1,128}$';
    v_status := CASE
        WHEN p_external_wallet_id IS DISTINCT FROM v_wallet.external_wallet_id THEN 'MISMATCH'
        WHEN NOT EXISTS (SELECT 1 FROM payments.revenue_recipients r WHERE r.revenue_wallet_id = p_wallet
                         AND r.retired_at IS NULL) THEN 'MISMATCH'
        WHEN EXISTS (SELECT 1 FROM payments.revenue_recipients r
                     JOIN wallets.asset_networks an ON an.id = r.asset_network_id
                     LEFT JOIN integrations.provider_networks pn ON pn.network_id = an.network_id
                          AND pn.provider_id = v_wallet.provider_id AND pn.retired_at IS NULL
                     WHERE r.revenue_wallet_id = p_wallet AND r.retired_at IS NULL
                       AND (pn.id IS NULL OR v_normalized ->> upper(pn.provider_network_code) IS DISTINCT FROM r.address))
            THEN 'MISMATCH'
        ELSE 'VERIFIED' END;
    UPDATE payments.revenue_wallets w SET verification_status = v_status, reported_addresses = v_normalized,
        verification_sha256 = p_sha256, verified_at = clock_timestamp()
    WHERE w.id = p_wallet;
    IF v_status IS DISTINCT FROM v_wallet.verification_status THEN
        INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
        VALUES ('SYSTEM', NULL, 'REVENUE_WALLET_' || v_status, 'REVENUE_WALLET', p_wallet, NULL,
            jsonb_build_object('evidence_sha256', encode(p_sha256, 'hex')));
    END IF;
    RETURN v_status;
END;
$$;

-- Provider-reported balances [{asset, amount}] (provider asset code, decimal
-- text), kept for reconciliation against 1150; never posted.
CREATE FUNCTION withdrawals.record_revenue_balances(p_wallet uuid, p_balances jsonb, p_sha256 bytea) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_wallet payments.revenue_wallets%ROWTYPE;
    v_count integer;
BEGIN
    IF p_balances IS NULL OR jsonb_typeof(p_balances) <> 'array' OR p_sha256 IS NULL OR length(p_sha256) <> 32 THEN
        RAISE EXCEPTION 'invalid balances' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_wallet FROM payments.revenue_wallets w WHERE w.id = p_wallet AND w.retired_at IS NULL;
    IF NOT FOUND THEN
        RETURN 0;
    END IF;
    INSERT INTO payments.revenue_balance_observations(revenue_wallet_id, asset_network_id, balance_minor,
        evidence_sha256)
    SELECT p_wallet, m.asset_network_id,
           withdrawals.decimal_minor(e ->> 'amount', a.accounting_precision, 'FLOOR'), p_sha256
    FROM jsonb_array_elements(p_balances) e
    JOIN integrations.provider_assets m ON m.provider_id = v_wallet.provider_id
         AND m.environment = v_wallet.environment AND m.provider_asset_code = lower(e ->> 'asset')
         AND m.status = 'CATALOG_VERIFIED'
    JOIN wallets.asset_networks an ON an.id = m.asset_network_id
    JOIN wallets.assets a ON a.id = an.asset_id
    WHERE EXISTS (SELECT 1 FROM payments.revenue_recipients r WHERE r.revenue_wallet_id = p_wallet
                  AND r.asset_network_id = m.asset_network_id AND r.retired_at IS NULL)
      AND withdrawals.decimal_minor(e ->> 'amount', a.accounting_precision, 'FLOOR') IS NOT NULL;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$;

-- Incoming transfers from the wallet's history [{asset, hash, amount,
-- address, reference}]. Each is kept once, verified on chain by the chain
-- lane, and bound to a fee only by hash or reference. Revenue receipts never
-- enter deposit crediting: the revenue addresses are not customer addresses
-- (enforced both ways by triggers).
CREATE FUNCTION withdrawals.record_revenue_receipts(p_wallet uuid, p_receipts jsonb, p_sha256 bytea) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_wallet payments.revenue_wallets%ROWTYPE;
    v_item jsonb;
    v_route record;
    v_hash text;
    v_amount numeric;
    v_id uuid;
    v_count integer := 0;
BEGIN
    IF p_receipts IS NULL OR jsonb_typeof(p_receipts) <> 'array' OR p_sha256 IS NULL OR length(p_sha256) <> 32 THEN
        RAISE EXCEPTION 'invalid receipts' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_wallet FROM payments.revenue_wallets w WHERE w.id = p_wallet AND w.retired_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 0;
    END IF;
    FOR v_item IN SELECT e FROM jsonb_array_elements(p_receipts) e LOOP
        SELECT r.asset_network_id, r.address, an.network_id, n.chain_family, a.accounting_precision INTO v_route
        FROM integrations.provider_assets m
        JOIN payments.revenue_recipients r ON r.asset_network_id = m.asset_network_id AND r.revenue_wallet_id = p_wallet
             AND r.retired_at IS NULL
        JOIN wallets.asset_networks an ON an.id = m.asset_network_id
        JOIN wallets.networks n ON n.id = an.network_id
        JOIN wallets.assets a ON a.id = an.asset_id
        WHERE m.provider_id = v_wallet.provider_id AND m.environment = v_wallet.environment
          AND m.provider_asset_code = lower(v_item ->> 'asset') AND m.status = 'CATALOG_VERIFIED';
        IF NOT FOUND THEN
            CONTINUE;
        END IF;
        v_hash := deposits.canonical_tx_hash(v_route.chain_family, v_item ->> 'hash');
        v_amount := withdrawals.decimal_minor(v_item ->> 'amount', v_route.accounting_precision, 'EXACT');
        IF v_hash IS NULL OR v_amount IS NULL OR v_amount <= 0
           OR (v_item ? 'address' AND wallets.canonical_address(v_route.chain_family, v_item ->> 'address')
                                       IS DISTINCT FROM v_route.address) THEN
            CONTINUE;
        END IF;
        INSERT INTO payments.revenue_receipts(revenue_wallet_id, asset_network_id, network_id, recipient_address,
            tx_hash, provider_reference, amount_minor, evidence_sha256)
        VALUES (p_wallet, v_route.asset_network_id, v_route.network_id, v_route.address, v_hash,
            CASE WHEN (v_item ->> 'reference') ~ '^[!-~]{1,128}$' THEN v_item ->> 'reference' END, v_amount, p_sha256)
        ON CONFLICT (network_id, tx_hash, recipient_address, amount_minor) DO NOTHING
        RETURNING id INTO v_id;
        IF v_id IS NOT NULL THEN
            v_count := v_count + 1;
            PERFORM withdrawals.bind_receipt(v_id);
        END IF;
        v_id := NULL;
    END LOOP;
    UPDATE payments.revenue_wallets w SET history_checked_at = clock_timestamp() WHERE w.id = p_wallet;
    RETURN v_count;
END;
$$;

---------------------------------------------------------------------------
-- Chain lane: revenue receipts are final only on chain evidence
---------------------------------------------------------------------------
CREATE FUNCTION withdrawals.revenue_chain_work(p_limit integer)
RETURNS TABLE(receipt_id uuid, network_code text, chain_family text, tx_hash text, recipient text,
    token_contract text, amount_base_units text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT r.id, n.code, n.chain_family, r.tx_hash, r.recipient_address, an.token_contract::text,
           withdrawals.base_units(r.amount_minor, a.accounting_precision, an.token_decimals)::text
    FROM payments.revenue_receipts r
    JOIN wallets.asset_networks an ON an.id = r.asset_network_id
    JOIN wallets.networks n ON n.id = r.network_id
    JOIN wallets.assets a ON a.id = an.asset_id
    WHERE r.chain_status = 'PENDING' AND r.next_check_at <= clock_timestamp()
    ORDER BY r.next_check_at, r.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 100);
$$;

-- CONFIRMED (a final transfer of exactly the amount to the recipient),
-- PENDING / NOT_FOUND (retried with back-off), MISMATCH or FAILED (held for
-- reconciliation; never collected).
CREATE FUNCTION withdrawals.record_revenue_chain_result(p_receipt uuid, p_result text, p_transfer_index text,
    p_block_reference text, p_evidence_reference text, p_evidence_sha256 bytea) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_receipt payments.revenue_receipts%ROWTYPE;
    v_family text;
    v_index text;
BEGIN
    IF p_result IS NULL OR p_result NOT IN ('CONFIRMED','PENDING','NOT_FOUND','MISMATCH','FAILED')
       OR p_evidence_reference IS NULL OR NOT withdrawals.printable(p_evidence_reference, 512)
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32 THEN
        RAISE EXCEPTION 'invalid chain result' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_receipt FROM payments.revenue_receipts r WHERE r.id = p_receipt FOR UPDATE;
    IF NOT FOUND OR v_receipt.chain_status <> 'PENDING' THEN
        RETURN coalesce(v_receipt.chain_status, 'UNKNOWN');
    END IF;
    IF p_result IN ('PENDING','NOT_FOUND') THEN
        IF p_result = 'NOT_FOUND' AND v_receipt.observed_at < clock_timestamp() - interval '1 day' THEN
            UPDATE payments.revenue_receipts r SET chain_status = 'FAILED', chain_evidence_reference = p_evidence_reference,
                chain_evidence_sha256 = p_evidence_sha256
            WHERE r.id = p_receipt;
            RETURN 'FAILED';
        END IF;
        UPDATE payments.revenue_receipts r SET check_attempts = r.check_attempts + 1,
            next_check_at = clock_timestamp() + make_interval(secs => least(30 * (1 << least(r.check_attempts, 6)), 1800))
        WHERE r.id = p_receipt;
        RETURN 'PENDING';
    END IF;
    IF p_result <> 'CONFIRMED' THEN
        UPDATE payments.revenue_receipts r SET chain_status = p_result, chain_evidence_reference = p_evidence_reference,
            chain_evidence_sha256 = p_evidence_sha256
        WHERE r.id = p_receipt;
        RETURN p_result;
    END IF;
    SELECT n.chain_family INTO v_family FROM wallets.networks n WHERE n.id = v_receipt.network_id;
    v_index := withdrawals.canonical_transfer_index(v_family, p_transfer_index);
    IF v_index IS NULL OR p_block_reference IS NULL OR NOT withdrawals.printable(p_block_reference, 128) THEN
        RAISE EXCEPTION 'a confirmed transfer needs its index and block' USING ERRCODE = 'PY001';
    END IF;
    UPDATE payments.revenue_receipts r SET chain_status = 'CONFIRMED', transfer_index = v_index,
        block_reference = p_block_reference, chain_evidence_reference = p_evidence_reference,
        chain_evidence_sha256 = p_evidence_sha256, verified_at = clock_timestamp()
    WHERE r.id = p_receipt;
    PERFORM withdrawals.settle_revenue(p_receipt);
    RETURN 'CONFIRMED';
END;
$$;

---------------------------------------------------------------------------
-- Operators: payment cases (deypay_ledger_controller, as the operator bound
-- to the login; dual control). The records behind the Batch 5 console; no
-- endpoint exposes them and nothing here credits a customer.
---------------------------------------------------------------------------
-- The state a payment case is in, as a resolution sees it.
CREATE FUNCTION withdrawals.payment_case_state(p_order uuid, p_refund uuid, p_late_record uuid) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT concat_ws('|', o.status, coalesce(o.status_reason, '-'), coalesce(r.status, '-'),
                     coalesce(r.credited_minor::text, '-'), coalesce(l.status, '-'))
    FROM payments.payment_orders o
    LEFT JOIN payments.payment_refunds r ON r.id = p_refund AND r.order_id = o.id
    LEFT JOIN payments.payment_late_records l ON l.id = p_late_record AND l.order_id = o.id
    WHERE o.id = p_order;
$$;

-- Held orders, settling orders, open refunds and late provider records, oldest first.
CREATE FUNCTION withdrawals.payment_review_queue(p_actor uuid)
RETURNS TABLE(case_type text, order_id uuid, refund_id uuid, late_record_id uuid, reference text, customer_id uuid,
    operation_type text, order_status text, case_status text, status_reason text, provider_status text,
    expected_minor text, credited_minor text, transaction_hash text, opened_at timestamptz, open_resolution uuid)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
BEGIN
    PERFORM ledger.authenticated_operator(p_actor, 'WITHDRAWAL_REVIEW_REQUEST');
    RETURN QUERY
    SELECT x.* FROM (
        SELECT 'ORDER'::text, o.id, NULL::uuid, NULL::uuid, t.public_reference, o.user_id, o.operation_type,
               o.status, o.status, o.status_reason, o.provider_status, NULL::text, NULL::text, o.provider_hash,
               coalesce(o.provider_completed_at, o.created_at),
               (SELECT z.id FROM payments.payment_resolutions z WHERE z.order_id = o.id AND z.status = 'OPEN')
        FROM payments.payment_orders o JOIN payments.transactions t ON t.id = o.transaction_id
        WHERE o.status IN ('UNDER_REVIEW','INITIATION_UNKNOWN','SETTLING')
        UNION ALL
        SELECT 'REFUND', r.order_id, r.id, NULL, t.public_reference, r.user_id, o.operation_type, o.status, r.status,
               r.status_reason, r.provider_status, r.expected_minor::text, r.credited_minor::text, NULL, r.created_at,
               (SELECT z.id FROM payments.payment_resolutions z WHERE z.order_id = o.id AND z.status = 'OPEN')
        FROM payments.payment_refunds r JOIN payments.payment_orders o ON o.id = r.order_id
        JOIN payments.transactions t ON t.id = o.transaction_id
        WHERE r.status NOT IN ('CREDITED','RESOLVED')
        UNION ALL
        SELECT 'LATE_RECORD', l.order_id, NULL, l.id, t.public_reference, o.user_id, o.operation_type, o.status,
               l.status, l.order_status, l.provider_status, NULL, NULL, l.provider_hash, l.observed_at,
               (SELECT z.id FROM payments.payment_resolutions z WHERE z.order_id = o.id AND z.status = 'OPEN')
        FROM payments.payment_late_records l JOIN payments.payment_orders o ON o.id = l.order_id
        JOIN payments.transactions t ON t.id = o.transaction_id
        WHERE l.status = 'OPEN'
    ) AS x(case_type, order_id, refund_id, late_record_id, reference, customer_id, operation_type, order_status,
           case_status, status_reason, provider_status, expected_minor, credited_minor, transaction_hash, opened_at,
           open_resolution)
    ORDER BY x.opened_at, x.order_id;
END;
$$;

-- Proposes a resolution of a payment case with its evidence; a second
-- operator must approve it within an hour (see payments.payment_resolutions).
CREATE FUNCTION withdrawals.request_payment_resolution(p_order uuid, p_resolution text, p_refund uuid,
    p_late_record uuid, p_deposit uuid, p_outcome text, p_evidence_reference text, p_evidence_sha256 bytea,
    p_reason text, p_actor uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_actor uuid := ledger.authenticated_operator(p_actor, 'WITHDRAWAL_REVIEW_REQUEST');
    v_order payments.payment_orders%ROWTYPE;
    v_refund payments.payment_refunds%ROWTYPE;
    v_late payments.payment_late_records%ROWTYPE;
    v_destination uuid;
    v_deposit_user uuid;
    v_deposit_network uuid;
    v_deposit_address text;
    v_deposit_status text;
    v_deposit_seen timestamptz;
    v_deposit_free boolean;
    v_applies boolean;
    v_id uuid;
BEGIN
    IF p_reason IS NULL OR NOT withdrawals.printable(p_reason, 1000)
       OR p_evidence_reference IS NULL OR NOT withdrawals.printable(p_evidence_reference, 512)
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32 OR p_resolution IS NULL
       OR (p_outcome IS NOT NULL AND p_outcome NOT IN ('SHORTFALL_ACCEPTED','DISCREPANCY_EXPLAINED')) THEN
        RAISE EXCEPTION 'a resolution, its evidence and a reason are required' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_order FROM payments.payment_orders o WHERE o.id = p_order FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown payment' USING ERRCODE = 'PY013';
    END IF;
    SELECT q.destination_asset_network_id INTO v_destination FROM payments.payment_quotes q
    WHERE q.id = v_order.quote_id;
    IF p_refund IS NOT NULL THEN
        SELECT * INTO v_refund FROM payments.payment_refunds r WHERE r.id = p_refund AND r.order_id = p_order
        FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'unknown refund' USING ERRCODE = 'PY013';
        END IF;
    END IF;
    IF p_late_record IS NOT NULL THEN
        SELECT * INTO v_late FROM payments.payment_late_records l WHERE l.id = p_late_record AND l.order_id = p_order
        FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'unknown late record' USING ERRCODE = 'PY013';
        END IF;
    END IF;
    IF p_deposit IS NOT NULL THEN
        SELECT d.user_id, d.asset_network_id, d.recipient_address, d.status::text, d.detected_at,
               NOT EXISTS (SELECT 1 FROM payments.payment_orders x WHERE x.settlement_deposit_id = d.id)
               AND NOT EXISTS (SELECT 1 FROM payments.payment_refund_deposits l WHERE l.deposit_id = d.id)
        INTO v_deposit_user, v_deposit_network, v_deposit_address, v_deposit_status, v_deposit_seen, v_deposit_free
        FROM payments.deposits d WHERE d.id = p_deposit;
        IF v_deposit_user IS NULL THEN
            RAISE EXCEPTION 'unknown deposit' USING ERRCODE = 'PY013';
        END IF;
    END IF;
    v_applies := CASE p_resolution
        WHEN 'NOT_CREATED' THEN v_order.status = 'UNDER_REVIEW' AND v_order.status_reason = 'INITIATION_UNRESOLVED'
            AND v_order.funding_withdrawal_id IS NULL AND p_refund IS NULL AND p_late_record IS NULL
            AND p_deposit IS NULL AND p_outcome IS NULL
        WHEN 'RESUME_LOOKUP' THEN v_order.status = 'UNDER_REVIEW' AND v_order.status_reason = 'INITIATION_UNRESOLVED'
            AND p_refund IS NULL AND p_late_record IS NULL AND p_deposit IS NULL AND p_outcome IS NULL
        WHEN 'LINK_SETTLEMENT_DEPOSIT' THEN v_order.status = 'SETTLING' AND p_deposit IS NOT NULL
            AND p_refund IS NULL AND p_late_record IS NULL AND p_outcome IS NULL
            AND v_deposit_status = 'CREDITED' AND v_deposit_free AND v_deposit_user = v_order.user_id
            AND v_deposit_network = v_destination
        WHEN 'LINK_REFUND_DEPOSIT' THEN p_refund IS NOT NULL AND p_deposit IS NOT NULL AND p_late_record IS NULL
            AND p_outcome IS NULL AND v_refund.status NOT IN ('CREDITED','RESOLVED') AND v_deposit_free
            AND v_deposit_status NOT IN ('REJECTED','FAILED','REVERSED') AND v_deposit_user = v_refund.user_id
            AND v_deposit_network = v_refund.asset_network_id AND v_deposit_address = v_refund.refund_address
            AND v_deposit_seen >= coalesce(v_order.initiated_at, v_order.created_at)
        WHEN 'CLOSE_REFUND' THEN p_refund IS NOT NULL AND p_outcome IS NOT NULL AND p_deposit IS NULL
            AND p_late_record IS NULL AND v_refund.status IN ('PARTIAL','MISMATCHED','OVERDUE')
        WHEN 'CLOSE_LATE_RECORD' THEN p_late_record IS NOT NULL AND p_refund IS NULL AND p_deposit IS NULL
            AND p_outcome IS NULL AND v_late.status = 'OPEN'
        ELSE false END;
    IF NOT coalesce(v_applies, false) THEN
        RAISE EXCEPTION 'this resolution does not apply to the payment now' USING ERRCODE = 'PY014';
    END IF;
    UPDATE payments.payment_resolutions z SET status = 'EXPIRED', decided_at = clock_timestamp()
    WHERE z.order_id = p_order AND z.status = 'OPEN' AND z.expires_at <= clock_timestamp();
    INSERT INTO payments.payment_resolutions(order_id, resolution, refund_id, late_record_id, deposit_id, outcome,
        evidence_reference, evidence_sha256, reason, subject_state, requested_by, expires_at)
    VALUES (p_order, p_resolution, p_refund, p_late_record, p_deposit, p_outcome, p_evidence_reference,
        p_evidence_sha256, p_reason, withdrawals.payment_case_state(p_order, p_refund, p_late_record), v_actor,
        clock_timestamp() + interval '1 hour')
    RETURNING id INTO v_id;
    PERFORM withdrawals.order_audit('ADMIN', v_actor, 'PAYMENT_RESOLUTION_REQUESTED', p_order, p_reason,
        jsonb_build_object('resolution', p_resolution, 'resolution_id', v_id, 'refund_id', p_refund,
            'late_record_id', p_late_record, 'deposit_id', p_deposit, 'evidence_reference', p_evidence_reference));
    RETURN v_id;
END;
$$;

-- Approves (and executes) or rejects another operator's proposal, only
-- while the case is still in the state it was proposed for.
CREATE FUNCTION withdrawals.decide_payment_resolution(p_resolution uuid, p_approve boolean, p_actor uuid)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_actor uuid := ledger.authenticated_operator(p_actor, 'WITHDRAWAL_REVIEW_APPROVE');
    v_proposal payments.payment_resolutions%ROWTYPE;
BEGIN
    IF p_approve IS NULL THEN
        RAISE EXCEPTION 'a decision is required' USING ERRCODE = 'PY001';
    END IF;
    SELECT * INTO v_proposal FROM payments.payment_resolutions z WHERE z.id = p_resolution;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown resolution' USING ERRCODE = 'PY013';
    END IF;
    -- The order first, then its case records and the proposal.
    PERFORM 1 FROM payments.payment_orders o WHERE o.id = v_proposal.order_id FOR UPDATE;
    PERFORM 1 FROM payments.payment_refunds r WHERE r.id = v_proposal.refund_id FOR UPDATE;
    PERFORM 1 FROM payments.payment_late_records l WHERE l.id = v_proposal.late_record_id FOR UPDATE;
    SELECT * INTO v_proposal FROM payments.payment_resolutions z WHERE z.id = p_resolution FOR UPDATE;
    IF v_proposal.status <> 'OPEN' OR v_proposal.expires_at <= clock_timestamp() THEN
        RAISE EXCEPTION 'this resolution is no longer open' USING ERRCODE = 'PY014';
    END IF;
    IF v_proposal.requested_by = v_actor THEN
        RAISE EXCEPTION 'another operator must decide this resolution' USING ERRCODE = 'LE016';
    END IF;
    IF withdrawals.payment_case_state(v_proposal.order_id, v_proposal.refund_id, v_proposal.late_record_id)
       IS DISTINCT FROM v_proposal.subject_state THEN
        RAISE EXCEPTION 'the payment changed since the resolution was proposed' USING ERRCODE = 'PY014';
    END IF;
    UPDATE payments.payment_resolutions z SET status = CASE WHEN p_approve THEN 'EXECUTED' ELSE 'REJECTED' END,
        decided_by = v_actor, decided_at = clock_timestamp()
    WHERE z.id = p_resolution;
    PERFORM withdrawals.order_audit('ADMIN', v_actor,
        CASE WHEN p_approve THEN 'PAYMENT_RESOLUTION_APPROVED' ELSE 'PAYMENT_RESOLUTION_REJECTED' END,
        v_proposal.order_id, v_proposal.reason, jsonb_build_object('resolution', v_proposal.resolution,
            'resolution_id', p_resolution, 'requested_by', v_proposal.requested_by));
    IF NOT p_approve THEN
        RETURN 'REJECTED';
    END IF;
    IF v_proposal.resolution = 'NOT_CREATED' THEN
        -- Never funded, so the reservation is released whole; the reference
        -- is still watched, and a record that appears later is recorded,
        -- never funded.
        PERFORM withdrawals.end_unfunded_order(v_proposal.order_id, 'CANCELLED', 'NOT_CREATED_CONFIRMED');
        UPDATE payments.payment_orders o SET watch_until = clock_timestamp() + interval '7 days',
            next_check_at = clock_timestamp() + interval '1 hour'
        WHERE o.id = v_proposal.order_id;
    ELSIF v_proposal.resolution = 'RESUME_LOOKUP' THEN
        UPDATE payments.payment_orders o SET status = 'INITIATION_UNKNOWN', status_reason = 'OPERATOR_RESUMED',
            check_attempts = 0, next_check_at = clock_timestamp()
        WHERE o.id = v_proposal.order_id;
    ELSIF v_proposal.resolution = 'LINK_SETTLEMENT_DEPOSIT' THEN
        PERFORM withdrawals.settle_order(v_proposal.order_id, v_proposal.deposit_id, 'OPERATOR_LINKED_DELIVERY');
    ELSIF v_proposal.resolution = 'LINK_REFUND_DEPOSIT' THEN
        INSERT INTO payments.payment_refund_deposits(refund_id, deposit_id, resolution_id)
        VALUES (v_proposal.refund_id, v_proposal.deposit_id, p_resolution);
        PERFORM withdrawals.refresh_refund(v_proposal.refund_id);
    ELSIF v_proposal.resolution = 'CLOSE_REFUND' THEN
        UPDATE payments.payment_refunds r SET status = 'RESOLVED', status_reason = 'OPERATOR_RESOLVED',
            resolution_outcome = v_proposal.outcome, resolved_at = clock_timestamp(), credited_at = NULL,
            updated_at = clock_timestamp()
        WHERE r.id = v_proposal.refund_id;
        PERFORM withdrawals.refund_publish(v_proposal.refund_id, 'PAYMENT_REFUND_RESOLVED');
    ELSE
        UPDATE payments.payment_late_records l SET status = 'RESOLVED', resolved_at = clock_timestamp()
        WHERE l.id = v_proposal.late_record_id;
    END IF;
    RETURN v_proposal.resolution;
END;
$$;

---------------------------------------------------------------------------
-- Reconciliation (deypay_ledger_controller, RECONCILIATION_OPERATE)
---------------------------------------------------------------------------
-- Payment orders: stale or held orders; on-ramps and conversions the
-- provider completed whose delivery the deposit pipeline has not credited;
-- every open refund case and late provider record (reported in every run
-- until resolved, whatever period it began in); and developer fees earned
-- but not collected, or under review.
CREATE FUNCTION operations.reconcile_payment_orders(p_run uuid, p_stale_after interval) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    run operations.reconciliation_runs%ROWTYPE := operations.running(p_run);
    item record;
    found_count integer := 0;
BEGIN
    IF p_stale_after IS NULL OR p_stale_after < interval '0' THEN
        RAISE EXCEPTION 'a non-negative staleness threshold is required' USING ERRCODE = 'LE006';
    END IF;
    FOR item IN
        SELECT o.id, o.status, o.status_reason, o.operation_type, an.asset_id,
               CASE WHEN o.status IN ('UNDER_REVIEW','INITIATION_UNKNOWN') THEN 'PAYMENT_ORDER_HELD'
                    WHEN o.status = 'SETTLING' THEN 'PAYMENT_DELIVERY_NOT_CREDITED'
                    ELSE 'PAYMENT_ORDER_STALE' END AS discrepancy
        FROM payments.payment_orders o
        JOIN payments.payment_quotes q ON q.id = o.quote_id
        JOIN wallets.asset_networks an ON an.id = coalesce(q.source_asset_network_id, q.destination_asset_network_id)
        WHERE o.status IN ('UNDER_REVIEW','INITIATION_UNKNOWN')
           OR (o.status IN ('ACCEPTED','INITIATING','FUNDING','PROCESSING') AND o.updated_at <= now() - p_stale_after)
           OR (o.status = 'SETTLING' AND o.provider_completed_at <= now() - p_stale_after)
        ORDER BY o.created_at, o.id
    LOOP
        PERFORM operations.record_item(run.id, CASE WHEN item.discrepancy = 'PAYMENT_DELIVERY_NOT_CREDITED'
                                                    THEN 'MISSING_INTERNAL' ELSE 'MISSING_EXTERNAL' END,
            item.discrepancy, CASE WHEN item.discrepancy = 'PAYMENT_ORDER_STALE' THEN 'MEDIUM' ELSE 'HIGH' END,
            NULL, NULL, 'payment-order:' || item.id::text, NULL, now(), item.asset_id, NULL, NULL,
            jsonb_build_object('check', 'PAYMENT_ORDERS', 'order_id', item.id, 'status', item.status,
                'status_reason', item.status_reason, 'operation_type', item.operation_type));
        found_count := found_count + 1;
    END LOOP;
    FOR item IN
        SELECT r.id, r.order_id, r.status, r.status_reason, r.expected_minor, r.credited_minor, an.asset_id,
               r.created_at
        FROM payments.payment_refunds r JOIN wallets.asset_networks an ON an.id = r.asset_network_id
        WHERE r.status NOT IN ('CREDITED','RESOLVED')
        ORDER BY r.created_at, r.id
    LOOP
        PERFORM operations.record_item(run.id, CASE WHEN item.status IN ('PARTIAL','MISMATCHED') THEN 'AMOUNT_MISMATCH'
                                                    ELSE 'MISSING_EXTERNAL' END,
            CASE item.status WHEN 'OVERDUE' THEN 'PAYMENT_REFUND_OVERDUE' WHEN 'PARTIAL' THEN 'PAYMENT_REFUND_PARTIAL'
                             WHEN 'MISMATCHED' THEN 'PAYMENT_REFUND_MISMATCHED' ELSE 'PAYMENT_REFUND_OPEN' END,
            CASE WHEN item.status IN ('EXPECTED','DETECTED','VERIFYING') THEN 'MEDIUM' ELSE 'HIGH' END,
            NULL, NULL, 'payment-refund:' || item.id::text, NULL, now(), item.asset_id, item.credited_minor,
            item.expected_minor,
            jsonb_build_object('check', 'PAYMENT_REFUNDS', 'refund_id', item.id, 'order_id', item.order_id,
                'status', item.status, 'status_reason', item.status_reason, 'opened_at', item.created_at));
        found_count := found_count + 1;
    END LOOP;
    FOR item IN
        SELECT l.id, l.order_id, l.order_status, l.provider_status, an.asset_id
        FROM payments.payment_late_records l
        JOIN payments.payment_orders o ON o.id = l.order_id
        JOIN payments.payment_quotes q ON q.id = o.quote_id
        JOIN wallets.asset_networks an ON an.id = coalesce(q.source_asset_network_id, q.destination_asset_network_id)
        WHERE l.status = 'OPEN'
        ORDER BY l.observed_at, l.id
    LOOP
        PERFORM operations.record_item(run.id, 'MISSING_INTERNAL', 'PAYMENT_LATE_PROVIDER_RECORD', 'HIGH',
            NULL, NULL, 'payment-late-record:' || item.id::text, NULL, now(), item.asset_id, NULL, NULL,
            jsonb_build_object('check', 'PAYMENT_LATE_RECORDS', 'late_record_id', item.id, 'order_id', item.order_id,
                'order_status', item.order_status, 'provider_status', item.provider_status));
        found_count := found_count + 1;
    END LOOP;
    FOR item IN
        SELECT f.id, f.status, f.status_reason, f.asset_id, f.authorized_minor, f.earned_minor, f.earned_journal_id
        FROM payments.developer_fees f
        WHERE f.status = 'UNDER_REVIEW' OR (f.status = 'EARNED' AND f.earned_at <= now() - p_stale_after)
        ORDER BY f.created_at, f.id
    LOOP
        PERFORM operations.record_item(run.id, CASE WHEN item.status = 'EARNED' THEN 'MISSING_EXTERNAL'
                                                    ELSE 'AMOUNT_MISMATCH' END,
            CASE WHEN item.status = 'EARNED' THEN 'DEVELOPER_FEE_NOT_COLLECTED' ELSE 'DEVELOPER_FEE_UNDER_REVIEW' END,
            'HIGH', NULL, item.earned_journal_id, 'developer-fee:' || item.id::text, NULL, now(), item.asset_id,
            item.earned_minor, item.authorized_minor,
            jsonb_build_object('check', 'DEVELOPER_FEES', 'developer_fee_id', item.id, 'reason', item.status_reason));
        found_count := found_count + 1;
    END LOOP;
    RETURN found_count;
END;
$$;

-- Revenue: per revenue route, treasury (1150) against the wallet balance
-- the provider reports; pending settlement (1180) against the fees earned
-- and not collected; and every receipt that is final on chain but bound to
-- no payment.
CREATE FUNCTION operations.reconcile_revenue(p_run uuid, p_max_age interval) RETURNS integer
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
        SELECT r.id AS recipient, r.revenue_wallet_id, r.asset_network_id, an.asset_id, n.code,
               'revenue.' || lower(p.provider_code) || '.' || n.code AS instance,
               o.balance_minor AS observed, o.observed_at,
               (SELECT a.id FROM ledger.accounts a WHERE a.owner_type = 'PLATFORM' AND a.asset_id = an.asset_id
                  AND a.chart_code = '1150' AND a.instance_key = 'revenue.' || lower(p.provider_code) || '.' || n.code)
                  AS treasury,
               (SELECT a.id FROM ledger.accounts a WHERE a.owner_type = 'PLATFORM' AND a.asset_id = an.asset_id
                  AND a.chart_code = '1180' AND a.instance_key = 'revenue.' || lower(p.provider_code) || '.' || n.code)
                  AS pending
        FROM payments.revenue_recipients r
        JOIN payments.revenue_wallets w ON w.id = r.revenue_wallet_id
        JOIN integrations.providers p ON p.id = w.provider_id
        JOIN wallets.asset_networks an ON an.id = r.asset_network_id
        JOIN wallets.networks n ON n.id = an.network_id
        LEFT JOIN LATERAL (SELECT b.balance_minor, b.observed_at FROM payments.revenue_balance_observations b
                           WHERE b.revenue_wallet_id = r.revenue_wallet_id AND b.asset_network_id = r.asset_network_id
                           ORDER BY b.observed_at DESC LIMIT 1) o ON true
        WHERE r.retired_at IS NULL AND w.retired_at IS NULL
    LOOP
        DECLARE
            v_treasury numeric := coalesce((SELECT b.balance_minor FROM ledger.balances b
                                            WHERE b.account_id = item.treasury), 0);
            v_pending numeric := coalesce((SELECT b.balance_minor FROM ledger.balances b
                                           WHERE b.account_id = item.pending), 0);
            v_earned numeric := coalesce((SELECT sum(f.earned_minor) FROM payments.developer_fees f
                                          WHERE f.asset_network_id = item.asset_network_id AND f.status = 'EARNED'), 0);
        BEGIN
            outcome := CASE WHEN item.observed_at IS NULL OR item.observed_at < now() - p_max_age THEN 'MISSING_EXTERNAL'
                            WHEN item.observed < v_treasury THEN 'SHORTFALL'
                            WHEN item.observed > v_treasury THEN 'SURPLUS' ELSE 'MATCHED' END;
            PERFORM operations.record_item(run.id, outcome,
                CASE outcome WHEN 'MATCHED' THEN NULL WHEN 'MISSING_EXTERNAL' THEN 'REVENUE_OBSERVATION_STALE'
                             WHEN 'SHORTFALL' THEN 'REVENUE_WALLET_SHORTFALL' ELSE 'REVENUE_WALLET_SURPLUS' END,
                CASE outcome WHEN 'SHORTFALL' THEN 'CRITICAL' WHEN 'SURPLUS' THEN 'MEDIUM' ELSE 'HIGH' END,
                item.treasury, NULL, 'revenue:' || item.recipient::text, NULL, now(), item.asset_id,
                item.observed, v_treasury,
                jsonb_build_object('check', 'REVENUE_WALLET_BALANCE', 'instance', item.instance));
            IF outcome <> 'MATCHED' THEN
                found_count := found_count + 1;
            END IF;
            outcome := CASE WHEN v_pending = v_earned THEN 'MATCHED' ELSE 'INTEGRITY_VIOLATION' END;
            PERFORM operations.record_item(run.id, outcome,
                CASE WHEN outcome <> 'MATCHED' THEN 'PENDING_SETTLEMENT_MISMATCH' END, 'CRITICAL', item.pending, NULL,
                'revenue-pending:' || item.recipient::text, NULL, now(), item.asset_id, v_pending, v_earned,
                jsonb_build_object('check', 'DEVELOPER_FEES_PENDING_SETTLEMENT', 'instance', item.instance));
            IF outcome <> 'MATCHED' THEN
                found_count := found_count + 1;
            END IF;
        END;
    END LOOP;
    FOR item IN
        SELECT r.id, r.tx_hash, r.amount_minor, an.asset_id, r.chain_status, r.match_status
        FROM payments.revenue_receipts r JOIN wallets.asset_networks an ON an.id = r.asset_network_id
        WHERE r.match_status = 'AMBIGUOUS'
           OR (r.match_status = 'UNMATCHED' AND r.chain_status = 'CONFIRMED') OR r.chain_status IN ('MISMATCH','FAILED')
        ORDER BY r.observed_at, r.id
    LOOP
        PERFORM operations.record_item(run.id, 'MISSING_INTERNAL',
            CASE WHEN item.match_status = 'AMBIGUOUS' THEN 'REVENUE_RECEIPT_AMBIGUOUS'
                 WHEN item.chain_status = 'CONFIRMED' THEN 'REVENUE_RECEIPT_UNMATCHED'
                 ELSE 'REVENUE_RECEIPT_NOT_VERIFIED' END,
            'HIGH', NULL, NULL, 'revenue-receipt:' || item.id::text, NULL, now(), item.asset_id, item.amount_minor, NULL,
            jsonb_build_object('check', 'REVENUE_RECEIPTS', 'tx_hash', item.tx_hash));
        found_count := found_count + 1;
    END LOOP;
    RETURN found_count;
END;
$$;

---------------------------------------------------------------------------
-- Restricted revenue reports (operator lane, REVENUE_VIEW). Read-only: the
-- Batch 5 administrative dashboard presents them; nothing here moves funds.
---------------------------------------------------------------------------
CREATE FUNCTION operations.revenue_report(p_actor uuid, p_from timestamptz, p_to timestamptz)
RETURNS TABLE(operation_type text, asset text, orders bigint, completed bigint, quoted_fee_minor text,
    authorized_fee_minor text, earned_fee_minor text, collected_fee_minor text, pending_fee_minor text,
    not_earned_fee_minor text, under_review_fee_minor text, execution_cost_charged_minor text,
    execution_cost_actual_minor text, execution_cost_absorbed_minor text, execution_cost_released_minor text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
BEGIN
    PERFORM ledger.authorize_operator(p_actor, 'REVENUE_VIEW');
    IF p_from IS NULL OR p_to IS NULL OR p_to <= p_from OR p_to - p_from > interval '366 days' THEN
        RAISE EXCEPTION 'a period of at most a year is required' USING ERRCODE = 'LE006';
    END IF;
    RETURN QUERY
    SELECT o.operation_type, a.symbol, count(*), count(*) FILTER (WHERE o.status = 'COMPLETED'),
           sum(q.developer_fee_minor)::text,
           coalesce(sum(f.authorized_minor), 0)::text,
           coalesce(sum(f.earned_minor) FILTER (WHERE f.status IN ('EARNED','COLLECTED')), 0)::text,
           coalesce(sum(f.earned_minor) FILTER (WHERE f.status = 'COLLECTED'), 0)::text,
           coalesce(sum(f.earned_minor) FILTER (WHERE f.status = 'EARNED'), 0)::text,
           coalesce(sum(f.authorized_minor) FILTER (WHERE f.status = 'NOT_EARNED'), 0)::text,
           coalesce(sum(f.authorized_minor) FILTER (WHERE f.status = 'UNDER_REVIEW'), 0)::text,
           coalesce(sum(w.charged_network_fee_minor), 0)::text,
           coalesce(sum(w.actual_network_fee_minor) FILTER (WHERE w.status = 'COMPLETED'), 0)::text,
           coalesce(sum(greatest(coalesce(w.actual_network_fee_minor, 0) - w.charged_network_fee_minor, 0))
                    FILTER (WHERE w.status = 'COMPLETED'), 0)::text,
           coalesce(sum(w.network_fee_minor - w.charged_network_fee_minor) FILTER (WHERE w.status = 'COMPLETED'), 0)::text
    FROM payments.payment_orders o
    JOIN payments.payment_quotes q ON q.id = o.quote_id
    JOIN wallets.asset_networks an ON an.id = coalesce(q.developer_fee_asset_network_id, q.source_asset_network_id,
        q.destination_asset_network_id)
    JOIN wallets.assets a ON a.id = an.asset_id
    LEFT JOIN payments.developer_fees f ON f.order_id = o.id
    LEFT JOIN payments.withdrawals w ON w.id = o.funding_withdrawal_id
    WHERE o.created_at >= p_from AND o.created_at < p_to
    GROUP BY o.operation_type, a.symbol
    UNION ALL
    SELECT CASE WHEN w.recipient_user_id IS NULL THEN 'WITHDRAWAL' ELSE 'INTERNAL_TRANSFER' END, a.symbol,
           count(*), count(*) FILTER (WHERE w.status = 'COMPLETED'), '0', '0',
           coalesce(sum(w.service_fee_minor) FILTER (WHERE w.status = 'COMPLETED'), 0)::text, '0',
           coalesce(sum(w.service_fee_minor) FILTER (WHERE w.status = 'COMPLETED'), 0)::text, '0', '0',
           coalesce(sum(w.charged_network_fee_minor), 0)::text,
           coalesce(sum(w.actual_network_fee_minor) FILTER (WHERE w.status = 'COMPLETED'), 0)::text,
           coalesce(sum(greatest(coalesce(w.actual_network_fee_minor, 0) - coalesce(w.charged_network_fee_minor,
                    w.network_fee_minor + w.service_fee_minor), 0)) FILTER (WHERE w.status = 'COMPLETED'), 0)::text,
           coalesce(sum(w.network_fee_minor - w.charged_network_fee_minor) FILTER (WHERE w.status = 'COMPLETED'), 0)::text
    FROM payments.withdrawals w JOIN wallets.assets a ON a.id = w.asset_id
    WHERE w.payment_order_id IS NULL AND w.created_at >= p_from AND w.created_at < p_to
    GROUP BY 1, a.symbol;
END;
$$;

-- The company revenue position per route: treasury (1150), pending
-- settlement (1180), the revenue wallet's latest reported balance, and the
-- service fees still held uncollected in customer custody (1170).
CREATE FUNCTION operations.revenue_wallet_position(p_actor uuid)
RETURNS TABLE(asset text, network_code text, recipient_address text, wallet_verification text,
    treasury_minor text, pending_settlement_minor text, reported_balance_minor text, reported_at timestamptz,
    unmatched_receipts bigint, uncollected_in_custody_minor text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
BEGIN
    PERFORM ledger.authorize_operator(p_actor, 'REVENUE_VIEW');
    RETURN QUERY
    SELECT a.symbol, n.code, r.address, w.verification_status,
           coalesce((SELECT b.balance_minor FROM ledger.accounts x JOIN ledger.balances b ON b.account_id = x.id
                     WHERE x.owner_type = 'PLATFORM' AND x.asset_id = a.id AND x.chart_code = '1150'
                       AND x.instance_key = 'revenue.' || lower(p.provider_code) || '.' || n.code), 0)::text,
           coalesce((SELECT b.balance_minor FROM ledger.accounts x JOIN ledger.balances b ON b.account_id = x.id
                     WHERE x.owner_type = 'PLATFORM' AND x.asset_id = a.id AND x.chart_code = '1180'
                       AND x.instance_key = 'revenue.' || lower(p.provider_code) || '.' || n.code), 0)::text,
           o.balance_minor::text, o.observed_at,
           (SELECT count(*) FROM payments.revenue_receipts rr WHERE rr.asset_network_id = r.asset_network_id
              AND rr.match_status IN ('UNMATCHED','AMBIGUOUS')),
           coalesce((SELECT b.balance_minor FROM ledger.accounts x JOIN ledger.balances b ON b.account_id = x.id
                     WHERE x.owner_type = 'PLATFORM' AND x.asset_id = a.id AND x.chart_code = '1170'
                       AND x.instance_key = lower(p.provider_code) || '.' || n.code), 0)::text
    FROM payments.revenue_recipients r
    JOIN payments.revenue_wallets w ON w.id = r.revenue_wallet_id
    JOIN integrations.providers p ON p.id = w.provider_id
    JOIN wallets.asset_networks an ON an.id = r.asset_network_id
    JOIN wallets.assets a ON a.id = an.asset_id
    JOIN wallets.networks n ON n.id = an.network_id
    LEFT JOIN LATERAL (SELECT b.balance_minor, b.observed_at FROM payments.revenue_balance_observations b
                       WHERE b.revenue_wallet_id = r.revenue_wallet_id AND b.asset_network_id = r.asset_network_id
                       ORDER BY b.observed_at DESC LIMIT 1) o ON true
    WHERE r.retired_at IS NULL AND w.retired_at IS NULL
    ORDER BY a.symbol, n.code;
END;
$$;

---------------------------------------------------------------------------
-- Batch 1 functions carried forward with execution-cost recovery
---------------------------------------------------------------------------
-- Submission gate (202612090001) with funding transfers gated by their
-- product activation, and fee accounts required only for a service fee.
CREATE OR REPLACE FUNCTION withdrawals.begin_submission(p_withdrawal uuid, p_provider_balance_minor text,
    p_lease_seconds integer)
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
    v_internal boolean;
    v_recipient text;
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
    v_internal := v_withdrawal.recipient_user_id IS NOT NULL;
    SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(v_withdrawal.user_id, v_withdrawal.asset_id);
    IF v_state.wallet_id IS NULL OR v_state.wallet_status <> 'ACTIVE'
       OR v_state.restrictions && ARRAY['ACCOUNT_RESTRICTED','KYC_REQUIRED'] THEN
        v_reason := 'ACCOUNT_RESTRICTED';
        v_hold := true;
    END IF;
    IF v_reason IS NULL AND v_internal THEN
        v_recipient := withdrawals.recipient_blocker(v_withdrawal.recipient_wallet_address_id);
        IF v_recipient = 'RECIPIENT' THEN
            v_reason := 'RECIPIENT_UNAVAILABLE';
            v_hold := true;
        ELSIF v_recipient IS NOT NULL THEN
            v_reason := 'RECIPIENT_ROUTE_UNAVAILABLE';
        END IF;
    END IF;
    v_freeze := custody.lock_provider_execution(v_withdrawal.user_id, v_withdrawal.network_id,
        v_withdrawal.asset_network_id);
    IF v_reason IS NULL AND v_freeze IS NOT NULL THEN
        v_reason := 'CUSTODY_FREEZE';
    END IF;
    IF v_reason IS NULL AND v_state.restrictions && ARRAY['ASSET_UNAVAILABLE','ASSET_ON_HOLD'] THEN
        v_reason := 'ASSET_ON_HOLD';
    END IF;
    IF v_reason IS NULL AND EXISTS (SELECT 1 FROM payments.custody_shortfalls s
                                    WHERE s.user_id = v_withdrawal.user_id AND s.asset_id = v_withdrawal.asset_id
                                      AND s.resolved_at IS NULL) THEN
        v_reason := 'CUSTODY_SHORTFALL';
    END IF;
    IF v_reason IS NULL THEN
        IF v_withdrawal.payment_order_id IS NOT NULL THEN
            SELECT x.max_operation_minor INTO v_ceiling FROM payments.payment_activations x
            JOIN payments.payment_orders o ON o.operation_type = x.operation_type
            WHERE o.id = v_withdrawal.payment_order_id AND x.asset_network_id = v_withdrawal.asset_network_id
              AND x.deactivated_at IS NULL;
        ELSIF v_internal THEN
            SELECT x.max_operation_minor INTO v_ceiling FROM payments.internal_transfer_activations x
            WHERE x.asset_network_id = v_withdrawal.asset_network_id AND x.deactivated_at IS NULL;
        ELSE
            SELECT x.max_operation_minor INTO v_ceiling FROM payments.withdrawal_activations x
            WHERE x.asset_network_id = v_withdrawal.asset_network_id AND x.deactivated_at IS NULL;
        END IF;
        IF v_ceiling IS NULL OR (v_withdrawal.total_minor > v_ceiling AND v_withdrawal.payment_order_id IS NULL)
           OR (v_withdrawal.amount_minor > v_ceiling AND v_withdrawal.payment_order_id IS NOT NULL) THEN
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
        SELECT * INTO v_accounts FROM ledger.custodial_transfer_accounts(v_withdrawal.asset_id,
            withdrawals.custody_instance(v_withdrawal.provider_id, v_withdrawal.network_id),
            CASE WHEN v_withdrawal.recipient_user_id IS NULL THEN '4110' ELSE '4100' END);
        IF v_accounts.custody_account IS NULL OR v_accounts.expense_account IS NULL
           OR (v_withdrawal.service_fee_minor > 0
               AND (v_accounts.revenue_account IS NULL OR v_accounts.uncollected_account IS NULL)) THEN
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

-- Chain settlement (202612090001) with execution-cost recovery.
CREATE OR REPLACE FUNCTION withdrawals.record_chain_result(p_withdrawal uuid, p_result text, p_transfer_index text,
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
    v_charged numeric;
    v_remainder record;
BEGIN
    SELECT NULL::uuid AS journal_id INTO v_remainder;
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
               AND d.blockchain_tx_hash = v_withdrawal.transaction_hash AND d.transfer_index = v_index
               AND NOT (v_withdrawal.recipient_user_id IS NOT NULL
                        AND d.user_id = v_withdrawal.recipient_user_id
                        AND d.recipient_address = v_withdrawal.recipient)) THEN
        UPDATE payments.withdrawals w SET status = 'UNDER_REVIEW', status_reason = 'CHAIN_TRANSFER_IS_A_DEPOSIT'
        WHERE w.id = p_withdrawal;
        RETURN 'UNDER_REVIEW';
    END IF;
    PERFORM integrations.observe_provider_operation(v_withdrawal.provider_operation_id, 'SUCCEEDED',
        v_withdrawal.provider_status, v_withdrawal.provider_reference, p_evidence_sha256, 'STATUS_LOOKUP');
    PERFORM ledger.record_provider_outcome(v_withdrawal.reservation_id, 'EXECUTED',
        v_withdrawal.provider_operation_id, v_withdrawal.provider_reference, p_evidence_sha256, p_observed_at);
    v_instance := withdrawals.custody_instance(v_withdrawal.provider_id, v_withdrawal.network_id);
    SELECT a.accounting_precision INTO v_precision FROM wallets.assets a WHERE a.id = v_withdrawal.asset_id;
    SELECT sum(ceil((f->>'amount')::numeric * (10::numeric ^ v_precision))) INTO v_actual
    FROM jsonb_array_elements(coalesce(v_withdrawal.provider_fee, '[]'::jsonb)) f
    WHERE f->>'id' = v_withdrawal.provider_asset_code AND (f->>'amount') ~ '^[0-9]{1,18}(\.[0-9]{1,18})?$';
    -- Execution cost recovery (DEC-031): the customer bears the actual
    -- provider cost up to the quoted maximum; the unused remainder returns
    -- to them; a cost above the maximum is DEYPAY's expense. An unreported
    -- cost charges nothing.
    v_charged := least(coalesce(v_actual, 0), v_withdrawal.network_fee_minor);
    v_settled := ledger.settle_custodial_transfer(v_withdrawal.reservation_id,
        'withdrawal-settlement:' || p_withdrawal::text, v_instance, (v_withdrawal.amount_minor + v_charged)::text,
        v_withdrawal.service_fee_minor::text,
        CASE WHEN v_withdrawal.recipient_user_id IS NULL THEN '4110' ELSE '4100' END, p_evidence_reference);
    IF v_withdrawal.network_fee_minor > v_charged THEN
        SELECT * INTO v_remainder FROM ledger.release_reservation(v_withdrawal.reservation_id,
            'withdrawal-cost-remainder:' || p_withdrawal::text, 'WITHDRAWAL_COST_REMAINDER',
            (v_withdrawal.network_fee_minor - v_charged)::text, 'SETTLEMENT_REMAINDER', p_evidence_reference,
            'SYSTEM', NULL, NULL);
    END IF;
    IF coalesce(v_actual, 0) > v_charged THEN
        BEGIN
            v_fee_journal := ledger.record_custodial_network_cost('withdrawal-network-cost:' || p_withdrawal::text,
                v_withdrawal.asset_id, v_instance, (v_actual - v_charged)::text,
                v_withdrawal.service_fee_minor::text, v_withdrawal.transaction_id);
        EXCEPTION WHEN SQLSTATE 'LE002' OR SQLSTATE 'LE008' OR SQLSTATE 'LE003' THEN
            v_fee_journal := NULL;
            PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_NETWORK_COST_UNBOOKED', p_withdrawal, SQLSTATE,
                jsonb_build_object('amount_minor', (v_actual - v_charged)::text));
        END;
    END IF;
    UPDATE payments.withdrawals w SET status = 'COMPLETED', status_reason = 'SETTLED', transfer_index = v_index,
        chain_verified_at = clock_timestamp(), settlement_journal_id = v_settled, fee_journal_id = v_fee_journal,
        actual_network_fee_minor = v_actual, charged_network_fee_minor = v_charged,
        cost_release_journal_id = v_remainder.journal_id, completed_at = clock_timestamp()
    WHERE w.id = p_withdrawal;
    IF v_withdrawal.recipient_user_id IS NOT NULL THEN
        PERFORM deposits.request_chain_recovery(v_withdrawal.network_id, v_withdrawal.transaction_hash,
            v_withdrawal.recipient, 'INTERNAL_TRANSFER', p_withdrawal);
    END IF;
    PERFORM withdrawals.publish(p_withdrawal, 'WITHDRAWAL_COMPLETED');
    PERFORM withdrawals.audit('SYSTEM', NULL, 'WITHDRAWAL_COMPLETED', p_withdrawal, NULL,
        jsonb_build_object('settlement_journal_id', v_settled, 'fee_journal_id', v_fee_journal,
            'block_reference', p_block_reference, 'evidence_reference', p_evidence_reference));
    RETURN 'COMPLETED';
END;
$$;

-- Custody position (202612090001) under execution-cost recovery.
CREATE OR REPLACE FUNCTION withdrawals.evaluate_custody_position(p_customer uuid, p_asset uuid) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_wallet uuid;
    v_position record;
    v_ledger numeric;
    v_inflight numeric;
    v_uncollected numeric;
    v_expected numeric;
BEGIN
    SELECT pw.id INTO v_wallet FROM custody.provider_wallets pw
    WHERE pw.customer_id = p_customer AND pw.status = 'CREATED'
      AND pw.environment = integrations.environment_status()
    ORDER BY pw.completed_at LIMIT 1;
    IF v_wallet IS NULL THEN
        RETURN 'NO_WALLET';
    END IF;
    SELECT count(*) AS networks,
           count(*) FILTER (WHERE o.observed_at IS NULL OR o.observed_at <= clock_timestamp() - interval '30 minutes')
               AS stale,
           coalesce(sum(trunc(o.balance_base_units / (10::numeric ^ (an.token_decimals - s.accounting_precision)))), 0)
               AS observed,
           coalesce(sum(lc.amount), 0) AS late_credits
    INTO v_position
    FROM custody.provider_wallets pw
    JOIN integrations.provider_networks pn ON pn.provider_id = pw.provider_id AND pn.retired_at IS NULL
    JOIN wallets.asset_networks an ON an.network_id = pn.network_id AND an.asset_id = p_asset AND an.status = 'ENABLED'
    JOIN wallets.assets s ON s.id = an.asset_id
    LEFT JOIN LATERAL (SELECT b.balance_base_units, b.observed_at, b.address
                       FROM payments.custody_balance_observations b
                       WHERE b.provider_wallet_id = pw.id AND b.asset_network_id = an.id
                       ORDER BY b.observed_at DESC LIMIT 1) o ON true
    LEFT JOIN LATERAL (SELECT coalesce(sum(d.amount_minor), 0) AS amount FROM payments.deposits d
                       WHERE d.asset_network_id = an.id AND d.recipient_address = o.address
                         AND d.user_id = p_customer AND d.credited_at > o.observed_at) lc ON true
    WHERE pw.id = v_wallet AND pw.addresses ? upper(pn.provider_network_code);
    IF v_position.networks = 0 THEN
        RETURN 'NO_WALLET';
    END IF;
    IF v_position.stale > 0 THEN
        RETURN 'STALE';
    END IF;
    SELECT coalesce((SELECT b.total_minor::numeric FROM ledger.customer_balance(p_customer, p_asset) b), 0)
    INTO v_ledger;
    SELECT coalesce(sum(w.total_minor), 0) INTO v_inflight FROM payments.withdrawals w
    WHERE w.user_id = p_customer AND w.asset_id = p_asset AND w.submitted_before
      AND w.status IN ('SUBMITTING','SUBMITTED','CONFIRMING','PENDING_RECONCILIATION','UNDER_REVIEW');
    -- Fees earned on this wallet's settled transfers stay in it, uncollected
    -- (net of the network cost they paid): the chain must hold them too.
    SELECT coalesce(sum(CASE WHEN w.charged_network_fee_minor IS NULL
        THEN w.network_fee_minor + w.service_fee_minor
             - least(coalesce(w.actual_network_fee_minor, 0), w.network_fee_minor + w.service_fee_minor)
        ELSE w.service_fee_minor - least(greatest(coalesce(w.actual_network_fee_minor, 0)
             - w.charged_network_fee_minor, 0), w.service_fee_minor) END), 0)
    INTO v_uncollected FROM payments.withdrawals w
    WHERE w.provider_wallet_id = v_wallet AND w.asset_id = p_asset AND w.status = 'COMPLETED';
    v_expected := v_ledger - v_inflight - v_position.late_credits + v_uncollected;
    IF v_position.observed < v_expected THEN
        UPDATE payments.custody_shortfalls s SET expected_minor = v_expected, observed_minor = v_position.observed,
            last_evaluated_at = clock_timestamp()
        WHERE s.user_id = p_customer AND s.asset_id = p_asset AND s.resolved_at IS NULL;
        IF NOT FOUND THEN
            INSERT INTO payments.custody_shortfalls(user_id, asset_id, expected_minor, observed_minor)
            VALUES (p_customer, p_asset, v_expected, v_position.observed);
            INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
            VALUES ('SYSTEM', NULL, 'CUSTODY_SHORTFALL_DETECTED', 'identity.user', p_customer, 'CUSTODY_SHORTFALL',
                jsonb_build_object('asset_id', p_asset, 'expected_minor', v_expected::text,
                    'observed_minor', v_position.observed::text, 'database_login', session_user::text));
        END IF;
        RETURN 'SHORTFALL';
    END IF;
    UPDATE payments.custody_shortfalls s SET resolved_at = clock_timestamp(), last_evaluated_at = clock_timestamp()
    WHERE s.user_id = p_customer AND s.asset_id = p_asset AND s.resolved_at IS NULL;
    RETURN 'MATCHED';
END;
$$;

-- Withdrawal reconciliation (202612040002) under execution-cost recovery.
CREATE OR REPLACE FUNCTION operations.reconcile_withdrawals(p_run uuid, p_stale_after interval) RETURNS integer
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
        SELECT w.id, w.asset_id,
               w.amount_minor + coalesce(w.charged_network_fee_minor, 0) AS amount_minor,
               CASE WHEN w.charged_network_fee_minor IS NULL THEN w.total_minor
                    ELSE w.amount_minor + w.charged_network_fee_minor + w.service_fee_minor END AS total_minor,
               j.id AS journal, j.event_type,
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

---------------------------------------------------------------------------
-- Every routine is reachable only through the grant scripts
-- (infrastructure/postgres: ledger-, payments-, withdrawal-grants.psql).
---------------------------------------------------------------------------
REVOKE ALL ON FUNCTION
    payments.guard_revenue_configuration(),
    payments.refuse_revenue_address(),
    payments.guard_payment_quote(),
    ledger.revenue_accounts(uuid,text,text),
    ledger.recognize_developer_fee(text,uuid,text,text,text,uuid),
    ledger.collect_developer_fee(text,uuid,text,text,uuid),
    operations.reconcile_payment_orders(uuid,interval),
    operations.reconcile_revenue(uuid,interval),
    operations.revenue_report(uuid,timestamptz,timestamptz),
    operations.revenue_wallet_position(uuid)
FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA withdrawals FROM PUBLIC;
