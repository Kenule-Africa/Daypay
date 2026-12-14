-- Allocate existing ledger backing only. No provider movement or route change.
CREATE FUNCTION ledger.custody_credits(p_account uuid,p_debit numeric)
RETURNS TABLE(accounts uuid[], amounts text[])
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    item record;
    portion numeric;
BEGIN
    -- All callers lock the same asset's backing in a stable order.
    FOR item IN
        SELECT b.account_id, b.balance_minor
        FROM ledger.accounts src
        JOIN ledger.accounts a ON a.asset_id=src.asset_id AND a.chart_code=src.chart_code
            AND a.owner_type='PLATFORM' AND a.status='OPEN'
            AND (a.id=src.id OR (src.instance_key IN ('onswitch.polygon','onswitch.solana')
                AND a.instance_key IN ('onswitch.polygon','onswitch.solana')))
        JOIN ledger.balances b ON b.account_id=a.id
        WHERE src.id=p_account AND src.chart_code IN ('1100','1110')
        ORDER BY b.account_id FOR UPDATE OF b
    LOOP
        portion := least(item.balance_minor,p_debit);
        IF portion>0 THEN
            accounts := array_append(accounts,item.account_id);
            amounts := array_append(amounts,portion::text);
            p_debit := p_debit-portion;
        END IF;
    END LOOP;
    IF p_debit<>0 THEN RAISE EXCEPTION 'insufficient backing' USING ERRCODE='LE002'; END IF;
    RETURN NEXT;
END;
$$;
REVOKE ALL ON FUNCTION ledger.custody_credits(uuid,numeric) FROM PUBLIC;

