#!/usr/bin/env bash
# Tracked mock test for run-all.sh orchestration (no live Docker).
# Platform scripts are replaced by Python mocks via the documented
# SEMINAR_*_RUN_SH / SEMINAR_TRACEGEN_CMD / SEMINAR_AGGREGATE_CMD overrides.
set -u
set -o pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/seminar-runall-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

fail_count=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1" >&2; fail_count=$((fail_count + 1)); }

expect_exit() {
    # expect_exit <desc> <expected> <actual>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (exit=$3 want $2)"; fi
}
expect_file() {
    if [ -f "$2" ]; then ok "$1"; else bad "$1 (missing file: $2)"; fi
}
expect_no_file() {
    if [ ! -e "$2" ]; then ok "$1"; else bad "$1 (unexpected path: $2)"; fi
}
expect_contains() {
    if grep -q -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1 (missing '$3' in $2)"; fi
}
expect_not_contains() {
    if ! grep -q -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1 (unexpected '$3' in $2)"; fi
}
expect_eq() {
    # expect_eq <desc> <actual> <expected>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2' want '$3')"; fi
}

# --- build the real aggregate once (fast for every scenario) -----------------
if ! (cd "$HERE" && go build -o "$TMP/aggregate" ./cmd/aggregate); then
    echo "FAIL - could not build cmd/aggregate" >&2
    exit 1
fi

# --- mocks -------------------------------------------------------------------
mkdir -p "$TMP/mock/avalanche" "$TMP/mock/besu" "$TMP/mock/fabric" "$TMP/mock/bin"
cat > "$TMP/mock/mock.py" <<'PY'
import json, os, sys
kind = sys.argv[1]; args = sys.argv[2:]
preset = "smoke"; fault_off = 6; fault_dur = 6
pos = []; i = 0
while i < len(args):
    a = args[i]
    if a == "--preset": preset = args[i+1]; i += 2
    elif a == "--fault-offset-sec": fault_off = int(args[i+1]); i += 2
    elif a == "--fault-duration-sec": fault_dur = int(args[i+1]); i += 2
    else: pos.append(a); i += 1
if kind == "avalanche":
    profile = "avalanche-" + pos[0]; mode, trace_dir, out_dir = pos[1], pos[2], pos[3]
elif kind == "besu":
    profile = "besu-qbft"; mode, trace_dir, out_dir = pos[0], pos[1], pos[2]
else:
    profile = "fabric-" + pos[0]; mode, trace_dir, out_dir = pos[1], pos[2], pos[3]
base = os.path.basename(out_dir).replace("repeat-", "").replace("rep-", "")
repeat = int(base)
expected = 720 if preset == "full" else 80
def sha(p):
    try: return open(p).read().split()[0]
    except Exception: return "0"*64
trace_sha = sha(os.path.join(trace_dir, "trace.sha256"))
warmup_sha = sha(os.path.join(trace_dir, "warmup.sha256"))
state = os.environ.get("MOCK_STATE", "/tmp/seminar-mock-state")
os.makedirs(state, exist_ok=True)
key = f"{profile}-{mode}-repeat{repeat}"
count_file = os.path.join(state, key + ".count")
count = int(open(count_file).read()) if os.path.exists(count_file) else 0
count += 1
open(count_file, "w").write(str(count))
open(os.path.join(state, key + ".calls"), "a").write("x\n")
if os.environ.get("MOCK_EMPTY_CELL_ON_CALL2", "") == key and count == 2:
    sys.exit(1)
trace_start = 1000000
stage = "ok"; valid = True; reasons = []; reason = ""; rc = 0
if os.environ.get("MOCK_PREFLIGHT_FIRST_CELL", "") == key and count == 1:
    stage = "failed_preflight"; valid = False; reasons = ["stage_status_not_ok"]; reason = "mock preflight boom"; rc = 1
elif os.environ.get("MOCK_MEASUREMENT_CELL", "") == key:
    stage = "failed_measurement"; valid = False; reasons = ["stage_status_not_ok", "receipt_timeout"]; reason = "mock measurement timeout"; rc = 1
