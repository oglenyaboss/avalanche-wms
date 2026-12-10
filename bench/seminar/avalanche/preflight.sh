#!/usr/bin/env bash
# preflight.sh — live verification of the avalanche bench before measurement.
# Env contract (set by run.sh):
#   PROFILE=snow32|snow43 RUNTIME_DIR TRACE_DIR OUT_DIR PLATFORM_META_OUT
#   P_RPC_URL (val1 /ext/bc/P) RPC_URL (val1 chain RPC)
#   VAL1_URL..VAL10_URL OBS_URL (http bases, host loopback; unused VAL<i> may be empty)
#   SUBNET_ID BLOCKCHAIN_ID
#   EVMRUNNER_BIN SEMINAR_INIT_BIN OWNER_SEED (default 20261209)
#   SEMINAR_PROJECT COMPOSE_FILE DEPLOYER_BIN (host deployer, key in-memory only)
# Writes platform-meta JSON (manifest platform_meta fragment) to PLATFORM_META_OUT.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/collect-metrics.sh"

PROFILE="${PROFILE:?PROFILE=snow32|snow43 required}"
RUNTIME_DIR="${RUNTIME_DIR:?RUNTIME_DIR required}"
TRACE_DIR="${TRACE_DIR:?TRACE_DIR required}"
OUT_DIR="${OUT_DIR:?OUT_DIR required}"
PLATFORM_META_OUT="${PLATFORM_META_OUT:?PLATFORM_META_OUT required}"
P_RPC_URL="${P_RPC_URL:?P_RPC_URL required}"
RPC_URL="${RPC_URL:?RPC_URL required}"
SUBNET_ID="${SUBNET_ID:?SUBNET_ID required}"
BLOCKCHAIN_ID="${BLOCKCHAIN_ID:?BLOCKCHAIN_ID required}"
OWNER_SEED="${OWNER_SEED:-20261209}"
EVMRUNNER_BIN="${EVMRUNNER_BIN:?EVMRUNNER_BIN required}"
SEMINAR_INIT_BIN="${SEMINAR_INIT_BIN:?SEMINAR_INIT_BIN required}"
DEPLOYER_BIN="${DEPLOYER_BIN:?DEPLOYER_BIN required}"
PROJECT="${SEMINAR_PROJECT:?SEMINAR_PROJECT required}"
COMPOSE_FILE="${COMPOSE_FILE:-$SCRIPT_DIR/compose.yaml}"
NODE_COUNT="${NODES:-${SEMINAR_NODE_COUNT:-}}"
if [ -z "$NODE_COUNT" ]; then
    NODE_COUNT="$(jq -r '[.nodes[] | select(.role=="validator")] | length' "$RUNTIME_DIR/nodes.json" 2>/dev/null || echo 4)"
fi
case "$NODE_COUNT" in 4|7|10) ;; *) echo "preflight: NODES=$NODE_COUNT want 4|7|10" >&2; exit 2 ;; esac
VAL_NAMES=()
for _i in $(seq 1 "$NODE_COUNT"); do VAL_NAMES+=("val$_i"); done

case "$PROFILE" in
    snow32) K=3; ALPHA=2 ;;
    snow43) K=4; ALPHA=3 ;;
    *) echo "preflight: unknown PROFILE $PROFILE" >&2; exit 2 ;;
esac
BETA=20
# minPercentConnected (percent) = alpha/k*80 + 20  [fraction: alpha/k*(1-0.2)+0.2]
MIN_PCT=$(awk -v a="$ALPHA" -v k="$K" 'BEGIN {printf "%.2f", (a/k)*80 + 20}')

fail() { echo "preflight: FAIL: $*" >&2; exit 1; }

curl_bounded() { timeout -k 5s 30s curl -s -m 25 "$@"; }

rpc_result() {
    # rpc_result <url> <json-body> -> .result or empty; prints RPC error to stderr of caller file?
    curl_bounded -X POST -H 'Content-Type: application/json' --data "$2" "$1" | jq -r '.result // empty'
}

compose_cmd() { docker compose --project-directory "$SCRIPT_DIR" -p "$PROJECT" -f "$COMPOSE_FILE" "$@"; }

read_shared() {
    timeout -k 5s 30s docker run --rm --entrypoint cat -v "${PROJECT}_shared_state:/shared:ro" seminar119/foundry-contract-deploy:stable-0.8.28-solc "/shared/$1" 2>/dev/null || true
}

