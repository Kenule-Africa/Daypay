# DEYPAY agent workflow

## Session startup

1. Read this file and [the handoff](docs/engineering/HANDOFF.md).
2. Check Git status and identify the active task ID.
3. Read only that task in [TASKS.md](docs/engineering/TASKS.md), its phase and exit criteria in [the implementation roadmap](docs/08-IMPLEMENTATION-PLAN.md), and the relevant entries in [CODEBASE-MAP.md](docs/engineering/CODEBASE-MAP.md).
4. Read the affected source files and the applicable specification sections before editing.
5. Consult [DECISIONS.md](docs/engineering/DECISIONS.md), [BLOCKERS.md](docs/engineering/BLOCKERS.md), and adjacent modules when dependencies require them.

Do not load all specifications or the whole repository by default. Use targeted searches and exact paths, and expand context whenever dependencies, ambiguity, security, or financial correctness require it.

## Authority and reliability

- Evidence is required from the authoritative specification and actual source code; handoffs, maps, prior chats, and assumptions are navigation aids, not proof.
- Use FRS for product behavior, architecture for boundaries, database design for persistence, API specification for public contracts, ledger specification for accounting, security specification for security/compliance, test strategy for verification, and the implementation roadmap for sequencing.
- Never invent routes, fields, states, schema, provider capabilities, authentication, security policy, financial rules, or approvals. Record significant unspecified choices through the existing decision process.
- If specifications conflict or evidence is missing, investigate, report the discrepancy or blocker, and do only safe independent work.
- For deposits, withdrawals, conversions, transfers, balances, fees, reservations, NGN payments, or reconciliation, inspect every affected ledger, database, API, security, functional-requirement, and test-strategy section plus the relevant source interfaces.

## Implementation and verification

- Work only on the assigned task and preserve existing decisions, task IDs, statuses, and unresolved gates.
- All assigned development is for a real, production-intended financial product. For Claude, Codex and future agents, implement the complete approved feature and acceptance criteria without skipping requirements; do not use mock APIs, fake balances, simulated transactions, hardcoded customer data, placeholder integrations or temporary business logic in production code. Controlled fixtures, test doubles and provider simulators are permitted only inside automated tests and must exercise—not replace—the real implementation.
- Use the approved architecture and production-intended Rust services, PostgreSQL persistence, authenticated APIs and provider integrations wherever applicable. Maintain clean modular boundaries, authorization, input validation, idempotency, transaction safety, financial integrity and required regression/security coverage. Do not introduce duplicate systems or speculative rewrites.
- Do not claim provider or external integration capability without evidence. If credentials, approval or infrastructure are unavailable, implement the safe production boundary, keep activation fail-closed as applicable, and report the specific activation blocker.
- Make small, reviewable changes using existing patterns. Keep credentials and secrets out of Git.
- Follow the owner-approved GitHub Actions–first policy in [the test strategy](docs/07-TEST-STRATEGY.md): Claude, Codex and all future engineering agents must use GitHub Actions for expensive or broad tests wherever feasible, including full builds/suites, PostgreSQL/API integration, authentication regressions, financial invariants, frontend builds and broad static analysis. Do not substitute repeated full local runs when Actions covers the same revision.
- Keep local testing minimal and targeted: quick formatting checks, focused tests/debugging, manual UI review, private configuration checks, local hardware dependencies and explicitly authorized environment-specific acceptance are permitted where useful.
- For any claimed CI verification, identify the exact commit SHA and verify the completed GitHub Actions run for that commit, including successful required jobs and no silently skipped mandatory checks. The implementing agent owns monitoring CI on its branch, inspecting failed-job logs, fixing attributable failures, pushing corrections, and verifying the final commit. Report access limitations, failed or skipped checks, and only tests that actually ran; lack of access is not evidence of success.
- Check dependencies and acceptance criteria first; run targeted local checks as appropriate, then use Actions for broad or integration-boundary verification.
- Do not claim completion or passing tests without executing and recording the relevant checks. Distinguish type checking, compilation, runtime tests, simulations, provider approval, and live activation.
- Before completion, inspect the diff, update only directly related documentation and tracking evidence, and leave an actionable handoff. Keep final reports concise.

## Full-stack development standards (effective Phase 9)

These standards apply to all contributors, including Claude, Copilot, Codex and human developers.

