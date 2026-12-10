#!/usr/bin/env bash
# run-v2.sh - isolated v2 seminar orchestrator (issues #142 / Wave 2).
#
# Freezes run-plan.json, runs the v2 matrix sequentially through the
# platform run.sh scripts (which own their docker lease; this script
# never wraps them in a second lease), publishes compact artifacts to
# <out>/runs/<rel_dir>, archives raw logs outside <out>, enforces the
# whole-host N=10 guard, a hard local cutoff with an in-flight watchdog,
# checkpoint/resume, and a global seminar.bench docker cleanliness check.
# v1 paths (results/, run-all.sh, report/aggregate.go) are read-only:
# any --out/--archive-dir overlapping them is rejected before writes.
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LEASE_SCRIPT="${SEMINAR_DOCKER_LEASE:-$SCRIPT_DIR/scripts/docker-lease.sh}"

usage() {
    cat <<'EOF'
usage: run-v2.sh [options]

  --preset mech90|smoke          preset (default: mech90; fault 30+30s,
                                 smoke fault 6+6s)
  --repeats N                    repeats per cell (default: 2)
  --only-exp A|B|C|all           experiment subset (default: all)
  --out DIR                      v2 output dir (default: results-v2)
  --archive-dir DIR              raw archive dir (default: .archive/v2-<run_id>)
  --v1-results DIR               v1 results dir passed to the reporter
                                 (default: results)
  --v1-archive-dir DIR           v1 archive dir passed to the reporter (optional)
  --cutoff-local HH:MM           hard local deadline (default: 07:00;
                                 resolved once at plan creation, frozen on resume)
  --deadline-rfc3339 TS          explicit RFC3339 deadline (alternative to
                                 --cutoff-local; mainly for tests)
  --aggregation-reserve-sec N    seconds reserved for reporting after the
                                 hard cutoff (default: 120)
  --min-launch-margin-sec N      do not launch a cell when its start would
                                 leave less than N seconds to the deadline
                                 (default: 180 mech90, 30 smoke)
  --resume [RUN_ID]              resume the frozen plan in --out (skips valid
                                 and failed_measurement cells forever, retries
                                 failed_preflight, keeps frozen deadline and
                                 the persisted swap baseline)
  --run-id ID                    run_id for a fresh plan (default: generated)
  --dry-run                      write canonical root files, print the plan, exit 0

Environment overrides (mainly for tests/mocks):
  SEMINAR_V2_AVALANCHE_RUN_SH / SEMINAR_V2_BESU_RUN_SH / SEMINAR_V2_FABRIC_RUN_SH
  SEMINAR_V2_TRACEGEN_CMD      trace generator executable (--preset/--out)
  SEMINAR_V2_REPORT_CMD        v2 reporter executable (canonical v2report args)
  SEMINAR_V2_HOST_SAMPLER_CMD  host sampler executable, called with the CSV path;
                               must append/write timestamp_unix,host_cpu_pct,swap_used_kb rows
  SEMINAR_V2_MEMINFO_FILE      meminfo source for the swap baseline (default: /proc/meminfo)
  SEMINAR_V2_PROC_STAT_FILE    stat source for the builtin sampler (default: /proc/stat)
  SEMINAR_V2_TRACE_SEED        tracegen seed (default: 20261209, frozen trace reused on resume)
  SEMINAR_V2_WATCHDOG_GRACE_SEC  SIGTERM grace before SIGKILL at hard stop (default: 15)
  SEMINAR_V2_DOCKER_CMD        docker binary (default: docker from PATH)
  SEMINAR_V2_NOW_UNIX          fixed "now" for deadline resolution / timestamps
  SEMINAR_V2_RUN_ID            fresh run_id override
  SEMINAR_V2_SKIP_DOCKER_CHECK=1  skip global docker checks (dry/test only)
EOF
}

# --- argument parsing ----------------------------------------------------------

preset="mech90"; preset_set=0
repeats=2; repeats_set=0
only_exp="all"; only_exp_set=0
out_dir=""
archive_dir=""; archive_set=0
v1_results=""; v1_archive_dir=""; v1_archive_set=0
cutoff_local=""; cutoff_set=0
deadline_rfc=""; deadline_rfc_set=0
reserve_sec=""
margin_sec=""; margin_set=0
dry_run=0
resume_flag=0; resume_id=""
run_id_arg=""

need_value() { [ $# -ge 2 ] || { echo "run-v2: $1 needs a value" >&2; exit 2; }; }

while [ $# -gt 0 ]; do
    case "$1" in
        --preset) need_value "$1" "$@"; preset="$2"; preset_set=1; shift 2 ;;
        --preset=*) preset="${1#*=}"; preset_set=1; shift ;;
        --repeats) need_value "$1" "$@"; repeats="$2"; repeats_set=1; shift 2 ;;
        --repeats=*) repeats="${1#*=}"; repeats_set=1; shift ;;
        --only-exp) need_value "$1" "$@"; only_exp="$2"; only_exp_set=1; shift 2 ;;
        --only-exp=*) only_exp="${1#*=}"; only_exp_set=1; shift ;;
        --out|--out-dir) need_value "$1" "$@"; out_dir="$2"; shift 2 ;;
        --out=*|--out-dir=*) out_dir="${1#*=}"; shift ;;
        --archive-dir) need_value "$1" "$@"; archive_dir="$2"; archive_set=1; shift 2 ;;
        --archive-dir=*) archive_dir="${1#*=}"; archive_set=1; shift ;;
        --v1-results) need_value "$1" "$@"; v1_results="$2"; shift 2 ;;
        --v1-results=*) v1_results="${1#*=}"; shift ;;
        --v1-archive-dir) need_value "$1" "$@"; v1_archive_dir="$2"; v1_archive_set=1; shift 2 ;;
        --v1-archive-dir=*) v1_archive_dir="${1#*=}"; v1_archive_set=1; shift ;;
        --cutoff-local) need_value "$1" "$@"; cutoff_local="$2"; cutoff_set=1; shift 2 ;;
        --cutoff-local=*) cutoff_local="${1#*=}"; cutoff_set=1; shift ;;
        --deadline-rfc3339) need_value "$1" "$@"; deadline_rfc="$2"; deadline_rfc_set=1; shift 2 ;;
        --deadline-rfc3339=*) deadline_rfc="${1#*=}"; deadline_rfc_set=1; shift ;;
        --aggregation-reserve-sec) need_value "$1" "$@"; reserve_sec="$2"; shift 2 ;;
        --aggregation-reserve-sec=*) reserve_sec="${1#*=}"; shift ;;
        --min-launch-margin-sec|--launch-margin-sec) need_value "$1" "$@"; margin_sec="$2"; margin_set=1; shift 2 ;;
        --min-launch-margin-sec=*|--launch-margin-sec=*) margin_sec="${1#*=}"; margin_set=1; shift ;;
        --run-id) need_value "$1" "$@"; run_id_arg="$2"; shift 2 ;;
        --run-id=*) run_id_arg="${1#*=}"; shift ;;
        --resume)
            resume_flag=1
            if [ $# -ge 2 ]; then
                case "$2" in
                    --*) ;;
                    *) resume_id="$2"; shift ;;
                esac
            fi
            shift ;;
        --resume=*) resume_flag=1; resume_id="${1#*=}"; shift ;;
        --dry-run) dry_run=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "run-v2: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

case "$preset" in
    mech90) fault_offset=30; fault_duration=30; default_margin=180 ;;
    smoke) fault_offset=6; fault_duration=6; default_margin=30 ;;
    *) echo "run-v2: --preset must be mech90|smoke, got: $preset" >&2; exit 2 ;;
esac
case "$repeats" in
    ''|*[!0-9]*) echo "run-v2: --repeats must be a positive integer" >&2; exit 2 ;;
esac
[ "$repeats" -ge 1 ] || { echo "run-v2: --repeats must be >= 1" >&2; exit 2; }
case "$only_exp" in
    all|ALL|All) only_exp="all" ;;
    a|A) only_exp="A" ;;
    b|B) only_exp="B" ;;
    c|C) only_exp="C" ;;
    *) echo "run-v2: --only-exp must be A|B|C|all, got: $only_exp" >&2; exit 2 ;;
esac
if [ "$cutoff_set" -eq 1 ]; then
    case "$cutoff_local" in
        [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;;
        *) echo "run-v2: --cutoff-local must be HH:MM (00:00-23:59), got: $cutoff_local" >&2; exit 2 ;;
    esac
fi
if [ -z "$reserve_sec" ]; then reserve_sec="${SEMINAR_V2_AGGREGATION_RESERVE_SEC:-120}"; fi
case "$reserve_sec" in ''|*[!0-9]*) echo "run-v2: --aggregation-reserve-sec must be a non-negative integer" >&2; exit 2 ;; esac
if [ -z "$margin_sec" ]; then margin_sec="${SEMINAR_V2_MIN_LAUNCH_MARGIN_SEC:-$default_margin}"; fi
case "$margin_sec" in ''|*[!0-9]*) echo "run-v2: --min-launch-margin-sec must be a non-negative integer" >&2; exit 2 ;; esac

DOCKER_BIN="${SEMINAR_V2_DOCKER_CMD:-docker}"
export SEMINAR_V2_DOCKER_BIN="$DOCKER_BIN"
avalanche_run="${SEMINAR_V2_AVALANCHE_RUN_SH:-${SEMINAR_AVALANCHE_RUN_SH:-$SCRIPT_DIR/avalanche/run.sh}}"
besu_run="${SEMINAR_V2_BESU_RUN_SH:-${SEMINAR_BESU_RUN_SH:-$SCRIPT_DIR/besu/run.sh}}"
fabric_run="${SEMINAR_V2_FABRIC_RUN_SH:-${SEMINAR_FABRIC_RUN_SH:-$SCRIPT_DIR/fabric/run.sh}}"
tracegen_cmd="${SEMINAR_V2_TRACEGEN_CMD:-${SEMINAR_TRACEGEN_CMD:-}}"
report_cmd="${SEMINAR_V2_REPORT_CMD:-${SEMINAR_V2REPORT_CMD:-${SEMINAR_REPORT_CMD:-}}}"
meminfo_file="${SEMINAR_V2_MEMINFO_FILE:-/proc/meminfo}"

SCRIPT_DIR_REAL="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$SCRIPT_DIR" 2>/dev/null || printf '%s' "$SCRIPT_DIR")"
PROTECTED=(
    "$SCRIPT_DIR_REAL/results"
    "$SCRIPT_DIR_REAL/run-all.sh"
    "$SCRIPT_DIR_REAL/report/aggregate.go"
)

abs_path() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *) printf '%s/%s' "$PWD" "$1" ;;
    esac
}

