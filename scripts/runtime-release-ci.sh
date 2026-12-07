#!/usr/bin/env bash
set -euo pipefail
export REVISION=$(git rev-parse HEAD)
export DEYPAY_DOCKER_CONFIG="$RUNNER_TEMP/deypay-config"
export DEYPAY_DOCKER_PROJECT=deypay-ci-release
out="$RUNNER_TEMP/release"; mkdir -p "$out"
pin() { docker pull "$1" >&2; docker image inspect -f '{{index .RepoDigests 0}}' "$1"; }
RUST_IMAGE=$(pin rust:bookworm); RUNTIME_IMAGE=$(pin debian:bookworm-slim); NODE_IMAGE=$(pin node:22-bookworm-slim)
export RUST_IMAGE RUNTIME_IMAGE NODE_IMAGE
sh infrastructure/runtime/build.sh
api="deypay/deypay-api:$REVISION"; frontend="deypay/deypay-frontend:$REVISION"
localstack() { bash scripts/docker-local.sh "$@"; }
localstack init
docker image save "$api" "$frontend" | gzip -1 > "$out/images.tar.gz"
# Docker Desktop uses the OCI manifest digest as the image ID. The classic
# engine uses the configuration digest. Both come from the exact tested bundle.
index=$(tar -xzOf "$out/images.tar.gz" index.json)
manifest_digest() {
    jq -er --arg image "docker.io/$1" '.manifests[] | select(.annotations["io.containerd.image.name"] == $image) | .digest' <<< "$index"
}
printf '%s\n' "REVISION=$REVISION" "DEYPAY_API_IMAGE=$api" "DEYPAY_FRONTEND_IMAGE=$frontend" \
 "API_ID=$(docker image inspect -f '{{.Id}}' "$api")" "FRONTEND_ID=$(docker image inspect -f '{{.Id}}' "$frontend")" \
 "API_MANIFEST_ID=$(manifest_digest "$api")" "FRONTEND_MANIFEST_ID=$(manifest_digest "$frontend")" \
 "NGINX_IMAGE=$(pin nginx:stable-alpine)" "POSTGRES_IMAGE=$(pin postgres:16-bookworm)" > "$out/images.env"
localstack pull "$out/images.env"
dc() { docker compose -f compose.yaml -p "$DEYPAY_DOCKER_PROJECT" --env-file "$out/images.env" "$@"; }
cleanup() {
    local result=$?
    if (( result != 0 )); then dc logs --tail=60 api ingress >&2 || true; fi
    dc down --volumes
}
trap cleanup EXIT
localstack up
localstack health
localstack migrate
request() { curl --silent --show-error --cacert "$DEYPAY_DOCKER_CONFIG/ca.crt" -o /dev/null -w '%{http_code}' "$@"; }
test "$(request https://localhost:8443/login)" = 200
test "$(request https://localhost:8443/api/v1/deposits)" = 503
test "$(request https://localhost:8443/api/v1/webhooks/other)" = 404
# Confirmations enter the disabled verifier. Core has no confirmation route.
test "$(request -X POST https://localhost:8443/api/v1/transaction-authorizations/test/confirm)" = 503
dc exec -T --user 10101:10101 api sh -ec 'test ! -r /proc/1/environ && test ! -x /run/deypay/auth && test ! -x /usr/local/bin/deypay-custody-signer'
localstack lane-db webhooks
dc exec -T --user postgres postgres psql -v ON_ERROR_STOP=1 -d deypay -c "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox')"
sed -i 's/^DEYPAY_LANES=$/DEYPAY_LANES=webhooks/' "$DEYPAY_DOCKER_CONFIG/runtime.env"
printf '%s\n' WEBHOOKS_ONSWITCH_ENABLED=true WEBHOOKS_ONSWITCH_ENVIRONMENT=sandbox WEBHOOKS_ONSWITCH_SERVICE_KEY=ci-fixture-only >> "$DEYPAY_DOCKER_CONFIG/runtime.env"
dc up -d --wait --wait-timeout 120
test "$(request --data '{}' https://localhost:8443/api/v1/webhooks/onswitch)" = 401
# Duplicate delivery through the real gateway and database must create one durable event.
body='{ "event": "ci-unknown-event" }'
signature=$(printf '%s' "$body" | openssl dgst -sha256 -hmac ci-fixture-only -hex | awk '{print $NF}')
printf '%s\n' DEYPAY_POOL_BUDGET=8 >> "$DEYPAY_DOCKER_CONFIG/runtime.env"
dc up -d --scale api=2 --wait --wait-timeout 120
# Exercise both replicas directly; ingress DNS alone cannot guarantee distribution.
for replica in 1 2; do
    dc exec -T --index "$replica" --user 10108:10108 api bash -ec '
        exec 3<>/dev/tcp/127.0.0.1/8000
        printf "POST /api/v1/webhooks/onswitch HTTP/1.0\r\nHost: localhost\r\nContent-Type: application/json\r\nx-switch-signature: %s\r\nContent-Length: %s\r\n\r\n%s" "$1" "${#2}" "$2" >&3
        read -r protocol status rest <&3
        test "$status" = 200
    ' check "$signature" "$body"
done
test "$(dc exec -T --user postgres postgres psql -At -d deypay -c 'SELECT count(*) FROM integrations.webhook_events')" = 1
dc up -d --scale api=1 --wait --wait-timeout 120
dc stop postgres
if dc exec -T api /usr/local/bin/probe.sh; then exit 1; fi
dc up -d --wait --wait-timeout 120
localstack health
dc restart api && dc up -d --wait --wait-timeout 120
localstack stats | tee "$out/resources.txt"
localstack backup "$RUNNER_TEMP/db.dump"
localstack restore "$RUNNER_TEMP/db.dump" deypay_restore_ci
