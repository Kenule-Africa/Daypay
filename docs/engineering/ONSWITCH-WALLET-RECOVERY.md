# OnSwitch wallet correction and production acceptance

IMP-P9-001 · 14 December 2026 · PR #49. This is an operator procedure. The production observations below came from the owner's read-only inventory and dedicated diagnostic wallet. No customer wallet was accessed by the implementer.

## Incident and custody evidence

Three CREATED provider wallets carry Polygon and Solana addresses. Six ACTIVE, COMPLETE asset profiles describe the customer accounts. Only four of twelve routes were provisioned. Two AES256GCM SECP256K1 records, both IMPORTED_ENCRYPTED, cover the four Polygon routes of customers 2 and 3. Customer 1 has no recorded key and one historical Solana mismatch. All six Solana routes and both of customer 1's Polygon routes were SUBMITTED. At inspection the oldest request was 91.9 minutes old. The counter of one measured the transition to SUBMITTED. Repeated export failures every six seconds never advanced it.

At the merged baseline the signer discarded the creation key on a verification read failure, or recorded the wallet and failed its first mismatched network before importing a key. A second network then depended on export. Production returned 200 for asset discovery, create, get and balance and 404 for export of a retrievable diagnostic wallet. The old hyphenated name also violated the observed naming rules. The source Compose configuration gave the API only internal networks. This establishes a deployment configuration defect independently of the successful VPS diagnostics.

OnSwitch confirmed through the owner that the creation private key is EVM, Solana addresses accept deposits and OnSwitch handles their onward movement. It also reports the export defect fixed. A controlled production export remains to be witnessed. [Creation contract](../providers/Switch-Docs/guides/create-wallet.md) and [provider API](../providers/Switch-Docs/openapi.json).

## Capture, verification and failure recovery

The automatic sweep uses one wallet per provider, environment and customer. The signer prepares a wrapped data key before dispatch, seals the original EVM credential immediately with AES-256-GCM bound to the wallet ID, external ID and address digest, and compares an authenticated wallet read against the captured identity. Each of the four routes requires a valid address and immutable provider mapping. A different address quarantines the wallet. OnSwitch executes authorized transfers. The signer never needs a Solana key.

A lost create response triggers exact-name reconciliation. Multiple matches need operator review. An absent listing cannot justify recreating a wallet. Failed attempts persist with 5, 10, 20 and 40 minute delays before exhaustion. A recovered identity with a missing credential can use the explicitly authorized export below. The dashboard remains accessible during preparation.

## Existing customers and safe diagnosis

Use the approved reporting login or the established production read-only session. The queries are suitable before and after the migration. They return aggregate counts and route status only. Preserve the original inventory privately to compare individual identifiers and addresses inside the operator boundary.

```sql
BEGIN TRANSACTION READ ONLY;
SET LOCAL statement_timeout = '10s';
SELECT environment, status, count(*) FROM custody.provider_wallets
GROUP BY environment, status ORDER BY 1,2;
SELECT algorithm, cipher, lifecycle, count(*) FROM custody.wallet_keys GROUP BY 1,2,3;
SELECT w.asset_symbol, n.code, r.status, r.last_error_code, count(*) AS requests,
       min(r.attempt_count) AS min_attempts, max(r.attempt_count) AS max_attempts,
       max(now()-r.created_at) AS oldest_age
FROM wallets.wallet_provisioning_requests r
JOIN wallets.wallet_profiles w ON w.id=r.wallet_profile_id
JOIN wallets.asset_networks an ON an.id=r.asset_network_id
JOIN wallets.networks n ON n.id=an.network_id
GROUP BY 1,2,3,4 ORDER BY 1,2,3,4;
SELECT n.code, a.verification_status, a.status, count(*)
FROM wallets.wallet_addresses a JOIN wallets.networks n ON n.id=a.network_id
GROUP BY 1,2,3 ORDER BY 1,2,3;
ROLLBACK;
```

After migration also run `BEGIN READ ONLY; SELECT credential_type, cipher, count(*) FROM custody.provider_credentials GROUP BY 1,2; ROLLBACK;`. Counts identify progress. In an authorized private session compare IDs, existing address bindings, original ciphertext fingerprints and audit history before and after; omit these values from tickets.

### Approved remediation after deployment

