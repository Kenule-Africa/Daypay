-- Display only. Never used to price, authorize or settle an order.
CREATE TABLE integrations.wallet_display_rates (
    environment text PRIMARY KEY,
    rate numeric NOT NULL CHECK(rate > 0 AND rate < 1e30 AND scale(rate)<=30),
    observed_at timestamptz NOT NULL
);
CREATE FUNCTION integrations.record_wallet_rate(text) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    INSERT INTO integrations.wallet_display_rates VALUES(integrations.declared_environment(),$1::numeric,clock_timestamp())
    ON CONFLICT(environment) DO UPDATE SET rate=excluded.rate, observed_at=excluded.observed_at;
$$;
CREATE FUNCTION wallets.ngn_display_rate() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT rate::text FROM integrations.wallet_display_rates JOIN integrations.provider_environment USING(environment)
    WHERE observed_at BETWEEN statement_timestamp()-interval '10 minutes' AND statement_timestamp();
$$;
REVOKE ALL ON FUNCTION integrations.record_wallet_rate(text),wallets.ngn_display_rate() FROM PUBLIC;
