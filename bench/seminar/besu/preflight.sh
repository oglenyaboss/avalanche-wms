#!/usr/bin/env bash
# Preflight for the Besu QBFT bench cluster:
#   1. qbft validators == 4, eth_chainId, raw P256VERIFY (0x100) eth_call:
#      valid 160-byte vector -> 32-byte 0x00..01, mutated vector -> 0x.
#   2. Deploy ConsortiumRegistry + SignedMappingWMS via Foundry (gasPrice=0,
#      prefunded deterministic owner) and run evmrunner --bootstrap-and-probe
#      once: valid 1-item Receive applied with gasUsed < 140000, invalid one
#      rejected with BadSignature(3). Results land in platform_meta.json.
# usage: preflight.sh <trace_dir> <out_dir> [--nodes 4|7|10] [--runtime-dir dir]
# env: RPC_URL (val1 endpoint; default discovered via compose port),
#      SEMINAR_PROJECT, SEMINAR_SEED (default 20261209),
#      SEMINAR_EVMRUNNER_BIN (default: built into .runtime/<project>/bin),
#      FOUNDRY_IMAGE (default ghcr.io/foundry-rs/foundry:stable)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEMINAR_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$SEMINAR_DIR/../.." && pwd)"
LEASE_SH="$SEMINAR_DIR/scripts/docker-lease.sh"
PROJECT="${SEMINAR_PROJECT:-seminar-besu}"
SEED="${SEMINAR_SEED:-20261209}"
FOUNDRY_IMAGE="${FOUNDRY_IMAGE:-ghcr.io/foundry-rs/foundry:stable}"
BESU_IMAGE="${BESU_IMAGE:-hyperledger/besu:26.11.3}"
P256_ADDR="0x0000000000000000000000000000000000000100"

abs_path() { python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$1"; }
fail() { echo "preflight: FAIL: $*" >&2; exit 1; }

ancestor_is_lease() {
    # Explicit contract only: an ancestor whose argv is exactly a
    # docker-lease.sh `run` invocation (the lease shell retains that cmdline
    # while holding flock), never an incidental mention in other arguments.
    local pid="$$" depth=0 t0 t1 t2 rest
    while [ "$depth" -lt 8 ]; do
        pid="$(awk '{print $4}' "/proc/$pid/stat" 2>/dev/null || true)"
        [ -n "$pid" ] && [ "$pid" != "0" ] && [ "$pid" != "1" ] || return 1
        read -r t0 t1 t2 rest < <(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null) || true
        if [ "$(basename -- "${t0:-}")" = "docker-lease.sh" ] && [ "${t1:-}" = "run" ]; then return 0; fi
        if [ "$(basename -- "${t1:-}")" = "docker-lease.sh" ] && [ "${t2:-}" = "run" ]; then return 0; fi
        depth=$((depth + 1))
    done
    return 1
}
maybe_reexec_under_lease() {
    [ "${SEMINAR_DOCKER_LEASE_HELD:-0}" = "1" ] && return 0
    ancestor_is_lease && return 0
    [ -f "$LEASE_SH" ] || return 0
    exec "$LEASE_SH" run "$PROJECT" -- \
        env SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_PROJECT="$PROJECT" \
        bash "$SCRIPT_DIR/preflight.sh" "$@"
}

NODES="${SEMINAR_BESU_NODES:-}"
RUNTIME_DIR_ARG="${SEMINAR_BESU_RUNTIME_DIR:-}"
POSITIONAL=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --nodes)
            [ "$#" -ge 2 ] || { echo "preflight: --nodes requires a value" >&2; exit 2; }
            NODES="$2"; shift 2 ;;
        --nodes=*) NODES="${1#--nodes=}"; shift ;;
        --runtime-dir)
            [ "$#" -ge 2 ] || { echo "preflight: --runtime-dir requires a value" >&2; exit 2; }
            RUNTIME_DIR_ARG="$2"; shift 2 ;;
        --runtime-dir=*) RUNTIME_DIR_ARG="${1#--runtime-dir=}"; shift ;;
        --*) echo "preflight: unknown flag $1" >&2; exit 2 ;;
        *) POSITIONAL+=("$1"); shift ;;
    esac
