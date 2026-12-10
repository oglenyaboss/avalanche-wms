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
SEMINAR_DOCKER_LEASE="$TMP/bin/docker-lease-stub.sh" bash ./run.sh snow43 baseline "$TMP/trace" "$TMP/out" --preset smoke --nodes 5 --project "avaxv2trap-$$" >/dev/null 2>&1
check_eq "trap --nodes 5 exit 2" "$?" "2"
SEMINAR_DOCKER_LEASE="$TMP/bin/docker-lease-stub.sh" bash ./run.sh snow43 kill2 "$TMP/trace" "$TMP/out" --preset smoke --nodes 7 --project "avaxv2trap-$$" >/dev/null 2>&1
check_eq "trap kill2 --nodes 7 exit 2" "$?" "2"
if grep -q '^run$' "$LEASE_CAPTURE"; then bad "traps must not acquire lease"; else ok "traps exit before lease"; fi

# --- (a) lease re-entry: inner argv keeps --nodes/--preset/effective flags -
# The parent environment deliberately carries BOTH lease-held flags: the
# fixture must explicit-unset them for the outer invocation or run.sh
# would bypass the stub lease and run the real bench. A loudly rejecting
# docker shim sits first on PATH and must never be called.
mkdir -p "$TMP/rejectbin"
cat > "$TMP/rejectbin/docker" <<'EOF'
#!/usr/bin/env bash
echo "REJECTED-DOCKER: $*" >> "${DOCKER_REJECT_LOG:?}"
exit 99
EOF
chmod +x "$TMP/rejectbin/docker"
export DOCKER_REJECT_LOG="$TMP/docker-reject.log"; rm -f "$DOCKER_REJECT_LOG"
REENTRY_PROJ="avaxv2reentry-$$"
: > "$LEASE_CAPTURE"
SEMINAR_LEASE_HELD=1 SEMINAR_DOCKER_LEASE_HELD=1 PATH="$TMP/rejectbin:$PATH" \
    env -u SEMINAR_LEASE_HELD -u SEMINAR_DOCKER_LEASE_HELD \
        SEMINAR_DOCKER_LEASE="$TMP/bin/docker-lease-stub.sh" \
    bash ./run.sh snow43 baseline "$TMP/trace" "$TMP/out" --preset mech90 --nodes 7 --project "$REENTRY_PROJ" >/dev/null 2>&1
check_eq "re-entry outer exit (stub lease records, parent flags set)" "$?" "0"
if [ -s "$DOCKER_REJECT_LOG" ]; then bad "rejecting docker shim must never be called"; cat "$DOCKER_REJECT_LOG"; else ok "rejecting docker shim never called (no real bench)"; fi
for want in "--nodes" "7" "--preset" "mech90" "--fault-offset-sec" "30" "--fault-duration-sec" "30" "--project" "$REENTRY_PROJ"; do
    if grep -qx -- "$want" "$LEASE_CAPTURE"; then ok "re-entry argv has $want"; else bad "re-entry argv missing $want"; cat "$LEASE_CAPTURE"; fi
done
if grep -q 'LEASE_ENV:1:1' "$LEASE_CAPTURE"; then ok "re-entry sets both lease-held flags"; else bad "re-entry lease env flags"; fi
rm -rf "$(cd .. && pwd)/.runtime/$REENTRY_PROJ"  # fixture-unique project: cleanup possible (inner never ran)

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

