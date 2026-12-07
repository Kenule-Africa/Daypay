#!/bin/sh
# Build only committed release inputs, even from a developer's working tree.
set -eu
: "${RUST_IMAGE:?}" "${RUNTIME_IMAGE:?}" "${NODE_IMAGE:?}" "${REVISION:?}"
for image in "$RUST_IMAGE" "$RUNTIME_IMAGE" "$NODE_IMAGE"; do
    printf '%s\n' "$image" | grep -Eq '^.+@sha256:[a-f0-9]{64}$' || { echo 'Base image must include its digest' >&2; exit 2; }
done
test "$REVISION" = "$(git rev-parse --verify HEAD)"
src=$(mktemp -d)
trap 'rm -rf "$src"' EXIT
git archive --output="$src/source.tar" "$REVISION" backend frontend
tar -xf "$src/source.tar" -C "$src"
prefix=${IMAGE_PREFIX:-deypay}
docker build --build-arg REVISION="$REVISION" --build-arg RUST_IMAGE="$RUST_IMAGE" --build-arg RUNTIME_IMAGE="$RUNTIME_IMAGE" -t "$prefix/deypay-api:$REVISION" "$src/backend"
docker build --build-arg REVISION="$REVISION" --build-arg NODE_IMAGE="$NODE_IMAGE" -t "$prefix/deypay-frontend:$REVISION" "$src/frontend"
for component in deypay-api deypay-frontend; do
    test "$(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$prefix/$component:$REVISION")" = "$REVISION"
done
