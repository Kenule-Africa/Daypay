#!/usr/bin/env bash
# Upgrade test: install the release production runs today (the newest main
# revision with published images), give it customers, configuration and a
# corporate revenue wallet, then upgrade it to the images just built with this
# revision's production.sh deploy, as production-ship.sh does on the host.
# Disposable stack, synthetic data, vendor names pointed at the container.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"
release=${1:-${RUNNER_TEMP:?}/release}
[[ -f $release/images.env && -f $release/images.tar.gz ]] || { echo "Expected the release image bundle" >&2; exit 1; }
: "${GH_TOKEN:?}" "${GITHUB_REPOSITORY:?}" "${GITHUB_ACTOR:?}"
work=$RUNNER_TEMP/upgrade
mkdir -p "$work"
export DEYPAY_DOCKER_CONFIG=$RUNNER_TEMP/deypay-upgrade
export DEYPAY_DOCKER_PROJECT=deypay-ci-upgrade
export INGRESS_HTTP_BIND=127.0.0.1:80
export INGRESS_HTTPS_BIND=127.0.0.1:443
export PG_CONNECTIONS=48
dc() { docker compose -p "$DEYPAY_DOCKER_PROJECT" --env-file "$DEYPAY_DOCKER_CONFIG/images.env" -f "$root/infrastructure/production/compose.yaml" "$@"; }
sql() { dc exec -T --user postgres postgres psql -X -q -v ON_ERROR_STOP=1 -At -d deypay "$@"; }
cleanup() {
    local result=$?
    if (( result != 0 )); then dc logs --tail=120 api >&2 || true; fi
    dc down --volumes || true
    git -C "$root" worktree remove --force "$work/base" 2>/dev/null || true
}
trap cleanup EXIT

# 1. The previous release: newest first-parent main revision, other than this
# one, whose push-to-main run published images and the production manifest.
head=$(git -C "$root" rev-parse HEAD)
base_rev=
for candidate in $(git -C "$root" rev-list --first-parent --max-count=20 origin/main); do
    [[ $candidate = "$head" ]] && continue
    if run=$(REVISION=$candidate bash "$root/scripts/production-release-run.sh" 2>/dev/null); then
        base_rev=$candidate; break
    fi
done
[[ $base_rev ]] || { echo "No published main release to upgrade from" >&2; exit 1; }
gh run download "$run" --name deypay-production-manifest --dir "$work/manifest"
node "$root/scripts/production-deploy.mjs" manifest --file "$work/manifest/images.env" >/dev/null
grep -q "^REVISION=$base_rev$" "$work/manifest/images.env"
echo "Upgrading from $base_rev to $(awk -F= '$1=="REVISION"{print $2}' "$release/images.env")"
git -C "$root" worktree add --quiet --detach "$work/base" "$base_rev"
printf '%s' "$GH_TOKEN" | docker login ghcr.io --username "$GITHUB_ACTOR" --password-stdin >/dev/null
while IFS='=' read -r key value; do
    case $key in DEYPAY_API_IMAGE|DEYPAY_FRONTEND_IMAGE|POSTGRES_IMAGE|NGINX_IMAGE) docker pull --quiet "$value" >/dev/null;; esac
done < "$work/manifest/images.env"

# 2. Install it with its own scripts, as production was installed.
old() { bash "$work/base/scripts/production.sh" "$@"; }
new() { bash "$root/scripts/production.sh" "$@"; }
export DEYPAY_COMPOSE_FILE=$work/base/infrastructure/production/compose.ci-sink.yaml
old init
old select "$work/manifest/images.env"
old tls bootstrap --test-ca
screening=$(mktemp -d)
node "$work/base/infrastructure/runtime/local-screening.mjs" "$screening" >/dev/null
old screening "$screening/passwords.sha256" "$(( $(date +%s) + 40 * 86400 ))"
rm -rf "$screening"
old provision
old provider-env
old auth-release ci-disposable-security ci-disposable-product ci-disposable-audit
old custody-kek init CI-DISPOSABLE-CUSTODY
old admin-key
old payments CI-DISPOSABLE-APPROVAL
legal=$(mktemp -d)
printf '%s\n' 'Disposable terms for this CI database only. Not the company terms.' > "$legal/terms.txt"
printf '%s\n' 'Disposable privacy notice for this CI database only. Not the company notice.' > "$legal/privacy.txt"
printf '%s\n' 'Disposable registration wording for this CI database only.' > "$legal/wording.txt"
old registration "$legal/terms.txt" "$legal/privacy.txt" "$legal/wording.txt" ci-1 CI-DISPOSABLE-LEGAL
rm -rf "$legal"
old set-env DEYPAY_LANES=auth,webhooks,email,provider,deposits,withdrawals,custody,admin,kyc DEPOSITS_DEPOSIT_CREDITING_ENABLED=true \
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
old up
old health

