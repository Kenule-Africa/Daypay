#!/bin/sh
set -eu
# The orchestrator only mounts the files assigned to this identity.
case "$1:${WORKER_MODE:-}" in
    deypay-api:|deypay-auth:|deypay-worker:deposits) allowed=" DATABASE_URL " ;;
    deypay-provider-webhooks:|deypay-worker:provider) allowed=" DATABASE_URL ONSWITCH_SERVICE_KEY " ;;
    deypay-worker:email) allowed=" DATABASE_URL RESEND_API_KEY EMAIL_VERIFY_TOKEN_KEY PASSWORD_RESET_TOKEN_KEY " ;;
    *) echo "Unexpected release entrypoint or worker mode" >&2; exit 1 ;;
esac
for name in DATABASE_URL ONSWITCH_SERVICE_KEY RESEND_API_KEY EMAIL_VERIFY_TOKEN_KEY PASSWORD_RESET_TOKEN_KEY; do
    path="/run/secrets/$name"
    if [ -f "$path" ]; then
        case "$allowed" in *" $name "*) ;; *) echo "Unexpected secret mount for this identity" >&2; exit 1 ;; esac
        value=$(cat "$path")
        [ -n "$value" ] || { echo "Empty runtime secret: $name" >&2; exit 1; }
        export "$name=$value"
        unset value
    fi
done
exec "$@"
