#!/usr/bin/env bash
# Builds the three Render images (backend/deploy/core.Dockerfile and
# finops.Dockerfile) at the exact revision and runs them the way Render does:
# configuration from environment variables only, the platform PORT, hosted
# (staging) TLS verification, and a PostgreSQL 16 with migrations, grants and
# one restricted login per workload. Everything runs on an internal Docker
# network, so no process can reach a real provider. Disposable values only.
# No -E: ERR fires only for a failed top-level step, never for the expected
# failures that the helpers below examine.
set -euo pipefail
log=$(mktemp)
exec > >(tee -a "$log") 2>&1
phase=setup
# A failure is published as an annotation naming the failed step (its source
# text, never expanded values) with the end of its output.
report() {
    local tail step
    sleep 1  # let tee write the failing step's own output first
    step=$(printf '%s\n' "$2" | sed -e 's/%/%25/g' | sed -e ':a;N;$!ba;s/\n/%0A/g')
    tail=$(tail -n 30 "$log" | sed -e 's/%/%25/g' | sed -e ':a;N;$!ba;s/\n/%0A/g')
    echo "::error title=render runtime: $phase failed at line $1::$step%0A$tail"
}
trap 'report "$LINENO" "$BASH_COMMAND"' ERR
pin() {
    docker pull -q "$1" >&2
    docker image inspect -f '{{index .RepoDigests 0}}' "$1"
}

REVISION=$(git rev-parse HEAD)
phase=pull
RUST_IMAGE=$(pin rust:bookworm)
RUNTIME_IMAGE=$(pin debian:bookworm-slim)
POSTGRES_IMAGE=$(pin postgres:16-bookworm)
core="deypay/core:$REVISION"
finops="deypay/finops:$REVISION"
network=deypay-render-ci
work=$(mktemp -d)
cleanup() {
    docker rm -f core auth finops finops-drain finops-provider postgres >/dev/null 2>&1 || true
    docker network rm "$network" >/dev/null 2>&1 || true
    sudo rm -rf "$work"
}
trap cleanup EXIT

phase=build
git archive --output="$work/source.tar" "$REVISION" backend
mkdir "$work/src" && tar -xf "$work/source.tar" -C "$work/src"
for name in core auth finops; do
    image="deypay/$name:$REVISION"
    docker build --progress=plain -f "$work/src/backend/deploy/$name.Dockerfile" --build-arg REVISION="$REVISION" \
        --build-arg RUST_IMAGE="$RUST_IMAGE" --build-arg RUNTIME_IMAGE="$RUNTIME_IMAGE" -t "$image" "$work/src/backend"
    test "$(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image")" = "$REVISION"
done

phase=image-contents
# The core holds one executable and never runs as root; finops holds the
# worker, the signer and the supervisor, and nothing public.
docker run --rm --entrypoint sh "$core" -ec '
    test "$(id -u):$(id -g)" = 10101:10101
    test -x /usr/local/bin/deypay-core
    for other in deypay-api deypay-auth deypay-provider-webhooks deypay-worker deypay-custody-signer finops-supervisor.sh; do
        test ! -e "/usr/local/bin/$other"
    done'
docker run --rm --entrypoint sh "$finops" -ec '
    test "$(id -u)" = 0
    command -v setpriv
    test -x /usr/local/bin/deypay-worker && test -x /usr/local/bin/deypay-custody-signer
    for other in deypay-core deypay-api deypay-auth deypay-provider-webhooks; do
        test ! -e "/usr/local/bin/$other"
    done'

docker run --rm --entrypoint sh "deypay/auth:$REVISION" -ec '
    test "$(id -u):$(id -g)" = 10102:10102
    test -x /usr/local/bin/deypay-auth
    for other in deypay-core deypay-worker deypay-custody-signer; do test ! -e "/usr/local/bin/$other"; done'

