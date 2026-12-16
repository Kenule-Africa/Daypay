# Batch 6 requirements from the administrative platform

Batch 5 builds and tests the administrative platform but does not route or activate it in any hosted environment. The production runbook is [HARMONWEB-PRODUCTION.md](../deployment/HARMONWEB-PRODUCTION.md). The requirements below remain the behaviour that runbook has to provide.

## Hosting and routing

1. **Separate origin.** Serve the console at `https://admin.deypay.app`. Today it runs under `/admin` in the customer web app and calls `/api/v1/admin/*` on the same origin. Route `admin.deypay.app` to the same Next.js and API containers, and set `ADMIN_ADMIN_ORIGIN=https://admin.deypay.app`. The admin API refuses any other `Origin` on state-changing requests (`ORIGIN_REFUSED`).
2. **Keep the customer origin out.** On `deypay.app`, return 404 for `/admin` and `/api/v1/admin/` once the admin host is live, so the console is reachable only on its own host.
3. **Cookie scope.** `__Host-deypay_admin` is host-only (`Path=/`, `Secure`, `HttpOnly`, `SameSite=Strict`, no `Domain`, no `Max-Age`). On a separate host it is never sent to `deypay.app`. While both share a host, as in local, the customer and admin cookies are distinct and neither authenticates the other's API.
4. **Optional network restriction.** Consider an IP allowlist or identity-aware proxy in front of `admin.deypay.app`. This adds to the application's own MFA and authorization and does not replace them.

## Secrets and logins

5. **`ADMIN_MFA_KEY`** comes from the production secret store. Generate it once as exactly 32 random bytes, hex-encoded (`openssl rand -hex 32`, 64 characters; an all-zero or malformed key stops the lane), keep it out of Git and backups of the application tree, and back it up separately. Losing it forces every administrator to be reset (see [PROVISIONING](PROVISIONING.md) §6).
6. **Per-lane login.** Provision a dedicated login for the admin lane (for example `deypay_admin_api`; local uses `docker_admin`, and the hosted staging bootstrap does not create one yet) as a member of `deypay_admin_gateway` only: no owner, superuser, `CREATEROLE` or `BYPASSRLS`. Give it its own password and a `ADMIN_DATABASE_URL` with `sslmode=verify-full`. Size `DEYPAY_POOL_BUDGET` for the admin pool of 3.
7. **Bootstrap** the first two administrators with `deypay-admin bootstrap` from the DBA workstation under a change ticket. Never put `DEYPAY_ADMIN_BOOTSTRAP_DATABASE_URL` into the service environment.

## Proxy and logging

8. **No token or body logging.** The reverse proxy must not log request bodies on `/api/v1/admin/auth/*` (passwords, TOTP and recovery codes) or the `Cookie` header. Invitation tokens travel in the URL fragment and never reach the proxy, but the redaction already required for `/pay/<token>` applies to every host.
9. **Rate limits.** Keep the nginx `admin_auth` zone (20 requests per minute per address, burst 20) in front of the credential steps, plus the database limits (10 sign-ins per address per 15 minutes, 120 per minute overall, lock after 5 second-factor failures). If a CDN or proxy sits in front, make `X-Forwarded-For` trustworthy (`set_real_ip_from` only for that proxy), so one address cannot exhaust another's allowance.
10. **Headers.** Keep `Cache-Control: private, no-store`, `X-Robots-Tag: noindex, nofollow` and `Referrer-Policy: no-referrer` on the admin host, along with the CSP from `frontend/middleware.ts`.

## Activation and operations

11. **Reconciliation worker.** `ADMIN_RECONCILIATION_ENABLED=true` lets the admin lane run queued reconciliation requests. It is read-only against the ledger, and each run is bounded by a 240 s statement timeout. Enable it after the first production reconciliation has been reviewed by hand.
12. **Monitoring.** Alert on `ACCOUNT_LOCKED`, `MFA_REPLAY_REFUSED` and repeated `SIGN_IN_REFUSED` events, any `FINANCIAL_OPERATIONS_SUSPENDED`, and approvals expiring unanswered. The audit log and `admin.auth_events` hold these. There is no external alert channel yet.
13. **Clock.** TOTP accepts ±30 seconds. Keep the API hosts on NTP.
14. **Browser tests.** Batch 5 tests the API journey end to end in CI (`scripts/admin-journey.mjs`) and the console's structure with unit tests. A full browser test of the console at phone and desktop widths, run against the release stack, is still to be added.