# --- (b2) mech90 bounds are exactly 90000ms duration / 30000ms gap ---------
# Boundary traces through the same inner validation seam: last timed
# offset 89999 + warmup max -30000 must PASS; 90000 must FAIL (duration)
# and warmup max -29999 must FAIL (gap). Fresh trace dirs carry no stale
# sha256 sidecar digests.
gen_mech90_trace() { # dir timed_last_offset warmup_max_offset
    python3 - "$1" "$2" "$3" <<'PYEOF'
import json, os, sys
out, timed_last, warmup_max = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
os.makedirs(out, exist_ok=True)
json.dump({"owner_address": "0x8db97C7cEcE249c2b98bDC0226Cc4C2A57BF52FC"}, open(os.path.join(out, "bootstrap.json"), "w"))
json.dump({"raw_p256_valid": {"data": "0x" + "00"*160}, "raw_p256_invalid": {"data": "0x" + "11"*160}}, open(os.path.join(out, "probes.json"), "w"))
with open(os.path.join(out, "trace.jsonl"), "w") as f:
    for i in range(360):
        f.write(json.dumps({"scheduled_offset_ms": timed_last if i == 359 else i}) + "\n")
with open(os.path.join(out, "warmup.jsonl"), "w") as f:
    for i in range(540):
        f.write(json.dumps({"scheduled_offset_ms": warmup_max if i == 539 else -30000 - i}) + "\n")
PYEOF
}
mech90_boundary_run() { # variant timed_last warmup_max expect(pass|fail)
    local variant="$1" timed_last="$2" warmup_max="$3" expect="$4"
    local bproj="avaxv2mech90b$$-$variant" bout="$TMP/out90-$variant" btrace="$TMP/trace90-$variant"
    gen_mech90_trace "$btrace" "$timed_last" "$warmup_max"
    mkdir -p "$bout"
    SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_DOCKER_LEASE="$TMP/bin/docker-lease-stub.sh" \
        PATH="$TMP/fakebin:$PATH" \
        bash ./run.sh snow43 baseline "$btrace" "$bout" \
            --preset mech90 --nodes 4 --project "$bproj" > "$TMP/mech90-$variant.log" 2>&1
    local brc=$?
    rm -rf "$(cd .. && pwd)/.runtime/$bproj"
    if [ "$expect" = "pass" ]; then
        if [ -f "$bout/input-validation.json" ]; then
            ok "mech90 boundary-positive timed_last=$timed_last warmup_max=$warmup_max passes validation"
        else
            bad "mech90 boundary-positive must pass validation"; tail -5 "$TMP/mech90-$variant.log"
        fi
    else
        if [ "$brc" != "0" ] && [ ! -f "$bout/input-validation.json" ] && grep -q "input_shape_mismatch" "$TMP/mech90-$variant.log"; then
            ok "mech90 boundary-negative $variant rejected (timed_last=$timed_last warmup_max=$warmup_max)"
        else
            bad "mech90 boundary-negative $variant must fail validation rc=$brc"; tail -5 "$TMP/mech90-$variant.log"
        fi
    fi
}
mech90_boundary_run pos 89999 -30000 pass
mech90_boundary_run dur90000 90000 -30000 fail
mech90_boundary_run gap29999 89999 -29999 fail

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
# measurement replay: default dies before any trace-start marker / raw
# events (pre-marker cancel fixture); EVMSTUB_OK=1 writes marker + raw
# events and succeeds (post-recovery gate fixtures).
if os.environ.get("EVMSTUB_OK") == "1":
    tdir = args[args.index("--trace-dir") + 1]
    odir = args[args.index("--out-dir") + 1]
    json.dump({"trace_start_ts_ms": 1700000000000}, open(os.path.join(odir, "trace-start.json"), "w"))
    with open(os.path.join(odir, "raw-events.jsonl"), "w") as f:
        f.write(json.dumps({"phase": "timed", "submit_ts_ms": 1700000001000}) + "\n")
    sys.exit(0)
sys.exit(3)
EOF
cat > "$TMP/stubs/runreport.py" <<'EOF'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
out = args[args.index("--out") + 1]
fixture = os.environ.get("RUNREPORT_FIXTURE")
if fixture:
    with open(fixture, "rb") as src, open(out, "wb") as dst:
        dst.write(src.read())
else:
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
if [ "${1:-}" = "inspect" ]; then case "$*" in *val4*) echo "false" ;; *) echo "true" ;; esac; exit 0; fi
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
    if [ -f "$marker" ]; then
        echo INJECT >> "$NETEM_CAPTURE"
        printf '{"fault_type":"kill2","target_nodes":["val3","val4"],"restarted_nodes":["val3"],"kept_down_nodes":["val4"],"kept_down_confirmed":true,"actual_stop_ts_ms":1700000000500,"actual_start_ts_ms":1700000001500}\n' > "$8"
        exit 0
    fi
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

