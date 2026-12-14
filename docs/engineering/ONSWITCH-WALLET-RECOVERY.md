# OnSwitch wallet correction and production acceptance

IMP-P9-001 · 13 December 2026 · PR #48. This is an operator procedure. The production observations below came from the owner's read-only inventory and dedicated diagnostic wallet. No customer wallet was accessed by the implementer.

## Incident and custody evidence

Three CREATED provider wallets carry Polygon and Solana addresses. Six ACTIVE, COMPLETE asset profiles describe the customer accounts. Only four of twelve routes were provisioned. Two AES256GCM SECP256K1 records, both IMPORTED_ENCRYPTED, cover the four Polygon routes of customers 2 and 3. Customer 1 has no recorded key and one historical Solana mismatch. All six Solana routes and both of customer 1's Polygon routes were SUBMITTED. At inspection the oldest request was 91.9 minutes old. The counter of one measured the transition to SUBMITTED. Repeated export failures every six seconds never advanced it.

At the merged baseline the signer discarded the creation key on a verification read failure, or recorded the wallet and failed its first mismatched network before importing a key. A second network then depended on export. Production returned 200 for asset discovery, create, get and balance and 404 for export of a retrievable diagnostic wallet. The old hyphenated name also violated the observed naming rules. The source Compose configuration gave the API only internal networks. This establishes a deployment configuration defect independently of the successful VPS diagnostics.

The vendored guide documents a one-time creation credential, network addresses and optional export. The guide example has a different key length from the production observation. The OpenAPI example with a 32-byte hex credential also fails a direct Ed25519 public-key comparison using Node's OpenSSL-backed crypto. The owner's independent OpenSSL test on a dedicated production wallet found the same mismatch. The sample alone cannot establish provider behaviour. RFC 8032 test vectors verify the signer's conventional Ed25519 derivation. A Solana address can be a keypair address or a program-derived address. Neither a particular derivation path, a program, an associated token account nor an authority relationship is established for this provider. No derivation search is appropriate. [Creation guide](../providers/Switch-Docs/guides/create-wallet.md), [OpenAPI](../providers/Switch-Docs/openapi.json), [RFC 8032 section 7.1](https://www.rfc-editor.org/rfc/rfc8032#section-7.1), [Solana account structure](https://solana.com/docs/core/accounts/account-structure).

## Capture, verification and failure recovery

The signup sweep creates one durable wallet identity per provider, environment and customer. New references use Dp plus 32 hexadecimal digits. A usable wrapping key is checked before dispatch. The signer commits the exact printable credential, external ID and address-map digest in a private envelope before the second provider read. A fresh DEK and nonce seal each credential. The authenticated context binds the internal wallet, external ID and address digest. The internal wallet fixes the customer, environment and provider. Credential DEKs participate in approved root rewraps and prevent premature root retirement.

The signer compares the creation map with an independent authenticated wallet read. It reuses that read within the batch. Each network requires its own address proof. A verified chain key is imported through the existing vault transaction. A credential capture grants zero signing, deposit or spending permissions. A mismatch records INDEPENDENT_CONTROL_UNVERIFIED, leaves the provider address in the private mapping and lets other routes complete. Verified routes remain subject to KYC, restrictions, deposit activation and credit controls.

A crash after provider acceptance and before database commit can still lose the only creation credential. On restart a committed capture supplies the external ID. Without one, a known ID takes precedence over an exact, paginated name match. Multiple matches require an audited custody-operator decision. No matches after an uncertain creation continue to lookup or review, even after five minutes. A matched ID awaiting export stays in custody review on a definitive recovery refusal. A first control mismatch keeps the committed credential private until a sibling route verifies. Only successful attachment publishes a newly created mapping to the financial workers. A missing list entry cannot prove that a wallet was never created. A definitive refusal or a connection failure before sending is handled separately. Definitive export unavailability is remembered for the entire wallet. A usable existing same-network key bypasses export. The automatic route scheduler records failed attempts with sanitized codes. Transient failures wait 5, 10, 20 and 40 minutes before the fifth and final attempt. Permanent refusals and independent-control mismatches go to attention. A customer's overview remains accessible throughout.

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

