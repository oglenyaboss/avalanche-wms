#!/usr/bin/env bash
# No-Docker acceptance tests for the avalanche v2 bench (issue #139):
# --nodes 4|7|10, preset mech90, lease re-entry argv, kill2 probe contract,
# collect-metrics 14-column schema + stale-URL clearing.
set -u
cd "$(dirname "$0")"
SCRIPT_DIR="$(pwd)"
TMP="$(mktemp -d)"
FAIL=0
ok() { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; FAIL=1; }
check_eq() { # desc got want
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 got='$2' want='$3'"; fi
}
cleanup() {
    [ -n "${SRV1_PID:-}" ] && kill "$SRV1_PID" 2>/dev/null || true
    [ -n "${SRV2_PID:-}" ] && kill "$SRV2_PID" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT

# --- stub docker-lease: records `run` argv, verify-clean always ok -------
mkdir -p "$TMP/bin"
cat > "$TMP/bin/docker-lease-stub.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "${LEASE_CAPTURE:-/dev/null}"
printf 'LEASE_ENV:%s:%s\n' "${SEMINAR_LEASE_HELD:-}" "${SEMINAR_DOCKER_LEASE_HELD:-}" >> "${LEASE_CAPTURE:-/dev/null}"
if [ "${1:-}" = "verify-clean" ]; then exit 0; fi
if [ "${1:-}" = "run" ]; then exit 0; fi
exit 0
EOF
chmod +x "$TMP/bin/docker-lease-stub.sh"

# --- traps: bad flags must exit 2 BEFORE any lease acquisition -------------
export LEASE_CAPTURE="$TMP/lease-capture.txt"
: > "$LEASE_CAPTURE"
SEMINAR_DOCKER_LEASE="$TMP/bin/docker-lease-stub.sh" bash ./run.sh snow43 baseline "$TMP/trace" "$TMP/out" --preset smoke --nodes 5 --project avaxv2trap >/dev/null 2>&1
check_eq "trap --nodes 5 exit 2" "$?" "2"
SEMINAR_DOCKER_LEASE="$TMP/bin/docker-lease-stub.sh" bash ./run.sh snow43 kill2 "$TMP/trace" "$TMP/out" --preset smoke --nodes 7 --project avaxv2trap >/dev/null 2>&1
check_eq "trap kill2 --nodes 7 exit 2" "$?" "2"
if grep -q '^run$' "$LEASE_CAPTURE"; then bad "traps must not acquire lease"; else ok "traps exit before lease"; fi

# --- (a) lease re-entry: inner argv keeps --nodes/--preset/effective flags -
: > "$LEASE_CAPTURE"
SEMINAR_DOCKER_LEASE="$TMP/bin/docker-lease-stub.sh" \
    bash ./run.sh snow43 baseline "$TMP/trace" "$TMP/out" --preset mech90 --nodes 7 --project avaxv2reentry >/dev/null 2>&1
check_eq "re-entry outer exit (stub lease records)" "$?" "0"
for want in "--nodes" "7" "--preset" "mech90" "--fault-offset-sec" "30" "--fault-duration-sec" "30" "--project" "avaxv2reentry"; do
    if grep -qx -- "$want" "$LEASE_CAPTURE"; then ok "re-entry argv has $want"; else bad "re-entry argv missing $want"; cat "$LEASE_CAPTURE"; fi
done
if grep -q 'LEASE_ENV:1:1' "$LEASE_CAPTURE"; then ok "re-entry sets both lease-held flags"; else bad "re-entry lease env flags"; fi

# SEMINAR_DOCKER_LEASE_HELD=1 alone must skip re-entry (deadlock guard):
mkdir -p "$TMP/out-held"; : > "$TMP/out-held/manifest.json"
: > "$LEASE_CAPTURE"
SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_DOCKER_LEASE="$TMP/bin/docker-lease-stub.sh" \
    bash ./run.sh snow43 baseline "$TMP/trace" "$TMP/out-held" --preset smoke --nodes 7 --project avaxv2held >/dev/null 2>&1
check_eq "DOCKER_LEASE_HELD inner exits on previous attempt" "$?" "2"
if grep -q '^run$' "$LEASE_CAPTURE"; then bad "DOCKER_LEASE_HELD must not re-enter lease"; else ok "DOCKER_LEASE_HELD skips lease re-entry"; fi

# --- (b) mech90 fixture through the real inner validation seam --------------
# Stub `docker` (compose build fails fast AFTER input validation + key/gen
# generation + render-compose), real go builds + tracegen + seminar-init.
mkdir -p "$TMP/fakebin"
cat > "$TMP/fakebin/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${DOCKER_CAPTURE:-/dev/null}"
case "$*" in
    *"network ls"*) exit 0 ;;
    *"network inspect"*) echo '[]'; exit 0 ;;
    *build*) echo "stub compose build failure" >&2; exit 1 ;;
    *logs*) echo "stub node log line"; exit 0 ;;
    *inspect*) echo "true"; exit 0 ;;
    *port*) echo "127.0.0.1:32771"; exit 0 ;;
    *) exit 0 ;;
