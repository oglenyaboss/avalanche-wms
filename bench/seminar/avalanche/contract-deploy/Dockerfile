# Foundry deploy image with the pinned solc 0.8.28 pre-cached at build time
# (the bench docker network has no reliable egress DNS at deploy time).
FROM ghcr.io/foundry-rs/foundry:stable
USER root
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl jq ca-certificates \
 && rm -rf /var/lib/apt/lists/*
COPY foundry.toml /opt/solccache/foundry.toml
COPY src/Cache.sol /opt/solccache/src/Cache.sol
RUN cd /opt/solccache && forge build