phase=database
docker network create --internal "$network" >/dev/null
mkdir -p "$work/pg" "$work/certs"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=DeyPay disposable CI CA" \
    -addext "basicConstraints=critical,CA:TRUE" -keyout "$work/ca.key" -out "$work/certs/ca.crt" 2>/dev/null
openssl req -new -newkey rsa:2048 -nodes -subj "/CN=postgres" -keyout "$work/pg/tls.key" -out "$work/pg.csr" 2>/dev/null
printf 'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:postgres\n' > "$work/pg.ext"
openssl x509 -req -days 1 -in "$work/pg.csr" -CA "$work/certs/ca.crt" -CAkey "$work/ca.key" -CAcreateserial \
    -extfile "$work/pg.ext" -out "$work/pg/tls.crt" 2>/dev/null
cp infrastructure/runtime/pg_hba.conf "$work/pg/pg_hba.conf"
pguid=$(docker run --rm "$POSTGRES_IMAGE" id -u postgres)
sudo chown "$pguid" "$work/pg/tls.key" && sudo chmod 400 "$work/pg/tls.key"
chmod 755 "$work/certs" && chmod 644 "$work/certs/ca.crt"
docker run -d --name postgres --network "$network" -e POSTGRES_DB=deypay -e POSTGRES_PASSWORD="$(openssl rand -hex 24)" \
    -e POSTGRES_INITDB_ARGS="--auth-local=peer --auth-host=scram-sha-256" -v "$work/pg:/run/secrets:ro" "$POSTGRES_IMAGE" \
    postgres -c ssl=on -c ssl_cert_file=/run/secrets/tls.crt -c ssl_key_file=/run/secrets/tls.key \
    -c hba_file=/run/secrets/pg_hba.conf >/dev/null
for _ in $(seq 60); do
    docker exec postgres pg_isready -q -h 127.0.0.1 -U postgres -d deypay 2>/dev/null && break
    sleep 1
done
admin() { docker exec -i -u postgres postgres psql -X -q -v ON_ERROR_STOP=1 -d deypay "$@"; }
# One login per workload; prints its verified-TLS URL.
login() {
    local secret
    secret=$(openssl rand -hex 24)
    docker exec -i -e TEST_ROLE_PASSWORD="$secret" -u postgres postgres psql -X -q -v ON_ERROR_STOP=1 -d deypay \
        -v login="$1" -v group_role="${2:-}" >/dev/null <<'SQL'
\getenv password TEST_ROLE_PASSWORD
CREATE ROLE :"login" LOGIN PASSWORD :'password';
SELECT :'group_role' <> '' AS grant_role \gset
\if :grant_role
GRANT :"group_role" TO :"login";
\endif
SQL
    printf 'postgres://%s:%s@postgres/deypay?sslrootcert=/certs/ca.crt' "$1" "$secret"
}
app_url=$(login deypay_app)
for module in auth ledger wallet payments provider custody deposit withdrawal; do
    admin < "infrastructure/postgres/$module-roles.psql" >/dev/null