# 3. Production-like state on the previous release: a corporate revenue wallet
# under the approved configuration, and a signed-in customer.
sql -v approval_reference=CI-DISPOSABLE-APPROVAL -v revenue_wallet_id=0123456789abcdef01234567 \
    -v revenue_polygon_address=0x7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e7e -v revenue_solana_address=So11111111111111111111111111111111111111112 \
    -f - < "$work/base/infrastructure/postgres/payments-v1-configuration.psql" >/dev/null
test "$(sql -c "SELECT count(*) FROM payments.revenue_wallets WHERE external_wallet_id='0123456789abcdef01234567' AND retired_at IS NULL")" = 1
if ! grep -q 'deypay.app' /etc/hosts; then echo '127.0.0.1 deypay.app admin.deypay.app' | sudo tee -a /etc/hosts >/dev/null; fi
check() { NODE_EXTRA_CA_CERTS="$DEYPAY_DOCKER_CONFIG/ca.crt" node "$root/scripts/production-upgrade-check.mjs" "$1" "$work/customer.json"; }
test "$(sql -c "SELECT count(*) FROM payments.revenue_recipients WHERE retired_at IS NULL")" = 4
check register
# Stand in for the emailed verification link, then approve identity, as an operator would.
test "$(sql -c "UPDATE identity.users SET email_verified_at=clock_timestamp() WHERE email='ci-upgrade@example.test' RETURNING status")" = CONTACT_VERIFIED
sql -c "UPDATE identity.users SET status='KYC_APPROVED' WHERE email='ci-upgrade@example.test'" >/dev/null
check login

# Everything an upgrade must keep: configuration, the corporate wallet, the
# authentication release, keys, customers, balances and every credential file.
fingerprint() {
    sql <<'SQL'
-- Fee schedules by their baseline columns, so a column a migration adds
-- (DEC-058 network_fee_max_minor, NULL on every recorded row) is not a change.
SELECT 'fees '||md5(coalesce(string_agg(r::text, '|' ORDER BY r::text), '')) FROM payments.fee_schedules t,
    LATERAL (SELECT t.id, t.operation_type, t.asset_id, t.network_id, t.service_flat_minor, t.service_rate_bps,
        t.service_min_minor, t.service_max_minor, t.network_fee_mode, t.network_fee_fixed_minor, t.network_fee_buffer_bps,
        t.valid_from, t.valid_until, t.approval_reference, t.created_by, t.created_at, t.retired_at) r;
SELECT 'pricing '||md5(coalesce(string_agg(t::text, '|' ORDER BY t::text), '')) FROM payments.pricing_policies t;
SELECT 'lookup '||md5(coalesce(string_agg(t::text, '|' ORDER BY t::text), '')) FROM payments.account_lookup_policy t;
SELECT 'limits '||md5(coalesce(string_agg(t::text, '|' ORDER BY t::text), '')) FROM payments.withdrawal_limits t;
SELECT 'revenue-wallets '||md5(coalesce(string_agg(concat_ws(',', id, provider_id, environment, external_wallet_id, approval_reference, configured_by, configured_at, retired_at), '|' ORDER BY id), '')) FROM payments.revenue_wallets;
SELECT 'revenue-recipients '||md5(coalesce(string_agg(concat_ws(',', id, revenue_wallet_id, asset_network_id, address, approval_reference, retired_at), '|' ORDER BY id), '')) FROM payments.revenue_recipients;
SELECT 'platform-accounts '||md5(coalesce(string_agg(t::text, '|' ORDER BY t.id), '')) FROM ledger.accounts t WHERE t.owner_type = 'PLATFORM';
SELECT 'customer-balances '||md5(coalesce(string_agg(b::text, '|' ORDER BY b.account_id), '')) FROM ledger.balances b JOIN ledger.accounts a ON a.id=b.account_id WHERE a.owner_type='CUSTOMER';
SELECT 'transaction-pins '||md5(coalesce(string_agg(p.pin_hash, '|' ORDER BY p.user_id), '')) FROM identity.transaction_pins p;
SELECT 'sessions '||md5(coalesce(string_agg(s.id::text, '|' ORDER BY s.id), '')) FROM identity.sessions s;
SELECT 'platform-balances '||md5(coalesce(string_agg(b::text, '|' ORDER BY b.account_id), '')) FROM ledger.balances b JOIN ledger.accounts a ON a.id = b.account_id WHERE a.owner_type = 'PLATFORM';
SELECT 'journals '||count(*) FROM ledger.journals;
SELECT 'provider-environment '||md5(coalesce(string_agg(t::text, '|'), '')) FROM integrations.provider_environment t;
SELECT 'auth-release '||md5(coalesce(string_agg(t::text, '|' ORDER BY t.id), '')) FROM identity.auth_policy t;
SELECT 'root-keys '||md5(coalesce(string_agg(t::text, '|' ORDER BY t::text), '')) FROM custody.root_keys t;
SELECT 'customers '||md5(coalesce(string_agg(concat_ws(',', id, email, status, email_verified_at), '|' ORDER BY id), '')) FROM identity.users;
SELECT 'passwords '||md5(coalesce(string_agg(t::text, '|' ORDER BY t::text), '')) FROM identity.password_credentials t;
SELECT 'assets '||md5(coalesce(string_agg(concat_ws(',', id, symbol), '|' ORDER BY id), '')) FROM wallets.assets;
SQL
    (cd "$DEYPAY_DOCKER_CONFIG" && find runtime.env backup.key ca.crt ca.key postgres/password logins keys -type f -print0 | sort -z | xargs -0 sha256sum)
}
fingerprint > "$work/before.txt"

