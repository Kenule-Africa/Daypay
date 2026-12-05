#!/usr/bin/env bash
# Disposable GitHub Actions database. Exercise the workstation's actual operator commands.
set -euo pipefail
revision=$(git rev-parse HEAD)
local_stack() { bash scripts/docker-local.sh "$@"; }
dc() { docker compose -p deypay-docker --env-file secrets/docker/admin.env --env-file secrets/docker/images.env -f compose.docker.yaml "$@"; }
local_stack init
bash scripts/docker-images.sh manifest
local_stack migrate
local_stack migrate
local_stack up
origin=https://localhost:8443
status() { curl -sS --cacert secrets/docker/ca.crt -o /dev/null -w '%{http_code}' "$@"; }
test "$(status "$origin/login")" = 200
test "$(status -X POST "$origin/api/v1/auth/login")" = 503
test "$(status -X POST "$origin/api/v1/webhooks/onswitch")" = 503
test "$(status "$origin/health/ready")" = 404
test "$(status "$origin/api/v1/wallets")" = 503
# The database policy and credentials below exist only in this test.
release=$(cat /proc/sys/kernel/random/uuid)
key=$(openssl rand -hex 32)
dc exec -T -u postgres postgres psql -Xq -v ON_ERROR_STOP=1 -d deypay -v id="$release" -v key="$key" <<'SQL'
INSERT INTO identity.auth_policy(id,enabled,environment,origin,security_ref,product_ref,audit_ref,
 signing_key,allowed_states,idle_seconds,absolute_seconds,total_limit,identifier_limit,memory_kib,passes,lanes,slots,assertion_seconds)
VALUES (:'id',true,'local','https://localhost:8443','ci-test','ci-test','ci-test',
 decode(:'key','hex'),ARRAY['CONTACT_VERIFIED'],300,600,20,5,19456,2,1,1,30);
SQL
for role in core auth; do
    sed -i 's/^DEYPAY_LOGIN_MODE=off$/DEYPAY_LOGIN_MODE=enabled/' "secrets/docker/$role.env"
    echo "DEYPAY_AUTH_RELEASE=$release" >> "secrets/docker/$role.env"
done
echo "DEYPAY_AUTH_SIGNING_KEY=$key" >> secrets/docker/auth.env
echo "DEYPAY_LOGIN_ORIGIN=$origin" >> secrets/docker/core.env
local_stack up
test "$(status -X POST -H 'Origin: https://wrong.example' "$origin/api/v1/auth/login")" = 403
test "$(status "$origin/api/v1/auth/sessions")" = 401
test "$(status "$origin/api/v1/wallets")" = 401
test "$(status -X POST "$origin/api/v1/webhooks/onswitch")" = 503
cookie_headers=$(mktemp)
test "$(status -D "$cookie_headers" -X POST -H "Origin: $origin" "$origin/api/v1/auth/logout")" = 200
tr -d '\r' < "$cookie_headers" | grep -iqx 'set-cookie: __Host-deypay_session=; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=0'
dc stop auth
test "$(status -X POST "$origin/api/v1/auth/login")" = 502
test "$(status "$origin/api/v1/wallets")" = 401
local_stack up
local_stack stats
backup=$(local_stack backup)
local_stack restore "$backup"
local_stack down
local_stack up
test "$(status "$origin/api/v1/auth/sessions")" = 401
mkdir -p verified
cp secrets/docker/images.env verified/
docker save "deypay/core:$revision" "deypay/auth:$revision" "deypay/finops:$revision" "deypay/frontend:$revision" | gzip -1 > verified/images.tar.gz