esac
EOF
chmod +x "$TMP/fakebin/docker"
PROJ="avaxv2mech90$$"
export DOCKER_CAPTURE="$TMP/docker-capture.txt"; : > "$DOCKER_CAPTURE"
mkdir -p "$TMP/trace90" "$TMP/out90"
SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_DOCKER_LEASE="$TMP/bin/docker-lease-stub.sh" \
    PATH="$TMP/fakebin:$PATH" \
    bash ./run.sh snow43 baseline "$TMP/trace90" "$TMP/out90" \
        --preset mech90 --nodes 7 --project "$PROJ" > "$TMP/mech90-run.log" 2>&1
# Inner must reach (and pass) validate_inputs for the mech90 preset, then
# fail at the stubbed compose build — never at input validation.
if [ -f "$TMP/out90/input-validation.json" ]; then
    check_eq "mech90 timed_count" "$(jq -r .timed_count "$TMP/out90/input-validation.json")" "360"
    check_eq "mech90 warmup_count" "$(jq -r .warmup_count "$TMP/out90/input-validation.json")" "540"
else
    bad "mech90 input-validation.json missing"; tail -20 "$TMP/mech90-run.log"
fi
RUNTIME_DIR_TEST="$(cd .. && pwd)/.runtime/$PROJ"
if [ -f "$RUNTIME_DIR_TEST/compose.generated.yaml" ]; then
    ok "render-compose wrote compose.generated.yaml"
    grep -q '^  val7:' "$RUNTIME_DIR_TEST/compose.generated.yaml" && ok "generated compose has val7" || bad "generated compose missing val7"
    grep -q '127.0.0.1::9650' "$RUNTIME_DIR_TEST/compose.generated.yaml" && ok "generated compose dynamic ports" || bad "generated compose ports"
else
    bad "compose.generated.yaml missing under $RUNTIME_DIR_TEST"
fi
if grep -q -- '--project-directory' "$DOCKER_CAPTURE" && grep -q 'compose.generated.yaml' "$DOCKER_CAPTURE"; then
    ok "compose commands use --project-directory + generated file"
else
    bad "compose argv missing --project-directory/generated"; cat "$DOCKER_CAPTURE" 2>/dev/null | head
fi
rm -rf "$RUNTIME_DIR_TEST"

# --- kill2 probe contract (stub docker port + stub RPC servers) -------------
cat > "$TMP/rpc_server.py" <<'EOF'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
height = int(sys.argv[2])
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get('Content-Length', 0)))
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "result": hex(height)}).encode()
        self.send_response(200); self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body))); self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a): pass
HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
EOF
# val3 server on 18971 (height 50), val1 peer on 18972 (height 51)
python3 "$TMP/rpc_server.py" 18971 50 & SRV1_PID=$!
python3 "$TMP/rpc_server.py" 18972 51 & SRV2_PID=$!
sleep 1
mkdir -p "$TMP/probebin"
cat > "$TMP/probebin/docker" <<'EOF'
#!/usr/bin/env bash
# docker port <ref> 9650 — ref is a container ID under the kill2 contract
case "$1" in
    port)
        case "$2" in
            *aaaa*) echo "127.0.0.1:18971" ;;
            *bbbb*) echo "127.0.0.1:18972" ;;
            *) exit 1 ;;
        esac ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$TMP/probebin/docker"
