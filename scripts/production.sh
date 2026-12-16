#!/usr/bin/env bash
# Production provisioning, deployment and recovery for the HarmonWeb host.
# Secrets stay in DEYPAY_DOCKER_CONFIG (default /var/lib/deypay/production).
# This script never prints them. It refuses to reuse the local workstation
# release and it never restores a dump over the live database.
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"
config=${DEYPAY_DOCKER_CONFIG:-/var/lib/deypay/production}
project=${DEYPAY_DOCKER_PROJECT:-deypay-production}
[[ $project =~ ^[a-z][a-z0-9_-]*$ ]] || { echo "Invalid Compose project name" >&2; exit 2; }
fail() { echo "$*" >&2; exit 1; }
new_password() { openssl rand -hex 32 | tr -d '\r\n'; }
compose() {
    local extra=()
    [[ -n ${DEYPAY_COMPOSE_FILE:-} ]] && extra+=(-f "$DEYPAY_COMPOSE_FILE")
    docker compose -p "$project" --env-file "$config/images.env" -f "$root/infrastructure/production/compose.yaml" "${extra[@]}" "$@"
}
pull_image() {
    docker pull "$1" && return
    [[ ${DEYPAY_ALLOW_LOCAL_IMAGES:-} = yes ]] && docker image inspect "$1" >/dev/null && return
    fail "Cannot fetch $1"
}
require_engine() {
    local endpoint=${DOCKER_HOST:-}
    if [[ ! $endpoint ]]; then endpoint=$(docker context inspect "$(docker context show)" --format '{{.Endpoints.docker.Host}}'); fi
    case "$endpoint" in unix://*|npipe://*) ;; *) fail "Refusing a non-local Docker endpoint";; esac
}
pg() {
    compose exec -T postgres sh -ec '
        export PGHOST=postgres PGDATABASE=deypay PGUSER=postgres PGSSLMODE=verify-full PGSSLROOTCERT=/bootstrap/ca.crt
        PGPASSWORD=$(tr -d "\r\n" < /bootstrap/password); export PGPASSWORD
        exec "$@"
    ' postgres-admin "$@"
}
admin() { pg psql -X -q --set=ON_ERROR_STOP=1 "$@"; }
env_get() { local line; line=$(grep -m1 "^$1=" "$config/runtime.env" || true); printf '%s' "${line#*=}"; }
env_set() {
    local tmp pair
    for pair in "$@"; do [[ $pair =~ ^[A-Z][A-Z0-9_]*=[^[:space:]\\]*$ ]] || fail "Invalid managed setting"; done
    tmp=$(mktemp "$config/.runtime.XXXXXX")
    printf '%s\n' "$@" | awk 'NR == FNR { k = substr($0, 1, index($0, "=") - 1); want[k] = $0; order[++n] = k; next }
        { k = substr($0, 1, index($0, "=") - 1)
          if (k != "" && k in want) { if (!(k in done)) print want[k]; done[k] = 1; next } print }
        END { for (i = 1; i <= n; i++) if (!(order[i] in done)) print want[order[i]] }' - "$config/runtime.env" > "$tmp"
    mv -f "$tmp" "$config/runtime.env"
}
require_config() {
    [[ -f $config/runtime.env && -f $config/images.env && -f $config/ca.crt ]] || fail "Run production.sh init and select a release first"
    node "$root/scripts/production-deploy.mjs" manifest --file "$config/images.env" >/dev/null
    set -a; # shellcheck disable=SC1091
    source "$config/images.env"; set +a
    export DEYPAY_DOCKER_CONFIG=$config PG_CONNECTIONS=${PG_CONNECTIONS:-48}
}
schema_versions() {
    admin -At -c "SELECT version FROM _sqlx_migrations WHERE success ORDER BY version" 2>/dev/null || true
}
migrate() {
    compose up -d --wait --wait-timeout 120 postgres
    local module network secret
    secret=$(tr -d '\r\n' < "$config/postgres/password")
    [[ $secret =~ ^[0-9a-f]{64}$ ]] || fail "The database password file is invalid. Nothing was changed."
    {
        printf '\\set app_password %s\n' "$(cat "$config/logins/core")"
        cat <<'SQL'
BEGIN;
SET LOCAL password_encryption='scram-sha-256';
SELECT 'CREATE ROLE deypay_app LOGIN PASSWORD ' || quote_literal(:'app_password') || ' NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS'
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname='deypay_app') \gexec
REVOKE ALL ON DATABASE deypay FROM PUBLIC;
GRANT CONNECT ON DATABASE deypay TO deypay_app;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO deypay_app;
COMMIT;
SQL
    } | admin
    for module in auth ledger wallet payments provider custody deposit withdrawal compliance admin; do
        admin < "$root/infrastructure/postgres/$module-roles.psql"
    done
    network=$(docker network ls -q --filter "label=com.docker.compose.project=$project" --filter "label=com.docker.compose.network=database")
    [[ $network =~ ^[0-9a-f]+$ ]] || fail "Cannot identify the private database network"
    printf 'postgresql://postgres:%s@postgres/deypay?sslmode=verify-full&sslrootcert=/opt/deypay/ca.crt\n' "$secret" |
        docker run --rm -i --read-only --cap-drop ALL --security-opt no-new-privileges --user 10120:10120 \
            --network "$network" --mount "type=bind,source=$config/ca.crt,target=/opt/deypay/ca.crt,readonly" \
            --entrypoint /usr/local/bin/deypay-migrate "$DEYPAY_API_IMAGE"
    for module in phase-two registration profile email-verification-api username-availability public-admission auth ledger wallet payments provider custody deposit withdrawal compliance admin; do
        admin < "$root/infrastructure/postgres/$module-grants.psql"
    done
    admin < "$root/infrastructure/postgres/stablecoin-registry.psql"
    # An upgrade must also give the existing email login the operations its new
    # release delivers, or the email workload refuses to start. A first install
    # grants them in provision, once the login exists.
    if admin -At -c "SELECT 1 FROM pg_roles WHERE rolname='deypay_email' AND rolcanlogin" | grep -q 1; then
        email_worker_grants
    fi
    echo "Database roles, migrations, grants and the stablecoin registry are installed."
}
email_worker_grants() {
    local role
    for role in email-verification password-recovery notification-mailer; do
        admin -v worker_role=deypay_email < "$root/infrastructure/postgres/$role-worker-grants.psql"
    done
}
# Create a LOGIN role once. A second run keeps the existing password.
lane_login() {
    local lane=$1 login=$2 role=${3:-} secret
    if [[ ! -f $config/logins/$lane ]]; then
        # A reserved NOLOGIN role (deypay_auth) is promoted once. An existing
        # LOGIN without its password file is a lost credential, not a reset.
        if admin -At -c "SELECT 1 FROM pg_roles WHERE rolname='${login}' AND rolcanlogin" | grep -q 1; then
            fail "The database has $login but its password file is missing. Restore the file. Nothing was changed."
        fi
        (set -C; new_password > "$config/logins/$lane")
    fi
    secret=$(cat "$config/logins/$lane")
    [[ $secret =~ ^[0-9a-f]{64}$ ]] || fail "Invalid password file for $lane"
    {
        printf '\\set credential %s\n' "$secret"
        cat <<'SQL'
BEGIN;
SET LOCAL password_encryption='scram-sha-256';
SELECT format('CREATE ROLE %I LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS', :'login', :'credential')
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname=:'login') \gexec
SELECT format('ALTER ROLE %I LOGIN PASSWORD %L', :'login', :'credential')
WHERE EXISTS (SELECT FROM pg_roles WHERE rolname=:'login' AND NOT rolcanlogin) \gexec
GRANT CONNECT ON DATABASE deypay TO :"login";
COMMIT;
SQL
        if [[ $role ]]; then printf 'GRANT %s TO :"login";\n' "$role"; fi
    } | admin --set=login="$login"
    local key=${lane^^}_DATABASE_URL
    if ! grep -q "^$key=" "$config/runtime.env"; then
        printf '%s=postgresql://%s:%s@postgres/deypay?sslmode=verify-full&sslrootcert=/opt/deypay/ca.crt\n%s_DB_MAX_CONNECTIONS=%s\n' \
            "$key" "$login" "$secret" "${lane^^}" "${4:-2}" >> "$config/runtime.env"
    fi
}
provision_logins() {
    migrate
    lane_login auth deypay_auth "" 4
    lane_login email deypay_email "" 3
    email_worker_grants
    lane_login webhooks deypay_webhooks deypay_provider_webhooks 2
    lane_login provider deypay_provider deypay_provider_worker 3
    lane_login deposits deypay_deposits deypay_deposit_processor 2
    lane_login withdrawals deypay_withdrawals deypay_withdrawal_executor 2
    lane_login chain deypay_chain deypay_deposit_observer 2
    admin -c "GRANT deypay_withdrawal_verifier TO deypay_chain"
    lane_login custody deypay_custody deypay_custody_signer 2
    lane_login kyc deypay_kyc deypay_kyc_worker 2
    lane_login admin deypay_admin_api deypay_admin_gateway 3
    echo "Service logins are present. Existing passwords were kept."
}
init() {
    require_engine
    local destination
    destination=$(realpath -m "$config")
    case "$destination/" in "$root/"*) fail "Store production credentials outside the checkout";; esac
    if [[ -d $config ]]; then
        [[ -f $config/runtime.env && -f $config/ca.crt && -f $config/postgres/password ]] || fail "Existing config is incomplete. Keep it and choose another DEYPAY_DOCKER_CONFIG."
        echo "Using the existing production configuration."
        return
    fi
    mkdir -p "$(dirname "$config")"
    mkdir -m 0700 "$config" "$config/postgres" "$config/logins" "$config/keys" "$config/backups"
    mkdir -m 0755 "$config/ingress" "$config/ingress/live" "$config/screening" "$config/acme" "$config/acme/.well-known" "$config/acme/.well-known/acme-challenge"
    openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 730 -subj "/CN=DeyPay production database CA" \
        -addext "basicConstraints=critical,CA:TRUE" -keyout "$config/ca.key" -out "$config/ca.crt" 2>/dev/null
    openssl req -new -newkey rsa:3072 -nodes -subj "/CN=postgres" -keyout "$config/postgres/tls.key" -out "$config/postgres/server.csr" 2>/dev/null
    printf 'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:postgres\n' > "$config/postgres/server.ext"
    openssl x509 -req -days 825 -sha256 -in "$config/postgres/server.csr" -CA "$config/ca.crt" -CAkey "$config/ca.key" \
        -CAcreateserial -extfile "$config/postgres/server.ext" -out "$config/postgres/tls.crt" 2>/dev/null
    rm -f "$config/postgres/server.csr" "$config/postgres/server.ext"
    cp "$config/ca.crt" "$config/postgres/ca.crt"
    chmod 0444 "$config/ca.crt" "$config/postgres/ca.crt" "$config/postgres/tls.crt"
    new_password > "$config/postgres/password"
    new_password > "$config/logins/core"
    new_password > "$config/backup.key"
    printf 'APP_ENV=production\nDEYPAY_LANES=\nDEYPAY_POOL_BUDGET=30\nDEYPAY_TRUSTED_PROXY=172.30.10.8\nCORE_DATABASE_URL=postgresql://deypay_app:%s@postgres/deypay?sslmode=verify-full&sslrootcert=/opt/deypay/ca.crt\nCORE_DB_MAX_CONNECTIONS=5\n' \
        "$(cat "$config/logins/core")" > "$config/runtime.env"
    chmod 0600 "$config/runtime.env" "$config/postgres/password" "$config/backup.key" "$config/ca.key" "$config/postgres/tls.key"
    echo "Created production configuration in $config"
    echo "Next: select a verified images.env, then run: production.sh tls bootstrap"
}
tls_bootstrap() {
    require_config
    [[ ! -f $config/ingress/live/fullchain.pem || -f $config/ingress/live/BOOTSTRAP ]] || fail "A certificate is already installed. Refusing to replace it."
    local san="DNS:deypay.app,DNS:admin.deypay.app"
    openssl req -new -newkey rsa:3072 -nodes -subj "/CN=deypay.app" -keyout "$config/ingress/live/privkey.pem" -out "$config/ingress/server.csr" 2>/dev/null
    if [[ ${1:-} = --test-ca ]]; then
        printf 'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=%s\n' "$san" > "$config/ingress/server.ext"
        openssl x509 -req -days 30 -sha256 -in "$config/ingress/server.csr" -CA "$config/ca.crt" -CAkey "$config/ca.key" \
            -CAcreateserial -extfile "$config/ingress/server.ext" -out "$config/ingress/live/fullchain.pem" 2>/dev/null
    else
        openssl req -x509 -new -nodes -sha256 -days 2 -key "$config/ingress/live/privkey.pem" -subj "/CN=deypay.app" \
            -addext "subjectAltName=$san" -out "$config/ingress/live/fullchain.pem" 2>/dev/null
    fi
    rm -f "$config/ingress/server.csr" "$config/ingress/server.ext"
    chmod 0444 "$config/ingress/live/fullchain.pem" "$config/ingress/live/privkey.pem"
    touch "$config/ingress/live/BOOTSTRAP"
    echo "Installed a temporary certificate. Replace it with Let's Encrypt before customers use the site: production.sh tls issue"
}
tls_issue() {
    require_config
    command -v certbot >/dev/null || fail "Install certbot on the host. No certificate was changed."
    certbot certonly --webroot -w "$config/acme" --cert-name deypay.app \
        -d deypay.app -d admin.deypay.app --non-interactive --agree-tos --keep-until-expiring \
        -m "${DEYPAY_CERTBOT_EMAIL:?Set DEYPAY_CERTBOT_EMAIL to an operations mailbox}"
    local live=/etc/letsencrypt/live/deypay.app
    [[ -s $live/fullchain.pem && -s $live/privkey.pem ]] || fail "Certbot did not write a certificate. The previous files were kept."
    cp "$live/fullchain.pem" "$config/ingress/live/fullchain.pem"
    cp "$live/privkey.pem" "$config/ingress/live/privkey.pem"
    chmod 0444 "$config/ingress/live/fullchain.pem" "$config/ingress/live/privkey.pem"
    rm -f "$config/ingress/live/BOOTSTRAP"
    compose exec -T ingress nginx -s reload
    echo "Installed the Let's Encrypt certificate and reloaded ingress."
}
screening() {
    require_config
    local file=${1:?Expected a dataset file} until=${2:?Expected a unix validity deadline} digest now
    [[ -s $file ]] || fail "The screening dataset is missing. Nothing was changed."
    now=$(date +%s)
    [[ $until =~ ^[0-9]+$ && $until -gt $((now + 86400)) ]] || fail "The screening validity must be a unix time at least one day ahead. Nothing was changed."
    digest=$(sha256sum "$file" | cut -c1-64)
    [[ $digest =~ ^[0-9a-f]{64}$ ]] || fail "Cannot hash the screening dataset"
    cp "$file" "$config/screening/passwords.sha256"
    chmod 0444 "$config/screening/passwords.sha256"
    env_set "CORE_DEYPAY_SCREENING_FILE=/opt/deypay/screening/passwords.sha256" "CORE_DEYPAY_SCREENING_SHA256=$digest" \
        "CORE_DEYPAY_SCREENING_VALID_UNTIL_UNIX=$until" "AUTH_DEYPAY_SCREENING_FILE=/opt/deypay/screening/passwords.sha256" \
        "AUTH_DEYPAY_SCREENING_SHA256=$digest" "AUTH_DEYPAY_SCREENING_VALID_UNTIL_UNIX=$until"
    echo "Installed the screening dataset. Its digest is ${digest:0:12}… and it is valid until $until."
}
auth_release() {
    require_config
    local security=${1:?Expected a Security approval reference} product=${2:?Expected a Product approval reference} audit=${3:?Expected an audit approval reference}
    local release key
    release=$(env_get AUTH_DEYPAY_AUTH_RELEASE); [[ $release ]] || release=$(node -e 'console.log(crypto.randomUUID())')
    key=$(env_get AUTH_SIGNING_KEY); [[ $key ]] || key=$(new_password)
    [[ $key =~ ^[0-9a-f]{64}$ && $release =~ ^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] || fail "The stored release is invalid. Nothing was changed."
    env_set "AUTH_DEYPAY_AUTH_RELEASE=$release" "CORE_DEYPAY_AUTH_RELEASE=$release" "AUTH_SIGNING_KEY=$key" \
        CORE_DEYPAY_LOGIN_MODE=enabled AUTH_DEYPAY_LOGIN_MODE=enabled CORE_DEYPAY_LOGIN_ORIGIN=https://deypay.app \
        AUTH_PASSWORD_RECOVERY_ENABLED=true EMAIL_EMAIL_VERIFICATION_ENABLED=true \
        EMAIL_EMAIL_VERIFY_BASE_URL=https://deypay.app/verify-email EMAIL_PASSWORD_RESET_BASE_URL=https://deypay.app/reset-password
    {
        printf '\\set release %s\n\\set origin https://deypay.app\n\\set key %s\n\\set security %s\n\\set product %s\n\\set audit %s\n' \
            "$release" "$key" "$security" "$product" "$audit"
        cat "$root/infrastructure/postgres/production-auth-release.psql"
    } | admin -At
    local lanes; lanes=$(env_get DEYPAY_LANES)
    [[ ,$lanes, = *,auth,* ]] || lanes=${lanes:+$lanes,}auth
    env_set "DEYPAY_LANES=$lanes"
    echo "Production authentication release is active for https://deypay.app. The signing key stays in the private runtime file."
}
enable_lane() {
    local lane=$1 lanes
    lanes=$(env_get DEYPAY_LANES)
    [[ ,$lanes, = *,$lane,* ]] || lanes=${lanes:+$lanes,}$lane
    env_set "DEYPAY_LANES=$lanes"
}
custody_init() {
    require_config
    local approval=${1:?Expected an approval reference} set ref
    [[ $approval =~ ^[[:graph:]]{4,128}$ ]] || fail "Expected an approval reference. Nothing was changed."
    set=$(env_get CUSTODY_KEK)
    if [[ -z $set ]]; then
        ref="kek-$(date -u +%Y%m%d)-1"
        set="$ref=$(new_password)"
        env_set "CUSTODY_KEK=$set" CUSTODY_CUSTODY_KEY_PROTECTOR=SOFTWARE_KEK_AES256GCM
    else
        ref=${set%%=*}; ref=${ref##*,}
    fi
    compose up -d --wait --wait-timeout 90 postgres >/dev/null
    admin -v ref="$ref" -v approval="$approval" -At <<'SQL'
INSERT INTO custody.root_keys(protector, key_reference, approval_reference)
SELECT 'SOFTWARE_KEK_AES256GCM', :'ref', :'approval'
WHERE NOT EXISTS (SELECT 1 FROM custody.root_keys WHERE protector='SOFTWARE_KEK_AES256GCM' AND status='ACTIVE');
SQL
    enable_lane custody
    (set -C; umask 077; printf '%s\n' "$set" > "$config/keys/custody-kek.txt") || true
    echo "Custody KEK is registered. Copy $config/keys/custody-kek.txt offline, then remove that copy from the server after the offline copy is verified. A database dump does not contain this key."
}
admin_key() {
    require_config
    local key; key=$(env_get ADMIN_MFA_KEY); [[ $key ]] || key=$(new_password)
    [[ $key =~ ^[0-9a-f]{64}$ && $key != $(printf '0%.0s' {1..64}) ]] || fail "ADMIN_MFA_KEY is invalid. Nothing was changed."
    env_set "ADMIN_MFA_KEY=$key" ADMIN_ADMIN_ORIGIN=https://admin.deypay.app ADMIN_RECONCILIATION_ENABLED=false
    enable_lane admin
    echo "Administrative MFA key is stored in the private runtime file. Back it up with the custody key, not in a database dump."
}
admin_key_rotate() {
    require_config
    local key; key=$(new_password)
    env_set "ADMIN_MFA_KEY=$key"
    compose up -d --wait --wait-timeout 90 postgres >/dev/null
    admin -c "UPDATE admin.mfa_factors SET status = 'REVOKED', revoked_at = clock_timestamp() WHERE status <> 'REVOKED'"
    admin -c "UPDATE admin.sessions SET revoked_at = clock_timestamp(), revoke_reason = 'MFA_KEY_ROTATED' WHERE revoked_at IS NULL"
    echo "Replaced ADMIN_MFA_KEY. Existing authenticators cannot be decrypted, so every administrator must enroll again. No bypass was left in place. Back up the new key before the next restart."
}
# DEC-061: versioned AES-256-GCM keys for encrypted webhook evidence. The set is
# "vN:<64 hex>,...", newest first. The webhook listener receives the first
# (active) key; the admin process receives the whole set to open older evidence.
# These keys are independent of custody, KYC, authentication and MFA keys.
webhook_evidence_key() {
    require_config
    local action=${1:?Expected webhook-evidence-key init or rotate} set version next key
    set=$(env_get WEBHOOK_EVIDENCE_KEYS)
    case $action in
        init) [[ -z $set ]] || fail "WEBHOOK_EVIDENCE_KEYS is already set. Use rotate. Nothing was changed."
              next=1;;
        rotate) [[ $set =~ ^v[1-9][0-9]*:[0-9a-f]{64}(,v[1-9][0-9]*:[0-9a-f]{64})*$ ]] \
                    || fail "WEBHOOK_EVIDENCE_KEYS is missing or invalid. Nothing was changed."
                next=0
                for version in $(printf '%s' "$set" | tr ',' '\n' | cut -d: -f1 | tr -d v); do
                    (( version > next )) && next=$version
                done
                next=$((next + 1));;
        *) fail "Expected webhook-evidence-key init or rotate";;
    esac
    key=$(new_password)
    [[ $key =~ ^[0-9a-f]{64}$ && $key != $(printf '0%.0s' {1..64}) ]] || fail "Could not generate a key. Nothing was changed."
    env_set "WEBHOOK_EVIDENCE_KEYS=v$next:$key${set:+,$set}"
    echo "Webhook evidence key v$next is now active; earlier versions stay readable. Run keys-backup to a new offline file, then deploy or restart so the webhook listener and admin process load it."
}
registration() {
    require_config
    local terms=${1:?Expected the terms file} privacy=${2:?Expected the privacy file} wording=${3:?Expected the wording file}
    local version=${4:?Expected a document version} approval=${5:?Expected an approval reference} sql
    [[ $version =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$ ]] || fail "The document version is invalid. Nothing was changed."
    [[ $approval =~ ^[[:graph:]]{8,128}$ ]] || fail "The approval reference is invalid. Nothing was changed."
    [[ -s $terms && -s $privacy && -s $wording ]] || fail "Each legal file must be non-empty. Nothing was changed."
    compose up -d --wait --wait-timeout 90 postgres >/dev/null
    sql=$(mktemp)
    python3 - "$terms" "$privacy" "$wording" "$sql" <<'PY'
import pathlib, secrets, sys
terms, privacy, wording, dest = sys.argv[1:]
tag = "L" + secrets.token_hex(8)
def body(path):
    text = pathlib.Path(path).read_bytes()
    if b"\0" in text:
        raise SystemExit("legal files must be text")
    marker = f"${tag}$".encode()
    if marker in text:
        raise SystemExit("a legal file collides with the quote tag")
    return (marker + text + marker).decode()
pathlib.Path(dest).write_text(
    "INSERT INTO customers.legal_document_revisions(document_id, version, edition, title, content) VALUES\n"
    " ('DEP-LEG-001', :'version', 'final', 'Terms of Service', " + body(terms) + "),\n"
    " ('DEP-LEG-002', :'version', 'final', 'Privacy Notice', " + body(privacy) + "),\n"
    " ('DEP-LEG-003', :'version', 'final', 'Registration wording', " + body(wording) + ");\n"
    "WITH release AS (\n"
    "    INSERT INTO customers.registration_legal_releases(scope, terms_version, privacy_version, wording_version, approval_reference, published_at)\n"
    "    VALUES ('published', :'version', :'version', :'version', :'approval', clock_timestamp())\n"
    "    RETURNING id\n"
    ")\n"
    "INSERT INTO customers.current_registration_release(scope, release_id)\n"
    "SELECT 'published', id FROM release\n"
    "ON CONFLICT (scope) DO UPDATE SET release_id = EXCLUDED.release_id;\n"
    "UPDATE customers.registration_activation SET scope = 'published';\n",
    encoding="utf-8")
PY
    admin -v version="$version" -v approval="$approval" < "$sql"
    rm -f "$sql"
    env_set CORE_DEYPAY_REGISTRATION_MODE=published
    echo "Published registration is installed for version $version. Restart the API so the mode is read. Verification email is delivered only after the email lane has Brevo credentials."
}
provider_env() {
    require_config
    compose up -d --wait --wait-timeout 90 postgres >/dev/null
    local have; have=$(admin -At -c "SELECT coalesce((SELECT environment FROM integrations.provider_environment), '')")
    if [[ $have = production ]]; then echo "Provider environment already declared: production."; return; fi
    [[ -z $have ]] || fail "This database is declared $have. A declaration is never changed."
    admin -c "INSERT INTO integrations.provider_environment(environment) VALUES ('production')"
    echo "Declared the provider environment: production (permanent)."
}
payments() {
    require_config
    local approval=${1:?Expected an approval reference}
    [[ $approval =~ ^[[:graph:]]{4,256}$ ]] || fail "Expected an approval reference"
    compose up -d --wait --wait-timeout 90 postgres >/dev/null
    admin -v approval_reference="$approval" < "$root/infrastructure/postgres/payments-v1-configuration.psql"
    echo "Applied the V1 payment configuration. No revenue wallet was created. Supply wallet identifiers under change control when they exist."
}
# DEC-058: one service's DeyPay fee, retire-and-insert, under a change reference.
pricing() {
    require_config
    local operation=${1:-} expected=${2:-} next=${3:-} approval=${4:-} mode=${5:-}
    [[ $operation =~ ^(ONRAMP|OFFRAMP|PAY_ANYONE|CONVERSION)$ ]] || fail "Expected ONRAMP, OFFRAMP, PAY_ANYONE or CONVERSION"
    [[ $expected =~ ^[0-9]{1,5}$ && $next =~ ^[0-9]{1,5}$ ]] || fail "Expected the current and new fee in whole basis points"
    [[ $approval =~ ^[[:graph:]]{4,256}$ ]] || fail "Expected an approval reference"
    [[ -z $mode || $mode == dry-run ]] || fail "The only option is dry-run"
    compose up -d --wait --wait-timeout 90 postgres >/dev/null
    admin -v operation_type="$operation" -v expected_bps="$expected" -v developer_fee_bps="$next" \
        -v approval_reference="$approval" -v dry_run="$([[ $mode == dry-run ]] && echo yes || echo no)" \
        < "$root/infrastructure/postgres/pricing-change.psql"
}
select_release() {
    local file=${1:?Expected a verified images.env}
    [[ -f $config/runtime.env ]] || fail "Run production.sh init first"
    node "$root/scripts/production-deploy.mjs" manifest --file "$file" >/dev/null
    cp "$file" "$config/images.env"
    echo "Selected $(awk -F= '$1=="REVISION"{print $2}' "$file")."
}
up() {
    require_config
    node --input-type=module -e '
      import { execFileSync } from "node:child_process";
      import { verify } from "./infrastructure/runtime/verify-release.mjs";
      const data = execFileSync("docker", ["compose","-p",process.argv[1],"--env-file",process.env.DEYPAY_DOCKER_CONFIG+"/images.env","-f","infrastructure/production/compose.yaml","config","--format","json"],{stdio:["ignore","pipe","inherit"]});
      const model = JSON.parse(data);
      verify(model, Number(model.services.api.environment.DEYPAY_POOL_BUDGET ?? 30), Number(process.env.PG_CONNECTIONS ?? 48));
      const { database, provider_egress: egress } = model.networks;
      if (!database.internal || !egress || egress.internal || !("provider_egress" in model.services.api.networks)
          || Object.keys(model.services.postgres.networks).join() !== "database"
          || ["ingress", "frontend"].some(name => "provider_egress" in model.services[name].networks))
        throw new Error("Expected an isolated database and an API-only outbound bridge");
      const published = (model.services.ingress.ports ?? []).map(port => String(port.published ?? ""));
      if (!published.includes("80") || !published.includes("443")) throw new Error("Ingress must publish HTTP and HTTPS");
      for (const name of ["api","frontend","postgres"]) if ((model.services[name].ports ?? []).length) throw new Error(name + " publishes a port");
    ' "$project"
    compose up -d --wait --wait-timeout 180
}
curl_public() {
    local args=(--silent --show-error --max-time 20)
    # The temporary test certificate is signed by the installation CA. Let's Encrypt uses the public trust store.
    if [[ -f $config/ingress/live/BOOTSTRAP ]]; then args+=(--cacert "$config/ca.crt"); fi
    curl "${args[@]}" "$@"
}
health() {
    require_config
    compose exec -T api /usr/local/bin/probe.sh
    local code
    code=$(curl_public --resolve deypay.app:443:127.0.0.1 -o /dev/null -w '%{http_code}' https://deypay.app/login || true)
    echo "customer login: $code"
    [[ $code = 200 ]]
}
# OpenSSL enc does not implement AES-GCM. CMS password-based AES-256-GCM does.
# The backup key is 32 random bytes in hex. It is the AES-256 key-wrap KEK of a
# CMS AuthEnvelopedData recipient: password recipients cannot wrap under GCM.
backup_key() { tr -d "\r\n" < "$config/backup.key"; }
seal() { openssl cms -encrypt -aes-256-gcm -binary -outform DER -in "$1" -out "$2" -secretkey "$(backup_key)" -secretkeyid 01; }
unseal() { openssl cms -decrypt -binary -inform DER -in "$1" -out "$2" -secretkey "$(backup_key)" -secretkeyid 01; }
backup() {
    require_config
    local stamp dest plain
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    dest=$config/backups/deypay-$stamp.dump.enc
    plain=$config/backups/$stamp.dump
    exec 8>>"$config/deploy.lock"
    flock -s -w 60 8 || fail "A deployment is in progress. The backup was not started."
    ( set -C; pg pg_dump --format=custom > "$plain" )
    if ! seal "$plain" "$dest"; then rm -f "$plain" "$dest"; fail "Backup encryption failed. The plaintext dump was removed."; fi
    rm -f "$plain"
    unseal "$dest" "$plain"
    pg pg_restore --list < "$plain" >/dev/null
    rm -f "$plain"
    if [[ ${DEYPAY_BACKUP_DEST:-} ]]; then
        mkdir -p "$DEYPAY_BACKUP_DEST"
        cp "$dest" "$DEYPAY_BACKUP_DEST/"
    fi
    echo "Wrote an encrypted backup. Verify it with: production.sh restore $dest deypay_restore_check"
}
restore() {
    require_config
    local dump=${1:?Expected an encrypted backup} dest=${2:?Expected a new deypay_restore_* database} plain
    [[ $dest =~ ^deypay_restore_[a-z0-9_]{1,40}$ ]] || fail "Restore only creates a new deypay_restore_* database. The live database was not changed."
    plain=$(mktemp)
    chmod 0600 "$plain"
    unseal "$dump" "$plain"
    pg pg_restore --list < "$plain" >/dev/null
    admin -c "CREATE DATABASE $dest TEMPLATE template0 CONNECTION LIMIT 0"
    admin -c "REVOKE ALL ON DATABASE $dest FROM PUBLIC"
    pg pg_restore --exit-on-error --single-transaction --dbname="$dest" < "$plain"
    rm -f "$plain"
    admin -d "$dest" -Atc 'SELECT version FROM _sqlx_migrations WHERE success ORDER BY version DESC LIMIT 1'
    echo "Restored $dest for verification. The live database was not changed. After a real recovery, end customer and administrator sessions and reconcile before anyone transacts."
}
keys_backup() {
    require_config
    local dest=${1:?Expected a new file outside the database backup directory}
    [[ $dest != "$config/backups/"* ]] || fail "Keep key backups separate from database dumps."
    [[ ! -e $dest ]] || fail "Refusing to overwrite $dest"
    ( set -C; umask 077
      awk -F= '$1=="CUSTODY_KEK" || $1=="KYC_EVIDENCE_KEYS" || $1=="WEBHOOK_EVIDENCE_KEYS" || $1=="ADMIN_MFA_KEY" || $1=="AUTH_SIGNING_KEY"' "$config/runtime.env" \
        | openssl cms -encrypt -aes-256-gcm -binary -outform DER -out "$dest" -secretkey "$(backup_key)" -secretkeyid 01 )
    echo "Wrote an encrypted key backup. Store it offline. Losing it makes sealed custody keys, encrypted webhook evidence and administrator authenticators unreadable."
}
hold_lock() {
    require_config
    exec 9>"$config/deploy.lock"
    flock -n 9 || fail "Another deployment is in progress. Nothing was changed."
}
deploy() {
    require_engine
    local incoming=${1:?Expected a verified images.env}
    require_config
    node "$root/scripts/production-deploy.mjs" manifest --file "$incoming" >/dev/null
    hold_lock
    local before after
    before=$(mktemp); after=$(mktemp)
    schema_versions | tr '\n' ' ' > "$before"
    local incompatible="$root/infrastructure/production/incompatible-migrations.txt"
    if [[ -f $incompatible ]]; then
        local version
        local -a maintenance=()
        if [[ ${DEYPAY_MAINTENANCE:-} = 1 ]]; then maintenance=(--maintenance); fi
        {
            printf '%s\n' "${DEYPAY_PENDING_MIGRATIONS:-}"
            while read -r version; do
                if [[ $version =~ ^[0-9]+$ ]] && ! grep -qw "$version" "$before"; then
                    printf '%s\n' "$version"
                fi
            done < "$incompatible"
        } > "$config/pending-migrations.txt"
        node "$root/scripts/production-deploy.mjs" gate --pending "$config/pending-migrations.txt" \
            --incompatible "$incompatible" "${maintenance[@]}" || fail "Pending incompatible migration requires maintenance"
    fi
    local line
    while IFS= read -r line; do
        case $line in
            DEYPAY_API_IMAGE=*|DEYPAY_FRONTEND_IMAGE=*|POSTGRES_IMAGE=*|NGINX_IMAGE=*) pull_image "${line#*=}";;
        esac
    done < "$incoming"
    cp "$config/images.env" "$config/images.env.previous"
    cp "$incoming" "$config/images.env"
    set -a; source "$config/images.env"; set +a
    if [[ ${DEYPAY_MAINTENANCE:-} = 1 ]]; then compose stop api; fi
    compose up -d --wait --wait-timeout 120 postgres
    migrate
    schema_versions | tr '\n' ' ' > "$after"
    compose up -d --no-deps --wait --wait-timeout 180 frontend
    compose up -d --no-deps --wait --wait-timeout 180 api
    compose up -d --no-deps --wait --wait-timeout 120 ingress
    local decision=record
    if ! health; then
        if node "$root/scripts/production-deploy.mjs" rollback --previous "$before" --applied "$after"; then
            decision=record
        else
            local code=$?
            if [[ $code = 10 ]]; then
                cp "$config/images.env.previous" "$config/images.env"
                set -a; source "$config/images.env"; set +a
                compose up -d --no-deps --wait --wait-timeout 180 frontend
                compose up -d --no-deps --wait --wait-timeout 180 api
                compose up -d --no-deps --wait --wait-timeout 120 ingress
                echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $REVISION rolled-back" >> "$config/releases.log"
                echo "Application images were returned to the previous revision. The database was not restored."
                exit 10
            fi
            echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $REVISION failed-schema-kept" >> "$config/releases.log"
            echo "Health failed after a migration. The new images are still running and the database was not restored."
            exit 11
        fi
    fi
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $REVISION deployed" >> "$config/releases.log"
    echo "Deployed $REVISION."
}
rollback() {
    require_engine
    require_config
    [[ -f $config/images.env.previous ]] || fail "No previous revision is recorded."
    hold_lock
    local current previous
    current=$(schema_versions | tr '\n' ' ')
    cp "$config/images.env" "$config/images.env.failed"
    cp "$config/images.env.previous" "$config/images.env"
    set -a; source "$config/images.env"; set +a
    # The previous manifest does not carry its migration list. Refuse when the
    # owner has not confirmed the schema is still the one that image served.
    if [[ ${DEYPAY_ROLLBACK_SCHEMA_OK:-} != yes ]]; then
        cp "$config/images.env.failed" "$config/images.env"
        fail "Refusing to roll back images until you confirm the live schema is still served by that image. The database was not restored. Set DEYPAY_ROLLBACK_SCHEMA_OK=yes only when no newer migration was applied."
    fi
    pull_image "$DEYPAY_API_IMAGE" && pull_image "$DEYPAY_FRONTEND_IMAGE"
    compose up -d --no-deps --wait --wait-timeout 180 frontend
    compose up -d --no-deps --wait --wait-timeout 180 api
    compose up -d --no-deps --wait --wait-timeout 120 ingress
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $REVISION rolled-back schema-confirmed" >> "$config/releases.log"
    echo "Rolled back to $REVISION. The database was not restored. Current schema versions: $current"
}
monitor() {
    require_config
    local fail=0
    curl_public --fail --resolve deypay.app:443:127.0.0.1 https://deypay.app/login >/dev/null || { echo "customer origin unavailable"; fail=1; }
    curl_public --fail --resolve admin.deypay.app:443:127.0.0.1 https://admin.deypay.app/admin/sign-in >/dev/null || { echo "admin origin unavailable"; fail=1; }
    compose exec -T api /usr/local/bin/probe.sh >/dev/null || { echo "backend not ready"; fail=1; }
    compose exec -T postgres pg_isready -q -d deypay -U postgres || { echo "postgres not ready"; fail=1; }
    local disk; disk=$(df -P / | awk 'NR==2 { gsub(/%/,"",$5); print $5 }')
    [[ ${disk:-100} -lt 90 ]] || { echo "disk ${disk}%"; fail=1; }
    local cert=$config/ingress/live/fullchain.pem
    if [[ -f $cert ]]; then
        openssl x509 -checkend $((14 * 86400)) -noout -in "$cert" || { echo "certificate expires within 14 days"; fail=1; }
    fi
    local newest; newest=$(ls -1t "$config/backups"/deypay-*.dump.enc 2>/dev/null | head -n 1 || true)
    if [[ -n $newest ]]; then
        local age=$(( $(date +%s) - $(date -r "$newest" +%s) ))
        [[ $age -lt 90000 ]] || { echo "newest backup is older than 25 hours"; fail=1; }
    else
        echo "no encrypted backup yet"; fail=1
    fi
    mapfile -t counts < <(admin -At <<'SQL'
SELECT count(*) FROM admin.auth_events
 WHERE event IN ('ACCOUNT_LOCKED','MFA_REPLAY_REFUSED') AND created_at > clock_timestamp() - interval '15 minutes';
SELECT count(*) FROM operations.reconciliation_cases WHERE status <> 'RESOLVED';
SELECT concat(p.provider_code,' ',k.op,' ',coalesce(s.failure,
    CASE WHEN k.op='HISTORY' AND s.resume_page>2 THEN 'SCANNING' WHEN last_read.at IS NULL THEN 'UNVERIFIED' WHEN last_read.at<now()-k.cadence THEN 'STALE' ELSE 'OK' END),
    ' retry ',coalesce(s.retry_at::text,'none'))
FROM payments.revenue_wallets w JOIN integrations.providers p ON p.id=w.provider_id
CROSS JOIN (VALUES ('VERIFY',interval '12 hours'),('BALANCE',interval '10 minutes'),('HISTORY',interval '5 minutes')) k(op,cadence)
LEFT JOIN payments.revenue_sync s ON s.wallet_id=w.id AND s.operation=k.op
CROSS JOIN LATERAL (SELECT coalesce(s.succeeded_at,CASE
    WHEN k.op='VERIFY' AND w.verification_status='VERIFIED' THEN w.verified_at
    END) AS at) last_read
WHERE w.retired_at IS NULL;
SQL
) || fail=1
    [[ ${counts[0]:-1} = 0 ]] || { echo "administrative lock or MFA replay events in the last 15 minutes"; fail=1; }
    echo "open reconciliation cases: ${counts[1]:-unknown}"
    local observation
    for observation in "${counts[@]:2}"; do echo "corporate read $observation"; done
    # DEC-057: quote queue wait, provider time, causes and any provider pause.
    echo "quotes $(admin -At < "$root/infrastructure/production/quote-health.psql" || echo unknown)"
    echo "notifications $(admin -At < "$root/infrastructure/production/notification-health.psql" || echo unknown)"
    # Read the logs first: grep -q closing the pipe early would fail the pipeline
    # under pipefail and hide the very line it found.
    local recent; recent=$(compose logs --since 15m api 2>/dev/null || true)
    if grep -q "A required process exited" <<<"$recent"; then echo "a worker exited"; fail=1; fi
    if [[ $fail != 0 && -n ${DEYPAY_ALERT_WEBHOOK:-} ]]; then
        curl --silent --show-error --max-time 10 --data-binary 'deypay monitor failed' "$DEYPAY_ALERT_WEBHOOK" >/dev/null || true
    fi
    [[ $fail = 0 ]] || exit 1
    echo "monitor ok"
}
cmd=${1:-}; shift || true
case "$cmd" in
    init) init;;
    select) select_release "$@";;
    tls) case ${1:-} in bootstrap) shift; tls_bootstrap "$@";; issue) tls_issue;; *) fail "Expected tls bootstrap or tls issue";; esac;;
    provision) require_config; provision_logins;;
    set-env) require_config; env_set "$@";;
    screening) require_config; screening "$@";;
    auth-release) auth_release "$@";;
    admin-key) case ${1:-} in rotate) shift; admin_key_rotate;; *) admin_key;; esac;;
    webhook-evidence-key) webhook_evidence_key "$@";;
    registration) registration "$@";;
    custody-kek) case ${1:-} in init) shift; custody_init "$@";; *) fail "Expected custody-kek init APPROVAL";; esac;;
    admin-bootstrap)
        require_config; admin_key
        email=${1:?Expected an email} name=${2:?Expected a name} roles=${3:?Expected roles} approval=${4:?Expected an approval reference}
        network=$(docker network ls -q --filter "label=com.docker.compose.project=$project" --filter "label=com.docker.compose.network=database")
        envfile=$(mktemp)
        python3 - "$config/postgres/password" "$envfile" <<'PY'
