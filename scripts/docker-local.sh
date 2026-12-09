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
# OpenSSL receives host paths: Git Bash may run a native Windows build, which
# cannot open /c/... paths while MSYS path conversion is disabled above.
cert() {
    local dir=$1 name=$2 san=$3 d c
    d=$(hostpath "$dir"); c=$(hostpath "$config")
    openssl req -new -newkey rsa:3072 -nodes -subj "/CN=$name" -keyout "$d/tls.key" -out "$d/server.csr" 2>/dev/null
    printf 'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=%s\n' "$san" > "$dir/server.ext"
    openssl x509 -req -days 365 -sha256 -in "$d/server.csr" -CA "$c/ca.crt" \
        -CAkey "$c/ca.key" -CAcreateserial -extfile "$d/server.ext" -out "$d/tls.crt" 2>/dev/null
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
        -addext "basicConstraints=critical,CA:TRUE" -keyout "$(hostpath "$config")/ca.key" -out "$(hostpath "$config")/ca.crt" 2>/dev/null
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
# Removes each NAME line in one atomic rewrite; other lines are kept.
env_unset() {
    local tmp name
    for name in "$@"; do [[ $name =~ ^[A-Z][A-Z0-9_]*$ ]] || fail "Invalid managed setting"; done
    tmp=$(mktemp "$config/.runtime.XXXXXX")
    printf '%s\n' "$@" | awk 'NR == FNR { drop[$0] = 1; next }
        { sub(/\r$/, ""); k = substr($0, 1, index($0, "=") - 1); if (!(k != "" && k in drop)) print }' - "$config/runtime.env" > "$tmp"
    mv -f "$tmp" "$config/runtime.env"
}
# Mount source for installations created before the screening mount existed.
prepare() {
    if [[ ! -d $config/screening ]]; then
        # On Windows the directory inherits the private NTFS ACL, as in init.
        if command -v cygpath >/dev/null; then mkdir "$config/screening"; else mkdir -m 0755 "$config/screening"; fi
    fi
}
start() {
    node infrastructure/runtime/verify-release.mjs "$project"
    compose up -d --wait --wait-timeout 180
}
conflict() { fail "local-auth refused: $*. Nothing was changed."; }
# Read-only checks that run before local-auth changes anything. A conflict
# leaves runtime.env, the private logins and keys, database credentials,
# policies, accounts and wallets exactly as they were.
local_auth_preflight() {
    local origin=$1 release core key verify reset value lane login secret url canlogin verdict
    release=$(env_get AUTH_DEYPAY_AUTH_RELEASE); core=$(env_get CORE_DEYPAY_AUTH_RELEASE)
    [[ $core = "$release" ]] || conflict "Core and Auth name different authentication releases in runtime.env"
    [[ -z $release || $release =~ ^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] \
        || conflict "the authentication release ID in runtime.env is invalid"
    key=$(env_get AUTH_SIGNING_KEY); verify=$(env_get EMAIL_EMAIL_VERIFY_TOKEN_KEY); reset=$(env_get EMAIL_PASSWORD_RESET_TOKEN_KEY)
    for value in "$key" "$verify" "$reset"; do
        [[ -z $value || $value =~ ^[0-9a-f]{64}$ ]] || conflict "a protected local key in runtime.env is invalid"
    done
    [[ -z $key || ( $key != "$verify" && $key != "$reset" ) ]] && [[ -z $verify || $verify != "$reset" ]] \
        || conflict "the protected local keys in runtime.env are not distinct"
    for value in "CORE_DEYPAY_LOGIN_ORIGIN=$origin" "EMAIL_EMAIL_VERIFY_BASE_URL=$origin/verify-email" \
        "EMAIL_PASSWORD_RESET_BASE_URL=$origin/reset-password"; do
        url=$(env_get "${value%%=*}")
        [[ -z $url || $url = "${value#*=}" ]] \
            || conflict "runtime.env is provisioned for another origin or HTTPS_PORT ($url). Use the original HTTPS_PORT, or rotate the release to change it"
    done
    compose up -d --wait --wait-timeout 90 postgres >/dev/null
    for lane in auth email; do
        case "$lane" in auth) login=deypay_auth;; email) login=docker_email;; esac
        secret=
        if [[ -e $config/logins/$lane ]]; then
            secret=$(cat "$config/logins/$lane"); [[ $secret =~ ^[0-9a-f]{64}$ ]] || conflict "the private $lane login file is invalid"
        fi
        url=$(env_get "${lane^^}_DATABASE_URL")
        if [[ $url ]]; then
            [[ $secret && $url = "postgresql://$login:$secret@postgres/"* ]] \
                || conflict "${lane^^}_DATABASE_URL in runtime.env does not match the private $lane login"
        fi
        canlogin=$(admin -At -v role="$login" <<'SQL'
SELECT coalesce((SELECT rolcanlogin::text FROM pg_roles WHERE rolname = :'role'), 'absent');
SQL
) || conflict "the database logins could not be checked"
        if [[ $canlogin = true ]]; then
            [[ $secret ]] || conflict "the database already has a $lane login, but its private credential is missing"
            printf '%s' "$secret" | compose exec -T postgres sh -ec '
                PGPASSWORD=$(cat); export PGPASSWORD PGSSLMODE=verify-full PGSSLROOTCERT=/bootstrap/ca.crt
                psql -X -q -At -h postgres -d deypay -U "$1" -c "SELECT 1" >/dev/null 2>&1' check "$login" \
                || conflict "the existing $lane database login does not accept its private credential"
        fi
    done
    verdict=$({
        # A one-letter prefix keeps an empty value from vanishing from \bind's arguments.
        printf '\\set release r%s\n\\set origin %s\n\\set key k%s\n' "$release" "$origin" "$key"
        cat <<'SQL'
BEGIN READ ONLY;
-- The key is a bound parameter. Never echo a failed statement into server logs.
SET LOCAL log_min_error_statement = panic;
SET LOCAL log_statement = none;
SELECT to_regclass('identity.auth_policy') IS NOT NULL AS installed \gset
\if :installed
SELECT CASE
    WHEN a.id IS NULL THEN CASE WHEN v.release <> '' AND EXISTS (SELECT FROM identity.auth_policy r WHERE r.id::text = v.release)
        THEN 'retired' ELSE 'ok' END
    WHEN v.release = '' THEN 'unrecorded'
    WHEN a.id::text <> v.release THEN 'other'
    WHEN a.environment <> 'local' OR a.origin <> v.origin THEN 'origin'
    WHEN v.key = '' OR a.signing_key <> decode(v.key, 'hex') THEN 'key'
    ELSE 'ok' END
FROM (SELECT substr($1, 2) AS release, $2::text AS origin, substr($3, 2) AS key) AS v
LEFT JOIN identity.auth_policy a ON a.enabled \bind :release :origin :key \g
\else
SELECT 'ok';
\endif
ROLLBACK;
SQL
    } | admin -At) || verdict=error
    case "$verdict" in
        ok) ;;
        retired) conflict "the release ID in runtime.env was retired. Remove both release IDs and AUTH_SIGNING_KEY from runtime.env to provision a new one";;
        unrecorded) conflict "the database has an active authentication release that runtime.env does not record. Restore runtime.env from a backup";;
        other) conflict "a different authentication release is active. Follow the rotation procedure instead of provisioning over it";;
        origin) conflict "the active release has a different environment or browser origin. Use the original HTTPS_PORT, or rotate the release to change it";;
        key) conflict "AUTH_SIGNING_KEY in runtime.env does not match the active release";;
        *) conflict "the active authentication release could not be checked";;
    esac
}
# Local workstation authentication, registration and email outbox (APP_ENV=local only).
# Idempotent: existing logins, keys, the release and customer data are kept.
# Every conflict is detected by local_auth_preflight before the first change,
# and each later step is safe to repeat, so an interrupted run is completed by
# running local-auth again.
local_auth() {
    [[ $(env_get APP_ENV) = local ]] || conflict "local authentication provisioning requires APP_ENV=local"
    local port=${HTTPS_PORT:-8443} origin release key verify reset digest lanes lane
    local file=/opt/deypay/screening/passwords.sha256
    [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )) || conflict "HTTPS_PORT is invalid"
    origin="https://localhost:$port"
    local_auth_preflight "$origin"
    prepare
    digest=$(node infrastructure/runtime/local-screening.mjs "$(hostpath "$config/screening")") \
        || fail "Cannot verify the pinned local password-screening dataset. No credential, key or release was changed."
    [[ $digest =~ ^[0-9a-f]{64}$ ]] || fail "Unexpected screening dataset digest"
    migrate
    lane_db auth >/dev/null
    lane_db email >/dev/null
    # Generated once and saved before the database refers to them.
    release=$(env_get AUTH_DEYPAY_AUTH_RELEASE)
    [[ $release ]] || release=$(node -e 'console.log(crypto.randomUUID())')
    key=$(env_get AUTH_SIGNING_KEY); [[ $key ]] || key=$(new_password)
    verify=$(env_get EMAIL_EMAIL_VERIFY_TOKEN_KEY); [[ $verify ]] || verify=$(new_password)
    reset=$(env_get EMAIL_PASSWORD_RESET_TOKEN_KEY); [[ $reset ]] || reset=$(new_password)
    env_set "AUTH_DEYPAY_AUTH_RELEASE=$release" "CORE_DEYPAY_AUTH_RELEASE=$release" "AUTH_SIGNING_KEY=$key" \
        "EMAIL_EMAIL_VERIFY_TOKEN_KEY=$verify" "EMAIL_PASSWORD_RESET_TOKEN_KEY=$reset"
    {
        printf '\\set release %s\n\\set origin %s\n\\set key %s\n' "$release" "$origin" "$key"
        cat infrastructure/postgres/local-auth-release.psql
    } | admin -At
    admin < infrastructure/postgres/registration-sandbox.psql
    lanes=$(env_get DEYPAY_LANES)
    for lane in auth email; do [[ ,$lanes, = *,$lane,* ]] || lanes=${lanes:+$lanes,}$lane; done
    # Local screening does not expire; remove settings left by earlier versions.
    env_unset CORE_DEYPAY_SCREENING_VALID_UNTIL_UNIX AUTH_DEYPAY_SCREENING_VALID_UNTIL_UNIX
    env_set "DEYPAY_LANES=$lanes" CORE_DEYPAY_LOGIN_MODE=enabled AUTH_DEYPAY_LOGIN_MODE=enabled \
        "CORE_DEYPAY_LOGIN_ORIGIN=$origin" CORE_DEYPAY_REGISTRATION_MODE=sandbox \
        CORE_DEYPAY_REGISTRATION_ATTEMPTS_PER_MINUTE=30 CORE_EMAIL_VERIFICATION_ENABLED=true \
        "CORE_DEYPAY_SCREENING_FILE=$file" "CORE_DEYPAY_SCREENING_SHA256=$digest" \
        AUTH_PASSWORD_RECOVERY_ENABLED=true \
        "AUTH_DEYPAY_SCREENING_FILE=$file" "AUTH_DEYPAY_SCREENING_SHA256=$digest" \
        EMAIL_EMAIL_PROVIDER=outbox EMAIL_EMAIL_VERIFICATION_ENABLED=true "EMAIL_EMAIL_VERIFY_BASE_URL=$origin/verify-email" \
        EMAIL_PASSWORD_RECOVERY_ENABLED=true "EMAIL_PASSWORD_RESET_BASE_URL=$origin/reset-password"
    start
    echo "Local authentication is ready at $origin (local workstation screening dataset; not production coverage)."
}
# Operator diagnostic: whether password enrollment can screen. A missing or
# corrupted dataset leaves the stack serving and refuses only registration and
# password-reset completion, so report it instead of a healthy status.
screening_status() {
    local want file=$config/screening/passwords.sha256
    want=$(env_get CORE_DEYPAY_SCREENING_SHA256)
    [[ $want ]] || return 0
    if [[ -f $file && $(sha256sum < "$file" | cut -c1-64) = "$want" ]]; then
        echo "Password screening: verified local workstation dataset (not production coverage)."
    else
        echo "Password screening: DEGRADED. Registration and password reset are refused; run local-auth to restore the verified dataset." >&2
        return 1
    fi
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
# --- Financial activation (idempotent; every refusal changes nothing) -------
# The default project and configuration belong to the ordinary local stack.
isolated() { [[ $project != deypay-docker && $config != "$HOME/.deypay/docker" ]]; }
declared_env() { admin -At -c "SELECT coalesce((SELECT environment FROM integrations.provider_environment), '')"; }
# Declares this database's provider environment once. A declaration is
# permanent: a different one is refused, never changed. The ordinary local
# stack is sandbox only; production is declared only by live-acceptance init
# in a separate, isolated project.
provider_env() {
    local want=${1:-} have
    compose up -d --wait --wait-timeout 90 postgres >/dev/null
    have=$(declared_env)
    if [[ -z $want ]]; then echo "Provider environment: ${have:-undeclared}"; return; fi
    [[ $want = sandbox || $want = production ]] || fail "Expected provider-env sandbox|production"
    if [[ $have = "$want" ]]; then echo "Provider environment already declared: $have."; return; fi
    [[ -z $have ]] || fail "This database is declared $have; a declaration is never changed. Nothing was changed."
    if [[ $want = production ]]; then
        fail "A local database is declared production only by 'live-acceptance init' in an isolated project. Nothing was changed."
    fi
    [[ $(env_get APP_ENV) = local ]] || fail "provider-env sandbox requires APP_ENV=local. Nothing was changed."
    admin -c "INSERT INTO integrations.provider_environment(environment) VALUES ('sandbox')"
    echo "Declared this database's provider environment: sandbox (permanent)."
}
# Read-only: what each financial prerequisite currently is. Never prints a secret.
financial_status() {
    compose up -d --wait --wait-timeout 90 postgres >/dev/null
    local lane value
    echo "Compose project: $project ($(isolated && echo isolated || echo ordinary local stack))"
    echo "Provider environment: $(declared_env | sed 's/^$/undeclared (run: dp provider-env sandbox)/')"
    admin -At <<'SQL'
SELECT 'Live acceptance: ' || coalesce((SELECT CASE WHEN ended_at IS NULL THEN 'ACTIVE' ELSE 'ENDED' END
    || ' (approval ' || approval_reference || ', ceiling ' || (max_operation_minor / 1000000)::text || ' per operation, '
    || (SELECT count(*) FROM integrations.live_acceptance_accounts WHERE removed_at IS NULL) || ' account(s))'
    FROM integrations.live_acceptance), 'none');
SELECT 'Root key: ' || key_reference || ' ' || status FROM custody.root_keys ORDER BY registered_at;
SELECT 'Open custody shortfalls: ' || count(*) FROM payments.custody_shortfalls WHERE resolved_at IS NULL;
SELECT 'Pending deposit recovery hints: ' || count(*) FROM payments.deposit_recovery_hints WHERE resolved_at IS NULL;
SQL
    echo "Lanes: $(env_get DEYPAY_LANES)"
    for lane in WEBHOOKS PROVIDER WITHDRAWALS CUSTODY; do
        value=$(env_get "${lane}_ONSWITCH_ENVIRONMENT")
        [[ -z $value ]] || echo "${lane,,}: ONSWITCH_ENVIRONMENT=$value live_acceptance=$(env_get "${lane}_ONSWITCH_LIVE_ACCEPTANCE")"
    done
    [[ -n $(env_get CUSTODY_KEK) ]] && echo "Custody KEK set: present (value not shown)" || echo "Custody KEK set: absent (run: dp custody-kek init APPROVAL)"
}
kek_versions() { printf '%s' "$1" | tr ',' '\n' | sed '/^$/d'; }
kek_valid_set() {
    local line
    while IFS= read -r line; do
        [[ $line =~ ^[a-z0-9][a-z0-9._-]{0,63}=[0-9a-f]{64}$ && ${line#*=} != $(printf '0%.0s' {1..64}) ]] || return 1
    done < <(kek_versions "$1")
    [[ $(kek_versions "$1" | cut -d= -f1 | sort | uniq -d) = "" && -n $1 ]]
}
new_kek_ref() {
    local base n=1; base="kek-$(date -u +%Y%m%d)"
    while kek_versions "$1" | cut -d= -f1 | grep -qx "$base-$n"; do n=$((n + 1)); done
    printf '%s-%s' "$base" "$n"
}
registered_refs() { admin -At -c "SELECT key_reference FROM custody.root_keys WHERE protector = 'SOFTWARE_KEK_AES256GCM' AND status <> 'RETIRED' ORDER BY 1"; }
active_ref() { admin -At -c "SELECT key_reference FROM custody.root_keys WHERE status = 'ACTIVE'"; }
# Software KEK custody (AES-256-GCM, WALLET-OPERATIONS.md §3). The key set is
# generated here, saved to the private runtime.env before the database refers
# to it, and handed by the supervisor only to the signer (mode 0400).
custody_kek() {
    local action=${1:-} arg=${2:-} set ref have missing line
    compose up -d --wait --wait-timeout 90 postgres >/dev/null
    set=$(env_get CUSTODY_KEK)
    [[ -z $set ]] || kek_valid_set "$set" || fail "CUSTODY_KEK in runtime.env is malformed. Restore it from your backup. Nothing was changed."
    case "$action" in
        init)
            [[ $arg && ${#arg} -le 256 && $arg != *[[:cntrl:]]* ]] || fail "Expected custody-kek init APPROVAL_REFERENCE"
            have=$(active_ref)
            if [[ -z $set ]]; then
                [[ -z $have ]] || fail "The database already has active root key $have, but runtime.env holds no key set. Run custody-kek restore FILE. Nothing was changed."
                ref=$(new_kek_ref "")
                set="$ref=$(openssl rand -hex 32 | tr -d '\r\n')"
                kek_valid_set "$set" || fail "Key generation failed. Nothing was changed."
                env_set "CUSTODY_KEK=$set" CUSTODY_CUSTODY_KEY_PROTECTOR=SOFTWARE_KEK_AES256GCM
            fi
            if [[ -z $have ]]; then
                ref=$(kek_versions "$set" | tail -n 1 | cut -d= -f1)
                admin -v ref="$ref" -v approval="$arg" <<'SQL'
INSERT INTO custody.root_keys(protector, key_reference, approval_reference)
VALUES ('SOFTWARE_KEK_AES256GCM', :'ref', :'approval');
SQL
                have=$ref
            fi
            kek_versions "$set" | cut -d= -f1 | grep -qx "$have" \
                || fail "Active root key $have is not in runtime.env's key set. Run custody-kek restore FILE."
            env_set CUSTODY_CUSTODY_KEY_PROTECTOR=SOFTWARE_KEK_AES256GCM
            echo "Custody KEK ready: active root key $have. Back it up now: dp custody-kek backup FILE";;
        rotate)
            [[ $arg && ${#arg} -le 256 && $arg != *[[:cntrl:]]* ]] || fail "Expected custody-kek rotate APPROVAL_REFERENCE"
            [[ $set ]] || fail "No key set to rotate; run custody-kek init first."
            have=$(active_ref)
            [[ $have ]] && kek_versions "$set" | cut -d= -f1 | grep -qx "$have" || fail "The active root key is not in runtime.env's key set. Nothing was changed."
            ref=$(new_kek_ref "$set")
            set="$set,$ref=$(openssl rand -hex 32 | tr -d '\r\n')"
            kek_valid_set "$set" || fail "Key generation failed. Nothing was changed."
            # Saved first: the database never names a key the host does not hold.
            env_set "CUSTODY_KEK=$set"
            admin -v ref="$ref" -v approval="$arg" -v old="$have" <<'SQL'
BEGIN;
UPDATE custody.root_keys SET status = 'DECRYPT_ONLY' WHERE key_reference = :'old' AND status = 'ACTIVE';
INSERT INTO custody.root_keys(protector, key_reference, approval_reference)
VALUES ('SOFTWARE_KEK_AES256GCM', :'ref', :'approval');
COMMIT;
SQL
            echo "Rotated: $ref is active, $have is decrypt-only. Restart the signer (dp up), back up the new set, then run the approved rewrap through custody dual control (CUSTODY.md §5) before retiring $have.";;
        backup)
            [[ $arg ]] || fail "Expected custody-kek backup NEW_FILE"
            [[ $set ]] || fail "No key set to back up."
            ( set -C; umask 077; kek_versions "$set" > "$arg" ) || fail "Refusing to overwrite $arg."
            echo "Wrote the key set ($(kek_versions "$set" | wc -l | tr -d ' ') version(s)) to $arg. Store it offline with restricted access; losing every copy makes wrapped keys unrecoverable.";;
        restore)
            [[ -s $arg ]] || fail "Expected custody-kek restore FILE"
            line=$(tr -d '\r' < "$arg" | sed '/^#/d;/^$/d' | paste -sd, -)
            kek_valid_set "$line" || fail "The backup is malformed. Nothing was changed."
            [[ -z $set || $set = "$line" ]] || fail "runtime.env already holds a different key set. Nothing was changed."
            missing=$(comm -23 <(registered_refs) <(kek_versions "$line" | cut -d= -f1 | sort))
            [[ -z $missing ]] || fail "The backup lacks registered root key(s): $missing. Nothing was changed."
            env_set "CUSTODY_KEK=$line" CUSTODY_CUSTODY_KEY_PROTECTOR=SOFTWARE_KEK_AES256GCM
            echo "Restored the key set into runtime.env. Apply with dp up.";;
        *) fail "Expected custody-kek init APPROVAL | rotate APPROVAL | backup NEW_FILE | restore FILE";;
    esac
}
# Owner-authorized live acceptance in a separate, isolated project and
# configuration (DEYPAY_DOCKER_PROJECT and DEYPAY_DOCKER_CONFIG), never the
# ordinary local stack: production-declared database, company accounts only,
# one ceiling per operation. The scope can be ended but never widened.
live_acceptance() {
    local action=${1:-} a=${2:-} b=${3:-} have
    isolated || fail "Live acceptance needs its own project and configuration: set DEYPAY_DOCKER_PROJECT and DEYPAY_DOCKER_CONFIG to new values, then dp init. Nothing was changed."
    [[ $(env_get APP_ENV) = local ]] || fail "Expected APP_ENV=local in the isolated configuration."
    compose up -d --wait --wait-timeout 90 postgres >/dev/null
    case "$action" in
        init)
            [[ $a && ${#a} -le 256 && $a != *[[:cntrl:]]* ]] && [[ $b =~ ^[0-9]{1,9}(\.[0-9]{1,6})?$ && ! $b =~ ^0+(\.0*)?$ ]] \
                || fail "Expected live-acceptance init APPROVAL_REFERENCE CEILING (for example 5.00 per operation)"
            have=$(declared_env)
            [[ -z $have || $have = production ]] || fail "This database is declared $have; use a new isolated project. Nothing was changed."
            admin -v approval="$a" -v ceiling="$b" <<'SQL'
BEGIN;
INSERT INTO integrations.provider_environment(environment)
SELECT 'production' WHERE NOT EXISTS (SELECT FROM integrations.provider_environment);
SELECT (approval_reference IS DISTINCT FROM :'approval' OR max_operation_minor <> (:'ceiling')::numeric * 1000000) AS differs
FROM integrations.live_acceptance \gset
\if :{?differs}
\if :differs
DO $$ BEGIN RAISE EXCEPTION 'A different live-acceptance scope is already recorded; it cannot be changed. Nothing was changed.'; END $$;
\endif
\endif
INSERT INTO integrations.live_acceptance(approval_reference, max_operation_minor)
SELECT :'approval', (:'ceiling')::numeric * 1000000 WHERE NOT EXISTS (SELECT FROM integrations.live_acceptance);
COMMIT;
SQL
            env_set WEBHOOKS_ONSWITCH_LIVE_ACCEPTANCE=true PROVIDER_ONSWITCH_LIVE_ACCEPTANCE=true \
                WITHDRAWALS_ONSWITCH_LIVE_ACCEPTANCE=true CUSTODY_ONSWITCH_LIVE_ACCEPTANCE=true
            echo "Live-acceptance scope recorded. Add company accounts with: dp live-acceptance allow EMAIL";;
        allow|remove)
            [[ $a =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]] || fail "Expected live-acceptance $action EMAIL"
            admin -v email="${a,,}" -v action="$action" <<'SQL'
BEGIN;
SELECT id AS uid FROM identity.users WHERE email = :'email' \gset
\if :{?uid}
\else
DO $$ BEGIN RAISE EXCEPTION 'No account with that email in this database. Nothing was changed.'; END $$;
\endif
SELECT EXISTS (SELECT FROM integrations.live_acceptance WHERE ended_at IS NULL) AS active \gset
\if :active
\else
DO $$ BEGIN RAISE EXCEPTION 'No active live-acceptance scope (run live-acceptance init). Nothing was changed.'; END $$;
\endif
INSERT INTO integrations.live_acceptance_accounts(user_id, approval_reference)
SELECT :'uid', l.approval_reference FROM integrations.live_acceptance l
WHERE :'action' = 'allow' AND l.ended_at IS NULL
  AND NOT EXISTS (SELECT FROM integrations.live_acceptance_accounts a WHERE a.user_id = :'uid');
UPDATE integrations.live_acceptance_accounts SET removed_at = clock_timestamp(), removed_by = session_user
WHERE :'action' = 'remove' AND user_id = :'uid' AND removed_at IS NULL;
SELECT CASE WHEN removed_at IS NULL THEN 'Account is in the live-acceptance scope.' ELSE 'Account is not in the live-acceptance scope.' END
FROM integrations.live_acceptance_accounts WHERE user_id = :'uid';
COMMIT;
SQL
            ;;
        end)
            admin -c "UPDATE integrations.live_acceptance SET ended_at = clock_timestamp(), ended_by = session_user WHERE ended_at IS NULL"
            echo "Live acceptance ended: no further custodial wallet, withdrawal or transfer is accepted in this database.";;
        status) financial_status;;
        *) fail "Expected live-acceptance init APPROVAL CEILING | allow EMAIL | remove EMAIL | end | status";;
    esac
}
cmd=${1:-}; shift || true
case "$cmd" in
    init) init; exit;;
    '') fail "Expected init, pull, up, local-auth, mail, down, health, logs, stats, migrate, lane-db, provider-env, financial-status, custody-kek, live-acceptance, backup or restore";;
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
    health) compose ps; compose exec -T api /usr/local/bin/probe.sh; screening_status;;
    logs) compose logs --tail 100 "$@";;
    stats) ids=$(compose ps -q); [[ -n $ids ]] || fail "Stack is stopped"; docker stats --no-stream $ids;;
    migrate) verify_image "$DEYPAY_API_IMAGE" "$API_ID" "$API_MANIFEST_ID"; migrate;;
    lane-db) lane_db "${1:?Expected a lane name}";;
    provider-env) provider_env "$@";;
    financial-status) financial_status;;
    custody-kek) custody_kek "$@";;
    live-acceptance) live_acceptance "$@";;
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
