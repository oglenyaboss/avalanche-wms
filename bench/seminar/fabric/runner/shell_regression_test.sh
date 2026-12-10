#!/usr/bin/env bash
# Fast shell regressions for bench/seminar/fabric/run.sh +
# collect-metrics.sh + runner/*.py gates. No Docker: PATH shims for
# docker/curl, extracted functions from run.sh, python fixtures.
# Run: bash runner/shell_regression_test.sh   (from anywhere)
set -u
RUNNER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FABRIC_DIR="$(cd "$RUNNER_DIR/.." && pwd)"
RUN_SH="$FABRIC_DIR/run.sh"
COLLECT="$FABRIC_DIR/collect-metrics.sh"
FAIL=0
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fabric-shell-regr.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/out"

pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; FAIL=1; }
check() { # check <name> <condition...>
    local name="$1"; shift
    if "$@" >/dev/null 2>&1; then pass "$name"; else fail "$name"; fi
}

extract() { # extract <fn> >> $WORK/fns.sh from run.sh (heredoc-aware)
    python3 - "$RUN_SH" "$1" >>"$WORK/fns.sh" <<'PYEOF'
import re, sys
lines = open(sys.argv[1]).read().splitlines()
fn = sys.argv[2]
started = False
heredoc = None
for line in lines:
    if not started:
        if re.match(r"^" + re.escape(fn) + r"\(\)", line):
            started = True
        else:
            continue
    print(line)
    if heredoc:
        if line.strip() == heredoc:
            heredoc = None
        continue
    m = re.search(r"<<-?\s*'?([A-Za-z_][A-Za-z0-9_]*)'?\b", line)
    if m and "<<" in line:
        heredoc = m.group(1)
        continue
    if line == "}":
        break
PYEOF
}

# ---------------------------------------------------------------- F8/F13/F22 pure helpers
extract select_slow200_target
extract metric_val
extract paths_overlap
. "$WORK/fns.sh"

out="$(select_slow200_target orderer4)"
[ "$out" != "orderer4 orderer4" ] && out2="$(printf '%s' "$out" | awk '{print $1}')" && [ "$out2" != "orderer4" ] \
    && pass "F8 slow200 leader=orderer4 selects follower ($out)" || fail "F8 slow200 follower when leader=orderer4 got: $out"
out="$(select_slow200_target orderer1)"
[ "$out" = "orderer4 orderer1" ] && pass "F8 slow200 leader=orderer1 selects orderer4/ref orderer1" || fail "F8 slow200 leader=orderer1 got: $out"

MIXED='ledger_blockchain_height{channel="alpha"} 99
ledger_blockchain_height{channel="warehouse"} 42
consensus_etcdraft_is_leader{channel="alpha"} 1
consensus_etcdraft_is_leader{channel="warehouse"} 0'
v="$(metric_val "$MIXED" ledger_blockchain_height)"
[ "$v" = "42" ] && pass "F13 metric_val picks warehouse height over alpha-first" || fail "F13 height got=$v want 42"
v="$(metric_val "$MIXED" consensus_etcdraft_is_leader)"
[ "$v" = "0" ] && pass "F13 metric_val picks warehouse is_leader over alpha-first" || fail "F13 is_leader got=$v want 0"

paths_overlap "$WORK/in" "$WORK/check-trace-1" && fail "F22 disjoint paths flagged overlap" || pass "F22 disjoint staging ok"
paths_overlap "$WORK/check-trace/trace" "$WORK/check-trace" && pass "F22 nested trace-under-staging detected" || fail "F22 nested overlap not detected"
paths_overlap "$WORK/a" "$WORK/a" && pass "F22 identical paths detected" || fail "F22 identical not detected"

# ---------------------------------------------------------------- F16 archive abort
: >"$WORK/out/trace-start.json"; : >"$WORK/out/raw-events.jsonl"
: >"$WORK/out/attempts"   # regular file blocks archive dir creation
rm -f "$WORK/fns2.sh"
sed -n '/^archive_stale_evidence()/,/^}/p' "$RUN_SH" >"$WORK/fns2.sh"
OUT_DIR="$WORK/out"
log() { :; }
. "$WORK/fns2.sh"
if archive_stale_evidence 2>/dev/null; then
    fail "F16 blocked archive must return nonzero"
else
    pass "F16 blocked archive returns nonzero"
fi
[ -e "$WORK/out/trace-start.json" ] && pass "F16 stale marker preserved on archive failure (not silently consumed)" || fail "F16 marker lost"
rm -f "$WORK/out/attempts"
archive_stale_evidence 2>/dev/null && [ ! -e "$WORK/out/trace-start.json" ] && pass "F16 archive succeeds when attempts/ is a directory" || fail "F16 archive success path broken"

# ---------------------------------------------------------------- F21 wait_kill1_helper pre-marker cancel
OUT_DIR="$WORK/out2"; mkdir -p "$OUT_DIR"
extract stop_pid_bounded
extract wait_kill1_helper
extract fail_stage
rm -f "$WORK/fns.sh"; extract stop_pid_bounded; extract fail_stage; extract wait_kill1_helper
. "$WORK/fns.sh"
STAGE_STATUS="ok"; STAGE_REASON=""; MEASURE_OK=1; KILL1_PID=""
sleep 30 & KILL1_PID=$!
t0=$(date +%s)
wait_kill1_helper
t1=$(date +%s)
if [ $((t1 - t0)) -lt 10 ] && ! kill -0 "$KILL1_PID" 2>/dev/null; then
    pass "F21 pre-marker kill waiter cancelled immediately ($((t1 - t0))s)"
else
    fail "F21 pre-marker cancel slow or pid alive"
fi
kill "$KILL1_PID" 2>/dev/null || true

# ---------------------------------------------------------------- F15 stop_collector early exit
rm -f "$WORK/fns.sh"; extract stop_pid_bounded; extract stop_collector
. "$WORK/fns.sh"
bash -c 'exit 3' & COLLECTOR_PID=$!
sleep 0.3
stop_collector
if [ "$COLLECTOR_EARLY_EXIT" = "1" ] && [ "$COLLECTOR_RC" = "3" ]; then
    pass "F15 premature collector exit detected (rc=3)"
else
    fail "F15 early exit not detected early=$COLLECTOR_EARLY_EXIT rc=$COLLECTOR_RC"
fi

# ---------------------------------------------------------------- F19 validate-input cadence
TRACE_FIX="$WORK/trace"
if [ -d /tmp/sem123/trace ]; then cp -r /tmp/sem123/trace "$TRACE_FIX"; else
    (cd "$FABRIC_DIR/.." && go run ./cmd/tracegen --preset smoke --out "$TRACE_FIX") >/dev/null 2>&1
fi
if python3 "$RUNNER_DIR/validate-input.py" "$TRACE_FIX" smoke "$WORK/iv.json" 2>/dev/null; then
    pass "F19 canonical smoke trace validates"
else
    fail "F19 canonical smoke trace rejected"
fi
python3 - "$TRACE_FIX/trace.jsonl" <<'PY'
import json, sys
rows=[json.loads(l) for l in open(sys.argv[1])]
for r in rows: r["scheduled_offset_ms"]=0
open(sys.argv[1],"w").write("\n".join(json.dumps(r) for r in rows)+"\n")
PY
rm -f "$TRACE_FIX/trace.sha256" "$TRACE_FIX/warmup.sha256"
if python3 "$RUNNER_DIR/validate-input.py" "$TRACE_FIX" smoke "$WORK/iv2.json" 2>/dev/null; then
    fail "F19 all-zero offsets must be rejected"
else
    pass "F19 all-zero offset burst rejected despite self-consistent bytes"
fi

# ---------------------------------------------------------------- F2 kill1-gate fixtures
gate_case() { # gate_case <name> <duration> <expect_rc> ; uses $WORK/gate/*
    local name="$1" dur="$2" want="$3"
    python3 "$RUNNER_DIR/kill1-gate.py" "$WORK/gate/fault.json" "$WORK/gate/raw.jsonl" "$WORK/gate/metrics.csv" "$dur" >"$WORK/gate/log" 2>&1
    local rc=$?
    if [ "$rc" = "$want" ]; then pass "$name"; else fail "$name rc=$rc want=$want log=$(cat "$WORK/gate/log")"; fi
}
mk_gate() { # mk_gate <scenario>
    rm -rf "$WORK/gate"; mkdir -p "$WORK/gate"
    python3 - "$WORK/gate" "$1" <<'PY'
import csv, json, sys, os
d, scen = sys.argv[1], sys.argv[2]
T0=1000000
fault={"fault_type":"kill1","target_node":"orderer2","target_role":"orderer-leader",
 "signal_ts_ms":T0,"actual_stop_ts_ms":T0+1000,"observed_loss_ts_ms":T0+1200,
 "actual_start_ts_ms":T0+61000,"resync_ts_ms":T0+62000,"overlap_tx_count":None}
if scen=="smoke":
    fault["actual_stop_ts_ms"]=T0+1000; fault["actual_start_ts_ms"]=T0+7100; fault["resync_ts_ms"]=T0+7200
json.dump(fault, open(os.path.join(d,"fault.json"),"w"), indent=2)
raw=[{"action_id":"a1","submit_ts_ms":T0+2000},{"action_id":"a2","submit_ts_ms":T0+3000}]
open(os.path.join(d,"raw.jsonl"),"w").write("\n".join(json.dumps(r) for r in raw)+"\n")
rows=[]
def add(ts,node,h,health,leader):
    rows.append({"ts_ms":ts,"node_id":node,"role":"orderer","height":h,"connected_weight_pct":"","health_ok":health,"peers":"","polls_total":"","accepted_blocks_total":"","cpu_pct":"","mem_mb":"","leader_id":leader})
if scen=="full-blocked":
    # survivors stuck at old leader height through outage; progress+leader change only after restart
    for ts,h,leader in [(T0,10,"orderer2"),(T0+30000,10,"orderer2"),(T0+60500,10,"orderer2"),(T0+61500,10,""),(T0+63000,11,"orderer1"),(T0+65000,11,"orderer1")]:
        for node in ("orderer1","orderer3","orderer4"):
            add(ts,node,h,"true",leader)
        add(ts,"orderer2",10,"false" if ts>T0 else "true",leader)
elif scen=="full-genuine":
    for ts,h,leader in [(T0,10,"orderer2"),(T0+30000,12,"orderer1"),(T0+60500,14,"orderer1"),(T0+63000,15,"orderer1")]:
        for node in ("orderer1","orderer3","orderer4"):
            add(ts,node,h,"true",leader)
        add(ts,"orderer2",10,"false" if ts>T0 else "true",leader)
elif scen=="smoke":
    for ts,h,leader in [(T0,10,"orderer2"),(T0+3000,10,"orderer2"),(T0+6500,10,""),(T0+8000,12,"orderer3"),(T0+15000,13,"orderer3")]:
        for node in ("orderer1","orderer3","orderer4"):
            add(ts,node,h,"true",leader)
        add(ts,"orderer2",10,"false" if T0<ts<=T0+7100 else "true",leader)
with open(os.path.join(d,"metrics.csv"),"w",newline="") as f:
    w=csv.DictWriter(f, fieldnames=list(rows[0].keys())); w.writeheader(); w.writerows(rows)
PY
}
mk_gate full-blocked; gate_case "F2 full 60s blocked-until-restart rejected" 60 1
mk_gate full-genuine; gate_case "F2 full 60s genuine during-outage progress accepted" 60 0
check "F2 full-genuine records during_outage=true" python3 -c 'import json,sys; f=json.load(open(sys.argv[1])); assert f["leader_change_during_outage"] is True and f["leader_change_observed"] is True' "$WORK/gate/fault.json"
mk_gate smoke; gate_case "F2 smoke 6s post-restart leader change accepted as observed" 6 0
check "F2 smoke distinguishes during=false observed=true" python3 -c 'import json,sys; f=json.load(open(sys.argv[1])); assert f["leader_change_during_outage"] is False and f["leader_change_observed"] is True' "$WORK/gate/fault.json"

# ---------------------------------------------------------------- F15 series verify
python3 - "$WORK/series.csv" <<'PY'
import csv, sys
rows=[]
for node in ("orderer1","orderer2","orderer3","orderer4","peer1","peer2","peer3","peer4"):
    role="orderer" if node.startswith("orderer") else "peer"
    for ts in (1000, 11000, 21000):
        rows.append({"ts_ms":ts,"node_id":node,"role":role,"height":5,"connected_weight_pct":"","health_ok":"true","peers":"","polls_total":"","accepted_blocks_total":"","cpu_pct":"","mem_mb":"","leader_id":"orderer1"})
