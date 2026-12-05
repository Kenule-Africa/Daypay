# deypay-core: the one public DeyPay process (docs/engineering/RUNTIME.md).
# It contains only the core binary: no worker, verifier-only or custody
# executable. Render builds it from the repository (render/*.yaml); CI builds
# and tests the same file. Build with pinned images:
#   docker build -f deploy/core.Dockerfile --build-arg RUST_IMAGE=... \
#     --build-arg RUNTIME_IMAGE=... --build-arg REVISION=... backend
ARG RUST_IMAGE
ARG RUNTIME_IMAGE
FROM ${RUST_IMAGE} AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY migrations migrations
COPY crates crates
RUN cargo build --locked --release -p deypay-api --bin deypay-core --bin deypay-auth

FROM ${RUNTIME_IMAGE}
ARG REVISION
LABEL org.opencontainers.image.revision=$REVISION
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /src/target/release/deypay-core /usr/local/bin/
COPY --chmod=0555 deploy/probe.sh /usr/local/bin/probe.sh
USER 10101:10101
ENTRYPOINT ["/usr/local/bin/deypay-core"]
