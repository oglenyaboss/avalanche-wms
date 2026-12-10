#!/usr/bin/env bash
# No-Docker acceptance seams for the Besu v2 extensions (#140):
#   R1 --nodes 4|7|10 (validator-map, arithmetic .11..(.10+N) IPs, generated
#      compose with JAVA_OPTS, lease re-entry flag forwarding, JVM heap probe)
#   R2 --preset mech90 fixtures + kill2 proposers.csv gate + two-phase probe
#   R3 14-column collector CSV (net_rx/net_tx from one docker stats call)
#      and stale-URL clearing on empty `docker port`
#   R4 validator log capture (val*.log / val*-qbft.log)
# Live modes are exercised by the lead under docker-lease.sh; this seam uses
# stub docker/RPC only and never starts a container.
# Run: bash bench/seminar/besu/besu_v2_test.sh   (exit 0 = all seams pass)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEMINAR_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TMP="$(mktemp -d)"
RUNTIME_MECH90="$SEMINAR_DIR/.runtime/semv2-mech90-$$"
trap 'rm -rf "$TMP" "$RUNTIME_MECH90"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }

# ---------- fixtures ---------------------------------------------------------
mkdir -p "$TMP/trace-valid"
python3 - "$TMP/trace-valid" <<'PY'
import json, os, sys
d = sys.argv[1]
def vec(mutate):
    parts = {k: "0x" + ("%02x" % b) * 32 for k, b in
             (("hash", 0x11), ("r", 0x22), ("s", 0x33), ("qx", 0x44), ("qy", 0x55))}
    if mutate:
        s = bytearray(bytes.fromhex(parts["s"][2:])); s[31] ^= 0x01
        parts["s"] = "0x" + s.hex()
    parts["data"] = "0x" + "".join(v[2:] for v in parts.values())
    return parts
json.dump({"owner_address": "0x" + "ab" * 20}, open(os.path.join(d, "bootstrap.json"), "w"))
json.dump({"raw_p256_valid": vec(False), "raw_p256_invalid": vec(True)},
          open(os.path.join(d, "probes.json"), "w"))
PY

# ---------- stub docker for gen-network (keys/rlp/network only) --------------
GENSTUB="$TMP/genstub"; mkdir -p "$GENSTUB"
cat >"$GENSTUB/docker" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
    run)
        mode=""; idx=1; mountsrc=""
        for a in "$@"; do
            case "$a" in
                *public-key*) mode="pub" ;;
                *rlp*) mode="rlp" ;;
                *:/work:*) mountsrc="${a%%:*}" ;;
                *:/keys:*|val[0-9]*) : ;;
            esac
            case "$a" in
                */val[0-9]*/key) idx="$(printf '%s' "$a" | sed -n 's|.*/val\([0-9]*\)/key|\1|p')" ;;
            esac
        done
        if [ "$mode" = "pub" ]; then
            python3 -c 'import sys; sys.stdout.write(sys.argv[1] * 64)' "$(printf '%02x' "${idx:-1}")"
            echo
            exit 0
        fi
        if [ "$mode" = "rlp" ]; then
            python3 - "$mountsrc/validators-input.json" <<'PYEOF_RLP'
import json, sys
addrs = json.load(open(sys.argv[1]))
def enc_str(b):
    if len(b) == 1 and b[0] < 0x80:
        return b
    if len(b) < 56:
        return bytes([0x80 + len(b)]) + b
    lb = len(b).to_bytes((len(b).bit_length() + 7) // 8, "big")
    return bytes([0xb7 + len(lb)]) + lb + b
def enc_list(items):
    payload = b"".join(items)
    if len(payload) < 56:
        return bytes([0xc0 + len(payload)]) + payload
    lb = len(payload).to_bytes((len(payload).bit_length() + 7) // 8, "big")
    return bytes([0xf7 + len(lb)]) + lb + payload
vals = enc_list([enc_str(bytes.fromhex(a[2:])) for a in addrs])
extra = enc_list([enc_str(b"\x00" * 32), vals, enc_list([]), enc_str(b""), enc_list([])])
sys.stdout.write("0x" + extra.hex() + "\n")
PYEOF_RLP
            exit 0
        fi
        ;;
    network)
        [ "${2:-}" = "ls" ] && exit 0
        exit 1 ;;
    port)
        exit 1 ;;
    compose)
        exit "${STUB_COMPOSE_RC:-0}" ;;
esac
exit 0
SH
chmod +x "$GENSTUB/docker"

# ---------- R1a: generation for N=4,7,10 -------------------------------------
GEN_OK=1
for N in 4 7 10; do
    RT="$TMP/rt$N"; mkdir -p "$RT"
    if ! SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_PROJECT=semv2test SEMINAR_BESU_IP_PREFIX=172.28.120 \
        PATH="$GENSTUB:$PATH" timeout 180 bash "$SCRIPT_DIR/gen-network.sh" "$TMP/trace-valid" "$RT" --nodes "$N" \
        >"$TMP/gen$N.log" 2>&1; then
        GEN_OK=0; echo "gen N=$N failed:"; cat "$TMP/gen$N.log" >&2
    fi
