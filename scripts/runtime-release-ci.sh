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
# Local authentication, registration and the email outbox (APP_ENV=local).
env="$DEYPAY_DOCKER_CONFIG/runtime.env"
managed() { grep -E '^(AUTH_SIGNING_KEY|(CORE|AUTH)_DEYPAY_AUTH_RELEASE|EMAIL_(EMAIL_VERIFY|PASSWORD_RESET)_TOKEN_KEY)=' "$env" | sort | sha256sum; }
localstack local-auth
first=$(managed)
journey() { NODE_EXTRA_CA_CERTS="$DEYPAY_DOCKER_CONFIG/ca.crt" JOURNEY_STATE="$RUNNER_TEMP/journey.json" node scripts/local-journey.mjs "$@"; }
journey
# Re-running provisioning keeps the release, keys, policy and customer.
localstack local-auth
test "$(managed)" = "$first"
test "$(dc exec -T --user postgres postgres psql -At -d deypay -c 'SELECT count(*) FROM identity.auth_policy')" = 1
journey --relogin
# Only the email identity can open the outbox; other workloads cannot see token material.
dc exec -T --user 10104:10104 api sh -ec 'test "$(stat -c %u:%a /var/lib/deypay/outbox)" = 10104:700; ls /var/lib/deypay/outbox/*.txt >/dev/null'
for uid in 10101 10102 10103 10108; do
    dc exec -T --user "$uid:$uid" api sh -ec 'test ! -r /var/lib/deypay/outbox && ! ls /var/lib/deypay/outbox >/dev/null 2>&1'
done
dc exec -T --user 10101:10101 api sh -ec 'test ! -r /run/deypay/auth-DEYPAY_AUTH_SIGNING_KEY_FILE && test -r /opt/deypay/screening/passwords.sha256 && test ! -w /opt/deypay/screening/passwords.sha256'
# A signing key that disagrees with the database release is refused by provisioning and issues no session.
cp "$env" "$RUNNER_TEMP/runtime.env.saved"
sed -i "s/^AUTH_SIGNING_KEY=.*/AUTH_SIGNING_KEY=$(openssl rand -hex 32)/" "$env"
if localstack local-auth; then exit 1; fi
dc up -d --wait --wait-timeout 120 || true
status=$(curl -sS --cacert "$DEYPAY_DOCKER_CONFIG/ca.crt" -o /dev/null -w '%{http_code}' -H 'content-type: application/json' \
    -H 'origin: https://localhost:8443' --data @<(jq -c '{identifier:.email,password:.password}' "$RUNNER_TEMP/journey.json") \
    https://localhost:8443/api/v1/auth/login || true)
test "$status" != 200 && test "$status" != 429
cp "$RUNNER_TEMP/runtime.env.saved" "$env"
dc up -d --wait --wait-timeout 120
journey --relogin
# An expired screening release is refused before startup.
sed -i 's/^CORE_DEYPAY_SCREENING_VALID_UNTIL_UNIX=.*/CORE_DEYPAY_SCREENING_VALID_UNTIL_UNIX=1000000000/' "$env"
if localstack up; then exit 1; fi
cp "$RUNNER_TEMP/runtime.env.saved" "$env"
localstack lane-db webhooks
dc exec -T --user postgres postgres psql -v ON_ERROR_STOP=1 -d deypay -c "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox')"
sed -i 's/^DEYPAY_LANES=\(.*\)$/DEYPAY_LANES=\1,webhooks/' "$env"
printf '%s\n' WEBHOOKS_ONSWITCH_ENABLED=true WEBHOOKS_ONSWITCH_ENVIRONMENT=sandbox WEBHOOKS_ONSWITCH_SERVICE_KEY=ci-fixture-only >> "$DEYPAY_DOCKER_CONFIG/runtime.env"
dc up -d --wait --wait-timeout 120
test "$(request --data '{}' https://localhost:8443/api/v1/webhooks/onswitch)" = 401
# Duplicate delivery through the real gateway and database must create one durable event.
body='{ "event": "ci-unknown-event" }'
signature=$(printf '%s' "$body" | openssl dgst -sha256 -hmac ci-fixture-only -hex | awk '{print $NF}')
# Core 3 + Auth 4 + email 3 + webhooks 2 per replica; two replicas stay within PostgreSQL's 60.
printf '%s\n' DEYPAY_POOL_BUDGET=16 >> "$DEYPAY_DOCKER_CONFIG/runtime.env"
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
journey --relogin
localstack stats | tee "$out/resources.txt"
localstack backup "$RUNNER_TEMP/db.dump"
localstack restore "$RUNNER_TEMP/db.dump" deypay_restore_ci