out_dir="$(abs_path "${out_dir:-$SCRIPT_DIR/results-v2}")"
v1_results="$(abs_path "${v1_results:-$SCRIPT_DIR/results}")"
if [ "$v1_archive_set" -eq 1 ]; then v1_archive_dir="$(abs_path "$v1_archive_dir")"; fi
if [ "$archive_set" -eq 1 ]; then archive_dir="$(abs_path "$archive_dir")"; fi
avalanche_run="$(abs_path "$avalanche_run")"
besu_run="$(abs_path "$besu_run")"
fabric_run="$(abs_path "$fabric_run")"
case "$tracegen_cmd" in /*|'') ;; *) tracegen_cmd="$(abs_path "$tracegen_cmd")" ;; esac
case "$report_cmd" in /*|'') ;; *) report_cmd="$(abs_path "$report_cmd")" ;; esac

# Supplied v1 locations are read-only too, exactly like the built-in tree.
PROTECTED+=("$v1_results")
if [ "$v1_archive_set" -eq 1 ]; then
    PROTECTED+=("$v1_archive_dir")
fi

# --- small helpers -------------------------------------------------------------

now_unix() {
    if [ -n "${SEMINAR_V2_NOW_UNIX:-}" ]; then
        printf '%s' "$SEMINAR_V2_NOW_UNIX"
    else
        date +%s
    fi
}

# Single cohesive path-safety boundary. Canonicalizes a candidate
# component-wise (following symlinks in the existing prefix, appending
# any nonexistent suffix lexically; symlink loops fail), then requires:
# candidate == / under the required root (when given, "-" skips) AND
# candidate does not equal / contain / sit under any protected path.
# Exits the script with status 2 on any violation (before writes).
guard_path() {
    local candidate="$1" root="$2" label="$3"
    shift 3
    if ! python3 - "$candidate" "$root" "$@" <<'PY'
import os, sys
candidate, root = sys.argv[1], sys.argv[2]
protected = sys.argv[3:]

def canon(p):
    if not os.path.isabs(p):
        p = os.path.join(os.getcwd(), p)
    parts = [x for x in p.split(os.sep)]
    queue = [x for x in parts if x != ""]
    cur = os.sep
    links = 0
    while queue:
        comp = queue.pop(0)
        if comp == ".":
            continue
        if comp == "..":
            cur = os.path.dirname(cur) or os.sep
            continue
        cand = os.path.join(cur, comp)
        if os.path.islink(cand):
            links += 1
            if links > 40:
                raise OSError("symlink loop (ELOOP)")
            target = os.readlink(cand)
            if os.path.isabs(target):
                cur = os.sep
            queue = [x for x in target.split(os.sep) if x != ""] + queue
            continue
        cur = cand
    return cur

def under(child, parent):
    if child == parent:
        return True
    return child.startswith(parent.rstrip("/") + "/")

try:
    cand_c = canon(candidate)
    root_c = canon(root) if root != "-" else None
    prot_c = [canon(p) for p in protected]
except OSError as e:
    print(f"unsafe path {candidate!r}: {e}", file=sys.stderr)
    sys.exit(1)
if root_c is not None and not under(cand_c, root_c):
    print(f"path {candidate!r} (canonical {cand_c!r}) is not under required root {root_c!r}", file=sys.stderr)
    sys.exit(1)
for p in prot_c:
    if under(cand_c, p) or under(p, cand_c):
        print(f"path {candidate!r} (canonical {cand_c!r}) overlaps protected v1 path {p!r}", file=sys.stderr)
        sys.exit(1)
sys.exit(0)
PY
    then
        echo "run-v2: refusing $label path '$candidate'" >&2
        exit 2
    fi
}

# Reject (exit 2, before any write) any candidate overlapping a protected
# v1 path (built-in results tree or supplied --v1-results/--v1-archive-dir).
check_not_protected() {
    guard_path "$1" "-" "$2" "${PROTECTED[@]}"
}

reject_symlink_entries() {
    # Before any write: no pre-existing symlink entry anywhere inside
    # the owned out/archive trees (the roots themselves may be safe
    # aliases already canonical-guarded). The walk never dereferences
    # entries (followlinks stays off); traversal errors fail closed.
    local root="$1" label="$2"
    if [ -L "$root" ] && [ ! -e "$root" ]; then
        echo "run-v2: refusing $label '$root' (dangling symlink)" >&2
        exit 2
    fi
    [ -e "$root" ] || return 0
    if ! python3 - "$root" "$label" <<'PY'
import os, sys
root, label = sys.argv[1], sys.argv[2]
bad = []
def onerr(e):
    raise e
for dirpath, dirs, files in os.walk(root, onerror=onerr):
    for name in dirs + files:
        p = os.path.join(dirpath, name)
        if os.path.islink(p):
            bad.append(p)
if bad:
    for p in bad:
        print(f"run-v2: refusing {label} {root!r}: pre-existing symlink entry {p!r}", file=sys.stderr)
    sys.exit(1)
PY
    then
        echo "run-v2: refusing $label path '$root' (symlink entry or traversal error)" >&2
        exit 2
    fi
}

check_roots_disjoint_and_tmpdir() {
    # --out and --archive-dir must be disjoint (raw evidence stays out
    # of the published tree), and an explicitly set TMPDIR/GOTMPDIR
    # must not point into a protected or owned tree.
    if ! python3 - "$out_dir" "$archive_dir" "${PROTECTED[@]}" <<'PY'
import os, sys
out = os.path.realpath(sys.argv[1])
arch = os.path.realpath(sys.argv[2])
protected = [os.path.realpath(p) for p in sys.argv[3:]]
def under(child, parent):
    return child == parent or child.startswith(parent.rstrip("/") + "/")
if under(out, arch) or under(arch, out):
    print(f"run-v2: refusing overlapping --out {out!r} and --archive-dir {arch!r}", file=sys.stderr)
    sys.exit(1)
for var in ("TMPDIR", "GOTMPDIR"):
    val = os.environ.get(var, "")
    if not val:
        continue
    cand = os.path.realpath(val)
    # Protected trees: both ancestry directions (a temp root that is
    # an ancestor of v1 would put temp writes inside the v1 tree's
    # parent chain / alongside it, and vice versa).
    if any(under(cand, t) or under(t, cand) for t in protected):
        print(f"run-v2: refusing {var}={val!r}: overlaps protected/owned path (either ancestry direction)", file=sys.stderr)
        sys.exit(1)
    # Owned roots: only equality/descendant (temp writes actually
    # landing inside out/archive). A temp dir that is merely a parent
    # of out/archive does not put temporary writes inside either.
    if any(under(cand, t) for t in (out, arch)):
        print(f"run-v2: refusing {var}={val!r}: overlaps protected/owned path (either ancestry direction)", file=sys.stderr)
        sys.exit(1)
PY
    then
        exit 2
    fi
}

json_get() {
    local file="$1" key="$2"
    [ -f "$file" ] || return 0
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
}

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g; s/\t/ /g' | tr '\n' ' '
}

sha256_of() {
    sha256sum "$1" 2>/dev/null | awk '{print $1}'
}

read_swap_used_kb() {
    python3 - "$meminfo_file" <<'PY' 2>/dev/null || true
import sys
total = free = None
try:
    for line in open(sys.argv[1]):
        if line.startswith("SwapTotal:"):
            total = int(line.split()[1])
        elif line.startswith("SwapFree:"):
            free = int(line.split()[1])
except Exception:
    sys.exit(0)
if total is not None and free is not None and total >= 0 and free >= 0 and free <= total:
    print(total - free)
PY
}

# --- v1 protection (before any writes/deletes) ---------------------------------

check_not_protected "$out_dir" "--out"
if [ "$archive_set" -eq 1 ]; then
    check_not_protected "$archive_dir" "--archive-dir"
fi

# --- plan cell matrix ------------------------------------------------------------
# CELLS_R entries: cell_id|exp|profile|nodes|batch_timeout|mode|repeat|conditional(1/0)|rel_dir

CELLS_R=()

add_cell() {
    local exp="$1" profile="$2" nodes="$3" bt="$4" mode="$5" repeat="$6" cond="$7"
    local rel cell_id
    rel="$exp/$profile/n$nodes/$mode/rep-$repeat"
    if [ "$profile" = "fabric-raft" ]; then
        cell_id="$exp/$profile/n$nodes/bt200ms/$mode/rep-$repeat"
    else
        cell_id="$rel"
    fi
    CELLS_R+=("$cell_id|$exp|$profile|$nodes|$bt|$mode|$repeat|$cond|$rel")
}

# fabric-smartbft keeps the platform genesis BatchTimeout default (2s);
# its 200ms RequestBatchMaxInterval is a separate setting and is never
# passed as a Raft BatchTimeout. fabric-raft is the bt=200ms treatment.
build_cells() {
    CELLS_R=()
    local r mode profile bt
    local modes=(baseline rtt50 kill1)
    if [ "$only_exp" = "all" ] || [ "$only_exp" = "A" ]; then
        for r in $(seq 1 "$repeats"); do
            for mode in "${modes[@]}"; do
                add_cell exp_a fabric-raft 4 200ms "$mode" "$r" 0
            done
        done
    fi
    if [ "$only_exp" = "all" ] || [ "$only_exp" = "B" ]; then
        for r in $(seq 1 "$repeats"); do
            for profile in avalanche-snow32 avalanche-snow43 besu-qbft fabric-raft fabric-smartbft; do
                case "$profile" in
                    fabric-raft) bt="200ms" ;;
                    fabric-smartbft) bt="2s" ;;
                    *) bt="na" ;;
                esac
                add_cell exp_b "$profile" 4 "$bt" kill2 "$r" 0
            done
        done
    fi
    if [ "$only_exp" = "all" ] || [ "$only_exp" = "C" ]; then
        # EVM scale at N=4, then fabric smartbft at orderers=4 (raft N=4 is
        # reused from exp_a under "all"; included here only for --only-exp C).
        for r in $(seq 1 "$repeats"); do
            for profile in avalanche-snow43 besu-qbft; do
                for mode in "${modes[@]}"; do
                    add_cell exp_c "$profile" 4 na "$mode" "$r" 0
                done
            done
        done
        for r in $(seq 1 "$repeats"); do
            for mode in "${modes[@]}"; do
                add_cell exp_c fabric-smartbft 4 2s "$mode" "$r" 0
            done
        done
        if [ "$only_exp" = "C" ]; then
            for r in $(seq 1 "$repeats"); do
                for mode in "${modes[@]}"; do
                    add_cell exp_c fabric-raft 4 200ms "$mode" "$r" 0
                done
            done
        fi
        # N=7 block (whole-host guard evidence): EVM then fabric orderers=7.
        for r in $(seq 1 "$repeats"); do
            for profile in avalanche-snow43 besu-qbft; do
                for mode in "${modes[@]}"; do
                    add_cell exp_c "$profile" 7 na "$mode" "$r" 0
                done
            done
        done
        for r in $(seq 1 "$repeats"); do
            for profile in fabric-raft fabric-smartbft; do
                case "$profile" in
                    fabric-raft) bt="200ms" ;;
                    *) bt="2s" ;;
                esac
                for mode in "${modes[@]}"; do
                    add_cell exp_c "$profile" 7 "$bt" "$mode" "$r" 0
                done
            done
        done
        # Conditional EVM N=10 block (gated by n10-guard.json).
        for r in $(seq 1 "$repeats"); do
            for profile in avalanche-snow43 besu-qbft; do
                for mode in "${modes[@]}"; do
                    add_cell exp_c "$profile" 10 na "$mode" "$r" 1
                done
            done
        done
    fi
}

cell_field() {
    # cell_field <record> <1-based field>
    printf '%s' "$1" | cut -d'|' -f"$2"
}

# --- deadline resolution (once, at fresh plan creation) ------------------------

resolve_deadline_fresh() {
    local mode value
    if [ "$deadline_rfc_set" -eq 1 ]; then
        mode="rfc"; value="$deadline_rfc"
    elif [ "$cutoff_set" -eq 1 ]; then
        mode="cutoff"; value="$cutoff_local"
    else
        mode="cutoff"; value="07:00"
    fi
    local out
    out="$(python3 - "$mode" "$value" "$(now_unix)" <<'PY'
import datetime, sys, time
try:
    time.tzset()
except Exception:
    pass
mode, value, now = sys.argv[1], sys.argv[2], int(sys.argv[3])
if mode == "rfc":
    s = value.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    dt = datetime.datetime.fromisoformat(s)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.datetime.now().astimezone().tzinfo)
    cand = dt.astimezone()
else:
    hh, mm = (int(x) for x in value.split(":"))
    now_dt = datetime.datetime.fromtimestamp(now).astimezone()
    d0 = now_dt.date()
    if time.mktime(time.struct_time((d0.year, d0.month, d0.day, hh, mm, 0, 0, 0, -1))) <= now: d0 += datetime.timedelta(days=1)
    cand = datetime.datetime.fromtimestamp(time.mktime(time.struct_time((d0.year, d0.month, d0.day, hh, mm, 0, 0, 0, -1)))).astimezone()
print(cand.isoformat(timespec="seconds"))
print(int(cand.timestamp()))
PY
)" || { echo "run-v2: could not resolve deadline from mode=$mode value=$value" >&2; exit 2; }
    DEADLINE_RFC="$(printf '%s\n' "$out" | sed -n '1p')"
    DEADLINE_UNIX="$(printf '%s\n' "$out" | sed -n '2p')"
    case "$DEADLINE_UNIX" in ''|*[!0-9-]*)
        echo "run-v2: deadline resolution failed" >&2; exit 2 ;;
    esac
}

# --- canonical root files ---------------------------------------------------------

plan_path="$out_dir/run-plan.json"
host_info_path="$out_dir/host-info.json"
guard_path="$out_dir/n10-guard.json"
cutoff_path="$out_dir/cutoff-state.json"

write_plan_fresh() {
    local cells_tsv
    cells_tsv="$(printf '%s\n' "${CELLS_R[@]}")"
    PLAN_SHA256="$(V2_CELLS_TSV="$cells_tsv" python3 - "$plan_path" "$run_id" "$preset" "$repeats" "$only_exp" "$DEADLINE_RFC" "$DEADLINE_UNIX" "$reserve_sec" <<'PY'
import hashlib, json, os, sys
out_path, run_id, preset, repeats, only_exp, dl_rfc, dl_unix, reserve = sys.argv[1:9]
cells = []
for line in os.environ.get("V2_CELLS_TSV", "").splitlines():
    if not line.strip():
        continue
    p = line.split("|")
    cells.append({
        "cell_id": p[0], "exp": p[1], "profile": p[2], "nodes": int(p[3]),
        "batch_timeout": p[4], "mode": p[5], "repeat": int(p[6]),
        "conditional_n10": p[7] == "1", "rel_dir": p[8],
    })
body = {
    "schema_version": 2,
    "run_id": run_id,
    "preset": preset,
    "repeats": int(repeats),
    "only_exp": only_exp,
    "deadline_local_rfc3339": dl_rfc,
    "deadline_unix": int(dl_unix),
    "aggregation_reserve_sec": int(reserve),
    "cells": cells,
}
canon = json.dumps(body, sort_keys=True, separators=(",", ":")).encode()
sha = hashlib.sha256(canon).hexdigest()
plan = {
    "schema_version": 2,
    "plan_sha256": sha,
    "run_id": body["run_id"],
    "preset": body["preset"],
    "repeats": body["repeats"],
    "only_exp": body["only_exp"],
    "deadline_local_rfc3339": body["deadline_local_rfc3339"],
    "deadline_unix": body["deadline_unix"],
    "aggregation_reserve_sec": body["aggregation_reserve_sec"],
    "cells": cells,
}
import tempfile
_fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(out_path)), prefix=".runv2-", suffix=".tmp")
os.close(_fd)
with open(tmp, "w") as f:
    json.dump(plan, f, indent=2)
    f.write("\n")
os.replace(tmp, out_path)
print(sha)
PY
)" || { echo "run-v2: failed to write run-plan.json" >&2; exit 1; }
}

verify_plan_sha() {
    python3 - "$plan_path" <<'PY'
import hashlib, json, sys
try:
    plan = json.load(open(sys.argv[1]))
except Exception as e:
    print(f"bad plan: {e}", file=sys.stderr)
    sys.exit(1)
claimed = plan.pop("plan_sha256", "")
canon = json.dumps(plan, sort_keys=True, separators=(",", ":")).encode()
actual = hashlib.sha256(canon).hexdigest()
if not claimed or claimed != actual:
    print(f"plan_sha256 mismatch (claimed={claimed!r} actual={actual!r})", file=sys.stderr)
    sys.exit(1)
PY
}

derive_counts_from_plan() {
    local out
    out="$(python3 - "$plan_path" <<'PY'
import json, sys
try:
    cells = json.load(open(sys.argv[1])).get("cells", [])
except Exception:
    print("0 0 0 0")
    sys.exit(0)
n7 = sum(1 for c in cells if c.get("nodes") == 7)
cond = sum(1 for c in cells if c.get("conditional_n10"))
total = len(cells)
mand = total - cond
print(f"{n7} {cond} {total} {mand}")
PY
)"
    N7_EXPECTED="$(printf '%s' "$out" | awk '{print $1}')"
    COND_COUNT="$(printf '%s' "$out" | awk '{print $2}')"
    TOTAL_COUNT="$(printf '%s' "$out" | awk '{print $3}')"
    MAND_COUNT="$(printf '%s' "$out" | awk '{print $4}')"
}

load_plan_cells() {
    local out line
    out="$(python3 - "$plan_path" <<'PY'
import json, re, sys
try:
    cells = json.load(open(sys.argv[1])).get("cells", [])
except Exception as e:
    print(f"unreadable plan: {e}", file=sys.stderr); sys.exit(1)
pat = re.compile(r"^(exp_a|exp_b|exp_c)/(avalanche-snow32|avalanche-snow43|besu-qbft|fabric-raft|fabric-smartbft)/n(4|7|10)/(baseline|rtt50|kill1|kill2)/rep-([1-9][0-9]*)$")
if not cells:
    print("plan has no cells", file=sys.stderr); sys.exit(1)
for c in cells:
    rel = str(c.get("rel_dir", ""))
    m = pat.match(rel)
    if not m:
        print(f"unsafe rel_dir {rel!r}", file=sys.stderr); sys.exit(1)
    exp_p, prof_p, nodes_p, mode_p, rep_p = m.groups()
    if (c.get("exp") != exp_p or c.get("profile") != prof_p or str(c.get("nodes")) != nodes_p
            or c.get("mode") != mode_p or str(c.get("repeat")) != rep_p):
        print(f"cell fields inconsistent with rel_dir {rel!r}", file=sys.stderr); sys.exit(1)
    want_id = rel
    if prof_p == "fabric-raft":
        want_id = f"{exp_p}/{prof_p}/n{nodes_p}/bt200ms/{mode_p}/rep-{rep_p}"
    if c.get("cell_id") != want_id:
        print(f"cell_id inconsistent with rel_dir {rel!r}", file=sys.stderr); sys.exit(1)
    if bool(c.get("conditional_n10")) != (nodes_p == "10"):
        print(f"conditional_n10 inconsistent with rel_dir {rel!r}", file=sys.stderr); sys.exit(1)
    print("|".join([
        str(c.get("cell_id", "")), str(c.get("exp", "")), str(c.get("profile", "")),
        str(c.get("nodes", "")), str(c.get("batch_timeout", "")), str(c.get("mode", "")),
        str(c.get("repeat", "")), "1" if c.get("conditional_n10") else "0",
        rel,
    ]))
PY
)" || { echo "run-v2: frozen plan cells failed validation; refusing to resume" >&2; exit 1; }
    CELLS_R=()
    while IFS= read -r line; do
        [ -n "$line" ] && CELLS_R+=("$line")
    done <<< "$out"
    if [ "${#CELLS_R[@]}" -eq 0 ]; then
        echo "run-v2: frozen plan has no cells; refusing to resume" >&2
        exit 1
    fi
}

write_host_info() {
    local started_rfc
    started_rfc="$(python3 - "$(now_unix)" <<'PY'
import datetime, sys, time
try:
    time.tzset()
except Exception:
    pass
print(datetime.datetime.fromtimestamp(int(sys.argv[1])).astimezone().isoformat(timespec="seconds"))
PY
)"
    local cpu_model cpu_count mem_total docker_v git_sha kernel tz_name hostname
    cpu_model="$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^ *//; s/ *$//' || true)"
    cpu_count="$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || true)"
    mem_total="$(awk '/^MemTotal:/{print $2}' "$meminfo_file" 2>/dev/null || true)"
    docker_v=""
    if command -v "$DOCKER_BIN" >/dev/null 2>&1 || [ -x "$DOCKER_BIN" ]; then
        docker_v="$(timeout 5 "$DOCKER_BIN" --version 2>/dev/null || true)"
    fi
    git_sha="$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || true)"
    kernel="$(uname -sr 2>/dev/null || true)"
    tz_name="$(date +%Z 2>/dev/null || true)"
    hostname="$(hostname 2>/dev/null || true)"
    python3 - "$host_info_path" "$run_id" "$started_rfc" "$cpu_model" "$cpu_count" "$mem_total" "$docker_v" "$git_sha" "$kernel" "$tz_name" "$hostname" "$archive_dir" "$PLAN_SHA256" <<'PY'
