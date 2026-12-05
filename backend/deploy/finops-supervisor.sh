#!/bin/bash
# deypay-finops: the restricted financial-operations deployment
# (docs/engineering/RUNTIME.md, DECISIONS.md 2026-12-05).
#
# One container, several identities. This supervisor is the only root process.
# It starts each process in FINOPS_PROCESSES under its own Unix account with no
# capabilities, no supplementary groups and no_new_privs, giving it only its
# own database login and secrets:
#
#   custody      UID 10111  deypay-custody-signer: KEK file, signer login and,
#                           with provisioning, the OnSwitch key
#   deposits     UID 10107  deypay-worker (deposits): processor login only
#   withdrawals  UID 10109  deypay-worker (withdrawals): executor login, OnSwitch key
#   chain        UID 10110  deypay-worker (chain): observer login, RPC endpoints
#
# A process cannot read another's environment (/proc/<pid>/environ) or files.
# Secrets arrive only as environment variables, which only root can read here;
# a platform secret file would be readable by every account, so any file under
# /etc/secrets refuses startup. The KEK arrives as CUSTODY_KEK_BASE64 and is
# written to a 0400 file that only the custody account can read.
#
# Any process exiting unexpectedly stops the others and fails the container,
# so the platform restarts every process together. SIGTERM/SIGINT drains each
# process (its own SHUTDOWN_GRACE_SECONDS) and exits 0 when all drained.
set -euo pipefail
shopt -s nullglob

log() { printf '{"level":"%s","target":"deypay_finops","message":"%s"}\n' "$1" "$2" >&2; }
refuse() { log ERROR "$1"; exit 2; }

declare -A UIDS=([custody]=10111 [deposits]=10107 [withdrawals]=10109 [chain]=10110 [provider]=10105)
declare -A DATABASE=([custody]=CUSTODY_DATABASE_URL [deposits]=DEPOSITS_DATABASE_URL
    [withdrawals]=WITHDRAWALS_DATABASE_URL [chain]=CHAIN_DATABASE_URL [provider]=PROVIDER_DATABASE_URL)
ONSWITCH=(ONSWITCH_ENABLED ONSWITCH_ENVIRONMENT ONSWITCH_SERVICE_KEY ONSWITCH_TIMEOUT_SECONDS)

[[ "$(id -u)" == 0 ]] || refuse "The supervisor must start as root to separate process identities"
command -v setpriv >/dev/null || refuse "setpriv is unavailable; identities cannot be separated"

# Configuration that belongs to the public core, the standalone worker or the
# file-based KEK path: present here it means a misrouted secret or identity.
for name in DATABASE_URL DB_MAX_CONNECTIONS WORKER_MODE RUNTIME_PROFILE CUSTODY_KEK_FILE CUSTODY_KEK_SOURCE \
    DEYPAY_AUTH_DATABASE_URL DEYPAY_AUTH_SIGNING_KEY DEYPAY_AUTH_SIGNING_KEY_FILE WEBHOOKS_DATABASE_URL RECOVERY_EMAIL_DATABASE_URL \
    EMAIL_DATABASE_URL RESEND_API_KEY EMAIL_VERIFY_TOKEN_KEY PASSWORD_RESET_TOKEN_KEY; do
    [[ -v $name ]] && refuse "$name does not belong to the financial-operations deployment"