# --- (F4) kill2 post-recovery gate after the final report ------------------
# Successful replay + helper resync, but the terminal summary must prove
# valid==true and post_recovery_applied == window_breakdown.post.applied
# > 0. outage_stall_observed=false in the positive fixture proves the
# gate does not depend on the measured stall bool. Manifest stage stays
# "ok" (written by finalize); only the exit code turns nonzero.
python3 "$TMP/stub_rpc.py" 18981 & RPC_PID=$!
sleep 1
kill2_gate_run() { # variant summary_json expect_rc0(0|1)
    local variant="$1" summary="$2" expect="$3"
    local gproj="avaxv2k2gate$$-$variant" gout="$TMP/outk2-$variant"
    mkdir -p "$gout"
    printf '%s' "$summary" > "$TMP/summary-$variant.json"
    timeout -k 5s 120s env SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_DOCKER_LEASE="$TMP/bin/docker-lease-stub.sh" \
        SEMINAR_NETEM="$TMP/fakenetem.sh" MEASURE_TIMEOUT_SEC=30 EVMSTUB_OK=1 \
        RUNREPORT_FIXTURE="$TMP/summary-$variant.json" \
        PATH="$TMP/fakebin2:$PATH" \
        bash ./run.sh snow43 kill2 "$TMP/tracek2" "$gout" \
            --preset smoke --nodes 4 --project "$gproj" > "$TMP/k2gate-$variant.log" 2>&1
    local grc=$?
    rm -rf "$(cd .. && pwd)/.runtime/$gproj"
    if [ "$expect" = "0" ]; then
        check_eq "kill2 gate $variant rc" "$grc" "0"
    elif [ "$grc" != "0" ]; then
        ok "kill2 gate $variant rejected rc=$grc"
    else
        bad "kill2 gate $variant must reject (rc=0)"; tail -5 "$TMP/k2gate-$variant.log"
    fi
    check_eq "kill2 gate $variant manifest stage preserved" "$(jq -r .stage_status "$gout/manifest.json" 2>/dev/null)" "ok"
}
kill2_gate_run positive '{"valid":true,"post_recovery_applied":2,"outage_stall_observed":false,"window_breakdown":{"post":{"applied":2}}}' 0
kill2_gate_run postzero '{"valid":false,"post_recovery_applied":0,"window_breakdown":{"post":{"applied":0}}}' 1
kill2_gate_run mismatch '{"valid":true,"post_recovery_applied":3,"window_breakdown":{"post":{"applied":2}}}' 1
kill2_gate_run corrupt 'not-json{' 1
kill "$RPC_PID" 2>/dev/null || true; RPC_PID=""

# --- (F2) signal during log capture cannot skip teardown/report ----------
SIGDIR="$TMP/sigtest"; mkdir -p "$SIGDIR"; : > "$SIGDIR/calls.log"
env OUT_DIR="$SIGDIR" DOWN_LOG="$SIGDIR/calls.log" bash -c '
    source <(awk "/^save_node_logs\(\)/,/^fail_stage\(\)/ {if (\$0 !~ /^fail_stage\(\)/) print}" ./run.sh)
    NODES=4; PROJECT=fixture; COMPLETED=0; LOGS_STARTED=0; FINALIZE_STAGE=""; FINALIZE_REASON=""
    STAGE_CURRENT=ok; STAGE_REASON=""; TEARDOWN_OK=false
    stop_background(){ :; }
    do_teardown(){ echo down >> "$DOWN_LOG"; TEARDOWN_OK=true; }
    write_manifest(){ printf "%s %s\n" "$1" "$2" > "$OUT_DIR/manifest.json"; }
    run_report(){ echo report >> "$DOWN_LOG"; }
    timeout(){ echo logcall >> "$DOWN_LOG"; kill -TERM "$$"; }
    finalize ok done
'
SIG_RC=$?
check_eq "signal-during-logs rc=130" "$SIG_RC" "130"
check_eq "teardown called exactly once" "$(grep -c '^down$' "$SIGDIR/calls.log")" "1"
check_eq "terminal report called exactly once" "$(grep -c '^report$' "$SIGDIR/calls.log")" "1"
check_eq "log capture not repeated after signal" "$(grep -c '^logcall$' "$SIGDIR/calls.log")" "1"
check_eq "first finalize stage/reason preserved" "$(cat "$SIGDIR/manifest.json")" "ok done"
[ -d "$SIGDIR/logs" ] && ok "logs dir exists" || bad "logs dir missing"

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
check_eq "stopped val4 polls_total empty" "$(printf '%s' "$V4ROW" | awk -F, '{print $8}')" ""
check_eq "stopped val4 accepted empty (ts not shifted into acc)" "$(printf '%s' "$V4ROW" | awk -F, '{print $9}')" ""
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
# Row ts belongs to the node's height scrape: metrics are instant here
# while stats sleeps 2s, so the first val3 row must NOT be delayed by
# stats (age << 2s). Grouping is per node now (ts equality across nodes
# no longer holds): stats invocations == val3 row count, per-node
# cadence ~2s (work), not interval+work.
FIRST_TS="$(awk -F, '$2=="val3" {print $1; exit}' "$TMP/node-metrics.csv")"
FIRST_AGE=$(( FIRST_TS - COLLECT_T0 ))
if [ "$FIRST_AGE" -ge 0 ] && [ "$FIRST_AGE" -lt 1700 ]; then ok "row ts at height scrape, not delayed by stats (age ${FIRST_AGE}ms)"; else bad "row ts age=${FIRST_AGE}ms want [0,1700)"; fi
V3_ROWS="$(awk -F, '$2=="val3" {c++} END {print c+0}' "$TMP/node-metrics.csv")"
STATS_CALLS="$(wc -l < "$STATS_COUNT" | tr -d ' ')"
check_eq "exactly one docker stats invocation per cycle (per-node grouping)" "$STATS_CALLS" "$V3_ROWS"
MAX_DELTA="$(awk -F, '$2=="val3" {print $1}' "$TMP/node-metrics.csv" | awk 'NR>1 {d=$1-p; if (d>m) m=d} {p=$1} END {print m+0}')"
if [ "$MAX_DELTA" -ge 1500 ] && [ "$MAX_DELTA" -lt 2900 ]; then ok "per-node cadence ~work not interval+work (max delta ${MAX_DELTA}ms)"; else bad "per-node cadence max delta=${MAX_DELTA}ms want [1500,2900)"; fi

