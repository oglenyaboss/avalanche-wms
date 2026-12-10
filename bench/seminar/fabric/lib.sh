# Fabric library for the seminar bench. Intentionally UNLOCKED: this file
# never takes any lock itself. Callers (#123 runner, preflight.sh) hold the
# single external lease around one profile lifecycle.
#
# Exported seam (see payload for #121):
#   fabric_up   <raft|smartbft> <project> <runtime_dir>
#   fabric_check <raft|smartbft> <project> <runtime_dir> <probe_out_dir>
#   fabric_down <project> <runtime_dir>
# fabric_up generates crypto material + genesis block under <runtime_dir>
# (ignored bench/seminar/.runtime/...), builds public-roots/ (public CA
# certs only), pulls images, starts 4 peers + 4 orderers via compose.yaml
# and writes <runtime_dir>/ports.json (dynamic loopback host ports for both
# transaction and operations endpoints). Node containers mount only their
# own domain's private material plus public-roots/.
# fabric_check <arg4> is a caller-owned PROBE-OUTPUT directory (scratch):
# fabric-check-<profile>.json, bootstrap/probe logs, metrics-<profile>.json
# and gateway-<profile>.log are written there (all writes checked). Probe
# INPUT fixtures come from <runtime_dir>/tracegen, never from arg4.
# fabric_check joins orderers via osnadmin, joins peers, installs/approves/
# commits the chaincode with OutOf(3, Org1..Org4) endorsement, runs
# BootstrapKeys + positive/negative probes + Prometheus leader/height
# samples + a real Gateway evaluate, and LEAVES THE CLUSTER UP for the
# runner. fabric_down tears down only resources demonstrably ours
# (compose project + chaincode containers from our recorded package image)
# and returns nonzero on any teardown failure.
# Exit codes: 0 ok; 1 infrastructure/lifecycle failure (FABRIC_PHASE=...
# marker identifies the subphase); 3 deterministic code/config/probe
# failure (never infrastructure-unavailable). Waits bounded by
# FABRIC_WAIT_TIMEOUT (default 300s). FABRIC_NETEM=1 additionally starts
# the orderer netem sidecars (delay modes only, never kill1).

FABRIC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
FABRIC_COMPOSE="${FABRIC_DIR}/compose.yaml"
FABRIC_TOOLS_IMAGE="${FABRIC_TOOLS_IMAGE:-seminar-fabric-tools:3.1.5}"
FABRIC_NETEM_IMAGE="${FABRIC_NETEM_IMAGE:-seminar-fabric-netem:3.1.5}"
FABRIC_CCENV_IMAGE="${FABRIC_CCENV_IMAGE:-hyperledger/fabric-ccenv:3.1.5}"
FABRIC_CHANNEL_ID="${FABRIC_CHANNEL_ID:-warehouse}"
FABRIC_CHAINCODE_NAME="${FABRIC_CHAINCODE_NAME:-seminar}"
FABRIC_CHAINCODE_VERSION="${FABRIC_CHAINCODE_VERSION:-1.0}"
FABRIC_CHAINCODE_LABEL="${FABRIC_CHAINCODE_LABEL:-seminar_1.0}"
FABRIC_ENDORSEMENT_POLICY="${FABRIC_ENDORSEMENT_POLICY:-OutOf(3, 'Org1MSP.peer', 'Org2MSP.peer', 'Org3MSP.peer', 'Org4MSP.peer')}"
FABRIC_WAIT_TIMEOUT="${FABRIC_WAIT_TIMEOUT:-300}"
FABRIC_NETEM="${FABRIC_NETEM:-0}"
FABRIC_ORDERERS="${FABRIC_ORDERERS:-4}"
FABRIC_BATCH_TIMEOUT="${FABRIC_BATCH_TIMEOUT:-2s}"
FABRIC_ORDERER_ENDPOINT="orderer1.org1.example.com:7050"

# The benchmark contract fixes these values; runtime metadata must never
# advertise settings that were not actually deployed (F20).
_fabric_validate_fixed() {
    if [ "$FABRIC_CHANNEL_ID" != warehouse ] || [ "$FABRIC_CHAINCODE_NAME" != seminar ] \
        || [ "$FABRIC_CHAINCODE_VERSION" != 1.0 ] || [ "$FABRIC_CHAINCODE_LABEL" != seminar_1.0 ] \
        || [ "$FABRIC_ENDORSEMENT_POLICY" != "OutOf(3, 'Org1MSP.peer', 'Org2MSP.peer', 'Org3MSP.peer', 'Org4MSP.peer')" ]; then
        echo "CONFIG_MISMATCH channel=${FABRIC_CHANNEL_ID} chaincode=${FABRIC_CHAINCODE_NAME} version=${FABRIC_CHAINCODE_VERSION} label=${FABRIC_CHAINCODE_LABEL} policy=${FABRIC_ENDORSEMENT_POLICY}" >&2
        return 1
    fi
    case "$FABRIC_ORDERERS" in 4|7) ;; *)
        echo "CONFIG_MISMATCH orderers=${FABRIC_ORDERERS} want 4|7" >&2; return 1 ;; esac
    if ! printf '%s' "$FABRIC_BATCH_TIMEOUT" | grep -Eq '^[1-9][0-9]*(ms|s)$'; then
        echo "CONFIG_MISMATCH batch_timeout=${FABRIC_BATCH_TIMEOUT}" >&2; return 1
    fi
    return 0
}

_fabric_log() { echo "[fabric] $*" >&2; }

_fabric_profile_name() {
    case "$1" in
        raft) echo WarehouseRaft ;;
        smartbft) echo WarehouseSmartBFT ;;
        *) return 1 ;;
    esac
}

_fabric_abs() {
    mkdir -p "$1"
    (cd "$1" && pwd)
}