manifest = {"schema_version":"v1","profile":profile,"mode":mode,"repeat":repeat,"preset":preset,
  "trace_sha256":trace_sha,"warmup_sha256":warmup_sha,"expected_timed_actions":expected,"actions_per_tx":1,
  "trace_start_ts_ms":trace_start,"stage_status":stage,"stage_reason":reason,"platform_meta":{"mock":"true"}}
if mode == "kill1":
    stop = trace_start + fault_off*1000; start = stop + fault_dur*1000
    if profile.startswith("fabric-"):
        manifest["fault"] = {"fault_type":"kill1-leader","target_node":"orderer1","target_role":"leader","signal_ts_ms":stop,"actual_stop_ts_ms":stop,"observed_loss_ts_ms":stop+100,"actual_start_ts_ms":start,"resync_ts_ms":start+100,"overlap_tx_count":2}
    else:
        manifest["fault"] = {"fault_type":"kill1-val4","target_node":"val4","target_role":"validator","signal_ts_ms":stop,"actual_stop_ts_ms":stop,"observed_loss_ts_ms":stop+100,"actual_start_ts_ms":start,"resync_ts_ms":start+100,"overlap_tx_count":2}
p50 = float(100 + repeat*10)
summary = {"schema_version":"v1","profile":profile,"mode":mode,"repeat":repeat,"valid":valid,
  "invalid_reasons":reasons,"expected_actions":expected,"unique_submitted":expected if valid else expected-1,
  "applied":expected if valid else expected-1,"rejected":0,"invalid_mvcc":0,"timeouts":0 if valid else 1,"errors":0,
  "latency_submit_to_observe_ms":{"p50":p50,"p95":p50+50,"p99":p50+60},
  "latency_schedule_to_observe_ms":{"p50":p50+5,"p95":p50+55,"p99":p50+65},
  "max_block_stall_sec":1.5,"drain_sec":2.5,"drain_cutoff_sec":30.0,"window_breakdown":{},"polls_per_block":12.0}
os.makedirs(out_dir, exist_ok=True)
json.dump(manifest, open(os.path.join(out_dir,"manifest.json"),"w"), indent=2)
json.dump(summary, open(os.path.join(out_dir,"run-summary.json"),"w"), indent=2)
rows = ["ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id"]
for j in range(10):
    rows.append(f"{trace_start+j*1000},val1,validator,{j},100,true,3,{j*10},{j},1,10,")
if os.environ.get("MOCK_BIG_METRICS_CELL","") == key:
    rows += ["1000000,val1,validator,1,100,true,3,1,1,1,10," + "x"*200] * 3000
open(os.path.join(out_dir,"node-metrics.csv"),"w").write("\n".join(rows)+"\n")
open(os.path.join(out_dir,"raw-events.jsonl"),"w").write('{"action_id":"mock"}\n'*3)
sys.exit(rc)
PY
cat > "$TMP/mock/tracegen.py" <<'PY'
import sys, os
args = sys.argv[1:]
out = args[args.index("--out")+1]
os.makedirs(out, exist_ok=True)
open(os.path.join(out,"trace.jsonl"),"w").write('{"seq":1}\n{"seq":2}\n')
open(os.path.join(out,"warmup.jsonl"),"w").write('{"seq":0}\n')
open(os.path.join(out,"bootstrap.json"),"w").write("{}\n")
open(os.path.join(out,"probes.json"),"w").write("{}\n")
PY
for p in avalanche besu fabric; do
    printf '#!/usr/bin/env bash\nexec python3 "%s/mock.py" %s "$@"\n' "$TMP/mock" "$p" > "$TMP/mock/$p/run.sh"
    chmod +x "$TMP/mock/$p/run.sh"
done
printf '#!/usr/bin/env bash\nexec python3 "%s/tracegen.py" "$@"\n' "$TMP/mock" > "$TMP/mock/bin/tracegen.sh"
chmod +x "$TMP/mock/bin/tracegen.sh"

