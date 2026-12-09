#!/usr/bin/env bash
# Strictly sequential orchestrator for the seminar benchmark matrix.
#
# Freezes an immutable run-plan.json, generates the signed trace once,
# executes cells one at a time (platform scripts own the docker lease;
# this script never nests a lease around platform calls), archives raw
# events outside the tracked results tree, copies compact artifacts into
# the results dir, and finally calls cmd/aggregate.
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LEASE_SCRIPT="$SCRIPT_DIR/scripts/docker-lease.sh"
MODES=(baseline rtt50 slow200 kill1)
MAX_TRACKED_KB="${SEMINAR_MAX_TRACKED_KB:-450}"

usage() {
    cat <<'EOF'
usage: run-all.sh [options]

  --preset full|smoke        preset (default: full)
  --repeats N                repeats per cell (default: 3)
  --skip-fabric              do not run fabric cells (fabric_status=skipped_by_request)
  --resume <run-id>          resume a previous run: skip cells that already
                             have a measurement, retry only missing or
                             transient infra failures (archiving attempts)
  --cutoff-minutes N         stop launching new cells after N minutes
                             (default: 360), then aggregate what exists
  --dry-run                  print the ordered plan and exit 0
  --runs-root <dir>          root for per-run dirs (default: .runtime/runs)
  --results-dir <dir>        compact tracked artifacts (default: results)
  -h, --help                 this help

Environment overrides (mainly for tests/mocks):
  SEMINAR_AVALANCHE_RUN_SH, SEMINAR_BESU_RUN_SH, SEMINAR_FABRIC_RUN_SH
  SEMINAR_TRACEGEN_CMD / SEMINAR_AGGREGATE_CMD   executable invoked with flags
  SEMINAR_ARCHIVE_ROOT       raw-events archive root (default: .archive)
  SEMINAR_SKIP_HOST_CHECKS=1 skip docker/swap host gates
  SEMINAR_MAX_SWAP_USED_PCT  swap-used gate percent (default: 50)
  SEMINAR_MAX_TRACKED_KB     per-file tracked size limit KiB (default: 450)
EOF
}

preset="full"
preset_set=0
repeats=3
repeats_set=0
skip_fabric=0
resume_id=""
cutoff_minutes=360
dry_run=0
runs_root=""
results_dir=""

while [ $# -gt 0 ]; do
    case "$1" in
        --preset)
            [ $# -ge 2 ] || { echo "run-all: --preset needs a value" >&2; exit 2; }
            preset="$2"; preset_set=1; shift 2 ;;
        --preset=*)
            preset="${1#*=}"; preset_set=1; shift ;;
        --repeats)
            [ $# -ge 2 ] || { echo "run-all: --repeats needs a value" >&2; exit 2; }
            repeats="$2"; repeats_set=1; shift 2 ;;
        --repeats=*)
            repeats="${1#*=}"; repeats_set=1; shift ;;
        --skip-fabric)
            skip_fabric=1; shift ;;
        --resume)
            [ $# -ge 2 ] || { echo "run-all: --resume needs a value" >&2; exit 2; }
            resume_id="$2"; shift 2 ;;
        --resume=*)
            resume_id="${1#*=}"; shift ;;
        --cutoff-minutes)
            [ $# -ge 2 ] || { echo "run-all: --cutoff-minutes needs a value" >&2; exit 2; }
            cutoff_minutes="$2"; shift 2 ;;
        --cutoff-minutes=*)
            cutoff_minutes="${1#*=}"; shift ;;
        --dry-run)
            dry_run=1; shift ;;
        --runs-root)
            [ $# -ge 2 ] || { echo "run-all: --runs-root needs a value" >&2; exit 2; }
            runs_root="$2"; shift 2 ;;
        --runs-root=*)
            runs_root="${1#*=}"; shift ;;
        --results-dir)
            [ $# -ge 2 ] || { echo "run-all: --results-dir needs a value" >&2; exit 2; }
            results_dir="$2"; shift 2 ;;
        --results-dir=*)
            results_dir="${1#*=}"; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            echo "run-all: unknown argument: $1" >&2
            usage >&2
            exit 2 ;;
    esac
done

case "$preset" in
    full)  expected_actions=720; fault_offset=60; fault_duration=60 ;;
    smoke) expected_actions=80;  fault_offset=6;  fault_duration=6 ;;
    *) echo "run-all: --preset must be full|smoke, got: $preset" >&2; exit 2 ;;
esac
case "$repeats" in
    ''|*[!0-9]*) echo "run-all: --repeats must be a positive integer" >&2; exit 2 ;;
esac
[ "$repeats" -ge 1 ] || { echo "run-all: --repeats must be >= 1" >&2; exit 2; }
case "$cutoff_minutes" in
    ''|*[!0-9]*) echo "run-all: --cutoff-minutes must be a positive integer" >&2; exit 2 ;;
esac
[ "$cutoff_minutes" -ge 1 ] || { echo "run-all: --cutoff-minutes must be >= 1" >&2; exit 2; }

