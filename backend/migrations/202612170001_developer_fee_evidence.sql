-- DEC-058 · Developer fee evidence and the conversion fee (forward-only).
--
-- 1. Conversion carries the approved developer fee through OnSwitch's own
--    mechanism (owner decision 2026-12-16: the swap initiation takes
--    developer_fee and developer_recipient, as on- and off-ramp do; no
--    separate fee transfer and no hold-and-sweep). The policy table no longer
--    forces CONVERSION to zero; the fee itself is set only through a new,
--    approved pricing policy row (see the pricing procedures), never here.
-- 2. A developer fee is AUTHORIZED at submission with the quoted amount,
--    which may be the policy estimate (payment_quotes.developer_fee_evidence).
--    Initiation must state the actual fee: it is recorded as confirmed_minor
--    (evidence PROVIDER_INITIATION), or the order ends unfunded with a named
--    reason (PROVIDER_FEE_UNDISCLOSED, _NOT_APPLIED, _EXCEEDS_AUTHORIZED,
--    _ASSET_MISMATCH, _RECIPIENT_MISMATCH). An on-ramp shows no payment
--    instructions until this passes.
-- 3. Completion recognizes revenue once, from the provider's report, or from
--    the amount it confirmed at initiation; never above that and never from
--    the estimate. Conversion revenue posts to 4120 (Conversion Revenue).
--
-- Same function signatures, so grants are unchanged.

DO $$
DECLARE
    v_name text;
BEGIN
    SELECT c.conname INTO STRICT v_name FROM pg_constraint c
    WHERE c.conrelid = 'payments.pricing_policies'::regclass AND c.contype = 'c'
      AND pg_get_constraintdef(c.oid) LIKE '%CONVERSION%developer_fee_bps = 0%';
    EXECUTE format('ALTER TABLE payments.pricing_policies DROP CONSTRAINT %I', v_name);
    SELECT c.conname INTO STRICT v_name FROM pg_constraint c
    WHERE c.conrelid = 'payments.developer_fees'::regclass AND c.contype = 'c'
      AND pg_get_constraintdef(c.oid) LIKE '%operation_type%PAY_ANYONE%';
    EXECUTE format('ALTER TABLE payments.developer_fees DROP CONSTRAINT %I', v_name);
END;
$$;
ALTER TABLE payments.developer_fees ADD CONSTRAINT developer_fees_operation_type_check
    CHECK (operation_type IN ('ONRAMP','OFFRAMP','PAY_ANYONE','CONVERSION'));
COMMENT ON TABLE payments.pricing_policies IS
    'The DEYPAY developer fee of each payment product in basis points. Rows are never edited: a change retires a row '
    'and adds another, so a quote keeps its policy. Conversion may carry a fee since DEC-058.';

-- The fee the provider confirmed for this payment at initiation.
ALTER TABLE payments.developer_fees ADD COLUMN confirmed_minor numeric
    CHECK (confirmed_minor IS NULL OR (confirmed_minor > 0 AND confirmed_minor = trunc(confirmed_minor)));
ALTER TABLE payments.developer_fees ADD COLUMN confirmed_at timestamptz;
ALTER TABLE payments.developer_fees ADD COLUMN evidence text
    CHECK (evidence IS NULL OR evidence = 'PROVIDER_INITIATION');
ALTER TABLE payments.developer_fees ADD CONSTRAINT developer_fee_confirmation_complete
    CHECK ((confirmed_minor IS NULL) = (confirmed_at IS NULL) AND (confirmed_minor IS NULL) = (evidence IS NULL));