TGT_ID="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
PEER_ID="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
run_probe() { # phase height_at_stop
    PATH="$TMP/probebin:$PATH" KILL2_TARGET_CONTAINER_ID="$TGT_ID" KILL2_PEER_CONTAINER_ID="$PEER_ID" \
    KILL2_TARGET_CONTAINER="proj-val3" KILL2_PEER_CONTAINER="proj-val1" \
    KILL2_PROBE_PHASE="$1" KILL2_HEIGHT_AT_STOP="${2:-}" \
    python3 ./kill2-resync-probe.py TESTCHAIN123 2>/dev/null
}
OUT_PROBE="$(run_probe before_stop)"; RC=$?
check_eq "probe before_stop rc" "$RC" "0"
check_eq "probe before_stop prints height" "$OUT_PROBE" "50"
OUT_PROBE="$(run_probe resync 49)"; RC=$?
check_eq "probe resync strict-increase+catchup rc" "$RC" "0"
check_eq "probe resync prints height" "$OUT_PROBE" "50"
run_probe resync 50 >/dev/null 2>&1; check_eq "probe resync no-increase fails" "$?" "1"
run_probe resync "" >/dev/null 2>&1; check_eq "probe resync missing height_at_stop fails" "$?" "1"
kill "$SRV1_PID" "$SRV2_PID" 2>/dev/null || true; SRV1_PID=""; SRV2_PID=""

# --- (R3) kill2 helper cancelled promptly when replay dies pre-marker -----
# Full inner seam with fake go/docker/netem + stub RPC: fake evmrunner
# measurement exits before writing trace-start.json, so run.sh must TERM +
# reap the kill2 helper instead of waiting its marker deadline. The fake
# helper only "injects" after seeing the marker; none ever appears.
mkdir -p "$TMP/stubs" "$TMP/fakebin2"
cat > "$TMP/stubs/seminar-init.py" <<'EOF'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
cmd = args[0] if args else ""
def val(flag):
    return args[args.index(flag) + 1] if flag in args else ""
if cmd == "generate":
    rd = val("--runtime-dir"); n = int(val("--nodes") or 4)
    nodes = [{"name": f"val{i}", "role": "validator", "node_id": f"NodeID-v{i}"} for i in range(1, n + 1)]
    nodes.append({"name": "obs1", "role": "observer", "node_id": "NodeID-obs"})
    os.makedirs(rd, exist_ok=True)
    json.dump({"network_id": 1337, "node_count": n, "nodes": nodes}, open(os.path.join(rd, "nodes.json"), "w"))
elif cmd == "pick-subnet":
    print("172.28.119")
elif cmd == "render-configs":
    rd = val("--runtime-dir"); prof = val("--profile")
    k, a = (3, 2) if prof == "snow32" else (4, 3)
    meta = json.load(open(os.path.join(rd, "nodes.json")))
    for nd in meta["nodes"]:
        d = os.path.join(rd, nd["name"]); os.makedirs(d, exist_ok=True)
        json.dump({"snow-sample-size": k, "snow-quorum-size": a, "snow-commit-threshold": 20,
                   "sybil-protection-enabled": True}, open(os.path.join(d, "node-config.json"), "w"))
    cid = val("--chain-id")
    if cid:
        d = os.path.join(rd, "chains", cid); os.makedirs(d, exist_ok=True)
        json.dump({}, open(os.path.join(d, "config.json"), "w"))
elif cmd == "render-compose":
    rd = val("--runtime-dir"); os.makedirs(rd, exist_ok=True)
    open(os.path.join(rd, "compose.generated.yaml"), "w").write("services: {}\n")
EOF
cat > "$TMP/stubs/deployer.py" <<'EOF'
#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
out = args[args.index("--out") + 1]
json.dump({"registry": "0x1111111111111111111111111111111111111111",
           "wms": "0x2222222222222222222222222222222222222222"}, open(out, "w"))
EOF
cat > "$TMP/stubs/evmrunner.py" <<'EOF'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
if "--bootstrap-and-probe" in args:
    out = args[args.index("--out-dir") + 1]
    os.makedirs(out, exist_ok=True)
    json.dump({"ok": True,
               "valid_receive": {"gas_used": 50000, "status": "applied"},
               "invalid_receive": {"status": "rejected", "reject_reason": 3}},
              open(os.path.join(out, "probe-result.json"), "w"))
    sys.exit(0)