import json, os, sys
(p, run_id, started, cpu_model, cpu_count, mem_total, docker_v, sha, kernel, tz, host, arch_dir, plan_sha) = sys.argv[1:14]
def num_or_null(v):
    try:
        return int(v)
    except Exception:
        return None
def str_or_null(v):
    return v if v else None
data = {
    "schema_version": 2,
    "run_id": run_id,
    "base_sha": str_or_null(sha),
    "started_at_rfc3339": started,
    "timezone": str_or_null(tz),
    "cpu_model": str_or_null(cpu_model),
    "cpu_count": num_or_null(cpu_count),
    "ram_total_kb": num_or_null(mem_total),
    "docker_version": str_or_null(docker_v),
    "kernel": str_or_null(kernel),
    "hostname": str_or_null(host), "archive_dir": os.path.realpath(arch_dir) if arch_dir else None, "plan_sha256": plan_sha or None,
}
import tempfile
_fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(p)), prefix=".runv2-", suffix=".tmp")
os.close(_fd)
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(tmp, p)
PY
    local rc=$?
    if [ "$rc" -ne 0 ]; then echo "run-v2: failed to write host-info.json" >&2; io_failure=1; return 1; fi
    return 0
}

write_guard_initial() {
    # write_guard_initial <decision> <baseline_kb|"-" for null>
    python3 - "$guard_path" "$PLAN_SHA256" "$1" "$2" "$N7_EXPECTED" <<'PY'
import json, os, sys
path, sha, decision, baseline, n7_expected = sys.argv[1:6]
data = {
    "schema_version": 2,
    "plan_sha256": sha,
    "decision": decision,
    "n7_expected_cells": int(n7_expected),
    "n7_cells_with_samples": 0,
    "n7_preflight_failures": 0,
    "peak_host_cpu_pct": None,
    "swap_baseline_kb": None if baseline == "-" else int(baseline),
    "swap_peak_kb": None,
    "swap_delta_mib": None,
    "cpu_threshold_pct": 85.0,
    "swap_threshold_mib": 512.0,
}
import tempfile
_fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)), prefix=".runv2-", suffix=".tmp")
os.close(_fd)
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(tmp, path)
PY
    local rc=$?
    if [ "$rc" -ne 0 ]; then echo "run-v2: failed to write n10-guard.json" >&2; io_failure=1; return 1; fi
    return 0
}

# Cutoff state variables (loaded from disk on resume, updated in memory).
CUTOFF_REACHED=0
CUTOFF_TRIGGERED_AT=""
CUTOFF_INTERRUPTED_CELL=""

write_cutoff_state() {
    python3 - "$cutoff_path" "$plan_path" "$PLAN_SHA256" "$CUTOFF_REACHED" "$CUTOFF_TRIGGERED_AT" "$CUTOFF_INTERRUPTED_CELL" "$DEADLINE_RFC" "$DEADLINE_UNIX" <<'PY'
import json, os, sys
(path, plan_path, sha, reached, triggered, interrupted, dl_rfc, dl_unix) = sys.argv[1:9]
try:
    cells = json.load(open(plan_path)).get("cells", [])
except Exception:
    cells = []
out_dir = os.path.dirname(os.path.abspath(path))
skipped = []
for c in cells:
    cs = os.path.join(out_dir, "runs", c.get("rel_dir", ""), "cell-state.json")
    try:
        st = json.load(open(cs))
    except Exception:
        continue
    if st.get("status") == "skipped_cutoff":
        skipped.append(c.get("cell_id", ""))
data = {
    "schema_version": 2,
    "plan_sha256": sha,
    "cutoff_reached": reached == "1",
    "deadline_local_rfc3339": dl_rfc,
    "deadline_unix": int(dl_unix),
    "triggered_at_unix": None if triggered in ("", "-") else int(triggered),
    "interrupted_cell_id": None if interrupted in ("", "-") else interrupted,
    "skipped_cell_ids": skipped,
}
import tempfile
_fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)), prefix=".runv2-", suffix=".tmp")
os.close(_fd)
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(tmp, path)
PY
    local rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "run-v2: failed to write cutoff-state.json" >&2
        io_failure=1
        return 1
    fi
    return 0
}

load_cutoff_state() {
    CUTOFF_REACHED=0; CUTOFF_TRIGGERED_AT=""; CUTOFF_INTERRUPTED_CELL=""
    [ -f "$cutoff_path" ] || return 0
    local reached trig inter
    reached="$(json_get "$cutoff_path" cutoff_reached)"
    trig="$(json_get "$cutoff_path" triggered_at_unix)"
    inter="$(json_get "$cutoff_path" interrupted_cell_id)"
    case "$reached" in true) CUTOFF_REACHED=1 ;; esac
    [ -n "$trig" ] && CUTOFF_TRIGGERED_AT="$trig"
    [ -n "$inter" ] && CUTOFF_INTERRUPTED_CELL="$inter"
}

write_cell_state() {
    # write_cell_state <rel_dir> <cell_id> <status> <reason> <interrupted:0|1>
    local rel="$1" cid="$2" status="$3" reason="$4" inter="$5"
    local dir="$out_dir/runs/$rel"
    guard_path "$dir" "$out_dir" "cell-state" "${PROTECTED[@]}"
    mkdir -p "$dir" || { io_failure=1; return 1; }
    python3 - "$dir/cell-state.json" "$cid" "$status" "$reason" "$inter" "$(now_unix)" <<'PY'
import json, os, sys
path, cid, status, reason, inter, ts = sys.argv[1:7]
data = {
    "cell_id": cid,
    "status": status,
    "reason": reason,
    "interrupted_in_flight": inter == "1",
    "updated_at_unix": int(ts),
}
import tempfile
_fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)), prefix=".runv2-", suffix=".tmp")
os.close(_fd)
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(tmp, path)
PY
    local rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "run-v2: failed to write cell-state for $cid" >&2
        io_failure=1
        return 1
    fi
    return 0
}

existing_cell_state() {
    # existing_cell_state <published_dir>: prints "status|reason|interrupted"
    # ("||" when absent/unreadable).
    python3 - "$1" <<'PY'
import json, os, sys
p = os.path.join(sys.argv[1], "cell-state.json")
try:
    d = json.load(open(p))
    if not isinstance(d, dict):
        raise ValueError
    print("%s|%s|%s" % (d.get("status", ""), d.get("reason", ""),
                       "true" if d.get("interrupted_in_flight") else "false"))
except Exception:
    print("||")
PY
}

transition_skipped_cell() {
    # transition_skipped_cell <rel> <staging> <pub> <cell_id> <status> <reason>
    # Archives any previous staging attempt, clears older published
    # artifacts as a unit, then writes ONLY cell-state.json in published.
    local rel="$1" staging="$2" pub="$3" cid="$4" status="$5" reason="$6"
    archive_attempt_if_any "$staging" "$rel"
    reset_published_cell "$rel"
    mkdir -p "$pub" || { io_failure=1; return 1; }
    write_cell_state "$rel" "$cid" "$status" "$reason" 0
}

# --- whole-host N=10 guard --------------------------------------------------------

GUARD_DECISION="pending"
SWAP_BASELINE_KB=""
BASELINE_PERSISTED=0
BASELINE_FAILED=0

load_guard_state() {
    GUARD_DECISION="pending"; SWAP_BASELINE_KB=""; BASELINE_PERSISTED=0
    [ -f "$guard_path" ] || return 0
    local d b g
    d="$(json_get "$guard_path" decision)"; g="$(json_get "$guard_path" plan_sha256)"
    b="$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); v=d.get('swap_baseline_kb'); print(v if type(v) is int and v >= 0 and sys.argv[2] and d.get('plan_sha256') == sys.argv[2] else '')" "$guard_path" "${PLAN_SHA256:-}" 2>/dev/null || true)"
    [ "$g" = "${PLAN_SHA256:-}" ] && [ -n "$g" ] && [ -n "$d" ] && GUARD_DECISION="$d"
    case "$b" in
        ''|*[!0-9-]*) ;;
        *) SWAP_BASELINE_KB="$b"; BASELINE_PERSISTED=1 ;;
    esac
}

ensure_swap_baseline() {
    # Persist the swap baseline exactly once, before the first N=7 launch.
    # On resume the persisted value is loaded and never rebased. A failed
    # snapshot (marker file in the archive) or any N=7 attempt already
    # started without a persisted baseline stays missing/fail-closed.
    if [ "$BASELINE_PERSISTED" -eq 1 ] || [ "$BASELINE_FAILED" -eq 1 ]; then
        return 0
    fi
    load_guard_state
    if [ "$BASELINE_PERSISTED" -eq 1 ]; then return 0; fi
    if [ -f "$archive_dir/.swap-baseline-failed" ]; then
        BASELINE_FAILED=1
        return 0
    fi
    if n7_attempt_started; then
        BASELINE_FAILED=1
        mkdir -p "$archive_dir" 2>/dev/null || io_failure=1
        : > "$archive_dir/.swap-baseline-failed" 2>/dev/null || io_failure=1
        return 0
    fi
    local cur
    cur="$(read_swap_used_kb)"
    case "$cur" in ''|*[!0-9-]*|-*) cur="-" ;; esac
    write_guard_initial pending "$cur"
    if [ "$cur" != "-" ]; then
        SWAP_BASELINE_KB="$cur"; BASELINE_PERSISTED=1
    else
        BASELINE_FAILED=1
        mkdir -p "$archive_dir" 2>/dev/null || io_failure=1
        : > "$archive_dir/.swap-baseline-failed" 2>/dev/null || io_failure=1
    fi
    GUARD_DECISION="pending"
}

