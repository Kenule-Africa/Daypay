# Deploying DeyPay on Render and Vercel

Practical guide for a **sandbox** deployment of this repository, with the backend on Render and the Next.js frontend on Vercel, followed by the steps to promote it to production.

Render staging has all 28 migrations through `202612050001`. On the PR #36 merge, preflight and authentication grants passed. The ledger grant transaction failed. The stablecoin registry and final financial-gate verification still await staging evidence. [Ledger grant run](https://github.com/Kenule-Africa/Daypay/actions/runs/47412948631) · [Activation blockers](../engineering/BLOCKERS.md)

The guide relies on these repository references:

- [RUNTIME.md](../engineering/RUNTIME.md): process inventory and release contract.
- [AUTHENTICATION-RELEASE.md](../engineering/AUTHENTICATION-RELEASE.md): verifier, sessions and login policy.
- [WALLET-OPERATIONS.md](../engineering/WALLET-OPERATIONS.md): custody, withdrawals, activation and incidents.
- [CUSTODY.md](../engineering/CUSTODY.md): signer and key handling.

Never put real secrets in this file, in Git or in CI logs. Every value below is a placeholder such as `<like-this>`.

**Platform behaviour to confirm.** A few steps depend on how Render or Vercel behaves. They are marked **(confirm on the platform)**: check them against the platform's current documentation in the dashboard before relying on them.

---

## 1. Prerequisites and accounts

| Account or tool | Used for |
|---|---|
| GitHub access to `Kenule-Africa/Daypay` | Render and Vercel deploy from the repository. |
| Render workspace | Rust services, workers, the custody signer and PostgreSQL. |
| Vercel team or project | The Next.js frontend. |
| A domain you control, for example `<app.example.com>` | One HTTPS origin for customers: Vercel serves it and proxies the APIs. |
| OnSwitch **sandbox** service key | The provider. Keep sandbox and production keys in different places (§9). |
| Resend account and API key (optional for a first sandbox) | Verification and password-reset email. |
| Polygon and Solana RPC endpoints (HTTPS) | The chain lane. Only needed once deposits or withdrawals are tested on chain. |
| GitHub Actions and an authorized staging database administrator | The DBA provisions role and database access. Actions installs PostgreSQL client 16 and SQLx CLI 0.8.6 for the remaining staging initialization (§4). |

---

## 2. Services and their roles

All Rust services use one image built from `backend/Dockerfile`. The image contains `deypay-api`, `deypay-auth`, `deypay-provider-webhooks` and `deypay-worker`. The custody signer has its **own** image, `backend/deploy/custody.Dockerfile`, which contains nothing else.

| Render service | Type | Command (CMD) | Role |
|---|---|---|---|
| `deypay-api` | Web Service | `deypay-api` | Customer API (`deypay_app` login). |
| `deypay-auth` | Web Service | `deypay-auth` | Verifier: login, refresh, logout, password reset, sessions (`deypay_auth` login). |
| `deypay-webhooks` | Web Service | `deypay-provider-webhooks` | Receives OnSwitch webhooks (`deypay_provider_webhooks` login). |
| `deypay-provider` | Background Worker | `deypay-worker`, with `WORKER_MODE=provider` | Webhook and status jobs, and the asset-catalog check every 30 minutes. |
| `deypay-email` | Background Worker | `deypay-worker`, with `WORKER_MODE=email` | Verification and reset email (optional at first). |
| `deypay-custody` | Background Worker | `deypay-custody-signer` (custody image) | **Automatic wallet onboarding**: creates and seals custodial wallets. Also runs custody jobs. |
| `deypay-deposits` | Background Worker | `deypay-worker`, with `WORKER_MODE=deposits` | Deposit crediting. Leave it off until approved. |
| `deypay-chain` | Background Worker | `deypay-worker`, with `RUNTIME_PROFILE=chain` | RPC finality for deposits and withdrawals. Off until RPC is approved. |
| `deypay-withdrawals` | Background Worker | `deypay-worker`, with `RUNTIME_PROFILE=withdrawals` | Withdrawal execution. **Off** until approved. |
| `deypay-db` | PostgreSQL 16 | n/a | The database. |

A minimal sandbox for registration and automatic wallet onboarding needs only `deypay-db`, `deypay-api`, `deypay-auth`, `deypay-webhooks`, `deypay-provider` and `deypay-custody`, plus the Vercel frontend.

---

## 3. Building the Rust containers

### Option A: Render builds from the Dockerfile

