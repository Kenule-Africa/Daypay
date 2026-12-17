# Engineering handoff

## Autonomous financial execution, settlement and recovery · 17 December 2026 · DEC-062

Branch `feat/claude-dec-062-autonomous-financial-execution`, PR #58, from `main` at `929e47c`. Migration `202612190001_autonomous_financial_execution.sql` (new, undeployed). Decision: [DEC-062](DECISIONS.md). Reference: [AUTONOMOUS-EXECUTION.md](AUTONOMOUS-EXECUTION.md).

- **Backend.** Withdrawal recovery, hash candidates, durable back-off, funding coordination, payment-order follow-up, settling deliveries, chain-aware fee recipients, single-operator rechecks and customer stages, all in the migration. In Rust: `withdrawals/service.rs` (reconcile completeness, undated records, `record_work_failure` on lookup, history and chain-source errors), `withdrawals/postgres.rs`, `administration/mod.rs` (`POST /api/v1/admin/withdrawals/{id}/rechecks`).
- **Grants.** `withdrawal-grants.psql` (executor: 4-arg `record_reconciliation`, `record_work_failure`; verifier: `record_work_failure`; owner: candidates and rechecks tables), `admin-grants.psql` (recheck and `recoverable_reason` for the admin owner; gateway: `admin.request_withdrawal_recheck`). Readiness lists in `deypay-shared/src/database/mod.rs`.
- **Frontend.** Customer withdrawal stages (`lib/contracts.ts`, `lib/withdrawals.ts`, `components/account/activity.tsx`); console recovery panel and **Check now** (`components/admin/screens-finance.tsx`).
- **Tests.** `tests/financial/withdrawals.rs` and `tests/financial/payments.rs` (see AUTONOMOUS-EXECUTION.md §9), `frontend/tests/withdrawals.test.mjs`.
- **Deploy notes.** Standard deploy; re-run grant scripts. Incident procedure and diagnostic in AUTONOMOUS-EXECUTION.md §7 (`infrastructure/postgres/diagnostics/dec-062-transaction-diagnostic.psql`).
- **Next.** Owner review after green Actions on the final SHA, then deployment, the §8 live acceptance checklist, and the owner's screening provider and policy decision.

## Deposit reliability, real-time sync, Pay and webhook evidence · 16 December 2026 · DEC-061

Same branch and PR #57. Migrations `202612180004` (deposit reliability, discovery, sync triggers, deposit notice guard, operator recovery, Solana owner cursors), `202612180005` (webhook evidence, evidence permissions, `admin.alert_sources()` moved here so it can read the evidence tables) and `202612180006` (beneficiary `saved` flag, order NIP session reference). Decision: [DEC-061 and DEC-061-E](DECISIONS.md). Not deployed.

