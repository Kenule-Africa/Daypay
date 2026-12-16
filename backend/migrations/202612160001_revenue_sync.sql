-- DEC-056. Mutable read scheduling is isolated from approved capabilities,
-- wallet evidence and ledger state. The wallet binds provider and environment.
CREATE TABLE payments.revenue_sync (
    wallet_id uuid NOT NULL REFERENCES payments.revenue_wallets,
    operation text NOT NULL CHECK (operation IN ('VERIFY','BALANCE','HISTORY')),
    attempted_at timestamptz NOT NULL,
    succeeded_at timestamptz,
    lease uuid,
    lease_until timestamptz,
    resume_page integer NOT NULL DEFAULT 2 CHECK (resume_page >= 2),
    lease_step smallint NOT NULL DEFAULT 0 CHECK (lease_step BETWEEN 0 AND 2),
    partial_at timestamptz,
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
           b.operation IS NULL AND w.verification_status = 'VERIFIED' AND coalesce((SELECT s.succeeded_at
               FROM payments.revenue_sync s WHERE s.wallet_id=w.id AND s.operation='BALANCE'), '-infinity')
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
RETURNS TABLE(token uuid,provider text,resume_page integer)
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
    ON CONFLICT(wallet_id,operation) DO UPDATE SET attempted_at=v_now,lease_step=0,lease=excluded.lease,lease_until=excluded.lease_until
    WHERE (s.lease_until IS NULL OR s.lease_until<=v_now) AND (s.retry_at IS NULL OR s.retry_at<=v_now)
    RETURNING s.resume_page INTO resume_page;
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
    v_page integer;
    v_scanning boolean := false;
    v_expected integer;
    v_observed integer;
    v_balances jsonb;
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
        'BALANCE_INCOMPLETE') THEN RAISE EXCEPTION 'invalid error code' USING ERRCODE='PY001'; END IF;
    IF failure IS NULL THEN
        IF p_operation='VERIFY' THEN
            IF withdrawals.record_revenue_wallet(p_wallet,p_data->>'id',p_data->'addresses',p_digest)<>'VERIFIED'
                THEN failure := 'WALLET_MISMATCH'; END IF;
        ELSIF p_operation='BALANCE' THEN
            -- Retain unambiguous observations, even on an incomplete read.
            -- Missing or conflicting entries are never materialized as zero.
            SELECT count(*) INTO v_expected FROM payments.revenue_recipients r
            WHERE r.revenue_wallet_id=p_wallet AND r.retired_at IS NULL;
            SELECT coalesce(jsonb_agg(b.item),'[]') INTO v_balances
            FROM (SELECT e AS item,count(*) OVER (PARTITION BY lower(e->>'asset')) AS copies
                  FROM jsonb_array_elements(p_data) e) b WHERE b.copies=1;
            v_observed := withdrawals.record_revenue_balances(p_wallet,v_balances,p_digest);
            IF v_expected=0 OR v_observed<>v_expected THEN
                failure := 'BALANCE_INCOMPLETE';
            END IF;
        ELSE
            v_page := (p_data->>'page')::integer;
            IF v_page IS DISTINCT FROM (CASE s.lease_step WHEN 0 THEN 1 WHEN 1 THEN s.resume_page
                    ELSE s.resume_page+1 END) OR p_more IS NULL THEN
                RAISE EXCEPTION 'unexpected history page' USING ERRCODE='PY001';
            END IF;
            added := withdrawals.record_revenue_receipts(p_wallet,p_data->'receipts',p_digest);
            IF p_more AND s.lease_step<2 THEN
                UPDATE payments.revenue_sync SET lease_step=s.lease_step+1,lease_until=v_now+interval '2 minutes'
                WHERE wallet_id=p_wallet AND operation=p_operation;
                failures := s.failures;
                RETURN NEXT;
                RETURN;
            ELSIF p_more THEN
                -- New checkpoint and receipts commit together. Access recovered,
                -- but we have yet to observe the end of this traversal.
                v_scanning := true;
                v_retry := v_now+interval '5 minutes';
            ELSE
                UPDATE payments.revenue_wallets SET history_checked_at=v_now WHERE id=p_wallet;
            END IF;
        END IF;
    END IF;
    failures := 0;
    IF failure IS NOT NULL THEN
        failures := least(30,s.failures+1);
        delay_seconds := CASE
            WHEN failure IN ('PROVIDER_SUBSCRIPTION','PROVIDER_UNSUPPORTED') THEN 86400
            WHEN failure IN ('PROVIDER_TRANSPORT','PROVIDER_TIMEOUT','PROVIDER_UNAVAILABLE','PROVIDER_RATE_LIMITED','BALANCE_INCOMPLETE')
                THEN least(3600,60*(1 << least(s.failures,6)))
            ELSE 21600 END;
        IF p_retry>0 THEN
            v_floor := v_now+make_interval(secs=>least(p_retry,4294967295));
        END IF;
        v_retry := greatest(v_floor,v_now+make_interval(secs=>delay_seconds+floor(random()*delay_seconds/5)));
    END IF;
    UPDATE payments.revenue_sync t SET lease=NULL,lease_until=NULL,
        resume_page=CASE WHEN v_scanning THEN v_page WHEN finish_revenue_sync.failure IS NULL THEN 2 ELSE s.resume_page END,
        partial_at=CASE WHEN finish_revenue_sync.failure='BALANCE_INCOMPLETE' THEN s.attempted_at
                        WHEN finish_revenue_sync.failure IS NOT NULL THEN s.partial_at END,
        succeeded_at=CASE WHEN NOT v_scanning AND finish_revenue_sync.failure IS NULL THEN v_now ELSE s.succeeded_at END,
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