- **Customers 2 and 3.** Preserve the two Polygon keys and four verified addresses. A restarted signer reuses the established keys when it needs to attach another route for that same network. Use the existing dual-approved VERIFY_RECOVERY job if independent recovery needs attestation. Each customer's original provider wallet remains the target for Solana. Successful Polygon recovery or possession of the original opaque credential confers no Solana authority.
- **Customer 1.** Resolve by the existing CREATED wallet ID. The signer can retain a successful optional export and verify each address. A definitive 404/405/410 records RECOVERY_UNAVAILABLE and stops further exports for the wallet. Preserve all four routes and monitor historical addresses. No usable credential for this customer was identified in the supplied inventory.
- **After provider remediation.** First demonstrate recovery on a dedicated diagnostic wallet. Preserve the failed requests. An approved, audited recovery change is needed to reopen terminal routes and clear a definitive wallet-level recovery refusal. Never reset CREATED to PENDING. A provider receipt, control of the service token, or a wallet API transfer establishes no independent key recovery.
- **Replacement proposal for owner approval.** Require two authorized operators and an identified customer, wallet and environment. Stop new initiation and address publication for the affected wallet. Inventory every historical address and supported asset, including all chains, provider history with all pages, unified and breakdown balances, finalized chain balances and transfers, all liabilities and reservations, in-flight provider requests, webhooks, recovery hints, pending refunds and reconciliation exceptions. Repeat at independent checkpoints after documented provider indexing, chain finality and pending-payment windows. Unknown windows, nonzero funds, unresolved claims, unexplained shortages or missing evidence block replacement. Even a zero balance today cannot exclude a future deposit. Require owner, custody and Finance approval of a versioned successor mapping, customer communication, permanent attribution and monitoring of old addresses, and a funded late-deposit recovery plan. The current one-wallet uniqueness and immutable CREATED records deliberately prevent automatic replacement. A separately reviewed migration would be required. If old funds cannot be recovered or late deposits cannot be handled, do not replace.

## Financial impact and activation gates

DeyPay's ledger owns each customer's available and reserved liability per asset. Provider and chain observations are reconciliation evidence. A combined USDC/USDT total has no independent posting or spending authority. The transfer adapter sends wallet ID, asset code, recipient and amount, with a service credential. Onramp, offramp and swap initiation also omit customer private keys. Independent custody requirements enter through verified address provisioning, custody freezes, route eligibility and chain evidence. The executor does not sign a customer payload with the creation credential. Conversion and fiat products use withdrawals.payment_route, which requires an active customer address. Transfer and withdrawal source eligibility uses the provider wallet and holdings. An unverified private mapping alone cannot be used as evidence of independent custody, even when the API could execute a transfer. [Wallet model](../providers/Switch-Docs/wallet.md), [adapter](../../backend/crates/deypay-providers/src/onswitch/mod.rs), [payment adapter](../../backend/crates/deypay-providers/src/onswitch/payments.rs).

| Feature | Existing execution/accounting gate and required evidence |
|---|---|
| Solana and Polygon deposits | Verified customer/address mapping, token contract or mint, chain ID, final transfer identity, screening, KYC and ledger credit activation. Webhook/history replay must yield one credit. Both Solana assets remain mandatory and blocked on control. |
| External stablecoin withdrawals | The source uses a CREATED provider wallet. The signed-in customer needs a quote and Auth proof, an idempotent reservation, route activation and sufficient balance. The executor rechecks restrictions, wallet availability, provider breakdown, custody freezes and open shortfalls. An independent source signing key is not an executor input. A confirmed destination does not establish what a unified wallet debited. Require correlated source, fee and final settlement. |
| Internal transfers | The sender needs a CREATED wallet, mapped source address and fresh on-chain holdings on the selected route. The recipient needs an active local address matching the provider map and must pass the receive gate. The sender reserves and settles a withdrawal. The recipient receives one separately verified deposit. Historical ledger-only transfers retain their original accounting. |
| Pay Anyone and bank withdrawal | Verified beneficiary and bank code, approved quote, confirmation and funding transfer. Cash Out also requires a self beneficiary. Match provider payout status independently of funding, fees and any refund. |
| Naira funding | Approved onramp quote, order and virtual payment instructions; verify actual NGN payment and stablecoin delivery to the correct wallet. Final credit belongs to the deposit pipeline. |
| USDC/USDT conversion | Distinct input and output assets, confirmed funding and screened output deposit. Match exact units and rounding per asset. The provider's aggregate balance does not prove a conversion. |
| Supported cross-chain destinations | The asset field identifies the requested route. The API contract does not bind the actual debit network and token to the destination. DeyPay measures per-route holdings, verifies the expected on-chain movement and compares customer-wide liabilities per asset. Pooled liquidity, a provider sweep, an alternate sender or cross-asset funding can fail parity or misattribute backing. Hold until source debit, destination credit and fees are correlated with deterministic, replayable evidence. |
| Global payments | Transfers to supported blockchain destinations inherit the withdrawal gates. A separate international fiat/corridor product is listed under FRS Additional Expansion. No approved executable international fiat corridor was found. |
| Fees and revenue | Verify stablecoin network cost, quote maximum and actual debit. Verify developer fee, recipient, amount and actual corporate receipt. Separate earned (1180/4120/4130), collected (1150/1180), uncollected wallet fees and cost recovery. |
| Failures and refunds | Unknown submission stays held and reconciled. Release requires evidence that no movement occurred. Funded failures enter refund review; a returned deposit requires its own final, screened evidence and operator linkage. |
| History and receipts | Existing activity reads authoritative transaction states. A pending or failed receipt cannot evidence payment. Duplicate or late events must not generate another settlement. |
| AML and reconciliation | Retain screening, restriction, risk-review and finality gates. Didit identity approval alone does not screen an address. OnSwitch documents an AML lookup; this correction grants no new entitlement, screening integration or approval. Match journals, chain observations, provider breakdown and unified total at consistent cutoffs. Hold unresolved differences; avoid counting the same balance or an in-flight item twice. |

