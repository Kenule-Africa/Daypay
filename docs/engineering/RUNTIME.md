# Backend runtime

One Linux image, `deypay-api`, serves one public HTTP port per instance. PostgreSQL holds the authoritative ledger, sessions, queues, idempotency records and leases. Each replica connects to the same database through independently authenticated pools. Migrations run under an administrative identity outside the service.

| Process | UID | Authority |
|---|---:|---|
| Supervisor | 0 | Projects allowlisted inputs, drops groups and capabilities, starts and drains the children |
| Gateway | 10108 | Public HTTP, bounded nginx connections, routing to protected Unix sockets |
| Core | 10101 | Customer routes, authenticated challenges, submission using an existing proof |
| Auth | 10102 | Credentials, sessions, recovery and confirmation of transaction-bound proofs |
| FinOps webhook intake | 10103 | Raw-body OnSwitch HMAC and durable inbox |
| Email / provider jobs | 10104 / 10105 | Separate delivery and provider-operation logins |
| Deposit credit / withdrawal execution / chain evidence | 10107 / 10109 / 10110 | Separate grants, bounded batches and database-owned gates |
| Identity verification (KYC) | 10112 | Didit sessions and decisions only; `deypay_kyc_worker`, `DIDIT_API_KEY` and nothing financial |
| Custody | 10111 | Private signer crate, restricted executable, KEK file and signer login |
| Administrative API | 10115 | `deypay-admin`: `/api/v1/admin/*` only, the MFA sealing key file, `deypay_admin_gateway` login (pool 3), bounded reconciliation worker; nothing customer, provider, signing or custody |
| PostgreSQL relay | 10113 | Forwards bounded Unix connections to the configured database host and port |

Core, Auth, webhook intake and the deposit processor use a Linux syscall filter allowing only Unix sockets. SQLx retains the real database hostname for end-to-end TLS validation through the relay. The gateway strips cookies and Authorization from webhook traffic. Disabled Auth and webhook listeners return 503. The supervisor terminates the instance on a required child exit. Configure platform restart and allow the full shutdown grace. The running workers use PostgreSQL leases and the existing idempotency and reconciliation mechanisms.

Supply `APP_ENV`, `CORE_DATABASE_URL` and an optional comma-separated `DEYPAY_LANES` from auth, webhooks, email, provider, deposits, withdrawals, chain, kyc, custody, admin. Do not list `core`; it always runs. Hosted registration is `CORE_DEYPAY_REGISTRATION_MODE=published` after `production.sh registration` installs a final legal release. Local and test stay on `sandbox`. Prefix each workload's existing setting with its uppercase lane name. For example, use `WEBHOOKS_ONSWITCH_SERVICE_KEY` and `PROVIDER_ONSWITCH_SERVICE_KEY` independently. Each active lane needs its own `<LANE>_DATABASE_URL` on the same database. Supply `AUTH_SIGNING_KEY` or multiline `CUSTODY_KEK` only for the matching enabled lane. The supervisor writes protected files for their owners. Set `DEYPAY_POOL_BUDGET` per replica and size PostgreSQL for the sum, including operational and administrative connections. Port defaults to 8000 and honors `PORT`.

In `local` and `test`, `EMAIL_EMAIL_PROVIDER=outbox` lets the Email workload write messages to the `outbox` volume at `/var/lib/deypay/outbox`. The supervisor gives that directory to UID 10104 with mode 0700 and sets `EMAIL_OUTBOX_DIR` itself. The setting is refused in staging and production. The read-only `/opt/deypay/screening` mount provides the password-screening digests. Core and Auth verify them against `DEYPAY_SCREENING_SHA256`. `DEYPAY_SCREENING_VALID_UNTIL_UNIX` is required in hosted environments and ignored in `local` and `test`. A missing, corrupted or expired dataset does not stop startup: registration and reset completion return 503 until a verified dataset is restored, which the processes detect without a restart. [Local email outbox](LOCAL-EMAIL-VERIFICATION.md)

HTTP liveness is available at `/health/live`; readiness is at `/health/ready`. The public production proxy returns 404 for those paths. Check custody separately with its signer login and verify external provider evidence before activation. Details of financial eligibility, approval, balances and settlement remain in the ledger and security specifications. [Local operations](LOCAL-DEVELOPMENT.md) · [Production](../deployment/HARMONWEB-PRODUCTION.md)

`DEYPAY_TRUSTED_PROXY`, when set, is one IPv4 address or a /24–/32. The gateway then takes `X-Real-IP` only from that peer and uses it for the edge rate limits. Any other value is rejected at startup. Leave it unset on the local stack. Production sets `172.30.10.8`, the ingress address on the edge network. Client-supplied forwarding headers are replaced by the public Nginx with the TCP client.

## DEC-061 settings — deposit discovery and webhook evidence

