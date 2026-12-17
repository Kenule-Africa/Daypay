# Provider capability register

IMP-P0-008 · Baseline 2026-11-18 · [Roadmap §§7.6 and 42](../08-IMPLEMENTATION-PLAN.md)

OnSwitch is the selected first integration candidate (owner direction, 2026-11-29). Nuvion and ImportaPay remain alternatives. No OnSwitch production capability has been approved, and no capability in this register is recorded as production-enabled. The Nuvion rows below preserve the 2026-11-27 evidence. Each row concerns DEYPAY’s proposed Nigerian retail **production** account. No account-specific written evidence has been recorded. Mock and sandbox results belong in separate environment-specific rows. For a different provider, create a distinct row with its entity, corridor, asset/network, recipient type and environment.

| Capability | Status | Evidence required | Review owner |
|---|---|---|---|
| Nigerian customer support | Unverified | Written Nigerian retail eligibility and exclusions | Product and Compliance |
| Nigerian retail KYC requirements | Unverified | Verified identity requirements and rejection policy | Compliance |
| Custody operating model | Unverified | Named custodian, signing authority, segregation, recovery and exit terms | Finance and Legal |
| Supported stablecoins | Unverified | Token contracts and precision for each asset/network pair | Engineering |
| Supported blockchain networks | Unverified | Per-network availability, finality and limits | Engineering |
| Deposit address provisioning | Unverified | Address assignment, memo/tag handling and ownership verification | Engineering |
| Blockchain withdrawals | Unverified | Submission reference, finality and settlement evidence | Engineering |
| USDC/USDT conversion | Unverified | Executable quote and delivery evidence for both legs | Finance and Engineering |
| NGN funding | Unverified | Collection account, source-of-funds rules and deposit evidence | Finance and Operations |
| NGN bank payouts | Unverified | Permitted own-bank recipients and payout finality | Finance and Operations |
| Third-party bank payouts | Unverified | Written Pay Anyone route, permitted third parties and return handling | Legal and Operations |
| Bank account verification | Unverified | Account resolution and ownership evidence | Operations |
| Webhook capabilities | Unverified | Signature scheme, replay window and delivery semantics | Engineering |
| Provider transaction lookup | Unverified | Lookup by DEYPAY reference after an ambiguous submission | Engineering |
| Idempotency behavior | Unverified | Key scope, retention window and replay guarantees | Engineering |
| Fees | Unverified | Commercial fee schedule and fee asset | Finance |
| Settlement timing | Unverified | Statement format, cutoffs, clearing and finality | Finance and Operations |
| Production onboarding requirements | Unverified | Contracting entity and production-account eligibility | Legal and Operations |
| Regulatory responsibilities | Unverified | Written responsibility allocation and applicable approvals | Legal and Compliance |
| Incident and recovery support | Unverified | Escalation contacts, incident response and recovery commitments | Operations |

On review, record the evidence reference, date, reviewer, exact scope and restrictions. Apply the roadmap classifications Confirmed, Confirmed with restrictions, Unverified or Unsupported. Store confidential contracts in controlled storage and record only their reference here. Live own-bank and third-party payouts require separate evidence under DEC-008 and DEC-009.

## Provider strategy and portability · Phase 6

**Historical direction (owner, 2026-11-27):** Nuvion was DEYPAY's first intended infrastructure integration; ImportaPay was a retained alternative. This was product direction, not capability evidence, a commercial agreement or production approval. Both were recorded in `integrations.providers` as `CANDIDATE`, neither approved nor enabled, with no capability.

**Update (owner, 2026-11-29):** OnSwitch is the selected first intended infrastructure provider and succeeds Nuvion as the first candidate. Nuvion and ImportaPay remain alternatives. This is product direction, not capability evidence, a commercial agreement or production approval. See [DECISIONS.md](DECISIONS.md) (owner provider strategy update, 2026-11-29).

### Capability stages

`integrations.provider_capabilities` (the Phase 2 register, extended in migration `202611261401`) records each provider capability by service, asset, network, corridor, country and environment, with a verification stage:

`PENDING_CONFIRMATION` → `DOCUMENTED` → `TECHNICALLY_VERIFIED` → `SANDBOX_TESTED` → `CONTRACTUALLY_APPROVED` → `PRODUCTION_ENABLED`, or `UNSUPPORTED`.

- Every stage beyond pending needs an evidence reference.
- `production_approved` holds exactly at `PRODUCTION_ENABLED`.
- `operational` records current health.