# Render RUNTIME copies of crypto-config.yaml / configtx.yaml /
# compose.generated.yaml for 1..$FABRIC_ORDERERS orderers
# (Org1OrdererOrg..OrgNOrdererOrg, ordererN.orgN.example.com, BFT IDs
# 1..N, BatchTimeout=$FABRIC_BATCH_TIMEOUT under &OrdererDefaults;
# SmartBFT RequestBatchMaxInterval stays 200ms). Peers Org1..Org4 and
# OutOf(3) endorsement are unchanged. Tracked configs are never edited.
_fabric_render_runtime_configs() {
    local runtime="$1"
    python3 - "$FABRIC_DIR" "$runtime" "$FABRIC_ORDERERS" "$FABRIC_BATCH_TIMEOUT" <<'PYEOF' || { echo "CONFIG_GENESIS_FAILED render runtime configs" >&2; return 3; }
import re, sys
fabric_dir, runtime, n_orderers, batch_timeout = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
assert n_orderers in (4, 7), n_orderers
assert re.fullmatch(r"[1-9][0-9]*(ms|s)", batch_timeout), batch_timeout
extra = list(range(5, n_orderers + 1))

def read(p):
    return open(p).read()
def write(p, text):
    open(p, "w").write(text)

# --- crypto-config.yaml: append Org5..OrgN OrdererOrgs ---
crypto = read(f"{fabric_dir}/config/crypto-config.yaml")
for n in extra:
    crypto += (
        f"  - Name: Org{n}Orderer\n"
        f"    EnableNodeOUs: true\n"
        f"    Domain: org{n}.example.com\n"
        f"    Specs:\n"
        f"      - Hostname: orderer{n}\n"
        f"    Users:\n"
        f"      Count: 1\n"
    )
write(f"{runtime}/crypto-config.yaml", crypto)

# --- configtx.yaml ---
lines = read(f"{fabric_dir}/config/configtx.yaml").splitlines()
for i, l in enumerate(lines):
    if re.match(r"^  BatchTimeout: ", l):
        lines[i] = f"  BatchTimeout: {batch_timeout}"
        break
else:
    raise SystemExit("configtx render: BatchTimeout line not found")

if extra:
    # Orderer org definitions, inserted before the first peer org (&Org1).
    idx = next(i for i, l in enumerate(lines) if l.startswith("  - &Org1"))
    defs = []
    for n in extra:
        defs += [
            f"  - &Org{n}OrdererOrg",
            f"    Name: Org{n}Orderer",
            f"    ID: Org{n}OrdererMSP",
            f"    MSPDir: crypto-config/ordererOrganizations/org{n}.example.com/msp",
            f"    Policies: &Org{n}OrdererOrgPolicies",
            "      Readers:",
            "        Type: Signature",
            f"        Rule: \"OR('Org{n}OrdererMSP.member')\"",
            "      Writers:",
            "        Type: Signature",
            f"        Rule: \"OR('Org{n}OrdererMSP.member')\"",
            "      Admins:",
            "        Type: Signature",
            f"        Rule: \"OR('Org{n}OrdererMSP.admin')\"",
            "      Endorsement:",
            "        Type: Signature",
            f"        Rule: \"OR('Org{n}OrdererMSP.member')\"",
            "    OrdererEndpoints:",
            f"      - \"orderer{n}.org{n}.example.com:7050\"",
            "",
        ]
    lines[idx:idx] = defs

    # Peer org OrdererEndpoints: extend each peer org's list to all N.
    out, in_peer, inserted = [], False, False
    for l in lines:
        out.append(l)
        if l.startswith("  - &Org"):
            in_peer = "OrdererOrg" not in l
            inserted = False
        elif l.startswith("Capabilities:"):
            in_peer = False
        if in_peer and not inserted and l.strip() == '- "orderer4.org4.example.com:7050"':
            for n in extra:
                out.append(f'      - "orderer{n}.org{n}.example.com:7050"')
            inserted = True
    lines = out

    # EtcdRaft Consenters: append entries 5..N after the orderer4 entry.
    out, in_raft, pending = [], False, False
    for l in lines:
        out.append(l)
        if l.strip() == "EtcdRaft:":
            in_raft = True
        elif l.startswith("    Options:"):
            in_raft = False
        if in_raft and l.strip().startswith("- Host: orderer4.org4.example.com"):
            pending = True
        elif pending and "ServerTLSCert:" in l:
            for n in extra:
                cert = f"crypto-config/ordererOrganizations/org{n}.example.com/orderers/orderer{n}.org{n}.example.com/tls/server.crt"
                out += [
                    f"      - Host: orderer{n}.org{n}.example.com",
                    "        Port: 7050",
                    f"        ClientTLSCert: {cert}",
                    f"        ServerTLSCert: {cert}",
                ]
            pending = False
    lines = out

    # SmartBFT ConsenterMapping: append IDs 5..N after the ID 4 entry.
    out, in_map, pending = [], False, False
    for l in lines:
        out.append(l)
        if l.strip() == "ConsenterMapping:":
            in_map = True
        elif l.strip() == "SmartBFT:":
            in_map = False
        if in_map and l.strip() == "- ID: 4":
            pending = True
        elif pending and "ServerTLSCert:" in l:
            for n in extra:
                base = f"crypto-config/ordererOrganizations/org{n}.example.com/orderers/orderer{n}.org{n}.example.com"
                out += [
                    f"        - ID: {n}",
                    f"          Host: orderer{n}.org{n}.example.com",
                    "          Port: 7050",
                    f"          MSPID: Org{n}OrdererMSP",
                    f"          Identity: {base}/msp/signcerts/orderer{n}.org{n}.example.com-cert.pem",
                    f"          ClientTLSCert: {base}/tls/server.crt",
                    f"          ServerTLSCert: {base}/tls/server.crt",
                ]
            pending = False
    lines = out

    # Profiles: extend each Orderer Organizations list to all N.
    out = []
    for l in lines:
        out.append(l)
        if l.strip() == "- *Org4OrdererOrg":
            indent = l[:len(l) - len(l.lstrip())]
            for n in extra:
                out.append(f"{indent}- *Org{n}OrdererOrg")
    lines = out

write(f"{runtime}/configtx.yaml", "\n".join(lines) + "\n")

# --- compose.generated.yaml ---
compose = read(f"{fabric_dir}/compose.yaml")
if extra:
    start = compose.index("\n  orderer4:\n") + 1
    end = compose.index("\n  # Netem sidecar for orderer1:")
    block4 = compose[start:end]
    blocks = ""
    for n in extra:
        b = block4.replace("orderer4", f"orderer{n}").replace("org4", f"org{n}").replace("Org4OrdererMSP", f"Org{n}OrdererMSP")
        blocks += b.rstrip("\n") + "\n\n"
    compose = compose[:end] + "\n" + blocks.rstrip("\n") + compose[end:]
    sidecars = ""
    for n in extra:
        sidecars += (
            f"  # Netem sidecar for orderer{n}: shares orderer{n}'s network namespace so\n"
            f"  # tc delay applies to ordering traffic. Profile \"netem\" only.\n"
            f"  orderer{n}-netem:\n"
            f"    image: ${{FABRIC_NETEM_IMAGE:-seminar-fabric-netem:3.1.5}}\n"
            f"    container_name: ${{SEMINAR_PROJECT:-seminar-fabric}}-orderer{n}-netem\n"
            "    profiles: [netem]\n"
            f"    network_mode: service:orderer{n}\n"
            "    cap_add: [NET_ADMIN]\n"
            "    labels: *common-labels\n"
            f"    depends_on: [orderer{n}]\n"
            "    command: [\"sleep\", \"infinity\"]\n\n"
        )
    anchor = "\n\nnetworks:"
    assert anchor in compose
    compose = compose.replace(anchor, "\n" + sidecars.rstrip("\n") + anchor, 1)
    vol_anchor = "  orderer4-data:\n    labels: *common-labels\n"
    assert vol_anchor in compose
    vols = "".join(f"  orderer{n}-data:\n    labels: *common-labels\n" for n in extra)
    compose = compose.replace(vol_anchor, vol_anchor + vols, 1)
write(f"{runtime}/compose.generated.yaml", compose)
PYEOF
}