| Setting | Lane | Meaning |
|---|---|---|
| `CHAIN_DEPOSIT_DISCOVERY_ENABLED` | chain | Discovery runs with the chain observer unless `false` |
| `CHAIN_DEPOSIT_DISCOVERY_INTERVAL_SECONDS` | chain | 15–3600, default 60: spacing of completed scans of one address |
| `CHAIN_DEPOSIT_DISCOVERY_LOOKBACK_BLOCKS` | chain | 0–1 000 000, default 43 200 (about one day of Polygon): a new address's first scan |
| `CHAIN_DEPOSIT_DISCOVERY_RANGE_BLOCKS` | chain | 1–10 000, default 2 000: blocks per `eth_getLogs` request |
| `CHAIN_DEPOSIT_DISCOVERY_ACCOUNT_REFRESH_SECONDS` | chain | 60–86 400, default 900: how often each Solana owner's token accounts are listed again; a new transaction on the owner address forces it sooner |
| `WEBHOOK_EVIDENCE_KEYS` | webhooks, admin (unprefixed, like `CUSTODY_KEK`) | `vN:<64 hex>[,vM:<64 hex>…]`, newest first. The supervisor writes `/run/deypay/webhooks-DEYPAY_WEBHOOK_EVIDENCE_KEYS_FILE` with only the active key and `/run/deypay/admin-…` with the whole set, mode 0400. An invalid file stops the webhook listener; a missing one leaves evidence off and raises `WEBHOOK_EVIDENCE_MISSING`. Generate and rotate only with `production.sh webhook-evidence-key init|rotate`; never reuse another key |

Discovery also needs the existing `CHAIN_CHAIN_OBSERVER_ENABLED=true` and `CHAIN_POLYGON_RPC_URL` and/or `CHAIN_SOLANA_RPC_URL`. The chain lane's settings take the `CHAIN_` lane prefix, so the observer switch is written `CHAIN_CHAIN_OBSERVER_ENABLED`.

## Batch 5 settings — administrative API (DEC-044 – DEC-048)

| Setting | Meaning |
|---|---|
| `ADMIN_DATABASE_URL` | The admin lane login: a member of `deypay_admin_gateway` only, never an owner or superuser |
| `ADMIN_ORIGIN` | The console's HTTPS origin (`https://admin.deypay.app` in production; `https://localhost:<port>` locally). State-changing requests from any other `Origin` are refused, and invitation links are built from it |
| `ADMIN_MFA_KEY` | Secret; the supervisor writes it to `/run/deypay/admin-DEYPAY_ADMIN_MFA_KEY_FILE`, readable by uid 10115 alone. Seals TOTP secrets (AES-256-GCM). Rotating it requires resetting every administrator |
| `ADMIN_RECONCILIATION_ENABLED`, `ADMIN_RECONCILIATION_POLL_SECONDS` | Run queued reconciliation requests (off by default; 240 s statement timeout per run) |

Without its settings the lane starts disabled and `/api/v1/admin/*` answers 503. First administrators are created out of band by the database administrator with `deypay-admin bootstrap` and `DEYPAY_ADMIN_BOOTSTRAP_DATABASE_URL`, which never belongs in the service environment. See [provisioning](../admin/PROVISIONING.md) and the [Batch 6 requirements](../admin/BATCH6-REQUIREMENTS.md).

## Batch 3 settings (DEC-040 – DEC-042)

Each setting takes its lane prefix. Secrets come from the private runtime file only.

| Lane | Setting | Meaning |
|---|---|---|
| email | `EMAIL_PROVIDER=brevo`, `BREVO_API_KEY`, `BREVO_SENDER_NAME`, `BREVO_SECURITY_SENDER`, `BREVO_TRANSACTION_SENDER` | Brevo HTTP API; the two senders must be verified in Brevo |
| email | `EMAIL_NOTIFICATIONS_ENABLED=true`, `EMAIL_NOTIFICATION_BATCH`, `NOTIFICATION_APP_BASE_URL` | Turns on the notification mailer (`deypay_notification_mailer`); links use the HTTPS app origin |
| webhooks | `BREVO_WEBHOOK_TOKEN` | 32–256 printable characters, sent by Brevo in `X-DeyPay-Webhook-Token` |
| webhooks | `DIDIT_WEBHOOK_SECRET` | Didit's webhook secret key (HMAC-SHA256) |
| kyc | `DIDIT_API_KEY`, `DIDIT_WORKFLOW_ID`, `DIDIT_ENVIRONMENT` (`sandbox`/`production`), `DIDIT_CALLBACK_URL`, `DIDIT_TIMEOUT_SECONDS`, `WORKER_POLL_MS` | The KYC worker; pool of 2. The callback is the HTTPS `/app/verification` page |

The FinOps webhook listener starts when any of OnSwitch, Brevo or Didit webhooks is configured. A missing setting keeps that capability off; nothing falls back to a mock. Remember-me is set per authentication release in `identity.auth_policy.remember_seconds`.

## Environments and the provider declaration

DEYPAY runs in two environments: `local`, which uses OnSwitch sandbox credentials, and `production`, which uses live credentials (DEC-028). Automated tests use ephemeral GitHub Actions databases. There is no acceptance or staging mode.

Each database declares its provider environment once, in `integrations.provider_environment`. The declaration is never updated or deleted.