done
case "$NODES" in
    ""|4|7|10) ;;
    *) echo "preflight: --nodes must be 4|7|10, got $NODES" >&2; exit 2 ;;
esac
TRACE_DIR_ARG="${POSITIONAL[0]:-}"; OUT_DIR_ARG="${POSITIONAL[1]:-}"
[ -n "$TRACE_DIR_ARG" ] && [ -n "$OUT_DIR_ARG" ] && [ "${#POSITIONAL[@]}" -eq 2 ] || { echo "usage: preflight.sh <trace_dir> <out_dir> [--nodes 4|7|10] [--runtime-dir dir]" >&2; exit 2; }
TRACE_DIR="$(abs_path "$TRACE_DIR_ARG")"
OUT_DIR="$(abs_path "$OUT_DIR_ARG")"
maybe_reexec_under_lease "$TRACE_DIR" "$OUT_DIR" --nodes "${NODES:-}" --runtime-dir "${RUNTIME_DIR_ARG:-}"
mkdir -p "$OUT_DIR"

for tool in jq curl python3 docker; do command -v "$tool" >/dev/null 2>&1 || fail "$tool is required"; done
[ -f "$TRACE_DIR/bootstrap.json" ] || fail "bootstrap.json not found in $TRACE_DIR"
[ -f "$TRACE_DIR/probes.json" ] || fail "probes.json not found in $TRACE_DIR"

# Canonical raw P256 vectors: both exactly 160 bytes, data == hash||r||s||qx||qy,
# and the invalid one is the canonical single-byte mutation (s[31] ^= 0x01,
# byte 95 of the concatenation). A truncated/malformed negative vector must
# never satisfy the proof via wrong-length precompile behaviour.
python3 - "$TRACE_DIR/probes.json" <<'PYEOF' || fail "raw P256 vectors are not canonical 160-byte valid/mutated pair"
import json, sys
p = json.load(open(sys.argv[1]))
def vec(v):
    parts = [v.get(k, "") for k in ("hash", "r", "s", "qx", "qy")]
    raw = v.get("data", "")
    assert raw.startswith("0x") and len(raw) == 322, "raw data must be exactly 160 bytes"
    b = bytes.fromhex(raw[2:])
    assert len(b) == 160
    for part in parts:
        assert part.startswith("0x") and len(part) == 66, "vector component must be 32 bytes"
    assert raw.lower() == "0x" + "".join(x[2:] for x in parts).lower(), "data != hash||r||s||qx||qy"
    return b
valid = vec(p["raw_p256_valid"]); invalid = vec(p["raw_p256_invalid"])
diff = [i for i in range(160) if valid[i] != invalid[i]]
assert diff == [95] and (valid[95] ^ invalid[95]) == 0x01, "invalid vector is not the canonical mutation"
PYEOF

rpc_call() { # rpc_call <url> <method> <params-json> -> .result or empty (rc=1)
    local url="$1" method="$2" params="$3" resp
    resp="$(curl -s --max-time 10 -X POST -H 'Content-Type: application/json' \
        --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}" "$url" 2>/dev/null)" || return 1
    [ -n "$resp" ] || return 1
    printf '%s' "$resp" | jq -e '.result' >/dev/null 2>&1 || return 1
    printf '%s' "$resp" | jq -c '.result'
}

check_validator_identity() { # <validators-json-array> <validator-map.json> <expected-n>
    python3 - "$1" "$2" "$3" <<'PYEOF'
import json, re, sys
actual_raw, map_path, expected = sys.argv[1], sys.argv[2], int(sys.argv[3])
try:
    actual = json.loads(actual_raw)
except Exception:
    print("preflight identity FAIL: RPC validators are not a JSON array", file=sys.stderr); sys.exit(1)
try:
    vmap = json.load(open(map_path))
except Exception as e:
    print("preflight identity FAIL: cannot read validator-map.json %s (%s)" % (map_path, e), file=sys.stderr); sys.exit(1)
addr_re = re.compile(r"^0x[0-9a-f]{40}$")
mapped = [str(v.get("address", "")).lower() for v in vmap.get("validators", [])]
act = [str(a).lower() for a in actual] if isinstance(actual, list) else []
problems = []
if len(act) != expected: problems.append("rpc count %d != %d" % (len(act), expected))
if len(set(act)) != len(act): problems.append("rpc validators not unique")
if len(mapped) != expected: problems.append("map count %d != %d" % (len(mapped), expected))
if len(set(mapped)) != len(mapped): problems.append("mapped validators not unique")
if any(not addr_re.match(a) for a in act): problems.append("rpc validator malformed address")
if any(not addr_re.match(a) for a in mapped): problems.append("mapped validator malformed address")
if set(act) != set(mapped): problems.append("rpc validator set != validator-map set")
if problems:
    print("preflight identity FAIL: " + "; ".join(problems), file=sys.stderr); sys.exit(1)
print("preflight identity ok: %d validators match validator-map" % expected)
PYEOF
}