_fabric_compose() {
    local project="$1" runtime="$2"; shift 2
    local compose_file="$FABRIC_COMPOSE"
    [ -f "${runtime}/compose.generated.yaml" ] && compose_file="${runtime}/compose.generated.yaml"
    SEMINAR_PROJECT="$project" SEMINAR_RUNTIME_DIR="$runtime" FABRIC_NETEM_IMAGE="$FABRIC_NETEM_IMAGE" \
        docker compose -p "$project" -f "$compose_file" "$@"
}

_fabric_tools() {
    local runtime="$1"; shift
    docker run --rm --user "$(id -u):$(id -g)" -v "${runtime}:/work" -w /work \
        -e FABRIC_CFG_PATH=/work "$FABRIC_TOOLS_IMAGE" "$@"
}

_fabric_exec() {
    local project="$1" runtime="$2" service="$3"; shift 3
    _fabric_compose "$project" "$runtime" exec -T "$service" "$@"
}

# Admin-requiring peer CLI calls (channel join, lifecycle, invoke) run with
# the org Admin MSP identity; the peer daemon itself uses peer0 MSP so that
# endorsements sign with the .peer principal.
_fabric_exec_admin() {
    local project="$1" runtime="$2" service="$3"; shift 3
    local orgn="${service##*-org}"
    _fabric_compose "$project" "$runtime" exec -T \
        -e "CORE_PEER_MSPCONFIGPATH=${runtime}/crypto-config/peerOrganizations/org${orgn}.example.com/users/Admin@org${orgn}.example.com/msp" \
        "$service" "$@"
}

# Poll a shell probe inside a container until it succeeds or the bounded
# wait expires. Returns 1 on timeout.
_fabric_wait_probe() {
    local project="$1" runtime="$2" service="$3" desc="$4" probe="$5"
    local waited=0
    while [ "$waited" -lt "$FABRIC_WAIT_TIMEOUT" ]; do
        if _fabric_exec "$project" "$runtime" "$service" sh -c "$probe" >/dev/null 2>&1; then
            return 0
        fi
        sleep 2
        waited=$((waited + 2))
    done
    _fabric_log "timeout waiting for ${desc} on ${service} after ${FABRIC_WAIT_TIMEOUT}s"
    return 1
}

_fabric_image_id() {
    docker image inspect -f '{{.Id}}' "$1" 2>/dev/null
}

_fabric_ensure_image() {
    local image="$1" id=""
    id="$(_fabric_image_id "$image")" || id=""
    if [ -z "$id" ]; then
        if ! docker pull "$image"; then
            _fabric_log "image pull failed image=${image}"
            return 1
        fi
        id="$(_fabric_image_id "$image")" || id=""
        if [ -z "$id" ]; then
            _fabric_log "image inspect-after-pull failed image=${image}"
            return 1
        fi
    fi
    _fabric_log "image ${image} id=${id}"
}

_fabric_pull_images() {
    _fabric_ensure_image hyperledger/fabric-peer:3.1.5 || return 1
    _fabric_ensure_image hyperledger/fabric-orderer:3.1.5 || return 1
    _fabric_ensure_image "$FABRIC_CCENV_IMAGE" || return 1
    if [ "$FABRIC_NETEM" = 1 ]; then
        if ! docker image inspect "$FABRIC_NETEM_IMAGE" >/dev/null 2>&1; then
            docker build -f "${FABRIC_DIR}/tools/netem.Dockerfile" \
                -t "$FABRIC_NETEM_IMAGE" "${FABRIC_DIR}/tools" >/dev/null 2>&1 || return 1
        fi
    fi
}

# Build runtime/public-roots/: public CA/TLS-CA certs ONLY (one file per
# org role), copied from the org MSP cacerts/tlscacerts dirs. No private
# key files are ever copied (asserted in the generator).
_fabric_build_public_roots() {
    local runtime="$1"
    python3 - "$runtime" "$FABRIC_ORDERERS" <<'PYEOF' || return 1
import glob, os, shutil, sys
runtime, n_orderers = sys.argv[1], int(sys.argv[2])
os.makedirs(os.path.join(runtime, "public-roots"), exist_ok=True)
def one(src_glob, dest):
    files = sorted(glob.glob(src_glob))
    if len(files) != 1:
        raise SystemExit(f"public-roots: want exactly 1 cert for {src_glob}, got {files}")
    if "priv_sk" in files[0] or "keystore" in files[0]:
        raise SystemExit(f"public-roots: refusing private material {files[0]}")
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    shutil.copyfile(files[0], dest)
for n in (1, 2, 3, 4):
    peer = os.path.join(runtime, "crypto-config/peerOrganizations", f"org{n}.example.com/msp")
    one(os.path.join(peer, "cacerts/*-cert.pem"), os.path.join(runtime, "public-roots", f"peer-org{n}", "ca.crt"))
    one(os.path.join(peer, "tlscacerts/*-cert.pem"), os.path.join(runtime, "public-roots", f"peer-org{n}", "tls-ca.crt"))
for n in range(1, n_orderers + 1):
    orderer = os.path.join(runtime, "crypto-config/ordererOrganizations", f"org{n}.example.com/msp")
    one(os.path.join(orderer, "cacerts/*-cert.pem"), os.path.join(runtime, "public-roots", f"orderer-org{n}", "ca.crt"))
    one(os.path.join(orderer, "tlscacerts/*-cert.pem"), os.path.join(runtime, "public-roots", f"orderer-org{n}", "tls-ca.crt"))
for root, dirs, files in os.walk(os.path.join(runtime, "public-roots")):
    for f in files:
        assert f == "priv_sk" or not f.endswith("_sk"), f"private material leaked into public-roots: {root}/{f}"
        assert f != "priv_sk", f"private material leaked into public-roots: {root}/{f}"
PYEOF
}

# osnadmin is not shipped in the orderer image; run it from the tools image
# attached to the project network. Each invocation mounts ONLY that
# orderer's admin identity + TLS CA (per-org ordering MSP), never the
# whole crypto tree.
_fabric_osnadmin() {
    local project="$1" runtime="$2" n="$3"; shift 3
    docker run --rm --network "${project}-fabric-net" \
        -v "${runtime}/crypto-config/ordererOrganizations/org${n}.example.com/users/Admin@org${n}.example.com:/admin:ro" \
        -v "${runtime}/crypto-config/ordererOrganizations/org${n}.example.com/orderers/orderer${n}.org${n}.example.com/tls:/tls:ro" \
        -v "${runtime}/channel-artifacts:/artifacts:ro" \
        "$FABRIC_TOOLS_IMAGE" osnadmin "$@"
}

_fabric_osnadmin_args() {
    local n="$1"
    echo "-o orderer${n}.org${n}.example.com:9443 --ca-file /tls/ca.crt --client-cert /admin/msp/signcerts/Admin@org${n}.example.com-cert.pem --client-key /admin/msp/keystore/priv_sk"
}

