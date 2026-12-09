-- Batch 1, production wallet completion: provider-backed internal transfers,
-- deposit recovery without webhooks, provider and chain balance
-- synchronization, per-customer custody shortfalls, the provider-environment
-- readiness probe.
--
-- Internal transfers (replacing the ledger-only model of
-- 202611271601_internal_transfers.sql, whose execution path stays refused by
-- the shipped NoApprovedPolicy gate):
--
--   sender:    quote (route + fees) ─WITHDRAWAL challenge─▶ proof ─submit─▶
--              RESERVED ─executor─▶ SUBMITTING ─▶ SUBMITTED ─▶ CONFIRMING
--              ─chain verifier, final exact transfer to the recipient's
--              custodial address─▶ COMPLETED (reservation settled: amount to
--              custody, fees to revenue, actual network cost to expense)
--   recipient: the same on-chain transfer arrives at the recipient's own
--              custodial address and is credited once, through the deposit
--              pipeline only (chain finality, screening, CUSTOMER_CREDIT).
--
-- Every customer holds their own OnSwitch wallet, so an internal transfer is
-- an on-chain transfer between two DEYPAY custodial wallets on one network.
-- The sender's settlement credits the custody account `<provider>.<network>`
-- with the amount and the recipient's deposit debits it by the same amount:
-- the ledger custody balance and the chain move together and the recipient is
-- credited exactly once (the settlement never credits a customer).
--
-- New error codes (mapped in deypay-finops):
--   WD022 the sender's custodial balance on every possible route is too low
--   WD023 custodial balances are being synchronized; retry shortly
--   WD024 the account's balance is under custody review (shortfall)
--   WD026 the recipient cannot receive this asset
--   WD027 a transfer to oneself

---------------------------------------------------------------------------
-- Provider environment: a probe that never raises (readiness, not policy)
---------------------------------------------------------------------------
-- The declared environment of this database, or NULL when none is declared.
-- Workers use it to report an actionable readiness failure instead of
-- running jobs that would each fail with PV001.
CREATE FUNCTION integrations.environment_status() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT e.environment FROM integrations.provider_environment e;
$$;

---------------------------------------------------------------------------
-- Internal transfer configuration (database administrator, change control)
---------------------------------------------------------------------------
ALTER TABLE payments.fee_schedules DROP CONSTRAINT fee_schedules_operation_type_check;
ALTER TABLE payments.fee_schedules ADD CONSTRAINT fee_schedules_operation_type_check
    CHECK (operation_type IN ('WITHDRAWAL','INTERNAL_TRANSFER'));

-- Provider execution of internal transfers on one token and network, with
-- its approval and per-transfer ceiling. Nothing is seeded.
CREATE TABLE payments.internal_transfer_activations (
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
CREATE UNIQUE INDEX one_active_internal_transfer_activation ON payments.internal_transfer_activations(asset_network_id)
    WHERE deactivated_at IS NULL;
CREATE TRIGGER internal_transfer_activation_history BEFORE UPDATE ON payments.internal_transfer_activations
    FOR EACH ROW
    WHEN (OLD.deactivated_at IS NOT NULL
          OR (OLD.id, OLD.asset_network_id, OLD.approval_reference, OLD.max_operation_minor, OLD.activated_by,
              OLD.activated_at)
             IS DISTINCT FROM
             (NEW.id, NEW.asset_network_id, NEW.approval_reference, NEW.max_operation_minor, NEW.activated_by,
              NEW.activated_at))
    EXECUTE FUNCTION audit.reject_mutation();
CREATE TRIGGER no_internal_transfer_activation_delete BEFORE DELETE OR TRUNCATE
    ON payments.internal_transfer_activations FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- The counterparty of an internal transfer: the recipient customer and the
-- custodial address the transfer is sent to. NULL for an external withdrawal.
ALTER TABLE payments.withdrawal_quotes
    ADD COLUMN recipient_user_id uuid REFERENCES identity.users,
    ADD COLUMN recipient_wallet_address_id uuid REFERENCES wallets.wallet_addresses,
    ADD CONSTRAINT withdrawal_quote_counterparty CHECK ((recipient_user_id IS NULL) = (recipient_wallet_address_id IS NULL)
        AND recipient_user_id IS DISTINCT FROM user_id);
ALTER TABLE payments.withdrawals
    ADD COLUMN recipient_user_id uuid REFERENCES identity.users,
    ADD COLUMN recipient_wallet_address_id uuid REFERENCES wallets.wallet_addresses,
    ADD CONSTRAINT withdrawal_counterparty CHECK ((recipient_user_id IS NULL) = (recipient_wallet_address_id IS NULL)
        AND recipient_user_id IS DISTINCT FROM user_id);
CREATE INDEX withdrawals_incoming ON payments.withdrawals(recipient_user_id, created_at DESC, id DESC)
    WHERE recipient_user_id IS NOT NULL;
CREATE INDEX withdrawals_chain_transfer ON payments.withdrawals(network_id, transaction_hash)
    WHERE transaction_hash IS NOT NULL;

CREATE FUNCTION withdrawals.guard_counterparty() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF (NEW.recipient_user_id, NEW.recipient_wallet_address_id)
       IS DISTINCT FROM (OLD.recipient_user_id, OLD.recipient_wallet_address_id) THEN
        RAISE EXCEPTION 'the counterparty of a transfer never changes' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_quote_counterparty BEFORE UPDATE ON payments.withdrawal_quotes
    FOR EACH ROW EXECUTE FUNCTION withdrawals.guard_counterparty();
CREATE TRIGGER guard_withdrawal_counterparty BEFORE UPDATE ON payments.withdrawals
    FOR EACH ROW EXECUTE FUNCTION withdrawals.guard_counterparty();

---------------------------------------------------------------------------
-- Custodial balances: provider observations, per-customer custody position
---------------------------------------------------------------------------
-- The provider's own report of a wallet's balance (OnSwitch
-- GET /wallet/{id}/balance, breakdown per asset), recorded by the executor.
-- Compared with the chain and the ledger; it never changes the ledger.
CREATE TABLE payments.provider_balance_observations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_wallet_id uuid NOT NULL REFERENCES custody.provider_wallets,
    asset_network_id uuid NOT NULL REFERENCES wallets.asset_networks,
    provider_asset_code text NOT NULL CHECK (provider_asset_code ~ '^[a-z0-9:_-]{1,64}$'),
    balance_base_units numeric NOT NULL CHECK (balance_base_units >= 0
        AND balance_base_units = trunc(balance_base_units) AND balance_base_units < 1e78),
    evidence_sha256 bytea NOT NULL CHECK (length(evidence_sha256) = 32),
    observed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX provider_balance_latest ON payments.provider_balance_observations(provider_wallet_id, asset_network_id,
    observed_at DESC);
CREATE TRIGGER immutable_provider_balances BEFORE UPDATE OR DELETE OR TRUNCATE
    ON payments.provider_balance_observations FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- When each provider wallet's balance was last read (including reads that
-- reported nothing DEYPAY maps).
CREATE TABLE payments.provider_balance_syncs (
    provider_wallet_id uuid PRIMARY KEY REFERENCES custody.provider_wallets,
    synced_at timestamptz NOT NULL,
    evidence_sha256 bytea NOT NULL CHECK (length(evidence_sha256) = 32)
);

-- A customer's custodial wallet holding less on chain than their ledger
-- balance requires (after in-flight transfers). Spending of that asset is
-- refused while one is open; it closes by itself when parity returns.
CREATE TABLE payments.custody_shortfalls (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES identity.users,
    asset_id uuid NOT NULL REFERENCES wallets.assets,
    expected_minor numeric NOT NULL,
    observed_minor numeric NOT NULL,
    detected_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    last_evaluated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    resolved_at timestamptz,
    CHECK (resolved_at IS NULL OR resolved_at >= detected_at)
);
CREATE UNIQUE INDEX one_open_custody_shortfall ON payments.custody_shortfalls(user_id, asset_id)
    WHERE resolved_at IS NULL;
CREATE TRIGGER no_custody_shortfall_delete BEFORE DELETE OR TRUNCATE ON payments.custody_shortfalls
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