# (a) exactly $NODE_COUNT subnet validators, weight 100 each, matching runtime NodeIDs.
echo "==> preflight: subnet validators (platform.getCurrentValidators)"
VALS_JSON=$(curl_bounded -X POST -H 'Content-Type: application/json' \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"platform.getCurrentValidators\",\"params\":{\"subnetID\":\"${SUBNET_ID}\"}}" \
    "$P_RPC_URL") || fail "getCurrentValidators RPC failed"
[ -n "$VALS_JSON" ] || fail "getCurrentValidators empty response"
COUNT=$(printf '%s' "$VALS_JSON" | jq -r '.result.validators | length')
[ "$COUNT" = "$NODE_COUNT" ] || fail "subnet validator count=$COUNT want $NODE_COUNT: $(printf '%s' "$VALS_JSON" | head -c 400)"
BAD_WEIGHTS=$(printf '%s' "$VALS_JSON" | jq -r '[.result.validators[] | select(.weight != "100")] | length')
[ "$BAD_WEIGHTS" = "0" ] || fail "validators with weight != 100: $BAD_WEIGHTS"
MISMATCH=$(printf '%s' "$VALS_JSON" | jq -r --slurpfile nodes "$RUNTIME_DIR/nodes.json" '
    [.result.validators[].nodeID] as $live
    | [$nodes[0].nodes[] | select(.role=="validator") | .node_id] as $want
    | if ($live | sort) == ($want | sort) then 0 else 1 end')
[ "$MISMATCH" = "0" ] || fail "live validator NodeIDs do not match runtime nodes.json"

# Effective snow params come from the rendered node config (avalanchego has
# no RPC for them); the file is the config the nodes actually booted with.
for node in "${VAL_NAMES[@]}" obs1; do
    cfg="$RUNTIME_DIR/$node/node-config.json"
    [ -f "$cfg" ] || fail "missing rendered config $cfg"
    sk=$(jq -r '.["snow-sample-size"]' "$cfg")
    sa=$(jq -r '.["snow-quorum-size"]' "$cfg")
    sb=$(jq -r '.["snow-commit-threshold"]' "$cfg")
    ss=$(jq -r '.["sybil-protection-enabled"]' "$cfg")
    [ "$sk" = "$K" ] && [ "$sa" = "$ALPHA" ] && [ "$sb" = "$BETA" ] \
        || fail "$node snow params k=$sk alpha=$sa beta=$sb want $K/$ALPHA/$BETA"
    [ "$ss" = "true" ] || fail "$node sybil-protection-enabled=$ss want true"
done
echo "==> preflight: validators OK ($NODE_COUNT x weight 100, k=$K alpha=$ALPHA beta=$BETA, minPercentConnected=${MIN_PCT}%)"

# (b) all nodes healthy at 100% connected weight before measurement.
echo "==> preflight: node health (connected=100%, healthy=true)"
for _node_name in "${VAL_NAMES[@]}" obs1; do
    if [ "$_node_name" = "obs1" ]; then
        url="${OBS_URL:?}"
    else
        _var="${_node_name/val/VAL}_URL"
        url="${!_var:?}"
    fi
    name="$_node_name"
    ok=""
    for _ in $(seq 1 30); do
        h=$(curl_bounded "${url}/ext/health" || true)
        if [ -n "$h" ] && [ "$(health_bool "$h")" = "true" ]; then
            frac=$(health_percent "$h" "$BLOCKCHAIN_ID")
            if [ -n "$frac" ] && [ "$(printf '%s' "$frac" | awk '{print ($1 > 0.999)}')" = "1" ]; then
                ok=1; break
            fi
        fi
        sleep 2
    done
    [ -n "$ok" ] || fail "$name not healthy at 100% connected weight within 60s"
    echo "    $name healthy, connected=100%"
done

# (c) contracts deployed: Foundry compiles inside contract-deploy
# (keyless, writable cache/out); the host-side deployer signs with the
# owner key held only in its own process memory (never Docker metadata/argv).
echo "==> preflight: contracts"
REGISTRY=""; WMS=""
if [ -f "$OUT_DIR/contracts.json" ]; then
    REGISTRY=$(jq -r '.registry // empty' "$OUT_DIR/contracts.json")
    WMS=$(jq -r '.wms // empty' "$OUT_DIR/contracts.json")
fi
code_of() {
    curl_bounded -X POST -H 'Content-Type: application/json' \
        --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_getCode\",\"params\":[\"$1\",\"latest\"]}" \
        "$RPC_URL" | jq -r '.result // empty'
}
needs_deploy=0
[ -n "$REGISTRY" ] || needs_deploy=1
[ -n "$WMS" ] || needs_deploy=1
if [ "$needs_deploy" = "0" ]; then
    [ "$(code_of "$REGISTRY")" = "0x" ] && needs_deploy=1
    [ "$(code_of "$WMS")" = "0x" ] && needs_deploy=1
fi
if [ "$needs_deploy" = "1" ]; then
    echo "==> preflight: compiling contracts via Foundry service (keyless)"
    timeout -k 5s 600s docker compose --project-directory "$SCRIPT_DIR" -p "$PROJECT" -f "$COMPOSE_FILE" run --rm contract-deploy > "$OUT_DIR/contract-deploy.log" 2>&1 \
        || { cat "$OUT_DIR/contract-deploy.log" >&2; fail "contract compile failed"; }
    mkdir -p "$OUT_DIR/artifacts"
    for name in ConsortiumRegistry SignedMappingWMS; do
        timeout -k 5s 30s timeout -k 5s 30s docker run --rm --entrypoint cat -v "${PROJECT}_shared_state:/shared:ro" seminar119/foundry-contract-deploy:stable-0.8.28-solc "/shared/artifacts/$name.json" > "$OUT_DIR/artifacts/$name.json" 2>/dev/null \
            || fail "artifact $name capture failed"
        [ -s "$OUT_DIR/artifacts/$name.json" ] || fail "artifact $name empty"
    done
    echo "==> preflight: deploying via host deployer (key in host memory only)"
    timeout -k 5s 600s "$DEPLOYER_BIN" --rpc "$RPC_URL" --seed "$OWNER_SEED" \
        --registry-artifact "$OUT_DIR/artifacts/ConsortiumRegistry.json" \
        --wms-artifact "$OUT_DIR/artifacts/SignedMappingWMS.json" \
        --out "$OUT_DIR/contracts.json" > "$OUT_DIR/deployer.log" 2>&1 \
        || { cat "$OUT_DIR/deployer.log" >&2; fail "host deployer failed"; }
    REGISTRY=$(jq -r '.registry // empty' "$OUT_DIR/contracts.json")
    WMS=$(jq -r '.wms // empty' "$OUT_DIR/contracts.json")
    [ -n "$REGISTRY" ] && [ -n "$WMS" ] || fail "contract addresses missing after deploy"
fi
[ "$(code_of "$REGISTRY")" != "0x" ] || fail "ConsortiumRegistry $REGISTRY has no code"
[ "$(code_of "$WMS")" != "0x" ] || fail "SignedMappingWMS $WMS has no code"
echo "    registry=$REGISTRY wms=$WMS"

# (d) direct 160-byte P-256 precompile probes at 0x100.
echo "==> preflight: 160-byte P-256 probes (eth_call 0x100)"
PROBES="$TRACE_DIR/probes.json"
[ -f "$PROBES" ] || fail "missing $PROBES"
valid_data=$(jq -r '.raw_p256_valid.data' "$PROBES")
invalid_data=$(jq -r '.raw_p256_invalid.data' "$PROBES")
for d in "$valid_data" "$invalid_data"; do
    [ "${#d}" = "322" ] || fail "probe data length ${#d} want 322 (0x + 160 bytes)"
done
raw_valid=$(curl_bounded -X POST -H 'Content-Type: application/json' --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_call\",\"params\":[{\"to\":\"0x0000000000000000000000000000000000000100\",\"data\":\"${valid_data}\"},\"latest\"]}" "$RPC_URL" || true)
printf '%s' "$raw_valid" > "$OUT_DIR/probe-ethcall-valid.json"
valid_res=$(printf '%s' "$raw_valid" | jq -r '.result // empty')
valid_lower=$(printf '%s' "$valid_res" | tr 'A-F' 'a-f')
case "$valid_lower" in
    0x0000000000000000000000000000000000000000000000000000000000000001) ;;
    *) fail "valid 160B probe result=$valid_res want 0x00..01 (raw: $(printf '%s' "$raw_valid" | head -c 300))" ;;