done
if [ "$GEN_OK" = "1" ]; then
python3 - "$TMP" <<'PY' || GEN_OK=0
import json, os, sys
tmp = sys.argv[1]
for n in (4, 7, 10):
    rt = os.path.join(tmp, "rt%d" % n)
    vmap = json.load(open(os.path.join(rt, "validator-map.json")))
    assert vmap["node_count"] == n, vmap
    vals = vmap["validators"]
    assert len(vals) == n, vals
    assert len({v["address"] for v in vals}) == n, "addresses not unique"
    assert [v["id"] for v in vals] == ["val%d" % i for i in range(1, n + 1)], vals
    assert [v["ip"] for v in vals] == ["172.28.120.%d" % (10 + i) for i in range(1, n + 1)], vals
    assert all(v["container"] == "semv2test-" + v["id"] for v in vals), vals
    sn = json.load(open(os.path.join(rt, "static-nodes.json")))
    assert len(sn) == n, sn
    assert not any(".110:" in s for s in sn), sn
    gen = json.load(open(os.path.join(rt, "genesis.json")))
    qbft = gen["config"]["qbft"]
    assert qbft["blockperiodseconds"] == 1 and qbft["requesttimeoutseconds"] == 4, qbft
    assert gen["config"]["osakaTime"] == 0, gen["config"]
    meta = json.load(open(os.path.join(rt, "meta.json")))
    assert meta["node_count"] == n, meta
    def rdec(b, i=0):
        c = b[i]
        if c < 0x80:
            return b[i:i+1], i + 1
        if c < 0xb8:
            return b[i+1:i+1+(c-0x80)], i + 1 + (c - 0x80)
        if c < 0xc0:
            ll = c - 0xb7; l = int.from_bytes(b[i+1:i+1+ll], "big")
            return b[i+1+ll:i+1+ll+l], i + 1 + ll + l
        if c < 0xf8:
            l = c - 0xc0; return rdec_items(b[i+1:i+1+l]), i + 1 + l
        ll = c - 0xf7; l = int.from_bytes(b[i+1:i+1+ll], "big")
        return rdec_items(b[i+1+ll:i+1+ll+l]), i + 1 + ll + l
    def rdec_items(b):
        out = []; i = 0
        while i < len(b):
            v, i = rdec(b, i); out.append(v)
        return out
    def renc_str(x):
        if len(x) == 1 and x[0] < 0x80: return x
        if len(x) < 56: return bytes([0x80 + len(x)]) + x
        lb = len(x).to_bytes((len(x).bit_length() + 7) // 8, "big")
        return bytes([0xb7 + len(lb)]) + lb + x
    def renc_list(items):
        payload = b"".join(items)
        if len(payload) < 56: return bytes([0xc0 + len(payload)]) + payload
        lb = len(payload).to_bytes((len(payload).bit_length() + 7) // 8, "big")
        return bytes([0xf7 + len(lb)]) + lb + payload
    raw = bytes.fromhex(gen["extraData"][2:])
    extra, consumed = rdec(raw)
    assert consumed == len(raw), "trailing bytes in extraData"
    assert isinstance(extra, list) and len(extra) == 5, extra
    assert extra[0] == b"\x00" * 32, extra[0]
    expected_vals = [bytes.fromhex(v["address"][2:]) for v in vals]
    assert extra[1] == expected_vals, "extraData validators != validator-map addresses"
    assert extra[2] == [] and extra[3] == b"" and extra[4] == [], extra[2:]
    placeholder = b"\xab" * (20 * n)
    try:
        bad, _ = rdec(placeholder)
        bad_vals = bad[1] if isinstance(bad, list) and len(bad) > 1 else None
    except Exception:
        bad_vals = None
    assert bad_vals != expected_vals, "placeholder payload must not satisfy decoder"
    foreign_vals = list(expected_vals); foreign_vals[0] = b"\xff" * 20
    foreign_raw = renc_list([renc_str(b"\x00" * 32), renc_list([renc_str(x) for x in foreign_vals]), renc_list([]), renc_str(b""), renc_list([])])
    fdec, _ = rdec(foreign_raw)
    assert fdec[1] != expected_vals, "foreign-address encoding must not satisfy decoder"
    compose = open(os.path.join(rt, "compose.generated.yaml")).read()
    assert 'JAVA_OPTS: "-Xms256m -Xmx768m"' in compose, "JAVA_OPTS missing"
    assert 'seminar.bench: "true"' in compose, "bench label missing"
    assert '"127.0.0.1::8545"' in compose, "dynamic RPC port missing"
    assert rt + "/genesis.json:/genesis/genesis.json:ro" in compose, "absolute genesis volume missing"
    assert "172.28.120.%d" % (10 + n) in compose, "last validator IP missing"
    assert ".110" not in compose, compose
assert json.load(open(os.path.join(tmp, "rt10", "validator-map.json")))["validators"][9]["ip"].endswith(".20")
assert any(s.endswith("@172.28.120.20:30303") for s in json.load(open(os.path.join(tmp, "rt10", "static-nodes.json"))))
print("gen-network N=4,7,10 map/genesis/compose assertions passed")
PY
fi
[ "$GEN_OK" = "1" ] && ok "R1a gen-network N=4,7,10: validator-map/static-nodes/genesis/compose (arith .20, JAVA_OPTS)" \
                    || bad "R1 gen-network N=4,7,10 generation"

if command -v docker >/dev/null 2>&1 && [ -f "$TMP/rt10/compose.generated.yaml" ]; then
    if docker compose --project-directory "$SCRIPT_DIR" -f "$TMP/rt10/compose.generated.yaml" config >"$TMP/compose-config.log" 2>&1; then
        ok "R1a docker compose config (N=10 rendered) exit 0"
    else
        bad "R1a docker compose config (N=10 rendered)"; cat "$TMP/compose-config.log" >&2
    fi
else
    ok "R1a docker compose config skipped (no docker CLI)"
fi

# gen-network itself rejects bad --nodes before any lease/Docker work
timeout 5 bash "$SCRIPT_DIR/gen-network.sh" "$TMP/trace-valid" "$TMP/rtbad" --nodes 5 >"$TMP/genbad.log" 2>&1
rc=$?
[ "$rc" = "2" ] && ok "R1 gen-network --nodes 5 exits 2" || bad "gen-network --nodes 5 rc=$rc"

# ---------- R1/R2: CLI traps exit 2 before lease ------------------------------
timeout 5 bash "$SCRIPT_DIR/run.sh" baseline "$TMP/trace-valid" "$TMP/out" --nodes 5 >"$TMP/trap1.log" 2>&1
rc=$?
[ "$rc" = "2" ] && ok "trap run.sh baseline --nodes 5 exits 2" || bad "trap --nodes 5 rc=$rc"
timeout 5 bash "$SCRIPT_DIR/run.sh" kill2 "$TMP/trace-valid" "$TMP/out" --nodes 7 >"$TMP/trap2.log" 2>&1
rc=$?
[ "$rc" = "2" ] && ok "trap run.sh kill2 --nodes 7 exits 2" || bad "trap kill2 --nodes 7 rc=$rc"

# ---------- R1b/R2: lease re-entry forwards every flag (stub lease) ----------
FAKE="$TMP/fake"; mkdir -p "$FAKE/besu" "$FAKE/scripts"
cp "$SCRIPT_DIR/run.sh" "$FAKE/besu/run.sh"
cp "$SCRIPT_DIR/gen-network.sh" "$FAKE/besu/gen-network.sh"
cp "$SCRIPT_DIR/preflight.sh" "$FAKE/besu/preflight.sh"
cat >"$FAKE/scripts/docker-lease.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${LEASE_LOG:?}"
exit 42
SH
chmod +x "$FAKE/scripts/docker-lease.sh"
export LEASE_LOG="$TMP/lease.log"

: >"$LEASE_LOG"
env -u SEMINAR_DOCKER_LEASE_HELD timeout 10 bash "$FAKE/besu/run.sh" baseline "$TMP/trace-valid" "$TMP/outx" \
    --nodes 7 --preset mech90 --fault-offset-sec 9 --repeat 2 >"$TMP/lease1.log" 2>&1
rc=$?
if [ "$rc" = "42" ] && grep -q -- "--nodes 7" "$LEASE_LOG" && grep -q -- "--preset mech90" "$LEASE_LOG" \
    && grep -q -- "--fault-offset-sec 9" "$LEASE_LOG" && grep -q -- "--repeat 2" "$LEASE_LOG"; then
    ok "R1b lease re-entry preserves --nodes 7 --preset mech90 (+fault/repeat)"
else
    bad "R1b lease re-entry forwarding (rc=$rc)"; cat "$LEASE_LOG" "$TMP/lease1.log" >&2
fi

: >"$LEASE_LOG"
env -u SEMINAR_DOCKER_LEASE_HELD timeout 10 bash "$FAKE/besu/run.sh" kill2 "$TMP/trace-valid" "$TMP/outx" \
    --preset mech90 >"$TMP/lease2.log" 2>&1
rc=$?
if [ "$rc" = "42" ] && grep -q -- "--fault-offset-sec 30" "$LEASE_LOG" && grep -q -- "--fault-duration-sec 30" "$LEASE_LOG" \
    && grep -q -- "--nodes 4" "$LEASE_LOG"; then
    ok "R2 mech90 kill2 defaults 30+30 forwarded at lease re-entry"
else
    bad "R2 mech90 kill2 defaults (rc=$rc)"; cat "$LEASE_LOG" "$TMP/lease2.log" >&2
fi

: >"$LEASE_LOG"
env -u SEMINAR_DOCKER_LEASE_HELD timeout 10 bash "$FAKE/besu/gen-network.sh" "$TMP/trace-valid" "$TMP/rtx" --nodes 10 >"$TMP/lease3.log" 2>&1
rc=$?
if [ "$rc" = "42" ] && grep -q -- "--nodes 10" "$LEASE_LOG"; then
    ok "R1 gen-network lease re-entry preserves --nodes 10"
else
    bad "R1 gen-network lease forwarding (rc=$rc)"; cat "$LEASE_LOG" "$TMP/lease3.log" >&2
fi

: >"$LEASE_LOG"
env -u SEMINAR_DOCKER_LEASE_HELD timeout 10 bash "$FAKE/besu/preflight.sh" "$TMP/trace-valid" "$TMP/pf-out" --runtime-dir "$TMP/rt7" >"$TMP/lease4.log" 2>&1
rc=$?
if [ "$rc" = "42" ] && grep -q -- "--runtime-dir $TMP/rt7" "$LEASE_LOG"; then
    ok "R1 preflight lease re-entry preserves explicit --runtime-dir"
else
    bad "R1 preflight --runtime-dir forwarding (rc=$rc)"; cat "$LEASE_LOG" "$TMP/lease4.log" >&2
fi

# ---------- R1: netem sidecar list + /etc/hosts arithmetic (executed seams) --
awk '/^netem_sidecars\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >"$TMP/netem-sidecars.sh"
awk '/^add_netem_hosts\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >"$TMP/add-netem-hosts.sh"
EXEC_OK=1
OUT_SIDECARS="$(PROJECT=projp NODES=10 bash -c '. "$1"; netem_sidecars' _ "$TMP/netem-sidecars.sh")"
[ "$(printf '%s\n' "$OUT_SIDECARS" | wc -l)" = "10" ] \
    && [ "$(printf '%s\n' "$OUT_SIDECARS" | tail -n 1)" = "projp-val10-netem" ] \
    && ! printf '%s' "$OUT_SIDECARS" | grep -q "val110" || EXEC_OK=0
: >"$TMP/exec-stub.log"
STUBEXEC="$TMP/stubexec"; mkdir -p "$STUBEXEC"
cat >"$STUBEXEC/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${EXEC_LOG:-/dev/null}"
exit 0
SH
chmod +x "$STUBEXEC/docker"
EXEC_LOG="$TMP/exec-stub.log" PROJECT=projp NODES=10 SEMINAR_BESU_IP_PREFIX=172.28.120 PATH="$STUBEXEC:$PATH" \
    bash -c '. "$1"; add_netem_hosts' _ "$TMP/add-netem-hosts.sh" >/dev/null 2>&1 || EXEC_OK=0
grep -q "172.28.120.20 projp-val10-netem" "$TMP/exec-stub.log" || EXEC_OK=0
grep -q "172.28.120.110" "$TMP/exec-stub.log" && EXEC_OK=0
[ "$EXEC_OK" = "1" ] && ok "R1 rtt50 sidecars val1..val10-netem + hosts arithmetic .20 (not .110)" \
                      || { bad "R1 netem sidecars/hosts arithmetic"; cat "$TMP/exec-stub.log" >&2; }

# ---------- R4: save_validator_logs seam --------------------------------------
awk '/^save_validator_logs\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >"$TMP/save-logs.sh"
LOGSTUB="$TMP/logstub"; mkdir -p "$LOGSTUB"
cat >"$LOGSTUB/docker" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
    logs) echo "INFO qbft round proposer block imported $*"; echo "plain line $*" ;;
esac
exit 0
SH
chmod +x "$LOGSTUB/docker"
mkdir -p "$TMP/logs-out"
OUT_DIR="$TMP/logs-out" PROJECT=projp NODES=7 CLUSTER_UP=1 PATH="$LOGSTUB:$PATH" \
    bash -c '. "$1"; save_validator_logs' _ "$TMP/save-logs.sh" >/dev/null 2>&1
LOG_OK=1
for i in 1 2 3 4 5 6 7; do
    [ -s "$TMP/logs-out/logs/val$i.log" ] || LOG_OK=0
    [ -s "$TMP/logs-out/logs/val$i-qbft.log" ] || LOG_OK=0
    grep -q "qbft" "$TMP/logs-out/logs/val$i-qbft.log" || LOG_OK=0
done
[ "$LOG_OK" = "1" ] && ok "R4 save_validator_logs writes val1..val7.log + val*-qbft.log (non-empty)" \
                    || bad "R4 save_validator_logs"

# ---------- R1/D2: JVM heap capture seam --------------------------------------
awk '/^merge_platform_meta\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >"$TMP/merge-meta.sh"
awk '/^capture_jvm_heap\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >>"$TMP/merge-meta.sh"
HEAPSTUB="$TMP/heapstub"; mkdir -p "$HEAPSTUB"
cat >"$HEAPSTUB/docker" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
    inspect) printf 'JAVA_OPTS=-Xms256m -Xmx768m\nHOSTNAME=x\n' ;;
    exec) printf '1 /opt/besu/bin/java -XX:MaxHeapSize=%s -Xmx768m\n' "${STUB_HEAP:-805306368}" ;;