done
for migration in backend/migrations/*.sql; do admin --single-transaction -f - < "$migration" >/dev/null; done
for module in phase-two registration profile email-verification-api username-availability public-admission auth ledger wallet payments provider custody deposit withdrawal; do
    admin -f - < "infrastructure/postgres/$module-grants.psql" >/dev/null
done
admin -c "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox')"
webhooks_url=$(login test_webhooks deypay_provider_webhooks)
provider_url=$(login test_provider deypay_provider_worker)
custody_url=$(login test_custody deypay_custody_signer)
deposits_url=$(login test_deposits deypay_deposit_processor)
withdrawals_url=$(login test_withdrawals deypay_withdrawal_executor)

# HTTP from inside the internal network; prints the status code (000 when unreachable).
cat > "$work/http.sh" <<'EOF'
host=${4:-core}
exec 3<>/dev/tcp/$host/10000 2>/dev/null || { echo 000; exit 0; }
body='{}'
headers="Host: core\r\nContent-Type: application/json\r\nContent-Length: ${#body}\r\n"
[[ -n "${3:-}" ]] && headers+="Origin: $3\r\n"
printf "%s %s HTTP/1.0\r\n${headers}\r\n%s" "$1" "$2" "$body" >&3
IFS=' ' read -r _ status _ <&3 || status=000
echo "${status:-000}"
EOF
http() { docker run --rm --network "$network" -v "$work/http.sh:/http.sh:ro" "$RUNTIME_IMAGE" bash /http.sh "$@"; }
expect() {
    local want=$1 got
    shift
    got=$(http "$@")
    [[ "$got" == "$want" ]] || { echo "$* returned $got, expected $want"; return 1; }
}
eventually() {
    local want=$1
    shift
    for _ in $(seq 60); do
        [[ "$(http "$@")" == "$want" ]] && return 0
        sleep 1
    done
    echo "$* never returned $want"
    return 1
}
# `set -e` ignores negated commands, so denials are checked explicitly.
never() {
    if "$@" >/dev/null 2>&1; then
        echo "unexpectedly allowed: $*"
        return 1
    fi
}
# Saves a container's log once and searches the file (no SIGPIPE under pipefail).
logged() {
    docker logs "$1" > "$work/$1.log" 2>&1
    grep -qF -- "$2" "$work/$1.log"
}
# A one-shot container that must refuse to start with the given message.
refused() {
    local message=$1 output code
    shift
    set +e
    output=$(timeout 120 docker run --rm --network "$network" -v "$work/certs:/certs:ro" "$@" 2>&1)
    code=$?
    set -e
    if [[ $code == 0 || $code == 124 ]] || ! grep -qF -- "$message" <<< "$output"; then
        echo "expected refusal \"$message\", exit $code:"
        tail -n 15 <<< "$output"
        return 1
    fi
}
# Sets "args" to -e flags for the named NAME=value array with the given
# overrides. An override replaces its name rather than adding a second -e for
# it, so no check depends on how a repeated name is resolved.
compose() {
    local -n vars=$1
    shift
    local -A seen=()
    local item
    args=()
    for item in "$@" "${vars[@]}"; do
        [[ -v "seen[${item%%=*}]" ]] && continue
        seen[${item%%=*}]=1
        args+=(-e "$item")
    done
}

phase=core-startup
core_vars=(APP_ENV=staging PORT=10000 LOG_LEVEL=info SHUTDOWN_GRACE_SECONDS=20
    DATABASE_URL="$app_url")
compose core_vars
docker run -d --name core --network "$network" -v "$work/certs:/certs:ro" "${args[@]}" "$core" >/dev/null
eventually 200 GET /health/ready
# `docker top` requires the PID column in its ps output.
test "$(docker top core -eo pid,uid | awk 'NR > 1 { print $2 }' | sort -u)" = 10101

phase=core-routing
expect 200 GET /health/live
# Unsigned provider deliveries are refused before anything is recorded.
expect 404 POST /api/v1/webhooks/onswitch
expect 404 POST /api/v1/webhooks/unknown
# Login is not enabled in this run: credential and customer routes stay closed.
expect 503 POST /api/v1/auth/login https://pay.example.test
expect 503 GET /api/v1/deposits
expect 503 POST /api/v1/auth/register https://pay.example.test

phase=core-outage
docker stop postgres >/dev/null
eventually 503 GET /health/ready
expect 200 GET /health/live
docker start postgres >/dev/null
eventually 200 GET /health/ready

phase=core-refusals
# Financial operations never start in the public core.
compose core_vars CUSTODY_KEK_BASE64=a2VrCg==
refused "refused by the public core" "${args[@]}" "$core"
compose core_vars WITHDRAWALS_DATABASE_URL="$withdrawals_url"
refused "refused by the public core" "${args[@]}" "$core"
compose core_vars WITHDRAWAL_EXECUTION_ENABLED=true
refused "Financial activation runs only" "${args[@]}" "$core"
compose core_vars DEPOSIT_CREDITING_ENABLED=true
refused "Financial activation runs only" "${args[@]}" "$core"
for key in ONSWITCH_SERVICE_KEY DEYPAY_AUTH_SIGNING_KEY DEYPAY_AUTH_SIGNING_KEY_FILE WEBHOOKS_DATABASE_URL PROVIDER_DATABASE_URL; do
    compose core_vars "$key=disposable-test-only"
    refused "refused by the public core" "${args[@]}" "$core"
done
compose core_vars DATABASE_URL="$deposits_url"
refused "Restricted application database login unavailable" "${args[@]}" "$core"

# Run a real verifier with a disposable test release on the isolated CI database.
auth_password=$(openssl rand -hex 32)
auth_key=$(openssl rand -hex 32)
release=$(cat /proc/sys/kernel/random/uuid)
admin -v pw="$auth_password" -v key="$auth_key" -v release="$release" <<'SQL'
ALTER ROLE deypay_auth LOGIN PASSWORD :'pw';
INSERT INTO identity.auth_policy(id,enabled,environment,origin,security_ref,product_ref,audit_ref,
 signing_key,allowed_states,idle_seconds,absolute_seconds,total_limit,identifier_limit,memory_kib,passes,lanes,slots,assertion_seconds)
VALUES (:'release',true,'staging','https://pay.example.test','ci-test','ci-test','ci-test',
 decode(:'key','hex'),ARRAY['CONTACT_VERIFIED'],300,600,20,5,19456,2,1,1,30);
SQL
docker run -d --name auth --network "$network" -v "$work/certs:/certs:ro" -e APP_ENV=staging -e PORT=10000 \
    -e DATABASE_URL="postgres://deypay_auth:$auth_password@postgres/deypay?sslrootcert=/certs/ca.crt" \
    -e DEYPAY_LOGIN_MODE=enabled -e DEYPAY_AUTH_RELEASE="$release" -e DEYPAY_AUTH_SIGNING_KEY="$auth_key" \
    "deypay/auth:$REVISION" >/dev/null
eventually 200 GET /health/ready "" auth
expect 403 POST /api/v1/auth/login https://wrong.example auth
expect 404 GET /api/v1/wallets "" auth
expect 404 POST /api/v1/webhooks/onswitch "" auth
docker stop -t 40 auth >/dev/null
test "$(docker inspect -f '{{.State.ExitCode}}' auth)" = 0

phase=core-drain
docker stop -t 40 core >/dev/null
test "$(docker inspect -f '{{.State.ExitCode}}' core)" = 0
logged core '"DeyPay core stopped"'

phase=finops-startup
kek=$(printf '# disposable CI value\nkek-ci=%s\n' "$(openssl rand -hex 32)" | base64 -w0)
finops_vars=(APP_ENV=staging LOG_LEVEL=info SHUTDOWN_GRACE_SECONDS=20 FINOPS_PROCESSES=custody,deposits
    CUSTODY_DATABASE_URL="$custody_url" CUSTODY_KEY_PROTECTOR=SOFTWARE_KEK_AES256GCM
    CUSTODY_KEK_BASE64="$kek" CUSTODY_PROVISIONING_ENABLED=false CUSTODY_POLL_SECONDS=5
    DEPOSITS_DATABASE_URL="$deposits_url" DEPOSIT_CREDITING_ENABLED=true
    ONSWITCH_SERVICE_KEY=disposable-test-only)
start_finops() {
    compose finops_vars
    docker run -d --name "$1" --network "$network" -v "$work/certs:/certs:ro" "${args[@]}" "$finops" >/dev/null
}
# "uid pid executable" for each financial process inside a container.
processes() {
    docker exec "$1" bash -c 'for p in /proc/[0-9]*; do
        exe=$(tr "\0" "\n" < "$p/cmdline" 2>/dev/null | head -n 1)
        [[ $exe == /usr/local/bin/deypay-* ]] && echo "$(stat -c %u "$p") ${p#/proc/} $exe"
    done; true'
}
pid_of() { processes "$1" | awk -v exe="/usr/local/bin/$2" '$3 == exe { print $2 }'; }
running() {
    for _ in $(seq 60); do
        if [[ -n "$(pid_of "$1" deypay-custody-signer)" && -n "$(pid_of "$1" deypay-worker)" ]]; then return 0; fi
        sleep 1
    done
    docker logs "$1" | tail -n 20
    return 1
}
start_finops finops
running finops
sleep 8
test "$(docker inspect -f '{{.State.Running}}' finops)" = true
test "$(processes finops | awk '$3 ~ /custody-signer$/ { print $1 }')" = 10111
test "$(processes finops | awk '$3 ~ /deypay-worker$/ { print $1 }')" = 10107

phase=finops-isolation
custody=$(pid_of finops deypay-custody-signer)
deposits=$(pid_of finops deypay-worker)
test "$(docker exec finops stat -c '%a %u' /run/deypay/custody/kek)" = "400 10111"
test "$(docker exec finops stat -c '%a %u' /run/deypay/custody)" = "700 10111"
# Another identity cannot read the KEK, another process's environment or the supervisor's.
never docker exec -u 10107:10107 finops cat /run/deypay/custody/kek
never docker exec -u 10107:10107 finops cat "/proc/$custody/environ"
never docker exec -u 10111:10111 finops cat "/proc/$deposits/environ"
never docker exec -u 10111:10111 finops cat /proc/1/environ
# Each process received only its own names. Without CAP_SYS_PTRACE, only the
# owning identity can read a process's environment.
docker exec -u 10111:10111 finops sh -c "tr '\0' '\n' < /proc/$custody/environ" > "$work/custody.env"
docker exec -u 10107:10107 finops sh -c "tr '\0' '\n' < /proc/$deposits/environ" > "$work/deposits.env"
grep -qx 'CUSTODY_KEK_FILE=/run/deypay/custody/kek' "$work/custody.env"
grep -q '^DATABASE_URL=postgres://test_custody:' "$work/custody.env"
never grep -Eq '^(CUSTODY_KEK_BASE64|CUSTODY_DATABASE_URL|DEPOSITS_DATABASE_URL|ONSWITCH_SERVICE_KEY)=' "$work/custody.env"
grep -qx 'WORKER_MODE=deposits' "$work/deposits.env"
grep -q '^DATABASE_URL=postgres://test_deposits:' "$work/deposits.env"
never grep -Eq '^(CUSTODY_|ONSWITCH_)' "$work/deposits.env"
# The kernel ends the Groups line with a space even when there are none.
for pid in "$custody" "$deposits"; do
    docker exec finops grep -E '^(NoNewPrivs|CapEff|Groups):' "/proc/$pid/status" > "$work/status"
    grep -qx $'NoNewPrivs:\t1' "$work/status" &&
        grep -qx $'CapEff:\t0000000000000000' "$work/status" &&
        grep -Eqx $'Groups:[\t ]*' "$work/status" ||
        { echo "process $pid kept privileges:"; cat -A "$work/status"; false; }
done

phase=finops-failure
# One process failing stops the container, so the platform restarts all of it.
# The slim image has no kill binary; use the shell builtin.
docker exec finops bash -c "kill -KILL $deposits"
code=$(timeout 60 docker wait finops)
test "$code" != 0
logged finops 'deposits exited unexpectedly'

phase=finops-drain
start_finops finops-drain
running finops-drain
# Stop only after both processes have passed their checks and installed their
# shutdown handlers; a TERM before that ends a process by default (143).
for _ in $(seq 60); do
    logged finops-drain 'custody signer configuration accepted' && logged finops-drain 'job handlers active' && break
    sleep 1
done
sleep 2
docker stop -t 40 finops-drain >/dev/null
code=$(docker inspect -f '{{.State.ExitCode}}' finops-drain)
[[ $code == 0 ]] || { echo "finops-drain exited $code:"; docker logs finops-drain 2>&1 | tail -n 20; false; }
logged finops-drain 'Every financial process drained'

phase=finops-provider
docker run -d --name finops-provider --network "$network" -v "$work/certs:/certs:ro" \
    -e APP_ENV=staging -e FINOPS_PROCESSES=provider -e PROVIDER_DATABASE_URL="$provider_url" \
    -e ONSWITCH_ENVIRONMENT=sandbox -e ONSWITCH_ENABLED=true -e ONSWITCH_SERVICE_KEY=disposable-test-only "$finops" >/dev/null
for _ in $(seq 60); do logged finops-provider 'job handlers active' && break; sleep 1; done
logged finops-provider 'job handlers active'
test "$(processes finops-provider | awk '$3 ~ /deypay-worker$/ {print $1}')" = 10105
docker stop -t 90 finops-provider >/dev/null
test "$(docker inspect -f '{{.State.ExitCode}}' finops-provider)" = 0

phase=finops-refusals
signer_vars=(APP_ENV=staging CUSTODY_DATABASE_URL="$custody_url" CUSTODY_KEY_PROTECTOR=SOFTWARE_KEK_AES256GCM CUSTODY_KEK_BASE64="$kek")
compose signer_vars
refused "FINOPS_PROCESSES must name" "${args[@]}" "$finops"
compose signer_vars FINOPS_PROCESSES=custody,api
refused "FINOPS_PROCESSES names an unknown process" "${args[@]}" "$finops"
compose signer_vars FINOPS_PROCESSES=custody
refused "must start as root" --user 10111 "${args[@]}" "$finops"
compose signer_vars FINOPS_PROCESSES=custody DATABASE_URL="$custody_url"
refused "does not belong" "${args[@]}" "$finops"
compose signer_vars FINOPS_PROCESSES=custody WEBHOOKS_DATABASE_URL="$webhooks_url"
refused "does not belong" "${args[@]}" "$finops"
printf 'kek-file=%s\n' "$(openssl rand -hex 32)" > "$work/secret-file"
compose signer_vars FINOPS_PROCESSES=custody
refused "Secret files are refused" "${args[@]}" -v "$work/secret-file:/etc/secrets/custody-kek:ro" "$finops"
compose signer_vars FINOPS_PROCESSES=custody DEPOSITS_DATABASE_URL="$deposits_url"
refused "is set but deposits is not in FINOPS_PROCESSES" "${args[@]}" "$finops"
compose signer_vars FINOPS_PROCESSES=custody,deposits DEPOSITS_DATABASE_URL="$custody_url"
refused "own database login" "${args[@]}" "$finops"
refused "not valid base64" -e APP_ENV=staging -e FINOPS_PROCESSES=custody -e CUSTODY_DATABASE_URL="$custody_url" -e CUSTODY_KEK_BASE64='%%%' "$finops"
# A listed process without its activation flag fails closed and takes the deployment down.
refused "withdrawals exited unexpectedly" -e APP_ENV=staging -e FINOPS_PROCESSES=withdrawals \
    -e WITHDRAWALS_DATABASE_URL="$withdrawals_url" -e WITHDRAWAL_EXECUTION_ENABLED=false "$finops"
# The custody signer refuses a login that is not its own.
compose signer_vars FINOPS_PROCESSES=custody CUSTODY_DATABASE_URL="$deposits_url"
refused "custody exited unexpectedly" "${args[@]}" "$finops"

phase=logs
# No disposable secret ever reaches a log.
for container in core auth finops finops-drain; do
    docker logs "$container" > "$work/$container.log" 2>&1
    for secret in "${app_url#*:*:}" "${webhooks_url#*:*:}" "${provider_url#*:*:}" "${custody_url#*:*:}" \
        "${deposits_url#*:*:}" "$kek" "$auth_key" "$auth_password" disposable-test-only; do
        never grep -qF -- "${secret%%@*}" "$work/$container.log"
    done
done
echo "Render runtime checks passed for $REVISION"
