# HarmonWeb production runbook

Production runs on the purchased HarmonWeb host. Nothing in this repository connects to that host. Images are built in GitHub Actions and deployed by digest. Vercel and Render are not the production platforms.

| Item | Value |
|---|---|
| Host | `prod01.deypay.app` |
| Address | `198.96.90.182` |
| OS | Ubuntu 24.04 LTS |
| CPU / RAM / disk / swap | 2 vCPU, about 2 GB RAM, 75 GB, 1 GB swap |
| Customer origin | `https://deypay.app` |
| Administrative origin | `https://admin.deypay.app` |
| Private configuration | `/var/lib/deypay/production` |
| Application files | `/opt/deypay/app` |
| Compose project | `deypay-production` |

Containers: ingress (Nginx), frontend (Next.js), api (the Rust runtime and its lanes) and PostgreSQL. Only ingress publishes ports. PostgreSQL, the API and the frontend are on internal Docker networks. The edge network is `172.30.10.0/24` and ingress is `172.30.10.8`. The API trusts `X-Real-IP` only from that address.

Memory caps, sized for this host: PostgreSQL 384 MB, API 560 MB, frontend 280 MB, ingress 48 MB (about 1.3 GB before the operating system). The production CI job writes `production-resources.txt` from `docker stats` of the disposable stack. Copy those figures into the change record for the first deployment. If the measured total approaches the caps, the host does not have room for every provider lane at once.

Latest CI measurement (`feeed5b`, idle, no traffic): API 28.6 MiB, frontend 84.9 MiB, PostgreSQL 145.6 MiB, ingress 3.7 MiB, about 263 MiB in total. Re-measure on the host under real use. The chain observer is not part of that run, because it needs a live RPC source.

Core is always on and must not be listed in `DEYPAY_LANES`. Lanes that call OnSwitch, Brevo, Didit or a chain RPC stay out of `DEYPAY_LANES` until their credentials exist. Starting them without credentials makes the worker exit and the API stop. Deposits can run without a provider. Email, provider, withdrawals, chain and KYC are the same worker binary with different settings.

## 1. Prepare the server

Do this from an SSH session as a sudo user. Do not disable the current login until step 1.8 has been confirmed from a second session.

1. Point the DNS records in the next section, or the hostname check below will fail.
2. `sudo apt-get update && sudo apt-get install -y unattended-upgrades certbot docker.io docker-compose-v2 openssl python3`
3. `sudo timedatectl set-ntp true` and confirm `timedatectl` shows NTP synchronized. Administrator TOTP allows 30 seconds of clock skew.
4. `sudo ufw allow 22/tcp && sudo ufw allow 80/tcp && sudo ufw allow 443/tcp && sudo ufw enable`
5. Create the deploy user and its key. The key is generated on your workstation, not on the server:

   ```sh
   sudo adduser --disabled-password --gecos '' deploy
   sudo usermod -aG docker deploy
   sudo install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
   sudo install -m 600 -o deploy -g deploy /dev/stdin /home/deploy/.ssh/authorized_keys
   ```

   Paste one public key into that command. `sudo -u deploy docker info` must succeed.

6. `sudo install -d -m 700 /var/lib/deypay /opt/deypay`
7. From a second terminal, `ssh -i <private key> deploy@198.96.90.182`. When that session is open and `sudo -u deploy docker info` works, on the server:

   ```sh
   sudo -u deploy touch /var/lib/deypay/production/ssh-key-verified
   ```

   Create the directory first with `sudo install -d -m 700 -o deploy -g deploy /var/lib/deypay/production` if it is not there yet. Only after that second session works, set `PasswordAuthentication no` and `PermitRootLogin no` in `/etc/ssh/sshd_config` and reload `ssh`. Do not close the working session until a third connection with the key succeeds.
8. `bash scripts/production-harden.sh check` prints the same checks. `apply` refuses to run until the marker file from step 7 exists, and it still does not edit `sshd_config` for you.

Docker must not publish PostgreSQL or the API. The Compose file is the control for that. `ufw` does not filter Docker's published ports by itself, so do not add host port mappings.

## 2. Configure DNS

At the registrar for `deypay.app`:

| Name | Type | Value |
|---|---|---|
| `deypay.app` | A | `198.96.90.182` |
| `www.deypay.app` | A or CNAME | do not point it at the host until a name is added to the certificate and Nginx |
| `admin.deypay.app` | A | `198.96.90.182` |
| `prod01.deypay.app` | A | `198.96.90.182` |

Wait until `dig +short deypay.app` and `dig +short admin.deypay.app` both return `198.96.90.182`.

## 3. Configure HTTPS

On the server as `deploy`, with the repository files at `/opt/deypay/app` (the first deployment copies them):

```sh
cd /opt/deypay/app
export DEYPAY_DOCKER_CONFIG=/var/lib/deypay/production
bash scripts/production.sh init
bash scripts/production.sh select /path/to/images.env
bash scripts/production.sh tls bootstrap
```

`init` creates the private CA, the database password and `runtime.env`. It refuses to put that directory inside the git checkout. `tls bootstrap` installs a two-day self-signed certificate so Nginx can start. It refuses to replace a certificate that is not marked temporary.

Start the stack far enough for port 80 (`bash scripts/production.sh up` after the database steps below, or at least Postgres, the API and the frontend). Then:

```sh
export DEYPAY_CERTBOT_EMAIL=ops@deypay.app
bash scripts/production.sh tls issue
```

Certbot uses the webroot `/var/lib/deypay/production/acme` for `deypay.app` and `admin.deypay.app`. Renewal, as root:

```sh
certbot renew --webroot -w /var/lib/deypay/production/acme --deploy-hook \
  'cp /etc/letsencrypt/live/deypay.app/fullchain.pem /var/lib/deypay/production/ingress/live/fullchain.pem && cp /etc/letsencrypt/live/deypay.app/privkey.pem /var/lib/deypay/production/ingress/live/privkey.pem && docker exec deypay-production-ingress-1 nginx -s reload'
```