esac
exit 0
SH
chmod +x "$HEAPSTUB/docker"
printf '{"node_count":"7"}\n' >"$TMP/jvm-meta.json"
mkdir -p "$TMP/jvm-out"
run_capture_heap() { # run_capture_heap <stub_heap> <meta_path>
    env OUT_DIR="$TMP/jvm-out" PROJECT=projp NODES=7 PLATFORM_META_SRC="$2" STUB_HEAP="$1" PATH="$HEAPSTUB:$PATH" \
        bash -c '. "$1"; log() { echo "log: $*"; }; capture_jvm_heap' _ "$TMP/merge-meta.sh"
}
( run_capture_heap 805306368 "$TMP/jvm-meta.json" ) >"$TMP/jvm1.log" 2>&1
rc=$?
HEAP_OK=1
[ "$rc" = "0" ] || HEAP_OK=0
[ -s "$TMP/jvm-out/logs/val1-jvm-flags.log" ] || HEAP_OK=0
[ "$(jq -r '.jvm_max_heap_mb' "$TMP/jvm-meta.json" 2>/dev/null)" = "768" ] || HEAP_OK=0
[ "$(jq -r '.jvm_opts' "$TMP/jvm-meta.json" 2>/dev/null)" = "-Xms256m -Xmx768m" ] || HEAP_OK=0
[ "$(jq -r '.node_count' "$TMP/jvm-meta.json" 2>/dev/null)" = "7" ] || HEAP_OK=0
[ "$HEAP_OK" = "1" ] && ok "R1 JVM heap probe records 768MiB + opts, saves val1-jvm-flags.log" \
                     || { bad "R1 JVM heap probe (rc=$rc)"; cat "$TMP/jvm1.log" >&2; }
printf '{}\n' >"$TMP/jvm-meta2.json"
( run_capture_heap 2147483648 "$TMP/jvm-meta2.json" ) >"$TMP/jvm2.log" 2>&1
rc=$?
[ "$rc" != "0" ] && [ "$(jq -r '.jvm_max_heap_mb' "$TMP/jvm-meta2.json" 2>/dev/null)" = "2048" ] \
    && ok "R1 JVM heap probe rejects MaxHeapSize > 768MiB" \
    || { bad "R1 JVM heap over-cap rejection (rc=$rc)"; cat "$TMP/jvm2.log" >&2; }
HEAPSTUB2="$TMP/heapstub2"; mkdir -p "$HEAPSTUB2"
cat >"$HEAPSTUB2/docker" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
    inspect) printf 'HOSTNAME=x\n' ;;
    exec) : ;;
esac
exit 0
SH
chmod +x "$HEAPSTUB2/docker"
printf '{}\n' >"$TMP/jvm-meta3.json"
( env OUT_DIR="$TMP/jvm-out" PROJECT=projp NODES=4 PLATFORM_META_SRC="$TMP/jvm-meta3.json" PATH="$HEAPSTUB2:$PATH" \
  bash -c '. "$1"; log() { echo "log: $*"; }; capture_jvm_heap' _ "$TMP/merge-meta.sh" ) >"$TMP/jvm3.log" 2>&1
