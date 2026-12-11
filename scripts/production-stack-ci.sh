#!/usr/bin/env bash
# Disposable production-shaped stack. Uses the images just verified by
# runtime-release-ci.sh. No live provider, payment or production host.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"
release=${1:-${RUNNER_TEMP:?}/release}
[[ -f $release/images.env && -f $release/images.tar.gz ]] || { echo "Expected the release image bundle" >&2; exit 1; }
export DEYPAY_DOCKER_CONFIG=${DEYPAY_DOCKER_CONFIG:-$RUNNER_TEMP/deypay-production}
export DEYPAY_DOCKER_PROJECT=${DEYPAY_DOCKER_PROJECT:-deypay-ci-production}
export INGRESS_HTTP_BIND=127.0.0.1:80
export INGRESS_HTTPS_BIND=127.0.0.1:443
export PG_CONNECTIONS=48
prod() { bash "$root/scripts/production.sh" "$@"; }
dc() { docker compose -p "$DEYPAY_DOCKER_PROJECT" --env-file "$DEYPAY_DOCKER_CONFIG/images.env" -f "$root/infrastructure/production/compose.yaml" "$@"; }
cleanup() {
    local result=$?
    if (( result != 0 )); then dc logs --tail=80 api ingress >&2 || true; fi
    dc down --volumes || true
}
trap cleanup EXIT
docker image load --input "$release/images.tar.gz" >/dev/null
prod init
prod select "$release/images.env"
# The release bundle contains the API and frontend only. The pinned Nginx and
# PostgreSQL digests are public and are pulled here, not built on the host.
set -a
# shellcheck disable=SC1091
source "$release/images.env"
set +a
docker pull "$NGINX_IMAGE"
docker pull "$POSTGRES_IMAGE"
prod tls bootstrap --test-ca
screening=$(mktemp -d)
node "$root/infrastructure/runtime/local-screening.mjs" "$screening" >/dev/null
prod screening "$screening/passwords.sha256" "$(( $(date +%s) + 40 * 86400 ))"
if prod screening "$screening/passwords.sha256" 1000; then echo "expired screening was accepted" >&2; exit 1; fi
rm -rf "$screening"
prod provision
prod provider-env
prod auth-release ci-disposable-security ci-disposable-product ci-disposable-audit
prod custody-kek init CI-DISPOSABLE-CUSTODY
prod admin-key
prod payments CI-DISPOSABLE-APPROVAL
# Lanes that stay up without a live provider. The webhook listener exits unless
# a provider secret is configured, so it stays in its closed boundary. Email,
# KYC, chain, provider and withdrawals stay off so CI does not call Brevo,
# Didit, an RPC or OnSwitch.
prod set-env DEYPAY_LANES=core,auth,deposits,custody,admin DEPOSITS_DEPOSIT_CREDITING_ENABLED=true
if grep -q '^EMAIL_EMAIL_PROVIDER=outbox$' "$DEYPAY_DOCKER_CONFIG/runtime.env"; then echo "production must not use the local outbox" >&2; exit 1; fi
prod up
prod health
curl_args=(--silent --show-error --cacert "$DEYPAY_DOCKER_CONFIG/ca.crt")
request() { curl "${curl_args[@]}" --resolve "$1:443:127.0.0.1" -o /dev/null -w '%{http_code}' "$2"; }
test "$(request deypay.app https://deypay.app/login)" = 200
test "$(request deypay.app https://deypay.app/admin)" = 404
test "$(request deypay.app https://deypay.app/api/v1/admin/auth/session)" = 404
test "$(request deypay.app https://deypay.app/health/live)" = 404
test "$(request admin.deypay.app https://admin.deypay.app/admin/sign-in)" = 200
test "$(request admin.deypay.app https://admin.deypay.app/api/v1/admin/auth/session)" = 401
origin=$(curl "${curl_args[@]}" --resolve admin.deypay.app:443:127.0.0.1 -H 'origin: https://deypay.app' -H 'content-type: application/json' \
    --data '{}' https://admin.deypay.app/api/v1/admin/auth/sign-in)
grep -q ORIGIN_REFUSED <<<"$origin"
# Spoofed forwarding headers and payment tokens must not reach the log.
token=ci-pay-token-9f3a7c
curl "${curl_args[@]}" --resolve deypay.app:443:127.0.0.1 -H "Cookie: session=$token" -H "X-Real-IP: 203.0.113.50" \
    -o /dev/null "https://deypay.app/pay/$token?verification=$token" || true
sleep 1
logs=$(dc logs --tail=40 ingress)
grep -q '/pay/\[redacted\]' <<<"$logs"
if grep -q "$token" <<<"$logs" || grep -q '203.0.113.50' <<<"$logs"; then echo "ingress log kept a secret or a spoofed address" >&2; exit 1; fi
dc exec -T api grep -F 'set_real_ip_from 172.30.10.8/32' /run/deypay/nginx.conf >/dev/null
if dc port postgres 5432 >/dev/null 2>&1; then echo "postgres is published" >&2; exit 1; fi
keys=$(dc exec -T --user postgres postgres psql -At -d deypay -c "SELECT count(*) FROM custody.root_keys")
dc restart api
dc up -d --wait --wait-timeout 180
test "$(dc exec -T --user postgres postgres psql -At -d deypay -c "SELECT count(*) FROM custody.root_keys")" = "$keys"
prod backup
dump=$(ls -1t "$DEYPAY_DOCKER_CONFIG/backups"/deypay-*.dump.enc | head -n 1)
prod restore "$dump" deypay_restore_ci
prod keys-backup "$DEYPAY_DOCKER_CONFIG/keys/ci-keys.enc"
prod admin-bootstrap ci-admin@example.test 'CI Administrator' PLATFORM_ADMINISTRATION CI-DISPOSABLE-ADMIN > "$RUNNER_TEMP/admin-invite.txt"
grep -q '^https://admin.deypay.app/admin/invitation#' "$RUNNER_TEMP/admin-invite.txt"
if ! grep -q 'deypay.app' /etc/hosts; then echo '127.0.0.1 deypay.app admin.deypay.app' | sudo tee -a /etc/hosts >/dev/null; fi
NODE_EXTRA_CA_CERTS="$DEYPAY_DOCKER_CONFIG/ca.crt" node "$root/scripts/admin-journey.mjs" "$(grep invitation "$RUNNER_TEMP/admin-invite.txt" | tail -n 1)"
prod monitor
prod stats | tee "$release/production-resources.txt"
echo "production stack ok"
