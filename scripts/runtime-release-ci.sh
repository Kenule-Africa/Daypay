#!/usr/bin/env bash
# Disposable Docker runner only. All identities and certificates exist for this test.
set -euo pipefail
export REVISION=$(git rev-parse HEAD)
export RELEASE_CONFIG=$(mktemp -d)
export APP_ENV=staging DEYPAY_HOST=pay.example.test HTTPS_BIND=127.0.0.1 HTTPS_PORT=18443
export WITHDRAWAL_EXECUTION_ENABLED=false CHAIN_OBSERVER_ENABLED=false
export PG_CONNECTIONS=100 PG_RESERVED_BUDGET=15 COMPOSE_PROFILES=database
compose() { docker compose -f compose.release.yaml "$@"; }
pin() {
    docker pull "$1" >&2
    docker image inspect -f '{{index .RepoDigests 0}}' "$1"
}
RUST_IMAGE=$(pin rust:bookworm)
RUNTIME_IMAGE=$(pin debian:bookworm-slim)
NODE_IMAGE=$(pin node:22-bookworm-slim)
NGINX_IMAGE=$(pin nginx:stable-alpine)
POSTGRES_IMAGE=$(pin postgres:16-bookworm)
export RUST_IMAGE RUNTIME_IMAGE NODE_IMAGE NGINX_IMAGE POSTGRES_IMAGE
cleanup() {
    docker rm -f auth-fixture webhook-fixture >/dev/null 2>&1 || true
    compose down --volumes >/dev/null || true
}
trap cleanup EXIT
for name in api auth webhooks email provider deposits withdrawals chain postgres ingress; do mkdir -p "$RELEASE_CONFIG/$name/secrets"; done
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=DeyPay disposable CI CA" \
  -addext "basicConstraints=critical,CA:TRUE" -keyout "$RELEASE_CONFIG/ca.key" -out "$RELEASE_CONFIG/ca.crt" 2>/dev/null
cert() {
    local directory="$RELEASE_CONFIG/$1/secrets"
    openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$2" -keyout "$directory/tls.key" -out "$RELEASE_CONFIG/$1.csr" 2>/dev/null
    printf 'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:%s\n' "$2" > "$RELEASE_CONFIG/$1.ext"
    openssl x509 -req -days 1 -in "$RELEASE_CONFIG/$1.csr" -CA "$RELEASE_CONFIG/ca.crt" \
      -CAkey "$RELEASE_CONFIG/ca.key" -CAcreateserial -extfile "$RELEASE_CONFIG/$1.ext" -out "$directory/tls.crt" 2>/dev/null
}
cert ingress "$DEYPAY_HOST"
cert postgres postgres
cp "$RELEASE_CONFIG/ca.crt" "$RELEASE_CONFIG/api/secrets/ca.crt"
openssl rand -hex 32 > "$RELEASE_CONFIG/postgres/secrets/bootstrap-password"
password=$(openssl rand -hex 32)
printf 'postgres://deypay_app:%s@postgres/deypay?sslrootcert=/run/secrets/ca.crt\n' "$password" > "$RELEASE_CONFIG/api/secrets/DATABASE_URL"
pguid=$(docker run --rm "$POSTGRES_IMAGE" id -u postgres)
sudo chown "$pguid" "$RELEASE_CONFIG/postgres/secrets/"{tls.key,bootstrap-password}
sudo chown 10108 "$RELEASE_CONFIG/ingress/secrets/tls.key"
sudo chown 10101 "$RELEASE_CONFIG/api/secrets/DATABASE_URL"
sudo chmod 400 "$RELEASE_CONFIG/postgres/secrets/"{tls.key,bootstrap-password} "$RELEASE_CONFIG/ingress/secrets/tls.key" "$RELEASE_CONFIG/api/secrets/DATABASE_URL"
compose --profile '*' config --quiet
sh infrastructure/runtime/build.sh
node infrastructure/runtime/verify-release.mjs
compose up -d --wait postgres
# Use the local administrative socket only inside this isolated test instance.
compose exec -T -e "TEST_ROLE_PASSWORD=$password" --user postgres postgres psql -X -v ON_ERROR_STOP=1 -d deypay <<'SQL'
\getenv password TEST_ROLE_PASSWORD
CREATE ROLE deypay_app LOGIN PASSWORD :'password';
SQL
unset password
admin() { compose exec -T --user postgres postgres psql -X -v ON_ERROR_STOP=1 -d deypay "$@"; }
for module in auth ledger wallet payments provider custody deposit withdrawal; do
    admin < "infrastructure/postgres/$module-roles.psql"
