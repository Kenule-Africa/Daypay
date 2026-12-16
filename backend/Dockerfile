ARG RUST_IMAGE
ARG RUNTIME_IMAGE
FROM ${RUST_IMAGE} AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY crates crates
COPY migrations migrations
RUN cc -O2 -Wall -Wextra -Werror -o /tmp/deypay-unix-only crates/deypay-runtime/src/isolation/socket-filter.c
RUN cargo build --release --locked -p deypay-runtime -p deypay-custody --bins \
    && strip target/release/deypay-core target/release/deypay-auth target/release/deypay-finops \
        target/release/deypay-worker target/release/deypay-custody-signer target/release/deypay-runtime target/release/deypay-migrate \
        target/release/deypay-admin

FROM ${RUNTIME_IMAGE}
ARG REVISION
LABEL org.opencontainers.image.title="deypay-api" org.opencontainers.image.revision=$REVISION
# DEC-060: the admin lane records the release it runs in alert runs and weekly reports.
ENV ADMIN_DEYPAY_RELEASE_REVISION=$REVISION
RUN apt-get update && apt-get install -y --no-install-recommends nginx-light util-linux procps \
    && rm -rf /var/lib/apt/lists/* && mkdir -p /run/deypay /opt/deypay
COPY --from=build --chmod=0555 /tmp/deypay-unix-only /usr/local/bin/
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /src/target/release/deypay-core /src/target/release/deypay-auth /src/target/release/deypay-finops /src/target/release/deypay-worker /src/target/release/deypay-runtime /usr/local/bin/
COPY --from=build --chown=0:10111 --chmod=0550 /src/target/release/deypay-custody-signer /usr/local/bin/
COPY --from=build --chown=0:10115 --chmod=0550 /src/target/release/deypay-admin /usr/local/bin/
COPY --from=build --chown=0:10120 --chmod=0550 /src/target/release/deypay-migrate /usr/local/bin/
COPY --chmod=0555 deploy/probe.sh /usr/local/bin/
ENTRYPOINT ["/usr/local/bin/deypay-runtime"]