---------------------------------------------------------------------------
-- Deposit recovery without webhooks (deypay_deposits_owner)
---------------------------------------------------------------------------
-- A transaction that may pay a DEYPAY address: learned from the provider's
-- wallet history or from a completed internal transfer. The chain observer
-- reads it from the approved chain source and records every transfer it
-- finds through deposits.record_chain_transfer. A hint never credits.
CREATE TABLE payments.deposit_recovery_hints (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    network_id uuid NOT NULL REFERENCES wallets.networks,
    tx_hash text NOT NULL CHECK (tx_hash ~ '^[0-9A-Za-z]{64,88}$|^0x[0-9a-f]{64}$'),
    recipient_address text NOT NULL CHECK (recipient_address ~ '^[!-~]{1,128}$'),
    source text NOT NULL CHECK (source IN ('PROVIDER_HISTORY','INTERNAL_TRANSFER')),
    withdrawal_id uuid REFERENCES payments.withdrawals,
    attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    next_attempt_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    outcome text CHECK (outcome IN ('RECORDED','NO_TRANSFER','FAILED','NOT_FOUND')),
    resolved_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((outcome IS NULL) = (resolved_at IS NULL)),
    UNIQUE (network_id, tx_hash, recipient_address)
);
CREATE INDEX deposit_recovery_work ON payments.deposit_recovery_hints(next_attempt_at, id) WHERE resolved_at IS NULL;
CREATE TRIGGER no_deposit_recovery_delete BEFORE DELETE OR TRUNCATE ON payments.deposit_recovery_hints
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- The durable history-scan checkpoint of one custodial wallet. OnSwitch
-- pages its wallet history (page, limit 100) without documenting an order,
-- so recovery never skips on an assumed order:
--   * a HEAD pass reads page 1 (every 15 minutes);
--   * a FULL pass reads every page to the end, at most a few pages per tick,
--     resuming from next_page after any interruption. It runs on the first
--     scan, daily, after a scan gap (downtime), and when a head page holds
--     only receipts DEYPAY has never seen while more pages exist.
-- next_page advances only in the transaction that records that page's
-- receipts, and only from the page it expects, so a checkpoint can never
-- move past an unrecorded page. Failures back off without moving it.
CREATE TABLE payments.deposit_history_cursors (
    provider_wallet_id uuid PRIMARY KEY REFERENCES custody.provider_wallets,
    pass_kind text CHECK (pass_kind IN ('HEAD','FULL')),
    next_page integer CHECK (next_page BETWEEN 1 AND 2000),
    pass_started_at timestamptz,
    pass_pages integer NOT NULL DEFAULT 0 CHECK (pass_pages >= 0),
    last_head_at timestamptz,
    last_full_at timestamptz,
    last_full_truncated boolean NOT NULL DEFAULT false,
    last_page_at timestamptz,
    receipts_seen bigint NOT NULL DEFAULT 0 CHECK (receipts_seen >= 0),
    failures integer NOT NULL DEFAULT 0 CHECK (failures >= 0),
    next_attempt_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    last_evidence_sha256 bytea CHECK (length(last_evidence_sha256) = 32),
    CHECK ((pass_kind IS NULL) = (next_page IS NULL) AND (pass_kind IS NULL) = (pass_started_at IS NULL))
);
CREATE TRIGGER no_deposit_history_cursor_delete BEFORE DELETE OR TRUNCATE ON payments.deposit_history_cursors
    FOR EACH STATEMENT EXECUTE FUNCTION audit.reject_mutation();

-- Queues one transaction for chain inspection. Idempotent per (network,
-- transaction, recipient). Returns QUEUED (a new hint), KNOWN (a bound
-- deposit or an earlier hint exists) or INVALID.
CREATE FUNCTION deposits.request_chain_recovery(p_network uuid, p_tx_hash text, p_recipient text, p_source text,
    p_withdrawal uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_family text;
    v_tx text;
    v_recipient text;
BEGIN
    IF p_source IS NULL OR p_source NOT IN ('PROVIDER_HISTORY','INTERNAL_TRANSFER') THEN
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

-- The provider wallets due a history page, with the page to read: a pass
-- in progress resumes at its checkpoint first; an idle wallet starts at
-- page 1 once its last head scan is p_interval_seconds old. Wallets backing
-- off after a provider failure wait.
CREATE FUNCTION deposits.history_targets(p_limit integer, p_interval_seconds integer)
RETURNS TABLE(provider_wallet_id uuid, external_wallet_id text, page integer)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT pw.id, pw.external_wallet_id, coalesce(c.next_page, 1)
    FROM custody.provider_wallets pw
    LEFT JOIN payments.deposit_history_cursors c ON c.provider_wallet_id = pw.id
    WHERE pw.status = 'CREATED' AND pw.environment = integrations.environment_status()
      AND pw.external_wallet_id IS NOT NULL
      AND (c.provider_wallet_id IS NULL
           OR (c.next_attempt_at <= clock_timestamp()
               AND (c.next_page IS NOT NULL OR c.last_head_at IS NULL
                    OR c.last_head_at < clock_timestamp() - make_interval(secs => greatest(60,
                        least(coalesce(p_interval_seconds, 900), 86400))))))
    ORDER BY c.next_page IS NULL, c.last_head_at NULLS FIRST, pw.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 50);
$$;

-- One incoming transfer in the provider's wallet history: the provider asset
-- code identifies the token and network, and the transfer must be to this
-- wallet's own address on that network. Queued for chain inspection only.
CREATE FUNCTION deposits.record_history_receipt(p_provider_wallet uuid, p_asset_code text, p_tx_hash text,
    p_receiver text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_wallet record;
    v_route record;
    v_address text;
BEGIN
    SELECT pw.id, pw.provider_id, pw.environment, pw.addresses INTO v_wallet FROM custody.provider_wallets pw
    WHERE pw.id = p_provider_wallet AND pw.status = 'CREATED' AND pw.environment = integrations.environment_status();
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provider wallet' USING ERRCODE = 'DP002';
    END IF;
    SELECT an.network_id, n.chain_family, upper(pn.provider_network_code) AS label INTO v_route
    FROM integrations.provider_assets m
    JOIN wallets.asset_networks an ON an.id = m.asset_network_id
    JOIN wallets.networks n ON n.id = an.network_id
    JOIN integrations.provider_networks pn ON pn.provider_id = m.provider_id AND pn.network_id = an.network_id
        AND pn.retired_at IS NULL
    WHERE m.provider_id = v_wallet.provider_id AND m.environment = v_wallet.environment
      AND m.provider_asset_code = p_asset_code AND m.status = 'CATALOG_VERIFIED';
    IF NOT FOUND THEN
        RETURN 'UNMAPPED_ASSET';
    END IF;
    v_address := v_wallet.addresses ->> v_route.label;
    IF v_address IS NULL THEN
        RETURN 'NO_ADDRESS';
    END IF;
    IF p_receiver IS NOT NULL
       AND wallets.canonical_address(v_route.chain_family, p_receiver) IS DISTINCT FROM v_address THEN
        RETURN 'RECEIVER_MISMATCH';
    END IF;
    RETURN deposits.request_chain_recovery(v_route.network_id, p_tx_hash, v_address, 'PROVIDER_HISTORY', NULL);
END;
$$;

-- Records one history page and advances the wallet's checkpoint in the
-- same transaction. p_receipts: [{"asset","hash","receiver"}], the page's
-- incoming, not-failed transfers. Returns CONTINUE (read p_page + 1 next),
-- COMPLETE (pass finished) or STALE (not the page the checkpoint expects:
-- nothing changes). Receipts are idempotent hints; none credits.
CREATE FUNCTION deposits.record_history_page(p_provider_wallet uuid, p_page integer, p_receipts jsonb,
    p_has_more boolean, p_evidence_sha256 bytea, p_interval_seconds integer)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_cursor payments.deposit_history_cursors%ROWTYPE;
    v_now constant timestamptz := clock_timestamp();
    v_interval constant interval := make_interval(secs => greatest(60, least(coalesce(p_interval_seconds, 900),
        86400)));
    v_kind text;
    v_receipt jsonb;
    v_outcome text;
    v_count integer := 0;
    v_new integer := 0;
    v_known integer := 0;
BEGIN
    IF p_page IS NULL OR p_page < 1 OR p_page > 2000 OR p_has_more IS NULL
       OR p_receipts IS NULL OR jsonb_typeof(p_receipts) <> 'array' OR jsonb_array_length(p_receipts) > 1000
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32 THEN
        RAISE EXCEPTION 'invalid history page' USING ERRCODE = 'DP001';
    END IF;
    PERFORM 1 FROM custody.provider_wallets pw
    WHERE pw.id = p_provider_wallet AND pw.status = 'CREATED' AND pw.environment = integrations.environment_status();
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provider wallet' USING ERRCODE = 'DP002';
    END IF;
    INSERT INTO payments.deposit_history_cursors(provider_wallet_id) VALUES (p_provider_wallet)
    ON CONFLICT (provider_wallet_id) DO NOTHING;
    SELECT * INTO v_cursor FROM payments.deposit_history_cursors c
    WHERE c.provider_wallet_id = p_provider_wallet FOR UPDATE;
    IF p_page <> coalesce(v_cursor.next_page, 1) THEN
        RETURN 'STALE';
    END IF;

    FOR v_receipt IN SELECT * FROM jsonb_array_elements(p_receipts) LOOP
        IF jsonb_typeof(v_receipt) <> 'object' OR jsonb_typeof(v_receipt->'asset') <> 'string'
           OR jsonb_typeof(v_receipt->'hash') <> 'string'
           OR coalesce(jsonb_typeof(v_receipt->'receiver'), 'null') NOT IN ('string','null') THEN
            RAISE EXCEPTION 'invalid history receipt' USING ERRCODE = 'DP001';
        END IF;
        v_outcome := deposits.record_history_receipt(p_provider_wallet, v_receipt->>'asset', v_receipt->>'hash',
            v_receipt->>'receiver');
        v_count := v_count + 1;
        IF v_outcome = 'KNOWN' THEN
            v_known := v_known + 1;
        ELSIF v_outcome = 'QUEUED' THEN
            v_new := v_new + 1;
        END IF;
    END LOOP;

    v_kind := v_cursor.pass_kind;
    IF v_kind IS NULL THEN
        -- A new pass. FULL when the wallet was never fully read, its last
        -- full read is a day old, or head scans stopped for four intervals
        -- (downtime during which webhooks may have been missed).
        v_kind := CASE WHEN v_cursor.last_full_at IS NULL OR v_cursor.last_full_at < v_now - interval '1 day'
                            OR v_cursor.last_head_at IS NULL OR v_cursor.last_head_at < v_now - 4 * v_interval
                       THEN 'FULL' ELSE 'HEAD' END;
        v_cursor.pass_started_at := v_now;
        v_cursor.pass_pages := 0;
    END IF;
    -- A head page of nothing but never-seen receipts with more pages behind
    -- it may hide older misses: read on.
    IF v_kind = 'HEAD' AND p_has_more AND v_new > 0 AND v_known = 0 THEN
        v_kind := 'FULL';
    END IF;

    IF v_kind = 'FULL' AND p_has_more AND p_page < 2000 THEN
        UPDATE payments.deposit_history_cursors c SET pass_kind = 'FULL', next_page = p_page + 1,
            pass_started_at = v_cursor.pass_started_at, pass_pages = v_cursor.pass_pages + 1,
            last_page_at = v_now, receipts_seen = c.receipts_seen + v_count, failures = 0, next_attempt_at = v_now,
            last_evidence_sha256 = p_evidence_sha256
        WHERE c.provider_wallet_id = p_provider_wallet;
        RETURN 'CONTINUE';
    END IF;
    UPDATE payments.deposit_history_cursors c SET pass_kind = NULL, next_page = NULL, pass_started_at = NULL,
        pass_pages = 0, last_head_at = v_now,
        last_full_at = CASE WHEN v_kind = 'FULL' THEN v_now ELSE c.last_full_at END,
        last_full_truncated = CASE WHEN v_kind = 'FULL' THEN p_has_more ELSE c.last_full_truncated END,
        last_page_at = v_now, receipts_seen = c.receipts_seen + v_count, failures = 0, next_attempt_at = v_now,
        last_evidence_sha256 = p_evidence_sha256
    WHERE c.provider_wallet_id = p_provider_wallet;
    IF v_kind = 'FULL' AND p_has_more THEN
        INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, reason, metadata)
        VALUES ('SYSTEM', NULL, 'DEPOSIT_HISTORY_SCAN_TRUNCATED', 'custody.provider_wallet', p_provider_wallet,
            'HISTORY_PAGE_LIMIT', jsonb_build_object('pages', p_page));
    END IF;
    RETURN 'COMPLETE';