For each Rust Web Service or Background Worker, choose **Docker** and set:

- **Dockerfile path:** `backend/Dockerfile`, or `backend/deploy/custody.Dockerfile` for `deypay-custody`.
- **Docker build context:** `backend`.
- **Docker command:** the CMD from §2, for example `deypay-auth`. It replaces the image's CMD; the image's entrypoint (`entrypoint.sh` or `custody-entrypoint.sh`) still runs **(confirm on the platform)**.
- **Build arguments.** Both Dockerfiles require `RUST_IMAGE` and `RUNTIME_IMAGE` and record `REVISION` as a label. Render passes a service's environment variables to the Docker build as build arguments **(confirm on the platform)**. Set:
  - `RUST_IMAGE=rust:bookworm@sha256:<digest>`
  - `RUNTIME_IMAGE=debian:bookworm-slim@sha256:<digest>`
  - `REVISION=<commit sha>`

  Pin digests the same way `scripts/runtime-release-ci.sh` does: `docker pull rust:bookworm`, then `docker image inspect -f '{{index .RepoDigests 0}}' rust:bookworm`.

The equivalent local build commands:

```sh
docker build --build-arg RUST_IMAGE=<rust@sha256:…> --build-arg RUNTIME_IMAGE=<debian@sha256:…> \
  --build-arg REVISION=<sha> -t deypay/backend:<sha> backend
docker build -f backend/deploy/custody.Dockerfile --build-arg RUST_IMAGE=<…> --build-arg RUNTIME_IMAGE=<…> \
  --build-arg REVISION=<sha> -t deypay/custody:<sha> backend
```

A Rust release build needs several GB of memory. If a Render build runs out of memory, use Option B.

### Option B: prebuilt images

Build on a machine or runner with enough memory, using `infrastructure/runtime/build.sh` (backend and frontend) and the custody command above. Push the images to a private registry. On Render, choose **Deploy an existing image** with registry credentials. This deploys exactly the revision you built.

### Startup

`backend/deploy/entrypoint.sh` accepts only the known command-and-mode pairs and refuses any other. Secrets may arrive as environment variables. They may also arrive as files in `/run/secrets/<NAME>`; a file for a name the service doesn't need refuses startup.

The custody entrypoint requires the KEK as a file (§10).

---

## 4. PostgreSQL and migrations

1. **Identify the existing database.** Its PostgreSQL name is `deypay_staging`. Render labels the containing project environment **Production**. Use the **External Database URL** from this specific database's Connect menu for GitHub Actions. Render services use the internal URL.
2. **Check the DBA prerequisites.** The owner reports all eight role scripts have already succeeded. The restricted `deypay_app` role is a separate prerequisite. The DBA must have withdrawn PUBLIC database access and schema CREATE and granted the required service-specific CONNECT privileges. The staging migration login needs authority to install `pgcrypto` in `auth_crypto`, create the migration objects, assign their documented owners and reapply grants. An existing production provider declaration blocks initialization. See [Runtime rollout](../engineering/RUNTIME.md).

   Runtime logins are provisioned separately, with strong, distinct passwords. Grant each only its role. The authentication logins follow AUTHENTICATION-RELEASE.md.

   ```sql
   CREATE ROLE <api_login>       LOGIN PASSWORD '<…>' IN ROLE deypay_app;
   CREATE ROLE <auth_login>      LOGIN PASSWORD '<…>' IN ROLE deypay_auth;
   CREATE ROLE <webhooks_login>  LOGIN PASSWORD '<…>' IN ROLE deypay_provider_webhooks;
   CREATE ROLE <provider_login>  LOGIN PASSWORD '<…>' IN ROLE deypay_provider_worker;
   CREATE ROLE <signer_login>    LOGIN PASSWORD '<…>' IN ROLE deypay_custody_signer;
   ALTER ROLE <signer_login> SET statement_timeout = '30s';
   ALTER ROLE <signer_login> SET idle_in_transaction_session_timeout = '30s';
   -- Only when approved: deposit processor, chain lane (observer + verifier), withdrawal executor.
   ```

