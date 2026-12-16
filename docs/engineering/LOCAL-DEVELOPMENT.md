# Local Deployment Guide

Use this guide in **Git Bash on Windows** under your regular Windows account. Docker Desktop runs four Linux containers: the frontend, the HTTPS ingress, PostgreSQL 16 and one API image. The API image contains the isolated Core, Auth, FinOps, Email and custody workloads. Only the HTTPS ingress publishes a host port, and only on loopback. The database, logins and migrations in this guide belong to the Docker project. No native backend process, Windows service account or local Rust build is involved.

## 1. Check the workstation

Start Docker Desktop with the WSL 2 backend and Linux containers. Install Git for Windows (with Git Bash, OpenSSL and curl), GitHub CLI (`gh`), and Node.js (CI uses 22). The helper uses Node to validate the Compose configuration, generate release IDs and verify the screening dataset. You do not need a Rust toolchain, an npm install, a frontend build or a Windows PostgreSQL client.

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

Expect a reachable local Linux AMD64 engine. The owner workstation used Docker Desktop 29.9.3. If GitHub authentication is missing, run `gh auth login --hostname github.com --web`. The account needs read access to the repository and its Actions artifacts. GitHub is used only to download the verified images. `local-auth` also downloads the pinned public screening list from GitHub once.