END;
$$;

-- A provider failure on the page the checkpoint expects: back off
-- (1, 2, 4 … 60 minutes) without moving the checkpoint.
CREATE FUNCTION deposits.record_history_failure(p_provider_wallet uuid, p_page integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF p_provider_wallet IS NULL OR p_page IS NULL OR p_page < 1 THEN
        RAISE EXCEPTION 'invalid history failure' USING ERRCODE = 'DP001';
    END IF;
    INSERT INTO payments.deposit_history_cursors(provider_wallet_id)
    SELECT pw.id FROM custody.provider_wallets pw WHERE pw.id = p_provider_wallet
    ON CONFLICT (provider_wallet_id) DO NOTHING;
    UPDATE payments.deposit_history_cursors c SET failures = c.failures + 1,
        next_attempt_at = clock_timestamp() + make_interval(mins => least(60, 1 << least(c.failures, 6)))
    WHERE c.provider_wallet_id = p_provider_wallet AND coalesce(c.next_page, 1) = p_page;
END;
$$;

-- Hints due for chain inspection (deypay_deposit_observer).
CREATE FUNCTION deposits.recovery_work(p_limit integer)
RETURNS TABLE(hint_id uuid, network_code text, chain_family text, tx_hash text, recipient_address text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT h.id, n.code, n.chain_family, h.tx_hash, h.recipient_address
    FROM payments.deposit_recovery_hints h JOIN wallets.networks n ON n.id = h.network_id
    WHERE h.resolved_at IS NULL AND h.next_attempt_at <= clock_timestamp()
    ORDER BY h.next_attempt_at, h.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 50);
$$;

-- What the inspection showed: RECORDED (transfers recorded as deposit
-- observations), NO_TRANSFER (final without a transfer to the address),
-- FAILED (the transaction failed) or NOT_FOUND (retried with backoff, given
-- up after 20 attempts).
CREATE FUNCTION deposits.finish_recovery(p_hint uuid, p_outcome text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v payments.deposit_recovery_hints%ROWTYPE;
BEGIN
    IF p_outcome IS NULL OR p_outcome NOT IN ('RECORDED','NO_TRANSFER','FAILED','NOT_FOUND') THEN
        RAISE EXCEPTION 'invalid recovery outcome' USING ERRCODE = 'DP001';
    END IF;
    SELECT * INTO v FROM payments.deposit_recovery_hints h WHERE h.id = p_hint FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown recovery hint' USING ERRCODE = 'DP002';
    END IF;
    IF v.resolved_at IS NOT NULL THEN
        RETURN v.outcome;
    END IF;
    IF p_outcome = 'NOT_FOUND' AND v.attempts < 19 THEN
        UPDATE payments.deposit_recovery_hints h SET attempts = h.attempts + 1,
            next_attempt_at = clock_timestamp() + make_interval(secs => least(3600, 30 * (1 << least(h.attempts, 7))))
        WHERE h.id = p_hint;
        RETURN 'RETRY';
    END IF;
    UPDATE payments.deposit_recovery_hints h SET attempts = h.attempts + 1, outcome = p_outcome,
        resolved_at = clock_timestamp()
    WHERE h.id = p_hint;
    RETURN p_outcome;
END;
$$;

---------------------------------------------------------------------------
-- Withdrawal helpers for both kinds of transfer
---------------------------------------------------------------------------
CREATE FUNCTION withdrawals.username(p_user uuid) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT ltrim(u.username::text, '@') FROM customers.usernames u
    WHERE u.user_id = p_user AND u.is_active ORDER BY u.created_at DESC LIMIT 1;
$$;

-- The one current fee schedule of an operation for an asset and network.
CREATE FUNCTION withdrawals.operation_fee_schedule(p_operation text, p_asset uuid, p_network uuid)
RETURNS payments.fee_schedules
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_schedule payments.fee_schedules%ROWTYPE;
    v_count integer;
BEGIN
    SELECT * INTO v_schedule FROM payments.fee_schedules f
    WHERE f.operation_type = p_operation AND f.asset_id = p_asset AND f.retired_at IS NULL
      AND f.valid_from <= clock_timestamp() AND (f.valid_until IS NULL OR f.valid_until > clock_timestamp())
      AND (f.network_id = p_network OR f.network_id IS NULL)
    ORDER BY (f.network_id IS NOT NULL) DESC, f.valid_from DESC
    LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'fees are not configured for this asset and network' USING ERRCODE = 'WD011';
    END IF;
    SELECT count(*)::integer INTO v_count FROM payments.fee_schedules f
    WHERE f.operation_type = p_operation AND f.asset_id = p_asset AND f.retired_at IS NULL
      AND f.valid_from <= clock_timestamp() AND (f.valid_until IS NULL OR f.valid_until > clock_timestamp())
      AND f.network_id IS NOT DISTINCT FROM v_schedule.network_id;
    IF v_count > 1 THEN
        RAISE EXCEPTION 'more than one current fee schedule applies' USING ERRCODE = 'WD011';
    END IF;
    RETURN v_schedule;
END;
$$;

-- What the sender's custodial wallet can still send on one network, in
-- accounting units: the latest finalized chain balance (no older than
-- p_max_age), less every transfer from it that is queued, in flight or
-- completed after that observation. NULL when there is no current
-- observation. newer_credits says a deposit to the wallet was credited after
-- the observation (the balance is being synchronized).
CREATE FUNCTION withdrawals.network_holdings(p_provider_wallet uuid, p_asset_network uuid, p_max_age interval)
RETURNS TABLE(holdings_minor numeric, observed_at timestamptz, newer_credits boolean)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    WITH latest AS (
        SELECT b.balance_base_units, b.observed_at, b.address
        FROM payments.custody_balance_observations b
        WHERE b.provider_wallet_id = p_provider_wallet AND b.asset_network_id = p_asset_network
        ORDER BY b.observed_at DESC LIMIT 1),
    token AS (
        SELECT an.token_decimals, s.accounting_precision
        FROM wallets.asset_networks an JOIN wallets.assets s ON s.id = an.asset_id WHERE an.id = p_asset_network)
    SELECT trunc(l.balance_base_units / (10::numeric ^ (t.token_decimals - t.accounting_precision)))
           - coalesce((SELECT sum(w.amount_minor + w.network_fee_minor) FROM payments.withdrawals w
                       WHERE w.provider_wallet_id = p_provider_wallet AND w.asset_network_id = p_asset_network
                         AND (w.status IN ('RESERVED','SUBMITTING','SUBMITTED','CONFIRMING','PENDING_RECONCILIATION',
                                           'UNDER_REVIEW')
                              OR (w.status = 'COMPLETED' AND w.chain_verified_at > l.observed_at))), 0),
           l.observed_at,
           EXISTS (SELECT 1 FROM payments.deposits d
                   WHERE d.asset_network_id = p_asset_network AND d.recipient_address = l.address
                     AND d.credited_at > l.observed_at)
    FROM latest l, token t
    WHERE l.observed_at > clock_timestamp() - p_max_age;
$$;

-- Spending gate shared by quoting, accepting and executing: an open custody
-- shortfall holds the asset's balance for review.
CREATE FUNCTION withdrawals.spending_gate(p_customer uuid, p_asset uuid, p_total numeric) RETURNS void
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM payments.custody_shortfalls s
               WHERE s.user_id = p_customer AND s.asset_id = p_asset AND s.resolved_at IS NULL) THEN
        RAISE EXCEPTION 'this balance is under custody review' USING ERRCODE = 'WD024';
    END IF;
END;
$$;

-- Whether a recipient's wallet can receive on this route now: NULL, or the
-- customer-specific (RECIPIENT) or platform (ROUTE) reason. Locks the
-- recipient's eligibility guard shared, like a deposit credit does.
CREATE FUNCTION withdrawals.recipient_blocker(p_wallet_address uuid) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_address record;
    v_blocker text;
BEGIN
    SELECT a.wallet_profile_id, a.asset_network_id, a.status INTO v_address
    FROM wallets.wallet_addresses a WHERE a.id = p_wallet_address;
    IF NOT FOUND THEN
        RETURN 'RECIPIENT';
    END IF;
    v_blocker := wallets.lock_receive_blocker(v_address.wallet_profile_id, v_address.asset_network_id);
    IF v_address.status <> 'ACTIVE'
       OR v_blocker IN ('WALLET_UNKNOWN','WALLET_NOT_RECEIVABLE','ACCOUNT_RESTRICTED','KYC_REQUIRED') THEN
        RETURN 'RECIPIENT';
    ELSIF v_blocker IS NOT NULL THEN
        RETURN 'ROUTE';
    END IF;
    RETURN NULL;
END;
$$;

-- The route, fees and counterparty of an internal transfer: the asset on
-- one network where both customers hold a custodial address with the same
-- provider, internal transfers are activated, the provider mapping is
-- verified, a fee schedule applies and the sender's custodial wallet holds
-- the amount and network fee on chain. p_network NULL chooses the cheapest
-- such route. Raises the first reason it cannot proceed.
CREATE FUNCTION withdrawals.prepare_internal(p_customer uuid, p_recipient uuid, p_asset text, p_network text,
    p_amount_minor text)
RETURNS TABLE(asset_id uuid, symbol text, accounting_precision smallint, asset_network_id uuid, network_id uuid,
    network_code text, network_name text, chain_family text, token_contract text, token_decimals smallint,
    recipient text, amount numeric, fee_schedule_id uuid, service_fee numeric, network_fee numeric,
    network_fee_estimate_id uuid, total numeric, provider_id uuid, provider_wallet_id uuid, provider_asset_code text,
    wallet_id uuid, recipient_wallet_address_id uuid, recipient_username text)
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    v_environment constant text := integrations.declared_environment();
    v_amount numeric;
    v_asset record;
    v_sender record;
    v_receiver record;
    v_route record;
    v_schedule payments.fee_schedules%ROWTYPE;
    v_service numeric;
    v_fee record;
    v_total numeric;
    v_holdings record;
    v_best record;
    v_best_total numeric;
    v_best_service numeric;
    v_best_fee numeric;
    v_best_estimate uuid;
    v_best_schedule uuid;
    v_candidates integer := 0;
    v_fee_error text;
    v_over_ceiling boolean := false;
    v_syncing boolean := false;
    v_short boolean := false;
BEGIN
    IF p_customer IS NULL OR p_recipient IS NULL OR p_asset IS NULL THEN
        RAISE EXCEPTION 'recipient, asset and amount are required' USING ERRCODE = 'WD001';
    END IF;
    IF p_recipient = p_customer THEN
        RAISE EXCEPTION 'a transfer needs another customer as recipient' USING ERRCODE = 'WD027';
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
    SELECT pw.id, pw.provider_id, pw.addresses INTO v_sender FROM custody.provider_wallets pw
    WHERE pw.customer_id = p_customer AND pw.environment = v_environment AND pw.status = 'CREATED'
    ORDER BY pw.completed_at LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'a custodial wallet is created with the first deposit address' USING ERRCODE = 'WD021';
    END IF;
    SELECT pw.id, pw.addresses INTO v_receiver FROM custody.provider_wallets pw
    WHERE pw.customer_id = p_recipient AND pw.environment = v_environment AND pw.status = 'CREATED'
      AND pw.provider_id = v_sender.provider_id
    ORDER BY pw.completed_at LIMIT 1;
    IF NOT FOUND OR withdrawals.username(p_recipient) IS NULL THEN
        RAISE EXCEPTION 'the recipient cannot receive this asset yet' USING ERRCODE = 'WD026';
    END IF;

    FOR v_route IN
        SELECT an.id AS asset_network_id, n.id AS network_id, n.code, n.name, n.chain_family,
               an.token_contract::text AS token_contract, an.token_decimals, m.provider_asset_code,
               x.max_operation_minor, ra.id AS address_id, ra.address
        FROM wallets.networks n
        JOIN wallets.asset_networks an ON an.network_id = n.id
        JOIN integrations.provider_networks pn ON pn.provider_id = v_sender.provider_id AND pn.network_id = n.id
            AND pn.retired_at IS NULL
        JOIN integrations.provider_assets m ON m.provider_id = v_sender.provider_id AND m.environment = v_environment
            AND m.asset_network_id = an.id AND m.status = 'CATALOG_VERIFIED'
        JOIN payments.internal_transfer_activations x ON x.asset_network_id = an.id AND x.deactivated_at IS NULL
        JOIN LATERAL (SELECT a.id, a.address FROM wallets.wallet_addresses a
                      JOIN wallets.wallet_profiles w ON w.id = a.wallet_profile_id
                      WHERE w.user_id = p_recipient AND a.asset_network_id = an.id AND a.status = 'ACTIVE'
                        AND a.provider_id = v_sender.provider_id AND a.memo_tag IS NULL
                        AND v_receiver.addresses @> jsonb_build_object(upper(pn.provider_network_code), a.address)
                      ORDER BY a.created_at DESC, a.id LIMIT 1) ra ON true
        WHERE an.asset_id = v_asset.id AND n.enabled AND an.status = 'ENABLED' AND an.verification_status = 'VERIFIED'
          AND NOT n.memo_required AND an.token_decimals >= v_asset.accounting_precision
          AND n.withdrawals_enabled AND an.withdrawal_enabled
          AND v_sender.addresses ? upper(pn.provider_network_code)
          AND (p_network IS NULL OR n.code = p_network)
        ORDER BY n.code
    LOOP
        v_candidates := v_candidates + 1;
        BEGIN
            v_schedule := withdrawals.operation_fee_schedule('INTERNAL_TRANSFER', v_asset.id, v_route.network_id);
            SELECT * INTO v_fee FROM withdrawals.network_fee(v_schedule, v_route.asset_network_id,
                v_asset.accounting_precision);
        EXCEPTION WHEN SQLSTATE 'WD011' OR SQLSTATE 'WD012' THEN
            v_fee_error := coalesce(v_fee_error, SQLSTATE);
            CONTINUE;
        END;
        v_service := withdrawals.service_fee(v_schedule, v_amount);
        v_total := v_amount + v_service + v_fee.fee_minor;
        IF v_total > v_route.max_operation_minor THEN
            v_over_ceiling := true;
            CONTINUE;
        END IF;
        SELECT * INTO v_holdings FROM withdrawals.network_holdings(v_sender.id, v_route.asset_network_id,
            interval '30 minutes');
        IF v_holdings.holdings_minor IS NULL THEN
            v_syncing := true;
            CONTINUE;
        END IF;
        IF v_holdings.holdings_minor < v_amount + v_fee.fee_minor THEN
            IF v_holdings.newer_credits THEN
                v_syncing := true;
            ELSE
                v_short := true;
            END IF;
            CONTINUE;
        END IF;
        IF v_best_total IS NULL OR v_total < v_best_total THEN
            v_best := v_route;
            v_best_total := v_total;
            v_best_service := v_service;
            v_best_fee := v_fee.fee_minor;
            v_best_estimate := v_fee.estimate_id;
            v_best_schedule := v_schedule.id;
        END IF;
    END LOOP;

    IF v_best_total IS NULL THEN
        IF v_candidates = 0 THEN
            IF NOT EXISTS (SELECT 1 FROM payments.internal_transfer_activations x
                           JOIN wallets.asset_networks an ON an.id = x.asset_network_id
                           JOIN wallets.networks n ON n.id = an.network_id
                           WHERE an.asset_id = v_asset.id AND x.deactivated_at IS NULL
                             AND (p_network IS NULL OR n.code = p_network)) THEN
                RAISE EXCEPTION 'internal transfers are not activated for this asset' USING ERRCODE = 'WD006';
            END IF;
            RAISE EXCEPTION 'the recipient cannot receive this asset yet' USING ERRCODE = 'WD026';
        ELSIF v_short THEN
            RAISE EXCEPTION 'the custodial balance on every route is too low for this amount' USING ERRCODE = 'WD022';
        ELSIF v_syncing THEN
            RAISE EXCEPTION 'custodial balances are being synchronized' USING ERRCODE = 'WD023';
        ELSIF v_over_ceiling THEN
            RAISE EXCEPTION 'the transfer exceeds the activated ceiling' USING ERRCODE = 'WD014';
        ELSE
            RAISE EXCEPTION 'internal transfer fees are not available' USING ERRCODE = 'WD011';
        END IF;
    END IF;

    RETURN QUERY SELECT v_asset.id, v_asset.symbol, v_asset.accounting_precision, v_best.asset_network_id,
        v_best.network_id, v_best.code, v_best.name, v_best.chain_family, v_best.token_contract,
        v_best.token_decimals, v_best.address, v_amount, v_best_schedule, v_best_service, v_best_fee,
        v_best_estimate, v_best_total, v_sender.provider_id, v_sender.id, v_best.provider_asset_code,
        (SELECT w.id FROM wallets.wallet_profiles w WHERE w.user_id = p_customer AND w.asset_id = v_asset.id),
        v_best.address_id, withdrawals.username(p_recipient);
END;
$$;

---------------------------------------------------------------------------
-- Customer interface
---------------------------------------------------------------------------
-- The customer's view of one outgoing transfer (external withdrawal or
-- internal transfer). Compliance reasons are never shown.
DROP FUNCTION withdrawals.customer_withdrawal(uuid, uuid);
DROP FUNCTION withdrawals.customer_withdrawals(uuid, uuid, integer);
DROP FUNCTION withdrawals.cancel_withdrawal(uuid, text, uuid);
DROP FUNCTION withdrawals.submit_withdrawal(uuid, text, text, text, uuid);
DROP FUNCTION withdrawals.view(uuid);

