#!/bin/sh
set -eu
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends postgresql-client-16
cargo install --locked --version '=0.8.6' --no-default-features --features postgres,native-tls --bin sqlx sqlx-cli
psql --version
sqlx --version
