# Local Deployment Guide

Use this guide in **Git Bash on Windows**, under your regular Windows account. Docker Desktop runs four Linux containers: the frontend, HTTPS ingress, PostgreSQL and a single API image containing the isolated backend workloads. Only the HTTPS ingress publishes a host port. The database, accounts and migrations in this guide belong to the Docker project.

## 1. Check the workstation

Start Docker Desktop with the WSL 2 backend and Linux containers. Install Git for Windows (with Git Bash, OpenSSL and curl), GitHub CLI (`gh`), and Node.js (22 is used in CI). The deployment helper uses Node to validate Compose configuration. No Rust toolchain, npm install, frontend build or Windows PostgreSQL client is required.

```bash
git --version
bash --version | head -1
openssl version
curl --version | head -1
node --version
gh --version | head -1
wsl.exe --status
docker context show
docker info --format '{{.ServerVersion}} {{.OSType}}/{{.Architecture}}'
docker compose version
gh auth status --hostname github.com
```

Expect a reachable local Linux AMD64 engine (`linux/x86_64` or `linux/amd64`). Docker Desktop 29.9.3 and Compose 5.7.1 were used on the Windows workstation. If GitHub authentication is missing, run `gh auth login --hostname github.com --web`, then `gh repo view Kenule-Africa/Daypay`. The account needs read access to the repository and Actions artifacts. A GitHub login is only for downloading the release.

## 2. Create a dedicated deployment checkout

Run once from Git Bash. Use a separate directory from your working PR checkout so updates can select exact commits. The following commands assume this location throughout.

```bash
mkdir -p "$HOME/deypay-local"
gh repo clone Kenule-Africa/Daypay "$HOME/deypay-local/source"
```

**At the start of each Git Bash session**, run this block. Keep these settings consistent across installations and updates. If 8443 is occupied, choose another free port before first startup and use that same port for browser origins and email links.

```bash
cd "$HOME/deypay-local/source"
export DEYPAY_DOCKER_CONFIG="$(cygpath -am "$HOME/.deypay/docker")"
export DEYPAY_DOCKER_PROJECT=deypay-docker
export HTTPS_PORT=8443
REPO=Kenule-Africa/Daypay
BASE_URL="https://localhost:$HTTPS_PORT"
dp() { bash scripts/docker-local.sh "$@"; }
dc() {
  MSYS2_ARG_CONV_EXCL='*' DEYPAY_DOCKER_CONFIG="$(cygpath -am "$DEYPAY_DOCKER_CONFIG")" \
    docker compose -p "$DEYPAY_DOCKER_PROJECT" \
    --env-file "$(cygpath -am "$DEYPAY_DOCKER_CONFIG/images.env")" -f compose.yaml "$@"
}
```

`DEYPAY_DOCKER_PROJECT` names the containers, private networks and persistent volume (`deypay-docker_pgdata` by default). `DEYPAY_DOCKER_CONFIG` must point to a private directory **outside** the checkout. Keep the forward-slash Windows path produced by `cygpath -am`: native Windows OpenSSL needs it during initialization. Reusing a volume requires its matching configuration, particularly the database passwords and CA. The port is loopback-only. Leave `DOCKER_HOST` unset when using the normal Docker Desktop context.

## 3. Select and download a verified release

Use the **Phase 1 verification** run for the approved revision you want to operate. Select the branch in the command below (for this PR use `fix/remove-customer-reserved-balance`; for a merged release use `main`). Record the numeric run ID and full commit SHA from the same row. The release job uploads `deypay-images` for seven days. If it has expired, use a successful rerun for that revision or select a newer reviewed revision with its own artifact.

```bash
gh run list -R "$REPO" --workflow phase-one.yml --branch fix/remove-customer-reserved-balance \
  --status success --limit 8 --json databaseId,headSha,displayTitle \
  --jq '.[] | [.databaseId,.headSha,.displayTitle] | @tsv'
```

Run the following **in the deployment checkout**. Use it again when updating. It checks the workflow, revision and five required jobs before selecting the checkout and downloading its bundle. A failed command in the subshell stops the selection. Continue only after it prints the verified revision.