CREATE FUNCTION withdrawals.view(p_customer uuid)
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
    WHERE w.user_id = p_customer;
$$;

-- IMP-P10: external withdrawal quotes now also respect custody shortfalls.
CREATE OR REPLACE FUNCTION withdrawals.quote_withdrawal(p_customer uuid, p_session_digest text, p_asset text,
    p_network text, p_recipient text, p_amount_minor text)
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
    PERFORM withdrawals.spending_gate(p_customer, v_terms.asset_id, v_terms.total);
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

-- Internal transfer quote: route, fees and the confirmation challenge bound
-- to the exact terms (the recipient's custodial address on the chosen
-- network). Confirmed and submitted through the withdrawal endpoints.
CREATE FUNCTION withdrawals.quote_internal_transfer(p_customer uuid, p_session_digest text, p_recipient uuid,
    p_asset text, p_network text, p_amount_minor text)
RETURNS TABLE(quote_id uuid, challenge_id uuid, expires_at text, asset text, accounting_precision smallint,
    network_code text, network_name text, chain_family text, recipient_username text, amount_minor text,
    network_fee_minor text, service_fee_minor text, total_minor text, receive_minor text, available_minor text,
    verification_method text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $$
#variable_conflict use_column
DECLARE
    v_session uuid := payments.active_session(p_customer, p_session_digest);
    v_terms record;
    v_state record;
    v_blocker text;
    v_available numeric;
    v_expiry timestamptz := clock_timestamp() + interval '5 minutes';
    v_challenge uuid;
    v_quote uuid;
BEGIN
    SELECT * INTO v_terms FROM withdrawals.prepare_internal(p_customer, p_recipient, p_asset, p_network,
        p_amount_minor);
    SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(p_customer, v_terms.asset_id);
    PERFORM withdrawals.require_eligible(v_state);
    v_blocker := withdrawals.recipient_blocker(v_terms.recipient_wallet_address_id);
    IF v_blocker = 'RECIPIENT' THEN
        RAISE EXCEPTION 'the recipient cannot receive this asset' USING ERRCODE = 'WD026';
    ELSIF v_blocker IS NOT NULL THEN
        RAISE EXCEPTION 'internal transfers are not available for this asset now' USING ERRCODE = 'WD006';
    END IF;
    PERFORM withdrawals.spending_gate(p_customer, v_terms.asset_id, v_terms.total);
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
        network_fee_estimate_id, challenge_id, expires_at, recipient_user_id, recipient_wallet_address_id)
    VALUES (p_customer, v_session, v_state.wallet_id, v_terms.asset_id, v_terms.asset_network_id, v_terms.network_id,
        v_terms.recipient, v_terms.amount, v_terms.network_fee, v_terms.service_fee, v_terms.total,
        v_terms.fee_schedule_id, v_terms.network_fee_estimate_id, v_challenge, v_expiry, p_recipient,
        v_terms.recipient_wallet_address_id)
    RETURNING id INTO v_quote;
    INSERT INTO audit.audit_events(actor_type, actor_id, action, resource_type, resource_id, metadata)
    VALUES ('CUSTOMER', p_customer, 'TRANSACTION_AUTHORIZATION_REQUESTED', 'AUTHORIZATION_CHALLENGE', v_challenge,
        jsonb_build_object('operation_type', 'WITHDRAWAL', 'transfer_kind', 'INTERNAL_TRANSFER',
            'session_id', v_session, 'quote_id', v_quote, 'recipient_id', p_recipient));
    RETURN QUERY SELECT v_quote, v_challenge, withdrawals.utc(v_expiry), v_terms.symbol, v_terms.accounting_precision,
        v_terms.network_code, v_terms.network_name, v_terms.chain_family, v_terms.recipient_username,
        v_terms.amount::text, v_terms.network_fee::text, v_terms.service_fee::text, v_terms.total::text,
        v_terms.amount::text, v_available::text, 'CONFIRMATION'::text;
