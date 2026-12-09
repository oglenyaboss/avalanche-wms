#!/usr/bin/env bash
# Generate a 4-validator Besu QBFT network (keys, extraData, static nodes,
# genesis) into bench/seminar/.runtime/<project>/.
# usage: gen-network.sh <trace_dir> [runtime_dir]
#   trace_dir   directory with bootstrap.json (owner_address is prefunded)
#   runtime_dir default: <besu>/../.runtime/<SEMINAR_PROJECT>
# env: SEMINAR_PROJECT (default seminar-besu), SEMINAR_CHAIN_ID (default 31337),
#      BESU_IMAGE (default hyperledger/besu:26.11.3)
# All Docker work goes through scripts/docker-lease.sh once, unless the caller
# already holds the lease (SEMINAR_DOCKER_LEASE_HELD=1).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEMINAR_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LEASE_SH="$SEMINAR_DIR/scripts/docker-lease.sh"
BESU_IMAGE="${BESU_IMAGE:-hyperledger/besu:26.11.3}"
CHAIN_ID="${SEMINAR_CHAIN_ID:-31337}"
PROJECT="${SEMINAR_PROJECT:-seminar-besu}"

abs_path() {
    python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$1"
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
        env SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_PROJECT="$PROJECT" \
        bash "$SCRIPT_DIR/gen-network.sh" "$@"
}

TRACE_DIR_ARG="${1:-}"
RUNTIME_ARG="${2:-}"
if [ -z "$TRACE_DIR_ARG" ]; then
    echo "usage: gen-network.sh <trace_dir> [runtime_dir]" >&2
    exit 2
fi
TRACE_DIR="$(abs_path "$TRACE_DIR_ARG")"
if [ -n "$RUNTIME_ARG" ]; then
    RUNTIME_DIR="$(abs_path "$RUNTIME_ARG")"
else
    RUNTIME_DIR="$(abs_path "$SEMINAR_DIR/.runtime/$PROJECT")"
fi

maybe_reexec_under_lease "$TRACE_DIR" "$RUNTIME_DIR"

[ -f "$TRACE_DIR/bootstrap.json" ] || { echo "gen-network: bootstrap.json not found in $TRACE_DIR" >&2; exit 1; }
OWNER_ADDRESS="$(jq -r '.owner_address // empty' "$TRACE_DIR/bootstrap.json")"
[ -n "$OWNER_ADDRESS" ] || { echo "gen-network: bootstrap.json has no owner_address" >&2; exit 1; }
OWNER_LC="$(printf '%s' "$OWNER_ADDRESS" | tr '[:upper:]' '[:lower:]')"

command -v jq >/dev/null 2>&1 || { echo "gen-network: jq is required" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "gen-network: python3 is required" >&2; exit 1; }
command -v docker >/dev/null 2>&1 || { echo "gen-network: docker is required" >&2; exit 1; }

mkdir -p "$RUNTIME_DIR"
chmod 700 "$RUNTIME_DIR" 2>/dev/null || true

# --- validator keys (never committed: .runtime is git-ignored) --------------
PUBKEYS_FILE="$RUNTIME_DIR/pubkeys.txt"
: >"$PUBKEYS_FILE"
for i in 1 2 3 4; do
    dir="$RUNTIME_DIR/val$i"
    mkdir -p "$dir"
    chmod 700 "$dir"
    python3 - "$dir/key" <<'PY'
import secrets, sys
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
while True:
    k = secrets.randbelow(N - 1) + 1
    if 0 < k < N:
        break
with open(sys.argv[1], "w") as f:
    f.write("%064x" % k)
PY
    chmod 600 "$dir/key"
    # Authoritative public key from Besu itself (64-byte X||Y hex).
    pub="$(docker run --rm -v "$RUNTIME_DIR:/keys:ro" --entrypoint besu "$BESU_IMAGE" \
        public-key export --node-private-key-file="/keys/val$i/key" 2>/dev/null \
        | grep -oE '[0-9a-f]{128}' | tail -n 1)"
    [ -n "$pub" ] || { echo "gen-network: besu public-key export failed for val$i" >&2; exit 1; }
    printf '%s\n' "$pub" >>"$PUBKEYS_FILE"
