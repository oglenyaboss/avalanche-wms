#!/usr/bin/env bash
# Focused regression seams for the #120 review findings (F1/F2/F5/F12/F13/
# F16/F19/F20/F21). Fast, stub-based (fake docker/curl-RPC on loopback); the
# only real tool used is runreport (go build) for the terminal-report seam.
# Run: bash bench/seminar/besu/besu_test.sh   (exit 0 = all seams pass)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEMINAR_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
check() { # check <name> <condition...>
    local name="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi
}

# ---------- shared fixtures ----------------------------------------------------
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
mkdir -p "$TMP/trace-truncated"
cp "$TMP/trace-valid/bootstrap.json" "$TMP/trace-truncated/"
python3 - "$TMP/trace-valid/probes.json" "$TMP/trace-truncated/probes.json" <<'PY'
import json, sys
p = json.load(open(sys.argv[1])); p["raw_p256_invalid"]["data"] = "0x"
json.dump(p, open(sys.argv[2], "w"))
PY

STUB="$TMP/stubbin"; mkdir -p "$STUB"
cat >"$STUB/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${DOCKER_LOG:-/dev/null}"
case "${1:-}" in
    container)
        # foreign-collision probe: exists iff STUB_FOREIGN=1
        [ "${STUB_FOREIGN:-0}" = "1" ] && exit 0 || exit 1 ;;
    stats)
        sleep "${STUB_STATS_SLEEP:-0}" ;;
    compose)
        exit "${STUB_COMPOSE_RC:-0}" ;;
    network)
        exit 1 ;;
    volume|ps)
        exit 0 ;;
    port)
        exit 1 ;;
esac
exit "${STUB_DOCKER_RC:-0}"
SH
chmod +x "$STUB/docker"
export DOCKER_LOG="$TMP/docker.log"

# ---------- F21: trailing value-taking flag is a usage error, not a hang -----
timeout 5 bash "$SCRIPT_DIR/run.sh" baseline . . --preset >"$TMP/f21.log" 2>&1
rc=$?
[ "$rc" = "2" ] && ok "F21 trailing --preset exits 2 quickly" || bad "F21 trailing --preset rc=$rc"

# ---------- F2: repeat derivation/disagreement --------------------------------
timeout 5 bash "$SCRIPT_DIR/run.sh" baseline . "$TMP/out/rep-2" --repeat 1 >"$TMP/f2.log" 2>&1
rc=$?
[ "$rc" = "2" ] && ok "F2 --repeat disagrees with rep-N dir -> exit 2" || bad "F2 disagreement rc=$rc"
timeout 5 bash "$SCRIPT_DIR/run.sh" baseline . "$TMP/out/rep-1" --repeat 0 >"$TMP/f2b.log" 2>&1
rc=$?
[ "$rc" = "2" ] && ok "F2 --repeat 0 rejected" || bad "F2 repeat0 rc=$rc"

# ---------- F1: fallback cleanup never removes a foreign container ----------
: >"$DOCKER_LOG"
SEMINAR_DOCKER_LEASE_HELD=1 STUB_FOREIGN=1 PATH="$STUB:$PATH" \
    timeout 30 bash "$SCRIPT_DIR/check-fallback.sh" "$TMP/trace-valid" >"$TMP/f1a.log" 2>&1
rc=$?
if [ "$rc" != "0" ] && grep -q "container inspect" "$DOCKER_LOG" && ! grep -q "rm -f" "$DOCKER_LOG"; then
    ok "F1 foreign container name refused, never rm -f by name"
else
    bad "F1 foreign collision (rc=$rc)"; cat "$DOCKER_LOG" "$TMP/f1a.log" >&2
fi
: >"$DOCKER_LOG"
SEMINAR_DOCKER_LEASE_HELD=1 PATH="$STUB:$PATH" \
    timeout 30 bash "$SCRIPT_DIR/check-fallback.sh" "$TMP/no-such-trace" >"$TMP/f1b.log" 2>&1
rc=$?
if [ "$rc" != "0" ] && ! grep -q "rm" "$DOCKER_LOG"; then
    ok "F1 missing-trace failure issues no docker rm at all"
