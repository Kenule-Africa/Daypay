-- Phase 9 (IMP-P9-001–010): stablecoin deposits. Forward-only.
--
-- A deposit becomes spendable only through one ledger posting, made only when
-- every condition below holds at the same moment, inside one transaction:
--   1. the economic event is a uniquely identified chain transfer (network,
--      transaction hash and the log or instruction discriminator);
--   2. it was attributed, from DEYPAY's own address records, to one customer
--      wallet, asset and network, with the registered token contract;
--   3. its amount converts exactly to accounting units;
--   4. chain evidence from the observer role meets the network's configured
--      finality policy;
--   5. a compliance decision cleared it (no automatic clearance exists);
--   6. the wallet may receive (wallets.deposit_blocker, the Phase 6 rule) and
--      the asset's CUSTOMER_CREDIT activation exists (checked again by the
--      ledger, with its per-operation ceiling);
--   7. it was never credited before.
-- CHECK constraints on payments.deposits restate 1, 3, 4, 5 and 7 for every
-- credited row, so no function defect can record a credit without them.
--
-- Provider webhooks (Phase 8) and chain evidence are observations: they create
-- or update deposit records but never post. A provider event is never finality
-- evidence. Deposits to unknown, retired or wrong addresses, unsupported
-- tokens, unmapped networks and contradicting evidence are kept for review and
-- never credited automatically.
--
-- Trust model (infrastructure/postgres/deposit-roles.psql, deposit-grants.psql):
--   * Functions in schema `deposits` are SECURITY DEFINER functions owned by
--     the NOLOGIN deypay_deposits_owner. It reaches the ledger only through
--     ledger.credit_deposit, ledger.reversal_of and the operator binding, and
--     the wallets only through read grants and wallets.lock_receive_blocker.
--   * Receiving decisions and changes to a customer's status or account
--     restrictions serialize on a per-customer advisory guard
--     (wallets.customer_eligibility_guard; P9-REV-001). Lock order in a credit:
--     customer guard (shared), wallet row (shared), deposit row, ledger rows.
--   * deypay_app reads the authenticated customer's own deposits.
--   * deypay_deposit_observer records chain evidence (a future chain source).
--   * deypay_deposit_processor posts eligible credits. No login may hold both
--     the observer and the processor role.
--   * Provider webhooks reach deposits only through
--     integrations.process_provider_webhook (deypay_provider_owner).
--   * Operators (deypay_ledger_controller logins bound in
--     ledger.operator_logins) decide screening and resolve reviews.
--   * integrations.provider_networks (provider network labels) is written only
--     by the database administrator.
--
-- Error codes:
--   DP001 invalid input              DP002 unknown deposit
--   DP003 invalid state for action   DP004 operator acting on own deposit

INSERT INTO audit.admin_permissions(permission_code, description) VALUES
    ('DEPOSIT_SCREENING_DECIDE', 'Clear or reject the compliance screening of an incoming stablecoin deposit'),
    ('DEPOSIT_REVIEW_RESOLVE', 'Resume, fail, reinstate or close the review of an incoming stablecoin deposit')
ON CONFLICT (permission_code) DO NOTHING;

CREATE SCHEMA deposits;

---------------------------------------------------------------------------
-- Provider network labels (API §35.4): which DEYPAY network a provider's
-- network label means. Nothing is seeded; a provider observation on an
-- unmapped label is kept for review.
---------------------------------------------------------------------------
CREATE TABLE integrations.provider_networks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    provider_network_code text NOT NULL CHECK (provider_network_code ~ '^[a-z0-9][a-z0-9_-]{0,31}$'),
    network_id uuid NOT NULL REFERENCES wallets.networks,
    evidence_reference text NOT NULL CHECK (length(evidence_reference) BETWEEN 1 AND 256
        AND evidence_reference !~ '[[:cntrl:]]'),
    created_at timestamptz NOT NULL DEFAULT now(),
    retired_at timestamptz,
    CHECK (retired_at IS NULL OR retired_at >= created_at)
);
CREATE UNIQUE INDEX provider_network_label ON integrations.provider_networks(provider_id, provider_network_code)
    WHERE retired_at IS NULL;
CREATE UNIQUE INDEX provider_network_target ON integrations.provider_networks(provider_id, network_id)
    WHERE retired_at IS NULL;

CREATE FUNCTION deposits.guard_provider_network() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF (NEW.id, NEW.provider_id, NEW.provider_network_code, NEW.network_id, NEW.evidence_reference, NEW.created_at)
       IS DISTINCT FROM
       (OLD.id, OLD.provider_id, OLD.provider_network_code, OLD.network_id, OLD.evidence_reference, OLD.created_at)
       OR OLD.retired_at IS NOT NULL THEN
        RAISE EXCEPTION 'a provider network mapping is only ever retired, once' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_provider_network BEFORE UPDATE ON integrations.provider_networks
    FOR EACH ROW EXECUTE FUNCTION deposits.guard_provider_network();
CREATE TRIGGER provider_network_history AFTER INSERT OR UPDATE ON integrations.provider_networks
    FOR EACH ROW EXECUTE FUNCTION wallets.record_registry_change();
CREATE TRIGGER no_provider_network_delete BEFORE DELETE OR TRUNCATE ON integrations.provider_networks
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

---------------------------------------------------------------------------
-- IMP-P9-003/004/006/007: deposits (database design §16)
---------------------------------------------------------------------------
-- One row per economic deposit: a chain transfer into a DEYPAY address,
-- attributed to its customer wallet. transfer_index is the chain discriminator
-- (EVM `log:<n>`, Solana `ix:<n>` or `ix:<n>.<m>`). A provider observation
-- carries none, so its deposit is provisional until chain evidence binds the
-- index; only a bound deposit has a credit_event_key and can be credited.
CREATE TABLE payments.deposits (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    transaction_id uuid NOT NULL UNIQUE,
    user_id uuid NOT NULL REFERENCES identity.users,
    wallet_profile_id uuid NOT NULL,
    wallet_address_id uuid NOT NULL REFERENCES wallets.wallet_addresses,
    asset_id uuid NOT NULL REFERENCES wallets.assets,
    asset_network_id uuid NOT NULL,
    network_id uuid NOT NULL REFERENCES wallets.networks,
    provider_id uuid NOT NULL REFERENCES integrations.providers,
    blockchain_tx_hash text NOT NULL CHECK (blockchain_tx_hash ~ '^[0-9A-Za-z]{64,88}$|^0x[0-9a-f]{64}$'),
    transfer_index text CHECK (transfer_index ~ '^(log:(0|[1-9][0-9]{0,9})|ix:(0|[1-9][0-9]{0,4})(\.(0|[1-9][0-9]{0,4}))?)$'),
    credit_event_key text UNIQUE CHECK (credit_event_key ~ '^deposit:[a-z][a-z0-9-]{1,31}:[!-~]{1,200}$'),
    token_contract text NOT NULL CHECK (token_contract ~ '^[!-~]{1,128}$'),
    recipient_address text NOT NULL CHECK (recipient_address ~ '^[!-~]{1,128}$'),
    memo text CHECK (memo IS NULL OR (btrim(memo) <> '' AND length(memo) <= 128 AND memo !~ '[[:cntrl:]]')),
    amount_base_units numeric NOT NULL CHECK (amount_base_units > 0 AND amount_base_units = trunc(amount_base_units)
        AND amount_base_units < 1e78),
    token_decimals smallint NOT NULL CHECK (token_decimals BETWEEN 0 AND 36),
    amount_minor payments.minor_units CHECK (amount_minor > 0),
    address_status_at_detection text NOT NULL CHECK (address_status_at_detection IN
        ('PENDING_VERIFICATION','ACTIVE','SUSPENDED','RETIRED','REJECTED')),
    status payments.workflow_status NOT NULL CHECK (status IN ('DETECTED','CONFIRMING','SCREENING','CREDITED',
        'UNDER_REVIEW','REJECTED','FAILED','REORG_REVIEW','REVERSED')),
    review_reason text CHECK (review_reason ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    status_reason text CHECK (status_reason IS NULL OR (length(status_reason) <= 500 AND status_reason !~ '[[:cntrl:]]')),
    status_actor_type text NOT NULL DEFAULT 'SYSTEM' CHECK (status_actor_type IN ('SYSTEM','ADMIN')),
    status_actor_id uuid,
    finality_status text NOT NULL DEFAULT 'UNVERIFIED' CHECK (finality_status IN
        ('UNVERIFIED','PENDING','MISSING','FINAL','FAILED','INVALIDATED')),
    confirmations integer CHECK (confirmations >= 0),
    block_reference text CHECK (block_reference ~ '^[!-~]{1,128}$'),
    finality_evidence_reference text CHECK (length(finality_evidence_reference) BETWEEN 1 AND 512
        AND finality_evidence_reference !~ '[[:cntrl:]]'),
    finality_evidence_sha256 bytea CHECK (length(finality_evidence_sha256) = 32),
    last_evidence_at timestamptz,
    finalized_at timestamptz,
    screening_status text NOT NULL DEFAULT 'PENDING' CHECK (screening_status IN ('PENDING','CLEARED','REJECTED')),
    screened_at timestamptz,
    credit_blocker text CHECK (credit_blocker ~ '^[A-Z][A-Z0-9_]{1,63}$'),
    credit_attempts integer NOT NULL DEFAULT 0 CHECK (credit_attempts >= 0),
    next_credit_attempt_at timestamptz,
    credit_journal_id uuid UNIQUE,
    credited_at timestamptz,
    detected_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY (user_id, transaction_id) REFERENCES payments.transactions(user_id, id),
    FOREIGN KEY (wallet_profile_id, asset_id) REFERENCES wallets.wallet_profiles(id, asset_id),
    FOREIGN KEY (asset_network_id, network_id) REFERENCES wallets.asset_networks(id, network_id),
    FOREIGN KEY (asset_network_id, asset_id) REFERENCES wallets.asset_networks(id, asset_id),
    CHECK ((status_actor_type = 'ADMIN') = (status_actor_id IS NOT NULL)),
    CHECK ((status = 'UNDER_REVIEW') = (review_reason IS NOT NULL)),
    CHECK ((transfer_index IS NULL) = (credit_event_key IS NULL)),
    CHECK ((screening_status = 'PENDING') = (screened_at IS NULL)),
    CHECK (finality_status <> 'FINAL' OR finalized_at IS NOT NULL),
    CHECK (status <> 'DETECTED' OR finality_status = 'UNVERIFIED'),
    CHECK (status <> 'CONFIRMING' OR finality_status IN ('PENDING','MISSING')),
    CHECK (status <> 'SCREENING' OR finality_status = 'FINAL'),
    CHECK (status <> 'REJECTED' OR screening_status = 'REJECTED'),
    -- The conditions of a credit, restated for every credited row.
    CHECK ((credit_journal_id IS NULL) = (credited_at IS NULL)),
    CHECK ((status IN ('CREDITED','REORG_REVIEW','REVERSED')) = (credit_journal_id IS NOT NULL)),
    CHECK (credit_journal_id IS NULL OR (transfer_index IS NOT NULL AND amount_minor IS NOT NULL
        AND screening_status = 'CLEARED' AND finalized_at IS NOT NULL)),
    CHECK (status <> 'CREDITED' OR finality_status = 'FINAL'),
    CHECK (credited_at IS NULL OR credited_at >= detected_at),
    CHECK (updated_at >= detected_at)
);
-- One economic chain transfer, one deposit (database design §16.2).
CREATE UNIQUE INDEX deposits_chain_transfer ON payments.deposits(network_id, blockchain_tx_hash, transfer_index)
    WHERE transfer_index IS NOT NULL;
-- At most one provisional deposit for the same observed transfer details.
CREATE UNIQUE INDEX deposits_provisional_transfer ON payments.deposits(network_id, blockchain_tx_hash,
    recipient_address, coalesce(memo, ''), token_contract, amount_base_units) WHERE transfer_index IS NULL;
CREATE INDEX deposits_transaction_hash ON payments.deposits(network_id, blockchain_tx_hash);
CREATE INDEX deposits_customer_history ON payments.deposits(user_id, detected_at DESC, id DESC);
CREATE INDEX deposits_credit_work ON payments.deposits(next_credit_attempt_at NULLS FIRST, detected_at, id)
    WHERE status = 'SCREENING' AND screening_status = 'CLEARED' AND credit_journal_id IS NULL;
CREATE INDEX deposits_verification_work ON payments.deposits(last_evidence_at NULLS FIRST, id)
    WHERE status IN ('DETECTED','CONFIRMING','UNDER_REVIEW','REORG_REVIEW','CREDITED');
CREATE INDEX deposits_open ON payments.deposits(detected_at)
    WHERE status IN ('DETECTED','CONFIRMING','SCREENING','UNDER_REVIEW','REORG_REVIEW');
CREATE INDEX deposits_credited ON payments.deposits(credited_at) WHERE credited_at IS NOT NULL;

-- Every authenticated observation of an incoming transfer, from a provider
-- webhook or chain evidence, attributed or not. Append-only: it is the
-- evidence trail of attribution, finality and reconciliation.
CREATE TABLE payments.deposit_observations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    source text NOT NULL CHECK (source IN ('PROVIDER_WEBHOOK','CHAIN')),
    provider_id uuid REFERENCES integrations.providers,
    webhook_event_id uuid UNIQUE REFERENCES integrations.webhook_events,
    provider_network_code text CHECK (provider_network_code ~ '^[!-~]{1,64}$'),
    network_id uuid REFERENCES wallets.networks,
    tx_hash text CHECK (tx_hash ~ '^[!-~]{1,128}$'),
    transfer_index text CHECK (transfer_index ~ '^[!-~]{1,32}$'),
    token_contract text CHECK (token_contract ~ '^[!-~]{1,128}$'),
    recipient_address text CHECK (recipient_address ~ '^[!-~]{1,128}$'),
    memo text CHECK (memo IS NULL OR (length(memo) <= 128 AND memo !~ '[[:cntrl:]]')),
    amount_base_units numeric CHECK (amount_base_units > 0 AND amount_base_units = trunc(amount_base_units)
        AND amount_base_units < 1e78),
    token_decimals smallint CHECK (token_decimals BETWEEN 0 AND 36),
    chain_state text CHECK (chain_state IN ('INCLUDED','NOT_FOUND','FAILED')),
    block_reference text CHECK (block_reference ~ '^[!-~]{1,128}$'),
    confirmations integer CHECK (confirmations >= 0),
    finalized boolean,
    evidence_reference text NOT NULL CHECK (length(evidence_reference) BETWEEN 1 AND 512
        AND evidence_reference !~ '[[:cntrl:]]'),
    evidence_sha256 bytea NOT NULL CHECK (length(evidence_sha256) = 32),
    disposition text NOT NULL CHECK (disposition IN ('NEW_DEPOSIT','MATCHED_DEPOSIT','CHAIN_STATUS',
        'UNMAPPED_NETWORK','UNSUPPORTED_TOKEN','UNKNOWN_ADDRESS','ADDRESS_NOT_FOR_TOKEN','MEMO_MISMATCH',
        'PROVIDER_MISMATCH','DECIMALS_MISMATCH','EVIDENCE_CONFLICT','AMBIGUOUS','INVALID')),
    attributed_user_id uuid REFERENCES identity.users,
    deposit_id uuid REFERENCES payments.deposits,
    observed_at timestamptz NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((source = 'PROVIDER_WEBHOOK') = (webhook_event_id IS NOT NULL)),
    CHECK (source <> 'PROVIDER_WEBHOOK' OR provider_id IS NOT NULL),
    CHECK ((source = 'CHAIN') = (chain_state IS NOT NULL)),
    CHECK ((disposition IN ('NEW_DEPOSIT','MATCHED_DEPOSIT','CHAIN_STATUS')) <= (deposit_id IS NOT NULL))
);
CREATE INDEX deposit_observations_deposit ON payments.deposit_observations(deposit_id, recorded_at)
    WHERE deposit_id IS NOT NULL;
