# Engineering progress

## DEC-062 · Autonomous financial execution, settlement and recovery · 17 December 2026

Technical uncertainty no longer parks withdrawals or payment orders for administrators:

- recoverable reasons are investigated automatically on a durable, jittered back-off and escalated (not stopped) after 24 hours;
- provider hashes are canonical candidates, and only the chain-confirmed one settles;
- funds are released only on definitive evidence, including a complete history read;
- failed reads back off instead of retrying immediately;
- funding transfers keep their order funding while they recover, and late funding opens a refund case;
- held payment orders resume, settling deliveries are followed, and settlement needs exactly one credited deposit;
- Solana fee recipients are compared exactly;
- one operator may request a fresh check;
- customers see processing, awaiting network confirmation, recovering or delayed.

Deposit screening stays manual (blocker). Incident DP-03A336C500FCF1D8 recovers automatically after deployment, with a read-only diagnostic.

## DEC-061 · Deposit reliability, real-time wallet experience, Pay and webhook evidence · 16 December 2026

Root cause of the missed Solana deposit found (a token-unit decimal amount the adapter refused). Deposits are now recorded chain-first: no provider amount becomes a deposit; webhooks, the new independent Solana and Polygon discovery and operator requests only queue chain inspections, which record each transfer with the chain's amount. Also delivered:

- an account-wide OnSwitch history pause with a six-hourly probe and an audited operator recheck; an audited operator chain inspection;
- recovery, discovery and evidence alerts on the DEC-060 mechanism;
- real-time sync over `GET /api/v1/events`, announced only after commit;
- one deposit-credited notice and email per deposit, proven not to precede the credit or repeat on recovery;
- AES-256-GCM webhook evidence with versioned keys isolated to the listener (active key) and admin process (all keys), audited inspection, holds, controlled deletion and retention;
- asset pages at full precision with the live OnSwitch naira rate, home amounts cut to three decimals, Deposit | Send | Cash Out | Convert | Pay;
- Pay in the order amount → recipient → quote, priced in naira by default with a stablecoin switch, searchable saved recipients, and one-time recipients the server never lists as saved (`save: false`);
- copyable references and verified explorer links on receipts;
- the owner's regulatory disclosure in the website footer (small type) and under Profile → Legal, from one shared source.

Final review corrections: the NIP session ID persisted from the executor's provider lookup and shown on Pay and Cash Out receipts; a re-read on the stream's `ready` event (regression test for a deposit credited before subscription); Solana owner cursors find first deposits to new token accounts, with `CHAIN_DEPOSIT_DISCOVERY_ACCOUNT_REFRESH_SECONDS`; webhook evidence bound to `APP_ENV` and shown to administrators redacted. Limitations in BLOCKERS. Evidence: GitHub Actions on the final SHA, recorded in PR #57.

## DEC-058 · Pricing, live readiness and branded loading · 16 December 2026

Found why fee-bearing fiat quotes failed in production: OnSwitch prices the developer fee into the rate but omits the fee fields, and the quote check required them (PY016). Such quotes are now accepted as a policy estimate, shown as one, and the fee is verified at initiation before anything moves. Also delivered:

- the conversion developer fee through OnSwitch's native swap fee (owner-confirmed), with the receivable amount adjusted and a worse initiation refused;
- a named missing-rate failure (`RATE_UNAVAILABLE`);
- provider payout bands synced every 30 minutes with history and freshness, enforced at quote time and shown on the quote;
- a read-only pricing view in the console and a versioned, audited pricing procedure;
- an approved maximum for an estimated funding cost, refused above it (production funding stays FIXED $0.20);
- the branded loading system (pulsing official mark, frosted overlay, no flash, 8-second note, safe timeouts for financial requests) across every blocking action;
- the sign-in and registration redesign.

Evidence: GitHub Actions on the final SHA, recorded in PR #56. Production behaviour of initiation fee disclosure remains unverified until the first live transaction.

## DEC-057 · Customer experience refinement · 16 December 2026

Diagnosed the generic "taking longer than usual" quote failure. Provider failures are now recorded with a reason and named to the customer, and quote admission is bounded and shared. Added live two-way quotes with a server-timed countdown and expiry handling through review and PIN entry. Also delivered:

- the on-ramp funding screen with copy actions and its own deadline;
- the Cash Out overflow fix;
- the floating phone navigation, Global Payments, the wallet home and contextual History;
- compact cross-tab notification pop-ups, PIN and password screens, KYC photo normalization with field-specific refusals, and the QR camera policy fix;
- the icon and borderless audit.

Node and browser tests were added for each.

Integration after PR #55 (DEC-056) merged: rebased onto `eab981d` with all conflicts resolved in favour of both decisions. Quotes now reuse the shared OnSwitch client and pause (persisted in `retry_at` for Core), keep the provider's Retry-After, record `SUBSCRIPTION` separately, measure queue wait (`claimed_at`) apart from provider time, serialize admission per customer, and run in their own `provider_requests` lane. Notification projection has its own lane. The activity API names the bank payee and carries the fiat leg, so History reads "Paid Chinedu Eze" with the naira amount first. CI captures before/after screenshots (`visual-acceptance`). Rebased revision `818bab8` passed all seven Actions jobs, including the production-baseline upgrade; later revisions and the final SHA are recorded in PR #56.

## DEC-056 · PR #55 independent review

