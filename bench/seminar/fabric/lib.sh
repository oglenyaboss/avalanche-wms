# Fabric library for the seminar bench. Intentionally UNLOCKED: this file
# never takes any lock itself. Callers (#4b runner, preflight.sh) hold the
# single external lease around one profile lifecycle.
#
# Exported seam (see also payload for #121):
#   fabric_up   <raft|smartbft> <project> <runtime_dir>
#   fabric_check <raft|smartbft> <project> <runtime_dir> <trace_dir>
#   fabric_down <project> <runtime_dir>
# fabric_up generates crypto material + genesis block + anchor txs under
# <runtime_dir> (ignored bench/seminar/.runtime/...), pulls images, starts
# 4 peers + 4 orderers via compose.yaml and writes <runtime_dir>/ports.json
# (dynamic loopback host ports). fabric_check joins orderers via osnadmin,
# joins peers, submits anchor updates, installs/approves/commits the
# chaincode with OutOf(3, Org1..Org4) endorsement, runs BootstrapKeys plus
# one positive and one negative 1-item probe, and LEAVES THE CLUSTER UP for
# the runner. fabric_down removes compose containers/volumes/network and
# any chaincode containers attached to the project network.
# Exit codes: 1 = infrastructure/lifecycle failure (FABRIC_PHASE=... marker
# on stderr), 3 = probe assertion mismatch (code-level failure, marker
# PROBE_MISMATCH). All waits are bounded by FABRIC_WAIT_TIMEOUT (default 300s).

FABRIC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
FABRIC_COMPOSE="${FABRIC_DIR}/compose.yaml"
FABRIC_TOOLS_IMAGE="${FABRIC_TOOLS_IMAGE:-seminar-fabric-tools:3.1.5}"
FABRIC_CCENV_IMAGE="${FABRIC_CCENV_IMAGE:-hyperledger/fabric-ccenv:3.1.5}"
FABRIC_CHANNEL_ID="${FABRIC_CHANNEL_ID:-warehouse}"
FABRIC_CHAINCODE_NAME="${FABRIC_CHAINCODE_NAME:-seminar}"
FABRIC_CHAINCODE_VERSION="${FABRIC_CHAINCODE_VERSION:-1.0}"
FABRIC_CHAINCODE_LABEL="${FABRIC_CHAINCODE_LABEL:-seminar_1.0}"
FABRIC_ENDORSEMENT_POLICY="${FABRIC_ENDORSEMENT_POLICY:-OutOf(3, 'Org1MSP.peer', 'Org2MSP.peer', 'Org3MSP.peer', 'Org4MSP.peer')}"
FABRIC_WAIT_TIMEOUT="${FABRIC_WAIT_TIMEOUT:-300}"
FABRIC_ORDERER_ENDPOINT="orderer1.example.com:7050"
FABRIC_ORDERER_CA="/var/hyperledger/crypto/ordererOrganizations/example.com/orderers/orderer1.example.com/tls/ca.crt"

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