CREATE OR REPLACE FUNCTION withdrawals.apply_initiation(p_order uuid, p_answer jsonb, p_sha256 bytea) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_order payments.payment_orders%ROWTYPE;
    v_quote payments.payment_quotes%ROWTYPE;
    v_route record;
    v_precision integer;
    v_deposit numeric;
    v_destination numeric;
    v_fee numeric;
    v_fee_text text;
    v_fee_symbol text;
    v_fee_recipient text;
    v_fee_address text;
    v_fee_limit numeric;
    v_fee_asset record;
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
    -- DEC-058: the binding fee check. A quote's fee may be only an estimate
    -- (POLICY_ESTIMATE); the initiation record must state the actual fee, in
    -- the fee asset, to the authorized recipient, within what was authorized.
    -- Otherwise the order ends here, before any funding or instruction. The
    -- destination check above already holds the customer's receivable amount.
    IF v_reason IS NULL AND v_quote.developer_fee_bps > 0 THEN
        SELECT a.accounting_precision, a.symbol INTO v_fee_asset
        FROM wallets.asset_networks an JOIN wallets.assets a ON a.id = an.asset_id
        WHERE an.id = v_quote.developer_fee_asset_network_id;
        SELECT r.address INTO v_fee_address FROM payments.revenue_recipients r WHERE r.id = v_quote.revenue_recipient_id;
        v_fee_text := p_answer #>> '{developer_fee,amount}';
        v_fee := withdrawals.decimal_minor(v_fee_text, v_fee_asset.accounting_precision, 'FLOOR');
        v_fee_symbol := upper(p_answer #>> '{developer_fee,currency}');
        v_fee_recipient := btrim(p_answer #>> '{developer_fee,recipient}');
        v_fee_limit := CASE WHEN v_quote.developer_fee_evidence = 'POLICY_ESTIMATE'
                            THEN withdrawals.developer_fee_ceiling(v_quote.developer_fee_minor)
                            ELSE v_quote.developer_fee_minor END;
        IF v_fee_text IS NULL THEN
            v_reason := 'PROVIDER_FEE_UNDISCLOSED';
        ELSIF v_fee IS NULL OR v_fee <= 0 THEN
            v_reason := 'PROVIDER_FEE_NOT_APPLIED';
        ELSIF v_fee > v_fee_limit THEN
            v_reason := 'PROVIDER_FEE_EXCEEDS_AUTHORIZED';
        ELSIF v_fee_symbol IS NOT NULL AND v_fee_symbol NOT IN (v_fee_asset.symbol, v_fee_asset.symbol || '0') THEN
            v_reason := 'PROVIDER_FEE_ASSET_MISMATCH';
        ELSIF v_fee_recipient IS NOT NULL AND v_fee_recipient IS DISTINCT FROM v_fee_address
              AND lower(v_fee_recipient) IS DISTINCT FROM lower(v_fee_address) THEN
            v_reason := 'PROVIDER_FEE_RECIPIENT_MISMATCH';
        ELSE
            UPDATE payments.developer_fees f SET confirmed_minor = v_fee, confirmed_at = clock_timestamp(),
                evidence = 'PROVIDER_INITIATION', updated_at = clock_timestamp()
            WHERE f.order_id = p_order AND f.status = 'AUTHORIZED';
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

-- Revenue at completion (DEC-058): see the header.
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
        -- The provider's completion report states the fee earned; when it
        -- does not, the amount it confirmed at initiation for this payment
        -- stands (provider evidence either way, never the policy estimate).
        v_reported := CASE WHEN (p_answer #>> '{developer_fee,amount}') IS NOT NULL
                           THEN withdrawals.decimal_minor(p_answer #>> '{developer_fee,amount}', v_reported::integer, 'FLOOR')
                           ELSE v_fee.confirmed_minor END;
        IF v_reported IS NULL OR v_reported <= 0
           OR v_reported > coalesce(v_fee.confirmed_minor, v_fee.authorized_minor)
           OR upper(coalesce(p_answer #>> '{developer_fee,currency}', v_symbol)) NOT IN (v_symbol, v_symbol || '0') THEN
            UPDATE payments.developer_fees f SET status = 'UNDER_REVIEW',
                status_reason = CASE WHEN v_reported IS NULL THEN 'PROVIDER_FEE_UNDISCLOSED' ELSE 'PROVIDER_FEE_DIFFERS' END,
                updated_at = clock_timestamp()
            WHERE f.id = v_fee.id;
        ELSE
            SELECT 'revenue.' || lower(p.provider_code) || '.' || n.code INTO v_instance
            FROM integrations.providers p, wallets.asset_networks an JOIN wallets.networks n ON n.id = an.network_id
            WHERE p.id = v_order.provider_id AND an.id = v_fee.asset_network_id;
            BEGIN
                v_journal := ledger.recognize_developer_fee('developer-fee-earned:' || v_fee.id::text, v_fee.asset_id,
                    v_instance, v_reported::text, CASE WHEN v_order.operation_type IN ('ONRAMP','CONVERSION') THEN '4120' ELSE '4130' END,
                    v_order.transaction_id);
                UPDATE payments.developer_fees f SET status = 'EARNED', earned_minor = v_reported,
                    earned_journal_id = v_journal, earned_at = clock_timestamp(),
                    status_reason = CASE WHEN v_reported < coalesce(v_fee.confirmed_minor, v_fee.authorized_minor)
                                         THEN 'FEE_BELOW_AUTHORIZED' END,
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

-- DEC-058 · An approved maximum for an estimated network cost (assignment
-- §9). A PROVIDER_ESTIMATE schedule may carry network_fee_max_minor: the
-- fresh estimate plus its buffer is reserved and the actual cost charged
-- (DEC-031), and an estimate above the maximum is refused (WD012) instead of
-- being reserved. NULL keeps the earlier behaviour; FIXED schedules take no
-- maximum. Production funding stays FIXED (0.20) until the database
-- administrator records a new schedule.
ALTER TABLE payments.fee_schedules ADD COLUMN network_fee_max_minor numeric
    CHECK (network_fee_max_minor IS NULL OR (network_fee_max_minor > 0
        AND network_fee_max_minor = trunc(network_fee_max_minor) AND network_fee_max_minor < 1e30));
ALTER TABLE payments.fee_schedules ADD CONSTRAINT fee_schedule_maximum_only_for_estimates
    CHECK (network_fee_max_minor IS NULL OR network_fee_mode = 'PROVIDER_ESTIMATE');
-- The history guard names every column a recorded schedule keeps.
DROP TRIGGER fee_schedule_history ON payments.fee_schedules;
CREATE TRIGGER fee_schedule_history BEFORE UPDATE ON payments.fee_schedules FOR EACH ROW
    WHEN (OLD.retired_at IS NOT NULL OR NEW.retired_at IS NULL
          OR (OLD.id, OLD.operation_type, OLD.asset_id, OLD.network_id, OLD.service_flat_minor, OLD.service_rate_bps,
              OLD.service_min_minor, OLD.service_max_minor, OLD.network_fee_mode, OLD.network_fee_fixed_minor,
              OLD.network_fee_buffer_bps, OLD.network_fee_max_minor, OLD.valid_from, OLD.valid_until,
              OLD.approval_reference, OLD.created_by, OLD.created_at)
             IS DISTINCT FROM
             (NEW.id, NEW.operation_type, NEW.asset_id, NEW.network_id, NEW.service_flat_minor, NEW.service_rate_bps,
              NEW.service_min_minor, NEW.service_max_minor, NEW.network_fee_mode, NEW.network_fee_fixed_minor,
              NEW.network_fee_buffer_bps, NEW.network_fee_max_minor, NEW.valid_from, NEW.valid_until,
              NEW.approval_reference, NEW.created_by, NEW.created_at))
    EXECUTE FUNCTION audit.reject_mutation();

CREATE OR REPLACE FUNCTION withdrawals.network_fee(p_schedule payments.fee_schedules, p_asset_network uuid, p_precision integer,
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
    -- DEC-058: an estimate above the approved maximum closes the service
    -- until costs fall, rather than reserving or charging more.
    IF p_schedule.network_fee_max_minor IS NOT NULL AND fee_minor > p_schedule.network_fee_max_minor THEN
        RAISE EXCEPTION 'the network cost is above the approved maximum' USING ERRCODE = 'WD012';
    END IF;
END;
$$;


-- DEC-058 · Pricing in the administration console, read-only. Pricing,
-- funding fees and limits are still written only by the database
-- administrator (infrastructure/postgres/pricing-change.psql, versioned and
-- audited by approval reference); the console shows what is in force, its
-- approval and history, and the provider's payout bands as last confirmed.
CREATE OR REPLACE FUNCTION admin.configuration() RETURNS jsonb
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
        'suspensions', (SELECT count(*) FROM admin.financial_suspensions s WHERE s.lifted_at IS NULL),
        -- DEC-058: what customers are priced at, with its approval and history.
        'pricing', coalesce((SELECT jsonb_agg(jsonb_build_object('operation', p.operation_type,
            'developer_fee_bps', p.developer_fee_bps, 'approval_reference', p.approval_reference,
            'valid_from', p.valid_from, 'valid_until', p.valid_until, 'retired_at', p.retired_at,
            'active', p.retired_at IS NULL AND p.valid_from <= clock_timestamp()
                      AND (p.valid_until IS NULL OR p.valid_until > clock_timestamp()))
            ORDER BY p.operation_type, p.valid_from DESC, p.created_at DESC)
            FROM payments.pricing_policies p), '[]'),
        'funding_fees', coalesce((SELECT jsonb_agg(jsonb_build_object('operation', f.operation_type, 'asset', a.symbol,
            'network', n.code, 'mode', f.network_fee_mode,
            'fixed_minor', admin.minor_text(f.network_fee_fixed_minor), 'buffer_bps', f.network_fee_buffer_bps,
            'max_minor', admin.minor_text(f.network_fee_max_minor),
            'precision', a.accounting_precision, 'approval_reference', f.approval_reference,
            'valid_from', f.valid_from) ORDER BY f.operation_type, a.symbol, n.code)
            FROM payments.fee_schedules f JOIN wallets.assets a ON a.id = f.asset_id
            LEFT JOIN wallets.networks n ON n.id = f.network_id WHERE f.retired_at IS NULL), '[]'),
        'limits', coalesce((SELECT jsonb_agg(jsonb_build_object('asset', a.symbol, 'scope', l.scope,
            'amount_minor', admin.minor_text(l.amount_minor), 'precision', a.accounting_precision,
            'approval_reference', l.approval_reference) ORDER BY a.symbol, l.scope)
            FROM payments.withdrawal_limits l JOIN wallets.assets a ON a.id = l.asset_id
            WHERE l.retired_at IS NULL), '[]'),
        'provider_bands', coalesce((SELECT jsonb_agg(jsonb_build_object('provider', b.provider_code,
            'environment', b.environment, 'direction', b.direction, 'country', b.country, 'currency', b.currency,
            'channel', b.channel, 'min_usd', trim_scale(b.min_usd)::text, 'max_usd', trim_scale(b.max_usd)::text,
            'settlement_time', b.settlement_time, 'observed_at', b.observed_at, 'last_seen_at', b.last_seen_at,
            'fresh', b.last_seen_at > clock_timestamp() - interval '2 hours')
            ORDER BY b.provider_code, b.direction, b.country, b.currency, b.channel)
            FROM integrations.provider_corridor_limits b WHERE b.retired_at IS NULL), '[]'));
END;
$$;