# measurement replay: die before any trace-start marker / raw events
sys.exit(3)
EOF
cat > "$TMP/stubs/runreport.py" <<'EOF'
#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
out = args[args.index("--out") + 1]
json.dump({"valid": False, "invalid_reasons": ["stub_fixture"]}, open(out, "w"))
EOF
cat > "$TMP/stubs/tracegen.py" <<'EOF'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
out = args[args.index("--out") + 1]
os.makedirs(out, exist_ok=True)
json.dump({"owner_address": "0x8db97C7cEcE249c2b98bDC0226Cc4C2A57BF52FC"}, open(os.path.join(out, "bootstrap.json"), "w"))
json.dump({"raw_p256_valid": {"data": "0x" + "00" * 160},
           "raw_p256_invalid": {"data": "0x" + "11" * 160}}, open(os.path.join(out, "probes.json"), "w"))
with open(os.path.join(out, "trace.jsonl"), "w") as f:
    for i in range(80):
        f.write(json.dumps({"scheduled_offset_ms": i * 250}) + "\n")
with open(os.path.join(out, "warmup.jsonl"), "w") as f:
    for i in range(120):
        f.write(json.dumps({"scheduled_offset_ms": -5000 - i}) + "\n")
EOF
cat > "$TMP/fakebin2/go" <<'EOF'
#!/usr/bin/env bash
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
cp "$STUB_DIR/$(basename "$out").py" "$out" && chmod +x "$out"
EOF
cat > "$TMP/fakebin2/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${DOCKER_CAPTURE:-/dev/null}"
if [[ "$*" == *"up subnet-create"* ]]; then
    printf '{"subnet_id":"SUBNETID","blockchain_id":"CHAINID"}\n' > "$RUNTIME_DIR/subnet.json"; exit 0
fi
if [[ "$*" == *"run --rm contract-deploy"* ]]; then exit 0; fi
if [ "${1:-}" = "run" ]; then echo '{"stub":true}'; exit 0; fi
if [ "${1:-}" = "port" ]; then echo "127.0.0.1:18981"; exit 0; fi
if [[ "$*" == *" port val"* ]] || [[ "$*" == *" port obs1"* ]]; then echo "127.0.0.1:18981"; exit 0; fi
if [[ "$*" == *"network ls"* ]]; then exit 0; fi
if [[ "$*" == *"network inspect"* ]]; then echo '[]'; exit 0; fi
if [ "${1:-}" = "logs" ]; then echo "stub node log line"; exit 0; fi
if [ "${1:-}" = "stats" ]; then
    for a in "$@"; do case "$a" in *val*|*obs1) echo "$a|1.0|10MiB|1MB / 1MB" ;; esac; done; exit 0
fi
if [ "${1:-}" = "inspect" ]; then echo "true"; exit 0; fi
exit 0
EOF
cat > "$TMP/fakenetem.sh" <<'EOF'
#!/usr/bin/env bash
printf 'ARGV:%s\n' "$*" >> "$NETEM_CAPTURE"
printf 'PROBE_CMD:%s\n' "${KILL2_RESYNC_PROBE_CMD:-}" >> "$NETEM_CAPTURE"
trap 'echo CANCELLED >> "$NETEM_CAPTURE"; exit 143' TERM
echo "kill2 helper waiting for marker"
marker="$5"
for _ in $(seq 1 1200); do
    if [ -f "$marker" ]; then echo INJECT >> "$NETEM_CAPTURE"; exit 0; fi
    sleep 0.5
done
echo TIMEOUT >> "$NETEM_CAPTURE"
exit 1
EOF
chmod +x "$TMP/fakebin2/go" "$TMP/fakebin2/docker" "$TMP/fakenetem.sh" "$TMP/stubs/"*.py
cat > "$TMP/stub_rpc.py" <<'EOF'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
CHAIN = "CHAINID"
VALS = [{"nodeID": f"NodeID-v{i}", "weight": "100"} for i in range(1, 5)]
METRICS = "\n".join([
    f'avalanche_snowman_polls_successful{{chain="{CHAIN}"}} 120',
    f'avalanche_snowman_polls_failed{{chain="{CHAIN}"}} 30',
    f'avalanche_snowman_blks_accepted_count{{chain="{CHAIN}"}} 42',
    f'avalanche_snowman_last_accepted_height{{chain="{CHAIN}"}} 42'])
