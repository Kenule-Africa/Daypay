#!/bin/sh
# Prepare persistent WAL and base-backup directories, then the shared entrypoint.
set -eu
install -d -m 0700 -o postgres -g postgres /var/lib/postgresql/wal-archive /var/lib/postgresql/backup
exec /bin/sh /opt/deypay/postgres.sh "$@"