recompute_guard() {
    # recompute_guard <final|cutoff>: always derived from the current plan
    # and the latest N=7 attempts (never reuses a stale decision).
    local mode="$1" cutoff_flag=0
    [ "$mode" = "cutoff" ] && cutoff_flag=1
    python3 - "$plan_path" "$out_dir" "$archive_dir" "$guard_path" "$cutoff_flag" <<'PY'
import json, math, os, sys
plan_path, out_dir, archive_dir, guard_path, cutoff_flag = sys.argv[1:6]
plan = json.load(open(plan_path))
sha = plan.get("plan_sha256", "")
cells = plan.get("cells", [])
n7 = [c for c in cells if c.get("nodes") == 7]
n10_count = sum(1 for c in cells if c.get("conditional_n10"))

# Baseline ONLY from the persisted pre-N7 snapshot. Never rebase from a
# current snapshot here: without a persisted baseline the evidence is
# incomplete and N=10 can never be allowed.
baseline = None
try:
    old = json.load(open(guard_path))
    b = old.get("swap_baseline_kb")
    if isinstance(old, dict) and old.get("plan_sha256") == sha and sha and isinstance(b, int) and not isinstance(b, bool) and b >= 0:
        baseline = b
except Exception:
    pass

with_samples = 0
infra_failures = 0
manifest_read_failures = 0
bad_stage = 0
attempted = 0
peak_cpu = None
swap_peak = None
for c in n7:
    manifest_path = os.path.join(out_dir, "runs", c.get("rel_dir", ""), "manifest.json")
    stage = ""
    if os.path.isfile(manifest_path):
        attempted += 1
        try:
            m = json.load(open(manifest_path))
            if not isinstance(m, dict):
                raise ValueError("manifest not an object")
            stage = m.get("stage_status", "") or ""
        except Exception:
            manifest_read_failures += 1
            stage = ""
        else:
            if stage in ("failed_preflight", "failed_teardown"):
                infra_failures += 1
            elif stage not in ("ok", "failed_measurement"):
                bad_stage += 1
    rows = []
    samples_path = os.path.join(archive_dir, "runs", c.get("rel_dir", ""), "host-guard-samples.csv")
    if os.path.isfile(samples_path):
        try:
            lines = open(samples_path).read().splitlines()
        except Exception:
            lines = []
        prev_ts = None
        for line in lines:
            parts = line.strip().split(",")
            if len(parts) != 3:
                continue
            try:
                ts = float(parts[0]); cpu = float(parts[1]); swap = float(parts[2])
            except Exception:
                continue
            if not (math.isfinite(ts) and math.isfinite(cpu) and math.isfinite(swap)):
                continue
            if ts <= 0 or cpu < 0 or cpu > 100 or swap < 0 or swap != int(swap):
                continue
            if prev_ts is not None and ts < prev_ts:
                continue
            prev_ts = ts
            rows.append((cpu, swap))
    if rows:
        with_samples += 1
        for cpu, swap in rows:
            peak_cpu = cpu if peak_cpu is None else max(peak_cpu, cpu)
            swap_peak = swap if swap_peak is None else max(swap_peak, swap)

swap_peak_int = int(swap_peak) if swap_peak is not None else None
swap_delta = None
if swap_peak is not None and baseline is not None:
    swap_delta = round((swap_peak - baseline) / 1024.0, 4)
peak_out = round(peak_cpu, 4) if peak_cpu is not None else None

if n10_count == 0:
    decision = "not_applicable"
elif cutoff_flag == "1" and attempted < len(n7):
    decision = "skipped_cutoff"
elif (baseline is None or attempted < len(n7) or with_samples < len(n7)
        or infra_failures > 0 or manifest_read_failures > 0 or bad_stage > 0):
    decision = "skipped_n7_evidence_incomplete"
elif (peak_cpu is not None and peak_cpu >= 85.0) or (swap_delta is not None and swap_delta >= 512.0):
    decision = "skipped_host_cpu_bound"
else:
    decision = "allow"

data = {
    "schema_version": 2,
    "plan_sha256": sha,
    "decision": decision,
    "n7_expected_cells": len(n7),
    "n7_cells_with_samples": with_samples,
    "n7_preflight_failures": infra_failures,
    "peak_host_cpu_pct": peak_out,
    "swap_baseline_kb": baseline,
    "swap_peak_kb": swap_peak_int,
    "swap_delta_mib": swap_delta,
    "cpu_threshold_pct": 85.0,
    "swap_threshold_mib": 512.0,
}
import tempfile
_fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(guard_path)), prefix=".runv2-", suffix=".tmp")
os.close(_fd)
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(tmp, guard_path)
print(decision)
PY
    GUARD_DECISION="$(json_get "$guard_path" decision)"
    [ -n "$GUARD_DECISION" ] || GUARD_DECISION="pending"
    load_guard_state
}

# --- global docker cleanliness (fail-closed, never deletes foreign resources) ----

global_docker_check() {
    local bin="${SEMINAR_V2_DOCKER_BIN:-docker}" out
    if ! out="$(timeout --foreground -k 1 10 "$bin" ps -aq --filter label=seminar.bench=true 2>/dev/null)"; then
        echo "run-v2: global docker check failed: 'docker ps' query error; cannot prove a clean host" >&2
        return 1
    fi
    if [ -n "$out" ]; then
        echo "run-v2: global docker check failed: leftover containers label=seminar.bench=true:" >&2
        printf '%s\n' "$out" >&2
        return 1
    fi
    if ! out="$(timeout --foreground -k 1 10 "$bin" network ls -q --filter label=seminar.bench=true 2>/dev/null)"; then
        echo "run-v2: global docker check failed: 'docker network ls' query error; cannot prove a clean host" >&2
        return 1
    fi
    if [ -n "$out" ]; then
        echo "run-v2: global docker check failed: leftover networks label=seminar.bench=true:" >&2
        printf '%s\n' "$out" >&2
        return 1
    fi
    if ! out="$(timeout --foreground -k 1 10 "$bin" volume ls -q --filter label=seminar.bench=true 2>/dev/null)"; then
        echo "run-v2: global docker check failed: 'docker volume ls' query error; cannot prove a clean host" >&2
        return 1
    fi
    if [ -n "$out" ]; then
        echo "run-v2: global docker check failed: leftover volumes label=seminar.bench=true:" >&2
        printf '%s\n' "$out" >&2
        return 1
    fi
    echo "run-v2: global docker check clean"
    return 0
}
export -f global_docker_check

run_global_docker_check() {
    # run_global_docker_check [budget_sec]: whole check (lease wait included)
    # is bounded by timeout so a post-cutoff check cannot eat the reserve
    # reserved for reporting.
    local budget="${1:-35}"
    case "$budget" in ''|*[!0-9.]*|*.*.*) budget=35 ;; esac
    awk -v b="$budget" 'BEGIN{exit !(b > 0)}' || budget=35
    if [ "${SEMINAR_V2_SKIP_DOCKER_CHECK:-0}" = "1" ]; then
        echo "run-v2: global docker check skipped via SEMINAR_V2_SKIP_DOCKER_CHECK=1"
        return 0
    fi
    if [ "${SEMINAR_V2_USE_LEASE:-1}" = "0" ]; then
        # Explicit bypass only (tests); a real run never falls back
        # silently to an unleased check when lease/flock is missing.
        timeout -k 2 "$budget" bash -c 'global_docker_check'
        return $?
    fi
    if [ ! -x "$LEASE_SCRIPT" ] || ! command -v flock >/dev/null 2>&1; then
        echo "run-v2: docker lease ($LEASE_SCRIPT) and flock are required for a real run; refusing unleased global docker check" >&2
        return 1
    fi
    timeout -k 2 "$budget" "$LEASE_SCRIPT" run seminar-bench -- bash -c 'global_docker_check'
    return $?
}

cleanup_project_inner() {
    # Bounded cleanup of ONLY resources carrying BOTH labels
    # seminar.bench=true AND seminar.project=<proj> (docker filters AND).
    # After deletions, verifies the project is clean; any query failure or
    # leftover makes this return nonzero (propagated by cleanup_project).
    local proj="$1" ids id start=$SECONDS
    local bin="${SEMINAR_V2_DOCKER_BIN:-docker}"
    ids="$(timeout --foreground -k 1 5 "$bin" ps -aq --filter label=seminar.bench=true --filter "label=seminar.project=$proj" 2>/dev/null)" || return 1
    for id in $ids; do
        [ $((SECONDS - start)) -lt 25 ] || break
        timeout --foreground -k 1 5 "$bin" rm -f "$id" >/dev/null 2>&1 || true
    done
    ids="$(timeout --foreground -k 1 5 "$bin" network ls -q --filter label=seminar.bench=true --filter "label=seminar.project=$proj" 2>/dev/null)" || return 1
    for id in $ids; do
        [ $((SECONDS - start)) -lt 25 ] || break
        timeout --foreground -k 1 5 "$bin" network rm "$id" >/dev/null 2>&1 || true
    done
    ids="$(timeout --foreground -k 1 5 "$bin" volume ls -q --filter label=seminar.bench=true --filter "label=seminar.project=$proj" 2>/dev/null)" || return 1
    for id in $ids; do
        [ $((SECONDS - start)) -lt 25 ] || break
        timeout --foreground -k 1 5 "$bin" volume rm -f "$id" >/dev/null 2>&1 || true
    done
    ids="$(timeout --foreground -k 1 5 "$bin" ps -aq --filter label=seminar.bench=true --filter "label=seminar.project=$proj" 2>/dev/null)" || return 1
    [ -z "$ids" ] || { echo "run-v2: cleanup verify failed: containers remain for project $proj: $ids" >&2; return 1; }
    ids="$(timeout --foreground -k 1 5 "$bin" network ls -q --filter label=seminar.bench=true --filter "label=seminar.project=$proj" 2>/dev/null)" || return 1
    [ -z "$ids" ] || { echo "run-v2: cleanup verify failed: networks remain for project $proj: $ids" >&2; return 1; }
    ids="$(timeout --foreground -k 1 5 "$bin" volume ls -q --filter label=seminar.bench=true --filter "label=seminar.project=$proj" 2>/dev/null)" || return 1
    [ -z "$ids" ] || { echo "run-v2: cleanup verify failed: volumes remain for project $proj: $ids" >&2; return 1; }
    return 0
}
export -f cleanup_project_inner

cleanup_project() {
    # Runs under a bounded short docker lease (the killed platform lease
    # holder has released it; this never wraps a platform run.sh itself).
    # Total budget is also capped by the time left to the hard deadline.
    local proj="$1" budget=28 rem rc
    if [ "${SEMINAR_V2_SKIP_DOCKER_CHECK:-0}" = "1" ]; then
        return 0
    fi
    case "${DEADLINE_UNIX:-}" in
        ''|*[!0-9-]*) ;;
        *)
            rem=$(( DEADLINE_UNIX - $(date +%s) ))
            if [ "$rem" -lt "$budget" ]; then
                budget="$rem"
                [ "$budget" -ge 10 ] || budget=10
            fi
            [ "$budget" -le 28 ] || budget=28
            ;;
    esac
    if [ "${SEMINAR_V2_USE_LEASE:-1}" = "0" ]; then
        timeout -k 2 "$budget" bash -c 'cleanup_project_inner "$1"' _ "$proj"
        rc=$?
    elif [ ! -x "$LEASE_SCRIPT" ] || ! command -v flock >/dev/null 2>&1; then
        echo "run-v2: docker lease ($LEASE_SCRIPT) and flock are required for cutoff cleanup; refusing unleased cleanup" >&2
        rc=1
    else
        timeout -k 2 "$budget" "$LEASE_SCRIPT" run seminar-bench -- bash -c 'cleanup_project_inner "$1"' _ "$proj"
        rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        echo "run-v2: cleanup of own project $proj failed or timed out (rc=$rc); marking run non-success" >&2
    fi
    return "$rc"
}

# --- host sampler -------------------------------------------------------------------

SAMPLER_PID=""
SAMPLER_IS_SETSID=0

host_sampler_loop() {
    # Builtin whole-host sampler. Reads only user/nice/system/idle/iowait/
    # irq/softirq/steal from /proc/stat (guests are already included in
    # user/nice) and swap used from meminfo. A sample row is written ONLY
    # for a validated CPU delta (finite counters, increasing total and
    # idle, 0<=busy<=100) with a validated swap reading; unreadable or
    # malformed inputs produce no row (missing evidence, never fake 0).
    local csv="$1"
    # exec: when launched in a subshell by start_sampler this replaces the
    # subshell, so stop_sampler's TERM reaches the python sampler itself.
    exec python3 - "$csv" "${SEMINAR_V2_PROC_STAT_FILE:-/proc/stat}" "$meminfo_file" "${SEMINAR_V2_HOST_SAMPLE_INTERVAL_SEC:-2}" <<'PYEOF'
import math, os, sys, time
csv, stat_file, meminfo_file, interval_s = sys.argv[1:5]
try:
    interval = float(interval_s)
except Exception:
    interval = 2.0
if not math.isfinite(interval) or interval <= 0:
    interval = 2.0

def read_cpu():
    try:
        lines = open(stat_file).read().splitlines()
    except Exception:
        return None
    for line in lines:
        if line.startswith("cpu "):
            parts = line.split()
            if len(parts) < 9:
                return None
            try:
                vals = [int(x) for x in parts[1:9]]
            except Exception:
                return None
            if any(v < 0 for v in vals):
                return None
            return vals[3] + vals[4], sum(vals)
    return None

def read_swap():
    total = free = None
    try:
        for line in open(meminfo_file):
            if line.startswith("SwapTotal:"):
                total = int(line.split()[1])
            elif line.startswith("SwapFree:"):
                free = int(line.split()[1])
    except Exception:
        return None
    if total is None or free is None or total < 0 or free < 0 or free > total:
        return None
    return total - free

os.makedirs(os.path.dirname(os.path.abspath(csv)), exist_ok=True)
prev = read_cpu()
with open(csv, "w") as f:
    f.write("timestamp_unix,host_cpu_pct,swap_used_kb\n"); f.flush()
    while True:
        time.sleep(interval)
        cur = read_cpu()
        swap = read_swap()
        if cur is None:
            continue
        if prev is None:
            prev = cur
            continue
        d_idle = cur[0] - prev[0]
        d_total = cur[1] - prev[1]
        prev = cur
        if swap is None:
            continue
        if d_total <= 0 or d_idle < 0 or d_idle > d_total:
            continue
        busy = 100.0 * (1.0 - d_idle / d_total)
        if not math.isfinite(busy) or busy < 0 or busy > 100:
            continue
        f.write("%d,%.2f,%d\n" % (int(time.time()), busy, swap)); f.flush()
PYEOF
}