END;
$$;

-- IMP-P10-005/006 for both kinds: accepts an authorized quote in one
-- transaction (see 202612040002 for the steps). An internal transfer re-runs
-- its route, recipient, holdings and shortfall checks under
-- the customer's exclusive limit lock, so two concurrent transfers cannot
-- both count the same custodial holdings.
CREATE FUNCTION withdrawals.submit_withdrawal(p_customer uuid, p_session_digest text, p_idempotency_key text,
    p_proof_digest text, p_quote uuid)
RETURNS TABLE(replayed boolean, withdrawal_id uuid, reference text, status text, stage text, asset text,
    accounting_precision smallint, network_code text, network_name text, chain_family text, recipient text,
    amount_minor text, network_fee_minor text, service_fee_minor text, total_minor text, transaction_hash text,
    explorer_url text, failure_code text, cancellable boolean, created_at text, submitted_at text,
    completed_at text, updated_at text, kind text, counterparty_username text)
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
    v_internal boolean;
    v_blocker text;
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

    v_internal := v_quote.recipient_user_id IS NOT NULL;
    SELECT a.symbol INTO v_symbol FROM wallets.assets a WHERE a.id = v_quote.asset_id;
    SELECT n.code INTO v_network FROM wallets.networks n WHERE n.id = v_quote.network_id;
    SELECT * INTO v_state FROM wallets.lock_wallet_for_spending(p_customer, v_quote.asset_id);
    IF v_state.wallet_id IS DISTINCT FROM v_quote.wallet_profile_id THEN
        RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'WD017';
    END IF;
    PERFORM withdrawals.require_eligible(v_state);
    PERFORM pg_advisory_xact_lock(hashtextextended('deypay.withdrawals.limits|' || p_customer::text || '|'
        || v_quote.asset_id::text, 0));
    -- The network, activation, provider wallet and recipient rules, now.
    IF v_internal THEN
        SELECT * INTO v_terms FROM withdrawals.prepare_internal(p_customer, v_quote.recipient_user_id, v_symbol,
            v_network, v_quote.amount_minor::text);
        IF v_terms.recipient IS DISTINCT FROM v_quote.recipient
           OR v_terms.recipient_wallet_address_id IS DISTINCT FROM v_quote.recipient_wallet_address_id THEN
            RAISE EXCEPTION 'this quote is no longer valid' USING ERRCODE = 'WD017';
        END IF;
        v_blocker := withdrawals.recipient_blocker(v_quote.recipient_wallet_address_id);
        IF v_blocker = 'RECIPIENT' THEN
            RAISE EXCEPTION 'the recipient cannot receive this asset' USING ERRCODE = 'WD026';
        ELSIF v_blocker IS NOT NULL THEN
            RAISE EXCEPTION 'internal transfers are not available for this asset now' USING ERRCODE = 'WD006';
        END IF;
    ELSE
        SELECT * INTO v_terms FROM withdrawals.prepare(p_customer, v_symbol, v_network, v_quote.recipient,
            v_quote.amount_minor::text);
    END IF;
    PERFORM withdrawals.spending_gate(p_customer, v_quote.asset_id, v_quote.total_minor);
    PERFORM withdrawals.check_limits(p_customer, v_quote.asset_id, v_quote.amount_minor);
    IF withdrawals.available(p_customer, v_quote.asset_id) < v_quote.total_minor THEN
        RAISE EXCEPTION 'the available balance does not cover the amount and fees' USING ERRCODE = 'WD016';
    END IF;

    INSERT INTO payments.transactions(public_reference, user_id, transaction_type, status, source_asset_id,
        fee_asset_id, source_amount_minor, fee_amount_minor, created_at, updated_at)
    VALUES (payments.new_reference(), p_customer, CASE WHEN v_internal THEN 'INTERNAL_TRANSFER' ELSE 'WITHDRAWAL' END,
        'AUTHORIZED', v_quote.asset_id, v_quote.asset_id, v_quote.amount_minor,
        v_quote.network_fee_minor + v_quote.service_fee_minor, v_stamp, v_stamp)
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
        status_reason, recipient_user_id, recipient_wallet_address_id)
    VALUES (v_transaction, p_customer, v_quote.wallet_profile_id, v_quote.asset_id, v_quote.asset_network_id,
        v_quote.network_id, v_quote.recipient, v_quote.amount_minor, v_quote.network_fee_minor,
        v_quote.service_fee_minor, v_quote.total_minor, v_quote.id, v_proof.id, v_reservation.reservation_id,
        v_terms.provider_id, integrations.declared_environment(), v_terms.provider_wallet_id,
        v_terms.provider_asset_code, 'FUNDS_RESERVED', v_quote.recipient_user_id, v_quote.recipient_wallet_address_id)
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
            'reservation_id', v_reservation.reservation_id,
            'transfer_kind', CASE WHEN v_internal THEN 'INTERNAL_TRANSFER' ELSE 'WITHDRAWAL' END));
    RETURN QUERY SELECT false, v.* FROM withdrawals.view(p_customer) v WHERE v.withdrawal_id = v_withdrawal;