esac
raw_invalid=$(curl_bounded -X POST -H 'Content-Type: application/json' --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_call\",\"params\":[{\"to\":\"0x0000000000000000000000000000000000000100\",\"data\":\"${invalid_data}\"},\"latest\"]}" "$RPC_URL" || true)
printf '%s' "$raw_invalid" > "$OUT_DIR/probe-ethcall-invalid.json"
invalid_res=$(printf '%s' "$raw_invalid" | jq -r '.result // empty')
[ "$invalid_res" = "0x" ] || fail "mutated probe result=$invalid_res want 0x"
echo "    valid=0x00..01 mutated=0x"

# (e) evmrunner bootstrap-and-probe (org + 5 keys, getKey, 1-item Receive
# with native P-256 gas proof, negative BadSignature probe).
echo "==> preflight: evmrunner --bootstrap-and-probe"
mkdir -p "$OUT_DIR/preflight"
timeout -k 5s 600s "$EVMRUNNER_BIN" \
    --rpc "$RPC_URL" --chain-id 99999 \
    --registry "$REGISTRY" --wms "$WMS" \
    --owner-seed "$OWNER_SEED" --gas-policy auto \
    --trace-dir "$TRACE_DIR" --out-dir "$OUT_DIR/preflight" \
    --bootstrap-and-probe --submit-timeout 60s --drain-timeout 180s \
    > "$OUT_DIR/preflight/evmrunner.log" 2>&1 \
    || { cat "$OUT_DIR/preflight/evmrunner.log" >&2; fail "evmrunner bootstrap-and-probe failed"; }