else
    bad "F1 missing-trace cleanup (rc=$rc)"; cat "$DOCKER_LOG" >&2
fi

# ---------- F20: truncated invalid raw vector rejected before any RPC ---------
SEMINAR_DOCKER_LEASE_HELD=1 PATH="$STUB:$PATH" RPC_URL="http://127.0.0.1:1" \
    timeout 30 bash "$SCRIPT_DIR/preflight.sh" "$TMP/trace-truncated" "$TMP/f20-out" >"$TMP/f20.log" 2>&1
rc=$?
if [ "$rc" != "0" ] && grep -q "canonical 160-byte" "$TMP/f20.log"; then
    ok "F20 truncated invalid vector rejected as non-canonical"
else
    bad "F20 truncated vector (rc=$rc)"; cat "$TMP/f20.log" >&2
fi

# ---------- F5: early failure still emits terminal run-summary ----------------
printf 'not a directory\n' >"$TMP/trace-as-file"
SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_PROJECT=besu-test-f5 PATH="$STUB:$PATH" \
    timeout 600 bash "$SCRIPT_DIR/run.sh" baseline "$TMP/trace-as-file" "$TMP/f5-out" \
    --preset smoke >"$TMP/f5.log" 2>&1
rc=$?
if [ -f "$TMP/f5-out/run-summary.json" ] && [ -f "$TMP/f5-out/manifest.json" ] \
    && [ "$(jq -r '.valid' "$TMP/f5-out/run-summary.json")" = "false" ] \
    && [ "$(jq -r '.stage_status' "$TMP/f5-out/manifest.json")" = "failed_preflight" ]; then
    ok "F5 terminal run-summary emitted after cleanup on early failure"
else
    bad "F5 terminal report (rc=$rc)"; ls "$TMP/f5-out" >&2; cat "$TMP/f5.log" >&2
fi

# ---------- F12/F13/F19 + F16: collector against a stub RPC server ------------
python3 - "$SCRIPT_DIR/collect-metrics.sh" "$TMP" <<'PYEOF'
import json, os, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, HTTPServer

collector, tmp = sys.argv[1], sys.argv[2]
state = {"block": 100}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0)) or 0)
                          or b"{}")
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
metrics = os.path.join(tmp, "metrics.csv"); proposers = os.path.join(tmp, "proposers.csv")
env = dict(os.environ, COLLECT_INTERVAL_SEC="2", COLLECT_MAX_SECONDS="7")
p = subprocess.run(["bash", collector, metrics, proposers,
                    "http://127.0.0.1:%d" % port],
                   env=env, capture_output=True, text=True, timeout=60)
srv.shutdown()
assert p.returncode == 0, p.stderr[-2000:]
fails = []
mrows = [l.split(",") for l in open(metrics).read().strip().splitlines()[1:] if l]
v1 = [r for r in mrows if r[1] == "val1"]
# F19: ~2s cadence over 7s => 3-4 rows, not dozens (old float-sleep bug)
if not (2 <= len(v1) <= 5):
    fails.append("F19 cadence rows=%d want 2..5" % len(v1))
# F12: polls_total (idx7) and accepted_blocks_total (idx8) must be empty
if any(r[7] != "" or r[8] != "" for r in mrows):
    fails.append("F12 polls/accepted counters not blank")
prows = [l.split(",") for l in open(proposers).read().strip().splitlines()[1:] if l]
# F13: block_ts_ms strictly increasing by block timestamp (1000ms steps),
# not one identical observation timestamp for the whole backfill batch.
ts_list = [int(r[0]) for r in prows]
if len(ts_list) < 3 or any(b - a != 1000 for a, b in zip(ts_list, ts_list[1:])):
    fails.append("F13 block_ts not actual increasing timestamps: %r" % ts_list[:8])
# header: block_ts_ms first, observed_ts_ms last
hdr = open(proposers).readline().strip()
if hdr != "block_ts_ms,block_number,proposer,observed_by,observed_ts_ms":
    fails.append("F13 header mismatch: " + hdr)
if fails:
    print("\n".join(fails)); sys.exit(1)
