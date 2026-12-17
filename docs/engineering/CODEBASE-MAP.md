# Codebase map

| Location under backend | Responsibility |
|---|---|
| crates/deypay-core/src | Customer profiles, wallets, transfers, payments and compliance. `administration/` is the table-driven `/api/v1/admin/*` interface over the `admin` schema (Batch 5). Notification centre, reports and alert settings endpoints (DEC-060) and webhook evidence endpoints (DEC-061) are entries there. `experience/sync.rs` is the real-time `/api/v1/events` stream (DEC-061). Add assigned future products under products/<product>. |
| crates/deypay-auth/src | Identity, credentials, sessions, proof confirmation, browser authorization, verification and recovery. `admin/` holds administrative sign-in, TOTP, MFA secret sealing, recovery codes and the operator binding helpers (Batch 5). |
| crates/deypay-finops/src | Ledger, deposits, withdrawals, execution, settlement evidence and webhook handling. `deposits/discovery.rs` is independent chain discovery and `webhooks/evidence.rs` the webhook-evidence keyring (DEC-061). |
| crates/deypay-providers/src | Provider contracts, OnSwitch adapter and Resend mail adapter. |
| crates/deypay-shared/src | Configuration, exact value types, PostgreSQL pools, common errors and telemetry. `notifications/admin.rs` renders administrative alert emails (DEC-060). |
| crates/deypay-runtime/src | Private HTTP handlers, public routing, credential projection, process supervision, workers and readiness. `routing/admin.rs` is the `deypay-admin` process (admin lane, bootstrap command, reconciliation worker, DEC-060 alert run, DEC-061 evidence expiry). `isolation/mod.rs` installs the evidence key files (active key to webhooks, all to admin). |
| crates/deypay-custody/src | Restricted signer, key handling and wallet provisioning. Linked only by the custody workload. |
| migrations | Authoritative SQLx history and financial state machines. |
| tests | Cargo-registered HTTP, security, financial and persistence regressions. |

Versioned PostgreSQL role and grant installers are in `infrastructure/postgres`. Docker packaging lives in `backend/Dockerfile`, `frontend/Dockerfile` and `compose.yaml`. The release build and Windows entrypoints are documented in [local operations](LOCAL-DEVELOPMENT.md). The test-only database definition is `infrastructure/postgres/compose.test.yaml`. The owner-supplied provider references are in `docs/providers/Switch-Docs`.

Review exact per-file moves, additions and removals with `git diff --name-status --find-renames 28b6a65..HEAD`. The old layer-based API, worker, application, domain, common and infrastructure crates are replaced by the six named modules. The separate custody image, its entrypoint, the old container-per-worker release manifest and its ingress template are retired. PostgreSQL migration history, custody cryptography, journal posting, chain evidence, operator gates and the customer frontend are retained.