with open(sys.argv[1],"w",newline="") as f:
    w=csv.DictWriter(f, fieldnames=list(rows[0].keys())); w.writeheader(); w.writerows(rows)
PY
python3 "$RUNNER_DIR/verify-metrics.py" "$WORK/series.csv" 1000 20000 >/dev/null 2>&1 \
    && pass "F15 complete 8-node series accepted" || fail "F15 complete series rejected"
head -n 5 "$WORK/series.csv" > "$WORK/series-sparse.csv"
python3 "$RUNNER_DIR/verify-metrics.py" "$WORK/series-sparse.csv" 1000 20000 >/dev/null 2>&1 \
    && fail "F15 sparse series must be rejected" || pass "F15 sparse series rejected"

# ---------------------------------------------------------------- F18 netem fault.json
rm -f "$WORK/fns.sh"; extract write_netem_fault_json
. "$WORK/fns.sh"
OUT_DIR="$WORK/out3"; mkdir -p "$OUT_DIR"
NETEM_JSON="$OUT_DIR/netem.json"; MODE="slow200"; SLOW200_TARGET="orderer3"
printf '{"netem_rtt_before_ms":1,"netem_rtt_during_ms":201,"netem_rtt_after_ms":2}' > "$NETEM_JSON"
write_netem_fault_json
check "F18 netem fault.json carries RTT triple + selected target" python3 -c 'import json,sys; f=json.load(open(sys.argv[1])); assert f["netem_rtt_before_ms"]==1 and f["netem_rtt_during_ms"]==201 and f["netem_rtt_after_ms"]==2 and f["target_node"]=="orderer3"' "$OUT_DIR/fault.json"

# ---------------------------------------------------------------- F5 classify precedence
rm -f "$WORK/fns.sh"; extract fail_stage; extract classify_measurement_rows
. "$WORK/fns.sh"
OUT_DIR="$WORK/out4"; mkdir -p "$OUT_DIR"; PRESET="smoke"
python3 - "$OUT_DIR/raw-events.jsonl" <<'PY'
import json, sys
rows=[{"action_id":f"a{i}","status":"applied"} for i in range(79)]+[{"action_id":"a79","status":"invalid_mvcc"}]
open(sys.argv[1],"w").write("\n".join(json.dumps(r) for r in rows)+"\n")
PY
STAGE_STATUS="ok"; STAGE_REASON=""; MEASURE_OK=1
classify_measurement_rows >/dev/null 2>&1
TEARDOWN_OK=0
fail_stage "failed_teardown" "teardown_or_verify_clean_failed"
if [ "$STAGE_STATUS" = "failed_measurement" ] && [ "$TEARDOWN_OK" = "0" ]; then
    pass "F5 measurement failure outranks teardown (teardown_ok=false preserved)"
else
    fail "F5 precedence stage=$STAGE_STATUS teardown_ok=$TEARDOWN_OK"
fi
python3 - "$OUT_DIR/raw-events.jsonl" <<'PY'
import json, sys
rows=[{"action_id":f"a{i}","status":"applied"} for i in range(80)]
open(sys.argv[1],"w").write("\n".join(json.dumps(r) for r in rows)+"\n")
PY
STAGE_STATUS="ok"; STAGE_REASON=""; MEASURE_OK=1
classify_measurement_rows >/dev/null 2>&1
fail_stage "failed_teardown" "teardown_or_verify_clean_failed"
[ "$STAGE_STATUS" = "failed_teardown" ] && pass "F5 cleanup-only failure after valid measure stays failed_teardown (retryable)" || fail "F5 cleanup-only stage=$STAGE_STATUS"

# ---------------------------------------------------------------- F17 runreport failure leaves agreeing manifest
rm -f "$WORK/fns.sh"; extract fail_stage; extract finalize_manifest; extract emit_runreport
. "$WORK/fns.sh"
OUT_DIR="$WORK/out5"; mkdir -p "$OUT_DIR"
PROFILE="raft"; MODE="baseline"; PRESET="smoke"; REPEAT=1
TRACE_DIR="$WORK/out5-trace"; mkdir -p "$TRACE_DIR"
RUNREPORT_BIN="/bin/false"; SEMINAR_DIR="/nonexistent-seminar"
RUNTIME_DIR="$WORK/out5-rt"; mkdir -p "$RUNTIME_DIR/bin"
PLATFORM_META_SRC="$OUT_DIR/platform_meta.json"; printf '{}' > "$PLATFORM_META_SRC"
NETEM_JSON="$OUT_DIR/netem.json"; PROJECT="p1"
cp "$OUT_DIR/raw-events.jsonl" "$OUT_DIR/raw-events.jsonl" 2>/dev/null || true
python3 - "$OUT_DIR/raw-events.jsonl" <<'PY'
import json, sys
rows=[{"action_id":f"a{i}","status":"applied","submit_ts_ms":1000+i} for i in range(3)]
open(sys.argv[1],"w").write("\n".join(json.dumps(r) for r in rows)+"\n")
PY
: >"$OUT_DIR/node-metrics.csv"; : >"$TRACE_DIR/trace.jsonl"
STAGE_STATUS="failed_teardown"; STAGE_REASON="teardown_or_verify_clean_failed"; TEARDOWN_OK=0; MEASURE_OK=1
FAULTOFFSET=""; FAULT_OFFSET=6; FAULT_DURATION=6
finalize_manifest
emit_runreport >/dev/null 2>&1
mstage="$(jq -r .stage_status "$OUT_DIR/manifest.json")"
applied="$(jq -r .applied "$OUT_DIR/run-summary.json")"
if [ "$mstage" = "failed_measurement" ] && [ "$applied" = "3" ]; then
    pass "F17 runreport failure: manifest=failed_measurement, counts from raw (applied=3, no synthetic zeros)"
else
    fail "F17 manifest=$mstage applied=$applied"
fi

# ---------------------------------------------------------------- signal handling (F20)
rm -f "$WORK/fns.sh"; extract on_signal; extract stop_pid_bounded
. "$WORK/fns.sh"
teardown() { :; }
finalize_manifest() { :; }
emit_runreport() { :; }
log() { :; }
SIGNAL_CLEANUP_DONE=0; OUT_DIR="$WORK/out"; STAGE_STATUS="ok"; STAGE_REASON=""
setsid sleep 30 & FOREGROUND_PID=$!
sleep 0.2
( on_signal ); src=$?
if [ "$src" = "143" ] && ! kill -0 "$FOREGROUND_PID" 2>/dev/null; then
    pass "F20 signal handler kills foreground group, bounded cleanup, exit 143"
else
    fail "F20 signal rc=$src fg_alive=$(kill -0 "$FOREGROUND_PID" 2>/dev/null && echo yes || echo no)"
fi
kill -9 "$FOREGROUND_PID" 2>/dev/null || true

# ---------------------------------------------------------------- PATH shims (docker/curl)
SHIM_BIN="$WORK/shimbin"; mkdir -p "$SHIM_BIN"
cat >"$SHIM_BIN/docker" <<'SHIM'
#!/usr/bin/env bash
svc_of() { local n="$1"; n="${n#*-}"; n="${n%-1}"; printf '%s' "$n"; }
case "${1:-}" in
  inspect)
    [ -e "$FAKE_STATE/inspect_fail" ] && exit 1
    fmt=""; cont=""
    while [ $# -gt 0 ]; do case "$1" in -f) fmt="$2"; shift 2;; *) cont="$1"; shift;; esac; done
    svc="$(svc_of "$cont")"
    case "$fmt" in *State.Running*) cat "$FAKE_STATE/running.$svc" 2>/dev/null || echo false ;;
      *seminar.project*) cat "$FAKE_STATE/project.$svc" 2>/dev/null || printf 'proj' ;;
      *seminar.bench*) cat "$FAKE_STATE/bench.$svc" 2>/dev/null || printf 'true' ;;
      *IPAddress*) echo 10.0.0.9 ;;
      *) cat "$FAKE_STATE/running.$svc" 2>/dev/null || echo false ;; esac ;;
  kill)
    echo "kill $*" >>"$FAKE_STATE/calls.log"
    rc=0; [ -f "$FAKE_STATE/kill_rc" ] && rc="$(cat "$FAKE_STATE/kill_rc")"
    [ "$rc" != "0" ] && exit "$rc"
    for a in "$@"; do case "$a" in -s|SIGKILL) ;; *) svc="$(svc_of "$a")"; echo false >"$FAKE_STATE/running.$svc";; esac; done
    echo killed ;;
  start)
    for a in "$@"; do case "$a" in start) ;; *) svc="$(svc_of "$a")"; echo true >"$FAKE_STATE/running.$svc";; esac; done
    echo started ;;
  port)
    cont="$2"
    svc="$(svc_of "$cont")"
    if [ "$(cat "$FAKE_STATE/running.$svc" 2>/dev/null || echo true)" != "true" ]; then exit 0; fi
    case "$cont" in
      *orderer1*) echo 127.0.0.1:19001;; *orderer2*) echo 127.0.0.1:19002;;
      *orderer3*) echo 127.0.0.1:19003;; *orderer4*) echo 127.0.0.1:19004;;
      *orderer5*) echo 127.0.0.1:19005;; *orderer6*) echo 127.0.0.1:19006;;
      *orderer7*) echo 127.0.0.1:19007;;
      *org1*) echo 127.0.0.1:19101;; *org2*) echo 127.0.0.1:19102;;
      *org3*) echo 127.0.0.1:19103;; *org4*) echo 127.0.0.1:19104;;
      *) echo 127.0.0.1:19001;; esac ;;
  stats)
    if [ -n "${FAKE_STATS_FILE:-}" ]; then cat "$FAKE_STATS_FILE"; fi ;;
  exec) exit 0 ;;
  logs) echo "fake logs" ;;
  ps) exit 0 ;;
  rm) exit 0 ;;
  *) exit 0 ;;
esac
SHIM
cat >"$SHIM_BIN/curl" <<'SHIM'
#!/usr/bin/env bash
[ -n "${CURL_DELAY:-}" ] && sleep "$CURL_DELAY"
url=""
for a in "$@"; do case "$a" in http://*) url="$a";; esac; done
port="$(printf '%s' "$url" | sed -n 's|.*127.0.0.1:\([0-9]*\)/.*|\1|p')"
node=""
case "$port" in
  19001) node=orderer1;; 19002) node=orderer2;; 19003) node=orderer3;; 19004) node=orderer4;;
  19005) node=orderer5;; 19006) node=orderer6;; 19007) node=orderer7;;
  19101) node=peer0-org1;; 19102) node=peer0-org2;; 19103) node=peer0-org3;; 19104) node=peer0-org4;;
  *) exit 7;;
esac
{ [ "$(cat "$FAKE_STATE/running.$node" 2>/dev/null || echo true)" = "true" ] || [ -e "$FAKE_STATE/stale_curl_ok" ]; } || exit 7
h="$(cat "$FAKE_STATE/height.$node" 2>/dev/null || echo 10)"
il="$(cat "$FAKE_STATE/isleader.$node" 2>/dev/null || echo 0)"
ila="$(cat "$FAKE_STATE/isleader_alpha.$node" 2>/dev/null || echo 0)"
case "$url" in *healthz*) printf '{"status":"OK"}' ;;
  *) printf 'ledger_blockchain_height{channel="alpha"} 999\n'
     printf 'ledger_blockchain_height{channel="warehouse"} %s\n' "$h"
     printf 'consensus_etcdraft_is_leader{channel="alpha"} %s\n' "$ila"
     printf 'consensus_etcdraft_is_leader{channel="warehouse"} %s\n' "$il"
     printf 'consensus_BFT_is_leader{channel="warehouse"} %s\n' "$(cat "$FAKE_STATE/bft_isleader.$node" 2>/dev/null || echo 0)"
     if [ -f "$FAKE_STATE/bft_leader_id.$node" ]; then
       printf 'consensus_BFT_leader_id{channel="warehouse"} %s\n' "$(cat "$FAKE_STATE/bft_leader_id.$node")"
     fi ;;
esac
SHIM
chmod +x "$SHIM_BIN/docker" "$SHIM_BIN/curl"