# fabric_up <raft|smartbft> <project> <runtime_dir>
fabric_up() {
    local profile="$1" project="$2" runtime="$3"
    local profile_name
    profile_name="$(_fabric_profile_name "$profile")" || {
        _fabric_log "fabric_up: profile must be raft|smartbft, got ${profile}"; return 1; }
    _fabric_validate_fixed || return 3
    runtime="$(_fabric_abs "$runtime")"
    mkdir -p "${runtime}/channel-artifacts" "${runtime}/logs"

    echo "FABRIC_PHASE=genesis profile=${profile}" >&2
    _fabric_render_runtime_configs "$runtime" || return 3
    cp "${FABRIC_DIR}/config/core.yaml" "${FABRIC_DIR}/config/orderer.yaml" "${runtime}/" \
       || { echo "CONFIG_GENESIS_FAILED cp config" >&2; return 3; }
    printf '%s\n' "$profile" > "${runtime}/profile.txt" || { echo "CONFIG_GENESIS_FAILED profile.txt" >&2; return 3; }
    if [ ! -d "${runtime}/crypto-config" ]; then
        _fabric_tools "$runtime" cryptogen generate --config=crypto-config.yaml --output=crypto-config \
            >"${runtime}/logs/cryptogen.log" 2>&1 || { echo "CONFIG_GENESIS_FAILED cryptogen" >&2; return 3; }
    fi
    _fabric_build_public_roots "$runtime" \
        || { echo "CONFIG_GENESIS_FAILED public-roots (see ${runtime}/logs)" >&2; return 3; }
    _fabric_tools "$runtime" configtxgen -profile "$profile_name" -channelID "$FABRIC_CHANNEL_ID" \
        -outputBlock "channel-artifacts/genesis.block" \
        >"${runtime}/logs/configtxgen.log" 2>&1 || { echo "CONFIG_GENESIS_FAILED configtxgen ${profile_name}" >&2; return 3; }
    cp "${runtime}/channel-artifacts/genesis.block" "${runtime}/channel-artifacts/genesis-${profile}.block" \
       || { echo "CONFIG_GENESIS_FAILED cp genesis" >&2; return 3; }
    # Fabric 3.1.5 configtxgen has no -outputAnchorPeersUpdate flag: the
    # genesis block already encodes each org's AnchorPeers from configtx.yaml.

    echo "FABRIC_PHASE=pull profile=${profile}" >&2
    _fabric_pull_images || { _fabric_log "image pull failed"; return 1; }

    echo "FABRIC_PHASE=up profile=${profile}" >&2
    local up_args=()
    if [ "$FABRIC_NETEM" = 1 ]; then
        up_args+=(--profile netem)
    fi
    local up_services=(peer0-org1 peer0-org2 peer0-org3 peer0-org4)
    local n
    for n in $(seq 1 "$FABRIC_ORDERERS"); do up_services+=("orderer${n}"); done
    if [ "$FABRIC_NETEM" = 1 ]; then
        for n in $(seq 1 "$FABRIC_ORDERERS"); do up_services+=("orderer${n}-netem"); done
    fi
    _fabric_compose "$project" "$runtime" "${up_args[@]}" up -d "${up_services[@]}" \
        >"${runtime}/logs/compose-up.log" 2>&1 || { _fabric_log "compose up failed"; return 1; }

    echo "FABRIC_PHASE=wait_orderer profile=${profile}" >&2
    local waited=0 admin_ok=false
    while [ "$waited" -lt "$FABRIC_WAIT_TIMEOUT" ]; do
        # shellcheck disable=SC2046
        if _fabric_osnadmin "$project" "$runtime" 1 channel list $(_fabric_osnadmin_args 1) >/dev/null 2>&1; then
            admin_ok=true; break
        fi
        sleep 2; waited=$((waited + 2))
    done
    [ "$admin_ok" = true ] || { _fabric_log "timeout waiting for orderer admin server after ${FABRIC_WAIT_TIMEOUT}s"; return 1; }
    for n in 1 2 3 4; do
        _fabric_wait_probe "$project" "$runtime" "peer0-org${n}" "peer org${n} version" 'peer version >/dev/null' || return 1
    done

    # Record dynamic host ports (transaction + operations) for the runner.
    local ports_compose="${runtime}/compose.generated.yaml"
    [ -f "$ports_compose" ] || ports_compose="$FABRIC_COMPOSE"
    python3 - "$project" "$profile" "$runtime" "$ports_compose" "$FABRIC_CHANNEL_ID" "$FABRIC_CHAINCODE_NAME" "$FABRIC_ENDORSEMENT_POLICY" "$FABRIC_ORDERERS" <<'PYEOF' || { _fabric_log "ports.json generation failed"; return 1; }
import json, os, subprocess, sys

project, profile, runtime, compose, channel, chaincode, policy = sys.argv[1:8]
n_orderers = int(sys.argv[8])
def host_port(service, container_port):
    out = subprocess.run(
        ["docker", "compose", "-p", project, "-f", compose, "port", service, str(container_port)],
        capture_output=True, text=True, env={**os.environ, "SEMINAR_PROJECT": project, "SEMINAR_RUNTIME_DIR": runtime},
    ).stdout.strip().splitlines()
    lines = [l for l in out if ":" in l]
    if not lines:
        raise SystemExit(f"no host port for {service}:{container_port}")
    return int(lines[0].rsplit(":", 1)[1])

data = {
    "profile": profile,
    "project": project,
    "channel_id": channel,
    "chaincode": chaincode,
    "endorsement_policy": policy,
    "peers": {f"Org{n}": {"host": "127.0.0.1", "port": host_port(f"peer0-org{n}", 7051),
                          "peer_address": f"peer0.org{n}.example.com:7051", "msp_id": f"Org{n}MSP",
                          "operations_host": "127.0.0.1", "operations_port": host_port(f"peer0-org{n}", 9443)}
              for n in (1, 2, 3, 4)},
    "orderers": {f"orderer{n}": {"host": "127.0.0.1", "port": host_port(f"orderer{n}", 7050),
                                 "address": f"orderer{n}.org{n}.example.com:7050", "msp_id": f"Org{n}OrdererMSP",
                                 "operations_host": "127.0.0.1", "operations_port": host_port(f"orderer{n}", 8443),
                                 "tls_ca": f"public-roots/orderer-org{n}/tls-ca.crt"}
                 for n in range(1, n_orderers + 1)},
}
tmp = os.path.join(runtime, "ports.json.tmp")
open(tmp, "w").write(json.dumps(data, indent=2) + "\n")
os.replace(tmp, os.path.join(runtime, "ports.json"))
PYEOF
    _fabric_log "fabric_up ${profile} ready project=${project} runtime=${runtime}"
    echo "FABRIC_PHASE=up_done profile=${profile}" >&2
    return 0
}

