-- DEC-056. Mutable read scheduling is isolated from approved capabilities,
-- wallet evidence and ledger state. The wallet binds provider and environment.
CREATE TABLE payments.revenue_sync (
    wallet_id uuid NOT NULL REFERENCES payments.revenue_wallets,
    operation text NOT NULL CHECK (operation IN ('VERIFY','BALANCE','HISTORY')),
    attempted_at timestamptz NOT NULL,
    succeeded_at timestamptz,
    lease uuid,
    lease_until timestamptz,
    failures integer NOT NULL DEFAULT 0,
    failure text,
    http_status integer,
    retry_at timestamptz,
    retry_floor timestamptz,
    PRIMARY KEY(wallet_id,operation)
);

CREATE OR REPLACE FUNCTION withdrawals.revenue_wallet_work()
RETURNS TABLE(revenue_wallet_id uuid, external_wallet_id text, verify_due boolean, balance_due boolean,
    history_due boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    WITH deferred AS (
        SELECT wallet_id,operation FROM payments.revenue_sync
        WHERE retry_at>statement_timestamp() OR lease_until>statement_timestamp())
    SELECT w.id, w.external_wallet_id,
           v.operation IS NULL AND (w.verified_at IS NULL OR w.verified_at < clock_timestamp() - interval '12 hours'
               OR w.verification_status <> 'VERIFIED'),
           b.operation IS NULL AND w.verification_status = 'VERIFIED' AND coalesce((SELECT max(o.observed_at)
               FROM payments.revenue_balance_observations o WHERE o.revenue_wallet_id = w.id), '-infinity')
               < clock_timestamp() - interval '10 minutes',
           h.operation IS NULL AND w.verification_status = 'VERIFIED'
               AND coalesce(w.history_checked_at, '-infinity') < clock_timestamp() - interval '5 minutes'
    FROM payments.revenue_wallets w
    LEFT JOIN deferred v ON v.wallet_id=w.id AND v.operation='VERIFY'
    LEFT JOIN deferred b ON b.wallet_id=w.id AND b.operation='BALANCE'
    LEFT JOIN deferred h ON h.wallet_id=w.id AND h.operation='HISTORY'
    WHERE w.retired_at IS NULL AND w.provider_id = withdrawals.payment_provider()
      AND w.environment = integrations.declared_environment();
$$;

-- The existing work function supplies cadence and environment eligibility.
-- Serialize only the claim, then release all locks before making an HTTP call.
CREATE FUNCTION withdrawals.claim_revenue_sync(p_wallet uuid,p_operation text)
RETURNS TABLE(token uuid,provider text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    v_now timestamptz := clock_timestamp();
BEGIN
    SELECT p.provider_code INTO provider FROM payments.revenue_wallets w
    JOIN integrations.providers p ON p.id=w.provider_id
    WHERE w.id=p_wallet AND w.retired_at IS NULL AND w.environment=integrations.declared_environment()
    FOR UPDATE OF w SKIP LOCKED;
    IF NOT FOUND OR NOT EXISTS (
        SELECT FROM withdrawals.revenue_wallet_work() q WHERE q.revenue_wallet_id=p_wallet
          AND CASE p_operation WHEN 'VERIFY' THEN q.verify_due WHEN 'BALANCE' THEN q.balance_due
              WHEN 'HISTORY' THEN q.history_due ELSE false END
    ) THEN RETURN; END IF;
    token := gen_random_uuid();
    INSERT INTO payments.revenue_sync AS s(wallet_id,operation,attempted_at,lease,lease_until)
    VALUES(p_wallet,p_operation,v_now,token,v_now+interval '2 minutes')
    ON CONFLICT(wallet_id,operation) DO UPDATE SET attempted_at=v_now,lease=excluded.lease,lease_until=excluded.lease_until
    WHERE (s.lease_until IS NULL OR s.lease_until<=v_now) AND (s.retry_at IS NULL OR s.retry_at<=v_now);
    IF FOUND THEN RETURN NEXT; END IF;
END;
$$;

-- A receipt page alone is never proof that a scan finished.
CREATE OR REPLACE FUNCTION withdrawals.record_revenue_receipts(p_wallet uuid, p_receipts jsonb, p_sha256 bytea) RETURNS integer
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
    RETURN v_count;
END;
$$;

-- One short transaction per response. Expired or superseded workers cannot
-- publish evidence, change the schedule or mark a partial scan successful.
CREATE FUNCTION withdrawals.finish_revenue_sync(p_wallet uuid,p_operation text,p_token uuid,
    p_data jsonb,p_digest bytea,p_error text,p_http integer,p_retry bigint,p_more boolean)
RETURNS TABLE(added integer,failures integer,failure text,retry_at text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    s payments.revenue_sync%ROWTYPE;
    v_now timestamptz := clock_timestamp();
    delay_seconds integer;
    v_retry timestamptz;
    v_floor timestamptz;
BEGIN
    PERFORM 1 FROM payments.revenue_wallets w WHERE w.id=p_wallet AND w.retired_at IS NULL
        AND w.environment=integrations.declared_environment()
        AND (p_operation='VERIFY' OR w.verification_status='VERIFIED') FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;
    SELECT * INTO s FROM payments.revenue_sync t WHERE t.wallet_id=p_wallet AND t.operation=p_operation
        AND t.lease=p_token AND t.lease_until>clock_timestamp() FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;
    added := 0;
    failure := p_error;
    IF failure IS NOT NULL AND failure NOT IN ('PROVIDER_SUBSCRIPTION','PROVIDER_UNSUPPORTED','PROVIDER_CONFIGURATION',
        'PROVIDER_AUTHENTICATION','PROVIDER_AUTHORIZATION','PROVIDER_RATE_LIMITED','PROVIDER_TIMEOUT',
        'PROVIDER_UNAVAILABLE','PROVIDER_TRANSPORT','PROVIDER_REJECTED','PROVIDER_INVALID_REQUEST',
        'PROVIDER_INVALID_RESPONSE','PROVIDER_RECONCILIATION','PROVIDER_SECURITY','PROVIDER_NOT_FOUND',
        'HISTORY_INCOMPLETE') THEN RAISE EXCEPTION 'invalid error code' USING ERRCODE='PY001'; END IF;
    IF failure IS NULL THEN
        IF p_operation='VERIFY' THEN
            IF withdrawals.record_revenue_wallet(p_wallet,p_data->>'id',p_data->'addresses',p_digest)<>'VERIFIED'
                THEN failure := 'WALLET_MISMATCH'; END IF;
        ELSIF p_operation='BALANCE' THEN
            IF withdrawals.record_revenue_balances(p_wallet,p_data,p_digest)=0
                THEN failure := 'PROVIDER_INVALID_RESPONSE'; END IF;
        ELSE
            added := withdrawals.record_revenue_receipts(p_wallet,p_data,p_digest);
            IF p_more THEN
                UPDATE payments.revenue_sync SET lease_until=v_now+interval '2 minutes'
                WHERE wallet_id=p_wallet AND operation=p_operation;
                failures := s.failures;
                RETURN NEXT;
                RETURN;
            END IF;
            UPDATE payments.revenue_wallets SET history_checked_at=v_now WHERE id=p_wallet;
        END IF;
    END IF;
    failures := 0;
    IF failure IS NOT NULL THEN
        failures := least(30,s.failures+1);
        delay_seconds := CASE
            WHEN failure IN ('PROVIDER_SUBSCRIPTION','PROVIDER_UNSUPPORTED') THEN 86400
            WHEN failure IN ('PROVIDER_TRANSPORT','PROVIDER_TIMEOUT','PROVIDER_UNAVAILABLE','PROVIDER_RATE_LIMITED')
                THEN least(3600,60*(1 << least(s.failures,6)))
            ELSE 21600 END;
        v_floor := v_now+make_interval(secs=>greatest(0,least(coalesce(p_retry,0),4294967295)));
        IF p_retry IS NULL THEN v_floor := NULL; END IF;
        v_retry := greatest(v_floor,v_now+make_interval(secs=>delay_seconds+floor(random()*delay_seconds/5)));
    END IF;
    UPDATE payments.revenue_sync t SET lease=NULL,lease_until=NULL,
        succeeded_at=CASE WHEN finish_revenue_sync.failure IS NULL THEN v_now ELSE s.succeeded_at END,
        failures=finish_revenue_sync.failures,failure=finish_revenue_sync.failure,
        http_status=p_http,retry_at=v_retry,retry_floor=v_floor
    WHERE t.wallet_id=p_wallet AND t.operation=p_operation;
    IF s.failure IS DISTINCT FROM failure THEN
        INSERT INTO audit.audit_events(actor_type,action,resource_type,resource_id,reason,metadata)
        VALUES('SYSTEM',CASE WHEN failure IS NULL THEN 'REVENUE_SYNC_RECOVERED' ELSE 'REVENUE_SYNC_FAILED' END,
            'REVENUE_WALLET',p_wallet,failure,jsonb_build_object('operation',p_operation,'http_status',p_http,
                'retry_at',v_retry,'correlation',p_token));
    END IF;
    retry_at := v_retry::text;
    RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION withdrawals.claim_revenue_sync(uuid,text),
    withdrawals.finish_revenue_sync(uuid,text,uuid,jsonb,bytea,text,integer,bigint,boolean) FROM PUBLIC;