CREATE INDEX deposit_observations_review ON payments.deposit_observations(recorded_at)
    WHERE disposition NOT IN ('NEW_DEPOSIT','MATCHED_DEPOSIT','CHAIN_STATUS');
CREATE TRIGGER immutable_deposit_observations BEFORE UPDATE OR DELETE OR TRUNCATE ON payments.deposit_observations
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- IMP-P9-005: compliance decisions. One per deposit; never changed.
CREATE TABLE payments.deposit_screening_decisions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    deposit_id uuid NOT NULL UNIQUE REFERENCES payments.deposits,
    decision text NOT NULL CHECK (decision IN ('CLEARED','REJECTED')),
    decided_by uuid NOT NULL REFERENCES identity.users,
    reason text NOT NULL CHECK (btrim(reason) <> '' AND length(reason) <= 500 AND reason !~ '[[:cntrl:]]'),
    database_login text NOT NULL DEFAULT session_user,
    decided_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER immutable_deposit_screening_decisions BEFORE UPDATE OR DELETE OR TRUNCATE
    ON payments.deposit_screening_decisions FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- The deposit lifecycle (ledger spec §25.2): DETECTED → CONFIRMING →
-- SCREENING → CREDITED, with UNDER_REVIEW, REJECTED, FAILED, REORG_REVIEW and
-- REVERSED. Mirrors deypay_domain::deposit::DepositStatus::can_become; a
-- PostgreSQL test compares both over every pair.
CREATE FUNCTION deposits.transition_allowed(p_from text, p_to text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT (p_from, p_to) IN (
        ('DETECTED','CONFIRMING'), ('DETECTED','SCREENING'), ('DETECTED','UNDER_REVIEW'),
        ('DETECTED','REJECTED'), ('DETECTED','FAILED'),
        ('CONFIRMING','SCREENING'), ('CONFIRMING','UNDER_REVIEW'), ('CONFIRMING','REJECTED'),
        ('CONFIRMING','FAILED'),
        ('SCREENING','CREDITED'), ('SCREENING','UNDER_REVIEW'), ('SCREENING','REJECTED'),
        ('UNDER_REVIEW','DETECTED'), ('UNDER_REVIEW','CONFIRMING'), ('UNDER_REVIEW','SCREENING'),
        ('UNDER_REVIEW','REJECTED'), ('UNDER_REVIEW','FAILED'),
        ('CREDITED','REORG_REVIEW'),
        ('REORG_REVIEW','CREDITED'), ('REORG_REVIEW','REVERSED'))
$$;

-- Identity and credit are write-once; status moves only along the lifecycle.
CREATE FUNCTION deposits.guard_deposit() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF (NEW.id, NEW.transaction_id, NEW.user_id, NEW.wallet_profile_id, NEW.wallet_address_id, NEW.asset_id,
        NEW.asset_network_id, NEW.network_id, NEW.provider_id, NEW.blockchain_tx_hash, NEW.token_contract,
        NEW.recipient_address, NEW.memo, NEW.amount_base_units, NEW.token_decimals, NEW.amount_minor,
        NEW.address_status_at_detection, NEW.detected_at)
       IS DISTINCT FROM
       (OLD.id, OLD.transaction_id, OLD.user_id, OLD.wallet_profile_id, OLD.wallet_address_id, OLD.asset_id,
        OLD.asset_network_id, OLD.network_id, OLD.provider_id, OLD.blockchain_tx_hash, OLD.token_contract,
        OLD.recipient_address, OLD.memo, OLD.amount_base_units, OLD.token_decimals, OLD.amount_minor,
        OLD.address_status_at_detection, OLD.detected_at) THEN
        RAISE EXCEPTION 'a deposit''s identity and amount are immutable' USING ERRCODE = '55000';
    END IF;
    IF (OLD.transfer_index IS NOT NULL AND NEW.transfer_index IS DISTINCT FROM OLD.transfer_index)
       OR (OLD.credit_event_key IS NOT NULL AND NEW.credit_event_key IS DISTINCT FROM OLD.credit_event_key)
       OR (OLD.credit_journal_id IS NOT NULL AND NEW.credit_journal_id IS DISTINCT FROM OLD.credit_journal_id)
       OR (OLD.credited_at IS NOT NULL AND NEW.credited_at IS DISTINCT FROM OLD.credited_at)
       OR (OLD.screening_status <> 'PENDING' AND NEW.screening_status IS DISTINCT FROM OLD.screening_status) THEN
        RAISE EXCEPTION 'chain identity, screening decisions and credits are recorded once' USING ERRCODE = '55000';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT deposits.transition_allowed(OLD.status, NEW.status) THEN
        RAISE EXCEPTION 'deposit cannot change from % to %', OLD.status, NEW.status USING ERRCODE = 'DP003';
    END IF;
    NEW.updated_at := greatest(clock_timestamp(), OLD.updated_at);
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_deposit BEFORE UPDATE ON payments.deposits
    FOR EACH ROW EXECUTE FUNCTION deposits.guard_deposit();
CREATE TRIGGER no_deposit_delete BEFORE DELETE OR TRUNCATE ON payments.deposits
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- The deposit's payments.transactions row follows its status; every change is
-- kept in payments.transaction_status_history.
CREATE FUNCTION deposits.sync_transaction() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND NEW.status IS NOT DISTINCT FROM OLD.status THEN
        RETURN NULL;
    END IF;
    IF TG_OP = 'UPDATE' THEN
        UPDATE payments.transactions t SET status = NEW.status,
            updated_at = greatest(clock_timestamp(), t.updated_at),
            completed_at = CASE WHEN NEW.status = 'CREDITED' THEN coalesce(t.completed_at, NEW.credited_at)
                                ELSE t.completed_at END
        WHERE t.id = NEW.transaction_id;
    END IF;
    INSERT INTO payments.transaction_status_history(transaction_id, previous_status, new_status, reason_code,
        actor_type, actor_id)
    VALUES (NEW.transaction_id, CASE WHEN TG_OP = 'UPDATE' THEN OLD.status END, NEW.status,
        coalesce(NEW.review_reason, NEW.status_reason), NEW.status_actor_type, NEW.status_actor_id);
    RETURN NULL;
END;
$$;
CREATE TRIGGER deposit_transaction_status AFTER INSERT OR UPDATE ON payments.deposits
    FOR EACH ROW EXECUTE FUNCTION deposits.sync_transaction();

---------------------------------------------------------------------------
-- Ledger and wallet interfaces for the deposit module
---------------------------------------------------------------------------
-- IMP-P9-006: the deposit credit (ledger spec §§13.3, 25.2). Debits the
-- custody asset account of the deposit's provider and network (chart 1100 or
-- 1110, instance `<provider>.<network>`, opened by an operator) and credits the
-- customer's available account. The posting runs in SYSTEM mode, so it is
-- refused unless the asset's CUSTOMER_CREDIT activation exists and the amount
-- is within its ceiling. The event key is the deposit's chain transfer
-- identity, so the same transfer can be credited at most once; an identical
-- repeat returns the original journal.
CREATE FUNCTION ledger.credit_deposit(p_event_key text, p_user uuid, p_asset uuid, p_amount text,
    p_custody_instance text, p_source_transaction uuid, p_correlation uuid)