## Database roles and operator bindings

15. **Roles.** Install `infrastructure/postgres/admin-roles.psql` and `admin-grants.psql` with the other role scripts; `scripts/docker-local.sh` and `infrastructure/runtime/database.sh` already apply the `admin` module in their role and grant loops. `deypay_admin_owner` (NOLOGIN) owns the admin functions; `deypay_admin_gateway` (NOLOGIN) may only execute the admin interface; the lane login is a member of the gateway alone.
16. **Operator binding needs no per-person database login.** Administrators act through `admin.bind()`, which records the operator from a verified session for one transaction. `ledger.operator_logins` stays for the existing human database logins and is not needed for console users.
17. **Readiness enforces the boundary.** `/health/ready` on the admin lane fails unless its login is a gateway member that can execute `admin.bind`, cannot use the `ledger` schema or read `admin.sessions`, holds no other role, is not the database owner, and has no superuser, `CREATEROLE`, `CREATEDB`, replication or `BYPASSRLS` attribute.

## First identities and permissions

18. **Two independent people.** Bootstrap two administrators who are different people with separate devices and authenticators, both with `PLATFORM_ADMINISTRATION`. Without a second person no account, role grant, reset or restore can be approved.
19. **Grant operational roles through approvals.** Add `SECURITY_OPERATIONS`, `COMPLIANCE_OPERATIONS`, `FINANCE_OPERATIONS` and the others afterwards through `ROLE_GRANT` requests, so they are audited and approved by a second person. Give each financial approval permission to at least two people, so maker-checker never stalls.
20. **No source change is needed** to create, reset or remove an administrator.

## TLS, backup and restore

21. **TLS.** Serve `admin.deypay.app` over TLS 1.2+ only with HSTS. The `__Host-` cookie requires HTTPS. The lane connects to PostgreSQL with `sslmode=verify-full` through the relay, as every lane does.
22. **Backups.** The `admin` schema (administrators, sealed MFA secrets, hashed recovery codes, sessions, approvals, suspensions, audit) is in the main database backup. `ADMIN_MFA_KEY` is not, and must be backed up separately. A restore without the matching key needs every administrator reset.
23. **After a restore,** end all administrative sessions (they are restored as they were), confirm that active suspensions are still wanted, and re-check pending approvals before anyone decides them.

## Health checks and smoke tests

24. **Health.** `/health/live` and `/health/ready` on the admin lane, plus `/api/v1/admin/auth/session` through the ingress. Without a cookie it answers 401; if it answers 503, the lane is disabled or not ready.
25. **Smoke test after each deployment** (no money moves):
    - Sign in as an administrator, including TOTP. Check that a replayed code is refused, and that `/admin` without a cookie redirects to sign-in.
    - Open the overview and the audit log, and check that the sign-in event appears.
    - Request a harmless approval (for example a role grant to a test administrator), cancel it, and check the audit entries.
    - Confirm that `Origin: https://deypay.app` is refused on a state-changing admin request.
    - CI runs the same journey with `scripts/admin-journey.mjs` against the release stack.

## DEC-056 · Treasury & revenue acceptance

Inspect the three read cards, incident history, latest route positions and selected order period at phone and desktop widths. Distinguish unavailable, stale and exact zero. A missing route observation makes the aggregate unavailable. Compare per-asset and network amounts with the report, account 1150 treasury, 1180 pending settlement and 1170 uncollected custody. Check matched, ambiguous and unmatched receipts separately from final collection. Verify only eligible Finance sessions can schedule a failed read. Confirm the existing reconciliation link and permissions.