`wallets.eligible_address_providers` decides which providers may provision a deposit address for an asset network, and in what order. `select_address_provider` takes the first one. Only a provider's applicable rows count: production environment, service `DEPOSIT_ADDRESS_PROVISIONING`, no corridor or country scope, and a matching or NULL asset and network.

1. **Explicit restrictions win.** An `UNSUPPORTED` or non-operational row at any applicable scope excludes the provider. A broader, narrower or equally specific approval never overrides it.
2. **The most specific scope decides.** The scopes are exact asset and network, then asset-only or network-only (these two are equal), then provider-wide. Every row at the deciding scope must be `PRODUCTION_ENABLED`, production-approved and available. Rows that disagree at the same scope exclude the provider.
3. **The provider must be approved.** It must be `APPROVED` and enabled.
4. **Ordering.** Providers are ordered by the lowest `routing_priority` among the deciding rows, then by provider code, so the order is deterministic.

New requests go to the first provider. A pending request is submitted only while its own provider is still eligible and the wallet may still receive (see [the Phase 6 review](PHASE6-WALLET-REVIEW.md)). Only the database administrator writes these rows, and every change is kept in `wallets.registry_changes`.

| Provider | Capability | Stage | Inspection notes (2026-11-27) |
|---|---|---|---|
| Nuvion | Deposit address provisioning (USDC/USDT, per network) | Pending confirmation | Public reporting describes Nuvion stablecoin rails, an embedded-wallet partnership with Turnkey and collaboration with Flutterwave. No official deposit-address provisioning API contract, network/token list, address-ownership, idempotency or webhook specification was found. A wallet API at `docs.nuwebgroup.com` could not be confirmed as Nuvion's. No adapter is implemented. |
| Nuvion | Webhooks and status lookup | Pending confirmation | Signature scheme, replay window and lookup-by-reference unverified; required before any adapter can report outcomes. |
| ImportaPay | Deposit address provisioning | Pending confirmation | Not inspected in this cycle; retained as an alternative candidate. |

### OnSwitch capability register · reviewed 2026-12-01

On 2026-11-29 every row was `PENDING_CONFIRMATION`. On 2026-12-01 Claude (engineering, IMP-P8-014) read the official OnSwitch documentation at <https://docs.onswitch.xyz/>. A row is `DOCUMENTED` only where a named page states the behaviour; the page is the evidence reference.

- `DOCUMENTED` is documentation-level evidence only. It does not verify DEYPAY's account, sandbox behaviour or any contract.
- No row is `TECHNICALLY_VERIFIED`, `SANDBOX_TESTED`, `CONTRACTUALLY_APPROVED` or `PRODUCTION_ENABLED`.
- Sandbox evidence must come from real OnSwitch sandbox requests (IMP-P8-013). On 2026-12-03 the owner reported the account verified and an authenticated `GET /asset` successful outside CI; the manually dispatched acceptance workflow has no passing run, and no other capability is established.
- No capability row is written to `integrations.provider_capabilities`; only the DBA writes those, under change control.

