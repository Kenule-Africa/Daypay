# DEYPAY — COMPLETE SERVICE AND RUNTIME ARCHITECTURE CONSOLIDATION

## Professional Implementation Assignment for Codex

**Organization:** Kenule Africa Limited  
**Product:** DeyPay  
**Repository:** https://github.com/Kenule-Africa/Daypay  
**Assigned branch:** `refactor/deypay-runtime-consolidation`  
**Execution:** Full implementation, testing, documentation and pull request preparation  
**Architecture:** Modular monolith with selectively isolated security-sensitive processes  
**Current parallel development:** Claude is completing Phase 9 — Stablecoin Deposits.

---

# 1. YOUR ROLE

Act as DeyPay's Principal Software Architect, Senior Rust Engineer, Platform Engineer, DevOps Architect, PostgreSQL Security Engineer and Site Reliability Engineer.

Your assignment is to professionally consolidate DeyPay's runtime, deployment and operational architecture.

The goal is to eliminate unnecessary service fragmentation, reduce deployment complexity, improve performance and reliability, and establish a cohesive application architecture suitable for a production financial technology platform.

**This is an implementation assignment, not a documentation-only audit.**

You must inspect the repository, identify actual problems, implement justified improvements, write tests, verify the resulting architecture and update the necessary engineering documentation.

Do not rebuild DeyPay from scratch.

Do not unnecessarily rewrite existing business logic.

Do not introduce complexity without demonstrated benefits.

Do not weaken financial correctness or security isolation.

---

# 2. GIT AND PARALLEL DEVELOPMENT INSTRUCTIONS

The user has already prepared your Git worktree and branch.

**Current branch:**

`refactor/deypay-runtime-consolidation`

You must work exclusively within this branch and its assigned worktree.

### Strict Git rules

- Do not create another branch.
- Do not switch branches.
- Do not fetch or pull independently.
- Do not merge `main` yourself.
- Do not reset or modify Claude's worktree.
- Do not cherry-pick Phase 9 commits.
- Do not modify another agent's active branch.
- Do not commit directly to `main`.
- Do not force-push.
- Do not merge your pull request.

You may make normal implementation commits to your assigned branch.

The user will manage synchronization with `main`.

### Parallel development

Claude is completing:

`feat/phase9-stablecoin-deposits`

Phase 9 is not yet accepted or merged at the start of this assignment.

You must not assume Phase 9 functionality is present.

Implement the consolidation against your existing checked-out baseline.

Design the architecture so that Phase 9 deposit workers, APIs and frontend integrations can be incorporated cleanly after their acceptance.

**Do not reimplement deposit functionality.**

When the user later integrates the accepted Phase 9 code into this branch, inspect the changes, resolve compatibility problems, verify the consolidated runtime accommodates the deposit pipeline, and rerun required tests.

Proceed with all independent implementation work now.

---

# 3. PROJECT CONTEXT

DeyPay is a custodial stablecoin financial platform developed under Kenule Africa Limited.

The existing technology includes:

- Rust.
- Axum.
- Tokio.
- PostgreSQL.
- SQLx.
- Next.js.
- React.
- TypeScript.
- GitHub Actions.
- OnSwitch provider infrastructure.
- Provider-independent wallet architecture.
- Double-entry ledger.
- Durable background processing.
- Secure custody foundation.

DeyPay follows a modular-monolith architecture.

However, its application execution, runtime configuration, background workers and deployment procedures have evolved across multiple development phases.

Your responsibility is to improve their operational cohesion.

### Core objectives

1. Reduce unnecessary service fragmentation.
2. Standardize runtime behavior.
3. Simplify deployment.
4. Improve background worker scheduling.
5. Improve scalability.
6. Minimize unnecessary internal network communication.
7. Preserve financial transaction integrity.
8. Preserve authentication isolation.
9. Preserve custody isolation.
10. Preserve provider credential isolation.
11. Improve observability.
12. Standardize configuration.
13. Support reliable deployment and recovery.
14. Keep the architecture maintainable.
15. Avoid unnecessary infrastructure costs.

---

# 4. AUTHORITATIVE REPOSITORY DOCUMENTATION

Before changing implementation, inspect:

- `AGENTS.md`
- `docs/02-SYSTEM-ARCHITECTURE.md`
- `docs/03-DATABASE-DESIGN.md`
- `docs/04-API-SPECIFICATION.md`
- `docs/05-LEDGER-ACCOUNTING.md`
- `docs/06-SECURITY-COMPLIANCE.md`
- `docs/07-TEST-STRATEGY.md`
- `docs/08-IMPLEMENTATION-PLAN.md`
- `docs/engineering/HANDOFF.md`
- `docs/engineering/PROGRESS.md`
- `docs/engineering/TASKS.md`
- `docs/engineering/BLOCKERS.md`
- `docs/engineering/DECISIONS.md`
- `docs/engineering/CODEBASE-MAP.md`
- `docs/engineering/CUSTODY.md`
- `docs/engineering/LOCAL-DEVELOPMENT.md`
- Relevant frontend engineering documents.

Follow the repository's authority and precedence rules.

Inspect the actual source code before making architectural assumptions.

Use targeted reading rather than loading every document indiscriminately.

Preserve historical records and accepted architectural decisions.

---

# 5. CURRENT BACKEND STRUCTURE

The existing Rust workspace includes:

| Crate | Responsibility |
|---|---|
| `deypay-domain` | Domain entities, types and financial invariants |
| `deypay-application` | Application services and business use cases |
| `deypay-infrastructure` | Persistence and external service adapters |
| `deypay-api` | HTTP routes and API entry points |
| `deypay-worker` | Background job processing |
| `deypay-common` | Shared runtime and configuration utilities |
| `deypay-custody` | Custody vault and isolated signer |

The existing executables include:

- `deypay-api`
- `deypay-auth`
- `deypay-provider-webhooks`
- `deypay-worker`
- `deypay-custody-signer`

The frontend is in `frontend/`.

PostgreSQL role and grant scripts are in `infrastructure/postgres/`.

The root `compose.yaml` currently provides local PostgreSQL infrastructure.

Verify this baseline before editing.

### Important principle

Multiple crates do not automatically mean multiple microservices.

Multiple executables do not automatically mean unnecessary fragmentation.

The goal is operational cohesion, not blindly reducing the number of binaries.

---

# 6. TARGET ARCHITECTURE

Implement the following architectural direction:

**ONE MODULAR MONOLITH WITH SELECTIVELY ISOLATED RUNTIME PROCESSES.**

The target architecture should provide:

### Application layer

One cohesive Rust application architecture with clear internal modules.

### API layer

One customer-facing API process containing ordinary authorized application functionality.

### Authentication boundary

A restricted authentication verifier process where signing credentials and privileged session issuance remain isolated.

### Provider boundary

A restricted provider webhook listener with its own verification credentials and permissions.

### Background execution

An efficient, coordinated worker architecture using durable asynchronous jobs.

### Custody boundary

A separately isolated process for sensitive private-key handling and signing authorization.

### Persistence

One authoritative PostgreSQL architecture with role-specific access.

### Frontend

The existing Next.js application communicating through a consistent HTTPS ingress.

### Deployment

One coordinated build, configuration, release and operational workflow.

### Strict architecture rules

Do not introduce additional microservices unnecessarily.

Do not add separate databases for business modules.

Do not introduce network-based RPC between Rust modules that can safely communicate in-process.

Do not introduce Kubernetes, service meshes or unnecessary message brokers.

Do not move sensitive credentials into shared application processes.

Preserve existing financial transaction boundaries.

---

# 7. IMPLEMENTATION WORKSTREAM A — ARCHITECTURE AUDIT

Begin with a focused audit of the actual repository.

Identify the responsibilities and runtime requirements of every executable.

For each process, determine:

- Entrypoint.
- Startup configuration.
- Environment variables.
- Secrets.
- Database role.
- Database pool.
- Listening interface.
- Required dependencies.
- Health checks.
- Shutdown behavior.
- External services.
- Privilege requirements.
- Operational responsibilities.
- Failure characteristics.

Identify unnecessary duplication in:

- Runtime initialization.
- Configuration handling.
- Error reporting.
- Logging.
- Service startup.
- Database pool setup.
- Health checks.
- Worker loops.
- Deployment instructions.
- Build workflows.
- Infrastructure configuration.

Distinguish genuine fragmentation from intentional isolation.

