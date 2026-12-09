#!/usr/bin/env bash
# Step 3 control: prove the gas threshold distinguishes the native Osaka
# P256VERIFY precompile from the Solidity fallback. A throwaway single-node
# Besu QBFT chain with cancunTime=0 and NO osakaTime must show:
#   - raw eth_call to 0x100 with the valid 160-byte vector -> 0x (empty)
#   - valid 1-item Receive -> gasUsed > 250000 (Solidity fallback)
# usage: check-fallback.sh <trace_dir> [out_json]
#   out_json default: <trace_dir>/fallback-check.json
# env: SEMINAR_FALLBACK_PROJECT (default besu-fallback), SEMINAR_SEED,
#      SEMINAR_EVMRUNNER_BIN, FOUNDRY_IMAGE, BESU_IMAGE
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEMINAR_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$SEMINAR_DIR/../.." && pwd)"
LEASE_SH="$SEMINAR_DIR/scripts/docker-lease.sh"
PROJECT="${SEMINAR_FALLBACK_PROJECT:-besu-fallback}"
SEED="${SEMINAR_SEED:-20261209}"
FOUNDRY_IMAGE="${FOUNDRY_IMAGE:-ghcr.io/foundry-rs/foundry:stable}"
BESU_IMAGE="${BESU_IMAGE:-hyperledger/besu:26.11.3}"
P256_ADDR="0x0000000000000000000000000000000000000100"
CONTAINER="${PROJECT}-val1"

abs_path() { python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$1"; }
fail() { echo "check-fallback: FAIL: $*" >&2; cleanup_container; exit 1; }
# Only ever remove the exact container ID created by THIS invocation. A name
# collision with a foreign container is refused, never removed by name.
CREATED_CONTAINER_ID=""
cleanup_container() {
    [ -n "$CREATED_CONTAINER_ID" ] || return 0
    docker rm -f "$CREATED_CONTAINER_ID" >/dev/null 2>&1 || true
}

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
        env SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_FALLBACK_PROJECT="$PROJECT" \
        bash "$SCRIPT_DIR/check-fallback.sh" "$@"
}

TRACE_DIR_ARG="${1:-}"; OUT_ARG="${2:-}"
[ -n "$TRACE_DIR_ARG" ] || { echo "usage: check-fallback.sh <trace_dir> [out_json]" >&2; exit 2; }
TRACE_DIR="$(abs_path "$TRACE_DIR_ARG")"
if [ -n "$OUT_ARG" ]; then OUT_JSON="$(abs_path "$OUT_ARG")"; else OUT_JSON="$TRACE_DIR/fallback-check.json"; fi
maybe_reexec_under_lease "$TRACE_DIR" "$OUT_JSON"

for tool in jq curl python3 docker; do command -v "$tool" >/dev/null 2>&1 || fail "$tool is required"; done
[ -f "$TRACE_DIR/bootstrap.json" ] || fail "bootstrap.json not found in $TRACE_DIR"
[ -f "$TRACE_DIR/probes.json" ] || fail "probes.json not found in $TRACE_DIR"

# Canonical raw P256 vectors (see preflight.sh): both exactly 160 bytes,
# data == hash||r||s||qx||qy, invalid is the canonical s[31]^=0x01 mutation.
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
OWNER_LC="$(jq -r '.owner_address' "$TRACE_DIR/bootstrap.json" | tr '[:upper:]' '[:lower:]')"
[ -n "$OWNER_LC" ] || fail "bootstrap.json has no owner_address"

trap cleanup_container EXIT INT TERM
if docker container inspect "$CONTAINER" >/dev/null 2>&1; then
    fail "container name $CONTAINER already exists (foreign): refusing to touch it"
fi

RUNTIME_DIR="$(abs_path "$SEMINAR_DIR/.runtime/$PROJECT/fallback")"
mkdir -p "$RUNTIME_DIR/keys"; chmod 700 "$RUNTIME_DIR" "$RUNTIME_DIR/keys" 2>/dev/null || true
python3 - "$RUNTIME_DIR/keys/key" <<'PY'
import secrets, sys
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
k = secrets.randbelow(N - 1) + 1
open(sys.argv[1], "w").write("%064x" % k)
PY
chmod 600 "$RUNTIME_DIR/keys/key"