start_sampler() {
    # start_sampler <staging_cell_dir>: samples CSV and sampler log live in
    # staging (archived from there), never in the published result dir.
    local staging="$1" csv="$1/host-guard-samples.csv"
    mkdir -p "$staging"
    if [ -n "${SEMINAR_V2_HOST_SAMPLER_CMD:-}" ]; then
        SAMPLER_IS_SETSID=0
        if command -v setsid >/dev/null 2>&1; then
            SEMINAR_V2_GUARD_FILE="$guard_path" setsid "$SEMINAR_V2_HOST_SAMPLER_CMD" "$csv" >"$staging/host-sampler.log" 2>&1 &
            SAMPLER_IS_SETSID=1
        else
            SEMINAR_V2_GUARD_FILE="$guard_path" "$SEMINAR_V2_HOST_SAMPLER_CMD" "$csv" >"$staging/host-sampler.log" 2>&1 &
        fi
        SAMPLER_PID=$!
    else
        SAMPLER_IS_SETSID=0
        ( host_sampler_loop "$csv" ) >"$staging/host-sampler.log" 2>&1 &
        SAMPLER_PID=$!
    fi
}

stop_sampler() {
    [ -n "$SAMPLER_PID" ] || return 0
    local pid="$SAMPLER_PID" waited=0
    kill -TERM "$pid" 2>/dev/null || true
    if [ "$SAMPLER_IS_SETSID" -eq 1 ]; then
        kill -TERM -- "-$pid" 2>/dev/null || true
        signal_session "$pid" TERM
    fi
    while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt 50 ]; do
        # A zombie child still answers kill -0; reap-check via wait -n is
        # complex, so also stop polling once the process is a zombie.
        if [ -r "/proc/$pid/stat" ]; then
            local state
            state="$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null || true)"
            [ "$state" = "Z" ] && break
        fi
        sleep 0.1; waited=$((waited + 1))
    done
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    SAMPLER_PID=""
    SAMPLER_IS_SETSID=0
}

# --- archiving / publishing -----------------------------------------------------------

io_failure=0

preserve_current_archive_cell() {
    # preserve_current_archive_cell <dest> <rel>: before a nonempty
    # current archive cell is replaced, preserve its exact contents as
    # a new historical attempt and atomically regenerate the digest
    # checkpoint excluding ONLY this cell's current paths (the new
    # attempt copy is indexed). The copy is staged in a temp dir
    # outside the indexed attempt roots and renamed into place, so
    # interruption at any point (copy, rename, checkpoint, or the
    # replacement that follows) leaves the on-disk index pointing
    # only at intact files. Returns nonzero without mutating <dest>
    # on any failure; callers must then not replace or publish.
    local dest="$1" rel="$2" tmp="" n=1 final=""
    local attempts_root="$archive_dir/attempts/$rel"
    guard_path "$attempts_root" "$archive_dir" "archive attempts path" "${PROTECTED[@]}"
    tmp="$(mktemp -d "$archive_dir/.runv2-preserve.XXXXXX" 2>/dev/null)" || return 1
    if ! cp -a "$dest/." "$tmp/" 2>/dev/null; then
        echo "run-v2: failed to preserve current archive cell $rel (copy incomplete; current cell untouched)" >&2
        rm -rf "$tmp"
        return 1
    fi
    while [ -e "$attempts_root/attempt-$n" ] || [ -L "$attempts_root/attempt-$n" ]; do n=$((n + 1)); done
    final="$attempts_root/attempt-$n"
    guard_path "$final" "$archive_dir" "archive preserved attempt path" "${PROTECTED[@]}"
    mkdir -p "$attempts_root" || { rm -rf "$tmp"; return 1; }
    if ! mv "$tmp" "$final" 2>/dev/null; then
        echo "run-v2: failed to publish preserved attempt for archive cell $rel (current cell untouched)" >&2
        rm -rf "$tmp"
        return 1
    fi
    if ! generate_raw_digests "$rel"; then
        echo "run-v2: digest checkpoint regeneration failed before replacing archive cell $rel (preserved attempt kept; current cell untouched)" >&2
        return 1
    fi
    return 0
}

archive_cell_files() {
    # archive_cell_files <staging_dir> <rel_dir>: raw events + runner logs + logs/
    local staging="$1" rel="$2" f
    local dest="$archive_dir/runs/$rel"
    guard_path "$dest" "$archive_dir" "archive cell path" "${PROTECTED[@]}"
    [ -d "$staging" ] || return 0
    if [ -d "$dest" ] && [ -n "$(find "$dest" -type f -print -quit 2>/dev/null)" ]; then
        if ! preserve_current_archive_cell "$dest" "$rel"; then
            echo "run-v2: refusing to replace archive cell $rel without a verified preserved copy and digest checkpoint" >&2
            io_failure=1
            return 1
        fi
    fi
    mkdir -p "$dest" || { io_failure=1; return 1; }
    for f in raw-events.jsonl fabric-runner.log evmrunner.log run-v2-stdout.log fault.json host-guard-samples.csv; do
        if [ -f "$staging/$f" ]; then cp "$staging/$f" "$dest/$f" 2>/dev/null || { echo "run-v2: failed to archive $staging/$f" >&2; io_failure=1; }
        elif [ -f "$dest/$f" ]; then rm -f "$dest/$f" || io_failure=1; fi
    done
    for f in "$staging"/*.log; do
        [ -e "$f" ] || continue
        cp "$f" "$dest/" 2>/dev/null || { echo "run-v2: failed to archive $f" >&2; io_failure=1; }
    done
    for f in "$dest"/*.log; do
        [ -e "$f" ] || continue
        [ -f "$staging/${f##*/}" ] || rm -f "$f" || io_failure=1
    done
    if [ -d "$dest/logs" ]; then find "$dest/logs" \( -type f -o -type l \) -delete || io_failure=1; find "$dest/logs" -depth -type d -empty -delete 2>/dev/null || true; fi
    if [ -d "$staging/logs" ]; then mkdir -p "$dest/logs" || io_failure=1; cp -a "$staging/logs/." "$dest/logs/" 2>/dev/null || { echo "run-v2: failed to archive $staging/logs" >&2; io_failure=1; }; fi
    return 0
}

publish_cell_files() {
    # publish_cell_files <staging_dir> <rel_dir>: compact artifacts. fault.json
    # is published ONLY when the platform really created it with a numeric
    # actual_stop_ts_ms; a null/absent stop stays diagnostic-only in archive.
    local staging="$1" rel="$2" f
    local dest="$out_dir/runs/$rel"
    [ -d "$staging" ] || return 0
    for f in manifest.json run-summary.json node-metrics.csv; do
        if [ -f "$staging/$f" ]; then
            mkdir -p "$dest" || { io_failure=1; return 1; }
            cp "$staging/$f" "$dest/$f" 2>/dev/null || { echo "run-v2: failed to publish $staging/$f" >&2; io_failure=1; }
        fi
    done
    if [ -f "$staging/fault.json" ]; then
        if python3 - "$staging/fault.json" <<'PY' 2>/dev/null
import json, math, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
v = d.get("actual_stop_ts_ms") if isinstance(d, dict) else None
ok = (isinstance(v, (int, float)) and not isinstance(v, bool)
      and math.isfinite(float(v)) and float(v) >= 0)
sys.exit(0 if ok else 1)
PY
        then
            mkdir -p "$dest" || { io_failure=1; return 1; }
            cp "$staging/fault.json" "$dest/fault.json" 2>/dev/null || { echo "run-v2: failed to publish $staging/fault.json" >&2; io_failure=1; }
        else
            echo "run-v2: not publishing fault.json for $rel (actual_stop_ts_ms missing/null/invalid); diagnostic retained in archive" >&2
        fi
    fi
    return 0
}

reset_published_cell() {
    local dest="$out_dir/runs/$1"
    guard_path "$dest" "$out_dir" "published cell reset" "${PROTECTED[@]}"
    if ! rm -f "$dest/manifest.json" "$dest/run-summary.json" "$dest/node-metrics.csv" \
          "$dest/fault.json" "$dest/cell-state.json" "$dest/host-guard-samples.csv" \
          "$dest/host-sampler.log" 2>/dev/null; then
        echo "run-v2: failed to clear published artifacts in $dest" >&2
        io_failure=1
        return 1
    fi
    return 0
}

archive_attempt_if_any() {
    # archive_attempt_if_any <staging_dir> <rel_dir>
    local staging="$1" rel="$2" n=1
    local attempts="$archive_dir/attempts/$rel"
    [ -d "$staging" ] || return 0
    if [ -z "$(find "$staging" -mindepth 1 -print -quit 2>/dev/null)" ]; then
        return 0
    fi
    while [ -e "$attempts/attempt-$n" ]; do n=$((n + 1)); done
    guard_path "$staging" "$staging_root" "staging cell attempt archive" "${PROTECTED[@]}"
    mkdir -p "$attempts/attempt-$n" || { io_failure=1; return 1; }
    if ! cp -a "$staging/." "$attempts/attempt-$n/" 2>/dev/null; then
        echo "run-v2: failed to archive attempt for $rel (staging kept)" >&2
        io_failure=1
        return 1
    fi
    rm -rf "$staging" || { echo "run-v2: failed to clear staging $staging after archiving attempt" >&2; io_failure=1; return 1; }
    mkdir -p "$staging" || io_failure=1
    return 0
}

generate_raw_digests() {
    # Optional $1: rel_dir whose CURRENT files are excluded from this
    # checkpoint (historical attempts and every other cell's current
    # files are still indexed, same schema). Called right before such
    # a current cell is replaced, after its preservation as an attempt.
    python3 - "$out_dir/raw-digests.json" "$archive_dir" "$plan_path" "$PLAN_SHA256" "${1:-}" <<'PY'
import hashlib, json, os, sys
out_path, archive_dir, plan_path, sha, skip_current_rel = sys.argv[1:6]
def file_sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()
try:
    cells = json.load(open(plan_path)).get("cells", [])
except Exception:
    cells = []
entries = []
runs_root = os.path.join(archive_dir, "runs")
attempts_root = os.path.join(archive_dir, "attempts")
for c in cells:
    rel = c.get("rel_dir", "")
    files = {}
    cell_dir = os.path.join(runs_root, rel)
    if rel != skip_current_rel and os.path.isdir(cell_dir):
        for root, _dirs, names in os.walk(cell_dir):
            for name in sorted(names):
                p = os.path.join(root, name)
                key = os.path.relpath(p, cell_dir)
                files[key] = file_sha(p)
    att_dir = os.path.join(attempts_root, rel)
    if os.path.isdir(att_dir):
        for attempt in sorted(os.listdir(att_dir)):
            adir = os.path.join(att_dir, attempt)
            if not os.path.isdir(adir):
                continue
            for root, _dirs, names in os.walk(adir):
                for name in sorted(names):
                    p = os.path.join(root, name)
                    key = "attempts/" + attempt + "/" + os.path.relpath(p, adir)
                    files[key] = file_sha(p)
    if files:
        entries.append({"cell_id": c.get("cell_id", ""), "rel_dir": rel, "files": files})
data = {"schema_version": 2, "plan_sha256": sha, "cells": entries}
import tempfile
_fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(out_path)), prefix=".runv2-", suffix=".tmp")
os.close(_fd)
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(tmp, out_path)
PY
}

# --- resume evidence helpers ------------------------------------------------------

n7_attempt_started() {
    # True when any planned N=7 cell has a published manifest or any
    # staging / archive-current / archived-attempt record. Used only to
    # refuse recapturing a swap baseline after N=7 measurements began.
    local rec nodes rel d
    for rec in "${CELLS_R[@]}"; do
        nodes="$(cell_field "$rec" 4)"; rel="$(cell_field "$rec" 9)"
        [ "$nodes" = "7" ] || continue
        [ -f "$out_dir/runs/$rel/manifest.json" ] && return 0
        for d in "$staging_root/$rel" "$archive_dir/runs/$rel" "$archive_dir/attempts/$rel"; do
            if [ -d "$d" ] && [ -n "$(find "$d" -mindepth 1 -print -quit 2>/dev/null)" ]; then return 0; fi
        done
    done
    return 1
}

write_archive_binding() {
    # Persist the canonical {out, archive, plan} binding inside the
    # archive (the out-side twin is host-info.json archive_dir/plan_sha256,
    # written with the plan; the plan schema/hash are unchanged).
    python3 - "$archive_dir/.run-v2-binding.json" "$out_dir" "$archive_dir" "$PLAN_SHA256" "$run_id" <<'PY'
import json, os, sys
path, out_dir, arch_dir, sha, run_id = sys.argv[1:6]
data = {"schema_version": 2, "plan_sha256": sha, "run_id": run_id,
        "out_dir": os.path.realpath(out_dir), "archive_dir": os.path.realpath(arch_dir)}
import tempfile
_fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)), prefix=".runv2-", suffix=".tmp")
os.close(_fd)
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(tmp, path)
PY
}