import sys
secret = open(sys.argv[1], encoding="utf-8").read().strip()
open(sys.argv[2], "w", encoding="utf-8").write(
    "ADMIN_ORIGIN=https://admin.deypay.app\n"
    "DEYPAY_ADMIN_BOOTSTRAP_DATABASE_URL=postgresql://postgres:"
    + secret
    + "@postgres/deypay?sslmode=verify-full&sslrootcert=/opt/deypay/ca.crt\n")
PY
        chmod 0600 "$envfile"
        docker run --rm --user 10115:10115 --network "$network" \
            --mount "type=bind,source=$config/ca.crt,target=/opt/deypay/ca.crt,readonly" \
            --read-only --cap-drop ALL --security-opt no-new-privileges \
            --env-file "$envfile" \
            --entrypoint /usr/local/bin/deypay-admin "$DEYPAY_API_IMAGE" \
            bootstrap --email "$email" --name "$name" --roles "$roles" --approval "$approval"
        rm -f "$envfile";;
    admin-recover)
        require_config
        email=${1:?Expected an email} approval=${2:?Expected an approval reference}
        network=$(docker network ls -q --filter "label=com.docker.compose.project=$project" --filter "label=com.docker.compose.network=database")
        envfile=$(mktemp)
        python3 - "$config/postgres/password" "$envfile" <<'PY'