```bash
read -rp 'Actions run ID: ' RUN_ID
read -rp 'Expected full commit SHA: ' SHA
BUNDLE="$HOME/.deypay/releases/$RUN_ID"
(
  set -eu
  [[ $RUN_ID =~ ^[0-9]+$ && $SHA =~ ^[0-9a-f]{40}$ ]]
  test "$(gh run view "$RUN_ID" -R "$REPO" --json headSha --jq .headSha)" = "$SHA"
  test "$(gh run view "$RUN_ID" -R "$REPO" --json workflowName,conclusion --jq '[.workflowName,.conclusion]|join("|")')" = 'Phase 1 verification|success'
  test "$(gh run view "$RUN_ID" -R "$REPO" --json jobs --jq '[.jobs[]|select(.conclusion=="success")|.name]|sort|join("|")')" = 'backend|frontend|release|staging-init-regression (16)|staging-init-regression (18)'
  test -z "$(git status --porcelain)"
  git fetch origin "$SHA"
  git switch --detach "$SHA"
  mkdir -p "$BUNDLE"
  gh run download "$RUN_ID" -R "$REPO" -n deypay-images -D "$BUNDLE"
  test -s "$BUNDLE/images.tar.gz"
  grep -Fxq "REVISION=$SHA" "$BUNDLE/images.env"
  printf 'Verified revision %s\n' "$SHA"
)
```

The bundle contains the API and frontend images, `images.env` with expected IDs and immutable PostgreSQL/nginx references, and a CI resource sample. `dp pull` loads the application images from the archive, verifies their IDs, revision labels and Linux AMD64 platform, then pulls the two infrastructure images by digest. Leave the files together.

## 4. Initialize and start the complete local stack

```bash
dp init && dp pull "$BUNDLE/images.env" && dp up && dp health
```

`init` creates the configuration before any container starts. On Windows it restricts NTFS access to the current user before writing the secrets. Keep the directory and its protected backups private. Its contents include:

| Path under `$DEYPAY_DOCKER_CONFIG` | Purpose |
|---|---|
| `runtime.env` | Private, literal `NAME=value` settings passed to the API supervisor. |
| `images.env` | Selected, verified image references and IDs. Managed by `pull`. |
| `postgres/password`, `logins/core`, `logins/<lane>` | Generated administrative and per-workload passwords. Optional lane files are created by `lane-db`. |
| `ca.crt`, `ca.key` | Public local CA certificate for verification and private issuing key. |
| `postgres/`, `ingress/` | Separate server certificates and private keys. PostgreSQL copies its key into a permission-restricted container filesystem. |

`up` starts Docker PostgreSQL, creates or checks the restricted Core login, installs prerequisite roles, applies and verifies SQLx migrations from the selected API image, installs versioned grants and the stablecoin registry, validates the Compose configuration, then waits for the services. The migrator is a separate short-lived process. Core gets `deypay_app`; Auth has the two proof-confirmation grants. Ledger and custody owners remain isolated. Use `dp migrate` when an explicit migration/grant check is required. Both commands target the project volume over its private network. Leave the native Windows PostgreSQL installation and its service running as usual.

## 5. Verify HTTPS and open the application

```bash
curl --cacert "$DEYPAY_DOCKER_CONFIG/ca.crt" -sS -o /dev/null -w 'Login HTTP %{http_code}\n' "$BASE_URL/login"
dp health
```

Expect HTTP 200 and four healthy containers. `dp health` runs the API readiness probe inside the container. The outer ingress intentionally returns 404 for public `/health/` paths. A login page response confirms routing and TLS; session issuance also needs an approved Auth release.

To trust the local CA in browsers using the Windows trust store, first inspect the public certificate you just generated, then import it into **Current User** trusted roots. Trusting a CA grants certificate-issuing authority to whoever holds its private key. Install only your own `ca.crt`. Run from Git Bash:

```bash
openssl x509 -in "$DEYPAY_DOCKER_CONFIG/ca.crt" -noout -subject -dates -fingerprint -sha256
MSYS2_ARG_CONV_EXCL='*' "$SYSTEMROOT/System32/certutil.exe" -user -addstore Root "$(cygpath -aw "$DEYPAY_DOCKER_CONFIG/ca.crt")"
explorer.exe "$BASE_URL/login"
```

Restart the browser if it has cached an earlier certificate. Use `localhost` as the browser hostname: nginx selects the TLS virtual host by name. Browsers with an independent trust store need the same public CA imported there. Server certificates are issued for 365 days and the CA for 730 days. Preserve the private configuration; certificate expiry requires coordinated replacement of the relevant cert/key files, CA copies and trust if the CA changes. Re-running `init` reuses an existing configuration.

## 6. Configure runtime workloads

**The default installation is complete for local startup.** Core, the private database relay, gateway and health process run; disabled Auth and webhook listeners answer unavailable. PostgreSQL, HTTPS and frontend pages work. Customer registration, sign-in, delivery, custody, provider work and moving money each have further prerequisites. Initialization supplies no customer accounts, funds or release approvals. An authenticated wallet shows the available ledger amount.

Edit the private file only after the required credentials and approvals exist. Use a plain-text editor, one literal assignment per line, UTF-8 without BOM. Keep existing generated URLs, avoid duplicate keys and omit shell quotes, `export` and command substitutions inside the file. Compose reads it in raw format. Close the editor before applying changes.

```bash
notepad.exe "$(cygpath -aw "$DEYPAY_DOCKER_CONFIG/runtime.env")"
```

| Setting and location | Value or source |
|---|---|
| `APP_ENV`, `CORE_DATABASE_URL`, `CORE_DB_MAX_CONNECTIONS` in `runtime.env` | Already generated: `local`, private `deypay_app@postgres/deypay` DSN with `sslmode=verify-full` and `/opt/deypay/ca.crt`, pool 3. |
| `DEYPAY_LANES` in `runtime.env` | Empty initially. Comma-separated optional names without spaces; Core is implicit. Each selected lane must have its own login and a valid feature configuration. |
| `<LANE>_DATABASE_URL`, `<LANE>_DB_MAX_CONNECTIONS` | Generate each URL with `dp lane-db NAME` after PostgreSQL initialization. Optional pool override 1–100. Core, Auth, FinOps and custody must use distinct logins on the same database. |
| `DEYPAY_POOL_BUDGET` in `runtime.env`; `PG_CONNECTIONS` in Git Bash | Default instance budget 32, PostgreSQL default 60. The supervisor checks the active pool sum. The Compose verifier allows headroom for 10 other connections. Change sizing deliberately and rerun `up`. |
| `PORT`, `API_BASE_URL` | Compose supplies API port 8000 and internal frontend upstream `http://api:8000`. Only `HTTPS_PORT` changes the browser port. No frontend secrets are required. |

For optional workloads, provision **only** the needed lane, e.g. `dp lane-db webhooks`. This installs its restricted login/grants and adds the matching URL to `runtime.env`. Provisioning alone starts no worker. Add its nonsecret settings and credentials, add the lane to `DEYPAY_LANES` and run `dp up && dp health`. To disable it, remove its name from the list and run `up` again; keep its protected login for subsequent starts.

### Auth, registration and recovery

Base startup needs **no** signing key. To attach an already approved local authentication release, first run `dp lane-db auth`. In the private editor set `DEYPAY_LANES=auth` (retain any other approved names), `CORE_DEYPAY_LOGIN_MODE=enabled`, `AUTH_DEYPAY_LOGIN_MODE=enabled`, `CORE_DEYPAY_LOGIN_ORIGIN=https://localhost:8443`, and both `CORE_DEYPAY_AUTH_RELEASE` and `AUTH_DEYPAY_AUTH_RELEASE` to the **same approved UUID**. Set `AUTH_SIGNING_KEY` to the matching secret, 64 hexadecimal characters. The supervisor materializes the verifier-only key file. `AUTH_DEYPAY_AUTH_SIGNING_KEY_FILE` is reserved for the supervisor. Apply with `dp up && dp health`.