runs_root="${runs_root:-$SCRIPT_DIR/.runtime/runs}"
results_dir="${results_dir:-$SCRIPT_DIR/results}"
archive_root="${SEMINAR_ARCHIVE_ROOT:-$SCRIPT_DIR/.archive}"
avalanche_run="${SEMINAR_AVALANCHE_RUN_SH:-$SCRIPT_DIR/avalanche/run.sh}"
besu_run="${SEMINAR_BESU_RUN_SH:-$SCRIPT_DIR/besu/run.sh}"
fabric_run="${SEMINAR_FABRIC_RUN_SH:-$SCRIPT_DIR/fabric/run.sh}"
size_limit_bytes=$(( MAX_TRACKED_KB * 1024 ))

# Resolve user paths against the caller's cwd BEFORE any subshell cd, so
# relative --runs-root/--results-dir keep meaning the same directories for
# trace generation and the final aggregate call.
abs_path() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *) printf '%s/%s' "$PWD" "$1" ;;
    esac
}
runs_root="$(abs_path "$runs_root")"
results_dir="$(abs_path "$results_dir")"
archive_root="$(abs_path "$archive_root")"
avalanche_run="$(abs_path "$avalanche_run")"
besu_run="$(abs_path "$besu_run")"
fabric_run="$(abs_path "$fabric_run")"

# --- small helpers -----------------------------------------------------------

json_get() {
    # json_get <file> <key>: prints scalar value (true/false for booleans).
    local file="$1" key="$2"
    [ -f "$file" ] || return 0
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$file" "$key" <<'PY' 2>/dev/null || true
import json, sys
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
except Exception:
    sys.exit(0)
v = data.get(sys.argv[2], "")
if isinstance(v, bool):
    print("true" if v else "false")
elif v is None:
    print("")
else:
    print(v)
PY
        return 0
    fi
    local out
    out="$(grep -o "\"$key\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$file" 2>/dev/null | head -n 1 | sed -E 's/.*:[[:space:]]*"([^"]*)".*/\1/' || true)"
    if [ -z "$out" ]; then
        out="$(grep -o "\"$key\"[[:space:]]*:[[:space:]]*\(true\|false\)" "$file" 2>/dev/null | head -n 1 | awk -F: '{print $NF}' | tr -d ' \t' || true)"
    fi
    printf '%s\n' "$out"
}

json_cells_count() {
    local file="$1"
    [ -f "$file" ] || return 0
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$file" <<'PY' 2>/dev/null || true
import json, sys
try:
    with open(sys.argv[1]) as f:
        print(len(json.load(f).get("cells", [])))
except Exception:
    print(0)
PY
        return 0
    fi
    grep -c '"profile"' "$file" 2>/dev/null || true
}

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

file_size() {
    stat -c%s "$1" 2>/dev/null || stat -f%z "$1" 2>/dev/null || echo 0
}

sha256_of() {
    sha256sum "$1" 2>/dev/null | awk '{print $1}'
}

check_tracked_size() {
    # check_tracked_size <path> <label>: every tracked artifact must be
    # strictly below the KiB limit, including run-plan.json/host-info.json.
    local p="$1" label="$2" sz
    sz="$(file_size "$p")"
    if [ "$sz" -ge "$size_limit_bytes" ]; then
        echo "run-all: $label $p is $sz bytes (>= ${MAX_TRACKED_KB} KiB)" >&2
        return 1
    fi
    return 0
}

# --- fabric capability gate --------------------------------------------------

fabric_initial_status=""
fabric_initial_reason=""
fabric_included=0

fabric_gate() {
    local cap_file="$SCRIPT_DIR/fabric/capability.json"
    local runner_file="$SCRIPT_DIR/fabric/runner-status.json"
    if [ "$skip_fabric" -eq 1 ]; then
        fabric_initial_status="skipped_by_request"
        fabric_initial_reason="skipped via --skip-fabric"
        fabric_included=0
        return 0
    fi
    local cap_status runner_status cap_reason
    cap_status="$(json_get "$cap_file" status)"
    runner_status="$(json_get "$runner_file" status)"
    cap_reason="$(json_get "$cap_file" reason)"
    if [ -z "$cap_reason" ]; then
        cap_reason="$(json_get "$cap_file" failed_phase)"
    fi
    if [ "$cap_status" = "ready" ] && [ "$runner_status" = "ready" ]; then
        fabric_initial_status="ready"
        fabric_initial_reason=""
        fabric_included=1
    elif [ "$cap_status" = "unavailable" ]; then
        fabric_initial_status="unavailable"
        fabric_initial_reason="${cap_reason:-fabric capability reported unavailable}"
        fabric_included=0
    else
        fabric_initial_status="unavailable"
        fabric_initial_reason="fabric capability not ready (capability.json status=${cap_status:-missing}, runner-status.json status=${runner_status:-missing})"
        fabric_included=0
    fi
}

# --- ordered plan ------------------------------------------------------------
# CELLS entries: "profile|mode|repeat". Avalanche profiles alternate between
# repeats/modes, then besu, then fabric profiles alternating.

CELLS=()
EVM_CELLS=()
FABRIC_CELLS=()

