# Wallet, custody and withdrawal operations

## IMP-P9-001 · 14 December 2026 · [PR #49](https://github.com/Kenule-Africa/Daypay/pull/49)

Unified OnSwitch wallets use the latest provider breakdown for same-asset coverage. Preserve final chain evidence for customer transfers, separate USDC and USDT liabilities, and every spending and screening gate. See DEC-052 for the current model. [Current runbook](ONSWITCH-WALLET-RECOVERY.md) The destination code selects output only. Settle against the same asset across existing backing accounts and reconcile once per asset. The provider worker reads GET /rates?direction=OFFRAMP for display only.


Operational guide for the complete wallet and OnSwitch integration (owner assignment of 2026-12-03, branch `feat/deypay-complete-wallet-onswitch`). It covers custodial OnSwitch wallets, AES-256-GCM key custody, the stablecoin registry, chain verification, withdrawals, fees, limits, reconciliation and incident handling.

**Nothing in this guide is switched on by a deployment.** Every capability below stays closed until its owner records the approval named in its step. Customer-facing pages show "not available yet" until then.

Code:

- Migrations `202612040001_wallet_provisioning_custody.sql` and `202612040002_stablecoin_withdrawals.sql`.
- Registry seed `infrastructure/postgres/stablecoin-registry.psql`. It enables nothing.
- Roles and grants: `withdrawal-roles.psql` and `withdrawal-grants.psql`, plus the custody, ledger, wallet, provider, payments and deposit grant scripts.
- Rust:
  - custody: `deypay-custody` (`envelope.rs`, `protector.rs`, `onswitch.rs`, `provisioning.rs`, the signer binary);
  - withdrawals: `deypay-finops/src/withdrawals/service.rs` and `deypay-finops/src/{withdrawals/postgres.rs,settlement/chain_rpc.rs}`;
  - worker modes `withdrawals` and `chain` in `deypay-worker`;
  - customer routes in `deypay-core/src/payments/withdrawals.rs`.
- Frontend:
  - pages `/app/withdraw`, `/app/withdrawals/[id]` and `/app/activity`;
  - components `components/account/{withdraw,activity}.tsx` and `components/ui/token-icon.tsx`;
  - Token and network artwork (sourced from CoinGecko) served from the frontend image without a visible credit, by owner direction of 2026-12-09; licence, attribution and issuer-mark terms remain an open release blocker.

## 1. Processes and identities

| Process | Database login (inherits only) | Secrets | Does |
|---|---|---|---|
| `deypay-api` | `deypay_app` | none new | Quotes, confirmation, submission, cancellation, history and activity. It never calls a provider. |
| `deypay-custody-signer` | dedicated login with `deypay_custody_signer` | `CUSTODY_KEK_FILE`; for provisioning, `ONSWITCH_SERVICE_KEY` | Creates the custodial OnSwitch wallet for a deposit-address request. It captures the private key in-process, verifies it, seals it with AES-256-GCM and attaches the address. It also runs approved custody jobs. |
| worker `WORKER_MODE=withdrawals` | dedicated login with `deypay_withdrawal_executor` | `ONSWITCH_SERVICE_KEY` | Submits each reserved withdrawal to OnSwitch exactly once and looks its outcome up. It reconciles uncertain outcomes against wallet history and records network-fee estimates. It never records chain evidence and never settles. |
| worker `WORKER_MODE=chain` | dedicated login with `deypay_deposit_observer` and `deypay_withdrawal_verifier` | `POLYGON_RPC_URL`, `SOLANA_RPC_URL` | Reads final chain evidence for deposits and withdrawals and records custody balances. It holds no provider key. |
| worker `WORKER_MODE=provider` | `deypay_provider_worker` | `ONSWITCH_SERVICE_KEY` | Phase 8 webhook and status jobs. At most every 30 minutes it also checks the provider asset mapping against `GET /asset`. |
| operators | personal logins bound in `ledger.operator_logins` | none | Dual-control resolutions (`WITHDRAWAL_REVIEW_REQUEST` and `WITHDRAWAL_REVIEW_APPROVE`), custody controller actions and reconciliation runs. |

Never give one login two of these roles, apart from the chain lane's observer-plus-verifier pair. The executor (holds the provider key) and the verifier (decides settlement) must stay separate: that separation is the control that stops a provider answer from settling a withdrawal.

## 2. Configuration reference

| Variable | Process | Values |
|---|---|---|
| `CUSTODY_KEY_PROTECTOR` | signer | `SOFTWARE_KEK_AES256GCM`. Anything else refuses to start. |
| `CUSTODY_KEK_FILE` | signer | Path to the KEK file, readable only by the signer's OS account (§3). |
| `CUSTODY_PROVISIONING_ENABLED` | signer | `true` to create custodial wallets. The default is `false`. It requires `ONSWITCH_ENABLED=true`, `ONSWITCH_ENVIRONMENT` (matching `APP_ENV`), `ONSWITCH_SERVICE_KEY` and `ONSWITCH_WALLET_CALLBACK_URL` (the HTTPS URL of the webhook listener). |
| `CUSTODY_POLL_SECONDS` | signer | Polling interval. |
| `WITHDRAWAL_EXECUTION_ENABLED`, `WITHDRAWAL_EXECUTION_BATCH` | worker `withdrawals` | `true` to run the executor. The batch size is per tick. |
| `CHAIN_OBSERVER_ENABLED`, `CHAIN_OBSERVER_BATCH` | worker `chain` | `true` to run the chain lane. |
| `POLYGON_RPC_URL`, `SOLANA_RPC_URL` | worker `chain` | HTTPS JSON-RPC endpoints, treated as secrets. The lane checks the chain identity at start: Polygon `eth_chainId` must be 137, and Solana `getGenesisHash` must return the mainnet-beta genesis hash. A node on another chain is refused. |
| `CHAIN_RPC_TIMEOUT_SECONDS` | worker `chain` | Request timeout. |
| `ONSWITCH_*` | as in Phase 8 | `ONSWITCH_ENVIRONMENT` must match `APP_ENV` (`production` only for production). The database's declared environment must match too. |