setup_fake_state() {
    local d="$1"; rm -rf "$d"; mkdir -p "$d"
    : >"$d/calls.log"
    for n in 1 2 3 4 5 6 7; do
        echo true >"$d/running.orderer$n"; echo 10 >"$d/height.orderer$n"
        echo 0 >"$d/isleader.orderer$n"; echo 0 >"$d/isleader_alpha.orderer$n"
        echo 0 >"$d/bft_isleader.orderer$n"
    done
    for n in 1 2 3 4; do
        echo true >"$d/running.peer0-org$n"; echo 10 >"$d/height.peer0-org$n"
        echo 0 >"$d/isleader.peer0-org$n"; echo 0 >"$d/isleader_alpha.peer0-org$n"
    done
    echo 1 >"$d/isleader.orderer2"
    echo 1 >"$d/isleader_alpha.orderer1"
}
setup_fake_runtime() {
    local d="$1" nord="${2:-4}"; mkdir -p "$d"
    python3 - "$d/ports.json" "$nord" <<'PYEOF'
import json, sys
nord = int(sys.argv[2])
data = {"peers": {f"Org{n}": {"host": "127.0.0.1", "port": 17000 + n, "operations_host": "127.0.0.1", "operations_port": 19100 + n} for n in (1, 2, 3, 4)},
        "orderers": {f"orderer{n}": {"host": "127.0.0.1", "port": 18000 + n, "operations_host": "127.0.0.1", "operations_port": 19000 + n, "address": f"orderer{n}.org{n}.example.com:7050"} for n in range(1, nord + 1)}}
json.dump(data, open(sys.argv[1], "w"), indent=2)
PYEOF
}

rm -f "$WORK/fns.sh"
for fn in container_name_for ports_ops_endpoint ops_port_for metric_val fetch_orderer_metrics current_leader orderer_height container_running_state sleep_until_ms write_kill1_fault kill1_leader_cycle now_ms; do extract "$fn"; done

run_cycle_case() {
    local scen="$1"
    local st="$WORK/fake-$scen" rt="$WORK/fake-rt-$scen" od="$WORK/killout-$scen"
    setup_fake_state "$st"; setup_fake_runtime "$rt"; mkdir -p "$od"
    case "$scen" in
        killfail) echo 1 >"$st/kill_rc" ;;
        laghead)
            echo 50 >"$st/height.orderer1"; echo 50 >"$st/height.orderer3"; echo 10 >"$st/height.orderer4" ;;
    esac
    (
        export PATH="$SHIM_BIN:$PATH" FAKE_STATE="$st"
        export PROJECT="proj" RUNTIME_DIR="$rt" OUT_DIR="$od" PROFILE="raft"
        export FAULT_OFFSET=0 FAULT_DURATION=2 RUNNER_TIMEOUT_SEC=60 FABRIC_CHANNEL_ID="warehouse"
        . "$WORK/fns.sh"
        printf '{"trace_start_ts_ms":%s}' "$(date +%s%3N)" >"$OUT_DIR/trace-start.json"
        if [ "$scen" = "laghead" ]; then
            ( for _ in $(seq 1 100); do
                grep -q '"actual_start_ts_ms": [0-9]' "$OUT_DIR/fault.json" 2>/dev/null && break
                sleep 0.2
              done
              sleep 1; echo 50 >"$FAKE_STATE/height.orderer2" ) &
        fi
        timeout 20 bash -c '. "$1"; kill1_leader_cycle' _ "$WORK/fns.sh" >"$od/cycle.log" 2>&1
        echo $? >"$od/rc"
    )
}

setup_fake_state "$WORK/fake-leader"; setup_fake_runtime "$WORK/fake-rt-leader"
(
    export PATH="$SHIM_BIN:$PATH" FAKE_STATE="$WORK/fake-leader" PROJECT="proj" RUNTIME_DIR="$WORK/fake-rt-leader" PROFILE="raft" FABRIC_CHANNEL_ID="warehouse"
    . "$WORK/fns.sh"
    L="$(current_leader || true)"
    [ "$L" = "orderer2" ] && pass "F13 current_leader picks warehouse leader orderer2 (alpha=orderer1 ignored)" || fail "F13 current_leader got=$L want orderer2"
)

run_cycle_case killfail
if [ "$(cat "$WORK/killout-killfail/rc" 2>/dev/null)" != "0" ] \
   && python3 -c 'import json,sys; f=json.load(open(sys.argv[1])); assert f["error"]=="kill_failed" and f["actual_stop_ts_ms"] is None' "$WORK/killout-killfail/fault.json" 2>/dev/null; then
    pass "F6 kill rc=1 fails cycle, fault error=kill_failed, no stop fabricated"
else
    fail "F6 killfail rc=$(cat "$WORK/killout-killfail/rc" 2>/dev/null) fault=$(cat "$WORK/killout-killfail/fault.json" 2>/dev/null)"
fi

run_cycle_case laghead
if [ "$(cat "$WORK/killout-laghead/rc" 2>/dev/null)" = "0" ] \
   && python3 -c 'import json,sys; f=json.load(open(sys.argv[1])); assert f["resync_ts_ms"] is not None and f["target_node"]=="orderer2"' "$WORK/killout-laghead/fault.json" 2>/dev/null; then
    pass "F7 resync certified only after target reaches head height 50"
else
    fail "F7 laghead rc=$(cat "$WORK/killout-laghead/rc" 2>/dev/null) fault=$(cat "$WORK/killout-laghead/fault.json" 2>/dev/null) log=$(cat "$WORK/killout-laghead/cycle.log" 2>/dev/null)"
fi

setup_fake_state "$WORK/fake-collect"
for n in 1 2 3 4; do
    echo $((100 + n)) >"$WORK/fake-collect/height.orderer$n"
    echo $((200 + n)) >"$WORK/fake-collect/height.peer0-org$n"
    echo 0 >"$WORK/fake-collect/isleader.orderer$n"
done
echo 1 >"$WORK/fake-collect/isleader.orderer2"
cat >"$WORK/fake-collect/stats.txt" <<'STATS'
proj-orderer1-1|11%|11MiB|1kB / 2kB
proj-orderer2-1|12%|12MiB|1kB / 2kB
proj-orderer3-1|13%|13MiB|1kB / 2kB
proj-orderer4-1|14%|14MiB|1kB / 2kB
proj-peer0-org1-1|21%|21MiB|1kB / 2kB
proj-peer0-org2-1|22%|22MiB|1kB / 2kB
proj-peer0-org3-1|23%|23MiB|1kB / 2kB
proj-peer0-org4-1|24%|24MiB|2kB / 3kB
STATS
setup_fake_runtime "$WORK/fake-rt-collect"
CSTART="$(date +%s%3N)"
PATH="$SHIM_BIN:$PATH" FAKE_STATE="$WORK/fake-collect" FAKE_STATS_FILE="$WORK/fake-collect/stats.txt" CURL_DELAY=1 \
    COLLECT_MAX_SECONDS=2 COLLECT_INTERVAL_SEC=1 COLLECT_STATS_TIMEOUT_SEC=5 \
    timeout 30 bash "$COLLECT" "$WORK/collect.csv" proj "$WORK/fake-rt-collect" >/dev/null 2>&1
CEND="$(date +%s%3N)"
python3 - "$WORK/collect.csv" "$CSTART" "$CEND" <<'PYEOF' && pass "F10/F13/F14 collector attribution, channel height, leader, observation ts" || fail "F10/F13/F14 collector assertions failed"
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
cstart, cend = int(sys.argv[2]), int(sys.argv[3])
by = {r["node_id"]: r for r in rows}
assert by["peer4"]["cpu_pct"] == "24" and by["peer4"]["mem_mb"] == "24", by["peer4"]
assert by["orderer1"]["cpu_pct"] == "11" and by["peer1"]["cpu_pct"] == "21", (by["orderer1"], by["peer1"])
assert by["orderer2"]["height"] == "102", by["orderer2"]
assert by["peer3"]["height"] == "203", by["peer3"]
assert by["orderer1"]["leader_id"] == "orderer2", by["orderer1"]
assert by["peer4"]["net_rx_bytes"] == "2000" and by["peer4"]["net_tx_bytes"] == "3000", by["peer4"]
assert by["orderer1"]["net_rx_bytes"] == "1000" and by["orderer1"]["net_tx_bytes"] == "2000", by["orderer1"]
hdr = open(sys.argv[1]).readline().strip().split(",")
assert len(hdr) == 14 and hdr[-2:] == ["net_rx_bytes", "net_tx_bytes"], hdr
first_ts = min(int(r["ts_ms"]) for r in rows)
assert first_ts >= cstart + 900, "first obs ts %d backdated (start %d)" % (first_ts, cstart)
assert cend - cstart < 15000, "collector run took %dms (serial fetches?)" % (cend - cstart)
PYEOF


# ---------------------------------------------------------------- archive abort preserves evidence bytes (lead gap)
OUTD="$WORK/blocked-out"; mkdir -p "$OUTD"
printf '{"trace_start_ts_ms":111}\n' >"$OUTD/trace-start.json"
printf '{"stage_status":"failed_measurement","keep":1}\n' >"$OUTD/manifest.json"
printf '{"valid":false,"applied":79}\n' >"$OUTD/run-summary.json"
printf '{"action_id":"old"}\n' >"$OUTD/raw-events.jsonl"
: >"$OUTD/attempts"
( cd "$OUTD" && sha256sum trace-start.json manifest.json run-summary.json raw-events.jsonl ) >"$WORK/blocked-before.sums"
find "$OUTD" -maxdepth 1 -type f -printf '%f\n' | sort >"$WORK/blocked-before.list"
SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_PROJECT="proj-blockedtest" timeout 30 bash "$RUN_SH" raft baseline "$TRACE_FIX" "$OUTD" --preset smoke >"$WORK/blocked.log" 2>&1
brc=$?
( cd "$OUTD" && sha256sum -c "$WORK/blocked-before.sums" >/dev/null 2>&1 ) && bsums=ok || bsums=bad
find "$OUTD" -maxdepth 1 -type f -printf '%f\n' | sort >"$WORK/blocked-after.list"
if [ "$brc" = "1" ] && [ "$bsums" = "ok" ] && cmp -s "$WORK/blocked-before.list" "$WORK/blocked-after.list"; then
    pass "archive-blocked wrapper aborts rc=1 without writing output (old evidence byte-identical, no new files)"
else
    fail "archive-blocked wrapper rc=$brc sums=$bsums list_diff=$(diff "$WORK/blocked-before.list" "$WORK/blocked-after.list" 2>/dev/null)"
fi

# Overlap gate: out_dir inside trace_dir rejected before lease/archive/writes
OVTRACE="$WORK/ovtrace"; mkdir -p "$OVTRACE"
printf 'sentinel\n' >"$OVTRACE/trace.jsonl"
timeout 30 bash "$RUN_SH" raft baseline "$OVTRACE" "$OVTRACE/out" --preset smoke >"$WORK/overlap.log" 2>&1
ovrc=$?
if [ "$ovrc" = "2" ] && [ ! -e "$OVTRACE/out" ] && [ "$(cat "$OVTRACE/trace.jsonl")" = "sentinel" ]; then
    pass "output/trace overlap rejected rc=2 before any write (out dir never created)"
else
    fail "overlap gate rc=$ovrc out_exists=$([ -e "$OVTRACE/out" ] && echo yes || echo no)"
fi

# Native alias extraction for netem (ports.json orderer address host part)
rm -f "$WORK/fns.sh"; extract node_alias
. "$WORK/fns.sh"
RUNTIME_DIR="$WORK/fake-rt-collect"
al="$(node_alias orderer3)"
[ "$al" = "orderer3.org3.example.com" ] || al="$(node_alias orderer3)"
# fixture ports.json uses no address field -> empty is acceptable there; write a native-shaped one:
python3 - "$WORK/native-ports.json" <<'PYEOF'
import json, sys
json.dump({"orderers": {f"orderer{n}": {"address": f"orderer{n}.org{n}.example.com:7050", "operations_host": "127.0.0.1", "operations_port": 19000 + n} for n in (1, 2, 3, 4)}}, open(sys.argv[1], "w"))
PYEOF
mkdir -p "$WORK/fake-rt-native"; cp "$WORK/native-ports.json" "$WORK/fake-rt-native/ports.json"
RUNTIME_DIR="$WORK/fake-rt-native"
al="$(node_alias orderer3)"
[ "$al" = "orderer3.org3.example.com" ] && pass "node_alias extracts orderer3.org3.example.com from ports.json address" || fail "node_alias got=$al"


# ---------------------------------------------------------------- #141 CLI traps + lease re-exec argv
REEXEC_DIR="$WORK/reexec"; mkdir -p "$REEXEC_DIR/fabric" "$REEXEC_DIR/scripts" "$REEXEC_DIR/trace" "$REEXEC_DIR/out"
cp "$RUN_SH" "$REEXEC_DIR/fabric/run.sh"
cat >"$REEXEC_DIR/scripts/docker-lease.sh" <<'SHIM2'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$REEXEC_LOG"
exit 0
SHIM2
chmod +x "$REEXEC_DIR/scripts/docker-lease.sh"
REEXEC_LOG="$WORK/reexec.log" bash "$REEXEC_DIR/fabric/run.sh" smartbft baseline "$REEXEC_DIR/trace" "$REEXEC_DIR/out" \
    --preset mech90 --orderers 7 --batch-timeout 200ms --fault-offset-sec 30 --fault-duration-sec 30 >/dev/null 2>&1