- **Backend.** Chain discovery in `deypay-finops/src/deposits/discovery.rs` with `settlement/chain_rpc.rs` and its settings in `withdrawals/postgres.rs` (chain lane); `experience/sync.rs` (`/api/v1/events`); `webhooks/evidence.rs` (keyring, AES-256-GCM) with `WebhookIntake::with_evidence` in `deypay-providers/src/contracts/operations.rs` and `PgWebhookInbox::record_with_evidence`; supervisor key files in `deypay-runtime/src/isolation/mod.rs`; admin evidence endpoints in `deypay-core/src/administration/mod.rs`; expiry in the admin alert worker.
- **Grants.** `provider-grants.psql` (listener writes evidence only through its two functions), `admin-grants.psql` (admin owner may null sealed bytes and set holds/retention, never read keys or write payments tables; the history recheck goes through `deposits.request_history_recheck`).
- **Frontend.** Asset pages, live sync (`components/account/live-sync.tsx`), Pay (`payment-flows.tsx`, `bank-accounts.tsx`, `live-quote.tsx`), receipts (`deposits.tsx`, `payments.tsx`), console evidence panel (`screens-platform.tsx`), regulatory disclosure (`lib/regulatory-disclosure.ts` → `components/site/DeyPayFooter.tsx` and `app/app/profile/regulatory-disclosure`).
- **Tests.** `tests/financial/deposits.rs` (discovery, chain-first recording, one notice per deposit, evidence sealing, rotation, immutability, listener isolation, alerts), `tests/security/administration.rs` (evidence permissions and audit, recovery and recheck), unit tests in finops, providers and runtime; frontend `tests/web.test.mjs` and `tests/admin.test.mjs`. All run in GitHub Actions only.
- **Deploy notes.** `production.sh webhook-evidence-key init` and `keys-backup` before the maintenance deploy; follow the [DEC-061 procedure](../deployment/HARMONWEB-PRODUCTION.md#deposit-reliability-real-time-sync-and-webhook-evidence-dec-061).
- **Review corrections.** Pay steps in `PayAnyoneFlow` (`payment-flows.tsx`; Cash Out is `CashOutFlow`); `withdrawals.create_beneficiary(…, p_save)` and `record_bank_session` / `customer_order_bank_session` (migration 006, `withdrawal-grants.psql`, executor readiness list); `PaymentRecord.session_id` from OnSwitch `meta.session_id`; `live-sync.tsx` re-reads on `ready`; evidence AAD includes `APP_ENV` and `redacted_view` feeds the admin open endpoint.
- **Next.** Owner review after green Actions on the final SHA; owner confirmation of evidence permissions and retention; separate evidence keys per environment at deployment.

## Payment confirmation and administrative alerts · 16 December 2026 · DEC-059, DEC-060

Branch `feat/claude-dec-059-payment-confirmation`, PR #57, from `main` at `d15d1c7`. Migrations `202612180001`, `202612180002`, `202612180003` (new, undeployed; deployed history through `202612170001` untouched). Decisions: [DEC-059 and DEC-060](DECISIONS.md). Not deployed; no production data, pricing, limits or credentials changed; ONRAMP stays deactivated.

- **Backend.** Declarations, confirmation requests, issue reports, adaptive lookups, held on-ramps, rechecks, investigation, indicators, service notices and capability reporting (DEC-059). `admin.run_alerts` in `deypay-admin`, the admin email lane in the worker (`NotificationMailer::admin_tick`), the template in `deypay-shared::notifications::admin`, and the `/api/v1/admin/inbox`, `/reports/{id}` and `/alert-settings` endpoints (DEC-060).
- **Frontend.** On-ramp confirmation UI, shareable receipts, history filters (DEC-059). Console bell and dropdown, `/admin/inbox`, `/admin/reports/[id]`, `/admin/alert-settings` (DEC-060).
- **Tests.** `tests/financial/payments.rs` (DEC-059); three DEC-060 cases in `tests/security/administration.rs` (routing, dedup, recovery, mailer claim/finish/lease, approvals, flood cap, mute rules, settings authorization and audit, weekly/daily reports); frontend `tests/verification.test.mjs`, `tests/admin-alerts.test.mjs`. All run in GitHub Actions only.
- **Deploy notes.** Set `EMAIL_NOTIFICATION_ADMIN_BASE_URL` and `WITHDRAWALS_ONSWITCH_PAYMENT_CALLBACK_URL`; the first alert run is a silent baseline. Follow the [acceptance procedure](../deployment/HARMONWEB-PRODUCTION.md#payment-confirmation-and-administrative-alerts-dec-059-dec-060).
- **Next.** Owner review of PR #57 after green Actions on the final SHA; deployment; acceptance; then the owner's decision on ONRAMP reactivation and an external uptime monitor (BLOCKERS).

## Pricing, live readiness and branded loading · 16 December 2026 · DEC-058

Same branch and PR (#56), on top of DEC-057. Migrations: `202612160002` (amended, undeployed) and `202612170001` (new). Decision: [DEC-058](DECISIONS.md). Not deployed; no production data, pricing or credential changed.

- **Backend.**
  - Fee evidence: quotes without fee fields are `POLICY_ESTIMATE`; initiation must confirm fee, asset and recipient before funding or on-ramp instructions (`PROVIDER_FEE_*` cancellations). Conversion may carry the developer fee through OnSwitch's native swap fee; the quote is adjusted by the fee ceiling and a worse initiation output is cancelled. Revenue for conversions posts to 4120.
  - `RATE_UNAVAILABLE` (PY020) for the provider's missing-rate 404.
  - Provider bands: `integrations.provider_corridor_limits`, `integrations.record_provider_coverage`, the worker's 30-minute `check_coverage`, `withdrawals.check_provider_band` (PY021/PY022); quotes expose `provider_limits` and `settlement_estimate`.
  - Admin: `admin.configuration()` adds pricing, funding fees, limits and provider bands (read-only). `infrastructure/postgres/pricing-change.psql` and `production.sh pricing` change one service's fee with a drift guard, audit event and dry run.
  - Tests in `backend/tests/financial/payments.rs`: `a_quote_without_fee_fields_is_an_estimate_the_initiation_must_confirm`, `a_conversion_carries_the_approved_fee_and_never_funds_a_worse_output`, `provider_payout_bands_follow_the_provider_and_apply_only_while_fresh`; admin configuration assertions in `tests/security/administration.rs`; unit tests for `usd_micros`, `usd_text` and the swap fee mapping.
- **Frontend.**
  - Loading: `lib/loading.ts`, `components/ui/loading-overlay.tsx`, `components/brand/brand-pulse.tsx`; every blocking submission uses `useBlockingRequest`. Tests: `tests/loading.test.mjs` and the browser cases for the overlay, the slow line and reduced motion.
  - Sign-in and registration redesign (`components/auth/*`), screenshots at nine widths.
  - Quote review: estimated fee note, partner limits, settlement estimate; band and missing-rate messages; receipt "Why it stopped".
  - Console: pricing, partner limits, funding fees and customer limits panels.
- **Next.** Owner review of PR #56 once the final SHA's seven jobs are green; one maintenance deployment of DEC-056 + DEC-057 + DEC-058; then the [first live transaction procedure](../deployment/HARMONWEB-PRODUCTION.md#pricing-provider-limits-and-the-first-live-transaction-dec-058). Open items are in BLOCKERS (initiation fee disclosure unverified, conversion activation, console write path, the owner's choice of an approved funding maximum).

## Customer experience refinement · 16 December 2026 · DEC-057

Branch `feat/claude-customer-experience-refinement`, rebased onto `main` at `eab981d` (PR #55, DEC-056, merged). PR #56. Migration `202612160002_live_quote_reliability.sql` (DEC-056's `202612160001` untouched).

- **Backend.**
  - Quote failures are recorded with a reason (`SUBSCRIPTION` separate from `RATE_LIMITED`) and returned as distinct codes (`PROVIDER_NOT_PERMITTED`, `QUOTE_REJECTED`, `PROVIDER_TIMEOUT` 504, `QUOTE_QUEUE_DELAYED` 503, `RATE_LIMITED` with the provider's own Retry-After, `TRY_AGAIN`). Quotes carry `server_time`.
  - Quotes reuse the DEC-056 client and pause; the pause is persisted in `retry_at` so Core refuses new quotes while it holds. `claimed_at` splits queue wait from provider time. Admission is serialized per customer by an advisory lock.
  - The Withdrawals worker has three lanes: `withdrawal_execution`, `provider_requests`, `notification_projection`.
  - Activity API returns `counterparty_name`, `counterparty_relationship`, `fiat_amount`, `fiat_currency`.
  - Monitoring: `infrastructure/production/quote-health.psql` and `notification-health.psql`, printed by `production.sh monitor` and run by the upgrade job.
  - Regression in `backend/tests/financial/payments.rs`: `quote_failures_name_their_cause_and_waiting_quotes_are_shared`, `customer_requests_have_their_own_lane`, `concurrent_quote_requests_cannot_exceed_the_customer_limit`; the Pay Anyone activity test; `manual.rs` unit tests.
- **Frontend.**
  - Live two-way quotes (`lib/live-quote.ts`, `components/account/live-quote.tsx`), with the review and PIN expiry handling in `payment-flows.tsx`.
  - On-ramp funding details with copy actions and a separate deadline.
  - The floating phone bar with the Trade button, Global Payments, the wallet home, contextual History (`lib/history.ts`), compact cross-tab notification pop-ups.
  - PIN and password screens, KYC photo normalization (`lib/kyc-photo.ts`), and the scanner camera fix (`DocumentLink`).
- **Tests.** Node: `live-quote`, `history`, `kyc-photo`. Browser cases cover:
  - the live quote in both directions, Cash Out at 320 px, and every new screen's header and overflow;
  - the History rows and their empty and unavailable states;
  - sessions at 320 px, the stepwise password change, and the KYC upload;
  - the scanner document policy.
- **Visual evidence.** The frontend job uploads `visual-acceptance` (25 shots each of this branch and baseline `d1f5025` at 320/390/768/1440 px, with `manifest.json`).
- **Next.** Owner review of PR #56, then one maintenance deployment of DEC-056 + DEC-057 ([runbook](../deployment/HARMONWEB-PRODUCTION.md#customer-experience-refinement-rollout-dec-057)). After deployment, run `production.sh monitor` and the quote diagnostic procedure to identify the real production quote cause; see BLOCKERS.

## PR #55 review handoff

The coordinator assigned shared read pacing and corporate resilience to Codex (DEC-056, `202612160001`). Claude must rebase live quotes after #55 merges, take DEC-057 and `202612160002`, and clone the existing authenticated client. Preserve the checkpointed revenue loop and read pause on rebase. Review [provider integration notes](PROVIDER-CAPABILITIES.md#shared-read-controls--dec-056) and the upgrade checks before merging either branch.

## DEC-056 · 16 December 2026

Base includes merged #52–54. Preserve the verified registration and four routes. Review the [maintenance upgrade](../deployment/HARMONWEB-PRODUCTION.md#corporate-read-resilience--dec-056) and exact PR SHA checks before promotion. Owner evidence supersedes earlier verification and admin reconciliation prerequisites. History remains commercially restricted. Check observation ages and reconcile coverage before accepting real collection. No subscription change, wallet setup or activation.

## Transaction PIN · 15 December 2026 · DEC-055

Branch `feat/claude-dec-055-transaction-pin` (built on `feat/customer-ui-ux-redesign`; merge that PR first).

- **Backend.** Migration `202612150002_transaction_pin.sql`; Auth routes `/api/v1/auth/transaction-pin` (+ `/reset`, `/reset/confirm`); the debit confirmation route checks the PIN before the unchanged confirmation; reset codes go out through the recovery worker. Integration cases in `backend/tests/integration/cases/transaction_pin.rs`.
- **Frontend.** Security shows a Transaction PIN section (create, change, reset by email code). Every debit asks for the PIN in a sheet and can create one on the spot.
- **Deployment.** `production.sh deploy` now applies the email worker grants too, so the migration and all grants are automatic. Deploy with `maintenance=true`. The exact procedure is in the [production runbook](../deployment/HARMONWEB-PRODUCTION.md#customer-ui-and-transaction-pin-rollout-dec-053-dec-054-dec-055).
- **Upgrade test.** The new CI job `upgrade` (`scripts/production-upgrade-ci.sh`) upgrades the published main release with this deploy and checks that data, configuration and credentials are kept and that the PIN is required.
- Customers without a PIN create one at their next payment.

## DEC-030 · Corporate revenue wallet verification · 15 December 2026

Accepted base 8b8e91a (PR #51). After owner review and approved deployment, the enabled payment executor retries MISMATCH automatically. Expect VERIFIED on valid evidence and balance synchronization on the next due poll. Do not reset or re-register the wallet. Follow the [four-route acceptance procedure](ONSWITCH-WALLET-RECOVERY.md#first-controlled-ngn-on-ramp). Live fee receipt and reconciliation remain outstanding.

## Customer UI refinement · 15 December 2026 · DEC-054

Same branch, synced with `main` at 529dbb7. Frontend and documentation only.

- **Navigation.** One shared header (`PageHeader` + `BackButton`) on every screen except the wallet home; the phone tab bar shows on the four destinations only. Assets open an action sheet (`ActionSheet`, `OptionList`); `/app/wallets/{id}` redirects to the asset's deposit page. Deposit offers External Wallet, DeyPay Username and Naira.
- **Screens.** New balance card with a composition bar; bank picker sheet with a highlighted new account; calmer authentication headings; long device strings wrap.
- **Next.** Owner review. Production-connected QA needs a QA account and an approved access path (BLOCKERS).

## Customer UI redesign · 15 December 2026 · DEC-053

Owner-assigned branch `feat/customer-ui-ux-redesign` (Claude). Frontend and documentation only: no migration, API contract, ledger, KYC or authorization change.

- **Public site.** `/` is the DeyPay showcase reused from the Kenule Africa site (`frontend/components/site/`, fonts under the OFL, flags in `public/site/flags/`). The waitlist form, store and API route were not copied. Legal pages share its header and footer.
- **Authentication.** Desktop is a split screen with an auto-advancing slideshow; phones get a one-time introduction (cookie `deypay_intro`), skipped whenever sign-in carries `next` or `reason`. Registration uses the clickwrap notice (Legal follow-up in BLOCKERS).
- **Customer app.** Wallet home, four destinations, Send chooser, Trade previews (Coming soon), profile hub, in-app notification pop-ups on every screen (3 seconds, queued), simpler notification centre, "Confam!" / "Money don land!" on final receipts.
- **Brand.** The owner's app icon (`public/brand/deypay-app-icon.png`) drives the favicon, manifest icons and link previews; set `SITE_ORIGIN` per environment. 12 more official bank logos (23 of 367).
- **Next.** Review the PR, then Legal approval of the clickwrap wording and owner-supplied logos for the banks listed in BLOCKERS. Web Push is not built.

## IMP-P9-001 · 14 December 2026 · [PR #49](https://github.com/Kenule-Africa/Daypay/pull/49)

Review migrations 202612140001 through 202612140009 and restricted grants together. Compare original wallet IDs, four verified bindings and two existing encrypted keys after remediation. Require signed intake policy and approved financial acceptance before launch. [Current runbook](ONSWITCH-WALLET-RECOVERY.md) Use the merged digest only after Actions and owner review. Verify original identifiers before recovery, then run the NGN acceptance procedure.


## IMP-P9-001 · existing-wallet correction · 2026-12-13

Owner-assigned branch `fix/onswitch-wallet-provisioning`, PR #48. Compare production state with the redacted twelve-route baseline in the [incident, financial impact and acceptance procedure](ONSWITCH-WALLET-RECOVERY.md). Preserve all three external wallet IDs and both encrypted Polygon keys. Review the forward-only migration, custody grants, and recovery and deployment steps before any rollout. Solana and unified execution acceptance remain open.


## Production infrastructure (Batch 6) · 2026-12-10

Branch `feat/grok-production-deployment`. Decisions DEC-049 and DEC-050. Pull request 47. The host was not contacted and no live provider was called.

**Status (2026-12-12).** The branch is implemented and tested in CI, but not accepted (the owner has not merged it) and not activated in production. CI remediation and evidence are in [PROGRESS.md](PROGRESS.md#production-infrastructure-batch-6--2026-12-10): all six required jobs passed on `feeed5b` (backend, frontend, release, staging-init-regression 16 and 18, production; publish skipped by branch rule). Push run [49023028835](https://github.com/Kenule-Africa/Daypay/actions/runs/49023028835), PR run [49023032920](https://github.com/Kenule-Africa/Daypay/actions/runs/49023032920). The documentation-only commit after it is verified separately in the PR.

Published registration is `production.sh registration` plus `CORE_DEYPAY_REGISTRATION_MODE=published`. The disposable production job registers one customer against fixture legal text and expects HTTP 202. Brevo is still required to send the verification message.

Specialist customer fields, both networks on a payment suspension, risk cases, access reviews and `admin-recover` are in migration `202612110001`. The production job checks them, walks the console in Chromium at 390px and 1280px, and records `docker stats` after the provider lanes are up with vendor names pointed at the container.

- **Stack.** `infrastructure/production/compose.yaml` keeps ingress, frontend, API and PostgreSQL. Public HTTP is Nginx for `deypay.app` and `admin.deypay.app`. Configuration lives in `/var/lib/deypay/production`, separate from the local Docker directory.
- **Deploy.** `scripts/production.sh` provisions, backs up and deploys. `.github/workflows/production-deploy.yml` runs only from `main` with the `production` environment. Images are GHCR digests from the main publish job.
- **Owner path.** [HARMONWEB-PRODUCTION.md](../deployment/HARMONWEB-PRODUCTION.md). Batch 5 items that were not part of this work stay in [BLOCKERS.md](BLOCKERS.md).

**Next for the owner.**
1. Review the pull request and the runbook.
2. After merge, prepare the server, DNS and the GitHub `production` environment. Do not point customers at the host until Let's Encrypt has replaced the temporary certificate.
3. Supply provider credentials, the screening dataset, approval references and two administrators. Leave financial activation closed.

## Administrative platform (Batch 5) · 2026-12-10

Merged to `main` in PR #46. Its corrections (granular customer data, suspension of both networks, risk cases, access reviews, emergency recovery) are in migration `202612110001` on PR #47. Decisions DEC-044 to DEC-048. Migrations `202612100001_administration.sql` and `202612100002_administration_operations.sql`. Nothing is activated in a hosted environment, and no administrator exists until one is bootstrapped.

- **Process.** A new `admin` lane (`deypay-admin`, uid 10115, pool 3) serves `/api/v1/admin/*`. It holds the MFA sealing key and nothing else secret, and nginx gives its credential steps their own rate limit. Disabled, it answers 503.
- **Authentication (DEC-044/045).** Invitation-only accounts. Sign-in needs a password plus TOTP, with replay refusal and single-use recovery codes. Sessions are strict (10 min idle, 8 h absolute, no remember-me), and sensitive actions need a fresh code (5 min). The operator always comes from the session via `admin.bind`, never from a request.
- **Control (DEC-046/047).** Two-person approvals cover provisioning, resets, role grants, reactivation, customer restore and emergency restore. Financial dual control stays in its existing routines. Emergency suspension stops new initiation only.
- **Read models and console (DEC-048).** The console at `/admin` covers dashboard, approvals, customers, identity review, support, transactions and export, operation reviews, ledger and corrections, reconciliation, treasury and revenue, providers and jobs, email delivery, audit, administrators, emergency controls and personal security. Amounts are always shown per asset.
- **Docs.** [Permission matrix](../admin/PERMISSIONS.md), [provisioning and bootstrap](../admin/PROVISIONING.md), [Batch 6 requirements](../admin/BATCH6-REQUIREMENTS.md).

**Next for the owner.**
1. Review the PR, including the engineering session defaults in DEC-044.
2. After merge, bootstrap two administrators locally (`dp admin-console`, `dp admin-invite`) and walk the console on a phone and a desktop.
3. Batch 6: host `admin.deypay.app` and complete the hosted requirements.

## Account security, email delivery and identity verification (Batch 3) · 2026-12-10

Branch `feat/deypay-customer-experience`, PR #45 (pending owner review), delivered with the Batch 4 corrections. Decisions DEC-040 to DEC-043. Migrations `202612090300_account_security.sql`, `202612090301_email_delivery.sql`, `202612090302_identity_verification.sql`. Nothing is activated.

- **Account security (DEC-040).** Opt-in remember-me (30 days; rotation after idling), password change on the verifier, login activity, and the security page with sessions, activity and password.
- **Email (DEC-041).** `EMAIL_PROVIDER=brevo` with separate security and transaction senders. The email lane's mailer (`EMAIL_NOTIFICATIONS_ENABLED=true`) sends queued notifications. Delivery reports arrive at `/api/v1/webhooks/brevo` (`X-DeyPay-Webhook-Token`). Security events notify in-app and by email.
- **Identity verification (DEC-042).** The `kyc` lane (`deypay_kyc_worker`) creates Didit sessions and fetches decisions. `/api/v1/kyc/status|start|submit` serve the customer. Signed webhooks arrive at `/api/v1/webhooks/didit`. Uncertain results go to two-person manual review. `/app/verification` shows every state; the overview prompts once, and a reminder and the restricted-operation messages invite verification.
- **Acceptance corrections.**
  - Two-person KYC review can approve only a name discrepancy on evidence correlated with the verification's own session and workflow (`KY424` otherwise, DEC-042 §9).
  - Brevo requests carry the delivery's UUID as `idempotencyKey`. Retries of unanswered or abandoned attempts stay inside a 12-minute window, and a duplicate answer is `UNCERTAIN` (`ALREADY_PROCESSED`), never acceptance (DEC-041 §6).
  - Identity verification is one-time: approved customers are never re-verified (DEC-043).
- **Payment-link journey.** `/pay/<token>` → sign-in (strict return) → the request page. A payer who isn't verified sees an invitation instead of the payment form. The link is kept for the browser session, and once approved, `/app/verification` offers "Return to your payment". The backend still refuses an unverified transfer with `KYC_REQUIRED`. After approval the same link pays through the ordinary confirmed transfer.

**Next for the owner.**
1. Verify the Brevo senders and supply `BREVO_API_KEY`, `BREVO_WEBHOOK_TOKEN` and `NOTIFICATION_APP_BASE_URL`; then register the Brevo webhook with the custom header.
2. Supply the Didit key, workflow ID and webhook secret, register the webhook, then enable `compliance.identity_verification_settings` for the environment.
3. Batch 5: admin screens for KYC review, support and refunds. Batch 6: production, including reverse-proxy token-log redaction.

## Customer experience, notifications, payment utilities and support (Batch 4) · 2026-12-10

Branch `feat/deypay-customer-experience`, PR #45 (pending owner review). Decisions DEC-036 to DEC-039. Migration `202612090200_customer_experience.sql`. Nothing sends email, and no money moves outside the existing confirmed transfer path.

- **Activity and receipts.** Search, type/status/date filters, bank logos and distinct refund states. Receipts can be viewed, downloaded, printed and shared; pending, failed and refunded records are labelled "Not proof of payment".
- **Notifications (DEC-036, DEC-037).**
  - The `withdrawals` lane projects outbox events after re-checking the authoritative record (NOTIFIED, IGNORED or STALE), deduplicated per event and customer.
  - In-app list, unread badge (polled every 60 s while visible), read and read-all.
  - Email is queued (`PENDING` or `SKIPPED` by preference, expiring after 24 h) and rendered by `deypay_shared::notifications::render`. Marketing is off by default and consent-bound.
- **Email delivery.** Batch 3's Brevo mailer (DEC-041, same branch) runs as `deypay_notification_mailer` and uses the claim/finish contract.
- **Payment requests and QR (DEC-038).** Opaque single-use links at `/pay/<token>`, paid by the ordinary quote → Auth confirmation → idempotent transfer. `PAID` only after chain settlement. QR receive at `/app/receive`; scan at `/app/scan` classifies codes and never pays automatically.
- **Support (DEC-039).** Owned, idempotent, rate-limited, append-only text cases with ten categories. Operator queue, detail and respond functions (audited, permission-gated) are ready for Batch 5's admin UI.
- **Shared-file changes.** `deypay-runtime/src/routing/core.rs` (route merge), `frontend/lib/validation.ts` (`safeNextPath` accepts `/pay/<token>`), `frontend/next.config.mjs` (token and camera headers), account shell navigation, `package.json` (`jsqr` to dependencies), staging bootstrap role lists and `scripts/test_render_staging.py` (now 17 edges, 9 owners, 34 migrations after Batch 3).

**Next for the owner.**
1. Review PR #45, including the plain-token deviation in DEC-038.
2. Configure Brevo and set `NOTIFICATION_APP_BASE_URL` (see the Batch 3 entry above).
3. Batch 5: admin UI for support cases and refund operations on the existing operator functions.

## NGN payments, conversion and revenue (Batch 2) · 2026-12-09

Branch `feat/deypay-payments-conversion`, PR #44 (pending owner review). Decisions DEC-030 to DEC-035. Migration `202612090002_payments_and_conversion.sql`, which is not on `main` yet. Nothing is activated, and no real transaction or corporate wallet was used.

- **Products.**
  - Conversion USDC↔USDT, with no fee.
  - NGN on-ramp.
  - Cash Out, to a `self` beneficiary only.
  - Pay Anyone, to any verified beneficiary.
  - The bank directory, automatic account verification, and beneficiaries.
- **Engine.**
  - One order engine; Core queues provider work and the withdrawals lane answers it.
  - Spending orders are funded by one custodial transfer.
  - On-ramp and conversion output is credited only through the deposit pipeline.
- **Revenue.**
  - Fees: 50 bps (`0.5`) with `developer_recipient`, on on-ramp, off-ramp and Pay Anyone.
  - Earned to `1180`/`4120`/`4130`, collected `1150`/`1180` only on a chain-confirmed receipt.
  - Execution cost is recovered as `least(actual, max)` and never counted as revenue.
  - Reports are gated by `REVENUE_VIEW`. There is no admin endpoint.
- **Lifecycle (DEC-035).**
  - On-ramp and conversion are `finalizing` until the deposit pipeline credits the delivery.
  - Funded failures open refund cases. These are linked to deposits only by dual-controlled operator evidence, and become overdue after 72 h.
  - Uncertain initiations go to review after bounded lookups and are never resent or cancelled on `NOT_FOUND`.
  - Late records for cancelled or expired orders are recorded, never funded.
  - Ambiguous revenue receipts are held.
  - Outbox events for Batch 4 are emitted. The operator queue and resolution functions are ready for Batch 5's UI.
- **OnSwitch directory.**
  - Codes are kept exactly as issued (GTBank `000013`).
  - `090567` and `100010` each name several institutions. They are stored `ambiguous` and refused on every money path.
  - The snapshot is a test fixture only.
- **Branding.**
  - The official logos `logo1.png` and `logo2.png` are kept unchanged. Their derivatives are in `public/brand`, generated by `scripts/brand-assets.mjs`.
  - One logo component serves every placement.
  - Every receipt carries a logo header and the mark watermark.
- **Bank logos.**
  - 11 official logos, each shown only when both the code and the provider's name match.
  - The default icon is shown otherwise.

**Next for the owner.**
1. Review PR #44.
2. Ask OnSwitch about the duplicated codes and the leading-zero pairs, and about refund evidence, `meta.hash` and `NOT_FOUND` ([BLOCKERS.md](BLOCKERS.md)).
3. Supply or approve official logos for the major banks.
4. Apply `payments-v1-configuration.psql` with an approval reference. Configure the production revenue wallet and recipients under change control.
5. Approve product activations and limits.
6. Run and reconcile one real production payment before treating revenue collection as verified.

## Production wallet completion (Batch 1) · 2026-12-09

Branch `feat/deypay-production-wallet-completion`; the PR to `main` is pending owner review. Decision: [DEC-028](DECISIONS.md). Migration: `202612090001_provider_backed_wallet_operations.sql` (forward-only; no merged migration was changed). Nothing is activated, and no live wallet, transfer or production change was made.

- **Two environments.** Local uses sandbox and production uses live; the live-acceptance mode was removed. PV001 now surfaces as worker readiness: `workers/prerequisites.rs` and `integrations.environment_status()`. Declare the local database with `dp provider-env sandbox`. Production uses the DBA declaration in [RUNTIME.md](RUNTIME.md).
- **Internal transfers.** OnSwitch executes them on chain through the withdrawal lifecycle (`withdrawals.quote_internal_transfer`, `POST /api/v1/transfers/internal/quotes`). Settlement leaves a recovery hint; the recipient is credited only by the deposit pipeline.
- **Custody parity.** Chain observations open and close `payments.custody_shortfalls`, which gate spending. Provider balances are evidence only. Customers read `GET /api/v1/wallets/custody-status`.
- **Missed webhooks.** The withdrawal worker turns provider history into recovery hints. The chain lane verifies them through `DepositVerifier::recover`.
- **Operations.** New `dp` commands: `provider-env`, `financial-status` and `custody-kek init|rotate|backup|restore`. `CUSTODY_KEK` is comma-separated, and the supervisor writes it one record per line.
- **Frontend.**
  - The Send flow uses quote, confirm and an idempotent submit. It retries with the same key and shows custody notices and the new activity kinds.
  - The token logos now ship in the image: the Dockerfile copies `public/`, and the logo images are unoptimized.
  - The CoinGecko credit was removed by owner direction.
- **Tests.**
  - PostgreSQL tests:
    - the internal transfer end to end (no recipient credit outside the deposit pipeline);
    - the shortfall gate;
    - the environment probe;
    - the refused self, uncustodied and unactivated transfers.
  - Unit tests for the readiness gate, scheduler degradation, KEK lines, balance digests and history receipts.
  - Browser tests for the Send flow, the custody notices and the logos.
  - The release CI checks that every logo is served as PNG through the ingress.

**Next for the owner.**

1. Review and merge the PR.
2. Run `dp provider-env sandbox` and `dp custody-kek init <approval>` locally, then `dp custody-kek backup <file>`.
3. Configure the lanes per [LOCAL-DEVELOPMENT.md](LOCAL-DEVELOPMENT.md).
4. Approve the internal transfer fees, activations and ceilings.
5. For production, make the DBA declaration and supply the live secrets privately.

**Final corrections (DEC-029).**

- **Polygon USDT.** It is VERIFIED in `stablecoin-registry.psql`; rerunning the script promotes an existing UNVERIFIED row.
- **History recovery.** It paginates through `payments.deposit_history_cursors`, using `deposits.record_history_page` and `deposits.record_history_failure`.
- **Fee accounting.** Fees are booked as earned revenue held uncollected in customer custody (chart `1170`), through `ledger.settle_custodial_transfer` and `ledger.record_custodial_network_cost`. Before activating a route, also open `1170` (instance `onswitch.<network>`) and `4100`.

Open gates are in [BLOCKERS.md](BLOCKERS.md) (*Production wallet completion*).

## PR #42 corrections · 2026-12-08

Same branch and PR as the entry below. These changes respond to the owner's review.

- **Password policy (owner-approved).**
  - *Rule.* Registration and reset require 8–128 characters with an uppercase letter, a lowercase letter, a number and a special character (`PasswordPolicy::ENROLLMENT`, `frontend/lib/validation.ts`). Sign-in is unchanged; `login_accepts_passwords_created_before_the_enrollment_policy` proves this.
  - *Exact value.* Passwords are never trimmed or truncated; the journey registers one with leading and trailing spaces.
  - *Interface.* The shared `NewPasswordFields` component has the live checklist, a visibility toggle, immediate mismatch feedback and maximum-length feedback, and keeps submission disabled. It is used by registration and reset. There is no change-password feature yet. Chromium tests in `frontend/tests/web.test.mjs` cover typing, deleting, paste, fill and widths.
- **Screening.**
  - *Lowercase comparison.* Screening also compares the lowercase form.
  - *Local dataset.* The dataset (`infrastructure/runtime/local-screening.mjs` with the supplement) is pinned, has 59,009 entries and does not expire.
  - *Degraded state.* `ScreeningDataset` degrades instead of blocking startup: enrollment returns 503, and the reset link is not consumed. It reloads within 5 seconds of a restore. `dp health` reports DEGRADED.
  - *Hosted.* Hosted environments still require a validity deadline.
- **Provisioning.**
  - *Conflict check.* `local_auth_preflight` detects every conflict with read-only checks before the first change.
  - *Tests.* CI proves that eight conflict scenarios leave `runtime.env`, logins, roles, policies, users, credentials and wallets byte-identical. It also proves that an interrupted run (and a pre-change `runtime.env` with an expired deadline) is completed by a rerun.
- **Legacy cleanup.** The script is hardened (DECISIONS, guide §11). The dry run and a refused non-elevated `-Execute` ran on this workstation.

**Open.**
- The owner's elevated `-Execute` cleanup.
- Production screening source and MFA approvals ([DECISIONS](DECISIONS.md)).
- External email delivery.

## Local deployment completion · 2026-12-08

Branch `fix/local-deployment-completion` (from `main` at `c9f2fb8`) restores the complete local customer journey on the unified Docker deployment. It adds no container, service, broker or provider.

- **Provisioning.** `dp local-auth` is idempotent and local-only. It creates the restricted Auth and Email logins and generates a fresh release UUID, signing key and token keys once, saving them in the private `runtime.env` before the database refers to them. It installs the owner-approved workstation policy and admission limits with bound parameters, selects the sandbox legal release, and verifies the pinned screening dataset, mounted read-only. It refuses a different active release, a different origin or a mismatched key. [Guide §6](LOCAL-DEVELOPMENT.md#6-enable-local-authentication-registration-and-email) · [Decision](DECISIONS.md)
- **Email outbox.** The `LocalOutbox` adapter is used by the existing Email workload in `local`/`test` only. It stages each message privately and publishes it by hard link into the `outbox` volume, which the supervisor restricts to UID 10104 with mode 0700. `dp mail` reads it as that identity. The Cargo example is removed. [Outbox](LOCAL-EMAIL-VERIFICATION.md)
- **Favicon.** Superseded in Batch 2: `app/icon.png` and `app/apple-icon.png`, derived from the official `logo1.png`.
- **CI.** The release job now runs `local-auth`, the full HTTPS journey (`scripts/local-journey.mjs`), a provisioning rerun and re-login, outbox and key isolation per UID, refusal of a mismatched key and an expired dataset, and re-login after a PostgreSQL stop, two replicas and an API restart.

**Windows acceptance, 2026-12-08.** This used an isolated project (`deypay-accept`, port 9443, its own volumes and config). The existing `deypay-docker` installation was not touched. The project was first deployed from an archive of `main` `c9f2fb8` with run 47870020346's images and reproduced the reported Auth 503. It was then updated in place with `dp pull` and `dp local-auth` to the CI-built images of `fb32331` (run 47942152730). The update exposed a Windows `mkdir -m` failure for existing configurations, which is fixed. After the update, the journey passed every step through `https://localhost:9443`. A rerun kept the release and keys (unchanged digest, one policy). After `down`/`up`, the customer, two wallet profiles, the keys and three outbox messages were intact and re-login succeeded. Only UID 10104 could open the outbox, Core could not read the Auth key or supervisor environment, the screening mount was read-only, and API logs contained no address, link or 64-hex value. Idle memory with Core, Auth and Email active was 126.4 MiB in total (API 9.9, frontend 58.5, PostgreSQL 55.3, ingress 2.7). The earlier baseline with these workloads disabled was 189.2 MiB.

**Open.** The legacy cleanup script ran in dry-run mode only. It needs the owner's elevated `-Execute` run ([guide §11](LOCAL-DEVELOPMENT.md#11-decommission-the-legacy-native-environment)). The local screening dataset cannot reject a policy-compliant password ([BLOCKERS](BLOCKERS.md)). External email delivery (IMP-P3-002) and all financial activation remain separate gates. No browser walkthrough was performed by the agent; page rendering was verified over HTTPS with an authenticated session.

## Customer wallet balance presentation

PR #41 implements FR-WAL-008 on the accepted single-deployment base. Wallets show only the available ledger amount. Pending transactions, final outcomes and returns are reported through activity and receipts. The frontend reads the ledger result after submission or cancellation. Review the PR checks for the browser, wallet and withdrawal regressions.

## Single backend deployment · 2026-12-06

The active branch is `refactor/deypay-single-deployment`, based on accepted main at `28b6a65`. The owner approved one backend image with isolated Core, Auth and FinOps processes, including a separate custody signer. Auth owns both financial proof-confirmation grants. Verify the refactor against the final PR head before acceptance. [Runtime contract](RUNTIME.md) · [Worktree scope](TASKS.md) · [Source map](CODEBASE-MAP.md)

Render staging initialization succeeded on `63c7d0536f73e3d68876be8b0fa545f5501bef50`. The workflow verified all 28 migrations through `202612050001`, grants, registry and inactive financial gates. The refactor uses disposable databases for its PostgreSQL 16/18 checks. Hosted rollout and live operations require separate authorization. [Staging run 47511081721](https://github.com/Kenule-Africa/Daypay/actions/runs/47511081721) · [Remaining release gates](BLOCKERS.md)

The Windows Git Bash smoke used an isolated Compose project and volume on Docker Desktop 29.9.3. With runtime images from `527f73d`, all four containers reached healthy. A post-start sample measured API 5.6 MiB, frontend 97.3 MiB, ingress 2.8 MiB and PostgreSQL 81.2 MiB. These are per-container measurements on the owner's workstation with optional lanes disabled. Review the exact final PR run and its image artifact for release evidence.

## Earlier engineering handoffs

The dated handoffs below describe their respective revisions. Use the current runtime and deployment guides for service layout, database setup and commands.

## Automatic wallet onboarding · 2026-12-05

Branch `feat/automatic-wallet-onboarding` (PR pending review). New customers get custodial wallet addresses automatically once their email is verified, through the custody signer's sweep; addresses are shown after KYC (DECISIONS.md, 2026-12-05). Deployment guide: [docs/deployment/RENDER-VERCEL-SETUP.md](../deployment/RENDER-VERCEL-SETUP.md).

**Next actions:**

1. Review the PR.
2. Deploy a sandbox per the guide. Nothing has been deployed yet.
3. Run the fresh-account check (guide §18).
4. Dispatch the `wallet_lifecycle` sandbox acceptance and record whether OnSwitch's key derives the Solana address. Until it does, Solana routes end in "attention" after five attempts.

## Complete wallet and OnSwitch branch · 2026-12-04

Branch `feat/deypay-complete-wallet-onswitch`, synchronized with `main` at `16f8442`. [PR #33](https://github.com/Kenule-Africa/Daypay/pull/33) tracks final-commit CI and owner review. Status, CI runs and local evidence: [PROGRESS.md](PROGRESS.md). Operations and activation: [WALLET-OPERATIONS.md](WALLET-OPERATIONS.md). Open items: [BLOCKERS.md](BLOCKERS.md).

**State.** Delivered but not activated:

- IMP-P10-001–012, plus IMP-P9-001/004 and IMP-P15-001/003, are In review.
- The spending-guard blocker is resolved by migration.
- Custody uses AES-256-GCM under the owner-chosen software KEK.
- The withdraw, withdrawal and activity pages are built.

Every customer path is fail-closed until the data-driven approvals below exist.

**Next actions (owner and teams):**

1. Review and merge the PR.
2. Confirm or replace the engineering defaults recorded in [DECISIONS.md](DECISIONS.md): wallet-per-customer, execution from the customer wallet, quote and proof lifetimes, the fee model, required limits, the release rules and the phone navigation.
3. Run "OnSwitch sandbox acceptance" twice: once read-only, then with `wallet_lifecycle` enabled. Record whether OnSwitch's key derives the Solana address. Solana custody stays fail-closed until it does.
4. Provision the custody infrastructure:
   - the signer host and KEK file (§3 of the guide);
   - RPC endpoints for the `chain` lane;
   - dedicated production logins and secret mounts for the executor and chain lanes. Their disabled-by-default Compose profiles are implemented; production activation remains blocked on the approvals and evidence listed in [BLOCKERS.md](BLOCKERS.md).
5. Finance and Compliance decide:
   - the fees and limits (as data);
   - the activation ceilings;
   - bridged Polygon USDT (accepted 2026-12-09, DEC-029);
   - the custodial-liquidity design before internal transfers and withdrawals run together.
6. Only with explicit authorization, make one sandbox withdrawal through the flow. The sandbox cannot settle, because its transfers are simulated.

**Engineering follow-ups:**

- notification delivery (IMP-P15-006–010);
- activity filtering and receipts (IMP-P15-002/005);
- a provider poll for missed deposit webhooks (IMP-P9-009);
- an admin UI for the dual-control review queue (Phase 16).

## Runtime consolidation branch

The owner-synchronized baseline `3cccf7a` includes the Phase 9 merge. The implementation on `refactor/deypay-runtime-consolidation` covers the HTTP listeners, worker scheduling, role probes and release packaging. Use the [runtime inventory and rollout procedure](RUNTIME.md) for its deployment contract. Verify all three jobs on the branch head before acceptance. The owner retains PR merge and release decisions.

## Current state

- **Latest merged `main` baseline:** `3cccf7af79af06421c5663e1ec9be38903d6c85f`, the PR #30 merge. PR #30 head `cc89ec9c5e92bc5f0ad3c62d957da8c3253b4bb4` passed backend and frontend checks in Actions run [47042309427](https://github.com/Kenule-Africa/Daypay/actions/runs/47042309427); only failure-only annotation steps did not run. The verified worktree and `origin/main` matched this SHA before the documentation reconciliation branch was created. Historical references:
  - `0d0673192ac114cbc2998ea774f97b13cf214e51`: PR #29 merge (secure custody foundation, CUS-REV-001 remediation accepted); push run [46985869706](https://github.com/Kenule-Africa/Daypay/actions/runs/46985869706) passed.
  - `7b0a6e5b5544ddde98f09ec77e9ee1bad79f2d58`: the PR #27 merge (Phase 8 provider framework and OnSwitch adapter).
  - `466e3931ca929897c0ccd5f859d9c9441cd54cfb`: the PR #24 merge (Phase 7 acceptance and Phase 8 OnSwitch documentation sync); push run [46566985735](https://github.com/Kenule-Africa/Daypay/actions/runs/46566985735) passed.
  - `90d1a51`: a one-line `.gitignore` change after the PR #23 merge; no Actions run is recorded for it.
  - PR #23 (Phase 7 internal transfers) merged at `2f0cdfd1606062dc07b9fd03c11625efca357d19`. Its final implementation head `93ce054ed3b7a912b9ca4423c60c85fa00f83a0c` passed backend and frontend Actions runs [46260639005](https://github.com/Kenule-Africa/Daypay/actions/runs/46260639005) and [46260644209](https://github.com/Kenule-Africa/Daypay/actions/runs/46260644209).
  - PR #22 (docs sync after PR #21) merged at `d2aa9ea`.
  - PR #21 (local development guide) merged at `e8c74754d7c6a6129751b5e6933280f5d884b48a`; push run [45973301583](https://github.com/Kenule-Africa/Daypay/actions/runs/45973301583) passed backend (13/13 steps) and frontend (11/11), with nothing skipped.
  - PR #20 (Phase 6 wallets) merged at `1386d1b`; push run [45935622358](https://github.com/Kenule-Africa/Daypay/actions/runs/45935622358) passed.
  - PR #19 merged at `a9bf52b`; push run [45905528166](https://github.com/Kenule-Africa/Daypay/actions/runs/45905528166) passed.
  - PR #18 (Phase 5 ledger) merged at `5ddb1c1`; push run [45905299130](https://github.com/Kenule-Africa/Daypay/actions/runs/45905299130) passed.
  - PR #14 contains the Cycle 2 authentication completion.
  - PR #10 remains open, draft, unmerged and on hold.
- **Runtime consolidation ([PR #32](https://github.com/Kenule-Africa/Daypay/pull/32)):** active on `refactor/deypay-runtime-consolidation`, synchronized with `main` (`a05a48a`, PR #31). Pending final GitHub Actions verification, independent review and owner merge acceptance; nothing is merged to `main` or production-activated.
- **Phase 1 and Phase 2:** accepted on the recorded evidence; the corrected Cargo.lock and hosted backend/frontend verification are recorded in [PROGRESS.md](PROGRESS.md#2026-11-18--verified-github-actions-run).
- **IMP-P3-001–004:** registration and password hashing retain their existing accepted/testing/deferred statuses. PR [#8](https://github.com/Kenule-Africa/Daypay/pull/8) remains the merged acceptance for P3-004.
- **Cycle 1 Phase 3 acceptance:** IMP-P3-007/011 are Completed — Engineering Accepted from merged PR [#11](https://github.com/Kenule-Africa/Daypay/pull/11); final head `04ef4e62386de8747a1bb792723e4c04ebc515c5` passed backend/frontend Actions run [45598725222](https://github.com/Kenule-Africa/Daypay/actions/runs/45598725222). IMP-P3-010, including the approved profile-image extension, is Completed — Engineering Accepted from merged PR [#12](https://github.com/Kenule-Africa/Daypay/pull/12); final head `0a61dcb48f3161cceb6b1560f0b7700116a5be2c` passed backend/frontend Actions runs [45629571933](https://github.com/Kenule-Africa/Daypay/actions/runs/45629571933) and [45630944319](https://github.com/Kenule-Africa/Daypay/actions/runs/45630944319). At Cycle 1, P3-009's core uniqueness controls were accepted but the availability endpoint remained outstanding; PR #14 completed that endpoint in Cycle 2, as recorded below.
- **Cycle 2 Phase 3 acceptance:** PR #14 merged at `4fc5c034385ebe34d3b4c9f10594664b923ecd50`. GitHub Actions run [45810331511](https://github.com/Kenule-Africa/Daypay/actions/runs/45810331511) passed backend and frontend checks on that exact commit. IMP-P3-008 Password Recovery, IMP-P3-009 Username Availability and IMP-P3-012 Authentication Rate Limiting are Completed — Engineering Accepted. IMP-P3-002 remains In testing pending real Resend staging delivery and confirmation. This automated engineering acceptance does not verify live deployment or provider delivery.
- **Claude — IMP-P4-005 / IMP-P4-006 / IMP-P4-007:** Owner-directed hold. Draft PR [#10](https://github.com/Kenule-Africa/Daypay/pull/10) remains open and unmerged at head `a5ff8c3e1474f7bde4c4c06089cf10682f98c7cb` (10 commits, 27 files). Backend and frontend checks passed for the head in runs [45559944177](https://github.com/Kenule-Africa/Daypay/actions/runs/45559944177) and [45559952380](https://github.com/Kenule-Africa/Daypay/actions/runs/45559952380). The PR includes tested KYC persistence/API and fail-closed eligibility/limit foundations; these remain pending merge and are not accepted or available on `main`.
- **Accepted Phase 4 work:** IMP-P4-001–004 remain completed and engineering-accepted. PR #10's IMP-P4-002 persistence work is a follow-up, not a reopening of the accepted task.
- **Account status:** IMP-P3-002 remains In testing pending real Resend staging delivery and confirmation; IMP-P3-003 remains Deferred — Post-MVP. IMP-P3-013 is owner-deferred but remains Backlog in the canonical register because no matching authorized status exists. P3-008/009/012 are engineering-accepted but production authentication is not activated.
- **Current status and remaining work:**
  - **Phase 7 internal transfers (IMP-P7-001–010):** PR #23 is merged to `main` (merge commit `2f0cdfd`; final head `93ce054`), and the tasks are Completed — Engineering Accepted. Backend and frontend Actions passed on `93ce054` (runs above). Transfers are not production-enabled: `NoApprovedPolicy` refuses every transfer, and the financial activation gates in [BLOCKERS.md](BLOCKERS.md) remain open.
  - **Secure custody foundation (Claude, owner-directed 2026-12-02):** merged to `main` in PR #29 at `0d06731`; no roadmap task ID. It provides the encrypted vault, the isolated `deypay-custody-signer`, transaction-bound signing authorizations, dual control, freezes, rotation and restore quarantine. It merged as [PR #29](https://github.com/Kenule-Africa/Daypay/pull/29). Review finding CUS-REV-001 is remediated: signing decisions now hold row locks on the withdrawal and its customer proof until they commit, so a revocation or cancellation cannot commit in between. Phase 10 must lock a withdrawal before its proof. CI evidence is in [PROGRESS.md](PROGRESS.md). **Nothing is activated:** no KMS/HSM protector, chain transaction builder or signing activation exists, and OnSwitch key import is disabled. Read [CUSTODY.md](CUSTODY.md) first; its blockers are in [BLOCKERS.md](BLOCKERS.md). Next: the owner's KMS/HSM selection, then Phase 10 withdrawal wiring (`custody.authorize_signing` grant, `WITHDRAWAL` challenges bound by `custody.signing_binding`) and verified chain builders.
  - **Phase 8 Provider Integration Framework (Claude):** PR #27 merged to `main` at `7b0a6e5`; backend and frontend checks passed in run [46766722156](https://github.com/Kenule-Africa/Daypay/actions/runs/46766722156). IMP-P8-001–012 are Completed; P8-013 and P8-014 remain Blocked until the acceptance workflow records actual sandbox evidence for each implemented operation. The owner-reported `GET /asset` success was outside CI and does not verify payment-status lookup or signed webhook delivery. OnSwitch is the selected first provider; Nuvion and ImportaPay remain alternatives. No provider capability or financial operation is enabled. Wallet creation and deposit-address provisioning remain blocked by custody approval and the absence of an approved KMS/HSM protector.
  - **Phase 9 stablecoin deposits (Claude):** PR #30 merged at `3cccf7a`; implementation head `cc89ec9` passed backend/frontend Actions run `47042309427`. IMP-P9-002/003/006/007/008/010 are Completed; P9-001/004/005/009 remain Blocked by absent address provisioning, chain-finality, screening and missed-webhook recovery capabilities. The P9-REV-001 credit/restriction race is remediated and tested; the separate spending/reservation serialization blocker remains. No deposit is activated.
  - Codex's authentication environment activation remains outstanding.
  - The early account frontend milestone is merged (PR #15, #17, #19); the owner browser walkthrough is pending.
  - These are priorities, not new roadmap task IDs or evidence that deployment prerequisites are met.
- **Owner-directed delivery order:** complete customer-account backend, then the first real-API account frontend, then production-intended transaction implementation and internal verification, then resume KYC verification implementation. The scheduling exception and frontend milestone are recorded in [the roadmap](../08-IMPLEMENTATION-PLAN.md#30-phase-17--frontend-integration-and-user-experience).
- **KYC and financial eligibility:** application accounts and ordinary non-financial account management do not require KYC. KYC remains a separate eligibility gate for applicable financial services; no transaction may bypass KYC, account restrictions, limits, compliance or release approvals.
- **Phase 5 financial ledger (Claude):** IMP-P5-001–017 are Completed — Engineering Accepted through merged PR #18, including the independent review remediation ([PHASE5-LEDGER-SECURITY-REVIEW.md](PHASE5-LEDGER-SECURITY-REVIEW.md)). Engineering acceptance is not activation; no financial endpoint or provider moves funds.
  - **Install:** apply migration `202611260001`, then `infrastructure/postgres/ledger-roles.psql` (cluster administrator), then `ledger-grants.psql`. The grants run as a DBA or as a migration administrator that is a member of `deypay_ledger_owner`; rerun them after any later ledger migration.
  - **Roles:** grant `deypay_ledger_poster`, `deypay_ledger_evidence`, `deypay_ledger_controller` or `deypay_ledger_reader` to specific logins only when the corresponding process is authorized. Never grant poster and evidence to one login.
  - **Kept fail-closed until approved:** customer crediting, transfers and reservations (rows in `ledger.capability_activations`), operator actions (login bindings in `ledger.operator_logins`, after IMP-P16-001), and settlement or post-submission release (an authenticated adapter holding `deypay_ledger_evidence`). Only the DBA writes those tables, under change control.
- **Phase 6 wallets and assets (Claude):** IMP-P6-001–010 are Completed — Engineering Accepted through merged PR #20 (merge commit `1386d1b`, push run [45935622358](https://github.com/Kenule-Africa/Daypay/actions/runs/45935622358)), including the independent review remediation ([PHASE6-WALLET-REVIEW.md](PHASE6-WALLET-REVIEW.md)). Engineering acceptance is not activation. The wallet policy defaults remain pending owner confirmation ([BLOCKERS.md](BLOCKERS.md)).
  - **What it does:**
    - USDC and USDT wallets are created automatically, atomically and idempotently on the customer's first `GET /api/v1/wallets`, together with their zero-balance Phase 5 ledger accounts (`ledger.open_customer_accounts`).
    - Balances come only from `ledger.customer_balance`.
    - Statuses and restrictions are enforced in PostgreSQL.
    - The registries hold USDC, USDT and NGN only; no network, contract or provider capability is enabled.
  - **Install:** after the Phase 5 steps, apply migration `202611261401` (with the other migrations), then `infrastructure/postgres/wallet-roles.psql` (cluster administrator), `ledger-grants.psql` again, and `wallet-grants.psql`, as the DBA or a migration administrator that may act as `deypay_wallet_owner` and `deypay_ledger_owner`.
  - **Roles:**
    - `deypay_app` (the API login) executes only the five customer wallet functions.
    - `deypay_wallet_provisioner` is only for a future provider-integration worker, never the API or a poster login.
    - Wallet status changes need a `deypay_ledger_controller` login bound in `ledger.operator_logins` whose operator holds `WALLET_STATUS_CONTROL`.
    - No new environment variables.
  - **Endpoints:** behind the customer session guard, served from `/api/v1`:
    - `GET /wallets`, `GET /wallets/{wallet_id}` and `GET /wallets/{wallet_id}/balance`;
    - `GET` and `POST /wallets/{wallet_id}/deposit-addresses`;
    - `GET /networks` and `GET /assets/{asset}/networks` (API §§18.8, 19).
    - The web app shows them at `/app/wallets`.
  - **Test:** run `--test wallets` with the infrastructure suite, `registration_http` (which includes the wallet HTTP cases), and `npm test` in `frontend/`.
  - **Provider boundary:** `DepositAddressProvider` / `AddressProvisioner` with durable requests. No adapter exists; Nuvion and ImportaPay are `CANDIDATE` providers with no capability ([PROVIDER-CAPABILITIES.md](PROVIDER-CAPABILITIES.md)).
  - **Review remediation:** resolved before merge ([PHASE6-WALLET-REVIEW.md](PHASE6-WALLET-REVIEW.md)). Before submitting a pending request, `begin_provisioning` revalidates eligibility and its own provider, locking the wallet before the request. Provider precedence puts restrictions first and is deterministic. Migration `202611261401` is now merged and immutable; any further change needs a new forward-only migration.
  - **Phase 9 inputs:** that record lists what deposits must do:
    - attribute deposits from address records of every status, including retired and suspended ones;
    - never automatically credit late, unsolicited, unsupported or non-representable deposits, and route them to review or suspense instead;
    - add the deposit-address QR (FR-WAL-010), for verified ACTIVE addresses only.
  - **Must stay disabled:**
    - network, contract and capability enablement until verified evidence exists;
    - `CUSTOMER_CREDIT` and the other activations until approval;
    - granting the provisioner role until an authenticated adapter exists;
    - deposits, transfers and withdrawals.
- **Phase 7 internal transfers (Claude → Codex):** IMP-P7-001–010 are Completed — Engineering Accepted through merged [PR #23](https://github.com/Kenule-Africa/Daypay/pull/23) (branch `feat/claude-phase7-internal-transfers`, final head `93ce054`, merge commit `2f0cdfd`). See [PROGRESS.md](PROGRESS.md) for the lookup diagnosis, task assessment and CI evidence. Transfers stay disabled.
  - **What it does:**
    - Customers find a recipient by exact username, review terms the server binds to the session, confirm, and send once.
    - One PostgreSQL transaction records the business transaction, consumes the single-use proof, posts the balanced journal through `ledger.transfer_between_customers`, completes the transfer, stores the idempotent result and queues `INTERNAL_TRANSFER_COMPLETED` for both parties.
    - Both participants see the transfer under the same transaction ID and reference.
  - **Install:** after the Phase 6 steps, apply migrations `202611271601` and `202611271602`, then `payments-roles.psql` (cluster administrator), `ledger-grants.psql`, `wallet-grants.psql` and `payments-grants.psql`, as the DBA or a migration administrator that may act as the ledger, wallet and payments owners.
  - **Roles:**
    - NOLOGIN `deypay_payments_owner` owns the payments functions. It is granted to no login.
    - `deypay_app` executes seven customer payments functions and writes no table.
    - No new environment variables.
  - **Endpoints:** behind the customer session guard, served from `/api/v1`:
    - `GET /recipients/resolve`;
    - `POST /transaction-authorizations` and `POST /transaction-authorizations/{challenge_id}/confirm`;
    - `POST /transfers/internal` (requires `Idempotency-Key`);
    - `GET /transactions` and `GET /transactions/{transaction_id}`.
    - The web app shows them at `/app/payments`.
  - **Test:** run `--test transfers` with the infrastructure suite, `registration_http` (which includes the transfer HTTP cases), and the frontend tests in Actions. The browser test confirms the displayed terms and retries with the same proof and key.
  - **Must stay disabled until approved:** see the Phase 7 row in [BLOCKERS.md](BLOCKERS.md).
    - Keep `NoApprovedPolicy` until an approved policy replaces it.
    - Record no `CUSTOMER_TRANSFER` activation until regulatory treatment, limits, step-up and fees are approved.
    - Record no `payments.recipient_lookup_policy` row until Security approves the lookup budget.
- **Phase 8 provider framework and OnSwitch adapter (Claude):** PR #27 is merged; P8-001–012 are Completed, while P8-013/014 remain Blocked until each implemented operation has recorded sandbox evidence. See [TASKS.md](TASKS.md), [PROGRESS.md](PROGRESS.md) and [BLOCKERS.md](BLOCKERS.md). Engineering defaults pending owner confirmation are in [DECISIONS.md](DECISIONS.md) (Phase 8 provider framework).
  - **What it does:**
    - Provider operations follow an enforced lifecycle (CREATED → VALIDATED → READY → SUBMITTING → SUBMITTED/PENDING/UNKNOWN → CONFIRMED/FAILED/REJECTED) with append-only history.
    - A submission is claimed with a lease before any network I/O. A lost lease makes it UNKNOWN; it is then resolved by status lookup and never sent again.
    - Provider observations never replace stronger recorded evidence; contradictions flag the operation for review.
    - The `deypay-provider-webhooks` listener authenticates OnSwitch webhooks (HMAC-SHA256 of the raw body), stores a minimized record once per event identity, and acknowledges only after it commits.
    - The worker applies recorded webhooks and runs bounded status checks.
    - Capability decisions are restriction-first and depend on the environment.
    - Nothing writes to the ledger.
  - **Install:** apply migration `202612010001` with the others, then `infrastructure/postgres/provider-roles.psql` (cluster administrator), then `provider-grants.psql` (DBA or migration administrator; rerun after any later provider migration). Declare the database's provider environment once: `INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox')`, or `'production'` in production. Every provider function refuses work until it is declared.
  - **Roles:**
    - `deypay_provider_webhooks` goes only to the dedicated webhook-listener login.
    - `deypay_provider_worker` goes only to the worker login.
    - Never grant either to `deypay_app`, and never grant both to one login.
    - `deypay_provider_owner` is NOLOGIN and granted to no login.
    - Workflow functions (create, release, cancel, claim and record submissions, capability decisions) are granted to no runtime role until a workflow uses them.
  - **Configuration** (worker and listener only; never the customer API):
    - `ONSWITCH_ENABLED=true`.
    - `ONSWITCH_ENVIRONMENT=sandbox|production`. It must match `APP_ENV`: production only when `APP_ENV=production`.
    - `ONSWITCH_SERVICE_KEY` from the secret store.
    - Optional: `ONSWITCH_TIMEOUT_SECONDS` (5–60) and `PROVIDER_JOB_LEASE_SECONDS` (30–600).
    - OnSwitch signs webhooks with the service key, so the listener holds the same key as the worker.
  - **Endpoint:** `POST /api/v1/webhooks/onswitch`, served only by `deypay-provider-webhooks`. Route it at the trusted HTTPS ingress, never to the customer API.
  - **Test:** `--test providers` with the infrastructure PostgreSQL suite; `registration_http`, which includes the webhook listener cases; and the unit tests. The real sandbox acceptance runs only through the manually dispatched workflow `.github/workflows/onswitch-sandbox.yml`.
  - **Must stay disabled:**
    - no `integrations.provider_capabilities` row for ONSWITCH until evidence exists;
    - ONSWITCH stays a `CANDIDATE`;
    - no wallet creation or deposit address until custody is approved;
    - no state-changing OnSwitch request until its idempotency and lookup contract is confirmed (see [BLOCKERS.md](BLOCKERS.md)).
- **Phase 9 stablecoin deposits (Claude):** PR #30 is merged. IMP-P9-002/003/006/007/008/010 are Completed; P9-001/004/005/009 are Blocked by absent provider and chain capabilities, as recorded in [TASKS.md](TASKS.md). Engineering defaults pending owner confirmation are in [DECISIONS.md](DECISIONS.md) (Phase 9 stablecoin deposits). **Nothing is activated:** no deposit can be credited until every activation prerequisite in [BLOCKERS.md](BLOCKERS.md) exists.
  - **Review finding P9-REV-001 (P1) is remediated:** a customer restriction or status change could commit between a credit's eligibility check and its commit. Credits now take a per-customer guard (`wallets.customer_eligibility_guard`) shared, and every change to `identity.users.status` or `compliance.account_restrictions` takes it exclusively through triggers, so a restriction either commits before the decision reads it or waits for the credit to commit. Lock order in a credit: customer guard, wallet row, deposit row, ledger rows. Decisions refuse isolation levels above READ COMMITTED. The same gap in Phase 7 transfers and Phase 5 reservations (both disabled) is recorded in [BLOCKERS.md](BLOCKERS.md) for before their activation. Details and evidence: [PROGRESS.md](PROGRESS.md).
  - **What it does:**
    - A verified OnSwitch `WALLET_RECEIVE` webhook becomes an append-only deposit observation, attributed from DEYPAY's address records of every status. It never credits.
    - Chain evidence from a future approved source (`ChainTransferSource`, recorded by `deypay_deposit_observer`) identifies each transfer by network, transaction and log or instruction index, and tracks the network's configured finality. None is selected.
    - An operator records the screening decision; nothing is cleared automatically.
    - `deposits.credit_deposit` (run by `deypay_deposit_processor`) credits a final, cleared, eligible deposit exactly once through `ledger.credit_deposit`, which the ledger refuses without the asset's `CUSTOMER_CREDIT` activation.
    - Contradicting evidence after a credit enters REORG_REVIEW; the journal is never touched. `operations.reconcile_deposits` reports discrepancies within an operator's reconciliation run.
    - Customers see their deposits at `/app/deposits`, with the verified address, its QR code and history.
  - **Install:** apply migration `202612021001` with the others, then `deposit-roles.psql` (cluster administrator), then rerun `ledger-grants.psql`, `wallet-grants.psql`, `payments-grants.psql` and `provider-grants.psql`, then `deposit-grants.psql` (DBA or a migration administrator that may act as the deposit, ledger, wallet and provider owners). The order matters: `deposit-roles.psql` must exist before the deposit grants. Until `deposit-grants.psql` has run, a WALLET_RECEIVE webhook with a transfer fails processing and, after its attempts, goes to webhook review.
  - **Roles:**
    - NOLOGIN `deypay_deposits_owner` owns the `deposits` functions and is granted to no login.
    - `deypay_app` executes only `deposits.customer_deposits` and `deposits.customer_deposit`.
    - `deypay_deposit_processor` (the worker's crediting) and `deypay_deposit_observer` (a chain-evidence process) go to separate dedicated logins, never together, never to `deypay_app` and never to an operator login; the grant script refuses those layouts.
    - Operators use the Phase 5 operator binding with the new `DEPOSIT_SCREENING_DECIDE` and `DEPOSIT_REVIEW_RESOLVE` permissions, assigned to no one.
  - **Configuration** (worker only): `DEPOSIT_CREDITING_ENABLED=true` turns on the crediting loop (optional `DEPOSIT_CREDITING_BATCH`, 1–100, default 10). Enabling it credits nothing by itself.
  - **Endpoints:** behind the customer session guard, `GET /api/v1/deposits` and `GET /api/v1/deposits/{deposit_id}` (API §§19.6–19.7).
  - **Test:** `--test deposits` with the infrastructure PostgreSQL suite, `registration_http` (which includes the deposit HTTP cases), the unit tests, and the frontend tests in Actions (`deposits.test.mjs` and the deposit cases in `web.test.mjs`).
  - **Must stay disabled until approved:** see the deposit rows in [BLOCKERS.md](BLOCKERS.md): no `integrations.provider_networks` row, custody account, `CUSTOMER_CREDIT` activation, chain source, screening assignment or crediting worker until the owner, Finance, Compliance and Security record their approvals.
- **Local workstation environment:** Windows and Git Bash steps for starting, stopping and updating the local HTTPS stack are in [LOCAL-DEVELOPMENT.md](LOCAL-DEVELOPMENT.md). On 2026-11-27 it was brought up to `main` at `1386d1b` with migrations `202611260001` and `202611261401` and the ledger and wallet roles and grants (see [PROGRESS.md](PROGRESS.md)).
- **Release boundary:** CI success is not PR acceptance, production deployment, provider capability evidence, legal/regulatory approval or authorization for live financial execution.

## Owner-approved testing policy · 26 November 2026

The approved baseline is Test Strategy v1.1 in [07-TEST-STRATEGY.md](../07-TEST-STRATEGY.md), especially §§41 and 51–54. GitHub Actions is the primary platform for expensive/broad builds and test suites, PostgreSQL/API integration, authentication regressions, financial invariants, frontend builds and broad static analysis wherever feasible. Keep local checks minimal and targeted; use them for quick formatting, focused debugging/tests, manual UI or private/environment-specific acceptance, and do not repeat full local suites when Actions covers the same revision.

Claude, Codex and future engineering agents are responsible for monitoring CI on their own branches. Before reporting verification, confirm the repository, exact commit SHA, completed workflow, successful required jobs and absence of silently skipped mandatory checks. Inspect failure logs, diagnose and fix failures attributable to the change, then verify the corrected commit's run. Report actual results, skipped checks and any access limitation; inability to inspect CI is not evidence of success. Never expose production credentials, use production databases, or run live financial transfers in ordinary CI. The repository owner retains merge approval.

## Phase 3 authentication acceptance · PR #14

PR #14 is recorded as merged at `4fc5c034385ebe34d3b4c9f10594664b923ecd50`. GitHub Actions run [45810331511](https://github.com/Kenule-Africa/Daypay/actions/runs/45810331511) passed backend and frontend checks for this exact commit. IMP-P3-008, IMP-P3-009 and IMP-P3-012 are Completed — Engineering Accepted. This establishes automated CI acceptance only: it does not demonstrate live authentication configuration, PostgreSQL connectivity from the deployed services, HTTPS ingress/routing, approved admission policies, or real Resend staging delivery. IMP-P3-002 remains In testing pending that delivery and confirmation.

Next planned work is Claude's production account frontend and Codex's authentication environment activation. Keep those responsibilities separate: frontend implementation uses the approved real API/session contracts; Codex verifies live runtime configuration and connectivity without treating successful CI as live activation. Record actual deployment evidence and unresolved gates in [BLOCKERS.md](BLOCKERS.md).

## Verified evidence

- At baseline `d29fbfdea482c8ad7d3b4426a2440e0b6c95ccc3`, backend job `136317283655` and frontend job `136317283809` both succeeded. The backend run passed workspace formatting, locked Clippy/build/tests, disposable PostgreSQL, live HTTP/worker/outage and persistence checks. The frontend run passed npm install, lint, build, typecheck and Node tests.
- Registration and email-confirmation regressions passed, including required/malformed phones, email-only outbox intent, `CONTACT_VERIFIED` with unchanged phone verification, historical phone evidence and no session, wallet, transaction or KYC activation.
- `IMP-P3-002` remains In testing pending real staging delivery and confirmation. [Verification record](PROGRESS.md)

- The legal integration passed 28 Rust tests, including 21 on disposable PostgreSQL and an executable sandbox/production test. Formatting, locked Clippy, build and the applicable live smoke checks passed locally. See [current verification](PROGRESS.md).
- The preceding Phase 3 registration batch passed the locked build, all-target Clippy and 22 Rust tests. The live Windows smoke rerun passed all three applicable checks. Full commands, the earlier readiness failure and the platform skip are in [PROGRESS.md](PROGRESS.md).
- PR #9's merged implementation passed backend and frontend checks in Actions run [45587411312](https://github.com/Kenule-Africa/Daypay/actions/runs/45587411312); see the dated acceptance record in [PROGRESS.md](PROGRESS.md#2026-11-25-pr-9-engineering-acceptance-and-next-phase-3-cycle). Source review covered the two-process verifier boundary, release-bound login/session operations, database-backed status/expiry/revocation checks and the failure/concurrency integration cases.
- PR #11's merged logout/session-revocation implementation passed backend and frontend checks on final head `04ef4e62386de8747a1bb792723e4c04ebc515c5` in Actions run [45598725222](https://github.com/Kenule-Africa/Daypay/actions/runs/45598725222). PR #12's merged customer-profile/image implementation passed backend and frontend checks on final head `0a61dcb48f3161cceb6b1560f0b7700116a5be2c` in Actions runs [45629571933](https://github.com/Kenule-Africa/Daypay/actions/runs/45629571933) and [45630944319](https://github.com/Kenule-Africa/Daypay/actions/runs/45630944319). The complete acceptance and remaining-scope record is in [PROGRESS.md](PROGRESS.md).
- The earlier Phase 1 and 2 backend and frontend jobs passed on Ubuntu 24.04 at `02fda26`.
- Backend CI passed formatting, locked workspace Clippy, build, workspace tests, local environment/tracking checks, Compose PostgreSQL provisioning, API/worker health and outage tests, and the PostgreSQL persistence test suite.
- Frontend CI passed `npm ci`, lint, build, typecheck and Node tests.
- The lockfile consistency guard passed with the corrected `backend/Cargo.lock`.
- PR #7 added the provider-independent KYC interface and a local/test-only mock. No real-provider capability or production readiness was verified; see [PROGRESS.md](PROGRESS.md#2026-11-24--imp-p4-003-and-p4-004-engineering-acceptance).
- PR #8 added password verification only. The six-character minimum, production Argon2id/concurrency profile, screening-source approval, and hosted-login release approvals remain open; IMP-P3-005/006 themselves are engineering-accepted as recorded above. Dummy hashing is a timing mitigation, not proof of uniform timing; password rehashing is not implemented.
- The prior Phase 2 native PostgreSQL and restricted-role evidence remains in [PROGRESS.md](PROGRESS.md).

## Remaining implementation follow-ups

- Complete the authorized Cycle 2 assignments within the [TASKS.md](TASKS.md) ownership matrix. Keep the profile-image retention/secure-erasure, load/animated-image and upload-timeout evidence, and future storage decision as explicit follow-ups; the merged P3-010 acceptance and API §15 contract are recorded in [PROGRESS.md](PROGRESS.md).
- Deposit-address provisioning and customer ownership remain downstream of accepted authentication identity in IMP-P3-005/006, wallet-profile IMP-P6-004, deposit-address IMP-P6-007/008/009, and deposit-flow IMP-P9-001–004, with written provider-capability evidence required before live assignment.
- Verify customer isolation through authenticated registration, wallet, deposit and history flows under IMP-P3-001/005/006, IMP-P6-004, IMP-P9-001–004 and transaction-history IMP-P15-001–004.
- The email worker handles verification delivery. General provider operations, webhook handling, durable processing and status polling remain under IMP-P8-007/008–012/014; provider capability claims require written evidence.
- Further KYC verification work is on hold until the first account UI and internal transaction validation are complete and the owner authorizes resumption. This deferral does not waive KYC or other eligibility gates for financial services.
- Phase 0 approvals, security review, legal/compliance requirements, provider and partner approvals, production deployment and live financial execution remain release gates.

## Next actions

1. Confirm or amend the Phase 6 wallet policy defaults recorded in [DECISIONS.md](DECISIONS.md): wallet eligibility, automatic creation, RESTRICTED/SUSPENDED semantics, and the KYC and credit-activation gating for deposit addresses. PR #20 is merged, but merging did not confirm them. They must be settled before deposits are enabled.
2. Codex owns authentication environment activation. Verify and record live configuration/secrets custody, PostgreSQL connectivity and roles, HTTPS ingress/routing, approved admission policies and monitoring. Keep authentication disabled/fail-closed until applicable gates are cleared.
3. Keep IMP-P3-002 In testing until authorized real Resend staging delivery and confirmation are recorded. CI does not establish external delivery. Local token generation, redemption and HTTPS sign-in were exercised on the workstation with the [local outbox example](LOCAL-EMAIL-VERIFICATION.md) on 2026-11-26. That is not delivery evidence. The sign-in redirect and Windows startup fixes merged in PR #17. `next dev` still exposes request cookies by design of Next.js 15.5, so signed-in testing should use a production build. The owner browser walkthrough is pending: run it through `https://127.0.0.2:8443` as described in [LOCAL-DEVELOPMENT.md](LOCAL-DEVELOPMENT.md). See [PROGRESS.md](PROGRESS.md).
4. Keep PR #10 open and on hold. Do not resume KYC verification implementation until the first account UI and internal transaction validation are complete and the owner authorizes resumption.
5. Owner confirms the Phase 7 engineering defaults in [DECISIONS.md](DECISIONS.md) before any transfer activation. PR #23 is merged; this does not approve activation.
6. PR #30 is merged and the engineering task statuses are recorded. The owner and relevant teams must confirm or amend the Phase 9 defaults in [DECISIONS.md](DECISIONS.md) and decide the remaining [BLOCKERS.md](BLOCKERS.md): chain finality per network, screening policy, post-credit reorganization policy and how OnSwitch addresses can be provisioned.
7. Continue the approved financial-backend sequence, and record the assignment in [TASKS.md](TASKS.md) first.
   - Phase 7 internal transfers are merged and engineering accepted on the Phase 5 ledger and Phase 6 wallets. Activation remains blocked by the owner input below.
   - Phase 8 delivered the shared provider framework, webhook verification and OnSwitch read adapter; see [PROVIDER-CAPABILITIES.md](PROVIDER-CAPABILITIES.md#phase-8-handoff). Keep P8-013/014 blocked until the authorized sandbox acceptance workflow verifies each implemented operation. The address-provisioning adapter remains custody-blocked.
   - Owner actions for Phase 8:
     - confirm or amend the Phase 8 engineering defaults in [DECISIONS.md](DECISIONS.md);
     - dispatch "OnSwitch sandbox acceptance" with the verified sandbox key in the protected `onswitch-sandbox` environment, then record evidence for each implemented operation; the owner-reported `GET /asset` success was outside CI and does not establish a passing acceptance run;
     - obtain OnSwitch's written answers on custody and key access, idempotency, unknown-reference behaviour and status finality ([BLOCKERS.md](BLOCKERS.md)).
   - Before customer transfers can be enabled, Phase 7 needs owner input on:
     - the regulatory treatment of internal transfers (FRS §16.6);
     - the limit and eligibility rules, part of the held IMP-P4-006/007 work;
     - whether customers may send to themselves (FR-INT-007);
     - which recipient identifiers are in MVP scope (FRS §16.1);
     - the step-up verification method for transaction authorization (API §20).
   - Until then, transfers stay fail-closed: `NoApprovedPolicy` refuses them and no `CUSTOMER_TRANSFER` activation exists.
   - Maintain fail-closed financial eligibility and all provider, KYC, compliance and release gates.

The Cycle 2 assignments are complete: Codex's rate limiting (PR #13) and Claude's password recovery, username availability and email-verification work (PR #14). Claude's Phase 4 PR #10 remains on hold. Record the next assignments in [TASKS.md](TASKS.md). Preserve separate worktrees and migration/API coordination. The repository owner reviews and merges; this handoff grants no merge, deployment, provider or live-execution approval.
