# Roadmap task register

## DEC-062 · Autonomous financial execution, settlement and recovery · 17 December 2026

Claude, `feat/claude-dec-062-autonomous-financial-execution`, PR #58, from `main` at `929e47c`. Migration `202612190001` (new). Status: implemented, awaiting owner review. Verification: GitHub Actions on the final PR commit (recorded in PR #58). Not deployed. Findings, matrix and acceptance checklist: [AUTONOMOUS-EXECUTION.md](AUTONOMOUS-EXECUTION.md). Open: automated screening (BLOCKERS).

## DEC-061 · Deposit reliability, real-time wallet experience, Pay and webhook evidence · 16 December 2026

Claude, `feat/claude-dec-059-payment-confirmation`, PR #57 (owner assignments "External Deposit Reliability, Real-Time Wallet Experience and Transaction Interface Improvements", "Unified Wallet Actions and Seamless Payment Experience" and "PR #57 — Complete Outstanding Implementation and Final Verification", then "PR #57 — Final Independent Review Corrections"). Migrations: `202612180004`, `202612180005`, `202612180006` (new, undeployed). Scope delivered: exact amount reading and chain-first recording, independent discovery, history pause and operator recheck, operator chain inspection, alerts, real-time sync, deposit notices, encrypted webhook evidence with key tooling, asset pages and quick actions, the naira-first Pay flow with recipient management, receipt references and explorer links; review corrections: amount-first Pay sequence, server-enforced one-time recipients, the NIP session ID on bank receipts, sync catch-up on `ready`, Solana owner cursors with a configurable token-account refresh, environment-bound evidence with a redacted console view. Status: awaiting the final SHA's Actions run, then owner review. Not deployed.

## DEC-059 + DEC-060 · Payment confirmation and administrative alerts · 16 December 2026

Claude, `feat/claude-dec-059-payment-confirmation`, PR #57 (owner assignments "Financial reliability / payment confirmation", "Internal transfers and provider outage management" and "Admin notifications, operational alerts and weekly health reports"). Migrations: `202612180001`, `202612180002`, `202612180003` (all new, undeployed). Scope delivered: payment declarations and leased confirmation requests, issue reports, adaptive lookups, held on-ramps, operator rechecks/investigation/indicators, service notices tied to the emergency suspension, capability reporting from real activations, on-ramp confirmation UI, shareable receipts and lighter history filters (DEC-059); role-routed alerts with deduplication and recovery, the admin notification centre (bell, inbox, filters, read state), durable branded admin emails on the existing mailer, daily outstanding-action summary, weekly evidence-only health report, alert settings with audit (DEC-060). Not deployed.

## DEC-058 · Pricing, live readiness and branded loading · 16 December 2026

Claude, same branch and PR #56 (owner assignments "Final financial pricing, live transaction readiness and provider integration" and "Authentication redesign, branded loading experience and global UX refinement"). Migrations: amended undeployed `202612160002`, new `202612170001`. Scope delivered: fee-evidence handling and initiation verification, conversion developer fee (owner-confirmed mechanism), missing-rate reason, provider payout bands with history and freshness, quote display of fee estimate, limits and settlement, read-only admin pricing view, versioned pricing procedure, approved maximum for an estimated funding cost (§9; production stays FIXED), branded loading architecture, sign-in and registration redesign, docs and runbook. Not delivered: a console write path for pricing (needs an owner decision on the DBA-only boundary). Status: awaiting the final SHA's Actions run, then owner review. Not deployed.

## DEC-057 · Customer experience refinement · 16 December 2026