3. **Initialize from GitHub Actions after owner authorization.**

   - Configure the GitHub **staging** environment for deployments from `main` only. Store the migration login's external URL as the environment secret `RENDER_STAGING_DATABASE_URL`. Restrict environment approval to the owner where required reviewers are available. Otherwise the owner must control dispatch access or withhold the secret until authorization. Use percent-encoding for reserved characters in credentials. The runner accepts the plain Render URL or the single option `sslmode=require` or `sslmode=verify-full`. Both clients verify the certificate and hostname.
   - Use an approved GitHub-hosted Ubuntu 24.04 runner whose egress is allowed by the database firewall. The default label is `ubuntu-24.04`. For a GitHub-hosted runner with assigned static egress, set the repository variable `RENDER_STAGING_RUNNER` to its label. Keep the Render allowlist narrow. [Render external access](https://render.com/docs/postgresql-creating-connecting#restricting-external-access) · [GitHub environment protection](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/manage-environments)
   - After the reviewed workflow is merged, the owner selects **Actions → Initialize Render staging database → Run workflow**, selects `main`, and types `deypay_staging` exactly. Dispatches are serialized. The job checks the connected database, server version, application privileges and any provider declaration before writing.
   - `database.sh migrate` runs the checked-out `backend/migrations` with SQLx and checks `sqlx migrate info`. The workflow requires every version to be installed with a matching checksum. It then runs `database.sh grants` and `database.sh registry`, verifies the disabled USDC/USDT routes on Polygon and Solana, checks application privileges, and checks that financial gates are inactive. The registry includes catalog mappings for both provider environments inside this staging database.
   - Record the run URL, commit SHA, last verified migration version and final result in [PROGRESS.md](../engineering/PROGRESS.md). On failure, use the reported stage and SQL file/line when available. Have the DBA check firewall/TLS, role ownership, database ACLs or registry state privately. After correction and owner authorization, dispatch again. SQLx resumes from committed history and the existing grants and registry can be reapplied. Keep the database, its contents and its migration history intact.
4. **Declare the environment.** Declare the provider environment once, as the DBA, and install the authentication release (AUTHENTICATION-RELEASE.md, "Database installation and activation", step 3). Use the HTTPS origin from §14.

   ```sql
   INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox');
   ```

### Retry after the ledger grant failure

Run 47412948631 retained only `ledger-grants.psql:287`, the end of a validation block. The log cannot distinguish an incompatible role membership from an unexpected routine privilege or another error inside that block. The updated initializer reports the checked-in assertion text when it matches. It discards database-supplied identifiers, record values and connection details. For other errors, it reports a safe category or the PL/pgSQL block line when available.

**DBA diagnosis.** First look for the PostgreSQL ERROR and PL/pgSQL CONTEXT at **2026-12-04 19:54:45 UTC** in the retained Render logs. Share only the static condition. If a membership conflict is suspected, an authorized DBA can run this read-only query privately as the staging migration login on `deypay_staging`. It returns only capability names and flags.

```sql
SELECT r.rolname AS capability,
       pg_has_role(current_user, r.oid, 'MEMBER') AS member,
       pg_has_role(current_user, r.oid, 'USAGE') AS inherited,
       pg_has_role(current_user, r.oid, 'SET') AS can_set_role,
       EXISTS (SELECT FROM pg_auth_members m WHERE m.roleid = r.oid
               AND m.member = current_user::regrole AND m.admin_option
               AND NOT (m.inherit_option OR m.set_option)) AS direct_admin_only
FROM pg_roles r
WHERE r.rolname IN ('deypay_ledger_owner', 'deypay_ledger_poster', 'deypay_ledger_evidence',
                    'deypay_ledger_controller', 'deypay_ledger_reader', 'deypay_app',
                    'deypay_wallet_provisioner', 'deypay_provider_worker', 'deypay_provider_webhooks',
                    'deypay_custody_signer', 'deypay_custody_controller', 'deypay_deposit_processor',
                    'deypay_deposit_observer', 'deypay_withdrawal_executor', 'deypay_withdrawal_verifier')
ORDER BY r.rolname;
```

For this query, the migration login should show `member = true` only for `deypay_ledger_owner`. The remaining rows represent runtime capabilities that conflict with its required owner memberships. PostgreSQL 16 gives a non-superuser role creator an automatic membership with ADMIN enabled and SET and INHERIT disabled. That edge satisfies the ledger's MEMBER check and permits delegation. The original CI setup created roles as the superuser. The revised fixture exercises non-superuser role creation, the resulting owner/runtime conflict, and the full installation with separated memberships. [PostgreSQL 16 role attributes](https://www.postgresql.org/docs/16/role-attributes.html)

**Correction and retry.** If the owner/runtime conflict is confirmed, have the authorized role administrator trace direct and indirect memberships, including the grantor in `pg_auth_members`. Remove only confirmed conflicting runtime memberships from administrative principals under change control. Keep the eight required NOLOGIN owner roles and the migration login's approved access to them. An automatic bootstrap-superuser grant can require Render support to remove. Other module checks also inspect cluster-wide memberships, so simply selecting another login can leave the offending principal in place. For a different assertion, correct the specific role assignment, object ACL, ownership or search path it identifies before retrying.

After the fix is merged and the owner authorizes a retry, start a **new** **Actions → Initialize Render staging database → Run workflow** dispatch on **main**. Type **deypay_staging**, use the existing staging secret and approved runner, and complete the staging environment approval. Check for all 28 installed migrations, successful grants, registry checks and **Staging initialization verified**. Record the new run URL, SHA and result in PROGRESS. The retry requires neither a reset nor a change to migration history or financial activation data.

### Retry after the provider-owned HMAC grant failure

Run 47407013982 reached migration `202612050001`. Its authentication grant transaction rolled back at the unconditional grant on `auth_crypto.hmac(bytea,bytea,text)`. On Render, `postgres` owns that function. The revised script checks that the binary overload belongs to `pgcrypto`, checks the private schema and reachable role privileges, and verifies execution for both authentication and public admission. If the authentication owner already has effective execution, the script preserves the provider ACL. If execution is missing, only an authorized grantor can supply the binary overload's `EXECUTE` privilege to `deypay_auth_owner`. The text overload needs no grant. [PostgreSQL extension ownership](https://www.postgresql.org/docs/16/sql-createextension.html)

1. After the fix is merged and the owner authorizes execution, open **Actions → Initialize Render staging database → Run workflow**. Start a fresh dispatch so it checks out the corrected `main` revision. Re-running the old job would reuse the failing revision.
2. Select **main**, type **deypay_staging** exactly, and complete the staging environment approval. Use the existing staging secret and allowlisted runner described above.
3. Verify that SQLx reports all 28 installed migrations through `202612050001` for this revision, followed by successful grants, registry, financial gate checks and **Staging initialization verified**. Record the new run URL, SHA and result in PROGRESS. A refused privilege check needs DBA review of the schema, role paths and binary function ACL. Preserve migration history and provider ownership throughout.

---

## 5. Process configuration

Every Rust service:

- `APP_ENV`: `staging` for the sandbox, `production` only for production.
- `DATABASE_URL`: its own login.
- `DB_MAX_CONNECTIONS`, `LOG_LEVEL` and `SHUTDOWN_GRACE_SECONDS`, as in compose.

Web Services must listen on Render's port. Set `API_BIND_ADDR=0.0.0.0:<PORT>` (Render's default port is `10000`) **(confirm on the platform)**. The health check path is `/health/ready`, which returns 503 until the database is reachable.