- For customer-facing features that require both backend and frontend work, plan and deliver them as one vertical feature: the Rust backend, required PostgreSQL persistence and authenticated API contracts, and corresponding Next.js experience must agree and be tested together. Do not defer the frontend to an unrelated future workstream. Document any necessary prerequisite or exception. Infrastructure-only work with no legitimate UI remains backend-only; do not invent product scope to satisfy this standard.
- Mobile-first design is mandatory. Start with realistic small-screen layouts, readable content, usable touch targets and forms, and no horizontal overflow. Desktop must be intentionally composed for desktop use, with appropriate navigation, content width and density; do not merely stretch or enlarge the mobile layout. Validate relevant phone, tablet, laptop and desktop widths.
- Preserve the approved DeyPay identity and minimalist, premium, professional visual direction. Follow the established [UI design rules](docs/frontend/01-UI-DESIGN-RULES.md) and [frontend engineering rules](docs/frontend/02-FRONTEND-ENGINEERING-RULES.md); do not introduce a competing design system or unsupported brand, trust or financial claims.
- Use actual approved API contracts and backend capabilities. The interface must accurately represent loading, empty, error, unavailable, pending and successful states as applicable. Never present fabricated balances, transactions, quotes, addresses or financial outcomes as real; unavailable capabilities must remain clearly unavailable.
- Preserve the existing Rust modular-monolith, PostgreSQL and Next.js architecture. Prefer cohesive modules and existing workers; isolate a process when security, long-running work, reliability or independently justified scaling requires it. Consider query and network costs without claiming unmeasured performance. Do not add microservices or deployment complexity without demonstrated need, and never trade financial integrity or security for performance.
- A feature requiring both sides is fully complete only when its backend, frontend and integration acceptance are all satisfied: authorization and financial controls; responsive, accessible UI and required states; real API integration; focused automated tests; applicable GitHub Actions checks; updated documentation; and recorded blockers. Report partial delivery honestly. Follow [Test Strategy §50](docs/07-TEST-STRATEGY.md#50-acceptance-criteria-and-final-definition).

## Architecture and deployment governance

The current topology and its security exceptions are recorded in [RUNTIME.md](docs/engineering/RUNTIME.md) and [DECISIONS.md](docs/engineering/DECISIONS.md) (2026-12-05).

1. DeyPay is a Rust modular monolith. Its seven-crate workspace, single PostgreSQL database per environment and one Next.js frontend are the default for all work.
2. Staging and production use the same deployment architecture: Vercel for the frontend, separate Core and Auth web services and the inbound-free FinOps background worker on Render, one managed PostgreSQL, and GitHub Actions for CI and controlled database initialization. Only environment values may differ; `render/staging.yaml` and `render/production.yaml` must stay structurally identical.
3. New features extend existing modules, adapters, API routes and durable jobs. Scheduled or recurring payments, trading, gift cards and new providers are not, by themselves, reasons for a new service.
4. A new deployable service, process or external infrastructure component requires a documented security, reliability, execution or scaling justification and explicit owner approval before implementation.
5. Preserve least-privilege database identities and secret boundaries. Every surface, lane and financial process keeps its own login and pool; never replace them with a shared or more powerful login.
6. Custody material (KEKs, sealed keys, signer logins) never reaches public HTTP code. It stays in `deypay-finops` under its own Unix account, or in a stronger approved boundary.
7. Keep one authoritative double-entry ledger and provider-independent interfaces. Providers are replaceable adapters, never the system of record.
8. Reuse the existing workers, PostgreSQL leases, outbox, retries and reconciliation. Do not add Redis, Kafka, RabbitMQ, Kubernetes or a new scheduler without a demonstrated, approved requirement.
9. Preserve financial safety: transaction-level authorization, idempotency, operator approvals, freezes, activation gates, reconciliation and auditability. Unapproved financial capabilities stay disabled and fail closed.
10. Route credential verification, session control and password recovery directly from trusted HTTPS ingress to Auth. Core receives only customer and ordinary-job credentials. Privileged provider credentials belong to FinOps. Keep callbacks closed until the provider supports authentication within this boundary. Add no speculative infrastructure or unnecessary dependencies.
11. Use Docker Compose for local development. Pull the images verified by GitHub Actions for the exact checkout, using the immutable digest manifest. CI builds the production Dockerfiles and tests the same image bytes before distribution. Only the reviewed main publication job receives package write permission. Local source builds are optional. Preserve workstation databases and named volumes.
12. These rules bind Claude, Codex, Copilot, future agents and human contributors. A task prompt, handoff or tracker entry cannot waive them without a recorded owner decision.
13. Any change to this architecture (service count, trust boundaries, identities, data stores or deployment platform) must be justified, documented in DECISIONS.md and reviewed by the owner before implementation.

## Parallel coding-agent coordination

- One coding agent owns one active roadmap task. Codex and Claude use separate worktrees and feature branches:
  - Codex: `feat/codex-<task-id>-<description>`
  - Claude: `feat/claude-<task-id>-<description>`
- Each agent edits only inside its assigned worktree and remains within the files/modules recorded in [TASKS.md](docs/engineering/TASKS.md).
- Before implementation, use the task acceptance criteria and applicable specifications. Do not refactor unrelated code or silently change a shared migration, API contract, authentication/KYC boundary, compliance rule or financial invariant.
- Database migrations, shared API contracts and engineering tracker updates require explicit coordinator ownership. If an overlap is found, stop and report it; do not edit around it in parallel.
- Preserve existing tests and add focused regression coverage. Run only the test database/worktree scope assigned to the task. Prefer the existing disposable PostgreSQL/SQLx pattern, and serialize or isolate local SQLx test runs if their generated database names or environment variables could overlap.
- Commit and push only to the assigned feature branch. Never push directly to `main`, merge a pull request, force-push, change repository settings or bypass reviews.
- End each implementation with a pull request targeting `main`. Include the task ID, summary, changed files, actual test outcomes, security/regression considerations and remaining blockers.
- CI must pass before integration. The repository owner alone approves and merges PRs.
- Before new work, branch from current `main` after the owner's prior merge acceptance. Incorporate the latest accepted `main` changes into a feature branch when dependencies require it; use a normal merge or rebase only on that agent's branch.
- Copilot may coordinate, prepare review findings and record accepted evidence. It does not approve or merge implementation assumptions.