PROBE_RESULT="$OUT_DIR/preflight/probe-result.json"
[ -f "$PROBE_RESULT" ] || fail "probe-result.json missing"
P_OK=$(jq -r '.ok' "$PROBE_RESULT")
GAS=$(jq -r '.valid_receive.gas_used' "$PROBE_RESULT")
VSTATUS=$(jq -r '.valid_receive.status' "$PROBE_RESULT")
ISTATUS=$(jq -r '.invalid_receive.status' "$PROBE_RESULT")
IREASON=$(jq -r '.invalid_receive.reject_reason' "$PROBE_RESULT")
[ "$P_OK" = "true" ] || fail "probe-result ok=$P_OK"
[ "$VSTATUS" = "applied" ] || fail "valid probe status=$VSTATUS"
[ -n "$GAS" ] && [ "$GAS" -lt 140000 ] || fail "1-item Receive gas=$GAS want <140000 (native P-256)"
[ "$ISTATUS" = "rejected" ] && [ "$IREASON" = "3" ] || fail "invalid probe status=$ISTATUS reason=$IREASON want rejected/3 (BadSignature)"
echo "    probe ok: 1-item gas=$GAS (<140000), negative=BadSignature(3)"

mkdir -p "$(dirname "$PLATFORM_META_OUT")"
# Real staking NodeIDs for audit (CSV node_id stays the stable val1..obs1).
VAL_IDS=$(jq -r '[.nodes[] | select(.role=="validator") | .node_id] | join(",")' "$RUNTIME_DIR/nodes.json")
OBS_ID=$(jq -r '.nodes[] | select(.role=="observer") | .node_id' "$RUNTIME_DIR/nodes.json")
VAL1_ID=$(jq -r '.nodes[] | select(.name=="val1") | .node_id' "$RUNTIME_DIR/nodes.json")
WEIGHTS_STR="$(printf '100,%.0s' $(seq 1 "$NODE_COUNT") | sed 's/,$//')"
jq -n \
    --arg chain_id "$BLOCKCHAIN_ID" \
    --arg subnet_id "$SUBNET_ID" \
    --arg profile "$PROFILE" \
    --arg k "$K" --arg alpha "$ALPHA" --arg beta "$BETA" \
    --arg min_percent_connected "$MIN_PCT" \
    --arg p256_native_1item_gas "$GAS" \
    --arg validator_weights "$WEIGHTS_STR" \
    --arg node_count "$NODE_COUNT" \
    --arg validator_node_ids "$VAL_IDS" \
    --arg observer_node_id "$OBS_ID" \
    --arg val1_node_id "$VAL1_ID" \
    '{
        chain_id: $chain_id,
        subnet_id: $subnet_id,
        profile: $profile,
        k: $k,
        alpha: $alpha,
        beta: $beta,
        min_percent_connected: $min_percent_connected,
        validator_weights: $validator_weights,
        node_count: $node_count,
        sybil_protection_enabled: "true",
        network_id: "1337",
        evm_chain_id: "99999",
        p256_native_1item_gas: $p256_native_1item_gas,
        validator_node_ids: $validator_node_ids,
        observer_node_id: $observer_node_id,
        val1_node_id: $val1_node_id,
        experiment_scope: "pilot_subset_snow32_snow43_of_issue_86"
    }' > "$PLATFORM_META_OUT"
echo "==> preflight: OK (platform_meta -> $PLATFORM_META_OUT)"