An administrator must already have provisioned the matching active `identity.auth_policy` for environment `local`, the exact HTTPS origin (including port), approved state list, hashing costs, limits, lifetimes and release references. A random replacement key or UUID will fail verification. Neither `init` nor `lane-db` creates a policy or a customer. Keep Auth off until those inputs are available. [Auth release and rotation procedure](AUTHENTICATION-RELEASE.md)

Registration is separate. `CORE_DEYPAY_REGISTRATION_MODE=sandbox` requires sandbox registration documents and a current approved compromised-password dataset readable **inside** Core. The stock Compose file has no bind mount for this dataset. Recovery similarly requires an approved dataset readable by Auth. A Windows path typed into `runtime.env` does not make a file available in the container. Enable these flows only after their data, mounting and release requirements have been met. The following are the projected settings; leave optional tuning unset to use implementation defaults.

| Workload | Private `runtime.env` inputs |
|---|---|
| Core registration | `CORE_DEYPAY_SCREENING_FILE` (container path), `CORE_DEYPAY_SCREENING_SHA256`, `CORE_DEYPAY_SCREENING_VALID_UNTIL_UNIX` (Unix seconds), `CORE_DEYPAY_REGISTRATION_ATTEMPTS_PER_MINUTE`; approved hashing parameters `CORE_DEYPAY_ARGON2_MEMORY_KIB`, `CORE_DEYPAY_ARGON2_ITERATIONS`, `CORE_DEYPAY_ARGON2_LANES`, `CORE_DEYPAY_HASH_CONCURRENCY`. |
| Core verification routes | `CORE_EMAIL_VERIFICATION_ENABLED`; optional `CORE_EMAIL_VERIFY_MAX_GUESSES`, `CORE_EMAIL_VERIFY_REQUESTS_PER_MINUTE`, `CORE_EMAIL_RESEND_COOLDOWN_SECONDS`, `CORE_EMAIL_RESEND_LIMIT_PER_HOUR`. Enabling routes alone does not deliver mail. |
| Auth recovery routes | `AUTH_PASSWORD_RECOVERY_ENABLED`, `AUTH_DEYPAY_SCREENING_FILE`, `AUTH_DEYPAY_SCREENING_SHA256`, `AUTH_DEYPAY_SCREENING_VALID_UNTIL_UNIX`; optional `AUTH_PASSWORD_RESET_COOLDOWN_SECONDS`, `AUTH_PASSWORD_RESET_LIMIT_PER_HOUR`, `AUTH_PASSWORD_RESET_MAX_GUESSES`. |

### Email worker and Resend

For an approved local verification-mail workflow, run `dp lane-db email`. Add `email` to `DEYPAY_LANES`. In the private editor set the following for the verification worker. Replace the bracketed value before saving. Generate a dedicated token key in your approved secret manager; use a separate 32-byte key for recovery. Verification and reset links use the browser's HTTPS origin.

```dotenv
EMAIL_EMAIL_PROVIDER=mock
EMAIL_EMAIL_VERIFICATION_ENABLED=true
EMAIL_EMAIL_VERIFY_TOKEN_KEY=<64 hexadecimal characters>
EMAIL_EMAIL_VERIFY_BASE_URL=https://localhost:8443/verify-email
```

If approved recovery is also configured, set `EMAIL_PASSWORD_RECOVERY_ENABLED=true`, `EMAIL_PASSWORD_RESET_TOKEN_KEY` and `EMAIL_PASSWORD_RESET_BASE_URL=https://localhost:8443/reset-password`. Optional settings are `EMAIL_EMAIL_VERIFY_TTL_SECONDS`, `EMAIL_PASSWORD_RESET_TTL_SECONDS`, `EMAIL_EMAIL_RETRY_BASE_SECONDS`, `EMAIL_EMAIL_TIMEOUT_SECONDS`, `EMAIL_EMAIL_MAX_ATTEMPTS` and `EMAIL_WORKER_POLL_MS`. The supervisor also accepts `EMAIL_EMAIL_LEASE_SECONDS`; verification delivery derives its lease from timeout. Apply with `dp up && dp health`.