# --- RPC endpoint -------------------------------------------------------------
RPC_URL="${RPC_URL:-}"
RUNTIME_DIR="${RUNTIME_DIR_ARG:-$SEMINAR_DIR/.runtime/$PROJECT}"
if [ -z "$NODES" ] && [ -f "$RUNTIME_DIR/validator-map.json" ]; then
    NODES="$(jq -r '.node_count // empty' "$RUNTIME_DIR/validator-map.json" 2>/dev/null || true)"
fi
[ -n "$NODES" ] || NODES=4
case "$NODES" in 4|7|10) ;; *) fail "--nodes must be 4|7|10, got $NODES" ;; esac
GEN_COMPOSE="$RUNTIME_DIR/compose.generated.yaml"
if [ -f "$GEN_COMPOSE" ]; then COMPOSE_FOR_PORT="$GEN_COMPOSE"; else COMPOSE_FOR_PORT="$SCRIPT_DIR/compose.yaml"; fi
if [ -z "$RPC_URL" ]; then
    port="$(docker compose --project-directory "$SCRIPT_DIR" -p "$PROJECT" -f "$COMPOSE_FOR_PORT" port val1 8545 2>/dev/null | head -n 1 | sed 's/.*://' || true)"
    [ -n "$port" ] || fail "cannot discover val1 RPC port via compose (set RPC_URL)"
    RPC_URL="http://127.0.0.1:$port"
fi
export SEMINAR_PROJECT="$PROJECT"

# --- chain / validators ---------------------------------------------------------
CHAIN_HEX="$(rpc_call "$RPC_URL" eth_chainId '[]' | tr -d '"')" || fail "eth_chainId failed at $RPC_URL"
CHAIN_ID="$((CHAIN_HEX))"
[ "$CHAIN_ID" -gt 0 ] || fail "bad chainId $CHAIN_HEX"

VALIDATORS_JSON="$(rpc_call "$RPC_URL" qbft_getValidatorsByBlockNumber '["latest"]')" \
    || fail "qbft_getValidatorsByBlockNumber failed"
VCOUNT="$(printf '%s' "$VALIDATORS_JSON" | jq 'length')"
[ "$VCOUNT" = "$NODES" ] || fail "expected $NODES QBFT validators, got $VCOUNT: $VALIDATORS_JSON"
check_validator_identity "$VALIDATORS_JSON" "$RUNTIME_DIR/validator-map.json" "$NODES" \
    || fail "validator identity mismatch vs $RUNTIME_DIR/validator-map.json"
VALIDATORS_CSV="$(printf '%s' "$VALIDATORS_JSON" | jq -r 'join(",")')"