# _fabric_invoke <project> <runtime> <peer_service> <fn> <arg> -> stdout is peer output
_fabric_invoke() {
    local project="$1" runtime="$2" service="$3" fn="$4" arg="$5"
    python3 - "$fn" "$arg" > "${runtime}/channel-artifacts/invoke-args.json" <<'PYEOF'
import json, sys
print(json.dumps({"Args": [sys.argv[1], sys.argv[2]]}))
PYEOF
    _fabric_exec_admin "$project" "$runtime" "$service" \
        peer chaincode invoke -o "$FABRIC_ORDERER_ENDPOINT" --tls \
        --cafile "${runtime}/public-roots/orderer-org1/tls-ca.crt" \
        -C "$FABRIC_CHANNEL_ID" -n "$FABRIC_CHAINCODE_NAME" \
        -c "$(cat "${runtime}/channel-artifacts/invoke-args.json")" \
        --peerAddresses peer0.org1.example.com:7051 --peerAddresses peer0.org2.example.com:7051 \
        --peerAddresses peer0.org3.example.com:7051 --peerAddresses peer0.org4.example.com:7051 \
        --tlsRootCertFiles "${runtime}/public-roots/peer-org1/tls-ca.crt" \
        --tlsRootCertFiles "${runtime}/public-roots/peer-org2/tls-ca.crt" \
        --tlsRootCertFiles "${runtime}/public-roots/peer-org3/tls-ca.crt" \
        --tlsRootCertFiles "${runtime}/public-roots/peer-org4/tls-ca.crt" \
        --waitForEvent --waitForEventTimeout 120s
}

# Remove chaincode containers demonstrably created from THIS invocation's
# package image (recorded package id -> image prefix <label>-<hash>).
# Discovery is by ancestor image; removal requires Config.Image prefix
# match. Foreign containers (any name/network) are never touched.
# mode: exited = only exited containers; all = any state.
_fabric_remove_cc_containers() {
    local project="$1" runtime="$2" mode="$3"
    local pkgid=""
    if [ -f "${runtime}/chaincode-package-id.txt" ]; then
        pkgid="$(cat "${runtime}/chaincode-package-id.txt")"
    fi
    [ -n "$pkgid" ] || return 0
    local prefix="${FABRIC_CHAINCODE_LABEL}-${pkgid##*:}"
    local images cid img state
    images="$(docker images -q --filter "reference=${prefix}-*" 2>/dev/null | sort -u)"
    [ -n "$images" ] || return 0
    for img in $images; do
        for cid in $(docker ps -aq --filter "ancestor=${img}" 2>/dev/null); do
            local cimg cstate
            cimg="$(docker inspect -f '{{.Config.Image}}' "$cid" 2>/dev/null)" || return 1
            case "$cimg" in
                "${prefix}"-*) ;;
                *) continue ;;
            esac
            cstate="$(docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null)" || return 1
            if [ "$mode" = exited ] && [ "$cstate" != exited ]; then
                continue
            fi
            docker rm -f "$cid" >/dev/null 2>&1 || return 1
            _fabric_log "removed chaincode container ${cid} (${cimg})"
        done
    done
    return 0
}

# Record IDs of containers created from our package image (for teardown
# audit). Removal authority is always re-verified by image prefix.
_fabric_record_cc_containers() {
    local runtime="$1"
    local pkgid=""
    if [ -f "${runtime}/chaincode-package-id.txt" ]; then
        pkgid="$(cat "${runtime}/chaincode-package-id.txt")"
    fi
    [ -n "$pkgid" ] || return 0
    local prefix="${FABRIC_CHAINCODE_LABEL}-${pkgid##*:}"
    local ids=""
    for img in $(docker images -q --filter "reference=${prefix}-*" 2>/dev/null | sort -u); do
        for cid in $(docker ps -aq --filter "ancestor=${img}" 2>/dev/null); do
            local cimg
            cimg="$(docker inspect -f '{{.Config.Image}}' "$cid" 2>/dev/null)" || continue
            case "$cimg" in
                "${prefix}"-*) ids="${ids} ${cid}" ;;
            esac
        done
    done
    if [ -n "$ids" ]; then
        printf '%s\n' $ids >> "${runtime}/chaincode-containers.txt" || return 1
        sort -u "${runtime}/chaincode-containers.txt" -o "${runtime}/chaincode-containers.txt" || return 1
    fi
    return 0
}

# Checked probe-output write: any failure is a hard error (return 3).
_fabric_write_probe() {
    local file="$1" content="$2"
    printf '%s\n' "$content" > "$file" || {
        echo "PROBE_OUTPUT_FAILED cannot write ${file}" >&2
        return 1
    }
    return 0
}