END;
$$;

CREATE FUNCTION withdrawals.cancel_withdrawal(p_customer uuid, p_session_digest text, p_withdrawal uuid)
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

CREATE FUNCTION withdrawals.customer_withdrawals(p_customer uuid, p_cursor uuid, p_limit integer)
RETURNS TABLE(withdrawal_id uuid, reference text, status text, stage text, asset text,
    accounting_precision smallint, network_code text, network_name text, chain_family text, recipient text,
    amount_minor text, network_fee_minor text, service_fee_minor text, total_minor text, transaction_hash text,
    explorer_url text, failure_code text, cancellable boolean, created_at text, submitted_at text,
    completed_at text, updated_at text, kind text, counterparty_username text)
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
    completed_at text, updated_at text, kind text, counterparty_username text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT v.* FROM withdrawals.view(p_customer) v WHERE p_customer IS NOT NULL AND v.withdrawal_id = p_withdrawal;
$$;

-- Unified customer activity: deposits, external withdrawals, internal
-- transfers sent (INTERNAL_TRANSFER) and received (INTERNAL_RECEIPT once the
-- deposit pipeline sees it, INCOMING_TRANSFER before), and the historical
-- ledger-only transfers of the retired model (LEDGER_TRANSFER).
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
        UNION ALL
        SELECT w.id, CASE WHEN w.recipient_user_id IS NULL THEN 'WITHDRAWAL' ELSE 'INTERNAL_TRANSFER' END, 'OUT',
               t.public_reference,
               CASE WHEN w.status = 'RESERVED' THEN 'PENDING'
                    WHEN w.status IN ('SUBMITTING','SUBMITTED','CONFIRMING') THEN 'PROCESSING'
                    WHEN w.status IN ('PENDING_RECONCILIATION','UNDER_REVIEW') THEN 'UNDER_REVIEW'
                    ELSE w.status END,
               a.symbol, a.accounting_precision, n.code,
               w.amount_minor::text, (w.network_fee_minor + w.service_fee_minor)::text,
               CASE WHEN w.recipient_user_id IS NULL THEN w.recipient
                    ELSE withdrawals.username(w.recipient_user_id) END,
               w.transaction_hash, w.created_at, withdrawals.utc(w.created_at)
        FROM payments.withdrawals w
        JOIN payments.transactions t ON t.id = w.transaction_id
        JOIN wallets.assets a ON a.id = w.asset_id
        JOIN wallets.networks n ON n.id = w.network_id
        WHERE w.user_id = p_customer
        UNION ALL
        -- Sent to this customer and not yet seen by the deposit pipeline.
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

-- Customer-facing events, now with the transfer kind.
CREATE OR REPLACE FUNCTION withdrawals.publish(p_withdrawal uuid, p_event text) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO integrations.outbox_events(aggregate_type, aggregate_id, event_type, payload)
    SELECT 'payments.withdrawal', w.id, p_event, jsonb_build_object(
        'withdrawal_id', w.id, 'transaction_id', w.transaction_id, 'customer_id', w.user_id,
        'asset_id', w.asset_id, 'network_id', w.network_id, 'amount_minor', w.amount_minor::text,
        'total_minor', w.total_minor::text, 'status', w.status,
        'kind', CASE WHEN w.recipient_user_id IS NULL THEN 'WITHDRAWAL' ELSE 'INTERNAL_TRANSFER' END)
    FROM payments.withdrawals w WHERE w.id = p_withdrawal;
$$;