-- The administrative owner may request a due read, never record a result.
CREATE FUNCTION withdrawals.request_revenue_read(p_wallet uuid,p_operation text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    UPDATE payments.revenue_sync s SET retry_at=clock_timestamp()
    FROM payments.revenue_wallets w
    WHERE w.id=p_wallet AND w.retired_at IS NULL AND w.environment=integrations.declared_environment()
      AND s.wallet_id=w.id AND s.operation=p_operation AND s.failure IS NOT NULL
      AND s.retry_at>now() AND s.lease IS NULL AND s.attempted_at<=now()-interval '5 minutes'
      AND (s.retry_floor IS NULL OR s.retry_floor<=now());
    RETURN FOUND;
END;
$$;

CREATE FUNCTION admin.recheck_revenue(p_provider text,p_operation text,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.sensitive_actor('PROVIDER_OPERATIONS_RECOVER');
    v_wallet uuid;
BEGIN
    PERFORM admin.actor('REVENUE_VIEW');
    PERFORM admin.require(admin.text_ok(p_reason,10,500),'AD422','provide a reason');
    SELECT w.id INTO v_wallet FROM payments.revenue_wallets w
    JOIN integrations.providers p ON p.id=w.provider_id
    JOIN integrations.provider_environment env ON env.environment=w.environment
    WHERE p.provider_code=p_provider AND w.retired_at IS NULL;
    PERFORM admin.require(withdrawals.request_revenue_read(v_wallet,p_operation),'AD409','recheck unavailable');
    PERFORM admin.audit(v_actor,'REVENUE_READ_REQUESTED','REVENUE_WALLET',v_wallet,btrim(p_reason),
        jsonb_build_object('operation',p_operation));
    RETURN jsonb_build_object('status','SCHEDULED');
END;
$$;
REVOKE ALL ON FUNCTION withdrawals.request_revenue_read(uuid,text),admin.recheck_revenue(text,text,text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION admin.revenue(p_from timestamptz, p_to timestamptz) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_actor uuid := admin.actor('REVENUE_VIEW');
BEGIN
    p_to := coalesce(p_to,now());
    p_from := coalesce(p_from,p_to-interval '30 days');
    PERFORM admin.require(p_from IS NOT NULL AND p_to > p_from AND p_to - p_from <= interval '366 days', 'AD422',
        'a period of at most one year is required');
    RETURN jsonb_build_object('from', p_from, 'to', p_to,
        'report', coalesce((SELECT jsonb_agg(to_jsonb(r)||jsonb_build_object('precision',a.accounting_precision))
            FROM operations.revenue_report(v_actor, p_from, p_to) r JOIN wallets.assets a ON a.symbol=r.asset),'[]'),
        'network_fees', coalesce((SELECT jsonb_agg(to_jsonb(t)) FROM (
            SELECT a.symbol AS asset,n.code AS network_code,sum(f.amount)::text AS earned_minor,
                coalesce(sum(f.amount) FILTER (WHERE f.collected),0)::text AS collected_minor
            FROM (
                SELECT d.asset_network_id,d.earned_minor AS amount,d.status='COLLECTED' AS collected
                FROM payments.developer_fees d JOIN payments.payment_orders o ON o.id=d.order_id
                WHERE d.status IN ('EARNED','COLLECTED') AND o.created_at>=p_from AND o.created_at<p_to
                UNION ALL
                SELECT x.asset_network_id,x.service_fee_minor,false FROM payments.withdrawals x
                WHERE x.payment_order_id IS NULL AND x.status='COMPLETED' AND x.created_at>=p_from AND x.created_at<p_to
            ) f JOIN wallets.asset_networks an ON an.id=f.asset_network_id
            JOIN wallets.assets a ON a.id=an.asset_id JOIN wallets.networks n ON n.id=an.network_id
            GROUP BY a.symbol,n.code
        ) t),'[]'),
        'wallet', coalesce((SELECT jsonb_agg(to_jsonb(r)||jsonb_build_object(
            'precision',a.accounting_precision,'freshness',CASE
                WHEN r.reported_at IS NULL THEN 'UNAVAILABLE'
                WHEN r.reported_at<now()-interval '10 minutes' OR EXISTS (
                    SELECT FROM payments.revenue_sync t JOIN payments.revenue_wallets w ON w.id=t.wallet_id
                    JOIN payments.revenue_recipients rr ON rr.revenue_wallet_id=w.id
                    JOIN wallets.asset_networks an ON an.id=rr.asset_network_id
                    JOIN wallets.networks n ON n.id=an.network_id
                    WHERE rr.retired_at IS NULL AND an.asset_id=a.id AND n.code=r.network_code
                      AND t.operation='BALANCE' AND w.retired_at IS NULL AND r.reported_at<t.partial_at
                ) THEN 'STALE'
                ELSE 'CURRENT' END) ORDER BY r.asset,r.network_code)
            FROM operations.revenue_wallet_position(v_actor) r JOIN wallets.assets a ON a.symbol=r.asset), '[]'),
        'sync', coalesce((SELECT jsonb_agg(jsonb_build_object(
            'provider',p.provider_code,'environment',w.environment,'operation',k.op,
            'configured',p.enabled,'verification',w.verification_status,'verified_at',w.verified_at,
            'verification_fresh',coalesce(w.verification_status='VERIFIED' AND w.verified_at>now()-interval '2 days',false),
            'resume_page',CASE WHEN k.op='HISTORY' THEN s.resume_page END,
            'availability',CASE
              WHEN s.failure='PROVIDER_SUBSCRIPTION' THEN 'SUBSCRIPTION_RESTRICTED'
              WHEN s.failure='PROVIDER_UNSUPPORTED' THEN 'UNSUPPORTED'
              WHEN s.failure IS NOT NULL THEN 'UNAVAILABLE'
              WHEN k.op='HISTORY' AND s.resume_page>2 THEN 'SCANNING'
              WHEN last_read.at IS NULL THEN 'UNVERIFIED'
              WHEN last_read.at<now()-k.cadence THEN 'STALE'
              ELSE 'OPERATIONAL' END,
            'attempted_at',s.attempted_at,'succeeded_at',last_read.at,'failure',s.failure,
            'http_status',s.http_status,'failures',s.failures,'retry_at',s.retry_at,
            'in_progress',coalesce(s.lease_until>now(),false),
            'recheck_allowed',coalesce(s.failure IS NOT NULL AND s.retry_at>now()
                AND s.attempted_at<=now()-interval '5 minutes' AND (s.retry_floor IS NULL OR s.retry_floor<=now())
                AND s.lease IS NULL AND admin.holds(v_actor,'PROVIDER_OPERATIONS_RECOVER'),false)
            ) ORDER BY k.op)
            FROM payments.revenue_wallets w JOIN integrations.providers p ON p.id=w.provider_id
            JOIN integrations.provider_environment env ON env.environment=w.environment
            CROSS JOIN (VALUES ('VERIFY',interval '12 hours'),('BALANCE',interval '10 minutes'),
                ('HISTORY',interval '5 minutes')) k(op,cadence)
            LEFT JOIN payments.revenue_sync s ON s.wallet_id=w.id AND s.operation=k.op
            -- Preserve verifiable observations across the upgrade. Legacy
            -- history_checked_at might only describe an intermediate page.
            CROSS JOIN LATERAL (SELECT coalesce(s.succeeded_at,CASE
                WHEN k.op='VERIFY' AND w.verification_status='VERIFIED' THEN w.verified_at
            END) AS at) last_read
            WHERE w.retired_at IS NULL),'[]'),
        'receipt_counts',(SELECT jsonb_build_object('matched',count(*) FILTER(WHERE match_status='MATCHED'),
            'unmatched',count(*) FILTER(WHERE match_status='UNMATCHED'),
            'ambiguous',count(*) FILTER(WHERE match_status='AMBIGUOUS')) FROM payments.revenue_receipts),
        'open_cases',CASE WHEN admin.holds(v_actor,'RECONCILIATION_OPERATE') OR admin.holds(v_actor,'LEDGER_VIEW')
            THEN (SELECT count(*) FROM operations.reconciliation_cases WHERE status<>'RESOLVED') END,
        'incidents',coalesce((SELECT jsonb_agg(to_jsonb(i)) FROM (
            SELECT e.created_at,e.action,e.reason,e.metadata->>'operation' AS operation
            FROM audit.audit_events e WHERE e.resource_type='REVENUE_WALLET'
              AND e.action IN ('REVENUE_SYNC_FAILED','REVENUE_SYNC_RECOVERED')
            ORDER BY e.created_at DESC LIMIT 10) i),'[]'),
        'fees_under_review', coalesce((SELECT jsonb_agg(jsonb_build_object('id', f.id, 'order_id', f.order_id,
            'operation_type', f.operation_type, 'asset', admin.asset_json(f.asset_id),
            'authorized_minor', admin.minor_text(f.authorized_minor), 'status_reason', f.status_reason,
            'created_at', f.created_at) ORDER BY f.created_at)
            FROM payments.developer_fees f WHERE f.status = 'UNDER_REVIEW'), '[]'),
        'unmatched_receipts', coalesce((SELECT jsonb_agg(jsonb_build_object('id', r.id, 'network', n.code,
            'tx_hash', r.tx_hash, 'amount_minor', admin.minor_text(r.amount_minor), 'match_status', r.match_status,
            'chain_status', r.chain_status, 'observed_at', r.observed_at) ORDER BY r.observed_at DESC)
            FROM (SELECT * FROM payments.revenue_receipts r WHERE r.match_status <> 'MATCHED'
                  ORDER BY r.observed_at DESC LIMIT 50) r JOIN wallets.networks n ON n.id = r.network_id), '[]'));
END;
$$;
