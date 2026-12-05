# Deploying DeyPay on Render and Vercel

Practical guide for a **sandbox** deployment of this repository, with the backend on Render and the Next.js frontend on Vercel, followed by the steps to promote it to production.

Render staging has all 28 migrations through `202612050001`. On the PR #36 merge, preflight and authentication grants passed. The ledger grant transaction failed. The stablecoin registry and final financial-gate verification still await staging evidence. [Ledger grant run](https://github.com/Kenule-Africa/Daypay/actions/runs/47412948631) · [Activation blockers](../engineering/BLOCKERS.md)

The guide relies on these repository references:

- [RUNTIME.md](../engineering/RUNTIME.md): process inventory, release contract and the Render topology.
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
| Render workspace | The `deypay-core` web service, the `deypay-finops` worker and PostgreSQL. |
| Vercel team or project | The Next.js frontend. |
| A domain you control, for example `<app.example.com>` | One HTTPS origin for customers: Vercel serves it and proxies the APIs. |
| OnSwitch **sandbox** service key | The provider. Keep sandbox and production keys in different places (§9). |
| Resend account and API key (optional for a first sandbox) | Verification and password-reset email. |
| Polygon and Solana RPC endpoints (HTTPS) | The chain lane. Only needed once deposits or withdrawals are tested on chain. |
| GitHub Actions and an authorized staging database administrator | The DBA provisions role and database access. Actions installs PostgreSQL client 16 and SQLx CLI 0.8.6 for the remaining staging initialization (§4). |

---

## 2. Services and their roles

