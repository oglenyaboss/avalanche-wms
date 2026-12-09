# Netem sidecar image: real tc/ping tooling for orderer netns delay
# injection (#118 netem.sh). NET_ADMIN is granted only to sidecar
# containers in compose.yaml, never to peer/orderer containers.
FROM ubuntu:24.04
RUN apt-get update \
 && apt-get install -y --no-install-recommends iproute2 iputils-ping \
 && rm -rf /var/lib/apt/lists/* \
 && tc -V >/dev/null && ping -V >/dev/null 2>&1
LABEL seminar.bench="true"
