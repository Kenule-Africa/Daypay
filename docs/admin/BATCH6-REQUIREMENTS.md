# Batch 6 requirements from the administrative platform

Batch 5 builds and tests the administrative platform but does not route or activate it in any hosted environment. Batch 6 (production) must do the following before anyone uses it outside `APP_ENV=local`.

## Hosting and routing

1. **Separate origin.** Serve the console at `https://admin.deypay.app`. Today it runs under `/admin` in the customer web app and calls `/api/v1/admin/*` on the same origin. Route `admin.deypay.app` to the same Next.js and API containers, and set `ADMIN_ADMIN_ORIGIN=https://admin.deypay.app`. The admin API refuses any other `Origin` on state-changing requests (`ORIGIN_REFUSED`).
2. **Keep the customer origin out.** On `deypay.app`, return 404 for `/admin` and `/api/v1/admin/` once the admin host is live, so the console is reachable only on its own host.
3. **Cookie scope.** `__Host-deypay_admin` is host-only (`Path=/`, `Secure`, `HttpOnly`, `SameSite=Strict`, no `Domain`, no `Max-Age`). On a separate host it is never sent to `deypay.app`. While both share a host, as in local, the customer and admin cookies are distinct and neither authenticates the other's API.
4. **Optional network restriction.** Consider an IP allowlist or identity-aware proxy in front of `admin.deypay.app`. This adds to the application's own MFA and authorization and does not replace them.

## Secrets and logins

5. **`ADMIN_MFA_KEY`** comes from the production secret store. Generate it once with at least 32 random bytes, keep it out of Git and backups of the application tree, and back it up separately. Losing it forces every administrator to be reset (see [PROVISIONING](PROVISIONING.md) §6).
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
