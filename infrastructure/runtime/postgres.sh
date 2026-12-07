#!/bin/sh
set -eu
# Copy off the Windows bind mount before enforcing PostgreSQL key permissions.
install -d -m 0700 -o postgres -g postgres /run/postgres-tls
install -m 0400 -o postgres -g postgres /bootstrap/tls.key /run/postgres-tls/tls.key
install -m 0444 /bootstrap/tls.crt /run/postgres-tls/tls.crt
exec docker-entrypoint.sh "$@"