import sys
secret = open(sys.argv[1], encoding="utf-8").read().strip()
open(sys.argv[2], "w", encoding="utf-8").write(
    "ADMIN_ORIGIN=https://admin.deypay.app\n"
    "DEYPAY_ADMIN_BOOTSTRAP_DATABASE_URL=postgresql://postgres:"
    + secret
    + "@postgres/deypay?sslmode=verify-full&sslrootcert=/opt/deypay/ca.crt\n")
PY
        chmod 0600 "$envfile"
        docker run --rm --user 10115:10115 --network "$network" \
            --mount "type=bind,source=$config/ca.crt,target=/opt/deypay/ca.crt,readonly" \
            --read-only --cap-drop ALL --security-opt no-new-privileges \
            --env-file "$envfile" \
            --entrypoint /usr/local/bin/deypay-admin "$DEYPAY_API_IMAGE" \
            recover --email "$email" --approval "$approval"
        rm -f "$envfile";;
    provider-env) provider_env;;
    payments) payments "$@";;
    pricing) pricing "$@";;
    up) up;;
    health) health;;
    schema) require_config; schema_versions;;
    backup) backup;;
    restore) restore "$@";;
    keys-backup) keys_backup "$@";;
    deploy) deploy "$@";;
    rollback) rollback "$@";;
    monitor) monitor;;
    stats) require_config; docker stats --no-stream $(compose ps -q);;
    *) fail "Expected init, select, tls, provision, set-env, screening, auth-release, registration, admin-key, admin-bootstrap, admin-recover, provider-env, payments, pricing, up, health, backup, restore, keys-backup, deploy, rollback, monitor or stats";;
esac
