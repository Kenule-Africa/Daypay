#!/bin/sh
set -eu
# The KEK reaches the signer only as a file (CUSTODY_KEK_FILE), never as an
# environment variable. A hosting platform's secret mount may be readable more
# widely than the signer needs, so CUSTODY_KEK_SOURCE names that mount and this
# copies it into a private file: a fresh 0700 directory, the file 0400, owned
# by the signer's account. The signer validates the contents and refuses to
# start on any malformed line.
if [ -n "${CUSTODY_KEK_SOURCE:-}" ]; then
    [ -f "$CUSTODY_KEK_SOURCE" ] && [ -r "$CUSTODY_KEK_SOURCE" ] || {
        echo "CUSTODY_KEK_SOURCE is not a readable file" >&2; exit 1; }
    umask 077
    private=$(mktemp -d)
    cp "$CUSTODY_KEK_SOURCE" "$private/kek"
    chmod 0400 "$private/kek"
    CUSTODY_KEK_FILE="$private/kek"
    export CUSTODY_KEK_FILE
    unset CUSTODY_KEK_SOURCE
fi
[ -n "${CUSTODY_KEK_FILE:-}" ] && [ -r "$CUSTODY_KEK_FILE" ] || {
    echo "CUSTODY_KEK_FILE (or CUSTODY_KEK_SOURCE) must name the KEK file" >&2; exit 1; }
exec "$@"
