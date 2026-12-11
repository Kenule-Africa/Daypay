#!/usr/bin/env bash
# Publish the already tested image bundle to GHCR. Runs only for a main push.
# The token is read from GHCR_TOKEN and is never printed.
set -euo pipefail
release=${1:?Expected the release directory}
cd "$(dirname "$0")/.."
set -a; source "$release/images.env"; set +a
docker image load --input "$release/images.tar.gz" >/dev/null
printf '%s' "${GHCR_TOKEN:?}" | docker login ghcr.io --username "${GHCR_ACTOR:?}" --password-stdin >/dev/null
push_one() {
    local source=$1 name=$2
    local target="ghcr.io/kenule-africa/$name:$REVISION"
    docker tag "$source" "$target"
    local digest
    digest=$(docker push "$target" | grep -o 'sha256:[0-9a-f]\{64\}' | tail -n 1)
    [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "Push did not return a digest for $name" >&2; exit 1; }
    printf '%s\n' "$digest"
}
api=$(push_one "$DEYPAY_API_IMAGE" deypay-api)
frontend=$(push_one "$DEYPAY_FRONTEND_IMAGE" deypay-frontend)
awk -F= -v api="$api" -v frontend="$frontend" '
    $1=="DEYPAY_API_IMAGE" { print "DEYPAY_API_IMAGE=ghcr.io/kenule-africa/deypay-api@" api; next }
    $1=="DEYPAY_FRONTEND_IMAGE" { print "DEYPAY_FRONTEND_IMAGE=ghcr.io/kenule-africa/deypay-frontend@" frontend; next }
    { print }
' "$release/images.env" > "$release/images.ghcr.env"
node scripts/production-deploy.mjs manifest --file "$release/images.ghcr.env" >/dev/null
mkdir -p "$release/published"
cp "$release/images.ghcr.env" "$release/published/images.env"
echo "Published $REVISION"