if grep -q -- "--orderers 7" "$WORK/reexec.log" 2>/dev/null && grep -q -- "--batch-timeout 200ms" "$WORK/reexec.log" \
   && grep -q -- "--preset mech90" "$WORK/reexec.log"; then
    pass "#141 lease re-exec argv carries --orderers 7 --batch-timeout 200ms --preset mech90 ($(cat "$WORK/reexec.log" 2>/dev/null))"
else
    fail "#141 lease re-exec argv missing flags: $(cat "$WORK/reexec.log" 2>/dev/null)"
fi
# F7: mech90 KILL defaults exercised with BOTH fault flags omitted:
# the captured re-exec argv must carry the preset defaults 30+30.
: >"$WORK/reexec.log"
REEXEC_LOG="$WORK/reexec.log" timeout 10 bash "$REEXEC_DIR/fabric/run.sh" raft kill2 "$REEXEC_DIR/trace" "$REEXEC_DIR/out" \
    --preset mech90 >/dev/null 2>&1
if grep -q -- "--preset mech90" "$WORK/reexec.log" 2>/dev/null && grep -q -- "kill2" "$WORK/reexec.log" \
   && grep -q -- "--fault-offset-sec 30" "$WORK/reexec.log" && grep -q -- "--fault-duration-sec 30" "$WORK/reexec.log"; then
    pass "#141-fix mech90 kill2 default fault timing in re-exec argv (--fault-offset-sec 30 --fault-duration-sec 30) ($(cat "$WORK/reexec.log" 2>/dev/null))"
else
    fail "#141-fix mech90 kill2 defaults missing from re-exec argv: $(cat "$WORK/reexec.log" 2>/dev/null)"
fi
timeout 10 bash "$RUN_SH" raft kill2 "$WORK/tp-trace" "$WORK/tp-out" --preset smoke --orderers 7 --batch-timeout 200ms >/dev/null 2>&1
[ "$?" = "2" ] && pass "#141 trap kill2 --orderers 7 exits 2 before lease" || fail "#141 trap kill2 --orderers 7 must exit 2"
timeout 10 bash "$RUN_SH" raft baseline "$WORK/tp-trace" "$WORK/tp-out" --preset smoke --batch-timeout bad >/dev/null 2>&1
[ "$?" = "2" ] && pass "#141 trap --batch-timeout bad exits 2 before lease" || fail "#141 trap --batch-timeout bad must exit 2"

# ---------------------------------------------------------------- #141 mech90 validate + manifest/classify
MECH_TRACE="$WORK/mech90trace"
(cd "$FABRIC_DIR/.." && go run ./cmd/tracegen --preset mech90 --out "$MECH_TRACE") >/dev/null 2>&1
if python3 "$RUNNER_DIR/validate-input.py" "$MECH_TRACE" mech90 "$WORK/mech90-iv.json" 2>/dev/null \
   && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["timed_count"]==360 and d["warmup_count"]==540 and d["preset"]=="mech90"' "$WORK/mech90-iv.json"; then
    pass "#141 validate-input mech90 (360/540) accepted"
else
    fail "#141 validate-input mech90 rejected"
fi
rm -f "$WORK/fns.sh"; extract fail_stage; extract classify_measurement_rows; extract finalize_manifest
. "$WORK/fns.sh"
OUT_DIR="$WORK/mech-out"; mkdir -p "$OUT_DIR"; TRACE_DIR="$MECH_TRACE"
PROFILE="smartbft"; MODE="kill2"; PRESET="mech90"; REPEAT=1; ORDERERS=4; BATCH_TIMEOUT="200ms"
PLATFORM_META_SRC="$OUT_DIR/platform_meta.json"
printf '{"orderer_count":"4","peer_count":"4","batch_timeout":"200ms"}\n' >"$PLATFORM_META_SRC"
NETEM_JSON="$OUT_DIR/netem.json"; PROJECT="p-mech"
python3 - "$OUT_DIR/raw-events.jsonl" <<'PYEOF'
import json, sys
rows=[{"action_id":f"a{i}","status":"applied" if i<300 else "timeout"} for i in range(360)]
open(sys.argv[1],"w").write("\n".join(json.dumps(r) for r in rows)+"\n")
PYEOF
STAGE_STATUS="ok"; STAGE_REASON=""; MEASURE_OK=1; TEARDOWN_OK=1
classify_measurement_rows >/dev/null 2>&1
[ "$MEASURE_OK" = "1" ] && pass "#141 classify mech90 kill2: 360 rows count-only (applied<360 tolerated)" || fail "#141 classify mech90 kill2 rejected valid count"
MODE="baseline"; MEASURE_OK=1; STAGE_STATUS="ok"
classify_measurement_rows >/dev/null 2>&1
[ "$MEASURE_OK" = "0" ] && pass "#141 classify mech90 baseline: applied<360 still rejected" || fail "#141 classify mech90 baseline must reject"
MODE="kill2"; STAGE_STATUS="ok"; STAGE_REASON=""; MEASURE_OK=1
python3 - "$OUT_DIR/fault.json" <<'PYEOF'
import json, sys, time
now=int(time.time()*1000)
fault={"fault_type":"kill2","target_node":"proj-orderer1-1","target_role":"orderer-quorum",
 "signal_ts_ms":now,"actual_stop_ts_ms":now+1000,"observed_loss_ts_ms":now+1100,
 "actual_start_ts_ms":now+31000,"resync_ts_ms":now+32000,"overlap_tx_count":None,
 "target_nodes":["orderer1","orderer2"],"target_containers":["p-mech-orderer1-1","p-mech-orderer2-1"],
 "restarted_nodes":["orderer1"],"kept_down_nodes":["orderer2"],"recovery_start_ts_ms":now+31000,
 "kept_down_confirmed":True,"target_errors":{}}
json.dump(fault, open(sys.argv[1],"w"), indent=2)
PYEOF
printf '{}' >"$OUT_DIR/input-validation.json"
finalize_manifest
check "#141 finalize mech90 expected=360 + string platform_meta + kill2 fault" python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["expected_timed_actions"]==360, m; assert m["platform_meta"]["orderer_count"]=="4" and m["platform_meta"]["batch_timeout"]=="200ms" and m["platform_meta"]["peer_count"]=="4", m["platform_meta"]; assert m["fault"]["fault_type"]=="kill2" and m["fault"]["restarted_nodes"]==["orderer1"] and m["fault"]["kept_down_nodes"]==["orderer2"] and m["fault"]["kept_down_confirmed"] is True, m["fault"]' "$OUT_DIR/manifest.json"

# ---------------------------------------------------------------- #141 rtt50 N=7 apply/verify/rollback/clear
rm -f "$WORK/fns.sh"
for fn in tc_apply_delay tc_clear_delay rtt50_sidecars apply_rtt50_all clear_rtt50_all; do extract "$fn"; done
TC_BIN="$WORK/tcbin"; TC_STATE="$WORK/tcstate"; mkdir -p "$TC_BIN" "$TC_STATE"
cat >"$TC_BIN/docker" <<'SHIM3'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$TC_LOG"
sc="$2"
case "$*" in
  *"qdisc replace"*) [ -n "${TC_FAIL:-}" ] && case "$sc" in *"$TC_FAIL"*) exit 1;; esac; : >"$TC_STATE/$sc.netem"; exit 0;;
  *"qdisc del"*) rm -f "$TC_STATE/$sc.netem"; exit 0;;
  *"qdisc show"*) if [ -f "$TC_STATE/$sc.netem" ]; then echo "qdisc netem 8001: root delay 25ms"; else echo "qdisc noqueue 0: root"; fi; exit 0;;
  *) exit 0;;
esac
SHIM3
chmod +x "$TC_BIN/docker"
(
    export PATH="$TC_BIN:$PATH" TC_LOG="$WORK/tc.log" TC_STATE="$TC_STATE" TC_FAIL="" PROJECT="proj" ORDERERS=7 NETEM_IFACE="eth0"
    . "$WORK/fns.sh"
    : >"$TC_LOG"
    mapfile -t _scs < <(rtt50_sidecars)
    [ "${#_scs[@]}" = "7" ] && apply_rtt50_all 25 "${_scs[@]}"
) >/dev/null 2>&1
rc_rtt=$?
nrep=$(grep -c "qdisc replace" "$WORK/tc.log" 2>/dev/null || true)
nshow=$(grep -c "qdisc show" "$WORK/tc.log" 2>/dev/null || true)
if [ "$rc_rtt" = "0" ] && [ "$nrep" = "7" ] && [ "$nshow" = "7" ] \
   && grep -q "orderer7-netem" "$WORK/tc.log" && grep -q "orderer5-netem" "$WORK/tc.log"; then
    pass "#141 rtt50 N=7 tc apply+verify on all 7 sidecars"
else
    fail "#141 rtt50 N=7 apply rc=$rc_rtt replace=$nrep show=$nshow log=$(cat "$WORK/tc.log" 2>/dev/null)"
fi
(
    export PATH="$TC_BIN:$PATH" TC_LOG="$WORK/tc.log" TC_STATE="$TC_STATE" TC_FAIL="" PROJECT="proj" ORDERERS=7 NETEM_IFACE="eth0"
    . "$WORK/fns.sh"
    mapfile -t _scs < <(rtt50_sidecars)
    clear_rtt50_all "${_scs[@]}"
) >/dev/null 2>&1
rc_clear=$?
ndel=$(grep -c "qdisc del" "$WORK/tc.log" 2>/dev/null || true)
[ "$rc_clear" = "0" ] && [ "$ndel" = "7" ] && pass "#141 rtt50 N=7 tc clear on all 7 sidecars" || fail "#141 rtt50 clear rc=$rc_clear del=$ndel"
(
    export PATH="$TC_BIN:$PATH" TC_LOG="$WORK/tc.log" TC_STATE="$TC_STATE" TC_FAIL="orderer7" PROJECT="proj" ORDERERS=7 NETEM_IFACE="eth0"
    . "$WORK/fns.sh"
    : >"$TC_LOG"
    mapfile -t _scs < <(rtt50_sidecars)
    apply_rtt50_all 25 "${_scs[@]}"
) >/dev/null 2>&1
rc_rttfail=$?
ndel=$(grep -c "qdisc del" "$WORK/tc.log" 2>/dev/null || true)
if [ "$rc_rttfail" != "0" ] && [ "$ndel" = "7" ]; then
    pass "#141 rtt50 N=7 fail-closed: orderer7 tc failure rolls back all 7"
else
    fail "#141 rtt50 fail-closed rc=$rc_rttfail del=$ndel (want rc!=0 del=7)"
fi