Staging and production use the **same topology**, defined by `render/staging.yaml` and `render/production.yaml`. CI (`scripts/render-blueprint.test.mjs`) refuses any structural difference between them. Process details are in [RUNTIME.md](../engineering/RUNTIME.md#render-topology).

| Service | Type | Image | What runs inside |
|---|---|---|---|
| `deypay-core-staging` | Render Web Service, public | `backend/deploy/core.Dockerfile` | One process (UID 10101). It serves the customer API, the login and session verifier and the OnSwitch webhooks, and runs the email and provider-job lanes. Each part uses its own database login and pool. |
| `deypay-finops-staging` | Render Background Worker, no inbound traffic | `backend/deploy/finops.Dockerfile` | Each process listed in `FINOPS_PROCESSES` runs under its own Unix account with only its own login and secrets. The processes are `custody` (the signer, including automatic wallet onboarding), `deposits`, `withdrawals` and `chain`. Staging starts with `custody` only. |
| `deypay_staging` | Existing Render PostgreSQL 16 | n/a | The staging database (§4). Production uses a separate database. |
| Vercel project | Next.js | `frontend/` | The customer origin (§7, §8). |

**Why two Render services.** The core holds only ordinary customer, verifier, webhook, email and provider-read identities. The finops worker holds the custody KEK, payout execution, ledger crediting and chain evidence, and never receives inbound traffic. Inside finops, each identity is separated by a Unix account. Running one service per identity would add services without adding security. Two security exceptions apply: the verifier shares the core process, and the core holds OnSwitch's fund-moving key. Both are recorded in [DECISIONS.md](../engineering/DECISIONS.md) and gated in [BLOCKERS.md](../engineering/BLOCKERS.md).

The previous nine-service plan (`deypay-api`, `deypay-auth`, `deypay-webhooks`, `deypay-provider`, `deypay-email`, `deypay-custody`, `deypay-deposits`, `deypay-chain`, `deypay-withdrawals`) is superseded. Do not create those services. If any already exist, suspend them after the core and finops are verified (§15).

---

## 3. Creating the services from the Blueprint

1. **Pin the build images.** Both Dockerfiles require digest-pinned images, the same way `scripts/render-runtime-ci.sh` pins them:

   ```sh
   docker pull rust:bookworm && docker image inspect -f '{{index .RepoDigests 0}}' rust:bookworm
   docker pull debian:bookworm-slim && docker image inspect -f '{{index .RepoDigests 0}}' debian:bookworm-slim
   ```

   Render passes service environment variables to Docker builds as build arguments, so `RUST_IMAGE` and `RUNTIME_IMAGE` are ordinary service variables. They are not secrets.
2. **Check the region.** Both Blueprints set `region: oregon`. The services must be in the database's region to reach it over the private network, and a region cannot change after creation. If `deypay_staging` is elsewhere, change `region` in both Blueprints through a reviewed PR first.
3. **Create the Blueprint.** In the Render Dashboard choose **New → Blueprint**, connect `Kenule-Africa/Daypay`, select branch `main` and set the Blueprint path to `render/staging.yaml` **(confirm on the platform)**. Render lists both services.
4. **Enter the prompted values.** Render prompts for every `sync: false` variable only at creation. Later changes go in each service's **Environment** tab. Do not create a variable you are not using: an empty or unused identity refuses startup (§5).
   - **Core:** `RUST_IMAGE`, `RUNTIME_IMAGE`, `DATABASE_URL`, `DEYPAY_AUTH_RELEASE`, `DEYPAY_LOGIN_ORIGIN`, `DEYPAY_AUTH_DATABASE_URL`, `ONSWITCH_SERVICE_KEY`, `WEBHOOKS_DATABASE_URL` and `PROVIDER_DATABASE_URL`.
   - **Finops:** `RUST_IMAGE`, `RUNTIME_IMAGE`, `CUSTODY_DATABASE_URL`, `CUSTODY_KEK_BASE64` (§10), `ONSWITCH_SERVICE_KEY` and `ONSWITCH_WALLET_CALLBACK_URL` (§11).
5. **Add the verifier key to the core.** In `deypay-core-staging`, open **Environment → Secret Files** and add `auth-signing-key`, containing the 64-hex-character release key ([AUTHENTICATION-RELEASE.md](../engineering/AUTHENTICATION-RELEASE.md), step 3). The Blueprint points `DEYPAY_AUTH_SIGNING_KEY_FILE` at `/etc/secrets/auth-signing-key` **(confirm on the platform)**. Never add a secret file to finops; it refuses to start with one.
6. **Network placement.** Keep both services in the same Render project environment as the database, or keep that environment's network isolation disabled, so they reach it over the private network **(confirm on the platform)**.

**Builds and deploys.** Render builds each image from the deployed commit, with the same Dockerfiles CI builds in its `render-runtime` job. Staging uses `autoDeployTrigger: checksPass`, so it deploys `main` only after its GitHub checks pass. Production deploys are manual. A Rust release build needs several GB of memory. If a Render build runs out of memory, build the same Dockerfiles on a runner, push them to a private registry, and switch the services to **Deploy an existing image** with registry credentials.

**Startup checks.** The core refuses financial-operations or standalone-worker configuration, an enabled feature without its login, a login without its feature, and two workloads on one login. The database then verifies each login's exact role before the listener opens. The finops supervisor refuses core identities, a generic `DATABASE_URL`, secret files, unknown or duplicate processes, missing logins and stray credentials. Each finops process then applies its own checks.

---

## 4. PostgreSQL and migrations

1. **Identify the existing database.** Its PostgreSQL name is `deypay_staging`. Render labels the containing project environment **Production**. Use the **External Database URL** from this specific database's Connect menu for GitHub Actions. Render services use the internal URL, provided its certificate verifies (§5, Database TLS).
2. **Check the DBA prerequisites.** The owner reports all eight role scripts have already succeeded. The restricted `deypay_app` role is a separate prerequisite. The DBA must have withdrawn PUBLIC database access and schema CREATE and granted the required service-specific CONNECT privileges. The staging migration login needs authority to install `pgcrypto` in `auth_crypto`, create the migration objects, assign their documented owners and reapply grants. An existing production provider declaration blocks initialization. See [Runtime rollout](../engineering/RUNTIME.md).

   Runtime logins are provisioned separately, with strong, distinct passwords. The customer API and the verifier connect **as** `deypay_app` and `deypay_auth` themselves; the code refuses a member login for either (AUTHENTICATION-RELEASE.md, "Database installation and activation", step 1). Every other login holds exactly its one role, and no two services share a login.

   ```sql
   ALTER ROLE deypay_app  LOGIN PASSWORD '<…>';   -- deypay-core DATABASE_URL
   ALTER ROLE deypay_auth LOGIN PASSWORD '<…>';   -- deypay-core DEYPAY_AUTH_DATABASE_URL
   CREATE ROLE <webhooks_login>  LOGIN PASSWORD '<…>' IN ROLE deypay_provider_webhooks;  -- core
   CREATE ROLE <provider_login>  LOGIN PASSWORD '<…>' IN ROLE deypay_provider_worker;    -- core
   CREATE ROLE <signer_login>    LOGIN PASSWORD '<…>' IN ROLE deypay_custody_signer;     -- finops
   ALTER ROLE <signer_login> SET statement_timeout = '30s';
   ALTER ROLE <signer_login> SET idle_in_transaction_session_timeout = '30s';
   -- When email is enabled: the dedicated email login through `database.sh email-grants` (RUNTIME.md).
   -- Only when approved: deposit processor, chain lane (observer + verifier), withdrawal executor (finops).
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

The Blueprints set every non-secret value. The tables below show what each service needs and what the code enforces. `APP_ENV` is `staging` for the sandbox and `production` only for production.

**Database TLS.** In staging and production every pool requires `verify-full` TLS, whatever `sslmode` the URL carries. Use the Render database hostname whose certificate matches, with the system CA bundle that both images include **(confirm on the platform: internal or external URL)**. A mismatch shows as a startup refusal or a readiness 503.

### `deypay-core`

| Purpose | Variables | Notes |
|---|---|---|
| Listener and drain | `PORT=10000`, `SHUTDOWN_GRACE_SECONDS=75` | Binds `0.0.0.0:$PORT` unless `API_BIND_ADDR` is set. Render health check: `/health/ready`. `maxShutdownDelaySeconds: 90`. |
| Customer API | `DATABASE_URL` †, `DB_MAX_CONNECTIONS=5` | The restricted `deypay_app` login itself (§4). |
| Verifier | `DEYPAY_LOGIN_MODE=enabled`, `DEYPAY_AUTH_RELEASE`, `DEYPAY_LOGIN_ORIGIN=https://<app.example.com>`, `DEYPAY_AUTH_DATABASE_URL` †, `AUTH_DB_MAX_CONNECTIONS=4`, `DEYPAY_AUTH_SIGNING_KEY_FILE=/etc/secrets/auth-signing-key` | The `deypay_auth` login itself. Login mode and the verifier login are required together. |
| Webhooks and provider jobs | `ONSWITCH_ENABLED=true`, `ONSWITCH_ENVIRONMENT`, `ONSWITCH_SERVICE_KEY` †, `ONSWITCH_TIMEOUT_SECONDS=20`, `WEBHOOKS_DATABASE_URL` † (2), `PROVIDER_DATABASE_URL` † (3), `PROVIDER_WORKER_CONCURRENCY=1` | Both logins are required when OnSwitch is enabled and refused when it is not. Concurrency is at most `PROVIDER_DB_MAX_CONNECTIONS`. |
| Email (add when enabling) | `EMAIL_DATABASE_URL` † (3), `EMAIL_VERIFICATION_ENABLED` and/or `PASSWORD_RECOVERY_ENABLED`, `EMAIL_PROVIDER=resend`, `EMAIL_FROM`, `RESEND_API_KEY` †, `EMAIL_VERIFY_TOKEN_KEY` †, `EMAIL_VERIFY_BASE_URL=https://<app.example.com>/verify-email`, `PASSWORD_RESET_TOKEN_KEY` †, `PASSWORD_RESET_BASE_URL=https://<app.example.com>/reset-password` | Add these together, then redeploy. An enabled flow needs the email login, and an email secret needs an enabled flow. [LOCAL-EMAIL-VERIFICATION.md](../engineering/LOCAL-EMAIL-VERIFICATION.md) lists the limits. |
| Registration | `DEYPAY_REGISTRATION_MODE` and the screening settings | As in AUTHENTICATION-RELEASE.md. |

The core refuses `CUSTODY_*`, `DEPOSITS_`, `WITHDRAWALS_` and `CHAIN_DATABASE_URL`, RPC URLs, `FINOPS_PROCESSES`, `WORKER_MODE`, `RUNTIME_PROFILE`, `ONSWITCH_WALLET_CALLBACK_URL`, and any financial activation flag other than `false`.

### `deypay-finops`

| Process (`FINOPS_PROCESSES`) | Variables | Notes |
|---|---|---|
| all | `APP_ENV`, `LOG_LEVEL`, `SHUTDOWN_GRACE_SECONDS=75`, `FINOPS_PROCESSES=custody` | `maxShutdownDelaySeconds: 90`; one instance. |
| `custody` (UID 10111) | `CUSTODY_DATABASE_URL` †, `CUSTODY_DB_MAX_CONNECTIONS=2`, `CUSTODY_KEY_PROTECTOR=SOFTWARE_KEK_AES256GCM`, `CUSTODY_KEK_BASE64` †, `CUSTODY_POLL_SECONDS=10`, `CUSTODY_PROVISIONING_ENABLED`, and with provisioning `ONSWITCH_ENABLED`, `ONSWITCH_ENVIRONMENT`, `ONSWITCH_SERVICE_KEY` †, `ONSWITCH_TIMEOUT_SECONDS`, `ONSWITCH_WALLET_CALLBACK_URL` | The signer login (§4). KEK handling is in §10. |
| `deposits` (UID 10107), only when approved | `DEPOSITS_DATABASE_URL` †, `DEPOSIT_CREDITING_ENABLED=true`, optional `DEPOSIT_CREDITING_BATCH`, `WORKER_POLL_MS` | The deposit-processor login. |
| `withdrawals` (UID 10109), only when approved | `WITHDRAWALS_DATABASE_URL` †, `WITHDRAWAL_EXECUTION_ENABLED=true`, optional `WITHDRAWAL_EXECUTION_BATCH`, and the four `ONSWITCH_*` values | Also blocked by the fund-moving key exception (BLOCKERS.md). |
| `chain` (UID 10110), only when approved | `CHAIN_DATABASE_URL` †, `CHAIN_OBSERVER_ENABLED=true`, `POLYGON_RPC_URL` † and/or `SOLANA_RPC_URL` †, `CHAIN_RPC_TIMEOUT_SECONDS`, optional `CHAIN_OBSERVER_BATCH` | Holds no provider key. |

To add a process, append it to `FINOPS_PROCESSES` and add its login and settings in one change. A listed process whose activation flag is not `true` exits at startup and stops the worker; this is deliberate. An unlisted process's login or RPC URL refuses startup. The OnSwitch key reaches only custody, when provisioning, and withdrawals.

---

## 6. HTTPS, networking and service communication

- **Customer traffic.** Browsers talk only to `https://<app.example.com>` on Vercel. Vercel forwards every `/api/*` path to `deypay-core` (§8). The Next.js server's own requests go to `API_BASE_URL`.
- **Webhooks.** OnSwitch calls `deypay-core` directly at `https://<deypay-core host>/api/v1/webhooks/onswitch`, either its `onrender.com` hostname or a custom domain. Webhooks are never routed through Vercel.
- **Health.** `/health/live` and `/health/ready` are reachable at the core's own hostname, not through Vercel. They return only `{"status":…}`.
- **Finops** accepts no inbound traffic. It reaches PostgreSQL over Render's private network and reaches OnSwitch, and later RPC providers, over HTTPS.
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

These are set in Vercel project settings for the Production and Preview environments that serve the sandbox. Redeploy Vercel after changing them.

| Variable | Example | Purpose |
|---|---|---|
| `DEYPAY_EDGE_PROXY` | `1` | Makes Next.js proxy `/api/*` the way the ingress does (`next.config.mjs` `edgeRewrites`). The browser stays on one origin: the session cookie stays `__Host-` and first-party, and the CSP keeps `connect-src 'self'`. |
| `API_BASE_URL` | `https://<deypay-core-staging>.onrender.com` | The core. Used by the proxy and by server-side rendering. Must be an HTTPS origin with no path. |
| `DEYPAY_AUTH_BASE_URL` | the same core origin | The credential paths. The core serves them, so it equals `API_BASE_URL`. |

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

The signer reads its software KEK only from a file (`CUSTODY_KEK_FILE`), never from an environment variable. On Render the KEK reaches finops as one base64 environment variable, which only the root supervisor can read. The supervisor turns it into a file that only the custody account can read. A Render secret file is not used, because its permissions are unknown and every finops account could read it.

1. **Generate the KEK.** Generate each version on a trusted machine and never paste it into chat, tickets or Git:

   ```sh
   printf 'kek-v1=%s\n' "$(openssl rand -hex 32)" > custody-kek
   base64 < custody-kek | tr -d '\n'
   ```

   Keep an offline, access-controlled backup of `custody-kek`. Losing every copy makes the sealed keys unrecoverable.
2. **Store it in Render.** In `deypay-finops-staging`, set the printed single-line value as `CUSTODY_KEK_BASE64`. Render prompts for it at creation, and later changes go in the **Environment** tab. Then delete the local copy.
3. **What happens at startup.** `backend/deploy/finops-supervisor.sh` decodes it into `/run/deypay/custody/kek`. The file is 0400 in a 0700 directory, both owned by the custody account (UID 10111). The signer receives only `CUSTODY_KEK_FILE`. Invalid base64 or an empty value refuses startup. CI checks the file mode and owner, and checks that other accounts cannot read the file or the signer's environment (`render-runtime` job).
4. **Register the reference.** Register the reference with the DBA:

   ```sql
   INSERT INTO custody.root_keys(protector, key_reference, approval_reference)
   VALUES ('SOFTWARE_KEK_AES256GCM', 'kek-v1', '<approval ref>');
   ```

Rotation and residual risk are in WALLET-OPERATIONS.md §3. The self-hosted custody image (`custody.Dockerfile`, `CUSTODY_KEK_SOURCE`) is unchanged.

---

## 11. Webhooks: URL, authentication and replay protection

- **URL.** `https://<deypay-core host>/api/v1/webhooks/onswitch`. Set it as `ONSWITCH_WALLET_CALLBACK_URL` on finops so new wallets register it. Configure it in the OnSwitch dashboard where OnSwitch asks for one.
- **Authentication.** OnSwitch signs the raw body with the service key (`x-switch-signature`, HMAC-SHA256 hex). The core verifies the signature in constant time before anything is stored, and records the delivery through the webhook login only. Bodies are capped at 64 KiB.
- **Replays.** The webhook inbox stores one record per event identity, so a repeated delivery changes nothing. OnSwitch's timestamp header is not signed and gives no replay window. Deposits still need chain evidence before any credit, so a replayed or forged event can never move money.
- **Key exposure.** The same key authorizes OnSwitch payouts, so the public core holds a fund-moving key (BLOCKERS.md, "Render runtime activation").

---

## 12. Environment variables by service

Variables marked † are secrets. Enter them in the Render Dashboard or Vercel, never in the repository. "Blueprint" means the value is committed in `render/*.yaml`.

| Variable | Example format | Service |
|---|---|---|
| `RUST_IMAGE`, `RUNTIME_IMAGE` | `rust:bookworm@sha256:<digest>`, `debian:bookworm-slim@sha256:<digest>` | core, finops (Docker build arguments) |
| `APP_ENV`, `LOG_LEVEL`, `SHUTDOWN_GRACE_SECONDS` | `staging`, `info`, `75` (Blueprint) | core, finops |
| `PORT` | `10000` (Blueprint) | core |
| `DATABASE_URL` †, `DB_MAX_CONNECTIONS` | `postgresql://deypay_app:<password>@<host>:5432/deypay_staging`, `5` | core |
| `DEYPAY_AUTH_DATABASE_URL` †, `AUTH_DB_MAX_CONNECTIONS` | the `deypay_auth` login, `4` | core |
| `DEYPAY_LOGIN_MODE`, `DEYPAY_AUTH_RELEASE`, `DEYPAY_LOGIN_ORIGIN` | `enabled`, `<uuid>`, `https://<app.example.com>` | core |
| `DEYPAY_AUTH_SIGNING_KEY_FILE` (secret file `auth-signing-key` †) | `/etc/secrets/auth-signing-key` | core |
| `WEBHOOKS_DATABASE_URL` †, `PROVIDER_DATABASE_URL` †, their `*_DB_MAX_CONNECTIONS`, `PROVIDER_WORKER_CONCURRENCY` | own logins, `2`, `3`, `1` | core |
| `ONSWITCH_ENABLED`, `ONSWITCH_ENVIRONMENT`, `ONSWITCH_TIMEOUT_SECONDS` | `true`, `sandbox`, `20` | core, finops |
| `ONSWITCH_SERVICE_KEY` † | `<sandbox key>` | core, finops |
| `EMAIL_DATABASE_URL` † and the email settings | see §5 | core, when email is enabled |
| `FINOPS_PROCESSES` | `custody` | finops |
| `CUSTODY_DATABASE_URL` †, `CUSTODY_DB_MAX_CONNECTIONS` | the signer login, `2` | finops |
| `CUSTODY_KEY_PROTECTOR`, `CUSTODY_KEK_BASE64` † | `SOFTWARE_KEK_AES256GCM`, base64 of the KEK file (§10) | finops |
| `CUSTODY_PROVISIONING_ENABLED`, `CUSTODY_POLL_SECONDS` | `true` in staging, `false` in production until approved; `10` | finops |
| `ONSWITCH_WALLET_CALLBACK_URL` | `https://<deypay-core host>/api/v1/webhooks/onswitch` | finops |
| `DEPOSIT_CREDITING_ENABLED`, `WITHDRAWAL_EXECUTION_ENABLED`, `CHAIN_OBSERVER_ENABLED` | `false` until approved (Blueprint) | finops |
| `DEPOSITS_`, `WITHDRAWALS_`, `CHAIN_DATABASE_URL` †, `POLYGON_RPC_URL` †, `SOLANA_RPC_URL` † | only with approvals (§5) | finops |
| `DEYPAY_EDGE_PROXY`, `API_BASE_URL`, `DEYPAY_AUTH_BASE_URL` | `1`, the core origin (both) | Vercel frontend |

---

## 13. Persistence, backup and recovery

- **Database backups.** Use Render PostgreSQL's paid plans with point-in-time recovery for anything beyond a throwaway sandbox. Test a restore into a separate instance before relying on it **(confirm on the platform)**.
- **What backups contain.** They include ciphertext and wrapped keys, never the KEK. Back up the KEK separately and offline (§10). A database restore without its KEK version cannot decrypt the sealed keys.
- **Restoring.** After a restore, keep `deypay-finops` and `deypay-core` suspended. Reapply `database.sh grants` (it verifies itself), check `sqlx migrate info`, then start the services in the order in §15.

---

## 14. Domain, CORS and secure cookies

- **Domain.** Point `<app.example.com>` at Vercel. The same value must be:
  - `DEYPAY_LOGIN_ORIGIN` on `deypay-core`;
  - the browser origin in the database's authentication release;
  - the base of the email links.
- **CORS.** None is needed, because the browser never calls Render directly. Don't add CORS headers to the APIs.
- **Cookies.** The session cookie is `__Host-deypay_session`: Secure, HttpOnly, SameSite=Lax, host-only and `Path=/`. It works only on HTTPS, on the exact app host. A `*.vercel.app` preview hostname is a different origin; sign-in works only on the hostname configured in the release.

---

## 15. Deployment order and verification checklist

1. **Database** (§4): roles, runtime logins, migrations, grants, registry, provider environment and authentication release. The Render staging grant retry must have passed first.
2. **Services** (§3): create both from `render/staging.yaml` with their values, the verifier key file and the KEK.
3. **Core.** `https://<deypay-core host>/health/ready` returns 200. The log shows `DeyPay core listening` with `verifier: true`, `webhooks: true` and `lanes: 1`. An unsigned `POST /api/v1/webhooks/onswitch` returns 401.
4. **Finops.** The log shows `Started custody as UID 10111`, then `custody signer configuration accepted` with `provisioning: true`. The worker stays running.
5. **Vercel** (§8): set both origins to the core and redeploy. `https://<app.example.com>/status` loads, and `/login` renders.
6. **Provider catalog.** Within a minute the core log shows the catalog check. `integrations.provider_assets` statuses change from `DOCUMENTED`; expect `CATALOG_VERIFIED` for listed assets.
7. **Sandbox routes for onboarding**, as the DBA under change control:
   - enable the networks and USDC/USDT asset networks you want to test (`enabled`, `deposits_enabled`, `deposit_enabled`, `status = 'ENABLED'`);
   - add a `DEPOSIT_ADDRESS_PROVISIONING` capability row for the `sandbox` environment, with its evidence reference.
8. **Check automatic onboarding** (§18).
9. **Retire superseded services.** Suspend any services created from the previous nine-service plan.
10. **Later, and only with approvals:** add `deposits`, `chain` or `withdrawals` to `FINOPS_PROCESSES` (§5, WALLET-OPERATIONS.md §6).

---

## 16. Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| Core exits: "Financial-operations configuration is refused by the public core" or "Financial activation runs only…" | A finops variable or activation flag is set on the core. Move it to finops. |
| Core exits: "… go together", "… and only then", "needs an enabled mail flow" | A feature is enabled without its login, or a login or secret is set without its feature. Add or remove both together (§5). |
| Core exits: "Restricted application database login unavailable" or "Workload database permissions or connectivity unavailable" | A URL uses the wrong login, the login lacks or exceeds its role, or TLS verification failed. `DATABASE_URL` must log in as `deypay_app` itself; webhook and provider logins hold exactly their role (§4). |
| Core exits: "Each core workload needs its own database login" | Two variables carry the same URL. Give each workload its own login. |
| Finops exits: "Secret files are refused…" | A Render secret file was added to finops. Delete it and use environment variables (§10). |
| Finops exits: "… does not belong to the financial-operations deployment" | A core variable or a generic `DATABASE_URL` is set on finops. Remove it. |
| Finops exits: "The supervisor must start as root…" or a `setpriv` error | The platform did not allow the identity change. Finops stays down by design. Record it in BLOCKERS.md; do not run the processes under one account. |
| Finops exits: "<process> exited unexpectedly" | That process refused its configuration; the log above names the reason. A listed process whose activation flag is not `true` always does this. |
| `/health/ready` returns 503 | A login used by the listener (customer, verifier or webhooks) is unreachable or lacks its role. Check TLS and the grants. |
| `sqlx migrate run` fails on pgcrypto or roles | `auth-roles.psql` wasn't run first, or the admin login lacks `CREATEROLE` or extension rights. |
| A grant script raises "Runtime roles may execute only…" | A login or role holds more than it should. Remove the extra grant; never edit the check. |
| Login returns 403 or the cookie is not set | The origin differs from `DEYPAY_LOGIN_ORIGIN` or the release origin, the site isn't served over HTTPS, or a preview hostname is in use. |
| The browser gets 404 on `/api/...` | `DEYPAY_EDGE_PROXY`, `API_BASE_URL` or `DEYPAY_AUTH_BASE_URL` is missing on Vercel. Redeploy after setting them. |
| Signer: "custody signer not started; custody stays disabled" | The KEK is malformed or `CUSTODY_KEY_PROTECTOR` is wrong. Check `CUSTODY_KEK_BASE64` (§10). |
| Setup screen stays "Setting up your secure wallet" | Finops isn't running or provisioning is disabled; no route is enabled; there is no sandbox capability row; or OnSwitch refused the key (logs show `PROVIDER_*` codes). Check `wallets.wallet_provisioning_requests.last_error_code`. |
| Setup screen shows "Your wallet needs a hand" | A route failed five times. A typical case is the Solana key-derivation question (BLOCKERS.md). Check `last_error_code` and resolve it with an operator. |
| OnSwitch webhooks get 401 | The core's key differs from the key OnSwitch signs with, or the environment doesn't match. |

---

## 17. Promoting from sandbox to production

Promotion is a new deployment of the **same topology** from `render/production.yaml`, not a switch:

- a separate production database declaring `production`;
- `deypay-core-production` and `deypay-finops-production`, with `APP_ENV=production`, `ONSWITCH_ENVIRONMENT=production` and production keys;
- a new KEK, never the sandbox one;
- a new authentication release and the production domain;
- manual deploys of an approved commit only (`autoDeployTrigger: off`).

Production starts with `CUSTODY_PROVISIONING_ENABLED=false`. Change it only once production OnSwitch access and its approvals are recorded.

Before any customer funds:

- Complete the approvals in BLOCKERS.md: custody facts, the Solana derivation result, RPC providers, fees, limits, ceilings, screening policy and legal publication. Include the two runtime exceptions: verifier co-location and the fund-moving key in the core.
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
2. **Stop the writers.** Suspend `deypay-finops`, then `deypay-core`.
3. **Recreate.** For a hosted sandbox, create a **new** Render PostgreSQL instance, or drop and recreate the sandbox database as its owner. Locally with Compose, `docker compose down --volumes` (LOCAL-DEVELOPMENT.md) removes only the local volume.
4. **Initialize the disposable database.** Follow the [runtime database rollout](../engineering/RUNTIME.md) for the application login, database ACLs and the `database.sh roles`, `migrate` and `grants` commands. Run `database.sh registry` against that same disposable database. Apply its sandbox environment and authentication release (§4, step 4), then resume the services and follow §15, steps 3–7.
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