_fabric_compose() {
    local project="$1" runtime="$2"; shift 2
    SEMINAR_PROJECT="$project" SEMINAR_RUNTIME_DIR="$runtime" \
        docker compose -p "$project" -f "$FABRIC_COMPOSE" "$@"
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

_fabric_pull_images() {
    docker pull hyperledger/fabric-peer:3.1.5 >/dev/null || return 1
    docker pull hyperledger/fabric-orderer:3.1.5 >/dev/null || return 1
    docker pull "$FABRIC_CCENV_IMAGE" >/dev/null || return 1
}


# osnadmin is not shipped in the orderer image; run it from the tools image
# attached to the project network, with crypto material mounted read-only.
_fabric_osnadmin() {
    local project="$1" runtime="$2"; shift 2
    docker run --rm --network "${project}-fabric-net" \
        -v "${runtime}/crypto-config:/crypto:ro" -v "${runtime}/channel-artifacts:/artifacts:ro" \
        "$FABRIC_TOOLS_IMAGE" osnadmin "$@"
}

_fabric_osnadmin_args() {
    local n="$1"
    echo "-o orderer${n}.example.com:9443 --ca-file /crypto/ordererOrganizations/example.com/orderers/orderer${n}.example.com/tls/ca.crt --client-cert /crypto/ordererOrganizations/example.com/users/Admin@example.com/msp/signcerts/Admin@example.com-cert.pem --client-key /crypto/ordererOrganizations/example.com/users/Admin@example.com/msp/keystore/priv_sk"
}

# fabric_up <raft|smartbft> <project> <runtime_dir>
fabric_up() {
    local profile="$1" project="$2" runtime="$3"
    local profile_name
    profile_name="$(_fabric_profile_name "$profile")" || {
        _fabric_log "fabric_up: profile must be raft|smartbft, got ${profile}"; return 1; }
    runtime="$(_fabric_abs "$runtime")"
    mkdir -p "${runtime}/channel-artifacts" "${runtime}/logs"

    echo "FABRIC_PHASE=genesis profile=${profile}" >&2
    cp "${FABRIC_DIR}/config/configtx.yaml" "${FABRIC_DIR}/config/crypto-config.yaml" \
       "${FABRIC_DIR}/config/core.yaml" "${FABRIC_DIR}/config/orderer.yaml" "${runtime}/" || return 1
    printf '%s\n' "$profile" > "${runtime}/profile.txt"
    if [ ! -d "${runtime}/crypto-config" ]; then
        _fabric_tools "$runtime" cryptogen generate --config=crypto-config.yaml --output=crypto-config \
            >"${runtime}/logs/cryptogen.log" 2>&1 || { _fabric_log "cryptogen failed"; return 1; }
    fi
    _fabric_tools "$runtime" configtxgen -profile "$profile_name" -channelID "$FABRIC_CHANNEL_ID" \
        -outputBlock "channel-artifacts/genesis.block" \
        >"${runtime}/logs/configtxgen.log" 2>&1 || { _fabric_log "configtxgen ${profile_name} failed"; return 1; }
    cp "${runtime}/channel-artifacts/genesis.block" "${runtime}/channel-artifacts/genesis-${profile}.block"
    # Fabric 3.1.5 configtxgen has no -outputAnchorPeersUpdate flag: the
    # genesis block already encodes each org's AnchorPeers from configtx.yaml.

    echo "FABRIC_PHASE=pull profile=${profile}" >&2
    _fabric_pull_images || { _fabric_log "image pull failed"; return 1; }

    echo "FABRIC_PHASE=up profile=${profile}" >&2
    _fabric_compose "$project" "$runtime" up -d \
        peer0-org1 peer0-org2 peer0-org3 peer0-org4 \
        orderer1 orderer2 orderer3 orderer4 \
        >"${runtime}/logs/compose-up.log" 2>&1 || { _fabric_log "compose up failed"; return 1; }

    echo "FABRIC_PHASE=wait_orderer profile=${profile}" >&2
    local waited=0 admin_ok=false
    while [ "$waited" -lt "$FABRIC_WAIT_TIMEOUT" ]; do
        if _fabric_osnadmin "$project" "$runtime" channel list $(_fabric_osnadmin_args 1) >/dev/null 2>&1; then
            admin_ok=true; break
        fi
        sleep 2; waited=$((waited + 2))
    done
    [ "$admin_ok" = true ] || { _fabric_log "timeout waiting for orderer admin server after ${FABRIC_WAIT_TIMEOUT}s"; return 1; }
    for n in 1 2 3 4; do
        _fabric_wait_probe "$project" "$runtime" "peer0-org${n}" "peer org${n} version" 'peer version >/dev/null' || return 1
    done

    # Record dynamic host ports for the runner (#123).
    python3 - "$project" "$profile" "$runtime" "$FABRIC_COMPOSE" <<'PYEOF' || { _fabric_log "ports.json generation failed"; return 1; }
import json, os, subprocess, sys

project, profile, runtime, compose = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
def host_port(service, container_port):
    out = subprocess.run(
        ["docker", "compose", "-p", project, "-f", compose, "port", service, str(container_port)],
        capture_output=True, text=True, env={**os.environ, "SEMINAR_PROJECT": project, "SEMINAR_RUNTIME_DIR": runtime},
    ).stdout.strip().splitlines()
    if not out:
        raise SystemExit(f"no host port for {service}:{container_port}")
    return int(out[0].rsplit(":", 1)[1])

data = {
    "profile": profile,
    "project": project,
    "channel_id": "warehouse",
    "chaincode": "seminar",
    "endorsement_policy": "OutOf(3, 'Org1MSP.peer', 'Org2MSP.peer', 'Org3MSP.peer', 'Org4MSP.peer')",
    "peers": {f"Org{n}": {"host": "127.0.0.1", "port": host_port(f"peer0-org{n}", 7051),
                          "peer_address": f"peer0.org{n}.example.com:7051", "msp_id": f"Org{n}MSP"} for n in (1, 2, 3, 4)},
    "orderers": {f"orderer{n}": {"host": "127.0.0.1", "port": host_port(f"orderer{n}", 7050),
                                 "address": f"orderer{n}.example.com:7050"} for n in (1, 2, 3, 4)},
}
open(os.path.join(runtime, "ports.json"), "w").write(json.dumps(data, indent=2) + "\n")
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
        peer chaincode invoke -o "$FABRIC_ORDERER_ENDPOINT" --tls --cafile "$FABRIC_ORDERER_CA" \
        -C "$FABRIC_CHANNEL_ID" -n "$FABRIC_CHAINCODE_NAME" \
        -c "$(cat "${runtime}/channel-artifacts/invoke-args.json")" \
        --peerAddresses peer0.org1.example.com:7051 --peerAddresses peer0.org2.example.com:7051 \
        --peerAddresses peer0.org3.example.com:7051 --peerAddresses peer0.org4.example.com:7051 \
        --tlsRootCertFiles /var/hyperledger/crypto/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt \
        --tlsRootCertFiles /var/hyperledger/crypto/peerOrganizations/org2.example.com/peers/peer0.org2.example.com/tls/ca.crt \
        --tlsRootCertFiles /var/hyperledger/crypto/peerOrganizations/org3.example.com/peers/peer0.org3.example.com/tls/ca.crt \
        --tlsRootCertFiles /var/hyperledger/crypto/peerOrganizations/org4.example.com/peers/peer0.org4.example.com/tls/ca.crt \
        --waitForEvent --waitForEventTimeout 120s
}

# fabric_check <raft|smartbft> <project> <runtime_dir> <trace_dir>
fabric_check() {
    local profile="$1" project="$2" runtime="$3" trace_dir="$4"
    local profile_name
    profile_name="$(_fabric_profile_name "$profile")" || {
        _fabric_log "fabric_check: profile must be raft|smartbft, got ${profile}"; return 1; }
    runtime="$(_fabric_abs "$runtime")"
    mkdir -p "$trace_dir" "${runtime}/logs"
    local orderer_tls_ca="$FABRIC_ORDERER_CA"
    local admin_cert="/var/hyperledger/crypto/ordererOrganizations/example.com/users/Admin@example.com/msp/signcerts/Admin@example.com-cert.pem"
    local admin_key_glob="/var/hyperledger/crypto/ordererOrganizations/example.com/users/Admin@example.com/msp/keystore/*"

    # --- orderers join via osnadmin (idempotent) ---
    echo "FABRIC_PHASE=orderer_join profile=${profile}" >&2
    : > "${runtime}/logs/orderer-join.log"
    for n in 1 2 3 4; do
        # shellcheck disable=SC2046
        if _fabric_osnadmin "$project" "$runtime" channel list $(_fabric_osnadmin_args "$n") 2>>"${runtime}/logs/orderer-join.log" | grep -q "${FABRIC_CHANNEL_ID}"; then
            continue
        fi
        # osnadmin exits 0 even on HTTP errors; require Status: 201.
        # shellcheck disable=SC2046
        local join_out
        join_out="$(_fabric_osnadmin "$project" "$runtime" channel join \
            --channelID "${FABRIC_CHANNEL_ID}" --config-block /artifacts/genesis.block \
            $(_fabric_osnadmin_args "$n") 2>&1)"
        echo "$join_out" >>"${runtime}/logs/orderer-join.log"
        case "$join_out" in
            *"Status: 201"*) ;;
            *) _fabric_log "osnadmin channel join orderer${n} failed: ${join_out}"; return 1 ;;
        esac
    done

    # --- peers join + anchor updates ---
    echo "FABRIC_PHASE=peer_join profile=${profile}" >&2
    for n in 1 2 3 4; do
        _fabric_exec_admin "$project" "$runtime" "peer0-org${n}" sh -c \
            "peer channel list 2>/dev/null | grep -q ${FABRIC_CHANNEL_ID} || peer channel join -b /var/hyperledger/channel-artifacts/genesis.block" \
            >>"${runtime}/logs/peer-join.log" 2>&1 \
            || { _fabric_log "peer channel join org${n} failed"; return 1; }
    done
    # Anchor peers are encoded in the genesis block (see fabric_up).
    for n in 1 2 3 4; do
        _fabric_wait_probe "$project" "$runtime" "peer0-org${n}" "channel info org${n}" \
            "peer channel getinfo -c ${FABRIC_CHANNEL_ID} >/dev/null" || return 1
    done

    # --- chaincode lifecycle ---
    echo "FABRIC_PHASE=chaincode_package profile=${profile}" >&2
    docker run --rm --user "$(id -u):$(id -g)" -v "${runtime}:/work" -v "${FABRIC_DIR}/chaincode:/chaincode:ro" \
        -w /work "$FABRIC_TOOLS_IMAGE" \
        peer lifecycle chaincode package "channel-artifacts/seminar-cc.tar.gz" \
            --path /chaincode --lang golang --label "$FABRIC_CHAINCODE_LABEL" \
        >"${runtime}/logs/cc-package.log" 2>&1 \
        || { _fabric_log "chaincode package failed"; return 1; }
    local pkg_id
    pkg_id="$(_fabric_exec "$project" "$runtime" peer0-org1 \
        peer lifecycle chaincode calculatepackageid \
            /var/hyperledger/channel-artifacts/seminar-cc.tar.gz 2>/dev/null | tail -n 1 | tr -d ' \r')"
    [ -n "$pkg_id" ] || { _fabric_log "calculatepackageid failed"; return 1; }

    echo "FABRIC_PHASE=chaincode_install profile=${profile}" >&2
    for n in 1 2 3 4; do
        if ! _fabric_exec_admin "$project" "$runtime" "peer0-org${n}" \
            peer lifecycle chaincode install /var/hyperledger/channel-artifacts/seminar-cc.tar.gz \
            >>"${runtime}/logs/cc-install.log" 2>&1; then
            # Re-running fabric_check on a live cluster: already installed is ok.
            if grep -q "already successfully installed" "${runtime}/logs/cc-install.log"; then
                _fabric_log "chaincode already installed on org${n} (idempotent)"
            else
                _fabric_log "chaincode install org${n} failed"; return 1
            fi
        fi
    done
    echo "FABRIC_PHASE=chaincode_approve profile=${profile}" >&2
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
            else
                _fabric_log "approveformyorg org${n} failed"; return 1
            fi
        fi
    done
    echo "FABRIC_PHASE=chaincode_commit profile=${profile}" >&2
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
        --tlsRootCertFiles /var/hyperledger/crypto/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt \
        --tlsRootCertFiles /var/hyperledger/crypto/peerOrganizations/org2.example.com/peers/peer0.org2.example.com/tls/ca.crt \
        --tlsRootCertFiles /var/hyperledger/crypto/peerOrganizations/org3.example.com/peers/peer0.org3.example.com/tls/ca.crt \
        --tlsRootCertFiles /var/hyperledger/crypto/peerOrganizations/org4.example.com/peers/peer0.org4.example.com/tls/ca.crt \
        >>"${runtime}/logs/cc-commit.log" 2>&1 \
        || { _fabric_log "chaincode commit failed"; return 1; }
    fi
    _fabric_exec_admin "$project" "$runtime" peer0-org1 \
        peer lifecycle chaincode querycommitted -C "$FABRIC_CHANNEL_ID" -n "$FABRIC_CHAINCODE_NAME" \
        >"${runtime}/logs/cc-querycommitted.log" 2>&1 \
        || { _fabric_log "querycommitted failed"; return 1; }
    grep -q "Version: ${FABRIC_CHAINCODE_VERSION}" "${runtime}/logs/cc-querycommitted.log" \
        || { _fabric_log "chaincode not committed"; return 1; }

    # Remove any stale exited chaincode container with this package name:
    # the peer docker controller does not clean it up and container creation
    # would fail with a name conflict on re-runs.
    local stale_cc
    stale_cc="$(docker ps -aq --filter "name=^/${FABRIC_CHAINCODE_LABEL}-" 2>/dev/null || true)"
    if [ -n "$stale_cc" ]; then
        echo "$stale_cc" | xargs -r docker rm -f >/dev/null 2>&1 || true
    fi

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
    boot_arg="$(cat "${runtime}/channel-artifacts/bootstrap-keys.json")"
    valid_arg="$(cat "${runtime}/probes/valid_receive.json")"
    invalid_arg="$(cat "${runtime}/probes/invalid_receive.json")"
    boot_out="$(_fabric_invoke "$project" "$runtime" peer0-org1 BootstrapKeys "$boot_arg" 2>&1)" \
        || { _fabric_log "BootstrapKeys invoke failed: ${boot_out}"; return 1; }
    echo "$boot_out" > "${trace_dir}/bootstrapkeys-${profile}.log"
    case "$(printf '%s' "$boot_out" | tr -d '\\')" in
        *'"bootstrapped"'*) ;;
        *) echo "PROBE_MISMATCH BootstrapKeys unexpected response: ${boot_out}" >&2; return 3 ;;
    esac
    valid_out="$(_fabric_invoke "$project" "$runtime" peer0-org1 SubmitAction "$valid_arg" 2>&1)" \
        || { _fabric_log "positive probe invoke failed: ${valid_out}"; return 1; }
    echo "$valid_out" > "${trace_dir}/probe-valid-${profile}.log"
    case "$(printf '%s' "$valid_out" | tr -d '\\')" in
        *'"status":"applied"'*) ;;
        *) echo "PROBE_MISMATCH positive probe not applied: ${valid_out}" >&2; return 3 ;;
    esac
    invalid_out="$(_fabric_invoke "$project" "$runtime" peer0-org1 SubmitAction "$invalid_arg" 2>&1)" \
        || { _fabric_log "negative probe invoke failed: ${invalid_out}"; return 1; }
    echo "$invalid_out" > "${trace_dir}/probe-invalid-${profile}.log"
    case "$(printf '%s' "$invalid_out" | tr -d '\\')" in
        *'"reject_reason":3'*) ;;
        *) echo "PROBE_MISMATCH negative probe want reject_reason 3: ${invalid_out}" >&2; return 3 ;;
    esac

    python3 - "$profile" "$project" "$trace_dir" "$FABRIC_ENDORSEMENT_POLICY" <<'PYEOF'