Database scripts, run as the cluster administrator, in this order:

```sh
sh infrastructure/runtime/database.sh roles
sh infrastructure/runtime/database.sh migrate
sh infrastructure/runtime/database.sh grants
sh infrastructure/runtime/database.sh registry
```

Each grant script verifies itself and fails if a role holds more than its allowlist. All four commands are safe to rerun.

## 3. Key custody (AES-256-GCM, software KEK)

The owner decided on 2026-12-03 to use DEYPAY's own software key-encryption key (KEK) with AES-256-GCM and no paid KMS. The design:

- **Per-record data key (DEK).** Every customer wallet key has its own random 256-bit DEK. The key is sealed with AES-256-GCM under a random 96-bit nonce. The associated data (envelope v2) binds the record id, customer, network, canonical address, algorithm and encryption version. A sealed key moved to another record does not decrypt.
- **KEK wrap.** The DEK is wrapped under a KEK version. Each wrap derives a single-use AES key with HKDF-SHA256 from the KEK, a random 32-byte salt and the wrap context. No AES key is ever used for two messages, so nonce reuse is impossible by construction. The wrapped format is `0x01 ‖ salt(32) ‖ nonce(12) ‖ ciphertext+tag(48)`.
- **Legacy records.** Records sealed earlier with XChaCha20-Poly1305 still open under their declared cipher until a data-key rotation re-seals them with AES-256-GCM.
- **Storage.** The database stores only ciphertext, nonces, wrapped DEKs and root-key *references* (`custody.root_keys`). The KEK never enters the database, its backups, Git, logs or any other process.
- **Key status.** Imported wallet keys stay `IMPORTED_ENCRYPTED`. No route exports or decrypts them, and the signer has no signing interface. OnSwitch executes withdrawals (§6).

**KEK file** (`CUSTODY_KEK_FILE`). Each line holds one version: `<key_reference>=<64 hex digits>`. Blank lines and `#` comments are ignored. A malformed line, a duplicate reference or an all-zero key refuses startup. Use these steps:

1. Generate each version on the signer host from the operating system's random source, for example `openssl rand -hex 32`. Never generate it on a workstation.
2. Store the versioned file contents in the hosting secret store. Configure the host to inject that secret into the custody signer's protected file at `CUSTODY_KEK_FILE`, owned by the signer account with mode 0400. Keep an offline, access-controlled backup: losing every copy of a KEK version makes the records it wraps unrecoverable.
3. Register the reference with the DBA in `custody.root_keys` (`protector = 'SOFTWARE_KEK_AES256GCM'`, status ACTIVE). Then run `deypay-custody-signer --check`.
4. **Rotation.** Add the new version to the file and register it ACTIVE. Set the old one to DECRYPT_ONLY, then run the approved root-key rewrap job through custody dual control ([CUSTODY.md](CUSTODY.md) §5). Remove the old line only after no record references it, and set it RETIRED.

**Residual risk** (accepted by the owner with this design). A software KEK is not hardware-backed: whoever controls the signer host and its secret mount can unwrap every DEK. The mitigations are an isolated host with no inbound network access, a dedicated OS account and login, no shell access for application staff, and audit of the mount and the host. Replacing the protector with a hardware-backed one later needs no record re-encryption, because the boundary is the `KeyProtector` trait.

## 4. Custodial OnSwitch wallets and deposit addresses

1. **Automatic onboarding (migration `202612050001`).** Before each provisioning pass, the signer runs `custody.enqueue_automatic_provisioning`. That sweep:
   - creates the wallet profiles of every email-verified, eligible customer;
   - opens one request per enabled route with no address, within the creation gate `wallets.provisioning_blocker` (no KYC requirement);
   - retries a failed route at most five times, with backoff.

   Addresses are created before KYC but shown, and deposits credited, only under the deposit gate (DECISIONS.md, 2026-12-05). `wallets.customer_wallet_setup` feeds the customer's setup screen. If the routing selects OnSwitch, the signer claims each request and runs `custody.begin_wallet_provisioning`.
2. Under the customer/environment lease the signer creates one wallet with an alphanumeric name. It seals the exact creation credential before verification. A committed capture supplies the ID after interruption. If the response was lost, the signer looks up the persisted reference, including historical names. An ambiguous match requires operator review.
3. A second authenticated read confirms the mapping. Each requested network must pass its own custody check before a customer address is attached. The signer reuses an existing verified key or a captured credential. Export is optional recovery for an uncaptured wallet. A permanent export refusal stops recovery attempts for the wallet.
4. The setup page reports verified route counts, the next retry or support action. The overview stays accessible. Use the [incident and recovery procedure](ONSWITCH-WALLET-RECOVERY.md) for failure codes, production inventory, wallet replacement policy and the mandatory Solana acceptance cases.

## 5. Registry and provider mapping

`stablecoin-registry.psql` inserts the following rows and enables nothing:

- **Networks:** Polygon PoS (chain id 137) and Solana mainnet-beta.
- **Token contracts:**
  - USDC on Polygon and on Solana, and USDT on Solana, all VERIFIED from issuer pages (Circle, Tether).
  - USDT on Polygon (`0xc2132d…8e8f`) is **VERIFIED** by owner decision DEC-029: the live OnSwitch catalog lists `polygon:usdt` at this contract with 6 decimals, and on-chain reads return decimals 6 and symbol `USDT0`. The registry promotes an earlier UNVERIFIED row in place.
- **Mappings:**
  - OnSwitch network labels.
  - `integrations.provider_assets` rows for both environments (`polygon:usdc`, `polygon:usdt`, `solana:usdc`, `solana:usdt`). Each starts DOCUMENTED.

The provider worker reconciles every mapping against the live catalog. Only CATALOG_VERIFIED can move funds. The outcomes:

| Catalog shows | Mapping becomes | Action |
|---|---|---|
| The entry, with matching contract (case-insensitive for EVM), decimals and chain id, and wallet support | CATALOG_VERIFIED | none |
| The same entry listed twice, identically | CATALOG_VERIFIED (detail `IDENTICAL_DUPLICATES`) | none |
| Conflicting duplicates | CATALOG_AMBIGUOUS | Ask OnSwitch in writing; nothing moves meanwhile. |
| Missing, different contract or decimals, or wallet unsupported | CATALOG_MISMATCH | Investigate. Never edit the mapping to match an unexplained catalog change. |

## 6. Withdrawals

**Lifecycle**, as in the migration header:

```
quote (5 min, WITHDRAWAL challenge) → confirm (single-use proof) → submit
  → RESERVED → SUBMITTING → SUBMITTED → CONFIRMING → COMPLETED
     │             │             │            └─ chain contradiction → UNDER_REVIEW
     │             │             └─ provider failed, no hash → FAILED (released)
     │             └─ outcome unknown or refused → PENDING_RECONCILIATION
     └─ customer cancel → CANCELLED (released);  restriction at execution → UNDER_REVIEW
UNDER_REVIEW / PENDING_RECONCILIATION → two operators (§8)
```

- **Execution route.** A transfer leaves from the **customer's own custodial OnSwitch wallet** (`POST /wallet/transfer`). There is no treasury wallet. Before submitting, the executor reads that wallet's provider balance for the token. If it cannot read the balance, it waits.
- **Execution-time checks.** Under the customer guard, the executor re-checks every gate and either holds or waits:
  - account restrictions;
  - custody freezes (`custody.lock_provider_execution`);
  - the asset hold;
  - the activation and its ceiling;
  - network withdrawals enabled;
  - a CATALOG_VERIFIED mapping;
  - open ledger accounts;
  - wallet availability, one transfer at a time per wallet;
  - the provider balance;
  - the WALLET_TRANSFER capability decision.
- **Exactly once.** The provider operation is claimed and the withdrawal marked SUBMITTING before the request leaves. A timeout, connection loss or ambiguous answer becomes PENDING_RECONCILIATION and is **never sent again**. The executor matches the wallet's transaction history (receiver, asset, amount and time window):
  - One match is adopted.
  - No match after 10 minutes, for a refused request, releases the funds.
  - Anything else goes to operators.
- **Settlement.** Settlement happens only on final chain evidence, recorded by the verifier. The evidence must be the exact token contract, recipient, base-unit amount and source address, at finality:
  - Solana: `finalized` commitment.
  - Polygon: the `finalized` block tag. Support depends on the RPC provider; without it, nothing settles (fail closed).

  Settlement consumes the reservation as follows:
  - the amount leaves customer backing (1100/1110, instance `onswitch.<network>`);
  - the fees are earned (4110 for withdrawals, 4100 for internal transfers) and their tokens, still in the customer's wallet, move from backing to uncollected fees (1170, same instance);
  - the provider's actual network cost is expense 5100, paid out of those fees, and any excess out of backing.
- **Sandbox note.** OnSwitch's sandbox is "Mainnet (Simulated)": its transfers do not exist on chain. In a sandbox database, withdrawals therefore stop at CONFIRMING. They are never settled from a provider answer.

**Activation, per token and network** (Finance, Compliance and Security approvals, applied by the DBA under change control). The default is closed. Steps:

1. Confirm the network and token rows are VERIFIED. Set `wallets.networks.enabled` and `withdrawals_enabled`, and `wallets.asset_networks.status = 'ENABLED'` with `withdrawal_enabled`.
2. Confirm the mapping is CATALOG_VERIFIED in the target environment.
3. Add `integrations.provider_capabilities` (`WALLET_TRANSFER`, asset, network, environment, available) with its evidence reference.
4. Open the platform accounts:
   - custody `1100` (USDC) or `1110` (USDT), and uncollected fees `1170`, each with instance `onswitch.<network>`;
   - `4110` (withdrawals), `4100` (internal transfers) and `5100`.

   Without them, the executor holds work as `LEDGER_ACCOUNTS_NOT_OPEN` before anything moves.

   Use `ledger.open_platform_account` as an operator, per the ledger runbook.
5. Activate `CUSTOMER_RESERVATION` for the asset with an approved ceiling (`ledger.capability_activations`).
6. Insert the fee schedule, limits and withdrawal activation (§7).
7. Deploy the withdrawals and chain workers with their logins and secrets.

If any step is missing, quotes return `WITHDRAWALS_NOT_ENABLED` or `WITHDRAWALS_NOT_CONFIGURED`, and the executor holds work with a named reason such as `EXECUTION_NOT_ACTIVATED`.

**Kill switch.** Deactivate the `payments.withdrawal_activations` row (`deactivated_at`, `deactivated_by`, `deactivation_reason`). New quotes stop immediately. Reserved withdrawals then wait or hold at the executor; nothing already submitted is affected. A custody freeze stops one customer's or one network's execution in the same way.

## 7. Fees, limits and revenue

**Fees.** `payments.fee_schedules` has no rows until Finance approves fees. Without a row, every quote fails with `WITHDRAWALS_NOT_CONFIGURED`. Each schedule has:

- a service fee: a flat amount plus basis points, with a minimum and an optional maximum;
- a network fee, in one of two modes:
  - `FIXED`, an amount in minor units;
  - `PROVIDER_ESTIMATE`, OnSwitch's `POST /wallet/fee` USD estimate converted at stablecoin par plus a buffer in basis points, rounded up. The estimate must be under 10 minutes old.

Schedule rules:

- Rows are never edited. To change one, set `retired_at` and insert a replacement with a new `approval_reference`.
- A promotion is a zero-amount schedule with `valid_from` and `valid_until`.

**Limits.** `payments.withdrawal_limits` has no rows until Compliance approves limits. Without them, quotes fail. The rules:

