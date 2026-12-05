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
COPY --from=build /src/target/release/deypay-auth /usr/local/bin/
ENV DEYPAY_AUTH_DELIVERS_RECOVERY=true
COPY --chmod=0555 deploy/probe.sh /usr/local/bin/probe.sh
USER 10102:10102
ENTRYPOINT ["/usr/local/bin/deypay-auth"]