Put that in `/etc/cron.d/deypay-certbot` or a systemd timer. Confirm the certificate's issuer is Let's Encrypt and that `ingress/live/BOOTSTRAP` is gone before sending customers to the site.

## 4. Provision the database and secrets

`images.env` comes from the `deypay-production-manifest` artifact of a successful main build. It contains digests, not passwords.

```sh
bash scripts/production.sh provision
bash scripts/production.sh screening /secure/passwords.sha256 <unix-deadline>
bash scripts/production.sh auth-release '<security change>' '<product change>' '<audit change>'
bash scripts/production.sh custody-kek init '<custody change>'
bash scripts/production.sh admin-key
bash scripts/production.sh provider-env
```

- `provision` creates one login per lane, applies migrations, grants and `stablecoin-registry.psql`. A second run does not change an existing password. If a login exists and its password file is missing, it stops.
- The screening file is the reviewed dataset. The deadline must be at least one day ahead. The workstation dataset is not a production approval.
- `auth-release` installs one production release for `https://deypay.app` using the customer session policy (15-minute idle, 8-hour absolute, 30-day remember-me, Argon2id 19 MiB). It refuses workstation placeholder approvals. Registration is a separate command and stays off until you run it.
- `custody-kek init` generates one software KEK, registers it, and writes `/var/lib/deypay/production/keys/custody-kek.txt`. Copy that file offline, verify the copy, then remove the server copy. A database dump does not contain it.
- `admin-key` generates `ADMIN_MFA_KEY` once. Back it up with the custody key. If it is lost, `admin-key rotate` writes a new key, revokes authenticators and ends administrator sessions. Everyone enrolls again. There is no bypass.
- Registration, after the approved documents exist:

```sh
bash scripts/production.sh registration /secure/terms.txt /secure/privacy.txt /secure/wording.txt <version> '<legal approval>'
bash scripts/production.sh up
```

The three files are the final terms, privacy notice and checkbox wording. The version must be new. This does not create an owner-only account. Customers still verify email, sign in and pass the existing identity and financial gates. Email is delivered only after the email lane has Brevo credentials.
- `admin-recover <email> '<change reference>'` is the database administrator's recovery when an administrator has lost access. It revokes that person's sessions, password and authenticators and prints one invitation. The same reference cannot be used twice. It does not approve a payment or change a balance.
- `provider-env` inserts `production` once. A later run cannot change it.

`runtime.env` holds the lane URLs. The template `infrastructure/production/runtime.env.example` lists every provider name with `CHANGE_ME` and is not loaded.

Optional payment configuration, still without a revenue wallet:

```sh
bash scripts/production.sh payments '<approval reference>'
```

Supply `revenue_wallet_id` and the two addresses only by editing that invocation under change control when the company wallet exists. The script does not invent an address. Product activation stays a separate approval.

## 5. Configure providers

Set these in `/var/lib/deypay/production/runtime.env` with `bash scripts/production.sh set-env NAME=value`. Values are not printed. Prefix each name with the lane (`EMAIL_`, `WEBHOOKS_`, `KYC_`, `PROVIDER_`, `WITHDRAWALS_`, `CHAIN_`, `CUSTODY_`).

| Provider | Settings | Webhook |
|---|---|---|
| Brevo | `EMAIL_PROVIDER=brevo`, `BREVO_API_KEY`, `BREVO_SENDER_NAME`, `BREVO_SECURITY_SENDER`, `BREVO_TRANSACTION_SENDER`, `NOTIFICATION_APP_BASE_URL=https://deypay.app` | `https://deypay.app/api/v1/webhooks/brevo` with header `X-DeyPay-Webhook-Token` equal to `WEBHOOKS_BREVO_WEBHOOK_TOKEN` |
| Didit | `DIDIT_API_KEY`, `DIDIT_WORKFLOW_ID`, `DIDIT_ENVIRONMENT=production`, `DIDIT_CALLBACK_URL=https://deypay.app/app/verification` | `https://deypay.app/api/v1/webhooks/didit` signed with `WEBHOOKS_DIDIT_WEBHOOK_SECRET` |
| OnSwitch | `ONSWITCH_ENABLED=true`, `ONSWITCH_ENVIRONMENT=production`, `ONSWITCH_SERVICE_KEY` on the webhooks, provider, withdrawals and custody lanes | `https://deypay.app/api/v1/webhooks/onswitch` |
| Polygon RPC | `CHAIN_POLYGON_RPC_URL` | none |
| Solana RPC | `CHAIN_SOLANA_RPC_URL` | none |

The custody lane also needs `CUSTODY_ONSWITCH_WALLET_CALLBACK_URL=https://deypay.app/api/v1/webhooks/onswitch`.

Add a lane to `DEYPAY_LANES` only after its settings are present, then `bash scripts/production.sh up`. No step here calls the provider. Didit is document, liveness and face match. This runbook does not claim AML screening or a regulatory approval. Identity verification stays one-time (DEC-043). Fees stay the approved 50 bps model; this runbook does not change them.

The company revenue wallet is not created by DeyPay. When OnSwitch has issued it, record it with `payments-v1-configuration.psql` under a change reference. Fee-bearing quotes stay unavailable until that wallet is verified by the executor.

## 6. Configure GitHub deployment credentials

1. In the repository, create an environment named `production` with required reviewers. Deployment secrets are available only to that environment, not to pull requests.
2. On the server, `docker login ghcr.io` as `deploy` with a read-only `read:packages` token. The token stays in the deploy user's Docker config. The workflow does not receive database or provider secrets.
3. Add these environment secrets:

   | Secret | Value |
   |---|---|
   | `PRODUCTION_HOST` | `198.96.90.182` |
   | `PRODUCTION_USER` | `deploy` |
   | `PRODUCTION_SSH_KEY` | the deploy private key |
   | `PRODUCTION_SSH_KNOWN_HOSTS` | one line from `ssh-keyscan -H 198.96.90.182` |

4. Confirm the key line matches the server before saving it. The workflow uses `StrictHostKeyChecking=yes` and refuses an empty known-hosts file.

## 7. Configure backups and alerts

```sh
bash scripts/production.sh backup
bash scripts/production.sh keys-backup /root/deypay-keys.enc
```

