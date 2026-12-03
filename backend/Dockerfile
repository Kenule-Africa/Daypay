ARG RUST_IMAGE
ARG RUNTIME_IMAGE
FROM ${RUST_IMAGE} AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY migrations migrations
COPY crates crates
RUN cargo build --locked --release -p deypay-api -p deypay-worker --bins

FROM ${RUNTIME_IMAGE}
ARG REVISION
LABEL org.opencontainers.image.revision=$REVISION
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /src/target/release/deypay-api /src/target/release/deypay-auth /src/target/release/deypay-provider-webhooks /src/target/release/deypay-worker /usr/local/bin/
COPY --chmod=0555 deploy/entrypoint.sh deploy/probe.sh /usr/local/bin/
USER 10101:10101
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["deypay-api"]