Claude owns the customer UI/UX and functional corrections on `feat/claude-customer-experience-refinement` (owner assignment, coordinator allocation DEC-057 and migration `202612160002`). Scope: quote failure diagnostics and admission, live quotes and expiry, the on-ramp funding screen, Cash Out layout, navigation, wallet home, History, notification pop-ups, PIN and password screens, manual KYC photos, the QR camera and the icon/border audit. Integration with DEC-056 (merged in PR #55): quotes reuse the shared client and pause, keep the provider deadline, separate subscription refusals, and run in their own worker lane; notification projection also has its own lane. Not in scope: DEC-056's polling loop, leases, revenue monitoring and migration `202612160001`, which are unchanged. Status: rebased onto `eab981d`, ready for owner review in PR #56 once the final revision's Actions run is green. Not deployed.

## Coordinator allocation · PR #55 and live quotes

- Codex owns DEC-056 and `202612160001` in PR #55, including provider errors and shared request pacing, corporate read leases and checkpoints, route completeness, grants, monitoring and upgrade checks.
- Claude owns DEC-057 and `202612160002` for the live quote lifecycle, expiration, bidirectional amount entry and customer experience. After #55 merges, rebase on accepted main, renumber the unpublished quote migration and decision, preserve the DEC-056 polling loop and use the [shared read controls](PROVIDER-CAPABILITIES.md#shared-read-controls--dec-056). Do not ship the older duplicate identifier or a second limiter.

## DEC-056 · Provider resilience and corporate finance · 16 December 2026

Codex owns `feat/codex-provider-resilience-revenue-monitoring` from accepted main `d1f5025334803eb1d561c574443f41c23cc935ba`. Scope covers read errors, FinOps scheduling, migration 202612160001 and grants, admin revenue API and UI, monitoring, upgrade and regression evidence. Require exact-head Actions including the existing-installation upgrade. Keep real collection acceptance separate.

## DEC-030 · Corporate revenue wallet verification · 15 December 2026

Codex owns the two revenue verification functions in forward migration 202612150001, financial payment regressions and related tracking on feat/codex-dec-030-revenue-wallet-verification. Preserve the existing registration, evidence, audit, freshness and recipient controls. No activation or corporate withdrawals.

## IMP-P9-001 · 14 December 2026 · [PR #49](https://github.com/Kenule-Africa/Daypay/pull/49)

Codex owns the wallet, provider, deposit, KYC, admin, customer, migration, grant, release and regression work on fix/onswitch-provider-wallet-execution. [Current runbook](ONSWITCH-WALLET-RECOVERY.md) Scope includes the ledger backing correction, display estimates, ordinary reviewer policy and first on-ramp acceptance.


## Current IMP-P9-001 correction

Codex owns the 13 December incident correction in the assigned `DeyPay-codex` worktree on `fix/onswitch-wallet-provisioning`. Scope covers the custody signer, provisioning migration and grants, account setup, production egress, regression tests and associated operating documents. Existing roadmap statuses and activation decisions continue to apply. [PR #48](https://github.com/Kenule-Africa/Daypay/pull/48).


[Document 08](../08-IMPLEMENTATION-PLAN.md) owns task definitions, sequence, phase deliverables and exit criteria. This register tracks its 220 task IDs. The section number on each phase locates the source. Phase 17 uses section references.

For backlog items, the roadmap task wording and phase objective describe the work. At selection, record the responsible owner, priority, related specification, dependencies, task-specific acceptance and test requirements in the active work record below. Use the status values in §37.3. Completed entries refer to dated verification in [PROGRESS.md](PROGRESS.md). Open decisions and external dependencies are in [DECISIONS.md](DECISIONS.md) and [BLOCKERS.md](BLOCKERS.md).

## Canonical status snapshot · 2026-12-03

Verified against the 220 task IDs in the roadmap on the merged `main` baseline `3cccf7af79af06421c5663e1ec9be38903d6c85f`, then updated on 2026-12-04 for branch `feat/deypay-complete-wallet-onswitch` (pending review): IMP-P10-001–012 and IMP-P15-001/003 Backlog → In review; IMP-P9-001/004 Blocked → In review. Updated 2026-12-09 for Batch 2 (`feat/deypay-payments-conversion`, PR #44, pending review): IMP-P11-001–010, IMP-P12-001–009, IMP-P13-001–010 and IMP-P14-001–014 Backlog → In review. Updated 2026-12-10 for Batch 4 (`feat/deypay-customer-experience`, PR #45, pending review): IMP-P15-002 and IMP-P15-004–010 Backlog → In review. Updated 2026-12-10 for Batch 5 (`feat/deypay-admin-operations`, pending review): IMP-P16-001–012 Backlog → In review.

| Status | Count |
|---|---:|
| Backlog | 29 |
| Blocked | 7 |
| Completed | 101 |
| Deferred — Post-MVP | 1 |
| In review | 81 |
| In testing | 1 |
| Ready | 0 |
| In progress | 0 |
| **Total** | **220** |

Phase 17 section statuses are tracked separately and are not included in the 220 task counts. IMP-P3-013 remains Backlog in the canonical table because the authorized status vocabulary has no `Deferred — Owner Decision` value; its owner-directed deferral is recorded below. Backlog must not be interpreted as authorization to begin that task.

The product owner authorized eligible Phase 2 foundation work in parallel on 2026-11-18. GitHub Actions commit `02fda26633b38946f1bb4d15d0ad86cee0a57656` completed the resolved lockfile, backend and frontend verification on 2026-11-18.

## Active work record

**Batch 3 — account security, email delivery and identity verification (Claude, `feat/deypay-customer-experience`, PR #45, with the Batch 4 corrections).**
- **Scope.** The owner's consolidated Batch 3 and Batch 4 assignment: remember-me sessions, password change, login activity and the security page; Brevo email delivery with delivery reports and security notifications; Didit identity verification (ID document, liveness, face match) with webhooks, reconciliation, manual review and the dashboard-first verification journey.
- **Files.** Migrations `202612090300_account_security.sql`, `202612090301_email_delivery.sql`, `202612090302_identity_verification.sql`; `infrastructure/postgres/compliance-{roles,grants}.psql`, `notification-mailer-worker-grants.psql`; `deypay-providers/src/{brevo,didit}`; `deypay-auth/src/{notifications,kyc}.rs`; `deypay-core/src/compliance/verification.rs`; `deypay-finops/src/webhooks/{email,didit}.rs`; the `kyc` worker lane; tests in `backend/tests/integration/cases/account_security.rs` and `backend/tests/financial/identity_verification.rs`; frontend security, sign-in and `/app/verification`.
- **Decisions.** DEC-040 to DEC-043 (DEC-043: one-time identity verification, owner decision 2026-12-10).
- **Acceptance corrections (2026-12-10).** KYC review can approve only evidence correlated with the verification's own session and workflow (DEC-042 §9); Brevo requests carry a stable idempotency key with a bounded retry window and duplicate answers are never acceptance (DEC-041 §6); one-time verification is documented and regression-tested (DEC-043).
- **Not activated.** No real email is sent and no Didit session is created: Brevo senders are unverified, Didit credentials and the webhook secret are not configured, and identity verification stays disabled until an administrator enables it (BLOCKERS).
- **Evidence.** [PROGRESS.md](PROGRESS.md).

**Batch 4 — customer experience, notifications, payment utilities and support (Claude, `feat/deypay-customer-experience`, PR #45).**
- **Scope.** The owner's Batch 4 assignment: activity search and filters, receipts, notifications (in-app and email templates), preferences, QR receive and scan, payment requests and links, support cases, and the matching web pages.
- **Files.** Migration `202612090200_customer_experience.sql` (range reserved from `202612090200`); `deypay-core/src/experience`, `deypay-shared/src/notifications`; the role `deypay_notification_mailer`; tests in `backend/tests/financial/withdrawals.rs`; frontend account pages and `frontend/lib/{experience,receipts}.ts`.
- **Decisions.** DEC-036 to DEC-039.
- **Email.** Delivered by the Batch 3 Brevo mailer through the claim/finish contract in DEC-036 (DEC-041), once senders and credentials are configured.
- **Evidence.** [PROGRESS.md](PROGRESS.md).

**Batch 2 — NGN payments, conversion and revenue (Claude, `feat/deypay-payments-conversion`, PR #44).**
- **Scope.** The owner's Batch 2 assignment: on-ramp, USDC↔USDT conversion, Cash Out (off-ramp), Pay Anyone, the bank directory, account verification and beneficiaries; pricing, developer-fee revenue and execution-cost recovery; webhooks, recovery and reconciliation; the matching web journeys; branded receipts, DeyPay logos and bank logos.
- **Decisions.** DEC-030 to DEC-035 (DEC-035: final lifecycle corrections, with settlement before completion, refunds, uncertain initiation and ambiguous receipts).
- **Not activated.** Nothing is activated, and corporate revenue collection is not live-verified.
- **Evidence.** [PROGRESS.md](PROGRESS.md).

Codex owns the cross-phase single-deployment refactor on `refactor/deypay-single-deployment`, based on accepted main at `28b6a65` including PR #39. The owner assigned the backend workspace, tests, packaging, deployment configuration, affected specifications and engineering records. Grant ownership covers moving both transaction-proof confirmation routines to Auth. Acceptance requires one backend image and public listener, process and credential isolation, preserved ledger/API/worker behavior, PostgreSQL 16/18 regression coverage and passing exact-revision CI. Existing roadmap IDs, statuses and activation gates continue to apply. [Runtime contract](RUNTIME.md)

For each phase, apply its exit criteria in Document 08, except for the repository owner's explicit scheduling exception recorded in §30. Record dated evidence for runtime behavior, unit and integration tests, applicable security controls and failure recovery. For financial work also verify ledger invariants, idempotency, concurrency and recovery. Identify the tested revision and environment, along with any gaps. Compilation alone cannot close a phase.

| Task | Owner / priority | Dependencies and requirement | Acceptance and verification |
|---|---|---|---|
| IMP-P1-002 | Backend engineering / P0 | Repository baseline, roadmap §§9–10, 14 | Cargo resolves the current workspace with its reviewed lockfile. |
| IMP-P1-003 | Backend engineering / P0 | IMP-P1-002; architecture §39 | Cargo metadata lists all six planned crates with API and worker binary targets. Format, lint and build/test the workspace and record the outcome. |
| IMP-P1-004 | Frontend engineering / P0 | Repository baseline, roadmap §14 | Build and start the Next.js app, check lint and types, and exercise the page over HTTP. See [PROGRESS.md](PROGRESS.md). |
| IMP-P1-005 / 006 | Infrastructure / P0 | Local database settings and PostgreSQL bootstrap, roadmap §14 | Start PostgreSQL with Compose and run the role, privilege and connection checks as the runtime login. |
| IMP-P1-007 / 008 / 009 | Backend engineering / P0 | Current workspace and PostgreSQL, roadmap §14 | Exercise configuration validation, inspect JSON logs for secret leakage, and verify API liveness and readiness with the database available and unavailable. |
| IMP-P1-010 / 011 / 012 | Engineering / P0 | Backend, frontend and development database, roadmap §14 | Run the workflow on GitHub and record the lint, formatting, build, unit and integration results. |

## Owner-approved execution schedule · 2026-11-25

This schedule cross-references existing phases, sections and task IDs only; it creates no task IDs or phases. Current status and owner-authorized assignments are stated explicitly below. Security verification is required during each applicable milestone, not deferred to Phase 18.

| Order | Existing roadmap scope | Dependency and milestone boundary | Security / release verification |
|---|---|---|---|
| 1 | Phase 3 customer-account backend: IMP-P3-001–013 | PR #14 merged to `main` at `4fc5c034385ebe34d3b4c9f10594664b923ecd50`; IMP-P3-008, P3-009 and P3-012 are Completed — Engineering Accepted on backend/frontend Actions run `45810331511`. IMP-P3-002 remains In testing pending real Resend staging delivery and confirmation; P3-003 remains Deferred — Post-MVP; P3-013 remains deferred by owner decision. | Actions acceptance verifies the exact merged commit only; live authentication remains blocked on production configuration, PostgreSQL connectivity, HTTPS routing and approved admission policies. Apply authentication and relevant IMP-P18 security checks during activation. |
| 2 | Early Phase 17 slice: IMP-P1-004; §30.1, §30.2, relevant §30.8 and §30.9 | After account APIs are ready: authentication screens, customer onboarding, dashboard shell and profile-management interfaces using the existing Next.js app and real APIs. This is not completion of Phase 17 and adds no task ID. | Verify session/cookie/CSRF behavior, authorization, privacy, input handling, loading/error states and real API integration during the slice. No mock product endpoints or invented financial data. |
| 3 | Phase 5–16 backend dependency chain: IMP-P5-001–017 → P6-001–010 → P7-001–010 → P8-001–014 → P9-001–010 and P10-001–012 → P11-001–010 → P12-001–009 and P13-001–010 → P14-001–014 → P15-001–010 → P16-001–012 | Follow the phase and task dependencies in Document 08; deposits and withdrawals follow the provider framework. IMP-P16-004 KYC review interface follows IMP-P4-009. | Apply relevant authorization, security, provider, concurrency, ledger and reconciliation checks from IMP-P18-001–008 and IMP-P18-012/013 as each capability is developed. |
| 4 | Internal transaction validation: IMP-P14-014 and applicable IMP-P18-002–008, IMP-P18-012/013 criteria | After the real transaction implementation is in place, test that same implementation under isolated conditions and authorized provider test environments. No substitute transaction engine or throwaway infrastructure. | Verify ledger invariants, idempotency, customer isolation, failure/recovery, reconciliation and fail-closed authorization before resuming deferred KYC implementation. |
| 5 | Resume Phase 4: IMP-P4-005–010; then dependent IMP-P16-004 | After internal transaction validation and additional owner authorization, complete applicable KYC verification, audit, review and provider work before live financial activation. IMP-P4-001–004 remain accepted; PR #10 code and existing task statuses remain unchanged until separately reviewed. | Keep live financial activity fail-closed on missing KYC, eligibility, restriction or policy evidence. Apply KYC and access-control security checks during implementation. |
| 6 | External release: remaining IMP-P18-001–013 and IMP-P19-001–012, plus applicable Phase 0 approvals | Close the cumulative security/quality exit criteria and production preparation only after implementation, internal validation and required KYC work. | Obtain applicable legal, regulatory, Compliance, provider, partner, operational and reconciliation approvals before live customer financial services. |

## Parallel assignments

Current implementation assignments are listed here. Assignment status is separate from the canonical roadmap task status; completed assignments and their acceptance evidence are recorded in [PROGRESS.md](PROGRESS.md).

| Agent | Task | Branch | Owned modules/files | Dependencies | Status | PR / acceptance evidence |
|---|---|---|---|---|---|---|
| Grok | Batch 6 production infrastructure and the Batch 5 acceptance corrections | `feat/grok-production-deployment` | `infrastructure/production/`, `scripts/production*.sh`, `scripts/production-deploy.mjs`, `scripts/production-stack-ci.sh`, `.github/workflows/production-deploy.yml`, the production job in `phase-one.yml`, `docs/deployment/HARMONWEB-PRODUCTION.md`, migration `202612110001` | Merged application through Batch 5; the HarmonWeb host is not contacted from CI | In review | Pull request 47. Implemented and tested: all six required CI jobs passed at `feeed5b` (runs 49023028835 and 49023032920). Not merged and not deployed. Live activation remains in BLOCKERS.md. |
| Codex | IMP-P3-012 Authentication Rate Limiting | `feat/codex-imp-p3-012-auth-rate-limiting` | Implemented and merged in PR #14 at `4fc5c034385ebe34d3b4c9f10594664b923ecd50`. The assigned rate-limiting feature is engineering-accepted from the successful backend/frontend Actions run `45810331511`. Codex's next responsibility is authentication environment activation, subject to the blockers in [BLOCKERS.md](BLOCKERS.md); do not treat CI as live activation evidence. | Accepted identity/authentication interfaces; production deployment configuration, database connectivity, HTTPS routing and approved admission policies | Completed — Engineering Accepted; activation follow-up remains | PR #14 merged; exact-commit backend and frontend checks passed. Live environment and policy evidence remain outstanding. |
| Claude | IMP-P3-008 Password Recovery | `feat/claude-imp-p3-002-008-009-auth-completion` | Implemented and merged in PR #14 at `4fc5c034385ebe34d3b4c9f10594664b923ecd50`; backend and frontend Actions run `45810331511` passed for the exact merged commit. | IMP-P3-001/004/005/006; existing email delivery; IMP-P3-012 shared rate-limit interface; applicable API/security criteria | Completed — Engineering Accepted | PR #14 merged; deployment configuration and live service activation are separate gates. |
| Claude | IMP-P3-009 Username Availability endpoint | `feat/claude-imp-p3-002-008-009-auth-completion` | Implemented and merged in PR #14 at `4fc5c034385ebe34d3b4c9f10594664b923ecd50`; backend and frontend Actions run `45810331511` passed for the exact merged commit. Preserves prior uniqueness controls and uses the shared authentication rate-limit interface. | Accepted uniqueness implementation; API §16; IMP-P3-012 shared interface; approved username-enumeration policy | Completed — Engineering Accepted | PR #14 merged; backend/frontend CI does not establish live deployment or policy activation. |
| Claude | IMP-P3-002 Email Verification acceptance testing | `feat/claude-imp-p3-002-008-009-auth-completion` | Code and automated checks remain accepted as previously recorded. Real Resend staging delivery and confirmation are still outstanding; keep the canonical task In testing until actual authorized staging evidence is recorded. Do not substitute a mock delivery or claim external delivery from CI. | Existing verification implementation; approved staging origin and Resend configuration; authorized test recipient | In testing — staging acceptance pending | Record delivery and confirmation evidence in PROGRESS when performed; deployment and provider gates remain in [BLOCKERS.md](BLOCKERS.md). |
| Claude | IMP-P4-005 KYC API Endpoints | `feat/claude-imp-p4-005-007-kyc-controls` | Workspace: `DeyPay-claude`. PR implementation uses a `CustomerAuthenticator` port and server-derived identity; the current API binary has no trusted authenticator and KYC routes fail closed. It includes the IMP-P4-002 PostgreSQL follow-up. Further KYC verification implementation is held by owner decision. Preserve PR gaps; do not assume approved submission/document requirements. No login/session implementation. | Trusted P3-005/006 identity for any future operational API; PR10 KYC persistence and reviewed permissions; approved submission requirements and applicable compliance policy before resumption | On Hold — Owner-Directed | Draft, open and unmerged PR [#10](https://github.com/Kenule-Africa/Daypay/pull/10), head `a5ff8c3e1474f7bde4c4c06089cf10682f98c7cb`; backend/frontend CI passed in runs 45559944177 and 45559952380. Not accepted. |
| Claude | IMP-P4-006 Customer Restriction Engine | `feat/claude-imp-p4-005-007-kyc-controls` | Workspace: `DeyPay-claude`. PR contains fail-closed restriction and central authorization foundations. No financial operation is wired or activated. Preserve code and defer further work under the owner-directed hold. | IMP-P4-001–002; approved eligibility/restriction rules before any operational use; financial work must remain blocked unless eligibility is verified | On Hold — Owner-Directed | Same draft, open and unmerged PR [#10](https://github.com/Kenule-Africa/Daypay/pull/10), head `a5ff8c3e1474f7bde4c4c06089cf10682f98c7cb`; CI passed. Not accepted. |
| Claude | IMP-P4-007 Transaction Limit Foundation | `feat/claude-imp-p4-005-007-kyc-controls` | Workspace: `DeyPay-claude`. PR contains exact-money and limit-usage decision foundations; no thresholds are configured, usage is not persisted/consumed, and no financial operation calls them. Preserve code and defer further work under the owner-directed hold. | Approved limit thresholds, scopes/windows and eligibility requirements; coordinated implementation with IMP-P4-006 and transaction acceptance flows | On Hold — Owner-Directed | Same draft, open and unmerged PR [#10](https://github.com/Kenule-Africa/Daypay/pull/10), head `a5ff8c3e1474f7bde4c4c06089cf10682f98c7cb`; CI passed. Not accepted. |
| Codex (continued from Claude) | IMP-P7-001–010 Internal Transfers | `feat/claude-phase7-internal-transfers` | Workspace: `DeyPay-claude`. Migrations `202611271601` and `202611271602`; `payments-roles.psql` and `payments-grants.psql` (allowlist entries in `ledger-grants.psql` and `wallet-grants.psql`); `deypay-application`, `deypay-infrastructure` and `deypay-api` `src/transfers.rs`; transfer tests; frontend `/app/payments`. | Merged Phase 5 ledger and Phase 6 wallets; the approvals in [BLOCKERS.md](BLOCKERS.md) before activation | Completed — Engineering Accepted | [PR #23](https://github.com/Kenule-Africa/Daypay/pull/23) merged at `2f0cdfd`; final head `93ce054` passed Actions runs 46260639005 and 46260644209. Assignment complete; CI evidence in [PROGRESS.md](PROGRESS.md) |
| Claude | IMP-P8-001–014 Provider Integration Framework and OnSwitch adapter | `feat/phase8-onswitch-integration` (owner-specified branch name) | Workspace: `DeyPay-claude`. Migration `202612010001_provider_framework.sql`; `provider-roles.psql` and `provider-grants.psql`; `deypay-domain/src/provider.rs`; `deypay-application/src/providers.rs`; `deypay-infrastructure/src/provider_http.rs`, `onswitch.rs` and `providers.rs`; `deypay-api/src/provider_webhooks.rs` and `src/bin/deypay-provider-webhooks.rs`; worker wiring; provider tests; `.github/workflows/onswitch-sandbox.yml`; failure annotations in `phase-one.yml`. | Merged Phases 5–7; official OnSwitch documentation; a passing sandbox acceptance run for P8-013 and evidence for each implemented P8-014 operation; approved custody infrastructure before wallet creation | Merged to `main`; P8-001–012 Completed, P8-013/014 Blocked | [PR #27](https://github.com/Kenule-Africa/Daypay/pull/27); evidence in [PROGRESS.md](PROGRESS.md) |
| Claude | IMP-P9-001–010 Stablecoin Deposits (full-stack) | `feat/phase9-stablecoin-deposits` (owner-specified branch name) | Workspace: `DeyPay-claude`. Migration `202612021001_stablecoin_deposits.sql`; `deposit-roles.psql` and `deposit-grants.psql` (allowlist entries in `ledger-grants.psql`, `wallet-grants.psql`, `payments-grants.psql`, `provider-grants.psql`); `deypay-domain/src/deposit.rs`; `deypay-application/src/deposits.rs`; `deypay-infrastructure/src/deposits.rs` and the receive normalization in `onswitch.rs`; `deypay-api/src/deposits.rs`; worker wiring; deposit tests; frontend `/app/deposits`; CI test annotations. | Merged Phases 5–8 and secure custody foundation (PR #29). PR #30 is merged; remaining production gates are provider address provisioning, approved chain finality and screening, missed-webhook recovery and all activation approvals ([BLOCKERS.md](BLOCKERS.md)) | Merged to `main`; P9-002/003/006/007/008/010 Completed, P9-001/004/005/009 Blocked; nothing activated | [PR #30](https://github.com/Kenule-Africa/Daypay/pull/30); evidence in [PROGRESS.md](PROGRESS.md) |
| Claude | Complete wallet functionality and OnSwitch end-to-end integration (owner assignment 2026-12-03): IMP-P10-001–012, IMP-P9-001/004, IMP-P15-001/003, the spending-guard blocker and custody AES-256-GCM | `feat/deypay-complete-wallet-onswitch` (owner-specified branch name) | Workspace: `DeyPay-claude`. Migrations `202612040001_wallet_provisioning_custody.sql` and `202612040002_stablecoin_withdrawals.sql`; `withdrawal-roles.psql`, `withdrawal-grants.psql`, `stablecoin-registry.psql` and allowlist entries in the ledger, wallet, provider, payments, deposit and custody grant scripts; `deypay-custody` (AES-256-GCM envelope, software KEK protector, OnSwitch wallet client, provisioning); withdrawal and chain modules in application, infrastructure, API and worker; frontend withdraw, withdrawal and activity pages and token icons; [WALLET-OPERATIONS.md](WALLET-OPERATIONS.md). | Merged Phases 5–9, custody foundation and runtime consolidation | In review | PR to `main` pending owner review; CI evidence in [PROGRESS.md](PROGRESS.md) |
| Claude | Secure custody foundation (owner-directed 2026-12-02; no roadmap task ID; relates to IMP-P0-005, IMP-P10-005/007 and IMP-P18-010/011) | `feat/deypay-secure-custody` (owner-specified branch name) | Workspace: `DeyPay-claude`. Migration `202612020001_secure_custody.sql`; `custody-roles.psql` and `custody-grants.psql` (allowlist entries in `ledger-grants.psql` and `wallet-grants.psql`); `deypay-domain/src/custody.rs`; new crate `deypay-custody` with the `deypay-custody-signer` binary and its tests; custody steps in `phase-one.yml`; [CUSTODY.md](CUSTODY.md). | Merged Phases 5–8. Before any activation: an owner-selected KMS/HSM protector, verified chain transaction builders and OnSwitch key-format and custody-responsibility evidence ([BLOCKERS.md](BLOCKERS.md)) | Merged and engineering accepted; nothing activated | [PR #29](https://github.com/Kenule-Africa/Daypay/pull/29); CUS-REV-001 remediated; final CI passed; evidence in [PROGRESS.md](PROGRESS.md) |

The canonical roadmap statuses are separate from assignment status. IMP-P3-007/011 are Completed — Engineering Accepted through merged PR #11; IMP-P3-010 through merged PR #12; and IMP-P3-008/009/012 through merged PR #14. IMP-P3-002 remains In testing until real Resend staging delivery and confirmation are evidenced. Phase 7 internal transfers are Completed — Engineering Accepted through merged PR #23. Phase 8 PR #27 is merged: IMP-P8-001–012 are Completed, while P8-013 and P8-014 remain Blocked pending recorded sandbox evidence for the implemented operations; the owner-reported `GET /asset` success is not a passing acceptance run. Phase 9 PR #30 is merged: IMP-P9-002/003/006/007/008/010 are Completed, while P9-001/004/005/009 remain Blocked for absent provider-address, chain-finality, screening and recovery-polling capabilities. PR #29's secure-custody review remediation is accepted, but no custody or signing capability is activated. PR and CI evidence and remaining gates are in [PROGRESS.md](PROGRESS.md) and [BLOCKERS.md](BLOCKERS.md). Codex's authentication environment activation remains outstanding. IMP-P3-013 remains owner-deferred but uses Backlog in the canonical table because no matching authorized status exists; P3-003 remains Deferred — Post-MVP. IMP-P4-005/006/007 remain on owner hold while PR #10 is open, draft and unmerged.

## Shared-file ownership and integration plan

This plan governed the Cycle 2 parallel work, which ended when PR #13 and PR #14 merged. It is kept for reference; record a new plan before the next parallel cycle starts.

The agents work in parallel only within these boundaries. A file has one primary editor for this cycle; requests to change another owner's file must be coordinated before editing. Branches are owner-created from the verified `main` SHA above.

| Shared area | Primary editor | Boundary during parallel work |
|---|---|---|
| `backend/crates/deypay-api/src/main.rs` | Claude | Wire only Claude-owned recovery and username routes. Codex provides the stable rate-limit interface and must coordinate before any router/middleware edit. |
| `backend/crates/deypay-api/src/lib.rs` | Claude | Export Claude-owned recovery and username modules. Codex does not edit without prior coordination. |
| `backend/crates/deypay-api/Cargo.toml` | Codex | Own dependencies required by the shared rate-limit implementation; Claude coordinates any additional dependency changes before editing. |
| `backend/crates/deypay-application/src/lib.rs` | Codex | Own exports for the shared rate-limit interface. Claude coordinates recovery/username exports if they must be added to this same crate root. |
| `backend/crates/deypay-infrastructure/src/lib.rs` | Codex | Own rate-limit adapter exports and implementation wiring. Claude does not edit without prior coordination. |
| Shared PostgreSQL identity/authentication tables | Codex for any rate-limit schema change; Claude for any recovery-token schema change | Keep rate-limit and recovery records in separate task-owned schema changes if persistence is required. Do not alter username uniqueness or accepted session/account columns. Coordinate any shared-table change before implementation. |
| Migration filenames and global ordering | Coordinator-reserved, one unique forward-only migration per owner | Reserve unique identifiers/order before creation. Codex owns rate-limit migration contents; Claude owns any recovery migration contents. Never edit merged migrations or reuse identifiers. |
| Common session middleware and authenticated-principal contract | Codex | Rate-limit work may provide a shared integration interface but must not silently change the accepted identity/session trust boundary. Claude consumes accepted auth interfaces and does not modify their internals. |
| Shared Rust integration-test fixtures | Codex for rate-limit fixtures | Claude adds endpoint-specific tests and uses existing fixture APIs; coordinate and serialize any shared fixture change before editing. |

Integration order: both Cycle 2 branches start from accepted `main` `142dd04b3434327219e9a1c86603987aee3f798a` in separate worktrees. Their refs were not present in the verified GitHub branch listing; owner publication is still required. Codex first documents and implements the shared rate-limit interface and submits its draft PR. Claude may progress independently on P3-002 staging acceptance and isolated recovery/username modules, but dependent endpoints must consume the agreed interface. Integrate the rate-limit PR before completing and accepting the dependent endpoint PR; reconcile shared wiring and rerun tests. Claude's worktree must remain distinct from the held PR #10 checkout. Neither agent overwrites another's files; no merge or acceptance is implied by this schedule.

Additional coordination boundaries:

- Codex owns only the shared authentication rate-limiting scope and interface. It must not implement recovery/username business endpoints or modify profile, MFA, KYC or financial behavior.
- Claude must not modify rate-limiting implementation/interface internals, accepted verifier/session behavior, PR #10 or its suspended KYC branch, account eligibility policy, or financial operations. Recovery and username routes must consume the Codex-owned interface.
- Any overlapping router, crate-root, manifest, migration or shared-fixture edit requires prior coordination; no agent may assume the other will reconcile an unannounced change. Neither agent may introduce unapproved rate-limit, recovery or username policy.
- `AGENTS.md`, this task register, [HANDOFF.md](HANDOFF.md), progress evidence and decision/blocker records are Copilot-coordinator-owned. Implementation agents do not update tracker records unless specifically requested and approved.
- Parallel SQLx/PostgreSQL tests must use existing disposable test patterns. Each worktree should use its own environment file and isolated test database selection; do not start or modify permanent database services.

## Phase 0 · REQUIREMENTS AND ARCHITECTURE BASELINE (§13)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P0-001 | Review all eight core documents. | Completed |
| IMP-P0-002 | Resolve inconsistent document numbering and cross-references. | Completed |
| IMP-P0-003 | Confirm MVP scope. | In review |
| IMP-P0-004 | Confirm the Model B NGN approach. | In review |
| IMP-P0-005 | Review the custody model. | Completed |
| IMP-P0-006 | Confirm financial ledger posting rules. | Completed |
| IMP-P0-007 | Review API contracts. | Completed |
| IMP-P0-008 | Create the provider capability register. | Completed |
| IMP-P0-009 | Identify legal and regulatory dependencies. | Completed |
| IMP-P0-010 | Approve implementation priorities. | Completed |

IMP-P0-006 is supported by the owner-approved permanent ledger decisions recorded 2026-11-26 in [DECISIONS.md](DECISIONS.md). IMP-P0-010 is supported by the owner-approved delivery order recorded 2026-11-25 in [DECISIONS.md](DECISIONS.md) and the existing execution schedule above. These approvals do not constitute production, legal or compliance approval.

## Phase 1 · PROJECT FOUNDATION AND INFRASTRUCTURE (§14)

The [acceptance results](PROGRESS.md#phase-1-acceptance-at-8ec19a1) give the prior verdict and evidence source for each ID. Commit `02fda26633b38946f1bb4d15d0ad86cee0a57656` passed the successful backend and frontend Actions run linked in [PROGRESS.md](PROGRESS.md).

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P1-001 | Initialize repository. | Completed |
| IMP-P1-002 | Create Rust workspace. | Completed |
| IMP-P1-003 | Create backend crates. | Completed |
| IMP-P1-004 | Initialize Next.js frontend. | Completed |
| IMP-P1-005 | Configure PostgreSQL. | Completed |
| IMP-P1-006 | Configure Docker development services. | Completed |
| IMP-P1-007 | Implement application configuration. | Completed |
| IMP-P1-008 | Implement structured logging. | Completed |
| IMP-P1-009 | Create health endpoints. | Completed |
| IMP-P1-010 | Establish CI pipeline. | Completed |
| IMP-P1-011 | Configure linting and formatting. | Completed |
| IMP-P1-012 | Create initial integration test infrastructure. | Completed |

## Phase 2 · DATABASE AND DOMAIN FOUNDATIONS (§15)

Backend engineering owns these P0 foundations. Task 001 supplies ordered migrations. Tasks 002–004 establish identity and KYC, 005–007 add the asset, wallet and transaction relationships, and 008–011 add provider, event and audit persistence. Task 012 uses those structures through application-owned contracts. Acceptance requires PostgreSQL constraints, role checks, migration replay and Rust adapter tests. See [Phase 2 evidence](PROGRESS.md#phase-2--persistence-verification).

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P2-001 | Create database migration framework. | Completed |
| IMP-P2-002 | Implement customer identity tables. | Completed |
| IMP-P2-003 | Implement authentication tables. | Completed |
| IMP-P2-004 | Implement KYC tables. | Completed |
| IMP-P2-005 | Implement asset registry. | Completed |
| IMP-P2-006 | Implement wallet profiles. | Completed |
| IMP-P2-007 | Implement transaction records. | Completed |
| IMP-P2-008 | Implement provider operation records. | Completed |
| IMP-P2-009 | Implement webhook inbox. | Completed |
| IMP-P2-010 | Implement outbox and durable jobs. | Completed |
| IMP-P2-011 | Implement audit tables. | Completed |
| IMP-P2-012 | Implement repository interfaces. | Completed |

## Phase 3 · AUTHENTICATION AND CUSTOMER IDENTITY (§16)

`IMP-P3-004` is Completed — Engineering Accepted. PR [#8](https://github.com/Kenule-Africa/Daypay/pull/8) merged into `main` at `37391e381b9bbf63a345e029800c03be3ad071cd`; backend and frontend CI passed in run [45506566567](https://github.com/Kenule-Africa/Daypay/actions/runs/45506566567) for implementation commit `678f4fbde0b99bde30192f3f3475b48f56571b45`. This acceptance does not approve production authentication. See [PROGRESS.md](PROGRESS.md#2026-11-24--imp-p3-004-engineering-acceptance).

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P3-001 | Registration. | Completed |
| IMP-P3-002 | Email verification. | In testing |
| IMP-P3-003 | Phone verification. | Deferred — Post-MVP |
| IMP-P3-004 | Password hashing. | Completed |
| IMP-P3-005 | Login. | Completed |
| IMP-P3-006 | Session management. | Completed |
| IMP-P3-007 | Logout. | Completed |
| IMP-P3-008 | Password recovery. | Completed |
| IMP-P3-009 | Username uniqueness. | Completed |
| IMP-P3-010 | Customer profile. | Completed |
| IMP-P3-011 | Session revocation. | Completed |
| IMP-P3-012 | Authentication rate limiting. | Completed |
| IMP-P3-013 | MFA and step-up authentication foundations. | Backlog |

IMP-P3-005/006 are Completed — Engineering Accepted from merged PR #9 at `502ac2dca4d99a684fbf158ca07349a81eaf5a27`; hosted backend/frontend CI passed in run `45587411312`. IMP-P3-007/011 are Completed — Engineering Accepted from merged PR #11; final implementation head `04ef4e62386de8747a1bb792723e4c04ebc515c5` passed backend/frontend Actions run `45598725222`. IMP-P3-010 is Completed — Engineering Accepted from merged PR #12; final head `0a61dcb48f3161cceb6b1560f0b7700116a5be2c` passed backend/frontend Actions runs `45629571933` and `45630944319`. Evidence and scope follow-ups are recorded in [PROGRESS.md](PROGRESS.md). These acceptances do not approve production activation. Claude's PR #10 remains on hold and its code is unmerged.

Cycle 2 assigns Claude IMP-P3-008 Password Recovery, the remaining IMP-P3-009 Username Availability endpoint, and IMP-P3-002 email-verification acceptance testing on `feat/claude-imp-p3-002-008-009-auth-completion`. Codex owns IMP-P3-012 Authentication Rate Limiting on `feat/codex-imp-p3-012-auth-rate-limiting`; Claude must consume Codex's shared interface. The assigned branch refs were not present in the verified GitHub branch listing, so branch publication and implementation are not claimed. P3-009 remains In testing until the endpoint and outstanding policy/acceptance evidence are resolved. P3-002 remains In testing until real staging delivery and confirmation are recorded. P3-003 remains Deferred — Post-MVP; P3-013 is Deferred — Owner Decision, with no MFA implementation assigned. No frontend, KYC-verification or financial implementation is assigned in this cycle.

PR #12 implemented and documented the approved profile-image extension under API §15 using private PostgreSQL storage, authenticated ownership, image normalization, transactional consistency and cleanup. It adds no task ID or duplicate frontend task. Preserve the separately recorded follow-ups for image retention/secure erasure, load/animated-image and upload-timeout evidence, and any future storage decision; these do not erase the merged acceptance.

## Phase 4 · KYC AND COMPLIANCE FOUNDATIONS (§17)

`IMP-P4-001` is Completed and engineering-accepted. PR [#5](https://github.com/Kenule-Africa/Daypay/pull/5) merged to `main` at `26d5023a02f0ed55fe3c95f1fb2b61394dd99c3f`; backend and frontend CI passed in run [45467027795](https://github.com/Kenule-Africa/Daypay/actions/runs/45467027795). `IMP-P4-002` is Completed — Engineering Accepted. Claude implemented it on the assigned branch; PR [#6](https://github.com/Kenule-Africa/Daypay/pull/6) merged at `d22181cc5bad7f46a87330ac25d8389ac1631d18` after backend and frontend checks passed on final implementation commit `96aa8e5deb1c95b3ff3500e406a81cdd54157576` in run [45487110380](https://github.com/Kenule-Africa/Daypay/actions/runs/45487110380). `IMP-P4-003` and `IMP-P4-004` are Completed — Engineering Accepted; Claude's PR [#7](https://github.com/Kenule-Africa/Daypay/pull/7) merged at `b1b9e2b4879f9b8603df29437ee67eb5ca44df23`, with backend/frontend CI passing on final commit `2f61d79b3206edb397fa6ad0d00d4b0076d43c97` in run [45499292388](https://github.com/Kenule-Africa/Daypay/actions/runs/45499292388). These are engineering acceptances, not production approvals; Phase 4 is not complete. See [PROGRESS.md](PROGRESS.md#2026-11-24--imp-p4-003-and-p4-004-engineering-acceptance), and the open dependencies in [DECISIONS.md](DECISIONS.md) and [BLOCKERS.md](BLOCKERS.md).

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P4-001 | KYC state machine. | Completed |
| IMP-P4-002 | KYC application service. | Completed |
| IMP-P4-003 | KYC provider interface. | Completed |
| IMP-P4-004 | Mock KYC adapter. | Completed |
| IMP-P4-005 | KYC API endpoints. | Blocked |
| IMP-P4-006 | Customer restriction engine. | Blocked |
| IMP-P4-007 | Transaction limit foundation. | Blocked |
| IMP-P4-008 | Compliance audit events. | Backlog |
| IMP-P4-009 | KYC review workflow. | Backlog |
| IMP-P4-010 | KYC provider integration after confirmation. | Backlog |

IMP-P4-005–007 are Blocked by the repository owner's explicit hold on further KYC verification implementation. Their tested code remains only in open, unmerged draft PR #10. IMP-P4-008–010 remain Backlog and unassigned. IMP-P4-001–004 retain their accepted statuses; Phase 4 is not complete. The hold does not cancel KYC requirements or authorize financial operations.

## Phase 5 · FINANCIAL LEDGER IMPLEMENTATION (§18)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P5-001 | Define exact-money types. | Completed |
| IMP-P5-002 | Define asset identifiers and precision rules. | Completed |
| IMP-P5-003 | Implement ledger accounts. | Completed |
| IMP-P5-004 | Implement journal headers. | Completed |
| IMP-P5-005 | Implement journal entries. | Completed |
| IMP-P5-006 | Implement balanced journal validation. | Completed |
| IMP-P5-007 | Implement posting service. | Completed |
| IMP-P5-008 | Implement customer available accounts. | Completed |
| IMP-P5-009 | Implement customer reserved accounts. | Completed |
| IMP-P5-010 | Implement reservations. | Completed |
| IMP-P5-011 | Implement reservation release. | Completed |
| IMP-P5-012 | Implement balance projections. | Completed |
| IMP-P5-013 | Implement accounting event idempotency. | Completed |
| IMP-P5-014 | Implement compensating journals. | Completed |
| IMP-P5-015 | Implement reconciliation foundations. | Completed |
| IMP-P5-016 | Implement concurrency controls. | Completed |
| IMP-P5-017 | Implement financial invariant tests. | Completed |

IMP-P5-001–017 are Completed — Engineering Accepted: PR #18 (Claude, `feat/claude-phase5-financial-ledger`, including its independent-review remediation in [PHASE5-LEDGER-SECURITY-REVIEW.md](PHASE5-LEDGER-SECURITY-REVIEW.md)) merged to `main` at `5ddb1c1`, and GitHub Actions run [45905299130](https://github.com/Kenule-Africa/Daypay/actions/runs/45905299130) passed on that merge commit. The ledger is persisted by migration `202611260001_financial_ledger.sql` with grants in `infrastructure/postgres/ledger-roles.psql` and `ledger-grants.psql`; the PostgreSQL suite is `backend/crates/deypay-infrastructure/tests/ledger.rs`. Engineering acceptance is not production activation: customer movements stay refused until capability activations, operator bindings and authenticated provider evidence exist, and the Finance, Legal, custody and provider gates in [BLOCKERS.md](BLOCKERS.md) remain open.

## Phase 6 · WALLET AND ASSET MANAGEMENT (§19)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P6-001 | Asset registry. | Completed |
| IMP-P6-002 | Network registry. | Completed |
| IMP-P6-003 | Token contract registry. | Completed |
| IMP-P6-004 | Customer wallet profiles. | Completed |
| IMP-P6-005 | Wallet status management. | Completed |
| IMP-P6-006 | Wallet balance APIs. | Completed |
| IMP-P6-007 | Deposit address domain model. | Completed |
| IMP-P6-008 | Provider address provisioning interface. | Completed |
| IMP-P6-009 | Wallet restrictions. | Completed |
| IMP-P6-010 | Wallet tests. | Completed |

IMP-P6-001–010 are Completed — Engineering Accepted: PR #20 (Claude, `feat/claude-phase6-wallet-asset-management`, including its independent-review remediation in [PHASE6-WALLET-REVIEW.md](PHASE6-WALLET-REVIEW.md)) merged to `main` at `1386d1b`, and GitHub Actions push run [45935622358](https://github.com/Kenule-Africa/Daypay/actions/runs/45935622358) passed backend and frontend on that merge commit. Migration `202611261401_wallet_asset_management.sql` extends the Phase 2 wallet tables and the existing provider capability register; grants are in `infrastructure/postgres/wallet-roles.psql` and `wallet-grants.psql`; tests are `backend/crates/deypay-infrastructure/tests/wallets.rs`, `backend/crates/deypay-api/tests/cases/wallet_http.rs` and the frontend wallet tests. USDC and USDT wallet profiles, ledger-backed balances, status management, restrictions, and the wallet APIs and pages are functional. IMP-P6-007/008 deliver the deposit-address model, the durable provisioning state machine and the provider-independent `DepositAddressProvider` port only: no provider adapter exists; no network, token contract or provider capability is enabled; and external address provisioning remains Blocked under [BLOCKERS.md](BLOCKERS.md) until Nuvion (or another approved provider) capabilities are verified and approved. No deposit, transfer or withdrawal is enabled. Provisioning revalidates eligibility before submission, and provider precedence is deterministic and restriction-first. Migration `202611261401` is now merged and immutable; any further wallet change needs a new forward-only migration. The Phase 6 wallet policy defaults remain pending owner confirmation ([BLOCKERS.md](BLOCKERS.md)). Engineering acceptance is not activation.

## Phase 7 · INTERNAL TRANSFERS (§20)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P7-001 | Recipient resolution. | Completed |
| IMP-P7-002 | Username lookup controls. | Completed |
| IMP-P7-003 | Transfer request validation. | Completed |
| IMP-P7-004 | Customer eligibility checks. | Completed |
| IMP-P7-005 | Balance validation. | Completed |
| IMP-P7-006 | Transfer authorization. | Completed |
| IMP-P7-007 | Atomic ledger posting. | Completed |
| IMP-P7-008 | Idempotency. | Completed |
| IMP-P7-009 | Transaction history integration. | Completed |
| IMP-P7-010 | Transfer tests. | Completed |

IMP-P7-001–010 are Completed — Engineering Accepted through merged [PR #23](https://github.com/Kenule-Africa/Daypay/pull/23) (merge commit `2f0cdfd1606062dc07b9fd03c11625efca357d19`; final head `93ce054ed3b7a912b9ca4423c60c85fa00f83a0c`). Backend and frontend Actions passed on the final head (runs [46260639005](https://github.com/Kenule-Africa/Daypay/actions/runs/46260639005) and [46260644209](https://github.com/Kenule-Africa/Daypay/actions/runs/46260644209)). Codex continued Claude’s feature branch. Internal transfers are not production-enabled; activation remains blocked as recorded in [BLOCKERS.md](BLOCKERS.md). The handoff assessment by task and commit-specific checks are in [PROGRESS.md](PROGRESS.md).
- **Persistence:** migration `202611271601_internal_transfers.sql` adds `payments.internal_transfers`, the recipient-lookup budget and the payments functions. Grants are in `infrastructure/postgres/payments-roles.psql` and `payments-grants.psql`, with allowlist entries in `ledger-grants.psql` and `wallet-grants.psql`.
- **Functional:** recipient resolution by exact username, the two-step transaction authorization (API §20.6), atomic execution through `ledger.transfer_between_customers`, idempotency, shared references, participant-scoped history and the `/app/payments` pages.
- **Tests:** `backend/crates/deypay-infrastructure/tests/transfers.rs`, `backend/crates/deypay-api/tests/cases/transfer_http.rs`, application and API unit tests, and the frontend payment tests.
- **Disabled:** the shipped `NoApprovedPolicy` gate refuses every transfer, the migrations seed no `CUSTOMER_TRANSFER` activation, and recipient lookups need a budget recorded by the DBA.
- **Not in this delivery:** windowed limits (IMP-P4-007, on hold; DEC-011), step-up verification (DEC-002), fees (DEC-010), notifications (Phase 15), phone discovery (IMP-P3-003), QR payments, payment links and saved beneficiaries. See [BLOCKERS.md](BLOCKERS.md).

## Phase 8 · PROVIDER INTEGRATION FRAMEWORK (§21)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P8-001 | Define provider capability interfaces. | Completed |
| IMP-P8-002 | Define canonical provider errors. | Completed |
| IMP-P8-003 | Define provider operation states. | Completed |
| IMP-P8-004 | Implement provider HTTP client foundation. | Completed |
| IMP-P8-005 | Implement credential isolation. | Completed |
| IMP-P8-006 | Implement request correlation. | Completed |
| IMP-P8-007 | Implement provider operation persistence. | Completed |
| IMP-P8-008 | Implement webhook receiver. | Completed |
| IMP-P8-009 | Implement webhook verification. | Completed |
| IMP-P8-010 | Implement webhook inbox. | Completed |
| IMP-P8-011 | Implement durable worker processing. | Completed |
| IMP-P8-012 | Implement provider status polling. | Completed |
| IMP-P8-013 | Real provider sandbox verification and integration acceptance. | Blocked |
| IMP-P8-014 | Implement OnSwitch adapter for documented and sandbox-verified capabilities. | Blocked |

Provider direction for Phase 8:

- OnSwitch is the selected first provider. Nuvion and ImportaPay remain alternatives.
- Provider integration will use actual OnSwitch sandbox APIs.
- No mock provider will substitute for real sandbox acceptance.
- The same production-intended adapter is used in sandbox and production, with isolated credentials and data.
- PR #27 merged and Actions passed for the implementation. P8-001–012 are completed; P8-013 remains blocked until its real sandbox acceptance workflow passes, and P8-014 remains blocked because not every implemented operation has recorded sandbox evidence. See [PROGRESS.md](PROGRESS.md) for task-by-task evidence and [BLOCKERS.md](BLOCKERS.md) for activation gates.

Phase 8 status by task (Claude, `feat/phase8-onswitch-integration`):

- **Persistence and lifecycle (P8-003/006/007):** migration `202612010001_provider_framework.sql` extends the Phase 2 tables in place, with roles and grants in `infrastructure/postgres/provider-roles.psql` and `provider-grants.psql`.
- **Contracts (P8-001/002):** `deypay-domain/src/provider.rs` and `deypay-application/src/providers.rs`.
- **Transport and adapter (P8-004/005/014):** `deypay-infrastructure/src/provider_http.rs` and `onswitch.rs`.
- **Inbox and jobs (P8-010/011/012):** `deypay-infrastructure/src/providers.rs`, run by the worker.
- **Webhook intake (P8-008/009):** the dedicated `deypay-provider-webhooks` listener with `deypay-api/src/provider_webhooks.rs`.
- **Tests:** `deypay-infrastructure/tests/providers.rs`, `deypay-api/tests/cases/provider_webhook_http.rs` and unit tests.
- **P8-014, Blocked:** the adapter implements asset discovery, payment-status lookup and webhook authentication. The owner reports an authenticated `GET /asset` succeeded outside CI, but payment-status lookup and signed webhook delivery have no recorded sandbox evidence. The roadmap exit criterion requires each implemented operation to be verified by authorized sandbox requests.
- **P8-013, Blocked:** the read-only acceptance test (`tests/onswitch_sandbox.rs`) and manually dispatched workflow exist. No passing workflow run is recorded; the owner-reported `GET /asset` request does not replace the required acceptance run.
- **Activation:** no provider, capability or financial operation is enabled.

Phase 8 handoff direction: OnSwitch is DEYPAY's selected primary infrastructure provider (DEYPAY-managed custodial wallet infrastructure, Solana primary network, Polygon support, USDC and USDT, secure private-key capture/storage/signing, provider-independent adapters, deposit monitoring/reconciliation, and future NGN on-ramp/off-ramp services), while Nuvion and ImportaPay are preserved as alternative providers. Documented capabilities are not production-approved.

## Phase 9 · STABLECOIN DEPOSITS (§22)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P9-001 | Deposit address provisioning. | In review |
| IMP-P9-002 | Deposit event ingestion. | Completed |
| IMP-P9-003 | Deposit identification. | Completed |
| IMP-P9-004 | Blockchain confirmation tracking. | In review |
| IMP-P9-005 | Compliance screening integration. | Blocked |
| IMP-P9-006 | Deposit ledger credit. | Completed |
| IMP-P9-007 | Duplicate event prevention. | Completed |
| IMP-P9-008 | Deposit status API. | Completed |
| IMP-P9-009 | Deposit reconciliation. | Blocked |
| IMP-P9-010 | Deposit failure tests. | Completed |

Phase 9 status by task (Claude, `feat/phase9-stablecoin-deposits`, merged in PR #30). The merged implementation head `cc89ec9c5e92bc5f0ad3c62d957da8c3253b4bb4` passed backend and frontend checks in Actions run `47042309427`. *Completed* records engineering acceptance of the task scope, not provider approval, deployment or financial activation. Nothing is activated.

- **IMP-P9-001, In review (2026-12-04, `feat/deypay-complete-wallet-onswitch`):** the custody signer now creates one custodial OnSwitch wallet per customer and environment, captures and verifies the issued key in-process, seals it with AES-256-GCM and attaches only a provider-confirmed address ([WALLET-OPERATIONS.md](WALLET-OPERATIONS.md) §4). Solana addresses attach only if the issued key derives them (unconfirmed; fail closed). Activation needs the KEK file, signer deployment and the provider capability. *Previously Blocked:* implemented and verified on the customer side: the deposit page requests an address through the Phase 6 `POST …/deposit-addresses` flow and shows only a verified, active address, with its QR code. Blocked: no provider can assign an address. OnSwitch addresses come only from wallet creation, which stays custody-blocked ([BLOCKERS.md](BLOCKERS.md)).
- **IMP-P9-002, Completed:** signature-verified `WALLET_RECEIVE` webhook requests become append-only deposit observations through `integrations.process_provider_webhook`; the adapter normalizes the transfer at intake. Real signed OnSwitch delivery remains unverified under blocked IMP-P8-013.
- **IMP-P9-003, Completed:** attribution uses address records of every status, the registered token contract, a DBA-mapped provider network label and the address's own provider. Identity is (network, transaction, log or instruction index); provider events, which carry no index, create provisional deposits that chain evidence binds.
- **IMP-P9-004, In review (2026-12-04, `feat/deypay-complete-wallet-onswitch`):** the owner selected webhooks plus RPC; `ChainRpc` (Polygon `finalized` block tag, Solana `finalized` commitment, chain identity checked at start) implements the chain source for the `chain` worker lane. Activation needs approved RPC endpoints (`POLYGON_RPC_URL`, `SOLANA_RPC_URL`). *Previously Blocked:* the finality model, the `ChainTransferSource` port, `DepositVerifier` and the observer functions are implemented and verified with test evidence. Blocked: no chain source (RPC or indexer) is selected or approved, so no deposit can become final.
- **IMP-P9-005, Blocked:** operator screening decisions, holds and review resolution are implemented and verified. Blocked: no screening provider and no approved screening policy; every deposit waits for an explicit operator clearance, and the permission is assigned to no one.
- **IMP-P9-006, Completed:** `ledger.credit_deposit` posts once per chain transfer through the SYSTEM posting path (CUSTOMER_CREDIT activation and ceiling enforced by the ledger); `deposits.credit_deposit` re-checks everything under locks. P9-REV-001 is remediated: credits and customer restriction or status changes serialize on a per-customer guard. The separate customer guard for spending and reservation paths remains open in [BLOCKERS.md](BLOCKERS.md); deposit crediting is not activated.
- **IMP-P9-007, Completed:** unique chain and provisional identities, a transaction-scoped advisory lock, row locks, the ledger's event identity and CHECK constraints; concurrent tests verify one deposit and one posting, including with the P9-REV-001 guard in place.
- **IMP-P9-008, Completed:** `GET /api/v1/deposits` and `GET /api/v1/deposits/{deposit_id}`, with the `/app/deposits` pages for phones, tablets and desktops.
- **IMP-P9-009, Blocked:** `operations.reconcile_deposits` (operator run) and REORG_REVIEW handling exist, but provider-side recovery polling for missed webhooks is absent and depends on OnSwitch wallet creation, which remains custody-blocked.
- **IMP-P9-010, Completed:** PostgreSQL, HTTP, unit, frontend and browser tests; see [PROGRESS.md](PROGRESS.md).

## Phase 10 · EXTERNAL STABLECOIN WITHDRAWALS (§23)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P10-001 | Withdrawal quote service. | In review |
| IMP-P10-002 | Address validation. | In review |
| IMP-P10-003 | Network validation. | In review |
| IMP-P10-004 | Fee calculation. | In review |
| IMP-P10-005 | Step-up authorization. | In review |
| IMP-P10-006 | Balance reservation. | In review |
| IMP-P10-007 | Provider execution. | In review |
| IMP-P10-008 | Transaction state tracking. | In review |
| IMP-P10-009 | Provider timeout handling. | In review |
| IMP-P10-010 | Settlement verification. | In review |
| IMP-P10-011 | Final ledger accounting. | In review |
| IMP-P10-012 | Withdrawal reconciliation. | In review |

Phase 10 status by task (Claude, `feat/deypay-complete-wallet-onswitch`, owner assignment of 2026-12-03, PR pending owner review). Migration `202612040002_stablecoin_withdrawals.sql`; `withdrawal-roles.psql` and `withdrawal-grants.psql`; `deypay-application/src/withdrawals.rs`; `deypay-infrastructure/src/{withdrawals.rs, chain_rpc.rs}`; `deypay-api/src/withdrawals.rs`; worker modes `withdrawals` and `chain`; frontend `/app/withdraw`, `/app/withdrawals/[id]`, `/app/activity`. Operations: [WALLET-OPERATIONS.md](WALLET-OPERATIONS.md). Nothing is activated: fees, limits, withdrawal activations, provider capabilities and ledger activations have no rows.

- **IMP-P10-001:** five-minute quotes bound to a `WITHDRAWAL` confirmation challenge (asset, network, recipient, amount, fees, total); `POST /api/v1/withdrawals/quotes`.
- **IMP-P10-002 / 003:** canonical EVM and Solana address validation, token-contract and DEYPAY-owned-address refusal; only VERIFIED, ENABLED routes with a CATALOG_VERIFIED provider mapping.
- **IMP-P10-004:** `payments.fee_schedules` (flat + bps, min/max; network fee FIXED or a fresh provider estimate with a buffer); history-only changes; no rows = refused.
- **IMP-P10-005:** existing session authorization per owner decision (no new PIN/passkey/TOTP): session-bound confirmation and a single-use proof consumed at submission with an Idempotency-Key. Superseded in part by DEC-055 (2026-12-15): a 4-digit transaction PIN is now required at confirmation.
- **IMP-P10-006:** `ledger.reserve_funds` of the total under the customer eligibility guard; per-customer exclusive lock for rolling limits.
- **IMP-P10-007:** OnSwitch `POST /wallet/transfer` from the customer's custodial wallet by the executor login only; gates re-checked under the guard (restrictions, custody freezes, activation and ceiling, mapping, balance, capability decision); one in-flight transfer per provider wallet.
- **IMP-P10-008 / 009:** state machine with history; provider lookups; uncertain outcomes are never resent and are reconciled by wallet-history matching or dual-controlled operator resolution.
- **IMP-P10-010 / 011:** settlement only on final chain evidence of the exact transfer recorded by the separate verifier login; reservation consumed into custody (amount) and revenue 4110 (fees); actual network cost to expense 5100. Exact-ledger PostgreSQL tests.
- **IMP-P10-012:** `operations.reconcile_withdrawals` and `operations.reconcile_custody_balances` (chain balances per custodial address against the custody account).
- Verification: PostgreSQL suite `deypay-infrastructure/tests/withdrawals.rs`, unit tests, API tests and browser tests; GitHub Actions evidence in [PROGRESS.md](PROGRESS.md). No live or sandbox transfer has run.

**Batch 1: production wallet completion.** Claude, `feat/deypay-production-wallet-completion`, owner assignment of 2026-12-08 and correction of 2026-12-09; PR pending owner review (DEC-028). Migration `202612090001_provider_backed_wallet_operations.sql`. Nothing is activated.

- **PV001:** the worker lanes gate on `integrations.environment_status()` and report not ready with an actionable message. `dp provider-env sandbox` declares the local database. The live-acceptance mode was removed by owner direction.
- **IMP-P7 / IMP-P10 internal transfers:** on chain and provider-backed through the withdrawal lifecycle (`POST /api/v1/transfers/internal/quotes`). The recipient is credited only by the deposit pipeline. Legacy transfers are labelled `LEDGER_TRANSFER`.
- **IMP-P10-007 / 012 custody parity:** chain-observed custodial balances, open shortfalls that hold spending, provider balance evidence (`GET /wallet/{id}/balance`), `operations.reconcile_customer_custody`, and `GET /api/v1/wallets/custody-status`.
- **IMP-P9-002 / 004 missed webhooks:** OnSwitch wallet history produces recovery hints, which the chain lane verifies. A hint never credits.
- **Custody:** `dp custody-kek init|rotate|backup|restore` for the AES-256-GCM software KEK set, plus `dp financial-status`.
- **Frontend:** the Send flow uses quote, confirmation and an idempotent submit, with route and fee disclosure and retry with the same key. It shows custody notices and the new activity kinds. Token logos ship in the image without the attribution line.
- **Final corrections (DEC-029, 2026-12-09):**
  - Polygon USDT is VERIFIED in the registry by owner decision.
  - Missed-webhook recovery paginates through durable checkpoints.
  - Custodial-transfer fees are booked as earned revenue held uncollected in customer custody (`1170`). Network cost is paid from those fees, and custody reconciliation covers backing plus uncollected fees.
- **Verification:** focused PostgreSQL, unit, API and browser tests. GitHub Actions evidence is in [PROGRESS.md](PROGRESS.md).

## Phase 11 · STABLECOIN CONVERSION (§24)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P11-001 | FX quote domain model. | In review |
| IMP-P11-002 | Quote provider interface. | In review |
| IMP-P11-003 | Quote expiration. | In review |
| IMP-P11-004 | Fee and spread handling. | In review |
| IMP-P11-005 | Conversion authorization. | In review |
| IMP-P11-006 | Source asset reservation. | In review |
| IMP-P11-007 | Conversion execution. | In review |
| IMP-P11-008 | Destination asset accounting. | In review |
| IMP-P11-009 | Failure and recovery handling. | In review |
| IMP-P11-010 | Conversion reconciliation. | In review |

## Phase 12 · NGN ON-RAMP (§25)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P12-001 | Confirm provider capabilities. | In review |
| IMP-P12-002 | Define funding order model. | In review |
| IMP-P12-003 | Implement funding quote service. | In review |
| IMP-P12-004 | Implement funding instructions. | In review |
| IMP-P12-005 | Implement payment confirmation. | In review |
| IMP-P12-006 | Implement conversion or stablecoin delivery. | In review |
| IMP-P12-007 | Implement customer credit. | In review |
| IMP-P12-008 | Implement funding reconciliation. | In review |
| IMP-P12-009 | Implement exception handling. | In review |

## Phase 13 · NGN OFF-RAMP (§26)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P13-001 | Bank directory integration. | In review |
| IMP-P13-002 | Account verification. | In review |
| IMP-P13-003 | Beneficiary management. | In review |
| IMP-P13-004 | Off-ramp quotes. | In review |
| IMP-P13-005 | Stablecoin reservation. | In review |
| IMP-P13-006 | Conversion execution. | In review |
| IMP-P13-007 | NGN payout execution. | In review |
| IMP-P13-008 | Payout status tracking. | In review |
| IMP-P13-009 | Failed payout recovery. | In review |
| IMP-P13-010 | Reconciliation. | In review |

## Phase 14 · PAY ANYONE (§27)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P14-001 | Third-party beneficiary model. | In review |
| IMP-P14-002 | Bank account verification. | In review |
| IMP-P14-003 | Recipient confirmation. | In review |
| IMP-P14-004 | Pay Anyone quote service. | In review |
| IMP-P14-005 | Customer authorization. | In review |
| IMP-P14-006 | Stablecoin reservation. | In review |
| IMP-P14-007 | Conversion orchestration. | In review |
| IMP-P14-008 | Bank payout orchestration. | In review |
| IMP-P14-009 | Settlement tracking. | In review |
| IMP-P14-010 | Failed payout recovery. | In review |
| IMP-P14-011 | Refund or reconversion handling. | In review |
| IMP-P14-012 | Receipt generation. | In review |
| IMP-P14-013 | Reconciliation. | In review |
| IMP-P14-014 | End-to-end tests. | In review |

## Phase 15 · TRANSACTION HISTORY AND NOTIFICATIONS (§28)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P15-001 | Unified transaction query service. | In review |
| IMP-P15-002 | Transaction filtering. | In review |
| IMP-P15-003 | Cursor pagination. | In review |
| IMP-P15-004 | Transaction details. | In review |
| IMP-P15-005 | Receipt generation. | In review |
| IMP-P15-006 | Notification event model. | In review |
| IMP-P15-007 | Notification worker. | In review |
| IMP-P15-008 | Email notifications. | In review |
| IMP-P15-009 | In-app notifications. | In review |
| IMP-P15-010 | Notification preferences. | In review |

- **IMP-P15-001 / 003, In review (`feat/deypay-complete-wallet-onswitch`):** `GET /api/v1/activity` unifies deposits, withdrawals and internal transfers with customer-facing stages and a (time, id) cursor; `/app/activity` lists them and links each entry to its own detail page. Filtering (P15-002), receipts (P15-005) and notification delivery (P15-006–010) remain Backlog; withdrawals publish outbox events only.
- **IMP-P15-002 / 004–010, In review (2026-12-10, `feat/deypay-customer-experience`, PR #45, DEC-036–039):** activity search, type/status/date filters and bank codes; distinct refund states; proof-aware receipts (view, download, print, share); durable deduplicated notifications projected from the outbox after re-checking the authoritative record; in-app notifications and unread badge; preferences with marketing off by default and consent-bound; branded email templates rendered by the Batch 3 mailer contract (no synchronous email, no delivery provider in this branch). Payment requests and links, QR receive and scan, and support cases are owner-assigned Batch 4 scope without roadmap IDs (roadmap §239–240). Evidence in [PROGRESS.md](PROGRESS.md).

## Phase 16 · ADMINISTRATIVE AND RECONCILIATION TOOLS (§29)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P16-001 | Administrative authentication. | In review |
| IMP-P16-002 | Administrative RBAC. | In review |
| IMP-P16-003 | Customer management. | In review |
| IMP-P16-004 | KYC review interface. | In review |
| IMP-P16-005 | Transaction monitoring. | In review |
| IMP-P16-006 | Provider operation monitoring. | In review |
| IMP-P16-007 | Reconciliation runs. | In review |
| IMP-P16-008 | Reconciliation exception cases. | In review |
| IMP-P16-009 | Financial adjustment requests. | In review |
| IMP-P16-010 | Maker-checker approvals. | In review |
| IMP-P16-011 | Audit log viewer. | In review |
| IMP-P16-012 | Emergency financial operation suspension. | In review |

## Phase 17 · FRONTEND INTEGRATION AND USER EXPERIENCE (§30)

The roadmap assigns no task IDs here. Track its existing integration sections directly.

| Roadmap section | Work | Status |
|---|---|---|
| §30.1 | Authentication Screens | In testing |
| §30.2 | Customer Onboarding | In progress |
| §30.3 | Wallet Dashboard | In progress |
| §30.4 | Send and Receive | In progress |
| §30.5 | Conversion | Backlog |
| §30.6 | NGN Payments | Backlog |
| §30.7 | Transaction History | In progress |
| §30.8 | Security | In progress |
| §30.9 | Frontend Requirements | In progress |

The early account frontend slice is a named milestone in roadmap §30, using existing P1-004 and §30.1, §30.2, relevant §30.8 and §30.9. It includes a dashboard shell and profile-management interfaces, adds no task ID or assignee, and does not complete Phase 17. It follows account-backend readiness and precedes financial implementation; apply security checks during the slice.

Current state on `main` (2026-12-03):

- **§30.1, In testing.** Registration, sign-in, email verification and password recovery screens use the real APIs. They came in with the early account frontend (PR #15, merged at `b4a17fe`), the sign-in redirect and Windows startup fixes (PR #17, `9dfe83e`) and the protected-page navigation tests (PR #19, `a9bf52b`); CI passed on each merge commit. Pending: the owner browser walkthrough, and IMP-P3-002 hosted email delivery.
- **§30.2, In progress.** Profile completion and account status are delivered. The KYC screens wait for Phase 4 to resume.
- **§30.3, In progress.** The USDC and USDT wallet pages show only the available ledger amount. Reservation and settlement remain internal accounting operations. Recent transactions wait for Phase 15.
- **§30.4, In progress.** Internal transfer pages are delivered (PR #23); stablecoin deposit pages and status/history are delivered in PR #30. Deposit-address provisioning and provider acceptance remain blocked; withdrawals and other receive/send flows are not implemented.
- **§30.7, In progress.** Internal-transfer history and deposit history are delivered. A unified cross-type transaction history remains in Phase 15.
- **§30.8, In progress.** Session listing and revocation are delivered. Step-up authorization and the account-restriction views are not built yet.
- **§30.9, In progress.** These requirements apply to each screen as it is built.
- **§30.5–30.6, Backlog.** Each waits for its backend phase.

## Phase 18 · SECURITY HARDENING AND QUALITY ASSURANCE (§31)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P18-001 | Authentication security testing. | Backlog |
| IMP-P18-002 | Authorization testing. | Backlog |
| IMP-P18-003 | Financial invariant testing. | Backlog |
| IMP-P18-004 | Provider failure testing. | Backlog |
| IMP-P18-005 | Webhook security testing. | Backlog |
| IMP-P18-006 | Database concurrency testing. | Backlog |
| IMP-P18-007 | Load testing. | Backlog |
| IMP-P18-008 | Vulnerability scanning. | Backlog |
| IMP-P18-009 | Independent penetration testing. | Backlog |
| IMP-P18-010 | Backup restoration testing. | Backlog |
| IMP-P18-011 | Disaster recovery testing. | Backlog |
| IMP-P18-012 | Full regression testing. | Backlog |
| IMP-P18-013 | Financial reconciliation validation. | Backlog |

## Phase 19 · STAGING, PILOT AND PRODUCTION PREPARATION (§32)

| Task ID | Roadmap task | Status |
|---|---|---|
| IMP-P19-001 | Provision production infrastructure. | Backlog |
| IMP-P19-002 | Configure production secrets. | Backlog |
| IMP-P19-003 | Configure production database. | Backlog |
| IMP-P19-004 | Configure monitoring. | Backlog |
| IMP-P19-005 | Configure backups. | Backlog |
| IMP-P19-006 | Configure alerting. | Backlog |
| IMP-P19-007 | Validate provider credentials. | Backlog |
| IMP-P19-008 | Validate legal and regulatory requirements. | Backlog |
| IMP-P19-009 | Conduct production readiness review. | Backlog |
| IMP-P19-010 | Conduct controlled pilot. | Backlog |
| IMP-P19-011 | Reconcile pilot transactions. | Backlog |
| IMP-P19-012 | Approve phased rollout. | Backlog |
