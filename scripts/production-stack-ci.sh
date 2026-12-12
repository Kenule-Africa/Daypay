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
legal=$(mktemp -d)
printf '%s\n' 'Disposable terms for this CI database only. Not the company terms.' > "$legal/terms.txt"
printf '%s\n' 'Disposable privacy notice for this CI database only. Not the company notice.' > "$legal/privacy.txt"
printf '%s\n' 'Disposable registration wording for this CI database only.' > "$legal/wording.txt"
prod registration "$legal/terms.txt" "$legal/privacy.txt" "$legal/wording.txt" ci-1 CI-DISPOSABLE-LEGAL
rm -rf "$legal"
# Start the lanes that do not need a provider, prove registration, then enable
# the rest with fixture keys. Vendor names are pointed at the container so
# those processes cannot reach Brevo, Didit or OnSwitch.
prod set-env DEYPAY_LANES=auth,deposits,custody,admin DEPOSITS_DEPOSIT_CREDITING_ENABLED=true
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
test "$(request admin.deypay.app https://admin.deypay.app/api/v1/admin/auth/session)" = 200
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
prod admin-bootstrap ci-admin@example.test 'CI Administrator' \
    'PLATFORM_ADMINISTRATION,SECURITY_OPERATIONS,COMPLIANCE_OPERATIONS,FINANCE_OPERATIONS,TREASURY_OPERATIONS,CUSTOMER_SUPPORT' \
    CI-DISPOSABLE-ADMIN > "$RUNNER_TEMP/admin-invite.txt"
grep -q '^https://admin.deypay.app/admin/invitation#' "$RUNNER_TEMP/admin-invite.txt"
if ! grep -q 'deypay.app' /etc/hosts; then echo '127.0.0.1 deypay.app admin.deypay.app' | sudo tee -a /etc/hosts >/dev/null; fi
NODE_EXTRA_CA_CERTS="$DEYPAY_DOCKER_CONFIG/ca.crt" ADMIN_JOURNEY_STATE="$RUNNER_TEMP/admin-state.json" \
    node "$root/scripts/admin-journey.mjs" "$(grep invitation "$RUNNER_TEMP/admin-invite.txt" | tail -n 1)"