**Resend cannot deliver from this local profile.** For `APP_ENV=local`, the verification and recovery workers accept provider `mock` and send no email to an inbox. Leave Resend credentials absent on the workstation. In an approved published environment the email lane instead requires `EMAIL_EMAIL_PROVIDER=resend`, `EMAIL_EMAIL_FROM=DEYPAY <deypay@kenuleafrica.xyz>` and `EMAIL_RESEND_API_KEY` from the authorized Resend account for that verified sender, alongside the relevant token keys, HTTPS URLs and feature flags. Those three settings do not convert the local profile into a published release. [Local email verification](LOCAL-EMAIL-VERIFICATION.md)

### FinOps and OnSwitch sandbox

Core does not need a provider key. FinOps webhook intake and outbound jobs are independently enabled. To configure **intake only** on your dedicated local sandbox, obtain an authorized OnSwitch sandbox service key. First inspect the local database declaration:

```bash
dc exec -T --user postgres postgres psql -X -d deypay -c 'TABLE integrations.provider_environment'
```

Proceed only for an empty result or an existing `sandbox` row. If empty, declare this **Docker database** as sandbox. If already sandbox, skip the insert. A different declaration requires investigation.

```bash
dc exec -T --user postgres postgres psql -X -v ON_ERROR_STOP=1 -d deypay \
  -c "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox')"
```

Run `dp lane-db webhooks`, then edit `runtime.env`. On an otherwise default installation the entries are:

```dotenv
DEYPAY_LANES=webhooks
WEBHOOKS_ONSWITCH_ENABLED=true
WEBHOOKS_ONSWITCH_ENVIRONMENT=sandbox
WEBHOOKS_ONSWITCH_SERVICE_KEY=<your authorized sandbox service key>
```

Save one `DEYPAY_LANES` entry, preserving other selected names. Run the check below. A 401 for the unsigned request demonstrates that the enabled intake rejects it. A 503 indicates the boundary is unavailable. Neither result establishes provider acceptance. The loopback listener cannot receive callbacks from OnSwitch over the internet.

```bash
dp up && dp health
curl --cacert "$DEYPAY_DOCKER_CONFIG/ca.crt" -sS -o /dev/null \
  -w 'Unsigned webhook HTTP %{http_code}\n' --data '{}' "$BASE_URL/api/v1/webhooks/onswitch"
```

The remaining workloads require separate decisions. Use the named `lane-db` command, select the lane in `DEYPAY_LANES` and provide the listed inputs **only for an approved workflow**. A database login or API credential alone grants no financial activation. Boolean switches take `true` or `false`. For any authorized OnSwitch consumer below, `<PREFIX>_ONSWITCH_ENABLED=true`, `<PREFIX>_ONSWITCH_ENVIRONMENT=sandbox` and `<PREFIX>_ONSWITCH_SERVICE_KEY` are lane-specific; `<PREFIX>_ONSWITCH_TIMEOUT_SECONDS` is optional. Keep production credentials out of this project.