build_cells() {
    local include_fabric="$1"
    CELLS=(); EVM_CELLS=(); FABRIC_CELLS=()
    local r mode
    for r in $(seq 1 "$repeats"); do
        for mode in "${MODES[@]}"; do
            CELLS+=("avalanche-snow32|$mode|$r")
            CELLS+=("avalanche-snow43|$mode|$r")
            EVM_CELLS+=("avalanche-snow32|$mode|$r")
            EVM_CELLS+=("avalanche-snow43|$mode|$r")
        done
    done
    for r in $(seq 1 "$repeats"); do
        for mode in "${MODES[@]}"; do
            CELLS+=("besu-qbft|$mode|$r")
            EVM_CELLS+=("besu-qbft|$mode|$r")
        done
    done
    if [ "$include_fabric" -eq 1 ]; then
        for r in $(seq 1 "$repeats"); do
            for mode in "${MODES[@]}"; do
                CELLS+=("fabric-raft|$mode|$r")
                CELLS+=("fabric-smartbft|$mode|$r")
                FABRIC_CELLS+=("fabric-raft|$mode|$r")
                FABRIC_CELLS+=("fabric-smartbft|$mode|$r")
            done
        done
    fi
}

cell_profile() { printf '%s' "$1" | cut -d'|' -f1; }
cell_mode()    { printf '%s' "$1" | cut -d'|' -f2; }
cell_repeat()  { printf '%s' "$1" | cut -d'|' -f3; }

cell_dir_for() {
    # cell_dir_for <root> <cell>: <root>/<profile>/<mode>/rep-<N>
    printf '%s/%s/%s/rep-%s' "$1" "$(cell_profile "$2")" "$(cell_mode "$2")" "$(cell_repeat "$2")"
}

# --- resume decision ---------------------------------------------------------
# DECISION: skip | run | retry ; DECISION_REASON: short tag

DECISION="run"
DECISION_REASON=""
expected_trace_sha=""

decide_cell() {
    local run_dir="$1" cell="$2"
    local dir manifest summary stage valid trace_sha digest_mismatch
    dir="$(cell_dir_for "$run_dir" "$cell")"
    manifest="$dir/manifest.json"
    summary="$dir/run-summary.json"
    DECISION="run"; DECISION_REASON="missing"
    if [ ! -f "$manifest" ] && [ ! -f "$summary" ]; then
        return 0
    fi
    stage=""
    trace_sha=""
    if [ -f "$manifest" ]; then
        stage="$(json_get "$manifest" stage_status)"
        trace_sha="$(json_get "$manifest" trace_sha256)"
    fi
    valid=""
    if [ -f "$summary" ]; then
        valid="$(json_get "$summary" valid)"
    fi
    digest_mismatch=0
    if [ -n "$expected_trace_sha" ] && [ -n "$trace_sha" ] && [ "$trace_sha" != "$expected_trace_sha" ]; then
        digest_mismatch=1
    fi
    # A previously measured cell (valid, stage ok, or stage
    # failed_measurement) is NEVER rewritten - including when its manifest
    # digest disagrees with the frozen plan. That provenance conflict is
    # reported as DECISION=conflict and stops the run; it never authorizes
    # remeasurement of the cell.
    if [ "$valid" = "true" ] || [ "$stage" = "ok" ] || [ "$stage" = "failed_measurement" ]; then
        if [ "$digest_mismatch" -eq 1 ]; then
            DECISION="conflict"; DECISION_REASON="measured_cell_trace_sha256_mismatch"
        elif [ "$valid" = "true" ]; then
            DECISION="skip"; DECISION_REASON="valid_true"
        elif [ "$stage" = "ok" ]; then
            DECISION="skip"; DECISION_REASON="stage_ok_measurement_done"
        else
            DECISION="skip"; DECISION_REASON="failed_measurement_never_overwrite"
        fi
        return 0
    fi
    case "$stage" in
        skipped_by_request)
            DECISION="skip"; DECISION_REASON="stage_skipped_by_request" ;;
        failed_preflight|failed_teardown)
            DECISION="retry"; DECISION_REASON="transient_infra_${stage}" ;;
        *)
            DECISION="retry"; DECISION_REASON="incomplete_artifacts_stage=${stage:-unknown}" ;;
    esac
}

archive_attempt() {
    local dir="$1"
    local attempts="$dir/attempts" n=1 f rc=0
    [ -d "$dir" ] || return 0
    while [ -e "$attempts/attempt-$n" ]; do n=$((n + 1)); done
    mkdir -p "$attempts/attempt-$n" || return 1
    for f in manifest.json run-summary.json node-metrics.csv raw-events.jsonl trace-start.json probe-result.json fault.json; do
        if [ -e "$dir/$f" ]; then
            mv "$dir/$f" "$attempts/attempt-$n/$f" || rc=1
        fi
    done
    echo "archived previous attempt to $attempts/attempt-$n"
    return $rc
}

# --- host info / gates -------------------------------------------------------

host_value_or_null() {
    # prints a JSON string value or the literal null token
    if [ -n "${1:-}" ]; then
        printf '"%s"' "$(json_escape "$1")"
    else
        printf 'null'
    fi
}