CREATE OR REPLACE FUNCTION ledger.settle_custodial_transfer(p_reservation uuid, p_economic_key text, p_custody_instance text,
    p_amount text, p_fees text, p_revenue_chart text, p_evidence_reference text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_asset uuid;
    v_accounts record;
    v_posted record;
    credits record;
    v_fees numeric := ledger.parse_amount_or_zero(p_fees);
BEGIN
    SELECT r.asset_id INTO v_asset FROM ledger.reservations r WHERE r.id = p_reservation;
    SELECT * INTO v_accounts FROM ledger.custodial_transfer_accounts(v_asset, p_custody_instance, p_revenue_chart);
    IF v_accounts.custody_account IS NULL
       OR (v_fees > 0 AND (v_accounts.revenue_account IS NULL OR v_accounts.uncollected_account IS NULL)) THEN
        RAISE EXCEPTION 'the custody, fee revenue and uncollected fee accounts must be open' USING ERRCODE = 'LE008';
    END IF;
    SELECT * INTO credits FROM ledger.custody_credits(v_accounts.custody_account,ledger.parse_amount(p_amount));
    IF v_fees > 0 THEN
        credits.accounts := array_append(credits.accounts,v_accounts.revenue_account);
        credits.amounts := array_append(credits.amounts,v_fees::text);
    END IF;
    SELECT * INTO v_posted FROM ledger.consume_reservation(p_reservation,p_economic_key,'WITHDRAWAL_SETTLEMENT',
        'WITHDRAWAL_SETTLED',credits.accounts,credits.amounts,p_evidence_reference,'SYSTEM',NULL,NULL);
    IF v_fees > 0 THEN
        SELECT * INTO credits FROM ledger.custody_credits(v_accounts.custody_account,v_fees);
        PERFORM ledger.post_journal('CUSTODIAL_FEE_UNCOLLECTED',p_economic_key,'FEE_HELD_IN_CUSTODY',NULL,
            array_prepend(v_accounts.uncollected_account,credits.accounts),
            array_fill(v_asset,ARRAY[1+cardinality(credits.accounts)]),
            array_prepend('DEBIT'::text,array_fill('CREDIT'::text,ARRAY[cardinality(credits.accounts)])),
            array_prepend(v_fees::text,credits.amounts),
            'Fees earned and still held, uncollected, in the customer custodial wallet','SYSTEM',NULL,NULL);
    END IF;
    RETURN v_posted.journal_id;
END;
$$;

CREATE OR REPLACE FUNCTION ledger.record_custodial_network_cost(p_economic_key text, p_asset uuid, p_custody_instance text,
    p_amount text, p_fees text, p_transaction uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_accounts record;
    v_posted record;
    v_amount numeric := ledger.parse_amount(p_amount);
    v_from_fees numeric;
    v_excess numeric;
    credits record;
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
        SELECT * INTO credits FROM ledger.custody_credits(v_accounts.custody_account,v_excess);
        v_lines := v_lines || credits.accounts;
        v_amounts := v_amounts || credits.amounts;
        v_directions := v_directions || array_fill('CREDIT'::text,ARRAY[cardinality(credits.accounts)]);
    END IF;
    SELECT * INTO v_posted FROM ledger.post_journal('WITHDRAWAL_NETWORK_COST', p_economic_key, 'WITHDRAWAL_COST',
        p_transaction, v_lines, array_fill(p_asset, ARRAY[cardinality(v_lines)]), v_directions, v_amounts,
        'Provider network cost of a custodial transfer', 'SYSTEM', NULL, NULL);
    RETURN v_posted.journal_id;
END;
$$;

-- Reuse the same complete provider read used for per-customer solvency.
ALTER FUNCTION withdrawals.provider_position(uuid,uuid) SECURITY DEFINER;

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
            SELECT DISTINCT pw.id AS wallet,pw.provider_id,an.asset_id,s.symbol,
                pw.addresses ?& ARRAY['POLYGON','SOLANA'] AND p.provider_code='ONSWITCH' AS unified,
                CASE WHEN p.provider_code='ONSWITCH' THEN NULL ELSE an.network_id END AS network_id
            FROM custody.provider_wallets pw JOIN integrations.providers p ON p.id=pw.provider_id
            JOIN integrations.provider_networks pn ON pn.provider_id=pw.provider_id AND pn.retired_at IS NULL
            JOIN wallets.asset_networks an ON an.network_id=pn.network_id AND an.status='ENABLED'
            JOIN wallets.assets s ON s.id=an.asset_id
            WHERE pw.status='CREATED'),
        latest AS (
            SELECT t.*,o.amount,o.observed_at FROM targets t
            LEFT JOIN LATERAL withdrawals.provider_position(t.wallet,t.asset_id) o ON true WHERE t.unified
            UNION ALL
            SELECT t.*,o.balance_base_units/(10::numeric ^ (an.token_decimals-s.accounting_precision)),o.observed_at
            FROM targets t JOIN wallets.asset_networks an ON an.asset_id=t.asset_id AND an.status='ENABLED'
            JOIN wallets.assets s ON s.id=t.asset_id
            JOIN integrations.provider_networks pn ON pn.network_id=an.network_id AND pn.provider_id=t.provider_id
                AND pn.retired_at IS NULL
            LEFT JOIN LATERAL (SELECT b.balance_base_units,b.observed_at FROM payments.custody_balance_observations b
                WHERE b.provider_wallet_id=t.wallet AND b.asset_network_id=an.id ORDER BY b.observed_at DESC LIMIT 1) o ON true
            WHERE NOT t.unified AND (t.network_id IS NULL OR t.network_id=an.network_id)),
        positions AS (
            SELECT provider_id,network_id,asset_id,symbol,count(DISTINCT wallet) AS wallets,
                count(*) FILTER (WHERE observed_at IS NULL OR observed_at < now()-p_max_age) AS stale,
                sum(amount) AS observed FROM latest GROUP BY provider_id,network_id,asset_id,symbol)
        SELECT l.*,ac.account,ac.ledger_balance FROM positions l
        CROSS JOIN LATERAL (
            SELECT (array_agg(a.id ORDER BY a.id) FILTER (WHERE a.chart_code<>'1170'))[1] AS account,
                sum(b.balance_minor) FILTER (WHERE a.chart_code<>'1170')
                + coalesce(sum(b.balance_minor) FILTER (WHERE a.chart_code='1170'),0) AS ledger_balance
            FROM ledger.accounts a JOIN ledger.balances b ON b.account_id=a.id
            JOIN integrations.providers p ON p.id=l.provider_id
            WHERE a.owner_type='PLATFORM' AND a.asset_id=l.asset_id
                AND a.chart_code IN ('1170',CASE l.symbol WHEN 'USDC' THEN '1100' WHEN 'USDT' THEN '1110' END)
                AND ((l.network_id IS NULL AND a.instance_key IN ('onswitch.polygon','onswitch.solana'))
                  OR a.instance_key=lower(p.provider_code)||'.'||(SELECT code FROM wallets.networks WHERE id=l.network_id))
        ) ac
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
            item.account, NULL, 'custody:' || item.provider_id::text || ':' || coalesce(item.network_id::text,'unified'), NULL, now(),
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

CREATE OR REPLACE FUNCTION operations.reconcile_customer_custody(p_run uuid, p_max_age interval) RETURNS integer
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
        WHERE pw.status = 'CREATED' AND NOT (pw.addresses ?& ARRAY['POLYGON','SOLANA'])
          AND p.balance_base_units <> c.balance_base_units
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

-- Distinct, exact same-token input lines can fund one requested output.
CREATE OR REPLACE FUNCTION withdrawals.evidence_matches(w payments.withdrawals, details jsonb) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT coalesce(details->>'reference'=w.provider_reference
        AND details->>'kind' IN ('send','transfer')
        AND wallets.canonical_address(n.chain_family, details->>'receiver')=w.recipient
        AND jsonb_array_length(details->'output')=1 AND details#>>'{output,0,id}'=w.provider_asset_code
        AND (SELECT count(*)=count(DISTINCT e->>'id')
                AND bool_and(coalesce((e->>'id')=ANY(withdrawals.funding_codes(w.id))
                    AND withdrawals.decimal_minor(e->>'amount',a.accounting_precision,'EXACT')>0,false))
                AND sum(withdrawals.decimal_minor(e->>'amount',a.accounting_precision,'EXACT'))=w.amount_minor
             FROM jsonb_array_elements(details->'input') e)
        AND withdrawals.decimal_minor(details#>>'{output,0,amount}',a.accounting_precision,'EXACT')=w.amount_minor
        AND (details->>'input_total' IS NULL OR withdrawals.decimal_minor(details->>'input_total',a.accounting_precision,'EXACT')=w.amount_minor)
        AND (details->>'output_total' IS NULL OR withdrawals.decimal_minor(details->>'output_total',a.accounting_precision,'EXACT')=w.amount_minor)
        AND (details->>'asset' IS NULL OR details->>'asset'=w.provider_asset_code)
        AND (details->>'amount' IS NULL OR withdrawals.decimal_minor(details->>'amount',a.accounting_precision,'EXACT')=w.amount_minor)
        AND CASE jsonb_array_length(details->'fee') WHEN 0 THEN
                withdrawals.decimal_minor(details->>'fee_total',a.accounting_precision,'EXACT')=0
            WHEN 1 THEN (details#>>'{fee,0,id}')=ANY(withdrawals.funding_codes(w.id))
                AND (details->>'fee_total' IS NULL OR (details->>'fee_total')::numeric=(details#>>'{fee,0,amount}')::numeric)
                AND (details#>>'{fee,0,amount}') ~ '^[0-9]{1,18}(\.[0-9]{1,18})?$'
            ELSE false END, false)
    FROM wallets.assets a JOIN wallets.networks n ON n.id=w.network_id WHERE a.id=w.asset_id
$$;