export SEMINAR_SKIP_HOST_CHECKS=1
export SEMINAR_TRACEGEN_CMD="$TMP/mock/bin/tracegen.sh"
export SEMINAR_AGGREGATE_CMD="$TMP/aggregate"
export SEMINAR_AVALANCHE_RUN_SH="$TMP/mock/avalanche/run.sh"
export SEMINAR_BESU_RUN_SH="$TMP/mock/besu/run.sh"
export SEMINAR_FABRIC_RUN_SH="$TMP/mock/fabric/run.sh"
unset MOCK_PREFLIGHT_FIRST_CELL MOCK_MEASUREMENT_CELL MOCK_BIG_METRICS_CELL MOCK_EMPTY_CELL_ON_CALL2

call_count() {
    local f="$MOCK_STATE/$1.calls"
    if [ -f "$f" ]; then wc -l < "$f" | tr -d ' '; else echo 0; fi
}
total_calls() {
    local n=0 f
    for f in "$MOCK_STATE"/*.calls; do
        [ -e "$f" ] || continue
        n=$((n + $(wc -l < "$f")))
    done
    echo "$n"
}
stage_of() { grep -o '"stage_status": "[^"]*"' "$1" | head -n1 | cut -d'"' -f4; }

# --- S1: clean smoke run, rep-N layout, deterministic re-aggregation --------
export MOCK_STATE="$TMP/s1/state"
export SEMINAR_ARCHIVE_ROOT="$TMP/s1/archive"
bash "$HERE/run-all.sh" --preset smoke --repeats 1 --skip-fabric \
    --runs-root "$TMP/s1/runs" --results-dir "$TMP/s1/results" > "$TMP/s1.log" 2>&1
expect_exit "S1 clean run exit 0" 0 $?
RUNID1="$(ls "$TMP/s1/runs")"
expect_contains "S1 matrix_complete" "$TMP/s1/results/summary.json" '"matrix_complete": true'
expect_contains "S1 profiles map" "$TMP/s1/results/summary.json" '"avalanche-snow32"'
expect_file "S1 tracked rep-1 layout" "$TMP/s1/results/runs/besu-qbft/baseline/rep-1/manifest.json"
expect_file "S1 raw archived outside results" "$TMP/s1/archive/$RUNID1/besu-qbft/baseline/rep-1/raw-events.jsonl"
if [ -z "$(find "$TMP/s1/results" -type f -size +450k)" ]; then ok "S1 all tracked files < 450 KiB"; else bad "S1 oversize file in results"; fi
python3 - "$TMP/s1/results/raw-digests.json" "$TMP/s1/archive/$RUNID1" <<'PY'
import hashlib, json, sys
digests = json.load(open(sys.argv[1]))
entry = [c for c in digests["cells"] if c["profile"] == "besu-qbft" and c["mode"] == "baseline"][0]
path = f"{sys.argv[2]}/besu-qbft/baseline/rep-1/raw-events.jsonl"
actual = hashlib.sha256(open(path, "rb").read()).hexdigest()
assert entry["raw_events_sha256"] == actual and entry["source"] == "archive", entry
PY
if [ $? -eq 0 ]; then ok "S1 raw-digest matches archive"; else bad "S1 raw-digest mismatch"; fi
"$TMP/aggregate" --plan "$TMP/s1/results/run-plan.json" --runs-dir "$TMP/s1/results/runs" \
    --out-dir "$TMP/s1/reagg" > "$TMP/s1-reagg.log" 2>&1
expect_exit "S1 re-aggregation exit 0" 0 $?
if cmp -s "$TMP/s1/results/summary.json" "$TMP/s1/reagg/summary.json"; then
    ok "S1 summary.json reproduced identically from tracked copies"
else
    bad "S1 summary.json differs on re-aggregation"
fi

# --- S9: dry-run resume previews the frozen experiment ----------------------
bash "$HERE/run-all.sh" --dry-run --resume "$RUNID1" --runs-root "$TMP/s1/runs" \
    --results-dir "$TMP/s1/results" > "$TMP/s1-dryresume.log" 2>&1
expect_exit "S9 dry-run resume exit 0" 0 $?
expect_contains "S9 dry-run resume uses frozen smoke preset" "$TMP/s1-dryresume.log" "preset=smoke repeats=1 expected_timed_actions=80"
expect_contains "S9 dry-run resume uses frozen 6:6" "$TMP/s1-dryresume.log" "(6:6)"
expect_contains "S9 dry-run resume annotates skip decisions" "$TMP/s1-dryresume.log" "resume: skip"

# --- S6 (on S1): mistyped resume ID must not start a new experiment ---------
before_host="$(sha256sum "$TMP/s1/results/host-info.json" | awk '{print $1}')"
bash "$HERE/run-all.sh" --resume typo99 --runs-root "$TMP/s1/runs" \
    --results-dir "$TMP/s1/results" > "$TMP/s1-typo.log" 2>&1
expect_exit "S6 mistyped resume rejected" 1 $?
expect_no_file "S6 no new run dir created" "$TMP/s1/runs/typo99"
after_host="$(sha256sum "$TMP/s1/results/host-info.json" | awk '{print $1}')"
expect_eq "S6 host-info unchanged" "$after_host" "$before_host"
expect_contains "S6 refusal explains run_id binding" "$TMP/s1-typo.log" "does not match host-info"

# --- S5 (on S1): archive write failure must not declare success ------------
rm -rf "$TMP/s1/archive/$RUNID1"
touch "$TMP/s1/archive/$RUNID1"
bash "$HERE/run-all.sh" --resume "$RUNID1" --runs-root "$TMP/s1/runs" \
    --results-dir "$TMP/s1/results" > "$TMP/s1-archive.log" 2>&1
expect_exit "S5 archive failure exit nonzero" 1 $?
expect_contains "S5 archive failure reported" "$TMP/s1-archive.log" "failed to archive"

# --- S2: failed_preflight retried, failed_measurement never rewritten -------
export MOCK_STATE="$TMP/s2/state"
export SEMINAR_ARCHIVE_ROOT="$TMP/s2/archive"
export MOCK_PREFLIGHT_FIRST_CELL=besu-qbft-baseline-repeat1
export MOCK_MEASUREMENT_CELL=avalanche-snow43-baseline-repeat1
bash "$HERE/run-all.sh" --preset smoke --repeats 1 --skip-fabric \
    --runs-root "$TMP/s2/runs" --results-dir "$TMP/s2/results" > "$TMP/s2-pass1.log" 2>&1
expect_exit "S2 pass1 with failures exit nonzero" 1 $?
RUNID2="$(ls "$TMP/s2/runs")"
expect_contains "S2 pass1 invalid lists preflight" "$TMP/s2/results/summary.json" 'failed_preflight'
expect_contains "S2 pass1 invalid lists measurement" "$TMP/s2/results/summary.json" 'failed_measurement'

bash "$HERE/run-all.sh" --resume "$RUNID2" --runs-root "$TMP/s2/runs" \
    --results-dir "$TMP/s2/results" > "$TMP/s2-resume1.log" 2>&1
expect_exit "S2 resume1 still nonzero (measured failure kept)" 1 $?
expect_eq "S2 measured cell mock calls stay 1" "$(call_count avalanche-snow43-baseline-repeat1)" 1
expect_eq "S2 measured manifest unchanged" "$(stage_of "$TMP/s2/runs/$RUNID2/avalanche-snow43/baseline/rep-1/manifest.json")" "failed_measurement"
expect_eq "S2 preflight attempt archived" "$(stage_of "$TMP/s2/runs/$RUNID2/besu-qbft/baseline/rep-1/attempts/attempt-1/manifest.json")" "failed_preflight"
expect_eq "S2 preflight cell retried ok" "$(stage_of "$TMP/s2/runs/$RUNID2/besu-qbft/baseline/rep-1/manifest.json")" "ok"
expect_eq "S2 tracked besu manifest replaced" "$(stage_of "$TMP/s2/results/runs/besu-qbft/baseline/rep-1/manifest.json")" "ok"

bash "$HERE/run-all.sh" --resume "$RUNID2" --runs-root "$TMP/s2/runs" \
    --results-dir "$TMP/s2/results" > "$TMP/s2-resume2.log" 2>&1
expect_exit "S2 resume2 exit nonzero" 1 $?
expect_eq "S2 measured cell still not rewritten on repeated resume" "$(call_count avalanche-snow43-baseline-repeat1)" 1
if [ -e "$TMP/s2/runs/$RUNID2/besu-qbft/baseline/rep-1/attempts/attempt-2" ]; then
    bad "S2 valid cell must not be re-archived on repeated resume"
else
    ok "S2 valid cell not re-archived on repeated resume"
fi

# --- S2b: digest conflict on a measured cell stops, never rewrites ----------
python3 - "$TMP/s2/runs/$RUNID2/avalanche-snow43/baseline/rep-1/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p)); d["trace_sha256"] = "0"*64
json.dump(d, open(p, "w"), indent=2)
PY
bash "$HERE/run-all.sh" --resume "$RUNID2" --runs-root "$TMP/s2/runs" \
    --results-dir "$TMP/s2/results" > "$TMP/s2-conflict.log" 2>&1
expect_exit "S2b digest-conflict resume exit nonzero" 1 $?
expect_eq "S2b measured cell not called again" "$(call_count avalanche-snow43-baseline-repeat1)" 1
expect_no_file "S2b measured cell not archived as attempt" "$TMP/s2/runs/$RUNID2/avalanche-snow43/baseline/rep-1/attempts"
expect_contains "S2b conflict reported" "$TMP/s2-conflict.log" "provenance conflict"
python3 - "$TMP/s2/runs/$RUNID2/avalanche-snow43/baseline/rep-1/manifest.json" "$TMP/s2/results/run-plan.json" <<'PY'
import json, sys
manifest = json.load(open(sys.argv[1])); plan = json.load(open(sys.argv[2]))
manifest["trace_sha256"] = plan["trace_sha256"]
json.dump(manifest, open(sys.argv[1], "w"), indent=2)
PY

# --- S2c: changed warmup input aborts before any launch ---------------------
echo '{"tampered":true}' >> "$TMP/s2/runs/$RUNID2/trace/warmup.jsonl"
rm -rf "$TMP/s2/runs/$RUNID2/besu-qbft/rtt50"
before_calls="$(total_calls)"
bash "$HERE/run-all.sh" --resume "$RUNID2" --runs-root "$TMP/s2/runs" \
    --results-dir "$TMP/s2/results" > "$TMP/s2-warmup.log" 2>&1
expect_exit "S2c warmup tamper exit nonzero" 1 $?
expect_eq "S2c no platform launched after warmup tamper" "$(total_calls)" "$before_calls"
expect_contains "S2c warmup mismatch reported" "$TMP/s2-warmup.log" "warmup sha256"

# --- S2d: padded run-plan over the size limit aborts resume -----------------
python3 - "$TMP/s2/results/run-plan.json" <<'PY'
import sys
p = sys.argv[1]
data = open(p).read()
open(p, "w").write(data + " " * (460900 - len(data)))
PY
before_calls="$(total_calls)"
bash "$HERE/run-all.sh" --resume "$RUNID2" --runs-root "$TMP/s2/runs" \
    --results-dir "$TMP/s2/results" > "$TMP/s2-padded.log" 2>&1
expect_exit "S2d padded plan exit nonzero" 1 $?
expect_eq "S2d no platform launched with oversize plan" "$(total_calls)" "$before_calls"
unset MOCK_PREFLIGHT_FIRST_CELL MOCK_MEASUREMENT_CELL

# --- S3: relative paths from another cwd ------------------------------------
export MOCK_STATE="$TMP/s3/state"
export SEMINAR_ARCHIVE_ROOT="$TMP/s3/archive"
mkdir -p "$TMP/s3/work"
(cd "$TMP/s3/work" && bash "$HERE/run-all.sh" --preset smoke --repeats 1 --skip-fabric \
    --runs-root relruns --results-dir relres > "$TMP/s3.log" 2>&1)
expect_exit "S3 relative paths exit 0" 0 $?
expect_file "S3 relative results written in caller cwd" "$TMP/s3/work/relres/summary.json"

# --- S4: oversize node-metrics is not published ------------------------------
export MOCK_STATE="$TMP/s4/state"
export SEMINAR_ARCHIVE_ROOT="$TMP/s4/archive"
MOCK_BIG_METRICS_CELL=besu-qbft-baseline-repeat1 bash "$HERE/run-all.sh" --preset smoke --repeats 1 --skip-fabric \
    --runs-root "$TMP/s4/runs" --results-dir "$TMP/s4/results" > "$TMP/s4.log" 2>&1
expect_exit "S4 oversize metrics exit nonzero" 1 $?
expect_no_file "S4 oversize metrics not copied" "$TMP/s4/results/runs/besu-qbft/baseline/rep-1/node-metrics.csv"
expect_contains "S4 size violation reported" "$TMP/s4.log" "KiB"

# --- S7: retry producing nothing removes stale tracked copies ----------------
export MOCK_STATE="$TMP/s7/state"
export SEMINAR_ARCHIVE_ROOT="$TMP/s7/archive"
bash "$HERE/run-all.sh" --preset smoke --repeats 1 --skip-fabric \
    --runs-root "$TMP/s7/runs" --results-dir "$TMP/s7/results" > "$TMP/s7-pass1.log" 2>&1
expect_exit "S7 pass1 clean" 0 $?
RUNID7="$(ls "$TMP/s7/runs")"
python3 - "$TMP/s7/runs/$RUNID7/besu-qbft/baseline/rep-1/manifest.json" \
    "$TMP/s7/runs/$RUNID7/besu-qbft/baseline/rep-1/run-summary.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); m["stage_status"] = "failed_preflight"; m["stage_reason"] = "later infra fail"
json.dump(m, open(sys.argv[1], "w"), indent=2)
s = json.load(open(sys.argv[2])); s["valid"] = False; s["invalid_reasons"] = ["stage_status_not_ok"]
json.dump(s, open(sys.argv[2], "w"), indent=2)
PY
MOCK_EMPTY_CELL_ON_CALL2=besu-qbft-baseline-repeat1 bash "$HERE/run-all.sh" --resume "$RUNID7" \
    --runs-root "$TMP/s7/runs" --results-dir "$TMP/s7/results" > "$TMP/s7-resume.log" 2>&1
expect_exit "S7 empty retry exit nonzero" 1 $?
expect_no_file "S7 stale tracked cell removed as a unit" "$TMP/s7/results/runs/besu-qbft/baseline/rep-1/manifest.json"

# --- S8: failing docker inspection is not a clean host -----------------------
mkdir -p "$TMP/stubbin"
printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/stubbin/docker"
chmod +x "$TMP/stubbin/docker"
export MOCK_STATE="$TMP/s8/state"
export SEMINAR_ARCHIVE_ROOT="$TMP/s8/archive"
SEMINAR_SKIP_HOST_CHECKS=0 SEMINAR_HOST_CHECKS_LEASED=1 PATH="$TMP/stubbin:$PATH" \
    bash "$HERE/run-all.sh" --preset smoke --repeats 1 --skip-fabric \
    --runs-root "$TMP/s8/runs" --results-dir "$TMP/s8/results" > "$TMP/s8.log" 2>&1
expect_exit "S8 docker inspection failure aborts" 1 $?
expect_contains "S8 inspection failure reported" "$TMP/s8.log" "docker inspection failed"
expect_eq "S8 no platform launched" "$(total_calls)" 0

echo "---"
if [ "$fail_count" -ne 0 ]; then
    echo "run-all_test: $fail_count failure(s)" >&2
    exit 1
fi
echo "run-all_test: all checks passed"