write_host_info() {
    local run_id="$1" preset_name="$2" out="$3"
    local cpu_model cpu_count mem_total swap_total swap_free docker_v go_v git_sha hostname os_name ts
    cpu_model="$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^ *//; s/ *$//' || true)"
    cpu_count="$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || true)"
    mem_total="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || true)"
    swap_total="$(awk '/^SwapTotal:/{print $2}' /proc/meminfo 2>/dev/null || true)"
    swap_free="$(awk '/^SwapFree:/{print $2}' /proc/meminfo 2>/dev/null || true)"
    docker_v=""
    if command -v docker >/dev/null 2>&1; then
        docker_v="$(docker --version 2>/dev/null || true)"
    fi
    go_v=""
    if command -v go >/dev/null 2>&1; then
        go_v="$(go version 2>/dev/null || true)"
    fi
    git_sha="$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || true)"
    hostname="$(hostname 2>/dev/null || true)"
    os_name="$(uname -srm 2>/dev/null || true)"
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
    mkdir -p "$(dirname "$out")"
    {
        printf '{\n'
        printf '  "schema_version": "v1",\n'
        printf '  "run_id": "%s",\n' "$(json_escape "$run_id")"
        printf '  "preset": "%s",\n' "$(json_escape "$preset_name")"
        printf '  "timestamp_utc": "%s",\n' "$(json_escape "$ts")"
        printf '  "hostname": %s,\n' "$(host_value_or_null "$hostname")"
        printf '  "os": %s,\n' "$(host_value_or_null "$os_name")"
        printf '  "cpu_model": %s,\n' "$(host_value_or_null "$cpu_model")"
        printf '  "cpu_count": %s,\n' "$(host_value_or_null "$cpu_count")"
        printf '  "mem_total_kb": %s,\n' "$(host_value_or_null "$mem_total")"
        printf '  "swap_total_kb": %s,\n' "$(host_value_or_null "$swap_total")"
        printf '  "swap_free_kb": %s,\n' "$(host_value_or_null "$swap_free")"
        printf '  "docker_version": %s,\n' "$(host_value_or_null "$docker_v")"
        printf '  "go_version": %s,\n' "$(host_value_or_null "$go_v")"
        printf '  "git_sha": %s\n' "$(host_value_or_null "$git_sha")"
        printf '}\n'
    } > "$out"
}

run_host_gate_checks() {
    # Runs under the shared docker lease when available (see caller).
    local max_swap_pct="${SEMINAR_MAX_SWAP_USED_PCT:-50}"
    local swap_total swap_free swap_used pct
    swap_total="$(awk '/^SwapTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    swap_free="$(awk '/^SwapFree:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    case "$swap_total" in ''|*[!0-9]*) swap_total=0 ;; esac
    case "$swap_free" in ''|*[!0-9]*) swap_free=$swap_total ;; esac
    if [ "$swap_total" -gt 0 ]; then
        swap_used=$(( swap_total - swap_free ))
        pct=$(( swap_used * 100 / swap_total ))
        if [ "$pct" -gt "$max_swap_pct" ]; then
            echo "run-all: swap usage critical: ${pct}% used (limit ${max_swap_pct}%)" >&2
            return 1
        fi
        echo "host gate: swap used ${pct}% (limit ${max_swap_pct}%)"
    else
        echo "host gate: no swap configured"
    fi
    if command -v docker >/dev/null 2>&1; then
        local stuck
        if ! stuck="$(docker ps -a -q --filter label=seminar.bench=true 2>/dev/null)"; then
            echo "run-all: docker inspection failed (docker ps exit nonzero); cannot prove a clean host" >&2
            return 1
        fi
        if [ -n "$stuck" ]; then
            echo "run-all: stuck containers with label seminar.bench=true:" >&2
            printf '%s\n' "$stuck" >&2
            return 1
        fi
        echo "host gate: no stuck seminar.bench containers"
    else
        echo "host gate: docker not found, container check skipped (platform runs will fail loudly)" >&2
    fi
    return 0
}
export -f run_host_gate_checks
export -f json_escape 2>/dev/null || true

host_gates() {
    if [ "${SEMINAR_SKIP_HOST_CHECKS:-0}" = "1" ]; then
        echo "host gates skipped via SEMINAR_SKIP_HOST_CHECKS=1"
        return 0
    fi
    if [ -z "${SEMINAR_HOST_CHECKS_LEASED:-}" ] && [ -x "$LEASE_SCRIPT" ] && command -v docker >/dev/null 2>&1 && command -v flock >/dev/null 2>&1; then
        echo "host gates under shared docker lease"
        SEMINAR_HOST_CHECKS_LEASED=1 "$LEASE_SCRIPT" run seminar-bench -- bash -c 'run_host_gate_checks'
        return $?
    fi
    run_host_gate_checks
}

# --- dry run -----------------------------------------------------------------

print_cell_line() {
    local n="$1" cell="$2" extra="${3:-}"
    local profile mode repeat
    profile="$(cell_profile "$cell")"; mode="$(cell_mode "$cell")"; repeat="$(cell_repeat "$cell")"
    if [ "$mode" = "kill1" ]; then
        printf '%s. %s %s rep-%s --fault-offset-sec %s --fault-duration-sec %s (%s:%s)%s\n' \
            "$n" "$profile" "$mode" "$repeat" "$fault_offset" "$fault_duration" "$fault_offset" "$fault_duration" "$extra"
    else
        printf '%s. %s %s rep-%s%s\n' "$n" "$profile" "$mode" "$repeat" "$extra"
    fi
}