done

# --- bench subnet: pick an available /24 (never assume 172.28.120.0/24 is
# free on a shared host; reuse only our own labelled network's subnet) -------
IP_PREFIX="$(python3 - "$PROJECT" <<'PYEOF'
import ipaddress, json, os, secrets, subprocess, sys
project = sys.argv[1]
own_name = project + "-net"
def run_json(args):
    return json.loads(subprocess.run(args, capture_output=True, text=True, timeout=20).stdout)
existing = []
try:
    ids = subprocess.run(["docker", "network", "ls", "-q"], capture_output=True, text=True, timeout=15).stdout.split()
except Exception:
    ids = []
for nid in ids:
    try:
        insp = run_json(["docker", "network", "inspect", nid])
        insp = insp[0] if isinstance(insp, list) and insp else {}
    except Exception:
        continue
    labels = insp.get("Labels") or {}
    for cfg in (insp.get("IPAM", {}).get("Config") or []):
        sub = cfg.get("Subnet")
        if sub:
            try:
                existing.append((insp.get("Name", ""), labels, ipaddress.ip_network(sub)))
            except Exception:
                pass
def is_free(net):
    for name, labels, e in existing:
        if net.overlaps(e):
            if name == own_name and labels.get("seminar.project") == project:
                continue
            return False
    return True
override = os.environ.get("SEMINAR_BESU_IP_PREFIX", "").strip()
prefix = None
if override:
    try:
        net = ipaddress.ip_network(override + ".0/24")
    except Exception:
        sys.exit("SEMINAR_BESU_IP_PREFIX malformed: " + override)
    if not is_free(net):
        sys.exit("SEMINAR_BESU_IP_PREFIX overlaps an existing network: " + override)
    prefix = override
else:
    for name, labels, e in existing:
        if name == own_name and labels.get("seminar.project") == project:
            prefix = ".".join(str(e.network_address).split(".")[:3])
            break
    if prefix is None:
        for _ in range(64):
            cand = "172.%d.%d" % (secrets.randbelow(16) + 16, secrets.randbelow(256))
            if is_free(ipaddress.ip_network(cand + ".0/24")):
                prefix = cand
                break
if not prefix:
    sys.exit("no free /24 subnet found")
print(prefix)
PYEOF
)" || { echo "gen-network: subnet selection failed" >&2; exit 1; }
printf '%s\n' "$IP_PREFIX" >"$RUNTIME_DIR/subnet.txt"
echo "gen-network: bench subnet prefix=$IP_PREFIX (validators .11-.14)"

# --- validator addresses: keccak256(pubkey)[12:] (pure-python keccak) -------
ADDRESSES_FILE="$RUNTIME_DIR/validators.txt"
python3 - "$PUBKEYS_FILE" "$ADDRESSES_FILE" <<'PY'
import sys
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
assert keccak256(b"").hex()=="c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470", "keccak self-test failed"
pubs=[l.strip() for l in open(sys.argv[1]) if l.strip()]
assert len(pubs)==4, pubs
addrs=[]
for p in pubs:
    raw=bytes.fromhex(p)
    assert len(raw)==64
    addrs.append("0x"+keccak256(raw)[-20:].hex())
assert len(set(addrs))==4, addrs
with open(sys.argv[2],"w") as f:
    f.write("\n".join(addrs)+"\n")
PY
[ -s "$ADDRESSES_FILE" ] || { echo "gen-network: address derivation failed" >&2; exit 1; }

# --- QBFT extraData via besu rlp encode --------------------------------------
VALIDATORS_JSON="$RUNTIME_DIR/validators-input.json"
python3 - "$ADDRESSES_FILE" "$VALIDATORS_JSON" <<'PY'
import json, sys
addrs=[l.strip() for l in open(sys.argv[1]) if l.strip()]
with open(sys.argv[2],"w") as f:
    json.dump(addrs,f)