# 4. The upgrade, exactly as production-ship.sh runs it on the host, with the
# API stopped while the schema changes (DEYPAY_MAINTENANCE=1).
docker image load --input "$release/images.tar.gz" >/dev/null
export DEYPAY_ALLOW_LOCAL_IMAGES=yes
export DEYPAY_COMPOSE_FILE=$root/infrastructure/production/compose.ci-sink.yaml
DEYPAY_MAINTENANCE=1 new deploy "$release/images.env"
grep -qx "REVISION=$(awk -F= '$1=="REVISION"{print $2}' "$release/images.env")" "$DEYPAY_DOCKER_CONFIG/images.env"
# Production is on 202612150002; both pending releases apply in one deploy:
# DEC-056 (202612160001), then DEC-057 (202612160002), through the newest.
new schema | grep -qx 202612160001
new schema | grep -qx 202612160002
latest=$(find "$root/backend/migrations" -name '*.sql' -printf '%f\n' | sort | tail -n 1 | cut -d_ -f1)
new schema | grep -qx "$latest"
new health
test "$(sql -c "SELECT has_function_privilege('deypay_withdrawal_executor','withdrawals.claim_revenue_sync(uuid,text)','EXECUTE') AND NOT has_table_privilege('deypay_app','payments.revenue_sync','SELECT')")" = t

test "$(sql -c "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON p.pronamespace=n.oid
    WHERE n.nspname='withdrawals' AND p.proname IN ('record_revenue_wallet','record_revenue_balances','record_revenue_receipts')
      AND NOT has_function_privilege('deypay_withdrawal_executor',p.oid,'EXECUTE')")" = 3
# DEC-057: quote failures carry their reason, open quotes are indexed for
# admission, and the API role still cannot touch provider requests directly.
test "$(sql -c "SELECT count(*) FROM information_schema.columns WHERE table_schema='payments' AND table_name='provider_requests' AND column_name IN ('failure_reason','claimed_at','retry_at')")" = 3
test "$(sql -c "SELECT count(*) FROM pg_indexes WHERE schemaname='payments' AND indexname='provider_requests_open_quotes'")" = 1
test "$(sql -c "SELECT NOT has_table_privilege('deypay_app','payments.provider_requests','INSERT') AND NOT has_table_privilege('deypay_app','payments.provider_requests','UPDATE')")" = t
# The operator's quote health line (production.sh monitor) runs on the upgraded schema.
sql -f - < "$root/infrastructure/production/quote-health.psql" | grep -q '^last 15 min: [0-9]* quotes, '
sql -f - < "$root/infrastructure/production/notification-health.psql" | grep -q '^last 24 h: [0-9]* notifications'

# 5. Auth and every worker started on the new release and stay up.
sleep 20
api=$(dc ps -q api)
test "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$api")" = "true 0"
logs=$(dc logs --no-color api 2>&1 || true)
if grep -Eq 'Worker database check failed|A required process exited|Worker startup failed' <<<"$logs"; then
    echo "a process failed to start after the upgrade" >&2; exit 1
fi
test "$(sql -c "SELECT bool_and(has_function_privilege('deypay_email', f, 'EXECUTE')) FROM unnest(ARRAY[
    'integrations.dispatch_transaction_pin_reset_email(integer)',
    'integrations.claim_transaction_pin_reset_email(text,integer,integer)',
    'integrations.prepare_transaction_pin_reset_email(uuid,uuid,text,text)',
    'integrations.finish_transaction_pin_reset_email(uuid,uuid,text,bigint,uuid)']) f")" = t
test "$(sql -c "SELECT bool_and(has_function_privilege('deypay_auth', p.oid, 'EXECUTE')) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'identity' AND p.proname LIKE 'auth\_%pin%'")" = t

# 6. Nothing that had to be kept changed.
fingerprint > "$work/after.txt"
diff -u "$work/before.txt" "$work/after.txt"

# 7. The pre-upgrade customer: session kept, PIN required on every debit
# confirmation, and the reset email handed to the email worker.
check after
for _ in $(seq 1 60); do
    claimed=$(sql -c "SELECT count(*) FROM integrations.jobs WHERE job_type='TRANSACTION_PIN_RESET_EMAIL' AND attempts > 0")
    [[ $claimed -ge 1 ]] && break
    sleep 2
done
[[ $claimed -ge 1 ]] || { echo "the email worker did not take the PIN reset email" >&2; exit 1; }
test "$(sql -c "SELECT count(*) FROM identity.transaction_pins p JOIN identity.users u ON u.id = p.user_id WHERE u.email='ci-upgrade@example.test' AND p.pin_hash LIKE '\$argon2id\$%'")" = 1
echo "upgrade from $base_rev ok"