if [ "$dry_run" -eq 1 ]; then
    if [ -n "$resume_id" ]; then
        # Preview exactly the frozen experiment a real resume would run.
        _plan="$results_dir/run-plan.json"
        if [ ! -f "$_plan" ]; then
            echo "run-all: --dry-run --resume requires existing immutable plan at $_plan" >&2
            exit 1
        fi
        _plan_preset="$(json_get "$_plan" preset)"
        _plan_repeats="$(json_get "$_plan" expected_repeats)"
        if [ "$preset_set" -eq 1 ] && [ -n "$_plan_preset" ] && [ "$preset" != "$_plan_preset" ]; then
            echo "run-all: --preset $preset conflicts with frozen plan preset $_plan_preset" >&2
            exit 2
        fi
        if [ "$repeats_set" -eq 1 ] && [ -n "$_plan_repeats" ] && [ "$repeats" != "$_plan_repeats" ]; then
            echo "run-all: --repeats $repeats conflicts with frozen plan expected_repeats $_plan_repeats" >&2
            exit 2
        fi
        if [ -n "$_plan_preset" ]; then preset="$_plan_preset"; fi
        if [ -n "$_plan_repeats" ]; then repeats="$_plan_repeats"; fi
        case "$preset" in
            full)  expected_actions=720; fault_offset=60; fault_duration=60 ;;
            smoke) expected_actions=80;  fault_offset=6;  fault_duration=6 ;;
        esac
        fabric_initial_status="$(json_get "$_plan" fabric_initial_status)"
        fabric_initial_reason="$(json_get "$_plan" fabric_initial_reason)"
        if [ "$fabric_initial_status" = "ready" ]; then fabric_included=1; else fabric_included=0; fi
        expected_trace_sha="$(json_get "$_plan" trace_sha256)"
    else
        fabric_gate
    fi
    build_cells "$fabric_included"
    printf 'preset=%s repeats=%s expected_timed_actions=%s fault_offset_sec=%s fault_duration_sec=%s\n' \
        "$preset" "$repeats" "$expected_actions" "$fault_offset" "$fault_duration"
    printf 'execution order (strictly sequential):\n'
    n=0
    for cell in "${CELLS[@]}"; do
        n=$((n + 1))
        extra=""
        if [ -n "$resume_id" ]; then
            # Annotation only; a dry run never changes state.
            _rd="$runs_root/$resume_id"
            decide_cell "$_rd" "$cell"
            extra=" [resume: $DECISION ($DECISION_REASON)]"
        fi
        print_cell_line "$n" "$cell" "$extra"
    done
    if [ "$skip_fabric" -eq 1 ]; then
        printf 'fabric: skipped_by_request (--skip-fabric)\n'
    elif [ "$fabric_included" -eq 0 ]; then
        printf 'fabric: capability-gated, not included in this plan (fabric_initial_status=%s reason=%s)\n' \
            "$fabric_initial_status" "$fabric_initial_reason"
        printf 'fabric cells if capability becomes ready:\n'
        build_cells 1
        for cell in "${FABRIC_CELLS[@]}"; do
            n=$((n + 1))
            print_cell_line "$n" "$cell" " [capability-gated]"
        done
    fi
    printf 'required EVM cells: %s\n' "${#EVM_CELLS[@]}"
    if [ "$fabric_included" -eq 1 ]; then
        printf 'fabric cells: %s (fabric_initial_status=ready)\n' "${#FABRIC_CELLS[@]}"
    fi
    exit 0
fi

# --- real run ----------------------------------------------------------------

if [ -n "$resume_id" ]; then
    run_id="$resume_id"
else
    _ts="$(date -u +%Y%m%dT%H%M%S 2>/dev/null || echo unknowntime)"
    _sha="$(git -C "$SCRIPT_DIR" rev-parse --short=8 HEAD 2>/dev/null || echo nogit)"
    run_id="${preset}-${_ts}-${_sha}"
    _suffix=1
    while [ -e "$runs_root/$run_id" ]; do
        _suffix=$((_suffix + 1))
        run_id="${preset}-${_ts}-${_sha}-${_suffix}"
    done
fi

run_dir="$runs_root/$run_id"
trace_dir="$run_dir/trace"
archive_dir="$archive_root/$run_id"
plan_path="$results_dir/run-plan.json"