rc=$?
if [ "$rc" != "0" ] && [ "$(jq -r '.jvm_max_heap_mb // "absent"' "$TMP/jvm-meta3.json" 2>/dev/null)" = "absent" ] \
    && [ "$(jq -r '.jvm_opts // "absent"' "$TMP/jvm-meta3.json" 2>/dev/null)" = "absent" ]; then
    ok "R4 JVM heap probe fails closed with no observed JAVA_OPTS (never invents cap)"
else
    bad "R4 JVM heap no-observed-opts rejection (rc=$rc)"; cat "$TMP/jvm3.log" "$TMP/jvm-meta3.json" >&2
fi

# ---------- R2: kill2 two-phase probe seam ------------------------------------
awk '/^write_kill2_probe\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >"$TMP/write-k2probe.sh"
bash -c '. "$1"; write_kill2_probe "$2"' _ "$TMP/write-k2probe.sh" "$TMP/kill2probe.py" || true
K2PROBE_OK=1
[ -s "$TMP/kill2probe.py" ] || K2PROBE_OK=0
python3 - "$TMP/kill2probe.py" "$SCRIPT_DIR/collect-metrics.sh" "$TMP" <<'PYEOF' || K2PROBE_OK=0
import json, os, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, HTTPServer

probe_py, _collector, tmp = sys.argv[1], sys.argv[2], sys.argv[3]
state = {"target": 50, "peer": 50}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0)) or 0) or b"{}")
        key = "target" if self.path == "/target" else "peer"
        if body.get("method") == "eth_blockNumber":
            res = hex(state[key])
        else:
            res = None
        out = json.dumps({"jsonrpc": "2.0", "id": 1, "result": res}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)

def serve(path):
    class HS(H):
        pass
    srv = HTTPServer(("127.0.0.1", 0), H)
    return srv
