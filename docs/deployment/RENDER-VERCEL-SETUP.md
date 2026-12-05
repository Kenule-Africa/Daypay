# Deploying DeyPay on Render and Vercel

Practical guide for a **sandbox** deployment of this repository, with the backend on Render and the Next.js frontend on Vercel, followed by the steps to promote it to production.

Render staging initialization succeeded on the PR #39 merge. SQLx verified all 28 migrations through `202612050001`. Grants, application privileges and the stablecoin registry passed verification, with financial gates inactive. The application deployment and activation gates remain open. [Hosted staging run 47511081721](https://github.com/Kenule-Africa/Daypay/actions/runs/47511081721) · [Activation blockers](../engineering/BLOCKERS.md)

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
| Render workspace | The Core and Auth web services, the FinOps worker and PostgreSQL. |
| Vercel team or project | The Next.js frontend. |
| A domain you control, for example `<app.example.com>` | One HTTPS origin for customers: Vercel serves it and proxies the APIs. |
| OnSwitch **sandbox** service key | The provider. Keep sandbox and production keys in different places (§9). |
| Resend account and API key (optional for a first sandbox) | Verification and password-reset email. |
| Polygon and Solana RPC endpoints (HTTPS) | The chain lane. Only needed once deposits or withdrawals are tested on chain. |
| GitHub Actions and an authorized staging database administrator | The DBA provisions role and database access. Actions installs PostgreSQL client 16 and SQLx CLI 0.8.6 for staging initialization (§4). |

---

## 2. Services and their roles