Use a protected operator session with a preconfigured PostgreSQL service pointing at the intended environment. Run the preceding inventory with the read-only login first. Use a migration administrator for these writes only after change approval. Reconcile every ID, route and key against the private inventory. Stop on any unexplained difference or quarantine.

```bash
psql -X -v ON_ERROR_STOP=1 service=deypay_approved_admin <<'SQL'
BEGIN;
SET LOCAL lock_timeout='5s';
SELECT custody.remediate_provider_bindings() AS newly_reassessed;
COMMIT;
BEGIN READ ONLY;
SELECT count(*) AS quarantines FROM custody.provider_binding_quarantines;
SELECT count(*) AS reassessed FROM wallets.provider_binding_reassessments;
SELECT count(*) AS open_routes FROM wallets.wallet_provisioning_requests
 WHERE status IN ('PENDING','SUBMITTED','UNKNOWN');
ROLLBACK;
SQL
```

The signer sweep resumes eligible routes when the existing provisioning gate is open. Preserve the historical failure. Expect three original CREATED IDs, six profiles, twelve current verified routes, the same four original Polygon bindings and the same two encrypted Polygon keys. Compare the historical cohort separately from new signups. Repeating remediation should add zero rows. Keep monitoring old addresses. Customers 2 and 3 need no export.

For Customer 1 first verify the unique missing-credential target privately against the approved inventory. Obtain explicit export approval. The command queues a single attempt for that existing internal wallet UUID. An authorized operator supplies the UUID at the private prompt. The database owns the identity and no key enters the console. Run once per approval with the signer online.

```bash
psql -X -v ON_ERROR_STOP=1 service=deypay_approved_admin
```

At the interactive psql prompt, enter each command and answer both prompts before continuing.

```sql
\prompt 'Approved internal wallet UUID: ' wallet
\prompt 'Approved recovery change reference: ' change
BEGIN;
INSERT INTO custody.provider_export_requests(approval_reference,provider_wallet_id)
SELECT :'change',w.id FROM custody.provider_wallets w
WHERE w.id=:'wallet'::uuid AND w.environment='production' AND w.status='CREATED'
 AND NOT EXISTS(SELECT FROM custody.provider_credentials c WHERE c.provider_wallet_id=w.id)
 AND NOT EXISTS(SELECT FROM custody.wallet_keys k WHERE k.customer_id=w.customer_id AND k.provider_id=w.provider_id)
 AND NOT EXISTS(SELECT FROM custody.provider_binding_quarantines q WHERE q.provider_wallet_id=w.id)
ON CONFLICT DO NOTHING;
COMMIT;
```

Expect one insert. After a signer poll, use the reporting session for the following query.

```sql
BEGIN READ ONLY;
SELECT r.attempted_at IS NOT NULL AS attempted,c.provider_wallet_id IS NOT NULL AS sealed,
       c.cipher,count(*) FROM custody.provider_export_requests r
LEFT JOIN custody.provider_credentials c ON c.provider_wallet_id=r.provider_wallet_id
GROUP BY 1,2,3;
ROLLBACK;
```

The signer rechecks the authenticated map and ID, verifies the exported key controls Polygon and seals it using the existing envelope. Success requires an attempted row, AES256GCM capture and the original wallet. An unclaimed request expires after 15 minutes. On a failed or interrupted attempt, inspect the sanitized signer outcome, capture inventory and audit before a fresh approval. Resolve an expired pending row under change control before requeueing. Never print HTTP bodies or reset CREATED to PENDING.

- **Replacement proposal for owner approval.** Require two authorized operators and an identified customer, wallet and environment. Stop new initiation and address publication for the affected wallet. Inventory every historical address and supported asset, including all chains, provider history with all pages, unified and breakdown balances, finalized chain balances and transfers, all liabilities and reservations, in-flight provider requests, webhooks, recovery hints, pending refunds and reconciliation exceptions. Repeat at independent checkpoints after documented provider indexing, chain finality and pending-payment windows. Unknown windows, nonzero funds, unresolved claims, unexplained shortages or missing evidence block replacement. Even a zero balance today cannot exclude a future deposit. Require owner, custody and Finance approval of a versioned successor mapping, customer communication, permanent attribution and monitoring of old addresses, and a funded late-deposit recovery plan. The current one-wallet uniqueness and immutable CREATED records deliberately prevent automatic replacement. A separately reviewed migration would be required. If old funds cannot be recovered or late deposits cannot be handled, do not replace.