if [ -n "$resume_id" ]; then
    # Bind --resume to the frozen run BEFORE creating any directory or
    # writing results: a mistyped ID must never start a new experiment
    # under an existing results tree.
    if [ ! -f "$plan_path" ]; then
        echo "run-all: --resume requires existing immutable plan at $plan_path" >&2
        exit 1
    fi
    if [ ! -f "$results_dir/host-info.json" ]; then
        echo "run-all: --resume requires $results_dir/host-info.json identifying the frozen run" >&2
        exit 1
    fi
    _host_run_id="$(json_get "$results_dir/host-info.json" run_id)"
    if [ "$_host_run_id" != "$resume_id" ]; then
        echo "run-all: --resume $resume_id does not match host-info.json run_id=${_host_run_id:-missing}; refusing to start a new experiment in this results dir" >&2
        exit 1
    fi
    if [ ! -d "$run_dir" ]; then
        echo "run-all: --resume run dir $run_dir does not exist (wrong --runs-root?); refusing to remeasure a frozen run from scratch" >&2
        exit 1
    fi
    check_tracked_size "$plan_path" "run-plan.json" || exit 1
    check_tracked_size "$results_dir/host-info.json" "host-info.json" || exit 1
    plan_preset="$(json_get "$plan_path" preset)"
    plan_repeats="$(json_get "$plan_path" expected_repeats)"
    if [ -n "$plan_preset" ]; then
        if [ "$preset_set" -eq 1 ] && [ "$preset" != "$plan_preset" ]; then
            echo "run-all: --preset $preset conflicts with frozen plan preset $plan_preset" >&2
            exit 2
        fi
        preset="$plan_preset"
    fi
    if [ -n "$plan_repeats" ]; then
        if [ "$repeats_set" -eq 1 ] && [ "$repeats" != "$plan_repeats" ]; then
            echo "run-all: --repeats $repeats conflicts with frozen plan expected_repeats $plan_repeats" >&2
            exit 2
        fi
        repeats="$plan_repeats"
    fi
    case "$preset" in
        full)  expected_actions=720; fault_offset=60; fault_duration=60 ;;
        smoke) expected_actions=80;  fault_offset=6;  fault_duration=6 ;;
    esac
    fabric_initial_status="$(json_get "$plan_path" fabric_initial_status)"
    fabric_initial_reason="$(json_get "$plan_path" fabric_initial_reason)"
    if [ "$fabric_initial_status" = "ready" ]; then fabric_included=1; else fabric_included=0; fi
    if [ "$skip_fabric" -eq 1 ] && [ "$fabric_initial_status" = "ready" ]; then
        echo "run-all: frozen plan includes fabric cells; --skip-fabric conflicts with immutable plan" >&2
        exit 2
    fi
    expected_trace_sha="$(json_get "$plan_path" trace_sha256)"
    expected_warmup_sha="$(json_get "$plan_path" warmup_sha256)"
else
    if [ -e "$plan_path" ]; then
        echo "run-all: $plan_path already exists (immutable plan). Use --resume <run-id> or a different --results-dir." >&2
        exit 1
    fi
    fabric_gate
fi

mkdir -p "$run_dir" "$results_dir" "$archive_root"

if [ "$preset" = "full" ] && [ "$repeats" != "3" ]; then
    echo "run-all: warning: preset=full with repeats=$repeats is not a publishable full matrix (exactly repeats=3 required for completion)" >&2
fi

start_epoch="$(date +%s)"
echo "run-all: run_id=$run_id preset=$preset repeats=$repeats cutoff_minutes=$cutoff_minutes"
echo "run-all: runs=$run_dir results=$results_dir archive=$archive_dir"
echo "run-all: fabric_initial_status=$fabric_initial_status reason=${fabric_initial_reason:-}"

# host-info (preserve the original on resume) + gates before any cell.
if [ -z "$resume_id" ] || [ ! -f "$results_dir/host-info.json" ]; then
    write_host_info "$run_id" "$preset" "$results_dir/host-info.json"
    echo "wrote $results_dir/host-info.json"
fi
if ! host_gates; then
    echo "run-all: host gates failed, aborting before any cell" >&2
    exit 1
fi

# trace generation (once) + digests
generate_trace() {
    mkdir -p "$trace_dir"
    if [ -n "${SEMINAR_TRACEGEN_CMD:-}" ]; then
        "$SEMINAR_TRACEGEN_CMD" --preset "$preset" --out "$trace_dir"
    else
        (cd "$SCRIPT_DIR" && go run ./cmd/tracegen --preset "$preset" --out "$trace_dir")
    fi
}

if [ -n "$resume_id" ]; then
    if [ -f "$trace_dir/trace.jsonl" ]; then
        _sha="$(sha256_of "$trace_dir/trace.jsonl")"
    else
        generate_trace || { echo "run-all: tracegen failed" >&2; exit 1; }
        _sha="$(sha256_of "$trace_dir/trace.jsonl")"
    fi
    if [ -n "$expected_trace_sha" ] && [ "$_sha" != "$expected_trace_sha" ]; then
        echo "run-all: regenerated trace sha256 $_sha != frozen plan $expected_trace_sha" >&2
        exit 1
    fi
    trace_sha256="$_sha"
    warmup_sha256="$(sha256_of "$trace_dir/warmup.jsonl")"
    # Both frozen inputs are verified before any measurement is launched.
    if [ -n "${expected_warmup_sha:-}" ] && [ "$warmup_sha256" != "$expected_warmup_sha" ]; then
        echo "run-all: warmup sha256 $warmup_sha256 != frozen plan $expected_warmup_sha; refusing to launch cells with changed warmup input" >&2
        exit 1
    fi