node "$root/scripts/admin-browser.mjs" "$RUNNER_TEMP/admin-state.json"
rm -f "$RUNNER_TEMP/admin-state.json"
# Registration uses the published release installed above. The email lane is
# still off here, so the verification request is queued and not sent.
code=$(curl "${curl_args[@]}" --resolve deypay.app:443:127.0.0.1 -o "$RUNNER_TEMP/register.json" -w '%{http_code}' \
    -H 'content-type: application/json' --data '{"first_name":"Ci","last_name":"Customer","country_code":"NG","email":"ci-customer@example.test","phone":"+2348012345678","username":"ciregister","password":"Ci-Disposable-Register-9!","terms_version":"ci-1","privacy_version":"ci-1","accept_terms":true,"acknowledge_privacy_notice":true}' \
    https://deypay.app/api/v1/auth/register)
test "$code" = 202
dc exec -T --user postgres postgres psql -At -d deypay -c "SELECT count(*) FROM integrations.outbox_events WHERE event_type = 'EMAIL_VERIFICATION_REQUESTED'" | grep -qx 1
# Every production workload except the chain observer, with vendor names
# pointed at the container itself. The observer refuses to start until each RPC
# source proves its chain, and this disposable run has no RPC to call.
export DEYPAY_COMPOSE_FILE=$root/infrastructure/production/compose.ci-sink.yaml
prod set-env DEYPAY_LANES=auth,webhooks,email,provider,deposits,withdrawals,custody,admin,kyc \
    EMAIL_EMAIL_PROVIDER=brevo EMAIL_BREVO_API_KEY=ci-disposable-brevo-key \
    EMAIL_BREVO_SECURITY_SENDER=security@deypay.app EMAIL_BREVO_TRANSACTION_SENDER=notifications@deypay.app \
    EMAIL_BREVO_SENDER_NAME=DeyPay EMAIL_EMAIL_VERIFY_TOKEN_KEY=00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff \
    EMAIL_PASSWORD_RESET_TOKEN_KEY=ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100 \
    EMAIL_PASSWORD_RECOVERY_ENABLED=true EMAIL_EMAIL_NOTIFICATIONS_ENABLED=true EMAIL_NOTIFICATION_APP_BASE_URL=https://deypay.app \
    WEBHOOKS_ONSWITCH_ENABLED=true WEBHOOKS_ONSWITCH_ENVIRONMENT=production WEBHOOKS_ONSWITCH_SERVICE_KEY=ci-disposable-onswitch-key \
    WEBHOOKS_BREVO_WEBHOOK_TOKEN=ci-disposable-brevo-webhook-token WEBHOOKS_DIDIT_WEBHOOK_SECRET=ci-disposable-didit-hook \
    PROVIDER_ONSWITCH_ENABLED=true PROVIDER_ONSWITCH_ENVIRONMENT=production PROVIDER_ONSWITCH_SERVICE_KEY=ci-disposable-onswitch-key \
    PROVIDER_WORKER_CONCURRENCY=1 \
    WITHDRAWALS_WITHDRAWAL_EXECUTION_ENABLED=true WITHDRAWALS_ONSWITCH_ENABLED=true \
    WITHDRAWALS_ONSWITCH_ENVIRONMENT=production WITHDRAWALS_ONSWITCH_SERVICE_KEY=ci-disposable-onswitch-key \
    KYC_DIDIT_API_KEY=ci-disposable-didit-key KYC_DIDIT_WORKFLOW_ID=11111111-1111-4111-8111-111111111111 \
    KYC_DIDIT_ENVIRONMENT=production KYC_DIDIT_CALLBACK_URL=https://deypay.app/app/verification
prod up
prod health
dc exec -T --user postgres postgres psql -v ON_ERROR_STOP=1 -d deypay -f - < "$root/scripts/admin-controls-ci.psql"
# The suspension lock is exclusive against a new initiation's shared lock.
dc exec -d --user postgres postgres psql -d deypay -c "BEGIN; SELECT pg_advisory_xact_lock(admin.suspension_lock_key()); SELECT pg_sleep(8); COMMIT;"
sleep 1
if dc exec -T --user postgres postgres psql -d deypay -c "SET statement_timeout = '2s'; SELECT pg_advisory_xact_lock_shared(admin.suspension_lock_key());"; then
    echo "a new initiation was not blocked by the suspension lock" >&2
    exit 1
fi
plain=$(mktemp)
openssl cms -decrypt -binary -inform DER -in "$DEYPAY_DOCKER_CONFIG/keys/ci-keys.enc" -out "$plain" -secretkey "$(tr -d '\r\n' < "$DEYPAY_DOCKER_CONFIG/backup.key")" -secretkeyid 01
grep -q '^CUSTODY_KEK=' "$plain"
grep -q '^ADMIN_MFA_KEY=' "$plain"
grep -q '^AUTH_SIGNING_KEY=' "$plain"
rm -f "$plain"
dump=$(ls -1t "$DEYPAY_DOCKER_CONFIG/backups"/deypay-*.dump.enc | head -n 1)
python3 - "$dump" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
data = bytearray(path.read_bytes())
data[-1] ^= 0x01
path.with_name("tampered.dump.enc").write_bytes(data)
PY
if prod restore "$DEYPAY_DOCKER_CONFIG/backups/tampered.dump.enc" deypay_restore_tampered; then echo "a tampered backup was restored" >&2; exit 1; fi
cp "$DEYPAY_DOCKER_CONFIG/backup.key" "$DEYPAY_DOCKER_CONFIG/backup.key.real"
printf '%s\n' 00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff > "$DEYPAY_DOCKER_CONFIG/backup.key"
if prod restore "$dump" deypay_restore_wrongkey; then echo "a backup opened with the wrong key" >&2; exit 1; fi
mv "$DEYPAY_DOCKER_CONFIG/backup.key.real" "$DEYPAY_DOCKER_CONFIG/backup.key"
if find "$DEYPAY_DOCKER_CONFIG/backups" -name '*.dump' ! -name '*.enc' | grep -q .; then echo "a plaintext dump was left behind" >&2; exit 1; fi
prod admin-recover ci-admin@example.test CI-RECOVERY-ADMIN | grep -q '/admin/invitation#'
export DEYPAY_ALLOW_LOCAL_IMAGES=yes
flock "$DEYPAY_DOCKER_CONFIG/deploy.lock" sleep 20 &
lock=$!
sleep 1
if prod deploy "$release/images.env"; then echo "a second deployment took the lock" >&2; exit 1; fi
wait "$lock" || true
prod deploy "$release/images.env"
DEYPAY_ROLLBACK_SCHEMA_OK=yes prod rollback
prod health
# The admin journey deliberately triggered MFA replay refusals a few minutes
# ago, so the monitor must alert on them and on nothing else.
if monitor_out=$(prod monitor 2>&1); then echo "the monitor missed the MFA replay events" >&2; exit 1; fi
printf '%s\n' "$monitor_out"
grep -qx 'administrative lock or MFA replay events in the last 15 minutes' <<<"$monitor_out"
if grep -vx -e 'administrative lock or MFA replay events in the last 15 minutes' -e 'open reconciliation cases: [0-9]*' -e 'Certificate will not expire' <<<"$monitor_out" | grep -q .; then
    echo "the monitor reported an unexpected failure" >&2; exit 1
fi
prod stats | tee "$release/production-resources.txt"
echo "production stack ok"