Produce a concise architecture inventory as part of the implementation documentation.

**Do not stop after the audit. Proceed to implement justified fixes.**

---

# 8. IMPLEMENTATION WORKSTREAM B — RUNTIME STANDARDIZATION

Improve the shared runtime infrastructure using the existing `deypay-common` crate where appropriate.

Implement reusable utilities for:

- Runtime initialization.
- Structured logging.
- Environment validation.
- Graceful shutdown.
- Health/readiness conventions.
- Configuration parsing.
- Consistent error handling.
- Shutdown coordination.

Avoid creating an overly abstract runtime framework.

### Requirements

Each executable should follow a consistent lifecycle:

1. Load configuration.
2. Validate required dependencies and credentials.
3. Initialize logging.
4. Establish permitted database connections.
5. Validate required runtime capabilities.
6. Start its assigned workloads.
7. Report liveness/readiness accurately.
8. Handle shutdown signals.
9. Drain or stop work safely.
10. Release resources.

Do not print secrets in error messages.

Do not expose credentials through debug output.

Do not make a process report healthy when a critical startup dependency is unavailable.

Do not make liveness depend on transient external provider health.

---

# 9. IMPLEMENTATION WORKSTREAM C — AUTHENTICATION

Preserve the security-sensitive authentication architecture.

Currently, `deypay-auth` handles privileged credential verification and session issuance.

The general API validates customer sessions using restricted database access.

**Keep these security boundaries intact.**

### Required improvements

- Integrate both processes into the coordinated deployment model.
- Standardize runtime configuration where safe.
- Standardize health and readiness behavior.
- Preserve secure-cookie authentication.
- Preserve same-origin routing.
- Preserve Origin and CSRF protections.
- Ensure authentication verifier secrets are inaccessible to the general API.
- Ensure the general API cannot issue sessions.
- Preserve session revocation and account-status enforcement.

### Do not

- Merge credential-verification secrets into the general API.
- Rewrite the authentication system.
- Introduce JWT/localStorage authentication.
- Duplicate the session store.
- Broaden PostgreSQL grants.
- Break existing authentication endpoints.
- Expose internal verifier interfaces unnecessarily.

### Verification

All existing authentication tests must continue passing.

Add regression coverage only where architectural changes create new risks.

---

# 10. IMPLEMENTATION WORKSTREAM D — PROVIDER WEBHOOK PROCESS

Preserve the dedicated provider webhook security boundary.

`deypay-provider-webhooks` handles provider webhook authentication and durable intake.

### Required improvements

- Integrate the webhook listener into coordinated deployment.
- Standardize runtime lifecycle.
- Standardize configuration validation.
- Preserve provider verification secrets.
- Preserve raw-body webhook authentication.
- Preserve idempotency.
- Preserve durable event intake.
- Maintain environment isolation.
- Preserve restricted database privileges.

Do not expose webhook verification credentials to the customer API.

Do not rewrite the existing provider framework.

Do not introduce a new provider.

Do not enable financial operations as part of this assignment.

---

# 11. IMPLEMENTATION WORKSTREAM E — BACKGROUND WORKER CONSOLIDATION

This is one of the most important implementation areas.

The existing `deypay-worker` handles multiple job types.

Its current main loop processes categories sequentially.

This can introduce unnecessary delays when one handler is slow or unavailable.

### Objective

Implement independently scheduled, bounded and durable background job execution within the existing architecture.

### Relevant workload categories

- Email verification.
- Password recovery.
- Provider operations.
- Provider status polling.
- Provider webhook processing.
- Future deposit monitoring.
- Deposit reconciliation after Phase 9 integration.
- Future financial processing jobs.

Only implement workloads present in the accepted branch.

Do not duplicate Claude's unmerged Phase 9 implementation.

### Required implementation

Replace unnecessary sequential scheduling with an appropriate bounded coordination model.

Use Tokio task concurrency where suitable.

Ensure:

1. Independent job categories can progress without waiting unnecessarily for other categories.
2. Concurrency is explicitly bounded.
3. Background tasks are supervised.
4. Failed tasks are handled.
5. Shutdown is graceful.
6. Database job leases remain correct.
7. Existing idempotency guarantees remain intact.
8. Retry logic remains bounded.
9. No unlimited task spawning occurs.
10. Idle polling does not create busy loops.
11. One unavailable provider does not unnecessarily stop email processing.
12. Workload-specific metrics and structured logs are available.
13. Database connection use is controlled.
14. The design supports additional worker categories without requiring new services for every task.