| Capability | Stage | Evidence (docs.onswitch.xyz page) and open questions |
|---|---|---|
| Nigerian customer eligibility | `PENDING_CONFIRMATION` | `NG`/`NGN` appear in the off-ramp country and currency enums (`api-reference/offramp/initiate.md`). Nothing states which Nigerian retail customers DEYPAY may serve. |
| Sandbox authentication and access | `DOCUMENTED` | `authentication.md`, `sandbox.md`: header `x-service-key`. Sandbox and live keys are distinct and "not interchangeable", but both use the same host `https://api.onswitch.xyz`, and the sandbox runs on "Mainnet (Simulated)". Nothing documents how a key reveals its environment, so DEYPAY binds each key to an explicitly declared environment. DEYPAY's account: verified by the owner on 2026-12-03, with a successful authenticated asset-catalog request (owner-reported, outside CI; no evidence reference recorded yet, so the stage stays `DOCUMENTED`). Implemented in `onswitch.rs`. |
| Wallet creation | `DOCUMENTED`, blocked | `api-reference/wallet/create-wallet.md`: `POST /wallet/create` returns `id`, an `address` map per chain and `private_key` "only returned on creation". **Not implemented:** custody-blocked (next row). |
| Private-key delivery and custody responsibilities | `DOCUMENTED`, blocked | `create-wallet.md`, `wallet.md`: the wallet is described as "non-custodial"; the raw key is returned once and can be re-exported with `POST /wallet/export`. Open questions: whether OnSwitch retains key material, how one `private_key` controls both the EVM and the Solana address, and DEYPAY's signing authority. `POST /wallet/transfer` takes no key, so the service key alone moves funds. Custody, security and legal review are required (DEC-004). |
| USDC and USDT | `DOCUMENTED` | `stablecoins.md` and the OpenAPI `AssetCode` enum: `solana:usdc` (`EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v`), `solana:usdt` (`Es9vMFrzaCERmJfrF4H2FYD4KCoNkY11McCe8BenwNYB`), `polygon:usdc` (`0x3c499c542cef5e3811e1192ce70d8cc03d5c3359`) and `polygon:usdt` (`0xc2132d05d31c914a87c6611c10748aeb04b58e8f`). Per-asset `wallet_supported`, `offramp_supported` and `onramp_supported` flags come from `GET /asset` at runtime (`api-reference/miscellaneous/get-assets.md`, implemented). |
| Solana and Polygon | `DOCUMENTED` | `wallet.md`: Solana (chain id 10000) and Polygon (137) support USDC and USDT. Finality, confirmation counts and limits are not documented. |
| Deposit addresses | `DOCUMENTED`, blocked | Wallet addresses come from wallet creation (custody-blocked). Off-ramp deposit addresses are "one-time use only" with a 30-minute expiry (`offramp/initiate.md`), so they are not customer deposit addresses. |
| Deposits and webhooks | `DOCUMENTED` | `webhook.md`: `x-switch-signature` is the HMAC-SHA256 hex digest of the raw body, keyed with the service key. `x-switch-timestamp` is not signed and no replay window is documented. Any 2xx acknowledges, and delivery is retried up to 3 times. Wallet events carry `type` `receive`/`send`, hash, asset and a base-unit amount. Verification is implemented; real signed delivery is unverified, because it needs a wallet or a payment. Merged Phase 9 (P9-002 Completed) turns a verified `receive` event into a deposit observation: the adapter normalizes the network label (from `asset`), token, receiver, hash, base-unit amount, decimals and wallet, and DEYPAY maps the label through `integrations.provider_networks` (none recorded). These events carry no log or instruction index and no finality evidence, so they never ground a credit. |
| External withdrawals | `DOCUMENTED`, not implemented | `api-reference/wallet/transfer-funds.md`: `POST /wallet/transfer` (`wallet_id`, `asset`, `recipient`, `amount`) accepts no caller reference. An uncertain outcome can therefore not be looked up by DEYPAY's reference. Phase 10 needs a provider idempotency or lookup guarantee before automating it. |
| Provider operation lookup | `DOCUMENTED` | `api-reference/payment/get-status.md`: `GET /payment/status?reference=<uuid>`, where the reference "must be the UUID used to create the payment" (`guides/check-status.md`). `api-reference/wallet/lookup-transaction.md` covers `GET /wallet/{wallet_id}/transaction/{reference}`. The answer for an unknown reference is undocumented. The status enums conflict: `webhook.md` lists seven, the OpenAPI enum four. Payment lookup is implemented. |
| Idempotency | `PENDING_CONFIRMATION` | Not documented. Payments accept a caller `reference` UUID, but replay and conflict behaviour is undocumented. Treated as unsupported: no state-changing OnSwitch request is automated. |
| Error contract and rate limits | `PENDING_CONFIRMATION` | Only the 400 `BadRequest` shape (`success`, `message`, `timestamp`, `data`) is documented; no codes and no 401/403/404/429/5xx contract. Rate limits are not documented. The adapter classifies by HTTP status, conservatively. |
| NGN off-ramp | `DOCUMENTED`, not implemented | `offramp/initiate.md`: NGN bank beneficiaries (`holder_type`, `holder_name`, `account_number`, `bank_code`). Statuses AWAITING_DEPOSIT, PROCESSING, COMPLETED, FAILED, REVERSED, SCHEDULED and BLOCKED (`webhook.md`). Later phase. |
| Fees | `PENDING_CONFIRMATION` | Developer-fee mechanics and a wallet transfer fee estimate (`POST /wallet/fee`) are documented. OnSwitch's commercial fee schedule is not. |
| Reconciliation | `PENDING_CONFIRMATION` | History endpoints exist (`/payment/history`, `/wallet/{wallet_id}/transactions`, `/webhook/history`), but no statement, cutoff or settlement format is documented. Reconciliation must not force-match provider statements. |

### Canonical interface

`deypay_application::wallets::DepositAddressProvider` is the only provisioning port. Adapters map every provider response and transport failure onto `ProviderResult`:
- `Provisioned`, `Accepted` or `Failed`;
- `Unknown` (may have been received);
- `NotReceived` (certainly not received);
- `Unsupported`.

They also confirm assigned addresses through `confirm_address`. No provider data type enters the wallet model.

