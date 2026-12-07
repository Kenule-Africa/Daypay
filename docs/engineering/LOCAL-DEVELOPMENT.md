# Windows Git Bash and Docker Desktop

Run from the repository root. Use a completed successful Actions run on the checked-out commit. The release artifact contains the images actually tested on Linux AMD64 and their IDs. The private Docker network and named volume are separate from native Windows PostgreSQL.

```bash
git rev-parse HEAD
gh run view "$RUN_ID" --json headSha,conclusion,jobs
gh run download "$RUN_ID" --name deypay-images --dir "$HOME/deypay-release-$RUN_ID"
bash scripts/docker-local.sh init
bash scripts/docker-local.sh pull "$HOME/deypay-release-$RUN_ID/images.env"
bash scripts/docker-local.sh up
bash scripts/docker-local.sh health
bash scripts/docker-local.sh logs api
bash scripts/docker-local.sh stats
bash scripts/docker-local.sh down
```

Open `https://localhost:8443` using the locally generated CA in `$HOME/.deypay/docker/ca.crt`. On Windows, initialization sets a private NTFS ACL for the current account before generating any keys. Reuse that directory when updating images. For an upgrade, back up first, check out the matching reviewed revision, repeat the verified artifact download and pull, then run `up`. The helper preserves the Docker volume and reapplies the migrations and grants idempotently. Optional source builds use `sh infrastructure/runtime/build.sh` with the Git revision and digest-pinned base images required by the script.

```bash
bash scripts/docker-local.sh migrate
bash scripts/docker-local.sh backup "$HOME/deypay-before-update.dump"
bash scripts/docker-local.sh restore "$HOME/deypay-before-update.dump" deypay_restore_check
bash scripts/docker-local.sh lane-db webhooks
```

Restore targets must be new databases named `deypay_restore_*`. Verify the migration version, counts, permissions and ledger reconciliation with an authorized administrator before any recovery cutover. The restore command leaves the application connected to its original database.

For sandbox integration, select the authorized lanes in the private `runtime.env`, use their generated database URLs and supply their explicitly prefixed settings. A webhook lane needs `WEBHOOKS_ONSWITCH_ENABLED=true`, `WEBHOOKS_ONSWITCH_ENVIRONMENT=sandbox`, the sandbox service key and a matching DBA-owned database environment declaration. Enable only approved operations. [Runtime inputs](RUNTIME.md)