| Lane and database command | Inputs and prerequisites |
|---|---|
| `webhooks` · `dp lane-db webhooks` | `WEBHOOKS_` OnSwitch settings above. Verifies signatures and persists inbox events. |
| `provider` · `dp lane-db provider` | `PROVIDER_` OnSwitch settings for the approved sandbox adapter and matching database declaration. Optional `PROVIDER_PROVIDER_WORKER_CONCURRENCY`, `PROVIDER_PROVIDER_JOB_LEASE_SECONDS` and `PROVIDER_WORKER_POLL_MS`. Processes durable provider jobs. |
| `deposits` · `dp lane-db deposits` | `DEPOSITS_DEPOSIT_CREDITING_ENABLED=true`; optional `DEPOSITS_DEPOSIT_CREDITING_BATCH` and `DEPOSITS_WORKER_POLL_MS`. Credits require eligible evidence and database release gates. |
| `withdrawals` · `dp lane-db withdrawals` | `WITHDRAWALS_WITHDRAWAL_EXECUTION_ENABLED=true` and `WITHDRAWALS_` OnSwitch inputs; optional `WITHDRAWALS_WITHDRAWAL_EXECUTION_BATCH` and `WITHDRAWALS_WORKER_POLL_MS`. Requires approved execution, custody and reconciliation controls. |
| `chain` · `dp lane-db chain` | `CHAIN_CHAIN_OBSERVER_ENABLED=true`; authorized `CHAIN_POLYGON_RPC_URL` and/or `CHAIN_SOLANA_RPC_URL` for the networks observed. Optional `CHAIN_CHAIN_OBSERVER_BATCH`, `CHAIN_CHAIN_RPC_TIMEOUT_SECONDS`, `CHAIN_WORKER_POLL_MS`. Use endpoints for the approved chain/network. |
| `custody` · `dp lane-db custody` | Separate signer login, `CUSTODY_CUSTODY_KEY_PROTECTOR=SOFTWARE_KEK_AES256GCM` and protected supervisor input `CUSTODY_KEK` containing approved key-reference records (`reference=64-hex-key`). `CUSTODY_CUSTODY_KEK_FILE` is supervisor-managed. Optional `CUSTODY_CUSTODY_POLL_SECONDS`. Address provisioning additionally needs approval, `CUSTODY_CUSTODY_PROVISIONING_ENABLED=true`, `CUSTODY_` OnSwitch settings and `CUSTODY_ONSWITCH_WALLET_CALLBACK_URL` where required. Keep the signer off without an approved key-custody/recovery procedure and a supported secret injection method for the key set. Do not paste a multiline key set into raw line-oriented `runtime.env`. |

Pool defaults per selected lane are Auth 4, webhooks 2, email 3, provider 3, deposits 2, withdrawals 2, chain 2 and custody 2. Inputs are allowlisted per process. Never substitute the PostgreSQL administrator URL, share signing material across workloads or change an approval row to get a green readiness result. Provider sandbox acceptance, public callback access, wallet provisioning, independent chain evidence and live financial activation are separate gates. [Provider capabilities](PROVIDER-CAPABILITIES.md) · [Wallet operations](WALLET-OPERATIONS.md) · [Open gates](BLOCKERS.md)

## 7. Operate, inspect and back up

Run in the deployment checkout after loading the session settings in section 2. Logs can contain operational metadata; inspect locally and redact before sharing. Avoid commands that print the resolved Compose environment, process environment or passwords.

```bash
dp health
dp logs api
dp logs frontend ingress
dp logs postgres
dp stats
dc ps
docker volume inspect "${DEYPAY_DOCKER_PROJECT}_pgdata" --format '{{.Name}}'
```

For administrator inspection use the container's `postgres` OS account and Unix socket with peer authentication. This opens **Docker PostgreSQL** without publishing 5432 or putting a password in shell history. Interactive prompts and read-only examples:

```bash
dc exec -T --user postgres postgres psql -X -d deypay -c 'SELECT current_database(),current_user'
dc exec -T --user postgres postgres psql -X -d deypay \
  -c 'SELECT version, success FROM _sqlx_migrations ORDER BY version DESC LIMIT 5'
dc exec -T --user postgres postgres psql -X -d deypay \
  -c "SELECT rolname, rolcanlogin FROM pg_roles WHERE rolname IN ('deypay_app','deypay_auth')"
dc exec --user postgres postgres psql -X -d deypay
```

Type `\q` to exit psql. If Git Bash cannot allocate a TTY, use the `-T ... -c` commands instead.

Make a backup while PostgreSQL is healthy. The configuration directory already has a private NTFS ACL. Store a separately protected backup of that directory and the matching release manifest; the database dump does not include cluster logins, private configuration or external signing keys. Keep recoverable copies off the machine under your backup policy.