`AddressRequest.reference` is DEYPAY's durable request identity (`deypay-addr-<uuid>`), sent as the idempotency key. Providers see DEYPAY wallet identifiers, never customer identities.

### Reference mapping and portability

- **Identity.** Wallet IDs, balances and ledger accounts belong to DEYPAY. Each provisioning request and address keeps its `provider_id`, the provider's `external_reference` / `external_wallet_reference`, the asset and network, and its evidence. None of these become customer-facing identifiers.
- **Address ownership.**
  - One on-chain address (with its memo) on a network belongs to one customer and one provider for ever. It may serve several of that customer's tokens.
  - An address is never edited in place. It is retired and kept, so late deposits remain attributable.
  - Only a verified address is shown.
- **Switching providers.** A switch changes routing for new requests only. Existing addresses, provider operations and custodial balances stay with their original provider, and nothing moves implicitly.
- **Failover safety.** A request that was submitted or whose outcome is unknown is resolved only by lookup with its original provider. It is never resubmitted there or through another provider. Only a request the provider certainly did not receive may be submitted again.

### Phase 8 handoff

Before OnSwitch (the selected first provider), Nuvion or ImportaPay can provision addresses, Phase 8 must deliver:

1. A provider adapter implementing `DepositAddressProvider` from verified documentation, with credentials kept outside Git and requests authenticated.
2. A provider-integration worker that runs `AddressProvisioner` under a login holding only `deypay_wallet_provisioner`.
3. Webhook intake with signature validation (SEC-WHK-001–007), feeding the same `record` and `verify` path.
4. A sweep that re-attempts confirmation of addresses left `PENDING_VERIFICATION`.
5. Sandbox routing through `environment = 'sandbox'` capability rows.
6. Health monitoring that updates `operational`.
7. A routing policy beyond priority, if required.
8. Reconciliation of provider address lists against `wallets.wallet_addresses`.

Each capability is then advanced through the stages above with recorded evidence.