verify_archive_binding() {
    # Resume only, before any writes: the supplied/resolved archive must
    # be the canonical archive bound to this plan at first write. A
    # different explicit or default archive (including an empty
    # replacement dir while out evidence remains) exits 2 here, before
    # raw-digests.json or any other file can be rewritten/lost. A merely
    # missing archive-side binding with no attempted evidence yet
    # (dry-run -> resume) is allowed and backfilled on the real run;
    # legacy runs with no binding on either side are allowed likewise.
    if ! python3 - "$out_dir" "$archive_dir" "$PLAN_SHA256" "$host_info_path" <<'PY'
import hashlib, json, os, sys
out = os.path.realpath(sys.argv[1]); arch = os.path.realpath(sys.argv[2])
sha = sys.argv[3]; host_path = sys.argv[4]
def load(p):
    try:
        with open(p) as f: return json.load(f)
    except Exception:
        return None
def canon(p):
    return os.path.realpath(p) if isinstance(p, str) and p else None
def reject(msg):
    print(f"run-v2: refusing resume: {msg}", file=sys.stderr); sys.exit(1)
def any_file(base):
    for _r, _d, fs in os.walk(base):
        if fs: return True
    return False
def out_has_evidence():
    runs = os.path.join(out, "runs")
    for _r, _d, fs in os.walk(runs):
        if "manifest.json" in fs or "cell-state.json" in fs: return True
    digests = load(os.path.join(out, "raw-digests.json"))
    return bool(digests and digests.get("cells"))
def arch_has_evidence():
    return any(any_file(os.path.join(arch, sub)) for sub in ("runs", "attempts", "work"))
def file_sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()
def verify_index():
    # Every file the existing raw-digests index points at must still be
    # present with the exact indexed SHA-256 (runs/<rel>/<file>, or
    # attempts/<rel>/<attempt>/... for attempts/ keys), even when the
    # archive-side binding file itself was kept. New unindexed files
    # are fine; a missing index (or zero-cell dry-run index) checks
    # nothing. A present index must carry the current plan SHA.
    idx_path = os.path.join(out, "raw-digests.json")
    if not os.path.exists(idx_path):
        return
    try:
        with open(idx_path) as f: idx = json.load(f)
    except Exception:
        reject("raw-digests.json present but unreadable; refusing resume")
    if not isinstance(idx, dict):
        reject("raw-digests.json malformed (not an object); refusing resume")
    if idx.get("plan_sha256") != sha:
        reject("raw-digests.json plan_sha256 does not match the frozen plan")
    cells = idx.get("cells")
    if not isinstance(cells, list):
        reject("raw-digests.json malformed (cells not a list); refusing resume")
    for entry in cells:
        if not isinstance(entry, dict):
            reject("raw-digests.json malformed cell entry; refusing resume")
        rel = entry.get("rel_dir"); files = entry.get("files")
        if not isinstance(rel, str) or not rel or not isinstance(files, dict):
            reject("raw-digests.json malformed cell entry; refusing resume")
        for key, digest in files.items():
            if not isinstance(key, str) or not isinstance(digest, str):
                reject("raw-digests.json malformed file entry; refusing resume")
            if key.startswith("attempts/"):
                rest = key[len("attempts/"):]; parts = rest.split("/", 1)
                if len(parts) != 2 or not parts[0] or not parts[1]:
                    reject(f"raw-digests.json malformed attempts key {key!r}")
                target = os.path.join(arch, "attempts", rel, parts[0], parts[1])
            else:
                target = os.path.join(arch, "runs", rel, key)
            target = os.path.normpath(target)
            if target != arch and not target.startswith(arch + "/"):
                reject(f"raw-digests.json entry {key!r} escapes the archive; refusing resume")
            if not os.path.isfile(target):
                reject(f"indexed archive file missing: {key!r} ({target}); refusing to rewrite raw-digests.json with entries lost")
            try:
                actual = file_sha(target)
            except Exception:
                reject(f"indexed archive file unreadable: {key!r}")
            if actual != digest:
                reject(f"indexed archive file SHA mismatch: {key!r}; refusing resume")
verify_index()
host = load(host_path) or {}
if isinstance(host.get("plan_sha256"), str) and host["plan_sha256"] not in ("", sha): reject("host-info plan_sha256 does not match the frozen plan")
bound_arch = canon(host.get("archive_dir"))
if bound_arch is not None and bound_arch != arch:
    reject(f"archive {arch!r} does not match the archive bound at first write {bound_arch!r}; refusing to rewrite raw-digests.json against a different archive")
binding = load(os.path.join(arch, ".run-v2-binding.json"))
if binding is not None:
    if canon(binding.get("archive_dir")) != arch: reject("archive-side binding archive_dir mismatch")
    if canon(binding.get("out_dir")) != out: reject("archive-side binding out_dir mismatch")
    if binding.get("plan_sha256") != sha: reject("archive-side binding plan_sha256 mismatch")
elif bound_arch is not None and out_has_evidence() and not arch_has_evidence():
    reject("bound archive has no cell evidence while published evidence remains (archive replaced/emptied); refusing to lose raw-digests.json entries")
PY
    then
        echo "run-v2: archive binding check failed; refusing resume before any writes" >&2
        exit 2
    fi
}

# --- platform invocation with in-flight cutoff watchdog -------------------------------

ACTIVE_CELL_PID=""
ACTIVE_STAGING=""
ACTIVE_REL=""
WATCHDOG_PID=""
CELL_PID=""
CELL_RC=0
CELL_INTERRUPTED=0

pid_alive() {
    local pid="$1" state
    kill -0 "$pid" 2>/dev/null || return 1
    if [ -r "/proc/$pid/stat" ]; then
        state="$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null || true)"
        [ "$state" = "Z" ] && return 1
    fi
    return 0
}

# Session signaling: the cell leader is started with setsid, so its SID
# equals its PID. Platform runners may use GNU timeout, which puts its
# child in a separate process GROUP but the same SESSION; signaling only
# the leader's group would miss those descendants. We therefore signal
# every live (non-zombie) process whose session id equals the leader PID,
# individually (never a broad kill). Limitation: a descendant that calls
# setsid itself leaves the session and cannot be reached this way (no
# cgroup delegation is assumed); its docker resources are still covered
# by the own-project cleanup + global verify afterwards.
session_pids() {
    local sid="$1" d stat rest state ppid pgrp sess pid
    for d in /proc/[0-9]*; do
        [ -r "$d/stat" ] || continue
        stat="$(cat "$d/stat" 2>/dev/null)" || continue
        rest="${stat##*) }"
        read -r state _ppid _pgrp sess _ <<< "$rest"
        [ "$sess" = "$sid" ] || continue
        [ "$state" = "Z" ] && continue
        pid="${d#/proc/}"
        [ "$pid" = "$$" ] && continue
        printf '%s ' "$pid"
    done
}

session_has_live() {
    [ -n "$(session_pids "$1")" ]
}

signal_session() {
    local sid="$1" sig="$2" pid
    for pid in $(session_pids "$sid"); do
        kill -"$sig" "$pid" 2>/dev/null || true
    done
}

watchdog_loop() {
    local sid="$1" hard_stop="$2" marker="$3"
    local grace="${SEMINAR_V2_WATCHDOG_GRACE_SEC:-15}"
    case "$grace" in ''|*[!0-9]*) grace=15 ;; esac
    local waited=0 max_wait=$(( grace * 10 ))
    while :; do
        local nowr
        nowr="$(date +%s)"
        if [ "$nowr" -ge "$hard_stop" ]; then
            : > "$marker" 2>/dev/null || true
            signal_session "$sid" TERM
            while [ "$waited" -lt "$max_wait" ] && session_has_live "$sid"; do
                sleep 0.1; waited=$((waited + 1))
            done
            if session_has_live "$sid"; then
                signal_session "$sid" KILL
                waited=0
                while [ "$waited" -lt 20 ] && session_has_live "$sid"; do
                    sleep 0.1; waited=$((waited + 1))
                done
                if session_has_live "$sid"; then
                    signal_session "$sid" KILL
                fi
            fi
            break
        fi
        sleep 0.5
    done
}

on_signal() {
    trap - TERM INT
    stop_sampler
    if [ -n "$WATCHDOG_PID" ]; then
        kill "$WATCHDOG_PID" 2>/dev/null || true
    fi
    if [ -n "$ACTIVE_CELL_PID" ]; then
        echo "run-v2: signal received, forwarding TERM to active cell session pid=$ACTIVE_CELL_PID" >&2
        signal_session "$ACTIVE_CELL_PID" TERM
        local waited=0
        while pid_alive "$ACTIVE_CELL_PID" && [ "$waited" -lt 150 ]; do
            sleep 0.1; waited=$((waited + 1))
        done
        if pid_alive "$ACTIVE_CELL_PID" || session_has_live "$ACTIVE_CELL_PID"; then
            signal_session "$ACTIVE_CELL_PID" KILL
        fi
        wait "$ACTIVE_CELL_PID" 2>/dev/null || true
        if [ -n "$ACTIVE_STAGING" ] && [ -n "$ACTIVE_REL" ]; then
            archive_cell_files "$ACTIVE_STAGING" "$ACTIVE_REL" || true
        fi
        ACTIVE_CELL_PID=""
    fi
    exit 130
}
trap on_signal TERM INT

project_for_cell() {
    # Readable stem (profile/mode/nodes/repeat) + digest of the FULL
    # run_id and cell identity: unique across cells and sessions at
    # <=63 chars even for long run ids, identical on resume (run_id
    # is frozen in the plan), Docker-label safe throughout.
    local profile="$1" mode="$2" nodes="$3" repeat="$4" proj stem digest
    stem="v2-$profile-$mode-n$nodes-rep$repeat"
    stem="$(printf '%s' "$stem" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')"
    stem="$(printf '%s' "$stem" | cut -c1-44)"
    stem="${stem%-}"
    digest="$(printf '%s' "$run_id|$profile|$mode|$nodes|$repeat" | sha256sum | cut -c1-12)"
    proj="$stem-$digest"
    printf '%s' "$proj" | cut -c1-63
}

run_platform_cell() {
    # run_platform_cell <profile> <mode> <nodes> <bt> <repeat> <staging_dir> <proj>
    local profile="$1" mode="$2" nodes="$3" bt="$4" repeat="$5" staging="$6" proj="$7"
    local hard_stop=$(( DEADLINE_UNIX - reserve_sec ))
    local marker="$archive_dir/.watchdog-triggered"
    rm -f "$marker" 2>/dev/null || true
    mkdir -p "$staging"

    local -a fault_args=()
    if [ "$mode" = "kill1" ] || [ "$mode" = "kill2" ]; then
        fault_args=(--fault-offset-sec "$fault_offset" --fault-duration-sec "$fault_duration")
    fi
    local -a cmd=(env SEMINAR_PROJECT="$proj")
    # setsid is REQUIRED for real runs (session-wide watchdog signaling);
    # there is no silent non-group fallback.
    cmd+=(setsid)
    case "$profile" in
        avalanche-snow32)
            cmd+=("$avalanche_run" snow32 "$mode" "$trace_dir" "$staging" \
                --preset "$preset" --nodes "$nodes" --repeat "$repeat" --project "$proj" "${fault_args[@]+"${fault_args[@]}"}") ;;
        avalanche-snow43)
            cmd+=("$avalanche_run" snow43 "$mode" "$trace_dir" "$staging" \
                --preset "$preset" --nodes "$nodes" --repeat "$repeat" --project "$proj" "${fault_args[@]+"${fault_args[@]}"}") ;;
        besu-qbft)
            cmd+=("$besu_run" "$mode" "$trace_dir" "$staging" \
                --preset "$preset" --nodes "$nodes" --repeat "$repeat" "${fault_args[@]+"${fault_args[@]}"}") ;;
        fabric-raft)
            cmd+=("$fabric_run" raft "$mode" "$trace_dir" "$staging" \
                --preset "$preset" --orderers "$nodes" --batch-timeout "$bt" --repeat "$repeat" "${fault_args[@]+"${fault_args[@]}"}") ;;
        fabric-smartbft)
            cmd+=("$fabric_run" smartbft "$mode" "$trace_dir" "$staging" \
                --preset "$preset" --orderers "$nodes" --batch-timeout "$bt" --repeat "$repeat" "${fault_args[@]+"${fault_args[@]}"}") ;;
        *)
            echo "run-v2: unknown profile $profile" >&2
            CELL_RC=2; CELL_INTERRUPTED=0
            return 0 ;;
    esac

    "${cmd[@]}" >"$staging/run-v2-stdout.log" 2>&1 &
    CELL_PID=$!
    ACTIVE_CELL_PID="$CELL_PID"
    ACTIVE_STAGING="$staging"
    ACTIVE_REL="$(cell_field "$CURRENT_CELL_RECORD" 9)"

    ( watchdog_loop "$CELL_PID" "$hard_stop" "$marker" ) &
    WATCHDOG_PID=$!

    CELL_RC=0
    wait "$CELL_PID" || CELL_RC=$?
    CELL_INTERRUPTED=0
    if [ -e "$marker" ]; then
        CELL_INTERRUPTED=1
    fi
    if [ -n "$WATCHDOG_PID" ]; then
        if [ "$CELL_INTERRUPTED" -eq 1 ]; then
            # The leader exiting does not end the watchdog's job: if the
            # marker was set it may still be cleaning session descendants
            # (separate PGIDs). Let it finish (bounded internally), with an
            # outer bounded wait as a backstop.
            local wwaited=0
            while kill -0 "$WATCHDOG_PID" 2>/dev/null && [ "$wwaited" -lt 250 ]; do
                if [ -r "/proc/$WATCHDOG_PID/stat" ]; then
                    local wstate
                    wstate="$(awk '{print $3}' "/proc/$WATCHDOG_PID/stat" 2>/dev/null || true)"
                    [ "$wstate" = "Z" ] && break
                fi
                sleep 0.1; wwaited=$((wwaited + 1))
            done
            if kill -0 "$WATCHDOG_PID" 2>/dev/null; then
                kill "$WATCHDOG_PID" 2>/dev/null || true
                signal_session "$CELL_PID" KILL
            fi
            wait "$WATCHDOG_PID" 2>/dev/null || true
        else
            kill "$WATCHDOG_PID" 2>/dev/null || true
            wait "$WATCHDOG_PID" 2>/dev/null || true
        fi
        # Re-check the marker after the watchdog settles: it may have fired
        # in the window between leader exit and cancellation.
        if [ -e "$marker" ]; then
            CELL_INTERRUPTED=1
        fi
        WATCHDOG_PID=""
    fi
    ACTIVE_CELL_PID=""
    return 0
}

CURRENT_CELL_RECORD=""