# fabric_check <raft|smartbft> <project> <runtime_dir> <probe_out_dir>
fabric_check() {
    local profile="$1" project="$2" runtime="$3" probe_out_dir="$4"
    local profile_name
    profile_name="$(_fabric_profile_name "$profile")" || {
        _fabric_log "fabric_check: profile must be raft|smartbft, got ${profile}"; return 1; }
    _fabric_validate_fixed || return 3
    runtime="$(_fabric_abs "$runtime")"
    mkdir -p "${runtime}/logs"
    mkdir -p "$probe_out_dir" || { echo "PROBE_OUTPUT_FAILED resolve probe-out dir" >&2; return 3; }
    [ -w "$probe_out_dir" ] || { echo "PROBE_OUTPUT_FAILED probe-out dir not writable: ${probe_out_dir}" >&2; return 3; }
    probe_out_dir="$(_fabric_abs "$probe_out_dir")"
    local orderer_tls_ca="${runtime}/public-roots/orderer-org1/tls-ca.crt"

    # --- deployed runtime genesis verification (exact N, BatchTimeout) ---
    echo "FABRIC_PHASE=genesis_verify profile=${profile}" >&2
    [ -f "${runtime}/channel-artifacts/genesis.block" ] || { echo "GENESIS_VERIFY_FAILED missing runtime genesis.block" >&2; return 3; }
    local genesis_rc=0
    docker run --rm --label seminar.bench=true --label "seminar.project=${project}" \
        -v "${FABRIC_DIR}/config:/config:ro" -v "${runtime}:/work" -w /work \
        "$FABRIC_TOOLS_IMAGE" bash /config/verify-config.sh --genesis /work/channel-artifacts/genesis.block \
        --orderers "$FABRIC_ORDERERS" --batch-timeout "$FABRIC_BATCH_TIMEOUT" --profile "$profile" \
        >"${runtime}/logs/genesis-verify.log" 2>&1 || genesis_rc=$?
    cat "${runtime}/logs/genesis-verify.log" >&2 2>/dev/null || true
    cp "${runtime}/logs/genesis-verify.log" "${probe_out_dir}/genesis-verify-${profile}.log" 2>/dev/null || true
    [ "$genesis_rc" = "0" ] || { echo "GENESIS_VERIFY_FAILED deployed genesis does not match orderers=${FABRIC_ORDERERS} batch_timeout=${FABRIC_BATCH_TIMEOUT} profile=${profile} (see ${runtime}/logs/genesis-verify.log)" >&2; return 3; }

    # --- orderers join via osnadmin (idempotent) ---
    echo "FABRIC_PHASE=orderer_join profile=${profile}" >&2
    : > "${runtime}/logs/orderer-join.log"
    for n in $(seq 1 "$FABRIC_ORDERERS"); do
        # shellcheck disable=SC2046
        if _fabric_osnadmin "$project" "$runtime" "$n" channel list $(_fabric_osnadmin_args "$n") 2>>"${runtime}/logs/orderer-join.log" | grep -q "${FABRIC_CHANNEL_ID}"; then
            continue
        fi
        # osnadmin exits 0 even on HTTP errors; require Status: 201.
        # shellcheck disable=SC2046
        local join_out
        join_out="$(_fabric_osnadmin "$project" "$runtime" "$n" channel join \
            --channelID "${FABRIC_CHANNEL_ID}" --config-block /artifacts/genesis.block \
            $(_fabric_osnadmin_args "$n") 2>&1)"
        echo "$join_out" >>"${runtime}/logs/orderer-join.log"
        case "$join_out" in
            *"Status: 201"*) ;;
            *) _fabric_log "osnadmin channel join orderer${n} failed: ${join_out}"; return 1 ;;
        esac
    done

    # --- peers join (anchors are encoded in the genesis block) ---
    echo "FABRIC_PHASE=peer_join profile=${profile}" >&2
    : > "${runtime}/logs/peer-join.log"
    for n in 1 2 3 4; do
        _fabric_exec_admin "$project" "$runtime" "peer0-org${n}" sh -c \
            "peer channel list 2>/dev/null | grep -q ${FABRIC_CHANNEL_ID} || peer channel join -b /var/hyperledger/channel-artifacts/genesis.block" \
            >>"${runtime}/logs/peer-join.log" 2>&1 \
            || { _fabric_log "peer channel join org${n} failed"; return 1; }
    done
    for n in 1 2 3 4; do
        _fabric_wait_probe "$project" "$runtime" "peer0-org${n}" "channel info org${n}" \
            "peer channel getinfo -c ${FABRIC_CHANNEL_ID} >/dev/null" || return 1
    done

    # --- chaincode lifecycle ---
    echo "FABRIC_PHASE=chaincode_package profile=${profile}" >&2
    : > "${runtime}/logs/cc-package.log"
    docker run --rm --user "$(id -u):$(id -g)" -v "${runtime}:/work" -v "${FABRIC_DIR}/chaincode:/chaincode:ro" \
        -w /work "$FABRIC_TOOLS_IMAGE" \
        peer lifecycle chaincode package "channel-artifacts/seminar-cc.tar.gz" \
            --path /chaincode --lang golang --label "$FABRIC_CHAINCODE_LABEL" \
        >"${runtime}/logs/cc-package.log" 2>&1 \
        || { echo "CHAINCODE_PACKAGE_FAILED (see cc-package.log)" >&2; return 3; }
    local pkg_id
    pkg_id="$(_fabric_exec "$project" "$runtime" peer0-org1 \
        peer lifecycle chaincode calculatepackageid \
            /var/hyperledger/channel-artifacts/seminar-cc.tar.gz 2>/dev/null | tail -n 1 | tr -d ' \r')"
    [ -n "$pkg_id" ] || { echo "CHAINCODE_PACKAGE_FAILED calculatepackageid" >&2; return 3; }
    printf '%s\n' "$pkg_id" > "${runtime}/chaincode-package-id.txt" \
        || { echo "CHAINCODE_PACKAGE_FAILED record package id" >&2; return 3; }

    echo "FABRIC_PHASE=chaincode_install profile=${profile}" >&2
    : > "${runtime}/logs/cc-install.log"
    for n in 1 2 3 4; do
        if ! _fabric_exec_admin "$project" "$runtime" "peer0-org${n}" \
            peer lifecycle chaincode install /var/hyperledger/channel-artifacts/seminar-cc.tar.gz \
            >>"${runtime}/logs/cc-install.log" 2>&1; then
            if grep -q "already successfully installed" "${runtime}/logs/cc-install.log"; then
                _fabric_log "chaincode already installed on org${n} (idempotent)"
            elif grep -Eq "compilation failed|error building chaincode|failed to build|go: [^:]+\\.go:|undefined:|cannot find package" "${runtime}/logs/cc-install.log"; then
                echo "CHAINCODE_COMPILE_FAILED install org${n} (see cc-install.log)" >&2; return 3
            else
                _fabric_log "chaincode install org${n} failed"; return 1
            fi
        fi
    done
    echo "FABRIC_PHASE=chaincode_approve profile=${profile}" >&2
    : > "${runtime}/logs/cc-approve.log"
    for n in 1 2 3 4; do
        if ! _fabric_exec_admin "$project" "$runtime" "peer0-org${n}" \
            peer lifecycle chaincode approveformyorg \
            -o "$FABRIC_ORDERER_ENDPOINT" --tls --cafile "$orderer_tls_ca" \
            -C "$FABRIC_CHANNEL_ID" -n "$FABRIC_CHAINCODE_NAME" -v "$FABRIC_CHAINCODE_VERSION" \
            --package-id "$pkg_id" --sequence 1 \
            --signature-policy "$FABRIC_ENDORSEMENT_POLICY" \
            >>"${runtime}/logs/cc-approve.log" 2>&1; then
            if grep -Eq "attempted to redefine (the current committed |uncommitted )?sequence" "${runtime}/logs/cc-approve.log"; then
                _fabric_log "chaincode already approved on org${n} (idempotent)"
            elif grep -Eq "failed to parse|invalid signature policy|invalid endorsement policy" "${runtime}/logs/cc-approve.log"; then
                echo "CHAINCODE_POLICY_FAILED approve org${n}" >&2; return 3
            else
                _fabric_log "approveformyorg org${n} failed"; return 1
            fi
        fi
    done
    # Sync barrier: every peer must see all four approvals in its local
    # ledger before commit, otherwise per-peer proposal payloads differ
    # ("ProposalResponsePayloads do not match") - a real race under SmartBFT.
    echo "FABRIC_PHASE=chaincode_approve_sync profile=${profile}" >&2
    waited=0
    while [ "$waited" -lt "$FABRIC_WAIT_TIMEOUT" ]; do
        sync_ok=true
        for n in 1 2 3 4; do
            out="$(_fabric_exec_admin "$project" "$runtime" "peer0-org${n}" \
                peer lifecycle chaincode checkcommitreadiness \
                -C "$FABRIC_CHANNEL_ID" -n "$FABRIC_CHAINCODE_NAME" -v "$FABRIC_CHAINCODE_VERSION" --sequence 1 \
                --signature-policy "$FABRIC_ENDORSEMENT_POLICY" 2>/dev/null)" || sync_ok=false
            if [ "$(printf '%s' "$out" | grep -c ': true')" -lt 4 ]; then
                sync_ok=false
            fi
        done
        [ "$sync_ok" = true ] && break
        sleep 2; waited=$((waited + 2))
    done
    [ "$sync_ok" = true ] || { _fabric_log "approvals not visible on all peers after ${FABRIC_WAIT_TIMEOUT}s"; return 1; }

    echo "FABRIC_PHASE=chaincode_commit profile=${profile}" >&2
    : > "${runtime}/logs/cc-commit.log"
    if _fabric_exec_admin "$project" "$runtime" peer0-org1 \
        peer lifecycle chaincode querycommitted -C "$FABRIC_CHANNEL_ID" -n "$FABRIC_CHAINCODE_NAME" 2>/dev/null \
        | grep -q "Version: ${FABRIC_CHAINCODE_VERSION}"; then
        _fabric_log "chaincode already committed (idempotent)"
    else
    _fabric_exec_admin "$project" "$runtime" peer0-org1 \
        peer lifecycle chaincode commit \
        -o "$FABRIC_ORDERER_ENDPOINT" --tls --cafile "$orderer_tls_ca" \
        -C "$FABRIC_CHANNEL_ID" -n "$FABRIC_CHAINCODE_NAME" -v "$FABRIC_CHAINCODE_VERSION" \
        --sequence 1 --signature-policy "$FABRIC_ENDORSEMENT_POLICY" \
        --peerAddresses peer0.org1.example.com:7051 --peerAddresses peer0.org2.example.com:7051 \
        --peerAddresses peer0.org3.example.com:7051 --peerAddresses peer0.org4.example.com:7051 \
        --tlsRootCertFiles "${runtime}/public-roots/peer-org1/tls-ca.crt" \
        --tlsRootCertFiles "${runtime}/public-roots/peer-org2/tls-ca.crt" \
        --tlsRootCertFiles "${runtime}/public-roots/peer-org3/tls-ca.crt" \
        --tlsRootCertFiles "${runtime}/public-roots/peer-org4/tls-ca.crt" \
        >>"${runtime}/logs/cc-commit.log" 2>&1 \
        || { _fabric_log "chaincode commit failed"; return 1; }
    fi
    _fabric_exec_admin "$project" "$runtime" peer0-org1 \
        peer lifecycle chaincode querycommitted -C "$FABRIC_CHANNEL_ID" -n "$FABRIC_CHAINCODE_NAME" \
        >"${runtime}/logs/cc-querycommitted.log" 2>&1 \
        || { _fabric_log "querycommitted failed"; return 1; }
    grep -q "Version: ${FABRIC_CHAINCODE_VERSION}" "${runtime}/logs/cc-querycommitted.log" \
        || { _fabric_log "chaincode not committed"; return 1; }

    # Remove stale EXITED chaincode containers from our recorded package
    # image only (name conflicts on re-runs); never by name pattern alone.
    _fabric_remove_cc_containers "$project" "$runtime" exited || return 1

    # --- BootstrapKeys + probes (1-item valid/invalid from #117 tracegen) ---
    echo "FABRIC_PHASE=probes profile=${profile}" >&2
    if [ ! -f "${runtime}/tracegen/bootstrap.json" ]; then
        local seminar_dir
        seminar_dir="$(cd "${FABRIC_DIR}/.." && pwd)"
        (cd "$seminar_dir" && go run ./cmd/tracegen --preset smoke --out "${runtime}/tracegen") \
            >"${runtime}/logs/tracegen.log" 2>&1 \
            || { echo "PROBE_MISMATCH tracegen fixture generation failed (see ${runtime}/logs/tracegen.log)" >&2; return 3; }
    fi
    python3 - "${runtime}" <<'PYEOF' || { echo "PROBE_MISMATCH bootstrap/probe extraction failed" >&2; return 3; }