# Two servers distinguished by thread-local path is awkward; use port->role map instead.
servers = {}
def make(role):
    class HH(BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0)) or 0) or b"{}")
            res = hex(state[role]) if body.get("method") == "eth_blockNumber" else None
            out = json.dumps({"jsonrpc": "2.0", "id": 1, "result": res}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
    srv = HTTPServer(("127.0.0.1", 0), HH)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv
st = make("target"); sp = make("peer")
tport, pport = st.server_address[1], sp.server_address[1]

stubdir = os.path.join(tmp, "k2stub"); os.makedirs(stubdir, exist_ok=True)
with open(os.path.join(stubdir, "docker"), "w") as f:
    f.write("#!/usr/bin/env bash\n"
            "case \"${2:-}\" in\n"
            "  *peerid*) echo \"127.0.0.1:%s\" ;;\n"
            "  *targetid*) echo \"127.0.0.1:%s\" ;;\n"
            "  *) exit 1 ;;\n"
            "esac\n" % (pport, tport))
os.chmod(os.path.join(stubdir, "docker"), 0o755)

def run_probe(phase):
    env = dict(os.environ)
    env["PATH"] = stubdir + ":" + env.get("PATH", "")
    env.update({
        "KILL2_PROBE_PHASE": phase,
        "KILL2_TARGET_CONTAINER_ID": "aa" * 32 + "targetid",
        "KILL2_PEER_CONTAINER_ID": "bb" * 32 + "peerid",
        "TARGET_CONTAINER_ID": "aa" * 32 + "targetid",
        "PEER_CONTAINER_ID": "bb" * 32 + "peerid",
        "KILL2_TARGET_CONTAINER": "projval3-no-static-port",
        "KILL2_PEER_CONTAINER": "projval1-no-static-port",
        "KILL2_HEIGHT_AT_STOP": "40",
    })
    return subprocess.run(["python3", probe_py], env=env, capture_output=True, text=True, timeout=30)

fails = []
state.update({"target": 50, "peer": 52})
p = run_probe("before_stop")
if p.returncode != 0 or p.stdout.strip() != "50" or len(p.stdout.strip().splitlines()) != 1:
    fails.append("before_stop rc=%s stdout=%r stderr=%r" % (p.returncode, p.stdout, p.stderr))
state.update({"target": 51, "peer": 52})   # within one-block lag -> resync ok
p = run_probe("resync")
if p.returncode != 0 or p.stdout.strip() != "51":
    fails.append("resync caught-up rc=%s stdout=%r stderr=%r" % (p.returncode, p.stdout, p.stderr))
state.update({"target": 51, "peer": 60})   # far behind -> not resynced, no height printed
p = run_probe("resync")
if p.returncode == 0 or p.stdout.strip() != "":
    fails.append("resync lagging rc=%s stdout=%r" % (p.returncode, p.stdout))
st.shutdown(); sp.shutdown()
if fails:
    print("\n".join(fails)); sys.exit(1)
print("kill2 two-phase probe seam passed")
PYEOF
[ "$K2PROBE_OK" = "1" ] && ok "R2 kill2 probe: before_stop/resync one-decimal height via container IDs" \
                        || bad "R2 kill2 two-phase probe"

# ---------- R2/D3: kill2 proposers.csv gate + kill1 survivor gate seams -------
awk '/^kill2_gate\(\) \{/{f=1} f{print} /^finalize_manifest\(\) \{/{exit}' "$SCRIPT_DIR/run.sh" >"$TMP/kill2-gate.sh"
awk '/^kill1_survivor_gate\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >"$TMP/kill1-gate.sh"
GATE_OK=1
cat >"$TMP/k2-fault.json" <<'EOF'
{"actual_stop_ts_ms": 10000, "actual_start_ts_ms": 16000, "resync_ts_ms": 18000}
EOF
printf 'block_ts_ms,block_number,proposer,observed_by,observed_ts_ms\n9000,1,0xaa,val1,9001\n9500,2,0xbb,val1,9501\n17000,3,0xaa,val1,17001\n18500,4,0xbb,val1,18501\n' >"$TMP/k2-proposers.csv"
printf '{}\n' >"$TMP/k2-meta.json"
rm -f "$TMP/k2-gate.json"
bash -c '. "$1"; kill2_gate "$2" "$3" "$4" "$5"' _ "$TMP/kill2-gate.sh" "$TMP/k2-fault.json" "$TMP/k2-proposers.csv" "$TMP/k2-gate.json" "$TMP/k2-meta.json" >"$TMP/k2gate1.log" 2>&1 || GATE_OK=0
[ "$(jq -r '.qbft_outage_stall_observed' "$TMP/k2-gate.json" 2>/dev/null)" = "true" ] || GATE_OK=0
[ "$(jq -r '.qbft_outage_stall_observed' "$TMP/k2-meta.json" 2>/dev/null)" = "true" ] || GATE_OK=0
printf 'block_ts_ms,block_number,proposer,observed_by,observed_ts_ms\n9000,1,0xaa,val1,9001\n13000,2,0xbb,val1,13001\n17000,3,0xaa,val1,17001\n' >"$TMP/k2-proposers-bad.csv"
bash -c '. "$1"; kill2_gate "$2" "$3" "$4" "$5"' _ "$TMP/kill2-gate.sh" "$TMP/k2-fault.json" "$TMP/k2-proposers-bad.csv" "$TMP/k2-gate.json" "$TMP/k2-meta.json" >"$TMP/k2gate2.log" 2>&1 && GATE_OK=0
[ "$(jq -r '.qbft_outage_stall_observed' "$TMP/k2-gate.json" 2>/dev/null)" = "false" ] || GATE_OK=0
printf 'block_ts_ms,block_number,proposer,observed_by,observed_ts_ms\n17000,3,0xaa,val1,17001\n18500,4,0xbb,val1,18501\n' >"$TMP/k2-proposers-nopre.csv"
bash -c '. "$1"; kill2_gate "$2" "$3" "$4" "$5"' _ "$TMP/kill2-gate.sh" "$TMP/k2-fault.json" "$TMP/k2-proposers-nopre.csv" "$TMP/k2-gate.json" "$TMP/k2-meta.json" >"$TMP/k2gate3.log" 2>&1 && GATE_OK=0
[ "$(jq -r '.qbft_outage_stall_observed' "$TMP/k2-gate.json" 2>/dev/null)" = "false" ] || GATE_OK=0
[ "$(jq -r '.pre_block_number' "$TMP/k2-gate.json" 2>/dev/null)" = "null" ] || GATE_OK=0
printf 'block_ts_ms,block_number,proposer,observed_by,observed_ts_ms\n9500,2,0xbb,val1,9501\n17000,4,0xaa,val1,17001\n' >"$TMP/k2-proposers-gap.csv"
bash -c '. "$1"; kill2_gate "$2" "$3" "$4" "$5"' _ "$TMP/kill2-gate.sh" "$TMP/k2-fault.json" "$TMP/k2-proposers-gap.csv" "$TMP/k2-gate.json" "$TMP/k2-meta.json" >"$TMP/k2gate4.log" 2>&1 && GATE_OK=0
[ "$(jq -r '.qbft_outage_stall_observed' "$TMP/k2-gate.json" 2>/dev/null)" = "false" ] || GATE_OK=0
[ "$(jq -r '.adjacent_pre_post' "$TMP/k2-gate.json" 2>/dev/null)" = "false" ] || GATE_OK=0
[ "$GATE_OK" = "1" ] && ok "R2 kill2_gate: adjacent pre/post true; in-window/missing-pre/gap -> false" \
                      || { bad "R2 kill2_gate"; cat "$TMP/k2gate1.log" "$TMP/k2gate2.log" "$TMP/k2gate3.log" "$TMP/k2gate4.log" >&2; }

K1_OK=1
python3 - "$TMP" "$SCRIPT_DIR/gen-network.sh" <<'PY'
import json, os, sys
tmp = sys.argv[1]
rt = os.path.join(tmp, "rt4")
vmap = json.load(open(os.path.join(rt, "validator-map.json")))
addrs = {v["id"]: v["address"] for v in vmap["validators"]}
json.dump({"actual_stop_ts_ms": 10000, "actual_start_ts_ms": 16000}, open(os.path.join(tmp, "k1-fault.json"), "w"))
rows = ["ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id,net_rx_bytes,net_tx_bytes"]
for node, h0, h1 in (("val1", 10, 12), ("val2", 10, 11), ("val3", 10, 13), ("val4", 10, 10)):
    rows.append("9000,%s,validator,%d,,true,3,,,,,x,1,2" % (node, h0))
    rows.append("15000,%s,validator,%d,,true,3,,,,,x,1,2" % (node, h1))
open(os.path.join(tmp, "k1-metrics.csv"), "w").write("\n".join(rows) + "\n")
prows = ["block_ts_ms,block_number,proposer,observed_by,observed_ts_ms",
         "12000,7,%s,val1,12001" % addrs["val2"]]
open(os.path.join(tmp, "k1-proposers.csv"), "w").write("\n".join(prows) + "\n")
prows_bad = ["block_ts_ms,block_number,proposer,observed_by,observed_ts_ms",
             "12000,7,%s,val1,12001" % addrs["val4"]]
open(os.path.join(tmp, "k1-proposers-bad.csv"), "w").write("\n".join(prows_bad) + "\n")
prows_blank = ["block_ts_ms,block_number,proposer,observed_by,observed_ts_ms",
               "12000,7,,val1,12001"]
open(os.path.join(tmp, "k1-proposers-blank.csv"), "w").write("\n".join(prows_blank) + "\n")
prows_foreign = ["block_ts_ms,block_number,proposer,observed_by,observed_ts_ms",
                 "12000,7,0xffffffffffffffffffffffffffffffffffffffff,val1,12001"]
open(os.path.join(tmp, "k1-proposers-foreign.csv"), "w").write("\n".join(prows_foreign) + "\n")
PY
bash -c '. "$1"; kill1_survivor_gate "$2" "$3" "$4" "$5" "$6"' _ "$TMP/kill1-gate.sh" "$TMP/k1-fault.json" "$TMP/k1-metrics.csv" "$TMP/k1-proposers.csv" "$TMP/rt4/validator-map.json" "val4" >"$TMP/k1gate1.log" 2>&1 || K1_OK=0
bash -c '. "$1"; kill1_survivor_gate "$2" "$3" "$4" "$5" "$6"' _ "$TMP/kill1-gate.sh" "$TMP/k1-fault.json" "$TMP/k1-metrics.csv" "$TMP/k1-proposers-bad.csv" "$TMP/rt4/validator-map.json" "val4" >"$TMP/k1gate2.log" 2>&1 && K1_OK=0
# shuffled-map identity: gate must follow validator-map.json, not positional order
python3 - "$TMP/rt4/validator-map.json" "$TMP/k1-map-shuffled.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["validators"] = list(reversed(d["validators"]))
json.dump(d, open(sys.argv[2], "w"), indent=2)
PY
bash -c '. "$1"; kill1_survivor_gate "$2" "$3" "$4" "$5" "$6"' _ "$TMP/kill1-gate.sh" "$TMP/k1-fault.json" "$TMP/k1-metrics.csv" "$TMP/k1-proposers.csv" "$TMP/k1-map-shuffled.json" "val4" >"$TMP/k1gate3.log" 2>&1 || K1_OK=0
bash -c '. "$1"; kill1_survivor_gate "$2" "$3" "$4" "$5" "$6"' _ "$TMP/kill1-gate.sh" "$TMP/k1-fault.json" "$TMP/k1-metrics.csv" "$TMP/k1-proposers-blank.csv" "$TMP/rt4/validator-map.json" "val4" >"$TMP/k1gate4.log" 2>&1 && K1_OK=0
bash -c '. "$1"; kill1_survivor_gate "$2" "$3" "$4" "$5" "$6"' _ "$TMP/kill1-gate.sh" "$TMP/k1-fault.json" "$TMP/k1-metrics.csv" "$TMP/k1-proposers-foreign.csv" "$TMP/rt4/validator-map.json" "val4" >"$TMP/k1gate5.log" 2>&1 && K1_OK=0
[ "$K1_OK" = "1" ] && ok "R1/D3 kill1 survivor gate: mapped survivor required (blank/foreign/victim fail, shuffled map passes)" \
                    || { bad "kill1 survivor gate"; cat "$TMP/k1gate1.log" "$TMP/k1gate2.log" "$TMP/k1gate3.log" "$TMP/k1gate4.log" "$TMP/k1gate5.log" >&2; }

awk '/^check_validator_identity\(\) \{/,/^\}/' "$SCRIPT_DIR/preflight.sh" >"$TMP/check-identity.sh"
ID_OK=1
MAP4="$TMP/rt4/validator-map.json"
POS_JSON="$(jq -c '[.validators[].address] | map(ascii_upcase) | reverse' "$MAP4")"
FOREIGN_JSON="$(jq -c '[.validators[].address] | .[3]="0xffffffffffffffffffffffffffffffffffffffff"' "$MAP4")"
DUP_JSON="$(jq -c '[.validators[].address] | .[3]=.[0]' "$MAP4")"
bash -c '. "$1"; check_validator_identity "$2" "$3" "$4"' _ "$TMP/check-identity.sh" "$POS_JSON" "$MAP4" 4 >/dev/null 2>&1 || ID_OK=0
bash -c '. "$1"; check_validator_identity "$2" "$3" "$4"' _ "$TMP/check-identity.sh" "$FOREIGN_JSON" "$MAP4" 4 >/dev/null 2>&1 && ID_OK=0
bash -c '. "$1"; check_validator_identity "$2" "$3" "$4"' _ "$TMP/check-identity.sh" "$DUP_JSON" "$MAP4" 4 >/dev/null 2>&1 && ID_OK=0
bash -c '. "$1"; check_validator_identity "$2" "$3" "$4"' _ "$TMP/check-identity.sh" "$POS_JSON" "$TMP/no-such-map.json" 4 >/dev/null 2>&1 && ID_OK=0
[ "$ID_OK" = "1" ] && ok "R1 validator identity guard (single preflight implementation): shuffled/upper passes; foreign same-count, duplicate, missing map fail" \
                    || bad "R1 validator identity guard"

# ---------- actual collector launch wiring (runner -> collector env) --------
awk '/^launch_collector\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >"$TMP/launch-collector.sh"
COLSTUB="$TMP/colstub"; mkdir -p "$COLSTUB" "$TMP/launch-out7" "$TMP/launch-out4"
cat >"$COLSTUB/collect-metrics.sh" <<'SH'
#!/usr/bin/env bash
printf 'containers=[%s] nodes=[%s] dynlist=[%s] dyn3=[%s] dyn4=[%s] argc=%s argv1=%s last=%s\n' \
    "${COLLECT_CONTAINERS:-}" "${COLLECT_NODE_IDS:-}" "${COLLECT_DYNAMIC_CONTAINERS:-}" \
    "${COLLECT_DYNAMIC_CONTAINER_3:-}" "${COLLECT_DYNAMIC_CONTAINER_4:-}" "$#" "${3:-}" "${@: -1}" >>"${COLLECT_ENV_LOG:?}"
SH
chmod +x "$COLSTUB/collect-metrics.sh"
LAUNCH_OK=1
: >"$TMP/launch7.log"
( SCRIPT_DIR="$COLSTUB" PROJECT=projp NODES=7 MODE=baseline OUT_DIR="$TMP/launch-out7" COLLECT_ENV_LOG="$TMP/launch7.log" RUN_COLLECTOR_PID="" \
  bash -c '. "$1"; RPCS=(u1 u2 u3 u4 u5 u6 u7); launch_collector; wait "$COLLECTOR_PID"' _ "$TMP/launch-collector.sh" ) >/dev/null 2>&1
sleep 0.3
grep -q 'containers=\[projp-val1 projp-val2 projp-val3 projp-val4 projp-val5 projp-val6 projp-val7\]' "$TMP/launch7.log" || LAUNCH_OK=0
grep -q 'nodes=\[val1 val2 val3 val4 val5 val6 val7\]' "$TMP/launch7.log" || LAUNCH_OK=0
grep -q 'dynlist=\[\] dyn3=\[\] dyn4=\[\]' "$TMP/launch7.log" || LAUNCH_OK=0
grep -q 'argc=9' "$TMP/launch7.log" || LAUNCH_OK=0
: >"$TMP/launch4.log"
( SCRIPT_DIR="$COLSTUB" PROJECT=projp NODES=4 MODE=kill2 OUT_DIR="$TMP/launch-out4" COLLECT_ENV_LOG="$TMP/launch4.log" \
  bash -c '. "$1"; RPCS=(u1 u2 u3 u4); launch_collector; wait "$COLLECTOR_PID"' _ "$TMP/launch-collector.sh" ) >/dev/null 2>&1
sleep 0.3
grep -q 'containers=\[projp-val1 projp-val2 projp-val3 projp-val4\]' "$TMP/launch4.log" || LAUNCH_OK=0
grep -q 'nodes=\[val1 val2 val3 val4\]' "$TMP/launch4.log" || LAUNCH_OK=0
grep -q 'dynlist=\[projp-val3 projp-val4\] dyn3=\[projp-val3\] dyn4=\[projp-val4\]' "$TMP/launch4.log" || LAUNCH_OK=0
[ "$LAUNCH_OK" = "1" ] && ok "collector actual launch env: N=7 containers/nodes exact, N=4 kill2 dyn list+numbered" \
                        || { bad "collector actual launch wiring"; cat "$TMP/launch7.log" "$TMP/launch4.log" >&2; }

# ---------- R6/F7: actual kill2 launch env/argv capture -----------------------
awk '/^launch_kill2_cycle\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >"$TMP/launch-k2.sh"
mkdir -p "$TMP/k2launch"
cat >"$TMP/netem-stub.sh" <<'SH'
#!/usr/bin/env bash
printf 'role=%s probe=%s argv=%s\n' "${KILL1_TARGET_ROLE:-}" "${KILL2_RESYNC_PROBE_CMD:-}" "$*" >>"${NV_LOG:?}"
SH
chmod +x "$TMP/netem-stub.sh"
: >"$TMP/nv.log"
env NV_LOG="$TMP/nv.log" PROJECT=projp OUT_DIR="$TMP/k2launch" FAULT_OFFSET=6 FAULT_DURATION=6 EVM_TIMEOUT_SEC=900 \
    NETEM_SH="$TMP/netem-stub.sh" K2_PROBE_PY="$TMP/some probe.py" KILL2_PID="" \
    bash -c '. "$1"; launch_kill2_cycle; wait "$KILL2_PID"' _ "$TMP/launch-k2.sh" >/dev/null 2>&1
if grep -q "role=validator" "$TMP/nv.log" \
    && grep -q "kill2-cycle projp-val3 projp-val4 projp-val1" "$TMP/nv.log" \
    && grep -q -- "--target1-id val3 --target2-id val4 --project projp" "$TMP/nv.log" \
    && grep -q 'some\\ probe.py' "$TMP/nv.log"; then
    ok "R6 kill2 launch passes KILL1_TARGET_ROLE=validator, exact argv, %q-quoted probe path"
else
    bad "R6 kill2 launch env/argv capture"; cat "$TMP/nv.log" >&2
fi

# ---------- R6/F8: actual rtt50 clear dispatch argv capture -------------------
awk '/^netem_sidecars\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >"$TMP/clear-rtt50.sh"
awk '/^clear_rtt50_netem\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >>"$TMP/clear-rtt50.sh"
cat >"$TMP/netem-clear-stub.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${NV_LOG:?}"
SH
chmod +x "$TMP/netem-clear-stub.sh"
: >"$TMP/clear.log"
mkdir -p "$TMP/clear-out"
env NV_LOG="$TMP/clear.log" PROJECT=projp NODES=10 OUT_DIR="$TMP/clear-out" NETEM_SH="$TMP/netem-clear-stub.sh" \
    bash -c '. "$1"; clear_rtt50_netem' _ "$TMP/clear-rtt50.sh" >/dev/null 2>&1
EXPECT_CLEAR="clear $(for i in $(seq 1 10); do printf 'projp-val%s-netem ' "$i"; done)"
EXPECT_CLEAR="${EXPECT_CLEAR% }"
if [ "$(cat "$TMP/clear.log")" = "$EXPECT_CLEAR" ]; then
    ok "R6 clear dispatch argv is exactly val1..val10-netem (distinct, in order)"
else
    bad "R6 clear dispatch argv capture"; echo "got: $(cat "$TMP/clear.log")"; echo "want: $EXPECT_CLEAR" >&2
fi

# ---------- R3: pre-marker kill2 helper cancellation (mock pid) --------------
awk '/^stop_pid_bounded\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >"$TMP/cancel-k2.sh"
awk '/^cancel_kill2_premarker\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >>"$TMP/cancel-k2.sh"
CANCEL_OK=1
mkdir -p "$TMP/cancel-out"
sleep 60 &
MOCK_PID=$!
T0=$SECONDS
MODE=kill2 KILL2_PID="$MOCK_PID" OUT_DIR="$TMP/cancel-out" \
    bash -c '. "$1"; log() { echo "log: $*"; }; cancel_kill2_premarker' _ "$TMP/cancel-k2.sh" >"$TMP/cancel1.log" 2>&1 || CANCEL_OK=0
ELAPSED=$((SECONDS - T0))
MOCK_STATE="$(awk '{print $3}' "/proc/$MOCK_PID/stat" 2>/dev/null || echo gone)"
wait "$MOCK_PID" 2>/dev/null
[ "$MOCK_STATE" = "Z" ] || [ "$MOCK_STATE" = "gone" ] || CANCEL_OK=0
[ "$ELAPSED" -lt 20 ] || CANCEL_OK=0
[ ! -e "$TMP/cancel-out/fault.json" ] || CANCEL_OK=0
[ ! -e "$TMP/cancel-out/trace-start.json" ] || CANCEL_OK=0
sleep 60 &
MOCK_PID2=$!
printf '{"trace_start_ts_ms":1}\n' >"$TMP/cancel-out/trace-start.json"
MODE=kill2 KILL2_PID="$MOCK_PID2" OUT_DIR="$TMP/cancel-out" \
    bash -c '. "$1"; log() { echo "log: $*"; }; cancel_kill2_premarker' _ "$TMP/cancel-k2.sh" >"$TMP/cancel2.log" 2>&1 && CANCEL_OK=0
kill -0 "$MOCK_PID2" 2>/dev/null || CANCEL_OK=0
kill "$MOCK_PID2" 2>/dev/null; wait "$MOCK_PID2" 2>/dev/null
[ "$CANCEL_OK" = "1" ] && ok "R3 pre-marker cancel: mock helper reaped promptly, no fault.json; marker-present is a no-op" \
                        || { bad "R3 pre-marker cancellation"; cat "$TMP/cancel1.log" "$TMP/cancel2.log" >&2; }

# ---------- R2: mech90 trace fixture through real run.sh input validation ----
MECH_OK=1
(cd "$SEMINAR_DIR" && timeout 300 go run ./cmd/tracegen --preset mech90 --seed 20261209 --out "$TMP/mech90-trace") \
    >"$TMP/mech90-tracegen.log" 2>&1 || MECH_OK=0
python3 - "$TMP/mech90-trace" <<'PY' || MECH_OK=0
import json, os, sys
d = sys.argv[1]
def rows(name):
    return [json.loads(l) for l in open(os.path.join(d, name)) if l.strip()]
timed, warmup = rows("trace.jsonl"), rows("warmup.jsonl")
assert len(timed) == 360, len(timed)
assert len(warmup) == 540, len(warmup)
assert all(0 <= int(r["scheduled_offset_ms"]) < 90000 for r in timed)
assert max(int(r["scheduled_offset_ms"]) for r in warmup) <= -30000
print("mech90 fixture 360/540/90000/30000 ok")
PY
if [ "$MECH_OK" = "1" ]; then
    SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_PROJECT="semv2-mech90-$$" PATH="$GENSTUB:$PATH" STUB_COMPOSE_RC=1 \
        timeout 600 bash "$SCRIPT_DIR/run.sh" kill2 "$TMP/mech90-trace" "$TMP/mech90-out" \
            --preset mech90 --nodes 4 >"$TMP/mech90-run.log" 2>&1
    # Terminal report is emitted even though the stubbed cluster cannot come up.
    IV="$TMP/mech90-out/input-validation.json"; MF="$TMP/mech90-out/manifest.json"
    if [ -f "$IV" ] && [ "$(jq -r '.timed_count' "$IV" 2>/dev/null)" = "360" ] \
        && [ "$(jq -r '.warmup_count' "$IV" 2>/dev/null)" = "540" ] \
        && [ "$(jq -r '.preset' "$IV" 2>/dev/null)" = "mech90" ] \
        && [ -f "$MF" ] && [ "$(jq -r '.expected_timed_actions' "$MF" 2>/dev/null)" = "360" ] \
        && [ "$(jq -r '.platform_meta.node_count' "$MF" 2>/dev/null)" = "4" ]; then
        ok "R2 run.sh mech90 input validation + manifest expected 360 / node_count string"
    else
        MECH_OK=0; bad "R2 run.sh mech90 validation"; ls "$TMP/mech90-out" >&2; cat "$TMP/mech90-run.log" >&2
    fi
fi
[ "$MECH_OK" = "1" ] || bad "R2 mech90 fixture generation"

# ---------- R3: collector 14 columns + stale URL clearing ---------------------
python3 - "$SCRIPT_DIR/collect-metrics.sh" "$TMP" <<'PYEOF'
import json, os, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, HTTPServer

collector, tmp = sys.argv[1], sys.argv[2]
state = {"block": 100}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0)) or 0) or b"{}")
        m = body.get("method", "")
        if m == "eth_blockNumber":
            state["block"] += 1
            res = hex(state["block"])
        elif m == "eth_getBlockByNumber":
            ref = body["params"][0]
            n = state["block"] if ref == "latest" else int(ref, 16)
            res = {"number": hex(n), "miner": "0x" + "34" * 20,
                   "timestamp": hex(1700000000 + n)}
        elif m == "net_peerCount":
            res = "0x3"
        elif m == "eth_chainId":
            res = "0x7a69"
        else:
            res = None
        out = json.dumps({"jsonrpc": "2.0", "id": 1, "result": res}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)