RETURNS TABLE(journal_id uuid, accounting_event_id uuid, posted_at timestamptz, replayed boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    amount numeric := ledger.parse_amount(p_amount);
    request bytea;
    existing uuid;
    customer record;
    custody uuid;
BEGIN
    PERFORM ledger.require_key(p_event_key, 'deposit event key');
    IF p_event_key !~ '^deposit:' OR p_user IS NULL OR p_asset IS NULL OR p_source_transaction IS NULL
       OR p_custody_instance IS NULL OR p_custody_instance !~ '^[a-z0-9][a-z0-9._-]{0,63}$' THEN
        RAISE EXCEPTION 'a deposit credit needs its chain transfer key, customer, asset and custody account'
            USING ERRCODE = 'LE006';
    END IF;
    request := ledger.fingerprint('credit_deposit', p_user::text, p_asset::text, amount::text, p_custody_instance,
        p_source_transaction::text);
    existing := ledger.claim_event(p_event_key, 'DEPOSIT_CREDIT', request);
    IF existing IS NOT NULL THEN
        RETURN QUERY SELECT j.id, j.accounting_event_id, j.posted_at, true FROM ledger.journals j WHERE j.id = existing;
        RETURN;
    END IF;
    SELECT * INTO customer FROM ledger.customer_accounts(p_user, p_asset);
    SELECT a.id INTO custody FROM ledger.accounts a JOIN wallets.assets s ON s.id = a.asset_id
    WHERE a.owner_type = 'PLATFORM' AND a.asset_id = p_asset AND a.instance_key = p_custody_instance
      AND a.chart_code = CASE s.symbol WHEN 'USDC' THEN '1100' WHEN 'USDT' THEN '1110' END;
    IF custody IS NULL THEN
        RAISE EXCEPTION 'custody account % is not open for this asset', p_custody_instance USING ERRCODE = 'LE008';
    END IF;
    RETURN QUERY
    SELECT r.journal_id, r.accounting_event_id, r.posted_at, r.replayed
    FROM ledger.apply_journal('SYSTEM', 'DEPOSIT_CREDITED', p_event_key, 'DEPOSIT_CREDIT', request,
        p_source_transaction, NULL, ARRAY[custody, customer.available_account_id], ARRAY[p_asset, p_asset],
        ARRAY['DEBIT','CREDIT'], ARRAY[amount, amount], NULL, 'SYSTEM', NULL, p_correlation, false) r;
END;
$$;

-- The journal that reverses a given journal (an executed, approved
-- correction), or NULL. Lets a deposit in reorganization review be closed
-- only against a posted compensating journal.
CREATE FUNCTION ledger.reversal_of(p_journal uuid) RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT j.id FROM ledger.journals j WHERE j.reversal_of_journal_id = p_journal;
$$;

-- P9-REV-001: the customer eligibility guard. wallets.deposit_blocker reads
-- customer-level state (identity.users.status and active
-- compliance.account_restrictions rows) besides the wallet row. A row lock on
-- the wallet cannot stop a new restriction row or a status change from
-- committing between the check and the credit's commit, so every change to
-- that state and every receiving decision meet on one transaction-scoped
-- advisory lock per customer: decisions hold it shared, changes exclusively.
-- Credits for different customers never wait for each other.
CREATE FUNCTION wallets.customer_eligibility_guard(p_customer uuid) RETURNS bigint
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT hashtextextended('deypay.customer.eligibility|' || p_customer::text, 0);
$$;

-- Fired for every writer (functions and administrators alike), after the row
-- change and before commit: the change commits only once no receiving
-- decision for that customer is in progress, and any decision that starts
-- meanwhile waits for it and then sees it.
CREATE FUNCTION wallets.serialize_customer_eligibility_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_old uuid;
    v_new uuid;
    v_customer uuid;
BEGIN
    -- Each statement is parsed only when it runs, so each table's fields are
    -- read only for that table, and OLD or NEW only where it exists.
    IF TG_TABLE_NAME = 'users' THEN
        v_new := NEW.id;
    ELSE
        IF TG_OP IN ('UPDATE','DELETE') THEN
            v_old := OLD.user_id;
        END IF;
        IF TG_OP IN ('INSERT','UPDATE') THEN
            v_new := NEW.user_id;
        END IF;
    END IF;
    -- At most two customers (a row moved between customers), in a fixed order.
    FOR v_customer IN
        SELECT DISTINCT c FROM unnest(ARRAY[v_old, v_new]) AS c WHERE c IS NOT NULL ORDER BY c
    LOOP
        PERFORM pg_advisory_xact_lock(wallets.customer_eligibility_guard(v_customer));
    END LOOP;
    RETURN NULL;
END;
$$;
CREATE TRIGGER serialize_eligibility_change AFTER UPDATE ON identity.users
    FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status)
    EXECUTE FUNCTION wallets.serialize_customer_eligibility_change();
CREATE TRIGGER serialize_eligibility_change AFTER INSERT OR UPDATE OR DELETE ON compliance.account_restrictions
    FOR EACH ROW EXECUTE FUNCTION wallets.serialize_customer_eligibility_change();