import json, os, sys
runtime = sys.argv[1]
fixture = json.load(open(os.path.join(runtime, "tracegen/bootstrap.json")))
org_id = fixture["org_id"]
keys = []
def add(pk, label, role):
    keys.append({"key_id": pk["key_id"], "org_id": org_id, "qx": pk["qx"], "qy": pk["qy"],
                 "label": label, "role": role})
add(fixture["admin_key"], "org_admin", "org_admin")
for i, pk in enumerate(fixture["operator_keys"], start=1):
    add(pk, f"op-{i}", "operator")
add(fixture["probe_key"], "probe_op", "probe_op")
art = os.path.join(runtime, "channel-artifacts")
open(os.path.join(art, "bootstrap-keys.json"), "w").write(json.dumps(keys))
probes = json.load(open(os.path.join(runtime, "tracegen/probes.json")))
os.makedirs(os.path.join(runtime, "probes"), exist_ok=True)
for name in ("valid_receive", "invalid_receive"):
    open(os.path.join(runtime, "probes", name + ".json"), "w").write(json.dumps(probes[name]))
print(len(keys))
PYEOF
    local boot_arg valid_arg invalid_arg boot_out valid_out invalid_out
    boot_arg="$(cat "${runtime}/channel-artifacts/bootstrap-keys.json")" \
        || { echo "PROBE_MISMATCH read bootstrap-keys.json" >&2; return 3; }
    valid_arg="$(cat "${runtime}/probes/valid_receive.json")" \
        || { echo "PROBE_MISMATCH read valid probe" >&2; return 3; }
    invalid_arg="$(cat "${runtime}/probes/invalid_receive.json")" \
        || { echo "PROBE_MISMATCH read invalid probe" >&2; return 3; }
    boot_out="$(_fabric_invoke "$project" "$runtime" peer0-org1 BootstrapKeys "$boot_arg" 2>&1)" || {
        case "$boot_out" in
            *"could not launch chaincode"*|*"connection error"*|*"transaction invalidated"*)
                _fabric_log "BootstrapKeys invoke infrastructure failure: ${boot_out}"; return 1 ;;
            *) echo "BOOTSTRAP_INVOKE_FAILED contract error: ${boot_out}" >&2; return 3 ;;
        esac
    }
    _fabric_write_probe "${probe_out_dir}/bootstrapkeys-${profile}.log" "$boot_out" || return 3
    case "$(printf '%s' "$boot_out" | tr -d '\\')" in
        *'"bootstrapped"'*) ;;
        *) echo "PROBE_MISMATCH BootstrapKeys unexpected response: ${boot_out}" >&2; return 3 ;;
    esac
    valid_out="$(_fabric_invoke "$project" "$runtime" peer0-org1 SubmitAction "$valid_arg" 2>&1)" \
        || { _fabric_log "positive probe invoke failed: ${valid_out}"; return 1; }
    _fabric_write_probe "${probe_out_dir}/probe-valid-${profile}.log" "$valid_out" || return 3
    case "$(printf '%s' "$valid_out" | tr -d '\\')" in
        *'"status":"applied"'*) ;;
        *) echo "PROBE_MISMATCH positive probe not applied: ${valid_out}" >&2; return 3 ;;
    esac
    invalid_out="$(_fabric_invoke "$project" "$runtime" peer0-org1 SubmitAction "$invalid_arg" 2>&1)" \
        || { _fabric_log "negative probe invoke failed: ${invalid_out}"; return 1; }
    _fabric_write_probe "${probe_out_dir}/probe-invalid-${profile}.log" "$invalid_out" || return 3
    case "$(printf '%s' "$invalid_out" | tr -d '\\')" in
        *'"reject_reason":3'*) ;;
        *) echo "PROBE_MISMATCH negative probe want reject_reason 3: ${invalid_out}" >&2; return 3 ;;
    esac
    _fabric_record_cc_containers "$runtime" || return 1

    # --- Prometheus operations samples (all 8 endpoints) ---
    echo "FABRIC_PHASE=metrics profile=${profile}" >&2
    python3 - "$runtime" "$profile" "$probe_out_dir" <<'PYEOF' \
        || { echo "METRICS_PROBE_FAILED (see ${probe_out_dir}/metrics-${profile}.json)" >&2; return 3; }