# --- step 1: raw P256VERIFY eth_call -------------------------------------------
RAW_VALID_DATA="$(jq -r '.raw_p256_valid.data' "$TRACE_DIR/probes.json")"
RAW_INVALID_DATA="$(jq -r '.raw_p256_invalid.data' "$TRACE_DIR/probes.json")"
[ -n "$RAW_VALID_DATA" ] && [ -n "$RAW_INVALID_DATA" ] || fail "probes.json missing raw P256 vectors"
RAW_VALID_RES="$(rpc_call "$RPC_URL" eth_call "[{\"to\":\"$P256_ADDR\",\"data\":\"$RAW_VALID_DATA\"},\"latest\"]")" \
    || fail "raw P256 eth_call (valid) failed"
RAW_INVALID_RES="$(rpc_call "$RPC_URL" eth_call "[{\"to\":\"$P256_ADDR\",\"data\":\"$RAW_INVALID_DATA\"},\"latest\"]")" \
    || fail "raw P256 eth_call (invalid) failed"
RAW_VALID_RES="$(printf '%s' "$RAW_VALID_RES" | jq -r '.')"
RAW_INVALID_RES="$(printf '%s' "$RAW_INVALID_RES" | jq -r '.')"
[ "$RAW_VALID_RES" = "0x0000000000000000000000000000000000000000000000000000000000000001" ] \
    || fail "raw P256 valid vector: expected 0x00..01, got $RAW_VALID_RES"
[ "$RAW_INVALID_RES" = "0x" ] || fail "raw P256 invalid vector: expected 0x, got $RAW_INVALID_RES"

# --- deterministic owner private key (in-memory only, never written/logged) -----
OWNER_KEY="$(python3 - "$SEED" <<'PY'
import hashlib, hmac, sys
seed = int(sys.argv[1])
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
seed_bytes = seed.to_bytes(8, "big")
ikm = b"bench/seminar/seed/v1\x00" + seed_bytes
prk = hmac.new(b"bench/seminar/v1", ikm, hashlib.sha256).digest()
label = b"deployer/owner"
out = b""; t = b""; counter = 1
while len(out) < 32:
    t = hmac.new(prk, t + label + bytes([counter]), hashlib.sha256).digest()
    out += t; counter += 1
k = int.from_bytes(out[:32], "big")
assert 0 < k < N
print("0x%064x" % k)
PY
)" || fail "owner key derivation failed"
[ -n "$OWNER_KEY" ] || fail "owner key derivation empty"

# --- step 2a: deploy contracts via Foundry (writable copy of sources) ----------
RPC_PORT="$(printf '%s' "$RPC_URL" | sed -n 's|.*://[^/:]*:\([0-9]*\).*|\1|p')"
[ -n "$RPC_PORT" ] || fail "cannot parse RPC port from $RPC_URL"
CONTAINER_RPC="http://127.0.0.1:$RPC_PORT"
WORK_DIR="$SEMINAR_DIR/.runtime/$PROJECT/contracts-work"
rm -rf "$WORK_DIR"; mkdir -p "$WORK_DIR"
cp -a "$REPO_ROOT/ledger-adapter/contracts/." "$WORK_DIR/"
mkdir -p "$WORK_DIR/forge-out" "$WORK_DIR/forge-cache"

forge_create() { # forge_create <Contract> [constructor-args...] -> deployed address
    local contract="$1"; shift
    local out_json addr
    # Signing key travels only over the stdin pipe: never in host argv, the
    # daemon-recorded container Cmd, or any log. The in-container shell reads
    # it and execs forge with it inside the throwaway container only.
    out_json="$(printf '%s\n' "$OWNER_KEY" | docker run --rm -i --network host \
        -v "$WORK_DIR:/contracts" \
        -w /contracts \
        -e FOUNDRY_OUT=/contracts/forge-out \
        -e FOUNDRY_CACHE_PATH=/contracts/forge-cache \
        --entrypoint sh "$FOUNDRY_IMAGE" \
        -c 'read -r PK; exec forge create --private-key "$PK" "$@"' sh "$contract" \
        --rpc-url "$CONTAINER_RPC" \
        --gas-price 0 --legacy --broadcast --json "$@" 2>/tmp/preflight-forge.log)" \
        || { cat /tmp/preflight-forge.log >&2; fail "forge create $contract failed"; }
    addr="$(printf '%s' "$out_json" | python3 -c '
import json,sys
raw=sys.stdin.read()
dec=json.JSONDecoder(); obj=None
for i,c in enumerate(raw):
    if c=="{":
        try: obj,_=dec.raw_decode(raw[i:]); break
        except Exception: continue
print(obj.get("deployedTo","") if obj else "")')"
    [ -n "$addr" ] || { cat /tmp/preflight-forge.log >&2; fail "forge create $contract: no deployedTo in output"; }
    printf '%s' "$addr"
}

REGISTRY_ADDR="$(forge_create ConsortiumRegistry)"; [ -n "$REGISTRY_ADDR" ] || fail "ConsortiumRegistry deploy failed"
WMS_ADDR="$(forge_create SignedMappingWMS --constructor-args "$REGISTRY_ADDR")"; [ -n "$WMS_ADDR" ] || fail "SignedMappingWMS deploy failed"
unset OWNER_KEY

# --- step 2b: one bootstrap-and-probe run ----------------------------------------
EVMRUNNER_BIN="${SEMINAR_EVMRUNNER_BIN:-}"
if [ -z "$EVMRUNNER_BIN" ]; then
    BIN_DIR="$SEMINAR_DIR/.runtime/$PROJECT/bin"; mkdir -p "$BIN_DIR"
    EVMRUNNER_BIN="$BIN_DIR/evmrunner"
    (cd "$SEMINAR_DIR" && go build -o "$EVMRUNNER_BIN" ./cmd/evmrunner) || fail "go build evmrunner failed"
fi
PROBE_OUT="$OUT_DIR/probe"; mkdir -p "$PROBE_OUT"
"$EVMRUNNER_BIN" --rpc "$RPC_URL" --chain-id "$CHAIN_ID" \
    --registry "$REGISTRY_ADDR" --wms "$WMS_ADDR" \
    --owner-seed "$SEED" --gas-policy zero \
    --trace-dir "$TRACE_DIR" --out-dir "$PROBE_OUT" \
    --bootstrap-and-probe >"$OUT_DIR/preflight-evmrunner.log" 2>&1 \
    || { cat "$OUT_DIR/preflight-evmrunner.log" >&2; fail "evmrunner --bootstrap-and-probe failed"; }

PROBE_RESULT="$PROBE_OUT/probe-result.json"
[ -f "$PROBE_RESULT" ] || fail "probe-result.json missing"
P256_GAS="$(jq -r '.valid_receive.gas_used // 0' "$PROBE_RESULT")"
[ "$(jq -r '.ok // false' "$PROBE_RESULT")" = "true" ] || fail "probe-result ok != true: $(cat "$PROBE_RESULT")"
[ "$(jq -r '.valid_receive.status // ""' "$PROBE_RESULT")" = "applied" ] || fail "valid probe not applied"
[ "$P256_GAS" -gt 0 ] 2>/dev/null || fail "valid probe gas_used invalid: $P256_GAS"
[ "$P256_GAS" -lt 140000 ] || fail "native P256 1-item gas $P256_GAS >= 140000 (fallback suspected)"
[ "$(jq -r '.invalid_receive.status // ""' "$PROBE_RESULT")" = "rejected" ] || fail "invalid probe not rejected"
[ "$(jq -r '.invalid_receive.reject_reason // -1' "$PROBE_RESULT")" = "3" ] || fail "invalid probe reject_reason != 3 (BadSignature)"

# --- platform_meta -----------------------------------------------------------------
python3 - "$OUT_DIR/platform_meta.json" "$CHAIN_ID" "$REGISTRY_ADDR" "$WMS_ADDR" \
    "$VALIDATORS_CSV" "$P256_GAS" "$RAW_VALID_RES" "$RAW_INVALID_RES" "$BESU_IMAGE" "$NODES" <<'PY'
import json, sys
out, chain_id, reg, wms, vals, gas, raw_v, raw_i, image = sys.argv[1:10]
meta = {
    "chain_id": chain_id,
    "registry_address": reg,
    "wms_address": wms,
    "validators": vals,
    "validator_count": str(len(vals.split(","))) if vals else "0",
    "node_count": sys.argv[10],
    "p256_native_1item_gas": gas,
    "p256_raw_valid_result": raw_v,
    "p256_raw_invalid_result": raw_i,
    "besu_image": image,
}
with open(out, "w") as f:
    json.dump(meta, f, indent=2); f.write("\n")
PY

echo "preflight: OK chain_id=$CHAIN_ID validators=$VCOUNT"
echo "preflight: registry=$REGISTRY_ADDR wms=$WMS_ADDR"
echo "preflight: p256_raw_valid=$RAW_VALID_RES p256_raw_invalid=$RAW_INVALID_RES"
echo "preflight: p256_native_1item_gas=$P256_GAS (<140000)"
echo "preflight: platform_meta=$OUT_DIR/platform_meta.json"
