# Local development with Docker Desktop and Git Bash

Use Linux AMD64 containers and run these commands from the repository root. The private project volume `deypay-docker_pgdata` is independent of Windows PostgreSQL and the older `deypay-dev` volume. Only ingress publishes a port, on loopback. The backend, database and frontend run prebuilt. Git Bash supplies OpenSSL. The pull command requires the GitHub CLI authenticated for repository Actions artifacts and, for private GHCR packages, Docker registry login with read-only package access.

```bash
bash scripts/docker-local.sh init
# Use the successful Phase 1 verification run for exactly git rev-parse HEAD.
bash scripts/docker-local.sh pull "$RUN_ID"
bash scripts/docker-local.sh migrate
bash scripts/docker-local.sh up
curl --cacert secrets/docker/ca.crt https://localhost:8443/login
bash scripts/docker-local.sh logs auth
bash scripts/docker-local.sh stats
bash scripts/docker-local.sh backup
bash scripts/docker-local.sh down
```

Open `https://localhost:8443` after trusting the generated public CA certificate in the workstation user trust store. Verify its fingerprint locally with `openssl x509 -in secrets/docker/ca.crt -noout -fingerprint -sha256`. Protect the ignored `secrets/docker` directory with a user-only Windows ACL. It includes the local CA private key, database credentials and persistent custody KEK. Keep an encrypted copy separately from the database backup. Initialization preserves existing credentials. Auth starts closed on a fresh local database. To enable an approved local release, follow [authentication release installation](AUTHENTICATION-RELEASE.md), set both service env files to enabled with the same release UUID, set Core's origin to `https://localhost:8443` and give only Auth the corresponding `DEYPAY_AUTH_SIGNING_KEY`. Re-run `up`. The default installs no customer, policy approval or financial activation.

**Updates and recovery.** Back up, drain and check out the approved revision before pulling its matching images. SQLx verifies migration history and applies pending migrations. Grants and registry checks run before startup. Recovery takes a trusted local dump and initializes a new, separate recovery project. Inspect and reconcile the recovered database before any cutover. Restore the matching KEK, provider configuration and release key from secure backup. The helper rejects an existing recovery volume.

```bash
bash scripts/docker-local.sh backup
bash scripts/docker-local.sh down
git pull --ff-only
bash scripts/docker-local.sh pull "$RUN_ID"
bash scripts/docker-local.sh migrate
bash scripts/docker-local.sh up
bash scripts/docker-local.sh restore "$BACKUP_FILE"  # Path printed by backup
```

**Image provenance.** CI tests the three Render image builds plus the existing standalone Next.js image. It tests the assembled stack and archives those exact image IDs in `verified-<commit>` for seven days. PRs use this read-only Actions bundle. Successful main pushes can publish the same bytes to GHCR. The `ghcr-<commit>` artifact contains their registry digests for 90 days. Save the manifest with the release record. The pull helper checks the workflow, successful conclusion and commit, verifies the revision label and loads by immutable digest. As an optional source build, run `bash scripts/docker-local.sh build` after `init`, then `migrate` and `up`. Builds use the committed tree. Compose resource limits are ceilings. Use `stats` after readiness for a workstation snapshot.

**Sandbox provider access.** For approved read-only sandbox work, add the sandbox `ONSWITCH_SERVICE_KEY` only to `secrets/docker/provider.env`. Run `DEYPAY_LOCAL_SANDBOX=1 bash scripts/docker-local.sh up`. This enables FinOps provider egress and its dedicated provider-job login. Custody provisioning, deposit crediting, chain observation and withdrawal execution stay disabled. Return to the default with `bash scripts/docker-local.sh up`. Callback intake remains closed because OnSwitch currently uses the payout key for HMAC. For an authorized tunnel connectivity check, use a TLS tunnel with verified upstream TLS, SNI `localhost`, the local CA, and an exact method/path allowlist for `POST /api/v1/webhooks/onswitch`. Reject all other tunnel paths, strip cookies, disable request-body logging, rate limit at the edge and forward only to loopback ingress. Expect HTTP 503. Do not register this as a working provider callback.

## Existing native workstation

The following instructions maintain the earlier native setup and its existing databases.


How to start, stop and update the DEYPAY workstation environment from a **Git Bash** terminal. Every command below is Git Bash syntax.

This environment is for local testing only. It never contacts email, KYC, wallet or blockchain providers, and no financial operation is active.

## Local runtime

The customer-facing local setup keeps the credential verifier isolated from the
general API:

- The workstation launcher starts PostgreSQL, `deypay-api`, `deypay-auth` and Caddy.
- Next.js is started separately in a second terminal.
- Worker modes, `deypay-provider-webhooks` and the custody signer are not needed to
  browse the customer application and are not started by this guide.