Database backups and the key backup use OpenSSL CMS AuthEnvelopedData with AES-256-GCM, the content key wrapped under `/var/lib/deypay/production/backup.key` (AES-256 key wrap). A dump that fails to encrypt is deleted. A tampered dump or the wrong key does not restore. Copy the backup key offline with the custody KEK, the authentication signing key and `ADMIN_MFA_KEY`; `keys-backup` seals those three and must not be stored in the database backup directory. WAL segments accumulate in the `pgwal` volume (`archive_mode=on`, five-minute `archive_timeout`). A dump plus WAL is still not a custody recovery: the KEK is not in the database. Restore only into a new `deypay_restore_*` database. A failed application deploy does not restore the live ledger.

Optional copy destination, any directory the server can write:

```sh
echo 'DEYPAY_BACKUP_DEST=/mnt/offsite' >> /etc/deypay-backup.env
```

Cron as `deploy` (`/etc/cron.d/deypay-backup`):

```
15 2 * * * deploy . /etc/deypay-backup.env; DEYPAY_DOCKER_CONFIG=/var/lib/deypay/production /opt/deypay/app/scripts/production.sh backup
*/5 * * * * deploy . /etc/deypay-backup.env; DEYPAY_DOCKER_CONFIG=/var/lib/deypay/production /opt/deypay/app/scripts/production.sh monitor
```

`monitor` checks the public login page, the admin sign-in page, API readiness, PostgreSQL, disk under 90 percent, certificate lifetime beyond 14 days, a backup newer than 25 hours, administrator lock and MFA-replay events in the last 15 minutes, and a worker exit. Open reconciliation cases are printed and are not by themselves a failure. If `DEYPAY_ALERT_WEBHOOK` is set, a failure sends the text `deypay monitor failed` and nothing else.

Keep 14 daily encrypted dumps. Delete older files in `/var/lib/deypay/production/backups` except those dated on Sunday, and keep eight of those. Do not delete WAL until a base backup newer than the WAL has been verified.

A base backup for point-in-time recovery, on the server, into the backup volume (this does not replace the live data directory):

```sh
docker compose -p deypay-production --env-file /var/lib/deypay/production/images.env \
  -f /opt/deypay/app/infrastructure/production/compose.yaml exec -T --user postgres postgres \
  pg_basebackup -D /var/lib/postgresql/backup/base -Ft -X fetch -z
```

Restore that tar only onto a new empty data directory, then replay WAL with `restore_command` copying from the archive. Do not point `restore_command` at the live data directory.

## 8. Deploy the application

On GitHub, Actions, "Production deployment", run on `main`. The revision is the full SHA of a commit on `main` whose Phase 1 verification run **for the push to `main`** succeeded. The action is `deploy`.

The preflight and the deploy step both use `scripts/production-release-run.sh` to choose the run. It accepts only a completed, successful `push` run on `main` in this repository for exactly that SHA, whose `release`, `production` and `publish` jobs succeeded and whose `deypay-production-manifest` artifact has not expired (artifacts are kept for 90 days). A feature-branch or pull-request run of the same commit also succeeds but never publishes, so it is never used; deployment run 49413989052 failed because it picked one (run 49404583790 instead of main run 49404383948). When no run qualifies, the workflow stops before any SSH connection and lists each rejected run and why. Re-run the main push run (or push a new commit to `main`) to publish again. Deploy only revisions that contain this script; older revisions fail the preflight closed.

The workflow checks the SHA is on `main`, downloads the digest manifest from the chosen run, copies the Compose files to `/opt/deypay/app`, and runs `production.sh deploy`. That command takes an exclusive lock, pulls the new images while the old containers keep serving, applies migrations, then recreates frontend, API and ingress one at a time. PostgreSQL's volume is kept. Workers receive SIGTERM and have 90 seconds to finish their leases.

If the new migration is listed in `infrastructure/production/incompatible-migrations.txt`, the deploy stops unless `DEYPAY_MAINTENANCE=1` was set to drain the API first. The checked-in list is empty. The workflow's `maintenance` input sets `DEYPAY_MAINTENANCE=1` for the host deploy: the API stops before migrations and starts on the new image, so no old process serves the new schema. Customers see the API unavailable for the minutes the migration and restart take.

`migrate` runs on every deploy: roles, migrations, every module's grants (including `auth-grants.psql`), the stablecoin registry and, when the `deypay_email` login exists, the three email worker grant files. A release that adds an Auth function or an email operation needs no manual grant step.

## 9. Provision administrators

Two people, two devices. As `deploy`, after the API is up:

```sh
bash scripts/production.sh admin-bootstrap <email> '<name>' PLATFORM_ADMINISTRATION '<change>'
```

The invitation URL is printed once. The token is in the fragment. Deliver it on a separate channel. Repeat for the second person. Grant `SECURITY_OPERATIONS`, `COMPLIANCE_OPERATIONS` and `FINANCE_OPERATIONS` later through approvals so a second person can approve them. `DEYPAY_ADMIN_BOOTSTRAP_DATABASE_URL` exists only for that command. It is not written into `runtime.env`.

`ADMIN_RECONCILIATION_ENABLED` stays false until someone has reviewed one production reconciliation by hand. Then set it to `true` and recreate the API.

## 10. Verify production readiness

- `https://deypay.app/login` returns 200 over TLS 1.2 or 1.3 with Let's Encrypt.
- `https://deypay.app/admin` and `https://deypay.app/api/v1/admin/` return 404.
- `https://admin.deypay.app/admin/sign-in` returns 200. A state-changing request with `Origin: https://deypay.app` returns `ORIGIN_REFUSED`.
- `https://deypay.app/health/live` returns 404. PostgreSQL has no published port.
- Sign in as each administrator, including TOTP. A replayed code is refused. Open the audit log and confirm the sign-in is there. Create and cancel a role-grant approval.
- `bash scripts/production.sh monitor` prints `monitor ok`.
- Ingress logs show `/pay/[redacted]` and do not show cookies, query strings or client-supplied `X-Real-IP` values.
- Financial products stay inactive until the provider, custody, screening and compliance gates in [BLOCKERS.md](../engineering/BLOCKERS.md) are closed. A successful deploy is not activation.