**Phase 8 delivery (PR #27 merged).** IMP-P8-001–012 are Completed; P8-013/014 remain blocked pending actual sandbox evidence. The shared framework is in place:

- canonical errors and capability ports;
- the secure transport, with credentials isolated per environment;
- an enforced operation lifecycle;
- restriction-first, environment-aware capability decisions (`integrations.capability_decision`, `integrations.eligible_providers`);
- a verified-webhook inbox behind the dedicated `deypay-provider-webhooks` listener (item 3);
- durable worker jobs and status polling.

The OnSwitch adapter covers the documented, side-effect-free operations.

Items 1, 2, 4, 5 and 8 are **not delivered for OnSwitch**: its only address source is wallet creation, which returns a raw private key and stays blocked until a custody model is approved. Items 6 and 7 remain open.

Phase 6 address routing (`wallets.eligible_address_providers`, production rows only) is unchanged. It should converge on `integrations.capability_decision` when an address adapter exists.

Switching rules are unchanged. An OnSwitch operation is looked up only with OnSwitch, by the reference DEYPAY recorded, and an uncertain one is never sent again.

### Phase 9 handoff

**Phase 9 delivery (PR #30 merged; nothing activated).** P9-002/003/006/007/008/010 are Completed; P9-001/004/005/009 remain Blocked. Deposits consume provider evidence without trusting it for money:

- a verified OnSwitch `receive` webhook becomes an append-only observation and, when attributable, a provisional deposit;
- identity (log or instruction index) and finality come only from an approved chain source through `ChainTransferSource`, and none is selected;
- every capability above keeps its stage; no `integrations.provider_capabilities` or `integrations.provider_networks` row is written.

Still needed from OnSwitch before deposits can rely on it: the custody facts behind wallet creation (address provisioning), written answers on webhook identity, ordering and redelivery, and access to the wallet-transaction history for missed-event recovery ([BLOCKERS.md](BLOCKERS.md)).

### Complete wallet and OnSwitch integration · 2026-12-04 (`feat/deypay-complete-wallet-onswitch`, pending review)

This branch implements the OnSwitch operations below from the documentation (read 2026-12-03). **No stage changes:** every row stays `DOCUMENTED`, because no sandbox wallet or transfer has run yet. Nothing is written to `integrations.provider_capabilities`; the DBA writes those rows under change control ([WALLET-OPERATIONS.md](WALLET-OPERATIONS.md) §6).

| Operation | How DEYPAY uses it | What is still unverified |
|---|---|---|
| `POST /wallet/create` | Production diagnostic HTTP 200. One alphanumeric name, one wallet ID, one encrypted provider credential. Each network needs separate address evidence. | OnSwitch confirmed EVM key scope and Solana deposit addresses. Sandbox creation is unsupported. |
| `GET /wallets?name=` and `POST /wallet/export` | Exact-name reconciliation after a lost response. A retained credential removes export from normal onboarding. | OnSwitch reports the previous 404 fixed. Witness one approved existing-wallet recovery. |
| `GET /wallet/{id}` | A second, authenticated read confirms the addresses before any is shown; its digest is recorded. | — |
| `GET /asset` | Checked every 30 minutes against `integrations.provider_assets`. Duplicate catalog IDs: identical entries verify; conflicting ones become CATALOG_AMBIGUOUS. | Why the catalog lists some IDs more than once. |
| `GET /wallet/{id}/balance` | Executor pre-flight: never submits more than the wallet holds for that token. The withdrawal worker also records each custodial wallet's balances (`withdrawals.record_provider_balances`, with a SHA-256 evidence digest) for reconciliation against the chain observation and the ledger (`operations.reconcile_customer_custody`). A provider balance never changes the ledger and never opens or closes a shortfall; only chain observations do. | The units of `breakdown` amounts (read as decimal token units). |
| `POST /wallet/transfer` | Exactly once per withdrawal, by the executor login only. A response that may have reached OnSwitch is never resent. | Idempotency, error contract, and the meaning of `processing` and fee fields. |
| `GET /wallet/{id}/transaction/{reference}` and `GET /wallet/{id}/transactions` | Lookup of the returned reference, and history matching (receiver, asset, amount, time) when the outcome is unknown. Missed-webhook recovery reads pages (`page`, `limit=100`; `more` when a page is full) through a durable per-wallet checkpoint: head page every 15 minutes, full passes when needed (DEC-029). Each non-failed `receive` with an asset and hash becomes a deposit recovery hint that the chain observer verifies. History never credits. | The answer for an unknown reference; the ordering and stability of history pages (undocumented, so DEYPAY assumes neither). |
| `POST /wallet/fee` | The USD network-fee estimate for `PROVIDER_ESTIMATE` fee schedules, converted at stablecoin par plus a buffer. | Commercial fee terms. |
| Wallet webhooks | Phase 9 deposit observations; never finality evidence. Chain finality comes from DEYPAY's RPC lane. | Event identity and redelivery. |

**Owner evidence, 2026-12-08** (recorded in DEC-028, not re-run by CI):

- **Live catalog.** `GET https://api.onswitch.xyz/asset` returned 200. Solana and Polygon USDC and USDT were listed, each with wallet, swap, on-ramp and off-ramp support and 6 decimals. Polygon USDT (`0xc2132d05d31c914a87c6611c10748aeb04b58e8f`) is accepted for V1 by owner decision DEC-029 (on-chain: decimals 6, symbol `USDT0`, 2026-12-09).
- **Developer fees.** `GET /developer/fees` returned 404 `Resource does not exist` on the owner's verified live account. Recorded as endpoint behaviour, not an onboarding blocker; see the next section.
- **Polygon RPC.** `https://polygon.drpc.org` returned chain 137, finalized block 98701389, hash `0x4fe00552f3c92532e6fd10d1b80e43abbcd7fab2d58649f06c150d84e3089f35`.
- **Solana RPC.** `https://api.mainnet.solana.com` returned genesis `5eykt4UsFv8P8NJdTREpY1vzqKqZKvdpKuc147dw2N9d`, finalized slot 479107414.

DEYPAY has two environments, local sandbox and production live (DEC-028). There is no acceptance mode.

**Sandbox limit.** OnSwitch documents its sandbox as "Mainnet (Simulated)": sandbox transfers do not exist on chain. In a sandbox database, a withdrawal or internal transfer therefore stops at CONFIRMING and never settles, and its recipient is never credited, because crediting needs chain evidence.

**Acceptance.** The manual `onswitch-sandbox.yml` run with `wallet_lifecycle` creates one empty wallet. It records:

- whether the issued key derives the POLYGON and SOLANA addresses;
- name lookup and export;
- balance, history and fee estimates.

A fund-moving sandbox transfer needs the owner's explicit authorization.

## Brevo and Didit (Batch 3) · 2026-12-10

Recorded from each provider's public API reference, read for the endpoints used only (no documentation is stored in the repository). Neither is live-verified: no credentials are configured.

| Provider | Capability | Status | Evidence and restrictions |
|---|---|---|---|
| Brevo | Transactional email | Documented; not live-verified | `POST https://api.brevo.com/v3/smtp/email` with `api-key`; 201 returns `messageId`. Idempotency key in the body (`"headers": {"idempotencyKey": "<UUID>"}`), retained 15 or 30 minutes by Brevo's own pages; a repeat is refused with `400 duplicate_parameter`. Whether the original `messageId` comes back, and whether non-template sends are covered, is undocumented. DeyPay relies on 12 minutes, and treats a duplicate answer as uncertain, never as acceptance (DEC-041 §6). 429 carries `x-sib-ratelimit-reset` |
| Brevo | Delivery webhooks | Documented; not live-verified | Events `delivered`, `hard_bounce`, `soft_bounce`, `blocked`, `spam`, `invalid_email`, `deferred`, … keyed by `message-id`. Authenticated with a custom header token |
| Brevo | Senders | **Blocked** | `security@deypay.app`, `notifications@deypay.app` not yet verified |
| Didit | Hosted verification session | Documented; not live-verified | `POST https://verification.didit.me/v3/session/` (`x-api-key`; `workflow_id`, `vendor_data`, `callback`) returns `session_id`, `url` |
| Didit | Decision | Documented; not live-verified | `GET /v3/session/{id}/decision/`: `id_verifications[]`, `liveness_checks[]`, `face_matches[]`, each with `status`. Overall statuses Not Started, In Progress, Awaiting User, In Review, Approved, Declined, Resubmitted, Expired, Kyc Expired, Abandoned (case varies) |
| Didit | Webhooks | Documented; not live-verified | `X-Signature` (raw body) or `X-Signature-V2` (canonical JSON), HMAC-SHA256; `X-Timestamp` within 300 s; stable `event_id`; retries on 5xx/404 |
| Didit | AML screening | Not used | The workflow runs document, liveness and face match only |
| OnSwitch | AML screening | **Unverified** | No evidence; not assumed (BLOCKERS) |

## Administrative platform (Batch 5) · 2026-12-10

Batch 5 adds no provider capability and makes no provider call. The console reads recorded provider operations, webhooks, jobs and email deliveries (never credentials or raw payloads). Its only recovery is to requeue a dead-lettered `PROVIDER_STATUS_CHECK`, which re-reads OnSwitch through the existing provider lane and never resubmits an operation. Webhook replay and arbitrary retries are not offered (DEC-046).

## Developer fees (revenue collection, Batch 2)

| Item | Status | Evidence |
|---|---|---|
| `developer_fee` and `developer_recipient` | `DOCUMENTED` for on-ramp, off-ramp and swap quote and initiate only | `developer_fee.md`, `api-reference/{onramp,offramp,swap}`. Automatic payout to `developer_recipient` live since 2026-03-10 (`changelog.md`). |
| Developer fee on wallet transfers | Not documented | `POST /wallet/transfer` has no fee parameter. Wallet-operation fees stay uncollected in customer custody (`1170`). |
| `GET /developer/fees`, `POST /developer/withdraw` | In the OpenAPI; `GET /developer/fees` returned 404 `{"status":404,"message":"Resource does not exist","data":null}` on the owner's verified live account | Not an onboarding or authorization blocker. To confirm with OnSwitch: whether these endpoints remain after automatic payout. |
| `developer_fee` without `developer_recipient` | Confirmed by OnSwitch, 2026-12-09 | There is no accumulated developer-fee balance, so `developer_recipient` is compulsory with every fee. Fees apply to on-ramp (destination asset) and off-ramp (source asset); swaps take no fee parameters. DEYPAY never calls `/developer/fees` or `/developer/withdraw` (DEC-030). |

## Payment lifecycle evidence (Batch 2, DEC-035)

| Item | Status | DEYPAY behaviour |
|---|---|---|
| `refund_address` | `DOCUMENTED` ("refunds for failed/expired deposits") | Sent at initiation for off-ramp, Pay Anyone and conversion. It is the customer's own custodial deposit address on the source route. |
| Refund reference, hash, amount and timing | Not documented | Refunds are linked to deposits only by dual-controlled operator evidence, never by amount, address or timing. A case is `OVERDUE` after 72 h. |
| `meta.hash` on a completed on-ramp or swap | Documented only as the "hash of the deposit transaction" | Used only to find the deposit pipeline's matching credit. An order stays `SETTLING` until that credit exists. |
| Lookup `NOT_FOUND` after an uncertain initiation | Not documented as proof that no transaction was created | Never cancels automatically. The order goes to bounded lookups and then operator review, and is never resent. |
| Wallet history `reference` | In the OpenAPI; its relation to refunds is undocumented | Not used for refund correlation. |

## Institution directory and account lookup (Batch 2)

| Item | Status | Evidence |
|---|---|---|
| `GET /institution?country=NG&currency=NGN&channel=BANK` | Production answer observed 2026-12-09 (owner, HTTP 200). Sandbox answer identical the same day (acceptance workflow `onswitch_sandbox_institution_directory`). | 367 entries of `{code, name}` with no country field; 364 distinct codes of 3, 5 and 6 characters, kept as strings with leading zeros. Snapshot: `backend/tests/fixtures/onswitch/institutions-ng-2026-12-09.json`. |
| Directory anomalies | Open with OnSwitch | `090567` (three institutions) and `100010` (two institutions) are duplicated. Four names appear under two codes each, two of them differing only by a leading zero. DEYPAY fails closed on duplicated codes (DEC-034; [BLOCKERS.md](BLOCKERS.md)). |
| `POST /institution/lookup` | `DOCUMENTED`; implemented behind the withdrawals lane | Account-name verification. The answer must echo the requested account number. Rate-limited per customer by `payments.account_lookup_policy`. |

## Observed corporate availability · DEC-056

Provider enablement and the registered wallet identify configured infrastructure. Reads report runtime evidence separately from capability approvals. `UNVERIFIED` means no confirmed observation. Pre-upgrade verified wallet evidence and balance timestamps remain visible. Only a four-route production read establishes full balance success. SCANNING denotes a traversal in progress. A short page records an observed end without proving exhaustive coverage. `OPERATIONAL` and `STALE` describe success age. `SUBSCRIPTION_RESTRICTED`, `UNSUPPORTED` and `UNAVAILABLE` describe a failed attempt. Check the failure code for authentication, authorization, invalid request/response, rate limit, network, server, mismatch or incomplete history. Previous observations can remain visible.

Only the OnSwitch adapter recognizes the Free plan denial on reads. A generic 400 remains a request error. Customer deposit and payment history cursors already persist failure delays. Financial execution and delivery rules remain unchanged.

## Shared read controls · DEC-056

Use `OnSwitch::clone()` from the configured FinOps client for concurrent quote, payment and withdrawal readers. Clones share the authenticated transport and a monotonic cooldown. `OnSwitch::read_pause()` reports the remaining duration for queue admission. A 429 extends the deadline using Retry-After or a 10-second fallback. During the pause a read fails locally with `ProviderErrorKind::RateLimited`, `Delivery::NotSent` and remaining `retry_after_seconds` rounded up. No request is automatically replayed. Already dispatched requests and state-changing delivery rules remain unchanged.

This control is scoped to client clones in one process. Corporate operation deadlines also persist in PostgreSQL. Claude's DEC-057 must reuse this interface on rebase, preserve the longer provider deadline even if a quote expires earlier, and map `SubscriptionRestricted` separately from transient throttling. Do not instantiate a new client per quote or retain a separate ProviderPace timer.

## OnSwitch quotes and funding (DEC-057)

Reviewed 2026-12-16 against `docs/providers/Switch-Docs` and the published OnSwitch documentation. Only what is documented is relied on.

| Topic | Documented | DEYPAY behaviour |
|---|---|---|
| Quote expiry | `data.expiry` in examples (about 5 min for on-ramp, about 15 min for swap); no stated time-to-live, binding or rate lock | Expiry is the earlier of the provider's and DEYPAY's 5-minute cap; a quote needs more than 30 s left to be confirmed; the client counts down with `server_time` |
| Initiate and quote | Initiate takes no quote id | DEYPAY sends the quoted terms and refuses a mismatched answer (`QUOTE_REJECTED`) |
| On-ramp funding | `deposit{amount, expires_at, account_number, account_name, bank_code, bank_name}`, "30 minutes expiry window, can only be used once" | Shown exactly as given, with its own deadline; never replaced when a quote expires |
| Late, partial or excess transfers | Not documented | Never shown as impossible; the customer contacts support with the reference; reconciliation follows the provider's status |
| Rate limits, 429, Retry-After | Not documented | A provider 429 starts the shared DEC-056 pause (its Retry-After, or 10 s). The quote is recorded as `RATE_LIMITED` with `retry_at`; while it holds, Core refuses new quotes for every customer with `429` and the remaining seconds. No DEYPAY limit is presented as an OnSwitch limit |
| 401/403/5xx bodies | Not documented (only 400 BadRequest) | 401/403 are recorded as `NOT_PERMITTED` and answered `503 PROVIDER_NOT_PERMITTED`; 5xx and network failures as `UNAVAILABLE` |
| Plan restriction | Not documented for quotes; the Free-plan denial is recognised on reads (DEC-056) | Recorded as `SUBSCRIPTION`, answered `503 PROVIDER_NOT_PERMITTED`, never retried automatically and never treated as throttling |
| NGN bank coverage | Example minimum $1, maximum $100,000 | The provider's coverage is not overridden; DEYPAY's own limits apply first |

DEYPAY's own bounds, which are not provider limits: 20 quotes a minute and 3 unanswered per customer, 200 unanswered overall, one quote request at a time per worker loop, and the shared pause.

Integration (rebased on DEC-056): quote reads use the Withdrawals process's single client through `OnSwitch::clone()`, so the pause above applies to quotes, payments and corporate reads in that process together. Each read passes `read_pause()` first; a paused read is not sent. The deadline crosses processes through `payments.provider_requests.retry_at`. There is no separate quote timer.

Questions for OnSwitch: per-key rate limits and the 429 contract; whether quote reads share a budget with wallet and history reads; whether a quote is binding until `expiry`; how late, partial or excess on-ramp transfers are settled; error bodies for 401, 403 and 5xx; which plan features (including corporate wallet reads) the current subscription allows.

## Production observations, fees and coverage (DEC-058)

Observed in production on 2026-12-16 (owner report) unless marked otherwise. "Documented" means `docs/providers/Switch-Docs`.

| Topic | Evidence | DEYPAY behaviour |
|---|---|---|
| Routes | Observed: Polygon and Solana × USDC and USDT | Unchanged registry; each mapping still needs `CATALOG_VERIFIED` |
| Off-ramp minimum | Observed: below 1 USDC/USDT returns 422 | Recorded as the coverage band, not hard-coded; a 422 is a refusal (`QUOTE_UNAVAILABLE`) |
| Coverage | Observed: `payout_limit.BANK {min:"$1", max:"$100,000"}`, settlement "30-120 seconds"; earlier read $0.20. Documented: `GET /coverage?direction&country&currency`, display strings, optional `note` ("USD notional per transaction") | Read every 30 minutes, kept with history, applied only while confirmed within two hours; strictly parsed. USD notional at one dollar per stablecoin is an assumption |
| Fee in fiat quotes | Observed: with `developer_fee` the rate moves (on-ramp 1511.51 → 1519.06; off-ramp 1495.50 → 1488.00) and no fee field is returned (keys `expiry, settlement, channel, rate, source, destination`) | Accepted as `POLICY_ESTIMATE`, shown as an estimate inside the amounts, never deducted again |
| Fee at initiation | Documented: `developer_fee` on the payment record. Unverified in production | Binding check before funding or instructions; missing, zero, excessive, other asset or other recipient cancels unfunded with its own reason |
| Swap fee | Documented: swap quote has no fee field; swap initiate takes `developer_fee`, `developer_recipient` and returns `fee{total, platform, developer, currency}` in the source asset. Confirmed by owner (2026-12-16): same collection mechanism and recipients as fiat. Unverified in production | Quote adjusted by the fee ceiling; initiation fee confirmed from `fee.developer`; a worse output cancels unfunded. Supersedes the 2026-12-09 row above ("swaps take no fee parameters") for initiation |
| Rate outage | Observed: on-ramp 404 "No onramp rate found" | `RATE_UNAVAILABLE`, retried once after 60 s |
| Swap quotes | Observed: work at 0.20, 0.50 and 1.00 | No DEYPAY minimum invented for conversions |
| Wallet transfer fee | Observed: `/wallet/fee` returns $0.05 | Funding reserve stays the configured FIXED $0.20 maximum, charged at the actual cost |
| Quote expiry | Observed: fiat about 5 minutes, swap about 60 minutes | Not hard-coded: the earlier of the provider's expiry and DEYPAY's 5-minute cap |

Questions for OnSwitch (DEC-058): whether the initiation record always states the applied `developer_fee`; how coverage USD bounds convert stablecoin amounts; whether coverage is per key or global.

## Recovery assumptions (DEC-062)

No new provider capability is claimed. Recovery relies only on documented or observed behaviour:

- `GET /wallet/{id}/transaction/{reference}` is the authoritative lookup. A malformed hash in its answer is kept as raw evidence and never as the transfer's identity.
- An unknown-reference answer is not evidence of non-execution (undocumented semantics).
- Wallet history is read in pages. A read that stops before the submission's window or the last page is incomplete, and undated records are never associated.
- `POST /wallet/transfer` takes no caller reference, so a lost answer is reconciled, never resent.
- OnSwitch AML is unavailable (403 COMPLIANCE) and refunds carry no documented reference. Screening and refund linking stay manual.