- **Local.** Run `dp provider-env sandbox`.
- **Production.** The database administrator runs the following once, under change control, before any provider-facing lane is enabled:

```sql
INSERT INTO integrations.provider_environment(environment) VALUES ('production');
```

The worker lanes `provider`, `deposits`, `withdrawals` and `chain` each read `integrations.environment_status()` at start and every 30 seconds.

- **Readiness.** A lane reports not ready while the declaration is missing or differs from the lane's `*_ONSWITCH_ENVIRONMENT`.
- **Jobs.** The lane runs no jobs in that state.
- **Logs.** It logs the corrective action every five minutes.

Do not suppress this check, and do not change the declaration to pass it. A lane whose jobs fail five times in a row also reports not ready until a job succeeds.

Batch 4 adds no process. The `withdrawals` lane also projects customer notifications from the outbox. The `email` lane's delivery worker (Batch 3) uses the separate login `deypay_notification_mailer` to claim and finish queued notification email, and needs `NOTIFICATION_APP_BASE_URL` (HTTPS; `https://deypay.app` in production) for links. Core serves notifications, payment requests and support cases with its existing login.

Batch 2 payments add no process or setting. The `withdrawals` lane answers Core's queued quote, directory and lookup requests and executes payment orders. The `chain` lane verifies funding transfers and revenue receipts. Core still holds no provider credential.

DEC-057 adds no process, setting or credential. Inside the `withdrawals` process the one worker (one OnSwitch client, shared by clone with DEC-056's read pause) runs three independent loops, each sequential and each reporting to lane health: `withdrawal_execution` (withdrawal executor, payment order polling, history recovery, revenue reads), `provider_requests` (Core's queued quote, directory and lookup requests only) and `notification_projection` (outbox to in-app notifications). A slow provider call in one loop no longer delays the others. All three use the existing `withdrawals` login and pool (2 connections in production): every database call is one short transaction and no connection is held during a provider call, so the loops only queue briefly for a connection.

DEC-058 adds no process, setting or credential. The provider worker (`deypay_provider_worker`) also reads OnSwitch coverage for NG/NGN on and off ramp at most every 30 minutes (first at startup) and records it through `integrations.record_provider_coverage`, the one new function in its interface; its readiness probe requires exactly that interface. A failed read is logged (`Provider coverage unavailable`) and changes nothing; recorded bands stop applying after two hours without confirmation.

DEC-059 adds one optional setting, `WITHDRAWALS_ONSWITCH_PAYMENT_CALLBACK_URL` (sent as `callback_url` with each payment initiation; HTTPS only in production), and no process or credential.

DEC-060 adds no process or credential. The `admin` lane (`deypay-admin`, gateway login) runs `admin.run_alerts` every `ADMIN_ADMIN_ALERTS_POLL_SECONDS` (default 60, 15–600); `ADMIN_ADMIN_ALERTS_ENABLED=false` stops it. It records `DEYPAY_RELEASE_REVISION` (the image sets `ADMIN_DEYPAY_RELEASE_REVISION` from its build revision) in each run. The `email` lane's mailer (`deypay_notification_mailer`) gains `withdrawals.claim_admin_emails` and `withdrawals.finish_admin_email` and a second loop, `admin_alert_email`, enabled when `EMAIL_NOTIFICATION_ADMIN_BASE_URL` is a valid origin (an invalid value fails startup; a missing one logs `admin_alert_email_not_configured` and keeps the queue). Its readiness probe requires both functions. The mailer reads no admin table.

The custody signer reads its KEK set from the protected file that the supervisor writes. `CUSTODY_KEK` holds comma-separated `reference=hex` records, and the file holds one record per line. Inject the value through the platform's secret store; it is never logged.

## Corporate read incidents · DEC-056

No new process, secret or toggle. The FinOps payment executor uses PostgreSQL scheduling. `bash scripts/production.sh monitor` prints corporate read state and retry time separately from service health. Inspect failed attempts by provider, operation, classification, HTTP status where available, count, next attempt and correlation ID. Audit events `REVENUE_SYNC_FAILED` and `REVENUE_SYNC_RECOVERED` capture classification changes. A deferred read emits no per-loop warning. Review stale routes and cases even when probes pass. Never collect raw responses or secrets.

### DEC-056 database grants

`withdrawal-grants.psql` explicitly revokes the old `record_revenue_wallet`, `record_revenue_balances` and `record_revenue_receipts` entry points. The owner executes them within `finish_revenue_sync` only after checking the wallet, operation and lease. Startup rejects extra security-definer privileges. The admin owner has read-only access to the route identifiers, partial-read time and checkpoint for monitoring. The existing chain verifier and wallet configuration roles remain separate.

## Recovery back-off · DEC-062

No new environment variable. Back-off intervals (lookups 15 s to 1 h, reconciliation 2 to 60 min, failed reads 30 s to 30 min; recovery and failed-read delays carry ±20 % jitter) are database policy in migration `202612190001`. The executor and verifier need the new grants in `withdrawal-grants.psql` (readiness checks them).