## 11. Later deploys and recovery

**Deploy.** Run the same workflow with the new main SHA. The host lock rejects a second deploy. The release log is `/var/lib/deypay/production/releases.log`.

**Failed deploy, schema unchanged.** The script puts the previous images back and does not restore the database. Customers keep the data they had.

**Failed deploy, schema changed.** The script leaves the new images in place and does not restore the database. Fix forward. Restoring a dump because a process failed would drop ledger rows written after the dump.

**Manual rollback.** Run the workflow with action `rollback` and the SHA that is currently recorded on the host. It refuses when `backend/migrations` differs from the previous revision. It never runs `pg_restore` against the live database. Set nothing by hand to skip that check.

**Restore a dump for inspection.** `bash scripts/production.sh restore <file.dump.enc> deypay_restore_<name>` creates a new database and leaves the live one alone. Compare it, including custody root-key references, before any further step.

**Recover the live database.** Stop the API, restore into a new data volume only with a reviewed plan, start PostgreSQL, and do not start workers until the KEK and MFA key match that backup. Then end customer sessions (retire the authentication release or revoke sessions) and administrator sessions, confirm suspensions that were restored, and re-check pending approvals. Reconcile open payments before anyone transacts. A dump without the KEK does not recover custodial wallets.

**Sessions after restore.** Restored session rows are valid until they are revoked. Treat a restored database as signed-in until that revocation is done.

## What remains manual

- DNS at the registrar, the GitHub environment reviewers, the GHCR read token, SSH keys and the known-hosts line.
- Let's Encrypt contact mail, Brevo, Didit, OnSwitch, Polygon RPC, Solana RPC and the company revenue wallet.
- Screening dataset and its deadline, the three authentication approval references, the custody approval, and the two administrators.
- Financial activation, identity-verification enablement, and `ADMIN_RECONCILIATION_ENABLED`.
- Offsite disk for backups, and the alert webhook if one is used.
- Approved legal text for published registration. Registration is implemented and tested in the disposable production job, but stays closed on the host until `production.sh registration` installs the approved documents and the API is restarted.

The Batch 5 corrections (granular customer information permissions, emergency suspension on Polygon and Solana, emergency administrator recovery, risk cases and access reviews) are in migration `202612110001` on this branch. The production job checks them and walks the console in Chromium at 390px and 1280px. Owner-side items stay in [BLOCKERS.md](../engineering/BLOCKERS.md).

## Wallet correction rollout

PR #49 requires migrations 202612140001 through 202612140009 after 202612130001. Apply the ledger, provider, custody, wallet, deposit, compliance, admin and withdrawal grants from the same revision. Verify all migrations against a restored encrypted backup first. Drain the old signer before migration and retain all KEK versions. Apply the [approved remediation and separate intake settings](../engineering/ONSWITCH-WALLET-RECOVERY.md) after health checks. No financial activation is part of deployment.

