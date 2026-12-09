# syntax=docker/dockerfile:1
# Tools image for Hyperledger Fabric 3.1.5: the official
# hyperledger/fabric-tools image does not exist for 3.1.5 (Makefile only
# builds baseos/ccenv/orderer/peer), so CLI binaries come from the official
# multi-arch release tarball named by TARGETARCH (arm64 or amd64).
FROM ubuntu:24.04

ARG FABRIC_VERSION=3.1.5
ARG TARGETARCH

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl tar gzip python3 iproute2 iputils-ping \
 && rm -rf /var/lib/apt/lists/*

# Go toolchain: `peer lifecycle chaincode package --lang golang` shells out
# to `go` to normalize the module path.
ARG GO_VERSION=1.24.4
RUN test -n "${TARGETARCH}" \
 && curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-${TARGETARCH}.tar.gz" -o /tmp/go.tar.gz \
 && tar -C /usr/local -xzf /tmp/go.tar.gz \
 && rm -f /tmp/go.tar.gz

RUN test -n "${TARGETARCH}" \
 && mkdir -p /opt/fabric \
 && curl -fsSL \
      "https://github.com/hyperledger/fabric/releases/download/v${FABRIC_VERSION}/hyperledger-fabric-linux-${TARGETARCH}-${FABRIC_VERSION}.tar.gz" \
      -o /tmp/fabric.tar.gz \
 && tar xzf /tmp/fabric.tar.gz -C /opt/fabric \
 && for b in cryptogen configtxgen configtxlator osnadmin peer; do \
        test -x "/opt/fabric/bin/${b}" || { echo "missing binary ${b}" >&2; exit 1; }; \
        ln -s "/opt/fabric/bin/${b}" "/usr/local/bin/${b}"; \
    done \
 && rm -f /tmp/fabric.tar.gz

ENV PATH=/usr/local/go/bin:$PATH

RUN cryptogen version \
 && configtxgen --version \
 && configtxlator --help >/dev/null \
 && osnadmin --help >/dev/null \
 && peer version \
 && go version \
 && tc -V >/dev/null && ping -V >/dev/null 2>&1 || true

LABEL seminar.bench="true"