### Least privilege

Do not merge handlers requiring incompatible database credentials into a single overprivileged runtime identity.

Where necessary, use multiple restricted instances of the same worker binary, with explicitly selected job modes.

For example, a worker executable may support configured subsets of handlers while each deployed instance receives only the necessary credentials.

Use the simplest implementation that preserves least privilege.

### Reliability

Maintain PostgreSQL as the authoritative durable job store.

Do not add Redis, RabbitMQ, Kafka or other infrastructure without clear necessity.

Do not change financial idempotency semantics.

---

# 12. IMPLEMENTATION WORKSTREAM F — SHARED CONFIGURATION

Standardize configuration across the application while preserving process-specific secrets.

Use typed parsing and validation where appropriate.

### Configuration areas

- Application environment.
- Bind addresses.
- Database connection settings.
- Connection pool budgets.
- Runtime log level.
- Request timeouts.
- Worker concurrency.
- Worker polling intervals.
- Shutdown deadlines.
- Provider runtime settings.
- Readiness requirements.

### Strict security requirements

- No production fallback credentials.
- No secrets committed to Git.
- No secrets inside built images.
- No credential leakage through logs.
- No shared superuser database connection.
- No universal runtime identity.
- No unrestricted provider secrets in customer API.
- No authentication signing keys outside their restricted process.
- No custody root keys outside the custody boundary.

Shared configuration utilities must not imply shared permissions.

### Database connection budgeting

Ensure that the combined connection pools of all running processes remain within PostgreSQL's configured connection capacity.

Document practical default budgets and how to adjust them.

Avoid excessive pool sizes.

---

# 13. IMPLEMENTATION WORKSTREAM G — COORDINATED DEPLOYMENT

Create a consistent, reproducible DeyPay deployment model.

The deployment should support:

- Next.js frontend.
- General Rust API.
- Authentication verifier.
- Provider webhook listener.
- Background workers.
- PostgreSQL.
- Custody signer as a separately controlled restricted component when approved.

### Required work

Implement appropriate deployment artifacts using the existing repository conventions.

Evaluate Docker Compose as an initial coordinated deployment baseline, since the repository already uses Compose for local PostgreSQL.

Keep the existing local development workflow operational.

A separate application overlay or deployment Compose file is acceptable if it reduces complexity.

### Required deployment capabilities

- Reproducible builds.
- Versioned build artifacts.
- Consistent source revision across deployable components.
- Controlled environment configuration.
- Secret mounts or equivalent secret injection.
- Correct internal networking.
- Minimal public port exposure.
- Health checks.
- Readiness-based startup.
- Graceful shutdown.
- Restart policies.
- Appropriate resource limits.
- Persistent database volumes.
- Controlled migration procedure.
- Database roles/grants initialization.
- Deployment verification.
- Documented rollback/recovery process.

### Security isolation

A coordinated deployment must not run every process using the same operating-system identity, credentials or database role.

Maintain appropriate privileges.

Custody must remain independently restricted.

### No invented hosting provider

Do not select or assume an unapproved cloud provider.

Make deployment artifacts portable where practical.

Do not claim live deployment without real environment evidence.

---

# 14. IMPLEMENTATION WORKSTREAM H — HTTPS INGRESS AND FRONTEND INTEGRATION

Preserve the existing Next.js frontend.

Inspect:

- `frontend/next.config.mjs`
- `frontend/middleware.ts`
- `frontend/lib/api.ts`
- `frontend/lib/server/session.ts`
- Existing authentication and API routing contracts.

Implement or document a cohesive ingress arrangement.

### Required routing

- Frontend requests route to Next.js.
- Ordinary customer API requests route to `deypay-api`.
- Privileged authentication paths route to `deypay-auth`.
- Provider webhook paths route to `deypay-provider-webhooks`.

Maintain a single trusted HTTPS origin for the customer application.

### Security

Preserve:

- HttpOnly cookies.
- Secure cookies.
- SameSite policies.
- CSRF controls.
- Origin validation.
- Proper proxy headers.
- Route isolation.
- Authentication verifier boundaries.
- Provider webhook authentication.

Do not introduce wildcard CORS or insecure cross-origin authentication.

Do not redesign the frontend.

Do not change DeyPay branding.

Do not break mobile or desktop layouts.

---

# 15. IMPLEMENTATION WORKSTREAM I — CUSTODY ISOLATION

The Secure Custody Foundation is already merged into the accepted baseline.

It is security-critical.

The `deypay-custody-signer` must remain separate.

### Preserve

- Restricted database identity.
- Private-key isolation.
- Cryptographic envelope protection.
- Administrative dual control.
- Freeze enforcement.
- Single-use signing authorization.
- Root-key protector separation.
- Recovery and rotation requirements.
- Fail-closed startup.

Do not combine the signer with:

- Customer API.
- General worker.
- Authentication verifier.
- Provider webhook listener.

Do not introduce or activate a production signer in this assignment.

Do not implement private-key export.

Do not enable live signing.

Include its deployment expectations in the architecture documentation without compromising its isolation.

---

# 16. IMPLEMENTATION WORKSTREAM J — PERFORMANCE AND SCALABILITY

Optimize for practical performance, not speculative benchmarks.

### API performance

- Preserve direct Rust application calls.
- Avoid unnecessary HTTP hops.
- Avoid repeated database queries where safe.
- Use appropriate database connection pools.
- Avoid blocking async runtimes.
- Avoid expensive operations in request handlers.

### Worker performance

- Avoid unnecessary sequential execution.
- Use bounded concurrency.
- Avoid busy polling.
- Preserve durable job claims.
- Avoid unnecessary external API calls.
- Prevent one job category from starving others.

### Database performance

- Respect transaction boundaries.
- Avoid unnecessary global locks.
- Preserve existing indexes.
- Use existing financial posting procedures.
- Avoid connection exhaustion.

### Scaling

Design for independently scaling stateless API processes and bounded worker instances.

Do not prematurely introduce distributed infrastructure.

### Measurement

Where useful, implement privacy-safe measurements for:

- Request latency.
- Job processing duration.
- Queue backlog.
- Failure/retry counts.
- Database connection pressure.
- Process readiness.

Do not invent performance measurements or claim improvements without evidence.

---

# 17. IMPLEMENTATION WORKSTREAM K — RELIABILITY AND FAILURE RECOVERY

Verify and improve:

- Process startup failures.
- Missing configuration.
- Dependency unavailability.
- Worker crashes.
- Job retries.
- Lease expiration.
- Database reconnect behavior.
- Service shutdown.
- Restart recovery.
- Interrupted external requests.
- Partial deployment failures.
- Database migration failures.

### Requirements

An unexpected worker restart must not permanently lose durable jobs.

A failed job handler must not silently disable unrelated workloads.

A deployment restart must not create duplicate financial activity.

Shutdown must stop claiming new work and allow existing work to complete or recover safely.

Keep transient provider outages from unnecessarily taking down unrelated components.

Do not bypass financial safety controls to improve availability.

---

# 18. IMPLEMENTATION WORKSTREAM L — DATABASE SECURITY

Inspect existing roles and grants in:

`infrastructure/postgres/`

Preserve the financial and security permissions already established.

### Requirements

- No broad superuser runtime.
- No universal application role.
- No unintended PUBLIC grants.
- No custody access from customer API.
- No authentication signing privileges in customer API.
- No provider webhook credential sharing.
- No direct ledger mutation outside approved financial operations.
- No unnecessary schema changes.

If new database functions or roles are genuinely necessary, follow the existing migration and grant conventions.

Do not edit previously accepted migrations.

Verify migration compatibility and role grants.

Test unauthorized access paths.

---

# 19. MANDATORY TESTING

Add automated tests appropriate to every changed architectural boundary.

### Runtime tests

- Configuration validation.
- Startup behavior.
- Missing dependencies.
- Graceful shutdown.
- Liveness/readiness semantics.
- Secret-safe errors.

### Worker tests

- Independent scheduling.
- Bounded concurrency.
- No job starvation.
- Failure isolation.
- Retry correctness.
- Lease safety.
- Duplicate claim prevention.
- Restart recovery.
- Proper shutdown.
- No unbounded task growth.