srv = HTTPServer(("127.0.0.1", 0), H)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()
url = "http://127.0.0.1:%d" % port

stubdir = os.path.join(tmp, "colstub"); os.makedirs(stubdir, exist_ok=True)
down_file = os.path.join(tmp, "val4-down")
with open(os.path.join(stubdir, "docker"), "w") as f:
    f.write("#!/usr/bin/env bash\n"
            "case \"${1:-}\" in\n"
            "  stats)\n"
            "    for a in \"$@\"; do case \"$a\" in\n"
            "      *val1*) echo 'proj-val1|1.5%|100MiB / 768MiB|1.5MiB / 512KiB' ;;\n"
            "      *val2*) echo 'proj-val2|2.5%|110MiB / 768MiB|2.5MB / 100B' ;;\n"
            "      *val3*) echo 'proj-val3|3.5%|120MiB / 768MiB|4.1MB / 3GB' ;;\n"
            "      *val4*) echo 'proj-val4|4.5%|130MiB / 768MiB|1.2.3MB / 7ZiB' ;;\n"
            "    esac; done ;;\n"
            "  port)\n"
            "    if [ -n \"${STUB_DOWN_FILE:-}\" ] && [ -f \"$STUB_DOWN_FILE\" ]; then\n"
            "      case \"${2:-}\" in *val4*) exit 1 ;; esac\n"
            "    fi\n"
            "    echo \"127.0.0.1:${STUB_RPC_PORT}\" ;;\n"
            "esac\n"
            "exit 0\n")