| Service | Specific settings |
|---|---|
| `deypay-api` | `DEYPAY_LOGIN_MODE=enabled`, `DEYPAY_AUTH_RELEASE=<release uuid>` and `DEYPAY_LOGIN_ORIGIN=https://<app.example.com>`. For registration, `DEYPAY_REGISTRATION_MODE` and the screening settings from AUTHENTICATION-RELEASE.md. |
| `deypay-auth` | `DEYPAY_LOGIN_MODE=enabled`, the same `DEYPAY_AUTH_RELEASE`, and `DEYPAY_AUTH_SIGNING_KEY_FILE=/etc/secrets/<auth-signing-key>` (a Render secret file). For recovery, `PASSWORD_RECOVERY_ENABLED` and `PASSWORD_RESET_BASE_URL=https://<app.example.com>/reset-password`. |
| `deypay-webhooks` | `ONSWITCH_ENABLED=true`, `ONSWITCH_ENVIRONMENT=sandbox` and `ONSWITCH_SERVICE_KEY=<sandbox key>`. |
| `deypay-provider` | `WORKER_MODE=provider`, `PROVIDER_WORKER_CONCURRENCY=1` and the same three `ONSWITCH_*` values. |
| `deypay-email` | `WORKER_MODE=email`, `RESEND_API_KEY`, `EMAIL_VERIFY_TOKEN_KEY`, `PASSWORD_RESET_TOKEN_KEY`, `EMAIL_PROVIDER`, `EMAIL_FROM`, `EMAIL_VERIFICATION_ENABLED` and `EMAIL_VERIFY_BASE_URL=https://<app.example.com>/verify-email` (LOCAL-EMAIL-VERIFICATION.md lists the email settings). |
| `deypay-custody` | See the custody settings below. |
| `deypay-chain` (later) | `RUNTIME_PROFILE=chain`, `CHAIN_OBSERVER_ENABLED=false` until approved, `POLYGON_RPC_URL`, `SOLANA_RPC_URL` and `CHAIN_RPC_TIMEOUT_SECONDS`. |
| `deypay-withdrawals` (later) | `RUNTIME_PROFILE=withdrawals`, `WITHDRAWAL_EXECUTION_ENABLED=false` until approved, and the `ONSWITCH_*` values. |

