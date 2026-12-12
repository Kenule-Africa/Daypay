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
# The token and network logos are static files in the frontend image.
for logo in usdc usdt pol sol; do
    test "$(curl -sS --cacert "$DEYPAY_DOCKER_CONFIG/ca.crt" -o /dev/null -w '%{http_code} %{content_type}'         "https://localhost:8443/tokens/$logo.png")" = "200 image/png"
done
test "$(request https://localhost:8443/api/v1/deposits)" = 503
test "$(request https://localhost:8443/api/v1/webhooks/other)" = 404
# The administrative API is its own disabled boundary until configured.
test "$(request https://localhost:8443/api/v1/admin/auth/session)" = 503
# Confirmations enter the disabled verifier. Core has no confirmation route.
test "$(request -X POST https://localhost:8443/api/v1/transaction-authorizations/test/confirm)" = 503
dc exec -T --user 10101:10101 api sh -ec 'test ! -r /proc/1/environ && test ! -x /run/deypay/auth && test ! -x /usr/local/bin/deypay-custody-signer && test ! -x /usr/local/bin/deypay-admin'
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
# Provisioning conflicts are refused before any persistent change: runtime.env,
# the private logins, database credentials, policies, accounts and wallets.
logins="$DEYPAY_DOCKER_CONFIG/logins"
snapshot() {
    {
        sha256sum "$env" "$logins"/*
        dc exec -T --user postgres postgres psql -X -At -d deypay \
            -c "SELECT id, enabled, environment, origin, encode(sha256(signing_key), 'hex') FROM identity.auth_policy ORDER BY id" \
            -c "SELECT rolname, rolcanlogin, md5(coalesce(rolpassword, '')) FROM pg_authid WHERE rolname IN ('deypay_app', 'deypay_auth', 'docker_email') ORDER BY 1" \
            -c "SELECT operation, total_limit, subject_limit FROM identity.admission_policy ORDER BY 1" \
            -c "SELECT md5(coalesce(string_agg(t::text, ',' ORDER BY t::text), '')) FROM identity.users t" \
            -c "SELECT md5(coalesce(string_agg(t::text, ',' ORDER BY t::text), '')) FROM identity.password_credentials t" \
            -c "SELECT md5(coalesce(string_agg(t::text, ',' ORDER BY t::text), '')) FROM wallets.wallet_profiles t"
    } | sha256sum
}
saved="$RUNNER_TEMP/runtime.env.saved"
cp "$env" "$saved"
refused() { # name, then an optional environment override for the run
    local name=$1 before; shift
    before=$(snapshot)
    if env "$@" bash scripts/docker-local.sh local-auth 2> "$RUNNER_TEMP/refusal.txt"; then echo "accepted: $name" >&2; exit 1; fi
    grep -q 'Nothing was changed' "$RUNNER_TEMP/refusal.txt" || { cat "$RUNNER_TEMP/refusal.txt" >&2; exit 1; }
    test "$(snapshot)" = "$before" || { echo "changed state: $name" >&2; exit 1; }
    echo "ok - refused without change: $name"
}
sed -i "s/^AUTH_SIGNING_KEY=.*/AUTH_SIGNING_KEY=$(openssl rand -hex 32)/" "$env"
refused "signing key differs from the active release"
cp "$saved" "$env"
other=$(node -e 'console.log(crypto.randomUUID())')
sed -i "s/^AUTH_DEYPAY_AUTH_RELEASE=.*/AUTH_DEYPAY_AUTH_RELEASE=$other/; s/^CORE_DEYPAY_AUTH_RELEASE=.*/CORE_DEYPAY_AUTH_RELEASE=$other/" "$env"
refused "a different release ID"
cp "$saved" "$env"
sed -i "s/^CORE_DEYPAY_AUTH_RELEASE=.*/CORE_DEYPAY_AUTH_RELEASE=$other/" "$env"
refused "Core and Auth releases differ"
cp "$saved" "$env"
sed -i '/^\(AUTH_DEYPAY_AUTH_RELEASE\|CORE_DEYPAY_AUTH_RELEASE\|AUTH_SIGNING_KEY\)=/d' "$env"
refused "runtime.env lost the active release"
cp "$saved" "$env"
sed -i 's/^APP_ENV=.*/APP_ENV=staging/' "$env"
refused "not a local environment"
cp "$saved" "$env"
refused "another HTTPS port" HTTPS_PORT=9443
mv "$logins/email" "$RUNNER_TEMP/email.login"
refused "the private email login is missing"
mv "$RUNNER_TEMP/email.login" "$logins/email"
cp "$logins/auth" "$RUNNER_TEMP/auth.login"
wrong=$(openssl rand -hex 32)
printf '%s' "$wrong" > "$logins/auth"
sed -i "s#^AUTH_DATABASE_URL=postgresql://deypay_auth:[0-9a-f]*@#AUTH_DATABASE_URL=postgresql://deypay_auth:$wrong@#" "$env"
refused "the auth login does not accept its private credential"
cp "$RUNNER_TEMP/auth.login" "$logins/auth"
cp "$saved" "$env"
# A signing key that disagrees with the database never issues a session.
sed -i "s/^AUTH_SIGNING_KEY=.*/AUTH_SIGNING_KEY=$(openssl rand -hex 32)/" "$env"
dc up -d --wait --wait-timeout 120 || true
status=$(curl -sS --cacert "$DEYPAY_DOCKER_CONFIG/ca.crt" -o /dev/null -w '%{http_code}' -H 'content-type: application/json' \
    -H 'origin: https://localhost:8443' --data @<(jq -c '{identifier:.email,password:.password}' "$RUNNER_TEMP/journey.json") \
    https://localhost:8443/api/v1/auth/login || true)
test "$status" != 200 && test "$status" != 429
cp "$saved" "$env"
# An interrupted run (release installed, enablement not yet written) and a
# runtime.env from the earlier expiring screening design are completed by a rerun.
sed -i -E '/^(CORE_DEYPAY_LOGIN_ORIGIN|CORE_DEYPAY_REGISTRATION_MODE|(CORE|AUTH)_DEYPAY_SCREENING_(FILE|SHA256)|AUTH_PASSWORD_RECOVERY_ENABLED|EMAIL_EMAIL_PROVIDER|EMAIL_EMAIL_VERIFY_BASE_URL|EMAIL_PASSWORD_RESET_BASE_URL)=/d' "$env"
printf '%s\n' CORE_DEYPAY_SCREENING_VALID_UNTIL_UNIX=1000000000 AUTH_DEYPAY_SCREENING_VALID_UNTIL_UNIX=1000000000 >> "$env"
localstack local-auth
test "$(managed)" = "$first"
test "$(dc exec -T --user postgres postgres psql -At -d deypay -c 'SELECT count(*) FROM identity.auth_policy')" = 1
if grep -q VALID_UNTIL "$env"; then exit 1; fi
cp "$env" "$saved"
journey --relogin
# A missing or corrupted screening dataset never stops startup. Only registration
# and password-reset completion are refused (503) until a valid dataset returns.
dataset="$DEYPAY_DOCKER_CONFIG/screening/passwords.sha256"
cp "$dataset" "$RUNNER_TEMP/passwords.saved"
printf 'corrupted\n' > "$dataset"
dc restart api && dc up -d --wait --wait-timeout 120
localstack health 2> "$RUNNER_TEMP/health.txt" && exit 1
grep -q 'DEGRADED' "$RUNNER_TEMP/health.txt"
journey --degraded
grep -Eq 'screening.{1,4}degraded' <<<"$(dc logs api)"
cp "$RUNNER_TEMP/passwords.saved" "$dataset"
journey --restored
localstack health
# Administrative console: gateway login, MFA key, invitation, TOTP enrollment and sign-in.
localstack admin-console
localstack admin-invite ci-admin@example.test 'CI Administrator' PLATFORM_ADMINISTRATION,READ_ONLY_AUDITOR "CI-${GITHUB_RUN_ID:-local}" > "$RUNNER_TEMP/admin-invite.txt"
NODE_EXTRA_CA_CERTS="$DEYPAY_DOCKER_CONFIG/ca.crt" node scripts/admin-journey.mjs "$(tail -n 1 "$RUNNER_TEMP/admin-invite.txt")"
dc exec -T --user 10115:10115 api sh -ec 'test -r /run/deypay/admin-DEYPAY_ADMIN_MFA_KEY_FILE && test ! -r /proc/1/environ'
dc exec -T --user 10101:10101 api sh -ec 'test ! -r /run/deypay/admin-DEYPAY_ADMIN_MFA_KEY_FILE'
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