done
for entry in /etc/secrets/* /etc/secrets/.[!.]*; do
    refuse "Secret files are refused: every process account could read them; use environment variables"
done

declare -A listed=()
IFS=',' read -r -a requested <<< "${FINOPS_PROCESSES:-}"
for role in "${requested[@]}"; do
    [[ -n "$role" && -v "UIDS[$role]" ]] || refuse "FINOPS_PROCESSES names an unknown process"
    [[ -v "listed[$role]" ]] && refuse "FINOPS_PROCESSES names a process twice"
    listed[$role]=1
done
((${#listed[@]})) || refuse "FINOPS_PROCESSES must name at least one of custody, deposits, withdrawals, chain, provider"

# Every listed process has its own login; no unlisted process leaves a credential.
logins=()
for role in custody deposits withdrawals chain provider; do
    variable=${DATABASE[$role]}
    if [[ -v "listed[$role]" ]]; then
        [[ -n "${!variable:-}" ]] || refuse "$variable is required for the $role process"
        for other in "${logins[@]}"; do
            [[ "$other" != "${!variable}" ]] || refuse "Each financial process needs its own database login"
        done
        logins+=("${!variable}")
    else
        [[ -v $variable ]] && refuse "$variable is set but $role is not in FINOPS_PROCESSES"
    fi
done
unset logins other
if [[ ! -v listed[custody] ]]; then
    for name in CUSTODY_KEK_BASE64 CUSTODY_KEY_PROTECTOR CUSTODY_PROVISIONING_ENABLED ONSWITCH_WALLET_CALLBACK_URL; do
        [[ -v $name ]] && refuse "$name is set but custody is not in FINOPS_PROCESSES"
    done
fi
if [[ ! -v listed[chain] ]]; then
    for name in POLYGON_RPC_URL SOLANA_RPC_URL; do
        [[ -v $name ]] && refuse "$name is set but chain is not in FINOPS_PROCESSES"
    done
fi
# The OnSwitch key reaches only custody (when provisioning) and withdrawals.
provisioning=false
[[ -v listed[custody] && "${CUSTODY_PROVISIONING_ENABLED:-false}" == true ]] && provisioning=true

# The KEK: decoded once into a file only the custody account can read.
umask 077
install -d -m 0711 -o 0 -g 0 /run/deypay
if [[ -v listed[custody] ]]; then
    [[ -n "${CUSTODY_KEK_BASE64:-}" ]] || refuse "CUSTODY_KEK_BASE64 is required for the custody process"
    install -d -m 0700 -o "${UIDS[custody]}" -g "${UIDS[custody]}" /run/deypay/custody
    kek=/run/deypay/custody/kek
    rm -f "$kek"
    printf '%s' "$CUSTODY_KEK_BASE64" | base64 -d > "$kek" 2>/dev/null || refuse "CUSTODY_KEK_BASE64 is not valid base64"
    [[ -s "$kek" ]] || refuse "CUSTODY_KEK_BASE64 decodes to nothing"
    chown "${UIDS[custody]}:${UIDS[custody]}" "$kek"
    chmod 0400 "$kek"
    unset CUSTODY_KEK_BASE64
fi

# Builds one process's environment from scratch, then drops to its account.
launch() {
    local role=$1 name
    local -A env=([PATH]=/usr/local/bin:/usr/bin:/bin [HOME]=/nonexistent)
    copy() { for name in "$@"; do [[ -v $name ]] && env[$name]=${!name}; done; return 0; }
    copy APP_ENV LOG_LEVEL SHUTDOWN_GRACE_SECONDS
    local variable=${DATABASE[$role]} cap=${role^^}_DB_MAX_CONNECTIONS
    env[DATABASE_URL]=${!variable}
    env[DB_MAX_CONNECTIONS]=${!cap:-2}
    local command=(/usr/local/bin/deypay-worker)
    case $role in
        custody)
            command=(/usr/local/bin/deypay-custody-signer)
            env[CUSTODY_KEK_FILE]=/run/deypay/custody/kek
            copy CUSTODY_KEY_PROTECTOR CUSTODY_POLL_SECONDS CUSTODY_PROVISIONING_ENABLED
            [[ $provisioning == true ]] && copy "${ONSWITCH[@]}" ONSWITCH_WALLET_CALLBACK_URL
            ;;
        provider)
            env[WORKER_MODE]=provider
            copy WORKER_POLL_MS PROVIDER_WORKER_CONCURRENCY "${ONSWITCH[@]}"
            ;;
        deposits)
            env[WORKER_MODE]=deposits
            copy WORKER_POLL_MS DEPOSIT_CREDITING_ENABLED DEPOSIT_CREDITING_BATCH
            ;;
        withdrawals)
            env[WORKER_MODE]=withdrawals
            copy WORKER_POLL_MS WITHDRAWAL_EXECUTION_ENABLED WITHDRAWAL_EXECUTION_BATCH "${ONSWITCH[@]}"
            ;;
        chain)
            env[WORKER_MODE]=chain
            copy WORKER_POLL_MS CHAIN_OBSERVER_ENABLED CHAIN_OBSERVER_BATCH POLYGON_RPC_URL SOLANA_RPC_URL \
                CHAIN_RPC_TIMEOUT_SECONDS
            ;;
    esac
    # Nothing inherited survives: only the names chosen above are exported.
    for name in $(compgen -e); do unset "$name" 2>/dev/null || true; done
    for name in "${!env[@]}"; do export "$name=${env[$name]}"; done
    local id=${UIDS[$role]}
    exec setpriv --reuid="$id" --regid="$id" --clear-groups --no-new-privs --inh-caps=-all -- "${command[@]}"
}

declare -A running=()
stopping=0
stop_all() {
    stopping=1
    local pid
    for pid in "${!running[@]}"; do kill -TERM "$pid" 2>/dev/null || true; done
}
trap stop_all TERM INT

for role in custody deposits withdrawals chain provider; do
    [[ -v "listed[$role]" ]] || continue
    (trap - TERM INT; launch "$role") &
    running[$!]=$role
    log INFO "Started $role as UID ${UIDS[$role]}"
done

status=0
while ((${#running[@]})); do
    exited=
    set +e
    wait -n -p exited "${!running[@]}"
    code=$?
    set -e
    # A signal interrupted the wait and its trap ran; bash then leaves the -p
    # variable unset, so it is read with a default under set -u.
    [[ -n "${exited:-}" ]] || continue
    role=${running[$exited]}
    unset "running[$exited]"
    if ((stopping)); then
        ((code == 0)) || { status=1; log ERROR "$role did not drain cleanly ($code)"; }
    else
        status=1
        log ERROR "$role exited unexpectedly ($code); stopping every process"
        stop_all
    fi
done
((status == 0)) && log INFO "Every financial process drained"
exit "$status"