class H(BaseHTTPRequestHandler):
    def _send(self, body):
        if isinstance(body, str): body = body.encode()
        self.send_response(200); self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        if self.path.endswith('/ext/health'):
            self._send(json.dumps({"healthy": True, "checks": {CHAIN: {"message": {"networking": {"percentConnected": 1}}}}}))
        elif self.path.endswith('/ext/metrics'):
            self._send(METRICS)
        else:
            self._send('{}')
    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        try: req = json.loads(raw)
        except Exception: req = {}
        method = req.get('method', '')
        if method == 'platform.getCurrentValidators':
            res = {"validators": VALS}
        elif method == 'eth_chainId':
            res = "0x1869f"
        elif method == 'eth_blockNumber':
            res = "0x2a"
        elif method == 'eth_getCode':
            res = "0x1234"
        elif method == 'eth_call':
            data = json.dumps(req)
            res = "0x" if "1111" in data else "0x" + "0" * 63 + "1"
        else:
            res = "0x0"
        self._send(json.dumps({"jsonrpc": "2.0", "id": 1, "result": res}))
    def log_message(self, *a): pass
HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
EOF
python3 "$TMP/stub_rpc.py" 18981 & RPC_PID=$!
sleep 1
export STUB_DIR="$TMP/stubs" NETEM_CAPTURE="$TMP/netem-capture.txt"
export DOCKER_CAPTURE="$TMP/docker2-capture.txt"
: > "$NETEM_CAPTURE"; : > "$DOCKER_CAPTURE"
PROJ2="avaxv2k2$$"
mkdir -p "$TMP/tracek2" "$TMP/outk2"
K2_START="$(date +%s)"
timeout -k 5s 120s env SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_DOCKER_LEASE="$TMP/bin/docker-lease-stub.sh" \
    SEMINAR_NETEM="$TMP/fakenetem.sh" MEASURE_TIMEOUT_SEC=30 \
    PATH="$TMP/fakebin2:$PATH" \
    bash ./run.sh snow43 kill2 "$TMP/tracek2" "$TMP/outk2" \
        --preset smoke --nodes 4 --project "$PROJ2" > "$TMP/k2-run.log" 2>&1
K2_RC=$?
K2_ELAPSED=$(( $(date +%s) - K2_START ))
kill "$RPC_PID" 2>/dev/null || true; RPC_PID=""
if [ "$K2_RC" != "0" ]; then ok "kill2 pre-marker fixture run fails (replay stub)"; else bad "kill2 fixture should fail rc!=0"; fi
if [ "$K2_ELAPSED" -lt 60 ]; then ok "kill2 helper cancelled promptly (${K2_ELAPSED}s << marker deadline)"; else bad "kill2 cancel took ${K2_ELAPSED}s"; tail -20 "$TMP/k2-run.log"; fi
if grep -q '^CANCELLED$' "$NETEM_CAPTURE"; then ok "kill2 helper received TERM cancel"; else bad "kill2 helper not cancelled"; cat "$NETEM_CAPTURE"; fi
if grep -q '^INJECT$' "$NETEM_CAPTURE"; then bad "kill2 fault must not be injected pre-marker"; else ok "no SIGKILL injection pre-marker"; fi
if grep -q 'kill2-cycle .*val3.*val4' "$NETEM_CAPTURE"; then ok "kill2 helper argv targets val3/val4 restart pair"; else bad "kill2 helper argv"; cat "$NETEM_CAPTURE"; fi
if [ ! -f "$TMP/outk2/fault.json" ]; then ok "no fabricated fault.json on pre-marker cancel"; else bad "fault.json fabricated on cancel"; cat "$TMP/outk2/fault.json"; fi
if grep -q 'waiting for marker' "$TMP/outk2/kill2.log" 2>/dev/null; then ok "kill2 helper log preserved on cancel"; else bad "kill2.log missing helper output"; fi
# Captured probe command must execute as a shell string (printf %q quoting).
PROBE_CMD_LINE="$(grep '^PROBE_CMD:' "$NETEM_CAPTURE" | sed 's/^PROBE_CMD://')"
if [ -n "$PROBE_CMD_LINE" ]; then
    python3 "$TMP/rpc_server.py" 18971 50 & SRV1_PID=$!
    sleep 1
    mkdir -p "$TMP/probebin2"
    cat > "$TMP/probebin2/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    port) case "$2" in *aaaa*) echo "127.0.0.1:18971" ;; *) exit 1 ;; esac ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$TMP/probebin2/docker"
    PROBE_OUT="$(PATH="$TMP/probebin2:$PATH" KILL2_TARGET_CONTAINER_ID="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" KILL2_PROBE_PHASE=before_stop bash -c "$PROBE_CMD_LINE" 2>/dev/null)"
    check_eq "captured KILL2_RESYNC_PROBE_CMD executes (quoted)" "$PROBE_OUT" "50"
    kill "$SRV1_PID" 2>/dev/null || true; SRV1_PID=""