`deypay-custody` settings:

- `CUSTODY_KEY_PROTECTOR=SOFTWARE_KEK_AES256GCM`
- `CUSTODY_KEK_SOURCE=/etc/secrets/custody-kek` (§10)
- `CUSTODY_PROVISIONING_ENABLED=true`
- `CUSTODY_POLL_SECONDS=<5–60>`
- `ONSWITCH_ENABLED=true`, `ONSWITCH_ENVIRONMENT=sandbox` and `ONSWITCH_SERVICE_KEY=<sandbox key>`
- `ONSWITCH_WALLET_CALLBACK_URL=https://<deypay-webhooks host>/api/v1/webhooks/onswitch`

Keep `DEYPAY_EDGE_PROXY` off on the Rust services; it is a frontend setting.

---

## 6. HTTPS, networking and service communication

- **Customer traffic.** Browsers talk only to `https://<app.example.com>` on Vercel. Vercel forwards `/api/v1/auth/{login,refresh,logout,forgot-password,reset-password,sessions,sessions/:id}` to `deypay-auth` and every other `/api/*` path to `deypay-api` (§8). The Next.js server's own requests go to `API_BASE_URL`.
- **Webhooks.** OnSwitch calls `deypay-webhooks` directly at its Render HTTPS URL, or at a custom domain such as `https://hooks.<example.com>`. Webhooks are never routed through Vercel.
- **Background workers** need no inbound traffic. They reach PostgreSQL over Render's private network and OnSwitch and RPC providers over HTTPS.
- **The database** is reached from Render's private network and approved administrative sources. Staging initialization uses the GitHub-hosted runner's allowlisted egress and verified TLS (§4).

---

## 7. Vercel: the Next.js frontend

| Setting | Value |
|---|---|
| Framework preset | Next.js |
| Root directory | `frontend` |
| Install command | `npm ci` |
| Build command | `npm run build` |
| Node.js version | 22 (CI uses 22) |
| Output | Vercel default. Do not set `DEYPAY_STANDALONE`, which is for the container image. |

The frontend sends its own security headers and a per-request nonce Content Security Policy (`middleware.ts`, `next.config.mjs`). Keep them as they are.

---

## 8. Frontend environment variables and API routing

These are set in Vercel project settings for the Production and Preview environments that serve the sandbox.

| Variable | Example | Purpose |
|---|---|---|
| `DEYPAY_EDGE_PROXY` | `1` | Makes Next.js proxy `/api/*` the way the ingress does (`next.config.mjs` `edgeRewrites`). The browser stays on one origin: the session cookie stays `__Host-` and first-party, and the CSP keeps `connect-src 'self'`. |
| `API_BASE_URL` | `https://<deypay-api>.onrender.com` | The general API. Used by the proxy and by server-side rendering. Must be an HTTPS origin with no path. |
| `DEYPAY_AUTH_BASE_URL` | `https://<deypay-auth>.onrender.com` | The verifier, for the credential paths. HTTPS origin, no path. |

If `DEYPAY_EDGE_PROXY=1` is set while either URL is missing, not HTTPS, or carries a path or credentials, the build fails. That is deliberate. With `DEYPAY_EDGE_PROXY` unset, nothing is proxied: this is the default, used behind the repository's own HTTPS ingress.

---

## 9. Keeping OnSwitch sandbox and production apart

- **Sandbox:** `APP_ENV=staging` and `ONSWITCH_ENVIRONMENT=sandbox`. The database declares `integrations.provider_environment = 'sandbox'`.
- **Production:** `APP_ENV=production` and `ONSWITCH_ENVIRONMENT=production`, against a **separate** database that declares `production`.
- **Enforced checks.** The code refuses a key environment that doesn't match `APP_ENV`. Provider operations refuse a database environment that doesn't match the key.
- **Key storage.** Store each key only in the Render services of its own environment. Never share a Render environment group between sandbox and production.
- **Sandbox transfers.** OnSwitch's sandbox is "Mainnet (Simulated)": sandbox transfers are not on any chain and never settle in DeyPay (WALLET-OPERATIONS.md §6).