PUBKEY="$(docker run --rm -v "$RUNTIME_DIR/keys:/keys:ro" --entrypoint besu "$BESU_IMAGE" \
    public-key export --node-private-key-file=/keys/key 2>/dev/null \
    | grep -oE '[0-9a-f]{128}' | tail -n 1)"
[ -n "$PUBKEY" ] || fail "besu public-key export failed"

python3 - "$PUBKEY" "$RUNTIME_DIR/validators-input.json" <<'PY'
import json, sys
# address derivation is not needed again here: rlp encode takes the validator
# address; derive it from the pubkey with the same pure-python keccak.
RC=[0x0000000000000001,0x0000000000008082,0x800000000000808A,0x8000000080008000,0x000000000000808B,0x0000000080000001,0x8000000080008081,0x8000000000008009,0x000000000000008A,0x0000000000000088,0x0000000080008009,0x000000008000000A,0x000000008000808B,0x800000000000008B,0x8000000000008089,0x8000000000008003,0x8000000000008002,0x8000000000000080,0x000000000000800A,0x800000008000000A,0x8000000080008081,0x8000000000008080,0x0000000080000001,0x8000000080008008]
R=[0,1,62,28,27,36,44,6,55,20,3,10,43,25,39,41,45,15,21,8,18,2,61,56,14]
MASK=(1<<64)-1
def rot(x,n): return ((x<<n)|(x>>(64-n)))&MASK if n else x
def perm(a):
    for rc in RC:
        c=[a[x]^a[x+5]^a[x+10]^a[x+15]^a[x+20] for x in range(5)]
        d=[c[(x-1)%5]^rot(c[(x+1)%5],1) for x in range(5)]
        a=[v^d[i%5] for i,v in enumerate(a)]
        b=[0]*25
        for x in range(5):
            for y in range(5):
                b[y+5*((2*x+3*y)%5)]=rot(a[x+5*y],R[x+5*y])
        a=[b[i]^((~b[(i%5+1)%5+5*(i//5)])&b[(i%5+2)%5+5*(i//5)])&MASK for i in range(25)]
        a[0]^=rc
    return a
def keccak256(data):
    rate=136; a=[0]*25
    padded=bytearray(data); padded.append(1)
    while len(padded)%rate!=rate-1: padded.append(0)
    padded.append(0x80)
    for off in range(0,len(padded),rate):
        blk=padded[off:off+rate]
        for i in range(rate//8):
            a[i]^=int.from_bytes(blk[i*8:(i+1)*8],"little")
        a=perm(a)
    return b"".join(a[i].to_bytes(8,"little") for i in range(4))[:32]
assert keccak256(b"").hex()=="c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470"
addr="0x"+keccak256(bytes.fromhex(sys.argv[1]))[-20:].hex()
json.dump([addr], open(sys.argv[2],"w"))
PY
EXTRA_DATA="$(docker run --rm -v "$RUNTIME_DIR:/work:ro" --entrypoint besu "$BESU_IMAGE" \
    rlp encode --type QBFT_EXTRA_DATA --from /work/validators-input.json 2>/dev/null \
    | grep -oE '0x[0-9a-fA-F]+' | tail -n 1)"
[ -n "$EXTRA_DATA" ] || fail "besu rlp encode failed"

python3 - "$RUNTIME_DIR/genesis.json" "$EXTRA_DATA" "$OWNER_LC" <<'PY'
import json, sys
genesis = {
    "config": {
        "chainId": 31337,
        "homesteadBlock": 0, "eip150Block": 0, "eip155Block": 0, "eip158Block": 0,
        "byzantiumBlock": 0, "constantinopleBlock": 0, "petersburgBlock": 0,
        "istanbulBlock": 0, "muirGlacierBlock": 0, "berlinBlock": 0, "londonBlock": 0,
        "cancunTime": 0,
        "qbft": {"blockperiodseconds": 1, "epochlength": 30000, "requesttimeoutseconds": 4},
        "zeroBaseFee": True
    },
    "nonce": "0x0", "timestamp": "0x0", "extraData": sys.argv[2],
    "gasLimit": "0x1C9C380", "difficulty": "0x1",
    "mixHash": "0x" + "00" * 32, "coinbase": "0x" + "00" * 20,
    "alloc": {sys.argv[3]: {"balance": "0xd3c21bcecceda1000000"}},
    "number": "0x0", "gasUsed": "0x0", "parentHash": "0x" + "00" * 32
}
json.dump(genesis, open(sys.argv[1], "w"), indent=2)
PY

CREATED_CONTAINER_ID="$(docker run -d --name "$CONTAINER" \
    --label seminar.bench=true --label "seminar.project=$PROJECT" \
    -p 127.0.0.1::8545 \
    -v "$RUNTIME_DIR/genesis.json:/genesis/genesis.json:ro" \
    -v "$RUNTIME_DIR/keys:/keys:ro" \
    --tmpfs /data \
    --entrypoint besu "$BESU_IMAGE" \
    --data-path=/data \
    --node-private-key-file=/keys/key \
    --genesis-file=/genesis/genesis.json \
    --network-id=31337 \
    --min-gas-price=0 \
    --rpc-http-enabled --rpc-http-host=0.0.0.0 --rpc-http-port=8545 \
    --rpc-http-api=ETH,NET,WEB3,QBFT,ADMIN,MINER \
    --host-allowlist='*' \
)" || fail "fallback container start failed"
[ -n "$CREATED_CONTAINER_ID" ] || fail "fallback container id not captured"

RPC_PORT="$(docker port "$CONTAINER" 8545 2>/dev/null | head -n 1 | sed 's/.*://')"
[ -n "$RPC_PORT" ] || fail "fallback container has no published RPC port"
RPC_URL="http://127.0.0.1:$RPC_PORT"

rpc_call() {
    local method="$1" params="$2" resp
    resp="$(curl -s --max-time 10 -X POST -H 'Content-Type: application/json' \
        --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}" "$RPC_URL" 2>/dev/null)" || return 1
    [ -n "$resp" ] || return 1
    printf '%s' "$resp" | jq -e '.result' >/dev/null 2>&1 || return 1
    printf '%s' "$resp" | jq -c '.result'
}

READY=0
for _ in $(seq 1 60); do
    if rpc_call eth_chainId '[]' >/dev/null 2>&1; then READY=1; break; fi
    sleep 2
done
[ "$READY" = "1" ] || { docker logs --tail=20 "$CONTAINER" >&2 2>/dev/null; fail "fallback node RPC never became ready"; }
CHAIN_HEX="$(rpc_call eth_chainId '[]' | tr -d '"')"; CHAIN_ID="$((CHAIN_HEX))"

# raw P256 on pre-Osaka Cancun: empty result
RAW_VALID_DATA="$(jq -r '.raw_p256_valid.data' "$TRACE_DIR/probes.json")"
RAW_RES="$(rpc_call eth_call "[{\"to\":\"$P256_ADDR\",\"data\":\"$RAW_VALID_DATA\"},\"latest\"]" | jq -r '.')" \
    || fail "raw P256 eth_call on Cancun failed"
[ "$RAW_RES" = "0x" ] || fail "Cancun raw P256 expected empty 0x, got $RAW_RES"

OWNER_KEY="$(python3 - "$SEED" <<'PY'
import hashlib, hmac, sys
seed = int(sys.argv[1])
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
ikm = b"bench/seminar/seed/v1\x00" + seed.to_bytes(8, "big")
prk = hmac.new(b"bench/seminar/v1", ikm, hashlib.sha256).digest()
out = b""; t = b""; c = 1
while len(out) < 32:
    t = hmac.new(prk, t + b"deployer/owner" + bytes([c]), hashlib.sha256).digest()
    out += t; c += 1
k = int.from_bytes(out[:32], "big"); assert 0 < k < N
print("0x%064x" % k)
PY
)" || fail "owner key derivation failed"

WORK_DIR="$RUNTIME_DIR/contracts-work"
rm -rf "$WORK_DIR"; mkdir -p "$WORK_DIR/forge-out" "$WORK_DIR/forge-cache"
cp -a "$REPO_ROOT/ledger-adapter/contracts/." "$WORK_DIR/"
forge_create() {
    local contract="$1"; shift
    local out_json addr
    # Key via stdin pipe only (see preflight.sh): never in any argv.
    out_json="$(printf '%s\n' "$OWNER_KEY" | docker run --rm -i --network host \
        -v "$WORK_DIR:/contracts" -w /contracts \
        -e FOUNDRY_OUT=/contracts/forge-out -e FOUNDRY_CACHE_PATH=/contracts/forge-cache \
        --entrypoint sh "$FOUNDRY_IMAGE" \
        -c 'read -r PK; exec forge create --private-key "$PK" "$@"' sh "$contract" \
        --rpc-url "http://127.0.0.1:$RPC_PORT" \
        --gas-price 0 --legacy --broadcast --json "$@" \
        2>"$RUNTIME_DIR/forge.log")" || { cat "$RUNTIME_DIR/forge.log" >&2; fail "forge create $contract failed"; }
    addr="$(printf '%s' "$out_json" | python3 -c '
import json,sys
raw=sys.stdin.read(); dec=json.JSONDecoder(); obj=None
for i,ch in enumerate(raw):
    if ch=="{":
        try: obj,_=dec.raw_decode(raw[i:]); break
        except Exception: continue
print(obj.get("deployedTo","") if obj else "")')"
    [ -n "$addr" ] || fail "forge create $contract: no deployedTo"
    printf '%s' "$addr"
}
REGISTRY_ADDR="$(forge_create ConsortiumRegistry)"; [ -n "$REGISTRY_ADDR" ] || fail "ConsortiumRegistry deploy failed"
WMS_ADDR="$(forge_create SignedMappingWMS --constructor-args "$REGISTRY_ADDR")"; [ -n "$WMS_ADDR" ] || fail "SignedMappingWMS deploy failed"
unset OWNER_KEY

EVMRUNNER_BIN="${SEMINAR_EVMRUNNER_BIN:-}"
if [ -z "$EVMRUNNER_BIN" ]; then
    BIN_DIR="$RUNTIME_DIR/bin"; mkdir -p "$BIN_DIR"; EVMRUNNER_BIN="$BIN_DIR/evmrunner"
    (cd "$SEMINAR_DIR" && go build -o "$EVMRUNNER_BIN" ./cmd/evmrunner) || fail "go build evmrunner failed"
fi
PROBE_OUT="$RUNTIME_DIR/probe"; mkdir -p "$PROBE_OUT"
"$EVMRUNNER_BIN" --rpc "$RPC_URL" --chain-id "$CHAIN_ID" \
    --registry "$REGISTRY_ADDR" --wms "$WMS_ADDR" \
    --owner-seed "$SEED" --gas-policy zero \
    --trace-dir "$TRACE_DIR" --out-dir "$PROBE_OUT" \
    --bootstrap-and-probe >"$RUNTIME_DIR/evmrunner.log" 2>&1 \
    || { cat "$RUNTIME_DIR/evmrunner.log" >&2; fail "evmrunner --bootstrap-and-probe on Cancun failed"; }

PROBE_RESULT="$PROBE_OUT/probe-result.json"
GAS_USED="$(jq -r '.valid_receive.gas_used // 0' "$PROBE_RESULT")"
[ "$(jq -r '.valid_receive.status // ""' "$PROBE_RESULT")" = "applied" ] || fail "Cancun valid probe not applied: $(cat "$PROBE_RESULT")"
[ "$GAS_USED" -gt 250000 ] 2>/dev/null || fail "Cancun fallback gas $GAS_USED <= 250000"

python3 - "$OUT_JSON" "$CHAIN_ID" "$REGISTRY_ADDR" "$WMS_ADDR" "$RAW_RES" "$GAS_USED" "$RPC_URL" <<'PY'
import json, sys
out_path, chain_id, reg, wms, raw_res, gas, rpc = sys.argv[1:8]
data = {
    "mode": "cancun_fallback",
    "ok": True,
    "chain_id": int(chain_id),
    "rpc_url": rpc,
    "raw_p256_valid_result": raw_res,
    "registry_address": reg,
    "wms_address": wms,
    "fallback_1item_gas": int(gas),
    "threshold_gas_gt": 250000,
}
with open(out_path, "w") as f:
    json.dump(data, f, indent=2); f.write("\n")
PY

cleanup_container
trap - EXIT INT TERM
echo "check-fallback: OK cancun raw_p256=$RAW_RES fallback_1item_gas=$GAS_USED (>250000)"
echo "check-fallback: result=$OUT_JSON"
cat "$OUT_JSON"