import json, os, sys, urllib.request

runtime, profile, out_dir = sys.argv[1], sys.argv[2], sys.argv[3]
ports = json.load(open(os.path.join(runtime, "ports.json")))
report = {"profile": profile, "peers": {}, "orderers": {}, "leader_orderers": []}
def fetch(host, port):
    with urllib.request.urlopen(f"http://{host}:{port}/metrics", timeout=15) as r:
        return r.read().decode()
for name, ep in sorted(ports["peers"].items()):
    try:
        text = fetch(ep["operations_host"], ep["operations_port"])
    except Exception as e:
        report["peers"][name] = {"error": f"fetch failed: {e}"}
        continue
    series = {}
    for line in text.splitlines():
        if line.startswith("#") or not line.strip():
            continue
        parts = line.rsplit(None, 1)
        if len(parts) == 2 and "blockchain_height" in parts[0]:
            try:
                series[parts[0]] = float(parts[1])
            except ValueError:
                pass
    report["peers"][name] = {"ledger_series": series}
for name, ep in sorted(ports["orderers"].items()):
    try:
        text = fetch(ep["operations_host"], ep["operations_port"])
    except Exception as e:
        report["orderers"][name] = {"error": f"fetch failed: {e}"}
        continue
    leader = {}
    for line in text.splitlines():
        if line.startswith("#") or not line.strip():
            continue
        parts = line.rsplit(None, 1)
        base = parts[0].split("{")[0]
        if len(parts) == 2 and "is_leader" in base:
            try:
                leader[parts[0]] = float(parts[1])
            except ValueError:
                pass
    report["orderers"][name] = {"leader_series": leader}
    if any(v == 1.0 for v in leader.values()):
        report["leader_orderers"].append(name)
report["ok"] = (
    all("ledger_series" in v and v["ledger_series"] for v in report["peers"].values())
    and len(report["leader_orderers"]) == 1
)
out = os.path.join(out_dir, f"metrics-{profile}.json")
tmp = out + ".tmp"
open(tmp, "w").write(json.dumps(report, indent=2) + "\n")
os.replace(tmp, out)
if not report["ok"]:
    print(f"metrics probe not ok: peers={report['peers']} leader_orderers={report['leader_orderers']}", file=sys.stderr)
    sys.exit(1)
PYEOF

    # --- Real Gateway evaluate via discovery-registered gateway service ---
    echo "FABRIC_PHASE=gateway profile=${profile}" >&2
    local probe_item gw_port gw_out
    probe_item="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["item_ids"][0])' "${runtime}/probes/valid_receive.json")" \
        || { echo "GATEWAY_PROBE_FAILED read probe item" >&2; return 3; }
    gw_port="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["peers"]["Org1"]["port"])' "${runtime}/ports.json")" \
        || { echo "GATEWAY_PROBE_FAILED read peer port" >&2; return 3; }
    gw_out="$(cd "${FABRIC_DIR}/chaincode/gatewayprobe" && timeout 300 go run . \
        -endpoint "127.0.0.1:${gw_port}" \
        -server-name peer0.org1.example.com \
        -tls-ca "${runtime}/public-roots/peer-org1/tls-ca.crt" \
        -msp-id Org1MSP \
        -cert "${runtime}/crypto-config/peerOrganizations/org1.example.com/users/Admin@org1.example.com/msp/signcerts/Admin@org1.example.com-cert.pem" \
        -key "${runtime}/crypto-config/peerOrganizations/org1.example.com/users/Admin@org1.example.com/msp/keystore/priv_sk" \
        -channel "$FABRIC_CHANNEL_ID" -chaincode "$FABRIC_CHAINCODE_NAME" \
        -function GetItem -arg "$probe_item" -expect Received 2>&1)" \
        || { echo "GATEWAY_PROBE_FAILED ${gw_out}" >&2; _fabric_write_probe "${probe_out_dir}/gateway-${profile}.log" "$gw_out" || true; return 3; }
    _fabric_write_probe "${probe_out_dir}/gateway-${profile}.log" "$gw_out" || return 3
    case "$gw_out" in
        *GATEWAY_OK*) ;;
        *) echo "GATEWAY_PROBE_FAILED ${gw_out}" >&2; return 3 ;;
    esac
    _fabric_record_cc_containers "$runtime" || return 1

    python3 - "$profile" "$project" "$probe_out_dir" "$FABRIC_CHANNEL_ID" "$FABRIC_CHAINCODE_NAME" "$FABRIC_CHAINCODE_VERSION" "$FABRIC_ENDORSEMENT_POLICY" <<'PYEOF' \
        || { echo "PROBE_OUTPUT_FAILED fabric-check json" >&2; return 3; }
import json, os, sys
profile, project, out_dir, channel, chaincode, version, policy = sys.argv[1:8]
data = {
    "profile": profile, "project": project, "channel_id": channel,
    "chaincode": chaincode, "chaincode_version": version, "sequence": 1,
    "endorsement_policy": policy,
    "bootstrap_keys": "bootstrapped",
    "probes": {"valid_receive": "applied", "invalid_receive_reject_reason": 3},
    "metrics": "prometheus_leader_verified",
    "gateway": "evaluate_ok",
    "state": "left_up_for_runner",
}
out = os.path.join(out_dir, f"fabric-check-{profile}.json")
tmp = out + ".tmp"
open(tmp, "w").write(json.dumps(data, indent=2) + "\n")
os.replace(tmp, out)
PYEOF
    _fabric_log "fabric_check ${profile} ok; cluster left UP (project=${project})"
    echo "FABRIC_PHASE=check_done profile=${profile}" >&2
    return 0
}

# fabric_down <project> <runtime_dir>
# Removes ONLY: (1) chaincode containers whose image matches this
# invocation's recorded package id, (2) the compose project stack.
# Any failure (removal, compose down, network rm) returns nonzero.
fabric_down() {
    local project="$1" runtime="$2"
    runtime="$(_fabric_abs "$runtime")"
    mkdir -p "${runtime}/logs"
    local rc=0
    _fabric_remove_cc_containers "$project" "$runtime" all || rc=1
    _fabric_compose "$project" "$runtime" --profile netem down -v --remove-orphans \
        >"${runtime}/logs/compose-down.log" 2>&1 || rc=1
    local network="${project}-fabric-net"
    if docker network inspect "$network" >/dev/null 2>&1; then
        docker network rm "$network" >>"${runtime}/logs/compose-down.log" 2>&1 || rc=1
    fi
    if [ "$rc" -ne 0 ]; then
        _fabric_log "fabric_down project=${project} FAILED (see ${runtime}/logs/compose-down.log)"
        return 1
    fi
    _fabric_log "fabric_down project=${project} done"
    return 0
}