Codex retains `202612160001` and shared provider controls. Claude has DEC-057 and `202612160002` reserved for live quotes after rebase. Removed direct runtime access to three record helpers. Added overlapping durable history recovery, shared read cooldowns, per-route partial balance handling and upgrade ACL checks. [Review revision bbfc6c0](https://github.com/Kenule-Africa/Daypay/actions/runs/49683682710) passed 556 backend tests, with three separate sandbox tests ignored, plus frontend and PostgreSQL 16/18. Its logs confirm the 451-record interrupted traversal, stale lease rejection, four-route recovery, admin freshness and cloned-reader cooldown tests. The subsequent adapter regression covers a malformed sibling alongside explicit zero and decimal observations. See [PR #55](https://github.com/Kenule-Africa/Daypay/pull/55) for final SHA and upgrade evidence. Entitlement, independent gap reconciliation and live collection remain open.

## DEC-056 · 16 December 2026

Implemented independent leased corporate reads, normalized restrictions, admin monitoring and controlled rechecks. Extended upgrade coverage for four recipients, existing PIN and session, ledger preservation and roles. [Intermediate Actions](https://github.com/Kenule-Africa/Daypay/actions/runs/49674562281) passed backend including adapter and financial regressions on `f719b9bd4150569244e80271a38ee3f7cb015a8a`. [UI revision](https://github.com/Kenule-Africa/Daypay/actions/runs/49676059827) passed frontend and PostgreSQL 16/18 initialization. See PR checks for final SHA evidence. No live change.

## DEC-054 · Customer UI refinement · 15 December 2026

Shared header and back navigation, in-place asset actions, one Deposit entry point, refined balance card, bank account sheet, authentication spacing and overflow fixes. Browser tests were updated for the removed per-asset screen and extended for the shared header, asset sheet, Deposit chooser and bank picker. Verification and CI evidence are recorded on the PR.

## DEC-030 · Corporate revenue wallet verification · 15 December 2026

Production diagnostics showed raw inequality but canonical equality on both Polygon routes. Both Solana routes matched exactly. Migration 202612150001 applies the existing network canonicalizer to verification and authorization only. The payments.rs regression revenue_verification_recovers_on_canonical_match_and_preserves_evidence checks invalid, missing and different addresses, Solana case, automatic retry, preserved evidence and audit transitions, four eligible routes, balance synchronization and retired mappings. See the [branch Actions results](https://github.com/Kenule-Africa/Daypay/actions/workflows/phase-one.yml?query=branch%3Afeat%2Fcodex-dec-030-revenue-wallet-verification) and the PR for exact revision evidence. Live acceptance is pending.

## IMP-P9-001 · 14 December 2026 · [PR #49](https://github.com/Kenule-Africa/Daypay/pull/49)

Implemented automatic authenticated route binding, one-shot EVM recovery, screened deposit limits, encrypted manual review with policy-controlled confirmation, and exact provider transfer evidence. GitHub Actions on 504c327 recorded 535 backend passes and three ignored tests. Check the latest revision separately. [Current runbook](ONSWITCH-WALLET-RECOVERY.md) PR #49 adds unified settlement and reconciliation, an optional approved single reviewer and NGN estimates. Verify the current head through the PR checks.


## IMP-P9-001 · production wallet incident · 2026-12-13

Confirmed the loss window before the first address proof, export retry loop, incompatible names, dashboard redirect and internal-only egress. The correction captures the credential first and records a separate result for each route. The five focused frontend setup tests passed locally. The public OpenAPI example also failed a direct Ed25519 address comparison using Node crypto. All six required jobs passed on be4a37a278d53af0eb7534bd65cf30a4b80e648a in [run 49104729597](https://github.com/Kenule-Africa/Daypay/actions/runs/49104729597). Image publication was skipped by the main-only rule. The subsequent change adds retry, capture and recovery regressions. CI results are attached to the exact revision on [PR #48](https://github.com/Kenule-Africa/Daypay/pull/48). No production change or financial acceptance was performed.


## Production infrastructure (Batch 6) · 2026-12-10

Branch `feat/grok-production-deployment`. DEC-049 and DEC-050. Not deployed. The production job uses fixture provider settings and does not call Brevo, Didit or OnSwitch. No financial transaction is activated.

| Area | Status | Evidence |
|---|---|---|
| Production Compose, Nginx host split, log redaction, trusted client IP | Implemented | `infrastructure/production/`; `DEYPAY_TRUSTED_PROXY` rendered only for a /24–/32 |
| Provisioning, auth release, KEK, MFA key, backups, WAL archive | Implemented | `scripts/production.sh`; live database restore is refused |
| Digest deploy, lock, migration refusal, rollback without a dump restore | Implemented | `scripts/production-deploy.mjs`, `production-ship.sh`, `production-deploy.yml` |
| Disposable stack test | Passed in CI | `scripts/production-stack-ci.sh` on the release image bundle |
| Resource figures for the 2 GB host | Measured idle in CI | About 263 MiB in total under caps of 384+560+280+48 MB; see the CI remediation note |

**CI remediation (Claude) · 2026-12-12.** Starting from `993d1e4`, these root causes were fixed on the branch:

1. *Frontend.* The access-review decision `ActionForm` had no `submit` label.
2. *Formatting.* `rustfmt` on three files.
3. *Staging regression.* The installed SQLx versions are now compared with `backend/migrations/`, and every migration must have succeeded. This replaces a hardcoded count of 36.
4. *Registration test.* Production without published settings must answer 503. This replaces the pre-Batch-6 expectation that hosted registration is always closed.
5. *Registration install.* `production.sh registration` passed a host temp path to `psql` in the container. The SQL is now sent over stdin.
6. *Backups.* `openssl cms` has no `-pass`, and password recipients cannot wrap under GCM. The CMS AuthEnvelopedData content is still AES-256-GCM, and the 32-byte `backup.key` now wraps the content key with AES-256 key wrap. Verified locally on OpenSSL 3.5.9: round trip, tamper refusal and wrong-key refusal.
7. *Browser pass.*
   - `playwright-core` is loaded from `frontend/`.
   - Role and label locators match exactly.
   - Each sign-in waits for a TOTP step after the journey's last accepted code.
8. *Admin console UI.* Long values in phone record cards overflowed 390px, first seen on `/admin/administrators`. They now wrap.
9. *Worker runtime.* The withdrawals lane's OnSwitch settings also started the provider worker, and the lane refused to start. The provider worker is now built only in the provider lane.
10. *Withdrawal readiness.* The withdrawal worker's readiness check did not list `withdrawals.project_notifications` (Batch 4), so the lane refused to start once enabled. It is now listed.
11. *Log checks.* `logs | grep -q` under `pipefail` could fail on a match. That made the release check flaky and could make `production.sh monitor` miss an exited worker. The logs are now captured before matching.
12. *Admin controls fixture.* `scripts/admin-controls-ci.psql` had invalid PL/pgSQL (`IF ... CASE ... THEN`), used pgcrypto outside `auth_crypto`, and inserted networks without a chain identifier. It now passes locally against all 37 migrations and the grants on PostgreSQL 18.
13. *Chain observer.* The observer refuses to start until every RPC source proves its chain. The disposable all-lanes run has no RPC, so it starts every other lane. Activating the chain observer remains an owner step.
14. *Monitor.* The disposable job requires a clean `production.sh monitor`.

CI evidence: all six required jobs passed on `feeed5b` (backend, frontend, release, staging-init-regression 16 and 18, production; publish skipped by branch rule). Push run [49023028835](https://github.com/Kenule-Africa/Daypay/actions/runs/49023028835), PR run [49023032920](https://github.com/Kenule-Africa/Daypay/actions/runs/49023032920). The documentation-only commit after it is verified separately in the PR.

Measured by the production job (`docker stats`, idle, right after the rollback restart, no load): API 28.6 MiB/560, frontend 84.9 MiB/280, PostgreSQL 145.6 MiB/384, ingress 3.7 MiB/48, about 263 MiB in total. This is an idle floor, not peak usage. Watch it under real traffic on the host.

## Administrative platform (Batch 5) · 2026-12-10

Branch `feat/deypay-admin-operations` (pending owner review). Decisions DEC-044 to DEC-048. Migrations `202612100001_administration.sql` and `202612100002_administration_operations.sql`. Not activated in any hosted environment. No provider was called, no email was sent, and no money moved.

| Area | Status | Evidence |
|---|---|---|
| Admin sign-in: password, TOTP, replay refusal, recovery codes, lockout (IMP-P16-001) | Implemented | `sign_in_needs_a_fresh_second_factor_and_failures_lock_the_account`; TOTP RFC 6238 vectors, drift and malformed-code unit tests; sealing round-trip/tamper; CI `admin-journey` (invitation → enrollment → sign-in → replay refused → recovery code) |
| Invitation-only provisioning, DBA bootstrap, no seeded credentials | Implemented | `deypay-admin bootstrap`; `dp admin-invite`; release CI runs them |
| RBAC: seven roles, permission-checked SQL, operator from the session only (IMP-P16-002) | Implemented | `only_the_gateway_reaches_the_interface_and_the_operator_comes_from_the_session` (LE016 unbound, LE013 for an auditor); `arguments_follow_the_declared_shape_only` (no operator field accepted) |
| Maker-checker and step-up (IMP-P16-010) | Implemented | `sensitive_actions_need_recent_mfa_and_another_administrator` (AD428 without step-up, self-approval refused, executed once, AD409 on repeat) |
| Customer management, restrictions, audited reveal (IMP-P16-003) | Implemented | `restrictions_and_emergency_suspension_are_controlled_and_audited` |
| Emergency suspension and two-person restore (IMP-P16-012) | Implemented | Same test; trigger refusals `WD006`/`PY005` |
| KYC review (IMP-P16-004), transactions and export (005), providers and jobs (006), reconciliation runs and cases (007/008), corrections (009), audit log (011) | Implemented as read models and wrappers around the existing routines | Existing domain suites (ledger, payments, withdrawals, deposits, identity verification) pass on the branch's migrations |
| Admin lane isolation (uid 10115, key file, 503 when off) | Implemented | `the_admin_lane_holds_no_customer_provider_or_signing_secret`; release CI checks key-file readability and that Core cannot run `deypay-admin` |
| Console (`/admin`): sign-in, invitation, enrollment, all screens, permission-filtered navigation, mobile layouts | Implemented | CI `frontend` (lint, typecheck, build, `tests/admin.test.mjs`) |
| Browser test of the console at phone and desktop widths | Tested in CI (Batch 6 production job) | `scripts/admin-browser.mjs`: 17 screens at 390px and 1280px with an overflow check; see the Batch 6 CI evidence |

## Account security, email delivery and identity verification (Batch 3) · 2026-12-10

Branch `feat/deypay-customer-experience`, PR #45 (pending owner review), with the Batch 4 corrections. Decisions DEC-040 to DEC-043. Migrations `202612090300`–`202612090302`. No real email is sent and no Didit session is created: both providers lack owner-supplied credentials.

| Area | Status | Evidence |
|---|---|---|
| Remember-me sessions (opt-in, 30-day absolute, rotation after idling) | Implemented | `remembered_sessions_outlive_the_browser_and_rotate_after_idling` |
| Password change (current password, stale-hash guard, other sessions revoked, 5 failures in 15 min pause) | Implemented | `a_password_change_needs_the_current_password_and_ends_every_other_session` |
| Login activity without addresses, tokens or hashes | Implemented | `login_activity_lists_the_accounts_own_events_without_secrets` |
| Security page (sessions with device and remember badge, password change, activity), sign-in "Keep me signed in" | Implemented | Frontend type check and lint; CI `frontend` job |
| Brevo adapter (sender per stream, stable `idempotencyKey`, duplicate answers never acceptance, rate-limit reset) | Implemented; **not live** | `deypay-providers::brevo` mock-server tests, including `a_retry_repeats_the_key_and_a_duplicate_answer_is_not_acceptance` |
| Notification mailer (claim, lease, finish; resend only under the idempotency key inside its window; `UNCERTAIN` outside it or on a duplicate answer) in the email lane | Implemented; idle until configured | `security_notices_are_emailed_and_delivery_reports_are_final`, `notification_email_resends_only_under_the_provider_idempotency_key`, `mailer_resends_with_a_stable_key_and_stops_at_a_duplicate_answer` |
| Brevo delivery reports (token-authenticated, immutable, `BOUNCED` final) | Implemented | Same test; webhook parser unit tests |
| Security notifications (sign-in, password change/reset, lockout, session end) | Implemented | Same test |
| Didit adapter (session, decision, v3 arrays, name match, signed webhooks) | Implemented; **not live** | `deypay-providers::didit` unit tests |
| Verification lifecycle (queue, worker, decision only from a fetched result, manual review, retries, session expiry, events once) | Implemented | `identity_verification_is_decided_only_by_a_fetched_decision`, `manual_review_needs_two_operators_and_restarts_respect_the_daily_limit` |
| Manual review bound to correlated evidence (no approval of another session's or workflow's evidence, `KY424`; no failed or missing check, `KY422`; evidence audited) | Implemented | `review_cannot_approve_evidence_from_another_session_or_workflow` |
| One-time verification (approved identity never expires, is never re-checked or restarted, never moved back) | Implemented (DEC-043) | `an_approved_identity_does_not_expire_or_need_renewal` |
| Compliance owner and KYC worker least privilege | Implemented | `kyc_roles_reach_only_their_interfaces`; staging bootstrap regression (17 edges, 9 owners, 34 migrations) |
| Dashboard-first verification UI (first-visit prompt, reminders, restricted-operation invitations, every state) | Implemented | Frontend type check and lint; CI `frontend` job |

GitHub Actions results for the final commit are recorded in the PR.

## Customer experience, notifications, payment utilities and support (Batch 4) · 2026-12-10

Branch `feat/deypay-customer-experience`, PR #45 (pending owner review). Decisions DEC-036 to DEC-039. Migration `202612090200_customer_experience.sql`. Nothing sends email, and no money moves outside the existing confirmed transfer path.

| Area | Status | Evidence |
|---|---|---|
| Activity search, type/status/date filters, bank codes, distinct refund states | Implemented | PostgreSQL `notifications_follow_settled_records_and_are_delivered_once` (filter assertions), `payments.rs` refund-state assertions (`REFUND_EXPECTED`, `REFUND_OVERDUE`); `frontend/tests/experience.test.mjs` filter and status tests |
| Receipts: view, download, print, share; unsuccessful records never presented as proof | Implemented | `experience.test.mjs` "only final successful records are proof of payment" |
| Notification projection from the outbox (re-checks the authoritative record; deduplicated per event and user) | Implemented | `notifications_follow_settled_records_and_are_delivered_once` (stale event before settlement, exactly one notification after) |
| Email queue and Batch 3 mailer contract (claim, lease, finish; no synchronous email) | Implemented; **delivery not wired in this branch** | Same test: claim, render, finish, stale-lease `NT409`; renderer unit tests in `deypay-shared::notifications` |
| In-app notifications, unread badge, read/read-all, ownership | Implemented | Same test (`NT404` for another customer's notification, immutability) |
| Preferences; marketing off by default and consent-bound | Implemented | `notification_preferences_gate_optional_email_and_marketing_needs_consent` |
| Payment requests and links (opaque 43-character tokens, single use, ordinary confirmed transfer, idempotency) | Implemented | `a_payment_request_is_paid_once_by_an_ordinary_confirmed_transfer` (`PR003`, public view, `PR002`, re-quote revocation, `PAID` only after chain settlement, `PR001`, cancel, expiry); token unit tests |
| QR receive and scan (internal vs external codes, same-origin only, no auto-execution, on-device decoding) | Implemented | `experience.test.mjs` scan classification and payment-link tests |
| Support cases (owned, rate-limited, audited, never move money; Batch 5 operator functions) | Implemented | `support_cases_are_owned_rate_limited_audited_and_never_move_money` |
| Roles and grants (`deypay_notification_mailer`, projector on the withdrawals lane, operator support functions) | Implemented | `experience_roles_reach_only_their_interfaces`; staging bootstrap regression updated to 16 edges |
| Bank logos | Unchanged (11 of 367); `090567`/`100010` still blocked | [BANK-LOGO-COVERAGE.md](BANK-LOGO-COVERAGE.md) |

GitHub Actions results for the final commit are recorded in the PR.

## NGN payments, conversion and revenue (Batch 2) · 2026-12-09

Branch `feat/deypay-payments-conversion`, PR #44 (pending owner review). Decisions DEC-030 to DEC-035. Nothing is activated.

| Area | Status | Evidence |
|---|---|---|
| Conversion USDC↔USDT (no fee) | Implemented, not activated | PostgreSQL `fee_bearing_payments_need_a_verified_recipient_and_conversions_carry_no_fee`; adapter `fifty_basis_points_are_sent_as_half_a_percent_and_swaps_carry_no_fee`; browser conversion test |
| NGN on-ramp | Implemented, not activated | `an_onramp_completes_only_once_the_deposit_pipeline_credits_its_delivery`; browser Add Money test |
| Cash Out and Pay Anyone | Implemented, not activated | `a_bank_payment_funds_the_provider_once_and_earns_then_collects_its_fee`, `a_lost_initiation_is_never_sent_again_and_an_unsent_one_retries`; browser Pay Anyone and Cash Out tests |
| Bank directory, account verification, beneficiaries | Implemented | Adapter `the_actual_directory_is_read_exactly_as_issued`; browser auto-verification and stale-answer test |
| Ambiguous provider institution codes (DEC-034) | Fail closed | `a_code_the_provider_gives_two_institutions_is_never_offered_verified_or_paid` (list, lookup, quote, submit, initiation) |
| Developer-fee revenue (earned → collected) and cost recovery | Implemented; **not live-verified** | Bank-payment test asserts `1180`/`4130` on completion, `1150`/`1180` on a chain-confirmed receipt, and `least(actual, max)` cost |
| Settlement before completion (DEC-035) | Implemented | `an_onramp_completes_only_once_the_deposit_pipeline_credits_its_delivery` (finalizing, fee once, no credit from the provider, settlement by the pipeline's credit only); browser receipt test keeps partner status apart |
| Refund lifecycle (DEC-035) | Implemented; refund correlation is operator-evidenced | `a_funded_payment_the_provider_fails_is_refunded_only_on_verified_evidence`, `a_short_refund_is_partial_until_operators_resolve_it_with_evidence` |
| Uncertain initiation and late records (DEC-035) | Implemented | `a_lost_initiation_is_never_sent_again_and_an_unsent_one_retries`, `an_initiation_interrupted_before_its_answer_is_looked_up_never_resent`, `revenue_binds_only_unambiguous_receipts_and_late_payments_are_recorded` |
| Ambiguous revenue receipts (DEC-035) | Held for reconciliation | `revenue_binds_only_unambiguous_receipts_and_late_payments_are_recorded` |
| Roles and grants | Implemented | `runtime_roles_reach_only_their_payment_interface` |
| Web journeys (Add Money, Convert, Cash Out, Pay Anyone, bank accounts, order receipts) | Implemented | Browser tests in `frontend/tests/web.test.mjs`; unit tests in `frontend/tests/payments.test.mjs` |
| DeyPay logo, app icons and receipt watermark | Implemented | Browser asset, placement, receipt-watermark and phone-overflow tests; logo-proportion unit test; release journey serves brand and bank assets through the ingress |
| Bank logos (identity-bound) | 11 of 367 directory entries | `frontend/tests/bank-logos.test.mjs` against the provider snapshot; [BANK-LOGO-COVERAGE.md](BANK-LOGO-COVERAGE.md) |
| Live corporate revenue collection | Not run | Needs a real production payment, completed and reconciled |

GitHub Actions results for the final commit are recorded in the PR.

## Production wallet completion (Batch 1) · 2026-12-09

| Area | Status | Evidence |
|---|---|---|
| PV001 readiness (no guard bypass) | Implemented | `prerequisites.rs` unit tests; PostgreSQL test `workers_read_the_declared_environment_instead_of_failing` |
| Live-acceptance mode | Removed by owner direction (DEC-028) | No acceptance tables, settings, scripts or tests remain |
| Internal transfers on chain via OnSwitch | Implemented, not activated | `an_internal_transfer_settles_on_chain_and_only_hints_the_recipient_credit`, `internal_transfers_refuse_self_uncustodied_and_unactivated_routes`, Core route tests, browser Send test |
| Custody shortfall gate and custody status | Implemented | `an_open_custody_shortfall_holds_spending_until_it_is_resolved`; browser custody-notice test |
| Provider balance sync and missed-webhook recovery | Implemented, not activated | FinOps unit tests (balance digest, history receipts, recovery) |
| Software KEK commands, `provider-env`, `financial-status` | Implemented | `bash -n`; supervisor KEK-lines unit test |
| Token logos in the deployed frontend, no credit line | Fixed | Browser logo test (decoded PNG, `/tokens/*.png`, no "CoinGecko" text); release CI serves each logo as `image/png` through the ingress |
| Polygon USDT (DEC-029) | Registered VERIFIED; activates like the other routes (not activated) | `polygon_usdt_is_verified_and_activates_like_the_other_routes`; owner live catalog 2026-12-08; on-chain `eth_call` 2026-12-09 |
| Paginated missed-webhook recovery with checkpoints | Implemented | `history_recovery_pages_through_checkpoints_without_skipping_or_crediting` (multiple pages, interruption and resume, duplicates, shifted pages, provider failure and back-off, stale page, downtime and escalation) |
| Fee accounting: earned vs uncollected vs collected | Implemented | Settlement tests assert `1100` = customer balance, `1170` uncollected residue, `4110`/`4100` revenue, `5100` actual cost; custody reconciliation matches the chain |
| Developer fee collection | Not implemented (Batch 2) | `GET /developer/fees` 404 on the owner's live call; recorded in PROVIDER-CAPABILITIES |
| Sandbox or live fund movement | Not run | Needs owner authorization; sandbox transfers never reach the chain |

GitHub Actions results for the final commit are recorded in the PR.

## PR #42 corrections · 2026-12-08

| Area | Status | Evidence |
|---|---|---|
| Enrollment password policy (8–128; upper, lower, digit, special) | Implemented in backend and frontend | `passwords.rs` unit tests; `validation.test.mjs`; Chromium tests in `web.test.mjs`; journey policy rejections; recovery and legacy-login integration tests |
| Screening of compliant compromised passwords | Implemented (local coverage only) | Journey rejects `Password1!`, `P@ssw0rd123`, `Welcome@123` at registration and `Password1!` at reset; `runtime-release.test.mjs` pins and coverage |
| Degraded screening (no startup failure, 503, reload) | Implemented | `screening.rs` unit test; CI `--degraded` / `--restored` journey with corrupted then restored dataset |
| Conflict-safe `local-auth` | Implemented | CI: eight refused scenarios with unchanged snapshots; interrupted-run recovery |
| Legacy cleanup hardening | Dry run and non-elevated refusal verified on Windows | Owner's elevated `-Execute` outstanding |

## Local deployment completion · 2026-12-08

| Area | Status | Evidence |
|---|---|---|
| Local auth provisioning (`dp local-auth`) | Implemented and verified locally and in CI | Release job of the PR's final run; Windows acceptance in [HANDOFF](HANDOFF.md#local-deployment-completion--2026-12-08) |
| Local email outbox (verification, resend, recovery) | Implemented and verified (local/test only) | Rust unit tests (`outbox.rs`), PostgreSQL test `local_outbox_delivers_a_single_redeemable_message`, CI journey, Windows journey |
| Customer journey: register → verify → sign in → dashboard/wallets → refresh/logout → reset | Verified via HTTPS API and authenticated page loads | `scripts/local-journey.mjs` on CI and Windows; no agent browser walkthrough |
| Persistence and idempotency | Verified | Rerun keeps release and keys, single policy; data survives `down`/`up`, PostgreSQL stop, API restart |
| Legacy native environment removal | Script reviewed, dry run only | Requires the owner's elevated `-Execute` run |
| External email delivery (IMP-P3-002), financial operations | Not affected; remain gated | [BLOCKERS](BLOCKERS.md) |

## Single deployment and staging evidence · 2026-12-06

The refactor starts from accepted main including PR #39 and the supplied OnSwitch reference at `28b6a65`. Hosted staging initialization succeeded on `63c7d0536f73e3d68876be8b0fa545f5501bef50`. All 28 migrations through `202612050001`, the grant sequence, registry and inactive financial gates verified. This is evidence for the pre-refactor staging database. The new confirmation-grant split needs its own PostgreSQL and HTTP regression evidence. [Successful staging initialization](https://github.com/Kenule-Africa/Daypay/actions/runs/47511081721) · [Current handoff](HANDOFF.md)



## PostgreSQL 18 staging administrator classification

Render evidence confirms that the staging migration login owns ten inspected schemas and most objects, with eight approved owner memberships and fifteen bootstrap runtime memberships. The latter have ADMIN true and both INHERIT and SET false. The previous installation classified this role creator as a runtime login. The staging path now verifies its identity, existing trust-anchor ownership and isolation, and checks every other role under the original financial rules. The PostgreSQL 16/18 Actions fixture creates the memberships through PostgreSQL itself and exercises initialization, retry and adverse role/privilege cases. All 28 migrations remain installed on Render; registry and final inactive-gate verification await an owner-authorized dispatch. [Retry procedure](../deployment/RENDER-VERCEL-SETUP.md#retry-after-the-ledger-grant-failure)

## Render staging ledger grant investigation · 2026-12-05

At `fbab14ca733266dedeebebf4f5bbec58d645f7a9`, all five Phase 1 jobs passed. Staging subsequently verified all 28 migrations through `202612050001` and passed authentication grants, then rolled back the ledger grant transaction. The archived runner output identifies the end of the validation block and omits the server exception. The historical staging assertion remains unconfirmed. The registry and final financial gates still need live verification. [Phase 1 run](https://github.com/Kenule-Africa/Daypay/actions/runs/47412873025) · [Staging run](https://github.com/Kenule-Africa/Daypay/actions/runs/47412948631)

On `bf08a7f1b0e61fc9be8a7c9cfa4f6a1862c4ddde`, the PostgreSQL 16 regression demonstrated four distinct failures at the same ledger block terminator. Admin-only creator memberships triggered “Runtime ledger logins must not act as deypay_ledger_owner”. A poster/evidence login, extra function execution and a column write each triggered a different assertion. With separated roles, the full initializer succeeded twice against the same database with identical SQLx history. The ledger verifier now also checks column writes and the authentication and provider roles. The follow-up tests the later module owner/runtime checks against the staging preflight. Hosted role and ACL corrections require separate authorization. [Disposable regression](https://github.com/Kenule-Africa/Daypay/actions/runs/47487170754/job/145571379885) · [PR #37](https://github.com/Kenule-Africa/Daypay/pull/37)

All fourteen grant scripts remain in their repository order. The first six grant restricted application table, column or routine access. Authentication checks the provider-owned HMAC separately. The ledger, wallet, payments, provider, custody, deposit and withdrawal scripts grant their domain interfaces and validate ownership and privileges. Their cross-role restrictions also apply to existing login memberships. The [deployment guide](../deployment/RENDER-VERCEL-SETUP.md#retry-after-the-ledger-grant-failure) records the evidence needed to distinguish a role configuration issue from other failures in the same block.

## Render staging database initialization · 2026-12-04

PR #35 merged at `6233dc5189c34811648d77b130987896cb67559e`. The authorized staging run passed preflight and verified all 28 migrations through `202612050001`. It stopped at `auth-grants.psql:6` before registry verification. The owner confirmed provider ownership of both HMAC overloads and effective binary execution for the authentication owner. [Staging run](https://github.com/Kenule-Africa/Daypay/actions/runs/47407013982)

The grant repair checks restricted schema access, existing effective execution and grant authority separately. It preserves the provider ACL when access is already available. Review of the remaining initialization grants found no other grant targeting a pgcrypto member. The disposable PostgreSQL 16 regression covers a non-owner migration login, existing access, unsafe schema and membership paths, rollback on missing authority and a narrow authorized grant. Live retry awaits owner authorization after merge.

The owner reports the eight role scripts succeeded on the existing `deypay_staging` database. The manual **Initialize Render staging database** workflow now covers forward SQLx migrations, history verification, grants and stablecoin registry checks. The [deployment guide §4](../deployment/RENDER-VERCEL-SETUP.md#4-postgresql-and-migrations) documents the staging secret, target checks, owner confirmation and retries.

The [PR #35](https://github.com/Kenule-Africa/Daypay/pull/35) checks exercised an isolated PostgreSQL 16 fixture. The first initialization and retry passed at `7e2e40188ada844d12d9ee57920d1d1884ae2146`. The follow-up exercised a migration login with the database and definer-role ownership it needs. [Initial regression run](https://github.com/Kenule-Africa/Daypay/actions/runs/47399488802/job/145273743401)

## 2026-12-04 · Wallet release and asset review follow-up (branch `feat/deypay-complete-wallet-onswitch`)

The wallet branch includes `main` through `16f8442`. [PR #33](https://github.com/Kenule-Africa/Daypay/pull/33) records final verification against its head commit. Live provider, RPC, custody and financial activation remain pending.

- Added disabled-by-default `withdrawals` and `chain` release profiles with unique runtime identities, dedicated database and secret mounts, separate egress networks, and entrypoint allowlists for their provider/RPC secrets. The runtime pool validator accounts for both workers.
- Made the webhook listener's database and ingress networks internal-only, and added a release-model assertion plus runtime CI checks. This restricts direct outbound use of the shared fund-moving OnSwitch key.
- Restored the four CoinGecko token/network PNGs at the owner's direction and wired them into wallet, withdrawal and activity views with visible linked attribution. The applicable plan, redistribution/caching terms and issuer-mark permissions remain unverified; see `frontend/public/tokens/SOURCES.md` and the open blocker.
- **Icon restoration checks:** targeted ESLint and TypeScript checks passed; the focused wallet tests passed 3/3. On restoration commit `1a8a02efde52723153759a357713ff57e64ddbab`, backend and release passed. The frontend job failed on two assertions that still prohibited local token logos and CoinGecko credit. [Actions run 47302257471](https://github.com/Kenule-Africa/Daypay/actions/runs/47302257471).
- Bound Polygon receipt block hashes to the canonical block at the receipt height before using the receipt as chain evidence.
- **External evidence still unavailable:** no OnSwitch credentials, approved RPC endpoints, signer KEK or production runtime logins are configured for this work session. Sandbox wallet acceptance, live RPC compatibility and fund-moving tests remain unperformed.
- The replacement browser regression checks each wallet card and withdrawal choice for its own locally served logo and visible linked credit. The withdrawal gate, exact balance, authorization and retry assertions remain in the suite.

## 2026-12-05 · Automatic wallet onboarding, setup screen and Render/Vercel guide (branch `feat/automatic-wallet-onboarding` — PR pending review)

Based on `main` at `62e3110` (PR #33 merged). Owner decision of 2026-12-05: create the custodial wallet after email verification, and show its addresses only after KYC (DECISIONS.md).

**Implemented:**

- **Migration `202612050001`:**
  - a creation gate (`wallets.provisioning_blocker`);
  - the signer sweep `wallets.enqueue_automatic_provisioning`, which creates wallet profiles and opens one request per route, is idempotent under concurrency, and retries at most five times with backoff;
  - `wallets.customer_wallet_setup`, the progress derived from persisted state;
  - `begin_provisioning` now revalidates with the creation gate.
- **Grants.** Allowlists updated in `wallet-grants.psql` and `custody-grants.psql`.
- **Signer.** `Provisioner::enqueue` runs before each provisioning pass.
- **API.** `GET /api/v1/wallets/setup`.
- **Web:**
  - `/app/setup`: four steps driven by the backend, with polling and an automatic move to `/app/wallets` once ready;
  - after sign-in, the overview opens the setup screen while setup is in progress;
  - the manual "Get an address" control is removed.
- **Deployment:**
  - `backend/deploy/custody.Dockerfile` and `custody-entrypoint.sh`: a signer-only image, with the KEK copied from the platform's secret mount into a private 0400 file;
  - the `custody-image` CI job;
  - opt-in Next.js edge rewrites for Vercel (`DEYPAY_EDGE_PROXY`);
  - `docs/deployment/RENDER-VERCEL-SETUP.md`, which includes the sandbox database reset and the fresh-account check.

**Local, targeted checks** (throwaway PostgreSQL 18 cluster): migrations and the self-verifying grants applied. An SQL smoke test showed:

- ACCOUNT, then two requests, and a repeat sweep opens nothing;
- a non-KYC request passes the creation gate;
- a failure moves to RETRYING, nothing is reopened during the backoff, and the route is retried after it;
- an unverified customer stays UNAVAILABLE.

**Not run:**

- OnSwitch sandbox requests (no credentials available to the agent);
- any deployment;
- any database reset.

The local frontend typecheck and unit run exceeded this machine's time limits, so those checks rely on CI.

**GitHub Actions:** see the PR for the final commit and its run.

## 2026-12-04 · Complete wallet functionality and OnSwitch end-to-end integration (branch `feat/deypay-complete-wallet-onswitch` — PR pending owner review)

Owner assignment of 2026-12-03. Based on accepted `main` `58e33ad` (PR #31 documentation and PR #32 runtime consolidation). **Nothing is activated.** No fee schedule, limit, withdrawal activation, provider capability, ledger activation, KEK file, RPC endpoint or worker deployment exists. Operations guide: [WALLET-OPERATIONS.md](WALLET-OPERATIONS.md).

**What was delivered:**

- **Spending-restriction race (BLOCKERS).** Migration `202612040001` makes reservations and internal transfers take the P9-REV-001 customer guard shared (the transfer for both customers, in id order) in READ COMMITTED.
- **Registry and provider mapping.**
  - `stablecoin-registry.psql` seeds Polygon and Solana, three VERIFIED contracts and Polygon USDT as UNVERIFIED (bridged); superseded on 2026-12-09 by DEC-029 (all four VERIFIED).
  - `integrations.provider_assets` holds the per-environment OnSwitch mappings, with catalog reconciliation in the provider worker. Duplicate IDs: identical entries verify, conflicting ones go AMBIGUOUS.
- **Custody.**
  - AES-256-GCM envelope v2, with XChaCha20 records still readable.
  - Software KEK protector (`SOFTWARE_KEK_AES256GCM`, HKDF per-wrap keys).
  - Custodial OnSwitch wallets created by the signer: one per customer and environment, recovered by name lookup and export, the key verified against each address, and addresses attached only after a second authenticated read.
- **Withdrawals (IMP-P10-001–012):**
  - quotes bound to a `WITHDRAWAL` challenge;
  - session confirmation and a single-use proof;
  - an Idempotency-Key, with funds reserved through `ledger.reserve_funds`;
  - an executor login that re-checks every gate and submits once from the customer's own OnSwitch wallet;
  - lookups, and history matching for uncertain outcomes (never resent);
  - a chain verifier login that settles only on final chain evidence: amount to custody, fees to revenue 4110, actual network cost to expense 5100;
  - dual-control resolutions;
  - withdrawal and custody-balance reconciliation;
  - fee schedules, limits and activations, all empty by default.
- **Chain RPC.** `ChainRpc` reads Polygon at the `finalized` tag, checks receipt block hashes against canonical blocks, and reads Solana at `finalized` commitment. It checks chain identity and serves deposits and withdrawals in the `chain` worker lane.
- **Customer API.** Quote, confirm, submit, list, detail and cancel at `/api/v1/withdrawals…`, plus `GET /api/v1/activity`.
- **Web.**
  - `/app/withdraw`, `/app/withdrawals/[id]` and `/app/activity`;
  - Token and network artwork sourced from CoinGecko served locally; the visible attribution was removed by owner direction on 2026-12-09, and the legal and caching conditions remain open in [BLOCKERS.md](BLOCKERS.md).
  - a Withdraw action only while a network is open;
  - Activity in the navigation, with Preferences off the phone tab bar.
- **Sandbox acceptance.** `onswitch-sandbox.yml` gains an opt-in `wallet_lifecycle` input. It creates one empty wallet and records the key-derivation evidence; it makes no transfers.

**GitHub Actions on this branch** (`phase-one.yml`; failures read from check-run annotations):

| Commit | Run | Result |
|---|---|---|
| `b3a4f48` | 47193195957 | Failed: Clippy `manual_is_multiple_of`. Fixed in `7cee02a`. |
| `7cee02a` | 47196825162 | Failed: Clippy `explicit_auto_deref` (vault). Fixed. |
| `f7d3f93` | 47197957183 | Backend failed: 394 passed, 10 failed. The withdrawal suite's setup hit `\set` in the registry script, which raw SQL cannot run, and Clippy flagged `unusual_byte_groupings`. Both fixed. All other suites passed. |
| `268df96` | 47232179683 | Backend failed: 407 passed, 1 failed. The fee-estimate reference amount carried numeric scale; it is now `trunc(...)`, fixed in `89a0375`. Frontend and release jobs passed. |
| `89a0375` | 47237739756 | **All three jobs passed.** Backend: 408 passed, 0 failed, 1 ignored (the sandbox test), including withdrawals 10, provisioning 4, custody 18, deposits 14, ledger 18, transfers 6, wallets 9 and providers 11. Frontend: lint, build, typecheck and the full Node and browser suite, including the new withdrawal, activity and 360 px overflow tests. Release job passed. |

| `8c6dcae` / `0293b53` | 47242585658 / 47242756730 | Frontend and release passed. Backend: 409 passed, 1 failed. The new API case expected 409 on a repeated cancellation, but cancellation is idempotent by design: it returns the cancelled withdrawal, and the release happens once. The test and API §21.6 were corrected in the next commit. |

The PR records the final head and its run.

**Local, targeted checks** (throwaway PostgreSQL 18 cluster, never the owner's databases):

- Migrations, grants (each self-verifying, rerun idempotently) and the registry applied.
- An SQL smoke test of the full lifecycle (quote → confirm → submit → replay → executor → provider status → chain result → COMPLETED) left exact balances: customer available 89.74 USDC, custody 89.818933, revenue 0.26, expense 0.181067, and 0 integrity violations.
- The provider-estimate fee path quoted a network fee of 0.199174 USDC (0.181067 × 1.1, rounded up).
- Frontend: `tsc --noEmit` clean; `tests/withdrawals.test.mjs` 9/9 passed.

**Not run:**

- any OnSwitch sandbox request from this branch, because no credentials are available to the agent;
- the `wallet_lifecycle` acceptance;
- any fund-moving transfer, which is not authorized;
- any live chain RPC verification, because no endpoints are provisioned.

Acceptance scenarios that depend on these remain unverified.

## 2026-12-03 · Runtime and service consolidation (PR #32 — merged into `main` at `58e33ad`)

Branch `refactor/deypay-runtime-consolidation` ([PR #32](https://github.com/Kenule-Africa/Daypay/pull/32)) incorporates `main` through PR #31 (`a05a48a`, documentation reconciliation over the Phase 9 baseline `3cccf7a`) and consolidates the HTTP listeners, worker supervision and release packaging documented in [RUNTIME.md](RUNTIME.md).

- **Scope:** shared HTTP health/readiness probes and bounded graceful shutdown (`deypay-common/src/http.rs`); independently supervised worker lanes with per-workload PostgreSQL role/function readiness probes (`deypay-worker`, `deypay-infrastructure/src/database.rs`); exact-revision Dockerfiles and `build.sh`; `compose.release.yaml`, `verify-release.mjs`, `database.sh` and `nginx.conf.template`; and the CI release stack test (`scripts/runtime-release-ci.sh` and `scripts/runtime-release.test.mjs`).
- **CI remediation:** formatted `deypay-worker/src/main.rs` and `deypay-worker/src/scheduler.rs`, fixed the database-recovery step in `scripts/runtime-release-ci.sh` (`docker compose start postgres` before `compose up -d --wait`) and added a hosted `POST /api/v1/auth/register` `503` check, updated `scripts/registration-sandbox-smoke.mjs` so `APP_ENV=production` asserts fail-closed startup without verified TLS/direct `deypay_app` login, and removed the accidentally committed local `prompt.md` and `.gitignore` entry.
- **Boundaries preserved:** `deypay-custody` remains excluded from API/worker/release images, authentication and webhook routing remain isolated from the general API, financial activation gates and Phase 9 eligibility/ledger controls remain unchanged, and all production readiness blockers in [BLOCKERS.md](BLOCKERS.md) remain open. See PR #32 for exact-commit GitHub Actions results.

## 2026-12-03 · Reconciliation of merged work and current task status

The verified `main` baseline is merge commit `3cccf7af79af06421c5663e1ec9be38903d6c85f` (PR #30). The working tree and `origin/main` matched this SHA before this documentation-only branch was created.

### Phase 8 · PR #27

PR #27 merged at `7b0a6e5`; its backend and frontend Actions checks passed on head `3eec2ad28202c0cddcd759086311754b3e6972bd` in run [46766722156](https://github.com/Kenule-Africa/Daypay/actions/runs/46766722156). Only the failure-only Rust annotation step was skipped. IMP-P8-001–012 are Completed: their interfaces, transport, persistence, webhook intake, jobs and polling implementation are merged and covered by the accepted CI suites. IMP-P8-013 remains Blocked because the manually dispatched OnSwitch acceptance workflow has no passing run. IMP-P8-014 also remains Blocked: the adapter implements `GET /asset`, `GET /payment/status` and webhook authentication, but only the owner-reported `GET /asset` success exists, outside CI; payment-status lookup and signed webhook delivery lack actual sandbox evidence required by roadmap §21.

The documented P8 P2 finding (missing `data` incorrectly treated like explicit `null`) was fixed and regression-tested. The later automated GitHub review request could not run because of quota; no separate human approval is recorded in the PR review history. The owner merged the PR. This entry records the implemented task scope and CI outcome, not a claim that every adapter operation passed sandbox acceptance.

### Phase 9 · PR #30

PR #30 merged at `3cccf7a`; implementation head `cc89ec9c5e92bc5f0ad3c62d957da8c3253b4bb4` passed the backend and frontend jobs in Actions run [47042309427](https://github.com/Kenule-Africa/Daypay/actions/runs/47042309427). Only failure-only annotation steps did not run. The review remediation on `cacf7c1` also passed run [47039407125](https://github.com/Kenule-Africa/Daypay/actions/runs/47039407125).

- Completed: IMP-P9-002, P9-003, P9-006, P9-007, P9-008 and P9-010. Their implemented ingestion, attribution, crediting, idempotency, customer status/history and failure-test scope is covered by the merged backend, PostgreSQL, HTTP and frontend checks.
- Blocked: P9-001 has no provider address adapter; P9-004 has no approved chain-finality source; P9-005 has no approved screening provider/policy; P9-009 lacks provider-side recovery polling for missed webhooks and depends on custody-blocked OnSwitch wallets.
- P9-REV-001 (P1/High) is remediated and tested: deposit crediting serializes against customer status and restriction changes using the per-customer eligibility guard. The separate serialization gap for internal spending and reservations remains in [BLOCKERS.md](BLOCKERS.md); transfers, reservations and withdrawals must stay disabled.
- An automated GitHub review request for PR #30 could not run because of quota, and no separate human approval is recorded in its review history. P9-REV-001 is a documented review finding and its remediation is verified; do not infer a full independent PR approval from the owner merge.

PR #29's secure-custody foundation merged at `0d06731`; the CUS-REV-001 remediation is accepted, and the final backend/frontend checks passed on head `fc2f19c394bc652bd082d322ded1c4aed5a2bd85` in run [46790253206](https://github.com/Kenule-Africa/Daypay/actions/runs/46790253206). Only failure-only annotation steps were skipped. Its automated GitHub review request also failed due to quota, with no human approval recorded. The remediation is tested, but is not evidence of a complete independent review. PR #29 adds no roadmap task ID and enables nothing. No KMS/HSM protector, real chain signing, OnSwitch key import or custody activation exists.

The owner reports the OnSwitch account is verified and an authenticated `GET /asset` succeeded outside CI. This establishes account access for that read only. The sandbox acceptance workflow has no passing run; no other capability or production approval is established. PR #10 remains open, draft, unmerged and on hold.

The remote branch `refactor/deypay-runtime-consolidation` exists at the PR #29 baseline. No matching PR or accepted review was found; the owner describes the work as active. It is not accepted engineering work, and this reconciliation does not modify it.

The canonical snapshot in [TASKS.md](TASKS.md) now records 220 task IDs: 101 Completed, 9 Blocked, 2 In review, 1 In testing, 1 Deferred — Post-MVP and 106 Backlog. Phase 17 §30.4 and §30.7 are In progress because transfers and deposit pages/history are implemented, while address provisioning and unified transaction history remain outstanding.

## 2026-12-03 · Phase 9 review remediation: P9-REV-001 (customer restriction and credit concurrency)

**Finding.** P9-REV-001 (Copilot, P1/High) on `feat/phase9-stablecoin-deposits` at `3f4d3b8`. `deposits.credit_deposit` checked customer eligibility through `wallets.lock_receive_blocker`, which locked only the wallet row.

**Root cause.** `wallets.deposit_blocker` reads three kinds of state: the wallet row, `identity.users.status` and active `compliance.account_restrictions` rows. Only the first was serialized: `set_wallet_status` locks the wallet `FOR UPDATE`, which conflicts with the credit's `FOR SHARE`. The other two take effect when their writer commits, and nothing made that writer wait. A new restriction row cannot be prevented by locking existing rows, and the status column is on a different row. So a restriction could commit after the credit's check and before the credit's commit, and a restricted customer could be credited. No credit could actually occur on this branch (nothing is activated), but the invariant did not hold.

**Fix.** Migration `202612021001`, which is not on `main`, was corrected in place; no accepted migration was edited.

- **The guard.** `wallets.customer_eligibility_guard(customer)` is one transaction-scoped advisory lock per customer. It needs no table privilege, and credits for different customers never wait for each other's guard.
- **Readers.** `wallets.lock_receive_blocker` takes the guard shared, then the wallet row `FOR SHARE`, and only then reads the rule, in a new statement whose READ COMMITTED snapshot postdates both locks. It refuses REPEATABLE READ and SERIALIZABLE callers, whose snapshot could predate the locks.
- **Writers.** `AFTER` row triggers on `identity.users` (when `status` changes, including the change made by the email-verification trigger) and on `compliance.account_restrictions` (insert, update, delete) take the guard exclusively for the affected customer or customers, in id order, through the SECURITY DEFINER function `wallets.serialize_customer_eligibility_change` owned by `deypay_wallet_owner`. The triggers fire for every writer, functions and administrators alike, so held PR #10's restriction engine will be covered when it merges. No grant changed.
- **Outcomes.**
  - Restriction first: the credit waits for the guard, then reads the committed restriction and goes to review (`REVIEW:ACCOUNT_RESTRICTED`); no journal is posted.
  - Credit first: the restriction waits until the credit's transaction, including its journal, has committed. The restriction then applies to every later credit.
- **Lock order in a credit:** customer guard (shared), wallet row (shared), deposit row (`FOR UPDATE`), ledger balance rows. Restriction writers take the user row (for a status change) and then the guard. No credit path locks user rows, so a status change and a credit cannot form a cycle. A transaction that changes both a restriction and a wallet status must change the restriction first: the opposite order (wallet, then guard) can deadlock with a credit, which PostgreSQL would detect and abort.
- **Not covered here.** Platform-wide controls (asset holds and suspensions, network or contract disablement, the `CUSTOMER_CREDIT` activation) still apply from the moment they commit, as before. The same customer-level gap exists in Phase 7 transfers and Phase 5 reservations (both disabled). It is recorded in [BLOCKERS.md](BLOCKERS.md) for before their activation.

**Tests** (`deypay-infrastructure/tests/deposits.rs`, independent connections coordinated by `pg_blocking_pids`, both for a new restriction row and for a status change to SUSPENDED):

- `a_restriction_that_commits_first_always_stops_a_pending_credit`:
  - A: the restriction holds the guard; the credit waits, then refuses, and no journal or balance results.
  - C: a restriction committed after the credit's transaction began and read the work queue is still seen.
  - D: an existing restriction refuses.
  - A REPEATABLE READ decision is refused.
- `a_credit_holding_the_guard_commits_before_a_restriction`:
  - B: the restriction waits for the uncommitted credit, which then commits.
  - Restricting another customer meanwhile does not wait.
  - Later credits are refused.
- `credits_stay_exactly_once_and_leave_nothing_when_rolled_back`:
  - F: a posted and rolled-back credit leaves no journal, balance, status change or event.
  - E: a second concurrent credit waits on the first's deposit lock and returns `ALREADY_CREDITED`; one journal.

**CI evidence on `cacf7c1`** (the fix): push run [47039407125](https://github.com/Kenule-Africa/Daypay/actions/runs/47039407125) succeeded.
- Backend: all required steps passed; 365 passed, 0 failed, 1 ignored (the manual OnSwitch sandbox test).
  - `deposits`: 14 of 14, including the three new tests.
  - `ledger` 18, `wallets` 9, `transfers` 6, `providers` 10, `persistence` 16, `registration` 11, `custody` 18.
  - `registration_http` 65, including the deposit HTTP cases and the authentication regressions.
- Frontend: lint, build, typecheck and tests passed.
- The only steps not run are the failure-only annotation steps.

## 2026-12-03 · OnSwitch account verified by the owner

The owner reports that the OnSwitch account is verified and that an authenticated asset-catalog request (`GET /asset`) succeeded with the sandbox key. This clears the credential and account issue recorded on 2026-12-01 (HTTP 401). The check was made outside the CI workflow, so no run or evidence reference is recorded yet. Capability stages are unchanged until the "OnSwitch sandbox acceptance" workflow records its evidence. Nothing is activated.

## 2026-12-03 · Phase 9 stablecoin deposits — implementation record

*This implementation record predates the task-status reconciliation above. PR #30 is merged; the current per-task decisions are in [TASKS.md](TASKS.md).*

**Assignment.** IMP-P9-001–010 as one full-stack delivery on `feat/phase9-stablecoin-deposits`, branched from `main` at `0d06731` (the PR #29 merge, so the secure custody foundation is accepted on `main`). Task statuses and the per-task record are in [TASKS.md](TASKS.md); engineering defaults pending owner confirmation are in [DECISIONS.md](DECISIONS.md); blockers are in [BLOCKERS.md](BLOCKERS.md).

**Backend.**

- Migration `202612021001_stablecoin_deposits.sql`: `payments.deposits`, `payments.deposit_observations`, `payments.deposit_screening_decisions`, `integrations.provider_networks`, the `deposits` functions (owned by NOLOGIN `deypay_deposits_owner`), `ledger.credit_deposit`, `ledger.reversal_of`, `wallets.lock_receive_blocker`, `operations.reconcile_deposits`, and a WALLET_RECEIVE branch in `integrations.process_provider_webhook`.
- Roles and grants: `deposit-roles.psql` and `deposit-grants.psql`, with allowlist entries in the ledger, wallet, payments and provider scripts. The grant script refuses a login holding the processor with the observer or an operator role.
- Rust: `deypay-domain` deposit lifecycle; `deypay-application` deposit service, `DepositCreditor`, the `ChainTransferSource` port and `DepositVerifier`; `deypay-infrastructure` adapters and the opt-in worker loop (`DEPOSIT_CREDITING_ENABLED`); the OnSwitch receive normalization; `GET /api/v1/deposits` and `/{deposit_id}`.

**Frontend.** `/app/deposits` (stablecoin and network selection, the verified address with copy and a server-rendered QR code of exactly that address, network warnings, pending, unavailable and request states, history as a list on phones and tablets and a table on desktops) and `/app/deposits/[id]`, with bounded refresh while something is in progress. `uqr` (MIT, no dependencies) encodes the QR on the server; `jsqr` is a test-only decoder.

**Defects found and fixed during CI.**

- `deposits.record_provider_observation` used a regular expression with a 512 repetition bound; PostgreSQL allows 255, so every WALLET_RECEIVE webhook failed with 2201B. Fixed with an unbounded pattern and a length check (`4b927fe`).
- The deposit page overflowed a 360px phone by 74px: an implicit `auto` grid column let a truncated history line set a 402px minimum. Fixed with `minmax(0, 1fr)` columns and `min-w-0` grid children (`4672037`).
- Self-review: a chain answer the database refuses aborted the whole verification batch, and that target sorts first on every run. It is now counted as rejected and skipped (`0690e4e`).
- CI tooling: failing frontend tests are now published as check-run annotations (`scripts/annotate-node-test-failures.mjs`), as Rust failures already were. This is what made the overflow diagnosable without log access.

**Tests that ran in Actions.**

- PostgreSQL (`--test deposits`, 11 scenarios): provider ingestion and attribution with every held disposition; duplicate and re-identified deliveries; unreadable transfers; chain identity binding; configured finality (count, attestation, no policy); contradictions before and after finality; several transfers in one transaction; ambiguity; conflicting evidence; Solana instruction indexes; 18-decimal conversion and unrepresentable dust; absence handling; malformed evidence refused; concurrent observations creating one deposit; screening permissions, finality and self-decision rules; platform gates with backoff; eight concurrent credit attempts posting once; the journal's accounts, amounts and event identity; the CHECK constraints refusing credits without their conditions; customer restrictions, ceilings, rejections and late deposits; a wallet suspension racing a credit; reorganization after credit, reinstatement and reversal through the Phase 5 maker-checker correction; reconciliation items and cases without changing anything; customer isolation and pagination; role reach and separation; the lifecycle against the domain over every pair.
- HTTP (`registration_http`, 2 deposit cases): session required; ownership, pagination, exact public fields and 404s.
- Unit: deposit lifecycle, credit outcomes, the creditor, the verifier (including a refused answer), the worker configuration, the OnSwitch receive normalization and the deposit JSON.
- Frontend: QR encoding decoded by an independent reader; stage wording without review reasons; confirmations; warnings; and in the production build with Chromium, the address and decodable QR, pending and unavailable networks without any address, unavailable services, session expiry, details and 404s, no horizontal overflow at 360, 768 and 1440px, the desktop table, and copying the exact address.
- The existing provider test now expects `DEPOSIT_TRANSFER_MISSING` for a receive event without a normalized transfer.

**CI evidence on `0690e4e`** (final implementation commit): push run [47029968175](https://github.com/Kenule-Africa/Daypay/actions/runs/47029968175) succeeded.

- Backend: every step passed, including formatting, locked Clippy, build and workspace tests, the live HTTP/worker checks, the disposable-PostgreSQL suites, the release-boundary check and the lockfile check. The test notice reports 362 passed, 0 failed and 1 ignored across 31 binaries; the ignored test is the manually dispatched OnSwitch sandbox acceptance, as on `main`. `deposits` passed 11 of 11, `providers` 10, `registration_http` 65 (including the two deposit cases), `ledger` 18, `wallets` 9, `transfers` 6 and `custody` 18.
- Frontend: `npm ci`, lint, build, typecheck and the frontend tests passed.
- The only skipped steps are the two that publish failures as annotations, which run only when a step fails.
- Earlier runs on this branch: [46993800292](https://github.com/Kenule-Africa/Daypay/actions/runs/46993800292) (`b836f37`) and [46995421395](https://github.com/Kenule-Africa/Daypay/actions/runs/46995421395) (`0b47161`) failed on the regular-expression defect; [47028690833](https://github.com/Kenule-Africa/Daypay/actions/runs/47028690833) (`4b927fe`) passed the backend and failed the phone-width test; [47029779784](https://github.com/Kenule-Africa/Daypay/actions/runs/47029779784) (`4672037`) passed.

**Not verified, and not claimed.** No provider, network, chain source or screening provider was contacted. Registry rows, chain evidence and activations in the tests are fixtures. No OnSwitch address or signed deposit webhook exists, and no sandbox capability is recorded as verified (the owner has since verified the account; see the entry above). Nothing is activated anywhere.

## 2026-12-02 · PR #29 review remediation: CUS-REV-001 (signing concurrency)

**Finding.** CUS-REV-001 (Copilot, P2/Medium) on [PR #29](https://github.com/Kenule-Africa/Daypay/pull/29) at `682e199`. `custody.signing_verdict` read the customer proof and the withdrawal without locking them.

**Root cause.** The reads were plain READ COMMITTED reads. A proof revocation or withdrawal cancellation could commit between them and the signature's commit. The re-check inside `record_signature` narrowed that window but did not close it. Chain signing is disabled, so no funds were at risk, but the transaction-bound authorization guarantee did not hold.

**Fix.** Migration `202612020001`, which is not yet on `main`, was corrected in place.

- **New payments interface.** `payments.lock_execution_authorization` is owned by `deypay_payments_owner`, which already updates both rows.
  - It reads the withdrawal and then its proof `FOR SHARE`, holding both locks until the caller's transaction ends.
  - `signing_verdict` and `authorize_signing` read both rows only through it. So do `begin_signing`, `signing_material` and `record_signature`, which call the verdict.
- **How races resolve.** Any revocation or status change is an `UPDATE` of a locked row:
  - if the change commits first, the decision refuses (`CU007` at authorization);
  - if the decision locks first, the change waits for the signature's commit.
- **Grants.**
  - The custody owner's direct `SELECT` on `payments.transactions`, `identity.transaction_proofs` and `identity.verification_challenges` was removed, and `custody-grants.psql` now verifies it is absent.
  - `payments-grants.psql` allowlists the new interface for the custody owner only, and its checks now cover the custody roles.
- **Lock order** in a signing transaction:
  1. the freeze control (shared);
  2. the authorization;
  3. the withdrawal;
  4. the proof;
  5. the key.

  Phase 10 must lock a withdrawal before its proof. [CUSTODY.md](CUSTODY.md) §4 records this order, the fencing boundary and the remaining limitations.

**Tests.** `signing_and_proof_revocation_are_serialized` and `signing_and_withdrawal_cancellation_are_serialized` each run on independent connections, coordinated by PostgreSQL's lock graph (`pg_blocking_pids`) rather than timing. Each covers three orders:

- the change commits first: the authorization is refused, and the signature is refused and recorded;
- the change holds its row first: the decision waits, then refuses;
- the decision holds the rows first: the change waits until the signature commits, a second signer gets `UNAVAILABLE`, and the authorization is consumed once.

The grants test also proves that no runtime role can call the interface.

**CI on `0a88170`.** Two runs, both of which passed:

- push run [46980476099](https://github.com/Kenule-Africa/Daypay/actions/runs/46980476099);
- pull-request run [46980489977](https://github.com/Kenule-Africa/Daypay/actions/runs/46980489977), which tests the merge with current `main`.

In both, the backend and frontend jobs succeeded, as did the release-boundary step and the lockfile check.

- **Totals:** 339 passed, 0 failed, 1 ignored (the opt-in OnSwitch sandbox test).
- **Custody:** `custody` 18/18 (both new race tests and every earlier freeze, authorization and forged-setting test) and custody unit tests 14/14.
- **Existing suites:** ledger 18, wallets 9, transfers 6, providers 10, persistence 16 and the API suites.

PR #29 reports `mergeable` with state `clean`. No test was run locally.

## 2026-12-02 · Secure custody foundation (in review; nothing activated)

Owner-directed assignment on `feat/deypay-secure-custody`, branched from `main` at `7b0a6e5` (PR #27 merged). Design, threat model and operations guide: [CUSTODY.md](CUSTODY.md).

**Implemented:**

- Migration `202612020001_secure_custody.sql`, with:
  - root-key references;
  - the envelope-encrypted vault (`custody.wallet_keys`);
  - append-only lifecycle history;
  - freezes and the freeze lock;
  - administrator signing activations;
  - transaction-bound signing authorizations;
  - dual-controlled approvals;
  - 43 functions with pinned search paths.
- `custody-roles.psql` and `custody-grants.psql`, with self-verifying isolation checks.
- Custody entries in the ledger and wallet allowlists.
- Domain custody rules.
- The `deypay-custody` crate: key formats and the key-to-address check; XChaCha20-Poly1305 envelopes; zeroizing secrets; the protector boundary; import, custody jobs and the signing gate.
- The `deypay-custody-signer` binary, which fails closed.
- Phase 7 transfers, the ledger and the provider framework are unchanged.

**Disabled:**

- No production root-key protector, chain transaction builder or signing activation exists.
- OnSwitch key import stays disabled.
- `custody.authorize_signing` is granted to no runtime role.

**Verification.** Local checks only:

- `cargo fmt --all -- --check`;
- `cargo metadata` resolved the lockfile, adding 27 packages without changing an existing version;
- targeted `cargo check` and `cargo clippy -- -D warnings` of `deypay-custody` with `postgres-tests`, covering the library, binary, unit and integration-test targets, with no warnings;
- the CI dependency-boundary checks: the API, worker, infrastructure and application crates do not link `deypay-custody`, and a default build excludes `test-key-protector`.

No test was run locally.

**GitHub Actions** (push runs, workflow "Phase 1 verification"):

| Run | Commit | Result |
|---|---|---|
| [46787012683](https://github.com/Kenule-Africa/Daypay/actions/runs/46787012683) | `deef913` | **Failed.** The migration did not apply: PL/pgSQL ends an `IF` condition at the first `THEN`, so a `CASE` inside one must be parenthesized. Every PostgreSQL suite failed at setup. Formatting, workspace clippy, the build, unit tests, the live health checks and the frontend passed. |
| [46788817872](https://github.com/Kenule-Africa/Daypay/actions/runs/46788817872) | `43be33d` | **Failed.** The migration applied and every existing suite passed. Ten of sixteen custody scenarios passed; the six that sign failed on a column name in the signing gate's query. This commit also fixed a self-review finding: the signer functions no longer trust a transaction setting a signer login could forge. |
| [46790253206](https://github.com/Kenule-Africa/Daypay/actions/runs/46790253206) | `fc2f19c` | **Passed.** Backend and frontend jobs both succeeded. 337 tests passed, 0 failed, 1 ignored (the opt-in OnSwitch sandbox test), including `custody` 16/16 and custody unit tests 14/14. The ledger, wallet, transfer, provider, persistence, registration and API suites all passed. The dependency-boundary step and the lockfile check passed. |

## 2026-12-02 · PR #27 review remediation

[PR #27](https://github.com/Kenule-Africa/Daypay/pull/27) was reviewed at `d09e305`. Two changes follow from the review.

- **Missing `data` is invalid (Copilot finding, P2).** The OnSwitch envelope decoded a missing `data` field exactly like an explicit `data: null`, so a payment status answer without `data` became a weak NOT_FOUND observation. The decoding boundary in `backend/crates/deypay-infrastructure/src/onswitch.rs` now keeps the two apart, and callers must handle each case:
  - missing `data`: `InvalidResponse`, for both the payment lookup and the asset catalogue;
  - explicit `data: null`: still the conservative NOT_FOUND for a payment lookup, and `InvalidResponse` for the asset catalogue, which is a documented array;
  - a valid object: the existing documented status handling;
  - malformed or inconsistent data: `InvalidResponse`.
  Regression tests cover the decoding boundary directly, the payment lookup and the asset catalogue.
- **Merge conflict with `main`.** `main` had added `.github/workflows/onswitch-sandbox.yml` separately (PRs #25 and #26), so the manual sandbox workflow can be dispatched. Both sides held the same text, with CRLF line endings on `main`. `main` was merged into the branch normally, keeping `main`'s validated file byte for byte, so the PR no longer changes it. History was not rewritten.

IMP-P8-013 stays Blocked until a real sandbox request authenticates. Wallet creation, key custody and financial operations remain unimplemented.

## 2026-12-01 · OnSwitch sandbox acceptance: HTTP 401, credential or account issue

The owner dispatched "OnSwitch sandbox acceptance" on `5f40320` ([run 46589936398](https://github.com/Kenule-Africa/Daypay/actions/runs/46589936398)). The build step passed in 51 s. The acceptance step failed at its first request: `GET /asset` returned `ProviderError { kind: Authentication, delivery: Answered, http_status: Some(401) }`.

**Investigation:**

- **Documentation.** `authentication.md` (read directly) and `sandbox.md` document one host, `https://api.onswitch.xyz`, for both environments, the header `x-service-key` and `Accept: application/json`. The adapter sends exactly this. The host and path are constants, and the header and `Accept` value are asserted by the wire-contract unit test, which passes in CI.
- **Live API, probed without any credential.** `GET /asset` answered HTTP 401 `{"success":false,"message":"Access key not found",…}` in each case: with no key, with a value in `x-api-key`, with a Bearer token, and with an unrecognized `x-service-key` value. Probe timings from the engineering workstation were unreliable, because its connection to the host was intermittent, so no conclusion is drawn from them.
- **Secret.** The secret was present and well formed: an empty or malformed value fails before any request is made.

**Conclusion.** OnSwitch did not accept the key stored in `ONSWITCH_SANDBOX_SERVICE_KEY`. This is a credential or account issue (wrong, rotated-away or live key, or onboarding not yet approved); no code defect was found and no code was changed. IMP-P8-013 stays Blocked, and no sandbox capability is verified. Owner actions are in [BLOCKERS.md](BLOCKERS.md).

## 2026-12-01 · Phase 8 provider framework and OnSwitch adapter (status at implementation handoff)

At this 2026-12-01 handoff, before PR #27 was merged, IMP-P8-001–012 and 014 were In review and P8-013 was Blocked. PR #27's later merge and the reconciled statuses are recorded at the top of this file. Nothing is enabled: ONSWITCH is registered as a `CANDIDATE` with no capability row, and no state-changing OnSwitch request exists.

**OnSwitch documentation review (2026-12-01).** The official pages at <https://docs.onswitch.xyz/> were read: authentication, sandbox, webhook, stablecoins, wallet, check-status, the API reference for get-assets, get-status, lookup-transaction, create-wallet, transfer-funds and offramp/initiate, and the `llms.txt` index. Only part of `openapi.json` could be read. The findings, cited per page, are in [PROVIDER-CAPABILITIES.md](PROVIDER-CAPABILITIES.md). Those that shaped the implementation:

- sandbox and live keys share one host;
- webhooks are HMAC-SHA256 of the raw body keyed with the service key, and the timestamp is not signed;
- `POST /wallet/create` returns a raw private key;
- idempotency, rate limits and errors other than 400 are undocumented;
- the payment status enums conflict.

| Task | Delivered | Verification |
|---|---|---|
| IMP-P8-001 Capability interfaces | Focused ports (`ProviderAdapter`, `AssetCatalog`, `OperationStatusLookup`, `WebhookAuthenticator`, `WebhookInbox`, `ProviderJobStore`). Restriction-first, environment-aware `integrations.capability_decision` and `integrations.eligible_providers`. | Application unit tests; PostgreSQL gating and production-approval tests |
| IMP-P8-002 Canonical errors | `ProviderError` with a kind (14 categories) and a delivery: `NotSent`, `Answered` or `Uncertain`. Only `NotSent` is safe to resend. State-changing failures other than 400/401/403/404/422 are uncertain. | Unit tests |
| IMP-P8-003 Operation states | Ten-state lifecycle and observation rules in `deypay_domain::provider`, enforced by a PostgreSQL trigger and decision function. A test compares Rust and SQL over every pair. | Domain unit tests; PostgreSQL lifecycle tests |
| IMP-P8-004 HTTP foundation | `ProviderHttp`: fixed HTTPS origin, TLS verified, redirects refused, connect and total timeouts, 256 KiB answers, path guard against leaving the origin, sensitive credential headers, no retries. | Loopback wire tests |
| IMP-P8-005 Credential isolation | `ServiceKey` (zeroized, redacted). `ONSWITCH_ENVIRONMENT` is bound to `APP_ENV`. Each database declares its environment once (`integrations.provider_environment`). The key lives only in the worker and the dedicated webhook listener. | Unit and PostgreSQL tests |
| IMP-P8-006 Request correlation | Operation id, idempotency reference, provider request reference, provider external reference and correlation id. Creation is idempotent, and one economic operation exists per transaction leg and attempt. | PostgreSQL tests |
| IMP-P8-007 Persistence | Migration `202612010001` extends the Phase 2 tables, adds append-only transition history, and ships `provider-roles.psql` and `provider-grants.psql` with self-verification. | PostgreSQL tests, including role boundaries |
| IMP-P8-008 Webhook receiver | `deypay-provider-webhooks` listener with a 64 KiB body bound; it acknowledges only after the record commits and answers 503 otherwise. | HTTP tests |
| IMP-P8-009 Webhook verification | HMAC-SHA256 over the raw body, compared in constant time; repeated or malformed signature headers are refused. | Unit and HTTP tests |
| IMP-P8-010 Webhook inbox | `integrations.record_provider_webhook`: one record per event identity, minimized data (no beneficiary details), and its job queued in the same transaction. | PostgreSQL and HTTP tests |
| IMP-P8-011 Durable workers | `ProviderWorker` in `deypay-worker`: leased jobs, crash recovery, bounded attempts, deferral while an operation is in flight, review on exhaustion. | PostgreSQL tests |
| IMP-P8-012 Status polling | Bounded exponential backoff that honors `Retry-After`. Observations never downgrade a state; contradictions, reversals and indeterminate statuses go to review. | PostgreSQL tests |
| IMP-P8-014 OnSwitch adapter | `GET /asset`, `GET /payment/status`, webhook authentication and normalization. Wallet creation is not implemented: custody is blocked. | Loopback wire-contract tests; **not sandbox-verified** |
| IMP-P8-013 Sandbox acceptance | Read-only acceptance test and the manually dispatched `onswitch-sandbox.yml` workflow. | **Not run**: no rotated sandbox key was available, and the `onswitch-sandbox` environment does not exist yet |

**CI** (push runs on this branch):

- [46575578521](https://github.com/Kenule-Africa/Daypay/actions/runs/46575578521) on `e95b4a5` failed. The `providers` PostgreSQL tests failed because PostgreSQL rejects regex repetition bounds above 255 (`{1,512}`); fixed in `56b0a32`.
- [46576540520](https://github.com/Kenule-Africa/Daypay/actions/runs/46576540520) on `56b0a32` failed. The Phase 6 registry test expected only the two earlier candidate providers; it was updated for the ONSWITCH candidate in `14b5f97`.
- [46577273757](https://github.com/Kenule-Africa/Daypay/actions/runs/46577273757) on `14b5f977b389007bbdcfc57feca892e8d205ab7a` passed backend and frontend with no mandatory step skipped:
  - formatting, workspace Clippy, build and tests;
  - live HTTP, worker and outage checks;
  - the PostgreSQL suites, including `providers` and the webhook listener cases in `registration_http`;
  - the lockfile check.

The same change also removed a possible webhook-versus-status-check deadlock found in review (`schedule_provider_status_check` no longer waits on a worker's job lock).

[46578066023](https://github.com/Kenule-Africa/Daypay/actions/runs/46578066023) on `5648c17bef2edb2adf14cd06c8171a9a2efdb44d` also passed backend and frontend. The new test-results notice records 299 passed, 0 failed and 1 ignored across 26 test binaries:

- `providers` PostgreSQL suite: 10 of 10 passed;
- `registration_http`: 63 passed, including the 3 webhook listener cases;
- infrastructure unit tests: 38 passed, including the OnSwitch and transport wire tests;
- application unit tests: 58 passed;
- domain unit tests: 46 passed;
- `onswitch_sandbox`: 1 ignored, as designed (real sandbox only).

**Local checks:** only `cargo fmt` and the tracking test, under the CI-first policy on the 8 GB workstation.

**Not verified or blocked:**

- real sandbox requests (IMP-P8-013);
- real signed webhook delivery, which needs a wallet or a payment;
- wallet creation, deposit addresses and custody;
- every state-changing OnSwitch operation;
- convergence of Phase 6 address routing on `integrations.capability_decision`.

See [BLOCKERS.md](BLOCKERS.md).

## 2026-11-29 · Phase 7 merged and Phase 8 preparation

- [PR #23](https://github.com/Kenule-Africa/Daypay/pull/23) (Phase 7 internal transfers) is merged into `main`. Merge commit: `2f0cdfd1606062dc07b9fd03c11625efca357d19`.
- Final Phase 7 head: `93ce054ed3b7a912b9ca4423c60c85fa00f83a0c`.
- Both GitHub Actions runs on that head passed: [46260639005](https://github.com/Kenule-Africa/Daypay/actions/runs/46260639005) and [46260644209](https://github.com/Kenule-Africa/Daypay/actions/runs/46260644209).
- IMP-P7-001–010 are Completed — Engineering Accepted.
- Internal transfers are not production-enabled. `NoApprovedPolicy` refuses every transfer, and the activation gates in [BLOCKERS.md](BLOCKERS.md) remain open.
- Phase 8 Provider Integration Framework (IMP-P8-001–014) is the next scheduled engineering phase. Its tasks are Backlog and unassigned; no provider adapter is implemented.
- OnSwitch is the selected primary provider. Nuvion and ImportaPay remain alternatives. No OnSwitch capability is verified or approved (see [PROVIDER-CAPABILITIES.md](PROVIDER-CAPABILITIES.md)).
- Planned integration acceptance is real OnSwitch sandbox testing. No mock provider is a prerequisite.

## 2026-11-27 · Phase 7 internal transfers in owner review

[PR #23](https://github.com/Kenule-Africa/Daypay/pull/23) continues Claude’s two commits on `feat/claude-phase7-internal-transfers`, based on accepted `main` at `d2aa9ea`. Codex retained the eight uncommitted Phase 7 documentation edits in the original worktree.

| Roadmap tasks | At the handoff head `831cdf3` | Takeover work |
|---|---|---|
| IMP-P7-001–002 | Exact username resolution and per-customer lookup budgets worked under the restricted API login after Claude’s fix. | Verified the PostgreSQL diagnosis and added a direct SQL contract check for a retired handle. |
| IMP-P7-003–005, 007 | Request validation, the financial gate, Phase 6 wallet restrictions, the per-operation ceiling, available-funds checks and atomic Phase 5 posting were implemented. | Retained the existing ledger and tested the authorization and posting paths with both allowed and refused fixture transfers. |
| IMP-P7-006 | Session-bound confirmation and single-use proofs existed. Concurrent challenge replacement and expiry after lock waits needed correction. | Serialized replacement per session, bounded proof lifetime by session expiry and enforced the shipped policy at confirmation. |
| IMP-P7-008 | Concurrent repeats posted once. The response still read the recipient’s current profile. | Captured the accepted result in the existing idempotency record. For earlier internal-test records, the upgrade captures the permitted names available at migration time. |
| IMP-P7-009 | Both participants had history and a shared reference. A full last page exposed an unnecessary continuation. | Verified that a cursor leads to an older participant-visible row before returning it. Connected the eligible wallet’s Send action to its asset. |
| IMP-P7-010 | Rust, PostgreSQL, HTTP and frontend suites existed. Browser confirmation/retry and the edge cases above lacked coverage. | Added database, HTTP and headless Chromium regressions. The browser test exercises the built frontend against a test API fixture. The authenticated Rust routes exercise the real ledger and PostgreSQL in the separate HTTP suite. |

**Recipient lookup diagnosis.** The linked failure ran on `b92e25166349c56e4bc7e7b9d630d766771e6844`. On an isolated PostgreSQL 18 cluster with the branch migrations and grants, `deypay_app` received SQLSTATE `42804` at `IF NOT FOUND`. PL/pgSQL resolved the record variable named `found` instead of its Boolean status flag. Rust mapped this database error to `Unavailable` before decoding any row. With Claude’s rename and identical grants, the exact case-insensitive lookup returned the four API fields and a prefix returned zero rows. Both CI jobs then passed on `831cdf36a41deffaadf96b59a9f25eb9e6873eda`. [Original backend job](https://github.com/Kenule-Africa/Daypay/actions/runs/45982882904/job/140450995773) · [Handoff-head CI](https://github.com/Kenule-Africa/Daypay/actions/runs/45984272305)

**Final review and verification (2026-11-29).** At head `f8c9fac618d51abc12e510a35a1c44f3fe0dc608`, GitHub Actions run [45991183973](https://github.com/Kenule-Africa/Daypay/actions/runs/45991183973) passed both `backend` (13/13 steps, including formatting, locked workspace Clippy/build/tests, live health/outage checks, and disposable PostgreSQL `--test persistence`, `--test registration`, `--test ledger`, `--test wallets`, `--test transfers`, `--test registration_http`, `--test email_verification`) and `frontend` (12/12 steps, including `npm ci`, lint, production build, typecheck, Playwright Chromium install, and `npm test`), with nothing skipped. Final review confirmed ledger atomicity, idempotent replay/conflict handling, session-bound authorization, customer/wallet isolation, fail-closed `NoApprovedPolicy` / unseeded activation controls, and real API frontend wiring without code defects. Status distinction: Phase 7 implementation is completed and CI-verified; engineering acceptance remains pending owner PR #23 review and merge; production approval and financial activation remain blocked on the gates below.

**Activation.** `NoApprovedPolicy` remains the production gate. The migrations seed neither a transfer activation nor a lookup budget. Windowed limits depend on held IMP-P4-007 and DEC-011. Regulatory treatment, KYC, risk, step-up, fees and lookup-policy approvals remain open. Phase 15 owns receipts and delivery of participant notifications from the durable completion event. [Blockers](BLOCKERS.md)

## 2026-11-27 · Phase 6 accepted; workstation environment upgraded to Phases 5 and 6

**Merges and CI.** Each push run below completed with conclusion `success`. Backend passed 13/13 steps and frontend 11/11, with no skipped or non-successful steps.

| PR | Merge commit | Push run |
|---|---|---|
| #20 Phase 6 wallets and assets (IMP-P6-001–010) | `1386d1b8658e5816efa252d532d085d6f5091a0b` | [45935622358](https://github.com/Kenule-Africa/Daypay/actions/runs/45935622358) |
| #21 Git Bash guide for the local environment ([LOCAL-DEVELOPMENT.md](LOCAL-DEVELOPMENT.md)) | `e8c74754d7c6a6129751b5e6933280f5d884b48a` | [45973301583](https://github.com/Kenule-Africa/Daypay/actions/runs/45973301583) |

IMP-P6-001–010 are therefore Completed — Engineering Accepted. That is not activation. The wallet policy defaults remain pending owner confirmation, and no network, token contract, provider capability, deposit, transfer or withdrawal is enabled.

**Workstation upgrade.** This was a local, environment-specific check on the private HTTPS environment (`https://127.0.0.2:8443`, PostgreSQL 18.7 on loopback). It is not deployment evidence.

1. **Checkout.** `main` was fast-forwarded to `1386d1b`. The existing database was backed up privately with `pg_dump` before any change.
2. **Migrations.** The environment's native migration transport applied `202611260001` (ledger) and `202611261401` (wallets). All 20 versions are recorded, and every checksum matches its file.
3. **Roles and grants.** Applied as the DBA in this order: `ledger-roles`, `wallet-roles`, `ledger-grants`, `wallet-grants`. Each script's self-checks passed. Afterwards:
   - `verify.psql` passed as `deypay_app`;
   - `identity.auth_acl_ok()` and `identity.auth_owner_ok()` both returned true;
   - the seven new roles are NOLOGIN, and no login holds any of them;
   - `deypay_app` can execute exactly the five customer wallet functions and has no ledger schema usage;
   - there are 0 capability activations, 0 operator logins, 0 networks and 0 provider capabilities;
   - the existing customers were preserved.
4. **Binaries.** `deypay-api` and `deypay-auth` were rebuilt from `main` (`cargo build --locked -p deypay-api --bins`) and installed in place, and the environment was restarted. The launcher's supervisor had already exited, so the two orphaned service processes were stopped manually first. The troubleshooting table in LOCAL-DEVELOPMENT.md now covers this case.
5. **Smoke checks.** These ran through the ingress against the `next dev` frontend, using a throwaway sandbox account. The account was registered and verified through the [local outbox](LOCAL-EMAIL-VERIFICATION.md), and its password was sent only to the loopback verifier.
   - **Registration and verification:** registration returned 202; verification returned 200, and reusing the link returned 422.
   - **Sign-in and account:** sign-in returned 200, and `/me` and preferences returned 200.
   - **Wallets:**
     - `GET /api/v1/wallets` returned USDC and USDT, both `active` with a 0.000000 balance;
     - wallet detail and balance returned 200;
     - `/networks` and `/assets/USDC/networks` returned empty lists;
     - wallet requests without a session returned 401.
   - **Logout:** logout returned 200, and wallet requests after it returned 401.
   - **Signed-in pages:** `/app`, `/app/wallets`, profile, preferences and security returned 200.
   - **Public pages:** `/`, `/login`, `/register` and `/forgot-password` returned 200.
   - **Expected results, not defects:**
     - Listing deposit addresses without a `network` parameter returned 400, as API §19 requires.
     - The `next dev` pages contain the session cookie in their debug data, the documented Next.js 15.5 development behaviour.
   - **Environment issue:** the wallet detail page first returned 500 ("Cannot find module './vendor-chunks/@radix-ui.js'"). A `next build` had been started in the same `frontend/.next` directory as the running `next dev` server. After the dev server was restarted, the page returned 200.
   - **Machine load:** on this 8 GB workstation, one registration attempt returned a transient 503.

**Not run or not established:** the production frontend build on the workstation, the owner browser walkthrough, external email delivery (IMP-P3-002 stays In testing), and any provider or financial operation.

## 2026-11-27 · Phase 6 wallet independent-review remediation (PR #20)

Claude resolved the independent review of PR #20 (reviewed commit `0a283f3`) on the same branch. The analysis, residual risks and test mapping are in [PHASE6-WALLET-REVIEW.md](PHASE6-WALLET-REVIEW.md). IMP-P6-001–010 remain In review.

- **Execution-time revalidation (confirmed):**
  - `wallets.begin_provisioning` now applies `wallets.deposit_blocker` before submitting a pending request. This is the same rule `request_deposit_address` uses. It covers wallet status, account and compliance restrictions, KYC, asset suspension and holds, network and contract enablement, and `CUSTOMER_CREDIT`.
  - It also requires the request's own provider to still be eligible.
  - The wallet is locked before the request.
  - A revoked request fails with its reason before any provider call. SUBMITTED and UNKNOWN requests stay lookup-only.
- **Provider precedence (confirmed):** `wallets.eligible_address_providers` replaces the arbitrary `DISTINCT ON` choice:
  - restrictions win at any scope;
  - the most specific scope decides, and its rows must agree;
  - order is by priority, then provider code.
- **Verification items 1–12:** no further defect found. Phase 9 requirements are recorded for late or unsolicited deposits, token precision and the deposit-address QR (FR-WAL-010). No new task ID.
- **Changes:**
  - the migration, modified in place because it is unmerged and has only been applied to disposable test databases;
  - two PostgreSQL tests in `tests/wallets.rs`;
  - documentation.

  No grant, role, endpoint or state changed.
- **Hosted CI:** run [45934155594](https://github.com/Kenule-Africa/Daypay/actions/runs/45934155594) on `77397b2` passed backend and frontend.
  - PostgreSQL suites: wallets 9/9 (both new tests included), ledger 18/18, persistence 16/16, registration 11/11, email verification 5/5, `registration_http` 57/57.

## 2026-11-27 · Phase 6 wallet and asset management (IMP-P6-001–010)

Claude implemented Phase 6 on `feat/claude-phase6-wallet-asset-management`, branched from `main` at `a9bf52b`. It builds on the merged Phase 5 ledger (PR #18, merged at `5ddb1c1`; push run [45905299130](https://github.com/Kenule-Africa/Daypay/actions/runs/45905299130)) and PR #19 (merged at `a9bf52b`). All ten tasks are In review; engineering acceptance follows owner review and merge.

**Capabilities**
- **Registries (P6-001–003):**
  - Assets have approved types and precision, approval and suspension, and must have ledger chart accounts to be enabled. USDC/USDT (6) and NGN (2) are seeded.
  - Networks (EVM, Solana) have validated chain identifiers and evidence-gated enablement.
  - Token contracts are validated per family, verified before enablement, unique per network and immutable.
  - Only the DBA writes the registries, and the change history is append-only.
  - No network, contract or provider capability is seeded or enabled.
- **Wallets (P6-004/005):**
  - USDC and USDT wallets are created automatically, atomically and idempotently on the first wallet read, together with their zero-balance Phase 5 ledger accounts. Creation is safe under concurrency, and interrupted initialization is recovered.
  - Status transitions are enforced in PostgreSQL. Operator changes need the session-bound operator holding `WALLET_STATUS_CONTROL`, and status history is append-only.
- **Balances and APIs (P6-006):** the customer wallet, balance, deposit-address and network routes return exact decimal balances from `ledger.customer_balance`. A foreign, unknown or malformed wallet returns the same 404, and an unavailable store returns 503 with no substitute data.
- **Deposit addresses and provider boundary (P6-007/008):**
  - Address ownership is per customer and provider and may be shared across tokens. Addresses are never edited in place.
  - Requests are durable, and provider results are normalized behind the `DepositAddressProvider` port. `AddressProvisioner` submits once and only looks up after an uncertain outcome.
  - Routing uses the existing capability register, extended with verification stage, evidence, priority and health.
  - Only `deypay_wallet_provisioner` records results and verifies addresses.
  - Nuvion and ImportaPay are recorded as candidates; no adapter exists.
- **Restrictions (P6-009):** wallet status, account and compliance restrictions, KYC, asset suspension and holds, and ledger activations are combined fail-closed. Deposit addresses require KYC approval and `CUSTOMER_CREDIT` activation.
- **Frontend:** `/app/wallets` and `/app/wallets/[walletId]` show ledger balances exactly, status, restrictions, supported networks and deposit-address state. Moving money stays unavailable.

**Changes**
- Migration `202611261401_wallet_asset_management.sql`.
- `wallet-roles.psql` and `wallet-grants.psql`, which verify ownership, PUBLIC access, `search_path`, memberships and per-role allowlists.
- `ledger-grants.psql` now allowlists the wallet owner and checks only roles that exist.
- Earlier ledger and persistence fixtures were adapted to the seeded registry.

**Tests**
- PostgreSQL wallet suite (7 tests): registries, creation and concurrency, ledger-only balances, operator status control, fail-closed restrictions, and the full provider lifecycle (unknown outcomes, provider switching, shared and conflicting addresses, verification, privileges).
- 3 wallet HTTP cases and unit tests (domain +5, application +5, API +2).
- 7 frontend tests (3 unit, 4 page).

**Hosted CI:** run [45926817689](https://github.com/Kenule-Africa/Daypay/actions/runs/45926817689) on `5d1124a` passed backend (13/13 steps) and frontend (11/11).
- PostgreSQL suites: ledger 18/18, persistence 16/16, registration 11/11, wallets 7/7, email verification 5/5, `registration_http` 57/57.
- Unit tests: domain 43, application 48, API 6. Frontend: 29/29 node tests.
- Earlier runs on this branch failed on migration syntax (a reserved word, CASE inside IF), an existing capability table, grant verification evaluation order, a varchar/text return type and test fixtures. Each was fixed before this run.

**Not done**
- No deposit, transfer or withdrawal.
- No provider adapter, network, contract or capability enabled.
- Nuvion and ImportaPay capabilities unverified.
- Wallet policy defaults await owner confirmation.

See [BLOCKERS.md](BLOCKERS.md) and [PROVIDER-CAPABILITIES.md](PROVIDER-CAPABILITIES.md).

## 2026-11-26 · Phase 5 ledger independent-review remediation (PR #18)

Claude resolved the independent review of PR #18 (reviewed commit `85a5e71`) on the same branch. The analysis, residual risks and test mapping are in [PHASE5-LEDGER-SECURITY-REVIEW.md](PHASE5-LEDGER-SECURITY-REVIEW.md). IMP-P5-001–017 remain In review.

- **FinancialGate bypass (confirmed):**
  - Customer transfers, reservations and system credits to customers are now refused inside PostgreSQL (LE014) until the database administrator records an approved activation with a per-operation ceiling in `ledger.capability_activations`. None is seeded.
  - ADMIN attribution is limited to approved corrections.
  - A customer actor can move only their own funds.
- **Maker-checker identity spoofing (confirmed):**
  - Each controller function now acts only for the operator bound to the authenticated database login (`ledger.operator_logins`). A stated operator UUID is a claim that must match the binding (LE016).
  - No login is bound by default, so operator actions are fail-closed until administrative authentication (IMP-P16-001) issues per-operator credentials.
- **Provider evidence (confirmed):**
  - Settlement, provider-confirmed non-execution and remainder releases now require an outcome recorded through the new `deypay_ledger_evidence` role. The outcome is bound to the reservation's registered provider operation (LE015).
  - Workflows can no longer record EXECUTED.
  - A login cannot hold both the poster and evidence roles.
  - The evidence role is granted to no login.
- **Privileges:**
  - Grant verification now checks role memberships, an exact per-role EXECUTE allowlist, search_path pinning on every routine, and that `deypay_ledger_owner` cannot write the trust anchors.
  - A test installs every migration and the grants as a non-superuser migration administrator.
- **Tests:** 18 PostgreSQL tests (14 extended, 4 new adversarial tests). Every denied operation is checked to write no accounting, outbox or audit record. Hosted CI evidence for the exact commit is in the pull request.

## 2026-11-26 · Phase 5 financial ledger implementation (IMP-P5-001–017)

Claude implemented the complete Phase 5 ledger on `feat/claude-phase5-financial-ledger` under the owner's 2026-11-26 financial-architecture decisions. All seventeen tasks are In review; engineering acceptance follows owner review and merge.

- **Exact money and assets (P5-001/002):** checked 38-digit units, strict decimal parsing and formatting, approved precision (USDC/USDT 6, NGN 2) enforced by `wallets.assets`, and exact token-to-accounting conversion that rejects sub-unit remainders.
- **Ledger structures (P5-003–006, 012, 013):** the proposed §7.2 chart, account instances, accounting events unique by (economic key, purpose), journals, entries and signed balance projections. A deferred constraint rejects any journal that is unbalanced per asset at commit; history is append-only for every role.
- **Posting, reservations and corrections (P5-007–011, 014, 016):** SECURITY DEFINER functions own posting, transfers, reserve/consume/release with evidence-based release, maker-checker reversals and adjustments, and recovery cases instead of overdrafts. Locks follow account-id order; duplicate identities serialize on an advisory lock and replay.
- **Reconciliation (P5-015):** runs, immutable items, cases with investigation history, integrity reconstruction, customer-liability versus custody checks with automatic asset hold on a shortfall, and external balance/transaction evidence matching. No real provider reconciliation is claimed.
- **Tests (P5-017):** domain unit and randomized tests, application gate tests, and 14 PostgreSQL tests in `backend/crates/deypay-infrastructure/tests/ledger.rs` covering invariants, privileges, concurrency, idempotency, crash recovery, reversals and reconciliation. Hosted CI evidence for the exact commit is recorded in the pull request.
- **Not activated:** no financial endpoint, provider execution or live customer activity. The shipped `NoApprovedPolicy` gate refuses customer-initiated movements; remaining gates are in [BLOCKERS.md](BLOCKERS.md).

## 2026-11-26 · Local authentication browser-path follow-ups (Phase 17 account slice, IMP-P3-002 workstation)

This entry follows up the three open findings below. PR #16 (the workstation outbox) merged at `5aebe3d`; its push run [45869868410](https://github.com/Kenule-Africa/Daypay/actions/runs/45869868410) on `7faf84d` passed backend (13/13 steps) and frontend (11/11). **External email delivery remains unverified**, and IMP-P3-002 stays In testing.

**Fixed in the repository:**

- **Redirect origin.** The middleware sign-in redirect is now built from the forwarded `Host` and scheme. Under `next dev`, the redirect used Next's own `localhost:3000` origin, which Next.js leaves unchanged only for other hosts. A malformed `Host` falls back to `nextUrl`. The redirect is `no-store`. Verified on dev and production servers: `/app`, `/app/profile`, `/app/preferences` and `/app/security` redirect to `https://127.0.0.2:8443/login?next=…`. A new CI test covers this.
- **Windows startup path.** `npm run dev` now starts `next dev` through `scripts/next-dev.mjs` from a canonical, uppercase drive-letter project path. The earlier 500 ("Could not find the module …error.tsx#default in the React Client Manifest") occurred with a lowercase `c:\` project path and was intermittent. This matches the Next.js warning that a casing mismatch "can cause files to resolve inconsistently". Launched from a lowercase `c:\` directory, the launcher's server rendered every account page with a real session. Unit tests cover the path rule.

**Token exposure, investigated:**

- **Production:** no exposure. A production build was checked through ingress-equivalent headers with a real session. `/`, `/login`, `/register`, `/app`, `/app/profile`, `/app/preferences` and `/app/security`, in both HTML and RSC payloads, never contained the token (21/21 checks). A new CI test asserts the same on every build.
- **`next dev`:** exposure is inherent to Next.js 15.5's development tooling and cannot be removed from application code. In development, `cookies()` and `headers()` resolve through `makeDevtoolsIOAwarePromise`, and React serializes that I/O entry's value (the cookie jar) into `self.__next_f`. Reading the cookie inside `.then` did not help, because the leaked value is Next's own `cookies` I/O entry. Removing it would mean moving session handling out of server rendering, which needs an owner decision. Mitigation: authenticated acceptance through the ingress uses `npm run build` and `npm run start`. The README warns that development pages expose request cookies.

**Local environment (private, outside Git):**

- **Ingress:** the Caddy fallback now forwards one well-formed `__Host-deypay_session` (64 lowercase hex) to the web app, and nothing else, on non-`/_next/*` requests. Authorization stays stripped. Malformed, uppercase, duplicated, absent and other-only cookies reach the app cookie-less; valid cookies alone or among others pass through (7/7). Verifier routes are unchanged.
- **Credentials:** the four local PostgreSQL role passwords that had appeared in tool output were rotated. libpq computed SCRAM verifiers client-side and the roles changed in one transaction. Five protected files were updated in place. New logins succeeded, old passwords were rejected, and API, verifier and HTTPS readiness returned 200 after restart.

**Password recovery on the workstation (IMP-P3-008):**

- The local verifier now runs with `PASSWORD_RECOVERY_ENABLED=true`. Before this, `forgot-password` returned 503 ("temporarily unavailable"); it now returns 202.
- The workstation outbox example now also runs the production `RecoveryWorker` (sandbox scope, loopback `/reset-password` page, own random key) when `PASSWORD_RESET_BASE_URL` is set. Reset links are redeemed through the real `/reset-password` page and the verifier endpoint.
- A private launcher, `admin\email-outbox.py`, runs it with the worker role. External delivery is still not exercised.

**Still to do:**

- **Owner browser walkthrough:** sign-in, dashboard, profile, preferences, security, refresh and logout through `https://127.0.0.2:8443`. It was not run by the agent: the browser extension was unavailable, and agent password entry on this host is not permitted.
- **Decision:** whether to redesign server-side session handling to remove the development-only exposure.

## 2026-11-26 · Local email verification and sign-in exercised (IMP-P3-002 workstation)

**Scope.** This was a workstation-only check on the private local HTTPS environment (`https://127.0.0.2:8443`, PostgreSQL 18.7 on loopback, separate API, verifier and worker database roles). The running API and verifier binaries were built from the PR #14 backend source (`4fc5c03`), according to the environment's own record. The outbox example was built from this branch. **External email delivery was not exercised and remains unverified.** No email left the workstation. IMP-P3-002 stays In testing until a real Resend staging message is delivered and confirmed.

**Mechanism.** Before this check, the local setup had no way to redeem a genuine token: the API had verification disabled (503), no worker ran, and the local `mock` adapter keeps links only in process memory. The new [workstation outbox example](LOCAL-EMAIL-VERIFICATION.md) runs the production `VerificationWorker` path with the sandbox scope, using the dedicated worker role, and writes each message to an operator-only directory. The local API was restarted with `EMAIL_VERIFICATION_ENABLED=true`. No verification or session row was edited by hand.

**Results** (one sandbox account registered with an owner-supplied address; synthetic profile fields):

- Registration over HTTPS returned 202 with no cookie, leaving the account `CONTACT_UNVERIFIED` with one pending sandbox intent. Login before verification returned 401.
- The outbox processed 3 sandbox jobs (`ACCEPTED`): this account plus 2 earlier synthetic `example.invalid` registrations. The link targeted `https://127.0.0.2:8443/verify-email`, and its selector matched the message ID.
- `GET /verify-email` returned 200 with `no-store`. The first `POST /api/v1/auth/verify-email` returned 200, and a replay returned 422. Neither response echoed the token or set a cookie. Afterwards the account was `CONTACT_VERIFIED`, with the email verified, the phone unverified, the challenge consumed, the job `SUCCEEDED` and no session created.
- 22/22 HTTPS session checks passed:
  - Wrong password returned 401. A missing or foreign Origin returned 403.
  - Login returned 200 and set `__Host-deypay_session` with `Path=/; Secure; HttpOnly; SameSite=Lax` and no Domain.
  - `GET /api/v1/me`, `/me/status`, `/me/preferences` and `/auth/sessions` returned 200 for this customer. Without the cookie they returned 401.
  - Refresh without Origin returned 403. Refresh returned 200 and rotated the identifier; the earlier cookie then returned 401 and the new one 200.
  - Logout returned 200 with the `Max-Age=0` cookie. Afterwards `/me`, `/auth/sessions` and refresh returned 401.
- The API and verifier logs contained neither the password nor any cookie value.
- With a real session sent directly to a Next.js dev server whose `API_BASE_URL` points at the general API, `/app`, `/app/profile` and `/app/security` returned 200 and rendered the account. Logout then revoked the session.
- Example unit tests ran locally: 4/4 passed. Targeted `cargo fmt --check` and `cargo clippy -p deypay-worker --all-targets -D warnings` also passed. CI evidence is recorded on the pull request.

**Open findings (not fixed here):**

1. The private local ingress strips `Cookie` on its frontend fallback. The frontend middleware and account layout validate the session server-side, so through `https://127.0.0.2:8443` a signed-in browser is always sent to sign-in. The browser dashboard flow through the ingress therefore remains unverified until the environment owner decides whether to forward the session cookie to the web app.
2. Under `next dev`, middleware redirects use the dev server's own origin (`http(s)://localhost:3000/login?...`) instead of the ingress origin. Consider relative `Location` redirects. Production behaviour was not checked.
3. Under `next dev` only, React's server debug payload (`self.__next_f`) included the awaited `cookies()` value, including the session token. A production build was not checked.

**Accepted `main` commit:** `4fc5c034385ebe34d3b4c9f10594664b923ecd50`, reported as the PR [#14](https://github.com/Kenule-Africa/Daypay/pull/14) merge commit.

**Automated engineering verification passed.** GitHub Actions run [45810331511](https://github.com/Kenule-Africa/Daypay/actions/runs/45810331511) completed successfully for the exact commit above, with backend and frontend checks passing.

**Acceptance:** IMP-P3-008 Password Recovery, IMP-P3-009 Username Availability and IMP-P3-012 Authentication Rate Limiting are Completed — Engineering Accepted based on the merged implementation and successful exact-commit CI. This is automated engineering acceptance; it is not evidence that the services are live, connected to production infrastructure, or approved for customer activation.

**Still In testing:** IMP-P3-002 Email Verification remains In testing until an authorized real Resend staging message is delivered and successfully confirmed. CI and provider-adapter tests do not prove external delivery.

### Outstanding live authentication and verification gates

- Production authentication configuration, signing/verification secrets and required runtime settings must be provisioned and validated through the approved secret/configuration process.
- PostgreSQL endpoint connectivity, TLS, isolated runtime roles and required grants from the deployed API/auth processes are not verified.
- Production HTTPS ingress and routing to the intended API/auth processes, including the configured origin and secure session-cookie behavior, are not verified.
- Authentication admission policies and deployment-level limits/monitoring must be approved and activated; passing the rate-limiting CI is not evidence that production policy values or runtime enforcement are configured.
- Resend staging sender/domain configuration, HTTPS confirmation origin and safe authorized-recipient delivery/confirmation remain outstanding for P3-002.

**Next planned work:** Claude — production account frontend using the existing real API/session contracts. Codex — authentication environment activation and verification of the live configuration/connectivity gates above. Preserve separate ownership; do not treat successful CI as live activation. Financial eligibility and execution remain fail-closed pending all applicable KYC, policy, provider and release approvals.

## 2026-11-25 · Cycle 1 engineering acceptance and Cycle 2 assignments

**Verified latest `main`:** `142dd04b3434327219e9a1c86603987aee3f798a`. PR [#11](https://github.com/Kenule-Africa/Daypay/pull/11) and PR [#12](https://github.com/Kenule-Africa/Daypay/pull/12) are merged. The verified GitHub branch listing did not include either Cycle 2 branch; branch publication and implementation are not claimed.

### Cycle 1 acceptance

- **IMP-P3-007 Logout and IMP-P3-011 Session Revocation — Completed — Engineering Accepted.** PR #11 merged; final implementation head `04ef4e62386de8747a1bb792723e4c04ebc515c5` passed backend and frontend checks in Actions run [45598725222](https://github.com/Kenule-Africa/Daypay/actions/runs/45598725222). The verified evidence covers server-side logout/revocation, customer ownership, session reuse rejection, audit behavior, and concurrency/multi-instance cases. Hosted authentication and deployment/policy gates remain separate.
- **IMP-P3-010 Customer Profile, including the approved profile-image extension — Completed — Engineering Accepted.** PR #12 merged at the current `main` baseline. Its final implementation head `0a61dcb48f3161cceb6b1560f0b7700116a5be2c` passed backend and frontend checks in Actions runs [45629571933](https://github.com/Kenule-Africa/Daypay/actions/runs/45629571933) and [45630944319](https://github.com/Kenule-Africa/Daypay/actions/runs/45630944319). The merged API and persistence coverage includes profile/preferences/status, authenticated ownership, immutable-field protection, private PostgreSQL image storage, upload/retrieval/replacement/removal, image validation/normalization, storage consistency, cleanup and failure cases.
- **IMP-P3-009 Username Uniqueness — partial acceptance; canonical task remains In testing.** PR #12's normalization, case-insensitive database uniqueness, concurrent claim, reserved-name and validation controls are merged and tested. The specified username-availability endpoint is not implemented and remains assigned below. The production reserved-name catalog and username-change/quarantine policy remain unresolved; availability enumeration/rate-limit policy must be approved and tested.

The profile-image implementation uses the merged API §15 contract and private PostgreSQL storage. Keep image retention/secure-erasure policy, load and animated-image coverage, upload-timeout evidence, and any future storage decision as explicit follow-ups; do not claim those unverified items passed. Their status does not undo the scoped P3-010 engineering acceptance.

### Cycle 2 assignments

- **Claude — `feat/claude-imp-p3-002-008-009-auth-completion`:** IMP-P3-008 Password Recovery (forgot password, reset password and recovery email); remaining IMP-P3-009 `GET /api/v1/usernames/availability` endpoint; and IMP-P3-002 email-verification acceptance testing, including authorized real staging delivery/confirmation.
- **Codex — `feat/codex-imp-p3-012-auth-rate-limiting`:** IMP-P3-012 Authentication Rate Limiting and ownership of the shared rate-limiting implementation/interface. Claude's recovery and availability endpoints must consume that interface. Coordinate shared router/crate-root/manifest, migration and integration-fixture edits before development.
- The rate-limit interface is the dependency for completing Claude's dependent endpoints; integrate the Codex interface before accepting the dependent Claude routes. P3-002 staging acceptance may proceed independently when its deployment prerequisites and safe recipient are available.
- IMP-P3-002 remains In testing pending actual staging delivery and confirmation. IMP-P3-009 remains In testing pending the endpoint and its approved policy/security evidence. IMP-P3-013 is **Deferred — Owner Decision**; no MFA implementation is assigned. IMP-P3-003 remains **Deferred — Post-MVP**.
- No frontend, KYC-verification or financial implementation is assigned in this cycle. PR [#10](https://github.com/Kenule-Africa/Daypay/pull/10) remains open, draft, unmerged and on hold. Financial authorization remains fail-closed.

## 2026-11-25 · PR #9 engineering acceptance and next Phase 3 cycle

Historical snapshot: the Cycle 1 assignments below were current on this record date. Their completion and the Cycle 2 assignments are recorded in the newer entry above.

**Verified `main`:** `502ac2dca4d99a684fbf158ca07349a81eaf5a27`. GitHub reports PR [#9](https://github.com/Kenule-Africa/Daypay/pull/9) closed and merged at this commit; its final implementation head was `bf64ca2170738837293a743b0f49b1bf25e53d47`.

**Verdict: IMP-P3-005 Login and IMP-P3-006 Session Management are Completed — Engineering Accepted.** The merged implementation reuses the accepted bounded credential verifier; gives generic failures for unknown, invalid and ineligible credentials; requires current email proof and release-approved account status; creates opaque server-side sessions with only token digests persisted; rotates on login/refresh; enforces current status, revocation and idle/absolute expiry on validation; and derives the authenticated customer identity from the database. Cookie-authenticated writes require the configured exact HTTPS origin. Issuance, required audit evidence and session changes are transactionally protected. The verifier is isolated from the general API process and missing release configuration fails closed.

The final merge-commit GitHub Actions run [45587411312](https://github.com/Kenule-Africa/Daypay/actions/runs/45587411312) passed backend and frontend checks. The workflow/PR verification reports 77 Rust workspace tests, 2 doctests, 43 disposable-PostgreSQL integration tests (including 16 login/session cases), four live-service smoke checks, and frontend lint/build/typecheck/Node tests. The final clean-cluster role-bootstrap correction is included in the merged implementation. This is engineering acceptance of P3-005/006; it is not production deployment, authentication-policy approval, or live-service authorization.

**Separate deployment and policy gates remain open.** No active hosted release, production signing key or production authentication policy is installed by the migrations. Product/Security/Platform decisions remain outstanding for the approved account-state matrix, password/screening policy, measured Argon2id profile and capacity, deployment abuse budgets and monitoring, session lifetimes/clock skew, browser origin/cookie/CSRF deployment settings, audit retention/alerts, verifier-key custody/rotation, database role provisioning, private ingress/routing and operational release evidence. Authentication remains fail-closed until these are approved and provisioned. See [DECISIONS.md](DECISIONS.md) and [BLOCKERS.md](BLOCKERS.md).

### Owner-authorized parallel Phase 3 cycle

- **Codex:** IMP-P3-007 Logout and IMP-P3-011 Session Revocation on `feat/codex-imp-p3-007-011-session-controls`, workspace `DeyPay-codex`.
- **Claude:** IMP-P3-009 Username Uniqueness acceptance and IMP-P3-010 Customer Profile, including the approved profile-image extension, on `feat/claude-imp-p3-009-010-customer-profile`, workspace `DeyPay-claude`.
- Both branches/worktrees are to be created by the repository owner from the verified `main` baseline. Their creation and implementation are not claimed here. The exact scopes, shared-file primary editors, and sequential integration procedure are in [TASKS.md](TASKS.md).
- Before implementing the image operations, Claude must document and obtain review of the public API and production-intended private-storage contract. No route details, size/format values or storage provider are assumed here.
- IMP-P3-002 remains In testing; IMP-P3-003 remains Deferred — Post-MVP; IMP-P3-008, IMP-P3-012 and IMP-P3-013 remain unassigned. PR [#10](https://github.com/Kenule-Africa/Daypay/pull/10) remains open, draft, unmerged and on hold.

## 2026-11-25 · Open PR reconciliation and owner-directed delivery order

This is the pre-merge status snapshot; its PR-head evidence remains historical. The current merged/accepted status and next-cycle assignments are recorded in the later entry above.

**Accepted main baseline:** `f4f034b343722131fc5137b4041620ca8de9b717`, verified against the live GitHub `main` branch. The accepted work below remains distinct from implementation in open PRs.

### Merged and accepted

- Phase 1 and Phase 2 remain accepted on their recorded evidence. Commit `02fda26633b38946f1bb4d15d0ad86cee0a57656` includes the corrected `backend/Cargo.lock`; Actions run [44344981832](https://github.com/Kenule-Africa/Daypay/actions/runs/44344981832) passed backend and frontend CI, including locked Cargo checks, the lockfile guard, disposable PostgreSQL checks, and frontend lint/build/typecheck/tests.
- IMP-P3-004 remains Completed — Engineering Accepted through merged PR [#8](https://github.com/Kenule-Africa/Daypay/pull/8), and IMP-P4-001–004 retain their previously recorded acceptance evidence. None of these acceptances authorize production authentication, provider use or live financial activity.

### Implemented and successfully tested, but unmerged

**Codex — IMP-P3-005 Login and IMP-P3-006 Session Management.** PR [#9](https://github.com/Kenule-Africa/Daypay/pull/9) is open and unmerged, with 10 commits and 23 changed files; current head is `071d649d54ea6f7fd2b24a583481d8567572a7dd`. The implementation commits progress from login candidate verification (`dd967ad`), session issue/validation (`6e6548e`) and regression tests (`dffb93e`) through contention handling (`d24e5c9`), release register (`5e7c7e0`), trusted principal status (`528dd49`), secret-buffer bounds/clearing (`e688d00`), permission readiness checks (`3a031ed`), release-bound issuance and distributed admission (`9e51003`), and verifier-process isolation with cross-connection security tests (`071d649`).

The PR implements credential-based login using the accepted P3-004 verifier, generic failures, server-derived customer identity/status, opaque server-side sessions, hashed 256-bit tokens, rotation, idle/absolute expiration and account/revocation checks. Its latest commits add a separate verifier process, release-bound issuance and PostgreSQL-backed admission controls. The exact head passed backend and frontend jobs in Actions runs [45553717101](https://github.com/Kenule-Africa/Daypay/actions/runs/45553717101) and [45553709274](https://github.com/Kenule-Africa/Daypay/actions/runs/45553709274). These checks establish successful hosted CI for that unmerged head, not engineering acceptance. The PR body’s detailed test counts refer to earlier commit `3a031ed` and are not attributed here to the final head.

Codex remains responsible for completing production-capable authentication security. Product/Security decisions and release evidence remain open for the account-state eligibility matrix, approved Argon2id cost/concurrency and password/screening policy, abuse limits and timing/enumeration acceptance, session lifetimes and clock-skew policy, browser-origin/cookie/CSRF deployment policy, audit retention/monitoring, verifier-key custody/rotation, database/runtime provisioning and production review. The release register added at `5e7c7e0` predates the final security commits and must be reconciled with the current PR head before acceptance.

**Claude — IMP-P4-005, IMP-P4-006, IMP-P4-007 and IMP-P4-002 persistence follow-up.** Draft PR [#10](https://github.com/Kenule-Africa/Daypay/pull/10) is open, explicitly on hold and unmerged, with 10 commits and 27 changed files; current head is `a5ff8c3e1474f7bde4c4c06089cf10682f98c7cb`. The implementation adds a PostgreSQL KYC case store and restricted database operations (`3a84b0a`), customer KYC API routes (`c717a42`), fail-closed restriction and exact-money limit foundations (`4076769`, `ec00da9`), transactional KYC audit writes (`517c573`), PostgreSQL security evidence (`ae3b416`), owner-approved public status mapping (`ddddc7a`), central financial authorization (`b191cea`), windowed-limit usage decisions (`f11a3cf`), and a final Clippy fix (`a5ff8c3`).

The branch includes owner-approved, cycle-specific audit/submission-time semantics and API status mapping, but these changes are unmerged and do not establish regulatory or external Compliance approval. The API requires trusted customer identity; submission/document details fail closed without approved requirements. Restriction and financial-authorization logic denies absent approved policy. Limit thresholds are not configured, windowed usage is not persisted or consumed, and no financial operation calls the authorization boundary.

The exact PR head passed backend and frontend jobs in Actions runs [45559944177](https://github.com/Kenule-Africa/Daypay/actions/runs/45559944177) and [45559952380](https://github.com/Kenule-Africa/Daypay/actions/runs/45559952380). The backend run included 27 PostgreSQL persistence tests; frontend lint, build, typecheck and tests passed. This is successfully tested unmerged code, not engineering acceptance or code available on `main`. PR #10 remains on owner hold while further KYC verification implementation is deferred.

### Owner-directed development sequence and deferrals

The repository owner directed production-intended implementation from the outset; tests and test doubles verify the intended product architecture and do not justify prototype endpoints, fake financial engines or replacement infrastructure. Complete customer-account backend features first, then deliver an integrated Next.js account frontend against real APIs, then implement the intended transaction architecture and internally verify it under isolated test conditions and authorized provider test environments. Resume further KYC verification implementation only after that internal transaction validation and additional owner authorization. No new task IDs or assignments are created here.

The account frontend uses existing P1-004 and Phase 17 sections for registration/email verification, login/recovery, initial non-financial dashboard, profile/settings, session/error handling and approved profile-image scope. Do not invent balances or completed transactions. Profile-image management is absent from FRS §9.1/API §15 and has no dedicated task; a scoped IMP-P3-010 extension is proposed pending approved contract and acceptance criteria.

The Phase 4 scheduling exception holds further KYC implementation (P4-005–010) until after the first account UI and internal transaction validation. P4-005–007 code remains preserved in open PR #10; P4-008–010 remain unassigned. P4-001–004 keep their accepted status and Phase 4 is not complete. This is a development-order deferral, not cancellation of KYC requirements: customer application accounts and non-financial account management do not require KYC, while every applicable live financial service remains gated by approved KYC, eligibility, restrictions, limits and compliance controls.

**Pending engineering review:** PRs #9 and #10 remain unmerged; their implementation and green CI are not accepted work on `main`. **Deferred development:** further KYC verification and the unassigned Phase 3 account tasks. **External/release approvals:** provider capabilities, legal/regulatory and partner approvals, production secrets/infrastructure, security release evidence, and live financial activation remain unverified and prohibited until their gates are met.

## 2026-11-24 · IMP-P3-004 engineering acceptance

PR [#8](https://github.com/Kenule-Africa/Daypay/pull/8) was merged by the repository owner into `main` at merge commit [`37391e381b9bbf63a345e029800c03be3ad071cd`](https://github.com/Kenule-Africa/Daypay/commit/37391e381b9bbf63a345e029800c03be3ad071cd). The accepted implementation commit was [`678f4fbde0b99bde30192f3f3475b48f56571b45`](https://github.com/Kenule-Africa/Daypay/commit/678f4fbde0b99bde30192f3f3475b48f56571b45).

**Verdict: IMP-P3-004 completed and engineering-accepted.** The accepted changes add a read-only `CredentialVerifier` contract in `backend/crates/deypay-application/src/passwords.rs`, the bounded Argon2id verifier in `backend/crates/deypay-infrastructure/src/password_hashing.rs`, and registration integration coverage in `backend/crates/deypay-api/tests/registration_http.rs`.

The verifier reuses salted Argon2id PHC credentials; accepts only supported Argon2id v19 records within bounded format, password-size and per-request cost limits; and rejects incorrect, missing, malformed or unsupported credentials without authenticating. Missing/unusable records consume current-profile dummy-hash work before generic rejection. Existing hashing concurrency admission is reused, and a blocking task retains its permit if the caller is cancelled. Successful verification reports whether an older supported cost profile needs rehashing, but does not write or perform a rehash. The result carries no credential secrets and proves only password possession; authorization, login and session issuance remain outside this task.

The registration integration test reads the persisted Argon2id credential, verifies the original password successfully and rejects a different password. Registration's existing fresh salts, provisional password policy and fail-closed compromised-password screening remain unchanged. No login route, session, password reset, credential write or financial activation was added.

The final implementation was verified by GitHub Actions run [45506566567](https://github.com/Kenule-Africa/Daypay/actions/runs/45506566567). Backend job [138843184021](https://github.com/Kenule-Africa/Daypay/actions/runs/45506566567/job/138843184021) and frontend job [138843184475](https://github.com/Kenule-Africa/Daypay/actions/runs/45506566567/job/138843184475) succeeded on the PR's final implementation. The workflow/PR verification reports 72 Rust unit tests (including four focused hashing/verifier tests), two documentation tests and 27 PostgreSQL integration tests passed; formatting, locked Clippy and locked build passed. The PostgreSQL registration test confirmed stored-credential verification and wrong-password rejection. Frontend lint, build, typecheck and Node tests passed. These are hosted CI results; no local full-suite execution is claimed.

Engineering acceptance is not production authentication approval. Security and Product decisions remain open for production Argon2id cost and concurrency configuration, the provisional six-character password minimum, compromised-password screening source/integrity/refresh, login abuse controls, account-enumeration and timing protections, and approved session lifetime settings. Dummy hashing reduces timing differences for missing or unusable records; it does not prove uniform timing across all credential-verification scenarios. Future password rehashing is not implemented. See [DECISIONS.md](DECISIONS.md) and [BLOCKERS.md](BLOCKERS.md).

Codex's completed `IMP-P3-004` assignment is removed from the active assignment register. Its prior assignment is preserved in the historical progress record below. Codex retains Phase 3 ownership, but `IMP-P3-005` Login and `IMP-P3-006` Session Management are only proposed as the next combined development cycle and await explicit repository-owner authorization. Claude's assigned Phase 4 work is unchanged.

## 2026-11-24 · IMP-P4-003 and IMP-P4-004 engineering acceptance

Claude implemented both tasks on `feat/claude-imp-p4-003-004-kyc-providers`. PR [#7](https://github.com/Kenule-Africa/Daypay/pull/7) was merged by the repository owner into `main` at merge commit [`b1b9e2b4879f9b8603df29437ee67eb5ca44df23`](https://github.com/Kenule-Africa/Daypay/commit/b1b9e2b4879f9b8603df29437ee67eb5ca44df23). It includes implementation commits [`b60340e2c5b44c79cb00ba3240ba2ae04b0258c1`](https://github.com/Kenule-Africa/Daypay/commit/b60340e2c5b44c79cb00ba3240ba2ae04b0258c1) (IMP-P4-003) and [`2f61d79b3206edb397fa6ad0d00d4b0076d43c97`](https://github.com/Kenule-Africa/Daypay/commit/2f61d79b3206edb397fa6ad0d00d4b0076d43c97) (IMP-P4-004). The final PR head was `2f61d79b3206edb397fa6ad0d00d4b0076d43c97`.

**Verdict: IMP-P4-003 and IMP-P4-004 completed and engineering-accepted.** The PR adds `backend/crates/deypay-application/src/kyc_provider.rs` and exports `kyc_provider` from the application crate; it adds `backend/crates/deypay-infrastructure/src/kyc_provider_mock.rs` and exports `kyc_provider_mock` from the infrastructure crate.

IMP-P4-003 defines `IdentityVerificationProvider` with submission and status-lookup operations, DEYPAY submission-reference correlation, typed provider observations/errors, and validation of opaque external references. Provider pass/fail results remain observations, not customer approvals or rejections. Timeout and malformed responses are uncertain outcomes requiring lookup/reconciliation before retry. The interface does not define identity fields, real provider payloads, authentication, webhooks or persistence.

IMP-P4-004 adds a deterministic in-memory mock limited to local/test environments. It scripts pending, pass, fail, rejection, outage, timeout-before/after-acceptance and malformed-after-acceptance cases; supports reference replay/conflict handling and status lookup (including unsupported lookup); and isolates state per instance. It uses no network, credentials, identity information, database, case or financial state. The mock models test scenarios and is not evidence of real provider capabilities.

Final PR-head Actions run [45499292388](https://github.com/Kenule-Africa/Daypay/actions/runs/45499292388) checked the exact final commit. Backend job [138817964885](https://github.com/Kenule-Africa/Daypay/actions/runs/45499292388/job/138817964885) and frontend job [138817964565](https://github.com/Kenule-Africa/Daypay/actions/runs/45499292388/job/138817964565) both succeeded. Backend checks included the Rust workspace, disposable PostgreSQL, live service and persistence checks, and lockfile guard; frontend checks included install, lint, build, typecheck and Node tests.

Engineering acceptance is not provider approval, Compliance/Legal/Security approval, or production readiness. DEC-006 remains open. Actual provider capabilities, approved KYC data, real-adapter security, result persistence/audit, failure policy, and Phase 8 provider-framework coordination remain unresolved in [DECISIONS.md](DECISIONS.md) and [BLOCKERS.md](BLOCKERS.md).

## 2026-11-24 · IMP-P4-002 engineering acceptance

PR [#6](https://github.com/Kenule-Africa/Daypay/pull/6) was merged by the repository owner into `main` at merge commit [`d22181cc5bad7f46a87330ac25d8389ac1631d18`](https://github.com/Kenule-Africa/Daypay/commit/d22181cc5bad7f46a87330ac25d8389ac1631d18). Claude implemented the assigned task on `feat/claude-imp-p4-002-kyc-application-service`; the final implementation commit was `96aa8e5deb1c95b3ff3500e406a81cdd54157576`.

**Verdict: IMP-P4-002 completed and engineering-accepted.** The accepted changes are limited to `backend/crates/deypay-application/src/kyc.rs` and its `backend/crates/deypay-application/src/lib.rs` module export. The service provides owner-scoped case retrieval, first-case creation requested as an owned `DRAFT`, and submission transitions validated by the accepted IMP-P4-001 state machine. Submission checks an application-owned requirements port and uses a conditional transition contract; typed errors cover missing/foreign cases, invalid records, stale/concurrent changes, missing requirements and storage failures. Regression tests cover ownership, malformed/foreign rows, first-case constraints, invalid transitions, compare-and-set behavior, fail-closed submission requirements and contract-breaking store responses.

The final PR-head Actions run [45487110380](https://github.com/Kenule-Africa/Daypay/actions/runs/45487110380) checked the exact final implementation commit. Backend job [138775321705](https://github.com/Kenule-Africa/Daypay/actions/runs/45487110380/job/138775321705) passed tracking checks, disposable PostgreSQL provisioning, Rust workspace checks/tests, live service checks, persistence checks and the lockfile guard. Frontend job [138775321287](https://github.com/Kenule-Africa/Daypay/actions/runs/45487110380/job/138775321287) passed `npm ci`, lint, build, typecheck and Node tests.

This is engineering acceptance only, not production readiness or approval. No PostgreSQL KYC write adapter or database-backed concurrency test was added; the runtime role remains read-only for `compliance.kyc_cases`. `NoApprovedRequirements` refuses every submission. There is no document processing, operational/production-ready submission, provider or reviewer workflow, audit write, account-status mapping, financial eligibility or restriction enforcement. Customer identity must come from a trusted authenticated session. See [DECISIONS.md](DECISIONS.md) and [BLOCKERS.md](BLOCKERS.md) for all remaining dependencies and policy gates.

## 2026-11-24 · IMP-P4-001 engineering acceptance

PR [#5](https://github.com/Kenule-Africa/Daypay/pull/5), **feat(kyc): add typed KYC case state machine**, was merged by the repository owner into `main` at merge commit [`26d5023a02f0ed55fe3c95f1fb2b61394dd99c3f`](https://github.com/Kenule-Africa/Daypay/commit/26d5023a02f0ed55fe3c95f1fb2b61394dd99c3f). The PR's final head was `405605ed983d377bc6c787a3b36dfeef701a6840`.

**Verdict: IMP-P4-001 completed and engineering-accepted.** The PR adds the domain state machine in `backend/crates/deypay-domain/src/kyc.rs` and exports the module. It mirrors the eight existing database statuses, validates command/actor/owner/expected-status transitions, rejects forged transitions, and leaves persistence, provider calls, reviewer authorization and financial eligibility to other layers.

The final PR-head CI run [45467027795](https://github.com/Kenule-Africa/Daypay/actions/runs/45467027795) passed both jobs: [backend `138704546115`](https://github.com/Kenule-Africa/Daypay/actions/runs/45467027795/job/138704546115) and [frontend `138704545508`](https://github.com/Kenule-Africa/Daypay/actions/runs/45467027795/job/138704545508). The backend job passed workspace checks and tests, including the KYC state-machine and compile-fail doctests; the frontend job passed. The PR check list also includes successful backend/frontend jobs for the preceding PR revision. The CI evidence and owner merge support engineering acceptance only; they do not represent Legal, Security, Compliance or production approval.

Implementation deliberately leaves the following decisions open for IMP-P4-002 and later review: what provider results require human review and how outcomes map to internal status; which authenticated administrative role/permission authorizes a reviewer; expiry trigger, meaning and effect; re-verification after prior outcomes; provider timeout, outage, retry and escalation behavior; and required decision reasons/codes and their visibility. The accepted state machine routes provider results to `MANUAL_REVIEW` as a provisional conservative rule and has no transition into `EXPIRED`; neither is an approved operating policy.

Claude's next assignment is planned, not started: `IMP-P4-002` — KYC Application Service on `feat/claude-imp-p4-002-kyc-application-service`. Codex's `IMP-P3-004` password-hashing assignment remains pending. See [TASKS.md](TASKS.md#planned-parallel-assignments). Production legal, security and compliance gates remain open.

## 2026-11-20 · MVP contact-verification acceptance

Baseline commit `d29fbfdea482c8ad7d3b4426a2440e0b6c95ccc3` is the exact head of run [44744811033](https://github.com/Kenule-Africa/Daypay/actions/runs/44744811033). The run concluded successfully. Backend job `136317283655` passed setup, tracking and PostgreSQL provisioning, Rust formatting/workspace checks/build/tests, live HTTP/worker/outage checks and persistence checks. Frontend job `136317283809` passed `npm ci`, lint, build, typecheck and Node tests. The job metadata and runner logs confirm the exact checked SHA.

**IMP-P3-001 acceptance verdict: technically accepted for the email-only MVP contact-verification change.**

- Registration requires `phone` and validates a `+`-prefixed phone whose digits and length satisfy the E.164-shaped domain rule. Valid registration stores `phone_e164`; malformed or missing phones are rejected.
- Registration queues only `EMAIL_VERIFICATION_REQUESTED` for a new customer.
- Email confirmation sets `email_verified_at` and the `CONTACT_VERIFIED` status without changing `phone_verified_at`.
- Migration `202611200001_mvp_contact_verification.sql` reconciles contact status from email proof, preserves phone proof timestamps and historical phone intent records, audits status corrections, rejects a contact-verified state without email proof, and rejects new phone-verification outbox events.
- `mvp_upgrade_preserves_phone_history_and_progresses_only_verified_contacts` verifies migration replay behavior, historical phone intent preservation, audited legacy corrections and the constraints preventing unproven contact verification or new phone intents.
- The HTTP and persistence regressions verify missing/malformed phones, email-only intent creation, one-time confirmation, an unchanged phone timestamp, and zero sessions, wallets, transactions and KYC cases at confirmation.
- KYC, session, wallet and financial activation remain separate; the MVP verification does not enable those flows.

This acceptance is technical only. It does not establish hosted Resend delivery or production registration approval.

IMP-P3-002 remains In testing. Real Resend staging delivery and confirmation must still be verified.

IMP-P3-003 is Deferred — Post-MVP. No phone OTP flow is part of this acceptance.

## 2026-11-20 · MVP contact verification

Baseline `dfa9368`. Registration requires the existing eleven fields, stores the E.164 phone number and queues only email verification. Migration `202611200001` advances initial contact states on confirmed email. It also reconciles legacy contact states against the recorded email proof, including returning a contact-only account to `CONTACT_UNVERIFIED` if its email was never confirmed. Each correction is audited. Historical phone intents, both proof timestamps, and KYC or restricted states are preserved. DEYPAY continues to evaluate KYC and financial eligibility separately.

- Local Windows checks passed on the working tree: `cargo fmt --all -- --check`, `cargo clippy --locked --workspace --all-targets --features postgres-tests -- -D warnings`, and `cargo build --locked --workspace`.
- `cargo test --locked --workspace --features postgres-tests -- --test-threads=2` passed all 36 tests, including 27 on disposable PostgreSQL 18.7. The HTTP tests rejected missing and malformed phones. Concurrent registration queued one email intent. Concurrent confirmation consumed the proof once and left the phone unverified, with no session, KYC case, wallet or transaction. The populated upgrade preserved the historical phone intent through repeated dispatcher polling and audited three legacy contact-state corrections.
- The backend health, engineering tracking and local environment Node suites passed all six applicable checks. Windows skipped the POSIX worker SIGTERM check. Hosted Resend delivery and confirmation remain open under `IMP-P3-002`.

## Email verification (IMP-P3-002)

Based on committed registration revision `f374463`. The API implements the two §14 verification routes. The worker converts committed email intents into leased jobs, signs a destination-bound proof with a worker-only key and retries the same message under its original Resend idempotency key. Confirmation atomically records the email verification timestamp and audit event.

Local Windows formatting and all three tracking/environment checks passed. An independent disposable PostgreSQL 18.7 run applied all ten migrations and verified registration, challenge issuance, durable acknowledgement with a provider receipt, successful consumption and replay rejection. Hosted sender verification, real delivery and existing production registration approvals remain open.

- Final local checks passed: `cargo fmt --all -- --check`, `cargo clippy --locked --workspace --all-targets --features postgres-tests -- -D warnings`, and `cargo build --locked --workspace`. Initial formatting and Clippy checks caught in-progress edits to the tests and the delivery receipt signature. Both were rerun successfully on the reconciled source.
- `cargo test --locked --workspace --features postgres-tests -- --test-threads=1` passed all 35 Rust tests. Of these, 26 used disposable PostgreSQL. All five email verification integration cases passed with separate restricted API and worker roles. They covered concurrent claims and consumption, expiry, address and customer binding, resend and guess limits, retry payload stability, worker recovery and unchanged financial/KYC state.
- The Resend adapter passed its loopback HTTP contract test for success, malformed acknowledgement, retryable and permanent conflicts, rate limits, service failure, permission failure and redirects. The executable API smoke exercised verification with redacted responses and logs. The combined Node smoke/tracking/environment run passed six checks. Windows skipped the POSIX worker SIGTERM check.

## 2026-11-19 · Registration and legal evidence (IMP-P3-001)

Starting revision `8f125eb` contains the previous registration batch. This working tree replaces four-field registration with the approved eleven-field contract. The real sandbox binary accepts explicit Terms acceptance and Privacy acknowledgement with the configured screening dataset. DEYPAY retains customer identity and KYC ownership.

Migration `202611190001` preserves legacy consent rows and snapshots all four supplied v1.0 drafts as immutable UTF-8/LF content. Only DEP-LEG-001–003 are customer-facing. New registrations bind the customer, both affirmative actions, the Terms, Privacy and wording revisions, database time, channel and audit correlation in one transaction. Existing records receive no invented evidence. Production legal and security approvals are tracked in [BLOCKERS.md](BLOCKERS.md).

- Local Windows/MSVC and disposable PostgreSQL 18.7 passed `cargo fmt --all -- --check`, `cargo clippy --locked --workspace --all-targets --features postgres-tests -- -D warnings`, and `cargo build --locked --workspace`.
- `cargo test --locked --workspace --features postgres-tests -- --test-threads=2` passed 28 tests: seven unit tests and 21 PostgreSQL tests. These include a real API process with the runtime database role and a checksum-validated screening file. The tests checked draft isolation, synthetic publication, exact document bytes, required fields, duplicate/concurrent claims, failure rollback and a populated legacy upgrade.
- All 13 registration HTTP and persistence tests passed again after the sandbox setup change, including a check that rerunning setup preserves the active legal release.
- `node --test scripts/backend-health.test.mjs` passed three live checks. Windows skipped its POSIX worker shutdown check. `node --test scripts/engineering-tracking.test.mjs scripts/local-environment.test.mjs` passed all three checks. This evidence is local to the working tree.

## 2026-11-18 · Phase 3 registration and usernames

Working tree based on `c2fb966`. `IMP-P3-001` remains Blocked and `IMP-P3-009` is In testing. The API and use case take no financial action and issue no session. Verification messages are queued as transactional intents. The [decision register](DECISIONS.md) records the four-field contract, uniform 202 response and provisional password policy.

- On a new loopback PostgreSQL 18.7 cluster, all eight ordered migrations applied with `psql -X -1 -v ON_ERROR_STOP=1`. With the restricted runtime grant, a new submission, normalized email replay, canonical username collision and reserved-name conflict produced one unverified identity and one consent record with the supplied timestamp. Two verification intents were present. Session, wallet and transaction counts were zero. An injected failure in the second intent rolled the new registration back.
- `cargo fmt --all -- --check` passed. Both `node --test scripts/engineering-tracking.test.mjs` checks passed. `cargo fetch --locked` succeeded after network access was enabled. On the working tree, `cargo test --locked --workspace --features postgres-tests -- --test-threads=2` passed all 22 tests. Six were unit tests and 16 used disposable PostgreSQL 18.7 (three HTTP registration, five registration persistence and eight existing persistence tests). HTTP tests used real salted Argon2id with test-only costs and a deterministic compromise verdict. Cases included stale consent, unavailable screening, canonical conflicts, simultaneous email and handle claims, no sessions or wallets, restricted-role grants and rollback. Locked Clippy with all workspace targets and the PostgreSQL test feature passed with warnings denied after correcting a byte-slice assertion in the Argon2id test. The corrected test also passed on a focused rerun. No CI run covers this working tree.

- `cargo build --locked --workspace` passed. Against a fresh cluster, `node --test scripts/backend-health.test.mjs` passed all three applicable live checks, including HTTP 503 for public registration, absence of a session cookie and absence of the submitted email and password in captured logs. The Windows runner skipped the POSIX worker shutdown test. An earlier run during compilation saw one unexpected 503 from database readiness. The standalone rerun passed with the database healthy and during the simulated outage.

## 2026-11-18 · Verified GitHub Actions run

Commit `02fda26633b38946f1bb4d15d0ad86cee0a57656` passed the [Phase 1 verification Actions run](https://github.com/Kenule-Africa/Daypay/actions/runs/44344981832).

| Task | Verified result |
|---|---|
| IMP-P1-002 | Passed. `backend/Cargo.lock` is committed at this revision and contains the resolved dependency graph. The backend job ran `cargo fetch` and locked Cargo commands successfully. |
| IMP-P1-003 | Passed. The backend job ran Rust formatting, locked workspace Clippy, workspace build and workspace tests successfully on Ubuntu 24.04. |
| IMP-P1-004 | Passed. The frontend job ran `npm ci`, lint, production build, typecheck and Node tests successfully. |
| IMP-P1-005 / 006 | Passed. The backend job parsed Compose configuration, started the disposable PostgreSQL service, waited for health and verified the runtime database login and privileges. |
| IMP-P1-007 | Passed. The backend workflow ran local credential initialization and environment tests. |
| IMP-P1-008 | Passed. The backend health suite ran the JSON API and worker processes, checking startup and credential leakage; the backend job succeeded. |
| IMP-P1-009 | Passed. The backend health suite exercised API liveness and database readiness, including available and unavailable database outcomes. |
| IMP-P1-010 | Passed. Both backend and frontend jobs succeeded for commit `02fda266`; the lockfile consistency guard passed. |
| IMP-P1-011 | Passed. Rust formatting and warnings-denied workspace Clippy passed in backend CI; frontend lint passed in frontend CI. |
| IMP-P1-012 | Passed. CI ran tracking/local-environment tests, disposable PostgreSQL checks, live API/worker outage tests and the infrastructure persistence test target. |
| IMP-P2-001–012 | Passed. The backend persistence step ran locked infrastructure Clippy and the `postgres-tests` persistence test suite against disposable PostgreSQL, in addition to the earlier native PostgreSQL evidence. |

The run emitted Node.js 20 deprecation warnings for `actions/checkout` and `actions/setup-node`; these warnings did not fail either job.

The corrected lockfile is an actual `02fda266` commit change. This run closes the resolved Cargo dependency, workspace, native-linking, lockfile and CI blockers for the recorded Phase 1/2 acceptance. It does not verify real provider capabilities, live KYC/provider integrations or production financial execution.

## Phase 2 · Persistence verification

2026-11-18 · IMP-P2-012. On fresh PostgreSQL 18.7 all seven migrations, three SQL constraint suites and runtime-role restrictions passed. All 11 parameterized repository SELECTs prepared and executed under that restricted role. rustc with MSVC ran the exact 38-digit boundary unit test (1 passed). Cargo formatting and both tracker tests passed. Locked Clippy, build and SQLx tests exited 101 resolving uncached uuid. The two-session PostgreSQL claim query passed natively. Executing its Rust test, the transaction-bound outbox/audit writer, the repository adapters and SQLx migration replay still requires a registry-enabled runner.

2026-11-18 · IMP-P2-008–011. Seven ordered migration files and all three SQL case files passed on a clean PostgreSQL 18.7 cluster. Cases cover scoped callbacks, forged-before-valid delivery, duplicate payout attempts and settlements, atomic rollback, job leases, audit immutability and maker-checker separation. Formatting and tracking tests passed. The same missing SQLx cache blocked offline lint, build and the Rust integration suite.

2026-11-18 · IMP-P2-005–007. On clean PostgreSQL 18.7, all five migration files and the identity and money/wallet cases passed. Verified 38-digit exact round-trip, rejection of fractional, oversized and NaN amounts, assetless fees, NGN wallet substitution, asset-unit changes, duplicate idempotency keys and history deletion. No assets, network routes or precision policies seeded. Formatting and tracker tests passed; locked Clippy/build/SQLx tests stopped at dependency resolution.

2026-11-18 · IMP-P2-002–004. Native PostgreSQL 18.7 ran in a fresh password-authenticated loopback cluster. psql applied migrations 001–003 in order and identity_constraints.sql passed (unique email/handle, device ownership, password hash and KYC state). Workspace formatting and both tracker tests passed; offline Clippy, build and SQLx test execution stopped at missing SQLx.

2026-11-18 · IMP-P2-001. Embedded ordered SQLx migrations and a clean-database/replay integration test. Workspace formatting and both tracking tests passed. Locked Clippy, build and SQLx tests stopped before compilation at unavailable SQLx. PostgreSQL 18 and MSVC are installed now. First disposable initdb timed out during file synchronization; retrying with a disposable cluster. No new CI result.

The primary checkout advanced to `5e633d9`, whose tracked tree matched the Phase 1 base `72db680`. The Phase 2 work was transferred to the primary checkout after checking for overlapping edits.

The Phase 1 [backend CI job at 72db680](https://github.com/Kenule-Africa/Daypay/actions/runs/44253202369/job/134628600410) passed its Rust, database, HTTP and worker lifecycle steps and failed the lockfile check. The full lockfile recovered from its diff hashes to Git blob `0a50b9a1169930302c88e6de00847b45d50b0e7e`. This graph predates Phase 2's UUID dependency. No Phase 2 test result is inferred from that run.

### Commands and remaining evidence

- After each group, `cargo fmt --all -- --check` and `node --test scripts/engineering-tracking.test.mjs` passed. Locked offline workspace build and Clippy (all targets/features, warnings denied) and `cargo test --locked --offline -p deypay-infrastructure --features postgres-tests --test persistence` stopped at dependency resolution. Online `cargo generate-lockfile` exited 101 reaching index.crates.io.
- For native tests, created a new PostgreSQL 18.7 data directory with `initdb --auth=scram-sha-256`, started `postgres` on an ephemeral loopback port, and used `psql -X -1 -v ON_ERROR_STOP=1 -f <file>` for each ordered migration and then each `tests/cases/*.sql` file. Created a temporary restricted role, applied `phase-two-grants.psql`, exercised `runtime-role.psql`, and prepared and executed all eleven repository SELECTs as that role. Two simultaneous sessions using the suite's `FOR UPDATE SKIP LOCKED` query selected different jobs. The test instance was stopped after each run.
- Verified workspace target discovery with `cargo metadata --no-deps --locked --offline`, all three tracker/environment tests, and the enforced LF attribute for migration files. `git diff --check` passed.
- In an MSVC developer environment, `rustc --edition 2024 --test backend/crates/deypay-domain/src/units.rs` produced a test executable. Running it passed the exact-unit range test. The new [SQLx tests](../../backend/crates/deypay-infrastructure/tests/persistence.rs) still require the Rust dependency graph and a disposable PostgreSQL administrator. No CI run is attributed to these uncommitted changes.

## 2026-11-18 · Foundation kickoff

Git is already initialized on main. Commit `e96db69f5f3f4f4075469ca46d07808e18b98d16` contains all eight reconciled specifications. `git diff --exit-code HEAD -- docs` passed before kickoff. The existing untracked `prompt.md` supplied the session instructions.

| Task | Verified evidence |
|---|---|
| IMP-P0-001 | All eight specifications were reviewed and reconciled before kickoff. Their tracked versions match the baseline. |
| IMP-P0-002 | Reconciled IDs place the API at 004, ledger at 005, security at 006, tests at 007 and implementation at 008. |
| IMP-P0-005 | Reviewed the proposed custody boundary and recorded outstanding provider, key-control and safeguarding questions in DECISIONS.md. |
| IMP-P0-007 | Reviewed the reconciled API contract, including idempotency, proof binding and public states. See DECISIONS.md. |
| IMP-P0-008 | Created the scope-specific [provider register](PROVIDER-CAPABILITIES.md) covering all 20 written-evidence items in roadmap §42.2. All are unverified. |
| IMP-P0-009 | Identified legal, compliance and banking dependencies in DECISIONS.md with accountable functions and roadmap references. |
| IMP-P1-001 | Existing Git work tree, current branch and baseline contents verified. |

Formal approvals and phase exit criteria remain open. [TASKS.md](TASKS.md) records individual task status.

## 2026-11-18 · Rust workspace verification

The kickoff changes were subsequently committed at `83ee97f`. A clean working tree and matching local main and origin/main tracking refs were verified before Phase 1 continuation.

IMP-P1-002 is in testing. IMP-P1-003 has all six crate manifests and source roots and is blocked on native verification. The four libraries build offline. The API and worker have binary entry points that exit with a diagnostic until their services are implemented. Axum routes, the Tokio runtime, SQLx repositories and migrations belong to subsequent tasks.

| Verification | Result |
|---|---|
| Baseline, roadmap and links | All eight specs match HEAD. The tracking register matches all 220 IDs and titles, all 20 phases and the nine unnumbered Phase 17 sections. Tracking links resolve and all 40 FRS routes match the API. |
| Git exclusions | `git check-ignore` matched local secrets, dumps, target, node_modules and .next fixtures. Sample SQLx migration, .env.example and Cargo.lock paths remain eligible for version control. |
| `node --test scripts/engineering-tracking.test.mjs` | Both automated tests passed, including the 20 provider validation requirements in §42.2. |
| `cargo generate-lockfile --offline` and `cargo metadata --format-version 1 --locked --offline` | Lockfile generated. Metadata identifies four libraries and two binaries with publishing disabled. |
| `cargo check --workspace --all-targets --locked --offline` | Passed for all six crates, including test targets. |
| `cargo build --workspace --lib --locked --offline` | Passed for the four libraries. |
| Formatting | `cargo fmt --all -- --check` was blocked by Application Control. Direct `rustfmt --edition 2024 --check` passed on all six source files. |
| `cargo clippy --workspace --all-targets --offline --locked -- -D warnings` | Application Control blocked clippy-driver.exe before linting. |
| `cargo test --workspace --locked --offline` | Failed at native linking. No Rust tests ran. |

The environment reported Git 2.56.0.windows.4, Rust/Cargo 1.100.0, Node 26.13.0 and npm 11.20.0. Rust is installed under the user profile and its bin directory was added to the verification process PATH. PostgreSQL client tools and Docker were unavailable on PATH, and TCP connection to 127.0.0.1:5432 was refused. See [BLOCKERS.md](BLOCKERS.md) for scope.

## 2026-11-18 · Resumed Phase 1 verification

Kickoff is committed on main at `83ee97f`. The working tree is based on `optimize-agent-context` at `89691a8`, which contains the updated repository instructions. The Phase 1 API, worker, frontend, database setup and CI changes are uncommitted. The earlier Cargo results above apply to the kickoff manifests.

| Task | Checks against the current working tree |
|---|---|
| IMP-P1-004 | Completed. In `frontend/`, `npm run build`, `npm run lint`, `npm run typecheck` and `npm test` passed. The smoke test started the production Next.js server and exercised its ready and unavailable UI states over HTTP with a controlled API. |
| IMP-P1-002 / 003 / 011 | `cargo fmt --all -- --check` passed. Locked offline metadata, Clippy, build and test commands exited 101 resolving SQLx. Online lockfile generation could not reach the registry. All four checks stopped before compilation. |
| IMP-P1-005 / 006 | Compose YAML parsed and its local mount paths resolved. Local PostgreSQL refused the connection on port 5432. The Docker CLI and psql were unavailable. Server startup and runtime privileges still require verification. |
| IMP-P1-007 / 008 / 009 | Rust checked the standalone configuration test module with `--emit=metadata`. API and worker execution, JSON logging and real health responses remain unverified. |
| IMP-P1-010 / 012 | Both tracking checks and the local credential-initialization regression passed. The regression checks distinct credentials, the restricted runtime login, preservation of an existing environment and console output for leaked credentials. Workflow YAML parsed. The backend HTTP suite passed its JavaScript syntax check. Its runtime checks and the hosted workflow run are pending. |

The current lockfile must be regenerated against the application dependencies before a locked build can verify Phase 1. See [HANDOFF.md](HANDOFF.md) for the next commands.

## Phase 1 acceptance at 8ec19a1

2026-11-18. Local HEAD and its remote-tracking ref are `8ec19a116f034e2f546f9e55227a3d96370fe088`. That commit contains the Phase 1 implementation. At session start the only modification was the owner's updated `docs/prompt.md`.

**Evidence sources.** Local results below were observed in this checkout. “Reported CI” refers to the owner's account of the latest Actions run in [the assignment](../../prompt.md), interpreted against [the workflow](../../.github/workflows/phase-one.yml). The supplied report says the frontend job, Rust checks, PostgreSQL provisioning and HTTP suite passed before the Cargo.lock consistency check failed. The Actions log, tested SHA and run URL were unavailable for independent inspection. The new working-tree changes have no hosted run.

| Task | Verdict | Evidence and remaining action |
|---|---|---|
| IMP-P1-001 | Passed | Local Git history and branch refs confirm the repository and committed foundation. |
| IMP-P1-002 | Failed | The tracked lockfile lists only six local packages. Reported CI changed it during fetch. Recover the CI-generated lockfile or generate it with Cargo against crates.io, then verify full locked metadata. |
| IMP-P1-003 | Blocked | Local `cargo metadata --no-deps --locked` lists four libraries and two binaries. Reported CI built and tested its resolved graph. Build and test both binaries against the reviewed lockfile with the current shutdown changes. |
| IMP-P1-004 | Passed | Local frontend lint, production build, typecheck and HTTP smoke test passed. The built page displayed both expected states against a controlled API. The frontend CI job also passed as reported. |
| IMP-P1-005 | Passed (reported CI) | The provisioning step includes an authenticated TCP query that checks the database, runtime role, restricted privileges and server version. The local port refused connections. Retain the CI run reference with the final evidence. |
| IMP-P1-006 | Passed (reported CI) | The same step validates Compose and waits for the PostgreSQL container health check. Docker is unavailable on this Windows host. Retain the runner evidence. |
| IMP-P1-007 | Passed (local and reported CI) | Local credential initialization checks passed. Reported Rust tests cover configuration defaults and invalid settings, and HTTP tests launched the API with its runtime environment. Configuration and bootstrap source did not change in this session. |
| IMP-P1-008 | Blocked | Reported CI checked the API JSON startup message and absence of the connection URL. Rerun the expanded API/worker checks for JSON events and credentials in stdout and stderr. |
| IMP-P1-009 | Blocked | Reported CI exercised live HTTP 200 and readiness 200/503. Rerun the suite against the current API, which registers its shutdown handler before announcing startup. |
| IMP-P1-010 | Failed | Reported backend CI failed the reviewed-lockfile consistency check. Run both jobs against the corrected revision and record the green run and tested SHA. |
| IMP-P1-011 | Blocked | Local Rust formatting and frontend lint passed. Reported CI passed Clippy before the current runtime edits. Rerun locked Clippy with warnings denied. |
| IMP-P1-012 | Blocked | Three local tracking/credential tests and one frontend HTTP test passed. Reported CI passed both previous API/PostgreSQL cases. Run the expanded suite on Linux, including worker startup, SIGTERM exit and database outage. |

**Local blockers.** Online `cargo generate-lockfile` exited 101 connecting to index.crates.io. Locked offline metadata, Clippy, build and test each exited 101 resolving SQLx. Formatting passed. The expanded suite passed `node --check`; the worker outage case stopped at spawn with ENOENT. The environment has no built worker, Docker or psql. No worker behavior was observed locally.

**Phase gate.** Roadmap §14 requires a developer to run the full local application and its tests. Record a run with frontend, API, worker and PostgreSQL together, verify that the frontend shows the live API as available, and attach the locked CI result before opening Phase 2.