## Financial impact and activation gates

DeyPay's ledger owns each customer's available and reserved liability per asset. Provider and chain observations are reconciliation evidence. A combined USDC/USDT total has no independent posting or spending authority. The transfer adapter sends wallet ID, asset code, recipient and amount, with a service credential. Onramp, offramp and swap initiation also omit customer private keys. Independent custody requirements enter through verified address provisioning, custody freezes, route eligibility and chain evidence. The executor does not sign a customer payload with the creation credential. Conversion and fiat products use withdrawals.payment_route, which requires an active customer address. Transfer and withdrawal source eligibility uses the provider wallet and holdings. An unverified private mapping alone cannot be used as evidence of independent custody, even when the API could execute a transfer. [Wallet model](../providers/Switch-Docs/wallet.md), [adapter](../../backend/crates/deypay-providers/src/onswitch/mod.rs), [payment adapter](../../backend/crates/deypay-providers/src/onswitch/payments.rs).

| Feature | Existing execution/accounting gate and required evidence |
|---|---|
| Solana and Polygon deposits | Verified customer/address mapping, token contract or mint, chain ID, final transfer identity, screening, approved receipt policy and ledger credit activation. Webhook/history replay must yield one credit. Both Solana assets are mandatory. |
| External stablecoin withdrawals | The source uses a CREATED provider wallet. The signed-in customer needs a quote and Auth proof, an idempotent reservation, route activation and sufficient balance. The executor rechecks restrictions, wallet availability, provider breakdown, custody freezes and open shortfalls. An independent source signing key is not an executor input. A confirmed destination does not establish what a unified wallet debited. Require correlated source, fee and final settlement. |
| Internal transfers | The sender needs a CREATED wallet, mapped source address and fresh provider holdings of the authorized asset. The recipient needs an active local address matching the provider map and must pass the receive gate. The sender reserves and settles a withdrawal. The recipient receives one separately verified deposit. Historical ledger-only transfers retain their original accounting. |
| Pay Anyone and bank withdrawal | Verified beneficiary and bank code, approved quote, confirmation and funding transfer. Cash Out also requires a self beneficiary. Match provider payout status independently of funding, fees and any refund. |
| Naira funding | Approved onramp quote, order and virtual payment instructions; verify actual NGN payment and stablecoin delivery to the correct wallet. Final credit belongs to the deposit pipeline. |
| USDC/USDT conversion | Distinct input and output assets, confirmed funding and screened output deposit. Match exact units and rounding per asset. The provider's aggregate balance does not prove a conversion. |
| Supported cross-chain destinations | Match the authorized output, recipient, amount, reference and final receipt. Count only catalog-verified same-asset inputs and fees for this wallet. Unexpected assets or multiple ambiguous legs require review. |
| Global payments | Transfers to supported blockchain destinations inherit the withdrawal gates. A separate international fiat/corridor product is listed under FRS Additional Expansion. No approved executable international fiat corridor was found. |
| Fees and revenue | Verify stablecoin network cost, quote maximum and actual debit. Verify developer fee, recipient, amount and actual corporate receipt. Separate earned (1180/4120/4130), collected (1150/1180), uncollected wallet fees and cost recovery. |
| Failures and refunds | Unknown submission stays held and reconciled. Release requires evidence that no movement occurred. Funded failures enter refund review; a returned deposit requires its own final, screened evidence and operator linkage. |
| History and receipts | Existing activity reads authoritative transaction states. A pending or failed receipt cannot evidence payment. Duplicate or late events must not generate another settlement. |
| AML and reconciliation | Retain screening, restriction, risk-review and finality gates. Didit identity approval alone does not screen an address. OnSwitch documents an AML lookup; this correction grants no new entitlement, screening integration or approval. Match journals, chain observations, provider breakdown and unified total at consistent cutoffs. Hold unresolved differences; avoid counting the same balance or an in-flight item twice. |

The controlling code includes `withdrawals.begin_submission`, `withdrawals.evaluate_custody_position`, `withdrawals.record_provider_balances`, `operations.reconcile_customer_custody`, `operations.reconcile_payment_orders` and `operations.reconcile_revenue`. Later migrations replace earlier function bodies. See [wallet operations](../../backend/migrations/202612090001_provider_backed_wallet_operations.sql), [payments and revenue](../../backend/migrations/202612090002_payments_and_conversion.sql), [ledger specification](../05-LEDGER-ACCOUNTING.md) and [security sections 16-18](../06-SECURITY-COMPLIANCE.md).

