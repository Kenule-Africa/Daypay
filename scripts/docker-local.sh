#!/usr/bin/env bash
# Private Docker Desktop / local Engine stack. Invoke from Git Bash or bash.
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"
config=${DEYPAY_DOCKER_CONFIG:-"$HOME/.deypay/docker"}
project=${DEYPAY_DOCKER_PROJECT:-deypay-docker}
[[ $project =~ ^[a-z][a-z0-9_-]*$ ]] || { echo "Invalid Compose project name" >&2; exit 2; }
hostpath() { if command -v cygpath >/dev/null; then cygpath -am "$1"; else realpath "$1"; fi; }
# Git Bash otherwise rewrites certificate subjects and paths inside Linux containers.
export MSYS2_ARG_CONV_EXCL='*'
fail() { echo "$*" >&2; exit 1; }
require_local_engine() {
    local endpoint=${DOCKER_HOST:-}
    if [[ ! $endpoint ]]; then endpoint=$(docker context inspect "$(docker context show)" --format '{{.Endpoints.docker.Host}}'); fi
    case "$endpoint" in unix://*|npipe://*) ;; *) fail "Select the local Docker Desktop or Unix socket context";; esac
}
compose() {
    docker compose -p "$project" --env-file "$(hostpath "$config/images.env")" -f "$(hostpath "$root/compose.yaml")" "$@"
}
# Native Windows OpenSSL writes CRLF. Store a single hexadecimal password
# without a platform-specific line ending for PostgreSQL and DSN consumers.
new_password() { openssl rand -hex 32 | tr -d '\r\n'; }
cert() {
    local dir=$1 name=$2 san=$3
    openssl req -new -newkey rsa:3072 -nodes -subj "/CN=$name" -keyout "$dir/tls.key" -out "$dir/server.csr" 2>/dev/null
    printf 'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=%s\n' "$san" > "$dir/server.ext"
    openssl x509 -req -days 365 -sha256 -in "$dir/server.csr" -CA "$config/ca.crt" \
        -CAkey "$config/ca.key" -CAcreateserial -extfile "$dir/server.ext" -out "$dir/tls.crt" 2>/dev/null
    rm -f "$dir/server.csr" "$dir/server.ext"
}
init() {
    if [[ -d $config ]]; then
        [[ -f $config/runtime.env && -f $config/ca.crt && -f $config/postgres/password && -f $config/ingress/tls.key ]] \
            || fail "Existing config directory is incomplete. Preserve it and choose a new DEYPAY_DOCKER_CONFIG."
        echo "Using existing Docker configuration."; return
    fi
    local destination; destination=$(hostpath "$(dirname "$config")" 2>/dev/null || true)
    mkdir -p "$(dirname "$config")"
    destination=$(hostpath "$(dirname "$config")")/$(basename "$config")
    case "$destination/" in "$(hostpath "$root")/"*) fail "Store Docker credentials outside the checkout";; esac
    if command -v cygpath >/dev/null; then
        # NTFS enforces Windows ACLs. Limit inheritance before writing any keys.
        local sid
        sid=$("$SYSTEMROOT/System32/whoami.exe" /user /fo csv /nh | cut -d '"' -f 4)
        [[ $sid =~ ^S-[0-9-]+$ ]] || fail "Cannot resolve the current Windows account SID"
        mkdir "$config"
        icacls.exe "$(hostpath "$config")" /inheritance:r /grant:r "*$sid:(OI)(CI)F" >/dev/null
        mkdir "$config/postgres" "$config/logins" "$config/ingress" "$config/screening"
    else
        mkdir -m 0700 "$config"
        mkdir -m 0700 "$config/postgres" "$config/logins"
        mkdir -m 0755 "$config/ingress" "$config/screening"
    fi
    openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 730 -subj "/CN=DeyPay local CA" \
        -addext "basicConstraints=critical,CA:TRUE" -keyout "$config/ca.key" -out "$config/ca.crt" 2>/dev/null
    cert "$config/postgres" postgres DNS:postgres
    cert "$config/ingress" localhost DNS:localhost,IP:127.0.0.1
    cp "$config/ca.crt" "$config/postgres/ca.crt"
    # The parent is private. In the containers only the intended leaves are mounted.
    if ! command -v cygpath >/dev/null; then
        chmod 0444 "$config/ca.crt" "$config/ingress/tls.crt" "$config/ingress/tls.key"
    fi
    new_password > "$config/postgres/password"
    new_password > "$config/logins/core"
    printf 'APP_ENV=local\nDEYPAY_LANES=\nCORE_DATABASE_URL=postgresql://deypay_app:%s@postgres/deypay?sslmode=verify-full&sslrootcert=/opt/deypay/ca.crt\nCORE_DB_MAX_CONNECTIONS=3\n' \
        "$(cat "$config/logins/core")" > "$config/runtime.env"
    echo "Created private Docker configuration in $config"
}
manifest() {
    local file=$1 key value; declare -A found=()
    [[ -f $file ]] || fail "Expected a release images.env from GitHub Actions"
    while IFS='=' read -r key value || [[ -n $key ]]; do
        value=${value%$'\r'}
        [[ ! ${found[$key]+x} ]] || fail "Duplicate release field"
        case "$key" in
            REVISION) [[ $value =~ ^[0-9a-f]{40}$ ]] || fail "Invalid release revision";;
            API_ID|FRONTEND_ID|API_MANIFEST_ID|FRONTEND_MANIFEST_ID) [[ $value =~ ^sha256:[0-9a-f]{64}$ ]] || fail "Invalid image ID";;
            NGINX_IMAGE|POSTGRES_IMAGE) [[ $value =~ ^(docker\.io/library/)?(postgres|nginx)@sha256:[0-9a-f]{64}$ ]] || fail "Invalid base image digest";;
            DEYPAY_API_IMAGE|DEYPAY_FRONTEND_IMAGE)
                [[ $value =~ ^(ghcr\.io/kenule-africa/deypay-(api|frontend)@sha256:[0-9a-f]{64}|deypay/deypay-(api|frontend):[0-9a-f]{40})$ ]] || fail "Invalid application image reference";;
            *) fail "Unknown release field";;
        esac
        found[$key]=1
        export "$key=$value"
    done < "$file"
    [[ ${#found[@]} = 9 ]] || fail "Incomplete release manifest"
    [[ $DEYPAY_API_IMAGE == */deypay-api[@:]* && $DEYPAY_FRONTEND_IMAGE == */deypay-frontend[@:]* \
        && $NGINX_IMAGE == *nginx@* && $POSTGRES_IMAGE == *postgres@* ]] || fail "Release component mismatch"
}
verify_image() {
    local result
    result=$(docker image inspect --format '{{.Id}} {{index .Config.Labels "org.opencontainers.image.revision"}} {{.Os}}/{{.Architecture}}' "$1")
    [[ $result = "$2 $REVISION linux/amd64" || $result = "$3 $REVISION linux/amd64" ]] || fail "Image content, platform or revision mismatch"
}
select_release() {
    local file=$1 dir
    dir=$(dirname "$file")
    manifest "$file"
    if [[ $DEYPAY_API_IMAGE == ghcr.io/* ]]; then
        docker pull "$DEYPAY_API_IMAGE"; docker pull "$DEYPAY_FRONTEND_IMAGE"
    elif [[ -f $dir/images.tar.gz ]]; then
        docker image load --input "$(hostpath "$dir/images.tar.gz")"
    fi
    verify_image "$DEYPAY_API_IMAGE" "$API_ID" "$API_MANIFEST_ID"
    verify_image "$DEYPAY_FRONTEND_IMAGE" "$FRONTEND_ID" "$FRONTEND_MANIFEST_ID"
    docker pull "$POSTGRES_IMAGE"; docker pull "$NGINX_IMAGE"
    local tmp; tmp=$(mktemp "$config/.images.XXXXXX")
    cp "$file" "$tmp"; mv -f "$tmp" "$config/images.env"
    echo "Selected $REVISION."
}
pg() {
    # Authenticate even administrative retries against the volume's current password.
    compose exec -T postgres sh -ec '
        export PGHOST=postgres PGDATABASE=deypay PGUSER=postgres PGSSLMODE=verify-full PGSSLROOTCERT=/bootstrap/ca.crt
        PGPASSWORD=$(tr -d "\r\n" < /bootstrap/password); export PGPASSWORD
        exec "$@"
    ' postgres-admin "$@"
}
admin() { pg psql -X -q --set=ON_ERROR_STOP=1 "$@"; }
bootstrap() {
    {
        printf '\\set app_password %s\n' "$(cat "$config/logins/core")"
        cat <<'SQL'
BEGIN;
SET LOCAL password_encryption='scram-sha-256';
SELECT 'CREATE ROLE deypay_app LOGIN PASSWORD ' || quote_literal(:'app_password')
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname='deypay_app') \gexec
REVOKE ALL ON DATABASE deypay FROM PUBLIC;
GRANT CONNECT ON DATABASE deypay TO deypay_app;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO deypay_app;
COMMIT;
SQL
    } | admin
}
migrate() {
    compose up -d --wait --wait-timeout 90 postgres
    # Do not install over another volume's identities or change an existing password.
    bootstrap
    local module network
    for module in auth ledger wallet payments provider custody deposit withdrawal; do
        admin < "infrastructure/postgres/$module-roles.psql"
    done
    network=$(docker network ls -q --filter "label=com.docker.compose.project=$project" --filter "label=com.docker.compose.network=database")
    [[ $network =~ ^[0-9a-f]+$ ]] || fail "Cannot identify this Compose project's private database network"
    printf 'postgresql://postgres:%s@postgres/deypay?sslmode=verify-full&sslrootcert=/opt/deypay/ca.crt\n' "$(tr -d '\r\n' < "$config/postgres/password")" |
        docker run --rm -i --read-only --cap-drop ALL --security-opt no-new-privileges --user 10120:10120 \
            --network "$network" --mount "type=bind,source=$(hostpath "$config/ca.crt"),target=/opt/deypay/ca.crt,readonly" \
            --entrypoint /usr/local/bin/deypay-migrate "$DEYPAY_API_IMAGE"
    for module in phase-two registration profile email-verification-api username-availability public-admission auth ledger wallet payments provider custody deposit withdrawal; do
        admin < "infrastructure/postgres/$module-grants.psql"
    done
    admin < infrastructure/postgres/stablecoin-registry.psql
    echo "Database roles, verified migration history, grants and registry installed."
}
lane_db() {
    local lane=$1 login role secret key
    case "$lane" in
        auth) login=deypay_auth; role=;;
        email) login=docker_email; role=;;
        webhooks) login=docker_webhooks; role=deypay_provider_webhooks;;
        provider) login=docker_provider; role=deypay_provider_worker;;
        deposits) login=docker_deposits; role=deypay_deposit_processor;;
        withdrawals) login=docker_withdrawals; role=deypay_withdrawal_executor;;
        chain) login=docker_chain; role=deypay_deposit_observer;;
        custody) login=docker_custody; role=deypay_custody_signer;;
        *) fail "Expected auth, email, webhooks, provider, deposits, withdrawals, chain or custody";;
    esac
    if [[ ! -f $config/logins/$lane ]]; then (set -C; new_password > "$config/logins/$lane"); fi
    secret=$(cat "$config/logins/$lane"); [[ $secret =~ ^[0-9a-f]{64}$ ]] || fail "Invalid private login file"
    {
        printf '\\set credential %s\n' "$secret"
        cat <<'SQL'
BEGIN;
SET LOCAL password_encryption='scram-sha-256';
SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', :'login', :'credential')
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname=:'login') \gexec
SELECT format('ALTER ROLE %I LOGIN PASSWORD %L', :'login', :'credential')
WHERE :'login'='deypay_auth' AND EXISTS (SELECT FROM pg_roles WHERE rolname=:'login' AND NOT rolcanlogin) \gexec
GRANT CONNECT ON DATABASE deypay TO :"login";
SQL
        if [[ $role ]]; then printf 'GRANT %s TO :"login";\n' "$role"; fi
        if [[ $lane = chain ]]; then echo 'GRANT deypay_withdrawal_verifier TO :"login";'; fi
        echo "COMMIT;"
    } | admin --set=login="$login"
    if [[ $lane = email ]]; then
        for role in email-verification password-recovery; do admin -v worker_role="$login" < "infrastructure/postgres/$role-worker-grants.psql"; done
    fi
    key=${lane^^}_DATABASE_URL
    if ! grep -q "^$key=" "$config/runtime.env"; then
        printf '%s=postgresql://%s:%s@postgres/deypay?sslmode=verify-full&sslrootcert=/opt/deypay/ca.crt\n' "$key" "$login" "$secret" >> "$config/runtime.env"
    fi
    echo "Provisioned local $lane credential; select the lane and its approved configuration in runtime.env."
}
# Literal NAME=value settings in the private runtime.env.
env_get() { local line; line=$(grep -m1 "^$1=" "$config/runtime.env" || true); line=${line#*=}; printf '%s' "${line%$'\r'}"; }
# Replaces or appends each NAME=value in one atomic rewrite; other lines are kept.
env_set() {
    local tmp pair
    for pair in "$@"; do [[ $pair =~ ^[A-Z][A-Z0-9_]*=[^[:space:]\\]*$ ]] || fail "Invalid managed setting"; done
    tmp=$(mktemp "$config/.runtime.XXXXXX")
    printf '%s\n' "$@" | awk 'NR == FNR { k = substr($0, 1, index($0, "=") - 1); want[k] = $0; order[++n] = k; next }
        { sub(/\r$/, ""); k = substr($0, 1, index($0, "=") - 1)
          if (k != "" && k in want) { if (!(k in done)) print want[k]; done[k] = 1; next } print }
        END { for (i = 1; i <= n; i++) if (!(order[i] in done)) print want[order[i]] }' - "$config/runtime.env" > "$tmp"
    mv -f "$tmp" "$config/runtime.env"
}
# Mount sources for installations created before the screening mount existed,
# and a fail-closed check before a stale screening release is started.
prepare() {
    if [[ ! -d $config/screening ]]; then
        # On Windows the directory inherits the private NTFS ACL, as in init.
        if command -v cygpath >/dev/null; then mkdir "$config/screening"; else mkdir -m 0755 "$config/screening"; fi
    fi
    local until; until=$(env_get CORE_DEYPAY_SCREENING_VALID_UNTIL_UNIX)
    if [[ $until && $(env_get CORE_DEYPAY_REGISTRATION_MODE) = sandbox ]] && (( until <= $(date +%s) )); then
        fail "The local password-screening dataset has expired. Run local-auth to re-verify and renew it."
    fi
}
start() {
    node infrastructure/runtime/verify-release.mjs "$project"
    compose up -d --wait --wait-timeout 180
}
# Local workstation authentication, registration and email outbox (APP_ENV=local only).
# Idempotent: existing logins, keys, the release and customer data are kept.
local_auth() {
    [[ $(env_get APP_ENV) = local ]] || fail "Local authentication provisioning requires APP_ENV=local"
    local port=${HTTPS_PORT:-8443} origin release core key verify reset screening digest until lanes lane value
    local file=/opt/deypay/screening/passwords.sha256
    [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )) || fail "Invalid HTTPS_PORT"
    origin="https://localhost:$port"
    prepare
    migrate
    screening=$(node infrastructure/runtime/local-screening.mjs "$(hostpath "$config/screening")") \
        || fail "Cannot verify the pinned local password-screening dataset"
    [[ $screening =~ ^([0-9a-f]{64})\ ([0-9]{10})$ ]] || fail "Unexpected screening release"
    digest=${BASH_REMATCH[1]}; until=${BASH_REMATCH[2]}
    lane_db auth >/dev/null
    lane_db email >/dev/null
    # Generated once and saved before the database refers to them.
    release=$(env_get AUTH_DEYPAY_AUTH_RELEASE); core=$(env_get CORE_DEYPAY_AUTH_RELEASE)
    [[ -z $core || $core = "$release" ]] || fail "Core and Auth name different authentication releases"
    [[ $release ]] || release=$(node -e 'console.log(crypto.randomUUID())')
    [[ $release =~ ^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] || fail "Invalid authentication release"
    key=$(env_get AUTH_SIGNING_KEY); [[ $key ]] || key=$(new_password)
    verify=$(env_get EMAIL_EMAIL_VERIFY_TOKEN_KEY); [[ $verify ]] || verify=$(new_password)
    reset=$(env_get EMAIL_PASSWORD_RESET_TOKEN_KEY); [[ $reset ]] || reset=$(new_password)
    for value in "$key" "$verify" "$reset"; do [[ $value =~ ^[0-9a-f]{64}$ ]] || fail "Invalid protected local key in runtime.env"; done
    [[ $key != "$verify" && $key != "$reset" && $verify != "$reset" ]] || fail "Local keys must be distinct"
    env_set "AUTH_DEYPAY_AUTH_RELEASE=$release" "CORE_DEYPAY_AUTH_RELEASE=$release" "AUTH_SIGNING_KEY=$key" \
        "EMAIL_EMAIL_VERIFY_TOKEN_KEY=$verify" "EMAIL_PASSWORD_RESET_TOKEN_KEY=$reset"
    {
        printf '\\set release %s\n\\set origin %s\n\\set key %s\n' "$release" "$origin" "$key"
        cat infrastructure/postgres/local-auth-release.psql
    } | admin -At
    admin < infrastructure/postgres/registration-sandbox.psql
    lanes=$(env_get DEYPAY_LANES)
    for lane in auth email; do [[ ,$lanes, = *,$lane,* ]] || lanes=${lanes:+$lanes,}$lane; done
    env_set "DEYPAY_LANES=$lanes" CORE_DEYPAY_LOGIN_MODE=enabled AUTH_DEYPAY_LOGIN_MODE=enabled \
        "CORE_DEYPAY_LOGIN_ORIGIN=$origin" CORE_DEYPAY_REGISTRATION_MODE=sandbox \
        CORE_DEYPAY_REGISTRATION_ATTEMPTS_PER_MINUTE=30 CORE_EMAIL_VERIFICATION_ENABLED=true \
        "CORE_DEYPAY_SCREENING_FILE=$file" "CORE_DEYPAY_SCREENING_SHA256=$digest" "CORE_DEYPAY_SCREENING_VALID_UNTIL_UNIX=$until" \
        AUTH_PASSWORD_RECOVERY_ENABLED=true \
        "AUTH_DEYPAY_SCREENING_FILE=$file" "AUTH_DEYPAY_SCREENING_SHA256=$digest" "AUTH_DEYPAY_SCREENING_VALID_UNTIL_UNIX=$until" \
        EMAIL_EMAIL_PROVIDER=outbox EMAIL_EMAIL_VERIFICATION_ENABLED=true "EMAIL_EMAIL_VERIFY_BASE_URL=$origin/verify-email" \
        EMAIL_PASSWORD_RECOVERY_ENABLED=true "EMAIL_PASSWORD_RESET_BASE_URL=$origin/reset-password"
    start
    echo "Local authentication is ready at $origin. Screening release valid until $(date -u -d "@$until" +%F)."
}
# Reads the email workload's private outbox as that workload's own identity.
mail() {
    local action=${1:-list} id=${2:-}
    outbox() { compose exec -T --user 10104:10104 --workdir /var/lib/deypay/outbox api "$@"; }
    case "$action" in
        list) outbox sh -ec 'set -- $(ls -t -- *.txt 2>/dev/null || true)
                [ $# -gt 0 ] || { echo "The local outbox is empty."; exit 0; }
                for f; do printf "%s  %s  %s  %s\n" "${f%.txt}" "$(date -u -r "$f" +%Y-%m-%dT%H:%M:%SZ)" \
                    "$(sed -n "s/^To: //p" "$f")" "$(sed -n "s/^Subject: //p" "$f")"; done';;
        show)
            [[ $id = latest || $id =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
                || fail "Expected mail show ID or mail show latest"
            outbox sh -ec 'f=$1; [ "$f" != latest ] || f=$(ls -t -- *.txt 2>/dev/null | head -n 1 | sed "s/[.]txt$//")
                [ -n "$f" ] && [ -f "$f.txt" ] || { echo "No such message." >&2; exit 1; }
                cat -- "$f.txt"' show "$id";;
        delete)
            [[ $id =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || fail "Expected mail delete ID"
            outbox rm -- "$id.txt";;
        *) fail "Expected mail list, mail show ID|latest or mail delete ID";;
    esac
}
cmd=${1:-}; shift || true
case "$cmd" in
    init) init; exit;;
    '') fail "Expected init, pull, up, local-auth, mail, down, health, logs, stats, migrate, lane-db, backup or restore";;
esac
require_local_engine
[[ -f $config/runtime.env ]] || fail "Run init first"
export DEYPAY_DOCKER_CONFIG; DEYPAY_DOCKER_CONFIG=$(hostpath "$config")
if [[ $cmd = pull ]]; then select_release "${1:?Expected an Actions images.env path}"; exit; fi
manifest "$config/images.env"
case "$cmd" in
    up) verify_image "$DEYPAY_API_IMAGE" "$API_ID" "$API_MANIFEST_ID"; verify_image "$DEYPAY_FRONTEND_IMAGE" "$FRONTEND_ID" "$FRONTEND_MANIFEST_ID"
        prepare
        migrate
        start;;
    local-auth) verify_image "$DEYPAY_API_IMAGE" "$API_ID" "$API_MANIFEST_ID"; verify_image "$DEYPAY_FRONTEND_IMAGE" "$FRONTEND_ID" "$FRONTEND_MANIFEST_ID"
        local_auth;;
    mail) mail "$@";;
    down) compose down;;
    health) compose ps; compose exec -T api /usr/local/bin/probe.sh;;
    logs) compose logs --tail 100 "$@";;
    stats) ids=$(compose ps -q); [[ -n $ids ]] || fail "Stack is stopped"; docker stats --no-stream $ids;;
    migrate) verify_image "$DEYPAY_API_IMAGE" "$API_ID" "$API_MANIFEST_ID"; migrate;;
    lane-db) lane_db "${1:?Expected a lane name}";;
    backup) out=${1:?Expected a new private dump file}
        ( set -C; pg pg_dump --format=custom > "$out" ) || fail "Backup did not complete; keep the previous verified backup."
        echo "Backup written; verify it by restoring to a fresh database.";;
    restore) dump=${1:?Expected a private dump}; dest=${2:?Expected a new deypay_restore_* database}
        [[ -s $dump && $dest =~ ^deypay_restore_[a-z0-9_]{1,46}$ ]] || fail "Restore requires a dump and a fresh deypay_restore_* name"
        pg pg_restore --list < "$dump" >/dev/null
        admin -c "CREATE DATABASE $dest TEMPLATE template0 CONNECTION LIMIT 0"
        admin -c "REVOKE ALL ON DATABASE $dest FROM PUBLIC"
        pg pg_restore --exit-on-error --single-transaction --dbname="$dest" < "$dump"
        admin -d "$dest" -Atc 'SELECT version FROM _sqlx_migrations WHERE success ORDER BY version DESC LIMIT 1'
        echo "Restored $dest for administrator verification; the current database was preserved.";;
    *) fail "Unknown Docker operation";;
esac