import json, sys
profile, project, trace_dir, policy = sys.argv[1:5]
data = {
    "profile": profile, "project": project, "channel_id": "warehouse",
    "chaincode": "seminar", "chaincode_version": "1.0", "sequence": 1,
    "endorsement_policy": policy,
    "bootstrap_keys": "bootstrapped",
    "probes": {"valid_receive": "applied", "invalid_receive_reject_reason": 3},
    "state": "left_up_for_runner",
}
open(f"{trace_dir}/fabric-check-{profile}.json", "w").write(json.dumps(data, indent=2) + "\n")
PYEOF
    _fabric_log "fabric_check ${profile} ok; cluster left UP (project=${project})"
    echo "FABRIC_PHASE=check_done profile=${profile}" >&2
    return 0
}

# fabric_down <project> <runtime_dir>
fabric_down() {
    local project="$1" runtime="$2"
    runtime="$(_fabric_abs "$runtime")"
    # Remove chaincode containers the peers launched onto the project
    # network (compose does not own them), then the compose stack itself.
    local network="${project}-fabric-net"
    if docker network inspect "$network" >/dev/null 2>&1; then
        local attached owned id
        owned="$(docker ps -aq --filter "label=seminar.project=${project}" 2>/dev/null | sort -u)"
        attached="$(docker network inspect -f '{{range $k,$v := .Containers}}{{$k}}{{"\n"}}{{end}}' "$network" 2>/dev/null || true)"
        for id in $attached; do
            case " ${owned} " in
                *" ${id} "*) ;;
                *) docker rm -f "$id" >/dev/null 2>&1 || true ;;
            esac
        done
    fi
    local stale_cc2
    stale_cc2="$(docker ps -aq --filter "name=^/${FABRIC_CHAINCODE_LABEL}-" 2>/dev/null || true)"
    if [ -n "$stale_cc2" ]; then
        echo "$stale_cc2" | xargs -r docker rm -f >/dev/null 2>&1 || true
    fi
    _fabric_compose "$project" "$runtime" down -v --remove-orphans \
        >"${runtime}/logs/compose-down.log" 2>&1 || true
    docker network rm "$network" >/dev/null 2>&1 || true
    _fabric_log "fabric_down project=${project} done"
    return 0
}
