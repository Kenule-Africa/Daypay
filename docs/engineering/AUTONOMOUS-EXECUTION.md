# Autonomous financial execution, settlement and recovery (DEC-062)

Owner assignment "DEYPAY — Autonomous Financial Execution, Settlement and Recovery", branch
`feat/claude-dec-062-autonomous-financial-execution`, baseline `929e47c` (main after PR #57). Migration
`202612190001_autonomous_financial_execution.sql`. Nothing here is deployed; the owner merges and deploys.

## 1. Policy

An ordinary, customer-authorized transaction never waits for routine administrative approval. A technical
uncertainty, such as a malformed or changed provider hash, a provider reference not yet visible, an unresolved
submission, a chain transaction not visible yet or a provider outage, is not a compliance event. The workers keep
investigating it on a durable, jittered back-off until evidence decides it.

Recovery never:

- resends a transfer;
- releases a reservation on incomplete evidence;
- settles without chain evidence of the exact authorized transfer;
- associates a provider record by amount, recipient, asset and time alone when more than one could match.

A genuine contradiction is escalated to people after 24 hours (`escalated_at`), and automatic investigation
continues. One example is a chain transfer recorded as another customer's deposit.

### Controls that stay manual

| Control | Why it stays manual | Where |
|---|---|---|
| Deposit screening (external deposits, internal receipts, returned funds) | No approved AML provider and no owner-approved automated screening policy (OnSwitch AML answers 403; Didit is KYC, not AML). Clearing automatically on KYC, finality or provider processing alone is prohibited. | §6 B-1 |
| Withdrawal `CANCEL`, `RESUME` (resubmit), `LINK_PROVIDER_REFERENCE`, `NOT_EXECUTED` | Exceptional corrections that move or release funds or bind evidence; dual control kept. | `withdrawals.request_resolution` |
| Payment `LINK_SETTLEMENT_DEPOSIT`, `LINK_REFUND_DEPOSIT`, `CLOSE_REFUND`, `CLOSE_LATE_RECORD`, `NOT_CREATED` | OnSwitch states no refund reference, hash or timing; several deliveries for one order are never chosen between automatically. | `withdrawals.request_payment_resolution` |
| A chain transfer that is another customer's deposit | Genuine contradiction. | `CHAIN_TRANSFER_IS_A_DEPOSIT` |
| Ledger corrections | Privileged accounting, dual control. | `admin.request_correction` |
| Pricing, limits, activations, on-ramp reactivation | DBA-only, unchanged. | grant scripts |

## 2. Audit: active definitions (migration precedence)

Each later `CREATE OR REPLACE` wins. These are the definitions this release replaces, and where the
previously active one lives.

| Function | Previously active in | Change |
|---|---|---|
| `withdrawals.guard_withdrawal` | 202612040002 | hash may move between recorded candidates before settlement |
| `withdrawals.transition_allowed` | 202612040002 | adds `CONFIRMING → SUBMITTED` |
| `withdrawals.executor_work` | 202612040002 | also selects recoverable `UNDER_REVIEW` |
| `withdrawals.record_submission` (9-arg) | 202612040002 | canonical hash only, as a candidate |
| `withdrawals.record_provider_status` | 202612140002 | technical problems recover instead of holding |
| `withdrawals.record_reconciliation` | 202612040002 | new 4-arg form with history completeness; 3-arg wraps it as incomplete |
| `withdrawals.record_chain_result` | 202612140006 | non-settling answers return to lookups |
| `withdrawals.follow_funding` (trigger) | 202612090002 | cancelled funding, recovering funding, late funding |
| `withdrawals.delivery_deposit` | 202612090002 | exactly one candidate, never the oldest |
| `withdrawals.order_check_delay` | 202612180001 | FUNDING, SETTLING, investigated reasons |
| `withdrawals.record_payment_status` | 202612180001 | FUNDING evidence-only, investigated reasons resume, SETTLING followed, late records per hash |
| `withdrawals.payment_order_work` | 202612180001 | follows FUNDING, SETTLING and investigated reasons; resyncs legacy holds |
| `withdrawals.apply_initiation` | 202612170001 | chain-aware fee-recipient comparison |
| `withdrawals.request_order_recheck` | 202612180001 | every followed order |
| `withdrawals.view` | 202612090002 | customer stages |
| `admin.withdrawal_reviews` | 202612100002 | recovery fields, `provider_recover` permission, escalated first |

Unchanged and reviewed: `withdrawals.evidence_matches` (140009), `withdrawals.canonical_tx_hash` (040002),
`withdrawals.complete_order` (170001), `withdrawals.settle_order`, `withdrawals.open_refund`, `refresh_refund`,
`deposits.decide_screening`, all `ledger.*` functions.

## 3. Coverage matrix (after this release)

Legend: **A** automatic · **M** manual by design (§1) · **B** blocked (§6) · **=** unchanged existing behaviour ·
**T** regression test added in this release.

| Flow | Authorization | Reservation | Execution | Provider submission | Status lookup | Chain verification | Screening | Settlement | Failure recovery | Reservation release | Refunds | Notifications | Admin dependency | Regression coverage |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| External withdrawal (USDC/USDT, Polygon/Solana) | = Auth proof | = | A | = once (no caller reference) | A + back-off **T** | A, exact transfer index | n/a | A on chain evidence | A **T** | A only on definitive evidence **T** | n/a | = outbox | none for technical cases; M for exceptional | `an_invalid_provider_hash_recovers…`, `failed_reads_back_off…`, `failures_release_only_when_nothing_moved` |
| DeyPay-to-DeyPay transfer | = | = | A (same withdrawal path) | = | A | A | **B** recipient receipt screening | A sender side; recipient credit via deposit pipeline | A | A | n/a | = | recipient receipt clearance (B-1) | existing internal transfer suite |
| Payment requests, links, QR | = inherit transfer | = | = | = | = | = | **B** (as above) | = | = | = | n/a | = | as internal transfer | existing |
| Off-ramp / cash out / Pay Anyone (funding transfer) | = | = | A | = | A, also while FUNDING (evidence only) | A | n/a | A order follows funding **T** | A **T** | A when funding not executed | A refund case if funded after the order ended | = | none for technical cases | `a_funding_transfer_with_an_invalid_hash…` |
| On-ramp (deactivated) | n/a | n/a | provider | = | A incl. investigated reasons | A delivery via deposit pipeline | **B** delivery screening | A only on exactly one credited deposit | A | n/a | n/a | = | M when several deliveries match | `a_solana_fee_recipient_differing_in_case_is_refused` |
| Conversion | = | = | A | = | A | A | **B** delivery screening | A as on-ramp | A | A | A refund case | = | as on-ramp | existing conversion suite |
| External deposit | n/a | n/a | n/a | n/a | n/a | A (chain-first, DEC-061) | **B** manual | A credit after screening | = DEC-061 back-off | n/a | n/a | = one notice | screening (B-1) | existing deposit suite |
| Returned funds / refunds | n/a | n/a | provider | n/a | n/a | A | **B** | M link (no provider refund reference) | = | n/a | M link, A status | = | link (B-2) | existing refund suite |
| Late provider records | n/a | n/a | n/a | n/a | A during watch window | A delivery | **B** | = never reopens an order | A per status and hash **T** (index) | n/a | A refund case | = | close is M | existing late-record tests |

## 4. Findings register

Severity: **Critical** = can strand customer funds indefinitely or need a person for an ordinary transaction;
**High** = wrong association or premature decision possible; **Medium** = starvation, duplicate work or misleading
state; **Low** = presentation.

| # | Severity | Service | Source (before) | Root cause | Correction | Test evidence |
|---|---|---|---|---|---|---|
| F-01 | Critical | FinOps executor | `record_provider_status` (140002) | A malformed or changed hash, a reference not found after 10 min or mismatched evidence moved the withdrawal to `UNDER_REVIEW`, which `executor_work` never selected: a dead end needing two administrators. | Technical reasons recover (`withdrawals.recover`) with back-off and stay looked up; `executor_work` selects recoverable `UNDER_REVIEW`. | `an_invalid_provider_hash_recovers_automatically_without_resubmission`; updated `failures_release_only_when_nothing_moved` |
| F-02 | High | FinOps executor | `record_submission` (040002) | The raw submission hash was stored without canonicalization and could never change, so a correct later hash read as `PROVIDER_HASH_CHANGED`. | Canonical hashes only, kept in `payments.withdrawal_hash_candidates`; the hash under verification may move between recorded candidates before settlement (guard). | same test (no stored hash for a malformed submission hash; one candidate after recovery) |
| F-03 | Critical | FinOps executor | `record_reconciliation` (040002) | `SUBMISSION_UNRESOLVED` and `AMBIGUOUS_PROVIDER_HISTORY` were terminal holds. | Recoverable; history keeps being read; ambiguity is escalated, never chosen. | existing uncertain-submission test, still `UNDER_REVIEW` at 30 min but now re-read |
| F-04 | High | FinOps executor (Rust) | `withdrawals/service.rs` `reconcile` | Five pages were read and treated as complete; a refusal plus "absent" released funds even when the read stopped early. | `complete` is passed to the 4-arg `record_reconciliation`; only a complete read agreeing with an explicit refusal releases. The old form counts as incomplete. | `failed_reads_back_off_and_incomplete_history_never_releases` |
| F-05 | High | FinOps executor (Rust) | `matching_sends` | Undated history records were matched, so an older identical transfer could be linked. | Undated records are never associated; their presence makes the read incomplete. | unit test `a_lost_submission_is_matched_only_by_token_recipient_amount_and_time` |
| F-06 | Medium | FinOps executor and verifier (Rust) | `lookup`, `reconcile`, `WithdrawalVerifier::run_once` | Provider, history and chain-source errors only incremented a counter, so the row was immediately eligible again (busy retry, starvation of other work). | `withdrawals.record_work_failure` backs off (30 s to 30 min, jittered) and records `last_failure_code`. | `failed_reads_back_off_and_incomplete_history_never_releases` |
| F-07 | Critical | FinOps chain verifier | `record_chain_result` (140006) | A missing chain transaction after 1 h, a provider/chain contradiction or a transfer mismatch parked the withdrawal. | Returned to provider lookups (`CONFIRMING → SUBMITTED`) on back-off; only `CHAIN_TRANSFER_IS_A_DEPOSIT` stays with a person. | updated contradiction and mismatch assertions |
| F-08 | Critical | FinOps payments | `follow_funding` (090002) | A funding transfer in `PENDING_RECONCILIATION`/`UNDER_REVIEW` held its order as `FUNDING_UNDER_REVIEW` (excluded from work). A cancelled funding transfer left the order and fee orphaned. A funding transfer that executed after the order ended was ignored. | The order stays `FUNDING` (`FUNDING_RECOVERING`) while the transfer recovers. Cancelled behaves like failed (fee `NOT_EARNED`). Late funding opens the refund case from provider evidence. Legacy holds resync on the next pass (audited). | `a_funding_transfer_with_an_invalid_hash_recovers_without_an_operator` |
| F-09 | Critical | FinOps payments | `record_payment_status`, `payment_order_work` (180001) | `PROVIDER_RECORD_MISSING`, `PROVIDER_STATE_UNEXPECTED` and `FUNDING_UNDER_REVIEW` were never looked up again; `SETTLING` and `FUNDING` were not followed. | All are followed; a known provider state resumes the order under its original terms (`resume_status`). | covered by the funding test; existing payment suite unchanged |
| F-10 | High | FinOps payments | `complete_order` + `delivery_deposit` (090002) | A settling order without a hash was never recovered; `delivery_deposit` picked the oldest of several matching deposits. | `follow_delivery` adopts a late canonical hash once and queues chain recovery; settlement only on exactly one candidate, otherwise `DELIVERY_AMBIGUOUS`. | existing settling tests |
| F-11 | Medium | FinOps payments | `payment_late_records` `UNIQUE (order_id, provider_status)` | A corrected hash under the same provider status was dropped. | Unique per status and hash. | existing late-record tests (one record per identical observation) |
| F-12 | High | FinOps payments | `apply_initiation` (170001) | Fee recipient compared case-insensitively; on Solana a different address could pass. | `wallets.canonical_address` per chain family. | `a_solana_fee_recipient_differing_in_case_is_refused` |
| F-13 | Medium | Admin | `request_resolution` (dual control for every action) | Even a recheck needed two administrators. | Single-operator, rate-limited, audited `admin.request_withdrawal_recheck`; payment rechecks cover every followed order; review list shows recovery. | `one_operator_may_request_a_fresh_check_of_a_recovering_withdrawal` |
| F-14 | Low | Core / web | `withdrawals.view` | Customers saw "Under review" for technical recovery and "Processing" while awaiting the network. | Stages `confirming`, `recovering`, `delayed`; `under_review` only for holds. | `frontend/tests/withdrawals.test.mjs` |
| F-15 | Blocker | Compliance | `deposits.decide_screening` | Every deposit, including internal receipts, waits for an operator. | Not changed: see B-1. | n/a |

## 5. State diagrams

### Withdrawal: before

```mermaid
stateDiagram-v2
    RESERVED --> SUBMITTING
    SUBMITTING --> SUBMITTED
    SUBMITTING --> PENDING_RECONCILIATION
    SUBMITTED --> CONFIRMING
    SUBMITTED --> UNDER_REVIEW: hash invalid / changed\nreference unknown\nevidence mismatch
    PENDING_RECONCILIATION --> UNDER_REVIEW: unresolved / ambiguous
    CONFIRMING --> UNDER_REVIEW: missing / contradiction / mismatch
    CONFIRMING --> COMPLETED
    UNDER_REVIEW --> UNDER_REVIEW: never selected by a worker
    UNDER_REVIEW --> FAILED: two administrators
```

### Withdrawal: after

```mermaid
stateDiagram-v2
    RESERVED --> SUBMITTING
    SUBMITTING --> SUBMITTED
    SUBMITTING --> PENDING_RECONCILIATION
    SUBMITTED --> SUBMITTED: technical reason, back-off lookup
    SUBMITTED --> CONFIRMING: valid hash + matching evidence
    CONFIRMING --> SUBMITTED: not visible / contradiction / mismatch
    CONFIRMING --> COMPLETED: final exact transfer
    PENDING_RECONCILIATION --> SUBMITTED: one unclaimed match
    PENDING_RECONCILIATION --> UNDER_REVIEW: unresolved or ambiguous\n(recoverable, re-read)
    UNDER_REVIEW --> SUBMITTED: evidence found
    UNDER_REVIEW --> FAILED: complete history + refusal
    CONFIRMING --> UNDER_REVIEW: CHAIN_TRANSFER_IS_A_DEPOSIT (person)
```

### Payment order with a funding transfer: after

```mermaid
stateDiagram-v2
    AWAITING_PAYMENT --> FUNDING
    FUNDING --> FUNDING: funding recovering (FUNDING_RECOVERING)
    FUNDING --> PROCESSING: funding COMPLETED
    FUNDING --> FAILED: funding FAILED or CANCELLED (fee NOT_EARNED)
    FUNDING --> UNDER_REVIEW: funding held for a genuine contradiction
    UNDER_REVIEW --> FUNDING: legacy FUNDING_UNDER_REVIEW resync
    PROCESSING --> SETTLING: on-ramp / conversion completed
    SETTLING --> COMPLETED: exactly one credited delivery
    SETTLING --> SETTLING: hash adopted, chain recovery queued,\nor DELIVERY_AMBIGUOUS
    FAILED --> FAILED: late funding opens a refund case
```

## 6. Blockers and external dependencies

- **B-1 Owner decision and provider: automated screening.** No approved AML screening provider or owner-approved
  automated screening policy exists. OnSwitch answered 403 "Access key not enabled for COMPLIANCE". Didit is
  identity verification, not transaction screening. The brief forbids inventing screening evidence or clearing on
  KYC, finality or provider processing alone. Deposits, including DeyPay-to-DeyPay receipts and on-ramp,
  conversion and refund deliveries, therefore stay in manual screening. To lift this: approve a screening provider
  (or enable OnSwitch COMPLIANCE) and a written policy (for example, internal-ledger-origin receipts between two
  verified customers). The automated boundary is then a policy-versioned decision table. No code activates it in
  this release.
- **B-2 Provider: OnSwitch refunds.** No refund reference, hash or timing is documented, so returned funds are
  linked to a refund case by dual-controlled operator evidence. Automatic linking needs a documented provider
  reference.
- **B-3 Provider: submission idempotency.** `POST /wallet/transfer` accepts no caller reference. A lost answer is
  reconciled from history (one uncertain submission per provider wallet), never resent.
- **B-4 Provider: lookup and history semantics.** The answer for an unknown reference and the history ordering and
  stability are undocumented. DEYPAY therefore treats absence and incomplete reads as non-evidence.
- **Not changed in this release:** partial deliveries (an amount different from the reported one never settles
  automatically), deposit-inspection back-off (DEC-061 cursors), custody parity restoration, notification
  de-duplication (unchanged, already one per event). Each is documented in §1 or §3.

## 7. Incident DP-03A336C500FCF1D8 (`PROVIDER_HASH_INVALID` / `FUNDING_UNDER_REVIEW`)

What happened (from the recorded reasons): the funding transfer of a payment order received a provider hash that
is not a valid transaction identity on its chain. The earlier release moved the transfer to `UNDER_REVIEW`, which
no worker selects, and the order to `FUNDING_UNDER_REVIEW`, which the payment worker also skipped.

After this release (no manual state change, no resend):

1. On the first payment-worker pass, the order resyncs to `FUNDING` (`FUNDING_RECOVERING`), audited
   `PAYMENT_FUNDING_RESYNCED`.
2. The executor selects the transfer (`UNDER_REVIEW` with a recoverable reason, a provider reference, submitted)
   and looks it up by its provider reference on a back-off.
3. A valid hash moves it to chain verification, and a final exact transfer settles it, which funds the order. An
   invalid hash keeps it recovering, and after 24 hours it is escalated. An answered failure with no transaction
   releases the reservation.

Procedure for the owner:

1. **Before deploying:** run the read-only diagnostic and keep the output.
   `psql -X -v ON_ERROR_STOP=1 -v reference=DP-03A336C500FCF1D8 -f infrastructure/postgres/diagnostics/dec-062-transaction-diagnostic.psql`
2. Deploy the verified image and re-run the grant scripts as for every release (`HARMONWEB-PRODUCTION.md`).
3. **About five minutes later:** run the diagnostic again. Expect the order to be `FUNDING`/`FUNDING_RECOVERING`
   (or later), a `PAYMENT_FUNDING_RESYNCED` audit row, and the transfer looked up again (`check_attempts`
   increasing, a new LOOKUP evidence row).
4. To check sooner, one operator with `PROVIDER_OPERATIONS_RECOVER` uses **Operations needing review → Check
   now** (audited, at most once a minute).
5. If the provider keeps returning an invalid hash, open a ticket with OnSwitch quoting the provider reference
   shown by the diagnostic. Do not resend, invent a hash or edit any row.

The procedure is idempotent: the resync runs only on orders still in `FUNDING_UNDER_REVIEW`, and lookups write
evidence keyed by digest.

## 8. Live acceptance checklist (owner, after deployment)

Run in production with small amounts, one item at a time. Record the reference and the diagnostic output for
each.

- [ ] Incident DP-03A336C500FCF1D8 progresses as in §7 without an administrator approval.
- [ ] USDC on Polygon: external withdrawal completes; the customer sees Processing → Awaiting network confirmation
  → Successful.
- [ ] USDC on Solana: external withdrawal completes as above.
- [ ] USDT on Polygon: external withdrawal completes.
- [ ] DeyPay-to-DeyPay transfer: sender side completes automatically. The recipient credit still needs deposit
  screening clearance (B-1); record how long it waits.
- [ ] Pay Anyone (naira): funding transfer completes and the order completes without an operator.
- [ ] Admin console: a recovering withdrawal shows "Recovering automatically" with its next check; **Check now**
  works with one operator and refuses a second request within a minute.
- [ ] No customer-visible success appears before chain settlement (compare the receipt time with
  `chain_verified_at`).
- [ ] On-ramp stays deactivated; no pricing, limit or payout setting changed.

## 9. Tests added or changed (GitHub Actions only)

PostgreSQL financial suites (`backend/tests/financial`):

- `withdrawals.rs`
  - `an_invalid_provider_hash_recovers_automatically_without_resubmission` (the incident path, F-01/F-02)
  - `failed_reads_back_off_and_incomplete_history_never_releases` (F-04/F-06)
  - `one_operator_may_request_a_fresh_check_of_a_recovering_withdrawal` (F-13)
  - updated: `failures_release_only_when_nothing_moved` (F-07); `an_uncertain_submission_is_never_sent_again_and_is_reconciled` (dated history record, F-05)
- `payments.rs`
  - `a_funding_transfer_with_an_invalid_hash_recovers_without_an_operator` (incident, F-08/F-09)
  - `a_solana_fee_recipient_differing_in_case_is_refused` (F-12)

Unit tests: `deypay-finops` `matching_sends` (F-05). Web: `frontend/tests/withdrawals.test.mjs` (F-14).

Not yet covered by dedicated tests: worker crash with an expired lease during recovery, concurrent identical
transfers across wallets, reorgs after recovery, and USDT/Solana variants of each recovery path. The code paths
are shared across assets and networks, but no per-asset test proves it.