else
    generate_trace || { echo "run-all: tracegen failed" >&2; exit 1; }
    [ -f "$trace_dir/trace.jsonl" ] || { echo "run-all: tracegen did not produce trace.jsonl in $trace_dir" >&2; exit 1; }
    [ -f "$trace_dir/warmup.jsonl" ] || { echo "run-all: tracegen did not produce warmup.jsonl in $trace_dir" >&2; exit 1; }
    trace_sha256="$(sha256_of "$trace_dir/trace.jsonl")"
    warmup_sha256="$(sha256_of "$trace_dir/warmup.jsonl")"
    [ -n "$trace_sha256" ] && [ -n "$warmup_sha256" ] || { echo "run-all: could not hash trace files" >&2; exit 1; }
    printf '%s  trace.jsonl\n' "$trace_sha256" > "$trace_dir/trace.sha256"
    printf '%s  warmup.jsonl\n' "$warmup_sha256" > "$trace_dir/warmup.sha256"
    expected_trace_sha="$trace_sha256"
fi

build_cells "$fabric_included"

# freeze immutable plan (fresh runs only)
if [ -z "$resume_id" ]; then
    {
        printf '{\n'
        printf '  "schema_version": "v1",\n'
        printf '  "preset": "%s",\n' "$preset"
        printf '  "expected_repeats": %s,\n' "$repeats"
        printf '  "expected_timed_actions": %s,\n' "$expected_actions"
        printf '  "fault_offset_sec": %s,\n' "$fault_offset"
        printf '  "fault_duration_sec": %s,\n' "$fault_duration"
        printf '  "trace_sha256": "%s",\n' "$trace_sha256"
        printf '  "warmup_sha256": "%s",\n' "$warmup_sha256"
        printf '  "fabric_initial_status": "%s",\n' "$fabric_initial_status"
        printf '  "fabric_initial_reason": "%s",\n' "$(json_escape "$fabric_initial_reason")"
        printf '  "cells": [\n'
        _first=1
        for cell in "${CELLS[@]}"; do
            if [ "$_first" -eq 1 ]; then _first=0; else printf ',\n'; fi
            printf '    {"profile": "%s", "mode": "%s", "repeat": %s}' \
                "$(cell_profile "$cell")" "$(cell_mode "$cell")" "$(cell_repeat "$cell")"
        done
        printf '\n  ]\n'
        printf '}\n'
    } > "$plan_path.tmp"
    mv "$plan_path.tmp" "$plan_path" || { echo "run-all: failed to freeze $plan_path" >&2; exit 1; }
    check_tracked_size "$plan_path" "run-plan.json" || exit 1
    check_tracked_size "$results_dir/host-info.json" "host-info.json" || exit 1
    echo "froze immutable plan $plan_path (trace_sha256=$trace_sha256)"
else
    _plan_count="$(json_cells_count "$plan_path")"
    if [ -n "$_plan_count" ] && [ "$_plan_count" != "${#CELLS[@]}" ]; then
        echo "run-all: frozen plan has $_plan_count cells but rebuilt plan has ${#CELLS[@]} (fabric gate mismatch?)" >&2
        exit 1
    fi
    echo "reusing frozen plan $plan_path"
fi

# platform script precheck (scripts own their docker lease)
missing_scripts=""
[ -x "$avalanche_run" ] || missing_scripts="$missing_scripts avalanche:$avalanche_run"
[ -x "$besu_run" ] || missing_scripts="$missing_scripts besu:$besu_run"
if [ "$fabric_included" -eq 1 ]; then
    [ -x "$fabric_run" ] || missing_scripts="$missing_scripts fabric:$fabric_run"
fi
if [ -n "$missing_scripts" ]; then
    echo "run-all: missing platform scripts:$missing_scripts" >&2
    exit 1
fi

size_violation=0
io_failure=0
conflict_hit=0
cell_failures=0
cutoff_hit=0

reset_tracked_cell() {
    # Replace the tracked cell as a unit: stale copies from a previous
    # attempt must never survive into the published results.
    local dst
    dst="$(cell_dir_for "$results_dir/runs" "$1")"
    rm -rf "$dst"
}

copy_compact_artifacts() {
    local cell="$1"
    local src dst f size rc=0
    src="$(cell_dir_for "$run_dir" "$cell")"
    dst="$(cell_dir_for "$results_dir/runs" "$cell")"
    for f in manifest.json run-summary.json node-metrics.csv; do
        if [ -f "$src/$f" ]; then
            size="$(file_size "$src/$f")"
            if [ "$size" -ge "$size_limit_bytes" ]; then
                echo "run-all: $src/$f is $size bytes (>= ${MAX_TRACKED_KB} KiB), not copied to results" >&2
                size_violation=1
            else
                mkdir -p "$dst" || rc=1
                cp "$src/$f" "$dst/$f" || { echo "run-all: failed to copy $src/$f to $dst/$f" >&2; rc=1; }
            fi
        fi
    done
    if [ -f "$src/raw-events.jsonl" ]; then
        local archive_cell
        archive_cell="$(cell_dir_for "$archive_dir" "$cell")"
        mkdir -p "$archive_cell" || rc=1
        cp "$src/raw-events.jsonl" "$archive_cell/raw-events.jsonl" || { echo "run-all: failed to archive $src/raw-events.jsonl to $archive_cell/raw-events.jsonl" >&2; rc=1; }
    fi
    return $rc
}