Plan for about 200 MiB of container memory at idle, plus Docker Desktop and WSL overhead. The [resource section](#resource-use) lists measured values.

## 2. Prepare the deployment checkout

Deploy from your clean checkout of `main` (for example `~/Desktop/Projects/DeyPay`). Do not deploy from a feature-branch worktree. **At the start of each Git Bash session**, run this block. Keep the values consistent across installations and updates. If 8443 is in use, choose another free port before the first `local-auth` and keep using it: the authentication release and email links include the port.

```bash
cd ~/Desktop/Projects/DeyPay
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

`DEYPAY_DOCKER_PROJECT` names the containers, private networks and the two persistent volumes, `deypay-docker_pgdata` (database) and `deypay-docker_outbox` (local email). `DEYPAY_DOCKER_CONFIG` must be a private directory **outside** the checkout. Keep the forward-slash path that `cygpath -am` produces. Reusing a volume requires its matching configuration, especially the database passwords and CA. Leave `DOCKER_HOST` unset when you use the normal Docker Desktop context.

## 3. Select and download verified images from `main`

Use the successful **Phase 1 verification** run for the merged `main` commit. Record the run ID and full commit SHA from the same row.

```bash
gh run list -R "$REPO" --workflow phase-one.yml --branch main --event push \
  --status success --limit 5 --json databaseId,headSha,displayTitle \
  --jq '.[] | [.databaseId,.headSha,.displayTitle] | @tsv'
```

Run the following in the deployment checkout, for the first installation and for each update. It checks the workflow, commit and all five required jobs, moves the clean `main` checkout to exactly that commit and downloads the tested image bundle. A failed check stops it. Continue only after it prints the verified revision. The release job keeps `deypay-images` for seven days. If the artifact has expired, rerun the workflow for that commit or choose a newer verified one.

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
  git switch main
  git fetch origin main
  git merge --ff-only "$SHA"
  test "$(git rev-parse HEAD)" = "$SHA"
  mkdir -p "$BUNDLE"
  gh run download "$RUN_ID" -R "$REPO" -n deypay-images -D "$BUNDLE"
  test -s "$BUNDLE/images.tar.gz"
  grep -Fxq "REVISION=$SHA" "$BUNDLE/images.env"
  printf 'Verified revision %s\n' "$SHA"
)
```

The bundle contains the API and frontend images, `images.env` with their expected IDs and the PostgreSQL and nginx digests, and a CI resource sample. `dp pull` loads the images, verifies their IDs, revision labels and Linux AMD64 platform, then pulls the two infrastructure images by digest. Keep the files together.

## 4. First-time deployment

```bash
dp init && dp pull "$BUNDLE/images.env" && dp up && dp health
```

`init` creates the private configuration before any container starts. On Windows it restricts the NTFS ACL to the current user before writing secrets. `init` reuses an existing configuration. Contents:

| Path under `$DEYPAY_DOCKER_CONFIG` | Purpose |
|---|---|
| `runtime.env` | Private literal `NAME=value` settings for the API supervisor, including the local Auth key and email token keys after `local-auth`. |
| `images.env` | Selected, verified image references and IDs. Managed by `pull`. |
| `postgres/password`, `logins/core`, `logins/<lane>` | Generated administrator and per-workload database passwords. |
| `ca.crt`, `ca.key` | Local CA certificate and its private issuing key. |
| `postgres/`, `ingress/` | Separate server certificates and keys. |
| `screening/` | Public password-screening digests and their local release record. Mounted read-only. |

`up` starts PostgreSQL and creates or checks the restricted Core login. It installs prerequisite roles, then applies and verifies the SQLx migrations from the selected API image. Next it installs the versioned grants and the stablecoin registry, validates the Compose model and waits for all services. A separate short-lived process runs the migrations. Ledger and custody owners stay isolated. After `up`, the application serves pages. Sign-in returns 503 until you complete §6.

## 5. Verify HTTPS and trust the local CA

The Git for Windows curl uses Windows Schannel. Schannel tries to check revocation, and the private local CA publishes no revocation list, so plain `curl --cacert` fails with `CRYPT_E_NO_REVOCATION_CHECK` ("the revocation status is unknown"). Add `--ssl-revoke-best-effort`. Curl still verifies the chain against `ca.crt` and the host name and skips only the missing revocation source. Do not use `-k`/`--insecure` or `--ssl-no-revoke`.

```bash
curl --ssl-revoke-best-effort --cacert "$DEYPAY_DOCKER_CONFIG/ca.crt" -sS -o /dev/null -w 'Login HTTP %{http_code}\n' "$BASE_URL/login"
dp health
```

Expect HTTP 200 and four healthy containers. `dp health` runs the API readiness probe inside the container. The ingress deliberately returns 404 for public `/health/` paths.

To open the application in a browser, inspect your own CA certificate, then import it into the **Current User** trusted roots. Trusting a CA lets whoever holds its private key issue certificates that this account trusts. Install only your own `ca.crt`.

```bash
openssl x509 -in "$DEYPAY_DOCKER_CONFIG/ca.crt" -noout -subject -dates -fingerprint -sha256
MSYS2_ARG_CONV_EXCL='*' "$SYSTEMROOT/System32/certutil.exe" -user -addstore Root "$(cygpath -aw "$DEYPAY_DOCKER_CONFIG/ca.crt")"
explorer.exe "$BASE_URL/login"
```

Use `localhost` as the hostname, because nginx selects the certificate by name. Restart the browser if it cached an older certificate. Browsers with their own trust store need the same CA imported there. Server certificates are valid for 365 days and the CA for 730 days.

## 6. Enable local authentication, registration and email

Run once per installation, and again whenever you want to re-verify the setup:

```bash
dp local-auth && dp health
```

`local-auth` works only when `runtime.env` has `APP_ENV=local`. It is safe to repeat: it never resets the database, replaces an existing key or release, or removes customers. In order, it:

1. **Checks for conflicts before changing anything.** It reads `runtime.env`, the private `logins/` files and the database (read-only) and refuses, with `local-auth refused: … Nothing was changed.`, when:
   - the Core and Auth release IDs differ;
   - the configured release differs from the active one;
   - the active release has no record in `runtime.env`;
   - the signing key does not match the active release;
   - the environment is not `local`;
   - `HTTPS_PORT` or the origin differs from the provisioned one;
   - a protected key is malformed;
   - a lane DSN disagrees with its private login file;
   - an existing database login's private credential is missing or rejected.

   A refused run leaves database credentials, policies, keys, token keys, accounts, wallets and `runtime.env` exactly as they were.
2. Downloads Django's common-password list at a pinned commit and verifies it against the reviewed Git blob and digest. It then adds the policy-shaped variants and the committed supplement (§6.1), and accepts the result only if it matches the pinned dataset digest. It writes `screening/passwords.sha256` and a record marked *local-workstation-only*. The local dataset does not expire.
3. Applies migrations and grants, the same as `up`.
4. Creates the restricted `deypay_auth` login for Auth and a separate email-worker login, each with its own generated password in `logins/`.
5. If `runtime.env` lacks them, generates a fresh release UUID, a 32-byte Auth signing key and two distinct email token keys, and saves them to `runtime.env` before the database refers to them.
6. In one transaction, with the key as a bound parameter and statement logging suppressed, installs the active `identity.auth_policy` for environment `local` and origin `https://localhost:$HTTPS_PORT`. It uses the owner-approved workstation values: sign-in allowed only in `CONTACT_VERIFIED`, 15-minute idle and 8-hour absolute sessions, 30-second assertions, Argon2id 19,456 KiB / 2 passes / 1 lane / 2 slots, and 30 logins per minute with 5 per identifier. It also installs the admission limits (30 per minute per operation, 5 per subject for recovery and username checks) and selects the v1.0 sandbox legal documents. An existing matching release is kept. A different active release, a retired ID, a different origin or a mismatched key stops the command without changes.
7. Enables `auth` and `email` in `DEYPAY_LANES` with matching release IDs, the HTTPS origin, sandbox registration, email verification, password recovery, the screening file and digest, and the private outbox. Production uses `published` instead of `sandbox` and does not use the outbox. It removes the `*_DEYPAY_SCREENING_VALID_UNTIL_UNIX` settings left by earlier versions. It then restarts the stack.

Every step after the conflict check is safe to repeat. If a run is interrupted (closed terminal, network loss, Docker restart), run `dp local-auth` again to complete it with the same release and keys.

The approval references in the policy state that no hosted approval exists. [Authentication release](AUTHENTICATION-RELEASE.md#local-workstation-release) · [Email outbox](LOCAL-EMAIL-VERIFICATION.md)

To change `HTTPS_PORT` after provisioning, follow the release rotation procedure. Customers must then sign in again.

### 6.1 Password policy and local screening

Registration and password reset apply the owner-approved enrollment policy:
- 8–128 characters, counted as Unicode characters;
- at least one uppercase letter (A–Z);
- at least one lowercase letter (a–z);
- at least one number (0–9);
- at least one special character (any punctuation or symbol).

Passwords are never trimmed, transformed or truncated, and they do not expire. Sign-in does not apply the policy, so existing passwords keep working.

The backend then screens the password at submission (never per keystroke, never through an external service). It compares the SHA-256 of the exact password, and of its lowercase form, against the local dataset. The lowercase form is used only for this comparison. The local dataset has 59,009 entries, pinned by digest in `infrastructure/runtime/local-screening.mjs`:

| Part | Content |
|---|---|
| Source | Django's common-password list (19,640 lowercase entries). |
| Generated variants | The 1,000 most common alphabetic entries with typical digit and symbol suffixes (`1!`, `@123`, `2025!` …) and leetspeak forms (`p@ssw0rd` …). |
| Supplement | Commonly reused compliant passwords in `local-screening-supplement.txt`, pinned by digest. |

As a result, compliant passwords such as `Password1!`, `P@ssw0rd123` and `Welcome@123` are refused. This is workstation test coverage only. It is not a production breached-password corpus, and meeting the format rules does not make a password secure. Production screening is a separate decision that still needs approval (DECISIONS.md).

If the dataset is missing or corrupted, the stack still starts. Sign-in, existing sessions, the dashboard, profile, wallets and every other workload keep working. Registration and password-reset completion return a controlled 503. A reset link refused this way is not consumed. `dp health` reports `Password screening: DEGRADED`, and the API log records `screening="degraded"`. Restoring a valid file, for example by running `dp local-auth`, restores enrollment within seconds without a restart.

## 7. Customer journey

1. Open `$BASE_URL/register`. Enter synthetic details, accept the sandbox Terms and acknowledge the Privacy Notice. The password needs 8–128 characters with an uppercase letter, a lowercase letter, a number and a special character (§6.1). The checklist under the field turns green as each requirement is met. **Create account** stays disabled until every requirement is met and the confirmation matches.
2. Within a few seconds the Email workload publishes the verification message. Read it, open the link and select **Verify email**:

   ```bash
   dp mail
   dp mail show latest
   ```

3. Sign in at `$BASE_URL/login`. The dashboard, profile, security and wallet pages load. New USDC and USDT wallets show zero. Deposits, transfers and withdrawals stay unavailable until their own approvals and workloads exist.
4. To recover a password, use **Forgot password**, run `dp mail show latest`, open the reset link and choose a new password. All existing sessions end.
5. **Resend** is available after a 60-second cooldown and makes the previous link invalid. Delete used messages with `dp mail delete <id>`.

An automated run of the same journey through the HTTPS ingress, the API and the outbox is available. It registers a synthetic `journey-…@example.test` customer:

```bash
NODE_EXTRA_CA_CERTS="$DEYPAY_DOCKER_CONFIG/ca.crt" node scripts/local-journey.mjs "$BASE_URL"
```

It checks the pages, the sandbox documents, rejected registrations, verification and resend, superseded and reused links, wrong passwords, foreign origins, cookie attributes, the dashboard and wallets, refresh rotation, logout, recovery and reset. CI runs it on every release build.

## 8. Optional workloads and settings

Base startup and `local-auth` cover the customer account journey. Each financial workload has further prerequisites. Initialization supplies no funds or financial approvals. Edit the private file only after the required credentials and approvals exist. Use a plain-text editor and write one literal assignment per line, in UTF-8 without BOM. Don't add quotes, `export` or command substitution. Close the editor before you apply changes with `dp up`.

```bash
notepad.exe "$(cygpath -aw "$DEYPAY_DOCKER_CONFIG/runtime.env")"
```

| Setting | Value or source |
|---|---|
| `DEYPAY_LANES` | Comma-separated optional workloads without spaces. Core is implicit. `local-auth` adds `auth,email`. Each lane needs its own login (`dp lane-db NAME`) and a valid configuration. |
| `<LANE>_DATABASE_URL`, `<LANE>_DB_MAX_CONNECTIONS` | Written by `dp lane-db NAME`; optional pool override 1–100. Workloads use distinct logins on the same database. |
| `DEYPAY_POOL_BUDGET`; `PG_CONNECTIONS` in Git Bash | Instance budget (default 32) and PostgreSQL limit (default 60). Core 3 + Auth 4 + Email 3 = 10. The Compose verifier keeps 10 connections spare. |
| `AUTH_SIGNING_KEY`, `EMAIL_EMAIL_VERIFY_TOKEN_KEY`, `EMAIL_PASSWORD_RESET_TOKEN_KEY` | Managed by `local-auth`. Never edit, copy or share them. The supervisor gives the signing key only to Auth, in a file only Auth can read. |
| `EMAIL_EMAIL_PROVIDER` | `outbox` locally. Resend is accepted only in staging and production, with `EMAIL_EMAIL_FROM` and `EMAIL_RESEND_API_KEY` for the verified sender. |

Optional tuning, each with a lane prefix: `CORE_EMAIL_RESEND_COOLDOWN_SECONDS`, `CORE_EMAIL_RESEND_LIMIT_PER_HOUR`, `CORE_EMAIL_VERIFY_MAX_GUESSES`, `AUTH_PASSWORD_RESET_COOLDOWN_SECONDS`, `AUTH_PASSWORD_RESET_LIMIT_PER_HOUR`, `EMAIL_EMAIL_VERIFY_TTL_SECONDS`, `EMAIL_PASSWORD_RESET_TTL_SECONDS` and `EMAIL_WORKER_POLL_MS`. Leave them unset to keep the defaults.

### Administrative console (Batch 5)

```sh
dp admin-console                                            # once: admin lane login, local MFA key, lane enabled
dp admin-invite you@example.com 'Your Name' PLATFORM_ADMINISTRATION LOCAL-1
```

- `admin-console` runs the migrations, creates the `docker_admin` login (a member of `deypay_admin_gateway` only), stores a random `ADMIN_MFA_KEY` in the private runtime file, and adds `admin` to `DEYPAY_LANES`.
- `admin-invite` prints a one-time link, `https://localhost:8443/admin/invitation#…`. Open it, set a password, scan the QR code with any TOTP app, and keep the recovery codes.
- For two-person actions, invite a second administrator in another browser profile. Both commands work only with `APP_ENV=local`.
- Roles are listed in [the permission matrix](../admin/PERMISSIONS.md). Nothing is seeded: no default administrator, password or secret exists.

### Email delivery and identity verification (Batch 3)

Locally, email stays on the `outbox` provider: nothing reaches Brevo and no credit is used. Brevo (`EMAIL_EMAIL_PROVIDER=brevo`) and the notification mailer need the owner's API key and verified senders; see [RUNTIME](RUNTIME.md#batch-3-settings-dec-040--dec-042). Do not send real email from a workstation without the owner's authorization.

Identity verification needs the `kyc` lane (`dp lane-db kyc`), the Didit **sandbox** workflow `9ff0bbcd-3a0b-4cdc-92c8-c0657ed265d5`, the owner's sandbox API key, and the webhook secret in the webhooks lane. An administrator then enables `compliance.identity_verification_settings` for `sandbox`. Without these, `/app/verification` shows "Not available yet" and financial features stay closed.

### FinOps and OnSwitch sandbox

Core does not need a provider key. FinOps webhook intake and outbound jobs are independently enabled. DEYPAY has two environments: this local deployment, which uses OnSwitch **sandbox** credentials, and production, which uses live credentials (DEC-028). There is no acceptance mode.

Declare this Docker database as sandbox once. The command reads the current declaration first. It inserts `sandbox` only when the database is undeclared and `APP_ENV=local`. It does nothing when the database is already sandbox. It refuses a production declaration and never changes an existing one.

```bash
dp provider-env sandbox
dp financial-status
```

`financial-status` is read-only. It shows:

- the declared environment;
- registered custody root keys;
- open custody shortfalls and deposit recovery hints;
- the selected lanes;
- whether a custody KEK set is present (never its value).

Until the database is declared, each provider-facing lane reports not ready and logs the command to run instead of failing every job with PV001. A lane whose configured OnSwitch environment differs from the declaration stays not ready until the configuration is corrected. Never change the declaration to make a lane ready.

To configure **intake only**, obtain an authorized OnSwitch sandbox service key.

Run `dp lane-db webhooks`, then edit `runtime.env`. Append `webhooks` to the existing `DEYPAY_LANES` value (for example `auth,email,webhooks`) and add:

```dotenv
WEBHOOKS_ONSWITCH_ENABLED=true
WEBHOOKS_ONSWITCH_ENVIRONMENT=sandbox
WEBHOOKS_ONSWITCH_SERVICE_KEY=<your authorized sandbox service key>
```

Run the check below. A 401 for the unsigned request demonstrates that the enabled intake rejects it. A 503 indicates the boundary is unavailable. Neither result establishes provider acceptance. The loopback listener cannot receive callbacks from OnSwitch over the internet.

```bash
dp up && dp health
curl --ssl-revoke-best-effort --cacert "$DEYPAY_DOCKER_CONFIG/ca.crt" -sS -o /dev/null \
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
| `custody` · `dp lane-db custody` | Separate signer login and the software KEK set managed by `dp custody-kek` (below). `CUSTODY_KEK` holds comma-separated `reference=64-hex-key` records; the supervisor writes one record per line to the signer's protected `CUSTODY_CUSTODY_KEK_FILE`. Optional `CUSTODY_CUSTODY_POLL_SECONDS`. Address provisioning additionally needs approval, `CUSTODY_CUSTODY_PROVISIONING_ENABLED=true`, `CUSTODY_` OnSwitch settings and `CUSTODY_ONSWITCH_WALLET_CALLBACK_URL` where required. |

**Software KEK.** Each command is idempotent and changes nothing on failure:

| Command | Effect |
|---|---|
| `dp custody-kek init APPROVAL_REFERENCE` | Generates an AES-256-GCM key and sets `CUSTODY_KEK` and `CUSTODY_CUSTODY_KEY_PROTECTOR=SOFTWARE_KEK_AES256GCM` in `runtime.env`. Registers the key as the active root key in `custody.root_keys`. If a key set already exists and matches the database, it reports the set as ready. |
| `dp custody-kek rotate APPROVAL_REFERENCE` | Saves a new key to `runtime.env` first. Then the previous root key becomes decrypt-only and the new one becomes active. Existing wallets stay readable. |
| `dp custody-kek backup NEW_FILE` | Writes the key set to a new file with mode 0600. Store it offline: without it, custodial wallet secrets cannot be recovered. |
| `dp custody-kek restore FILE` | Restores the key set after a configuration loss. The file must contain every registered root key. |

Run `dp up` after `init`, `rotate` or `restore` so that the signer reads the new set. Key values are never printed.

**Internal transfers and balance sync.** Use the `withdrawals` lane with `WITHDRAWALS_` OnSwitch settings and the `chain` lane with RPC endpoints. Sending to a DEYPAY user also needs an approved `INTERNAL_TRANSFER` fee schedule and a `payments.internal_transfer_activations` row for the route; nothing is seeded. The withdrawal worker records `GET /wallet/{id}/balance` as reconciliation evidence and reads wallet history to recover missed deposit webhooks. The chain lane verifies those receipts and observes custodial balances. See [WALLET-OPERATIONS.md](WALLET-OPERATIONS.md).

**Customer experience (Batch 4).** Notifications are projected by the `withdrawals` lane and appear in the app without email. To render email links locally, set `NOTIFICATION_APP_BASE_URL=http://localhost:3000` (loopback HTTP is accepted only in `local`). Payment links open at `/pay/<token>`; the scanner at `/app/scan` needs a browser that grants camera access to localhost or a picture.

**NGN payments and conversion (Batch 2).** These run in the same `withdrawals` lane (bank directory, account lookups, quotes, initiation and status) and `chain` lane (funding transfers and revenue receipts). They need no new settings.
- **Configuration.** Apply `infrastructure/postgres/payments-v1-configuration.psql` as the database administrator, with an `approval_reference`.
- **Revenue wallet.** Leave the revenue wallet and recipient identifiers unset locally. Fee-bearing quotes then stay unavailable, while conversion (no fee) and the bank directory work.
- **Corporate wallet.** Never use a real corporate wallet for local work.

See [WALLET-OPERATIONS.md § 14](WALLET-OPERATIONS.md#14-ngn-payments-conversion-and-revenue-batch-2).

Pool defaults per selected lane are Auth 4, webhooks 2, email 3, provider 3, deposits 2, withdrawals 2, chain 2 and custody 2. Inputs are allowlisted per process. Never substitute the PostgreSQL administrator URL, share signing material across workloads or change an approval row to get a green readiness result. Provider sandbox acceptance, public callback access, wallet provisioning, independent chain evidence and live financial activation are separate gates. [Provider capabilities](PROVIDER-CAPABILITIES.md) · [Wallet operations](WALLET-OPERATIONS.md) · [Open gates](BLOCKERS.md)


## 9. Operate, back up and restore

Run these in the deployment checkout after loading the session block. Logs can contain operational metadata. Inspect them locally and redact before sharing. Avoid commands that print the resolved Compose environment, a process environment or passwords.

```bash
dp health
dp logs api
dp logs frontend ingress
dp logs postgres
dp stats
docker volume ls --filter "label=com.docker.compose.project=$DEYPAY_DOCKER_PROJECT"
```

For read-only administrator inspection, use the container's `postgres` OS account with peer authentication. This does not publish port 5432 or put a password in shell history:

```bash
dc exec -T --user postgres postgres psql -X -d deypay -c 'SELECT version, success FROM _sqlx_migrations ORDER BY version DESC LIMIT 5'
dc exec -T --user postgres postgres psql -X -d deypay -c 'SELECT id, environment, origin, enabled FROM identity.auth_policy'
dc exec -T --user postgres postgres psql -X -d deypay -c 'SELECT count(*) FROM identity.users'
```

**Back up** while PostgreSQL is healthy. The dump includes customers, wallets, the ledger and the authentication release, but not cluster logins or the private configuration. Back up the configuration directory separately: it holds the passwords and keys that match the dump. Keep both private and off the machine under your backup policy. The local outbox holds only short-lived links and needs no backup.

```bash
stamp=$(date -u +%Y%m%d%H%M%S)
dump="$DEYPAY_DOCKER_CONFIG/deypay-$stamp.dump"
dp backup "$dump" && dp restore "$dump" "deypay_restore_$stamp"
dc exec -T --user postgres postgres psql -X -d "deypay_restore_$stamp" -c 'SELECT count(*) FROM _sqlx_migrations WHERE success'
```

`backup` writes a custom-format dump and refuses to overwrite an existing file. `restore` checks the dump. It then restores it in one transaction into a **new** `deypay_restore_*` database and prints the latest migration. The active `deypay` database is not touched. Use this to verify every backup.

**Safe restoration of the live database** replaces `deypay` with a restored copy and keeps the current database as a fallback in the same volume. Restore only a dump from this installation, together with its matching configuration directory, because the logins and the Auth key must agree with the restored release. First verify the dump with `dp restore` as above, then:

```bash
dp down
dc up -d --wait postgres
dc exec -T --user postgres postgres psql -X -v ON_ERROR_STOP=1 -d postgres   -c "ALTER DATABASE deypay RENAME TO deypay_prev_$stamp"   -c "ALTER DATABASE deypay_restore_$stamp RENAME TO deypay"   -c "ALTER DATABASE deypay CONNECTION LIMIT -1"
dp local-auth && dp health
```

`local-auth` reapplies the database privileges, migrations and grants and confirms that the release matches `runtime.env`. To roll back, repeat the renames in reverse. Drop `deypay_prev_*` only after you have verified the restored data, including ledger reconciliation. Never use `down --volumes` or `docker volume prune` on this project.

## 10. Stop, restart, update and resource use

Stop and restart with the same checkout, configuration directory and project name. `down` removes containers and networks. The PostgreSQL and outbox volumes and the private configuration persist. Accounts, wallets, sessions within their lifetime, keys and the authentication release survive.

```bash
dp down
dp up && dp health
```

To **update** to a newer verified `main` commit:

1. With the current release running, back up and test the restore (§9). Record the current SHA (`git rev-parse HEAD`), run ID and volume names. Keep the previous bundle.
2. Repeat §3 for the newer run. It fast-forwards the clean `main` checkout to the verified commit and downloads its images.
3. Apply and verify:

   ```bash
   dp pull "$BUNDLE/images.env" && dp local-auth && dp health
   curl --ssl-revoke-best-effort --cacert "$DEYPAY_DOCKER_CONFIG/ca.crt" -sS -o /dev/null -w 'Login HTTP %{http_code}\n' "$BASE_URL/login"
   dp stats
   ```

`local-auth` includes everything `up` does and confirms the release, keys, screening data and lanes. It is a no-op for settings that are already correct. Migrations only move forward. Never assume an older image works with a migrated database. If an update fails, keep the dump and volumes, check the logs and migration history, and recover into a separate database.

### Resource use

These idle values were measured on the owner workstation with `dp stats` (Docker Desktop 29.9.3). They exclude Docker Desktop and WSL overhead.

| Container | Base install, optional workloads disabled (2026-12-07) | With `local-auth`: Core, Auth and Email active (2026-12-08) |
|---|---:|---:|
| API | 5.8 MiB | 9.9 MiB |
| Frontend | 99.1 MiB | 58.5 MiB |
| PostgreSQL | 80.1 MiB | 55.3 MiB |
| Ingress | 4.1 MiB | 2.7 MiB |
| Total | 189.2 MiB | 126.4 MiB |

Both columns are single idle samples. The second was taken about a minute after a restart, so the frontend and PostgreSQL caches were still small. Expect totals between these values. The three active workloads add about 4 MiB to the API container.

Container limits stay at API 640 MiB, frontend 352 MiB, PostgreSQL 448 MiB and ingress 64 MiB. Workloads that are not enabled consume nothing.

## 11. Decommission the legacy native environment

The Docker deployment does not use the earlier native environment (`%LOCALAPPDATA%\DeyPayAuthDev`, its PostgreSQL 18 data directory on port 55432 and the `DeyPayDevAPI` and `DeyPayDevAuth` Windows accounts). Its customer data is **not** migrated. Remove it with the reviewed script. The default mode is a dry run that prints the inventory:

```powershell
cd $env:USERPROFILE\Desktop\Projects\DeyPay
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\windows\Remove-LegacyNativeDeployment.ps1
```

Review the output. Then open PowerShell with **Run as administrator**, signed in as the same Windows user, and run the destructive cleanup. The script never requests elevation itself, and refuses `-Execute` before any change when not elevated:

```powershell
cd $env:USERPROFILE\Desktop\Projects\DeyPay
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\windows\Remove-LegacyNativeDeployment.ps1 -Execute
```

The script removes only what it can prove belongs to the legacy environment, in this order. It stops at the first failure and lists what was already done.

1. **Identify.** Accounts are matched by exact SID against the installer's records. They must be non-administrator local accounts of this machine. Scheduled tasks and services match only when their principal resolves to one of those SIDs, or when their program or PostgreSQL `-D` directory lies inside `%LOCALAPPDATA%\DeyPayAuthDev` (an exact path-prefix check; no name or suffix matching).
2. **Refuse links.** Any junction, symbolic link or other reparse point in the directory or its ancestors aborts the run before anything changes.
3. **Stop and verify.** Tasks and services are removed. The legacy PostgreSQL server is stopped with `pg_ctl` and verified stopped before any data is touched. Remaining legacy processes are stopped. The script never stops itself, its parent chain or unrelated processes, and every native command's exit code is checked.
4. **Remove.** The directory is renamed to `DeyPayAuthDev.removing` with a record of the verified identities. The profiles (only directly under the profiles folder) and the accounts are removed. The legacy certificate is removed from the Root stores (matched by the thumbprint of the legacy `browser.crt`; Windows asks you to confirm). Last, the directory is deleted.
5. **Verify.** Afterwards the script checks that everything legacy is gone and that the shared PostgreSQL service, Docker, this deployment's "DeyPay local CA" and all Git worktrees are unchanged.

If a run stops part-way, fix the reported cause and run the same command again. Completed steps are skipped, and an interrupted directory removal resumes from `DeyPayAuthDev.removing`.

Old `.env` or `frontend/.env.local` files in a checkout may still contain the native environment's addresses and database passwords. The Docker deployment does not read them. Delete them yourself after reviewing them.

## 12. Troubleshooting

| Symptom | Check or action |
|---|---|
| `curl: (60) schannel: the revocation status is unknown` | Add `--ssl-revoke-best-effort` (§5). Keep `--cacert`. Do not disable verification. |
| Docker unavailable, wrong architecture or remote context refused | Start Docker Desktop and select its local Linux context. Repeat `docker context show` and `docker info`. |
| GitHub returns 403, no artifact, or release selection stops | Check `gh auth status`, the run ID, the SHA, all five jobs and the artifact's expiry. |
| Incomplete config or image identity mismatch | Keep the existing secrets. Check that `BUNDLE` points to one run containing both files and that its revision equals the checkout. Download a fresh copy and repeat `pull`. Use a new config **and** project name only for a genuinely new installation. |
| Browser warns about the certificate | Use the `localhost` hostname and the configured port. Check certificate dates and that your own `ca.crt` is in the current user's Root store. |
| `local-auth refused: … Nothing was changed.` | The message names the conflict. Restore `runtime.env` or `logins/` from your backup, or use the original `HTTPS_PORT`. A different port or a lost `runtime.env` needs the rotation procedure in [AUTHENTICATION-RELEASE.md](AUTHENTICATION-RELEASE.md). Never edit the policy row or a database login by hand. |
| `local-auth` cannot verify the screening dataset | Check internet access to `raw.githubusercontent.com`. A checksum mismatch means the download was altered, so do not override it. No credential, key or release was changed. |
| Registration or password reset returns 503; `dp health` shows `Password screening: DEGRADED` | The screening file is missing or corrupted. Everything else keeps working. Run `dp local-auth` to restore the verified dataset; enrollment resumes within seconds. |
| A password that meets every requirement is refused | It is in the screening dataset (§6.1). Choose a less common password. |
| API unhealthy after editing settings | Run `dp logs api` and `dp health`. Look for a duplicate or unknown lane, a missing prefixed DSN, the pool budget, or a release or key mismatch. Revert the last edit and run `up`. |
| Sign-in returns 503 | Authentication has not been provisioned. Run `dp local-auth`. |
| Sign-in returns 401 after registration | Verify the email first: `dp mail show latest`. Only verified customers can sign in. |
| Sign-in or recovery returns 429 | The approved per-minute limits apply (5 per identifier). Wait a minute. |
| No message in `dp mail` | Run `dp logs api` and look for `Verification email delivery` or `Recovery email delivery` with their outcome. Check that `email` is in `DEYPAY_LANES`. A resend within 60 seconds of the last message is accepted but sends nothing. |
| Financial actions return 503 | Expected. Deposits, transfers and withdrawals need their own approvals and workloads (§8). |

## Browser QA against the real backend

A local frontend cannot sign in to the production API: Auth accepts state-changing requests, sign-in included, only from the one approved HTTPS origin (`DEYPAY_LOGIN_ORIGIN`). Do not spoof it. QA signs in on the deployed site instead and only reads:

1. Copy `frontend/.env.qa.example` to `frontend/.env.qa` and set `DEYPAY_QA_EMAIL` to the dedicated QA customer. No password is stored anywhere.
2. `cd frontend && node --env-file=.env.qa scripts/qa-signin.mjs` opens Chrome; the owner signs the QA customer in. The session is saved under the gitignored `frontend/.qa/` only if it belongs to that email.
3. `node --env-file=.env.qa scripts/qa-inspect.mjs` visits the customer screens at 320–1440 px, blocks every non-GET request to the site, and writes screenshots and `report.json` to `frontend/.qa/`.
4. Delete `frontend/.qa/`, or sign the QA customer out everywhere, when finished.

This inspects the deployed revision. To check a branch against a real backend, deploy it to a staging site whose origin that backend approves and set `DEYPAY_QA_BASE_URL` to it.

### Customer experience checks (DEC-057)

- Run builds, lint, typechecks and the test suites on GitHub Actions, not locally. The browser suite (`frontend/tests/web.test.mjs`) covers every phone width from 320 px upward against a fixture API, including the live quote and the scanner's camera policy.
- To check the QR camera by hand, open Scan to pay from Payments. It loads as a full page so the scanner gets its own `Permissions-Policy: camera=(self)`. The camera needs HTTPS or `localhost`.
- Manual KYC photos are converted to JPEG in the browser. HEIC works only where the browser can decode it (Safari); elsewhere the customer is asked for a JPEG, PNG or WebP.
- Visual acceptance runs in CI, not locally: the frontend job captures 25 screens at 320, 390, 768 and 1440 px for the revision and for production baseline `d1f5025` and uploads them as the `visual-acceptance` artifact (`after/`, `before/`, each with `manifest.json`). Download with `gh run download <run-id> -n visual-acceptance`. To capture by hand against a built app, set `DEYPAY_SCREENSHOTS=<dir>` (and `DEYPAY_WEB_DIR` to serve another build) when running `tests/web.test.mjs`; screenshots use fixtures only.