The provider’s [balance](../providers/Switch-Docs/api-reference/wallet/get-balance.md), [fee](../providers/Switch-Docs/api-reference/wallet/estimate-fee.md) and [transfer](../providers/Switch-Docs/api-reference/wallet/transfer-funds.md) contracts require no source-network selection. The network on the request is the output. A confirmed transfer can have distinct same-token input codes whose exact amounts sum to the authorized principal. Missing, duplicate or conflicting inputs, wrong outputs and ambiguous fees require review. Backing accounts 1100 or 1110 can fund one settlement across OnSwitch routes. The provider-managed wallet contributes once per token to reconciliation, including earned but uncollected fees in 1170. No network rebalancing journal is needed.

The dashboard values total holdings including reserved amounts. Wallet availability excludes reservations. GET /rates with direction OFFRAMP supplies the indicative NGN rate. Refresh is every five minutes and estimates become unavailable after ten minutes. Obtain a separate executable quote for each order.

## Manual verification and deposit policy

Install no production settings until Compliance and Legal sign the versioned policy and retention schedule. Didit has a separate activation and stays off. The proposed category is the encrypted manual identity submission, including its two photographs. Generate an independent X25519 key on a protected operator system. Use restricted files and a private, encrypted working directory outside Git. This example writes the key material directly to files.

```bash
umask 077
openssl genpkey -algorithm X25519 -out review.pem
openssl pkey -in review.pem -pubout -outform DER | tail -c 32 | xxd -p -c 32 > review-public.hex
openssl pkey -in review.pem -outform DER | tail -c 32 | xxd -p -c 32 > review-secret.hex
```

Install the private hex value as KYC_EVIDENCE_KEYS through the protected supervisor runtime file. Retain prior versions comma-separated for reads. Restart through the normal deployment and repeat keys-backup. Only admin receives the mode-0400 file. Validate opening a synthetic submission in an isolated environment first. Keep historical policy rows and key versions until every applicable hold and backup lifetime ends. Use the signed public key and references for this separate authorized intake step.

```sql
\set ON_ERROR_STOP on
\prompt 'Public X25519 hex: ' public_key
\prompt 'Retention schedule reference: ' schedule
\prompt 'Compliance approval: ' compliance
\prompt 'Legal approval: ' legal
\prompt 'Single reviewer approval reference (blank for dual control): ' ordinary
BEGIN;
UPDATE compliance.manual_kyc_policies SET enabled=false WHERE enabled;
INSERT INTO compliance.manual_kyc_policies(enabled,document_types,review_checks,minimum_age,retention_years,
    schedule_reference,compliance_approval,legal_approval,public_key,single_reviewer_approval)
VALUES(true,ARRAY['NATIONAL_ID_CARD','VERIFIABLE_NIN_SLIP','INTERNATIONAL_PASSPORT','DRIVERS_LICENCE','VERIFIABLE_PERMANENT_VOTERS_CARD'],
 ARRAY['DOCUMENT_AUTHENTICITY','VALIDITY','NAME_MATCH','MINIMUM_AGE','RECENT_SELFIE','FACE_MATCH','READABILITY',
 'DUPLICATE_IDENTITY_CLEAR','AML_CLEAR','SANCTIONS_CLEAR'],18,5,:'schedule',:'compliance',:'legal',decode(:'public_key','hex'),NULLIF(btrim(:'ordinary'),''));
COMMIT;
```

The values above are proposed only. Substitute the approved document list, checks, minimum age and retention schedule before intake. Supply the ordinary review reference only for an approved single-reviewer policy. A disabled or unapproved version retains two reviewers. Revocation always needs two. The age check uses the configured cutoff. Each reviewer independently verifies the underlying evidence, including authoritative duplicate and screening checks, before recording an attestation. Reject unverifiable documents. Use the admin case history for corrections and second-person confirmation. For a legal hold, an authorized DBA sets compliance.kyc_cases.legal_hold=true for the identified case under an audited change. Only after disposal approval, run SELECT compliance.dispose_manual_kyc(100,:'disposal_approval') as the records administrator with the approved reference. This clears expired evidence after relationship closure and skips holds. Apply the approved schedule to backups and restored copies. Suspend new intake with UPDATE compliance.manual_kyc_policies SET enabled=false WHERE enabled.

