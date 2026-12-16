-- DEC-059 (capability reporting): what a customer may start now, per
-- stablecoin and product, from the same controls the initiation functions
-- enforce: an enabled, verified route; the product's own activation
-- (internal transfer, external withdrawal, payment); the provider's
-- verified catalogue; the customer's custodial wallet holding an address on
-- that network; and no active emergency suspension. Account and wallet
-- eligibility (KYC, restrictions, wallet status) is reported by
-- wallets.customer_wallets and combined by the API. Read-only: nothing here
-- activates, prices or limits anything, and every initiation still checks
-- all of it again.

-- The customer's capability reader needs to know whether a service is
-- suspended; admin.suspended is shared with the initiation trigger.
CREATE FUNCTION withdrawals.customer_capabilities(p_customer uuid)
RETURNS TABLE(asset text, internal_transfer boolean, external_withdrawal boolean, onramp boolean, offramp boolean,
    pay_anyone boolean, conversion boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    WITH wallet AS (
        SELECT pw.provider_id, pw.addresses FROM custody.provider_wallets pw
        WHERE p_customer IS NOT NULL AND pw.customer_id = p_customer
          AND pw.environment = integrations.declared_environment() AND pw.status = 'CREATED'
        ORDER BY pw.completed_at LIMIT 1),
    routes AS (
        SELECT a.symbol, an.id AS asset_network_id, n.id AS network_id, w.provider_id,
               n.withdrawals_enabled AND an.withdrawal_enabled AS spendable
        FROM wallet w
        JOIN integrations.provider_networks pn ON pn.provider_id = w.provider_id AND pn.retired_at IS NULL
        JOIN wallets.networks n ON n.id = pn.network_id
        JOIN wallets.asset_networks an ON an.network_id = n.id
        JOIN wallets.assets a ON a.id = an.asset_id
        JOIN integrations.provider_assets m ON m.provider_id = w.provider_id
            AND m.environment = integrations.declared_environment() AND m.asset_network_id = an.id
            AND m.status = 'CATALOG_VERIFIED'
        WHERE a.symbol IN ('USDC','USDT') AND a.asset_type = 'STABLECOIN' AND a.enabled AND a.suspended_at IS NULL
          AND n.enabled AND NOT n.memo_required AND an.status = 'ENABLED' AND an.verification_status = 'VERIFIED'
          AND w.addresses ? upper(pn.provider_network_code))
    SELECT a.symbol,
        EXISTS (SELECT 1 FROM routes r JOIN payments.internal_transfer_activations x
                    ON x.asset_network_id = r.asset_network_id AND x.deactivated_at IS NULL
                WHERE r.symbol = a.symbol AND r.spendable
                  AND NOT admin.suspended('INTERNAL_TRANSFER', r.network_id, r.provider_id)),
        EXISTS (SELECT 1 FROM routes r JOIN payments.withdrawal_activations x
                    ON x.asset_network_id = r.asset_network_id AND x.deactivated_at IS NULL
                WHERE r.symbol = a.symbol AND r.spendable
                  AND NOT admin.suspended('EXTERNAL_WITHDRAWAL', r.network_id, r.provider_id)),
        EXISTS (SELECT 1 FROM routes r JOIN payments.payment_activations x
                    ON x.asset_network_id = r.asset_network_id AND x.deactivated_at IS NULL
                       AND x.operation_type = 'ONRAMP'
                WHERE r.symbol = a.symbol AND NOT admin.suspended('ONRAMP', r.network_id, r.provider_id)),
        EXISTS (SELECT 1 FROM routes r JOIN payments.payment_activations x
                    ON x.asset_network_id = r.asset_network_id AND x.deactivated_at IS NULL
                       AND x.operation_type = 'OFFRAMP'
                WHERE r.symbol = a.symbol AND r.spendable
                  AND NOT admin.suspended('OFFRAMP', r.network_id, r.provider_id)),
        EXISTS (SELECT 1 FROM routes r JOIN payments.payment_activations x
                    ON x.asset_network_id = r.asset_network_id AND x.deactivated_at IS NULL
                       AND x.operation_type = 'PAY_ANYONE'
                WHERE r.symbol = a.symbol AND r.spendable
                  AND NOT admin.suspended('PAY_ANYONE', r.network_id, r.provider_id)),
        EXISTS (SELECT 1 FROM routes r JOIN payments.payment_activations x
                    ON x.asset_network_id = r.asset_network_id AND x.deactivated_at IS NULL
                       AND x.operation_type = 'CONVERSION'
                WHERE r.symbol = a.symbol AND r.spendable
                  AND NOT admin.suspended('CONVERSION', r.network_id, r.provider_id))
    FROM wallets.assets a
    WHERE p_customer IS NOT NULL AND a.symbol IN ('USDC','USDT') AND a.asset_type = 'STABLECOIN'
    ORDER BY a.symbol;
$$;
REVOKE ALL ON FUNCTION withdrawals.customer_capabilities(uuid) FROM PUBLIC;