-- The Phase 6 receiving rule, evaluated under the customer guard (shared) and
-- the wallet row (FOR SHARE), both held until the caller commits. Lock order:
-- customer guard, then wallet, then the caller's deposit row. A restriction or
-- status change therefore commits before this decision reads it, or waits until
-- the deciding transaction (and its credit) has committed; a wallet status
-- change (set_wallet_status locks the wallet FOR UPDATE) behaves the same way.
-- The rule is read in a statement that starts after both locks are granted, so
-- under READ COMMITTED it sees every change committed before them; a caller in
-- a stronger isolation level could read an older snapshot and is refused.
CREATE FUNCTION wallets.lock_receive_blocker(p_wallet uuid, p_asset_network uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_customer uuid;
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'receiving decisions run in READ COMMITTED transactions' USING ERRCODE = 'WA002';
    END IF;
    SELECT w.user_id INTO v_customer FROM wallets.wallet_profiles w WHERE w.id = p_wallet;
    IF v_customer IS NULL THEN
        RETURN 'WALLET_UNKNOWN';
    END IF;
    PERFORM pg_advisory_xact_lock_shared(wallets.customer_eligibility_guard(v_customer));
    PERFORM 1 FROM wallets.wallet_profiles w WHERE w.id = p_wallet FOR SHARE;
    RETURN wallets.deposit_blocker(p_wallet, p_asset_network);
END;
$$;

REVOKE ALL ON FUNCTION
    ledger.credit_deposit(text,uuid,uuid,text,text,uuid,uuid),
    ledger.reversal_of(uuid),
    wallets.customer_eligibility_guard(uuid),
    wallets.serialize_customer_eligibility_change(),
    wallets.lock_receive_blocker(uuid,uuid)
FROM PUBLIC;

---------------------------------------------------------------------------
-- Internal helpers (owned by deypay_deposits_owner; never granted)
---------------------------------------------------------------------------
CREATE FUNCTION deposits.utc(p_time timestamptz) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT to_char(p_time AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"');
$$;

CREATE FUNCTION deposits.new_reference() RETURNS text
LANGUAGE sql VOLATILE SET search_path = pg_catalog, pg_temp AS $$
    SELECT 'DP-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)
        || substr(replace(gen_random_uuid()::text, '-', ''), 1, 4));
$$;

CREATE FUNCTION deposits.printable(p_text text, p_max integer) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT p_text IS NOT NULL AND btrim(p_text) <> '' AND length(p_text) <= p_max AND p_text !~ '[[:cntrl:]]';
$$;

-- Decoded length of a base58 string of up to 100 characters, or NULL.
CREATE FUNCTION deposits.base58_length(p_text text) RETURNS integer
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    alphabet constant text := '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';
    accumulated numeric := 0;
    leading_zeros integer := 0;
    in_prefix boolean := true;
    digit integer;
    bytes integer := 0;
BEGIN
    IF p_text IS NULL OR p_text = '' OR length(p_text) > 100 THEN
        RETURN NULL;
    END IF;
    FOR i IN 1 .. length(p_text) LOOP
        digit := strpos(alphabet, substr(p_text, i, 1)) - 1;
        IF digit < 0 THEN
            RETURN NULL;
        END IF;
        IF in_prefix AND digit = 0 THEN
            leading_zeros := leading_zeros + 1;
        ELSE
            in_prefix := false;
        END IF;
        accumulated := accumulated * 58 + digit;
    END LOOP;
    WHILE accumulated > 0 LOOP
        accumulated := div(accumulated, 256);
        bytes := bytes + 1;
    END LOOP;
    RETURN leading_zeros + bytes;
END;
$$;

-- Canonical transaction identifier: an EVM hash in lowercase, or a Solana
-- signature that decodes to 64 bytes. NULL when the text is neither.
CREATE FUNCTION deposits.canonical_tx_hash(p_family text, p_hash text) RETURNS text
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF p_family = 'EVM' AND p_hash ~ '^0x[0-9a-fA-F]{64}$' THEN
        RETURN lower(p_hash);
    ELSIF p_family = 'SOLANA' AND p_hash ~ '^[1-9A-HJ-NP-Za-km-z]{64,88}$' AND deposits.base58_length(p_hash) = 64 THEN
        RETURN p_hash;
    END IF;
    RETURN NULL;
END;
$$;

-- The chain discriminator of one transfer within a transaction: an EVM log
-- index (`log:<n>`) or a Solana instruction path (`ix:<outer>` or
-- `ix:<outer>.<inner>`). NULL when malformed or of the wrong family.
CREATE FUNCTION deposits.canonical_transfer_index(p_family text, p_index text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE
        WHEN p_family = 'EVM' AND p_index ~ '^log:(0|[1-9][0-9]{0,9})$' THEN p_index
        WHEN p_family = 'SOLANA' AND p_index ~ '^ix:(0|[1-9][0-9]{0,4})(\.(0|[1-9][0-9]{0,4}))?$' THEN p_index
    END;
$$;

-- IMP-P5-002 / Phase 6 review: the exact accounting amount of a token amount,
-- or NULL when it is not representable at the asset's precision or outside
-- the accounting range. Never rounds.
CREATE FUNCTION deposits.accounting_amount(p_base numeric, p_token_decimals integer, p_precision integer)
RETURNS numeric
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    factor numeric;
    converted numeric;
BEGIN
    IF p_base IS NULL OR p_base <= 0 OR p_base <> trunc(p_base) OR p_token_decimals IS NULL OR p_precision IS NULL THEN
        RETURN NULL;
    END IF;
    IF p_token_decimals >= p_precision THEN
        factor := ('1' || repeat('0', p_token_decimals - p_precision))::numeric;
        IF mod(p_base, factor) <> 0 THEN
            RETURN NULL;
        END IF;
        converted := div(p_base, factor);
    ELSE
        converted := p_base * ('1' || repeat('0', p_precision - p_token_decimals))::numeric;
    END IF;
    IF converted <= 0 OR converted >= 1e38 THEN
        RETURN NULL;
    END IF;
    RETURN converted;
END;
$$;

-- Lifecycle position implied by finality, for a deposit not under review.
CREATE FUNCTION deposits.progress_status(p_finality text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE p_finality WHEN 'UNVERIFIED' THEN 'DETECTED' WHEN 'PENDING' THEN 'CONFIRMING'
                           WHEN 'MISSING' THEN 'CONFIRMING' WHEN 'FINAL' THEN 'SCREENING' END;
$$;

-- Operational events for notifications (Phase 15) and alerting.
CREATE FUNCTION deposits.publish(p_deposit uuid, p_event text, p_reason text) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO integrations.outbox_events(aggregate_type, aggregate_id, event_type, payload)
    SELECT 'payments.deposit', d.id, p_event, jsonb_build_object(
        'deposit_id', d.id, 'transaction_id', d.transaction_id, 'customer_id', d.user_id,
        'asset_id', d.asset_id, 'network_id', d.network_id, 'amount_minor', d.amount_minor::text,
        'status', d.status, 'reason', p_reason)
    FROM payments.deposits d WHERE d.id = p_deposit;
$$;

CREATE FUNCTION deposits.audit(p_actor uuid, p_action text, p_deposit uuid, p_reason text, p_metadata jsonb)
RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
    VALUES (CASE WHEN p_actor IS NULL THEN 'SYSTEM' ELSE 'ADMIN' END, p_actor, p_action, 'payments.deposit',
        p_deposit, p_reason, coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object('database_login', session_user::text));
$$;

CREATE FUNCTION deposits.insert_observation(p_source text, p_provider uuid, p_webhook uuid, p_provider_network text,
    p_network uuid, p_tx_hash text, p_transfer_index text, p_token text, p_recipient text, p_memo text,
    p_amount numeric, p_decimals integer, p_chain_state text, p_block text, p_confirmations integer,
    p_finalized boolean, p_evidence_reference text, p_evidence_sha256 bytea, p_disposition text, p_holder uuid,
    p_deposit uuid, p_observed_at timestamptz)
RETURNS uuid
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO payments.deposit_observations(source, provider_id, webhook_event_id, provider_network_code,
        network_id, tx_hash, transfer_index, token_contract, recipient_address, memo, amount_base_units,
        token_decimals, chain_state, block_reference, confirmations, finalized, evidence_reference,
        evidence_sha256, disposition, attributed_user_id, deposit_id, observed_at)
    VALUES (p_source, p_provider, p_webhook, p_provider_network, p_network, p_tx_hash, p_transfer_index, p_token,
        p_recipient, p_memo, p_amount, p_decimals, p_chain_state, p_block, p_confirmations, p_finalized,
        p_evidence_reference, p_evidence_sha256, p_disposition, p_holder, p_deposit, p_observed_at)
    RETURNING id;
$$;

-- Places a deposit under review because evidence contradicts it. A credited
-- deposit enters REORG_REVIEW (ledger spec §§13.7, 25.2): its journal is never
-- touched; an approved compensating correction is the only way to reverse it.
CREATE FUNCTION deposits.contradict(p_deposit uuid, p_reason text) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v payments.deposits%ROWTYPE;
BEGIN
    SELECT d.* INTO v FROM payments.deposits d WHERE d.id = p_deposit FOR UPDATE;
    IF v.status IN ('REJECTED','FAILED','REVERSED') THEN
        RETURN v.status;
    END IF;
    IF v.status IN ('CREDITED','REORG_REVIEW') THEN
        UPDATE payments.deposits d SET status = 'REORG_REVIEW', finality_status = 'INVALIDATED',
            status_reason = p_reason, status_actor_type = 'SYSTEM', status_actor_id = NULL
        WHERE d.id = p_deposit;
        IF v.status = 'CREDITED' THEN
            PERFORM deposits.publish(p_deposit, 'DEPOSIT_REORG_DETECTED', p_reason);
            PERFORM deposits.audit(NULL, 'DEPOSIT_REORG_DETECTED', p_deposit, p_reason, NULL);
        END IF;
        RETURN 'REORG_REVIEW';
    END IF;
    UPDATE payments.deposits d SET status = 'UNDER_REVIEW',
        review_reason = CASE WHEN v.status = 'UNDER_REVIEW' THEN v.review_reason ELSE p_reason END,
        finality_status = CASE WHEN v.finality_status = 'FINAL' THEN 'INVALIDATED' ELSE v.finality_status END,
        credit_blocker = NULL, next_credit_attempt_at = NULL,
        status_reason = p_reason, status_actor_type = 'SYSTEM', status_actor_id = NULL
    WHERE d.id = p_deposit;
    PERFORM deposits.publish(p_deposit, 'DEPOSIT_REVIEW_REQUIRED', p_reason);
    RETURN 'UNDER_REVIEW';
END;
$$;

-- IMP-P9-004: applies inclusion evidence from the chain observer. Finality
-- needs the observer's finality attestation and, where the network defines a
-- confirmation count, at least that many confirmations; a network with no
-- configured policy is never final. A finalized transfer that moves block or
-- loses finality is a contradiction, never an update.
CREATE FUNCTION deposits.apply_inclusion(p_deposit uuid, p_block text, p_confirmations integer, p_finalized boolean,
    p_evidence_reference text, p_evidence_sha256 bytea)
RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v payments.deposits%ROWTYPE;
    v_required integer;
    v_policy text;
    v_final boolean;
    v_finality text;
BEGIN
    SELECT d.* INTO v FROM payments.deposits d WHERE d.id = p_deposit FOR UPDATE;
    IF v.status IN ('REJECTED','FAILED','REVERSED') THEN
        RETURN 'IGNORED';
    END IF;
    SELECT n.required_confirmations, n.confirmation_policy_reference INTO v_required, v_policy
    FROM wallets.networks n WHERE n.id = v.network_id;
    v_final := coalesce(p_finalized, false) AND (v_required IS NOT NULL OR v_policy IS NOT NULL)
        AND (v_required IS NULL OR coalesce(p_confirmations, 0) >= v_required);
    IF v.finality_status = 'FINAL' AND (NOT v_final OR v.block_reference IS DISTINCT FROM p_block) THEN
        RETURN deposits.contradict(p_deposit, 'FINALITY_CONTRADICTED');
    END IF;
    v_finality := CASE WHEN v_final THEN 'FINAL' ELSE 'PENDING' END;
    UPDATE payments.deposits d SET finality_status = v_finality, confirmations = p_confirmations,
        block_reference = p_block, finality_evidence_reference = p_evidence_reference,
        finality_evidence_sha256 = p_evidence_sha256, last_evidence_at = clock_timestamp(),
        finalized_at = CASE WHEN v_final THEN coalesce(d.finalized_at, clock_timestamp()) ELSE d.finalized_at END,
        status = CASE WHEN d.status IN ('DETECTED','CONFIRMING') THEN deposits.progress_status(v_finality)
                      ELSE d.status END,
        status_reason = CASE WHEN d.status IN ('DETECTED','CONFIRMING') THEN 'CHAIN_EVIDENCE' ELSE d.status_reason END,
        status_actor_type = CASE WHEN d.status IN ('DETECTED','CONFIRMING') THEN 'SYSTEM' ELSE d.status_actor_type END,
        status_actor_id = CASE WHEN d.status IN ('DETECTED','CONFIRMING') THEN NULL ELSE d.status_actor_id END
    WHERE d.id = p_deposit;
    RETURN v_finality;
END;
$$;

-- IMP-P9-002/003/007: records one observed transfer and attributes it to the
-- economic deposit it describes, creating the deposit when new. Inputs are
-- canonical (NULL where the caller could not read them). Attribution uses the
-- address records of every status, never the customer-visibility rule.
--
-- Identification: with a chain discriminator, the deposit is the one with that
-- (network, transaction, discriminator), or a provisional one with identical
-- details, which is then bound; without one (provider events), it is the
-- single deposit with identical details, and two or more make the observation
-- ambiguous. A transaction-scoped advisory lock serializes concurrent
-- observations of the same transaction, and the unique indexes back it.
CREATE FUNCTION deposits.observe_transfer(
    p_source text, p_provider uuid, p_webhook uuid, p_provider_network text, p_network uuid,
    p_tx_hash text, p_transfer_index text, p_token text, p_recipient text, p_memo text,
    p_amount numeric, p_decimals integer, p_external_wallet text,
    p_block text, p_confirmations integer, p_finalized boolean,
    p_evidence_reference text, p_evidence_sha256 bytea, p_observed_at timestamptz)
RETURNS TABLE(observation_id uuid, deposit_id uuid, disposition text)
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_chain_state constant text := CASE WHEN p_source = 'CHAIN' THEN 'INCLUDED' END;
    v_network_code text;
    v_mapping uuid;
    v_asset uuid;
    v_token_decimals integer;
    v_precision integer;
    v_usable boolean;
    v_address uuid;
    v_wallet uuid;
    v_address_provider uuid;
    v_address_status text;
    v_address_external text;
    v_holder uuid;
    v_same_memo boolean;
    v_deposit payments.deposits%ROWTYPE;
    v_found boolean := false;
    v_matches integer;
    v_disposition text;
    v_minor numeric;
    v_review text;
    v_transaction uuid;
BEGIN
    IF p_network IS NULL OR p_tx_hash IS NULL OR p_token IS NULL OR p_recipient IS NULL OR p_amount IS NULL
       OR (p_source = 'CHAIN' AND p_transfer_index IS NULL) THEN
        v_disposition := CASE WHEN p_network IS NULL AND p_provider_network IS NOT NULL THEN 'UNMAPPED_NETWORK'
                              ELSE 'INVALID' END;
        RETURN QUERY SELECT deposits.insert_observation(p_source, p_provider, p_webhook, p_provider_network, p_network,
            p_tx_hash, p_transfer_index, p_token, p_recipient, p_memo, p_amount, p_decimals, v_chain_state, p_block,
            p_confirmations, p_finalized, p_evidence_reference, p_evidence_sha256, v_disposition, NULL, NULL,
            p_observed_at), NULL::uuid, v_disposition;
        RETURN;
    END IF;
    SELECT n.code INTO v_network_code FROM wallets.networks n WHERE n.id = p_network;
    PERFORM pg_advisory_xact_lock(hashtextextended('deypay.deposits.transaction|' || p_network::text || '|'
        || p_tx_hash, 0));

    SELECT an.id, an.asset_id, an.token_decimals, a.accounting_precision,
           (an.status = 'ENABLED' AND an.verification_status = 'VERIFIED')
    INTO v_mapping, v_asset, v_token_decimals, v_precision, v_usable
    FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
    WHERE an.network_id = p_network AND an.token_contract = p_token;
    IF v_mapping IS NOT NULL THEN
        SELECT a.id, a.wallet_profile_id, a.provider_id, a.status, a.external_wallet_reference, w.user_id
        INTO v_address, v_wallet, v_address_provider, v_address_status, v_address_external, v_holder
        FROM wallets.wallet_addresses a JOIN wallets.wallet_profiles w ON w.id = a.wallet_profile_id
        WHERE a.network_id = p_network AND a.address = p_recipient AND a.memo_tag IS NOT DISTINCT FROM p_memo
          AND a.asset_network_id = v_mapping
        ORDER BY CASE a.status WHEN 'ACTIVE' THEN 0 WHEN 'SUSPENDED' THEN 1 WHEN 'PENDING_VERIFICATION' THEN 2
                               WHEN 'RETIRED' THEN 3 ELSE 4 END, a.created_at DESC, a.id
        LIMIT 1;
    END IF;
    IF v_address IS NULL THEN
        -- Not attributable to a deposit; the address holder, if any, helps triage.
        SELECT w.user_id, (a.memo_tag IS NOT DISTINCT FROM p_memo) INTO v_holder, v_same_memo
        FROM wallets.wallet_addresses a JOIN wallets.wallet_profiles w ON w.id = a.wallet_profile_id
        WHERE a.network_id = p_network AND a.address = p_recipient
        ORDER BY (a.memo_tag IS NOT DISTINCT FROM p_memo) DESC, a.created_at DESC
        LIMIT 1;
        v_disposition := CASE WHEN v_mapping IS NULL THEN 'UNSUPPORTED_TOKEN'
                              WHEN v_holder IS NULL THEN 'UNKNOWN_ADDRESS'
                              WHEN v_same_memo THEN 'ADDRESS_NOT_FOR_TOKEN'
                              ELSE 'MEMO_MISMATCH' END;
        RETURN QUERY SELECT deposits.insert_observation(p_source, p_provider, p_webhook, p_provider_network, p_network,
            p_tx_hash, p_transfer_index, p_token, p_recipient, p_memo, p_amount, p_decimals, v_chain_state, p_block,
            p_confirmations, p_finalized, p_evidence_reference, p_evidence_sha256, v_disposition, v_holder, NULL,
            p_observed_at), NULL::uuid, v_disposition;
        RETURN;
    END IF;
    -- An address belongs to one provider; a different provider reporting on it,
    -- or on another provider wallet, is not evidence for it.
    IF p_source = 'PROVIDER_WEBHOOK' AND (v_address_provider <> p_provider
            OR (p_external_wallet IS NOT NULL AND v_address_external IS NOT NULL
                AND p_external_wallet <> v_address_external)) THEN
        v_disposition := 'PROVIDER_MISMATCH';
    ELSIF p_decimals IS NOT NULL AND p_decimals <> v_token_decimals THEN
        v_disposition := 'DECIMALS_MISMATCH';
    END IF;
    IF v_disposition IS NOT NULL THEN
        RETURN QUERY SELECT deposits.insert_observation(p_source, p_provider, p_webhook, p_provider_network, p_network,
            p_tx_hash, p_transfer_index, p_token, p_recipient, p_memo, p_amount, p_decimals, v_chain_state, p_block,
            p_confirmations, p_finalized, p_evidence_reference, p_evidence_sha256, v_disposition, v_holder, NULL,
            p_observed_at), NULL::uuid, v_disposition;
        RETURN;
    END IF;

    IF p_transfer_index IS NOT NULL THEN
        SELECT d.* INTO v_deposit FROM payments.deposits d
        WHERE d.network_id = p_network AND d.blockchain_tx_hash = p_tx_hash AND d.transfer_index = p_transfer_index
        FOR UPDATE;
        v_found := FOUND;
        IF v_found AND (v_deposit.token_contract, v_deposit.recipient_address, v_deposit.memo,
                        v_deposit.amount_base_units)
                       IS DISTINCT FROM (p_token, p_recipient, p_memo, p_amount) THEN
            PERFORM deposits.contradict(v_deposit.id, 'EVIDENCE_CONFLICT');
            RETURN QUERY SELECT deposits.insert_observation(p_source, p_provider, p_webhook, p_provider_network,
                p_network, p_tx_hash, p_transfer_index, p_token, p_recipient, p_memo, p_amount, p_decimals,
                v_chain_state, p_block, p_confirmations, p_finalized, p_evidence_reference, p_evidence_sha256,
                'EVIDENCE_CONFLICT', v_holder, v_deposit.id, p_observed_at), v_deposit.id, 'EVIDENCE_CONFLICT'::text;
            RETURN;
        END IF;
        IF NOT v_found THEN
            SELECT d.* INTO v_deposit FROM payments.deposits d
            WHERE d.network_id = p_network AND d.blockchain_tx_hash = p_tx_hash AND d.transfer_index IS NULL
              AND d.recipient_address = p_recipient AND d.memo IS NOT DISTINCT FROM p_memo
              AND d.token_contract = p_token AND d.amount_base_units = p_amount
            FOR UPDATE;
            v_found := FOUND;
            IF v_found THEN
                UPDATE payments.deposits d SET transfer_index = p_transfer_index,
                    credit_event_key = 'deposit:' || v_network_code || ':' || p_tx_hash || ':' || p_transfer_index
                WHERE d.id = v_deposit.id
                RETURNING d.* INTO v_deposit;
            END IF;
        END IF;
    ELSE
        SELECT count(*) INTO v_matches FROM payments.deposits d
        WHERE d.network_id = p_network AND d.blockchain_tx_hash = p_tx_hash AND d.recipient_address = p_recipient
          AND d.memo IS NOT DISTINCT FROM p_memo AND d.token_contract = p_token AND d.amount_base_units = p_amount;
        IF v_matches > 1 THEN
            RETURN QUERY SELECT deposits.insert_observation(p_source, p_provider, p_webhook, p_provider_network,
                p_network, p_tx_hash, p_transfer_index, p_token, p_recipient, p_memo, p_amount, p_decimals,
                v_chain_state, p_block, p_confirmations, p_finalized, p_evidence_reference, p_evidence_sha256,
                'AMBIGUOUS', v_holder, NULL, p_observed_at), NULL::uuid, 'AMBIGUOUS'::text;
            RETURN;
        END IF;
        IF v_matches = 1 THEN
            SELECT d.* INTO v_deposit FROM payments.deposits d
            WHERE d.network_id = p_network AND d.blockchain_tx_hash = p_tx_hash AND d.recipient_address = p_recipient
              AND d.memo IS NOT DISTINCT FROM p_memo AND d.token_contract = p_token AND d.amount_base_units = p_amount
            FOR UPDATE;
            v_found := true;
        END IF;
    END IF;

    IF v_found THEN
        v_disposition := 'MATCHED_DEPOSIT';
    ELSE
        -- A new economic deposit. Late deposits to inactive addresses, tokens
        -- that are not enabled and amounts that are not exactly representable
        -- are recorded but held for review (SEC-DEP-006, Phase 6 review).
        v_minor := deposits.accounting_amount(p_amount, v_token_decimals, v_precision);
        v_review := CASE WHEN v_minor IS NULL THEN 'AMOUNT_NOT_REPRESENTABLE'
                         WHEN NOT v_usable THEN 'TOKEN_NOT_ENABLED'
                         WHEN v_address_status <> 'ACTIVE' THEN 'ADDRESS_NOT_ACTIVE' END;
        INSERT INTO payments.transactions(public_reference, user_id, transaction_type, status, destination_asset_id,
            destination_amount_minor)
        VALUES (deposits.new_reference(), v_holder, 'DEPOSIT',
            CASE WHEN v_review IS NULL THEN 'DETECTED' ELSE 'UNDER_REVIEW' END, v_asset, v_minor)
        RETURNING id INTO v_transaction;
        INSERT INTO payments.deposits(transaction_id, user_id, wallet_profile_id, wallet_address_id, asset_id,
            asset_network_id, network_id, provider_id, blockchain_tx_hash, transfer_index, credit_event_key,
            token_contract, recipient_address, memo, amount_base_units, token_decimals, amount_minor,
            address_status_at_detection, status, review_reason, status_reason)
        VALUES (v_transaction, v_holder, v_wallet, v_address, v_asset,
            v_mapping, p_network, v_address_provider, p_tx_hash, p_transfer_index,
            CASE WHEN p_transfer_index IS NOT NULL
                 THEN 'deposit:' || v_network_code || ':' || p_tx_hash || ':' || p_transfer_index END,
            p_token, p_recipient, p_memo, p_amount, v_token_decimals, v_minor, v_address_status,
            CASE WHEN v_review IS NULL THEN 'DETECTED' ELSE 'UNDER_REVIEW' END, v_review,
            CASE WHEN p_source = 'CHAIN' THEN 'CHAIN_EVIDENCE' ELSE 'PROVIDER_OBSERVATION' END)
        RETURNING * INTO v_deposit;
        PERFORM deposits.publish(v_deposit.id, 'DEPOSIT_DETECTED', NULL);
        IF v_review IS NOT NULL THEN
            PERFORM deposits.publish(v_deposit.id, 'DEPOSIT_REVIEW_REQUIRED', v_review);
        END IF;
        v_disposition := 'NEW_DEPOSIT';
    END IF;

    IF p_source = 'CHAIN' THEN
        PERFORM deposits.apply_inclusion(v_deposit.id, p_block, p_confirmations, p_finalized, p_evidence_reference,
            p_evidence_sha256);
    END IF;
    RETURN QUERY SELECT deposits.insert_observation(p_source, p_provider, p_webhook, p_provider_network, p_network,
        p_tx_hash, p_transfer_index, p_token, p_recipient, p_memo, p_amount, p_decimals, v_chain_state, p_block,
        p_confirmations, p_finalized, p_evidence_reference, p_evidence_sha256, v_disposition, v_holder,
        v_deposit.id, p_observed_at), v_deposit.id, v_disposition;
END;
$$;

---------------------------------------------------------------------------
-- IMP-P9-002: provider observations (deypay_provider_owner, from
-- integrations.process_provider_webhook)
---------------------------------------------------------------------------
-- Turns a verified WALLET_RECEIVE webhook into a deposit observation. The
-- adapter normalized the transfer into event_data.transfer at intake; the
-- provider's network label is mapped through integrations.provider_networks.
-- Idempotent per webhook. Returns DEPOSIT_RECORDED (new deposit),
-- DEPOSIT_MATCHED (known deposit), DEPOSIT_HELD (kept for review) or
-- DEPOSIT_INVALID (unreadable transfer).
CREATE FUNCTION deposits.record_provider_observation(p_webhook uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_event record;
    v_transfer jsonb;
    v_label text;
    v_network uuid;
    v_family text;
    v_decimals integer;
    v_external text;
    v_amount numeric;
    v_memo text;
    v_result record;
BEGIN
    SELECT w.id, w.provider_id, w.event_type, w.event_data, w.payload_hash, w.received_at, w.signature_verified
    INTO v_event FROM integrations.webhook_events w WHERE w.id = p_webhook;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown webhook' USING ERRCODE = 'DP001';
    END IF;
    IF NOT v_event.signature_verified OR v_event.event_type <> 'WALLET_RECEIVE' THEN
        RAISE EXCEPTION 'not a verified incoming wallet transfer' USING ERRCODE = 'DP001';
    END IF;
    IF EXISTS (SELECT FROM payments.deposit_observations o WHERE o.webhook_event_id = p_webhook) THEN
        RETURN 'DEPOSIT_ALREADY_RECORDED';
    END IF;
    v_transfer := v_event.event_data->'transfer';
    IF jsonb_typeof(v_transfer) = 'object' THEN
        v_label := CASE WHEN (v_transfer->>'network') ~ '^[a-z0-9][a-z0-9_-]{0,31}$' THEN v_transfer->>'network' END;
        SELECT pn.network_id, n.chain_family INTO v_network, v_family
        FROM integrations.provider_networks pn JOIN wallets.networks n ON n.id = pn.network_id
        WHERE pn.provider_id = v_event.provider_id AND pn.provider_network_code = v_label AND pn.retired_at IS NULL;
        v_amount := CASE WHEN jsonb_typeof(v_transfer->'amount') = 'string'
                          AND (v_transfer->>'amount') ~ '^[1-9][0-9]{0,77}$' THEN (v_transfer->>'amount')::numeric END;
        v_decimals := CASE WHEN jsonb_typeof(v_transfer->'decimals') = 'number'
                            AND (v_transfer->>'decimals') ~ '^[0-9]{1,2}$' THEN (v_transfer->>'decimals')::integer END;
        -- PostgreSQL regular expressions allow at most 255 repetitions.
        v_external := CASE WHEN (v_transfer->>'external_wallet') ~ '^[!-~]+$'
                                AND length(v_transfer->>'external_wallet') <= 512
                           THEN v_transfer->>'external_wallet' END;
        v_memo := CASE WHEN jsonb_typeof(v_transfer->'memo') = 'string' AND deposits.printable(v_transfer->>'memo', 128)
                       THEN v_transfer->>'memo' END;
    END IF;
    SELECT * INTO v_result FROM deposits.observe_transfer('PROVIDER_WEBHOOK', v_event.provider_id, v_event.id,
        coalesce(v_label, CASE WHEN (v_transfer->>'network') ~ '^[!-~]{1,64}$' THEN v_transfer->>'network' END),
        v_network,
        deposits.canonical_tx_hash(v_family, v_transfer->>'tx_hash'), NULL,
        wallets.canonical_address(v_family, v_transfer->>'token'),
        wallets.canonical_address(v_family, v_transfer->>'recipient'), v_memo, v_amount, v_decimals, v_external,
        NULL, NULL, NULL, 'webhook:' || v_event.id::text, decode(v_event.payload_hash, 'hex'), v_event.received_at);
    RETURN CASE v_result.disposition WHEN 'NEW_DEPOSIT' THEN 'DEPOSIT_RECORDED' WHEN 'MATCHED_DEPOSIT' THEN 'DEPOSIT_MATCHED'
                                     WHEN 'INVALID' THEN 'DEPOSIT_INVALID' ELSE 'DEPOSIT_HELD' END;
END;
$$;

-- Phase 8's webhook processor, extended for incoming wallet transfers. A
-- WALLET_RECEIVE event with a normalized transfer becomes a deposit
-- observation (never a credit); everything else is unchanged.
CREATE OR REPLACE FUNCTION integrations.process_provider_webhook(p_job uuid, p_lease uuid) RETURNS text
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
    ELSIF v_event.event_type = 'WALLET_RECEIVE' AND jsonb_typeof(v_event.event_data->'transfer') = 'object' THEN
        v_outcome := deposits.record_provider_observation(v_event.id);
    ELSIF v_event.event_type = 'WALLET_RECEIVE' THEN
        v_outcome := 'DEPOSIT_TRANSFER_MISSING';
    ELSIF v_event.event_type = 'WALLET_SEND' THEN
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
        -- The deposit pipeline keeps its own review queue for held observations.
        UPDATE integrations.webhook_events w SET
            processing_status = CASE WHEN v_outcome IN ('APPLIED','UNCHANGED','REVIEW','DEPOSIT_RECORDED',
                'DEPOSIT_MATCHED','DEPOSIT_HELD','DEPOSIT_ALREADY_RECORDED') THEN 'PROCESSED' ELSE 'UNDER_REVIEW' END,
            processed_at = CASE WHEN v_outcome IN ('APPLIED','UNCHANGED','REVIEW','DEPOSIT_RECORDED',
                'DEPOSIT_MATCHED','DEPOSIT_HELD','DEPOSIT_ALREADY_RECORDED') THEN clock_timestamp() END,
            provider_operation_id = v_operation, processing_outcome = v_outcome
        WHERE w.id = v_event.id;
    END IF;
    UPDATE integrations.jobs j SET status = 'SUCCEEDED', lease_token = NULL, locked_until = NULL, last_error = NULL
    WHERE j.id = p_job;
    RETURN v_outcome;
END;
$$;

---------------------------------------------------------------------------
-- IMP-P9-004: chain evidence (deypay_deposit_observer)
---------------------------------------------------------------------------
-- Deposits that need chain evidence, oldest evidence first: those not yet
-- final, held ones whose finality is open, and, when p_credited_within is
-- positive, credited deposits that recent so post-credit reorganizations are
-- detected. Each is offered again after p_recheck_seconds.
CREATE FUNCTION deposits.verification_work(p_limit integer, p_recheck_seconds integer, p_credited_within integer)
RETURNS TABLE(deposit_id uuid, network_code text, chain_family text, tx_hash text, transfer_index text,
    token_contract text, recipient_address text, memo text, amount_base_units text, status text,
    finality_status text, block_reference text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
BEGIN
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_recheck_seconds IS NULL
       OR p_recheck_seconds NOT BETWEEN 10 AND 86400 OR p_credited_within IS NULL
       OR p_credited_within NOT BETWEEN 0 AND 2592000 THEN
        RAISE EXCEPTION 'invalid verification request' USING ERRCODE = 'DP001';
    END IF;
    RETURN QUERY
    SELECT d.id, n.code, n.chain_family, d.blockchain_tx_hash, d.transfer_index, d.token_contract,
           d.recipient_address, d.memo, d.amount_base_units::text, d.status::text, d.finality_status, d.block_reference
    FROM payments.deposits d JOIN wallets.networks n ON n.id = d.network_id
    WHERE (d.status IN ('DETECTED','CONFIRMING')
           OR (d.status IN ('UNDER_REVIEW','REORG_REVIEW')
               AND d.finality_status IN ('UNVERIFIED','PENDING','MISSING','INVALIDATED'))
           OR (d.status = 'CREDITED' AND p_credited_within > 0
               AND d.credited_at > clock_timestamp() - make_interval(secs => p_credited_within)))
      AND (d.last_evidence_at IS NULL
           OR d.last_evidence_at <= clock_timestamp() - make_interval(secs => p_recheck_seconds))
    ORDER BY d.last_evidence_at NULLS FIRST, d.id
    LIMIT p_limit;
END;
$$;

-- One token transfer found on chain: network, transaction, discriminator,
-- token contract, recipient (and memo), amount in token base units, the block
-- that includes it, its confirmations and whether the observer attests
-- finality under the network's policy. Returns the deposit and disposition.
CREATE FUNCTION deposits.record_chain_transfer(p_network text, p_tx_hash text, p_transfer_index text,
    p_token_contract text, p_recipient text, p_memo text, p_amount text, p_block text, p_confirmations integer,
    p_finalized boolean, p_evidence_reference text, p_evidence_sha256 bytea, p_observed_at timestamptz)
RETURNS TABLE(deposit_id uuid, disposition text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_network uuid;
    v_family text;
    v_tx text;
    v_index text;
    v_token text;
    v_recipient text;
    v_result record;
BEGIN
    SELECT n.id, n.chain_family INTO v_network, v_family FROM wallets.networks n WHERE n.code = p_network;
    v_tx := deposits.canonical_tx_hash(v_family, p_tx_hash);
    v_index := deposits.canonical_transfer_index(v_family, p_transfer_index);
    v_token := wallets.canonical_address(v_family, p_token_contract);
    v_recipient := wallets.canonical_address(v_family, p_recipient);
    IF v_network IS NULL OR v_tx IS NULL OR v_index IS NULL OR v_token IS NULL OR v_recipient IS NULL
       OR p_amount IS NULL OR p_amount !~ '^[1-9][0-9]{0,77}$'
       OR (p_memo IS NOT NULL AND NOT deposits.printable(p_memo, 128))
       OR p_block IS NULL OR p_block !~ '^[!-~]{1,128}$' OR p_finalized IS NULL
       OR (p_confirmations IS NOT NULL AND p_confirmations < 0)
       OR NOT deposits.printable(p_evidence_reference, 512)
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32
       OR p_observed_at IS NULL OR p_observed_at > clock_timestamp() + interval '5 minutes' THEN
        RAISE EXCEPTION 'invalid chain transfer evidence' USING ERRCODE = 'DP001';
    END IF;
    SELECT * INTO v_result FROM deposits.observe_transfer('CHAIN', NULL, NULL, NULL, v_network, v_tx, v_index,
        v_token, v_recipient, p_memo, p_amount::numeric, NULL, NULL, p_block, p_confirmations, p_finalized,
        p_evidence_reference, p_evidence_sha256, p_observed_at);
    RETURN QUERY SELECT v_result.deposit_id, v_result.disposition;
END;
$$;

-- The chain shows that a deposit's transfer is not there (NOT_FOUND, which can
-- be transient) or did not happen (FAILED: the transaction failed or is final
-- without this transfer). Before finality, NOT_FOUND keeps it waiting and
-- FAILED sends it to review for an operator to confirm. After finality either
-- is a contradiction.
CREATE FUNCTION deposits.record_chain_absence(p_deposit uuid, p_state text, p_evidence_reference text,
    p_evidence_sha256 bytea, p_observed_at timestamptz)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v payments.deposits%ROWTYPE;
    v_outcome text;
BEGIN
    IF p_state IS NULL OR p_state NOT IN ('NOT_FOUND','FAILED') OR NOT deposits.printable(p_evidence_reference, 512)
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32
       OR p_observed_at IS NULL OR p_observed_at > clock_timestamp() + interval '5 minutes' THEN
        RAISE EXCEPTION 'invalid chain absence evidence' USING ERRCODE = 'DP001';
    END IF;
    SELECT d.* INTO v FROM payments.deposits d WHERE d.id = p_deposit FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown deposit' USING ERRCODE = 'DP002';
    END IF;
    PERFORM deposits.insert_observation('CHAIN', NULL, NULL, NULL, v.network_id, v.blockchain_tx_hash,
        v.transfer_index, v.token_contract, v.recipient_address, v.memo, v.amount_base_units, NULL, p_state, NULL,
        NULL, NULL, p_evidence_reference, p_evidence_sha256, 'CHAIN_STATUS', v.user_id, v.id, p_observed_at);
    IF v.status IN ('REJECTED','FAILED','REVERSED') THEN
        RETURN 'IGNORED';
    END IF;
    IF v.finality_status = 'FINAL' OR v.status IN ('CREDITED','REORG_REVIEW') THEN
        RETURN deposits.contradict(v.id, 'FINALITY_CONTRADICTED');
    END IF;
    IF p_state = 'FAILED' THEN
        -- Never credited; an operator confirms the failure (resolve_review
        -- FAIL), so one source's report cannot end a deposit irreversibly.
        v_outcome := CASE WHEN v.transfer_index IS NULL THEN 'PROVIDER_EVIDENCE_UNCONFIRMED'
                          ELSE 'CHAIN_TRANSFER_FAILED' END;
        UPDATE payments.deposits d SET status = 'UNDER_REVIEW', finality_status = 'FAILED',
            review_reason = coalesce(d.review_reason, v_outcome),
            finality_evidence_reference = p_evidence_reference, finality_evidence_sha256 = p_evidence_sha256,
            last_evidence_at = clock_timestamp(), status_reason = v_outcome,
            status_actor_type = 'SYSTEM', status_actor_id = NULL
        WHERE d.id = v.id;
        IF v.status <> 'UNDER_REVIEW' THEN
            PERFORM deposits.publish(v.id, 'DEPOSIT_REVIEW_REQUIRED', v_outcome);
        END IF;
        v_outcome := 'UNDER_REVIEW';
    ELSE
        UPDATE payments.deposits d SET finality_status = 'MISSING',
            status = CASE WHEN d.status = 'DETECTED' THEN 'CONFIRMING' ELSE d.status END,
            finality_evidence_reference = p_evidence_reference, finality_evidence_sha256 = p_evidence_sha256,
            last_evidence_at = clock_timestamp(),
            status_reason = CASE WHEN d.status = 'DETECTED' THEN 'CHAIN_TRANSFER_NOT_FOUND' ELSE d.status_reason END
        WHERE d.id = v.id;
        v_outcome := 'MISSING';
    END IF;
    RETURN v_outcome;
END;
$$;

---------------------------------------------------------------------------
-- IMP-P9-005/006/007: crediting (deypay_deposit_processor)
---------------------------------------------------------------------------
-- Deposits ready to credit: final, cleared and not credited, oldest first,
-- skipping those waiting out a backoff.
CREATE FUNCTION deposits.credit_work(p_limit integer) RETURNS TABLE(deposit_id uuid)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT d.id FROM payments.deposits d
    WHERE d.status = 'SCREENING' AND d.screening_status = 'CLEARED' AND d.credit_journal_id IS NULL
      AND (d.next_credit_attempt_at IS NULL OR d.next_credit_attempt_at <= clock_timestamp())
    ORDER BY d.next_credit_attempt_at NULLS FIRST, d.detected_at, d.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 100);
$$;

-- Credits one deposit, at most once. The customer eligibility guard and the
-- wallet row are locked (shared) first, then the deposit, and every condition
-- is re-checked under those locks (P9-REV-001). The
-- ledger posting, the CREDITED status, the transaction completion and the
-- DEPOSIT_CREDITED event commit together or not at all.
--
-- Outcomes: CREDITED; ALREADY_CREDITED; NOT_READY; WAITING:<reason> for
-- platform-wide gates (deposits not enabled, asset on hold or unavailable,
-- network unavailable, custody account not open), retried with backoff;
-- REVIEW:<reason> for customer-specific blocks and refused postings.
CREATE FUNCTION deposits.credit_deposit(p_deposit uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_wallet uuid;
    v_asset_network uuid;
    v payments.deposits%ROWTYPE;
    v_blocker text;
    v_instance text;
    v_posted record;
    v_hold text;
BEGIN
    SELECT d.wallet_profile_id, d.asset_network_id INTO v_wallet, v_asset_network
    FROM payments.deposits d WHERE d.id = p_deposit;
    IF v_wallet IS NULL THEN
        RAISE EXCEPTION 'unknown deposit' USING ERRCODE = 'DP002';
    END IF;
    v_blocker := wallets.lock_receive_blocker(v_wallet, v_asset_network);
    SELECT d.* INTO v FROM payments.deposits d WHERE d.id = p_deposit FOR UPDATE;
    IF v.credit_journal_id IS NOT NULL THEN
        RETURN 'ALREADY_CREDITED';
    END IF;
    IF v.status <> 'SCREENING' OR v.finality_status <> 'FINAL' OR v.screening_status <> 'CLEARED'
       OR v.transfer_index IS NULL OR v.amount_minor IS NULL THEN
        RETURN 'NOT_READY';
    END IF;
    IF v_blocker IN ('WALLET_UNKNOWN','WALLET_NOT_RECEIVABLE','ACCOUNT_RESTRICTED','KYC_REQUIRED') THEN
        v_hold := v_blocker;
    ELSIF v_blocker IS NOT NULL THEN
        UPDATE payments.deposits d SET credit_blocker = v_blocker, credit_attempts = d.credit_attempts + 1,
            next_credit_attempt_at = clock_timestamp()
                + make_interval(secs => least(3600, 60 * (1 << least(d.credit_attempts, 6))))
        WHERE d.id = v.id;
        RETURN 'WAITING:' || v_blocker;
    ELSE
        SELECT lower(p.provider_code) || '.' || n.code INTO v_instance
        FROM integrations.providers p, wallets.networks n WHERE p.id = v.provider_id AND n.id = v.network_id;
        BEGIN
            SELECT * INTO STRICT v_posted FROM ledger.credit_deposit(v.credit_event_key, v.user_id, v.asset_id,
                v.amount_minor::text, v_instance, v.transaction_id, v.id);
        EXCEPTION
            WHEN SQLSTATE 'LE008' THEN
                UPDATE payments.deposits d SET credit_blocker = 'CUSTODY_ACCOUNT_MISSING',
                    credit_attempts = d.credit_attempts + 1,
                    next_credit_attempt_at = clock_timestamp()
                        + make_interval(secs => least(3600, 60 * (1 << least(d.credit_attempts, 6))))
                WHERE d.id = v.id;
                RETURN 'WAITING:CUSTODY_ACCOUNT_MISSING';
            WHEN SQLSTATE 'LE014' THEN
                v_hold := 'CREDIT_NOT_PERMITTED';
            WHEN SQLSTATE 'LE003' THEN
                v_hold := 'LEDGER_ACCOUNT_UNAVAILABLE';
            WHEN SQLSTATE 'LE004' THEN
                v_hold := 'LEDGER_EVENT_CONFLICT';
            -- Deterministic refusals: retrying would only repeat them.
            WHEN SQLSTATE 'LE001' OR SQLSTATE 'LE006' OR SQLSTATE 'LE011' OR SQLSTATE 'LE012' THEN
                v_hold := 'LEDGER_POSTING_REFUSED';
        END;
    END IF;
    IF v_hold IS NOT NULL THEN
        UPDATE payments.deposits d SET status = 'UNDER_REVIEW', review_reason = v_hold, credit_blocker = NULL,
            next_credit_attempt_at = NULL, status_reason = v_hold, status_actor_type = 'SYSTEM', status_actor_id = NULL
        WHERE d.id = v.id;
        PERFORM deposits.publish(v.id, 'DEPOSIT_REVIEW_REQUIRED', v_hold);
        RETURN 'REVIEW:' || v_hold;
    END IF;
    UPDATE payments.deposits d SET status = 'CREDITED', credit_journal_id = v_posted.journal_id,
        credited_at = greatest(v_posted.posted_at, d.detected_at), credit_blocker = NULL,
        next_credit_attempt_at = NULL,
        status_reason = CASE WHEN v_posted.replayed THEN 'LEDGER_REPLAY' ELSE 'LEDGER_CREDIT' END,
        status_actor_type = 'SYSTEM', status_actor_id = NULL
    WHERE d.id = v.id;
    PERFORM deposits.publish(v.id, 'DEPOSIT_CREDITED', NULL);
    RETURN CASE WHEN v_posted.replayed THEN 'ALREADY_CREDITED' ELSE 'CREDITED' END;
END;
$$;

---------------------------------------------------------------------------
-- IMP-P9-005/009: operator decisions (deypay_ledger_controller, for the
-- operator bound to the session's login)
---------------------------------------------------------------------------
-- A compliance decision on one deposit. CLEARED lets the processor credit it
-- once it is final and eligible; REJECTED ends it without a credit. Decisions
-- are final and an operator never decides their own deposit.
CREATE FUNCTION deposits.decide_screening(p_deposit uuid, p_decision text, p_reason text, p_actor uuid)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_operator uuid := ledger.authenticated_operator(p_actor, 'DEPOSIT_SCREENING_DECIDE');
    v payments.deposits%ROWTYPE;
BEGIN
    IF p_decision IS NULL OR p_decision NOT IN ('CLEARED','REJECTED') OR NOT deposits.printable(p_reason, 500) THEN
        RAISE EXCEPTION 'a decision and a reason are required' USING ERRCODE = 'DP001';
    END IF;
    SELECT d.* INTO v FROM payments.deposits d WHERE d.id = p_deposit FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown deposit' USING ERRCODE = 'DP002';
    END IF;
    IF v.user_id = v_operator THEN
        RAISE EXCEPTION 'an operator cannot decide their own deposit' USING ERRCODE = 'DP004';
    END IF;
    IF v.screening_status <> 'PENDING' THEN
        IF v.screening_status = p_decision THEN
            RETURN p_decision;
        END IF;
        RAISE EXCEPTION 'this deposit''s screening is already decided' USING ERRCODE = 'DP003';
    END IF;
    IF v.status NOT IN ('DETECTED','CONFIRMING','SCREENING','UNDER_REVIEW') THEN
        RAISE EXCEPTION 'a % deposit cannot be screened', lower(v.status) USING ERRCODE = 'DP003';
    END IF;
    INSERT INTO payments.deposit_screening_decisions(deposit_id, decision, decided_by, reason)
    VALUES (v.id, p_decision, v_operator, p_reason);
    UPDATE payments.deposits d SET screening_status = p_decision, screened_at = clock_timestamp(),
        status = CASE WHEN p_decision = 'REJECTED' THEN 'REJECTED' ELSE d.status END,
        review_reason = CASE WHEN p_decision = 'REJECTED' THEN NULL ELSE d.review_reason END,
        credit_blocker = NULL, next_credit_attempt_at = NULL,
        status_reason = 'SCREENING_' || p_decision, status_actor_type = 'ADMIN', status_actor_id = v_operator
    WHERE d.id = v.id;
    PERFORM deposits.audit(v_operator, 'DEPOSIT_SCREENING_' || p_decision, v.id, p_reason, NULL);
    RETURN p_decision;
END;
$$;

-- Resolves a review:
--   RESUME     an UNDER_REVIEW deposit returns to the stage its finality allows
--              (never for an amount that is not representable);
--   FAIL       an UNDER_REVIEW deposit ends without a credit;
--   REINSTATE  a REORG_REVIEW deposit whose transfer is final again;
--   REVERSED   a REORG_REVIEW deposit whose credit an approved correction has
--              reversed (the reversing journal must be posted).
CREATE FUNCTION deposits.resolve_review(p_deposit uuid, p_resolution text, p_reason text, p_actor uuid)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
    v_operator uuid := ledger.authenticated_operator(p_actor, 'DEPOSIT_REVIEW_RESOLVE');
    v payments.deposits%ROWTYPE;
    v_next text;
BEGIN
    IF p_resolution IS NULL OR p_resolution NOT IN ('RESUME','FAIL','REINSTATE','REVERSED')
       OR NOT deposits.printable(p_reason, 500) THEN
        RAISE EXCEPTION 'a resolution and a reason are required' USING ERRCODE = 'DP001';
    END IF;
    SELECT d.* INTO v FROM payments.deposits d WHERE d.id = p_deposit FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown deposit' USING ERRCODE = 'DP002';
    END IF;
    IF v.user_id = v_operator THEN
        RAISE EXCEPTION 'an operator cannot resolve their own deposit' USING ERRCODE = 'DP004';
    END IF;
    IF p_resolution = 'RESUME' THEN
        v_next := deposits.progress_status(v.finality_status);
        IF v.status <> 'UNDER_REVIEW' OR v_next IS NULL OR v.amount_minor IS NULL THEN
            RAISE EXCEPTION 'this deposit cannot resume' USING ERRCODE = 'DP003';
        END IF;
    ELSIF p_resolution = 'FAIL' THEN
        IF v.status <> 'UNDER_REVIEW' THEN
            RAISE EXCEPTION 'only a deposit under review can be failed' USING ERRCODE = 'DP003';
        END IF;
        v_next := 'FAILED';
    ELSIF p_resolution = 'REINSTATE' THEN
        IF v.status <> 'REORG_REVIEW' OR v.finality_status <> 'FINAL' THEN
            RAISE EXCEPTION 'only a final deposit in reorganization review can be reinstated' USING ERRCODE = 'DP003';
        END IF;
        v_next := 'CREDITED';
    ELSE
        IF v.status <> 'REORG_REVIEW' OR ledger.reversal_of(v.credit_journal_id) IS NULL THEN
            RAISE EXCEPTION 'a posted reversal of this deposit''s credit is required' USING ERRCODE = 'DP003';
        END IF;
        v_next := 'REVERSED';
    END IF;
    UPDATE payments.deposits d SET status = v_next, review_reason = NULL, credit_blocker = NULL,
        next_credit_attempt_at = NULL, status_reason = 'REVIEW_' || p_resolution, status_actor_type = 'ADMIN',
        status_actor_id = v_operator
    WHERE d.id = v.id;
    PERFORM deposits.audit(v_operator, 'DEPOSIT_REVIEW_' || p_resolution, v.id, p_reason,
        jsonb_build_object('previous_status', v.status, 'review_reason', v.review_reason));
    RETURN v_next;
END;
$$;

---------------------------------------------------------------------------
-- IMP-P9-008: customer interface (deypay_app; the authenticated customer)
---------------------------------------------------------------------------
-- The customer's deposits, newest first, 1–100 per page, after the cursor
-- deposit (one of their own). Includes held deposits; never other customers'.
CREATE FUNCTION deposits.customer_deposits(p_customer uuid, p_cursor uuid, p_limit integer)
RETURNS TABLE(deposit_id uuid, reference text, status text, asset text, accounting_precision smallint,
    amount_minor text, network_code text, network_name text, chain_family text, tx_hash text,
    recipient_address text, memo text, confirmations integer, required_confirmations integer,
    detected_at text, credited_at text, updated_at text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_after_time timestamptz;
    v_after_id uuid;
BEGIN
    IF p_customer IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN
        RAISE EXCEPTION 'invalid page request' USING ERRCODE = 'DP001';
    END IF;
    IF p_cursor IS NOT NULL THEN
        SELECT d.detected_at, d.id INTO v_after_time, v_after_id FROM payments.deposits d
        WHERE d.id = p_cursor AND d.user_id = p_customer;
        IF v_after_id IS NULL THEN
            RAISE EXCEPTION 'unknown cursor' USING ERRCODE = 'DP001';
        END IF;
    END IF;
    RETURN QUERY
    SELECT d.id, t.public_reference, d.status::text, a.symbol, a.accounting_precision, d.amount_minor::text, n.code,
           n.name, n.chain_family, d.blockchain_tx_hash, d.recipient_address, d.memo, d.confirmations,
           n.required_confirmations, deposits.utc(d.detected_at), deposits.utc(d.credited_at), deposits.utc(d.updated_at)
    FROM payments.deposits d
    JOIN payments.transactions t ON t.id = d.transaction_id
    JOIN wallets.assets a ON a.id = d.asset_id
    JOIN wallets.networks n ON n.id = d.network_id
    WHERE d.user_id = p_customer
      AND (v_after_id IS NULL OR (d.detected_at, d.id) < (v_after_time, v_after_id))
    ORDER BY d.detected_at DESC, d.id DESC
    LIMIT p_limit;
END;
$$;

CREATE FUNCTION deposits.customer_deposit(p_customer uuid, p_deposit uuid)
RETURNS TABLE(deposit_id uuid, reference text, status text, asset text, accounting_precision smallint,
    amount_minor text, network_code text, network_name text, chain_family text, tx_hash text,
    recipient_address text, memo text, confirmations integer, required_confirmations integer,
    detected_at text, credited_at text, updated_at text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT d.id, t.public_reference, d.status::text, a.symbol, a.accounting_precision, d.amount_minor::text, n.code,
           n.name, n.chain_family, d.blockchain_tx_hash, d.recipient_address, d.memo, d.confirmations,
           n.required_confirmations, deposits.utc(d.detected_at), deposits.utc(d.credited_at), deposits.utc(d.updated_at)
    FROM payments.deposits d
    JOIN payments.transactions t ON t.id = d.transaction_id
    JOIN wallets.assets a ON a.id = d.asset_id
    JOIN wallets.networks n ON n.id = d.network_id
    WHERE p_customer IS NOT NULL AND d.id = p_deposit AND d.user_id = p_customer;
$$;

---------------------------------------------------------------------------
-- IMP-P9-009: deposit reconciliation (deypay_ledger_controller, within a
-- reconciliation run started by the operator; ledger spec §30)
---------------------------------------------------------------------------
-- Records, as reconciliation items with cases for every discrepancy:
--   * each deposit credited in the period against its ledger journal (event
--     type, chain transfer key and the amount credited to the customer);
--   * DEPOSIT_CREDITED journals posted in the period that no deposit records;
--   * open deposits older than p_stale_after (stalled confirmation, screening
--     or crediting), deposits under review and in reorganization review;
--   * observations recorded in the period that could not be attributed.
-- It reads; it never posts, corrects or changes a deposit. Returns the number
-- of discrepancies.
CREATE FUNCTION operations.reconcile_deposits(p_run uuid, p_stale_after interval) RETURNS integer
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
        SELECT d.id, d.credit_event_key, d.asset_id, d.amount_minor, j.id AS journal, j.event_type,
               ev.economic_event_key,
               (SELECT sum(e.amount_minor) FROM ledger.entries e JOIN ledger.accounts a ON a.id = e.account_id
                WHERE e.journal_id = j.id AND e.direction = 'CREDIT' AND a.owner_type = 'CUSTOMER'
                  AND a.owner_id = d.user_id AND a.customer_role = 'AVAILABLE' AND a.asset_id = d.asset_id) AS credited
        FROM payments.deposits d
        LEFT JOIN ledger.journals j ON j.id = d.credit_journal_id
        LEFT JOIN ledger.accounting_events ev ON ev.id = j.accounting_event_id
        WHERE d.credited_at >= run.period_start AND d.credited_at < run.period_end
        ORDER BY d.credited_at, d.id
    LOOP
        outcome := CASE WHEN item.journal IS NULL OR item.event_type <> 'DEPOSIT_CREDITED'
                             OR item.economic_event_key IS DISTINCT FROM item.credit_event_key THEN 'INTEGRITY_VIOLATION'
                        WHEN item.credited IS DISTINCT FROM item.amount_minor THEN 'AMOUNT_MISMATCH'
                        ELSE 'MATCHED' END;
        PERFORM operations.record_item(run.id, outcome,
            CASE outcome WHEN 'MATCHED' THEN NULL WHEN 'AMOUNT_MISMATCH' THEN 'DEPOSIT_CREDIT_AMOUNT'
                         ELSE 'DEPOSIT_CREDIT_JOURNAL' END,
            'CRITICAL', NULL, item.journal, item.credit_event_key, NULL, now(), item.asset_id, item.credited,
            item.amount_minor, jsonb_build_object('check', 'DEPOSIT_CREDIT', 'deposit_id', item.id));
        IF outcome <> 'MATCHED' THEN
            found_count := found_count + 1;
        END IF;
    END LOOP;
    FOR item IN
        SELECT j.id AS journal, ev.economic_event_key, e.asset_id, e.amount_minor
        FROM ledger.journals j
        JOIN ledger.accounting_events ev ON ev.id = j.accounting_event_id
        JOIN ledger.entries e ON e.journal_id = j.id AND e.direction = 'CREDIT'
        WHERE j.event_type = 'DEPOSIT_CREDITED' AND j.posted_at >= run.period_start AND j.posted_at < run.period_end
          AND NOT EXISTS (SELECT FROM payments.deposits d WHERE d.credit_journal_id = j.id)
        ORDER BY j.posting_sequence
    LOOP
        PERFORM operations.record_item(run.id, 'MISSING_INTERNAL', 'CREDIT_WITHOUT_DEPOSIT', 'CRITICAL', NULL,
            item.journal, item.economic_event_key, NULL, now(), item.asset_id, item.amount_minor, NULL,
            jsonb_build_object('check', 'DEPOSIT_CREDIT'));
        found_count := found_count + 1;
    END LOOP;
    FOR item IN
        SELECT d.id, d.status, d.review_reason, d.finality_status, d.screening_status, d.credit_blocker,
               d.credit_event_key, d.asset_id, d.amount_minor, d.detected_at
        FROM payments.deposits d
        WHERE d.status IN ('UNDER_REVIEW','REORG_REVIEW')
           OR (d.status IN ('DETECTED','CONFIRMING','SCREENING') AND d.detected_at <= now() - p_stale_after)
        ORDER BY d.detected_at, d.id
    LOOP
        PERFORM operations.record_item(run.id,
            CASE item.status WHEN 'REORG_REVIEW' THEN 'INTEGRITY_VIOLATION' ELSE 'MISSING_EXTERNAL' END,
            CASE item.status WHEN 'REORG_REVIEW' THEN 'DEPOSIT_REORG' WHEN 'UNDER_REVIEW' THEN 'DEPOSIT_UNDER_REVIEW'
                             ELSE 'DEPOSIT_STALLED' END,
            CASE item.status WHEN 'REORG_REVIEW' THEN 'CRITICAL' WHEN 'UNDER_REVIEW' THEN 'HIGH' ELSE 'MEDIUM' END,
            NULL, NULL, coalesce(item.credit_event_key, 'deposit-record:' || item.id::text), NULL, item.detected_at,
            item.asset_id, item.amount_minor, NULL,
            jsonb_build_object('check', 'DEPOSIT_PROGRESS', 'deposit_id', item.id, 'status', item.status,
                'review_reason', item.review_reason, 'finality_status', item.finality_status,
                'screening_status', item.screening_status, 'credit_blocker', item.credit_blocker));
        found_count := found_count + 1;
    END LOOP;
    FOR item IN
        SELECT o.id, o.disposition, o.source, o.evidence_sha256, o.observed_at, o.network_id, o.tx_hash,
               o.amount_base_units, o.attributed_user_id
        FROM payments.deposit_observations o
        WHERE o.recorded_at >= run.period_start AND o.recorded_at < run.period_end
          AND o.disposition NOT IN ('NEW_DEPOSIT','MATCHED_DEPOSIT','CHAIN_STATUS')
        ORDER BY o.recorded_at, o.id
    LOOP
        PERFORM operations.record_item(run.id, 'MISSING_INTERNAL', 'DEPOSIT_' || item.disposition, 'HIGH', NULL,
            NULL, 'deposit-observation:' || item.id::text, item.evidence_sha256, item.observed_at, NULL, NULL, NULL,
            jsonb_build_object('check', 'DEPOSIT_ATTRIBUTION', 'observation_id', item.id, 'source', item.source,
                'network_id', item.network_id, 'tx_hash', item.tx_hash,
                'amount_base_units', item.amount_base_units::text, 'attributed_user_id', item.attributed_user_id));
        found_count := found_count + 1;
    END LOOP;
    RETURN found_count;
END;
$$;

REVOKE ALL ON FUNCTION operations.reconcile_deposits(uuid, interval) FROM PUBLIC;

-- PostgreSQL grants EXECUTE to PUBLIC by default; deposit functions are
-- granted explicitly by infrastructure/postgres/deposit-grants.psql.
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA deposits FROM PUBLIC;