After owner merge and environment approval, select the exact 40-character **merged** SHA. Verify that all required jobs including production and main-only image publication succeeded. On the production host, use the established backup environment and existing protected KEK. Save the read-only inventory in the [recovery runbook](../engineering/ONSWITCH-WALLET-RECOVERY.md#existing-customers-and-safe-diagnosis). As the authorized deploy operator:

```bash
cd /opt/deypay/app
export DEYPAY_DOCKER_CONFIG=/var/lib/deypay/production
bash scripts/production.sh backup
install -d -m 700 "$HOME/deypay-key-backups"
bash scripts/production.sh keys-backup "$HOME/deypay-key-backups/wallet-keys-$(date -u +%Y%m%dT%H%M%SZ).enc"
docker compose -p deypay-production --env-file "$DEYPAY_DOCKER_CONFIG/images.env" \
  -f infrastructure/production/compose.yaml stop api
```

From the authorized release workstation, enter the approved SHA when prompted. The dispatch promotes the verified digest manifest, applies migrations and restricted grants, then starts the services.

```bash
read -r -p 'Approved merged commit SHA: ' REVISION
gh run list -R Kenule-Africa/Daypay --workflow phase-one.yml --commit "$REVISION" --branch main --event push
gh workflow run production-deploy.yml -R Kenule-Africa/Daypay --ref main -f revision="$REVISION" -f action=deploy
gh run list -R Kenule-Africa/Daypay --workflow production-deploy.yml --limit 3
```

On the host after the deployment job succeeds:

```bash
cd /opt/deypay/app
export DEYPAY_DOCKER_CONFIG=/var/lib/deypay/production
bash scripts/production.sh health
bash scripts/production.sh monitor
docker network inspect deypay-production_provider_egress --format '{{.Internal}}'
docker network inspect deypay-production_database --format '{{.Internal}}'
```

Expect false for the API outbound bridge and true for the database bridge. PostgreSQL joins only the database network. Validate host outbound firewall and DNS with the approved diagnostics. The dedicated bridge name also supports upgrading a host whose old egress bridge was created as internal. Preserve the backup and old KEK versions. Repeat the read-only inventory and compare the preserved records. On a migration or health failure keep processing stopped for investigation; schema-changing rollback uses a reviewed forward correction. Do not restore an old database over later financial activity. Financial testing follows separate sign-off and the [fourteen-case acceptance procedure](../engineering/ONSWITCH-WALLET-RECOVERY.md#controlled-production-acceptance).

## Customer UI and transaction PIN rollout (DEC-053, DEC-054, DEC-055)

PRs #53 (customer UI) and #54 (transaction PIN, built on #53) ship as one release. It adds migration `202612150002_transaction_pin.sql` after `202612150001`. No runtime setting, provider credential, payment configuration or corporate wallet changes. Every customer debit confirmation needs the four-digit PIN once the new API runs. Customers without a PIN create one at their next payment.

**Before.** The owner merges #53, then #54. Wait for the Phase 1 run of the **push to `main`** for the merged SHA. Its `release`, `production`, `upgrade` and `publish` jobs must succeed. `upgrade` installs the previous published main release, adds a customer and a corporate revenue wallet, and upgrades it with this `production.sh deploy`. It proves configuration, credentials, the auth release, custody keys and the wallet are unchanged; Auth and every worker start; and missing or wrong PINs never reach authorization.

**On the host,** as `deploy`:

```bash
cd /opt/deypay/app
export DEYPAY_DOCKER_CONFIG=/var/lib/deypay/production
bash scripts/production.sh backup
install -d -m 700 "$HOME/deypay-key-backups"
bash scripts/production.sh keys-backup "$HOME/deypay-key-backups/pin-release-$(date -u +%Y%m%dT%H%M%SZ).enc"
grep -E '^(AUTH|EMAIL)_PASSWORD_RECOVERY_ENABLED=true$' "$DEYPAY_DOCKER_CONFIG/runtime.env"
```

The last command must print both lines. Production sets them in `auth-release` and the email lane. With them, Auth serves PIN reset and the email worker sends reset codes. Without them, PIN reset answers 503, and the PIN is still required.

**Deploy with maintenance,** from the authorized release workstation:

```bash
read -r -p 'Approved merged commit SHA: ' REVISION
gh run list -R Kenule-Africa/Daypay --workflow phase-one.yml --commit "$REVISION" --branch main --event push
gh workflow run production-deploy.yml -R Kenule-Africa/Daypay --ref main -f revision="$REVISION" -f action=deploy -f maintenance=true
gh run list -R Kenule-Africa/Daypay --workflow production-deploy.yml --limit 3
```

The host then:
1. stops the API;
2. migrates and applies the grants, including the Auth and email worker grants;
3. starts frontend, API and ingress;
4. checks health.

**After,** on the host:

```bash
cd /opt/deypay/app
export DEYPAY_DOCKER_CONFIG=/var/lib/deypay/production
bash scripts/production.sh health
bash scripts/production.sh monitor
bash scripts/production.sh schema | tail -n 2
docker compose -p deypay-production --env-file "$DEYPAY_DOCKER_CONFIG/images.env" \
  -f infrastructure/production/compose.yaml logs --no-color api | grep -E 'Worker database check failed|A required process exited' || echo "no startup failures"
```

What to expect:
- `schema` ends with `202612150002`.
- The log check prints `no startup failures`.
- Signed in as a test customer, Security shows "Transaction PIN". Any payment asks for the PIN before it confirms.

**If it fails.** This release changes the schema. `production-ship.sh` refuses an image rollback, and the database is never restored. Keep the API stopped if health fails, read the API logs and fix forward.

## Corporate read resilience · DEC-056

**Maintenance required** for the first upgrade to `202612160001`. The previous executor does not honor leases or the final-page rule. Confirm the owner-approved merged SHA, successful Phase 1 push on main including upgrade and publish, production approval, recovery owner, backup space and maintenance window. Record the existing registration, route count, last observations and open case count privately. Do not change provider configuration or repeat registration.

On the authorized release workstation, verify the release first.

```bash
read -r -p 'Approved merged commit SHA: ' REVISION
gh run list -R Kenule-Africa/Daypay --workflow phase-one.yml --commit "$REVISION" --branch main --event push
read -r -p 'Matching Phase 1 run ID: ' PHASE
gh run view "$PHASE" -R Kenule-Africa/Daypay --json headSha,conclusion,jobs --jq '[.headSha,.conclusion,(.jobs[]|[.name,.conclusion])]'
```

As deploy on the host, take encrypted backups and secure the key backup offline. Stop on any failure.

```bash
cd /opt/deypay/app
export DEYPAY_DOCKER_CONFIG=/var/lib/deypay/production
bash scripts/production.sh health
bash scripts/production.sh backup
install -d -m 700 "$HOME/deypay-key-backups"
bash scripts/production.sh keys-backup "$HOME/deypay-key-backups/revenue-sync-$(date -u +%Y%m%dT%H%M%SZ).enc"
```

Back in the same release workstation shell, after checks and approval, dispatch once. Select the matching new run and follow it through the environment gate.

```bash
gh workflow run production-deploy.yml -R Kenule-Africa/Daypay --ref main -f revision="$REVISION" -f action=deploy -f maintenance=true
gh run list -R Kenule-Africa/Daypay --workflow production-deploy.yml --limit 3
read -r -p 'Matching deployment run ID: ' DEPLOY
gh run watch "$DEPLOY" -R Kenule-Africa/Daypay --exit-status
```

The deployment stops the API, migrates and reapplies grants before workers restart. The grant script revokes legacy direct record permissions from PUBLIC and the withdrawal executor. Its allowlist and worker readiness enforce the lease interface. Upgrade only from accepted main. Discard disposable databases built from earlier PR drafts because the unpublished migration changed. No manual SQL. On the host in the same shell run the following.

```bash
bash scripts/production.sh schema | tail -n 3
bash scripts/production.sh health
bash scripts/production.sh monitor
```

1. Confirm `202612160001`, healthy workers, existing sessions and PIN enforcement, unchanged corporate registration and four recipients. Compare ledger balances and settings allowing for independently documented activity.
2. In Treasury & revenue verify four observation ages over a ten-minute cycle and verification on its twelve-hour cadence. Confirm a denied history read gives HTTP 400, subscription restriction, no invented success and a future retry. Repeat monitor after several worker cycles. Check attempt time stays fixed until due and other reads continue. Check the next scheduled attempt after the displayed deadline.
3. After independently authorized restoration of access, wait for automatic recovery or use the [controlled recheck](../engineering/WALLET-OPERATIONS.md#corporate-reads--dec-056). Check the recheck audit if requested, failure reset, page progress and independent gap reconciliation. For a long history expect SCANNING, a rising checkpoint with one-page overlap and a fresh page one every five minutes. Confirm the short-page timestamp and subsequent sweep. A stopped checkpoint or sustained churn requires reconciliation. Check that BALANCE_INCOMPLETE preserves usable data, marks omitted routes stale or unavailable and clears only after all four routes return. Leave unresolved receipts open.
4. Separately approved live acceptance requires a controlled fee-bearing payment, provider reference, one matching receipt, independent finality and a single 1150/1180 collection posting. Reconcile fees, customer liability, treasury and provider evidence. Never repeat uncertain execution. No live payment is authorized by this procedure.

If health or integrity checks fail, stop promotion, isolate affected workers and retain sanitized incident evidence. After schema change do not restart the old worker or force a rollback. Use a reviewed forward fix or separately authorized coordinated recovery with financial reconciliation.

## Customer experience refinement rollout (DEC-057)

**Combined with DEC-056, one maintenance window.** Production runs baseline `d1f5025` (schema ends at `202612150002`). The approved merge of PR #56 carries both DEC-056 (`202612160001`, already on `main`) and DEC-057 (`202612160002`). Deploy them together with the DEC-056 procedure above; do not deploy DEC-056 alone first and then DEC-057 in a second window unless the owner asks for it. No runtime setting, provider credential, payment configuration, pricing, fee or corporate wallet changes. DEC-057 adds no grant file change; the existing grant scripts are reapplied by the deployment as always.

**Before.**
1. Confirm the owner-approved merged SHA and its Phase 1 run of the **push to `main`**: `backend`, `frontend`, `release`, `production`, `upgrade`, both `staging-init-regression` jobs and `publish` succeeded. `upgrade` proves the path from `d1f5025` through `202612160001` and `202612160002`, the executor revocations, the DEC-057 columns and index, that `deypay_app` cannot write `payments.provider_requests`, and both health queries.
2. Confirm the maintenance window, recovery owner and backup space. Record privately: corporate registration, route count, last observations, open case count, and a ledger balance snapshot.

**Back up**, as deploy on the host, exactly as in the DEC-056 procedure: `health`, `backup`, `keys-backup` to `$HOME/deypay-key-backups/…`. Store the key backup offline. Stop on any failure.

**Deploy** from the release workstation, once:

```bash
gh workflow run production-deploy.yml -R Kenule-Africa/Daypay --ref main -f revision="$REVISION" -f action=deploy -f maintenance=true
```

Follow the run through the environment gate (`gh run watch … --exit-status`). Maintenance stops the API before the migrations, so no old API or worker ever reads the new schema: an old worker would not honour leases (DEC-056) and an old API would not know PY019 or the new failure reasons (DEC-057).

**After,** on the host:
- `bash scripts/production.sh schema | tail -n 3` ends with `202612160001` and `202612160002`.
- `health` passes and the startup-failure log check prints `no startup failures`.
- `bash scripts/production.sh monitor` prints, after DEC-056's corporate lines, a `quotes last 15 min: …` line and a `notifications last 24 h: …` line. Neither prints `unknown`.
- Complete the DEC-056 checks (items 1–3 above).
- Signed in as a test customer, Add Money shows "You pay / You receive"; typing either amount fills the other from a server quote with "Rate expires in …". History shows a bank payment as "Paid <name>" with the naira amount first. Do not submit a payment; no live transaction is authorized by this procedure.

**Diagnosing quote failures** (the production failure is not claimed fixed until this shows its cause):
1. `monitor`'s `quotes` line: counts, p95 queue wait (created → claimed), p95 provider time (claimed → answered), never-claimed requests, failure causes and any current provider pause.
2. High queue wait or never-claimed requests with low provider time → the worker is behind: check `health`, the withdrawals lane failures and the `provider_requests` lane in the logs. Customers see `QUOTE_QUEUE_DELAYED`.
3. High provider time or `TIMEOUT` → OnSwitch is slow; `UNAVAILABLE` → it failed or could not be reached.
4. `RATE_LIMITED` with a pause → OnSwitch throttled DEYPAY; check the `retry_after_seconds` it sent. Do not add a workaround cooldown.
5. `SUBSCRIPTION` or `NOT_PERMITTED` → the plan or credentials. Only the owner can resolve it with OnSwitch; do not purchase a plan or change credentials from this procedure.
6. Logs give endpoint, reason, HTTP status, provider code, `retry_after_seconds` and `provider_ms`, with no payload or customer data. Keep sanitized excerpts as evidence:

```bash
docker compose -p deypay-production --env-file "$DEYPAY_DOCKER_CONFIG/images.env" \
  -f infrastructure/production/compose.yaml logs --no-color --since 1h api | grep payment_provider_read_failed | tail -n 50
```

**Notification latency.** `monitor`'s `notifications` line gives p50/p95/max from financial event to in-app notification over 24 h, the projection queue depth and parked events. The browser adds at most 15 s while the app is visible. Record the figures; instant delivery would need push, which is not built.

**If it fails.** No image rollback across a schema change and no database restore without separately authorized coordinated recovery with financial reconciliation. Keep the API stopped if health fails, keep sanitized evidence, and fix forward with a reviewed change.

## Pricing, provider limits and the first live transaction (DEC-058)

**Same window as DEC-056 and DEC-057.** PR #56 also carries `202612170001` and amends the undeployed `202612160002`. Deploy with the procedure above; `upgrade` proves the path from `d1f5025`. The deployment reapplies the grant scripts, which now include the read-only console grants and the provider worker's coverage function. No credential, provider, wallet or address changes. Pricing stays as it is (on-ramp, off-ramp and Pay Anyone 50 bps; conversion 0 bps).

Nothing in this section asks for, prints or needs a key, password, token, wallet identifier or address. Do not paste any of them into a ticket, chat or log.

**After deployment, before any live transaction.**
1. `bash scripts/production.sh schema | tail -n 3` ends with `202612160002` and `202612170001`.
2. Within 30 minutes of startup, the console's **Emergency controls → Payment partner limits** lists NG / NGN / BANK for `ONRAMP` and `OFFRAMP` with `fresh: true`, a minimum, a maximum and a settlement time. Record the figures privately. If nothing appears after an hour, check the logs for `Provider coverage unavailable` or `could not be recorded`; quotes still work, with only DEYPAY's own limits.
3. **Pricing** in the same page shows exactly one active row per service: `ONRAMP`, `OFFRAMP` and `PAY_ANYONE` at 50, `CONVERSION` at 0. **Customer limits** show 100, 500 and 3,000 USD per asset (in minor units) and **Funding network fees** the FIXED 0.20 reservation.
4. Signed in as the owner's own verified test customer, Cash Out with 0.50 USDC shows "The minimum for this payment is $1" (or the minimum recorded in step 2). With 2 USDC the review shows the DeyPay fee as "About 0.01 USDC (0.5%)", "Included in the amounts above. Confirmed by our partner before anything moves.", the partner limits and settlement time, and "Most taken from your balance". Do not confirm. Before this change the same quote was refused ("We couldn't use the rate we received").

**First live transaction** (only with the owner's explicit authorization for this transaction, a small amount above the recorded minimum, from the owner's own account, to the owner's own verified bank account):
1. Cash Out the smallest amount the band allows (for example 1.50 USDC). Confirm with the PIN.
2. Watch the order: it should move to `processing`. If it shows **cancelled** with "Our payment partner's final fee didn't match what you approved", the provider did not disclose the fee at initiation (`PROVIDER_FEE_UNDISCLOSED` in the order's `failure_code` on the console's transaction view). Nothing was funded and the reservation was released. Stop and raise it with OnSwitch (BLOCKERS: initiation fee disclosure); do not retry.
3. When it completes: the bank credit arrives; the console's transaction view shows the developer fee `EARNED`; the ledger's revenue account 4130 rises by that amount; the corporate balance line in `monitor` rises by the same amount after the next corporate read.
4. Record the reference, timestamps, amounts and fee privately. Then, separately authorized, one Add Money of the smallest naira amount the band allows, and later one Convert after conversion pricing is activated.

**Activating the approved conversion fee** (owner decision, separate change ticket):

```bash
bash scripts/production.sh pricing CONVERSION 0 50 '<change reference>' dry-run   # prints before and after, changes nothing
bash scripts/production.sh pricing CONVERSION 0 50 '<change reference>'
```

It refuses to run unless exactly one conversion policy is in force at 0 bps, records an audit event, and takes effect for new quotes at once. To revert: `pricing CONVERSION 50 0 '<change reference>'`. Then check the Convert review shows the fee and a lower "You receive". The first live conversion confirms the swap initiation's fee summary, which is not yet seen in production.

## Payment confirmation and administrative alerts (DEC-059, DEC-060)

### Configuration

Add to `/var/lib/deypay/production/runtime.env` before the maintenance deployment:

```
EMAIL_NOTIFICATION_ADMIN_BASE_URL=https://admin.deypay.app
WITHDRAWALS_ONSWITCH_PAYMENT_CALLBACK_URL=https://deypay.app/api/v1/webhooks/onswitch
```

Alerts run in the admin lane by default (`ADMIN_ADMIN_ALERTS_ENABLED=false` stops them). The first run after deployment is a silent baseline: open items appear in the console but nothing is emailed. Check in the console under **Alert settings → Monitoring and reports** that the last check is under a minute old.

### What internal monitoring cannot see

The alert run lives in the admin process and reads the database. It cannot report its own outage, a database outage or a server outage; `production.sh monitor` (cron above) runs on the same host. Configure an external uptime monitor outside Harmonweb for `https://deypay.app/` and `https://admin.deypay.app/admin/sign-in`, alerting the owner by a channel that does not depend on DeyPay's email. Until then, weekly reports show API availability as Unknown.

### Owner acceptance procedure

Run with real accounts in production after the deployment; record the reference of every transaction. ONRAMP stays deactivated throughout: do not reactivate it as part of this procedure.

1. **Alerts.** In Alert settings, confirm recipients and your email preferences. Ask a second administrator to request an approval: you receive an in-app notification and an email with one button to `/admin/approvals`; the requester receives none. Confirm the email contains no customer name, document, credential or account number and that its button needs a signed-in session.
2. **Transaction PIN.** Create or verify the PIN; confirm a wrong PIN is refused and counted.
3. **Internal transfers, both directions.** Send USDC and USDT between two DeyPay customers on Polygon and on Solana, then back. Confirm both balances, the fee shown (zero DeyPay fee) and both histories.
4. **External withdrawals.** One small USDC and one small USDT withdrawal to an external address you control, on each network; confirm the funding fee, the explorer link and the ledger entry.
5. **Conversion.** USDC↔USDT on one network; confirm the receivable amount matches the quote.
6. **Cash Out and Pay Anyone.** One small Cash Out to your own bank account and one Pay Anyone payment; confirm the 0.5 % fee is inside the quoted amounts and the bank credit arrives.
7. **Ledger, reconciliation and revenue.** In the console, confirm each journal balances, run reconciliation and confirm no open case, and confirm developer fees move from earned to collected on the Treasury & revenue page.
8. **Outage notice and restore.** Suspend one non-ONRAMP product with a service notice; confirm customers see the notice and new orders are refused; confirm administrators with the right permission are alerted. Request and approve EMERGENCY_RESTORE with a second administrator; confirm the notice ends, affected customers are told, and the recovery notification arrives.
9. **Weekly report.** After the first scheduled Monday 09:00 (Africa/Lagos), open the report from the email; confirm items without evidence say Unknown.

Stop at the first unexpected result, record it, and do not retry a financial step until it is explained.

## Deposit reliability, real-time sync and webhook evidence (DEC-061)

Ships in the same PR #57 window as DEC-059 and DEC-060. Migrations `202612180001` through `202612180005` are applied together by the maintenance deployment; grant scripts are reapplied as always. No pricing, limit, fee, provider credential, corporate wallet or activation changes. ONRAMP stays deactivated.

### Webhook evidence keys

Run as deploy on the host, from the checkout. The key is generated on the host with `openssl rand` and written only to `runtime.env`; it is never printed.

**Generate (once).**

```bash
bash scripts/production.sh webhook-evidence-key init
bash scripts/production.sh keys-backup "$HOME/deypay-key-backups/webhook-evidence-$(date -u +%Y%m%dT%H%M%SZ).enc"
```

Copy the backup file offline, with the backup key, before deploying. Do not reuse the custody KEK, `KYC_EVIDENCE_KEYS`, `AUTH_SIGNING_KEY` or `ADMIN_MFA_KEY`. Seals are bound to `APP_ENV`: generate a separate key on the staging host, never copy production's, and restore a key backup only into the environment that made it.

**Provision.** Nothing else to set. The deployment's supervisor gives the webhook listener (uid 10103) only the active key and the admin process (uid 10115) every version, as mode-0400 files under `/run/deypay`. To check without revealing it: `grep -c '^WEBHOOK_EVIDENCE_KEYS=v[1-9][0-9]*:[0-9a-f]\{64\}' /var/lib/deypay/production/runtime.env` prints `1`.

**Rotate.** Keep every earlier version in the set; deleting one makes its evidence unreadable.

```bash
bash scripts/production.sh webhook-evidence-key rotate
bash scripts/production.sh keys-backup "$HOME/deypay-key-backups/webhook-evidence-$(date -u +%Y%m%dT%H%M%SZ).enc"
```

Then redeploy the current revision (workflow `action=deploy`, `maintenance=false`) so both processes load the new set. New evidence uses the new version; older evidence still opens.

**Restore** (host rebuilt or `runtime.env` lost), with the offline backup file and `backup.key` back in `/var/lib/deypay/production/`:

```bash
umask 077
openssl cms -decrypt -binary -inform DER -in /path/to/webhook-evidence-….enc \
  -secretkey "$(tr -d '\r\n' < /var/lib/deypay/production/backup.key)" -secretkeyid 01 \
  | grep '^WEBHOOK_EVIDENCE_KEYS=' > /var/lib/deypay/production/.evidence.restore
bash scripts/production.sh set-env "$(cat /var/lib/deypay/production/.evidence.restore)"
shred -u /var/lib/deypay/production/.evidence.restore
```

Then deploy or restart as above. The same backup also restores the other protected keys it contains; restore only the line you need.

### Deploy

1. Confirm the owner-approved merged SHA and that its **push to `main`** Phase 1 run succeeded in every job (`backend`, `frontend`, `release`, `production`, `upgrade`, both `staging-init-regression`, `publish`).
2. On the host: `health`, `backup`, then the key steps above (`init` + `keys-backup`). Stop on any failure.
3. Optional, recommended: `bash scripts/production.sh set-env CHAIN_DEPOSIT_DISCOVERY_INTERVAL_SECONDS=60` only if the default needs changing; discovery runs whenever `CHAIN_CHAIN_OBSERVER_ENABLED=true`. Solana token accounts are listed again every 900 s by default (`CHAIN_DEPOSIT_DISCOVERY_ACCOUNT_REFRESH_SECONDS`, 60–86 400); raise it only if the Solana RPC plan rate-limits.
4. From the release workstation, once:

```bash
gh workflow run production-deploy.yml -R Kenule-Africa/Daypay --ref main -f revision="$REVISION" -f action=deploy -f maintenance=true
```

### After

- `bash scripts/production.sh schema | tail -n 6` ends with `202612180001` … `202612180006`; `health` passes.
- The webhooks lane logs `Webhook evidence is kept encrypted` at start, not `No webhook evidence key is installed`, and no `webhook evidence key` error.
- In the console **Providers → Webhooks → Webhook evidence**, paste the ID of a webhook received after the deploy: Evidence is `STORED` with key `v1`. With a FINANCE_OPERATIONS or SECURITY_OPERATIONS account and a fresh authenticator code, **Open evidence** shows integrity verified and the body with personal and secret fields shown as `[REDACTED]` (a non-JSON body is withheld); the audit log records `WEBHOOK_EVIDENCE_OPENED`. Webhooks before the deploy show `NONE`.
- No `WEBHOOK_EVIDENCE_MISSING` or `WEBHOOK_EVIDENCE_FAILED` alert after an hour of traffic.
- Alerts show no `DEPOSIT_DISCOVERY_FAILING`, `DEPOSIT_RECOVERY_STUCK` or `DEPOSIT_RECOVERY_FAILED`; while OnSwitch history stays on the Free plan, one `PROVIDER_HISTORY_RESTRICTED` item is expected.
- Signed in as a test customer, the wallet home updates without a refresh when a notification arrives; the Network tab shows one open `/api/v1/events` stream.
- Owner, when ready: set retention under **Providers → Webhooks → Evidence retention** (30–3650 days, reason required). Until then evidence is kept.
- No live transaction is authorized by this procedure; acceptance with real funds follows the DEC-059/060 owner procedure above.

### Rollback

The schema changes, so the workflow's `rollback` refuses (migrations differ) and must not be forced; restoring a dump would drop ledger rows. Fix forward with a reviewed change. Operational switches that need no code change, each followed by a redeploy of the same revision (`action=deploy`, `maintenance=false`):

- Stop discovery: `bash scripts/production.sh set-env CHAIN_DEPOSIT_DISCOVERY_ENABLED=false`. Chain inspection of webhook and operator hints continues.
- Evidence keys stay installed. Evidence never blocks an authenticated webhook except when sealing or storing it fails; that refusal (503, the provider redelivers) is alerted as `WEBHOOK_EVIDENCE_FAILED` and is investigated, not bypassed. There is no plaintext mode.

## Autonomous execution and recovery (DEC-062)

1. Before the deploy, run the read-only diagnostic for any held transaction (for example `-v reference=DP-03A336C500FCF1D8`) and keep the output: `psql -X -v ON_ERROR_STOP=1 -v reference=<DP-…> -f infrastructure/postgres/diagnostics/dec-062-transaction-diagnostic.psql`.
2. Deploy the verified image digest. Migration `202612190001` runs in the normal migration step. Re-run the grant scripts (`withdrawal-grants.psql`, `admin-grants.psql`) as for every release; readiness fails closed until they are applied.
3. About five minutes later, run the diagnostic again. Held funding orders resync to `FUNDING` and recoverable withdrawals are looked up again (audit `PAYMENT_FUNDING_RESYNCED`, `WITHDRAWAL_RECOVERING`).
4. Complete the live acceptance checklist in `docs/engineering/AUTONOMOUS-EXECUTION.md` §8. Do not resend transfers or edit rows. On-ramp stays deactivated.