# --- (F3) reviewer time scenario: pre-stop height must not leak into ------
# the outage window via delayed stats. Metrics complete fast (0.4s delay)
# with height 40 before the switch and 42 after; stats sleeps 3s; stop at
# +2000ms. The height-40 row is scraped pre-stop, so its row ts must be
# pre-stop and the in-window height delta must be 0 (constant 42).
cat > "$TMP/height_server.py" <<'EOF'
import json, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer
switch_ms = int(sys.argv[2]); chain = sys.argv[3]
class H(BaseHTTPRequestHandler):
    def _send(self, body):
        if isinstance(body, str): body = body.encode()
        self.send_response(200); self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        if self.path.endswith('/ext/metrics'):
            time.sleep(0.4)
            h = 42 if int(time.time() * 1000) >= switch_ms else 40
            self._send("\n".join([
                f'avalanche_snowman_polls_successful{{chain="{chain}"}} 120',
                f'avalanche_snowman_polls_failed{{chain="{chain}"}} 30',
                f'avalanche_snowman_blks_accepted_count{{chain="{chain}"}} {h}',
                f'avalanche_snowman_last_accepted_height{{chain="{chain}"}} {h}']))
        elif self.path.endswith('/ext/health'):
            self._send(json.dumps({"healthy": True, "checks": {chain: {"message": {"networking": {"percentConnected": 1}}}}}))
        else:
            self._send('{}')
    def log_message(self, *a): pass
HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
EOF
mkdir -p "$TMP/collectbin3"
cat > "$TMP/collectbin3/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    stats) sleep 3; echo "proj-val1|1.0|10MiB|1MB / 1MB" ;;
    *) exit 0 ;;
esac
EOF
chmod +x "$TMP/collectbin3/docker"
TS_BASE="$(date +%s%3N)"; TS_SWITCH=$((TS_BASE + 1200)); TS_STOP=$((TS_BASE + 2000))
python3 "$TMP/height_server.py" 18975 "$TS_SWITCH" "$CHAIN" & TS_PID=$!
sleep 0.3
PATH="$TMP/collectbin3:$PATH" bash ./collect-metrics.sh \
    --out "$TMP/time-metrics.csv" --chain-id "$CHAIN" --duration-sec 8 --interval 1 \
    --url val1=http://127.0.0.1:18975 --container "val1=proj-val1" > "$TMP/time-collect.log" 2>&1
kill "$TS_PID" 2>/dev/null || true; TS_PID=""
PRESTOP40="$(awk -F, -v s="$TS_STOP" 'NR>1 && $1<s && $4==40 {c++} END {print c+0}' "$TMP/time-metrics.csv")"
if [ "$PRESTOP40" -ge 1 ]; then ok "pre-stop height-40 row timestamped pre-stop"; else bad "no pre-stop height-40 row (ts misattributed?)"; cat "$TMP/time-metrics.csv"; fi
read -r TIME_DELTA TIME_COUNT <<EOF
$(awk -F, -v s="$TS_STOP" 'NR>1 && $1>=s {if (!n++) f=$4; l=$4; c++} END {print (l-f), c+0}' "$TMP/time-metrics.csv")
EOF
check_eq "reported delta inside outage window (reviewer time scenario)" "$TIME_DELTA" "0"
if [ "${TIME_COUNT:-0}" -ge 2 ]; then ok "in-window samples present ($TIME_COUNT)"; else bad "in-window samples=$TIME_COUNT want >=2"; fi
kill "$SRV1_PID" "$SRV2_PID" 2>/dev/null || true; SRV1_PID=""; SRV2_PID=""

if [ "$FAIL" != "0" ]; then echo "avalanche_v2_test: FAILURES"; exit 1; fi
echo "avalanche_v2_test: ALL PASS"
exit 0