```bash
stamp=$(date -u +%Y%m%d%H%M%S)
dump="$DEYPAY_DOCKER_CONFIG/deypay-$stamp.dump"
dp backup "$dump" && dp restore "$dump" "deypay_restore_$stamp"
```

The helper uses a custom-format logical dump, refuses to overwrite a dump, restores in one transaction into a **new** `deypay_restore_*` database and prints the latest successful migration. It leaves the active database named `deypay`. Inspect the restored database before accepting a backup:

```bash
dc exec -T --user postgres postgres psql -X -d "deypay_restore_$stamp" \
  -c 'SELECT count(*) FROM _sqlx_migrations WHERE success'
```

Restoration for an actual cutover requires separate administrator verification of roles, grants, row counts and ledger reconciliation, plus a controlled cutover plan. A failed restore may leave its new target database behind; use a fresh target when retrying.

## 8. Stop, restart or update without losing data

For a normal stop and later restart, use the same checkout, configuration directory and Compose project name:

```bash
dp down
dp up && dp health
```

`down` removes containers and project networks. The named PostgreSQL volume and private configuration persist. Avoid `down --volumes`, volume pruning and regenerating passwords during an update.

For a **new version**, use this order:

1. With the current release running, perform the backup and test restore in section 7. Record the old SHA (`git rev-parse HEAD`), run ID and volume name. Keep its release bundle.
2. Stop the current services with `dp down`, preserving the volume. Repeat section 3 for the newer approved run on the same deployment checkout, updating `SHA`, `RUN_ID` and `BUNDLE`. Keep the original `DEYPAY_DOCKER_PROJECT`, `DEYPAY_DOCKER_CONFIG` and configured port.
3. Apply and verify the update:

```bash
dp pull "$BUNDLE/images.env" && dp up && dp health
curl --cacert "$DEYPAY_DOCKER_CONFIG/ca.crt" -sS -o /dev/null -w 'Login HTTP %{http_code}\n' "$BASE_URL/login"
dp stats
```

The helper rechecks the database and applies forward migrations and grants before starting the new API. Never assume an older image is compatible after migrations. On failure, preserve the dump and volume, inspect logs and migration history, and recover against a separate database if necessary.

## 9. Troubleshooting

| Symptom | Check or action |
|---|---|
| Docker unavailable, wrong architecture or remote context refused | Start Docker Desktop, select its local Linux context, then repeat `docker context show` and `docker info`. The helper accepts local named-pipe or Unix-socket endpoints. |
| GitHub returns 403, no artifact, or release selection stops | Check `gh auth status`, repository, run ID, SHA, all five jobs and artifact expiry. Reauthenticate or select a verified, available artifact. |
| Incomplete config or image identity mismatch | Keep existing secrets. Check that `BUNDLE` points to a single run containing both files and that its manifest revision equals the checkout. Download a fresh copy from that run and repeat `pull`. Choose a new config **and** project only for a genuinely new installation. |
| Port occupied, TLS handshake fails, or browser warns | Check `dc ps`, `dp logs ingress`, `HTTPS_PORT`, hostname `localhost`, certificate dates and the current user's trust store. Test with `curl --cacert`. A native PostgreSQL service on 5432 can coexist. |
| Password authentication fails or migrations refuse to proceed | Confirm project volume and original private config match; check `dp logs postgres`. Restore the matching credentials or use a verified recovery plan. Preserve migration history, grants and data. |
| API unhealthy after editing settings | Check `dp logs api` and `dp health`. Look for a duplicate/unknown lane, missing prefixed DSN, invalid pool budget, unavailable dataset, mismatched release/key, incorrect database environment or missing grants. Revert only the last optional edit and run `up` again. |
| Login page loads but authenticated actions return 503 | With the baseline profile this is expected. Check Auth release, exact browser origin, actual account/session and relevant feature policy. Financial actions require their own approvals. |
| No verification message, callback or financial result | Local mail is mock-only. OnSwitch intake requires a signed request; the private loopback URL has no public reachability. For unresolved outcomes use the approved reconciliation process. Never resend a financial operation to diagnose readiness. |