measurement_state() {
    # measurement_state <published_dir>: one of
    # valid|failed_measurement|failed_preflight|failed_teardown|incomplete|malformed|missing
    # Reporter precedence: infra stages (failed_preflight/failed_teardown)
    # win over any summary; explicit failed_measurement is immutable; stage
    # ok requires summary valid=true (valid=false -> failed_measurement
    # semantics, raw untouched; missing/unusable summary -> incomplete).
    local pub="$1"
    python3 - "$pub" <<'PY'
import json, os, sys
pub = sys.argv[1]
def load(name):
    path = os.path.join(pub, name)
    if not os.path.isfile(path):
        return None, False
    try:
        data = json.load(open(path))
    except Exception:
        return None, True
    if not isinstance(data, dict):
        return None, True
    return data, False
manifest, m_bad = load("manifest.json")
summary, s_bad = load("run-summary.json")
stage = (manifest or {}).get("stage_status", "") or ""
if stage in ("failed_preflight", "failed_teardown"):
    print(stage)
elif stage == "failed_measurement":
    print("failed_measurement")
elif stage == "ok":
    if summary is not None and summary.get("valid") is True:
        print("valid")
    elif summary is not None and summary.get("valid") is False:
        print("failed_measurement")
    elif s_bad:
        print("malformed")
    else:
        print("incomplete")
elif m_bad or s_bad:
    print("malformed")
elif manifest is not None or summary is not None:
    print("incomplete")
else:
    print("missing")
PY
}

print_plan_lines() {
    local idx=0 rec cid exp profile nodes bt mode repeat cond rel fault_str cond_str
    printf 'preset=%s repeats=%s only_exp=%s fault_offset_sec=%s fault_duration_sec=%s deadline_local_rfc3339=%s deadline_unix=%s\n' \
        "$preset" "$repeats" "$only_exp" "$fault_offset" "$fault_duration" "$DEADLINE_RFC" "$DEADLINE_UNIX"
    for rec in "${CELLS_R[@]}"; do
        idx=$((idx + 1))
        cid="$(cell_field "$rec" 1)"; profile="$(cell_field "$rec" 3)"; nodes="$(cell_field "$rec" 4)"
        bt="$(cell_field "$rec" 5)"; mode="$(cell_field "$rec" 6)"; repeat="$(cell_field "$rec" 7)"
        cond="$(cell_field "$rec" 8)"; rel="$(cell_field "$rec" 9)"
        fault_str=""
        case "$mode" in
            kill1|kill2) fault_str=" --fault-offset-sec $fault_offset --fault-duration-sec $fault_duration" ;;
        esac
        cond_str=""
        [ "$cond" = "1" ] && cond_str=" [conditional_n10]"
        printf '%s. %s profile=%s nodes=%s batch_timeout=%s mode=%s rep-%s rel_dir=%s%s%s\n' \
            "$idx" "$cid" "$profile" "$nodes" "$bt" "$mode" "$repeat" "$rel" "$fault_str" "$cond_str"
    done
}

# --- fresh vs resume setup -----------------------------------------------------------

RUN_ID_FROM_PLAN=""
if [ "$resume_flag" -eq 1 ]; then
    if [ ! -f "$plan_path" ]; then
        echo "run-v2: --resume requires an existing frozen plan at $plan_path" >&2
        exit 1
    fi
    verify_plan_sha || { echo "run-v2: frozen plan at $plan_path failed its sha256 check; refusing to resume" >&2; exit 1; }
    RUN_ID_FROM_PLAN="$(json_get "$plan_path" run_id)"
    if [ -n "$resume_id" ] && [ -n "$RUN_ID_FROM_PLAN" ] && [ "$resume_id" != "$RUN_ID_FROM_PLAN" ]; then
        echo "run-v2: --resume $resume_id does not match frozen plan run_id=$RUN_ID_FROM_PLAN" >&2
        exit 2
    fi
    run_id="$RUN_ID_FROM_PLAN"
    case "$run_id" in
        ''|*[!A-Za-z0-9._-]*)
            echo "run-v2: frozen plan run_id '$run_id' is unsafe; refusing to resume" >&2
            exit 2 ;;
    esac
    rows_preset="$(json_get "$plan_path" preset)"
    rows_repeats="$(json_get "$plan_path" repeats)"
    rows_only="$(json_get "$plan_path" only_exp)"
    rows_reserve="$(json_get "$plan_path" aggregation_reserve_sec)"
    DEADLINE_RFC="$(json_get "$plan_path" deadline_local_rfc3339)"
    DEADLINE_UNIX="$(json_get "$plan_path" deadline_unix)"
    PLAN_SHA256="$(json_get "$plan_path" plan_sha256)"
    if [ "$preset_set" -eq 1 ] && [ -n "$rows_preset" ] && [ "$preset" != "$rows_preset" ]; then
        echo "run-v2: --preset $preset conflicts with frozen plan preset=$rows_preset" >&2
        exit 2
    fi
    if [ -n "$rows_preset" ]; then preset="$rows_preset"; fi
    if [ "$repeats_set" -eq 1 ] && [ -n "$rows_repeats" ] && [ "$repeats" != "$rows_repeats" ]; then
        echo "run-v2: --repeats $repeats conflicts with frozen plan repeats=$rows_repeats" >&2
        exit 2
    fi
    if [ -n "$rows_repeats" ]; then repeats="$rows_repeats"; fi
    if [ "$only_exp_set" -eq 1 ] && [ -n "$rows_only" ] && [ "$only_exp" != "$rows_only" ]; then
        echo "run-v2: --only-exp $only_exp conflicts with frozen plan only_exp=$rows_only" >&2
        exit 2
    fi
    if [ -n "$rows_only" ]; then only_exp="$rows_only"; fi
    case "$rows_preset" in
        mech90) fault_offset=30; fault_duration=30 ;;
        smoke) fault_offset=6; fault_duration=6 ;;
    esac
    if [ -n "$rows_reserve" ]; then reserve_sec="$rows_reserve"; fi
    if [ "$margin_set" -eq 0 ]; then
        case "$preset" in
            mech90) margin_sec="${SEMINAR_V2_MIN_LAUNCH_MARGIN_SEC:-180}" ;;
            smoke) margin_sec="${SEMINAR_V2_MIN_LAUNCH_MARGIN_SEC:-30}" ;;
        esac
    fi
    case "$DEADLINE_UNIX" in ''|*[!0-9-]*)
        echo "run-v2: frozen plan has no valid deadline_unix" >&2; exit 1 ;;
    esac
else
    if [ -e "$plan_path" ]; then
        echo "run-v2: $plan_path already exists (immutable plan). Use --resume [run-id] or a different --out." >&2
        exit 1
    fi
    if [ -n "$run_id_arg" ]; then
        run_id="$run_id_arg"
    elif [ -n "${SEMINAR_V2_RUN_ID:-}" ]; then
        run_id="$SEMINAR_V2_RUN_ID"
    else
        _ts="$(date -u +%Y%m%dT%H%M%S 2>/dev/null || echo unknowntime)"
        _sha="$(git -C "$SCRIPT_DIR" rev-parse --short=8 HEAD 2>/dev/null || echo nogit)"
        run_id="v2-${_ts}-${_sha}"
    fi
    resolve_deadline_fresh
    build_cells
    case "$run_id" in
        ''|*[!A-Za-z0-9._-]*)
            echo "run-v2: invalid run_id '$run_id' (allowed: A-Za-z0-9._-)" >&2
            exit 2 ;;
    esac
fi

if [ -z "${run_id:-}" ]; then
    echo "run-v2: could not determine run_id" >&2
    exit 1
fi

if [ "$archive_set" -eq 0 ]; then
    archive_dir="$SCRIPT_DIR/.archive/v2-$run_id"
fi
# Archive candidate is checked before any directory creation/writing as well.
check_not_protected "$archive_dir" "--archive-dir"

trace_dir="$archive_dir/trace"
staging_root="$archive_dir/work"

if [ "$resume_flag" -eq 1 ]; then
    load_plan_cells
fi

# Owned roots must be disjoint and free of pre-existing symlink
# entries anywhere inside them, before creating or writing anything.
check_roots_disjoint_and_tmpdir
reject_symlink_entries "$out_dir" "existing out tree"
reject_symlink_entries "$archive_dir" "existing archive tree"

# Reject unsafe pre-existing trees (e.g. out/runs or archive/work
# symlinks into v1) before creating or writing anything.
if [ -e "$out_dir/runs" ] || [ -L "$out_dir/runs" ]; then
    guard_path "$out_dir/runs" "$out_dir" "existing runs tree" "${PROTECTED[@]}"
fi
if [ -e "$archive_dir/work" ] || [ -L "$archive_dir/work" ]; then
    guard_path "$archive_dir/work" "$archive_dir" "existing archive work tree" "${PROTECTED[@]}"
fi
if [ -e "$archive_dir/runs" ] || [ -L "$archive_dir/runs" ]; then
    guard_path "$archive_dir/runs" "$archive_dir" "existing archive runs tree" "${PROTECTED[@]}"
fi
if [ -e "$archive_dir/trace" ] || [ -L "$archive_dir/trace" ]; then
    guard_path "$archive_dir/trace" "$archive_dir" "existing trace tree" "${PROTECTED[@]}"
fi

# The effective docker-lease lock/holder destinations are opened for
# truncation/writing by docker-lease.sh (for the global checks and by
# platform scripts): validate them at this same pre-write boundary,
# through symlinks (ELOOP fails closed in guard_path), against every
# protected path and both owned roots, in either ancestry direction.
lock_file="${SEMINAR_DOCKER_LOCK_FILE:-/tmp/seminar-bench-docker.lock}"
guard_path "$lock_file" "-" "docker lease lock" "${PROTECTED[@]}" "$out_dir" "$archive_dir"
guard_path "${lock_file}.holder" "-" "docker lease holder" "${PROTECTED[@]}" "$out_dir" "$archive_dir"

# F5: on resume the archive must be the canonical archive bound to this
# plan (host-info + archive-side binding), checked before mkdir/writes.
if [ "$resume_flag" -eq 1 ]; then
    verify_archive_binding
fi

# A fresh plan must never claim a nonempty existing archive: a bound
# archive (or any other pre-existing entry) belongs to the plan/run
# that created it, and rebinding it here would let this plan recover
# and report another plan's measurements. Checked before creating
# or writing anything under --out/--archive-dir (and before the
# global pre-check). An empty supplied archive directory is fine.
if [ "$resume_flag" -eq 0 ] && { [ -e "$archive_dir" ] || [ -L "$archive_dir" ]; }; then
    if [ ! -d "$archive_dir" ] || [ -n "$(find "$archive_dir" -mindepth 1 -print -quit 2>/dev/null)" ]; then
        echo "run-v2: refusing fresh run: archive dir '$archive_dir' already exists and is not empty (existing binding/evidence belongs to another plan); use --resume with its original --out or a new/empty --archive-dir" >&2
        exit 2
    fi
fi

# Create output/archive roots and the canonical files (plan first on fresh).
mkdir -p "$out_dir" || { echo "run-v2: cannot create --out dir $out_dir" >&2; exit 1; }

if [ "$resume_flag" -eq 0 ]; then
    write_plan_fresh
    derive_counts_from_plan
    write_host_info
    load_guard_state
    if [ "$COND_COUNT" -eq 0 ]; then
        write_guard_initial not_applicable "-"
    else
        write_guard_initial pending "-"
    fi
    CUTOFF_REACHED=0; CUTOFF_TRIGGERED_AT=""; CUTOFF_INTERRUPTED_CELL=""
    write_cutoff_state
    if [ "$dry_run" -eq 0 ]; then
        mkdir -p "$archive_dir" "$staging_root" || { echo "run-v2: cannot create archive dir $archive_dir" >&2; exit 1; }
        write_archive_binding || io_failure=1
    fi
else
    # Resume: preserve host-info/guard/cutoff/deadline exactly as frozen;
    # only create a canonical file when it is genuinely missing.
    derive_counts_from_plan
    if [ ! -f "$host_info_path" ]; then
        write_host_info
    fi
    load_guard_state
    if [ ! -f "$guard_path" ]; then
        if [ "$COND_COUNT" -eq 0 ]; then
            write_guard_initial not_applicable "-"
        else
            write_guard_initial pending "-"
        fi
    elif [ "$COND_COUNT" -eq 0 ] && [ "$GUARD_DECISION" = "pending" ]; then
        if [ -n "$SWAP_BASELINE_KB" ]; then
            write_guard_initial not_applicable "$SWAP_BASELINE_KB"
        else
            write_guard_initial not_applicable "-"
        fi
    fi
    load_cutoff_state
    if [ ! -f "$cutoff_path" ]; then
        write_cutoff_state
    fi
    if [ "$dry_run" -eq 0 ]; then
        mkdir -p "$archive_dir" "$staging_root" || { echo "run-v2: cannot create archive dir $archive_dir" >&2; exit 1; }
        write_archive_binding || io_failure=1
    fi
fi

if [ "$resume_flag" -eq 0 ] || [ ! -f "$out_dir/raw-digests.json" ]; then
    generate_raw_digests || io_failure=1
fi
if [ "$dry_run" -eq 1 ]; then
    if [ "$io_failure" -ne 0 ]; then
        echo "run-v2: artifact write failures during dry-run; refusing to declare success" >&2
        exit 1
    fi
    print_plan_lines
    printf 'required cells: %s (conditional_n10: %s, total: %s)\n' "$MAND_COUNT" "$COND_COUNT" "$TOTAL_COUNT"
    exit 0
fi

# On a real (non-dry) fresh run CELLS_R was built before the plan; on resume
# it was loaded from the frozen plan above.

# --- real run ------------------------------------------------------------------------

echo "run-v2: run_id=$run_id preset=$preset repeats=$repeats only_exp=$only_exp deadline=$DEADLINE_RFC"
echo "run-v2: out=$out_dir archive=$archive_dir plan_sha256=$PLAN_SHA256"

if ! run_global_docker_check; then
    echo "run-v2: global docker pre-check failed; aborting before any cell (foreign resources are never deleted)" >&2
    exit 1
fi