The controlling code includes `withdrawals.begin_submission`, `withdrawals.evaluate_custody_position`, `withdrawals.record_provider_balances`, `operations.reconcile_customer_custody`, `operations.reconcile_payment_orders` and `operations.reconcile_revenue`. Later migrations replace earlier function bodies. See [wallet operations](../../backend/migrations/202612090001_provider_backed_wallet_operations.sql), [payments and revenue](../../backend/migrations/202612090002_payments_and_conversion.sql), [ledger specification](../05-LEDGER-ACCOUNTING.md) and [security sections 16-18](../06-SECURITY-COMPLIANCE.md).

**Decision required before live funding.** Obtain provider evidence of the Solana deposit authority, account type, signing and independent migration/recovery procedure, with a nonproduction-secret test vector. Obtain transaction-level evidence of source asset, source chain, actual debit, fees, destination and reversals for unified execution. Demonstrate it meets the current controls or approve a separate adapter and reconciliation change. If the provider retains exclusive control, the owner may commission an explicitly provider-managed custody model with contractual recovery and exit controls, or an independently recoverable Solana custodian integrated through the existing provider boundary. Keep Solana in scope in either case.

## Controlled production acceptance

Use two dedicated authorized customer accounts plus approved treasury, bank and external-wallet recipients. Record the change reference, per-case maximum value, assets, networks, owners, observation window and stop authority before any funding. Security, Finance and the owner must approve each applicable gate. Use routine product entry points and idempotency keys. For each monetary case retain the quote, reserved and available balances, provider references, chain finality, fee units, journal IDs, and final receipt in the restricted acceptance record. Stop on an unexplained difference, missing authority or ambiguous provider response.

| Case | Acceptance evidence |
|---|---|
| 1. Registration and restart | Email verification starts profiles and routes. Exactly one provider identity and credential, no normal export, no addresses visible prematurely. Re-enter the account while work continues. |
| 2. Solana USDC | Independently demonstrate control/recovery first. Fund the approved mint, verify final signature and transfer index, one screened credit and correct resulting balance. |
| 3. Solana USDT | Repeat with the USDT mint and separate journal; verify no USDC credit. |
| 4. Polygon deposits | Repeat separately for each configured USDC/USDT token contract, finalized block and log index. |
| 5. Internal transfer | A to B, confirmation and one reservation. Replay original idempotency key. Reconcile one sender settlement, fees and one recipient deposit. |
| 6. External withdrawal | Approved external address, quoted ceiling, actual debit and final recipient receipt; same transaction on status lookup and history. |
| 7. NGN funding | Match actual bank payment and stablecoin delivery. Keep finalizing until the deposit is credited. |
| 8. Pay Anyone | Verified third-party beneficiary, confirmed funding, NGN delivery and fee evidence. |
| 9. Bank withdrawal | Verified self beneficiary, bank payment reference and precisely one completed payout. |
| 10. Conversion | Execute each direction under its own approval. Compare both assets, final output deposit and zero conversion service fee. |
| 11. Cross-chain | Fund one authorized source only; send to a different approved chain. Prove actual source token/chain and debit, destination token and receipt, stablecoin fee, backing and ledger deltas. If attribution is unavailable stop before submission. |
| 12. Revenue | Reconcile each charged fee to earned entries and a separately confirmed corporate receipt. Investigate residual receivables. |
| 13. Failed transactions and refunds | Use only a provider-approved controlled failure scenario. Verify pre-funding failure, uncertain submission and funded refund independently. Preserve the reservation or review until authoritative resolution; no duplicate debit or credit. |
| 14. Reconciliation | At a common cutoff compare provider total and breakdown, finalized balances, journals, reservations, pending items, fees and refund cases. Repeat after webhook redelivery/status polling. All unexplained differences must be zero per asset and environment. |

Production deployment commands and schema safeguards are in the [hosting runbook](../deployment/HARMONWEB-PRODUCTION.md#wallet-correction-rollout). Deployment acceptance and financial acceptance require separate sign-off.