---

## 10. Custody KEK: from hosting secret to restricted file

The signer reads its software KEK only from a file (`CUSTODY_KEK_FILE`), never from an environment variable.

1. **Generate the KEK.** Generate each version on a trusted machine and never paste it into chat, tickets or Git:

   ```sh
   printf 'kek-v1=%s\n' "$(openssl rand -hex 32)" > custody-kek
   ```

   Keep an offline, access-controlled backup. Losing every copy makes the sealed keys unrecoverable.
2. **Upload it to Render.** In `deypay-custody`, add a **Secret File** named `custody-kek` with that content. Render mounts secret files under `/etc/secrets/<name>` **(confirm on the platform)**. Then delete the local copy.
3. **Point the signer at it.** Set `CUSTODY_KEK_SOURCE=/etc/secrets/custody-kek`. At startup, `backend/deploy/custody-entrypoint.sh` copies it into a fresh 0700 directory as a 0400 file owned by the signer account (UID 10109). It then sets `CUSTODY_KEK_FILE` to that file and starts the signer. CI checks this in the `custody-image` job.
4. **Register the reference.** Register the reference with the DBA:

   ```sql
   INSERT INTO custody.root_keys(protector, key_reference, approval_reference)
   VALUES ('SOFTWARE_KEK_AES256GCM', 'kek-v1', '<approval ref>');
   ```

Rotation and residual risk are in WALLET-OPERATIONS.md §3.

---

## 11. Webhooks: URL, authentication and replay protection

- **URL.** `https://<deypay-webhooks host>/api/v1/webhooks/onswitch`. Set it as `ONSWITCH_WALLET_CALLBACK_URL` on `deypay-custody` so new wallets register it. Configure it in the OnSwitch dashboard where OnSwitch asks for one.
- **Authentication.** OnSwitch signs the raw body with the service key (`x-switch-signature`, HMAC-SHA256 hex). The listener verifies the signature in constant time before anything is stored. Bodies are capped at 64 KiB.
- **Replays.** The webhook inbox stores one record per event identity, so a repeated delivery changes nothing. OnSwitch's timestamp header is not signed and gives no replay window. Deposits still need chain evidence before any credit, so a replayed or forged event can never move money.

---

## 12. Environment variables by service

Variables marked † are secrets. Store them as Render secret environment variables or secret files, never in the repository.

| Variable | Example format | Services |
|---|---|---|
| `APP_ENV` | `staging` | all Rust services |
| `DATABASE_URL` † | `postgres://<login>:<password>@<host>:5432/<db>?sslmode=require` | each Rust service, with its own login |
| `DB_MAX_CONNECTIONS` | `2`–`5` | each Rust service |
| `LOG_LEVEL` | `info` | all Rust services |
| `API_BIND_ADDR` | `0.0.0.0:10000` | API, auth, webhooks |
| `SHUTDOWN_GRACE_SECONDS` | `75` | all Rust services |
| `DEYPAY_LOGIN_MODE` | `enabled` | API, auth |
| `DEYPAY_AUTH_RELEASE` | `<uuid>` | API, auth |
| `DEYPAY_LOGIN_ORIGIN` | `https://<app.example.com>` | API |
| `DEYPAY_AUTH_SIGNING_KEY_FILE` † | `/etc/secrets/<auth-signing-key>` | auth |
| `DEYPAY_REGISTRATION_MODE`, `DEYPAY_SCREENING_FILE`, `DEYPAY_SCREENING_VALID_UNTIL_UNIX` | see AUTHENTICATION-RELEASE.md | API |
| `PASSWORD_RECOVERY_ENABLED`, `PASSWORD_RESET_BASE_URL` | `true`, `https://<app.example.com>/reset-password` | auth |
| `WORKER_MODE` / `RUNTIME_PROFILE` | `provider`, `email`, `deposits` / `chain`, `withdrawals` | workers |
| `ONSWITCH_ENABLED`, `ONSWITCH_ENVIRONMENT` | `true`, `sandbox` | webhooks, provider, custody, withdrawals |
| `ONSWITCH_SERVICE_KEY` † | `<sandbox key>` | webhooks, provider, custody, withdrawals |
| `ONSWITCH_TIMEOUT_SECONDS` | `20` | same |
| `ONSWITCH_WALLET_CALLBACK_URL` | `https://<webhooks host>/api/v1/webhooks/onswitch` | custody |
| `CUSTODY_KEY_PROTECTOR` | `SOFTWARE_KEK_AES256GCM` | custody |
| `CUSTODY_KEK_SOURCE` | `/etc/secrets/custody-kek` | custody |
| `CUSTODY_PROVISIONING_ENABLED`, `CUSTODY_POLL_SECONDS` | `true`, `10` | custody |
| `RESEND_API_KEY` †, `EMAIL_VERIFY_TOKEN_KEY` †, `PASSWORD_RESET_TOKEN_KEY` † | `<…>` | email |
| `EMAIL_PROVIDER`, `EMAIL_FROM`, `EMAIL_VERIFICATION_ENABLED`, `EMAIL_VERIFY_BASE_URL` | see LOCAL-EMAIL-VERIFICATION.md | email (and API where documented) |
| `POLYGON_RPC_URL` †, `SOLANA_RPC_URL` † | `https://<rpc provider>/<key>` | chain |
| `CHAIN_OBSERVER_ENABLED`, `WITHDRAWAL_EXECUTION_ENABLED` | `false` until approved | chain, withdrawals |
| `RUST_IMAGE`, `RUNTIME_IMAGE`, `REVISION` | pinned image digests, commit SHA | build only (§3) |
| `DEYPAY_EDGE_PROXY`, `API_BASE_URL`, `DEYPAY_AUTH_BASE_URL` | `1`, `https://…onrender.com` | Vercel frontend |