# Platform script precheck (scripts own their docker lease).
if ! command -v setsid >/dev/null 2>&1; then
    echo "run-v2: setsid is required for session-wide watchdog signaling; refusing to run without it" >&2
    exit 1
fi
missing_scripts=""
[ -x "$avalanche_run" ] || missing_scripts="$missing_scripts avalanche:$avalanche_run"
[ -x "$besu_run" ] || missing_scripts="$missing_scripts besu:$besu_run"
[ -x "$fabric_run" ] || missing_scripts="$missing_scripts fabric:$fabric_run"
if [ -n "$missing_scripts" ]; then
    echo "run-v2: missing platform scripts:$missing_scripts" >&2
    exit 1
fi

# Trace generation (once); reuse the frozen trace on resume.
trace_seed="${SEMINAR_V2_TRACE_SEED:-20261209}"
generate_trace() {
    guard_path "$trace_dir" "$archive_dir" "trace dir" "${PROTECTED[@]}"
    mkdir -p "$trace_dir"
    if [ -n "$tracegen_cmd" ]; then
        "$tracegen_cmd" --preset "$preset" --seed "$trace_seed" --out "$trace_dir"
    else
        (cd "$SCRIPT_DIR" && go run ./cmd/tracegen --preset "$preset" --seed "$trace_seed" --out "$trace_dir")
    fi
}
if [ ! -f "$trace_dir/trace.jsonl" ]; then
    if ! generate_trace; then
        echo "run-v2: tracegen failed" >&2
        exit 1
    fi
fi

load_cutoff_state
load_guard_state
cutoff_hit="$CUTOFF_REACHED"
guard_finalized=0
run_failure=0
if [ "$COND_COUNT" -eq 0 ]; then
    GUARD_DECISION="not_applicable"
    guard_finalized=1
fi

total_cells="${#CELLS_R[@]}"
index=0
for rec in "${CELLS_R[@]}"; do
    index=$((index + 1))
    CURRENT_CELL_RECORD="$rec"
    cell_id="$(cell_field "$rec" 1)"; profile="$(cell_field "$rec" 3)"
    nodes="$(cell_field "$rec" 4)"; bt="$(cell_field "$rec" 5)"; mode="$(cell_field "$rec" 6)"
    repeat_n="$(cell_field "$rec" 7)"; cond="$(cell_field "$rec" 8)"; rel="$(cell_field "$rec" 9)"
    pub_dir="$out_dir/runs/$rel"
    staging_dir="$staging_root/$rel"
    guard_path "$pub_dir" "$out_dir" "published cell path" "${PROTECTED[@]}"
    guard_path "$staging_dir" "$staging_root" "staging cell path" "${PROTECTED[@]}"
    mstate="$(measurement_state "$pub_dir")"
    if [ "$mstate" = "malformed" ]; then
        echo "run-v2: $cell_id published artifacts are unreadable/malformed; marking run non-success (attempt will be archived and retried)" >&2
        io_failure=1
    fi
    estate_raw="$(existing_cell_state "$pub_dir")"
    estatus="${estate_raw%%|*}"
    erest="${estate_raw#*|}"
    ereason="${erest%%|*}"

    if [ "$mstate" = "valid" ] || [ "$mstate" = "failed_measurement" ]; then
        echo "[$index/$total_cells] $cell_id skip ($mstate, never overwrite)"
        continue
    fi

    # Terminal skipped_cutoff state is preserved byte-for-byte on resume
    # (especially interrupted_in_flight=true); never rewritten or rerun.
    # Checked BEFORE any staging recovery: a timed-out partial attempt
    # behind a terminal skipped_cutoff is never republished as a result.
    if [ "$estatus" = "skipped_cutoff" ]; then
        echo "[$index/$total_cells] $cell_id skip (terminal skipped_cutoff preserved)"
        continue
    fi

    # Resume recovery: a prior attempt that reached a terminal result in
    # staging (valid or failed_measurement, same classification as the
    # published dir) but was interrupted before publication is archived
    # and published byte-for-byte here, with no rerun. Anything else in
    # staging (failed_preflight/incomplete/malformed/missing) is not
    # terminal evidence and follows the normal retry path below.
    if [ "$resume_flag" -eq 1 ]; then
        sstate="$(measurement_state "$staging_dir")"
        if [ "$sstate" = "valid" ] || [ "$sstate" = "failed_measurement" ]; then
            echo "[$index/$total_cells] $cell_id recovered terminal staging attempt ($sstate); publishing without rerun"
            if archive_cell_files "$staging_dir" "$rel"; then
                reset_published_cell "$rel"
                publish_cell_files "$staging_dir" "$rel"
            fi
            continue
        fi
    fi

    # Whole-host guard transition: the first conditional N=10 cell is only
    # reached after every N=7 cell (execution order), so finalize here.
    if [ "$cond" = "1" ] && [ "$guard_finalized" -eq 0 ]; then
        if [ "$cutoff_hit" -eq 1 ]; then
            recompute_guard cutoff
        else
            recompute_guard final
        fi
        guard_finalized=1
        echo "run-v2: n10 guard decision=$GUARD_DECISION"
    fi

    # Still blocked by the same guard decision: preserve skipped_guard
    # byte-for-byte, even if the deadline has since been reached.
    if [ "$cond" = "1" ] && [ "$estatus" = "skipped_guard" ] && [ "$GUARD_DECISION" != "allow" ] && [ "$ereason" = "$GUARD_DECISION" ]; then
        echo "[$index/$total_cells] $cell_id skip (skipped_guard preserved: $GUARD_DECISION)"
        continue
    fi

    if [ "$cutoff_hit" -eq 1 ]; then
        transition_skipped_cell "$rel" "$staging_dir" "$pub_dir" "$cell_id" skipped_cutoff cutoff_reached
        echo "[$index/$total_cells] $cell_id skipped_cutoff"
        continue
    fi
    if [ "$cond" = "1" ] && [ "$GUARD_DECISION" != "allow" ]; then
        transition_skipped_cell "$rel" "$staging_dir" "$pub_dir" "$cell_id" skipped_guard "$GUARD_DECISION"
        echo "[$index/$total_cells] $cell_id skipped_guard ($GUARD_DECISION)"
        continue
    fi

    now_epoch="$(now_unix)"
    case "$now_epoch" in ''|*[!0-9-]*) now_epoch="$(date +%s)" ;; esac
    if [ $(( now_epoch + margin_sec )) -ge "$DEADLINE_UNIX" ]; then
        cutoff_hit=1
        CUTOFF_REACHED=1
        CUTOFF_TRIGGERED_AT="$now_epoch"
        CUTOFF_INTERRUPTED_CELL=""
        transition_skipped_cell "$rel" "$staging_dir" "$pub_dir" "$cell_id" skipped_cutoff cutoff_reached
        write_cutoff_state
        echo "[$index/$total_cells] $cell_id skipped_cutoff (launch margin reached before deadline)"
        continue
    fi

    if [ "$nodes" = "7" ]; then
        ensure_swap_baseline
    fi

    # Retry path (failed_preflight/failed_teardown/incomplete/malformed or
    # previously guard-skipped now allowed): archive the previous staging
    # attempt, reset published artifacts as a unit.
    archive_attempt_if_any "$staging_dir" "$rel"
    if [ "$mstate" != "missing" ] || [ -n "$estatus" ]; then
        reset_published_cell "$rel"
    fi
    mkdir -p "$staging_dir" "$pub_dir"

    proj="$(project_for_cell "$profile" "$mode" "$nodes" "$repeat_n")"
    echo "[$index/$total_cells] $cell_id running (project=$proj)"

    if [ "$nodes" = "7" ]; then
        start_sampler "$staging_dir"
    fi

    cell_started_epoch="$(date +%s)"
    run_platform_cell "$profile" "$mode" "$nodes" "$bt" "$repeat_n" "$staging_dir" "$proj"
    cell_elapsed=$(( $(date +%s) - cell_started_epoch ))

    if [ "$nodes" = "7" ]; then
        stop_sampler
    fi

    # Completion race at the hard stop: a cell that finished on its own
    # (rc=0 with a terminal manifest) before the watchdog signal landed
    # is a completed attempt, not an interruption; the next launch hits
    # the cutoff margin check instead.
    if [ "$CELL_INTERRUPTED" -eq 1 ] && [ "$CELL_RC" -eq 0 ] && [ -f "$staging_dir/manifest.json" ]; then
        CELL_INTERRUPTED=0
    fi

    if [ "$CELL_INTERRUPTED" -eq 1 ]; then
        cutoff_hit=1
        CUTOFF_REACHED=1
        if [ -z "$CUTOFF_TRIGGERED_AT" ]; then
            CUTOFF_TRIGGERED_AT="$(date +%s)"
        fi
        CUTOFF_INTERRUPTED_CELL="$cell_id"
        echo "[$index/$total_cells] $cell_id interrupted in flight by cutoff watchdog (rc=$CELL_RC after ${cell_elapsed}s); cleaning up project $proj"
        if ! cleanup_project "$proj"; then
            run_failure=1
        fi
        # The interrupted cell publishes ONLY cell-state.json (no fabricated
        # manifest/run-summary/fault and no sampler files in published;
        # partial evidence is preserved in staging/archive above). On
        # archive/preservation failure nothing is replaced or published;
        # staging keeps the partial attempt for a later resume.
        if archive_cell_files "$staging_dir" "$rel"; then
            reset_published_cell "$rel"
            write_cell_state "$rel" "$cell_id" skipped_cutoff cutoff_reached 1
        fi
        write_cutoff_state
        continue
    fi

    if [ "$CELL_RC" -ne 0 ]; then
        echo "[$index/$total_cells] $cell_id platform exit=$CELL_RC after ${cell_elapsed}s (recorded; continuing)"
    else
        echo "[$index/$total_cells] $cell_id done in ${cell_elapsed}s"
    fi
    if archive_cell_files "$staging_dir" "$rel"; then
        publish_cell_files "$staging_dir" "$rel"
    fi
    if [ ! -f "$pub_dir/manifest.json" ]; then
        # Undocumented missing cell (e.g. platform CLI/preflight failure
        # with no terminal manifest): diagnostic stdout/logs are archived
        # above; this is never presented as a clean successful cell.
        echo "run-v2: $cell_id produced no manifest (platform rc=$CELL_RC); diagnostic archived, marking run non-success" >&2
        run_failure=1
    fi
done
CURRENT_CELL_RECORD=""
ACTIVE_STAGING=""; ACTIVE_REL=""

# Final cutoff/guard bookkeeping before reporting.
if [ "$cutoff_hit" -eq 1 ]; then
    CUTOFF_REACHED=1
    [ -n "$CUTOFF_TRIGGERED_AT" ] || CUTOFF_TRIGGERED_AT="$(now_unix)"
    write_cutoff_state
    if [ "$COND_COUNT" -gt 0 ]; then
        recompute_guard cutoff
    fi
else
    write_cutoff_state
    if [ "$COND_COUNT" -gt 0 ] && [ "$guard_finalized" -eq 0 ]; then
        recompute_guard final
    fi
fi

generate_raw_digests || io_failure=1

# The absolute deadline bounds the global post-check and reporting on
# EVERY path (real wall clock, never the frozen/test NOW override):
# budgets are fractional seconds to the absolute deadline with the
# timeout hard-KILL grace (2s) and a subsecond/integer-clock allowance
# (0.5s) INSIDE the remaining time, so TERM+KILL always lands before
# the deadline; with no sufficient budget the stage is not launched
# and the run fails nonzero instead of claiming timely success. The
# frozen deadline itself is never extended or recomputed here.
post_check_rc=0
post_budget="$(awk -v d="$DEADLINE_UNIX" -v n="$(date +%s.%N)" 'BEGIN{r = d - n; b = r - 4.5; if (b >= 0.25) { if (b > 33) b = 33; printf "%.3f", b }}')"
if [ -z "$post_budget" ]; then
    echo "run-v2: insufficient time before deadline for global docker post-check (grace/allowance included); not launching it and refusing timely success" >&2
    post_check_rc=1
elif ! run_global_docker_check "$post_budget"; then
    echo "run-v2: global docker post-check failed (leftover seminar.bench resources; foreign resources are never deleted)" >&2
    post_check_rc=1
fi

# Reporter: canonical contract with cmd/v2report.
report_args=(--v1-results "$v1_results")
if [ "$v1_archive_set" -eq 1 ]; then
    report_args+=(--v1-archive-dir "$v1_archive_dir")
fi
report_args+=(--v2-dir "$out_dir" --out-dir "$out_dir")

echo "run-v2: reporting plan=$plan_path out=$out_dir"
agg_rc=0
reporter_timeout="$(awk -v d="$DEADLINE_UNIX" -v n="$(date +%s.%N)" 'BEGIN{r = d - n; b = r - 2.5; if (b >= 0.25) printf "%.3f", b}')"
if [ -z "$reporter_timeout" ]; then
    echo "run-v2: insufficient time before deadline for reporting (KILL grace/allowance included); not launching reporter and refusing timely success" >&2
    agg_rc=1
elif [ -n "$report_cmd" ]; then
    timeout -k 2 "$reporter_timeout" "$report_cmd" "${report_args[@]}" || agg_rc=$?
else
    (cd "$SCRIPT_DIR" && timeout -k 2 "$reporter_timeout" go run ./cmd/v2report "${report_args[@]}") || agg_rc=$?
fi

if [ "$agg_rc" -ne 0 ]; then
    echo "run-v2: v2report exit=$agg_rc" >&2
    exit 1
fi
if [ "$io_failure" -ne 0 ]; then
    echo "run-v2: artifact copy/archive/read failures occurred; refusing to declare success" >&2
    exit 1
fi
if [ "$run_failure" -ne 0 ]; then
    echo "run-v2: undocumented/missing cell or cleanup failure occurred; refusing to declare success" >&2
    exit 1
fi
if [ "$post_check_rc" -ne 0 ]; then
    exit 1
fi
echo "run-v2: complete (run_id=$run_id out=$out_dir archive=$archive_dir)"
exit 0