Pre-KYC receipt needs its own approved per-deposit ceiling for each route. Run separately per authorized asset-network UUID. The limit is in accounting minor units. Existing screening, network and ledger activations still apply.

```sql
\prompt 'Asset-network UUID: ' route
\prompt 'Ceiling in minor units: ' ceiling
\prompt 'Approved limit reference: ' approval
INSERT INTO wallets.deposit_first_limits(asset_network_id,max_deposit_minor,approval_reference,enabled)
VALUES(:'route'::uuid,:'ceiling'::numeric,:'approval',true);
```

Disable this exception with UPDATE wallets.deposit_first_limits SET enabled=false WHERE approval_reference=:'approval'. Reassess held deposits through the existing reviewed deposit workflow. No limit or policy is seeded by migrations.

## Controlled activation commands

After deployment, in the approved reporting session, require nine successful migrations and four distinct active verified routes for every original customer in scope. Inspect the counts against the original cohort using the private wallet UUID prompt once per wallet.

```sql
\set ON_ERROR_STOP on
\prompt 'Original internal wallet UUID: ' wallet
BEGIN READ ONLY;
SELECT version,success FROM _sqlx_migrations WHERE version BETWEEN 202612140001 AND 202612140009 ORDER BY version;
SELECT w.asset_symbol,n.code,count(*) AS bindings
FROM custody.provider_wallets pw JOIN wallets.wallet_profiles w ON w.user_id=pw.customer_id
JOIN wallets.wallet_addresses a ON a.wallet_profile_id=w.id AND a.provider_id=pw.provider_id
JOIN wallets.networks n ON n.id=a.network_id
JOIN integrations.provider_networks pn ON pn.provider_id=pw.provider_id AND pn.network_id=n.id AND pn.retired_at IS NULL
WHERE pw.id=:'wallet'::uuid AND pw.status='CREATED' AND pw.environment='production'
 AND a.status='ACTIVE' AND a.verification_status='VERIFIED'
 AND a.address=pw.addresses->>upper(pn.provider_network_code)
GROUP BY 1,2 ORDER BY 1,2;
SELECT a.symbol,n.code,an.id AS route,an.status,an.verification_status,an.deposit_enabled,an.withdrawal_enabled
FROM wallets.asset_networks an JOIN wallets.assets a ON a.id=an.asset_id JOIN wallets.networks n ON n.id=an.network_id
WHERE a.symbol IN ('USDC','USDT') AND n.code IN ('solana','polygon');
ROLLBACK;
```

Use the approved restored-stack configuration for the deployed lanes, provider service credential, callback, protected custody key, RPCs, catalog, screening, fees, limits and open ledger accounts. Confirm the first two rows of the acceptance matrix under the appropriate approvals before widening access. Restrict ingress to test accounts and drain unrelated queued work before enabling shared workers. The host commands below assume the corresponding lanes and private database logins have been installed. Apply only the approved stage, then run up and health after each stage.

```bash
cd /opt/deypay/app
export DEYPAY_DOCKER_CONFIG=/var/lib/deypay/production
# Wallet preparation and any separately approved recovery
bash scripts/production.sh set-env CUSTODY_CUSTODY_PROVISIONING_ENABLED=true
bash scripts/production.sh up
bash scripts/production.sh health
# After deposit and chain observation approval
bash scripts/production.sh set-env CHAIN_CHAIN_OBSERVER_ENABLED=true DEPOSITS_DEPOSIT_CREDITING_ENABLED=true
bash scripts/production.sh up
bash scripts/production.sh health
# Only after outbound execution and reconciliation approval
bash scripts/production.sh set-env WITHDRAWALS_WITHDRAWAL_EXECUTION_ENABLED=true ADMIN_ADMIN_RECONCILIATION_ENABLED=true
bash scripts/production.sh up
bash scripts/production.sh health
```

Use a distinct, previously unused approval reference for each acceptance window. In the DBA session set the target UUID from the verified route inventory, product and approved ceiling. Execute one approved gate per invocation. CUSTOMER_CREDIT and CUSTOMER_RESERVATION apply asset-wide. For on-chain withdrawals use WITHDRAWAL, for DeyPay recipients INTERNAL_TRANSFER, and for each approved payment route use ONRAMP, OFFRAMP, PAY_ANYONE or CONVERSION. Never replace an active approval to resolve a conflict. Confirm the affected row count is one.