---

## 13. Persistence, backup and recovery

- **Database backups.** Use Render PostgreSQL's paid plans with point-in-time recovery for anything beyond a throwaway sandbox. Test a restore into a separate instance before relying on it **(confirm on the platform)**.
- **What backups contain.** They include ciphertext and wrapped keys, never the KEK. Back up the KEK separately and offline (§10). A database restore without its KEK version cannot decrypt the sealed keys.
- **Restoring.** After a restore, keep the signer and workers stopped. Reapply `database.sh grants` (it verifies itself), check `sqlx migrate info`, then start the services in the order in §15.

---

## 14. Domain, CORS and secure cookies

- **Domain.** Point `<app.example.com>` at Vercel. The same value must be:
  - `DEYPAY_LOGIN_ORIGIN` on the API;
  - the browser origin in the database's authentication release;
  - the base of the email links.
- **CORS.** None is needed, because the browser never calls Render directly. Don't add CORS headers to the APIs.
- **Cookies.** The session cookie is `__Host-deypay_session`: Secure, HttpOnly, SameSite=Lax, host-only and `Path=/`. It works only on HTTPS, on the exact app host. A `*.vercel.app` preview hostname is a different origin; sign-in works only on the hostname configured in the release.

---

## 15. Deployment order and verification checklist

1. Database: roles, logins, migrations, grants, registry, provider environment, authentication release (§4).
2. `deypay-api`, `deypay-auth` and `deypay-webhooks`. Each `/health/ready` returns 200.
3. Vercel with `DEYPAY_EDGE_PROXY=1`. `https://<app.example.com>/status` loads, and `/login` renders.
4. `deypay-provider`. Its logs show the catalog check. `integrations.provider_assets` statuses change from `DOCUMENTED` (expect `CATALOG_VERIFIED` for listed assets).
5. The sandbox routes for onboarding, as the DBA under change control:
   - enable the networks and USDC/USDT asset networks you want to test (`enabled`, `deposits_enabled`, `deposit_enabled`, `status = 'ENABLED'`);
   - add a `DEPOSIT_ADDRESS_PROVISIONING` capability row for the `sandbox` environment, with its evidence reference.
6. `deypay-custody` with its KEK (§10). Its logs show `custody signer configuration accepted` and `provisioning = true`.
7. **Check automatic onboarding** (§18).
8. Later, and only with approvals: chain, deposits and withdrawals (WALLET-OPERATIONS.md §6).

---

