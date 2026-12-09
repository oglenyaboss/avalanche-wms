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
      *seminar.project*) printf 'proj' ;;
      *IPAddress*) echo 10.0.0.9 ;;
      *) cat "$FAKE_STATE/running.$svc" 2>/dev/null || echo false ;; esac ;;
  kill)
    rc=0; [ -f "$FAKE_STATE/kill_rc" ] && rc="$(cat "$FAKE_STATE/kill_rc")"
    [ "$rc" != "0" ] && exit "$rc"
    for a in "$@"; do case "$a" in -s|SIGKILL) ;; *) svc="$(svc_of "$a")"; echo false >"$FAKE_STATE/running.$svc";; esac; done
    echo killed ;;
  start)
    for a in "$@"; do case "$a" in start) ;; *) svc="$(svc_of "$a")"; echo true >"$FAKE_STATE/running.$svc";; esac; done
    echo started ;;
  port)
    cont="$2"
    case "$cont" in
      *orderer1*) echo 127.0.0.1:19001;; *orderer2*) echo 127.0.0.1:19002;;
      *orderer3*) echo 127.0.0.1:19003;; *orderer4*) echo 127.0.0.1:19004;;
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
  19101) node=peer0-org1;; 19102) node=peer0-org2;; 19103) node=peer0-org3;; 19104) node=peer0-org4;;
  *) exit 7;;
esac
[ "$(cat "$FAKE_STATE/running.$node" 2>/dev/null || echo true)" = "true" ] || exit 7
h="$(cat "$FAKE_STATE/height.$node" 2>/dev/null || echo 10)"
il="$(cat "$FAKE_STATE/isleader.$node" 2>/dev/null || echo 0)"
ila="$(cat "$FAKE_STATE/isleader_alpha.$node" 2>/dev/null || echo 0)"
case "$url" in *healthz*) printf '{"status":"OK"}' ;;
  *) printf 'ledger_blockchain_height{channel="alpha"} 999\n'
     printf 'ledger_blockchain_height{channel="warehouse"} %s\n' "$h"
     printf 'consensus_etcdraft_is_leader{channel="alpha"} %s\n' "$ila"
     printf 'consensus_etcdraft_is_leader{channel="warehouse"} %s\n' "$il" ;;
esac
SHIM
chmod +x "$SHIM_BIN/docker" "$SHIM_BIN/curl"

setup_fake_state() {
    local d="$1"; rm -rf "$d"; mkdir -p "$d"
    for n in 1 2 3 4; do
        echo true >"$d/running.orderer$n"; echo 10 >"$d/height.orderer$n"
        echo 0 >"$d/isleader.orderer$n"; echo 0 >"$d/isleader_alpha.orderer$n"
        echo true >"$d/running.peer0-org$n"; echo 10 >"$d/height.peer0-org$n"
        echo 0 >"$d/isleader.peer0-org$n"; echo 0 >"$d/isleader_alpha.peer0-org$n"
    done
    echo 1 >"$d/isleader.orderer2"
    echo 1 >"$d/isleader_alpha.orderer1"
}
setup_fake_runtime() {
    local d="$1"; mkdir -p "$d"
    python3 - "$d/ports.json" <<'PYEOF'
import json, sys
data = {"peers": {f"Org{n}": {"host": "127.0.0.1", "port": 17000 + n, "operations_host": "127.0.0.1", "operations_port": 19100 + n} for n in (1, 2, 3, 4)},
        "orderers": {f"orderer{n}": {"host": "127.0.0.1", "port": 18000 + n, "operations_host": "127.0.0.1", "operations_port": 19000 + n} for n in (1, 2, 3, 4)}}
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
proj-orderer1-1|11%|11MiB
proj-orderer2-1|12%|12MiB
proj-orderer3-1|13%|13MiB
proj-orderer4-1|14%|14MiB
proj-peer0-org1-1|21%|21MiB
proj-peer0-org2-1|22%|22MiB
proj-peer0-org3-1|23%|23MiB
proj-peer0-org4-1|24%|24MiB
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


echo "---"
if [ "$FAIL" = "0" ]; then echo "SHELL REGRESSION PASS"; exit 0; else echo "SHELL REGRESSION FAIL"; exit 1; fi