print("collector stub-RPC seams passed (rows=%d proposers=%d)" % (len(v1), len(prows)))
PYEOF
rc=$?
[ "$rc" = "0" ] && ok "F12/F13/F19 collector seams (blank counters, block timestamps, cadence)" \
                 || bad "collector stub-RPC seams"

# F16: wedged docker stats must not defeat TERM cleanup
STUB_STATS_SLEEP=60 COLLECT_CONTAINERS=stub1 COLLECT_STATS_TIMEOUT_SEC=3 \
    PATH="$STUB:$PATH" \
    bash "$SCRIPT_DIR/collect-metrics.sh" "$TMP/m2.csv" "$TMP/p2.csv" "http://127.0.0.1:1" \
    >"$TMP/f16.log" 2>&1 &
CPID=$!
sleep 1
kill -TERM "$CPID" 2>/dev/null
DEADLINE=$((SECONDS + 15)); EXITED=0
while [ "$SECONDS" -lt "$DEADLINE" ]; do
    kill -0 "$CPID" 2>/dev/null || { EXITED=1; break; }
    sleep 0.2
done
[ "$EXITED" = "1" ] && ok "F16 collector exits promptly despite wedged docker stats" \
                    || { bad "F16 collector wedged after TERM"; kill -9 "$CPID" 2>/dev/null; }
wait "$CPID" 2>/dev/null

# ---------- F2/F7: safe warmup reason parsing + terminal classification ----
# Extracts the actual parse_warmup_reason function from run.sh and runs it
# against synthetic runner diagnostics: deterministic contract rejection,
# exhausted nonce backpressure, failed estimation behind an unsafe body.
# Only allowlisted fields may survive; synthetic remote text must not.
awk '/^parse_warmup_reason\(\) \{/,/^\}/' "$SCRIPT_DIR/run.sh" >"$TMP/parse-warmup.sh"
printf '%s\n' 'warmup seq=0 00000000-0000-0000-0000-000000000000 finished with status "rejected" reject_reason=3 (BadSignature) tx_hash=0xabc error="operation=contract_reject cause=action_rejected reject_reason=3"' >"$TMP/warmup-reject.log"
printf '%s\n' 'warmup seq=9 00000000-0000-0000-0000-000000000001 finished with status "error" error_code="submit_error" tx_hash=0xdef error="operation=send_tx rpc_code=-32000 cause=nonce_too_distant_exhausted"' >"$TMP/warmup-exhausted.log"
printf '%s\n' 'warmup seq=1 00000000-0000-0000-0000-000000000002 finished with status "error" error_code="submit_error" error="synthetic-marker-credential operation=estimate_gas"' >"$TMP/warmup-estimate.log"
PARSE_OK=1
. "$TMP/parse-warmup.sh"
r1="$(parse_warmup_reason "$TMP/warmup-reject.log")"
r2="$(parse_warmup_reason "$TMP/warmup-exhausted.log")"
r3="$(parse_warmup_reason "$TMP/warmup-estimate.log")"
case "$r1" in *"operation=contract_reject"*) ;; *) PARSE_OK=0 ;; esac
case "$r1" in *"reject_reason=3"*) ;; *) PARSE_OK=0 ;; esac
case "$r2" in *"operation=send_tx"*) ;; *) PARSE_OK=0 ;; esac
case "$r2" in *"rpc_code=-32000"*) ;; *) PARSE_OK=0 ;; esac
case "$r2" in *"cause=nonce_too_distant_exhausted"*) ;; *) PARSE_OK=0 ;; esac
case "$r3" in *"operation=estimate_gas"*) ;; *) PARSE_OK=0 ;; esac
case "$r3" in *synthetic-marker*) PARSE_OK=0 ;; esac
if [ "$PARSE_OK" = "1" ]; then
    ok "warmup reason carries safe operation/codes; pre-marker stays terminal (r1=$r1 | r2=$r2 | r3=$r3)"
else
    bad "warmup reason parsing/classification (r1='$r1' r2='$r2' r3='$r3')"
fi

echo "---"
echo "besu_test: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = "0" ]
