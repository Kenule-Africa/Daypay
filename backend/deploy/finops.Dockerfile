# deypay-finops: the restricted financial-operations deployment
# (docs/engineering/RUNTIME.md). finops-supervisor.sh starts as root only to
# run each listed process (custody signer, deposit crediting, withdrawal
# execution, chain observation) under its own unprivileged account with only
# its own secrets. Never exposed to inbound traffic. Build with pinned images:
#   docker build -f deploy/finops.Dockerfile --build-arg RUST_IMAGE=... \
#     --build-arg RUNTIME_IMAGE=... --build-arg REVISION=... backend
ARG RUST_IMAGE
ARG RUNTIME_IMAGE
FROM ${RUST_IMAGE} AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY migrations migrations
COPY crates crates
# Separate builds, default features only: the test-only key protector is never
# compiled in, and the signer refuses to run if it were.
RUN cargo build --locked --release -p deypay-infrastructure --bin deypay-local-migrate \
 && cargo build --locked --release -p deypay-worker --bin deypay-worker \
 && cargo build --locked --release -p deypay-custody --bin deypay-custody-signer

FROM ${RUNTIME_IMAGE}
ARG REVISION
LABEL org.opencontainers.image.revision=$REVISION
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /src/target/release/deypay-local-migrate /src/target/release/deypay-worker /src/target/release/deypay-custody-signer /usr/local/bin/
COPY --chmod=0555 deploy/finops-supervisor.sh /usr/local/bin/
USER 0:0
ENTRYPOINT ["/usr/local/bin/finops-supervisor.sh"]