### Authentication tests

- Login.
- Session validation.
- Refresh.
- Logout.
- Revocation.
- Secure-cookie handling.
- Restricted database roles.

### Provider tests

- Webhook verification.
- Provider event persistence.
- Duplicate event handling.
- Provider worker recovery.
- Correct credential isolation.

### Financial tests

- Ledger balance invariants.
- Wallet ownership.
- Internal transfers.
- Existing financial activation gates.
- Custody privilege boundaries.
- Signing disabled state.

### Deployment tests

- Build artifacts.
- Correct executable startup.
- Configuration validation.
- Health checks.
- Ingress routing.
- Correct runtime roles.
- No secrets embedded in artifacts.
- Compose validation, if applicable.

Do not fabricate production deployment evidence.

---

# 20. GITHUB ACTIONS VERIFICATION

The local workstation has approximately 8GB RAM.

Use GitHub Actions for comprehensive builds and tests.

Local checks should be lightweight.

Verify:

- Rust formatting.
- Rust compilation.
- Clippy.
- Rust unit tests.
- PostgreSQL integration tests.
- Authentication regressions.
- Worker tests.
- Provider tests.
- Custody tests.
- Existing ledger and wallet tests.
- Frontend lint.
- Frontend type checking.
- Frontend build.
- Frontend tests.
- Deployment configuration validation.

Do not introduce redundant CI workflows.

Fix actual failures.

Only report CI success if it was verified on the exact final commit.

---

# 21. PHASE 9 COMPATIBILITY

Claude is currently finishing the Phase 9 Stablecoin Deposits implementation.

This assignment must not interfere with that work.

Phase 9 introduces or extends:

- Deposit event processing.
- Deposit verification.
- Ledger-credit workflow.
- Deposit reconciliation.
- Deposit APIs.
- Mobile-first and desktop deposit interfaces.

### During parallel development

- Work against the existing accepted baseline.
- Do not copy incomplete Phase 9 code.
- Do not create placeholder deposit workers.
- Do not modify Claude's branch.
- Preserve interfaces designed for additional durable workers.

### After Phase 9 merges

The user will synchronize your branch with the updated `main`.

When notified:

1. Inspect the newly integrated deposit implementation.
2. Identify compatibility issues.
3. Integrate deposit handlers into the consolidated worker scheduling model where appropriate.
4. Preserve exact-once deposit crediting.
5. Preserve customer eligibility and restriction locking.
6. Preserve provider verification boundaries.
7. Preserve ledger transaction integrity.
8. Preserve frontend API routing.
9. Add or adjust relevant tests.
10. Rerun the complete relevant CI suite.

Do not merge your PR until Phase 9 integration has been verified.

---

# 22. DOCUMENTATION AND ARCHITECTURAL DECISIONS

Update documentation accurately.

Relevant files may include:

- `AGENTS.md`
- `docs/02-SYSTEM-ARCHITECTURE.md`
- `docs/07-TEST-STRATEGY.md`
- `docs/engineering/HANDOFF.md`
- `docs/engineering/PROGRESS.md`
- `docs/engineering/TASKS.md`
- `docs/engineering/BLOCKERS.md`
- `docs/engineering/DECISIONS.md`
- `docs/engineering/CODEBASE-MAP.md`
- `docs/engineering/LOCAL-DEVELOPMENT.md`

Create or update one authoritative runtime/deployment document if appropriate.

### Documentation must cover

- Final runtime architecture.
- Service inventory.
- Process isolation rationale.
- Shared configuration.
- Worker orchestration.
- Runtime database roles.
- Deployment structure.
- Build and release procedure.
- HTTPS routing.
- Environment requirements.
- Startup/shutdown behavior.
- Recovery and rollback.
- Scaling guidance.
- Monitoring requirements.
- Future Phase 9 integration.
- Outstanding production deployment requirements.

Avoid duplicate or contradictory architectural documentation.

Preserve historical task status and existing release blockers.

---

# 23. MANDATORY SELF-REVIEW

Before delivery, independently review the implementation for:

1. Privilege escalation.
2. Secret leakage.
3. Authentication boundary violations.
4. Custody boundary violations.
5. Provider credential exposure.
6. Broken database role isolation.
7. Worker race conditions.
8. Duplicate job execution.
9. Task starvation.
10. Deadlocks.
11. Excessive PostgreSQL connections.
12. Improper retries.
13. Unsafe shutdown.
14. Lost durable work.
15. Deployment routing defects.
16. Broken session cookies.
17. Incorrect health checks.
18. Unnecessary infrastructure complexity.
19. Performance regressions.
20. Financial activation bypass.
21. Frontend/backend compatibility issues.
22. Future Phase 9 integration risks.

Fix any confirmed issues within scope.

Do not introduce unrelated refactoring.

---

# 24. DEFINITION OF DONE

The assignment is complete when:

### Architecture

- DeyPay remains a cohesive modular monolith.
- Genuine operational fragmentation has been addressed.
- Existing security boundaries remain intact.
- Internal communication is efficient.
- No unnecessary microservices have been added.

### Runtime

- Service initialization is consistent.
- Configuration validation is reliable.
- Shutdown behavior is controlled.
- Health checks accurately represent process state.
- Logging conventions are consistent.

### Workers

- Job categories are independently scheduled where appropriate.
- Concurrency is bounded.
- Retry and lease guarantees remain correct.
- Worker privileges remain appropriately isolated.
- Existing jobs remain durable across restarts.

### Deployment

- One coordinated deployment contract exists.
- Application artifacts use consistent versions.
- Security-sensitive secrets remain separated.
- HTTPS routing is clearly defined.
- PostgreSQL connections and roles are properly managed.
- The current local development workflow remains functional.

### Verification

- Existing functionality remains intact.
- Relevant automated tests pass.
- Required GitHub Actions checks pass.
- No unauthorized financial activation occurs.
- Documentation is updated.
- The branch is ready for review.

If external hosting details are unknown, complete portable deployment artifacts and document the unresolved environment-specific requirements rather than guessing.

---

# 25. FINAL DELIVERY

Work exclusively on:

`refactor/deypay-runtime-consolidation`

Implement the changes in coherent commits.

Push completed changes to this branch.

Prepare one pull request targeting `main`.

Suggested title:

**refactor: consolidate DeyPay runtime and deployment architecture**

Do not merge the PR.

### Final report

Provide:

1. Starting commit SHA.
2. Final commit SHA.
3. PR link, if created.
4. Service fragmentation identified.
5. Exact architectural changes.
6. Processes intentionally kept isolated.
7. Worker scheduling improvements.
8. Configuration changes.
9. Deployment files created or modified.
10. Database permissions affected.
11. Frontend and ingress compatibility.
12. Tests added.
13. GitHub Actions run URLs.
14. Documentation updated.
15. Phase 9 integration status.
16. Remaining production deployment requirements.
17. Independent review recommendations.

Do not claim a PR was opened if your GitHub access does not permit it. In that case, provide the branch comparison link and proposed PR description.

---

# 26. FINAL DIRECTIVE

Proceed immediately with DeyPay's service and runtime architecture consolidation.

The worktree and branch are already prepared.

Do not perform Git branch setup.

Do not wait for Claude's Phase 9 work to finish.

Implement everything independent of Phase 9 now.

Your objective is to make DeyPay operate as one coordinated, scalable and professionally deployable application rather than a collection of unnecessarily fragmented services.

Preserve:

- Existing Rust modular-monolith structure.
- Authoritative PostgreSQL financial ledger.
- Authentication security isolation.
- Provider webhook security isolation.
- Custody signing isolation.
- Existing wallet and transaction functionality.
- Financial authorization and activation controls.
- Provider-independent architecture.
- Next.js frontend contracts.

Deliver:

- Standardized runtime management.
- Improved independently scheduled background workers.
- Coordinated configuration.
- Reproducible application deployment.
- Unified HTTPS ingress contract.
- Reliable health checks.
- Graceful shutdown and recovery.
- Practical scalability.
- Comprehensive tests.
- Updated engineering documentation.

Once Phase 9 is merged and the user updates this branch from `main`, integrate its accepted functionality and verify the entire system.

**Deliver a production-intended runtime architecture that is secure, simple to operate, maintainable, scalable and ready for DeyPay's full OnSwitch integration.**