The root Compose setup in [the README](../../README.md) is a separate generic option
that can create its own PostgreSQL 16 container and data volume. On this workstation,
use the existing launcher and PostgreSQL 18 data directory to preserve the configured
database and local accounts. Do not start both database setups on the same port.

## What runs

| Service | Address | Started by |
| --- | --- | --- |
| PostgreSQL 18 (existing local data directory) | `127.0.0.1:55432`, database `deypay` | environment launcher |
| General API (`deypay-api`) | `http://127.0.0.1:8010` | environment launcher |
| Sign-in service (`deypay-auth`) | `http://127.0.0.1:8011` | environment launcher |
| HTTPS ingress (Caddy) | `https://127.0.0.2:8443` | environment launcher |
| Customer web app (Next.js) | `http://127.0.0.1:3000` | you, in its own terminal |

In the browser, open only **https://127.0.0.2:8443**. The ingress sends `/api/*` to the API, the sign-in routes to the sign-in service, and pages to the web app. Do not browse to `:3000`, `:8010` or `:8011` directly; sign-in cookies work only on the HTTPS address.

Workstation-only configuration and data live outside Git in
`%LOCALAPPDATA%\DeyPayAuthDev`, including database passwords, runtime configuration,
the PostgreSQL data directory, email outbox and test-account credentials. Treat these
files as sensitive; never copy them into the repository. The directory's `RUNBOOK.txt`
has machine-specific notes.

## Shell setup

Paste these into each new Git Bash terminal, or add them to `~/.bashrc`:

```bash
PY="$(cygpath -u "$LOCALAPPDATA")/Programs/Python/Python312/python.exe"
DEYPAY_ENV="$(cygpath -u "$LOCALAPPDATA")/DeyPayAuthDev"
DEYPAY_REPO=/c/Users/USER/Desktop/Projects/DeyPay
```

`DEYPAY_REPO` must be this checkout: the environment's migration script reads migrations from it.

## Start everything

1. **Backend: PostgreSQL, API, sign-in service and HTTPS ingress.**

   ```bash
   "$PY" "$DEYPAY_ENV/admin/services.py" start
   ```

   It prints `Ready at https://127.0.0.2:8443` when all four are up. On a busy machine this can take a few minutes. The API and sign-in service run under their own Windows accounts, so always start them with this command, never by running the `.exe` files yourself.

2. **Frontend**, in a second Git Bash terminal:

   ```bash
   cd "$DEYPAY_REPO/frontend"
   npm run dev
   ```

   Keep this terminal open. The web app needs `frontend/.env.local` (gitignored) containing `API_BASE_URL=http://127.0.0.1:8010`. The first page load after starting compiles the app and can take a minute.

3. Open **https://127.0.0.2:8443**.

### Check status

```bash
"$PY" "$DEYPAY_ENV/admin/services.py" status
```

All four lines should end in `True`. To check the web app through the ingress:

```bash
curl -sk -o /dev/null -w '%{http_code}\n' https://127.0.0.2:8443/login    # expect 200
```

### Stop everything

1. In the frontend terminal, press **Ctrl+C**.
2. Stop the backend:

   ```bash
   "$PY" "$DEYPAY_ENV/admin/services.py" stop
   ```

Stopping keeps all data. The next `start` brings back the same database, accounts and wallets.

## Signed-in testing: development vs production frontend

`npm run dev` is fine for looking at pages. In development mode, however, Next.js copies request cookies, including the session cookie, into debug data the browser can read. For thorough signed-in testing, run the production build instead:

```bash
cd "$DEYPAY_REPO/frontend"
# First stop `npm run dev` with Ctrl+C. Both use the frontend/.next folder,
# and building while the dev server runs breaks the dev server.
npm run build
npm run start -- --port 3000
```

Never run `npm run build` while `npm run dev` is running in the same folder. If you did, stop the dev server and start it again.

## Emails: verification and password-reset links

No email is sent locally. After you register or request a password reset in the browser, deliver the pending emails to the local outbox:

```bash
"$PY" "$DEYPAY_ENV/admin/email-outbox.py"
```

It prints a `cat …` command for each message. Run that command and open the link in the browser. Verification links last 15 minutes and reset links 30 minutes. Each link works once; delete the file afterwards. Details and guards are in [LOCAL-EMAIL-VERIFICATION.md](LOCAL-EMAIL-VERIFICATION.md).

## What you can test

- Registration, email verification, sign-in, sign-out and password reset.
- Dashboard, profile, preferences and security (sessions).
- USDC and USDT wallets at `/app/wallets`. They are created automatically on the first visit, with a zero balance. Deposit addresses cannot be requested, because no network or provider is enabled. That is intentional until verified provider evidence and approvals exist (see [HANDOFF.md](HANDOFF.md)).

## After pulling a new `main`

Do these steps in order only when the merge changed the backend, migrations or database scripts. A frontend-only change needs just a restart of `npm run dev`.