else
    bad "no KILL2_RESYNC_PROBE_CMD captured"
fi
rm -rf "$(cd .. && pwd)/.runtime/$PROJ2"

# --- (R4) collect-metrics: 14 cols, stale URL clearing, honest timestamps --
# docker stats stub sleeps 2s per invocation: with the old backdated +
# serialized design each cycle took ~3.2s and row ts predated the reads.
# Now stats runs concurrent with RPC scans, ts is taken after reads, and
# the next cycle is scheduled against the 1s interval budget (~2s cadence
# while reads take 2s, not interval+work).
CHAIN="2oYxKEK7WLJXCBAVKDqy2r6JCEjE8FWMzShJ8CqQb4gYqKQ2z3"
SRVROOT="$TMP/srvroot"; mkdir -p "$SRVROOT/ext"
cat > "$SRVROOT/ext/metrics" <<EOF
avalanche_snowman_polls_successful{chain="${CHAIN}"} 120
avalanche_snowman_polls_failed{chain="${CHAIN}"} 30
avalanche_snowman_blks_accepted_count{chain="${CHAIN}"} 42
avalanche_snowman_last_accepted_height{chain="${CHAIN}"} 42
EOF
printf '{"healthy":true,"checks":{"%s":{"message":{"networking":{"percentConnected":1}}}}}' "$CHAIN" > "$SRVROOT/ext/health"
python3 -m http.server 18973 --bind 127.0.0.1 --directory "$SRVROOT" >/dev/null 2>&1 &
SRV1_PID=$!
SRVROOT2="$TMP/srvroot2"; mkdir -p "$SRVROOT2/ext"
cp "$SRVROOT/ext/metrics" "$SRVROOT2/ext/metrics"
printf '{"healthy":false,"checks":{"%s":{"message":{"networking":{"percentConnected":0.5}}}}}' "$CHAIN" > "$SRVROOT2/ext/health"
python3 -m http.server 18974 --bind 127.0.0.1 --directory "$SRVROOT2" >/dev/null 2>&1 &
SRV2_PID=$!
sleep 1
mkdir -p "$TMP/collectbin"
cat > "$TMP/collectbin/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    port)
        case "$2" in
            *proj-val3) echo "127.0.0.1:18973" ;;   # restarted val3 reuses a port
            *proj-val4) echo "" ;;                  # killed val4: nothing published
            *) echo "" ;;
        esac ;;
    stats)
        echo x >> "${STATS_COUNT:?}"
        sleep 2
        echo "proj-val3|1.5|10MiB|1.5MB / 2kB"
        echo "proj-obs1|2.5|20MiB|3GB / 4.1MB" ;;   # val4 absent (stopped)
    *) exit 0 ;;
esac
EOF
chmod +x "$TMP/collectbin/docker"
export STATS_COUNT="$TMP/stats-count.txt"; : > "$STATS_COUNT"
COLLECT_T0="$(date +%s%3N)"
PATH="$TMP/collectbin:$PATH" bash ./collect-metrics.sh \
    --out "$TMP/node-metrics.csv" --chain-id "$CHAIN" --duration-sec 7 --interval 1 \
    --url val3=http://127.0.0.1:1 --url val4=http://127.0.0.1:18973 --url obs1=http://127.0.0.1:18974 \
    --dynamic "val3=proj-val3" --dynamic "val4=proj-val4" \
    --container "obs1=proj-obs1" > "$TMP/collect-run.log" 2>&1