```sql
\set ON_ERROR_STOP on
\prompt 'Approved change reference: ' change
\prompt 'Approved route UUID: ' route
\prompt 'Approved gate: ' gate
\prompt 'Approved integer ceiling in minor units: ' ceiling
BEGIN;
SELECT asset_id FROM wallets.asset_networks
 WHERE id=:'route'::uuid AND status='ENABLED' AND verification_status='VERIFIED' \gset
INSERT INTO ledger.capability_activations(capability,asset_id,approval_reference,max_operation_minor)
 SELECT :'gate',:'asset_id'::uuid,:'change',:'ceiling'::numeric
 WHERE :'gate' IN ('CUSTOMER_CREDIT','CUSTOMER_RESERVATION');
INSERT INTO payments.withdrawal_activations(asset_network_id,approval_reference,max_operation_minor)
 SELECT :'route'::uuid,:'change',:'ceiling'::numeric WHERE :'gate'='WITHDRAWAL';
INSERT INTO payments.internal_transfer_activations(asset_network_id,approval_reference,max_operation_minor)
 SELECT :'route'::uuid,:'change',:'ceiling'::numeric WHERE :'gate'='INTERNAL_TRANSFER';
INSERT INTO payments.payment_activations(operation_type,asset_network_id,approval_reference,max_operation_minor)
 SELECT :'gate',:'route'::uuid,:'change',:'ceiling'::numeric
 WHERE :'gate' IN ('ONRAMP','OFFRAMP','PAY_ANYONE','CONVERSION');
COMMIT;
```

After the window close new initiation, retain observation of in-flight items and deactivate only this change's approved rows. Restore the prior lane flags once settlement and monitoring are accounted for.

```sql
\prompt 'Acceptance reference to close: ' change
BEGIN;
UPDATE payments.payment_activations SET deactivated_at=now() WHERE approval_reference=:'change' AND deactivated_at IS NULL;
UPDATE payments.internal_transfer_activations SET deactivated_at=now(),deactivated_by=session_user,deactivation_reason='End of acceptance'
 WHERE approval_reference=:'change' AND deactivated_at IS NULL;
UPDATE payments.withdrawal_activations SET deactivated_at=now(),deactivated_by=session_user,deactivation_reason='End of acceptance'
 WHERE approval_reference=:'change' AND deactivated_at IS NULL;
UPDATE ledger.capability_activations SET deactivated_at=now(),deactivated_by=session_user,deactivation_reason='End of acceptance'
 WHERE approval_reference=:'change' AND deactivated_at IS NULL;
UPDATE wallets.deposit_first_limits SET enabled=false WHERE approval_reference=:'change';
COMMIT;
```

## First controlled NGN on-ramp

