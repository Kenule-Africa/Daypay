#!/usr/bin/env bash
# Print the Phase 1 verification run that may ship REVISION to production: a successful push to
# main of this repository for exactly that commit, whose release, production and publish jobs
# succeeded and whose deypay-production-manifest artifact is still available. A feature-branch
# run of the same commit succeeds without publishing, so it never qualifies. Reads only.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
[[ ${REVISION:-} =~ ^[0-9a-f]{40}$ ]] || { echo "Expected a commit SHA" >&2; exit 1; }
[[ ${GITHUB_REPOSITORY:-} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "Expected GITHUB_REPOSITORY" >&2; exit 1; }
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
api="repos/$GITHUB_REPOSITORY/actions"
decide() { node "$root/scripts/production-deploy.mjs" "$1" --revision "$REVISION" --repository "$GITHUB_REPOSITORY" --runs "$dir/runs.json" "${@:2}"; }
gh api "$api/workflows/phase-one.yml/runs?head_sha=$REVISION&branch=main&event=push&status=success&per_page=20" > "$dir/runs.json"
candidates=$(decide release-candidates)
for id in $candidates; do
    gh api "$api/runs/$id/jobs?filter=latest&per_page=100" > "$dir/$id.jobs.json"
    gh api "$api/runs/$id/artifacts?name=deypay-production-manifest&per_page=100" > "$dir/$id.artifacts.json"
done
decide release-run --dir "$dir"