os.chmod(os.path.join(stubdir, "docker"), 0o755)

def base_env():
    env = dict(os.environ)
    env["PATH"] = stubdir + ":" + env.get("PATH", "")
    env.update({
        "COLLECT_INTERVAL_SEC": "1",
        "COLLECT_CONTAINERS": "proj-val1 proj-val2 proj-val3 proj-val4",
        "STUB_RPC_PORT": str(port),
        "STUB_DOWN_FILE": down_file,
    })
    return env

fails = []
# Phase 1: net parsing from a single stats shape per cycle.
metrics = os.path.join(tmp, "c1.csv"); proposers = os.path.join(tmp, "p1.csv")
env = base_env(); env["COLLECT_MAX_SECONDS"] = "4"
p = subprocess.run(["bash", collector, metrics, proposers, url, url, url, url],
                   env=env, capture_output=True, text=True, timeout=90)
if p.returncode != 0:
    fails.append("phase1 collector rc=%s stderr=%s" % (p.returncode, p.stderr[-1000:]))
else:
    lines = open(metrics).read().strip().splitlines()
    hdr = lines[0]
    want = "ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id,net_rx_bytes,net_tx_bytes"
    if hdr != want:
        fails.append("header mismatch: %s" % hdr)
    rows = [l.split(",") for l in lines[1:] if l]
    if any(len(r) != 14 for r in rows):
        fails.append("non-14-col rows: %r" % rows[:2])
    v1 = [r for r in rows if r[1] == "val1"]
    v2 = [r for r in rows if r[1] == "val2"]
    v3 = [r for r in rows if r[1] == "val3"]
    v4 = [r for r in rows if r[1] == "val4"]
    if not v1 or (v1[0][12], v1[0][13]) != ("1572864", "524288"):
        fails.append("val1 net bytes %r want 1572864/524288" % (v1[0][12:14] if v1 else None))
    if not v2 or (v2[0][12], v2[0][13]) != ("2500000", "100"):
        fails.append("val2 net bytes %r want 2500000/100" % (v2[0][12:14] if v2 else None))
    if not v3 or (v3[0][12], v3[0][13]) != ("4100000", "3000000000"):
        fails.append("val3 net bytes %r want 4100000/3000000000 (rounded 4.1MB, 3GB)" % (v3[0][12:14] if v3 else None))
    if not v4 or (v4[0][12], v4[0][13]) != ("", ""):
        fails.append("val4 malformed NetIO must parse empty, got %r" % (v4[0][12:14] if v4 else None))

