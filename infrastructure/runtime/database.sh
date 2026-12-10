#!/bin/sh
# Run from the repository root on the protected administrator host.
# PG* variables/PGSERVICE select the target for psql. DATABASE_URL is SQLx-only.
set -eu
psql_admin() { psql -X --set=ON_ERROR_STOP=1 "$@"; }
case "${1:-}" in
    roles)
        for module in auth ledger wallet payments provider custody deposit withdrawal compliance admin; do
            psql_admin -f "infrastructure/postgres/$module-roles.psql"
        done ;;
    migrate)
        : "${DATABASE_URL:?Set the migration URL through the secret store}"
        sqlx migrate run --source backend/migrations
        sqlx migrate info --source backend/migrations ;;
    grants)
        for module in phase-two registration profile email-verification-api username-availability public-admission auth ledger wallet payments provider custody deposit withdrawal compliance admin; do
            if [ "${PGDATABASE:-}" = deypay_staging ] && [ "${PGUSER:-}" = deypay_staging_user ]; then
                psql_admin -f infrastructure/postgres/staging-admin.psql -f "infrastructure/postgres/$module-grants.psql"
            else
                psql_admin -f "infrastructure/postgres/$module-grants.psql"
            fi
        done ;;
    registry)
        # The verified stablecoin registry (networks, token contracts, provider
        # mappings). It enables nothing; activation stays a separate approved step.
        psql_admin -f infrastructure/postgres/stablecoin-registry.psql ;;
    email-grants)
        : "${EMAIL_WORKER_LOGIN:?Supply the dedicated email login}"
        for module in email-verification password-recovery notification-mailer; do
            psql_admin --single-transaction -v worker_role="$EMAIL_WORKER_LOGIN" -f "infrastructure/postgres/$module-worker-grants.psql"
        done ;;
    *) echo 'Usage: database.sh roles|migrate|grants|registry|email-grants' >&2; exit 64 ;;
esac
