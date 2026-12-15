#!/usr/bin/env bash
# Copy the verified manifest to the production host and run one deployment.
# Pull-request workflows cannot run this file: the workflow is dispatch-only
# and its secrets live on the production environment.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"
[[ ${REVISION:-} =~ ^[0-9a-f]{40}$ ]] || { echo "Expected a commit SHA" >&2; exit 1; }
[[ -n ${SSH_KEY:-} && -n ${KNOWN_HOSTS:-} && -n ${HOST:-} && -n ${USER:-} ]] || { echo "The production environment is missing SSH settings" >&2; exit 1; }
case ${ACTION:-deploy} in deploy|rollback) ;; *) echo "Unexpected action" >&2; exit 1;; esac
# Maintenance stops the API before migrating, so no old process serves the new schema.
case ${MAINTENANCE:-false} in true) maintenance='DEYPAY_MAINTENANCE=1 ';; false) maintenance='';; *) echo "Unexpected maintenance setting" >&2; exit 1;; esac
install -d -m 700 "$HOME/.ssh"
printf '%s\n' "$KNOWN_HOSTS" > "$HOME/.ssh/known_hosts"
printf '%s\n' "$SSH_KEY" > "$HOME/.ssh/id_deploy"
chmod 600 "$HOME/.ssh/id_deploy"
remote() { ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -i "$HOME/.ssh/id_deploy" "$USER@$HOST" "$@"; }
copy() { scp -o BatchMode=yes -o StrictHostKeyChecking=yes -i "$HOME/.ssh/id_deploy" "$1" "$USER@$HOST:$2"; }
# Only a successful push to main publishes images and the manifest; a feature-branch run of the
# same commit also succeeds, so selection never goes by commit and status alone.
run_id=$(bash scripts/production-release-run.sh)
[[ $run_id =~ ^[0-9]+$ ]] || { echo "No successful release run for $REVISION" >&2; exit 1; }
gh run download "$run_id" --name deypay-production-manifest --dir "$RUNNER_TEMP/manifest"
node scripts/production-deploy.mjs manifest --file "$RUNNER_TEMP/manifest/images.env" >/dev/null
grep -q "^REVISION=$REVISION$" "$RUNNER_TEMP/manifest/images.env"
tar -czf "$RUNNER_TEMP/deypay-app.tgz" infrastructure/production infrastructure/postgres infrastructure/runtime/postgres.sh infrastructure/runtime/pg_hba.conf scripts/production.sh scripts/production-deploy.mjs
copy "$RUNNER_TEMP/deypay-app.tgz" /tmp/deypay-app.tgz
remote 'mkdir -p /opt/deypay/app && tar -xzf /tmp/deypay-app.tgz -C /opt/deypay/app && rm -f /tmp/deypay-app.tgz'
if [[ $ACTION = rollback ]]; then
    current=$(remote 'awk -F= '\''$1=="REVISION"{print $2}'\'' /var/lib/deypay/production/images.env')
    previous=$(remote 'awk -F= '\''$1=="REVISION"{print $2}'\'' /var/lib/deypay/production/images.env.previous')
    [[ $current = "$REVISION" && $previous =~ ^[0-9a-f]{40}$ ]] || { echo "The host is not recording $REVISION as the current revision" >&2; exit 1; }
    added=$(git diff --name-only "$previous" "$current" -- backend/migrations)
    if [[ -n $added ]]; then
        echo "Refusing rollback: this revision added database migrations. The live database was not restored." >&2
        printf '%s\n' "$added" >&2
        exit 11
    fi
    remote 'cd /opt/deypay/app && DEYPAY_DOCKER_CONFIG=/var/lib/deypay/production DEYPAY_ROLLBACK_SCHEMA_OK=yes bash scripts/production.sh rollback'
else
    copy "$RUNNER_TEMP/manifest/images.env" /tmp/deypay-images.env
    remote "cd /opt/deypay/app && ${maintenance}DEYPAY_DOCKER_CONFIG=/var/lib/deypay/production bash scripts/production.sh deploy /tmp/deypay-images.env && rm -f /tmp/deypay-images.env"
fi
rm -f "$HOME/.ssh/id_deploy"
echo "$ACTION requested for $REVISION"