PY
EXTRA_DATA="$(docker run --rm -v "$RUNTIME_DIR:/work:ro" --entrypoint besu "$BESU_IMAGE" \
    rlp encode --type QBFT_EXTRA_DATA --from /work/validators-input.json 2>/dev/null \
    | grep -oE '0x[0-9a-fA-F]+' | tail -n 1)"
[ -n "$EXTRA_DATA" ] || { echo "gen-network: besu rlp encode failed" >&2; exit 1; }

# --- static-nodes.json ---------------------------------------------------------
python3 - "$PUBKEYS_FILE" "$RUNTIME_DIR/static-nodes.json" "$IP_PREFIX" <<'PY'
import json, sys
pubs=[l.strip() for l in open(sys.argv[1]) if l.strip()]
nodes=["enode://%s@%s.%d:30303" % (p, sys.argv[3], 11+i) for i, p in enumerate(pubs)]  # IPs from selected bench subnet (compose.yaml)
with open(sys.argv[2],"w") as f:
    json.dump(nodes,f,indent=2); f.write("\n")
PY

# --- genesis.json (Osaka, zero base fee, prefunded owner) ----------------------
python3 - "$RUNTIME_DIR/genesis.json" "$EXTRA_DATA" "$OWNER_LC" "$CHAIN_ID" <<'PY'
import json, sys
extra_data, owner, chain_id = sys.argv[2], sys.argv[3], int(sys.argv[4])
genesis = {
    "config": {
        "chainId": chain_id,
        "homesteadBlock": 0,
        "eip150Block": 0,
        "eip155Block": 0,
        "eip158Block": 0,
        "byzantiumBlock": 0,
        "constantinopleBlock": 0,
        "petersburgBlock": 0,
        "istanbulBlock": 0,
        "muirGlacierBlock": 0,
        "berlinBlock": 0,
        "londonBlock": 0,
        "cancunTime": 0,
        "pragueTime": 0,
        "osakaTime": 0,
        "qbft": {
            "blockperiodseconds": 1,
            "epochlength": 30000,
            "requesttimeoutseconds": 4
        },
        "zeroBaseFee": True
    },
    "nonce": "0x0",
    "timestamp": "0x0",
    "extraData": extra_data,
    "gasLimit": "0x1C9C380",
    "difficulty": "0x1",
    "mixHash": "0x" + "00" * 32,
    "coinbase": "0x" + "00" * 20,
    "alloc": {
        owner: {"balance": "0xd3c21bcecceda1000000"}  # 10^24 wei
    },
    "number": "0x0",
    "gasUsed": "0x0",
    "parentHash": "0x" + "00" * 32
}
with open(sys.argv[1], "w") as f:
    json.dump(genesis, f, indent=2); f.write("\n")
PY

python3 - "$RUNTIME_DIR/meta.json" "$PROJECT" "$CHAIN_ID" "$OWNER_LC" "$ADDRESSES_FILE" "$RUNTIME_DIR" "$IP_PREFIX" <<'PY'
import json, sys
addrs=[l.strip() for l in open(sys.argv[5]) if l.strip()]
meta={"project":sys.argv[2],"chain_id":int(sys.argv[3]),"owner_address":sys.argv[4],
      "validators":addrs,"runtime_dir":sys.argv[6],"besu_image":"hyperledger/besu:26.11.3",
      "besu_ip_prefix":sys.argv[7]}
with open(sys.argv[1],"w") as f:
    json.dump(meta,f,indent=2); f.write("\n")
PY

echo "gen-network: project=$PROJECT chain_id=$CHAIN_ID runtime=$RUNTIME_DIR"
echo "gen-network: owner=$OWNER_LC"
i=1
while IFS= read -r addr; do
    echo "gen-network: val$i address=$addr"
    i=$((i + 1))
done <"$ADDRESSES_FILE"
echo "gen-network: genesis=$RUNTIME_DIR/genesis.json extraData_bytes=$(( (${#EXTRA_DATA} - 2) / 2 ))"
