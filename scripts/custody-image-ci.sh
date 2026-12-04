#!/usr/bin/env bash
# Builds the custody signer image at the exact revision and checks its
# boundaries: only the signer binary, its own unprivileged account, and the
# KEK delivered as a private 0400 file. Disposable test values only.
set -euo pipefail
pin() {
    docker pull "$1" >&2
    docker image inspect -f '{{index .RepoDigests 0}}' "$1"
}
REVISION=$(git rev-parse HEAD)
RUST_IMAGE=$(pin rust:bookworm)
RUNTIME_IMAGE=$(pin debian:bookworm-slim)
image="deypay/custody:$REVISION"
src=$(mktemp -d)
trap 'rm -rf "$src"' EXIT
git archive --output="$src/source.tar" "$REVISION" backend
tar -xf "$src/source.tar" -C "$src"
docker build -f "$src/backend/deploy/custody.Dockerfile" --build-arg REVISION="$REVISION" \
    --build-arg RUST_IMAGE="$RUST_IMAGE" --build-arg RUNTIME_IMAGE="$RUNTIME_IMAGE" -t "$image" "$src/backend"
test "$(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image")" = "$REVISION"
docker run --rm --entrypoint sh "$image" -ec '
    test "$(id -u):$(id -g)" = 10109:10109
    test -x /usr/local/bin/deypay-custody-signer
    for other in deypay-api deypay-auth deypay-provider-webhooks deypay-worker; do
        test ! -e "/usr/local/bin/$other"
    done'
# The KEK from a world-readable secret mount becomes a private file.
kek="$src/secrets"
mkdir -p "$kek"
printf '# disposable CI value\nkek-ci=%s\n' "$(openssl rand -hex 32)" > "$kek/custody-kek"
chmod 0755 "$kek" && chmod 0444 "$kek/custody-kek"
docker run --rm -v "$kek:/etc/secrets:ro" -e CUSTODY_KEK_SOURCE=/etc/secrets/custody-kek "$image" sh -ec '
    test "$(stat -c %a "$CUSTODY_KEK_FILE")" = 400
    test "$(stat -c %a "$(dirname "$CUSTODY_KEK_FILE")")" = 700
    test "$(stat -c %u "$CUSTODY_KEK_FILE")" = 10109
    cmp -s "$CUSTODY_KEK_FILE" /etc/secrets/custody-kek
    test -z "${CUSTODY_KEK_SOURCE:-}"'
# Without a KEK the image refuses to start anything.
if docker run --rm "$image" true 2>/dev/null; then
    echo "::error::the custody image started without a KEK file"; exit 1
fi
echo "custody image checks passed for $REVISION"