COLLECT_RC=$?
check_eq "collector mock run rc" "$COLLECT_RC" "0"
HDR="$(head -n 1 "$TMP/node-metrics.csv")"
check_eq "collector header 14 cols" "$(printf '%s' "$HDR" | awk -F, '{print NF}')" "14"
case "$HDR" in *",cpu_pct,mem_mb,leader_id,net_rx_bytes,net_tx_bytes") ok "collector header tail" ;; *) bad "collector header tail: $HDR" ;; esac
V4ROW="$(grep ',val4,' "$TMP/node-metrics.csv" | tail -n 1)"
check_eq "stopped val4 height empty" "$(printf '%s' "$V4ROW" | awk -F, '{print $4}')" ""
check_eq "stopped val4 health_ok=false" "$(printf '%s' "$V4ROW" | awk -F, '{print $6}')" "false"
V3ROW="$(grep ',val3,' "$TMP/node-metrics.csv" | tail -n 1)"
check_eq "restarted val3 height from new port" "$(printf '%s' "$V3ROW" | awk -F, '{print $4}')" "42"
check_eq "val3 cpu_pct numeric from stats" "$(printf '%s' "$V3ROW" | awk -F, '{print $10}')" "1.5"
check_eq "val3 mem_mb numeric from stats" "$(printf '%s' "$V3ROW" | awk -F, '{print $11}')" "10"
check_eq "val3 net_rx_bytes from stats" "$(printf '%s' "$V3ROW" | awk -F, '{print $13}')" "1500000"
check_eq "val3 net_tx_bytes from stats" "$(printf '%s' "$V3ROW" | awk -F, '{print $14}')" "2000"
OBSROW="$(grep ',obs1,' "$TMP/node-metrics.csv" | tail -n 1)"
check_eq "obs1 role preserved" "$(printf '%s' "$OBSROW" | awk -F, '{print $3}')" "observer"
check_eq "obs1 height numeric while health false (quorum loss)" "$(printf '%s' "$OBSROW" | awk -F, '{print $4}')" "42"
check_eq "obs1 health_ok=false below threshold" "$(printf '%s' "$OBSROW" | awk -F, '{print $6}')" "false"
check_eq "obs1 net_rx 3GB exact" "$(printf '%s' "$OBSROW" | awk -F, '{print $13}')" "3000000000"
check_eq "obs1 net_tx 4.1MB exact" "$(printf '%s' "$OBSROW" | awk -F, '{print $14}')" "4100000"
# Honest timestamps + cadence + exactly one stats invocation per cycle.
FIRST_TS="$(awk -F, 'NR>1 {print $1; exit}' "$TMP/node-metrics.csv")"
FIRST_AGE=$(( FIRST_TS - COLLECT_T0 ))
if [ "$FIRST_AGE" -ge 1700 ]; then ok "first sample not backdated (age ${FIRST_AGE}ms, stats slept 2s)"; else bad "first sample backdated age=${FIRST_AGE}ms"; fi
CYCLES="$(awk -F, 'NR>1 {print $1}' "$TMP/node-metrics.csv" | sort -u | wc -l | tr -d ' ')"
STATS_CALLS="$(wc -l < "$STATS_COUNT" | tr -d ' ')"
check_eq "exactly one docker stats invocation per cycle" "$STATS_CALLS" "$CYCLES"
MAX_DELTA="$(awk -F, 'NR>1 {print $1}' "$TMP/node-metrics.csv" | sort -un | awk 'NR>1 {d=$1-p; if (d>m) m=d} {p=$1} END {print m+0}')"
if [ "$MAX_DELTA" -ge 1500 ] && [ "$MAX_DELTA" -lt 2900 ]; then ok "cadence ~work not interval+work (max delta ${MAX_DELTA}ms)"; else bad "cadence max delta=${MAX_DELTA}ms want [1500,2900)"; fi
kill "$SRV1_PID" "$SRV2_PID" 2>/dev/null || true; SRV1_PID=""; SRV2_PID=""

if [ "$FAIL" != "0" ]; then echo "avalanche_v2_test: FAILURES"; exit 1; fi
echo "avalanche_v2_test: ALL PASS"
exit 0