invoke_platform() {
    local profile="$1" mode="$2" out_dir="$3"
    local fault_args=()
    if [ "$mode" = "kill1" ]; then
        fault_args=(--fault-offset-sec "$fault_offset" --fault-duration-sec "$fault_duration")
    fi
    case "$profile" in
        avalanche-snow32)
            "$avalanche_run" snow32 "$mode" "$trace_dir" "$out_dir" --preset "$preset" "${fault_args[@]}" ;;
        avalanche-snow43)
            "$avalanche_run" snow43 "$mode" "$trace_dir" "$out_dir" --preset "$preset" "${fault_args[@]}" ;;
        besu-qbft)
            "$besu_run" "$mode" "$trace_dir" "$out_dir" --preset "$preset" "${fault_args[@]}" ;;
        fabric-raft)
            "$fabric_run" raft "$mode" "$trace_dir" "$out_dir" --preset "$preset" "${fault_args[@]}" ;;
        fabric-smartbft)
            "$fabric_run" smartbft "$mode" "$trace_dir" "$out_dir" --preset "$preset" "${fault_args[@]}" ;;
        *)
            echo "run-all: unknown profile $profile" >&2
            return 2 ;;
    esac
}

total_cells="${#CELLS[@]}"
index=0
for cell in "${CELLS[@]}"; do
    index=$((index + 1))
    now_epoch="$(date +%s)"
    elapsed_min=$(( (now_epoch - start_epoch) / 60 ))
    if [ "$elapsed_min" -ge "$cutoff_minutes" ]; then
        echo "run-all: cutoff ${cutoff_minutes}m reached after ${elapsed_min}m at cell $index/$total_cells; stopping launches, aggregating partial matrix"
        cutoff_hit=1
        break
    fi
    profile="$(cell_profile "$cell")"; mode="$(cell_mode "$cell")"; repeat="$(cell_repeat "$cell")"
    out_dir="$(cell_dir_for "$run_dir" "$cell")"
    decide_cell "$run_dir" "$cell"
    echo "[$index/$total_cells] $profile $mode rep-$repeat decision=$DECISION ($DECISION_REASON)"
    case "$DECISION" in
        conflict)
            echo "run-all: provenance conflict at $profile $mode rep-$repeat: $DECISION_REASON; stopping launches (cell is never rewritten)" >&2
            conflict_hit=1
            break ;;
        skip)
            reset_tracked_cell "$cell"
            copy_compact_artifacts "$cell" || io_failure=1
            continue ;;
        retry)
            archive_attempt "$out_dir" || io_failure=1 ;;
    esac
    reset_tracked_cell "$cell"
    mkdir -p "$out_dir" || io_failure=1
    cell_started_epoch="$(date +%s)"
    if invoke_platform "$profile" "$mode" "$out_dir"; then
        rc=0
    else
        rc=$?
    fi
    cell_elapsed=$(( $(date +%s) - cell_started_epoch ))
    if [ "$rc" -ne 0 ]; then
        echo "[$index/$total_cells] $profile $mode rep-$repeat platform exit=$rc after ${cell_elapsed}s (recorded; continuing)"
        cell_failures=$((cell_failures + 1))
    else
        echo "[$index/$total_cells] $profile $mode rep-$repeat done in ${cell_elapsed}s"
    fi
    copy_compact_artifacts "$cell" || io_failure=1
done

if [ "$cutoff_hit" -eq 1 ]; then
    echo "run-all: cutoff reached; remaining cells are missing and will be listed by aggregate"
fi

echo "run-all: aggregating plan=$plan_path runs=$run_dir out=$results_dir archive=$archive_dir"
agg_rc=0
if [ -n "${SEMINAR_AGGREGATE_CMD:-}" ]; then
    "$SEMINAR_AGGREGATE_CMD" --plan "$plan_path" --runs-dir "$run_dir" --out-dir "$results_dir" \
        --archive-dir "$archive_dir" --max-tracked-kb "$MAX_TRACKED_KB" || agg_rc=$?
else
    (cd "$SCRIPT_DIR" && go run ./cmd/aggregate --plan "$plan_path" --runs-dir "$run_dir" --out-dir "$results_dir" \
        --archive-dir "$archive_dir" --max-tracked-kb "$MAX_TRACKED_KB") || agg_rc=$?
fi

if [ "$size_violation" -ne 0 ]; then
    echo "run-all: tracked-size violations occurred" >&2
    exit 1
fi
if [ "$io_failure" -ne 0 ]; then
    echo "run-all: artifact copy/archive I/O failures occurred; refusing to declare success" >&2
    exit 1
fi
if [ "$conflict_hit" -ne 0 ]; then
    echo "run-all: provenance conflict(s) occurred; see aggregate summary" >&2
    exit 1
fi
if [ "$agg_rc" -ne 0 ]; then
    echo "run-all: aggregate exit=$agg_rc (see $results_dir/summary.json)" >&2
    exit 1
fi
echo "run-all: complete. summary: $results_dir/summary.json, summary.md, charts/, raw-digests.json; raw archive: $archive_dir"
exit 0
