#!/usr/bin/env bash
# Print the host checks for the production server. This does not connect to
# prod01 and it does not disable password SSH. Apply is refused until a
# successful key login has been recorded at /var/lib/deypay/production/ssh-key-verified.
set -euo pipefail
mode=${1:-check}
note() { printf '%s\n' "$*"; }
note "Host checks (nothing is changed in check mode):"
note "- Ubuntu unattended-upgrades enabled"
note "- time synchronized (timedatectl NTP)"
note "- firewall allows 22, 80 and 443 only"
note "- Docker networks database, application and edge stay internal; only the API joins the outbound egress bridge"
note "- a deploy user with a key, not the root login, owns the deployment"
if [[ $mode = check ]]; then exit 0; fi
[[ $mode = apply ]] || { echo "Expected check or apply" >&2; exit 2; }
[[ -f /var/lib/deypay/production/ssh-key-verified ]] || {
    echo "Refusing to change SSH. Log in with the deploy key from a second session, then: touch /var/lib/deypay/production/ssh-key-verified" >&2
    exit 1
}
echo "SSH key login is recorded. Password authentication is still left for the owner to disable in sshd_config after that second session is confirmed."