# ---------------------------------------------------------------- #141 kill1 N=7 leader on orderer6 + gate frozen survivor
setup_fake_state "$WORK/fake-n7"; setup_fake_runtime "$WORK/fake-rt-n7" 7
echo 1 >"$WORK/fake-n7/bft_isleader.orderer6"
rm -f "$WORK/fns.sh"
for fn in container_name_for ports_ops_endpoint ops_port_for metric_val fetch_orderer_metrics current_leader orderer_height; do extract "$fn"; done
L7="$(PATH="$SHIM_BIN:$PATH" FAKE_STATE="$WORK/fake-n7" PROJECT="proj" RUNTIME_DIR="$WORK/fake-rt-n7" PROFILE="smartbft" FABRIC_CHANNEL_ID="warehouse" ORDERERS=7 bash -c '. "$1"; current_leader' _ "$WORK/fns.sh" 2>/dev/null)"
[ "$L7" = "orderer6" ] && pass "#141 kill1 N=7 leader discovered on orderer6 (SmartBFT)" || fail "#141 kill1 N=7 leader got=$L7 want orderer6"
mk_kill1_n7() {
    rm -rf "$WORK/gate7"; mkdir -p "$WORK/gate7"
    python3 - "$WORK/gate7" "$1" <<'PYEOF'
import csv, json, sys, os
d, scen = sys.argv[1], sys.argv[2]
T0=1000000
fault={"fault_type":"kill1","target_node":"orderer6","target_role":"orderer-leader",
 "signal_ts_ms":T0,"actual_stop_ts_ms":T0+1000,"observed_loss_ts_ms":T0+1200,
 "actual_start_ts_ms":T0+61000,"resync_ts_ms":T0+62000,"overlap_tx_count":None}
json.dump(fault, open(os.path.join(d,"fault.json"),"w"), indent=2)
raw=[{"action_id":"a1","submit_ts_ms":T0+2000},{"action_id":"a2","submit_ts_ms":T0+3000}]
open(os.path.join(d,"raw.jsonl"),"w").write("\n".join(json.dumps(r) for r in raw)+"\n")
rows=[]
def add(ts,node,h,health,leader):
    rows.append({"ts_ms":ts,"node_id":node,"role":"orderer","height":h,"connected_weight_pct":"","health_ok":health,"peers":"","polls_total":"","accepted_blocks_total":"","cpu_pct":"","mem_mb":"","leader_id":leader,"net_rx_bytes":"1","net_tx_bytes":"2"})
survivors=["orderer1","orderer2","orderer3","orderer4","orderer5","orderer7"]
for ts,leader in [(T0,"orderer6"),(T0+30000,"orderer1"),(T0+60500,"orderer1"),(T0+63000,"orderer1")]:
    for node in survivors:
        if node=="orderer7" and scen=="frozen7":
            h=10 if ts<=T0+60500 else 11
        else:
            h={T0:10,T0+30000:12,T0+60500:14,T0+63000:15}[ts]
        add(ts,node,h,"true",leader)
    add(ts,"orderer6",10,"false" if ts>T0 else "true",leader)
with open(os.path.join(d,"metrics.csv"),"w",newline="") as f:
    w=csv.DictWriter(f, fieldnames=list(rows[0].keys())); w.writeheader(); w.writerows(rows)
PYEOF
}
mk_kill1_n7 frozen7
python3 "$RUNNER_DIR/kill1-gate.py" "$WORK/gate7/fault.json" "$WORK/gate7/raw.jsonl" "$WORK/gate7/metrics.csv" 60 >"$WORK/gate7/log" 2>&1
[ "$?" != "0" ] && pass "#141 kill1-gate N=7 catches frozen survivor orderer7" || fail "#141 kill1-gate N=7 accepted frozen orderer7"
mk_kill1_n7 genuine7
python3 "$RUNNER_DIR/kill1-gate.py" "$WORK/gate7/fault.json" "$WORK/gate7/raw.jsonl" "$WORK/gate7/metrics.csv" 60 >"$WORK/gate7/log" 2>&1
[ "$?" = "0" ] && pass "#141 kill1-gate N=7 genuine all-survivor progress accepted" || fail "#141 kill1-gate N=7 genuine rejected: $(cat "$WORK/gate7/log")"

# ---------------------------------------------------------------- #141 kill2 label refusal + happy delegation + probe + gate
rm -f "$WORK/fns.sh"
for fn in container_name_for ports_ops_endpoint ops_port_for metric_val fetch_orderer_metrics current_leader orderer_height container_running_state sleep_until_ms now_ms kill2_check_labels kill2_quorum_cycle; do extract "$fn"; done
setup_fake_state "$WORK/fake-k2"; setup_fake_runtime "$WORK/fake-rt-k2" 4
echo other-proj >"$WORK/fake-k2/project.orderer1"
mkdir -p "$WORK/k2-out"
(
    export PATH="$SHIM_BIN:$PATH" FAKE_STATE="$WORK/fake-k2" PROJECT="proj" RUNTIME_DIR="$WORK/fake-rt-k2" \
        PROFILE="raft" FABRIC_CHANNEL_ID="warehouse" ORDERERS=4 \
        OUT_DIR="$WORK/k2-out" FAULT_OFFSET=0 FAULT_DURATION=1 RUNNER_TIMEOUT_SEC=60 \
        SEMINAR_DIR="$WORK/fake-sem" SCRIPT_DIR="$FABRIC_DIR"
    . "$WORK/fns.sh"
    printf '{"trace_start_ts_ms":%s}' "$(date +%s%3N)" >"$OUT_DIR/trace-start.json"
    timeout 20 bash -c '. "$1"; kill2_quorum_cycle' _ "$WORK/fns.sh" >"$OUT_DIR/cycle.log" 2>&1
    echo $? >"$OUT_DIR/rc"
)
if [ "$(cat "$WORK/k2-out/rc" 2>/dev/null)" != "0" ] && ! grep -q "^kill " "$WORK/fake-k2/calls.log" \
   && [ ! -e "$WORK/k2-out/fault.json" ] \
   && grep -q "pre-state label check failed" "$WORK/k2-out/cycle.log"; then
    pass "#141 kill2_quorum_cycle refuses foreign seminar.project label (no kill, NO fault.json)"
else
    fail "#141 kill2 label refusal rc=$(cat "$WORK/k2-out/rc" 2>/dev/null) calls=$(cat "$WORK/fake-k2/calls.log" 2>/dev/null) fault_exists=$([ -e "$WORK/k2-out/fault.json" ] && echo yes || echo no) cycle=$(cat "$WORK/k2-out/cycle.log" 2>/dev/null)"
fi
# happy delegation to shared helper via stub netem.sh
mkdir -p "$WORK/fake-sem/scripts"
cat >"$WORK/fake-sem/scripts/netem.sh" <<'SHIM4'
#!/usr/bin/env bash
printf 'argv=%s\n' "$*" >>"$NETEM_STUB_LOG"
printf 'probe_cmd=%s role=%s\n' "$KILL2_RESYNC_PROBE_CMD" "$KILL1_TARGET_ROLE" >>"$NETEM_STUB_LOG"
python3 - "$@" <<'PYEOF'
import json, sys, time
args = sys.argv[1:]
assert args[0] == "kill2-cycle", args
follower_container, leader_container, survivor_container = args[1], args[2], args[3]
out = args[7]
def flag(name):
    return args[args.index(name) + 1]
t1, t2, proj = flag("--target1-id"), flag("--target2-id"), flag("--project")
now = int(time.time() * 1000)
fault = {"fault_type":"kill2","target_node":follower_container,"target_role":"orderer-quorum",
 "signal_ts_ms":now,"actual_stop_ts_ms":now+100,"observed_loss_ts_ms":now+200,
 "actual_start_ts_ms":now+1100,"resync_ts_ms":now+2100,"overlap_tx_count":None,
 "netem_rtt_before_ms":None,"netem_rtt_during_ms":None,"netem_rtt_after_ms":None,
 "target_nodes":[t1,t2],"target_containers":[follower_container,leader_container],
 "restarted_nodes":[t1],"kept_down_nodes":[t2],"recovery_start_ts_ms":now+1100,
 "kept_down_confirmed":True,"target_errors":{}}
json.dump(fault, open(out,"w"), indent=2)
PYEOF
SHIM4
chmod +x "$WORK/fake-sem/scripts/netem.sh"
setup_fake_state "$WORK/fake-k2h"; setup_fake_runtime "$WORK/fake-rt-k2h" 4
mkdir -p "$WORK/k2hout"
(
    export PATH="$SHIM_BIN:$PATH" FAKE_STATE="$WORK/fake-k2h" PROJECT="proj" RUNTIME_DIR="$WORK/fake-rt-k2h" \
        PROFILE="raft" FABRIC_CHANNEL_ID="warehouse" ORDERERS=4 \
        OUT_DIR="$WORK/k2hout" FAULT_OFFSET=0 FAULT_DURATION=1 RUNNER_TIMEOUT_SEC=60 \
        SEMINAR_DIR="$WORK/fake-sem" SCRIPT_DIR="$FABRIC_DIR" NETEM_STUB_LOG="$WORK/netem-stub.log"
    . "$WORK/fns.sh"
    printf '{"trace_start_ts_ms":%s}' "$(date +%s%3N)" >"$OUT_DIR/trace-start.json"
    timeout 20 bash -c '. "$1"; kill2_quorum_cycle' _ "$WORK/fns.sh" >"$OUT_DIR/cycle.log" 2>&1
    echo $? >"$OUT_DIR/rc"
)
if [ "$(cat "$WORK/k2hout/rc" 2>/dev/null)" = "0" ] \
   && grep -q "kill2-cycle proj-orderer1-1 proj-orderer2-1 proj-orderer3-1" "$WORK/netem-stub.log" \
   && grep -q -- "--target1-id orderer1 --target2-id orderer2 --project proj" "$WORK/netem-stub.log" \
   && grep -q "kill2-probe.sh" "$WORK/netem-stub.log"; then
    pass "#141 kill2_quorum_cycle delegates follower=target1 leader=target2 survivor=orderer3 with probe cmd"
else
    fail "#141 kill2 delegation rc=$(cat "$WORK/k2hout/rc" 2>/dev/null) log=$(cat "$WORK/netem-stub.log" 2>/dev/null) cycle=$(cat "$WORK/k2hout/cycle.log" 2>/dev/null)"
fi
# F1: interrupting the kill2 wrapper must reap the SHARED injector too.
# The wrapper execs into netem.sh, so KILL2_PID owns the exact process:
# bounded stop during the outage sleep must prevent the scheduled
# restart marker (harmless stand-in for `docker start`).
mkdir -p "$WORK/int-out" "$WORK/int-sem/scripts"
sed -n '/^stop_pid_bounded()/,/^}/p; /^kill2_quorum_cycle()/,/^}/p' "$RUN_SH" >"$WORK/int-fns.sh"
printf 'touch "%s/started"; sleep 0.8; touch "%s/continued"\n' "$WORK/int-out" "$WORK/int-out" >"$WORK/int-sem/scripts/netem.sh"
(
    export OUT_DIR="$WORK/int-out" SEMINAR_DIR="$WORK/int-sem" SCRIPT_DIR="$FABRIC_DIR" \
        RUNNER_TIMEOUT_SEC=10 FAULT_OFFSET=0 FAULT_DURATION=1 ORDERERS=4 PROJECT=p
    . "$WORK/int-fns.sh"
    current_leader() { echo orderer1; }; sleep_until_ms() { :; }
    container_name_for() { echo "$1"; }; kill2_check_labels() { :; }
    printf '{"trace_start_ts_ms":1}' >"$OUT_DIR/trace-start.json"
    kill2_quorum_cycle >"$OUT_DIR/cycle.log" 2>&1 & KILL2_PID=$!
    for _ in $(seq 1 100); do [ -e "$OUT_DIR/started" ] && break; sleep .03; done
    if [ -e "$OUT_DIR/started" ]; then stop_pid_bounded "$KILL2_PID" 1; fi
    sleep 1
    if [ -e "$OUT_DIR/started" ] && [ ! -e "$OUT_DIR/continued" ] && ! kill -0 "$KILL2_PID" 2>/dev/null; then
        echo ok >"$OUT_DIR/verdict"
    fi
)
if [ "$(cat "$WORK/int-out/verdict" 2>/dev/null)" = "ok" ] \
   && grep -q "selected leader=orderer1 follower=orderer2" "$WORK/int-out/cycle.log" 2>/dev/null \
   && ! grep -q "quorum lost" "$WORK/int-out/cycle.log" 2>/dev/null; then
    pass "#141-fix interrupted kill2 reaps exec'd injector (no restart marker, intent-only log)"
else
    fail "#141-fix interrupted kill2 left injector running verdict=$(cat "$WORK/int-out/verdict" 2>/dev/null) continued=$([ -e "$WORK/int-out/continued" ] && echo yes || echo no) cycle=$(cat "$WORK/int-out/cycle.log" 2>/dev/null)"
fi
# kill2-probe.sh two-phase contract (IDs, fresh docker port resolution)
PROBE_BIN="$WORK/probebin"; mkdir -p "$PROBE_BIN"
cat >"$PROBE_BIN/docker" <<'SHIM5'
#!/usr/bin/env bash
[ "$1" = "port" ] || exit 1
case "$2" in
  *111111*) echo "127.0.0.1:19001" ;;
  *222222*) echo "127.0.0.1:19002" ;;
  *) exit 1 ;;
