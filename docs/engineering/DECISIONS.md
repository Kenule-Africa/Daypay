# Engineering decisions

## Autonomous financial execution, settlement and recovery · DEC-062 · 2026-12-17

Owner assignment "DEYPAY — Autonomous Financial Execution, Settlement and Recovery", on `feat/claude-dec-062-autonomous-financial-execution` (PR #58) from `main` at `929e47c`. Migration `202612190001_autonomous_financial_execution.sql` (new, undeployed). Full findings register, coverage matrix, state diagrams and acceptance checklist: [AUTONOMOUS-EXECUTION.md](AUTONOMOUS-EXECUTION.md).

### DEC-062 — Technical uncertainty is recovered automatically; only exceptional corrections need two people

1. **Policy.** No ordinary authorized transaction waits for routine administrative approval. A technical uncertainty (malformed or changed provider hash, reference not yet visible, unresolved submission, chain transaction not visible, provider or RPC outage) keeps the transaction in automatic investigation on a durable, jittered back-off. It is never treated as a compliance event.
2. **Recoverable reasons.** `withdrawals.recoverable_reason`: `PROVIDER_HASH_INVALID`, `PROVIDER_HASH_CHANGED`, `PROVIDER_REFERENCE_UNKNOWN`, `SUBMISSION_UNRESOLVED`, `AMBIGUOUS_PROVIDER_HISTORY`, `TRANSFER_EVIDENCE_MISMATCH`, `CHAIN_TRANSACTION_MISSING`, `PROVIDER_CHAIN_CONTRADICTION`, `CHAIN_TRANSFER_MISMATCH`. Withdrawals with these reasons are looked up (with a provider reference) or reconciled (without) again and are never resubmitted. After 24 hours they are escalated (`escalated_at`, audited), and investigation continues. `CHAIN_TRANSFER_IS_A_DEPOSIT` stays with a person.
3. **Provisional and authoritative hashes.** Provider hashes are kept only in canonical form as candidates (`payments.withdrawal_hash_candidates`, immutable, source SUBMISSION/LOOKUP/LEGACY with the evidence digest). The hash under chain verification may move between recorded candidates only before settlement. Only the chain-confirmed transfer settles. Malformed hashes stay in the raw provider evidence.
4. **Evidence of non-execution.** Funds are released only on an answered provider failure with no transaction at all, a failed chain transaction, or an explicit refusal confirmed by a complete history read. The Rust reconciler reports completeness; the earlier three-argument form counts as incomplete. Undated history records are never associated with a submission.
5. **Durable back-off.** `withdrawals.record_work_failure` (executor: LOOKUP, RECONCILE; verifier: CHAIN) records the failure and defers the row 30 s to 30 min with jitter, so one failing transfer never starves the others.
6. **Payment orders.** An order follows its funding transfer: recovering funding keeps it `FUNDING` (`FUNDING_RECOVERING`). Cancelled funding fails it and the fee is `NOT_EARNED`. Funding that executes after the order ended opens the refund case from provider evidence. Orders held as `FUNDING_UNDER_REVIEW`, `PROVIDER_RECORD_MISSING` or `PROVIDER_STATE_UNEXPECTED` are followed again and resume under their original terms (`resume_status`). Provider lookups while funding are evidence only. `SETTLING` orders adopt a late canonical delivery hash once, queue chain recovery and settle only on exactly one credited deposit (otherwise `DELIVERY_AMBIGUOUS`). Late provider records are kept per status and hash.
7. **Settlement integrity.** Provider-stated fee recipients are compared with `wallets.canonical_address` (EVM lower-case, Solana exact).
8. **Administration.** One operator with `PROVIDER_OPERATIONS_RECOVER` may request a fresh check of a recovering withdrawal (`admin.request_withdrawal_recheck`, audited, one a minute per withdrawal and thirty a minute in all). Payment rechecks cover every followed order. Dual control is unchanged for CANCEL, RESUME, LINK_PROVIDER_REFERENCE, NOT_EXECUTED and every payment resolution.
9. **Customer stages.** Withdrawals show `processing`, `confirming` (awaiting network confirmation), `recovering`, `delayed` (recovering for more than an hour or escalated), `under_review` (a genuine hold only), `completed`, `failed` or `cancelled`. Success is never shown before settlement.
10. **Not changed.** Deposit screening stays manual (no approved AML provider or automated policy, BLOCKERS). Ledger functions, pricing, limits, routes, providers, topology and on-ramp deactivation are unchanged.

## External deposit reliability, asset pages and unified wallet actions · DEC-061 · 2026-12-16

Owner assignments "External Deposit Reliability, Real-Time Wallet Experience and Transaction Interface Improvements" and "Unified Wallet Actions and Seamless Payment Experience", on `feat/claude-dec-059-payment-confirmation` (PR #57) with DEC-059 and DEC-060, plus the follow-up "PR #57 — Complete Outstanding Implementation and Final Verification". Migrations `202612180004` and `202612180005` (new, not deployed). The transaction from the incident was already recovered and is not touched.

### DEC-061 — Read provider amounts exactly; when they cannot be read, ask the chain

1. **Root cause (observed).** An OnSwitch Solana USDC `receive` webhook carried `"amount": 1.010247` with `"decimals": 6`, a token-unit decimal, while `webhook.md` documents base-unit integers (`"amount": 100000000`). The adapter accepted only integers and digit strings, so the authenticated event was stored as UNRECOGNIZED and created no deposit observation.
2. **Exact reading.** The amount is read from its exact JSON text (number or string; decimal or exponent notation), never through a binary float. A plain integer stays base units, as documented. A value with a non-zero fractional part is token units and is scaled exactly by `decimals` (1.010247 → 1010247). More fractional digits than the token has are never rounded. A whole number written as a decimal or with an exponent (`100.0`, `1e8`) is ambiguous. The identity uses base units, so the same transfer in either notation is one event.
3. **Chain first: a provider amount never becomes a deposit.** A plain integer (`100`) can mean 100 base units or 100 tokens, so no provider amount, readable or not, creates a provisional deposit. Every authenticated OnSwitch `receive` is a WALLET_RECEIVE that carries a `recovery` hint (network, transaction, recipient) and the reported amount only as operator evidence with its reading (`TOKEN_UNITS`, `UNIT_AMBIGUOUS` or an issue code). `deposits.record_provider_observation` queues the hint through `deposits.request_chain_recovery` (source `PROVIDER_WEBHOOK`); the chain observer inspects the transaction at finality and records each transfer with the chain's own amount (`payments.deposits` keeps the per-transfer identity, so two transfers in one transaction are two deposits, each recorded once). Outcomes are `DEPOSIT_RECOVERY_QUEUED`, `_KNOWN`, `_INVALID` or `_UNMAPPED`. A credit still needs finality, compliance clearance and the ledger's once-only credit key. Other hint sources are `CHAIN_DISCOVERY` (§8) and `OPERATOR` (§9); a given-up inspection is repeated on a new hint.
4. **Unrecognized bodies.** They keep a fixed reason code (`NOT_JSON`, `UNKNOWN_SHAPE`, `PAYMENT_FIELDS_INVALID`, `WALLET_ID_INVALID`, `TX_HASH_INVALID`, `ASSET_INVALID`, …) and the top-level field names, never values, beside the payload digest. Raw payloads are not stored (see BLOCKERS).
5. **Per-asset history.** `GET /api/v1/activity?asset=<symbol>` filters before the page limit through a new ten-argument `withdrawals.customer_activity_page`. The deployed nine-argument function is unchanged for running releases.
6. **Asset page.** `/app/wallets/{id}` (previously a redirect) is the asset page. It shows the exact balance, the USD value at one dollar per stablecoin, the naira display estimate, the reserved amount, the networks (one balance across all of them), the visibility toggle, the five actions with the asset preselected, and the asset's own history. Market charts are deferred by the owner and not shown. In their place the page shows the stablecoin's naira cash-out rate the API last read from OnSwitch (`GET /rates`, refreshed every five minutes, hidden when older than ten minutes), re-read every minute while visible, and says plainly when it is unavailable. No price movement or market statistic is shown.
7. **Wallet home.** Quick actions are Deposit | Send | Cash Out | Convert | Pay. Receive moved under Deposit ("From a DeyPay User"). Bank payments left Send (now DeyPay user or external wallet only) and are reached through Pay and Cash Out. Home amounts in USD and stablecoins are cut to three decimals, never rounded up, and a tiny non-zero balance shows as `<0.001`. The naira estimate keeps two decimals. This is presentation only: asset pages and receipts show exact amounts. The username has a copy button on the receive page and the profile.
8. **Independent discovery.** The `chain` lane scans every custodial deposit address from the chain itself: Polygon `eth_getLogs` for ERC-20 `Transfer` to the address over finalized ranges; Solana `getTokenAccountsByOwner` and `getSignaturesForAddress` at finalized commitment. Durable cursors (`payments.deposit_discovery_cursors`) advance only together with the hints they record; rate-limited or failing nodes back off per cursor. Discovery never records an amount: each transaction becomes a `CHAIN_DISCOVERY` hint for the observer's inspection (§3). Settings: `CHAIN_DEPOSIT_DISCOVERY_*` (RUNTIME.md).
9. **Wallet-history entitlement and operator recovery.** OnSwitch's plan refusal (HTTP 400 "API access is unavailable on the Free plan") pauses every wallet's history scan account-wide, with one probe every six hours; a recorded page lifts the pause. An administrator with `PROVIDER_OPERATIONS_RECOVER` and a fresh MFA step-up can queue one chain inspection of a transaction to a DEYPAY deposit address (`admin.request_deposit_recovery`) or move the paused check to now (`admin.recheck_deposit_history`, through `deposits.request_history_recheck` so the admin owner writes no payments table). Both are audited and neither records an amount or credits.
10. **Alerts.** `admin.alert_sources()` adds the history pause, failing discovery, stuck or given-up inspections, webhooks under review, verified webhooks without evidence (24 h) and evidence failures (last hour, critical), routed by the DEC-060 mechanism.
11. **Real-time sync.** Triggers signal `deypay_customer_sync` with the customer's id when a transaction, an in-app notification or an incoming internal transfer is recorded or changes. PostgreSQL delivers it only after commit, so nothing is announced before the ledger posting is durable. One `LISTEN` connection per API process fans it out to `GET /api/v1/events` (server-sent events, no data in the event, 5-minute streams, keep-alive, a resync event on reconnect, lag or a lost listener). The app re-reads through its authenticated endpoints; hidden tabs close their stream and a refused stream falls back to 30-second re-reads. Balances are never raised in the browser ahead of the ledger.
12. **Deposit notices.** The existing projection (`withdrawals.project_event` on the committed `DEPOSIT_CREDITED` outbox event) writes the in-app notice and one branded email (amount, asset, network, reference, a link to `/app/deposits/{id}`). A `BEFORE INSERT` trigger (`withdrawals.one_notice_per_deposit`) keeps one notice per deposit even if the event is republished or the deposit is recovered again. Email retries run on the mailer's own lane and never touch the credit.
13. **Encrypted webhook evidence.** See §DEC-061-E below.
14. **Pay and receipts.** Pay reuses PAY_ANYONE; the amount is entered in naira by default with a switch to the stablecoin. A new recipient is verified through the existing beneficiary API; whether it is kept for next time is recorded by the server (item 17). Receipts for all seven types show a copyable DEYPAY reference and, where the network has a verified explorer and the hash matches its pattern, an explorer link; only completed records are labelled as proof.

15. **Regulatory disclosure (owner assignment, wording supplied by the owner).** One source, `frontend/lib/regulatory-disclosure.ts`, renders in exactly two places: the public website footer, below the footer navigation and above the copyright, at 11 px (smaller than the footer's 14 px links and 12 px copyright, in the footer's readable ink colour); and the customer app at Profile → Legal → Regulatory Disclosure (`/app/profile/regulatory-disclosure`, signed-in). No other placement, banner, pop-up or registration notice. Terms of Service and the Privacy Notice are unchanged.
16. **Pay sequence (final review).** Pay → amount (naira by default, or the stablecoin) → saved recipient or new bank details → bank name check → authoritative quote → Review → PIN → Processing → receipt. No quote is requested before a recipient is chosen: the quote body is empty until then and any earlier quote is dropped, so nothing executable is shown early. The amount entered first is kept while the recipient is chosen or changed. Cash Out is unchanged (its own account first, then the amount).
17. **One-time recipients are enforced by the server.** `payments.bank_beneficiaries.saved` (migration `202612180006`, default true for every existing row). `POST /api/v1/beneficiaries` takes an optional `save` (default true). With `save: false` the verified account is stored, audited as `BENEFICIARY_VERIFIED_FOR_PAYMENT`, usable for quotes and orders by id, and never listed or returned by `GET` as a saved account; quotes and orders keep their own copy of the verified details for history and reconciliation. Verifying a saved account again never unsaves it; asking to keep an unsaved one saves the same row. The client no longer deletes anything, so an abandoned, refreshed, failed or completed payment leaves no unintended saved beneficiary.
18. **NIP session reference.** The OnSwitch payout record's `meta.session_id` is accepted only as 12–64 ASCII digits and persisted on the order by the withdrawal executor (`withdrawals.record_bank_session`) together with the SHA-256 of the provider record it came from, when the executor's authoritative status lookup returns it. It is written once: a later different value is refused, audited `PAYMENT_BANK_SESSION_MISMATCH` and logged without the value; it never fails the status update. Order detail returns `bank_session_id` (null when the provider has not reported one); Pay and Cash Out receipts show it as "Bank session ID". Older orders stay null; nothing is derived or fabricated.
19. **Sync catch-up.** The stream's `ready` event (sent after the server subscribes) triggers a re-read of the page's data, and so does reopening the stream after fallback polling. A deposit committed after the page rendered but before the subscription is therefore shown without a refresh (web regression test). Reconnects still use `Last-Event-ID`.
20. **Solana first deposits.** Each Solana owner address also has its own signature cursor. A first deposit creates the associated token account in a transaction that names the owner, so the owner cursor sees it, records a `CHAIN_DISCOVERY` hint for the observer, and forces the token-account list to be read again on the next pass; the new token account then gets its own cursor. Without a new transaction, token accounts are re-listed every `CHAIN_DEPOSIT_DISCOVERY_ACCOUNT_REFRESH_SECONDS` (60–86 400, default 900, was a fixed hour). Expected latency for a first deposit without a webhook is about two discovery intervals plus finality; checkpoints and the once-only credit are unchanged.

### DEC-061-E — Raw webhook bodies are kept sealed, never in plaintext

1. **What.** For every authenticated webhook the listener seals the exact received bytes with AES-256-GCM (96-bit random nonce, 128-bit tag) under the active key and stores them in `integrations.webhook_evidence` in the same transaction as the webhook record. The associated data binds the format, the deployment environment (`APP_ENV`), key version, key reference, provider and the SHA-256 of the plaintext. The signature is verified against the original body before sealing.
2. **Keys.** `WEBHOOK_EVIDENCE_KEYS=vN:<64 hex>,…`, newest first, independent of custody, KYC, authentication and MFA keys. The supervisor writes mode-0400 files: the webhook listener (uid 10103) receives only the active key; the admin process (uid 10115) receives the whole set. No database role can read a key; the database stores only the version and a non-reversible key reference (`aes256gcm:` + 8 bytes of SHA-256).
3. **Integrity.** PostgreSQL checks `sha256(sealed) = sealed_sha256` and the length; rows cannot be deleted or changed except by nulling the sealed bytes (controlled deletion). Opening checks the tag and the plaintext digest; a failure is `EVIDENCE_UNREADABLE`, never a guess.
4. **No plaintext fallback.** Without a key the webhook is still processed and recorded (digest only) and `WEBHOOK_EVIDENCE_MISSING` alerts. A sealing or storage failure refuses the delivery with 503 so the provider redelivers, and records a failure row that raises `WEBHOOK_EVIDENCE_FAILED` (critical). Bodies are never logged.
5. **Rotation.** `production.sh webhook-evidence-key rotate` prepends a new version; older versions stay in the set and stay readable by the admin process.
6. **Inspection.** `WEBHOOK_EVIDENCE_VIEW` (FINANCE_OPERATIONS, SECURITY_OPERATIONS) with a fresh MFA step-up opens one body; the database audits `WEBHOOK_EVIDENCE_OPENED` before returning the sealed record; integrity is checked on the full plaintext, then the response carries a redacted JSON view (names, bank, identity and document numbers, contact details, birth dates and secrets masked by field name; a non-JSON body is withheld) and is `private, no-store`. Nothing is replayed from evidence: recovery stays the existing idempotent chain-inspection pipeline.
7. **Retention.** `WEBHOOK_EVIDENCE_MANAGE` (SECURITY_OPERATIONS) holds, releases and deletes with a reason; held evidence cannot be deleted. Retention is unset by default (kept indefinitely) until the owner sets 30–3650 days; then the admin alert run expires unheld evidence older than that, 500 at a time, audited. **Owner confirmation requested:** the two permission assignments and the unset default.
8. **Verification (final review).** Checked in code and tests: environment and record binding (AAD above; the webhook row id is not in it because the row is created by the same call, so the body digest, also stored on the row, is the binding); least privilege (listener: active key only and an insert function; admin: all versions; no database role reads keys or opens evidence; the admin owner writes no evidence table); audited opening, holds, release, deletion and retention changes; field redaction in the open response; rotation (old versions stay readable by the admin process only); database dumps contain only ciphertext and are themselves CMS AES-256-GCM encrypted by `production.sh backup`, and keys are backed up separately with `keys-backup`; retention expiry runs in the admin alert run once the owner sets a period. Limitations are in BLOCKERS.

## Administrative notifications, alerts and health reports · DEC-060 · 2026-12-16

Owner assignment "Admin Notifications, Operational Alerts and Weekly Health Reports", on `feat/claude-dec-059-payment-confirmation` (PR #57) with DEC-059. Migration `202612180003` (new, not deployed).

### DEC-060 — One database-driven alert mechanism, routed by permission, delivered through the existing mailer

1. **Source of truth.** `admin.alert_sources()` derives what needs a person from the authoritative tables the console already reads: KYC reviews and failures, support tickets and replies, payment disputes, refunds, held or delayed payments, withdrawal and deposit reviews, risk cases, approvals, ledger corrections, access reviews, reconciliation cases, custody shortfalls, emergency suspensions, service notices, provider and webhook failure bursts, dead-lettered jobs, stalled status checks, the customer email queue, parked notification events, administrator security events and locked accounts. No parallel event bus and no application-side duplicate.
2. **Deduplication and lifecycle.** One `admin.alerts` row per stable key (`dedup_key`). A repeated observation updates the row and never fans out again. Items (a review, a ticket) resolve as soon as they leave the source; conditions (an outage, a backlog) resolve after ten clear minutes and announce their recovery to whoever was told they began (emailed only when the alert was critical). A condition that returns more than 30 minutes after resolving opens a new generation.
3. **Run.** `admin.run_alerts` runs in the `deypay-admin` process (gateway role, `ADMIN_ALERTS_ENABLED`, default every 60 s, 15–600 s), one transaction per run under an advisory lock, recording a heartbeat in `admin.alert_runs`. No temporary tables (production grants no TEMPORARY). The first run is a baseline: what is already open is recorded in-app only, so deploying this sends no backlog of email.
4. **Routing.** By permission, not by role name: every active administrator holding the alert's permission (for example `KYC_REVIEW_DECIDE`, `SUPPORT_CASE_RESPOND`, `DEPOSIT_REVIEW_RESOLVE`, `PROVIDER_OPERATIONS_VIEW`, `ADMIN_SESSION_CONTROL`). Critical alerts also reach the OVERSIGHT list (default: `ADMIN_ROLE_MANAGE` holders; there is no SUPER_ADMIN role). An approval never alerts its requester. Action items open longer than the escalation time (default 120 min) become one OVERDUE_ACTIONS alert for the ESCALATION list (default: oversight).
5. **Priorities.** CRITICAL, ACTION, INFO, plus REPORT for scheduled reports. Security events are tiered: refused MFA replays and administrators created outside the console are critical; lockouts, recovery-code use, factor replacement and suspensions need action; routine account events are informational.
6. **Email.** One `admin.notification_emails` row per emailed notification, claimed by the existing notification mailer on its own lane (`admin_alert_email`) through `withdrawals.claim_admin_emails` / `finish_admin_email`: the customer queue's lease, retry, provider idempotency key, uncertainty and expiry rules, sent through the existing Brevo adapter. Critical emails first. Rows are skipped, not sent, when the administrator is no longer active, has lost the permission, or the item was already handled. The mailer cannot read admin tables. Emails need `NOTIFICATION_ADMIN_BASE_URL`; without it the queue is kept and a warning is logged.
7. **Content.** Branded template (`deypay-shared::notifications::admin`), subject `[DeyPay Admin] …`, one button to a console path (`/admin/...` only), a reference and counts. Never identity documents, passwords, PINs, keys, full bank details or customer names. Nothing can be approved or executed from an email; links need the normal administrator session and MFA.
8. **Preferences and flood control.** Critical alerts and SECURITY, SYSTEM and CUSTODY categories are always emailed and cannot be muted (enforced in PostgreSQL). Administrators may mute other categories, choose informational email and opt out of the daily summary. Non-critical email is capped per administrator per hour (default 20); beyond it notifications stay in-app.
9. **Reports.** Weekly health report (default Monday 09:00 Africa/Lagos) and daily outstanding-action summary (default 08:00), configurable, once per period (`period_key`), recovered after a missed run (3 days weekly, 12 hours daily). The daily summary is sent only to administrators with outstanding items, never empty. The weekly report goes to the WEEKLY_REPORT list, else to `CONFIGURATION_VIEW` holders.
10. **Evidence only.** Health is HEALTHY, DEGRADED, CRITICAL or UNKNOWN from recorded evidence. API availability, blockchain RPC, backups and the TLS certificate are reported UNKNOWN because the database keeps no probes for them; monitoring coverage comes from the alert-run heartbeat; overall status is UNKNOWN when monitoring covered less than half the period. No uptime percentage, revenue or volume figure is invented.
11. **Limitation, stated plainly.** Internal monitoring cannot detect a complete outage of the server, the database or the admin process itself: a stopped run cannot alert about itself. The console shows a stale heartbeat as a warning, and the host `production.sh monitor` cron remains; an independent external uptime monitor is recommended (BLOCKERS).
12. **Settings.** Organisation settings and recipient lists need `ADMIN_ROLE_MANAGE` with recent MFA and a reason, and are audited with before/after values. Personal preferences are audited too.

## Payment confirmation, held on-ramps, capabilities and service notices · DEC-059 · 2026-12-16

Owner assignments "Financial reliability / payment confirmation" and "Internal transfers and provider outage management", on `feat/claude-dec-059-payment-confirmation` (PR #57). Migrations `202612180001` and `202612180002` (new, not deployed).

### DEC-059 — The customer's report is not evidence; settlement still needs the provider and the chain

1. **Observed (first live on-ramp, 2026-12-16).** OnSwitch answered `POST /payment/confirm` with PROCESSING and later reported AWAITING_DEPOSIT again; no payment callback had been registered; an earlier release showed "payment received" on the provider's word alone.
2. **Declaration.** "I've made the payment" (`POST /api/v1/onramp/orders/{id}/payment-declaration`, idempotent per order) records the customer's report apart from settlement evidence and queues one leased provider confirmation request. A request whose lease runs out becomes UNCERTAIN and is never sent again. Whatever the answer, the order is looked up at once; an acknowledgement, even PROCESSING, never credits anything.
3. **Adaptive lookups.** Fastest while a declaration is fresh (10 s, then 30 s, 60 s), backing off for held and expired orders, with jitter; never faster than every ten seconds per order, still bounded by the executor's batch and the provider's rate-limit pause.
4. **Held, not expired.** An on-ramp stays awaiting payment while the provider says PROCESSING; a declared payment whose instructions lapse is held for investigation instead of expiring.
5. **Issue reports.** `POST /api/v1/onramp/orders/{id}/issues` (Idempotency-Key) opens a high-priority DEPOSIT_NOT_RECEIVED support case linked to the order with only: time sent, amount, sending bank, optional bank reference and session ID, and a note. Never banking passwords, card details, PINs or codes. Receipt uploads are not supported (BLOCKERS).
6. **Operators.** Investigation view, audited rechecks (at most one a minute per order, thirty a minute in all, executed by the executor's schedule) and payment indicators in the console.
7. **Callback.** `ONSWITCH_PAYMENT_CALLBACK_URL` is sent as `callback_url` with every payment initiation (HTTPS only in production).
8. **Capabilities.** `withdrawals.customer_capabilities` reports what a customer can start per stablecoin and product from the same controls the initiations enforce (route, product activation, provider catalogue, custodial address, suspension). Internal transfers are reported from their real activation; the legacy ledger-only `NoApprovedPolicy` path stays closed. Reading fails closed.
9. **Service notices.** Customer-facing notices attach to the emergency suspension. A notice never suspends or restores anything; new orders are refused by the suspension, and only the dual-approved EMERGENCY_RESTORE lifts it, ends its notices and tells affected customers. A provider answering again restores nothing; ONRAMP is not reactivated automatically.
10. **Receipts and history (frontend).** Simpler receipts shareable as PNG or PDF (generated in the browser), one deposit entry point, lighter history filters.

## Pricing, live readiness, provider limits and branded loading · DEC-058 · 2026-12-16

Owner-directed on `feat/claude-customer-experience-refinement` (PR #56), on top of DEC-057. Migrations: `202612160002` (DEC-057, not deployed, amended here) and the new `202612170001`. Production runs `202612150002`; `202612160001` (DEC-056) is deployed and untouched.

Evidence levels used below: **observed** (production on 2026-12-16, reported by the owner), **documented** (OnSwitch documentation in `docs/providers/Switch-Docs`), **confirmed by owner**, **assumed** (stated as such), **unverified** (not yet seen in production).

### DEC-058 — Fee evidence, conversion fee, provider bands, admin pricing view, loading and authentication

1. **Pricing.** 0.5 % (50 bps) on on-ramp, off-ramp and Pay Anyone, as in production. Internal transfers and withdrawals keep a zero DEYPAY fee; there is no flat, minimum or hidden fee.
   - Conversion may now carry a fee: `202612170001` removes the `CONVERSION = 0` check on `payments.pricing_policies` and admits `CONVERSION` in `payments.developer_fees`. The policy in force stays 0 bps until the owner runs `infrastructure/postgres/pricing-change.psql` (`operation_type=CONVERSION expected_bps=0 developer_fee_bps=50`). Nothing in this branch changes production pricing.
   - Pricing changes are versioned retire-and-insert rows with an approval reference, run by the database administrator; no deploy or restart. A quote already accepted keeps its `pricing_policy_id`; an unaccepted quote on a retired policy is refused as expired.
   - Owner confirmation (2026-12-16): OnSwitch collects developer fees on swaps with the same mechanism as on-ramp and off-ramp, to the existing verified corporate recipients. No separate fee transfer, no hold-and-sweep.
2. **Why fee-bearing fiat quotes failed (observed).** OnSwitch fiat quotes requested with `developer_fee` price the fee into `rate` and the amounts (on-ramp 1511.51 without, 1519.06 with; off-ramp 1495.50 without, 1488.00 with) but return no fee field: the keys were `expiry, settlement, channel, rate, source, destination`. `payment_quote_result` required a stated fee and raised PY016 on every such quote.
   - Now a stated fee is checked as before (`PROVIDER_QUOTED`). A missing fee is accepted as the policy's expected fee, marked `POLICY_ESTIMATE` (`payment_quotes.developer_fee_evidence`), shown to the customer as "About …, included in the amounts above", and never added to the total a second time.
   - The binding check moves to initiation (`withdrawals.apply_initiation`): the initiation record must state the fee (`developer_fee.amount`), above zero, in the fee asset, to DEYPAY's recipient, and at most the quoted fee (the estimate's ceiling, 2 % plus one minor unit, for an estimate). Otherwise the order is cancelled before funding and before any on-ramp instructions, with its own reason (`PROVIDER_FEE_UNDISCLOSED`, `_NOT_APPLIED`, `_EXCEEDS_AUTHORIZED`, `_ASSET_MISMATCH`, `_RECIPIENT_MISMATCH`). The confirmed fee is kept (`developer_fees.confirmed_minor`, `confirmed_at`, `evidence = PROVIDER_INITIATION`) and completion compares the reported fee with it.
   - **Unverified:** that the production initiation record states `developer_fee`. It is documented; if production omits it, every fee-bearing order is cancelled unfunded (fail-closed) and the first live transaction will show it. See BLOCKERS.
3. **Conversion fee.** The swap quote request has no developer-fee field (documented), so it is quoted without one. With a fee policy, DEYPAY lowers the receivable amount by the fee ceiling at the swap's own rate, or for an exact output raises the amount to pay by it; the customer authorizes those figures. The swap initiation carries `developer_fee` and `developer_recipient`; its `fee` summary (documented: `total`, `platform`, `developer`, in the source asset) supplies the confirmed fee. An initiation that would deliver less than the quoted receivable amount is cancelled unfunded (`PROVIDER_TERMS_CHANGED`). Revenue is recognized on completion as Dr 1180 / Cr 4120 for conversions as for on-ramp (4130 for off-ramp and Pay Anyone) and reconciled through the existing revenue loop (DEC-056).
4. **Missing rates.** The provider's 404 "No onramp rate found" (observed during an outage) is now its own reason, `RATE_UNAVAILABLE` (PY020, `503` with `Retry-After: 60`), retried at most once, instead of a refusal.
5. **Provider payout bands.** Coverage (documented `GET /coverage`; observed `payout_limit.BANK {min:"$1", max:"$100,000"}`, settlement "30-120 seconds", where earlier reads showed $0.20) is read by the provider worker every 30 minutes for NG/NGN on and off ramp and recorded in `integrations.provider_corridor_limits`: one current row per corridor, retire-and-insert on any change (history kept), `last_seen_at` on confirmation, strict parsing of the display strings (anything unreadable refuses the whole answer, PV006).
   - Quotes refuse amounts below the minimum or above the maximum (PY021/PY022 → `422 BELOW_PROVIDER_MINIMUM` / `ABOVE_PROVIDER_MAXIMUM` with `details.limit_usd`): before asking the provider when the stablecoin side was entered, otherwise on the answer. A band not confirmed in two hours is not applied (the provider still enforces its own). DEYPAY's limits ($100 per payment, $500 per 24 h, $3,000 per 30 days in production; no minimum row) always apply as well. **Assumed:** USDC and USDT count at one dollar against the provider's USD notional.
   - The quote shows the band and the partner's settlement estimate (`provider_limits`, `settlement_estimate`).
   - No minimum is invented: with no fresh band, DEYPAY applies none of its own.
6. **Admin pricing view.** `admin.configuration()` now includes `pricing` (with history and approval references), `funding_fees`, `limits` and `provider_bands`, shown read-only on the console's emergency/configuration page. The admin owner may read them and may not write them (enforced by `admin-grants.psql`). A console write path with dual control would move pricing out of the database administrator's sole control; that boundary change needs an owner decision and is not made here.
7. **Funding cost: FIXED in production, an estimate may carry an approved maximum.** Production funding stays the configured FIXED $0.20 reservation, charged at the actual cost. For assignment §9, `payments.fee_schedules` gains `network_fee_max_minor`, allowed only on a `PROVIDER_ESTIMATE` schedule and immutable like the rest of a recorded schedule. When an estimate (fresh within ten minutes, plus its buffer) is above that maximum, `withdrawals.network_fee` refuses with WD012 and the service closes until costs fall, rather than reserving or charging more. Switching funding to an estimate is a DBA schedule change under an approval reference; it is not made by this change.
8. **Branded loading (frontend).** One architecture in `lib/loading.ts` and `components/ui/loading-overlay.tsx`:
   - The official mark (`public/brand/deypay-mark.png`) pulses smoothly (scale 0.9 ↔ 1.1, 1.8 s, ease-in-out alternate) as the only loading indicator. No spinner, bar, card, "Loading…" text, rotation or bounce. Reduced motion keeps it still.
   - Blocking actions (sign-in, registration, password and email flows, PIN create/verify/change/reset, payment and transfer submissions, withdrawals and cancellations, bank accounts, profile, sessions, payment requests, manual KYC) show a light frosted overlay (white at 65 %, 5 px blur) with the mark centred. The page underneath is `inert`; focus returns afterwards.
   - Holds are reference-counted, shown only after 150 ms (no flash), never artificially delayed, released on navigation, and time out after 45 s (120 s for KYC uploads). After 8 s one quiet line reads "Taking longer than expected…".
   - Financial submissions are not aborted on timeout: the customer is told to check activity for the status rather than resubmit (idempotency keys already prevent a duplicate).
   - Live quotes, background reads and component refreshes never block: they use a small inline pulse or skeletons. No route-level `loading.tsx`.
9. **Authentication redesign.** Sign-in and registration: phones get a white, app-like screen with the form near the top and no overflow from 320 px; desktop (≥ 1024 px) places the form at a fixed reading width on the left and a calm deep-purple DeyPay panel on the right. Leading field icons, "Forgot password?" in the password label row, autofill hints, legal consent and every security behaviour are unchanged. See UI-DESIGN-RULES §Authentication and §Loading.

## Customer experience refinement · DEC-057 · 2026-12-16

Owner-directed on `feat/claude-customer-experience-refinement`. Coordinator allocation: DEC-057 and migration `202612160002_live_quote_reliability.sql`. DEC-056 and migration `202612160001` belong to Codex's PR #55 (provider resilience), merged as `eab981d`. This branch is rebased onto that merge: it reuses the DEC-056 client, read pause and checkpointed revenue loop, leaves `202612160001` and the executor revocations untouched, and adds no second limiter or cooldown.

### DEC-057 — Named quote failures, live two-way quotes, and customer-flow corrections

1. **Why Naira quotes showed "This is taking longer than usual".** Evidence from the code (production logs were not available):
   - Every provider failure (refusal, rate limit, plan restriction, timeout, an answer that did not match the request) reached the customer as the same code family, and the browser mapped all of them to that one sentence.
   - Quotes were answered in the same sequential withdrawals tick as the withdrawal executor, order polling, history recovery and revenue reads, so one slow provider call delayed every waiting quote. Fixed in item 15 with a separate lane.
   - PR #55 found an OnSwitch Free-plan refusal that made corporate reads repeat about every 1.6 s; DEC-056 fixed it with a shared pause, which quotes now honour (item 15).
   - Not claimed fixed in production. Confirming the cause needs the per-request `failure_reason`, timings and log lines this change writes; the procedure is in [HarmonWeb production](../deployment/HARMONWEB-PRODUCTION.md) and BLOCKERS.
2. **Diagnostics and admission (migration `202612160002`).**
   - `payments.provider_requests.failure_reason`: `RATE_LIMITED`, `SUBSCRIPTION`, `NOT_PERMITTED`, `TIMEOUT`, `UNAVAILABLE`, `INVALID_ANSWER` or `REFUSED`, recorded only on failure. `SUBSCRIPTION` (the provider's plan does not include the capability) is kept apart from throttling and is never retried automatically.
   - `claimed_at` is the first time a worker took the request, so queue wait (created → claimed) and provider time (claimed → answered) are measured separately. `retry_at` holds the provider's own Retry-After deadline (1–3,600 s, 10 s when absent) for a rate-limited answer.
   - Each provider read failure is logged as `payment_provider_read_failed` with the endpoint, reason, HTTP status, provider code, `retry_after_seconds` and `provider_ms`. No payload is logged.
   - The quote result maps each reason to its own code; see API §payments. A request that expired before any worker claimed it is `503 QUOTE_QUEUE_DELAYED` (PY019), not a provider timeout.
   - Admission runs under a per-customer advisory transaction lock, so concurrent requests cannot pass the limits together. After the reuse check: an active provider pause refuses with its remaining seconds (PY011 DETAIL → `Retry-After`), then the existing 20 a minute, 3 unanswered per customer, and 200 unanswered overall (PY018). An identical unanswered request with more than 15 s left is shared, not re-sent. These are DEYPAY's own bounds; OnSwitch has published no read limit and none is assumed.
   - `infrastructure/production/quote-health.psql` prints one read-only line for the last 15 minutes (counts, p95 queue wait, p95 provider time, never-claimed, causes, current pause).
   - Function signatures and grants are unchanged (`CREATE OR REPLACE`, including `withdrawals.provider_request_work`).
3. **Live quotes in the browser** (Add Money, Cash Out, Pay Anyone, Convert; `lib/live-quote.ts`).
   - Two fields, "You pay / You receive" or "You send / You receive". The field edited last sets the direction; the other field is filled only from the server's quote, never estimated.
   - Typing waits 600 ms, and requests are at least 1.5 s apart. A newer request cancels an older one, and an older answer is ignored. An identical valid quote is reused.
   - Nothing is ordered or reserved while typing. There is no "Get a quote" step: Continue opens the review.
   - Retries: two automatic retries at most, honouring `Retry-After`. Never automatic for a refusal, a limit or `PROVIDER_NOT_PERMITTED`.
4. **Quote expiry.**
   - The countdown ("Rate expires in 00:24") uses the quote's `server_time`, so a wrong device clock is harmless. It ticks without requests and recounts when the tab returns.
   - An expired quote is refreshed automatically only while the page is visible and the customer was active in the last 2 minutes, at most 3 times.
   - In review, a refreshed quote with different terms must be accepted again ("Accept and confirm"). A quote within 5 s of expiry is refreshed before the PIN is asked for. A quote that expires during PIN entry is refused by the server and refreshed, with the reason shown.
5. **Funding deadline ≠ quote expiry.**
   - The on-ramp's bank details and `instructions_expire_at` come from the payment order and are shown with copy actions and their own countdown.
   - A quote expiring never replaces them. A late transfer is never described as impossible: the customer is told to contact support with the reference.
6. **Cash Out overflow.** Cause: implicit `auto` grid columns grew to the widest bank name and pushed the page sideways. Fixed with `grid-cols-1` (`minmax(0,1fr)`), `min-w-0` and truncation, not by hiding overflow.
7. **Navigation.**
   - Phones: a floating bar with Wallet, Payments, Global and Profile. The active item shows its label on a light pill. Trade is a separate round purple button with an original unicorn mark. It fits 320 px and clears the home indicator.
   - Desktop keeps the sidebar, with Trade and without the bell. Notifications and support sit at the right of every header, and money screens add a History action.
   - Global Payments lists only what is live (Nigeria, bank transfer, through Pay Anyone) and says other countries are not available yet.
8. **Wallet home and History.**
   - Home: the balance card carries the DeyPay mark faintly, a Transactions link and one Deposit button. Five round quick actions sit below it: Deposit, Send, Receive, Convert and Pay. The home loads no transaction list.
   - History rows read as "To @user", "From @user", "Paid Chinedu Eze" (bank and masked account below), "Cash out to GTBank ••6789" or "Added USDC from naira", with overlapping marks. Where a payment has a naira leg the naira amount is the primary figure and the token amount secondary. Final incoming money is green, and unfinished entries show their status.
   - Loading streams behind a skeleton inside the page (no route-level `loading.tsx`, which broke redirect and 404 statuses). Empty ("No transactions yet") and unavailable are distinct states.
   - The activity API now returns `counterparty_name` (the verified account name recorded on the payment's beneficiary), `counterparty_relationship` (`self` or `third_party`), `fiat_amount` and `fiat_currency`. Fiat is the destination amount (delivered when known) for payments, the source amount for on-ramp, and absent for conversions. Search also matches the name. Both activity functions are recreated in `202612160002` with `REVOKE ALL FROM PUBLIC`; they remain readable only by the roles granted in `infrastructure/postgres`.
9. **Credentials.**
   - The transaction PIN has its own screen at `/app/profile/transaction-pin` (create, change, forgot, reset). The PIN prompt's "Forgot PIN?" links there, and `/app/security#transaction-pin` still lands on a PIN row.
   - Changing the password takes two steps at `/app/security/password`. The API checks the current password at submission; a wrong one returns to step one with the new password kept.
   - Security sessions use a grid so the details stay readable at 320 px.
10. **Manual KYC photos.**
    - The browser decodes JPEG, PNG, WebP and HEIC (HEIC only where the browser can open it), scales to a 1,600 px edge and re-encodes as JPEG under 520 KiB. The server re-encodes at quality 88 and must stay under 768 KiB.
    - The server still decodes and validates every photo.
    - A refusal now names its field (`details.field`), and the form keeps everything entered. An unusable policy or sealing key returns 503 instead of a misleading 422.
11. **QR camera.**
    - Root cause: a Permissions-Policy applies to the document. `/app/scan` alone sends `camera=(self)`, but reaching it by in-app navigation kept the previous page's `camera=()`, so `getUserMedia` failed at once and the customer saw "refused".
    - The entry link now loads the scanner as its own document, and the scanner reloads itself once if its document still blocks the camera.
    - Permission states and device errors have distinct messages. The rear camera is preferred, and streams stop on completion, on hide and on leaving. Choosing a picture still works.
12. **Notifications.**
    - There is no push channel. A visible page now asks for the unread count every 15 s instead of 30 s, and at once when shown again, so the worst-case delay before the browser learns of a notification halves.
    - Server side, projection ran at the end of the provider-bound withdrawals tick, so a slow provider call delayed it. It now has its own `notification_projection` lane (item 15). Stages are measurable: event (`integrations.outbox_events.created_at`) → queued (`notifications.pending_events.queued_at`, at commit) → notification row (`notifications.notifications.created_at`) → browser (≤ 15 s poll while visible). `infrastructure/production/notification-health.psql` reports p50/p95/max event→notification for 24 h, queue depth and parked events. Production latency was not measured here.
    - One arrival makes one pop-up across open tabs (Web Locks plus a stored list of shown ids). Pop-ups are compact: one-line title, two-line message, tap to open.
13. **Icons and surfaces.** Token, currency and network marks come from one component, with no white disc or outline. Decorative borders and dividers in customer screens are replaced by spacing and tonal surfaces. Focus outlines and the scanner frame stay.
14. **Activation.** `production.sh deploy` applies the migration with the others; no manual step. Deploy DEC-056 and DEC-057 together with the workflow's `maintenance` input so no old API serves the new schema. The upgrade job proves the path from production baseline `d1f5025` (through `202612150002`) to `202612160001` and `202612160002`.
15. **Integration with DEC-056.**
    - The Withdrawals process uses the one OnSwitch client it already holds (`OnSwitch::clone()`, sharing `paused_until`), so a 429 seen by any read pauses quotes, corporate reads and history alike. Every quote read passes the client's own `read_pause()` check first; a paused read is recorded as `RATE_LIMITED` with the remaining time, without calling the provider. The longer of the provider deadline and the quote expiry wins: the customer is told when to retry, not given a new quote early.
    - The pause is persisted in `retry_at`, so Core (a separate process) refuses new quotes for every customer while it holds. No other cooldown exists.
    - The Withdrawals worker runs three lanes: `withdrawal_execution` (executor, orders, history recovery, revenue reads), `provider_requests` (customer quotes only) and `notification_projection`. Each lane is sequential on its own, so quotes never wait behind background work and background work keeps its own steady turn. Cross-process provider volume stays bounded by the admission limits and the shared pause.
    - Visual acceptance: CI captures 25 screenshots of this branch and of baseline `d1f5025` at 320/390/768/1440 px and uploads them as the `visual-acceptance` artifact.

## DEC-056 · Independent review corrections

Coordinator allocation reserves DEC-057 and `202612160002` for Claude's subsequent live quote changes. PR #55 retains DEC-056 and its unpublished `202612160001`. Codex owns shared provider controls and corporate monitoring.

- Runtime evidence writes go through `claim_revenue_sync` and `finish_revenue_sync`. Revoke direct execution of the three internal record helpers, including on upgrades. Validate wallet, operation, unexpired token and history page sequence in the database.
- The [provider contract](../providers/Switch-Docs/api-reference/wallet/get-transactions.md) specifies one-based pages and a limit of 100. It promises no stable ordering, snapshot or cursor. Poll page one, overlap the last full page and advance once. After three full pages commit progress and yield for five minutes. A short page records an observed end only. Repeated sweeps and receipt uniqueness tolerate overlap. Independent reconciliation remains necessary for churn and shifting boundaries.
- Require every active registered route for a complete balance success. The [breakdown contract](../providers/Switch-Docs/api-reference/wallet/get-balance.md) gives no omitted-as-zero guarantee. Keep usable observations and the last complete success separately. Missing prior values stay unavailable and omitted older observations become stale immediately.

## DEC-056 · Corporate wallet reads and financial observations · 16 December 2026

The owner confirmed DEC-030 verification and balance retrieval. OnSwitch returned HTTP 400 with `success=false` and “API access is unavailable on the Free plan” for wallet history. The worker used the last success as its only clock. Without a successful read it retried every 1.6 seconds (roughly 54,000 attempts/day if continuous).

1. Recognize commercial errors inside the adapter. Keep availability per active wallet and read in `payments.revenue_sync`. Provider enablement and approved routes remain configuration. Never infer permission to execute, switch providers or submit funds from a poll.
2. FinOps claims each due operation under a short database lock. Only its current lease can publish a result. Failures set durable schedules and retain previous observations. See [worker policy](WALLET-OPERATIONS.md#corporate-reads--dec-056).
3. Separate read freshness from receipt matching and ledger collection. Keep chain verification and postings unchanged. Distinguish observations from ledger accounts and order-period fees. No historical success backfill.
4. Require maintenance for migration `202612160001`. Older executors can bypass leases and assume each receipt page finalizes a scan.

## Transaction PIN · DEC-055 · 2026-12-15

Owner-directed on `feat/claude-dec-055-transaction-pin`. Supersedes the IMP-P10-005 note "existing session authorization per owner decision (no new PIN/passkey/TOTP)": the owner now requires a transaction PIN on every customer debit. Migration `202612150002_transaction_pin.sql`, the grant files and the API additions below were made under that owner direction.

### DEC-055 — A 4-digit transaction PIN confirms every debit; email resets it

1. **Where it applies.** Every customer debit already passes Auth's `POST /api/v1/withdrawals/authorizations/{challenge_id}/confirm` (withdrawals, transfers, payment requests, payment links, NGN bank payments, conversions). That route now requires `{"confirm": true, "pin": "dddd"}`; Auth checks the PIN and forwards exactly `{"confirm": true}` to the unchanged confirmation. Add Money (on-ramp) debits nothing and has no PIN. Core never sees the PIN.
2. **The PIN.** 4 digits; all-same digits and ascending/descending runs are refused. Stored only as Argon2id (`identity.transaction_pins`), one row per customer. Changing it needs the current PIN.
3. **Guess limit.** Each guess is charged before it is checked. Five wrong guesses pause the PIN for 30 minutes (`TRANSACTION_PIN_LOCKED`, audited); a correct PIN resets the count. A PIN changed between check and acceptance is refused (`TRANSACTION_PIN_CHANGED`).
4. **Forgotten PIN.** A 6-digit code is emailed to the verified address through the existing recovery worker and outbox (job `TRANSACTION_PIN_RESET_EMAIL`). It lasts 10 minutes, allows 5 guesses, and requests are limited to one a minute and five an hour. The worker derives the code from `PASSWORD_RESET_TOKEN_KEY` with the domain label `DEYPAY/transaction-pin-reset/v1`; PostgreSQL stores only a digest. Auth holds no reset key.
5. **Activation.** `production.sh deploy` applies the migration, `auth-grants.psql` and, for the existing email login, `password-recovery-worker-grants.psql`. No step is manual. Reset routes answer 503 unless `PASSWORD_RECOVERY_ENABLED` is on for Auth (production sets it). Deploy with the workflow's `maintenance` input so no old API serves the new schema; see the [rollout](../deployment/HARMONWEB-PRODUCTION.md#customer-ui-and-transaction-pin-rollout-dec-053-dec-054-dec-055).
6. **Known limit.** A 4-digit PIN has 10,000 values: anyone who can read the hash table could brute-force it offline. The PIN is a second factor on top of a live session, not a secret that protects data at rest; database read access stays restricted to the Auth owner role.

## Customer UI refinement · DEC-054 · 2026-12-15

Owner-directed on `feat/customer-ui-ux-redesign`. Frontend only: no migration, API contract, ledger rule, KYC gate or authorization path changed.

### DEC-054 — Shared header, in-place asset actions and one Deposit entry point

1. **Shared header.** Every account screen except the wallet home renders exactly one `PageHeader`: a `ChevronLeft` back control and a left-aligned title. The phone top bar (logo, bell, profile) is on the wallet home only, and the phone tab bar is on the four destinations only; the desktop sidebar is unchanged. Back uses in-app history when there is one, otherwise the screen's parent, so reloads and direct visits never strand the customer.
2. **No per-asset balance screen.** It repeated the home balance. Assets open a sheet of their actions; `/app/wallets/{id}` redirects to `/app/deposits?asset=…`, which keeps the asset's verified networks, address and history. Unknown and malformed wallet ids are still not found. Deposit and To DeyPay are shown as unavailable unless the wallet's capabilities allow them; To Crypto Wallet opens the withdrawal screen, which stays closed until a network is open (unchanged).
3. **One Deposit entry point.** Deposit offers External Wallet, DeyPay Username and Naira, each opening its existing flow. Receive left the quick actions, and Add Money is reached from Deposit and Payments instead of a separate "Get paid" group. No flow, quote, fee or ledger behaviour changed.
4. **Balance card.** Same calculations, privacy toggle and authenticated data; adds a display-only composition bar computed from exact micro-units (`assetShares`).
5. **Not done here.** No production-connected browser testing: there is no approved QA customer account or approved local origin for the production API (see BLOCKERS). Authenticated screens were verified with the existing test double only.

## Customer UI redesign · DEC-053 · 2026-12-15

Owner-directed on `feat/customer-ui-ux-redesign`. Frontend only: no migration, API contract, ledger rule, KYC gate or authorization path changed.

### DEC-053 — Clickwrap registration notice, wallet home and display-only branded language

1. **Registration clickwrap (owner-approved design).** The two legal checkboxes are removed. Beside Create account the form states: "By creating an account, you agree to our Terms and Conditions and acknowledge our Privacy Notice", with both names linking to the exact versions being accepted. Only pressing Create account submits the unchanged API §13 body, including both versions and `accept_terms` / `acknowledge_privacy_notice` = true, so the backend keeps recording the versions, hashes, time and identity exactly as before. Nothing is pre-recorded and the privacy acknowledgement is not consent to anything else.
   - **Documentation aligned.** API §13 now describes the clickwrap notice; the request body and server rules are unchanged. The v1.0 sandbox release (DEP-LEG-003, migration `202611190001_registration_legal.sql`) still binds checkbox wording and is untouched. Legal must approve the clickwrap wording, and a matching DEP-LEG-003 revision must be supplied, before `production.sh registration` publishes a release (DEC-050); see BLOCKERS.
2. **Wallet is home.** `/app` is the wallet; `/app/wallets` redirects there. Navigation is Wallet, Payments, Trade and Profile; Activity, Security and notifications stay reachable from the wallet, profile and header. No route was removed.
3. **Balance display.** The card shows the **available** balance only: the naira estimate first (exact micro-unit sum × the API's `ngn_rate`, labelled as an estimate, never a quote), then the exact dollar sum. Without a rate it falls back to dollars and says the estimate is unavailable.
4. **Branded language is display-only.** "Confam!", "Money don land!" and "You're good to go!" replace the headline only for positive, completed events (`notificationHeadline`) and on receipts whose state is final proof. Failures, pending states, refunds, support and security keep the backend's plain wording. Backend notification titles live in coordinator-owned migrations and are unchanged.
5. **Notifications.** In-app pop-ups reuse the existing 30-second unread poll and notification list; the first reading is history and is never replayed. They appear on every signed-in screen, including during transactions, and never block it: each leaves after 3 seconds or when dismissed, up to three show at once and later arrivals wait in order. A pop-up never marks a notification read, so the notification centre keeps every one. There is no service worker or Web Push, so nothing reaches a closed browser; the `push_notifications` preference has no delivery channel yet. No "deposit detected" notification kind exists, so toasts announce credited deposits only.
6. **Trade.** Prediction markets and gift card trading are Coming soon previews with no prices, odds or trading.
7. **App icon and previews.** `public/brand/deypay-app-icon.png` (owner-supplied) is the favicon, home-screen and link-preview source; `SITE_ORIGIN` (default `https://deypay.app`) makes preview URLs absolute.

## DEC-052 · provider execution and deposit-first access

The owner confirmed OnSwitch manages Solana deposits and execution. This supersedes the independent address derivation requirement of DEC-051 for OnSwitch. AES-256-GCM protects the returned EVM credential. Bind all four routes through the authenticated provider wallet. Only customer transactions with final evidence affect the existing ledger. Verified email and an approved route policy permit eligible receipts. Approved identity remains mandatory for spending. Manual review is primary, with audited review and encrypted evidence. The proposed document list, checks, minimum age and five-year post-termination schedule await Compliance and Legal approval. [Policy and operations](ONSWITCH-WALLET-RECOVERY.md) The owner approved a single ordinary reviewer where governance permits it. An enabled policy needs an explicit approval reference, otherwise two reviewers remain required. Revocation always needs two. USDC and USDT liabilities each span both networks. NGN display estimates use the provider off-ramp rate, refresh every five minutes and expire after ten minutes. They never authorize a transaction.


## Wallet creation credential and independent control · DEC-051 · 2026-12-13

Owner-directed correction, pending review. Keep one opaque OnSwitch creation credential in custody, separate from independently verified chain keys. Commit it before another provider call or an address proof. Recover by existing ID or exact name. A lookup miss after uncertain dispatch cannot authorize another creation. Provider-managed Solana custody and any change to unified-balance accounting require separate owner approval. See the [incident, financial impact and acceptance procedure](ONSWITCH-WALLET-RECOVERY.md).


## Batch 6 — Production hosting · 2026-12-10 (DEC-049)

Delivered on `feat/grok-production-deployment`. No connection was made to `prod01.deypay.app`, and no financial product was activated.

### DEC-049 — One host, four containers, digest deploys

**Decision.**
1. Production is the HarmonWeb host in [the runbook](../deployment/HARMONWEB-PRODUCTION.md). The same four containers as local Docker are used, with a separate Compose file, volume set and `/var/lib/deypay/production`. Vercel and Render are not production targets.
2. GitHub Actions builds and tests the images. A main push publishes the tested API and frontend images to GHCR by digest. The production environment workflow pulls those digests. Pull requests cannot read the SSH secrets.
3. Deploys take one host lock, pull while the old containers serve, migrate forward, then replace frontend, API and ingress one at a time. A health failure rolls the images back only when the schema version did not change. The database is not restored because a process failed.
4. The public Nginx is the only published service. It sends the TCP client as `X-Real-IP` and discards client-supplied forwarding headers. The API trusts that header only from `172.30.10.8/32`. `deypay.app` returns 404 for `/admin` and `/api/v1/admin/`.
5. Custody KEK and `ADMIN_MFA_KEY` are backed up separately from PostgreSQL. WAL archiving is on. A dump is not a wallet recovery.
6. Memory caps assume the 2 GB host. A lane starts only when its settings match its mode. Hosted registration is DEC-050, not a closed setting.

## Batch 5 follow-up and hosted registration · 2026-12-11 (DEC-050)

Delivered on `feat/grok-production-deployment` with the production stack. The host was not contacted and no live provider or financial product was activated.

### DEC-050 — Published registration, specialist admin data, and emergency access recovery

**Decision.**
1. **Registration.** Local and test stay on the sandbox legal release. Staging and production accept `DEYPAY_REGISTRATION_MODE=published` or `off`. Published mode serves the current published legal release. `production.sh registration` installs owner-supplied final terms, privacy notice and wording under an approval reference, then sets the mode. It does not publish the draft placeholders. Verification email is queued; Brevo credentials are still required before a message is sent.
2. **Customer detail.** `CUSTOMER_VIEW` is the masked summary. Phone and bank beneficiaries need `CUSTOMER_PII_VIEW`, balances `LEDGER_VIEW`, wallet addresses `TREASURY_VIEW`, identity and restrictions `COMPLIANCE_VIEW` or `KYC_REVIEW_VIEW`, transactions `TRANSACTION_VIEW`, support cases `SUPPORT_CASE_VIEW`, and notes `CUSTOMER_NOTE`. Unmasked contact remains the audited reveal.
3. **Suspension.** A new quote or order is refused when the source network, the destination network, or a network-wide suspension matches. The trigger stays `BEFORE INSERT`, so in-flight settlement, deposits, refunds and reconciliation are not rewritten.
4. **Risk cases and access reviews.** Compliance opens and resolves internal cases. Evidence is marked provider or operator. Resolution does not release a hold, approve identity, credit funds or lift a restriction. Access reviews are prepared on demand for active administrators. A reviewer cannot decide their own review. Retain, modify and revoke are recorded; role changes still use the existing two-person procedures. Customer identity stays one-time (DEC-043).
5. **Emergency recovery.** `production.sh admin-recover` is a database-administrator action. It revokes that administrator's sessions, password and authenticators and prints one invitation. It does not move money. The same approval reference cannot run twice. `admin-key rotate` replaces a lost MFA key and forces enrollment again. There is no default credential and no standing bypass.
6. **Backups.** Database and key backups use OpenSSL CMS AuthEnvelopedData with AES-256-GCM content encryption; the 32-byte `backup.key` wraps the content key with AES-256 key wrap (CMS password recipients cannot wrap under GCM). `openssl enc` is not used. A failed encryption deletes the plaintext dump. Restore creates only a `deypay_restore_*` database.

## Batch 5 — Administrative platform · 2026-12-10 (DEC-044 – DEC-048)

Delivered on `feat/deypay-admin-operations` (IMP-P16-001 – IMP-P16-012). Migrations `202612100001_administration.sql` and `202612100002_administration_operations.sql`; grants in `infrastructure/postgres/admin-roles.psql` and `admin-grants.psql`. Code in `deypay-auth::admin`, `deypay-core::administration`, the `deypay-admin` binary and `frontend/app/admin`. Nothing is activated in a hosted environment; see [Batch 6 requirements](../admin/BATCH6-REQUIREMENTS.md).

### DEC-044 — Administrators are a separate, invitation-only identity in their own process

**Decision.**
1. **Identity.** An administrator is an `identity.users` row with an `admin.administrators` record and `admin.credentials`. Administrative provisioning never creates a customer credential, and customer sign-in never reads administrative credentials. Account status is `INVITED`, `ACTIVE` or `SUSPENDED` (enrollment is a session stage, not an account status), with history kept.
2. **No seeded accounts.** No migration, image or script contains an administrator, password or MFA secret. The first administrators come from `deypay-admin bootstrap`, run by the database administrator with a change reference. Every later account comes from a two-person `ADMIN_PROVISION` request (DEC-046). Each prints or returns a one-time invitation link once (24 h, token in the URL fragment, stored as SHA-256).
3. **Sessions (engineering defaults, stricter than customers').** 10 minutes idle, 8 hours absolute and never extended, no remember-me. 5 minutes for a password-verified session to complete MFA, and 15 for enrollment. The cookie is `__Host-deypay_admin` (`Secure; HttpOnly; SameSite=Strict`, no `Max-Age`), and state-changing requests must come from `ADMIN_ORIGIN`.
4. **Passwords and limits.** 12–128 characters with the customer character classes (Argon2id as DEC-040). Sign-in attempts are limited to 10 per address per 15 minutes and 120 per minute overall. 5 second-factor failures lock the account for 15 minutes. nginx adds `admin_auth` at 20 requests per minute per address.
5. **Process.** The `admin` lane (`deypay-admin`, uid 10115, pool 3) is the only process with the MFA sealing key and the only login in `deypay_admin_gateway`. It holds no customer, provider, signing or custody secret. Unconfigured, the lane answers 503.

### DEC-045 — TOTP MFA, step-up, and an operator derived only from the session

**Decision.**
1. **TOTP.** RFC 6238 with SHA-1, 6 digits, a 30 s step and ±1 step (`totp-rs`), compared in constant time. Each accepted step must be later than the factor's last one, so a code is never accepted twice.
2. **Secrets at rest.** The 20-byte secret is sealed with AES-256-GCM under `ADMIN_MFA_KEY`, with AAD bound to the factor's key reference. PostgreSQL never sees the key or the plain secret. 10 single-use recovery codes are stored as domain-separated SHA-256.
3. **Step-up.** Sensitive actions (`admin.sensitive_actor`) need an MFA confirmation in the last 5 minutes. Without one they answer `428 STEP_UP_REQUIRED`, and the console asks for a code and retries.
4. **Operator binding.** The API never accepts an operator ID. For each request, `admin.bind(token digest, step_up)` validates the session and records the operator for that backend and transaction. `ledger.session_operator()` accepts it only for a `deypay_admin_gateway` member that is not a superuser. Every existing routine therefore re-checks the operator, the permission and the financial rules exactly as before.

### DEC-046 — Two-person control for administrative actions; financial dual control stays in its domain routines

**Decision.**
1. **Administrative approvals.** `admin.approval_requests` covers `ADMIN_PROVISION`, `ADMIN_RESET`, `ROLE_GRANT`, `ADMIN_REACTIVATE`, `CUSTOMER_RESTORE` and `EMERGENCY_RESTORE`.
   - The payload is normalized and hashed at request time, and requests expire after 24 h.
   - The approver must differ from the requester and must not be the target, and both need step-up. Decisions are append-only and audited.
2. **Financial dual control is unchanged.** Ledger corrections (reversal or adjustment as new journals, request → approve → execute), withdrawal and payment-order resolutions, KYC review and custody approvals keep their own routines. The approval queue only shows them, and the console decides them on their own pages.
3. **No overrides.** No balance editing, no forced complete, fail or release, no generic KYC approval (DEC-042 §9, DEC-043 hold), no webhook replay, and no unrestricted retry. Only a dead-lettered `PROVIDER_STATUS_CHECK` job can be requeued.

### DEC-047 — Emergency suspension stops new initiation only

**Decision.** `EMERGENCY_SUSPEND` takes effect immediately (step-up) for `ALL` or one of `EXTERNAL_WITHDRAWAL`, `INTERNAL_TRANSFER`, `ONRAMP`, `OFFRAMP`, `PAY_ANYONE` and `CONVERSION`, optionally narrowed to a network or provider.
- **Enforcement.** Triggers on withdrawal quotes, withdrawals, payment quotes and payment orders refuse new rows in scope (`WD006` / `PY005`) under a shared advisory lock. The funding transfer of an already-accepted order is exempt.
- **What continues.** Nothing in flight is cancelled, released or reversed: deposits, settlement, refunds and reconciliation continue.
- **Lifting** needs a two-person `EMERGENCY_RESTORE` and restores only what was active before. Provider and capability activation stays with the database administrator.

### DEC-048 — Read models, data exposure and the console

**Decision.**
1. **Read models.** `admin.*` functions are `SECURITY DEFINER` reads owned by `deypay_admin_owner`, each gated by a named permission (see the [permission matrix](../admin/PERMISSIONS.md)). Lists are keyset-paged (≤ 100 rows).
2. **Money.** Amounts are minor-unit strings with their asset and precision. No figure adds different assets. Gross volume is labelled as volume, never revenue. Revenue is recognised fee income from the ledger. Customer balances are liabilities, shown apart from platform and custody positions.
3. **Personal data.** Customer email, phone and bank details are masked. `CUSTOMER_PII_VIEW` reveals them only with a reason and step-up, and every reveal is audited. Exports are bounded at 5,000 rows, audited, and require step-up and a reason.
4. **Reconciliation** requests are queued and run by the admin lane's bounded worker (`ADMIN_RECONCILIATION_ENABLED`, 240 s statement timeout) under the requesting operator's identity, never inside an HTTP request.
5. **Console.** A route group in the existing Next.js app at `/admin`, prepared for `admin.deypay.app` (Batch 6). It is mobile-first, with navigation filtered by permission, no-store and noindex, and the middleware redirects requests without the admin cookie. Hiding a control is never relied on: the API enforces every permission.

## Batch 3 — Account security, email delivery and identity verification · 2026-12-10 (DEC-040 – DEC-043)

Delivered on `feat/deypay-customer-experience` (PR #45) together with the Batch 4 corrections. Migrations `202612090300_account_security.sql`, `202612090301_email_delivery.sql` and `202612090302_identity_verification.sql`. Batch 3 was originally assigned to another agent; that assignment is discontinued and the work is delivered here.

### DEC-040 — Account security: remember-me, password change and login activity

**Decision.**
1. **Policy values (owner-approved).** Passwords of 8–128 characters with an upper-case letter, a lower-case letter, a digit and a special character; Argon2id 19 MiB, 2 passes, 1 lane. Sessions end after 15 minutes idle or 8 hours absolute. Sign-in limits stay as recorded in [AUTHENTICATION-RATE-LIMITS](AUTHENTICATION-RATE-LIMITS.md).
2. **Remember-me is opt-in per sign-in.** `identity.auth_policy.remember_seconds` (NULL = off; the approved value is 30 days) sets a persistent session's absolute deadline. Once idle past the release's idle period, a persistent session is accepted again only through a token rotation (`POST /api/v1/auth/refresh`), never by the old token alone. Sessions carry a coarse device label only, never an address or full user agent.
3. **Password change** (`POST /api/v1/auth/password`) runs on the isolated verifier. It checks the current password with Argon2id and commits only if the hash it checked is still current. Every other session is revoked and the caller's own session rotates. Five wrong current passwords in 15 minutes pause changes for the account.
4. **Login activity** (`GET /api/v1/auth/activity`) lists the account's own sign-ins, refused sign-ins, password events and session endings of the last 90 days. It never returns an address, token or hash.
5. **The strict `/pay/<token>` return** after sign-in is unchanged (`safeNextPath`).

### DEC-041 — Email goes through Brevo's HTTP API, and acceptance is not delivery

**Decision.**
1. **Adapter.** `EMAIL_PROVIDER=brevo` selects `deypay_providers::brevo` (`POST /v3/smtp/email`, `api-key` header). Security and account email go from `BREVO_SECURITY_SENDER`; transaction email goes from `BREVO_TRANSACTION_SENDER` (intended `security@deypay.app` and `notifications@deypay.app`, both unverified, see BLOCKERS). The sender name comes from `BREVO_SENDER_NAME`, and links use `NOTIFICATION_APP_BASE_URL`.
2. **Outcomes.** A 201 with a message ID is `ACCEPTED` and keeps that ID. A 429 waits for `x-sib-ratelimit-reset`. Credentials, quota and provider outages are retried with bounded attempts; other refusals are permanent.
3. **Delivery reports.** `POST /api/v1/webhooks/brevo` is authenticated by a shared token in `X-DeyPay-Webhook-Token` (`BREVO_WEBHOOK_TOKEN`, compared in constant time). Events are matched by message ID and stored once in the immutable `notifications.email_events`. `delivered` moves `ACCEPTED` to `DELIVERED`. Hard bounces, blocks, invalid addresses and complaints move to `BOUNCED`, which is final. Other events are ignored.
4. **Security notifications.** Sign-ins (optional), password changes, password resets, reset-link lockouts (required) and session endings are published as `identity.security` outbox events in the same transaction. They are projected into the existing notification queue (category `SECURITY`) and emailed by the same mailer (`deypay_notification_mailer`, email lane). Email never decides or reverses the event.
5. **No real email without the owner.** Without credentials the mailer stays idle, and tests use a local mock server only.
6. **Idempotency (acceptance correction; supersedes the earlier "Brevo has no idempotency key").** Brevo's API reference, batch-sending guide and changelog document an idempotency key for `POST /v3/smtp/email`, sent in the JSON body as `"headers": {"idempotencyKey": "<UUID>"}`. Brevo keeps it for 15 minutes on one page and 30 on another, and answers a repeated key with `400 duplicate_parameter` ("Request already processed") without processing the request. The docs do not say whether the original `messageId` is returned or whether content-only (non-template) sends are covered.
   - **Key.** Every request carries the delivery's own UUID (`notifications.email_deliveries.id`, or the verification/reset message ID), identical on every attempt and never reused for other content.
   - **Window.** DeyPay relies on 12 minutes (`deypay_providers::brevo::IDEMPOTENCY_SECONDS`), fixed at the first attempt in `idempotent_until`. A retry of an unanswered or abandoned attempt is scheduled no later than 30 seconds before the window closes.
   - **Inside the window**, an unanswered request (`NO_ANSWER`) or a lease that ran out is resent under the same key, for optional and required email alike.
   - **Outside the window**, an optional email is `UNCERTAIN` and never resent; a required email is still retried within its bounded attempts (at least once, accepting a possible second copy).
   - **Duplicate answers.** `duplicate_parameter`, `duplicate_request` or "already processed" become `Delivery::Duplicate` and outcome `DUPLICATE`: status `UNCERTAIN`, reason `ALREADY_PROCESSED`, no provider reference, never resent even when required. It proves an earlier attempt reached Brevo, not that it was accepted or delivered. Verification and reset links wait 30 minutes after a duplicate answer, longer than either documented retention, so they never retry into the dedupe.
   - **Other adapters** declare no window: Resend and local adapters keep the earlier behaviour.

### DEC-042 — Identity verification with Didit: only a fetched decision changes an account

**Decision.**
1. **Checks.** ID document, liveness and face match only, through the workflow in `DIDIT_WORKFLOW_ID` (sandbox `9ff0bbcd-3a0b-4cdc-92c8-c0657ed265d5`, production `1468e9b2-713f-4bb3-a613-3bd69cfd9676`). No AML screening is claimed.
2. **Ownership.** A new NOLOGIN owner `deypay_compliance_owner` owns the `kyc` schema's functions and is the only module owner that writes verification records or moves an account between `CONTACT_VERIFIED`, `KYC_REQUIRED`, `KYC_PENDING` and `KYC_APPROVED`. The withdrawals owner stays barred from compliance and `identity.users` writes. The new worker lane `kyc` (`deypay_kyc_worker`) alone holds `DIDIT_API_KEY`. No new container.
3. **Flow.** `POST /api/v1/kyc/start` queues a request (at most 5 a day; requires a legal name). The worker creates the hosted session, and the page offers Didit's HTTPS link. Returning from Didit (`POST /api/v1/kyc/submit`) only records the return and checks sooner. **A redirect is never evidence.**
4. **Decision.** The worker fetches `GET /v3/session/{id}/decision/` and approves only when Didit's overall status is Approved, all three checks are Approved, the workflow and `vendor_data` match, and the document name matches the profile. Anything contradictory, missing or mismatched goes to `MANUAL_REVIEW`, which needs two operators (`KYC_REVIEW_DECIDE`). Declined, expired and abandoned sessions can be retried. `KYC_REJECTED` is never set, because it blocks sign-in.
5. **Webhooks.** `POST /api/v1/webhooks/didit` verifies `X-Signature-V2` (or `X-Signature`) as HMAC-SHA256 with `DIDIT_WEBHOOK_SECRET`, refuses timestamps older than 300 s, and records each `event_id` once. A webhook only schedules a fresh decision fetch; it never carries a result. Missing webhooks are covered by scheduled re-checks of undecided sessions only.
6. **Minimal data.** DeyPay keeps the session ID, per-check outcomes and a name-match flag. No document images, numbers or dates of birth.
7. **Eligibility is central and fail-closed.** The existing ledger, withdrawal, transfer and payment gates require `KYC_APPROVED`. Verification never moves, freezes or forfeits funds. No limits or licensing claims are added.
8. **Activation.** `compliance.identity_verification_settings` is off until an administrator enables it with credentials in place; until then the API answers `KYC_UNAVAILABLE`.
9. **Review cannot establish correlation (acceptance correction).** A fetched decision whose `workflow_id` or `vendor_data` does not match the verification is recorded as `MANUAL_REVIEW` / `SESSION_MISMATCH` with no checks or provider status kept, and `evidence_correlated` false. The table refuses `APPROVED` without correlated evidence.
   - **Approval.** Two operators can approve only to resolve `NAME_MISMATCH`, only on correlated evidence from this verification's own workflow and session, and only when Didit's status and all three checks are Approved.
   - **Refusals.** Anything uncorrelated is refused with `KY424`; a failed, missing or contradictory check with `KY422`. Such cases can only be declined, and the customer starts a new verification.
   - **Audit.** Each proposal and confirmation records the evidence it was made on (decision, reason, correlation, workflow, session, provider status and checks) in the audit metadata and the verification event. The `DECISION_FETCHED` event records whether the workflow and `vendor_data` matched.

### DEC-043 — Identity verification is one-time (owner decision, 2026-12-10)

**Decision.** Once a customer's identity verification is approved, it does not expire automatically and needs no periodic renewal. DeyPay schedules no re-verification, no automatic verification expiry and no recurring Didit session for an approved customer.
- **As built.** An `APPROVED` verification is final: the worker never claims it, and a late Didit notice for it is `FINAL`. `kyc.request_verification` refuses an approved customer (`KY409`). `kyc.apply_status` never moves an account out of `KYC_APPROVED`.
- **What still applies.** Didit's own *session* expiry (an unfinished session) is unaffected, as are transaction monitoring, compliance, fraud prevention and account restriction, suspension or closure, subject to applicable regulatory obligations.
- **Supersedes** the open re-verification question in BLOCKERS (KYC policy, KYC case lifecycle) and FR-KYC-012's earlier "ongoing review and re-verification".
- **Evidence.** `an_approved_identity_does_not_expire_or_need_renewal`.

## Batch 4 — Customer experience, notifications, payment requests and support · 2026-12-09 (DEC-036 – DEC-039)

Migration `202612090200_customer_experience.sql` (range reserved for Batch 4; Batch 3 uses `202612090100…`). Code in `deypay-core::experience`, `deypay-shared::notifications`, `deypay-finops::withdrawals` (activity filters, projector tick) and the web app.

### DEC-036 — Notifications are projected from durable events; delivery belongs to the shared email worker

**Decision.**
1. **Source.** Notifications are built only from `integrations.outbox_events` written in the same transaction as the state change: deposits (`DEPOSIT_CREDITED`), withdrawals and transfers (`WITHDRAWAL_COMPLETED/FAILED/CANCELLED`), legacy ledger transfers (`INTERNAL_TRANSFER_COMPLETED`), payment orders (`PAYMENT_*`), refunds (`PAYMENT_REFUND_*`) and support cases.
2. **Re-checked, never trusted.** `withdrawals.project_event` re-reads the authoritative record. An event whose record no longer has the announced state is recorded `STALE` and notifies nobody. A completion is therefore never announced before the deposit pipeline credited it or the chain evidence settled it; an order is "completed" only after its settlement deposit was credited (DEC-035), a refund only once credited.
3. **Exactly once, replay-safe.** Each event is decided once (`notifications.projected_events`, append-only). A notification is unique per (event, customer). The projector scans from a watermark minus 10 minutes, so transactions that commit late are still seen; re-running it adds nothing.
4. **Where it runs.** `withdrawals.project_notifications` runs inside the existing withdrawals lane tick (`deypay_withdrawal_executor`), after the financial work, in its own statement. A failure is logged and never fails or delays settlement. No new worker, container, broker, Redis or WebSocket.
5. **Email is queued, never sent here.** Each notification gets one `notifications.email_deliveries` row: `PENDING`, or `SKIPPED` with a reason (no verified email, closed account, preference). Rows expire after 24 hours. Batch 3's shared email worker (Brevo) claims them with `withdrawals.claim_notification_emails(limit, lease_seconds)` as the new role `deypay_notification_mailer` (preferences are re-checked at claim), renders them with `deypay_shared::notifications::render(template_id, data, origin)` and reports `SENT`/`RETRY`/`FAILED` with `withdrawals.finish_notification_email`. Nothing in settlement paths sends email. CI never sends email.
6. **Templates.** Four branded, responsive templates (`transaction_success`, `transaction_update`, `refund`, `support`) with escaped content and links only to the configured origin (`NOTIFICATION_APP_BASE_URL`, e.g. `https://deypay.app`; never compiled in; `http` only for loopback in local).

### DEC-037 — Notification preferences and marketing consent

- Optional transactional email topics: `payment_activity`, `receipts` (whether emails include amounts and counterparties), `status_updates`. Default on.
- Marketing topics: `market_updates`, `product_news`. Default off; switching one on requires `customers.preferences.marketing_consent`, else `NT422`. Batch 4 sends no marketing; any future marketing sender must require both consent and the topic flag (the API reports the effective value as `marketing_effective`).
- The account-wide `email_notifications` switch still gates every optional email.
- Required messages (security, sign-in, KYC, essential servicing) are not preferences and are Batch 3's; `notify(..., required => true)` bypasses topic preferences but never an unverified or closed account.
- In-app notifications are always kept.

### DEC-038 — Payment requests are single-use and paid by ordinary transfers

- A request is paid by the normal internal transfer path (quote → Auth confirmation → `POST /api/v1/withdrawals` with idempotency). It adds no money movement, fee, limit or eligibility rule of its own.
- `payments.payment_request_quotes` links quotes to the request. The status is derived from those quotes and their transfers: `PAID` only when a linked transfer is `COMPLETED` (chain-settled); `PROCESSING` while a quote is usable or a transfer is in flight.
- One payment at a time: quoting takes a row lock on the request; another payer's live quote or in-flight transfer refuses (`PR002`); the same payer's unconfirmed quote is revoked when they quote again. A failed or cancelled transfer re-opens the request.
- **Deviation recorded for owner review:** the token is stored in plain form alongside its SHA-256 so the requester can re-share it from any device. It grants only the public minimal view and the ability to start a normal, authenticated payment.
- Requests require an active username; 20 open and 50 per day per customer.

### DEC-039 — Support cases never change money

- Customer cases with ten categories, an append-only conversation, idempotent creation and rate limits (10/day, 10 unresolved, 20 replies/hour). Text only; no uploads.
- Ownership is enforced in every function; other customers' cases are indistinguishable from missing ones.
- Operator functions (`support_queue`, `support_case_detail`, `support_respond`) are for the Batch 5 admin UI, require `SUPPORT_CASE_VIEW`/`SUPPORT_CASE_RESPOND` through the bound operator login, audit every view and response, and allow internal notes the customer never sees.
- Nothing in the support schema or functions can touch balances, reservations, journals, payments or refunds; any money correction remains a dual-controlled resolution (DEC-035).

## Batch 2 — NGN payments, conversion and revenue · 2026-12-09 (DEC-030 – DEC-035)

Migration `202612090002_payments_and_conversion.sql`; code in `deypay-finops::payments`, `deypay-core::payments::orders` and the web app's payment flows.

### DEC-030 — Revenue architecture (owner-approved)

**OnSwitch confirmations, 2026-12-09.**
- There is no accumulated developer-fee balance, so `developer_recipient` is compulsory whenever a fee is sent.
- DEYPAY never calls `/developer/fees` or `/developer/withdraw`; no code path references them.
- Developer fees apply to on-ramp and off-ramp only:
  - on-ramp fees are paid in the destination crypto asset;
  - off-ramp fees are paid in the source crypto asset.
- Swaps take no fee parameters.

**The owner's 13 decisions, as implemented.**

1. **One revenue wallet.** One company OnSwitch revenue wallet per environment (`payments.revenue_wallets`). The DBA configures it under change control; DEYPAY never creates it, and it is never a customer wallet.
2. **Recipients.** Solana and Polygon recipient addresses for USDC and USDT (`payments.revenue_recipients`, one active per asset route).
3. **Native fees.** Native developer fees on on-ramp, off-ramp and Pay Anyone (an off-ramp).
4. **Fee rate.** 50 bps, sent to OnSwitch as `0.5` (percentage). `payments.pricing_policies` stores basis points; the adapter formats the percentage.
5. **No conversion fee.** The schema enforces `CONVERSION` ⇒ 0 bps, and swap requests carry no fee fields.
6. **No internal-transfer fee.** Unchanged from Batch 1.
7. **Execution-cost recovery.** Transparent recovery of the execution cost (DEC-031), never treated as revenue.
8. **Deposits.** Free.
9. **Uncollectable fees.** Not activated; Batch 1's `1170` records are preserved.
10. **Ledger.** The chart is preserved, including `1170`. New use:
    - `1150` treasury and `1180` pending settlement, per revenue instance `revenue.onswitch.<network>`;
    - `4120` on-ramp developer-fee revenue;
    - `4130` off-ramp and Pay Anyone developer-fee revenue.
11. **Inactive APIs.** No reliance on the inactive developer-fee APIs.
12. **Admin dashboard.** Batch 5 builds it. Batch 2 provides data and restricted, permission-gated reports only:
    - `operations.revenue_report` and `operations.reconcile_revenue` under `REVENUE_VIEW`;
    - no administrative financial endpoint and no public management interface.
13. **No extra custody infrastructure.**

**Fee lifecycle.**
- **Quoted and authorized.** The recipient and fee are persisted with the immutable quote.
- **Fail-closed recipient.** A fee-bearing quote is refused (`PY007`, shown as `SERVICE_UNAVAILABLE`) unless the recipient is configured and the executor has VERIFIED it. Verification compares the provider report with the registered canonical address using the route’s chain family. Valid EVM case variants match. Solana remains case-sensitive. Preserve reported address values and the evidence digest (202612150001).
- **The provider must disclose the fee.** A quote whose answer does not show the authorized fee and recipient is unusable (`PY010`).
- **Earned.** When the provider reports the payment completed: Dr `1180` / Cr `4120` or `4130`.
- **Collected.** Only when a receipt in the revenue wallet, bound to the payment by reference or transaction hash, is confirmed final on chain by the verifier login: Dr `1150` / Cr `1180`.
- **Receipts.** They never credit a customer, and one receipt settles one fee at most (no double counting).

**Order engine.**
- **One order engine** (`payments.payment_orders`) serves on-ramp, conversion, off-ramp and Pay Anyone.
- **Core has no provider credential.** Quotes, bank lookups and directory reads queue in `payments.provider_requests` and are answered by the withdrawals lane. Core waits up to about 12 s, then returns `PROVIDER_TIMEOUT`, so the customer retries.
- **Funding.** A spending payment is funded by one custodial transfer: a `payments.withdrawals` row linked to the order. The Batch 1 executor and chain verifier execute and settle it. Funding starts only after a confirmed initiation.
- **No database transaction stays open across a network call.**
- **Initiation outcomes.**
  - *Not sent:* retried with backoff; after 5 attempts the order is cancelled `PROVIDER_UNAVAILABLE`.
  - *Refused:* the order is cancelled and its reservation released.
  - *Lost answer:* `INITIATION_UNKNOWN`. The order is looked up by its reference and **never sent again**.
- **On-ramp and conversion output** is credited only through the existing deposit pipeline (chain finality, screening, `CUSTOMER_CREDIT`). An on-ramp debits nothing and needs no authorization token.
- **Recovery and reconciliation.**
  - Webhooks, status polling and paged payment-history recovery keep orders current.
  - `operations.reconcile_revenue` reconciles earned, collected and receipts.
- **KYC and eligibility** reuse the existing wallet and financial gates.

**API choices** (recorded in [API §27.8](../04-API-SPECIFICATION.md#278-implemented-contract-batch-2-dec-030--pending-owner-review); they differ from the earlier draft §§22–27):
- `network` is required on every quote.
- Off-ramp and Pay Anyone pay a saved, verified beneficiary (`beneficiary_id`) rather than raw bank details. A beneficiary comes from a verified lookup in the same session, and Cash Out accepts only a `self` beneficiary (account name matches the customer's own name).
- On-ramp orders take only `quote_id`.
- Each product has a `GET` detail route.
- FX accepts `source_amount` or `destination_amount`.
- Quotes and orders expose the beneficiary's `bank_code` for presentation.
- Beneficiaries are DeyPay-owned and sent to OnSwitch inline with each request, never stored at the provider.

### DEC-031 — Execution-cost recovery

- **What is charged.** Every custodial transfer (withdrawal, internal transfer and payment funding) charges `least(actual network cost, quoted maximum)`.
- **Settlement.** Settlement posts the amount plus the charged cost (plus any service fee), and releases the unused remainder of the reservation (`SETTLEMENT_REMAINDER`).
- **Records.** `charged_network_fee_minor` and `cost_release_journal_id` record the result.
- **Not revenue.** Recovered cost is never revenue, and funding transfers carry no service fee.
- **Customer view.** Receipts and activity show the actual cost charged.

### DEC-032 — V1 configuration

[`infrastructure/postgres/payments-v1-configuration.psql`](../../infrastructure/postgres/payments-v1-configuration.psql) is applied by the DBA with an `approval_reference`. It records:
- **Pricing.** 50 bps for on-ramp, off-ramp and Pay Anyone; 0 for conversion.
- **Funding cost.** The `PAYMENT_FUNDING` FIXED network-fee maximum, with no service fee.
- **Lookup policy.** 5 lookups an hour and 20 a day.
- **Revenue accounts.** `1150`/`1180` per revenue instance, and `4120`/`4130`.
- **Revenue wallet and recipients.** Configured only if their identifiers are passed. There is no default address.

Product activations remain separate approvals. **Actual corporate revenue collection is not live-verified** until a real production payment has been completed and reconciled.

### DEC-033 — DeyPay brand and bank logos

- **DeyPay logo.** The supplied `frontend/public/logo1.png` (the "D" mark) and `logo2.png` (full logo) are kept byte-for-byte.
  - `scripts/brand-assets.mjs` derives `public/brand/deypay-mark.png` and `deypay-logo.png`. It only trims transparent padding and scales down; the tests check that proportions match the artwork.
  - It also derives `app/icon.png` and `app/apple-icon.png`.
  - One component (`components/brand/logo.tsx`) serves every placement. The logo is dark purple on transparent, so dark surfaces show it on a light tile; it is never recoloured.
- **Receipts.** Every receipt (deposit, withdrawal, internal transfer and each Batch 2 payment) uses `ReceiptFrame`:
  - the full logo in the header;
  - the unaltered mark as a 5 % opacity watermark layered beneath the details;
  - a print action. Printing hides the app chrome and keeps the watermark.
- **Bank logos.**
  - **Presentation only.** OnSwitch's directory (`GET /api/v1/banks`) decides which institutions exist, with their names and codes.
  - **Resolution.** `lib/bank-logos.ts` resolves `public/banks/<country>/<code>.<ext>` by the provider's exact code as a string (leading zeros kept, 3- to 6-character and longer codes supported).
  - **Identity-bound.** A logo shows only when both the code and the institution name the provider returned for it equal the name recorded with the logo. The comparison ignores only Unicode form, case and spacing; there is no fuzzy or partial matching. A code the provider reuses, reassigns or gives to several institutions therefore shows the default icon, never another institution's logo.
  - **Independent of routing.** Payments are routed by code alone, and a logo is never evidence that an institution or account is verified. A missing logo never blocks anything.
  - **Manifest.** It records each asset's code, the provider's institution name, source and terms. The tests check every entry against the provider's directory snapshot.
  - **Fallback.** Any institution without an approved asset, or whose image fails, shows `public/banks/default.svg`, and an inline icon if even that fails.
  - **Default icon.** Lucide `landmark` (ISC licence), Lucide being the app's existing icon set. Everyicon's licence pages render only with JavaScript and could not be read, which is the brief's stated fallback case.
  - **Sourcing and coverage** are recorded in [WALLET-OPERATIONS.md § 15](WALLET-OPERATIONS.md#15-bank-logos-and-branding) and [BANK-LOGO-COVERAGE.md](BANK-LOGO-COVERAGE.md).
- **Account verification in the UI.** The lookup runs automatically once a bank and ten digits are entered:
  - a change discards any answer still in flight;
  - a number verified in the form is never looked up again;
  - the holder name is read-only;
  - nothing unverified can be saved.

### DEC-034 — Ambiguous provider institution codes fail closed

**Evidence.** The owner retrieved OnSwitch's production directory on 2026-12-09 (`GET /institution?country=NG&currency=NGN&channel=BANK`, HTTP 200). The snapshot is `backend/tests/fixtures/onswitch/institutions-ng-2026-12-09.json`:
- 367 entries and 364 distinct codes, each entry carrying only `code` and `name` (no country);
- 359 six-character codes, 6 five-character and 2 three-character codes, many with leading zeros (GTBank is `000013`, not the documentation's `058`);
- `090567` is returned for OK, Flutterwave and Orokam Microfinance Banks;
- `100010` is returned for Teasy International and Teasy Mobile;
- four names appear under two codes each: Ikire MFB (`090275`, `090279`), NET MFB (`90675`, `090675`), Paga (`100002`, `327`) and Randalpha MFB (`90496`, `090496`). Two of those pairs differ only by a leading zero, so codes must never be padded or normalised.

**Decision.**
- **One row per code.** The directory refresh stores one row per code exactly as issued. It no longer lets the last duplicate silently overwrite the others.
- **Ambiguous codes.** A code returned with names that differ beyond case and spacing is stored `ambiguous`, with every returned name recorded for operators. DEYPAY never picks one of them.
- **Fail closed.** `withdrawals.routable_institution` requires a code in the latest directory that is not ambiguous. Every money path checks it:
  - the bank list;
  - account lookup;
  - saving a beneficiary;
  - quoting and submitting off-ramp and Pay Anyone payments (`PY005`, shown as unavailable);
  - initiation, which cancels the still-unfunded order as `BANK_UNAVAILABLE` and sends nothing.
- **Unaffected banks** keep working.
- **Similar names under different codes** are distinct institutions to the provider. They are routed by code and never merged by name.
- **Source of truth.** The snapshot is a test fixture only; the runtime directory always comes from the provider.

**Open with OnSwitch.** Which institution each of `090567` and `100010` routes to, and whether duplicate codes will be corrected. Recorded in [BLOCKERS.md](BLOCKERS.md).

### DEC-035 — Payment lifecycle: settlement, refunds, uncertain initiation and receipt ambiguity

**Evidence.**
- OnSwitch documents `refund_address` ("refunds for failed/expired deposits") and the statuses `AWAITING_DEPOSIT`, `PROCESSING`, `COMPLETED`, `FAILED`, `REVERSED`, `SCHEDULED` and `BLOCKED`.
- It documents no refund reference, refund hash, refund amount or refund timing.
- `meta.hash` is described only as the "hash of the deposit transaction".
- It documents no guarantee that a lookup's `NOT_FOUND` means a transaction was never created.

**Decision.**
1. **Provider completion is not settlement.**
   - A provider `COMPLETED` on-ramp or conversion becomes `SETTLING`. The API and activity show it as `finalizing`, and the unified transaction status is `CONFIRMING`.
   - The provider's status is kept apart, as `provider_status`.
   - The developer fee is earned once, at provider completion, exactly as before.
   - The order becomes `COMPLETED` only when the deposit pipeline has credited a deposit that matches:
     - the same customer;
     - the provider's hash, in the deposit pipeline's canonical form (lower-case hex on Polygon, the exact base58 signature on Solana);
     - the destination asset and network;
     - the delivered amount.
   - The credit is linked once, in `settlement_deposit_id`, which is unique. Nothing is credited from the provider's answer.
   - An order still not credited after the stale interval is reported as `PAYMENT_DELIVERY_NOT_CREDITED`.
2. **Funded failures expect a refund.** When an off-ramp, Pay Anyone payment or conversion fails or is reversed after DEYPAY funded it:
   - A `payments.payment_refunds` case opens for the funded amount, sent to the `refund_address` DEYPAY gave at initiation.
   - The spent reservation is never released.
   - The case moves from `EXPECTED` to `DETECTED`, `VERIFYING`, `CREDITED` or `PARTIAL`, or to `MISMATCHED`.
   - After 72 hours it becomes `OVERDUE`.
   - `RESOLVED` is reached only by operator resolution.
3. **Refunds are correlated by evidence only.** Amount, address or timing alone never links a returning deposit to a refund.
   - A deposit is linked only by a dual-controlled operator resolution (`LINK_REFUND_DEPOSIT`) that cites an evidence reference and SHA-256.
   - Each deposit can serve at most one refund or settlement.
   - Linking never credits anything: the deposit pipeline alone credits, and the refund follows the deposit's status.
   - A short return stays `PARTIAL` until it is topped up or resolved with evidence.
   - Open, partial, overdue and mismatched cases are reported in every reconciliation run, whatever its period.
4. **Uncertain initiation is never resent and never cancelled on `NOT_FOUND` alone.**
   - The 15-minute `NOT_FOUND` cancellation is removed.
   - The order is looked up with bounded back-off. After 12 checks and at least 2 hours it moves to `UNDER_REVIEW` (`INITIATION_UNRESOLVED`), keeping its reservation, and is still looked up hourly.
   - A record found later goes through the normal initiation path, so the order is funded only once.
   - Operators may resolve it, under dual control with evidence:
     - `NOT_CREATED` cancels the order, releases the unspent reservation and watches for a late record for 7 days;
     - `RESUME_LOOKUP` returns it to `INITIATION_UNKNOWN`.
5. **Late records are recorded, never funded.**
   - A provider record that appears for a cancelled or expired order is kept in `payments.payment_late_records`, once per order and provider status. The order is never funded.
   - A late on-ramp `COMPLETED` (the customer paid after expiry) also asks the deposit pipeline to recover the delivery, which the pipeline alone credits.
   - Operators close a late record with `CLOSE_LATE_RECORD`.
6. **Ambiguous revenue receipts are held.**
   - A chain receipt that matches more than one payment is marked `AMBIGUOUS` and binds to none.
   - It is reported as `REVENUE_RECEIPT_AMBIGUOUS` until reconciled.
   - Failed and refunded payments never earn a fee.
7. **Operator resolutions.** `withdrawals.payment_review_queue`, `withdrawals.request_payment_resolution` and `withdrawals.decide_payment_resolution` are database functions for `deypay_ledger_controller`.
   - The proposer needs `WITHDRAWAL_REVIEW_REQUEST`, and a different operator needs `WITHDRAWAL_REVIEW_APPROVE`.
   - Every resolution carries an evidence reference and SHA-256.
   - There is no HTTP or admin endpoint; the back-office UI is Batch 5.
8. **Events for notifications (Batch 4).**
   - Orders publish `PAYMENT_SETTLING`, `PAYMENT_UNDER_REVIEW` and `PAYMENT_LATE_PROVIDER_RECORD`.
   - Refunds publish `PAYMENT_REFUND_*` on the aggregate `payments.payment_refund`.

## Batch 1 final corrections · 2026-12-09 (DEC-029)

**Owner decision — Polygon USDT in V1.** DEYPAY V1 supports four stablecoin routes: `solana:usdc`, `solana:usdt`, `polygon:usdc` and `polygon:usdt`. This supersedes the earlier hold on the PoS-bridged Polygon token (DEC-028 and the 2026-12-03 registry note).

- **Owner's live catalog, 2026-12-08.** `polygon:usdt` on network `POLYGON`, contract `0xc2132d05d31c914a87c6611c10748aeb04b58e8f`, 6 decimals, with wallet, swap, on-ramp and off-ramp support. The contract matches the DEYPAY registry.
- **On-chain check, 2026-12-09.** Read-only `eth_call` on `https://polygon.drpc.org` (chain 137, finalized block 98730611):
  - `decimals()` returns 6;
  - `symbol()` and `name()` both return `USDT0`, Tether's USDT0 upgrade of the same contract;
  - the address holds contract bytecode.
- **Registry.** `stablecoin-registry.psql` now registers the mapping VERIFIED with this evidence, and promotes an existing UNVERIFIED row in place (verification is final once made).
- **Activation.** Unchanged: nothing is enabled until the DBA enables the network and route and records the catalog check, capability, accounts, fees, limits and activations. Provisioning, balances, deposits, internal transfers, withdrawals, finality and reconciliation are asset-generic. USDT uses custody chart `1110`.

**Missed-webhook recovery reads all pages.** OnSwitch pages wallet history (`page`, `limit=100`) but documents no ordering, so recovery never skips on an assumed order.

- **Checkpoint.** Each custodial wallet has a durable cursor (`payments.deposit_history_cursors`). `deposits.record_history_page` records a page's receipts as hints and advances the cursor in one transaction, only from the page it expects. A page that is not the expected one is STALE and changes nothing.
- **Head pass.** Page 1 is read every 15 minutes.
- **Full pass.** Every page is read to the end, at most 5 pages per wallet and 10 per run, resuming from the checkpoint after any interruption. It runs:
  - on the first scan;
  - daily;
  - after a scan gap of an hour (downtime);
  - when a head page holds only never-seen receipts and more pages exist.
- **Failures.** A provider failure, including rate limiting, backs off 1 to 60 minutes without moving the cursor.
- **Duplicates.** Repeated or shifted entries are idempotent hints. An existing hint reports KNOWN.
- **Page cap.** A pass is capped at 2,000 pages and audited as truncated if it reaches the cap.
- **Crediting.** Hints never credit: the chain lane verifies each one and the deposit pipeline credits.

**Fee accounting for custodial transfers.** A withdrawal or internal transfer leaves the customer's own custodial wallet. The fees charged never move on chain, so DEYPAY earns them but has not collected them.

- **Revenue earned.** At settlement the fees become revenue: `4110` for withdrawals, `4100` for internal transfers.
- **Uncollected fees.** The fee tokens move from customer backing (`1100`/`1110`) to the new asset chart `1170` *Uncollected Fees in Customer Custody*, per custody instance. Customer backing therefore equals customer liabilities exactly.
- **Network cost.** The provider's actual network cost is expense `5100`. It is paid out of that transfer's fees (credit `1170`); any excess over the fees charged comes out of customer backing (credit `1100`/`1110`), so the custody shortfall check reports it.
- **Margin.** The realized margin of a transfer is its fees charged less its actual cost: the `1170` residue it leaves.
- **Collected funds.** Nothing is posted to treasury `1150`. No collection is recorded, because no collection route exists.
- **Reconciliation.** `operations.reconcile_custody_balances` compares the chain with backing plus uncollected fees. The per-customer shortfall check expects the wallet's own uncollected residue as well.
- **Fee settings.** Wallet-operation fee schedules stay data-gated as before (no rows, no quotes). Moving `1170` residue to a DEYPAY wallet is not implemented, and it must not be done by pooling or a treasury sweep (DEC-028 custody model).

**Revenue collection for Batch 2.** The retained OnSwitch documentation describes:

- `developer_fee` (percentage) and `developer_recipient` on on-ramp, off-ramp and swap quote and initiate requests, with automatic payout to `developer_recipient` (changelog, 2026-03-10);
- `GET /developer/fees` and `POST /developer/withdraw` in the OpenAPI.

Wallet transfers document no developer fee. The owner's authenticated live calls: `GET /asset` returned 200, and `GET /developer/fees` returned 404 `{"status":404,"message":"Resource does not exist","data":null}`. The account is verified, its legal documentation submitted and live access granted, so this is recorded as endpoint behaviour, not an onboarding or authorization blocker. Batch 2 must confirm two points with OnSwitch:

- whether `developer_fee` without `developer_recipient` accumulates anywhere;
- whether `/developer/fees` and `/developer/withdraw` remain in service now that automatic payout exists.

## Two environments, provider-backed wallet operations and token artwork · 2026-12-09 (DEC-028)

**Owner direction — two environments only.** DEYPAY has two operational environments: local development, which uses OnSwitch sandbox credentials, and production, which uses live credentials. There is no live-acceptance mode, acceptance allowlist, acceptance ceiling or acceptance-only configuration, profile, script or test. There is one provider implementation. The owner deploys to production and tests there personally. Ephemeral GitHub Actions databases remain the automated test environment. This supersedes every earlier instruction about isolated local live acceptance or an OnSwitch acceptance mode.

**PV001 (undeclared provider environment).** The guard stays. A database declares its environment once and the declaration is never mutated:

- **Local:** `dp provider-env sandbox`. It refuses unless `APP_ENV=local`.
- **Production:** the database administrator's declaration in [RUNTIME.md](RUNTIME.md). `dp` refuses to declare production.

Each provider-facing worker lane reads `integrations.environment_status()` every 30 seconds. If the environment is undeclared or does not match the lane's configured OnSwitch environment, the lane reports not ready, skips its jobs and logs the action to take. It no longer runs jobs that each fail with PV001.

**Internal transfers (Send to a DEYPAY user).** These engineering choices are pending owner confirmation:

- **Execution on chain.** OnSwitch moves the funds from the sender's custodial wallet to the recipient's custodial address on chain. A transfer is stored as a `payments.withdrawals` row with `recipient_user_id`. It uses the withdrawal quote, confirmation, reservation, provider execution and chain-verification lifecycle.
- **One credit path.** The recipient is credited only by the deposit pipeline: a verified, final and screened chain transfer to their address. A completed transfer leaves a recovery hint that prompts the chain observer. A hint never credits, so the recipient cannot be credited twice.
- **No automatic resend.** An ambiguous submission is never sent again automatically.
- **Fees.** Fees come from an approved `INTERNAL_TRANSFER` fee schedule and the provider's actual network fee.
- **Activation.** Internal transfers need a per-route `payments.internal_transfer_activations` row and an approval reference. Nothing is seeded.
- **Legacy transfers.** Earlier ledger-only transfers are labelled `LEDGER_TRANSFER` in activity.

**Custody parity.** DEYPAY never overwrites the ledger from the provider or the chain:

- **Chain.** The chain verifier records the custodial on-chain balance. A balance lower than the ledger requires, after in-flight transfers, opens a `payments.custody_shortfall`. While a shortfall is open, spending of that asset is refused (`BALANCE_UNDER_REVIEW`). The shortfall closes when parity returns.
- **Provider.** Provider balances from `GET /wallet/{id}/balance` are recorded only as reconciliation evidence.

**Missed webhooks.** The withdrawal worker reads OnSwitch wallet history for receipts, and the chain observer verifies each one. A webhook or history entry alone never credits.

**Software KEK custody.** `dp custody-kek init|rotate|backup|restore` generates and manages the AES-256-GCM software KEK set and registers root keys. `CUSTODY_KEK` is comma-separated; the supervisor writes one version per line to the custody signer's protected file.

**Token artwork.** By owner direction, the four token and network PNGs (sourced from CoinGecko) are served locally from `frontend/public/tokens/` without a visible "Powered by CoinGecko" credit. The deployed image now ships `public/`, and the logos are served unoptimized. The applicable licence and issuer-mark terms remain unverified; see [BLOCKERS.md](BLOCKERS.md).

**Owner evidence (2026-12-08):**

- **Asset catalog.** `GET https://api.onswitch.xyz/asset` returned 200. It listed Solana and Polygon USDC and USDT, each supporting wallet, swap, on-ramp and off-ramp, with 6 decimals. (Polygon USDT was then held as an unverified bridged asset; superseded by DEC-029.)
- **Polygon RPC.** `https://polygon.drpc.org` reported chain 137, finalized block 98701389, hash `0x4fe00552f3c92532e6fd10d1b80e43abbcd7fab2d58649f06c150d84e3089f35`.
- **Solana RPC.** `https://api.mainnet.solana.com` reported genesis `5eykt4UsFv8P8NJdTREpY1vzqKqZKvdpKuc147dw2N9d`, finalized slot 479107414.

Migration `202612090001_provider_backed_wallet_operations.sql`. Operations: [WALLET-OPERATIONS.md](WALLET-OPERATIONS.md) · [LOCAL-DEVELOPMENT.md](LOCAL-DEVELOPMENT.md).

## Enrollment password policy and screening availability · 2026-12-08

**Owner-approved product decision.** This is not a claim of strict NIST SP 800-63B alignment. It supersedes the *Provisional password policy* row below.

The policy applies to registration, password reset and any future password change. It never applies to sign-in, so existing passwords keep working.

- **Length.** 8–128 characters, counted as Unicode scalar values on both the frontend and the backend.
- **Composition.** At least one uppercase letter (ASCII A–Z), one lowercase letter (ASCII a–z), one number (ASCII 0–9) and one special character (Unicode punctuation or symbol).
- **Screening and hashing.** Compromised-password screening is mandatory. Passwords are hashed with Argon2id.
- **Expiry.** There is no periodic expiry.
- **Exact value.** The password is never trimmed, transformed or truncated. The 64 KiB request byte limit is unchanged.
- **Interface.** A visibility toggle, real-time requirement checks, and support for pasting and password managers.

Engineering choices made to implement it, for review in PR #42:

- **Lowercase screening comparison.** Screening compares the SHA-256 of the exact password and of its lowercase form. The lowercase form is used for that comparison only.
- **Degraded screening.** A missing, corrupted or expired dataset no longer stops Core or Auth from starting. Registration and reset completion return 503; a refused reset does not consume its link. Sign-in, sessions and every other workload continue. The verifier retries loading the dataset at most every 5 seconds, logs `screening="degraded"` and logs recovery. `dp health` reports the state.
- **Local dataset.** The local and test dataset no longer expires. It is the pinned Django list, plus deterministic policy-shaped variants of its 1,000 most common alphabetic entries, plus a committed supplement. Each part and the derived file are pinned by SHA-256 (59,009 entries). It is workstation test coverage, not production coverage.
- **Hosted freshness.** Hosted environments must still configure `DEYPAY_SCREENING_VALID_UNTIL_UNIX`.

Still subject to approval as separate decisions:

- **Production screening.** The source and corpus (HIBP is only a candidate), normalization, release integrity and freshness deadline.
- **Production MFA** (SEC-AUTH-005).

[Security SEC-AUTH-003](../06-SECURITY-COMPLIANCE.md#sec-auth-003--password-policy) · [Local Deployment Guide §6.1](LOCAL-DEVELOPMENT.md#61-password-policy-and-local-screening)

## Local Docker authentication and email outbox · 2026-12-08

On 2026-12-07 the owner directed completion of the local Docker deployment with fresh customer accounts, and the retirement of the native Windows environment without migrating its data. Engineering reuses the loopback workstation policy that the owner approved on 2026-11-26. The approval references continue to state that no hosted approval exists. The policy values are:

- `CONTACT_VERIFIED` sign-in;
- 900 s idle and 28,800 s absolute sessions, and 30 s assertions;
- 30 logins per minute and 5 per identifier;
- the sandbox Argon2id profile (19,456 KiB, 2 passes, 1 lane, 2 slots);
- admission limits of 30 per operation and 5 per subject;
- 30 registrations per minute;
- the pinned Django common-password digests. Their earlier 30-day validity was removed for local use the same day; see the entry above.

New engineering choices, pending owner review in the PR:

- The browser origin changes from `https://127.0.0.2:8443` to the Docker ingress `https://localhost:<HTTPS_PORT>`.
- Each installation gets a fresh release UUID, signing key and email token keys. The native environment's key is not reused.
- Local delivery uses an in-image `outbox` adapter. It writes into a dedicated Docker volume owned by the Email UID with mode 0700, and is restricted to `local` and `test` in both the supervisor and the worker. This replaces the Cargo example and adds no container or provider.
- `local-auth` detects every conflict (release, Core/Auth mismatch, signing key, environment, origin or port, protected credentials) with read-only checks before its first change. A refused run changes nothing.

None of these choices is a staging or production approval. [Local Deployment Guide §6](LOCAL-DEVELOPMENT.md#6-enable-local-authentication-registration-and-email)

## Single backend deployment · 2026-12-06

The owner selected one Rust workspace, one backend image and one backend service per environment. Core, Auth and FinOps have distinct OS and PostgreSQL identities. FinOps keeps separate custody, execution and evidence processes. PostgreSQL owns durable scheduling and the double-entry ledger. New products and provider adapters extend the workspace. This decision supersedes earlier multi-service release packaging.

The owner assigned `payments.confirm_transfer_authorization` and `withdrawals.confirm_withdrawal` to Auth alone among runtime logins. Core submits accepted terms and the matching proof through the existing customer functions. Preserve session binding, expiry, single consumption, replay handling and the applied migration history. [Runtime contract](RUNTIME.md)


[Roadmap §51](../08-IMPLEMENTATION-PLAN.md) owns DEC-001 through DEC-015. Use its IDs when recording evidence here. The live route, fees, custody and refund terms remain open. No external approvals are recorded in this repository.

| Topic | Current basis | Engineering consequence |
|---|---|---|
| Owner-approved Test Strategy v1.1 · 2026-11-26 | The project owner approved [DP-TEST-007 v1.1](../07-TEST-STRATEGY.md) on 26 November 2026 as the engineering testing baseline. GitHub Actions is primary for expensive or broad verification; the policy covers exact-commit checks, agent CI monitoring and failure logs, minimal local testing, security and resource constraints. | Claude, Codex and future agents follow §§41 and 51–54. They verify the exact commit and all required jobs, inspect and resolve attributable failures, and report only actual results. Local testing remains targeted or environment-specific; missing CI access is reported and never treated as success. |
| KYC review and provider policy · IMP-P4-001–004 / 009 | PRs [#5](https://github.com/Kenule-Africa/Daypay/pull/5)–[#7](https://github.com/Kenule-Africa/Daypay/pull/7) implement and test the accepted state machine, service, provider port and local/test mock. PR #10 records cycle-specific owner approval for its public status mapping and KYC write-audit/submission-time behavior, but is draft, open and unmerged. | The scoped PR decisions are not external Compliance/Legal approval or production policy. Provider-result mapping, required human review, reviewer permissions, expiry/re-verification, provider failure/retry handling, reasons, submission requirements and document rules remain unresolved. Further KYC verification implementation is held until the owner authorizes resumption after account UI and internal transaction validation. These foundations do not grant financial eligibility. |
| KYC provider capabilities and Phase 8 boundary · DEC-006 / IMP-P4-003 / 004 / IMP-P8 | PR #7 implements `IdentityVerificationProvider` and a deterministic local/test mock; PR #10 does not activate a real provider. No written capability evidence, production adapter, credentials, webhook verification or provider approval is recorded. | DEC-006 remains open. KYC provider implementation is deferred. Before resumption, Product/Compliance must approve identity/document and result policies; Engineering must verify written provider capabilities; Security must approve authentication/callback controls. Coordinate future adapters with the Phase 8 framework. Provider results must not automatically approve/reject a customer. |
| MVP contact verification · IMP-P3-001–003 | On 2026-11-20 the product owner required email verification and phone collection, and deferred phone OTP until after MVP. DEYPAY owns authentication and KYC. Baseline `d29fbfdea482c8ad7d3b4426a2440e0b6c95ccc3` and Actions run `44744811033` demonstrate the technical acceptance: only the email intent is queued, email proof advances contact status, and phone verification remains unchanged. | Enqueue only the email intent. A valid email proof advances initial contact status while the phone stays unverified. Historical phone evidence is preserved. KYC and financial eligibility keep their separate gates. This decision supersedes the two-intent description in the archived DEP-LEG-004 v1.0 engineering draft. IMP-P3-002 remains In testing for real staging delivery; IMP-P3-003 remains deferred. |
| Email verification delivery · IMP-P3-002 | Product selected Resend and `DEYPAY <deypay@kenuleafrica.xyz>`. DEYPAY owns identity and verification. | Use the documented HTTPS send operation and a stable outbox UUID as the message idempotency key. The default challenge lifetime is 15 minutes and caps at one hour. PostgreSQL controls consumption and retry state. The application origin comes from deployment configuration. [Resend send API](https://resend.com/docs/api-reference/emails/send-email) · [Idempotency](https://resend.com/docs/dashboard/emails/idempotency-keys) · [Errors](https://resend.com/docs/api-reference/errors) |
| Implementation authority | Product owner directed implementation using document 08 on 2026-11-18 | Use the existing tasks and phase exit criteria. Formal baseline and production sign-offs have separate owners. |
| Owner direction A — production-intended engineering · 2026-11-25 | Repository owner confirms DEYPAY is the actual product, not a prototype. Internal testing verifies the deployment-intended architecture; test doubles may validate it but must not replace real product features. | Build intended production services and infrastructure from the start. Do not add temporary business endpoints, duplicate services, disposable authentication or a throwaway transaction engine. This is a product/engineering direction, not a security or release approval. |
| Owner direction B — customer accounts before financial development · 2026-11-25 | Complete registration, email verification, secure login, server-side sessions, logout, password recovery/reset, username uniqueness, profile retrieval/editing, profile-image management, session revocation, applicable abuse protections and security/integration tests before financial development. Phone OTP remains deferred under the existing MVP decision. | Preserve existing task IDs. The owner has authorized the next cycle for IMP-P3-007/011 (Codex) and IMP-P3-009/010 (Claude); other Phase 3 work remains unassigned. Profile images are a scoped IMP-P3-010 extension, not a new task. |
| Owner direction C — first integrated frontend · 2026-11-25 | After account-backend readiness, deliver the first account UI in the existing Next.js application using real APIs: registration/email verification, login/recovery, initial dashboard, profile/settings, profile-image management after its API/storage contract review, sessions and errors. | Use existing P1-004 and Phase 17 sections as the formal account-frontend milestone; do not create duplicate tasks or an unassigned task ID. Do not use disconnected mock endpoints or invent balances/transactions. |
| Owner direction D — transaction development · 2026-11-25 | After the account UI is implemented and tested, build the production-intended financial architecture using existing wallet, ledger, orchestration, idempotency, authorization, limits, provider and reconciliation specifications. Internal verification must exercise the same implementation intended for deployment with isolated development/test conditions and authorized provider test environments. | No fake transaction engine or throwaway transaction endpoint. Internal testing is not production activation. No live financial execution before applicable KYC, eligibility, regulatory, partner, provider and security gates are satisfied. |
| Owner direction E — defer further KYC verification implementation · 2026-11-25 | Suspend customer-facing KYC verification, identity-document collection, NIN/licence/passport checks, document uploads, provider activation and related implementation until after the first UI and internal transaction validation, then await owner authorization. Preserve accepted Phase 4 work and PR #10 foundations. | Development hold, not cancellation of KYC requirements and not approval for unrestricted financial operations. PR #10 remains open/unmerged and its implementation is not available on `main`. |
| Owner direction F — account identity vs financial eligibility · 2026-11-25 | Creating/managing an application account and ordinary non-financial account activity do not require KYC. Authentication and profile management are independent of KYC approval. KYC approval and financial authorization remain separate; proposed Nigerian methods are NIN, driver's licence and international passport. | Keep every applicable financial operation gated by approved eligibility and compliance controls. Regulatory sufficiency, exact identity-data requirements and provider support for proposed methods remain unverified; do not describe them as approved. |
| Scope and NGN model | FRS §§6, 13–17 and architecture §3 | Customer wallets are USDC and USDT. NGN supports funding, conversion and settlement. Pay Anyone is required and can use simulated execution. |
| Custody review | Architecture §§13, 46.1 and security §16 | Third-party custody is the design assumption. The legal custodian, key control, safeguarding and recovery evidence remain outstanding under DEC-004. |
| Owner-directed secure custody foundation · 2026-12-02 | The owner directed a custody foundation because OnSwitch's wallet creation would hand DEYPAY raw private keys. It is not a roadmap task, and DEC-004 (custodian, key control) remains open. Design and threat model: [CUSTODY.md](CUSTODY.md). | Engineering choices pending Security review: XChaCha20-Poly1305 per-record DEKs, with associated data binding record, customer, network, address, algorithm and encryption version. DEKs wrapped by a root-key protector outside PostgreSQL; none is selected, so the signer fails closed. A separate signer process and database role; operators use the Phase 5 login binding with new `CUSTODY_PROTECT`, `CUSTODY_REQUEST` and `CUSTODY_APPROVE` permissions. One-operator protective actions (freeze, suspend, revoke); two-operator activation, resumption, rotation, retirement, compromise, recovery and unfreeze. Requests are valid for 5–1440 minutes, an engineering bound. Signing authorizations use operation `WITHDRAWAL` (the payments transaction type), require funds `RESERVED` and expire with the customer's proof. A DBA-written signing activation sets a per-operation ceiling per token and network. A restore always quarantines. Chain signing and OnSwitch key import stay disabled. |
| Owner-approved financial ledger architecture · 2026-11-26 | The product owner approved DEYPAY's permanent ledger decisions for Phase 5: an authoritative internal double-entry ledger independent of providers; immutable posted journals; independent USDC and USDT; NGN for settlement, conversion, treasury and payouts without a customer NGN wallet; exact integer arithmetic (six decimals for USDC/USDT, two for NGN, verified per-network token precision, no silent rounding); separate available and reserved liability accounts; reservations against double spending; no automatic release or unsafe retry after an unknown or timed-out external outcome; idempotent accounting events; compensating corrections; reconstructable, reconcilable positions; explicit fee and rounding accounting; authorization, restriction, KYC and compliance gates; providers never authoritative for balances. Reconciliation is continuous, daily once live, records discrepancies, restricts affected operations and never force-matches provider statements. | Binding engineering requirements, not provisional choices. Custody agreements, regulatory approval, verified provider capabilities, statutory accounting policy and live financial permissions remain separate gates and are not implied. |
| Phase 5 ledger implementation · IMP-P5-001–017 | Implemented in migration `202611260001`. Writes occur only in SECURITY DEFINER functions owned by NOLOGIN `deypay_ledger_owner`; `deypay_ledger_poster` (workflows), `deypay_ledger_controller` (finance operations) and `deypay_ledger_reader` (reporting) receive EXECUTE or SELECT only, and `deypay_app` receives nothing. A deferred constraint rejects any journal that does not balance per asset at commit; journals, entries and events are append-only for every role. Balances lock in account-id order; an advisory lock on the (economic event key, posting purpose) identity serializes duplicate deliveries. | The §7.2 chart is seeded as the proposed operational subledger; statutory mapping stays with Finance under DEC-015. Workflow postings may credit but never debit customers or touch reserved accounts; reserved balances change only through reservation functions. The database refuses customer spending unless the customer is KYC_APPROVED, unrestricted, has an ACTIVE wallet and the asset is not on hold; the shipped `NoApprovedPolicy` gate refuses all customer movements until the eligibility policy is approved. Reversals and adjustments require maker-checker approval by distinct holders of seeded `audit.admin_permissions`; a reversal that would overdraw opens a recovery case. A critical liability shortfall automatically places the asset on hold until its case is resolved. |
| Owner provider strategy · 2026-11-27 (Phase 6 assignment) | The product owner confirmed that Nuvion is DEYPAY's first intended infrastructure integration and ImportaPay is retained as an alternative provider candidate. DEYPAY must stay provider-independent: it owns customer identities, the authoritative ledger, wallet records, lifecycle decisions, internal operation identifiers, routing and reconciliation, and must support controlled switching without changing the ledger. | Product direction only. It is not verified provider capability, a commercial agreement, custody approval or production approval. Provider code stays inside adapters behind canonical ports; provider references are mapped, never used as DEYPAY identities. Existing addresses keep their original provider; switching affects only new operations; an uncertain operation is never repeated through another provider. Both providers are recorded as `CANDIDATE`, not approved or enabled, with no capability. Evidence and approvals are tracked in [PROVIDER-CAPABILITIES.md](PROVIDER-CAPABILITIES.md) and [BLOCKERS.md](BLOCKERS.md). |
| Owner provider strategy update: OnSwitch-first and real-sandbox integration · 2026-11-29 | The product owner selects OnSwitch as DEYPAY's first intended infrastructure provider; Nuvion and ImportaPay remain alternative providers. Decisions: (1) DEYPAY maintains its own customer identity, wallet records, financial ledger, transaction orchestration and reconciliation; (2) provider-specific functionality is isolated behind replaceable adapters; (3) Solana is the preferred initial network, with Polygon planned; (4) initial planned assets are USDC and USDT; (5) DEYPAY intends to manage its custodial key security and signing responsibilities; (6) the same production-intended provider implementation is used for sandbox and production; (7) actual OnSwitch sandbox integration is required for provider acceptance; (8) no mock provider implementation is built as a substitute for real provider integration; (9) sandbox and production credentials, databases, wallet data and activation permissions remain isolated; (10) production activation requires separate technical, custody-security, regulatory and operational approvals. **Update 2026-12-03:** the owner reports that the account is verified and an authenticated `GET /asset` succeeded outside CI. This updates account access only; no capability stage, full sandbox acceptance or production approval changes. |
| Phase 6 wallet implementation · IMP-P6-001–010 | Implemented in migration `202611261401`. Registries (assets, networks, token contracts, providers, capabilities) are written only by the database administrator, with immutable identities and an append-only change history. USDC/USDT (6) and NGN (2) are seeded under the 2026-11-26 owner decision; no network, contract or capability is seeded. Customer wallet functions are SECURITY DEFINER functions owned by NOLOGIN `deypay_wallet_owner`, which reaches the ledger only through `open_customer_accounts`, `customer_balance`, `asset_controls` and `authenticated_operator`; `deypay_app` gains no table or ledger access. Provider results and address verification are recorded only by `deypay_wallet_provisioner`. | Engineering choices pending owner confirmation: (1) wallet eligibility equals session eligibility (CONTACT_VERIFIED through KYC_APPROVED with a verified email); (2) wallets are created automatically, atomically and idempotently on the customer's first wallet read; (3) RESTRICTED blocks outbound movement while SUSPENDED blocks all activity, and both keep the wallet visible; (4) deposit addresses conservatively require KYC approval and the asset's `CUSTOMER_CREDIT` activation; (5) one on-chain address (with memo) belongs to one customer and one provider for ever, shared across that customer's tokens; (6) a provider is routed only when it is approved and enabled and its capability rows are production-enabled, available and operational. Under the precedence in [PROVIDER-CAPABILITIES.md](PROVIDER-CAPABILITIES.md), an `UNSUPPORTED` or non-operational row at any applicable scope excludes the provider, even against a narrower approval. Otherwise the most specific scope decides and its rows must agree, with ordering by priority and then provider code. A pending address request is revalidated before submission ([PHASE6-WALLET-REVIEW.md](PHASE6-WALLET-REVIEW.md)). Wallet existence never permits moving funds. |
| Phase 7 internal transfers · IMP-P7-001–010 | Implemented in migrations `202611271601` and `202611271602` on the Phase 5 ledger (`ledger.transfer_between_customers`) and Phase 6 wallets. Payments functions are SECURITY DEFINER functions owned by NOLOGIN `deypay_payments_owner`, which reaches the ledger only through `transfer_between_customers` and `asset_controls` and the wallets only through `customer_eligible` and `transfer_wallets`; `deypay_app` executes seven customer functions and writes no table. Authorization follows API §20.6 with the Phase 2 challenge and proof tables; only the proof's SHA-256 digest is stored. Execution, proof consumption, the ledger journal, completion and the idempotency record commit together; a refusal leaves no record. The application `FinancialGate` is applied before accepting a financial operation, and the shipped `NoApprovedPolicy` refuses every transfer. | Engineering choices pending owner confirmation: (1) a recipient must be KYC-approved, unrestricted and wallet-eligible to receive, and a RESTRICTED wallet still receives; (2) resolution shows the profile first and last name as `display_name`; (3) verification is explicit confirmation of the displayed terms because no step-up method is approved (DEC-002), the challenge lives 5 minutes and the proof 2 minutes, and a new challenge revokes the session's earlier open one; (4) the fee is zero and constrained to zero until DEC-010; (5) recipient lookup is exact-match only, charged to a per-customer budget the DBA records (none means disabled), and misses count; (6) Idempotency-Key is 8–128 of `A–Z a–z 0–9 _ . : -`, scoped to customer and operation, and records are never deleted; (7) the optional description is at most 140 characters and part of the authorization binding; (8) public references are `DP-` plus 16 random hexadecimal characters; (9) history lists internal transfers only, newest first, 20 per page by default and at most 100, with the last transaction ID as cursor. Windowed limits are not implemented: they belong to held IMP-P4-007 and DEC-011, and the per-operation ceiling recorded with the `CUSTOMER_TRANSFER` activation is enforced by the ledger. |
| Phase 8 provider framework · IMP-P8-001–014 | Implemented in migration `202612010001` by extending the Phase 2 integration tables, with roles and grants in `provider-roles.psql` and `provider-grants.psql`. The OnSwitch adapter follows the official documentation only (<https://docs.onswitch.xyz/>; pages cited in [PROVIDER-CAPABILITIES.md](PROVIDER-CAPABILITIES.md)). | Engineering choices pending owner confirmation: (1) operation lifecycle CREATED → VALIDATED → READY → SUBMITTING → SUBMITTED/PENDING/UNKNOWN → CONFIRMED/FAILED/REJECTED. SUBMITTING returns to READY only when the request certainly never left. Anything uncertain becomes UNKNOWN and is resolved by lookup, never resubmitted. Terminal states have no exit, and contradictions flag the operation for review without changing it. (2) Each database declares its provider environment once (`integrations.provider_environment`), and every provider function refuses callers configured for the other environment. Because OnSwitch's sandbox and live keys share one host, `ONSWITCH_ENVIRONMENT` must also be declared and must match `APP_ENV` (production only in production). (3) OnSwitch signs webhooks with its service key, so webhooks are verified by a separate `deypay-provider-webhooks` listener with its own login (`deypay_provider_webhooks`); the customer API never holds the key. (4) Event identities, since OnSwitch sends no event IDs: payments `payment:{reference}:{status}:{updated_at}`, wallet movements `wallet:{wallet}:{type}:{hash}:{asset}:{amount}`, anything else `payload:{sha256}`. The unsigned `x-switch-timestamp` is not trusted for replay protection; duplicates are absorbed by these identities. (5) Webhook data is minimized: beneficiary details and free text are never stored, only allow-listed scalars and the body's SHA-256. (6) Only COMPLETED and FAILED settle an OnSwitch payment. AWAITING_DEPOSIT, PROCESSING and SCHEDULED are in progress; REVERSED, BLOCKED and undocumented statuses go to review. `data: null` on a lookup is weak NOT_FOUND evidence, never proof of non-execution; an answer without a `data` field is an invalid response. (7) For a state-changing request, only HTTP 400/401/403/404/422 prove it was not executed; any other failure after sending is uncertain. Nothing retries automatically. (8) There is one OnSwitch account per environment; the account scope is the environment name. (9) OnSwitch is seeded as a `CANDIDATE` provider only. Production dispatch requires an `APPROVED`, enabled provider and `PRODUCTION_ENABLED` rows; sandbox dispatch requires an evidenced sandbox row. (10) Wallet creation is not implemented until a custody model is approved. None of this is a capability, custody, contractual or production approval. |
| Phase 9 stablecoin deposits · IMP-P9-001–010 | Implemented in migration `202612021001` on the Phase 5 ledger, Phase 6 wallets and Phase 8 provider framework, with roles and grants in `deposit-roles.psql` and `deposit-grants.psql`. Ledger spec §§13, 25.2; database design §16; API §§19, 38; SEC-DEP-001–008. | Engineering choices pending owner confirmation: (1) a provider webhook is an observation only; deposit identity (network, transaction and EVM `log:<n>` or Solana `ix:<n>[.<m>]`) and finality come only from chain evidence recorded by `deypay_deposit_observer`, so provider-only deposits stay provisional and are never credited. (2) Finality needs the observer's attestation under the network's documented policy and, where `required_confirmations` is set, at least that many confirmations; a network with neither a count nor a policy reference is never final. A finalized transfer that moves block or loses finality is a contradiction. (3) Every deposit needs an explicit CLEARED screening decision by an operator holding `DEPOSIT_SCREENING_DECIDE`; nothing is cleared automatically, a decision is final, one operator decides (no dual control), and an operator never decides their own deposit. (4) Deposits to addresses that are not ACTIVE, on token mappings that are not enabled and verified, or with amounts not exactly representable at accounting precision are recorded and held for review; nothing is posted to suspense automatically. (5) The credit debits Custody USDC or USDT Assets (1100/1110), instance `<provider>.<network>` opened by an operator, and credits the customer's available account; event `DEPOSIT_CREDITED`, purpose `DEPOSIT_CREDIT`, key `deposit:<network>:<transaction>:<index>`. (6) At credit time `wallets.lock_receive_blocker` first takes the per-customer eligibility guard shared, then the wallet row shared, before reading status and restrictions. Triggers serialize customer status and restriction changes exclusively against that guard. This closes the P9-REV-001 credit race; the same synchronization is still missing from internal transfers and reservations, which must remain disabled until fixed (see [BLOCKERS.md](BLOCKERS.md)). Wallet, account, KYC and restriction blocks send a deposit to review; activation, holds, network and missing custody accounts wait, retried with backoff of at most one hour. A ledger refusal (ceiling, closed account, event conflict) sends it to review. (7) A chain report that a transfer failed sends the deposit to review for an operator to confirm, instead of failing it automatically. (8) A credited deposit contradicted by chain evidence enters REORG_REVIEW and raises `DEPOSIT_REORG_DETECTED`; no asset hold or reversal is automatic, and REVERSED is recorded only after an approved Phase 5 correction has posted the reversing journal. (9) Customers see public statuses and coarse stages only; review and screening reasons are never shown, and a rejection looks like any other failure. (10) Provider network labels map to DEYPAY networks only through `integrations.provider_networks`, written by the DBA. (11) Deposit history: newest first by detection time, 20 per page by default and at most 100, cursor = last deposit ID. (12) The QR code encodes only the address; networks that need a memo show no QR. (13) Worker crediting runs only with `DEPOSIT_CREDITING_ENABLED=true`. None of this is a provider, chain-source, compliance, accounting or production approval. |
| Owner direction — complete wallet functionality and OnSwitch end-to-end · 2026-12-03 | The owner assigned the complete wallet build on `feat/deypay-complete-wallet-onswitch` with binding decisions: (1) OnSwitch executes withdrawals; DEYPAY builds no local signing engine. (2) Withdrawals use the existing session authorization; no new PIN, passkey or TOTP. (3) Deposits and withdrawals use both provider webhooks and chain RPC. (4) Wallet keys are protected with AES-256-GCM under DEYPAY's own software KEK; no AWS/GCP/Azure KMS or other paid key service at this stage. (5) Real CoinGecko token icons. No fund-moving sandbox test runs without explicit authorization. | Implemented as recorded in [WALLET-OPERATIONS.md](WALLET-OPERATIONS.md). Decision (4) supersedes the custody foundation's "no file master-key fallback" rule for the software KEK only; the residual risk is recorded in [BLOCKERS.md](BLOCKERS.md). Route A chain signing stays unbuilt. |
| Owner direction — restore CoinGecko wallet artwork · 2026-12-04 | The owner reaffirmed the requirement to use real CoinGecko token and network icons. The four local PNGs are restored, with visible linked "Powered by CoinGecko" attribution wherever the artwork is displayed. | This supersedes the temporary neutral-mark fallback, not the unresolved compliance requirements. The applicable plan, redistribution and caching/refresh conditions, and issuer-mark permissions remain unverified; production distribution stays blocked pending Legal confirmation or an appropriate license. |
| Complete-wallet engineering defaults · IMP-P10, IMP-P9-001, IMP-P15-001/003 — pending owner confirmation | Chosen where the specifications left the value open: one custodial OnSwitch wallet per customer and environment, named `deypay-wal-<uuid>` as its only recovery key (OnSwitch has no idempotency); withdrawals leave from the customer's own custodial wallet (no treasury wallet); quotes live five minutes and confirmation proofs two; the fee model is a flat amount plus basis points with a minimum and optional maximum, and a network fee either FIXED or the provider's USD estimate at stablecoin par plus a buffer (estimate at most ten minutes old); per-transaction, 24-hour and 30-day limits are all required (minimum optional) and none is seeded; an uncertain submission is never resent, a refused submission absent from the wallet history after ten minutes is released, and anything else needs two operators; settlement only on final chain evidence recorded by the separate verifier login (sandbox transfers therefore never settle); activity reports customer-facing stages only; explorer links are built from the hash (Polygonscan, Solscan), never taken from the provider; the phone tab bar drops Preferences (reachable from the overview) to fit Activity. API contract choices marked ◆ in [API §21.6 and §28.7](../04-API-SPECIFICATION.md): the quote carries its confirmation challenge; fees split into network and service fees; a customer-facing `stage` instead of `status`; withdrawal history, detail and cancel routes; and the unified history at `GET /api/v1/activity` beside the unchanged `/api/v1/transactions`. | The owner confirms or replaces each default. Fees, limits and ceilings are values Finance and Compliance set as data, not code. |
| Owner decision — automatic wallet onboarding · 2026-12-05 | Customers never request a wallet or address. Once a customer's email is verified and the account is eligible (not restricted, suspended, closed or KYC-rejected), the custody signer's sweep creates the wallet profiles and provisions the custodial OnSwitch wallet and its addresses **without waiting for KYC** (owner choice "create now, show after KYC", 2026-12-05). The Phase 6/9 deposit gate (`wallets.deposit_blocker`: KYC approved, deposits enabled, `CUSTOMER_CREDIT` activation) still decides whether an address is **shown** and whether a deposit is **credited**. Engineering defaults: at most five automatic attempts per route, retried 5, 10, 20, then 40 minutes after each failure; a route the provider refused, or one that is exhausted, needs an operator; the setup screen reports only persisted state. | Implemented in migration `202612050001` (`wallets.provisioning_blocker`, `wallets.enqueue_automatic_provisioning`, `wallets.customer_wallet_setup`) and `GET /api/v1/wallets/setup` ([API §19.9](../04-API-SPECIFICATION.md)). It supersedes the Phase 6 default that address *issuance* required KYC approval; address display and crediting keep it. The manual customer request route remains for compatibility, behind the full deposit gate, and the web app no longer offers it. |
| Accounting review | Ledger §§10–11, 19, 25, 43 | Use available and reserved liability accounts. A confirmed conversion replaces the stablecoin reservation with an NGN obligation. Finance approval and DEC-015 remain open. |
| API review | API §§11, 20, 38 and security SEC-TXN-001–007 | Bind authorization to immutable terms, accept a financial request once and map financial states to public statuses. |
| Phase 3 registration contract | Product approved API §13's eleven fields, including first and last names, country, two exact versions and two independent acknowledgements. This supersedes the temporary four-field contract. | DEYPAY owns registration, authentication, identity, KYC decisions and its customer relationship. Kenule Africa is the parent. Approved partners supply banking, custody, liquidity and settlement infrastructure. The verified operating entity remains open. Preserve the uniform 202. |
| Registration legal evidence | DEP-LEG-001 through 004 are v1.0 drafts. Only 001–003 are customer-facing. 004 specifies the internal evidence. | Keep an immutable UTF-8/LF snapshot and SHA-256 per version. An immutable release binds Terms, Privacy and checkbox wording. A sandbox database and API require explicit opt-in. Published releases need final revisions, an approval reference and a publication timestamp. Record the actual API channel. Collect no network/device metadata pending a lawful retention decision. Marketing is outside mandatory acceptance. |
| Provisional password policy (superseded 2026-12-08 by the owner-approved enrollment policy above) | Product selected at least six Unicode characters, ASCII uppercase, ASCII digit and a special character. Lowercase is optional. Spaces and Unicode are supported. | The sandbox counts Unicode punctuation and symbols toward the special-character rule and preserves the complete password. No periodic changes absent compromise. Security must review this interpretation and explicitly accept the risk of the six-character minimum. |
| Screening, hashing and notices · IMP-P3-001 / 004 | Screening is mandatory and fails closed. Product requires salted Argon2id, exact Terms and Privacy versions, identity and acceptance time. PR #8 engineering-accepted a read-only credential verifier: supported older cost profiles signal `needs_rehash`, but no rehash is performed or persisted. Dummy hashing for missing/unusable credentials reduces timing differences but does not prove uniform timing. | Security owns the approved production Argon2id cost and concurrency profile and a maintained screening source, release, integrity and refresh policy. HIBP is only a candidate. Future rehash behavior requires implementation and review; it is not accepted as complete. Legal owns both notice versions. Historical consent is append-only. |
| Login and session controls · IMP-P3-005 / 006 | PR #9 merged at `502ac2dca4d99a684fbf158ca07349a81eaf5a27`; its final implementation head was `bf64ca2170738837293a743b0f49b1bf25e53d47`. Engineering acceptance is recorded in [PROGRESS.md](PROGRESS.md#2026-11-25-pr-9-engineering-acceptance-and-next-phase-3-cycle). The merged release record specifies a fail-closed two-process verifier, release-bound sessions, database-backed admission, role separation and operational prerequisites. No active hosted release or production key is installed. | Engineering acceptance is complete; hosted authentication remains disabled until Product/Security approve the state matrix, password/screening policy, measured Argon2id profile, abuse budgets/monitoring, session lifetimes/clock skew, browser origin/cookie/CSRF policy and audit retention/alerts. Platform/DBA/Security must provision isolated runtime roles, private routing, key custody/rotation, TLS and release evidence. These are deployment/policy gates, not unmerged-code gaps. |
| Owner-authorized Phase 3 Cycle 2 assignments | Following merged PRs #11/#12, the verified accepted `main` baseline is `142dd04b3434327219e9a1c86603987aee3f798a`. Claude is assigned IMP-P3-008, the remaining IMP-P3-009 username-availability endpoint, and IMP-P3-002 acceptance testing on `feat/claude-imp-p3-002-008-009-auth-completion`; Codex owns IMP-P3-012 and its shared rate-limit interface on `feat/codex-imp-p3-012-auth-rate-limiting`. The refs were not present in the verified GitHub branch listing. | Preserve task boundaries in [TASKS.md](TASKS.md). Codex supplies the shared interface before Claude integrates dependent endpoints. Coordinate overlapping API/crate-root/manifest, migration and shared-fixture changes before edits; use isolated worktrees and unique forward-only migrations. Claude's worktree must remain distinct from the held PR #10 checkout. P3-002 and P3-009 remain In testing; P3-013 is Deferred — Owner Decision and no MFA implementation is assigned; P3-003 remains Deferred — Post-MVP. No frontend, KYC-verification or financial implementation is assigned. |
| Profile-image extension · IMP-P3-010 | The owner approved image management as an extension of the existing customer-profile task. PR #12 merged the reviewed API §15 contract and private PostgreSQL storage implementation with ownership, image normalization, consistency, cleanup and failure tests. | The scoped extension is Completed — Engineering Accepted with P3-010. Keep image retention/secure-erasure policy, load and animated-image coverage, upload-timeout evidence, and any future storage decision as explicit unverified follow-ups; do not silently claim them passed. |
| PR #10 technical choices and evidence · IMP-P4-002 / 005–007 | PR #10 records repository-owner approval for its public KYC status mapping, first-submission timestamp and transactional audit behavior. It remains a draft, open and unmerged PR; its migration and implementation are not on `main`. | Treat these as cycle-specific code decisions only. They do not approve regulatory sufficiency, provider capabilities, live KYC operations, transaction limits or production activation. Retain the PR evidence and gaps while implementation is on hold. |
| Local development | Product owner specified local PostgreSQL initially | Inspect and validate a local service before database work. Use synthetic fixtures and the Rust workspace in the meantime. |

Phase 2 stores asset precision explicitly and rejects fractional minor units at the database boundary. Its exact numeric domain checks the 38-digit range before PostgreSQL can round the input. Test asset precisions, provider scopes and addresses are synthetic. The production asset catalog, custody-address assignment uniqueness, alternative webhook identities, reserved-name policy and production protection of personal data still require approved inputs. No accounting journals, KYC reviewer actions, financial dispatch, routes or customer-balance writes are implemented in this phase.

Provider verification is tracked in the [capability register](PROVIDER-CAPABILITIES.md). Legal dependencies identified for IMP-P0-009 include operating entity and permissions, custody and safeguarding, AML reporting, customer data handling, complaints, and permitted funding and settlement recipients. Legal and Compliance own DEC-004 and DEC-006–009 with Finance, Operations and the contracting partners as applicable. See FRS §45 and security §44.
