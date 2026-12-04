# The isolated custody signer (docs/engineering/CUSTODY.md, WALLET-OPERATIONS.md).
# A separate image from the API and workers: they never contain the signer, and
# the signer never contains them. Build with the repository's pinned images:
#   docker build -f deploy/custody.Dockerfile --build-arg RUST_IMAGE=... \
#     --build-arg RUNTIME_IMAGE=... --build-arg REVISION=... backend
ARG RUST_IMAGE
ARG RUNTIME_IMAGE
FROM ${RUST_IMAGE} AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY migrations migrations
COPY crates crates
# Default features only: the test-only key protector is never compiled in.
RUN cargo build --locked --release -p deypay-custody --bin deypay-custody-signer

FROM ${RUNTIME_IMAGE}
ARG REVISION
LABEL org.opencontainers.image.revision=$REVISION
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /src/target/release/deypay-custody-signer /usr/local/bin/
COPY --chmod=0555 deploy/custody-entrypoint.sh /usr/local/bin/
USER 10109:10109
ENTRYPOINT ["/usr/local/bin/custody-entrypoint.sh"]
CMD ["deypay-custody-signer"]