done
# SQLx migrations run transactionally. Exercise the exact files and grants on this new DB.
for migration in backend/migrations/*.sql; do admin --single-transaction -f - < "$migration" >/dev/null; done
for module in phase-two registration profile email-verification-api username-availability public-admission auth ledger wallet payments provider custody deposit withdrawal; do
    admin -f - < "infrastructure/postgres/$module-grants.psql" >/dev/null
done
compose up -d --wait --wait-timeout 120
origin="https://$DEYPAY_HOST:$HTTPS_PORT"
request() {
    curl --silent --show-error --noproxy '*' --cacert "$RELEASE_CONFIG/ca.crt" \
      --resolve "$DEYPAY_HOST:$HTTPS_PORT:127.0.0.1" "$@"
}
test "$(request -o /dev/null -w '%{http_code}' "$origin/login")" = 200
test "$(request -o /dev/null -w '%{http_code}' "$origin/health/ready")" = 404
test "$(request -o /dev/null -w '%{http_code}' "$origin/api/v1/deposits")" = 503
test "$(request -o /dev/null -w '%{http_code}' -X POST "$origin/api/v1/auth/register")" = 503
test "$(request -o /dev/null -w '%{http_code}' "$origin/api/v1/webhooks/unknown")" = 404
# Probe the release ingress with test-only upstreams on the two restricted networks.
# These fixtures only identify their listener and echo the synthetic request.
fixture='const http=require("node:http");http.createServer((req,res)=>{let body="";req.on("data",b=>body+=b);req.on("end",()=>res.end(JSON.stringify({service:process.env.NAME,path:req.url,body,proto:req.headers["x-forwarded-proto"],cookie:req.headers.cookie??null,origin:req.headers.origin}))) }).listen(8000)'
for entry in 'auth auth-edge auth-fixture' 'webhooks webhook-edge webhook-fixture'; do
    read -r name network container <<< "$entry"
    docker run -d --name "$container" --network "deypay-release_$network" --network-alias "$name" --env "NAME=$name" "$NODE_IMAGE" node -e "$fixture"
done
for path in login refresh logout forgot-password reset-password sessions sessions/00000000-0000-0000-0000-000000000001; do
    request --retry 5 --retry-all-errors --retry-delay 1 --fail -H 'X-Forwarded-Proto: http' -H 'Cookie: fixture=1' -H "Origin: $origin" "$origin/api/v1/auth/$path" |
      jq -e --arg path "/api/v1/auth/$path" --arg origin "$origin" '.service=="auth" and .proto=="https" and .cookie=="fixture=1" and .path==$path and .origin==$origin' >/dev/null
done
request --fail -H 'Cookie: fixture=1' --data-binary '{"fixture": 1}' "$origin/api/v1/webhooks/onswitch" |
    jq -e '.service=="webhooks" and .cookie==null and .body=="{\"fixture\": 1}"' >/dev/null
# Exercise the actual restricted listener and worker images against the migrated database.
docker rm -f webhook-fixture >/dev/null
admin -c "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox')"
for entry in 'webhooks 10103 deypay_provider_webhooks' 'provider 10105 deypay_provider_worker' 'deposits 10107 deypay_deposit_processor' 'withdrawals 10109 deypay_withdrawal_executor' 'chain 10110 deypay_deposit_observer'; do
    read -r name uid role <<< "$entry"
    secret=$(openssl rand -hex 32)
    compose exec -T -e "TEST_ROLE_PASSWORD=$secret" --user postgres postgres psql -X -v ON_ERROR_STOP=1 -d deypay -v login="test_$name" -v group_role="$role" <<'SQL'
\getenv password TEST_ROLE_PASSWORD
CREATE ROLE :"login" LOGIN PASSWORD :'password';
GRANT :"group_role" TO :"login";
SQL
    if [[ "$name" = chain ]]; then
        admin -c 'GRANT deypay_withdrawal_verifier TO test_chain'
    fi
    printf 'postgres://test_%s:%s@postgres/deypay?sslrootcert=/run/secrets/ca.crt\n' "$name" "$secret" > "$RELEASE_CONFIG/$name/secrets/DATABASE_URL"
    cp "$RELEASE_CONFIG/ca.crt" "$RELEASE_CONFIG/$name/secrets/ca.crt"
    if [[ "$name" = deposits ]]; then
        echo DEPOSIT_CREDITING_ENABLED=true > "$RELEASE_CONFIG/$name/settings.env"
    elif [[ "$name" = webhooks || "$name" = provider ]]; then
        printf 'ONSWITCH_ENABLED=true\nONSWITCH_ENVIRONMENT=sandbox\n' > "$RELEASE_CONFIG/$name/settings.env"
        printf '%s\n' 'disposable-test-only' > "$RELEASE_CONFIG/$name/secrets/ONSWITCH_SERVICE_KEY"
    elif [[ "$name" = withdrawals ]]; then
        echo WITHDRAWAL_EXECUTION_ENABLED=false > "$RELEASE_CONFIG/$name/settings.env"
        printf '%s\n' 'disposable-test-only' > "$RELEASE_CONFIG/$name/secrets/ONSWITCH_SERVICE_KEY"
    else
        echo CHAIN_OBSERVER_ENABLED=false > "$RELEASE_CONFIG/$name/settings.env"
        printf '%s\n' 'https://polygon.example.invalid/disposable-test' > "$RELEASE_CONFIG/$name/secrets/POLYGON_RPC_URL"
        printf '%s\n' 'https://solana.example.invalid/disposable-test' > "$RELEASE_CONFIG/$name/secrets/SOLANA_RPC_URL"
    fi
    sudo chown -R "$uid" "$RELEASE_CONFIG/$name/secrets"
    sudo chmod 400 "$RELEASE_CONFIG/$name/secrets/"*
done
unset secret
export COMPOSE_PROFILES=database,provider,deposits,withdrawals,chain
node infrastructure/runtime/verify-release.mjs
compose up -d --wait --wait-timeout 120
for network in webhooks-db webhook-edge; do
    test "$(docker network inspect "deypay-release_$network" --format '{{.Internal}}')" = true
done
# Re-resolve the real upstream immediately after replacing the marker service.
compose exec -T ingress nginx -c /tmp/nginx.conf -s reload
for attempt in {1..20}; do
    status=$(request -o /dev/null -w '%{http_code}' --data '{}' "$origin/api/v1/webhooks/onswitch")
    [[ "$status" = 401 ]] && break
    sleep 1
done
test "$status" = 401
compose exec -T api sh -ec 'test "$(id -u)" = 10101 && test ! -e /run/secrets/ONSWITCH_SERVICE_KEY && test ! -e /usr/local/bin/deypay-custody-signer'
compose exec -T frontend sh -ec 'test "$(id -u)" = 10106 && test ! -e /run/secrets/DATABASE_URL'
compose stop postgres
if compose exec -T api /usr/local/bin/probe.sh; then echo 'Readiness survived database outage' >&2; exit 1; fi
# Replace only the stopped container, retain its volume and wait for PostgreSQL
# before asking Compose to recheck the dependent services.
compose up -d --no-deps --force-recreate --wait --wait-timeout 90 postgres
compose up -d --wait --wait-timeout 90