- `PER_TRANSACTION`, `ROLLING_24_HOURS` and `ROLLING_30_DAYS` are required; `MINIMUM` is optional.
- Limits are checked under an exclusive per-customer lock, so two concurrent withdrawals cannot both slip under a rolling limit.
- To change a limit, retire the row and insert a new one.

**Revenue.** The customer pays the quoted total: the amount plus both fees. The recipient receives exactly the amount. Nothing is booked for a failed or cancelled transfer, because the full reservation is released. At settlement (DEC-029):

| Quantity | Where it is |
|---|---|
| Fees charged | The transfer's `network_fee_minor + service_fee_minor` |
| Revenue earned | `4110` (withdrawals), `4100` (internal transfers) |
| Uncollected fees (DEYPAY's, still in customer wallets) | `1170`, per custody instance |
| Provider network expense | `5100` (`actual_network_fee_minor` per transfer) |
| Realized margin | Fees charged − actual cost: the `1170` residue the transfer leaves |
| Collected corporate funds | Treasury `1150`: nothing is posted; no collection route exists |

Custody reconciliation expects the chain to hold backing plus uncollected fees. A network cost above the fees charged is taken from backing and appears as a custody shortfall for operators. Collection is a Batch 2 matter: OnSwitch's documented `developer_fee` covers on-ramp, off-ramp and swap only, and `GET /developer/fees` returned 404 on the owner's live call (see DECISIONS DEC-029).

## 8. Reconciliation and review

Run each check within an operator reconciliation run (`operations.start_reconciliation`). Each finding opens a case:

- `operations.reconcile_withdrawals(run, stale_after)` compares every settled withdrawal with its journal and custody amount, and reports stuck withdrawals:
  - `WITHDRAWAL_OUTCOME_UNKNOWN`, which is CRITICAL;
  - `WITHDRAWAL_UNDER_REVIEW`, which is HIGH.
- `operations.reconcile_custody_balances(run, max_age)` compares the chain balances that the chain lane records for each custodial address with the ledger custody account. The results are SHORTFALL (CRITICAL), SURPLUS, MISSING_EXTERNAL (stale observation) or MISSING_INTERNAL.

**Resolving a held or uncertain withdrawal** (dual control):

1. List the queue with `withdrawals.review_queue(actor)`. It shows withdrawals in review or reconciliation, and any still RESERVED, SUBMITTED or CONFIRMING after an hour.
2. The first operator, holding `WITHDRAWAL_REVIEW_REQUEST`, proposes a resolution with `withdrawals.request_resolution(withdrawal, resolution, provider_reference, evidence_reference, evidence_sha256, reason, actor)`. A reason is always required. Each resolution applies only in a certain state:

   | Resolution | Applies to | Effect once approved |
   |---|---|---|
   | `RESUME` | UNDER_REVIEW, never submitted | Back to RESERVED; the executor re-checks every gate. |
   | `CANCEL` | UNDER_REVIEW, never submitted | CANCELLED; the reservation is released. |
   | `LINK_PROVIDER_REFERENCE` | UNDER_REVIEW or PENDING_RECONCILIATION, submitted, no provider reference | SUBMITTED with the reference found in the OnSwitch wallet history; lookups continue. |
   | `RETURN_TO_RECONCILIATION` | the same states | PENDING_RECONCILIATION; automatic matching continues. |
   | `NOT_EXECUTED` | UNDER_REVIEW or PENDING_RECONCILIATION, submitted | FAILED with the recorded evidence; the reservation is released. |
   | `RECHECK_CHAIN` | UNDER_REVIEW with a hash and a provider reference | Back to CONFIRMING; only final chain evidence settles it. |

3. A **different** operator, holding `WITHDRAWAL_REVIEW_APPROVE`, approves or rejects it with `withdrawals.decide_resolution(resolution, approve, actor)`. A proposer can never decide their own proposal, and a proposal expires after one hour.
4. Never propose `NOT_EXECUTED` for a withdrawal whose transfer might exist on chain. Check the customer's OnSwitch wallet history and the explorer first, and record what you checked as the evidence.

**From the administrative console (Batch 5).**
- *Deposits & payouts → Open review queue* (`/admin/operations/reviews`) lists held deposits, withdrawals and payment-order cases. Proposals and approvals there call the same routines, so the same evidence rules, the one-hour expiry and the different-operator rule apply. Each also needs a recent authenticator confirmation.
- Reconciliation runs are requested under *Reconciliation*. The admin lane runs them when `ADMIN_RECONCILIATION_ENABLED` is set, and their cases are assigned and resolved there with evidence.
- *Emergency controls* stops new withdrawals, transfers or payments in a scope at once without touching anything in flight (DEC-047). Lifting a suspension needs two administrators.

## 9. Customer experience

- **Navigation.** Wallet cards, wallet details, withdrawals and activity use the locally served token/network artwork (sourced from CoinGecko; no visible credit by owner direction). The applicable licence, attribution and issuer-mark permissions remain unverified; see [BLOCKERS.md](BLOCKERS.md). A **Withdraw** action appears only while a network is open for that wallet. **Activity** lists deposits, withdrawals and DEYPAY transfers.
- **Withdrawing.** On `/app/withdraw` the customer:
  1. picks the coin and an open network;
  2. enters an address, format-checked in the browser and fully checked by the server;
  3. sees the exact quote: network fee, DEYPAY fee, total, recipient amount and a live 5-minute countdown;
  4. confirms.

  The submission carries an Idempotency-Key. If the result is uncertain, the retry reuses the same key and proof, so a second withdrawal can never be created.
- **Tracking.** `/app/withdrawals/[id]` shows the stage and progress, the terms and the hash. The explorer link (Polygonscan or Solscan) is built from the hash; provider links are never rendered. Cancel is offered only before submission.
- **Wording.** A withdrawal is "Completed" only after the network has finalised it. Review reasons and compliance details are never shown.
- **Identity verification (Batch 3, DEC-042).** Withdrawals, transfers and payments keep their existing backend gate: the account must be `KYC_APPROVED`, now reachable through Didit verification at `/app/verification`. A refused attempt (`KYC_REQUIRED`) invites the customer to verify. Verification never moves, freezes or forfeits a balance; an unverified customer keeps their funds and can verify later. No new limits were added.

## 10. Verification

- **CI (GitHub Actions `phase-one.yml`).** Rust unit tests, and PostgreSQL suites that include:
  - `--test withdrawals`: lifecycle, concurrency, uncertainty, reconciliation and ledger exactness;
  - `--test provisioning`: custodial wallet creation and recovery against a loopback simulator;
  - custody, deposits, ledger and transfers;
  - the API HTTP case `deypay-api/tests/cases/withdrawal_http.rs`: sessions, exact quote terms, confirmation, idempotent submission, ownership, activity, paging and cancellation.

  It also runs the frontend lint, typecheck, unit tests and the browser suite (including the 360 px overflow checks), and the release job.
- **Sandbox acceptance** (manual dispatch of `onswitch-sandbox.yml`, protected environment):
  - **Default run:** read-only catalog and authentication checks.
  - **With `wallet_lifecycle`:** creates **one empty** sandbox wallet and checks that:
    - the issued key derives the POLYGON address;
    - whether it derives the SOLANA address, which is recorded as evidence;
    - name lookup, export, balance, history and fee estimates work.

  No fund-moving sandbox transfer runs automatically. A sandbox transfer needs the owner's explicit authorization of the environment and the amount. Run it from the withdrawal flow, never from CI.

## 11. Webhooks, deposits and compliance controls

**Provider webhook configuration.**

- OnSwitch signs wallet events with the service key (`x-switch-signature`, HMAC-SHA256 of the raw body). The dedicated `deypay-provider-webhooks` listener receives them at `POST https://<DEYPAY_HOST>/api/v1/webhooks/onswitch`, the only webhook path the ingress forwards.
- Set `ONSWITCH_WALLET_CALLBACK_URL=https://<DEYPAY_HOST>/api/v1/webhooks/onswitch` on the signer. New custodial wallets register this URL at creation.
- The listener needs its own login (`deypay_provider_webhooks`) and its own copy of `ONSWITCH_SERVICE_KEY`.
- A webhook is evidence of an observation only. It never credits, settles or releases anything.

**Deposit processing** (Phase 9 with this branch's chain lane):

1. A verified `receive` webhook becomes an observation and a provisional deposit.
2. The `chain` lane records the transfer's final chain evidence: token contract, recipient, base-unit amount and log or instruction index, at finality.
3. A screening decision is required, by an operator with `DEPOSIT_SCREENING_DECIDE`.
4. The `deposits` worker (`DEPOSIT_CREDITING_ENABLED=true`) credits exactly once under the customer guard. This requires the `CUSTOMER_CREDIT` activation and the custody account `1100` or `1110`, instance `onswitch.<network>`.

A credited deposit that chain evidence later contradicts enters REORG_REVIEW for operators (`DEPOSIT_REVIEW_RESOLVE`).

**Compliance controls.** The following refuse new withdrawals at quote and submission, and hold reserved ones at execution:

- account restrictions and customer status changes, which serialize with spending through the per-customer guard;
- wallet and asset holds;
- KYC status;
- custody freezes, which can be global, per customer, per wallet key, per network or per token. One operator places a freeze; two lift it ([CUSTODY.md](CUSTODY.md) §3).

Compliance reasons are never shown to customers. Limits are configuration, set by Compliance as data (§7).

## 12. Deployment, runtime activation and incident recovery

**Deployment order:**

1. Database scripts (§2).
2. The signer host with its KEK file and root-key registration (§3).
3. The provider worker (catalog check).
4. The webhook listener.
5. The `chain` profile with its dedicated login and approved RPC URLs; leave `CHAIN_OBSERVER_ENABLED=false` until the source is approved.
6. The `withdrawals` profile with its dedicated login and provider key; leave `WITHDRAWAL_EXECUTION_ENABLED=false` until every activation gate is approved.

The single backend supervisor gives each active lane a restricted operating-system identity, database login and allowlisted environment. Provision the dedicated login, record its approvals and configure the lane before including it in DEYPAY_LANES. The webhook process reaches PostgreSQL through its restricted Unix socket. [Runtime](RUNTIME.md)

**Runtime activation** is data, applied by the DBA with approval references, per token and network (§6). Do it in this order:

1. route flags;
2. capability;
3. ledger accounts and activations;
4. fees and limits;
5. withdrawal activation.

**Incident recovery:**

| Situation | Action |
|---|---|
| Suspected service-key or signer compromise | Place a global custody freeze and deactivate every withdrawal activation. Rotate the OnSwitch key with OnSwitch. Review provider wallet histories against `payments.withdrawals`. |
| Executor crash or restart | Nothing to do. Leases expire and work resumes. A transfer already claimed (SUBMITTING) is never sent again; it goes to reconciliation. |
| Provider outage or timeouts | Withdrawals wait or move to PENDING_RECONCILIATION. Automatic matching resumes when OnSwitch answers. Operators resolve leftovers (§8). |
| RPC outage or wrong chain | The chain lane stops recording evidence. Withdrawals stay CONFIRMING and deposits stay unconfirmed. Nothing settles on provider data alone. |
| Custody shortfall finding | Treat it as CRITICAL: freeze the network, then reconcile the provider wallets, chain balances and ledger before resuming. |
| Lost KEK version | Restore it from the offline backup. Without one, the records it wraps cannot be decrypted. Funds stay controllable through OnSwitch's own key export, a residual dependency recorded in BLOCKERS.md. |
| Tampered key ciphertext | Authentication fails and the record needs recovery (custody dual control). Nothing ever decrypts it partially. |

## 12a. Internal transfers, custody parity and deposit recovery (DEC-028)

**Send to a DEYPAY user:**

1. The customer enters an exact username. Core resolves it to a recipient ID.
2. `POST /api/v1/transfers/internal/quotes` with `{recipient_id, asset, amount, network?}` chooses the cheapest eligible route. Both customers must hold a custodial address with the same provider. The quote shows the recipient's username, the network and the fees.
3. The customer confirms at `/api/v1/withdrawals/authorizations/{challenge}/confirm` and submits with `POST /api/v1/withdrawals` and an `Idempotency-Key`.
4. The transfer is a `payments.withdrawals` row with `recipient_user_id`. It is reserved, executed once by OnSwitch from the sender's custodial wallet to the recipient's custodial address, and settled on final chain evidence.
5. The recipient is credited only by the deposit pipeline: a final, screened chain transfer to their address. A completed transfer leaves a `deposits.request_chain_recovery` hint so the chain observer looks promptly. A hint never credits.

**Refusals:**

| Code | Meaning |
|---|---|
| `SELF_TRANSFER_NOT_PERMITTED` | The recipient is the sender. |
| `RECIPIENT_UNAVAILABLE` | The recipient has no eligible custodial address. |
| `INSUFFICIENT_FUNDS` | The custodial holdings on chain are too low. |
| `BALANCES_SYNCING` | No chain observation in the last 30 minutes. |
| `BALANCE_UNDER_REVIEW` | A custody shortfall is open. |

The route also needs activation and fees: `payments.internal_transfer_activations` and an `INTERNAL_TRANSFER` fee schedule, neither seeded. An uncertain submission follows the withdrawal reconciliation path and is never resent automatically. Ledger-only transfers made before this change appear in activity as `LEDGER_TRANSFER`.

**Custody parity:**

- **Chain observation.** The chain verifier records each custodial wallet's on-chain token balance. `withdrawals.evaluate_custody_position` compares it with the customer's ledger total, less in-flight submissions and credits newer than the observation.
- **Shortfall.** A lower balance opens `payments.custody_shortfalls` and an audit event. Spending of that asset is refused while the shortfall is open, and it closes when parity returns. Nothing rewrites the ledger.
- **Provider balances.** Balances from `GET /wallet/{id}/balance` are evidence only. `operations.reconcile_customer_custody` reports open shortfalls and provider-versus-chain differences.
- **Customer view.** `GET /api/v1/wallets/custody-status` reports, per asset and network, the last observation, whether it is current and whether a review is open. The Send page shows the matching notice.

**Missed webhooks:**

- **Withdrawal worker.** It reads each custodial wallet's OnSwitch history through a durable checkpoint (`payments.deposit_history_cursors`). The head page is read every 15 minutes. A full paginated pass runs on the first scan, daily, after an hour without scans, or when a head page is entirely unseen; it reads at most 5 pages per wallet per run and resumes where it stopped. Each page's receipts and the checkpoint advance commit together. Provider failures back off without moving it.
- **Chain lane.** It inspects each hint on the approved RPC source and records every transfer to a DEYPAY address through the normal deposit evidence path (outcomes: RECORDED, NO_TRANSFER, FAILED, NOT_FOUND).

**Readiness.** See [RUNTIME.md](RUNTIME.md#environments-and-the-provider-declaration).

## 13. Known limits and open items

The open items are tracked in [BLOCKERS.md](BLOCKERS.md):

- Wallet-operation fees are held uncollected in customer custody (`1170`) until an approved collection route exists.
- Polygon `finalized` tag support depends on the RPC provider.
- Token artwork sourced from CoinGecko is shipped without a visible credit at the owner's direction (2026-12-09); production distribution remains blocked pending confirmation of the applicable licence, attribution, caching/refresh conditions and issuer-mark permissions.
- The sandbox cannot produce chain evidence.
- Verify live Solana receipts for both stablecoins under the [approved procedure](ONSWITCH-WALLET-RECOVERY.md).
- Notification delivery is unbuilt: outbox events only.
- The software KEK carries residual risk.
- No live transfer has been run.
- Batch 2 bank logos cover 11 of 367 directory entries; the rest show the default icon ([BANK-LOGO-COVERAGE.md](BANK-LOGO-COVERAGE.md)).
- Two OnSwitch institution codes are ambiguous and fail closed until OnSwitch clarifies them (DEC-034).

## 14. NGN payments, conversion and revenue (Batch 2)

Decisions: DEC-030 to DEC-035 in [DECISIONS.md](DECISIONS.md). API: [§27.8](../04-API-SPECIFICATION.md#278-implemented-contract-batch-2-dec-030--pending-owner-review). Migration `202612090002_payments_and_conversion.sql`; code in `deypay-finops::payments`, `deypay-core::payments::orders` and the web app's `/app/{add-money,convert,cash-out,pay-anyone,beneficiaries,orders}` pages.

**Lanes.** Core holds no provider credential.
- Core queues quotes, bank-directory reads and account lookups in `payments.provider_requests`, and waits about 12 s for an answer.
- The withdrawals lane's payment executor answers those requests and initiates orders. It records status from webhooks, polling and paged payment history, and starts each spending order's funding transfer.
- The chain lane verifies funding transfers and revenue receipts on chain.

**Configuration.** The DBA applies `infrastructure/postgres/payments-v1-configuration.psql` with an `approval_reference` (DEC-032).
- It records pricing, the funding cost maximum, the lookup policy and the revenue ledger accounts.
- It also records the revenue wallet and recipients, but only when their identifiers are passed. Development and CI never create or name a real corporate wallet.
- Product activation, limits and the production revenue wallet remain separate owner approvals.

**Bank directory (DEC-034).**
- The directory is refreshed from OnSwitch at most once a day, when a customer first needs it.
- One row is kept per code, exactly as issued. A code returned for several institutions is stored `ambiguous` with all its names, and is excluded from every money path.
- To see the current state:

  ```sql
  SELECT code, name FROM payments.institutions WHERE ambiguous;
  ```

- If OnSwitch corrects the directory, the next refresh clears the flag without manual changes.

**Revenue.**
- **Earned.** A completed payment records the fee: Dr `1180` / Cr `4120` or `4130`.
- **Collected.** Only a chain-confirmed receipt in the revenue wallet, bound to the payment, collects it: Dr `1150` / Cr `1180`.
- **Reports.** `operations.revenue_report`, `operations.revenue_wallet_position` and `operations.reconcile_revenue` under `REVENUE_VIEW`, with `operations.reconcile_payment_orders` for orders.
- **Ambiguous receipts.** A receipt that matches more than one payment is `AMBIGUOUS`, binds to none and is reported as `REVENUE_RECEIPT_AMBIGUOUS` (DEC-035).
- **Not live-verified.** Corporate revenue collection is not live-verified until a real production payment has been completed and reconciled.

**Payment lifecycle (DEC-035).**
- **Finalizing.**
  - A provider-completed on-ramp or conversion is `SETTLING` until the deposit pipeline credits its delivery. That deposit is linked in `settlement_deposit_id`, and only then does the order complete.
  - If no credit arrives, `operations.reconcile_payment_orders` reports `PAYMENT_DELIVERY_NOT_CREDITED`. Check the chain lane and the recovery hints for the provider's hash; never credit by hand.
- **Refunds.** A funded payment the provider fails or reverses opens a `payments.payment_refunds` case. It becomes `OVERDUE` after 72 h, and every reconciliation run reports it as `PAYMENT_REFUND_OPEN`, `_OVERDUE`, `_PARTIAL` or `_MISMATCHED`.
- **Linking a refund deposit.**
  1. Confirm from the provider and the chain that the deposit is the refund.
  2. Record the evidence and its SHA-256.
  3. Propose `LINK_REFUND_DEPOSIT` with `withdrawals.request_payment_resolution`.
  4. A second operator decides it with `withdrawals.decide_payment_resolution`.
  - The deposit pipeline still does the crediting.
- **Under review.** An initiation still unresolved after 12 lookups and 2 hours is `UNDER_REVIEW` (`INITIATION_UNRESOLVED`), with its reservation held. It is still looked up hourly.
  - Resolve it with `NOT_CREATED`, only on provider confirmation, or with `RESUME_LOOKUP`.
  - Never resend it.
- **Late records.** A provider record for a cancelled or expired order is kept in `payments.payment_late_records` and reported as `PAYMENT_LATE_PROVIDER_RECORD`. The order is never funded. Close the record with `CLOSE_LATE_RECORD` once handled.
- **Queue.** `SELECT * FROM withdrawals.payment_review_queue(<operator_id>);` lists everything awaiting an operator.

## 15. Bank logos and branding

**DeyPay logo.**
- **Originals.** `frontend/public/logo1.png` (the "D" mark) and `logo2.png` (the full logo) are the owner's files, kept byte-for-byte.
- **App icon.** `frontend/public/brand/deypay-app-icon.png` (the owner's square icon: white mark on brand purple, 1254 px, kept as supplied) is the source of the favicon, home-screen and link-preview images.
- **Derivatives.** `node frontend/scripts/brand-assets.mjs` (run from `frontend/`) regenerates them. It only trims, scales down and, for the link preview, extends the icon's own edge pixels; it never recolours or reshapes the artwork.
  - From `logo1.png` and `logo2.png`: `public/brand/deypay-mark.png` and `public/brand/deypay-logo.png`.
  - From the app icon: `app/icon.png` (favicon, 96 px), `app/apple-icon.png` (iOS home screen, 180 px), `public/icons/icon-192.png`, `icon-512.png` and `maskable-512.png` (the mark sits inside the maskable safe zone), and `app/opengraph-image.png` / `app/twitter-image.png` (1200 × 630).
- **Install and previews.** `app/manifest.ts` serves `/manifest.webmanifest` (name DeyPay, standalone, start URL `/app`), so Chrome's Add to Home Screen uses the app icon. Next.js attaches the preview images to every page; absolute URLs come from `SITE_ORIGIN` (default `https://deypay.app`).
- **Placements.** `components/brand/logo.tsx` is the only component that places the logo: `Logo` (linked full logo), `BrandLogo` and `LogoMark`. It sets height only, so proportions hold. On dark surfaces it sits on a light tile, because the artwork is dark purple on transparent.
- **Used in:**
  - the landing header, mobile menu and footer;
  - the legal, status and not-found pages;
  - the auth shell;
  - the account sidebar and mobile header;
  - receipts and the app icons.
- **Do not** recolour, stretch, crop the artwork, place it on low-contrast backgrounds, or recreate it as text.

**Receipts.**
- **Frame.** `components/account/receipt-frame.tsx` frames every receipt: deposit, withdrawal, internal transfer, on-ramp, conversion, off-ramp and Pay Anyone.
- **Header and watermark.** The full logo heads the receipt. The unaltered mark sits beneath the details as a watermark at 5 % opacity (6 % when printed); it is decorative (`aria-hidden`) and never covers text.
- **Printing.** The print action hides the app chrome.
- **Bank logo.** Beneficiary rows and on-ramp instructions show the bank logo beside the provider's bank name and masked account.
- **Data.** Everything on a receipt comes from the API. Nothing is invented.

**Bank logos.**
- **Resolution.** `frontend/lib/bank-logos.ts` resolves `public/banks/<country>/<code>.<ext>` only when two things match what the provider returned:
  - the exact institution code, as a string;
  - the institution name recorded with the asset. Unicode form, case and spacing are ignored; nothing else is.
- **Fallback.** Anything else shows `public/banks/default.svg` (Lucide `landmark`, ISC). If that fails too, an inline icon is drawn, so a broken image never shows.
- **Independent of money.** Logos never affect routing, lookup, verification or payment. A missing logo never blocks anything, and a logo is never evidence of verification.
- **Component.** `components/ui/bank-logo.tsx` renders in a fixed rounded square (white behind a logo, paper behind the default icon), so there is no layout shift. It is used in:
  - the bank picker;
  - the verification result;
  - saved accounts;
  - the Cash Out and Pay Anyone choosers;
  - the confirmation step;
  - receipts and on-ramp instructions.
- **Adding a logo:**
  1. Take the institution's own logo or site icon from its official website or brand page. Never use unofficial collections, generated art or paid services. Prefer a square SVG, otherwise a transparent PNG of at least 180 px.
  2. Check that the code and name match the current OnSwitch directory exactly.
  3. Save the file as `frontend/public/banks/ng/<code>.<ext>`, keeping every leading zero.
  4. Add a manifest entry with `ext`, `institution` (the provider's name), `source` (the URL) and `terms`.
  5. Run `node --test frontend/tests/bank-logos.test.mjs`. It checks file presence, unlisted files, SVG safety, and that each manifest name matches the directory snapshot. Refresh the snapshot and [BANK-LOGO-COVERAGE.md](BANK-LOGO-COVERAGE.md) when OnSwitch's directory changes.
- **Never add a logo for an ambiguous code.**

**Account verification in the UI.**
- The lookup starts on its own once a bank and ten digits are present, and a changed bank or number starts a new one.
- An answer for an older entry is discarded, and answers already verified in the same form are reused.
- The holder name cannot be edited, and nothing unverified can be saved or paid.
- Cash Out lists only `self` accounts, and Pay Anyone lists all verified accounts.

## Corporate reads · DEC-056

- Verification runs every 12 hours, balances every 10 minutes and history every 5 minutes after success. Balances and history require VERIFIED. Recipient freshness remains enforced independently.
- A two-minute lease renews on intermediate pages. Another worker can recover expired claims. Late results are discarded. Restarts retain attempts, successes, failures and retry deadlines. Transient retry starts at 60 seconds, doubles to a one-hour base and adds less than 20% jitter. Restrictions and unsupported operations use a one-day base. Other failures including mismatch use six hours. Retry-After can extend delays. Success clears failure and retry state.
- History reads at most three pages of 100 per lease. Read page 1, revisit the last full checkpoint (initially page 2) and read its successor. The first three passes of a long traversal request 1/2/3, 1/3/4 and 1/4/5. A third full page persists the checkpoint with receipt inserts, releases the lease and schedules another pass in five minutes (SCANNING). Failures retain progress and respect backoff. A short or empty page records an observed end and resets the checkpoint. Future passes sweep again. Never certify coverage based on page numbers. Ordering and concurrent changes can hide records, particularly under sustained growth. Reconcile gaps against authoritative statements.
- BALANCE_INCOMPLETE means the current read did not produce one usable observation per active recipient. In production expect USDC and USDT on Polygon and Solana. Valid lines remain visible. A missing older observation is stale immediately, an unseen route is unavailable and an explicit zero remains zero. Only complete reads advance wallet-wide success. Backoff starts at 60 seconds.
- The withdrawal executor can discover work, claim and finish. The three record helpers (wallet, balances, receipts) are private to the database owner boundary. Each page requires the active token and expected sequence. Configuration and independent chain verification keep their existing roles.
- After access changes, Finance may schedule one failed read in Treasury & revenue. Supply a change reference as the reason. Wait at least five minutes after the attempt, respect Retry-After and use recent MFA. Otherwise allow automatic recovery. Never edit timestamps, replay payments, re-register recipients or post against an observed balance.

## Customer quotes and notifications · DEC-057

- `bash scripts/production.sh monitor` prints `quotes last 15 min: …` (counts, p95 queue wait, p95 provider time, never-claimed, causes, current provider pause) and `notifications last 24 h: …` (p50/p95/max event to notification, queued, parked). Both are read-only (`infrastructure/production/quote-health.psql`, `notification-health.psql`).
- Reading the quote line and the `payment_provider_read_failed` log, and what to do for each cause, is in the [HarmonWeb runbook](../deployment/HARMONWEB-PRODUCTION.md#customer-experience-refinement-rollout-dec-057). Do not add cooldowns, raise limits, change credentials or buy a provider plan from an operator console; `SUBSCRIPTION` and `NOT_PERMITTED` are owner matters with OnSwitch.
- A provider pause (`retry_at`) clears by itself at the provider's deadline. There is no manual override, by design.
- Parked notification events (five failed projections) stay visible in the `notifications` line; investigate the API log before any change. No customer funds depend on projection.

## 16. Automatic recovery and rechecks · DEC-062

- **Recovering withdrawals.** A withdrawal with a recoverable reason (`withdrawals.recoverable_reason`) is investigated by the workers on its own back-off. The console marks it "Recovering automatically", with the next check and the last failure code. After 24 hours it is shown first as escalated; investigate with the provider, and the workers keep checking meanwhile.
- **Check now.** One operator with `PROVIDER_OPERATIONS_RECOVER` may bring the next check forward with a reason. It is audited and allowed at most once a minute per withdrawal. It never sends, settles or releases anything.
- **Exceptional corrections.** CANCEL, RESUME, LINK_PROVIDER_REFERENCE and NOT_EXECUTED keep dual control and are for cases the evidence cannot settle automatically.
- **Diagnostics.** `infrastructure/postgres/diagnostics/dec-062-transaction-diagnostic.psql` (read-only, by public reference) shows the transaction, order, withdrawals, recovery state, hash candidates, provider evidence digests, reservation, fees, refunds, late records, open resolutions and the audit trail. Incident procedure: [AUTONOMOUS-EXECUTION.md §7](AUTONOMOUS-EXECUTION.md#7-incident-dp-03a336c500fcf1d8-provider_hash_invalid--funding_under_review).
- **Screening is unchanged.** Deposits still need an operator's screening decision (BLOCKERS).