Each environment has Core and Auth as distinct public HTTPS web services, FinOps as a background worker, one managed PostgreSQL and Vercel for Next.js. Each service builds its matching `backend/deploy/*.Dockerfile`. The [runtime table](../engineering/RUNTIME.md#render-topology) lists the credentials and UIDs. A separate Render Auth web service is required because Vercel cannot route ordinary external rewrites to a private Render hostname. A Render background worker has no inbound address. [Render private networking](https://render.com/docs/private-network) · [Vercel external rewrites](https://vercel.com/docs/routing/rewrites#rewrites-to-external-origins)

## 3. Creating the services from the Blueprint

After deployment approval, select the environment's Blueprint on reviewed main. Check the PostgreSQL region before creation. Set the same digest-pinned Rust and Debian build images used by CI. Configure the web services with independent restricted logins in `DATABASE_URL`. Only Auth receives the verifier key in `/etc/secrets/auth-signing-key`. Core gets the approved reader origin. Both use the same release UUID. FinOps takes the signer login and base64-encoded KEK through its own environment. Only scheduled, explicitly enabled children receive their own provider secrets. Secret groups shared across the services defeat this boundary.

The staging Blueprint follows passing main checks. Production uses manual promotion. Confirm service-specific environment values, mounts, TLS hostname verification and the ability to drop Unix identities during the first authorized staging acceptance.

## 4. PostgreSQL and migrations

1. **Identify the existing database.** Its PostgreSQL name is `deypay_staging`. Render labels the containing project environment **Production**. Use the **External Database URL** from this specific database's Connect menu for GitHub Actions. Render services use the internal URL, provided its certificate verifies (§5, Database TLS).
2. **Check the DBA prerequisites.** The owner reports all eight role scripts have already succeeded. The restricted `deypay_app` role is a separate prerequisite. The DBA must have withdrawn PUBLIC database access and schema CREATE and granted the required service-specific CONNECT privileges. The staging migration login needs authority to install `pgcrypto` in `auth_crypto`, create the migration objects, assign their documented owners and reapply grants. An existing production provider declaration blocks initialization. See [Runtime rollout](../engineering/RUNTIME.md).

   Runtime logins are provisioned separately, with strong, distinct passwords. The customer API and the verifier connect **as** `deypay_app` and `deypay_auth` themselves; the code refuses a member login for either (AUTHENTICATION-RELEASE.md, "Database installation and activation", step 1). Every other login holds exactly its one role, and no two services share a login.

   ```sql
   ALTER ROLE deypay_app  LOGIN PASSWORD '<…>';   -- deypay-core DATABASE_URL
   ALTER ROLE deypay_auth LOGIN PASSWORD '<…>';   -- deypay-auth DATABASE_URL
   CREATE ROLE <provider_login>  LOGIN PASSWORD '<…>' IN ROLE deypay_provider_worker;    -- optional FinOps provider child
   CREATE ROLE <signer_login>    LOGIN PASSWORD '<…>' IN ROLE deypay_custody_signer;     -- finops
   ALTER ROLE <signer_login> SET statement_timeout = '30s';
   ALTER ROLE <signer_login> SET idle_in_transaction_session_timeout = '30s';
   -- When email is enabled: grant only the matching verification or reset worker functions to its separate mail login (§5).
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

The owner confirmed that the PostgreSQL 18 login `deypay_staging_user` owns the ten inspected application schemas and most objects. It has eight approved owner memberships and fifteen runtime memberships granted by `postgres` with ADMIN true, INHERIT false and SET false. The previous ledger assertion counted these creator grants as runtime memberships and rejected the same topology in CI. The historical Actions log retained only the end of that assertion block. [Staging run](https://github.com/Kenule-Africa/Daypay/actions/runs/47412948631)

**Keep the staging administrator credential exclusive to the protected initialization workflow and authorized administration.** Every API, signer and worker must use its own restricted credential. PostgreSQL can verify role paths but cannot identify a service using a copied administrator password. ADMIN lets this login delegate a runtime role or change its own access. Its existing ownership of the ledger trust anchors already places it inside the privileged administration boundary. [PostgreSQL role attributes](https://www.postgresql.org/docs/18/role-attributes.html)

The initializer checks the authenticated session and database, all expected roles, the owner memberships, and the ledger schema and its activation and operator-binding table owners. For an empty database with no migration history it requires actual database ownership. It accepts only direct bootstrap-superuser ADMIN-only edges to the named runtime roles. It checks alternate paths, unrelated administrator memberships, other grantees of the administrator or owner roles, and delegable paths to runtime identities. An active financial operator binding on the administrator also blocks initialization. Each financial grant transaction repeats the proof. All other roles still face the original membership and privilege assertions, including ADMIN-only and indirect membership.

If a check fails, the workflow reports a static condition. An authorized DBA should inspect the indicated ownership or membership path privately, including its grantor and all three option bits. Preserve the existing memberships and object owners while investigating. Unexpected delegation or actual runtime access needs its own reviewed correction. The deployment owner must resolve any shared service credential before retrying.

The owner-authorized retry on `main` at `63c7d0536f73e3d68876be8b0fa545f5501bef50` completed the ledger grants and all subsequent initialization checks. For future authorized retries, follow §4 step 3 and retain the existing migration history. [Hosted staging run 47511081721](https://github.com/Kenule-Africa/Daypay/actions/runs/47511081721)

### Retry after the provider-owned HMAC grant failure

Run 47407013982 reached migration `202612050001`. Its authentication grant transaction rolled back at the unconditional grant on `auth_crypto.hmac(bytea,bytea,text)`. On Render, `postgres` owns that function. The revised script checks that the binary overload belongs to `pgcrypto`, checks the private schema and reachable role privileges, and verifies execution for both authentication and public admission. If the authentication owner already has effective execution, the script preserves the provider ACL. If execution is missing, only an authorized grantor can supply the binary overload's `EXECUTE` privilege to `deypay_auth_owner`. The text overload needs no grant. [PostgreSQL extension ownership](https://www.postgresql.org/docs/16/sql-createextension.html)

1. After the fix is merged and the owner authorizes execution, open **Actions → Initialize Render staging database → Run workflow**. Start a fresh dispatch so it checks out the corrected `main` revision. Re-running the old job would reuse the failing revision.
2. Select **main**, type **deypay_staging** exactly, and complete the staging environment approval. Use the existing staging secret and allowlisted runner described above.
3. Verify that SQLx reports all 28 installed migrations through `202612050001` for this revision, followed by successful grants, registry, financial gate checks and **Staging initialization verified**. Record the new run URL, SHA and result in PROGRESS. A refused privilege check needs DBA review of the schema, role paths and binary function ACL. Preserve migration history and provider ownership throughout.

---

## 5. Process configuration

The Blueprints set every non-secret value. The tables below show what each service needs and what the code enforces. `APP_ENV` is `staging` for the sandbox and `production` only for production.

**Database TLS.** In staging and production every pool requires `verify-full` TLS, whatever `sslmode` the URL carries. Use the Render database hostname whose certificate matches, with the system CA bundle that all three images include **(confirm on the platform: internal or external URL)**. A mismatch shows as a startup refusal or a readiness 503.

### Core and Auth

Both bind the Render `PORT` and expose independent `/health/ready` endpoints. Set `DEYPAY_LOGIN_MODE=enabled` and the approved `DEYPAY_AUTH_RELEASE` when provisioning the release. Core uses `deypay_app` plus `DEYPAY_LOGIN_ORIGIN`. Auth uses `deypay_auth` and the matching signing-key file. Core can enable verification mail with its separate `EMAIL_DATABASE_URL`, verification key and delivery configuration. Auth can enable recovery with the screening dataset, `PASSWORD_RECOVERY_ENABLED=true`, `RECOVERY_EMAIL_DATABASE_URL`, reset-token key, exact reset URL and approved delivery settings. Apply only `email-verification-worker-grants.psql` to the Core mail login and only `password-recovery-worker-grants.psql` to Auth's recovery-mail login, using the respective `worker_role` psql variable. Use separate keys and provider credentials. Retire previous shared mail grants before enabling either lane.

### `deypay-finops`

| Process (`FINOPS_PROCESSES`) | Variables | Notes |
|---|---|---|
| all | `APP_ENV`, `LOG_LEVEL`, `SHUTDOWN_GRACE_SECONDS=75`, `FINOPS_PROCESSES=custody` | `maxShutdownDelaySeconds: 90`; one instance. |
| `custody` (UID 10111) | `CUSTODY_DATABASE_URL` †, `CUSTODY_DB_MAX_CONNECTIONS=2`, `CUSTODY_KEY_PROTECTOR=SOFTWARE_KEK_AES256GCM`, `CUSTODY_KEK_BASE64` †, `CUSTODY_POLL_SECONDS=10`, `CUSTODY_PROVISIONING_ENABLED`, and with provisioning `ONSWITCH_ENABLED`, `ONSWITCH_ENVIRONMENT`, `ONSWITCH_SERVICE_KEY` †, `ONSWITCH_TIMEOUT_SECONDS`, `ONSWITCH_WALLET_CALLBACK_URL` | The signer login (§4). KEK handling is in §10. |
| `provider` (UID 10105), optional | `PROVIDER_DATABASE_URL`, `ONSWITCH_ENABLED=true`, `ONSWITCH_ENVIRONMENT`, `ONSWITCH_SERVICE_KEY` | Restricted provider-job login for existing lookup and catalog work. |
| `deposits` (UID 10107), only when approved | `DEPOSITS_DATABASE_URL` †, `DEPOSIT_CREDITING_ENABLED=true`, optional `DEPOSIT_CREDITING_BATCH`, `WORKER_POLL_MS` | The deposit-processor login. |
| `withdrawals` (UID 10109), only when approved | `WITHDRAWALS_DATABASE_URL` †, `WITHDRAWAL_EXECUTION_ENABLED=true`, optional `WITHDRAWAL_EXECUTION_BATCH`, and the four `ONSWITCH_*` values | Subject to financial and provider activation gates. |
| `chain` (UID 10110), only when approved | `CHAIN_DATABASE_URL` †, `CHAIN_OBSERVER_ENABLED=true`, `POLYGON_RPC_URL` † and/or `SOLANA_RPC_URL` †, `CHAIN_RPC_TIMEOUT_SECONDS`, optional `CHAIN_OBSERVER_BATCH` | Holds no provider key. |

To add a process, append it to `FINOPS_PROCESSES` and add its login and settings in one change. A listed process whose activation flag is not `true` exits at startup and stops the worker; this is deliberate. An unlisted process's login or RPC URL refuses startup. The OnSwitch key reaches only custody, when provisioning, and the selected provider or withdrawal child.

---

## 6. HTTPS, networking and service communication

- Browsers send API requests to the canonical Vercel HTTPS origin. The seven verifier routes use Auth's public HTTPS origin. All remaining customer routes use Core. Access to either public service independently enforces its database permissions and application checks.
- Both web services expose minimal health responses. FinOps has no inbound endpoint. OnSwitch callback intake is disabled (§11).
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
| `DEYPAY_AUTH_BASE_URL` | `https://<deypay-auth-staging>.onrender.com` | Separate Auth HTTPS origin for the seven credential and session-control routes. |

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

## 11. Webhooks

OnSwitch signs the raw body with its service key, which can also authorize payouts. Neither public service can hold that key. Keep callback registration, wallet provisioning and dependent financial operations closed. The retained intake verifies the original bytes and acknowledges only after durable, deduplicated storage. Restoring callback service requires a provider-supported verification-only credential or another owner-reviewed trust boundary. [Provider capability evidence](../engineering/PROVIDER-CAPABILITIES.md)

## 12. Environment variables by service

The environment-specific Blueprints are the authoritative defaults. §5 lists optional lanes and §8 lists Vercel origins. Enter secrets in the matching service's secret store. Use a distinct role and credential per pool. AWS portability depends only on equivalent OCI execution, verified PostgreSQL TLS, HTTPS ingress and separate workload identities.

## 13. Persistence, backup and recovery

- **Database backups.** Use Render PostgreSQL's paid plans with point-in-time recovery for anything beyond a throwaway sandbox. Test a restore into a separate instance before relying on it **(confirm on the platform)**.
- **What backups contain.** They include ciphertext and wrapped keys, never the KEK. Back up the KEK separately and offline (§10). A database restore without its KEK version cannot decrypt the sealed keys.
- **Restoring.** After a restore, keep all three application services suspended. Reapply `database.sh grants` (it verifies itself), check `sqlx migrate info`, then start the services in the order in §15.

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

1. **Database** (§4): roles, runtime logins, migrations, grants, registry, provider environment and authentication release. The hosted staging initializer verified migrations, grants and registry in run 47511081721. Confirm the service logins, sandbox provider declaration and authentication release before startup.
2. Create the three services after owner approval. Check readiness independently for Core and Auth. Verify that FinOps starts the selected children under their restricted UIDs and accepts no inbound connections.
3. Set distinct Core and Auth origins in Vercel. At the canonical site, check cookie attributes, approved-origin login, cross-origin refusal, authenticated customer reads and session revocation with an approved disposable account.
4. Confirm callbacks return a non-success and financial activation stays closed. Optional FinOps provider lookups require a sandbox key and the sandbox database declaration.
5. Verify lease recovery, shutdown and secret isolation before retiring superseded services. Onboarding and financial operations retain their separate prerequisites (§18 and the activation register).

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
| Callback returns a non-success | Intake is closed by design (§11). |

---

## 17. Promoting from sandbox to production

Promotion is a new deployment of the **same topology** from `render/production.yaml`, not a switch:

- a separate production database declaring `production`;
- `deypay-core-production`, `deypay-auth-production` and `deypay-finops-production`, with `APP_ENV=production`, `ONSWITCH_ENVIRONMENT=production` and production keys;
- a new KEK, never the sandbox one;
- a new authentication release and the production domain;
- manual deploys of an approved commit only (`autoDeployTrigger: off`).

Production starts with `CUSTODY_PROVISIONING_ENABLED=false`. Change it only once production OnSwitch access and its approvals are recorded.

Before any customer funds:

- Complete the approvals in BLOCKERS.md: custody facts, the Solana derivation result, RPC providers, fees, limits, ceilings, screening policy and legal publication. Obtain provider evidence for scoped callback authentication before enabling callback-dependent functionality.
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
2. **Stop the writers.** Drain all three services.
3. **Recreate.** For a hosted sandbox, create a **new** Render PostgreSQL instance, or drop and recreate the sandbox database as its owner. Local recovery uses a new isolated named volume as described in LOCAL-DEVELOPMENT.md.
4. **Initialize the disposable database.** Follow the [runtime database rollout](../engineering/RUNTIME.md) for the application login, database ACLs and the `database.sh roles`, `migrate` and `grants` commands. Run `database.sh registry` against that same disposable database. Apply its sandbox environment and authentication release (§4, step 4), then follow the authorized application checks in §15.
5. **Once the callback and activation gates are cleared, check onboarding with a fresh customer:**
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