1. **Update the checkout:**

   ```bash
   cd "$DEYPAY_REPO"
   git switch main
   git pull --ff-only
   ```

2. **Back up the database** while it is running:

   ```bash
   export PGPASSWORD="$("$PY" -c 'import json,os;print(json.load(open(os.path.join(os.environ["LOCALAPPDATA"],"DeyPayAuthDev","admin","db.json")))["deypay_dev_dba"])')"
   mkdir -p "$DEYPAY_ENV/run/backups"
   "/c/Program Files/PostgreSQL/18/bin/pg_dump.exe" -w -h 127.0.0.1 -p 55432 -U deypay_dev_dba -Fc \
     -f "$DEYPAY_ENV/run/backups/deypay-$(date +%Y%m%d-%H%M%S).dump" deypay
   ```

   This keeps the password in an environment variable; it is never printed. Keep `PGPASSWORD` set for step 4.

3. **Apply new migrations.** This only applies versions that have not been applied yet, and it refuses to continue if an applied migration file has changed:

   ```bash
   "$PY" "$DEYPAY_ENV/admin/native-migrations.py"
   ```

   It prints `Native PostgreSQL migration transport verified N versions.`

4. **Apply the role and grant scripts** required by the migrations, in the dependency order listed under **Install** for the relevant modules in [HANDOFF.md](HANDOFF.md) or the [README](../../README.md). The Phase 5/6 scripts are only an example; later modules add their own roles and grants, and some require rerunning earlier grants.

   ```bash
   for script in ledger-roles wallet-roles ledger-grants wallet-grants; do
     "/c/Program Files/PostgreSQL/18/bin/psql.exe" -X -w -q -v ON_ERROR_STOP=1 \
       -h 127.0.0.1 -p 55432 -U deypay_dev_dba -d deypay \
       -f "$DEYPAY_REPO/infrastructure/postgres/$script.psql" || break
   done
   unset PGPASSWORD
   ```

   The grant scripts check themselves and stop with an error if a rule does not hold.

5. **Rebuild the API and sign-in service.** Both are binaries of the `deypay-api` package. Ensure Git Bash has the MSVC developer environment and Windows SDK on `PATH` (`link.exe` must be available):

   ```bash
   cd "$DEYPAY_REPO/backend"
   cargo build --locked -p deypay-api --bins
   ```

6. **Install the new binaries:** stop the backend, overwrite the two files in place, then start again.

   ```bash
   "$PY" "$DEYPAY_ENV/admin/services.py" stop
   cp "$DEYPAY_REPO/backend/target/debug/deypay-api.exe"  "$DEYPAY_ENV/api/deypay-api.exe"
   cp "$DEYPAY_REPO/backend/target/debug/deypay-auth.exe" "$DEYPAY_ENV/auth/deypay-auth.exe"
   "$PY" "$DEYPAY_ENV/admin/services.py" start
   ```

7. **Restart the frontend:** Ctrl+C, then `npm run dev`. Reinstall frontend dependencies only if `frontend/package-lock.json` changed.

Do not run `admin/runtime-config.py` to update binaries. It rewrites the runtime configuration and switches email verification and password recovery back off.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| Sign-in fails with `POST http://127.0.0.1:3000/api/v1/auth/login 404` | The browser is on the frontend's own address. Only the HTTPS ingress routes `/api/*` to the backend. Open **https://127.0.0.2:8443** instead, and make sure the backend `status` shows all four `True`. |
| `start` says `Runtime port already occupied` | Run `status`. If a port is occupied but the matching service is not ready, identify the listener with `netstat -ano` and inspect its PID in PowerShell (`Get-Process -Id <PID>`). Do not terminate processes by executable name; stop a process only after confirming it belongs to this DeyPay environment. |
| `stop` says `Runtime still listening` | Same cause and fix. PostgreSQL is left running; `start` reuses it. |
| A page shows `Cannot find module './vendor-chunks/…'` or a client-manifest error | The frontend's `.next` folder is out of step, usually because `npm run build` ran while `npm run dev` was running. Stop the dev server and start it again. Always start it with `npm run dev`, which handles Windows drive-letter casing. |
| `Account service unavailable` on `/app` pages | The backend is not running, or `frontend/.env.local` is missing `API_BASE_URL`. Check `status`. |
| `Password recovery is temporarily unavailable` | Check `PASSWORD_RECOVERY_ENABLED` in the workstation's runtime configuration. It is enabled in the current local setup. |
| A request returns 503 once, then works | The machine is overloaded. The local services need roughly 2 GB of free memory. Close idle editors, agent sessions and builds. |
| You need a test account's password | Test-account credentials are stored in `$DEYPAY_ENV/run/local-accounts/`. Treat them as sensitive. A password changed through the reset flow is not written back there. |
