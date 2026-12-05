#!/usr/bin/env bash
# Build from the exact Git tree, or package images already exercised by CI.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
export MSYS_NO_PATHCONV=1
revision=$(git rev-parse HEAD)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cfg=secrets/docker
pin() { docker pull "$1" >&2; docker image inspect -f '{{index .RepoDigests 0}}' "$1"; }
case "${1:-}" in
    build)
        git archive "$revision" backend frontend | tar -x -C "$work"
        rust=$(pin rust:bookworm); runtime=$(pin debian:bookworm-slim)
        for role in core auth finops; do
            docker build -f "$work/backend/deploy/$role.Dockerfile" --build-arg REVISION="$revision" \
                --build-arg RUST_IMAGE="$rust" --build-arg RUNTIME_IMAGE="$runtime" -t "deypay/$role:$revision" "$work/backend"
        done
        docker build --build-arg NODE_IMAGE="$(pin node:22-bookworm-slim)" --build-arg REVISION="$revision" \
            -t "deypay/frontend:$revision" "$work/frontend"
        ;;
    manifest) ;;
    *) echo "Usage: docker-images.sh build|manifest" >&2; exit 1 ;;
esac
mkdir -p "$cfg"
{
    echo "REVISION=$revision"
    for role in core auth finops frontend; do
        image="deypay/$role:$revision"
        test "$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image")" = "$revision"
        echo "${role^^}_IMAGE=$(docker image inspect -f '{{.Id}}' "$image")"
    done
    echo "NGINX_IMAGE=$(pin nginx:stable-alpine)"
    echo "POSTGRES_IMAGE=$(pin postgres:16-bookworm)"
} > "$work/images.env"
cp "$work/images.env" "$cfg/images.env"