1. After the [deployment and health checks](../deployment/HARMONWEB-PRODUCTION.md#wallet-correction-rollout), complete the authorized recovery above. Verify email on a dedicated new account. Open /app during preparation. Require one CREATED wallet, four verified route bindings, one sealed EVM credential and no export for that account. Verify spending denial before KYC. Use a KYC-approved, unrestricted customer for Add Money because the existing quote path checks payment eligibility. Keep normal pre-KYC receipt subject to deposit limits.
2. Verify the protected service configuration on the provider, webhook, custody and withdrawal lanes against production. Confirm the signer callback and provider registration point to the public HTTPS host at /api/v1/webhooks/onswitch. Check the raw-body signature at ingress through the existing webhook listener. A legitimate delivery must be accepted once. Use provider redelivery for replay and authenticated status lookup for delayed notifications. Never paste the service key or signed payload into a shell.
3. Require a verified asset mapping, active address, enabled deposit network, approved screening, finality, open ledger accounts and fresh corporate recipient verification. If V1 pricing and the existing corporate wallet are approved but missing, start this private DBA session from the checked-out release directory. Skip any unapproved network prompt entirely so its variable stays unset. The script installs 50 bps for on-ramp, off-ramp and Pay Anyone, zero conversion service fee and the approved V1 funding ceiling. Review the whole script before applying. It does not enable products.

```bash
cd /opt/deypay/app
psql -X -v ON_ERROR_STOP=1 service=deypay_approved_admin
```

```sql
\prompt 'Approved V1 configuration reference: ' approval_reference
\prompt 'Corporate provider wallet ID: ' revenue_wallet_id
\prompt 'Corporate Polygon recipient: ' revenue_polygon_address
\prompt 'Corporate Solana recipient: ' revenue_solana_address
\i infrastructure/postgres/payments-v1-configuration.psql
```

4. Under the restricted acceptance window, start the approved chain, deposit and withdrawal lanes above. The payment executor shares the withdrawal worker. Drain unrelated work first. Use the gate SQL above for CUSTOMER_CREDIT on the asset and ONRAMP on the selected route only. Preserve other gates. Verify the requested route returns one eligible corporate recipient after the executor checks it. For DEC-030 the existing corporate wallet and four recipients are registered. Skip registration. After approved deployment of 202612150001, allow the enabled executor to recheck MISMATCH automatically and poll again for balances. Run the query for each USDC and USDT route on Polygon and Solana. Require one match per route, the existing wallet ID and fresh balance observations. If verification fails, investigate the registration, mapping and evidence without overriding status or rewriting addresses. Verification alone does not prove fee collection.

```sql
\prompt 'Approved route UUID: ' route
BEGIN READ ONLY;
SELECT count(*) AS verified_recipients
FROM payments.revenue_wallets w JOIN payments.revenue_recipients r ON r.revenue_wallet_id=w.id
JOIN wallets.asset_networks a ON a.id=r.asset_network_id
JOIN wallets.networks chain ON chain.id=a.network_id
JOIN integrations.provider_networks n ON n.provider_id=w.provider_id AND n.network_id=a.network_id
WHERE w.environment='production' AND w.retired_at IS NULL AND r.retired_at IS NULL AND n.retired_at IS NULL
 AND r.asset_network_id=:'route'::uuid AND w.verification_status='VERIFIED'
 AND w.verified_at>now()-interval '2 days' AND wallets.canonical_address(chain.chain_family,w.reported_addresses->>upper(n.provider_network_code))=r.address;
ROLLBACK;
```

5. Record starting balances and UTC time. At /app/add-money select the approved stablecoin and route. Enter the smallest approved eligible NGN amount. Compare the returned quote, rate, expiry, fees and net delivery before confirming once. Pay only against current AWAITING_PAYMENT instructions, exactly once, for the exact NGN amount using the authorized bank account. Never pay expired instructions or initiate a second order to resolve uncertainty. Inspect the same order in /app/activity. Keep SETTLING pending until the screened, final delivery credits once.

```sql
\prompt 'Internal order UUID: ' order_id
BEGIN READ ONLY;
SELECT o.status,o.provider_status,o.instructions_expire_at,o.delivered_amount_minor,
       d.amount_minor AS credited_minor,d.credit_journal_id IS NOT NULL AS posted,
       o.reservation_id IS NULL AS no_spending_reservation,
       (SELECT sum(CASE WHEN direction='DEBIT' THEN amount_minor ELSE -amount_minor END)
        FROM ledger.entries WHERE journal_id=d.credit_journal_id) AS journal_difference
FROM payments.payment_orders o LEFT JOIN payments.deposits d ON d.id=o.settlement_deposit_id AND d.user_id=o.user_id
WHERE o.id=:'order_id'::uuid AND o.operation_type='ONRAMP' AND o.environment='production';
ROLLBACK;
```

6. Require one COMPLETED order, matching net credit, zero journal difference, no spending reservation, one receipt and the expected balance increase. Compare the corporate fee receipt separately. Repeat the query after redelivery and polling. Unpaid expiry and confirmed unpaid failure must leave balances unchanged. A late receipt, funded failure or uncertain result requires review. Stop further funding, reconcile as below and close only the window’s gates. Repeat separately for each approved route.

## Controlled production acceptance

Use two dedicated authorized customer accounts plus approved treasury, bank and external-wallet recipients. Record the change reference, per-case maximum value, assets, networks, owners, observation window and stop authority before any funding. Security, Finance and the owner must approve each applicable gate. Use routine product entry points and idempotency keys. For each monetary case retain the quote, reserved and available balances, provider references, chain finality, fee units, journal IDs, and final receipt in the restricted acceptance record. Stop on an unexplained difference, missing authority or ambiguous provider response.

Verify A’s email and visit /app before approval. Use /app/wallets to obtain each approved deposit address. Verify displayed ledger balances and /app/activity after each case. Confirm pre-KYC send, withdrawal, conversion and payout fail before any reservation. Submit /app/verification, request corrections, resubmit and verify an incomplete checklist cannot approve. On an authorized single-reviewer version confirm that one stepped-up reviewer can complete an ordinary decision. Under dual control verify self-confirmation fails and a second authorized reviewer must agree. Confirm notification, access and preserved balance. After monetary cases revoke with two reviewers and verify spending closes again. Test suspension through the existing customer restrictions screen. Use the existing [activation procedures](WALLET-OPERATIONS.md) for the separately authorized amounts. Run in a restricted acceptance window because activations apply beyond the test accounts.

| Case | Acceptance evidence |
|---|---|
| 1. Registration and restart | Email verification starts profiles and routes. Exactly one provider identity and credential, no normal export, no addresses visible prematurely. Re-enter the account while work continues. |
| 2. Solana USDC | Confirm the authenticated wallet binding. Fund the approved mint, verify final signature and transfer index, one screened credit and correct resulting balance. |
| 3. Solana USDT | Repeat with the USDT mint and separate journal; verify no USDC credit. |
| 4. Polygon deposits | Repeat separately for each configured USDC/USDT token contract, finalized block and log index. |
| 5. Internal transfer | A to B, confirmation and one reservation. Replay original idempotency key. Reconcile one sender settlement, fees and one recipient deposit. |
| 6. External withdrawal | Approved external address, quoted ceiling, actual debit and final recipient receipt; same transaction on status lookup and history. |
| 7. NGN funding | Match actual bank payment and stablecoin delivery. Keep finalizing until the deposit is credited. |
| 8. Pay Anyone | Verified third-party beneficiary, confirmed funding, NGN delivery and fee evidence. |
| 9. Bank withdrawal | Verified self beneficiary, bank payment reference and precisely one completed payout. |
| 10. Conversion | Execute each direction under its own approval. Compare both assets, final output deposit and zero conversion service fee. |
| 11. Cross-chain | Fund one authorized source only; send to a different approved chain. Prove actual source token/chain and debit, destination token and receipt, stablecoin fee, backing and ledger deltas. Hold any unexplained customer transaction for reconciliation. |
| 12. Revenue | Reconcile each charged fee to earned entries and a separately confirmed corporate receipt. Investigate residual receivables. |
| 13. Failed transactions and refunds | Use only a provider-approved controlled failure scenario. Verify pre-funding failure, uncertain submission and funded refund independently. Preserve the reservation or review until authoritative resolution; no duplicate debit or credit. |
| 14. Reconciliation | At a common cutoff compare provider total and breakdown, finalized balances, journals, reservations, pending items, fees and refund cases. Repeat after webhook redelivery/status polling. All unexplained differences must be zero per asset and environment. |

Use /app/deposits, /app/payments/send, /app/withdraw, /app/add-money, /app/pay-anyone, /app/cash-out and /app/convert with the two approved accounts. At /admin/reconciliation request LEDGER, SETTLEMENT and CUSTODY independently with the same UTC start and end. Record the resulting run IDs. Verify each through the reporting login, including the two ledger runs.

```sql
\prompt 'Reconciliation run UUID: ' run
BEGIN READ ONLY;
SELECT r.reconciliation_type,r.status,count(i.id) FILTER(WHERE i.match_status<>'MATCHED') AS discrepancies
FROM operations.reconciliation_runs r LEFT JOIN operations.reconciliation_items i ON i.reconciliation_run_id=r.id
WHERE r.id=:'run'::uuid GROUP BY r.id;
SELECT count(*) AS unresolved_shortfalls FROM payments.custody_shortfalls WHERE resolved_at IS NULL;
ROLLBACK;
```

Require COMPLETED and zero discrepancies and compare the actual provider receipts and wallet balances to the journals. Service credentials alone cannot demonstrate independent recovery. The EVM export check covers only the returned Polygon address. Exit remains dependent on provider access and an approved funds recovery plan.

Production deployment commands and schema safeguards are in the [hosting runbook](../deployment/HARMONWEB-PRODUCTION.md#wallet-correction-rollout). Deployment acceptance and financial acceptance require separate sign-off.
