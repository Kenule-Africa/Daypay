#!/bin/bash
# Loopback readiness of the already-running process, using its existing pool.
set -eu
exec 3<>/dev/tcp/127.0.0.1/8000
printf 'GET /health/ready HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n' >&3
IFS=' ' read -r protocol status rest <&3
[[ "$protocol" == HTTP/* && "$status" == 200 ]]