## 16. Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| Container exits with "Unexpected release entrypoint or worker mode" | The Docker command and `WORKER_MODE` or `RUNTIME_PROFILE` don't match a pair in `entrypoint.sh`. For example, the API must have neither set. |
| "Unexpected secret mount for this identity" | A `/run/secrets/<NAME>` file is mounted on a service that must not hold it. Remove it. |
| `/health/ready` returns 503 | The database is unreachable, or the login lacks its role. Check `DATABASE_URL`, TLS and the `IN ROLE` grant. |
| `sqlx migrate run` fails on pgcrypto or roles | `auth-roles.psql` wasn't run first, or the admin login lacks `CREATEROLE` or extension rights. |
| A grant script raises "Runtime roles may execute only…" | A login or role holds more than it should. Remove the extra grant; never edit the check. |
| Login returns 403 or the cookie is not set | The origin differs from `DEYPAY_LOGIN_ORIGIN` or the release origin, the site isn't served over HTTPS, or a preview hostname is in use. |
| The browser gets 404 on `/api/...` | `DEYPAY_EDGE_PROXY`, `API_BASE_URL` or `DEYPAY_AUTH_BASE_URL` is missing on Vercel. Redeploy after setting them. |
| Signer: "custody signer not started; custody stays disabled" | The KEK file is missing or malformed, or `CUSTODY_KEY_PROTECTOR` is wrong. Check the secret file and `CUSTODY_KEK_SOURCE`. |
| Setup screen stays "Setting up your secure wallet" | The signer isn't running or provisioning is disabled; no route is enabled; there is no sandbox capability row; or OnSwitch refused the key (logs show `PROVIDER_*` codes). Check `wallets.wallet_provisioning_requests.last_error_code`. |
| Setup screen shows "Your wallet needs a hand" | A route failed five times. A typical case is the Solana key-derivation question (BLOCKERS.md). Check `last_error_code` and resolve it with an operator. |
| OnSwitch webhooks get 401 | The webhook service's key differs from the key OnSwitch signs with, or the environment doesn't match. |

---

## 17. Promoting from sandbox to production

Promotion is a new deployment, not a switch:

- a separate production database declaring `production`;
- production Render services with `APP_ENV=production` and production OnSwitch keys;
- a new KEK, never the sandbox one;
- a new authentication release and the production domain.

Before any customer funds:

- Complete the approvals in BLOCKERS.md: custody facts, the Solana derivation result, RPC providers, fees, limits, ceilings, screening policy and legal publication.
- Run the sandbox acceptance workflow and record its evidence.
- Enable each financial route as data, with approval references (WALLET-OPERATIONS.md §6).

Withdrawals, deposit crediting and the chain lane remain disabled until then.

---

## 18. Sandbox development database: reset and fresh-account check

This procedure requires a separately authorized **disposable sandbox** with no real customer or financial records. For the existing `deypay_staging` database, use the forward-only workflow in §4.

1. **Confirm the target.** Before anything destructive, run as the admin:

   ```sql
   SELECT current_database(), inet_server_addr(), (SELECT environment FROM integrations.provider_environment);
   ```

   Stop unless the database is the sandbox one you intend to reset and the environment is `sandbox`. **Never reset production.** Get the owner's explicit authorization for every reset.
2. **Stop the writers.** Stop `deypay-custody`, the workers and the APIs.
3. **Recreate.** For a hosted sandbox, create a **new** Render PostgreSQL instance, or drop and recreate the sandbox database as its owner. Locally with Compose, `docker compose down --volumes` (LOCAL-DEVELOPMENT.md) removes only the local volume.
4. **Initialize the disposable database.** Follow the [runtime database rollout](../engineering/RUNTIME.md) for the application login, database ACLs and the `database.sh roles`, `migrate` and `grants` commands. Run `database.sh registry` against that same disposable database. Apply its sandbox environment and authentication release (§4, step 4), then follow §15, steps 4–6.
5. **Check onboarding with a fresh customer:**
   1. Register at `https://<app.example.com>/register` and confirm the email link.
   2. Sign in. The app opens **Setting up your secure wallet**, which reflects the backend's progress.
   3. Within a few signer polls, `wallets.customer_wallet_setup('<customer id>')` reports `WALLET`, then `ADDRESSES`, then `READY`, and the browser moves to `/app/wallets` on its own.
   4. Check the outcome:
      - `SELECT status, external_wallet_id FROM custody.provider_wallets WHERE customer_id = '<id>'` returns one `CREATED` row;
      - `wallets.wallet_addresses` has one `ACTIVE`, `VERIFIED` address per enabled route;
      - `custody.wallet_keys` holds `AES256GCM` ciphertext only.
   5. Addresses stay hidden until the customer is KYC-approved and deposits are activated. That is the owner's decision of 2026-12-05 (DECISIONS.md).

Record the evidence (customer id, timestamps, OnSwitch wallet id, address verification) in PROGRESS.md. Never record keys or passwords.

International currencies, fiat on-ramp and off-ramp, and cross-border payments are future roadmap items and are not part of this deployment.