---------------------------------------------------------------------------
-- Executor: submission decisions for both kinds
---------------------------------------------------------------------------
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
        IF v_internal THEN
            SELECT x.max_operation_minor INTO v_ceiling FROM payments.internal_transfer_activations x
            WHERE x.asset_network_id = v_withdrawal.asset_network_id AND x.deactivated_at IS NULL;
        ELSE
            SELECT x.max_operation_minor INTO v_ceiling FROM payments.withdrawal_activations x
            WHERE x.asset_network_id = v_withdrawal.asset_network_id AND x.deactivated_at IS NULL;
        END IF;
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
        SELECT * INTO v_accounts FROM ledger.custodial_transfer_accounts(v_withdrawal.asset_id,
            withdrawals.custody_instance(v_withdrawal.provider_id, v_withdrawal.network_id),
            CASE WHEN v_withdrawal.recipient_user_id IS NULL THEN '4110' ELSE '4100' END);
        IF v_accounts.custody_account IS NULL OR v_accounts.expense_account IS NULL
           OR (v_withdrawal.network_fee_minor + v_withdrawal.service_fee_minor > 0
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

---------------------------------------------------------------------------
-- Fee accounting for custodial transfers (deypay_ledger_owner)
---------------------------------------------------------------------------
-- A withdrawal or internal transfer leaves the customer's own custodial
-- wallet: the amount and the actual network cost leave on chain, but the
-- fees charged never move. They are earned (revenue 4110 for withdrawals,
-- 4100 for internal transfers) yet still sit in the customer's wallet:
-- chart 1170 holds them, per custody instance, as uncollected DEYPAY assets,
-- apart from the customer backing in 1100/1110. Nothing here collects them;
-- DEYPAY treasury (1150) receives nothing until an approved collection route
-- exists. The provider's actual network cost is paid out of those fees; any
-- cost above the fees charged came out of customer backing and is booked
-- there, so the shortfall is visible rather than hidden in the fee account.
INSERT INTO ledger.chart_accounts
    (code, name, account_type, normal_balance, negative_allowed, customer_role, asset_symbols, reconciliation_role)
VALUES ('1170','Uncollected Fees in Customer Custody','ASSET','DEBIT',false,NULL,'{USDC,USDT}',NULL);

CREATE FUNCTION ledger.custodial_transfer_accounts(p_asset uuid, p_custody_instance text, p_revenue_chart text)
RETURNS TABLE(custody_account uuid, revenue_account uuid, expense_account uuid, uncollected_account uuid)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT w.custody_account,
           (SELECT a.id FROM ledger.accounts a WHERE a.owner_type = 'PLATFORM' AND a.asset_id = p_asset
              AND p_revenue_chart IN ('4100','4110') AND a.chart_code = p_revenue_chart
              AND a.instance_key = 'primary' AND a.status = 'OPEN'),
           w.expense_account,
           (SELECT a.id FROM ledger.accounts a WHERE a.owner_type = 'PLATFORM' AND a.asset_id = p_asset
              AND a.chart_code = '1170' AND a.instance_key = p_custody_instance AND a.status = 'OPEN')
    FROM ledger.withdrawal_accounts(p_asset, p_custody_instance) w;
$$;

-- Settles a custodial transfer's reservation: the amount leaves customer
-- backing, the fees are earned, and the fee tokens (still in the customer's
-- wallet) move from customer backing to uncollected fees.
CREATE FUNCTION ledger.settle_custodial_transfer(p_reservation uuid, p_economic_key text, p_custody_instance text,
    p_amount text, p_fees text, p_revenue_chart text, p_evidence_reference text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_asset uuid;
    v_accounts record;
    v_posted record;
    v_fees numeric := ledger.parse_amount_or_zero(p_fees);
BEGIN
    SELECT r.asset_id INTO v_asset FROM ledger.reservations r WHERE r.id = p_reservation;
    SELECT * INTO v_accounts FROM ledger.custodial_transfer_accounts(v_asset, p_custody_instance, p_revenue_chart);
    IF v_accounts.custody_account IS NULL
       OR (v_fees > 0 AND (v_accounts.revenue_account IS NULL OR v_accounts.uncollected_account IS NULL)) THEN
        RAISE EXCEPTION 'the custody, fee revenue and uncollected fee accounts must be open' USING ERRCODE = 'LE008';
    END IF;
    IF v_fees > 0 THEN
        SELECT * INTO v_posted FROM ledger.consume_reservation(p_reservation, p_economic_key, 'WITHDRAWAL_SETTLEMENT',
            'WITHDRAWAL_SETTLED', ARRAY[v_accounts.custody_account, v_accounts.revenue_account],
            ARRAY[p_amount, v_fees::text], p_evidence_reference, 'SYSTEM', NULL, NULL);
        PERFORM ledger.post_journal('CUSTODIAL_FEE_UNCOLLECTED', p_economic_key, 'FEE_HELD_IN_CUSTODY', NULL,
            ARRAY[v_accounts.uncollected_account, v_accounts.custody_account], ARRAY[v_asset, v_asset],
            ARRAY['DEBIT','CREDIT'], ARRAY[v_fees::text, v_fees::text],
            'Fees earned and still held, uncollected, in the customer custodial wallet', 'SYSTEM', NULL, NULL);
    ELSE
        SELECT * INTO v_posted FROM ledger.consume_reservation(p_reservation, p_economic_key, 'WITHDRAWAL_SETTLEMENT',
            'WITHDRAWAL_SETTLED', ARRAY[v_accounts.custody_account], ARRAY[p_amount], p_evidence_reference,
            'SYSTEM', NULL, NULL);
    END IF;
    RETURN v_posted.journal_id;
END;
$$;

-- The network cost the provider actually charged, in the transferred token:
-- an expense paid out of the transfer's uncollected fees (p_fees), and any
-- excess out of customer backing.
CREATE FUNCTION ledger.record_custodial_network_cost(p_economic_key text, p_asset uuid, p_custody_instance text,
    p_amount text, p_fees text, p_transaction uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_accounts record;
    v_posted record;
    v_amount numeric := ledger.parse_amount(p_amount);
    v_from_fees numeric;
    v_excess numeric;
    v_lines uuid[];
    v_amounts text[];
    v_directions text[];
BEGIN
    v_from_fees := least(v_amount, ledger.parse_amount_or_zero(p_fees));
    v_excess := v_amount - v_from_fees;
    SELECT * INTO v_accounts FROM ledger.custodial_transfer_accounts(p_asset, p_custody_instance, '4110');
    IF v_accounts.custody_account IS NULL OR v_accounts.expense_account IS NULL
       OR (v_from_fees > 0 AND v_accounts.uncollected_account IS NULL) THEN
        RAISE EXCEPTION 'the custody, uncollected fee and network expense accounts must be open' USING ERRCODE = 'LE008';
    END IF;
    v_lines := ARRAY[v_accounts.expense_account];
    v_amounts := ARRAY[v_amount::text];
    v_directions := ARRAY['DEBIT'];
    IF v_from_fees > 0 THEN
        v_lines := v_lines || v_accounts.uncollected_account;
        v_amounts := v_amounts || v_from_fees::text;
        v_directions := v_directions || 'CREDIT'::text;
    END IF;
    IF v_excess > 0 THEN
        v_lines := v_lines || v_accounts.custody_account;
        v_amounts := v_amounts || v_excess::text;
        v_directions := v_directions || 'CREDIT'::text;
    END IF;
    SELECT * INTO v_posted FROM ledger.post_journal('WITHDRAWAL_NETWORK_COST', p_economic_key, 'WITHDRAWAL_COST',
        p_transaction, v_lines, array_fill(p_asset, ARRAY[cardinality(v_lines)]), v_directions, v_amounts,
        'Provider network cost of a custodial transfer', 'SYSTEM', NULL, NULL);
    RETURN v_posted.journal_id;
END;
$$;

---------------------------------------------------------------------------
-- Chain verifier: settlement of both kinds
---------------------------------------------------------------------------
-- As in 202612040002, with one change for internal transfers: the deposit
-- the same chain transfer creates at the recipient's custodial address is
-- expected (it is the recipient's credit, through the deposit pipeline);
-- any other deposit for the transfer is a contradiction. On completion the
-- transaction is queued for the deposit pipeline's chain inspection, so the
-- recipient is credited even if the provider's webhook never arrives.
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
    v_settled := ledger.settle_custodial_transfer(v_withdrawal.reservation_id,
        'withdrawal-settlement:' || p_withdrawal::text, v_instance, v_withdrawal.amount_minor::text,
        (v_withdrawal.network_fee_minor + v_withdrawal.service_fee_minor)::text,
        CASE WHEN v_withdrawal.recipient_user_id IS NULL THEN '4110' ELSE '4100' END, p_evidence_reference);
    SELECT a.accounting_precision INTO v_precision FROM wallets.assets a WHERE a.id = v_withdrawal.asset_id;
    SELECT sum(ceil((f->>'amount')::numeric * (10::numeric ^ v_precision))) INTO v_actual
    FROM jsonb_array_elements(coalesce(v_withdrawal.provider_fee, '[]'::jsonb)) f
    WHERE f->>'id' = v_withdrawal.provider_asset_code AND (f->>'amount') ~ '^[0-9]{1,18}(\.[0-9]{1,18})?$';
    IF v_actual > 0 THEN
        BEGIN
            v_fee_journal := ledger.record_custodial_network_cost('withdrawal-network-cost:' || p_withdrawal::text,
                v_withdrawal.asset_id, v_instance, v_actual::text,
                (v_withdrawal.network_fee_minor + v_withdrawal.service_fee_minor)::text, v_withdrawal.transaction_id);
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

---------------------------------------------------------------------------
-- Balances: chain observations every ten minutes, provider observations,
-- and the per-customer custody position after each chain observation
---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION withdrawals.custody_balance_targets(p_limit integer)
RETURNS TABLE(provider_wallet_id uuid, asset_network_id uuid, network_code text, chain_family text, address text,
    token_contract text, token_decimals smallint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT pw.id, an.id, n.code, n.chain_family, pw.addresses ->> upper(pn.provider_network_code),
           an.token_contract::text, an.token_decimals
    FROM custody.provider_wallets pw
    JOIN integrations.provider_networks pn ON pn.provider_id = pw.provider_id AND pn.retired_at IS NULL
    JOIN wallets.networks n ON n.id = pn.network_id
    JOIN wallets.asset_networks an ON an.network_id = n.id AND an.status = 'ENABLED'
    LEFT JOIN LATERAL (SELECT max(o.observed_at) AS observed_at FROM payments.custody_balance_observations o
                       WHERE o.provider_wallet_id = pw.id AND o.asset_network_id = an.id) last ON true
    WHERE pw.status = 'CREATED' AND pw.environment = integrations.declared_environment()
      AND pw.addresses ? upper(pn.provider_network_code)
      AND (last.observed_at IS NULL OR last.observed_at <= clock_timestamp() - interval '10 minutes')
    ORDER BY last.observed_at NULLS FIRST, pw.completed_at, an.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 200);
$$;

-- Evaluates one customer's custody position for one asset from current
-- chain observations of every network their custodial wallet uses:
--   expected = ledger total (available + reserved)
--              − in-flight outgoing totals (submitted, not settled)
--              − deposits credited after the network's observation
--   SHORTFALL when the chain holds less than expected (opens or updates the
--   customer's shortfall), MATCHED otherwise (closes it), STALE when any
--   observation is older than 30 minutes (no decision), NO_WALLET.
CREATE FUNCTION withdrawals.evaluate_custody_position(p_customer uuid, p_asset uuid) RETURNS text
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
    SELECT coalesce(sum(w.network_fee_minor + w.service_fee_minor
                        - least(coalesce(w.actual_network_fee_minor, 0), w.network_fee_minor + w.service_fee_minor)), 0)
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

CREATE OR REPLACE FUNCTION withdrawals.record_custody_balance(p_provider_wallet uuid, p_asset_network uuid,
    p_balance_base_units text, p_block_reference text, p_evidence_reference text, p_evidence_sha256 bytea,
    p_observed_at timestamptz) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_address text;
    v_customer uuid;
    v_asset uuid;
    v_id uuid;
BEGIN
    IF p_balance_base_units IS NULL OR p_balance_base_units !~ '^[0-9]{1,60}$'
       OR p_block_reference IS NULL OR NOT withdrawals.printable(p_block_reference, 128)
       OR p_evidence_reference IS NULL OR NOT withdrawals.printable(p_evidence_reference, 512)
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32 OR p_observed_at IS NULL THEN
        RAISE EXCEPTION 'invalid custody balance observation' USING ERRCODE = 'WD001';
    END IF;
    SELECT pw.addresses ->> upper(pn.provider_network_code), pw.customer_id, an.asset_id
    INTO v_address, v_customer, v_asset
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
    IF v_customer IS NOT NULL THEN
        PERFORM withdrawals.evaluate_custody_position(v_customer, v_asset);
    END IF;
    RETURN v_id;
END;
$$;

-- Provider wallets whose balance the executor should read (every ten
-- minutes at most).
CREATE FUNCTION withdrawals.provider_balance_targets(p_limit integer)
RETURNS TABLE(provider_wallet_id uuid, external_wallet_id text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT pw.id, pw.external_wallet_id
    FROM custody.provider_wallets pw
    LEFT JOIN payments.provider_balance_syncs s ON s.provider_wallet_id = pw.id
    WHERE pw.status = 'CREATED' AND pw.environment = integrations.declared_environment()
      AND pw.external_wallet_id IS NOT NULL
      AND (s.synced_at IS NULL OR s.synced_at <= clock_timestamp() - interval '10 minutes')
    ORDER BY s.synced_at NULLS FIRST, pw.id
    LIMIT least(greatest(coalesce(p_limit, 1), 1), 50);
$$;

-- Records the provider's balance breakdown (a JSON array of {"id": provider
-- asset code, "balance": exact decimal text}). Only verified mappings are
-- recorded, in token base units; an amount with more decimals than the token
-- is not representable and is skipped. Returns how many were recorded.
CREATE FUNCTION withdrawals.record_provider_balances(p_provider_wallet uuid, p_entries jsonb,
    p_evidence_sha256 bytea) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_wallet record;
    v_entry record;
    v_base numeric;
    v_count integer := 0;
BEGIN
    IF p_entries IS NULL OR jsonb_typeof(p_entries) <> 'array' OR jsonb_array_length(p_entries) > 200
       OR p_evidence_sha256 IS NULL OR length(p_evidence_sha256) <> 32 THEN
        RAISE EXCEPTION 'invalid provider balance' USING ERRCODE = 'WD001';
    END IF;
    SELECT pw.id, pw.provider_id, pw.environment INTO v_wallet FROM custody.provider_wallets pw
    WHERE pw.id = p_provider_wallet AND pw.status = 'CREATED' AND pw.environment = integrations.declared_environment();
    IF NOT FOUND THEN
        RAISE EXCEPTION 'unknown provider wallet' USING ERRCODE = 'WD020';
    END IF;
    FOR v_entry IN
        SELECT m.asset_network_id, m.provider_asset_code, an.token_decimals, e.value ->> 'balance' AS balance
        FROM jsonb_array_elements(p_entries) e
        JOIN integrations.provider_assets m ON m.provider_id = v_wallet.provider_id
            AND m.environment = v_wallet.environment AND m.provider_asset_code = e.value ->> 'id'
            AND m.status = 'CATALOG_VERIFIED'
        JOIN wallets.asset_networks an ON an.id = m.asset_network_id
        WHERE jsonb_typeof(e.value) = 'object' AND (e.value ->> 'balance') ~ '^[0-9]{1,30}(\.[0-9]{1,36})?$'
    LOOP
        v_base := v_entry.balance::numeric * (10::numeric ^ v_entry.token_decimals);
        IF v_base <> trunc(v_base) THEN
            CONTINUE;
        END IF;
        INSERT INTO payments.provider_balance_observations(provider_wallet_id, asset_network_id, provider_asset_code,
            balance_base_units, evidence_sha256)
        VALUES (p_provider_wallet, v_entry.asset_network_id, v_entry.provider_asset_code, trunc(v_base),
            p_evidence_sha256);
        v_count := v_count + 1;
    END LOOP;
    INSERT INTO payments.provider_balance_syncs(provider_wallet_id, synced_at, evidence_sha256)
    VALUES (p_provider_wallet, clock_timestamp(), p_evidence_sha256)
    ON CONFLICT (provider_wallet_id) DO UPDATE SET synced_at = EXCLUDED.synced_at,
        evidence_sha256 = EXCLUDED.evidence_sha256;
    RETURN v_count;
END;
$$;

-- Customer-facing synchronization state of their custodial balances: per
-- network, the age of the latest chain observation and whether an open
-- shortfall holds spending. Never balances from the provider.
CREATE FUNCTION withdrawals.custody_status(p_customer uuid)
RETURNS TABLE(asset text, network_code text, observed_at text, synchronized boolean, under_review boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT s.symbol, n.code, withdrawals.utc(o.observed_at),
           coalesce(o.observed_at > clock_timestamp() - interval '30 minutes', false),
           EXISTS (SELECT 1 FROM payments.custody_shortfalls f
                   WHERE f.user_id = p_customer AND f.asset_id = s.id AND f.resolved_at IS NULL)
    FROM custody.provider_wallets pw
    JOIN integrations.provider_networks pn ON pn.provider_id = pw.provider_id AND pn.retired_at IS NULL
    JOIN wallets.networks n ON n.id = pn.network_id
    JOIN wallets.asset_networks an ON an.network_id = n.id AND an.status = 'ENABLED'
    JOIN wallets.assets s ON s.id = an.asset_id
    LEFT JOIN LATERAL (SELECT max(b.observed_at) AS observed_at FROM payments.custody_balance_observations b
                       WHERE b.provider_wallet_id = pw.id AND b.asset_network_id = an.id) o ON true
    WHERE p_customer IS NOT NULL AND pw.customer_id = p_customer AND pw.status = 'CREATED'
      AND pw.environment = integrations.environment_status() AND pw.addresses ? upper(pn.provider_network_code)
    ORDER BY s.symbol, n.code;
$$;

---------------------------------------------------------------------------
-- Reconciliation (deypay_ledger_controller)
---------------------------------------------------------------------------
-- Custody per provider network (202612040002), now against customer backing
-- plus uncollected fees: the chain holds both.
CREATE OR REPLACE FUNCTION operations.reconcile_custody_balances(p_run uuid, p_max_age interval) RETURNS integer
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
               -- Customer backing plus the fees DEYPAY earned that are still
               -- held, uncollected, in the same custodial wallets (1170).
               (SELECT b.balance_minor FROM ledger.accounts a JOIN ledger.balances b ON b.account_id = a.id
                WHERE a.owner_type = 'PLATFORM' AND a.asset_id = l.asset_id
                  AND a.chart_code = CASE l.symbol WHEN 'USDC' THEN '1100' WHEN 'USDT' THEN '1110' END
                  AND a.instance_key = (SELECT lower(p.provider_code) || '.' || n.code
                                        FROM integrations.providers p, wallets.networks n
                                        WHERE p.id = l.provider_id AND n.id = l.network_id))
               + coalesce((SELECT b.balance_minor FROM ledger.accounts a JOIN ledger.balances b ON b.account_id = a.id
                WHERE a.owner_type = 'PLATFORM' AND a.asset_id = l.asset_id AND a.chart_code = '1170'
                  AND a.instance_key = (SELECT lower(p.provider_code) || '.' || n.code
                                        FROM integrations.providers p, wallets.networks n
                                        WHERE p.id = l.provider_id AND n.id = l.network_id)), 0) AS ledger_balance,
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
            jsonb_build_object('check', 'CUSTODY_BACKING_AND_UNCOLLECTED_FEES', 'network_id', item.network_id, 'wallets', item.wallets,
                'stale_observations', item.stale));
        IF outcome <> 'MATCHED' THEN
            found_count := found_count + 1;
        END IF;
    END LOOP;
    RETURN found_count;
END;
$$;

-- Per-customer custody: open shortfalls, and the provider's latest reported
-- balance against the latest chain observation of the same wallet and
-- token (both no older than p_max_age).
CREATE FUNCTION operations.reconcile_customer_custody(p_run uuid, p_max_age interval) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    run operations.reconciliation_runs%ROWTYPE := operations.running(p_run);
    item record;
    found_count integer := 0;
BEGIN
    IF p_max_age IS NULL OR p_max_age <= interval '0' THEN
        RAISE EXCEPTION 'a positive observation age is required' USING ERRCODE = 'LE006';
    END IF;
    FOR item IN
        SELECT s.id, s.user_id, s.asset_id, s.expected_minor, s.observed_minor, s.detected_at
        FROM payments.custody_shortfalls s WHERE s.resolved_at IS NULL ORDER BY s.detected_at, s.id
    LOOP
        PERFORM operations.record_item(run.id, 'SHORTFALL', 'CUSTOMER_CUSTODY_SHORTFALL', 'CRITICAL', NULL, NULL,
            'custody-shortfall:' || item.id::text, NULL, item.detected_at, item.asset_id, item.observed_minor,
            item.expected_minor, jsonb_build_object('check', 'CUSTOMER_CUSTODY', 'customer_id', item.user_id));
        found_count := found_count + 1;
    END LOOP;
    FOR item IN
        SELECT pw.id AS wallet, an.id AS asset_network, an.asset_id, p.balance_base_units AS provider_balance,
               c.balance_base_units AS chain_balance, p.observed_at
        FROM custody.provider_wallets pw
        JOIN LATERAL (SELECT DISTINCT ON (o.asset_network_id) o.asset_network_id, o.balance_base_units, o.observed_at
                      FROM payments.provider_balance_observations o
                      WHERE o.provider_wallet_id = pw.id AND o.observed_at > now() - p_max_age
                      ORDER BY o.asset_network_id, o.observed_at DESC) p ON true
        JOIN wallets.asset_networks an ON an.id = p.asset_network_id
        JOIN LATERAL (SELECT b.balance_base_units FROM payments.custody_balance_observations b
                      WHERE b.provider_wallet_id = pw.id AND b.asset_network_id = an.id
                        AND b.observed_at > now() - p_max_age
                      ORDER BY b.observed_at DESC LIMIT 1) c ON true
        WHERE pw.status = 'CREATED' AND p.balance_base_units <> c.balance_base_units
        ORDER BY pw.id, an.id
    LOOP
        PERFORM operations.record_item(run.id, 'AMOUNT_MISMATCH', 'PROVIDER_CHAIN_BALANCE_MISMATCH', 'MEDIUM', NULL,
            NULL, 'provider-balance:' || item.wallet::text || ':' || item.asset_network::text, NULL, item.observed_at,
            item.asset_id, NULL, NULL, jsonb_build_object('check', 'PROVIDER_BALANCE', 'provider_wallet_id',
                item.wallet, 'provider_base_units', item.provider_balance::text,
                'chain_base_units', item.chain_balance::text));
        found_count := found_count + 1;
    END LOOP;
    RETURN found_count;
END;
$$;

REVOKE ALL ON FUNCTION
    integrations.environment_status(),
    ledger.custodial_transfer_accounts(uuid,text,text),
    ledger.settle_custodial_transfer(uuid,text,text,text,text,text,text),
    ledger.record_custodial_network_cost(text,uuid,text,text,text,uuid),
    deposits.request_chain_recovery(uuid,text,text,text,uuid),
    deposits.history_targets(integer,integer),
    deposits.record_history_receipt(uuid,text,text,text),
    deposits.record_history_page(uuid,integer,jsonb,boolean,bytea,integer),
    deposits.record_history_failure(uuid,integer),
    deposits.recovery_work(integer),
    deposits.finish_recovery(uuid,text),
    operations.reconcile_customer_custody(uuid,interval)
FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA withdrawals FROM PUBLIC;