# Phase 2: val4 goes down (empty docker port) while val3 restarts on the
# resolved port: val4 rows must become unavailable, never inherit val3.
metrics2 = os.path.join(tmp, "c2.csv"); proposers2 = os.path.join(tmp, "p2.csv")
env = base_env(); env["COLLECT_MAX_SECONDS"] = "7"
env["COLLECT_DYNAMIC_CONTAINER_3"] = "proj-val3"
env["COLLECT_DYNAMIC_CONTAINER_4"] = "proj-val4"
if os.path.exists(down_file):
    os.remove(down_file)
proc = subprocess.Popen(["bash", collector, metrics2, proposers2, url, url, url, url],
                        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
time.sleep(2.5)
open(down_file, "w").write("down")
out, err = proc.communicate(timeout=90)
if proc.returncode != 0:
    fails.append("phase2 collector rc=%s stderr=%s" % (proc.returncode, err[-1000:]))
else:
    rows = [l.split(",") for l in open(metrics2).read().strip().splitlines()[1:] if l]
    v4 = [r for r in rows if r[1] == "val4"]
    v3 = [r for r in rows if r[1] == "val3"]
    if not v4 or v4[0][3] == "" or v4[0][5] != "true":
        fails.append("val4 early rows not healthy: %r" % (v4[:1],))
    if not v4 or v4[-1][3] != "" or v4[-1][5] != "false":
        fails.append("val4 stale URL not cleared: last=%r" % (v4[-1:],))
    if not v3 or v3[-1][3] == "" or v3[-1][5] != "true":
        fails.append("val3 rows after restart not healthy: %r" % (v3[-1:],))

# Phase 3: COLLECT_DYNAMIC_CONTAINERS exact-name list form. val3 is listed
# exactly; val4 is NOT (only the non-matching proj-val40), so val4 keeps
# its initial URL (no prefix/substring match) while val3 re-resolves.
metrics3 = os.path.join(tmp, "c3.csv"); proposers3 = os.path.join(tmp, "p3.csv")
env = base_env(); env["COLLECT_MAX_SECONDS"] = "7"
env["COLLECT_DYNAMIC_CONTAINERS"] = "proj-val40 proj-val3"
if "COLLECT_DYNAMIC_CONTAINER_3" in env:
    del env["COLLECT_DYNAMIC_CONTAINER_3"]
if "COLLECT_DYNAMIC_CONTAINER_4" in env:
    del env["COLLECT_DYNAMIC_CONTAINER_4"]
if os.path.exists(down_file):
    os.remove(down_file)
proc = subprocess.Popen(["bash", collector, metrics3, proposers3, url, url, url, url],
                        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
time.sleep(2.5)
open(down_file, "w").write("down")
out, err = proc.communicate(timeout=90)
if proc.returncode != 0:
    fails.append("phase3 collector rc=%s stderr=%s" % (proc.returncode, err[-1000:]))
else:
    rows = [l.split(",") for l in open(metrics3).read().strip().splitlines()[1:] if l]
    v4 = [r for r in rows if r[1] == "val4"]
    v3 = [r for r in rows if r[1] == "val3"]
    if not v3 or v3[-1][3] == "" or v3[-1][5] != "true":
        fails.append("phase3 val3 (exact list) not healthy: %r" % (v3[-1:],))
    if not v4 or v4[-1][3] == "" or v4[-1][5] != "true":
        fails.append("phase3 val4 matched non-exact proj-val40: %r" % (v4[-1:],))

# Phase 4: list form with BOTH victims exact + shared reused port: val3
# re-resolves to the live loopback RPC, val4 has no endpoint -> cleared.
metrics4 = os.path.join(tmp, "c4.csv"); proposers4 = os.path.join(tmp, "p4.csv")
env = base_env(); env["COLLECT_MAX_SECONDS"] = "7"
env["COLLECT_DYNAMIC_CONTAINERS"] = "proj-val3 proj-val4"
proc = subprocess.Popen(["bash", collector, metrics4, proposers4, url, url, url, url],
                        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
time.sleep(2.5)
open(down_file, "w").write("down")
out, err = proc.communicate(timeout=90)
if proc.returncode != 0:
    fails.append("phase4 collector rc=%s stderr=%s" % (proc.returncode, err[-1000:]))
else:
    rows = [l.split(",") for l in open(metrics4).read().strip().splitlines()[1:] if l]
    v4 = [r for r in rows if r[1] == "val4"]
    v3 = [r for r in rows if r[1] == "val3"]
    if not v4 or v4[-1][3] != "" or v4[-1][5] != "false":
        fails.append("phase4 val4 stale URL not cleared: %r" % (v4[-1:],))
    if not v3 or v3[-1][3] == "" or v3[-1][5] != "true":
        fails.append("phase4 val3 replacement RPC not healthy: %r" % (v3[-1:],))

srv.shutdown()
if fails:
    print("\n".join(fails)); sys.exit(1)
print("collector 14-col + stale-URL seams passed")
PYEOF
rc=$?
[ "$rc" = "0" ] && ok "R3 collector: 14 cols, net bytes parsing, stale URL cleared on empty docker port" \
                || bad "R3 collector seams"

echo "---"
echo "besu_v2_test: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = "0" ]