esac
SHIM5
cat >"$PROBE_BIN/curl" <<'SHIM5'
#!/usr/bin/env bash
url=""
for a in "$@"; do case "$a" in http://*) url="$a";; esac; done
case "$url" in
  *:19001/*) printf 'ledger_blockchain_height{channel="warehouse"} %s\n' "$HEIGHT_TARGET" ;;
  *:19002/*) printf 'ledger_blockchain_height{channel="warehouse"} %s\n' "$HEIGHT_PEER" ;;
  *) exit 7 ;;
esac
SHIM5
chmod +x "$PROBE_BIN/docker" "$PROBE_BIN/curl"
probe_env() { env PATH="$PROBE_BIN:$PATH" KILL2_TARGET_CONTAINER_ID="1111111111111111111111111111111111111111111111111111111111111111" \
    KILL2_PEER_CONTAINER_ID="2222222222222222222222222222222222222222222222222222222222222222222222" \
    KILL2_TARGET_CONTAINER="proj-orderer1-1" KILL2_PEER_CONTAINER="proj-orderer3-1" FABRIC_CHANNEL_ID="warehouse" "$@"; }
pout="$(probe_env HEIGHT_TARGET=100 HEIGHT_PEER=102 KILL2_PROBE_PHASE=before_stop bash "$RUNNER_DIR/kill2-probe.sh" 2>/dev/null)"
[ "$pout" = "100" ] && pass "#141 kill2-probe before_stop prints exactly target height 100" || fail "#141 kill2-probe before_stop got='$pout'"
pout="$(probe_env HEIGHT_TARGET=101 HEIGHT_PEER=102 KILL2_PROBE_PHASE=resync KILL2_HEIGHT_AT_STOP=100 bash "$RUNNER_DIR/kill2-probe.sh" 2>/dev/null)"
prc=$?
[ "$pout" = "101" ] && [ "$prc" = "0" ] && pass "#141 kill2-probe resync allows one-block lag (101 vs peer 102)" || fail "#141 kill2-probe resync lag1 rc=$prc out='$pout'"
pout="$(probe_env HEIGHT_TARGET=100 HEIGHT_PEER=102 KILL2_PROBE_PHASE=resync KILL2_HEIGHT_AT_STOP=100 bash "$RUNNER_DIR/kill2-probe.sh" 2>/dev/null)"
prc=$?
[ "$prc" != "0" ] && [ -z "$pout" ] && pass "#141 kill2-probe resync refuses non-increasing height" || fail "#141 kill2-probe resync must refuse rc=$prc out='$pout'"
pout="$(probe_env HEIGHT_TARGET=101 HEIGHT_PEER=110 KILL2_PROBE_PHASE=resync KILL2_HEIGHT_AT_STOP=100 bash "$RUNNER_DIR/kill2-probe.sh" 2>/dev/null)"
prc=$?
[ "$prc" != "0" ] && pass "#141 kill2-probe resync refuses lag >1 block" || fail "#141 kill2-probe resync must refuse lag>1 rc=$prc"
# kill2-gate fixtures
mk_kill2_gate() {
    rm -rf "$WORK/gate2"; mkdir -p "$WORK/gate2"
    python3 - "$WORK/gate2" "$1" <<'PYEOF'
import csv, json, os, sys
d, scen = sys.argv[1], sys.argv[2]
T0=1000000
restarted, kept = ("orderer2","orderer1") if scen=="swapped" else ("orderer1","orderer2")
fault={"fault_type":"kill2","target_node":"orderer1","target_role":"orderer-quorum",
 "signal_ts_ms":T0,"actual_stop_ts_ms":T0+6000,"observed_loss_ts_ms":T0+6500,
 "actual_start_ts_ms":T0+36000,"resync_ts_ms":T0+38000,"overlap_tx_count":None,
 "target_nodes":["orderer1","orderer2"],"target_containers":["p-orderer1-1","p-orderer2-1"],
 "restarted_nodes":[restarted],"kept_down_nodes":[kept],"recovery_start_ts_ms":T0+36000,
 "kept_down_confirmed":True,"target_errors":{}}
if scen=="rejected":
    pass
json.dump(fault, open(os.path.join(d,"fault.json"),"w"), indent=2)
post_status = "rejected" if scen=="rejected" else "applied"
raw=[
 {"action_id":"pre","status":"applied","submit_ts_ms":T0+1000,"observe_ts_ms":T0+1100},
 {"action_id":"mid","status":"timeout","submit_ts_ms":T0+10000,"observe_ts_ms":T0+20000},
 {"action_id":"post","status":post_status,"submit_ts_ms":T0+40000,"observe_ts_ms":T0+41000},
]
open(os.path.join(d,"raw.jsonl"),"w").write("\n".join(json.dumps(r) for r in raw)+"\n")
rows=[]
def add(ts,node,h,health,leader):
    rows.append({"ts_ms":ts,"node_id":node,"role":"orderer","height":h,"connected_weight_pct":"","health_ok":health,"peers":"","polls_total":"","accepted_blocks_total":"","cpu_pct":"","mem_mb":"","leader_id":leader,"net_rx_bytes":"1","net_tx_bytes":"2"})
# pre: leader orderer2, all h10. outage: targets down, survivors h11 leader orderer3.
# post: restarted orderer1 h15, survivors h13, leader(orderer2) stays down.
for ts,h_s,leader in [(T0,10,"orderer2"),(T0+10000,11,"orderer3"),(T0+30000,12,"orderer3")]:
    add(ts,"orderer1",10,"false" if ts>T0 else "true",leader)
    add(ts,"orderer2",10,"false" if ts>T0 else "true",leader)
    add(ts,"orderer3",h_s,"true",leader)
    add(ts,"orderer4",h_s,"true",leader)
for ts in (T0+38000, T0+45000):
    add(ts,"orderer1",15,"true","orderer3")
    add(ts,"orderer2",10,"false","orderer3")
    add(ts,"orderer3",13,"true","orderer3")
    add(ts,"orderer4",13,"true","orderer3")
with open(os.path.join(d,"metrics.csv"),"w",newline="") as f:
    w=csv.DictWriter(f, fieldnames=list(rows[0].keys())); w.writeheader(); w.writerows(rows)
post_applied = 0 if scen=="rejected" else 1
mismatch = 2 if scen=="summary-mismatch" else post_applied
summary={"post_recovery_applied":post_applied,"window_breakdown":{"post":{"applied":mismatch}}}
json.dump(summary, open(os.path.join(d,"run-summary.json"),"w"), indent=2)
PYEOF
}
mk_kill2_gate happy
python3 "$RUNNER_DIR/kill2-gate.py" "$WORK/gate2/fault.json" "$WORK/gate2/raw.jsonl" "$WORK/gate2/metrics.csv" 30 "$WORK/gate2/run-summary.json" >"$WORK/gate2/log" 2>&1
[ "$?" = "0" ] && pass "#141 kill2-gate happy (leader kept down, post==window.post>0)" || fail "#141 kill2-gate happy rejected: $(cat "$WORK/gate2/log")"
mk_kill2_gate swapped
python3 "$RUNNER_DIR/kill2-gate.py" "$WORK/gate2/fault.json" "$WORK/gate2/raw.jsonl" "$WORK/gate2/metrics.csv" 30 >"$WORK/gate2/log" 2>&1
[ "$?" != "0" ] && pass "#141 kill2-gate rejects restarted=leader (kept-down must be leader)" || fail "#141 kill2-gate accepted swapped restarted/kept"
mk_kill2_gate summary-mismatch
python3 "$RUNNER_DIR/kill2-gate.py" "$WORK/gate2/fault.json" "$WORK/gate2/raw.jsonl" "$WORK/gate2/metrics.csv" 30 "$WORK/gate2/run-summary.json" >"$WORK/gate2/log" 2>&1
[ "$?" != "0" ] && pass "#141 kill2-gate rejects post_recovery != window.post applied" || fail "#141 kill2-gate accepted summary mismatch"
# F6: summary is REQUIRED (explicit path) after emit_runreport.
mk_kill2_gate happy
python3 "$RUNNER_DIR/kill2-gate.py" "$WORK/gate2/fault.json" "$WORK/gate2/raw.jsonl" "$WORK/gate2/metrics.csv" 30 "$WORK/gate2/absent-summary.json" >"$WORK/gate2/log" 2>&1
[ "$?" != "0" ] && pass "#141-fix kill2-gate rejects missing explicit run-summary" || fail "#141-fix kill2-gate accepted missing summary"
mv "$WORK/gate2/run-summary.json" "$WORK/gate2/summary-saved.json"
python3 "$RUNNER_DIR/kill2-gate.py" "$WORK/gate2/fault.json" "$WORK/gate2/raw.jsonl" "$WORK/gate2/metrics.csv" 30 >"$WORK/gate2/log" 2>&1
[ "$?" != "0" ] && pass "#141-fix kill2-gate rejects absent run-summary (no beside-file fallback pass)" || fail "#141-fix kill2-gate accepted run without summary"
mv "$WORK/gate2/summary-saved.json" "$WORK/gate2/run-summary.json"
# F6: canonical post=0 fails even though a raw applied event sits at/after
# resync (drain-only progress is not post proof; raw proxy dropped).
python3 - "$WORK/gate2/run-summary.json" <<'PYEOF'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["post_recovery_applied"] = 0
d["window_breakdown"]["post"]["applied"] = 0
json.dump(d, open(p, "w"), indent=2)
PYEOF
python3 "$RUNNER_DIR/kill2-gate.py" "$WORK/gate2/fault.json" "$WORK/gate2/raw.jsonl" "$WORK/gate2/metrics.csv" 30 "$WORK/gate2/run-summary.json" >"$WORK/gate2/log" 2>&1
[ "$?" != "0" ] && pass "#141-fix kill2-gate rejects post=0 despite raw post-resync applied (drain-only)" || fail "#141-fix kill2-gate accepted post=0 drain-only progress"
# F2 companion: a GENUINE post-stop healthy kept-down sample still fails
# (only straddling-cycle scrapes begun before the stop are excused by
# their per-node scrape-start timestamp).
mk_kill2_gate happy
python3 - "$WORK/gate2/metrics.csv" <<'PYEOF'
import csv, sys
p = sys.argv[1]
rows = list(csv.DictReader(open(p)))
row = dict(rows[-1])
row.update({"ts_ms": "1040000", "node_id": "orderer2", "height": "12", "health_ok": "true"})
with open(p, "a", newline="") as f:
    csv.DictWriter(f, fieldnames=list(rows[0].keys())).writerow(row)
PYEOF
python3 "$RUNNER_DIR/kill2-gate.py" "$WORK/gate2/fault.json" "$WORK/gate2/raw.jsonl" "$WORK/gate2/metrics.csv" 30 "$WORK/gate2/run-summary.json" >"$WORK/gate2/log" 2>&1
[ "$?" != "0" ] && pass "#141-fix kill2-gate rejects genuine post-stop healthy kept-down sample" || fail "#141-fix kill2-gate accepted genuine post-stop healthy kept-down sample"

# ---------------------------------------------------------------- #141-fix kill2 fresh leader at injection (swapped while waiting)
setup_fake_state "$WORK/fake-k2swap"; setup_fake_runtime "$WORK/fake-rt-k2swap" 4
mkdir -p "$WORK/k2swap-out"
rm -f "$WORK/netem-stub-swap.log"
(
    export PATH="$SHIM_BIN:$PATH" FAKE_STATE="$WORK/fake-k2swap" PROJECT="proj" RUNTIME_DIR="$WORK/fake-rt-k2swap" \
        PROFILE="raft" FABRIC_CHANNEL_ID="warehouse" ORDERERS=4 \
        OUT_DIR="$WORK/k2swap-out" FAULT_OFFSET=2 FAULT_DURATION=1 RUNNER_TIMEOUT_SEC=60 \
        SEMINAR_DIR="$WORK/fake-sem" SCRIPT_DIR="$FABRIC_DIR" NETEM_STUB_LOG="$WORK/netem-stub-swap.log"
    . "$WORK/fns.sh"
    printf '{"trace_start_ts_ms":%s}' "$(date +%s%3N)" >"$OUT_DIR/trace-start.json"
    ( sleep 1; echo 0 >"$FAKE_STATE/isleader.orderer2"; echo 1 >"$FAKE_STATE/isleader.orderer3" ) &
    timeout 25 bash -c '. "$1"; kill2_quorum_cycle' _ "$WORK/fns.sh" >"$OUT_DIR/cycle.log" 2>&1
    echo $? >"$OUT_DIR/rc"
)
if [ "$(cat "$WORK/k2swap-out/rc" 2>/dev/null)" = "0" ] \
   && grep -q "kill2-cycle proj-orderer1-1 proj-orderer3-1 proj-orderer2-1" "$WORK/netem-stub-swap.log" \
   && grep -q -- "--target1-id orderer1 --target2-id orderer3" "$WORK/netem-stub-swap.log"; then
    pass "#141-fix kill2 resolves leader AFTER wait: swapped orderer2->orderer3 picked as kept-down leader"
else
    fail "#141-fix kill2 swapped-leader rc=$(cat "$WORK/k2swap-out/rc" 2>/dev/null) log=$(cat "$WORK/netem-stub-swap.log" 2>/dev/null) cycle=$(cat "$WORK/k2swap-out/cycle.log" 2>/dev/null)"
fi

# ---------------------------------------------------------------- #141-fix genesis verifier live shape {timeout:...}
GEN_DIR="$WORK/genesis-fix"; mkdir -p "$GEN_DIR"
python3 - "$GEN_DIR" <<'PYEOF'
import json, os, sys
d = sys.argv[1]
def msp(name): return {"value": {"config": {"name": name, "root_certs": ["x"]}}}
def block(ctype, n, batch_timeout_str):
    og = {}
    for i in range(1, n + 1):
        og[f"Org{i}Orderer"] = {"values": {"MSP": msp(f"Org{i}OrdererMSP"),
            "Endpoints": {"value": {"addresses": [f"orderer{i}.org{i}.example.com:7050"]}}}}
    app = {}
    for i in range(1, 5):
        app[f"Org{i}"] = {"values": {"MSP": msp(f"Org{i}MSP"),
            "AnchorPeers": {"value": {"anchor_peers": [{"host": f"peer0.org{i}.example.com", "port": 7051}]}}}}
    if ctype == "etcdraft":
        ct = {"type": "etcdraft", "metadata": {"consenters": [
            {"host": f"orderer{i}.org{i}.example.com", "port": 7050,
             "client_tls_cert": f"Y2Vyd-{i}", "server_tls_cert": f"Y2Vyd-{i}"} for i in range(1, n + 1)], "options": {}}}
        ov = {"ConsensusType": {"value": ct}}
    else:
        mapping = [{"id": i, "host": f"orderer{i}.org{i}.example.com", "port": 7050,
                    "msp_id": f"Org{i}OrdererMSP", "identity": f"aWR-{i}",
                    "client_tls_cert": f"Y2Vyd-{i}", "server_tls_cert": f"Y2Vyd-{i}"} for i in range(1, n + 1)]
        ct = {"type": "BFT", "metadata": {
            "request_batch_max_count": "500", "request_batch_max_bytes": "10485760",
            "request_batch_max_interval": "200ms", "request_forward_timeout": "1s",
            "request_complain_timeout": "2s", "view_change_resend_interval": "500ms",
            "view_change_timeout": "3s", "leader_heartbeat_timeout": "2s",
            "leader_heartbeat_count": "2"}}
        ov = {"ConsensusType": {"value": ct}, "Orderers": {"value": {"consenter_mapping": mapping}}}
    ov["BatchTimeout"] = {"value": {"timeout": batch_timeout_str}}
    cg = {"values": {"Capabilities": {"value": {"capabilities": {"V3_0": {}}}}},
          "groups": {"Orderer": {"values": ov, "groups": og}, "Application": {"groups": app}}}
    return {"data": {"data": [{"payload": {"data": {"config": {"channel_group": cg}}}}]}}
cases = {
    "raft4-200ms.json": block("etcdraft", 4, "200ms"),
    "raft7-2s.json": block("etcdraft", 7, "2s"),
    "bft7-2s.json": block("BFT", 7, "2s"),
    "bft7-200ms.json": block("BFT", 7, "200ms"),
    "bft4-200ms.json": block("BFT", 4, "200ms"),
}
for name, blk in cases.items():
    json.dump(blk, open(os.path.join(d, name), "w"))
PYEOF
vc_run() { bash "$FABRIC_DIR/config/verify-config.sh" --genesis "$GEN_DIR/$1" "${@:2}" >"$GEN_DIR/out.log" 2>&1; echo $?; }
vc_rc="$(vc_run raft4-200ms.json --orderers 4 --batch-timeout 200ms --profile raft)"
[ "$vc_rc" = "0" ] && pass "#141-fix genesis live-shape raft4 BatchTimeout{timeout:200ms} PASS" || fail "#141-fix genesis raft4 rc=$vc_rc log=$(cat "$GEN_DIR/out.log")"
vc_rc="$(vc_run bft7-2s.json --orderers 7 --batch-timeout 2s --profile smartbft)"
[ "$vc_rc" = "0" ] && pass "#141-fix genesis live-shape bft7 BatchTimeout 2s distinct from SmartBFT interval 200ms PASS" || fail "#141-fix genesis bft7-2s rc=$vc_rc log=$(cat "$GEN_DIR/out.log")"
vc_rc="$(vc_run bft7-200ms.json --orderers 7 --batch-timeout 200ms --profile smartbft)"
[ "$vc_rc" = "0" ] && pass "#141-fix genesis live-shape bft7 BatchTimeout 200ms PASS" || fail "#141-fix genesis bft7-200ms rc=$vc_rc log=$(cat "$GEN_DIR/out.log")"
vc_rc="$(vc_run raft7-2s.json --orderers 7 --batch-timeout 200ms --profile raft)"
[ "$vc_rc" = "1" ] && pass "#141-fix genesis wrong BatchTimeout value rejected" || fail "#141-fix genesis wrong batch rc=$vc_rc log=$(cat "$GEN_DIR/out.log")"
vc_rc="$(vc_run raft4-200ms.json --orderers 4 --batch-timeout 200ms --profile smartbft)"
[ "$vc_rc" = "1" ] && pass "#141-fix genesis wrong profile (raft block as smartbft) rejected" || fail "#141-fix genesis wrong profile rc=$vc_rc log=$(cat "$GEN_DIR/out.log")"
vc_rc="$(vc_run bft4-200ms.json --orderers 4 --batch-timeout 200ms --profile raft)"
[ "$vc_rc" = "1" ] && pass "#141-fix genesis wrong profile (bft block as raft) rejected" || fail "#141-fix genesis wrong profile2 rc=$vc_rc log=$(cat "$GEN_DIR/out.log")"
# F4: repeated identity/TLS bytes across DIFFERENT orderers must fail
# (per-field); the positives above keep client==server within one node.
python3 - "$GEN_DIR" <<'PYEOF'
import json, os, sys
d = sys.argv[1]
def load(name): return json.load(open(os.path.join(d, name)))
def save(name, blk): json.dump(blk, open(os.path.join(d, name), "w"))
def mapping(blk):
    return blk["data"]["data"][0]["payload"]["data"]["config"]["channel_group"]["groups"]["Orderer"]["values"]["Orderers"]["value"]["consenter_mapping"]
def consenters(blk):
    return blk["data"]["data"][0]["payload"]["data"]["config"]["channel_group"]["groups"]["Orderer"]["values"]["ConsensusType"]["value"]["metadata"]["consenters"]
blk = load("bft7-2s.json"); mapping(blk)[6]["identity"] = mapping(blk)[0]["identity"]; save("bft7-dup-signer.json", blk)
blk = load("bft7-2s.json"); mapping(blk)[6]["client_tls_cert"] = mapping(blk)[0]["client_tls_cert"]; save("bft7-dup-clienttls.json", blk)
blk = load("bft7-2s.json"); mapping(blk)[6]["server_tls_cert"] = mapping(blk)[0]["server_tls_cert"]; save("bft7-dup-servertls.json", blk)
blk = load("raft4-200ms.json"); consenters(blk)[3]["client_tls_cert"] = consenters(blk)[0]["client_tls_cert"]; save("raft4-dup-clienttls.json", blk)
blk = load("raft4-200ms.json"); consenters(blk)[3]["server_tls_cert"] = consenters(blk)[0]["server_tls_cert"]; save("raft4-dup-servertls.json", blk)
PYEOF
vc_rc="$(vc_run bft7-dup-signer.json --orderers 7 --batch-timeout 2s --profile smartbft)"
[ "$vc_rc" = "1" ] && pass "#141-fix genesis BFT duplicate signer identity across orderers rejected" || fail "#141-fix genesis BFT dup signer rc=$vc_rc log=$(cat "$GEN_DIR/out.log")"
vc_rc="$(vc_run bft7-dup-clienttls.json --orderers 7 --batch-timeout 2s --profile smartbft)"
[ "$vc_rc" = "1" ] && pass "#141-fix genesis BFT duplicate client TLS across orderers rejected" || fail "#141-fix genesis BFT dup clienttls rc=$vc_rc log=$(cat "$GEN_DIR/out.log")"
vc_rc="$(vc_run bft7-dup-servertls.json --orderers 7 --batch-timeout 2s --profile smartbft)"
[ "$vc_rc" = "1" ] && pass "#141-fix genesis BFT duplicate server TLS across orderers rejected" || fail "#141-fix genesis BFT dup servertls rc=$vc_rc log=$(cat "$GEN_DIR/out.log")"
vc_rc="$(vc_run raft4-dup-clienttls.json --orderers 4 --batch-timeout 200ms --profile raft)"
[ "$vc_rc" = "1" ] && pass "#141-fix genesis Raft duplicate client TLS across orderers rejected" || fail "#141-fix genesis Raft dup clienttls rc=$vc_rc log=$(cat "$GEN_DIR/out.log")"
vc_rc="$(vc_run raft4-dup-servertls.json --orderers 4 --batch-timeout 200ms --profile raft)"
[ "$vc_rc" = "1" ] && pass "#141-fix genesis Raft duplicate server TLS across orderers rejected" || fail "#141-fix genesis Raft dup servertls rc=$vc_rc log=$(cat "$GEN_DIR/out.log")"

# ---------------------------------------------------------------- #141-fix finalize: diagnostic no-stop kill2 fault not published
rm -f "$WORK/fns.sh"; extract fail_stage; extract finalize_manifest
. "$WORK/fns.sh"
python3 - "$OUT_DIR/fault.json" <<'PYEOF'
import json, sys
f = json.load(open(sys.argv[1]))
f["actual_stop_ts_ms"] = None
f["target_errors"] = {"orderer1": "resync_baseline_unavailable"}
json.dump(f, open(sys.argv[1], "w"), indent=2)
PYEOF
MODE="kill2"; STAGE_STATUS="ok"; STAGE_REASON=""; MEASURE_OK=1; TEARDOWN_OK=1
finalize_manifest
check "#141-fix finalize: no-stop diagnostic kill2 fault NOT published as injection" python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["fault"] is None, m["fault"]' "$OUT_DIR/manifest.json"


# ---------------------------------------------------------------- #141 collector: 11 nodes, BFT leader 6, stale endpoint, logs
setup_fake_state "$WORK/fake-col7"
for n in 1 2 3 4 5 6 7; do echo $((100 + n)) >"$WORK/fake-col7/height.orderer$n"; echo 0 >"$WORK/fake-col7/isleader.orderer$n"; done
for n in 1 2 3 4; do echo $((200 + n)) >"$WORK/fake-col7/height.peer0-org$n"; done
echo 6 >"$WORK/fake-col7/bft_leader_id.orderer5"
python3 - "$WORK/fake-col7/stats11.txt" <<'PYEOF'
import sys
lines=[]
for n in range(1,8):
    lines.append(f"proj-orderer{n}-1|{10+n}%|{10+n}MiB|{n}kB / {n+10}kB")
for n in range(1,5):
    lines.append(f"proj-peer0-org{n}-1|{20+n}%|{20+n}MiB|{n}kB / {n+20}kB")
lines[0]="proj-orderer1-1|11%|11MiB|2KiB / 3GB"
lines[7]="proj-peer0-org1-1|21%|21MiB|bogus / 12XB"
open(sys.argv[1],"w").write("\n".join(lines)+"\n")
PYEOF
setup_fake_runtime "$WORK/fake-rt-col7" 7
PATH="$SHIM_BIN:$PATH" FAKE_STATE="$WORK/fake-col7" FAKE_STATS_FILE="$WORK/fake-col7/stats11.txt" \
    COLLECT_MAX_SECONDS=2 COLLECT_INTERVAL_SEC=1 COLLECT_STATS_TIMEOUT_SEC=5 \
    timeout 30 bash "$COLLECT" "$WORK/collect7.csv" proj "$WORK/fake-rt-col7" >/dev/null 2>&1
python3 - "$WORK/collect7.csv" <<'PYEOF' && pass "#141 collector 11 nodes (ports.json-derived N=7), BFT leader_id=orderer6, NetIO numeric" || fail "#141 collector 11-node assertions failed"
import csv, sys
rows=list(csv.DictReader(open(sys.argv[1])))
hdr=open(sys.argv[1]).readline().strip().split(",")
assert len(hdr)==14, hdr
nodes={r["node_id"] for r in rows}
assert nodes=={f"orderer{i}" for i in range(1,8)}|{f"peer{i}" for i in range(1,5)}, sorted(nodes)
by={}
for r in rows: by.setdefault(r["node_id"], r)
assert by["orderer7"]["height"]=="107", by["orderer7"]
assert by["orderer5"]["leader_id"]=="orderer6", by["orderer5"]
for r in rows:
    if r["net_rx_bytes"] or r["net_tx_bytes"]:
        int(r["net_rx_bytes"]); int(r["net_tx_bytes"])
assert by["orderer7"]["net_rx_bytes"]=="7000" and by["orderer7"]["net_tx_bytes"]=="17000", by["orderer7"]
assert by["peer4"]["net_rx_bytes"]=="4000", by["peer4"]
assert by["orderer1"]["net_rx_bytes"]=="2048" and by["orderer1"]["net_tx_bytes"]=="3000000000", by["orderer1"]
assert by["peer1"]["net_rx_bytes"]=="" and by["peer1"]["net_tx_bytes"]=="", by["peer1"]
PYEOF
# stale endpoint: orderer1 caches a live port, then stops; docker port goes
# empty but the old port answers HTTP metrics (another container reused it).
setup_fake_state "$WORK/fake-stale"; setup_fake_runtime "$WORK/fake-rt-stale" 4
for n in 1 2 3 4; do echo 10 >"$WORK/fake-stale/height.orderer$n"; done
PATH="$SHIM_BIN:$PATH" FAKE_STATE="$WORK/fake-stale" COLLECT_MAX_SECONDS=4 COLLECT_INTERVAL_SEC=1 COLLECT_STATS_TIMEOUT_SEC=5 \
    timeout 30 bash "$COLLECT" "$WORK/stale.csv" proj "$WORK/fake-rt-stale" >/dev/null 2>&1 &
COLLPID=$!
sleep 2.2
echo false >"$WORK/fake-stale/running.orderer1"
: >"$WORK/fake-stale/stale_curl_ok"
wait "$COLLPID" 2>/dev/null
python3 - "$WORK/stale.csv" <<'PYEOF' && pass "#141 stale endpoint cleared: stopped orderer1 row health_ok=false height empty despite HTTP200 on old port" || fail "#141 stale endpoint assertions failed"
import csv, sys
rows=[r for r in csv.DictReader(open(sys.argv[1])) if r["node_id"]=="orderer1"]
assert len(rows)>=3, rows
assert rows[0]["health_ok"]=="true" and rows[0]["height"]=="10", rows[0]
last=rows[-1]
assert last["health_ok"]=="false" and last["height"]=="", last
PYEOF
# D1 routing seam: collector_ts_bound is the function the real run.sh
# collector invocation uses - start ONLY for kill2, complete otherwise
# (kill1 included, preserving the completion-bound v1 semantics).
rm -f "$WORK/fns.sh"; extract collector_ts_bound; . "$WORK/fns.sh"
_ctb_k2="$(MODE=kill2 collector_ts_bound)"; _ctb_k1="$(MODE=kill1 collector_ts_bound)"; _ctb_base="$(MODE=baseline collector_ts_bound)"
if [ "$_ctb_k2" = "start" ] && [ "$_ctb_k1" = "complete" ] && [ "$_ctb_base" = "complete" ]; then
    pass "#141-fix collector_ts_bound routing: kill2=start, kill1/baseline=complete (real run.sh invocation seam)"
else
    fail "#141-fix collector_ts_bound routing k2=$_ctb_k2 k1=$_ctb_k1 base=$_ctb_base"
fi
# F2: straddling cycle - leader fetched BEFORE the stop, slow stats
# finishes after it. The row's ts_ms is the per-node scrape-start taken
# before resolution/request, so it must precede the stop and the gate
# must accept; later cycles confirm the kept-down loss.
STRADDLE_BIN="$WORK/straddle-bin"; STRADDLE_DIR="$WORK/straddle"; mkdir -p "$STRADDLE_BIN" "$STRADDLE_DIR"
cat >"$STRADDLE_BIN/docker" <<'SHIM6'
#!/bin/bash
case "$1" in
  stats) sleep 1 ;;
  inspect) echo true ;;
  port) case "$2" in *orderer1*) n=1;; *) n=2;; esac; echo "127.0.0.1:1900$n" ;;
  *) exit 1 ;;
esac
SHIM6
cat >"$STRADDLE_BIN/curl" <<SHIM6
#!/bin/bash
printf 'ledger_blockchain_height{channel="warehouse"} 10\n'
[[ "\$*" == *:19001/* ]] && { echo 'consensus_etcdraft_is_leader{channel="warehouse"} 1'; touch "$STRADDLE_DIR/fetched"; }
exit 0
SHIM6
chmod +x "$STRADDLE_BIN/docker" "$STRADDLE_BIN/curl"
PATH="$STRADDLE_BIN:$PATH" TMPDIR="$STRADDLE_DIR" COLLECT_TS_BOUND=start COLLECT_INTERVAL_SEC=1 COLLECT_MAX_SECONDS=1 bash "$COLLECT" "$STRADDLE_DIR/c.csv" proj & STRADDLE_PID=$!
for _ in $(seq 1 200); do [ -f "$STRADDLE_DIR/fetched" ] && break; sleep .01; done
sleep .05; STRADDLE_STOP="$(date +%s%3N)"; wait "$STRADDLE_PID" 2>/dev/null
python3 - "$STRADDLE_DIR" "$STRADDLE_STOP" <<'PYEOF'
import csv, json, os, sys
w = sys.argv[1]; stop = int(sys.argv[2])
base = list(csv.DictReader(open(os.path.join(w, "c.csv"))))
assert base and int(base[0]["ts_ms"]) <= stop, (base[0]["ts_ms"], stop)
fault = dict(fault_type="kill2", target_nodes=["orderer1", "orderer2"], restarted_nodes=["orderer2"],
             kept_down_nodes=["orderer1"], kept_down_confirmed=True, actual_stop_ts_ms=stop,
             observed_loss_ts_ms=stop, actual_start_ts_ms=stop + 6000, resync_ts_ms=stop + 7000)
json.dump(fault, open(os.path.join(w, "fault.json"), "w"))
raw = [dict(action_id="mid", status="timeout", submit_ts_ms=stop + 200, observe_ts_ms=stop + 300),
       dict(action_id="post", status="applied", submit_ts_ms=stop + 7500, observe_ts_ms=stop + 7600)]
open(os.path.join(w, "raw.jsonl"), "w").write("\n".join(json.dumps(r) for r in raw) + "\n")
json.dump({"post_recovery_applied": 1, "window_breakdown": {"post": {"applied": 1}}},
          open(os.path.join(w, "run-summary.json"), "w"))
rows = [r | {"ts_ms": str(stop - 2000)} for r in base] + base
for t in (4000, 8000):
    for r in base:
        down = r["node_id"] == "orderer1" or (r["node_id"] == "orderer2" and t < 6000)
        rows.append(r | dict(ts_ms=str(stop + t), height="" if down else "15", health_ok="false" if down else "true"))
with open(os.path.join(w, "m.csv"), "w", newline="") as out:
    c = csv.DictWriter(out, list(base[0])); c.writeheader(); c.writerows(rows)
PYEOF
if [ "$?" = "0" ]; then
    python3 "$RUNNER_DIR/kill2-gate.py" "$STRADDLE_DIR/fault.json" "$STRADDLE_DIR/raw.jsonl" "$STRADDLE_DIR/m.csv" 6 "$STRADDLE_DIR/run-summary.json" >"$STRADDLE_DIR/gate.log" 2>&1
    [ "$?" = "0" ] && pass "#141-fix straddling scrape (fetched pre-stop, delayed stats) does not invalidate kill2" || fail "#141-fix straddling scrape gate rejected: $(cat "$STRADDLE_DIR/gate.log")"
else
    fail "#141-fix straddling scrape row ts_ms not <= stop (pre-stop scrape stamped after stats)"
fi
# D1 (reviewer s137-k1-restart-edge): survivor requests START before
# the restart but their results (new leader, higher heights) return
# only after it. Under the default completion bound the rows stamp
# after restart, so the kill1 gate must reject them as outage liveness.
# Marker-based curl stubs: no localhost, no timing races.
K1EDGE_BIN="$WORK/k1edge-bin"; K1EDGE_DIR="$WORK/k1edge"; mkdir -p "$K1EDGE_BIN" "$K1EDGE_DIR"
cat >"$K1EDGE_BIN/docker" <<'SHIM7'
#!/bin/bash
case "$1" in
  stats) sleep 1 ;;
  inspect) [[ "$*" == *orderer1-1* ]] && echo false || echo true ;;
  port) if [[ "$2" =~ orderer([234])-1 ]]; then echo "127.0.0.1:1800${BASH_REMATCH[1]}"; else echo "127.0.0.1:18000"; fi ;;
  *) exit 1 ;;
esac
SHIM7
cat >"$K1EDGE_BIN/curl" <<SHIM7
#!/bin/bash
port=\${*: -1}; port=\${port%/metrics}; port=\${port##*:}; touch "$K1EDGE_DIR/started-\$port"
while [[ ! -f "$K1EDGE_DIR/grew" ]]; do sleep .01; done
echo 'ledger_blockchain_height{channel="warehouse"} 21'
[[ "\$port" != 18002 ]] || echo 'consensus_etcdraft_is_leader{channel="warehouse"} 1'
SHIM7
chmod +x "$K1EDGE_BIN/docker" "$K1EDGE_BIN/curl"
PATH="$K1EDGE_BIN:$PATH" TMPDIR="$K1EDGE_DIR" COLLECT_INTERVAL_SEC=1 COLLECT_MAX_SECONDS=1 FABRIC_ORDERERS=4 bash "$COLLECT" "$K1EDGE_DIR/node.csv" p & K1EDGE_PID=$!
for _ in $(seq 1 200); do [ -f "$K1EDGE_DIR/started-18002" ] && [ -f "$K1EDGE_DIR/started-18003" ] && [ -f "$K1EDGE_DIR/started-18004" ] && break; sleep .01; done
K1EDGE_RESTART="$(date +%s%3N)"; sleep .06; touch "$K1EDGE_DIR/grew"; wait "$K1EDGE_PID" 2>/dev/null
python3 - "$K1EDGE_DIR" "$K1EDGE_RESTART" <<'PYEOF'
import csv, json, os, sys
w, start = sys.argv[1], int(sys.argv[2]); stop = start - 30000
actual = list(csv.DictReader(open(os.path.join(w, "node.csv"))))
surv = [int(r["ts_ms"])
        for r in actual if r["node_id"] in ("orderer2", "orderer3", "orderer4")]
assert surv and min(surv) > start, (surv, start)  # completion bound: stamped after restart
prefix = []
for ts in (stop - 2000, stop + 2000):
    for r in actual:
        down = r["node_id"] == "orderer1" and ts > stop
        prefix.append(r | dict(ts_ms=str(ts), leader_id="orderer1" if ts < stop else "",
                               height="" if down else "20", health_ok="false" if down else "true"))
with open(os.path.join(w, "all.csv"), "w", newline="") as dest:
    wr = csv.DictWriter(dest, list(actual[0])); wr.writeheader(); wr.writerows(prefix + actual)
json.dump(dict(target_role="orderer-leader", target_node="orderer1", actual_stop_ts_ms=stop,
               actual_start_ts_ms=start, resync_ts_ms=start + 2000), open(os.path.join(w, "f.json"), "w"))
open(os.path.join(w, "raw.jsonl"), "w").write(json.dumps(dict(submit_ts_ms=stop + 2000)) + "\n")
PYEOF
if [ "$?" = "0" ]; then
    python3 "$RUNNER_DIR/kill1-gate.py" "$K1EDGE_DIR/f.json" "$K1EDGE_DIR/raw.jsonl" "$K1EDGE_DIR/all.csv" 30 4 >"$K1EDGE_DIR/gate.log" 2>&1
    [ "$?" != "0" ] && pass "#141-fix D1 restart-straddling survivor results rejected as kill1 outage liveness (completion bound)" || fail "#141-fix D1 kill1 gate accepted post-restart progress stamped inside outage: $(cat "$K1EDGE_DIR/gate.log")"
else
    fail "#141-fix D1 restart-edge fixture: survivor rows not stamped after restart under default bound"
fi
# save_orderer_logs for 7 orderers
rm -f "$WORK/fns.sh"; extract container_name_for; extract save_orderer_logs
mkdir -p "$WORK/logtest-out"
(
    export PATH="$SHIM_BIN:$PATH" FAKE_STATE="$WORK/fake-col7" PROJECT="proj" ORDERERS=7 OUT_DIR="$WORK/logtest-out"
    . "$WORK/fns.sh"
    save_orderer_logs
)
nlogs=$(find "$WORK/logtest-out/logs" -name "orderer*.log" -type f 2>/dev/null | wc -l)
nonempty=$(find "$WORK/logtest-out/logs" -name "orderer*.log" -type f -size +0c 2>/dev/null | wc -l)
if [ "$nlogs" = "7" ] && [ "$nonempty" = "7" ]; then
    pass "#141 save_orderer_logs writes nonempty orderer1..7 logs"
else
    fail "#141 save_orderer_logs files=$nlogs nonempty=$nonempty"
fi


echo "---"
if [ "$FAIL" = "0" ]; then echo "SHELL REGRESSION PASS"; exit 0; else echo "SHELL REGRESSION FAIL"; exit 1; fi
