#!/usr/bin/env bash
# Single signed-trace run on an isolated 4-peer + 4-orderer Fabric 3.1.5
# cluster (Raft or SmartBFT), 1 action = 1 Fabric transaction via the Go
# Gateway runner (bench/seminar/fabric/runner).
# usage: run.sh <raft|smartbft> <baseline|rtt50|slow200|kill1|kill2>
#              <trace_dir> <out_dir>
#              [--preset full|smoke|mech90] [--orderers 4|7]
#              [--batch-timeout <dur>] [--fault-offset-sec N]
#              [--fault-duration-sec N] [--repeat N]
# env: SEMINAR_PROJECT (default seminar-fabric-<profile>-<mode>)
#
# Flow (all Docker work under ONE scripts/docker-lease.sh acquisition):
#   fabric_up (native #121 contract: operations endpoints in ports.json,
#   FABRIC_NETEM=1 selects orderer netem sidecars for delay modes)
#   -> fabric_check into a fresh probe-only staging dir (the canonical
#      trace_dir is never written) -> netem fault on ORDERER nodes
#      (rtt50: +25ms egress on orderer1..4; slow200: +200ms egress on a
#      verified follower) or kill1-leader arming (no netem sidecars; the
#      current leader is resolved at injection time from consensus
#      metrics and SIGKILLed) -> collect-metrics.sh + fabric runner
#   -> bounded teardown (sidecar rm, fabric_down, verify-clean)
#   -> finalize manifest.json -> cmd/runreport AFTER teardown.
# This script never touches the tracked runner-status.json and never calls
# the external preflight.sh (nested lease would deadlock and preflight
# would tear the cluster down); only unlocked lib.sh functions are used.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEMINAR_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LEASE_SH="$SEMINAR_DIR/scripts/docker-lease.sh"
FABRIC_COMPOSE="$SCRIPT_DIR/compose.yaml"
PHASE_TIMEOUT="${FABRIC_PHASE_TIMEOUT:-900}"
RUNNER_TIMEOUT_SEC="${FABRIC_RUNNER_TIMEOUT_SEC:-900}"

abs_path() { python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$1"; }

# paths_overlap <a> <b>: rc=0 when canonicalized paths are equal or one
# is inside the other. Defined early: the output/trace disjointness gate
# below runs before the lease and before ANY write to either tree.
paths_overlap() {
    python3 - "$1" "$2" <<'PYEOF'
import os, sys
a = os.path.realpath(sys.argv[1]); b = os.path.realpath(sys.argv[2])
sys.exit(0 if (a == b or a.startswith(b + os.sep) or b.startswith(a + os.sep)) else 1)
PYEOF
}

# --- argument parsing -----------------------------------------------------------
PROFILE=""; MODE=""; TRACE_DIR_ARG=""; OUT_DIR_ARG=""
PRESET="full"; FAULT_OFFSET=""; FAULT_DURATION=""; REPEAT=""; REPEAT_SET=0
ORDERERS=4; BATCH_TIMEOUT="2s"
POSITIONAL=()
usage_err() { echo "run.sh: $*" >&2; echo "usage: run.sh <raft|smartbft> <baseline|rtt50|slow200|kill1|kill2> <trace_dir> <out_dir> [--preset full|smoke|mech90] [--orderers 4|7] [--batch-timeout <dur>] [--fault-offset-sec N] [--fault-duration-sec N] [--repeat N]" >&2; exit 2; }
while [ "$#" -gt 0 ]; do
    case "$1" in
        --preset|--fault-offset-sec|--fault-duration-sec|--repeat|--orderers|--batch-timeout)
            [ "$#" -ge 2 ] || usage_err "flag $1 requires a value"
            case "$1" in
                --preset) PRESET="$2" ;;
                --fault-offset-sec) FAULT_OFFSET="$2" ;;
                --fault-duration-sec) FAULT_DURATION="$2" ;;
                --repeat) REPEAT="$2"; REPEAT_SET=1 ;;
                --orderers) ORDERERS="$2" ;;
                --batch-timeout) BATCH_TIMEOUT="$2" ;;
            esac
            shift 2 ;;
        --preset=*) PRESET="${1#--preset=}"; shift ;;
        --fault-offset-sec=*) FAULT_OFFSET="${1#--fault-offset-sec=}"; shift ;;
        --fault-duration-sec=*) FAULT_DURATION="${1#--fault-duration-sec=}"; shift ;;
        --repeat=*) REPEAT="${1#--repeat=}"; REPEAT_SET=1; shift ;;
        --orderers=*) ORDERERS="${1#--orderers=}"; shift ;;
        --batch-timeout=*) BATCH_TIMEOUT="${1#--batch-timeout=}"; shift ;;
        -h|--help) echo "usage: run.sh <raft|smartbft> <baseline|rtt50|slow200|kill1|kill2> <trace_dir> <out_dir> [--preset full|smoke|mech90] [--orderers 4|7] [--batch-timeout <dur>] [--fault-offset-sec N] [--fault-duration-sec N] [--repeat N]" >&2; exit 2 ;;
        --*) echo "run.sh: unknown flag $1" >&2; exit 2 ;;
        *) POSITIONAL+=("$1"); shift ;;
    esac
done
if [ "${#POSITIONAL[@]}" -ne 4 ]; then
    usage_err "want <raft|smartbft> <mode> <trace_dir> <out_dir>"
fi
PROFILE="${POSITIONAL[0]}"; MODE="${POSITIONAL[1]}"; TRACE_DIR_ARG="${POSITIONAL[2]}"; OUT_DIR_ARG="${POSITIONAL[3]}"
case "$PROFILE" in raft|smartbft) ;; *) echo "run.sh: unknown profile $PROFILE" >&2; exit 2 ;; esac
case "$MODE" in baseline|rtt50|slow200|kill1|kill2) ;; *) echo "run.sh: unknown mode $MODE" >&2; exit 2 ;; esac
case "$PRESET" in full|smoke|mech90) ;; *) usage_err "unknown preset $PRESET" ;; esac
case "$ORDERERS" in 4|7) ;; *) usage_err "unknown orderers $ORDERERS (want 4|7)" ;; esac
if ! printf '%s' "$BATCH_TIMEOUT" | grep -Eq '^[1-9][0-9]*(ms|s)$'; then
    usage_err "invalid --batch-timeout $BATCH_TIMEOUT (want ^[1-9][0-9]*(ms|s)$)"
fi
if [ "$MODE" = "kill2" ] && [ "$ORDERERS" != "4" ]; then
    usage_err "kill2 requires --orderers 4 (got $ORDERERS)"
fi
for _v in "$FAULT_OFFSET" "$FAULT_DURATION"; do
    [ -z "$_v" ] || case "$_v" in *[!0-9]*) usage_err "fault offset/duration must be non-negative integers" ;; esac
done
if [ "$REPEAT_SET" = "1" ]; then
    case "$REPEAT" in ''|*[!0-9]*|0) usage_err "--repeat must be a positive integer" ;; esac
fi
# Repeat identity: explicit --repeat wins; otherwise derive from a trailing
# rep-N out_dir component (run-all.sh cell layout; run-all never passes
# --repeat itself); disagreement is an error.
OUT_BASE="$(basename "${OUT_DIR_ARG%/}")"
REP_FROM_DIR=""
case "$OUT_BASE" in rep-[0-9]*) REP_FROM_DIR="${OUT_BASE#rep-}" ;; esac
if [ "$REPEAT_SET" = "1" ] && [ -n "$REP_FROM_DIR" ] && [ "$REPEAT" != "$REP_FROM_DIR" ]; then
    usage_err "--repeat=$REPEAT disagrees with out_dir rep-$REP_FROM_DIR"
fi
if [ -n "$REP_FROM_DIR" ]; then REPEAT="$REP_FROM_DIR"; REPEAT_SET=1; fi
[ "$REPEAT_SET" = "1" ] || REPEAT=1
if [ "$MODE" = "kill1" ] || [ "$MODE" = "kill2" ]; then
    if [ -z "$FAULT_OFFSET" ]; then if [ "$PRESET" = "smoke" ]; then FAULT_OFFSET=6; elif [ "$PRESET" = "mech90" ]; then FAULT_OFFSET=30; else FAULT_OFFSET=60; fi; fi
    if [ -z "$FAULT_DURATION" ]; then if [ "$PRESET" = "smoke" ]; then FAULT_DURATION=6; elif [ "$PRESET" = "mech90" ]; then FAULT_DURATION=30; else FAULT_DURATION=60; fi; fi
fi

# --- docker lease (once, outermost) ----------------------------------------------
PROJECT_RAW="${SEMINAR_PROJECT:-seminar-fabric-$PROFILE-$MODE}"
PROJECT="$(printf '%s' "$PROJECT_RAW" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]/-/g; s/^-*//; s/-*$//')"
[ -n "$PROJECT" ] || PROJECT="seminar-fabric-$PROFILE-$MODE"
export SEMINAR_PROJECT="$PROJECT"
TRACE_DIR="$(abs_path "$TRACE_DIR_ARG")"
OUT_DIR="$(abs_path "$OUT_DIR_ARG")"
# Fresh runtime per invocation: a reused runtime from an older #121
# topology generation carries incompatible crypto-config (fabric_up
# skips cryptogen when crypto-config/ exists).
RUNTIME_DIR="$(abs_path "$SEMINAR_DIR/.runtime/${PROJECT}-$(date +%Y%m%d%H%M%S)-$$")"
# Output/trace disjointness BEFORE lease, archive, or any write: an
# overlapping out_dir could place evidence (or deletes) inside the
# frozen canonical trace tree.
if paths_overlap "$TRACE_DIR" "$OUT_DIR"; then
    echo "run.sh: out_dir $OUT_DIR overlaps trace_dir $TRACE_DIR; refusing to write" >&2
    exit 2
fi

ancestor_is_lease() {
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
if [ "${SEMINAR_DOCKER_LEASE_HELD:-0}" != "1" ] && ! ancestor_is_lease; then
    REEXEC_EXTRA=()
    [ -n "$FAULT_OFFSET" ] && REEXEC_EXTRA+=(--fault-offset-sec "$FAULT_OFFSET")
    [ -n "$FAULT_DURATION" ] && REEXEC_EXTRA+=(--fault-duration-sec "$FAULT_DURATION")
    exec "$LEASE_SH" run "$PROJECT" -- \
        env SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_PROJECT="$PROJECT" \
        bash "$SCRIPT_DIR/run.sh" "$PROFILE" "$MODE" "$TRACE_DIR" "$OUT_DIR" \
        --preset "$PRESET" --orderers "$ORDERERS" --batch-timeout "$BATCH_TIMEOUT" --repeat "$REPEAT" "${REEXEC_EXTRA[@]+"${REEXEC_EXTRA[@]}"}"
fi
export SEMINAR_DOCKER_LEASE_HELD=1

# Unlocked Fabric helpers from #121 (fabric_up/fabric_check/fabric_down);
# this script holds the single lease and never nests another one.
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"
export FABRIC_ORDERERS="$ORDERERS" FABRIC_BATCH_TIMEOUT="$BATCH_TIMEOUT"

log() { echo "run.sh[$PROFILE/$MODE]: $*"; }
mkdir -p "$OUT_DIR" "$RUNTIME_DIR"

now_ms() {
    local v; v="$(date +%s%3N 2>/dev/null || true)"
    case "$v" in *[!0-9]*|"") echo $(( $(date +%s) * 1000 )) ;; *) echo "$v" ;; esac
}

# Fresh attempt isolation: archive any stale attempt evidence (preserved
# under attempts/attempt-N, never deleted) so no marker/metrics/raw file
# from a previous attempt in a reused out_dir can be consumed here.
archive_stale_evidence() {
    # Any archival failure aborts the attempt (return 1): a stale
    # trace-start.json must never survive into a new measurement, and
    # terminal evidence from a previous attempt is never overwritten.
    # The whole set is moved with rollback: if any mv fails midway, the
    # already-moved files are put back so no attempt is split.
    local stale="" f n=1 dest moved=""
    for f in trace-start.json raw-events.jsonl run-summary.json manifest.json \
        node-metrics.csv fault.json fault-record.json \
        platform_meta.json netem.json input-validation.json \
        fabric-runner.log kill1.log kill1-gate.log kill1-target.log kill1-target.txt \
        kill2.log kill2-gate.log kill2-targets.txt logs \
        collect-metrics.log teardown.log runreport.log runreport-build.log build.log \
        fabric-up.log fabric-check.log input-validation.log tools-build.log \
        netem-apply.log netem-clear.log netem-restore-check.log kill1-survivor-gate.log \
        measurement-classify.log metrics-series.log; do
        [ -e "$OUT_DIR/$f" ] && stale="$stale $f"
    done
    [ -n "$stale" ] || return 0
    while [ -e "$OUT_DIR/attempts/attempt-$n" ]; do n=$((n + 1)); done
    dest="$OUT_DIR/attempts/attempt-$n"
    if ! mkdir -p "$dest" 2>/dev/null || [ ! -d "$dest" ] || ! : >"$dest/.write-probe" 2>/dev/null; then
        log "archive failed: cannot create writable $dest"
        return 1
    fi
    rm -f "$dest/.write-probe"
    for f in $stale; do
        if ! mv "$OUT_DIR/$f" "$dest/"; then
            log "archive failed: cannot move $f to $dest; rolling back"
            for g in $moved; do mv "$dest/$g" "$OUT_DIR/" 2>/dev/null || true; done
            rmdir "$dest" 2>/dev/null || true
            return 1
        fi
        moved="$moved $f"
    done
    log "archived stale evidence:$stale -> attempts/attempt-$n"
    return 0
}
STALE_ARCHIVE_FAILED=0
if ! archive_stale_evidence; then
    # Abort BEFORE any further write to this output directory (no
    # platform_meta, no manifest finalize, no teardown logs): the old
    # marker/manifest/summary/raw evidence stays byte-identical and the
    # caller can repair the archive blockage and retry cleanly.
    echo "run.sh: stale evidence archival failed for $OUT_DIR; aborting without writing to it" >&2
    exit 1
fi

# --- state -------------------------------------------------------------------------
STAGE_STATUS="ok"; STAGE_REASON=""
PREFLIGHT_OK=0; MEASURE_OK=1; TEARDOWN_OK=0
CLUSTER_UP=0; COLLECTOR_PID=""; KILL1_PID=""; KILL2_PID=""
NETEM_APPLIED=0; NETEM_JSON="$OUT_DIR/netem.json"
FOREGROUND_PID=""
PLATFORM_META_SRC="$OUT_DIR/platform_meta.json"
CHECK_STAGE_DIR="$RUNTIME_DIR/check-trace-$$"
KILL1_TARGET_NODE=""
NETEM_SIDECARS=()
SLOW200_TARGET=""; SLOW200_REF=""
COLLECTOR_EARLY_EXIT=0; COLLECTOR_RC=0

fail_stage() {
    if [ "$STAGE_STATUS" = "ok" ]; then STAGE_STATUS="$1"; fi
    [ -n "$STAGE_REASON" ] || STAGE_REASON="$2"
    log "stage=$1 reason=$2"
}

# run_timed_fn <timeout-sec> <logfile> <fn> <args...> (preflight.sh pattern:
# shell functions cannot be exec'd by timeout(1), so run the lib function in
# a child bash that sources lib.sh; returns the child rc, 124 on timeout).
run_timed_fn() {
    # Backgrounded under setsid with FOREGROUND_PID set: a TERM trap then
    # interrupts the wait immediately and kills the whole phase group
    # (bounded) instead of being deferred behind a synchronous phase.
    local tmo="$1" logfile="$2"; shift 2
    setsid timeout -k 10s "${tmo}s" bash -c '. "$1"; shift; "$@"' _ "$SCRIPT_DIR/lib.sh" "$@" >>"$logfile" 2>&1 &
    FOREGROUND_PID=$!
    wait "$FOREGROUND_PID"; local rc=$?
    FOREGROUND_PID=""
    return "$rc"
}

container_name_for() { printf '%s-%s-1' "$PROJECT" "$1"; }

# ports_ops_endpoint <orderers.ordererN|peers.OrgN>: prints
# operations_host:operations_port from ports.json (native #121 contract);
# empty when absent.
ports_ops_endpoint() {
    [ -f "$RUNTIME_DIR/ports.json" ] || return 0
    python3 - "$RUNTIME_DIR/ports.json" "$1" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
cur = d
for part in sys.argv[2].split("."):
    cur = cur.get(part) if isinstance(cur, dict) else None
    if cur is None:
        sys.exit(0)
port = cur.get("operations_port")
if port:
    print("%s:%s" % (cur.get("operations_host") or cur.get("host") or "127.0.0.1", port))
PYEOF
}

stop_pid_bounded() {
    local _pid="$1" _grace="${2:-10}" _i=0
    [ -n "$_pid" ] || return 0
    kill "$_pid" 2>/dev/null || true
    while kill -0 "$_pid" 2>/dev/null && [ "$_i" -lt $((_grace * 10)) ]; do sleep 0.1; _i=$((_i + 1)); done
    if kill -0 "$_pid" 2>/dev/null; then kill -9 "$_pid" 2>/dev/null || true; fi
    wait "$_pid" 2>/dev/null || true
}
stop_collector() {
    # Distinguish our own TERM stop (collector exits 0 on trap) from a
    # premature collector death detected via its wait status.
    COLLECTOR_EARLY_EXIT=0; COLLECTOR_RC=0
    [ -n "$COLLECTOR_PID" ] || return 0
    if ! kill -0 "$COLLECTOR_PID" 2>/dev/null; then
        wait "$COLLECTOR_PID" 2>/dev/null; COLLECTOR_RC=$?
        COLLECTOR_EARLY_EXIT=1
        COLLECTOR_PID=""
        return 0
    fi
    stop_pid_bounded "$COLLECTOR_PID" "${COLLECT_STOP_GRACE_SEC:-15}"
    COLLECTOR_PID=""
    return 0
}

remove_netem_sidecars() {
    local s lbl
    for s in "${NETEM_SIDECARS[@]+"${NETEM_SIDECARS[@]}"}"; do
        lbl="$(timeout 10 docker inspect -f '{{index .Config.Labels "seminar.project"}}' "$s" 2>/dev/null || true)"
        [ "$lbl" = "$PROJECT" ] && timeout 30 docker rm -f "$s" >/dev/null 2>&1 || true
    done
    NETEM_SIDECARS=()
}

teardown() {
    stop_collector
    remove_netem_sidecars
    local ok=1
    : >"$OUT_DIR/teardown.log"
    declare -F save_orderer_logs >/dev/null 2>&1 && save_orderer_logs || true
    if [ "$CLUSTER_UP" = "1" ] || [ -f "$RUNTIME_DIR/ports.json" ]; then
        if ! run_timed_fn 300 "$OUT_DIR/teardown.log" fabric_down "$PROJECT" "$RUNTIME_DIR"; then
            ok=0; log "fabric_down failed (see teardown.log)"
        fi
    fi
    CLUSTER_UP=0
    if ! timeout 120 "$LEASE_SH" verify-clean "$PROJECT" >>"$OUT_DIR/teardown.log" 2>&1; then
        ok=0; log "verify-clean failed (see teardown.log)"
    fi
    TEARDOWN_OK="$ok"
    [ "$ok" = "1" ] || fail_stage "failed_teardown" "teardown_or_verify_clean_failed"
}

finalize_manifest() {
    TRACE_SHA=""; WARMUP_SHA=""
    case "$PRESET" in smoke) EXPECTED_TIMED=80 ;; mech90) EXPECTED_TIMED=360 ;; *) EXPECTED_TIMED=720 ;; esac
    if [ -f "$OUT_DIR/input-validation.json" ]; then
        TRACE_SHA="$(jq -r '.trace_sha256 // empty' "$OUT_DIR/input-validation.json" 2>/dev/null || true)"
        WARMUP_SHA="$(jq -r '.warmup_sha256 // empty' "$OUT_DIR/input-validation.json" 2>/dev/null || true)"
    fi
    if [ -z "$TRACE_SHA" ] && [ -f "$TRACE_DIR/trace.jsonl" ]; then
        TRACE_SHA="$(sha256sum "$TRACE_DIR/trace.jsonl" | awk '{print $1}')"
    fi
    if [ -z "$WARMUP_SHA" ] && [ -f "$TRACE_DIR/warmup.jsonl" ]; then
        WARMUP_SHA="$(sha256sum "$TRACE_DIR/warmup.jsonl" | awk '{print $1}')"
    fi
    local consensus="etcdraft"
    [ "$PROFILE" = "smartbft" ] && consensus="BFT"
python3 - "$OUT_DIR/manifest.json" "$PROFILE" "$MODE" "$PRESET" "$REPEAT" "$TRACE_SHA" "$WARMUP_SHA" \
    "$EXPECTED_TIMED" "$STAGE_STATUS" "$STAGE_REASON" "$TEARDOWN_OK" \
    "$PLATFORM_META_SRC" "$OUT_DIR/fault.json" "$NETEM_JSON" "$OUT_DIR/trace-start.json" \
    "$PROJECT" "$consensus" <<'PY'
import json, os, sys
(out_path, profile, mode, preset, repeat, trace_sha, warmup_sha, expected,
 stage_status, stage_reason, teardown_ok, meta_src, fault_path,
 netem_path, trace_start_path, project, consensus) = sys.argv[1:18]
meta = {}
if meta_src and os.path.isfile(meta_src):
    try: meta = {str(k): str(v) for k, v in json.load(open(meta_src)).items()}
    except Exception: meta = {}
meta["teardown_ok"] = "true" if str(teardown_ok) == "1" else "false"
meta["project"] = project
meta["consensus"] = consensus
fault = None
if mode == "kill2" and fault_path and os.path.isfile(fault_path):
    try:
        raw = json.load(open(fault_path))
        # Diagnostic no-stop faults from the shared helper are not an
        # injection: never publish them in the manifest.
        fault = {
            "fault_type": "kill2",
            "target_node": raw.get("target_node") or "",
            "target_role": raw.get("target_role") or "orderer-quorum",
            "signal_ts_ms": raw.get("signal_ts_ms") or 0,
            "actual_stop_ts_ms": raw.get("actual_stop_ts_ms"),
            "observed_loss_ts_ms": raw.get("observed_loss_ts_ms"),
            "actual_start_ts_ms": raw.get("actual_start_ts_ms"),
            "resync_ts_ms": raw.get("resync_ts_ms"),
            "overlap_tx_count": raw.get("overlap_tx_count"),
            "target_nodes": raw.get("target_nodes") or [],
            "target_containers": raw.get("target_containers") or [],
            "restarted_nodes": raw.get("restarted_nodes") or [],
            "kept_down_nodes": raw.get("kept_down_nodes") or [],
            "recovery_start_ts_ms": raw.get("recovery_start_ts_ms"),
            "kept_down_confirmed": raw.get("kept_down_confirmed", False),
            "target_errors": raw.get("target_errors") or {},
            "netem_rtt_before_ms": None,
            "netem_rtt_during_ms": None,
            "netem_rtt_after_ms": None,
        }
        if raw.get("actual_stop_ts_ms") is None:
            fault = None
    except Exception:
        fault = None
elif mode == "kill1" and fault_path and os.path.isfile(fault_path):
    try:
        raw = json.load(open(fault_path))
        fault = {
            "fault_type": "kill1",
            "target_node": raw.get("target_node") or "",
            "target_role": raw.get("target_role") or "orderer-leader",
            "signal_ts_ms": raw.get("signal_ts_ms") or 0,
            "actual_stop_ts_ms": raw.get("actual_stop_ts_ms"),
            "observed_loss_ts_ms": raw.get("observed_loss_ts_ms"),
            "actual_start_ts_ms": raw.get("actual_start_ts_ms"),
            "resync_ts_ms": raw.get("resync_ts_ms"),
            "overlap_tx_count": raw.get("overlap_tx_count"),
            "leader_change_observed": raw.get("leader_change_observed"),
            "leader_change_during_outage": raw.get("leader_change_during_outage"),
            "netem_rtt_before_ms": None,
            "netem_rtt_during_ms": None,
            "netem_rtt_after_ms": None,
        }
    except Exception:
        fault = None
elif mode in ("rtt50", "slow200") and fault_path and os.path.isfile(fault_path):
    try:
        raw = json.load(open(fault_path))
        fault = {
            "fault_type": mode,
            "target_node": raw.get("target_node") or "",
            "target_role": raw.get("target_role") or "orderer",
            "signal_ts_ms": raw.get("signal_ts_ms") or 0,
            "actual_stop_ts_ms": raw.get("actual_stop_ts_ms"),
            "observed_loss_ts_ms": raw.get("observed_loss_ts_ms"),
            "actual_start_ts_ms": raw.get("actual_start_ts_ms"),
            "resync_ts_ms": raw.get("resync_ts_ms"),
            "overlap_tx_count": raw.get("overlap_tx_count"),
            "netem_rtt_before_ms": raw.get("netem_rtt_before_ms"),
            "netem_rtt_during_ms": raw.get("netem_rtt_during_ms"),
            "netem_rtt_after_ms": raw.get("netem_rtt_after_ms"),
        }
    except Exception:
        fault = None
elif mode in ("rtt50", "slow200") and netem_path and os.path.isfile(netem_path):
    try:
        raw = json.load(open(netem_path))
        fault = {
            "fault_type": mode,
            "target_node": "" if mode == "rtt50" else "orderer4",
            "target_role": "orderer",
            "signal_ts_ms": 0,
            "actual_stop_ts_ms": None,
            "observed_loss_ts_ms": None,
            "actual_start_ts_ms": None,
            "resync_ts_ms": None,
            "overlap_tx_count": None,
            "netem_rtt_before_ms": raw.get("netem_rtt_before_ms"),
            "netem_rtt_during_ms": raw.get("netem_rtt_during_ms"),
            "netem_rtt_after_ms": raw.get("netem_rtt_after_ms"),
        }
    except Exception:
        fault = None
trace_start_ms = None
if trace_start_path and os.path.isfile(trace_start_path):
    try: trace_start_ms = int(json.load(open(trace_start_path)).get("trace_start_ts_ms"))
    except Exception: trace_start_ms = None
manifest = {
    "schema_version": "v1",
    "profile": "fabric-" + profile,
    "mode": mode,
    "repeat": int(repeat or 1),
    "preset": preset,
    "trace_sha256": trace_sha,
    "warmup_sha256": warmup_sha,
    "expected_timed_actions": int(expected or 0),
    "actions_per_tx": 1,
    "trace_start_ts_ms": trace_start_ms,
    "stage_status": stage_status,
    "stage_reason": stage_reason,
    "fault": fault,
    "platform_meta": meta,
}
with open(out_path, "w") as f:
    json.dump(manifest, f, indent=2); f.write("\n")
PY
    # runreport derivation of expected_actions uses manifest values above;
    # keep EXPECTED_TIMED visible to emit_runreport fallback.
    EXPECTED_TIMED_OUT="$EXPECTED_TIMED"
}

emit_runreport() {
    VALID=false; APPLIED=0
    local report_bin="${RUNREPORT_BIN:-$RUNTIME_DIR/bin/runreport}"
    if [ ! -x "$report_bin" ]; then
        mkdir -p "$(dirname "$report_bin")"
        (cd "$SEMINAR_DIR" && timeout 300 go build -o "$report_bin" ./cmd/runreport) >"$OUT_DIR/runreport-build.log" 2>&1 || report_bin=""
    fi
    local -a report_args=(--trace "$TRACE_DIR/trace.jsonl" --raw "$OUT_DIR/raw-events.jsonl"
        --manifest "$OUT_DIR/manifest.json" --metrics "$OUT_DIR/node-metrics.csv"
        --out "$OUT_DIR/run-summary.json")
    if [ "$MODE" = "kill1" ] || [ "$MODE" = "kill2" ]; then
        report_args+=(--fault "$OUT_DIR/fault.json" --fault-out "$OUT_DIR/fault-record.json"
            --expected-fault-offset-sec "$FAULT_OFFSET"
            --expected-fault-duration-sec "$FAULT_DURATION")
    fi
    local rc=1
    if [ -n "$report_bin" ] && [ -x "$report_bin" ]; then
        timeout 180 "$report_bin" "${report_args[@]}" >"$OUT_DIR/runreport.log" 2>&1; rc=$?
    fi
    if [ "$rc" != "0" ] || [ ! -f "$OUT_DIR/run-summary.json" ]; then
        (cd "$SEMINAR_DIR" && timeout 300 go run ./cmd/runreport "${report_args[@]}") >"$OUT_DIR/runreport.log" 2>&1; rc=$?
    fi
    if [ "$rc" = "0" ] && [ -f "$OUT_DIR/run-summary.json" ]; then
        VALID="$(jq -r '.valid // false' "$OUT_DIR/run-summary.json" 2>/dev/null || echo false)"
        APPLIED="$(jq -r '.applied // 0' "$OUT_DIR/run-summary.json" 2>/dev/null || echo 0)"
        log "run-summary valid=$VALID applied=$APPLIED stage=$STAGE_STATUS teardown_ok=$TEARDOWN_OK"
    else
        log "runreport failed (see runreport.log)"; cat "$OUT_DIR/runreport.log" 2>/dev/null || true
        # Honest fallback: counts are computed from the actual raw events
        # (never synthetic zeros presented as measurements), the durable
        # manifest is re-finalized so stage_status agrees with the
        # terminal failure, and a measurement-phase failure outranks a
        # simultaneous teardown failure (run-all never remeasures it).
        python3 - "$OUT_DIR/run-summary.json" "$PROFILE" "$MODE" "$REPEAT" "${EXPECTED_TIMED_OUT:-0}" "$STAGE_REASON" "$OUT_DIR/raw-events.jsonl" <<'PYEOF'
import json, sys, os
out_path, profile, mode, repeat, expected, reason, raw_path = sys.argv[1:8]
counts = {"applied": 0, "rejected": 0, "invalid_mvcc": 0, "timeouts": 0, "errors": 0}
submitted = set()
if os.path.isfile(raw_path):
    for line in open(raw_path):
        line = line.strip()
        if not line:
            continue
        try:
            ev = json.loads(line)
        except Exception:
            continue
        st = ev.get("status", "")
        if st == "applied": counts["applied"] += 1
        elif st == "rejected": counts["rejected"] += 1
        elif st == "invalid_mvcc": counts["invalid_mvcc"] += 1
        elif st == "timeout": counts["timeouts"] += 1
        else: counts["errors"] += 1
        if int(ev.get("submit_ts_ms") or 0) > 0:
            submitted.add(ev.get("action_id", ""))
summary = {
    "schema_version": "v1", "profile": "fabric-" + profile, "mode": mode,
    "repeat": int(repeat or 1), "valid": False,
    "invalid_reasons": ["runreport_unavailable", reason or "runreport_unavailable"],
    "expected_actions": int(expected or 0), "unique_submitted": len(submitted),
    **counts,
    "window_breakdown": {},
}
json.dump(summary, open(out_path, "w"), indent=2)
PYEOF
        if [ "$STAGE_STATUS" = "ok" ] || [ "$STAGE_STATUS" = "failed_teardown" ]; then
            STAGE_STATUS="failed_measurement"; STAGE_REASON="runreport_failed"
            MEASURE_OK=0
            log "stage=failed_measurement reason=runreport_failed (outranks teardown; manifest re-finalized)"
        fi
        finalize_manifest
    fi
}

SIGNAL_CLEANUP_DONE=0
on_signal() {
    trap - TERM INT
    [ "$SIGNAL_CLEANUP_DONE" = "1" ] && exit 143
    SIGNAL_CLEANUP_DONE=1
    log "signal received: bounded cleanup before lease release"
    if [ -n "$FOREGROUND_PID" ]; then
        kill -TERM -"$FOREGROUND_PID" 2>/dev/null || kill -TERM "$FOREGROUND_PID" 2>/dev/null || true
        stop_pid_bounded "$FOREGROUND_PID" 15
        FOREGROUND_PID=""
    fi
    stop_pid_bounded "${KILL1_PID:-}" 10; KILL1_PID=""
    stop_pid_bounded "${KILL2_PID:-}" 10; KILL2_PID=""
    if [ -f "$OUT_DIR/trace-start.json" ]; then
        fail_stage "failed_measurement" "interrupted_by_signal"
    else
        fail_stage "failed_preflight" "interrupted_by_signal"
    fi
    teardown
    if declare -F finalize_manifest >/dev/null 2>&1 && declare -F emit_runreport >/dev/null 2>&1; then
        finalize_manifest
        emit_runreport
    fi
    exit 143
}
trap on_signal TERM INT

# --- platform_meta (static per-mode semantics, D2) ------------------------------------
FAULT_SEMANTICS=""
case "$MODE" in
    baseline) FAULT_SEMANTICS="none" ;;
    rtt50) _rtt_targets=""; for _n in $(seq 1 "${ORDERERS:-4}"); do _rtt_targets="${_rtt_targets:+$_rtt_targets,}orderer${_n}"; done; FAULT_SEMANTICS="egress_delay_ms=25 targets=$_rtt_targets expected_rtt_added_ms=50" ;;
    slow200) FAULT_SEMANTICS="egress_delay_ms=200 targets=verified-follower-at-setup expected_rtt_added_ms=200" ;;
    kill1) FAULT_SEMANTICS="kill1-leader: SIGKILL current orderer leader resolved at injection time, target_role=orderer-leader" ;;
    kill2) FAULT_SEMANTICS="kill2-quorum: SIGKILL orderer leader + first follower, restart follower only, leader kept down, target_role=orderer-quorum" ;;
esac
python3 - "$PLATFORM_META_SRC" "$PROFILE" "$MODE" "$FAULT_SEMANTICS" "$FABRIC_ENDORSEMENT_POLICY" "$ORDERERS" "$BATCH_TIMEOUT" <<'PY'
import json, sys
out, profile, mode, semantics, policy, orderers, batch_timeout = sys.argv[1:8]
meta = {
    "fabric_version": "3.1.5",
    "consensus": "BFT" if profile == "smartbft" else "etcdraft",
    "channel_id": "warehouse",
    "chaincode": "seminar",
    "endorsement_policy": policy,
    "gateway": "github.com/hyperledger/fabric-gateway v1.10.1",
    "runner": "fabric-gateway-go",
    "actions_per_tx": "1",
    "fault_semantics": semantics,
    "orderer_count": str(orderers),
    "peer_count": "4",
    "node_count": str(int(orderers) + 4),
    "batch_timeout": batch_timeout,
}
json.dump(meta, open(out, "w"), indent=2)
PY

# --- preparation: tools, input validation, binaries -----------------------------------
for tool in jq curl python3 docker go; do
    command -v "$tool" >/dev/null 2>&1 || { log "missing tool: $tool"; fail_stage "failed_preflight" "missing_tool_$tool"; }
done

# Input shape + provenance (BEFORE any cluster work). Counts/schedules come
# from the preset, never the input; digests are hashed from the actual
# bytes and stale sidecars must agree. The canonical trace_dir is only
# read here (and by the runner) - never written.
if [ "$STAGE_STATUS" = "ok" ]; then
    if python3 "$SCRIPT_DIR/runner/validate-input.py" "$TRACE_DIR" "$PRESET" "$OUT_DIR/input-validation.json" >"$OUT_DIR/input-validation.log" 2>&1; then
        log "input validation ok ($(jq -c '{timed_count,warmup_count}' "$OUT_DIR/input-validation.json" 2>/dev/null))"
    else
        cat "$OUT_DIR/input-validation.log"
        fail_stage "failed_preflight" "input_shape_mismatch"
    fi
fi

BIN_DIR="$RUNTIME_DIR/bin"; mkdir -p "$BIN_DIR"
RUNNER_BIN="${FABRIC_RUNNER_BIN:-$BIN_DIR/fabric-runner}"
RUNREPORT_BIN="${RUNREPORT_BIN:-$BIN_DIR/runreport}"
if [ "$STAGE_STATUS" = "ok" ]; then
    if ! (cd "$SCRIPT_DIR/runner" && timeout 600 go build -o "$RUNNER_BIN" .) >"$OUT_DIR/build.log" 2>&1; then
        fail_stage "failed_preflight" "fabric_runner_build_failed"
    elif ! (cd "$SEMINAR_DIR" && timeout 300 go build -o "$RUNREPORT_BIN" ./cmd/runreport) >>"$OUT_DIR/build.log" 2>&1; then
        fail_stage "failed_preflight" "runreport_build_failed"
    fi
fi

# Tools image (cryptogen/configtxgen/osnadmin/peer) - build only if missing.
if [ "$STAGE_STATUS" = "ok" ]; then
    if ! docker image inspect "$FABRIC_TOOLS_IMAGE" >/dev/null 2>&1; then
        TARGET_ARCH="$(uname -m)"
        case "$TARGET_ARCH" in aarch64|arm64) TARGET_ARCH=arm64 ;; x86_64|amd64) TARGET_ARCH=amd64 ;; esac
        if ! timeout "$PHASE_TIMEOUT" docker build --build-arg "TARGETARCH=$TARGET_ARCH" \
            -t "$FABRIC_TOOLS_IMAGE" "$SCRIPT_DIR/tools" >"$OUT_DIR/tools-build.log" 2>&1; then
            fail_stage "failed_preflight" "tools_image_build_failed"
        fi
    fi
fi

# --- cluster up: fabric_up (native contract) -> fabric_check ------------------------
if [ "$STAGE_STATUS" = "ok" ]; then
    : >"$OUT_DIR/fabric-up.log"
    CLUSTER_UP=1
    if [ "$MODE" = "rtt50" ] || [ "$MODE" = "slow200" ]; then
        # Native #121 contract: FABRIC_NETEM=1 makes fabric_up also start
        # the orderer netem sidecars (<project>-ordererN-netem).
        export FABRIC_NETEM=1
    fi
    if ! run_timed_fn "$PHASE_TIMEOUT" "$OUT_DIR/fabric-up.log" fabric_up "$PROFILE" "$PROJECT" "$RUNTIME_DIR"; then
        cat "$OUT_DIR/fabric-up.log"
        fail_stage "failed_preflight" "fabric_up_failed"
    else
        log "fabric_up ok"
    fi
fi

# Native #121 contract: fabric_up publishes operations_host/operations_port
# for every peer/orderer in <runtime>/ports.json and (with FABRIC_NETEM=1)
# starts the orderer netem sidecars. No override recreate, no runtime
# config patching. Just wait until the ops endpoints answer.
if [ "$STAGE_STATUS" = "ok" ] && [ "$CLUSTER_UP" = "1" ]; then
    OPS_OK=0
    for _ in $(seq 1 60); do
        OEP="$(ports_ops_endpoint orderers.orderer1)"
        PEP="$(ports_ops_endpoint peers.Org1)"
        if [ -n "$OEP" ] && [ -n "$PEP" ] && [ "$OEP" != ":" ] && [ "$PEP" != ":" ] \
            && curl -s -m 3 "http://${OEP}/healthz" >/dev/null 2>&1 \
            && curl -s -m 3 "http://${PEP}/healthz" >/dev/null 2>&1; then
            OPS_OK=1; break
        fi
        sleep 2
    done
    if [ "$OPS_OK" != "1" ]; then
        fail_stage "failed_preflight" "operations_endpoints_not_ready"
    else
        log "operations endpoints ready (native ports.json)"
    fi
fi

# fabric_check writes probe artifacts into its trace_dir argument: use a
# FRESH probe-only staging dir under the runtime, never the canonical
# (frozen) run-all trace_dir.
if [ "$STAGE_STATUS" = "ok" ] && [ "$CLUSTER_UP" = "1" ]; then
    if paths_overlap "$TRACE_DIR" "$CHECK_STAGE_DIR"; then
        fail_stage "failed_preflight" "check_staging_overlaps_trace_dir"
    fi
    rm -rf "$CHECK_STAGE_DIR"; mkdir -p "$CHECK_STAGE_DIR"
    : >"$OUT_DIR/fabric-check.log"
    if [ "$STAGE_STATUS" != "ok" ]; then
        : # staging overlap already failed preflight above; skip check
    elif ! run_timed_fn "$PHASE_TIMEOUT" "$OUT_DIR/fabric-check.log" fabric_check "$PROFILE" "$PROJECT" "$RUNTIME_DIR" "$CHECK_STAGE_DIR"; then
        cat "$OUT_DIR/fabric-check.log"
        fail_stage "failed_preflight" "fabric_check_failed"
    else
        PREFLIGHT_OK=1
        log "fabric_check ok (cluster left UP, staging=$CHECK_STAGE_DIR)"
    fi
fi

# --- metrics helpers (native ports.json endpoints; docker port fallback) ----------
ops_port_for() { # ops_port_for <service> <container_port> (fallback resolution)
    timeout 5 docker port "$(container_name_for "$1")" "$2" 2>/dev/null | head -n 1 | sed 's/.*://'
}
fetch_orderer_metrics() { # fetch_orderer_metrics <ordererN> -> text or rc=1 (target channel samples)
    local ep port text
    ep="$(ports_ops_endpoint "orderers.$1")"
    if [ -n "$ep" ]; then
        text="$(timeout 6 curl -s --max-time 5 "http://${ep}/metrics" 2>/dev/null)" && [ -n "$text" ] && { printf '%s' "$text"; return 0; }
    fi
    port="$(ops_port_for "$1" 8443)"
    [ -n "$port" ] || return 1
    timeout 6 curl -s --max-time 5 "http://127.0.0.1:${port}/metrics"
}
metric_val() { # metric_val <text> <name>: target-channel sample only (${FABRIC_CHANNEL_ID:-warehouse})
    local ch="${FABRIC_CHANNEL_ID:-warehouse}" line
    line="$(printf '%s\n' "$1" | grep -E "^$2\\{[^}]*channel=\"${ch}\"[^}]*\\}" | head -n 1)"
    if [ -z "$line" ]; then
        line="$(printf '%s\n' "$1" | grep -E "^$2(\\{| )" | grep -v 'channel="' | head -n 1)"
    fi
    [ -n "$line" ] || return 1
    printf '%s' "$line" | awk '{print $NF}'
}
# current_leader: prints ordererN of the CURRENT consensus leader for the
# target channel from a fresh metrics poll (Raft is_leader==1, SmartBFT
# leader_id value). Used AT INJECTION TIME by kill1-leader and at setup
# time by slow200 follower selection; never cached across sleeps.
current_leader() {
    local n text v
    for n in $(seq 1 "${ORDERERS:-4}"); do
        text="$(fetch_orderer_metrics "orderer${n}")" || continue
        [ -n "$text" ] || continue
        if [ "$PROFILE" = "raft" ]; then
            v="$(metric_val "$text" consensus_etcdraft_is_leader)"
            if [ "$v" = "1" ]; then printf 'orderer%s' "$n"; return 0; fi
        else
            v="$(metric_val "$text" consensus_BFT_is_leader)"
            if [ "$v" = "1" ]; then printf 'orderer%s' "$n"; return 0; fi
            v="$(metric_val "$text" consensus_BFT_leader_id)"
            case "$v" in ''|*[!0-9]*) ;;
                *) if [ "$v" -ge 1 ] && [ "$v" -le "$ORDERERS" ]; then printf 'orderer%s' "$v"; return 0; fi ;; esac
        fi
    done
    return 1
}
orderer_height() { # orderer_height <ordererN> -> ledger height or empty
    local text; text="$(fetch_orderer_metrics "$1")" || return 1
    metric_val "$text" ledger_blockchain_height
}
# select_slow200_target <leader-node>: prints "<target> <ref>" where
# target is a verified follower (orderer4 when it is not the leader,
# else the first follower) and ref is the leader at selection time.
# The SAME pair is carried through apply/clear/after-ping/manifest.
select_slow200_target() {
    local leader="$1" n
    if [ "$leader" != "orderer4" ]; then
        printf 'orderer4 %s' "$leader"; return 0
    fi
    for n in $(seq 1 "${ORDERERS:-4}"); do
        if [ "orderer${n}" != "$leader" ]; then
            printf 'orderer%s %s' "$n" "$leader"; return 0
        fi
    done
    return 1
}
container_running_state() { # container_running_state <container>: prints true/false; rc=1 on inspect error
    local out
    out="$(timeout 10 docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" || return 1
    case "$out" in true|false) printf '%s' "$out" ;; *) return 1 ;; esac
}
sleep_until_ms() {
    local target_ms="$1" now remaining_sec
    now="$(now_ms)"
    remaining_sec="$(awk -v t="$target_ms" -v n="$now" 'BEGIN {r=(t-n)/1000; if (r>0) printf "%.3f", r}')"
    if [ -n "$remaining_sec" ] && [ "$remaining_sec" != "0" ]; then sleep "$remaining_sec"; fi
}

# --- netem faults on ORDERER nodes (kill1 has NO sidecars) ---------------------------
# Native #121 contract: fabric_up with FABRIC_NETEM=1 started the sidecars
# <project>-ordererN-netem sharing each orderer's netns (with the node
# network alias for RTT DNS). run.sh only waits for tc/ping, shapes the
# selected nodes, then removes the sidecars in teardown (label-checked).
wait_netem_sidecar() { # wait_netem_sidecar <n>
    local name="${PROJECT}-orderer$1-netem"
    for _ in $(seq 1 60); do
        docker exec "$name" sh -c 'command -v tc >/dev/null && command -v ping >/dev/null' 2>/dev/null && return 0
        sleep 1
    done
    return 1
}
node_alias() { # node_alias <ordererN>: host part of ports.json orderer address
    python3 - "$RUNTIME_DIR/ports.json" "$1" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
addr = d.get("orderers", {}).get(sys.argv[2], {}).get("address", "")
print(addr.split(":")[0])
PYEOF
}
tc_apply_delay() { # tc_apply_delay <sidecar> <delay_ms>: shape + verify qdisc
    local sidecar="$1" delay="$2" iface="${NETEM_IFACE:-eth0}"
    timeout 30 docker exec "$sidecar" tc qdisc replace dev "$iface" root netem delay "${delay}ms" >/dev/null 2>&1 || return 1
    timeout 15 docker exec "$sidecar" tc qdisc show dev "$iface" 2>/dev/null | grep -q netem
}
tc_clear_delay() { # tc_clear_delay <sidecar>: remove shaping + verify absent
    local sidecar="$1" iface="${NETEM_IFACE:-eth0}"
    timeout 30 docker exec "$sidecar" tc qdisc del dev "$iface" root >/dev/null 2>&1 || return 1
    ! timeout 15 docker exec "$sidecar" tc qdisc show dev "$iface" 2>/dev/null | grep -q netem
}
rtt50_sidecars() { # all orderer netem sidecars 1..$ORDERERS, one per line
    local n
    for n in $(seq 1 "${ORDERERS:-4}"); do printf '%s\n' "${PROJECT}-orderer${n}-netem"; done
}
apply_rtt50_all() { # apply_rtt50_all <delay_ms> <sidecars...>: fail-closed, rollback all on any failure
    local delay="$1"; shift
    local sc ok=1
    for sc in "$@"; do tc_apply_delay "$sc" "$delay" || ok=0; done
    if [ "$ok" != "1" ]; then
        for sc in "$@"; do tc_clear_delay "$sc" || true; done
        return 1
    fi
    return 0
}
clear_rtt50_all() { # clear_rtt50_all <sidecars...>: clear every sidecar, rc=1 if any fails
    local sc rc=0
    for sc in "$@"; do tc_clear_delay "$sc" || rc=1; done
    return "$rc"
}
emit_netem_json() { # emit_netem_json <mode> <delay_ms> <expected_rtt_ms> <before> <during> <after> <error> <sidecars...>
    python3 - "$NETEM_JSON" "$@" <<'PYEOF'
import json, sys
out, mode, delay, expected, before, during, after, err = sys.argv[1:9]
sidecars = sys.argv[9:]
def num(v):
    try:
        return int(v)
    except Exception:
        return None
data = {"fault_type": mode, "dry_run": False, "netem_delay_ms": num(delay),
        "netem_expected_rtt_added_ms": num(expected),
        "netem_rtt_before_ms": num(before), "netem_rtt_during_ms": num(during),
        "netem_rtt_after_ms": num(after), "error": err or None,
        "netem_sidecars": sidecars}
json.dump(data, open(out, "w"), indent=2)
PYEOF
}

validate_netem_delta() {
    python3 - "$NETEM_JSON" "$MODE" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
before, during, err = d.get("netem_rtt_before_ms"), d.get("netem_rtt_during_ms"), d.get("error")
assert err is None, "netem error %r" % err
assert before is not None and during is not None, "missing before/during RTT"
lo, hi = (40, 65) if sys.argv[2] == "rtt50" else (185, 220)
delta = during - before
assert lo <= delta <= hi, "RTT delta %d outside [%d,%d]" % (delta, lo, hi)
print("netem delta %d ms within [%d,%d]" % (delta, lo, hi))
PYEOF
}
ping_avg_remote() { # ping_avg_remote <src-container> <dst-name> -> avg ms or rc=1
    local out avg
    out="$(timeout -k 2s 30s docker exec "$1" ping -c 5 -W 2 "$2" 2>/dev/null)" || return 1
    avg="$(printf '%s\n' "$out" | sed -n 's/.*rtt min\/avg\/max\/mdev = [0-9.]*\/\([0-9.]*\)\/.*/\1/p' | head -n 1)"
    [ -n "$avg" ] || return 1
    printf '%s' "$avg" | awk '{printf "%d", $1 + 0.5}'
}

if [ "$PREFLIGHT_OK" = "1" ]; then
    case "$MODE" in
        rtt50)
            # +25ms egress on ALL orderers (1..$ORDERERS) => +50ms RTT between any pair.
            # Measurement pings use node aliases (ordererN.orgN.example.com
            # from ports.json), never sidecar container names (#121 contract).
            CREATE_OK=1
            for n in $(seq 1 "${ORDERERS:-4}"); do wait_netem_sidecar "$n" || CREATE_OK=0; done
            while IFS= read -r _sc; do NETEM_SIDECARS+=("$_sc"); done <<EOF_RTT
$(rtt50_sidecars)
EOF_RTT
            if [ "$CREATE_OK" = "1" ]; then
                ALIAS2="$(node_alias orderer2)"
                SC1="${PROJECT}-orderer1-netem"
                RTT_BEFORE="$(ping_avg_remote "$SC1" "$ALIAS2" || true)"
                if [ -z "$RTT_BEFORE" ]; then
                    emit_netem_json rtt50 25 50 "" "" "" ping_before_failed "${NETEM_SIDECARS[@]}"
                    MEASURE_OK=0; fail_stage "failed_preflight" "netem_rtt50_failed"
                elif ! apply_rtt50_all 25 "${NETEM_SIDECARS[@]}"; then
                    emit_netem_json rtt50 25 50 "$RTT_BEFORE" "" "" tc_apply_failed "${NETEM_SIDECARS[@]}"
                    MEASURE_OK=0; fail_stage "failed_preflight" "netem_rtt50_failed"
                else
                    RTT_DURING="$(ping_avg_remote "$SC1" "$ALIAS2" || true)"
                    if [ -z "$RTT_DURING" ]; then
                        clear_rtt50_all "${NETEM_SIDECARS[@]}" || true
                        emit_netem_json rtt50 25 50 "$RTT_BEFORE" "" "" ping_during_failed "${NETEM_SIDECARS[@]}"
                        MEASURE_OK=0; fail_stage "failed_preflight" "netem_rtt50_failed"
                    else
                        emit_netem_json rtt50 25 50 "$RTT_BEFORE" "$RTT_DURING" "" "" "${NETEM_SIDECARS[@]}"
                        if validate_netem_delta; then NETEM_APPLIED=1; log "netem rtt50 applied+verified on ${#NETEM_SIDECARS[@]} sidecars"
                        else MEASURE_OK=0; fail_stage "failed_preflight" "netem_rtt50_delta_out_of_band"; fi
                    fi
                fi
            else
                MEASURE_OK=0; fail_stage "failed_preflight" "netem_sidecar_create_failed"
            fi
            ;;
        slow200)
            # +200ms egress on ONE verified follower (selected NOW, not
            # assumed orderer4). Same pair (ref sidecar -> target alias)
            # for before/during/after and the published fault record.
            SLOW_LEADER="$(current_leader || true)"
            if [ -z "$SLOW_LEADER" ]; then
                MEASURE_OK=0; fail_stage "failed_preflight" "slow200_leader_resolution_failed"
            else
                read -r SLOW200_TARGET SLOW200_REF <<EOF2
$(select_slow200_target "$SLOW_LEADER")
EOF2
                TGT_N="${SLOW200_TARGET#orderer}"; REF_N="${SLOW200_REF#orderer}"
                CREATE_OK=1
                wait_netem_sidecar "$TGT_N" || CREATE_OK=0
                wait_netem_sidecar "$REF_N" || CREATE_OK=0
                NETEM_SIDECARS+=("${PROJECT}-${SLOW200_TARGET}-netem" "${PROJECT}-${SLOW200_REF}-netem")
                if [ "$CREATE_OK" = "1" ]; then
                    TGT_SC="${PROJECT}-${SLOW200_TARGET}-netem"; REF_SC="${PROJECT}-${SLOW200_REF}-netem"
                    TGT_ALIAS="$(node_alias "$SLOW200_TARGET")"
                    RTT_BEFORE="$(ping_avg_remote "$REF_SC" "$TGT_ALIAS" || true)"
                    if [ -z "$RTT_BEFORE" ]; then
                        emit_netem_json slow200 200 200 "" "" "" ping_before_failed "$TGT_SC" "$REF_SC"
                        MEASURE_OK=0; fail_stage "failed_preflight" "netem_slow200_failed"
                    elif ! tc_apply_delay "$TGT_SC" 200; then
                        tc_clear_delay "$TGT_SC" || true
                        emit_netem_json slow200 200 200 "$RTT_BEFORE" "" "" tc_apply_failed "$TGT_SC" "$REF_SC"
                        MEASURE_OK=0; fail_stage "failed_preflight" "netem_slow200_failed"
                    else
                        RTT_DURING="$(ping_avg_remote "$REF_SC" "$TGT_ALIAS" || true)"
                        if [ -z "$RTT_DURING" ]; then
                            tc_clear_delay "$TGT_SC" || true
                            emit_netem_json slow200 200 200 "$RTT_BEFORE" "" "" ping_during_failed "$TGT_SC" "$REF_SC"
                            MEASURE_OK=0; fail_stage "failed_preflight" "netem_slow200_failed"
                        else
                            emit_netem_json slow200 200 200 "$RTT_BEFORE" "$RTT_DURING" "" "" "$TGT_SC" "$REF_SC"
                            if validate_netem_delta; then NETEM_APPLIED=1; log "netem slow200 applied+verified target=$SLOW200_TARGET ref=$SLOW200_REF"
                            else MEASURE_OK=0; fail_stage "failed_preflight" "netem_slow200_delta_out_of_band"; fi
                        fi
                    fi
                else
                    MEASURE_OK=0; fail_stage "failed_preflight" "netem_sidecar_create_failed"
                fi
            fi
            ;;
    esac
fi

# --- kill1-leader helper (background; leader resolved AT INJECTION TIME)--------------
write_kill1_fault() { # uses K1_* globals
    export K1_ERROR K1_TARGET_NODE K1_SIGNAL_MS K1_STOP_MS K1_LOSS_MS K1_START_MS K1_RESYNC_MS K1_OVERLAP
    python3 - "$OUT_DIR/fault.json" <<'PYEOF' || true
import json, os, sys
def opt(name):
    v = os.environ.get(name, "")
    return int(v) if v.lstrip("-").isdigit() else None
fault = {
    "fault_type": "kill1",
    "target_node": os.environ.get("K1_TARGET_NODE", ""),
    "target_role": "orderer-leader",
    "signal_ts_ms": opt("K1_SIGNAL_MS") or 0,
    "actual_stop_ts_ms": opt("K1_STOP_MS"),
    "observed_loss_ts_ms": opt("K1_LOSS_MS"),
    "actual_start_ts_ms": opt("K1_START_MS"),
    "resync_ts_ms": opt("K1_RESYNC_MS"),
    "overlap_tx_count": opt("K1_OVERLAP"),
    "netem_rtt_before_ms": None,
    "netem_rtt_during_ms": None,
    "netem_rtt_after_ms": None,
}
err = os.environ.get("K1_ERROR", "")
if err:
    fault["error"] = err
path = sys.argv[1]
tmp = path + ".tmp"
json.dump(fault, open(tmp, "w"), indent=2)
os.rename(tmp, path)
PYEOF
}

kill1_leader_cycle() {
    local trace_start_file="$OUT_DIR/trace-start.json"
    local wait_timeout="$((${KILL1_TRACE_START_TIMEOUT_SEC:-$((RUNNER_TIMEOUT_SEC + 120))}))"
    local polls=0 max_polls=$((wait_timeout * 5))
    while [ ! -f "$trace_start_file" ]; do
        if [ "$polls" -ge "$max_polls" ]; then
            K1_ERROR=trace_start_timeout; K1_TARGET_NODE="" write_kill1_fault
            echo "kill1-leader: trace-start.json did not appear within ${wait_timeout}s" >&2
            return 1
        fi
        sleep 0.2; polls=$((polls + 1))
    done
    local trace_start_ms
    trace_start_ms="$(sed -n 's/.*"trace_start_ts_ms"[[:space:]]*:\([0-9][0-9]*\).*/\1/p' "$trace_start_file" | head -n 1)"
    if [ -z "$trace_start_ms" ]; then
        K1_ERROR=trace_start_parse_failed; K1_TARGET_NODE="" write_kill1_fault; return 1
    fi
    local signal_ms=$((trace_start_ms + FAULT_OFFSET * 1000))
    export K1_SIGNAL_MS="$signal_ms"
    sleep_until_ms "$signal_ms"

    # Resolve the CURRENT leader only now, at injection time (the leader may
    # have changed since trace start; resolving before the sleep is a bug).
    local leader="" tries=0
    while [ -z "$leader" ] && [ "$tries" -lt 30 ]; do
        leader="$(current_leader || true)"
        [ -n "$leader" ] || { sleep 0.5; tries=$((tries + 1)); }
    done
    if [ -z "$leader" ]; then
        K1_ERROR=leader_not_found; K1_TARGET_NODE="" write_kill1_fault
        echo "kill1-leader: no consensus leader reported at injection time" >&2
        return 1
    fi
    K1_TARGET_NODE="$leader"; export K1_TARGET_NODE
    echo "$leader" >"$OUT_DIR/kill1-target.txt"
    local target_container; target_container="$(container_name_for "$leader")"
    local height_before; height_before="$(orderer_height "$leader" || true)"

    local pre_state=""
    pre_state="$(container_running_state "$target_container" || true)"
    if [ "$pre_state" != "true" ]; then
        K1_ERROR=target_not_running_before_kill; write_kill1_fault
        echo "kill1-leader: target $target_container not confirmed running before kill (state='${pre_state:-inspect-error}')" >&2
        return 1
    fi
    if ! timeout -k 5s 30s docker kill -s SIGKILL "$target_container" >/dev/null 2>&1; then
        K1_ERROR=kill_failed; write_kill1_fault
        echo "kill1-leader: docker kill -s SIGKILL failed for $target_container" >&2
        return 1
    fi
    local stop_ms="" waited=0 post_state=""
    while [ "$waited" -lt 150 ]; do
        post_state="$(container_running_state "$target_container" || true)"
        if [ "$post_state" = "false" ]; then
            stop_ms="$(now_ms)"; break
        fi
        sleep 0.2; waited=$((waited + 1))
    done
    if [ -z "$stop_ms" ]; then
        K1_ERROR=kill_not_delivered; K1_STOP_MS="" write_kill1_fault
        echo "kill1-leader: SIGKILL not delivered to $target_container" >&2
        return 1
    fi
    export K1_STOP_MS="$stop_ms"
    K1_ERROR="" write_kill1_fault

    # Observed loss: target metrics unreachable, or a different leader is
    # reported by the survivors - whichever is seen first during the outage.
    local start_target_ms=$((stop_ms + FAULT_DURATION * 1000))
    local loss_ms=""
    while [ -z "$loss_ms" ] && [ "$(now_ms)" -lt "$start_target_ms" ]; do
        if ! fetch_orderer_metrics "$leader" >/dev/null 2>&1; then
            loss_ms="$(now_ms)"; break
        fi
        local now_leader; now_leader="$(current_leader || true)"
        if [ -n "$now_leader" ] && [ "$now_leader" != "$leader" ]; then
            loss_ms="$(now_ms)"; break
        fi
        sleep 0.5
    done
    export K1_LOSS_MS="$loss_ms"

    sleep_until_ms "$start_target_ms"
    if ! timeout -k 5s 30s docker start "$target_container" >/dev/null 2>&1; then
        K1_ERROR=start_failed; write_kill1_fault
        echo "kill1-leader: docker start failed for $target_container" >&2
        return 1
    fi
    local start_ms="" waited=0 start_state=""
    while [ "$waited" -lt 150 ]; do
        start_state="$(container_running_state "$target_container" || true)"
        if [ "$start_state" = "true" ]; then
            start_ms="$(now_ms)"; break
        fi
        sleep 0.2; waited=$((waited + 1))
    done
    if [ -z "$start_ms" ]; then
        K1_ERROR=start_not_delivered; write_kill1_fault
        echo "kill1-leader: docker start not delivered for $target_container" >&2
        return 1
    fi
    export K1_START_MS="$start_ms"
    K1_ERROR="" write_kill1_fault

    # Resync: target metrics reachable again and its ledger height caught
    # up to within 1 block of the CURRENT chain head (max reachable
    # survivor height this poll), never a lagging survivor's height.
    local resync_ms="" resync_deadline=$((start_ms + 240000))
    while [ -z "$resync_ms" ] && [ "$(now_ms)" -lt "$resync_deadline" ]; do
        local th; th="$(orderer_height "$leader" || true)"
        if [ -n "$th" ]; then
            local head_survivor="" n sh
            for n in $(seq 1 "${ORDERERS:-4}"); do
                [ "orderer${n}" = "$leader" ] && continue
                sh="$(orderer_height "orderer${n}" || true)"
                [ -n "$sh" ] || continue
                if [ -z "$head_survivor" ] || [ "$sh" -gt "$head_survivor" ]; then head_survivor="$sh"; fi
            done
            if [ -n "$head_survivor" ] && [ "$th" -ge $((head_survivor - 1)) ] && { [ -z "$height_before" ] || [ "$th" -ge "$height_before" ]; }; then
                resync_ms="$(now_ms)"; break
            fi
        fi
        sleep 0.5
    done
    export K1_RESYNC_MS="$resync_ms"

    local err=""
    [ -n "$loss_ms" ] || err="observed_loss_not_detected"
    [ -n "$resync_ms" ] || err="resync_not_detected"
    K1_ERROR="$err" write_kill1_fault
    [ -z "$err" ] || { echo "kill1-leader: $err (height_before=${height_before:-})" >&2; return 1; }
    echo "kill1-leader: killed $leader signal=$signal_ms stop=$stop_ms loss=$loss_ms start=$start_ms resync=$resync_ms"
    return 0
}

# --- kill2 quorum-loss helper (delegates to the shared Wave-0 cycle) -------------
# kill2_quorum_cycle resolves the current leader via current_leader(),
# picks the first follower (!= leader) and a surviving peer orderer,
# verifies seminar.bench=true + seminar.project=$PROJECT labels on all
# three containers, then delegates to scripts/netem.sh kill2-cycle
# (target1=follower restarted, target2=leader kept down) with the
# two-phase KILL2_RESYNC_PROBE_CMD (runner/kill2-probe.sh). The shared
# helper re-verifies bound container IDs, refuses to kill without a
# numeric before_stop height, SIGKILLs both targets, restarts ONLY the
# follower after the fault duration and confirms resync by height.
kill2_check_labels() { # kill2_check_labels <containers...>: bench=true AND project=$PROJECT on every container
    local cont bench proj
    for cont in "$@"; do
        bench="$(timeout 10 docker inspect -f '{{index .Config.Labels "seminar.bench"}}' "$cont" 2>/dev/null || true)"
        proj="$(timeout 10 docker inspect -f '{{index .Config.Labels "seminar.project"}}' "$cont" 2>/dev/null || true)"
        if [ "$bench" != "true" ] || [ "$proj" != "$PROJECT" ]; then
            echo "kill2: label check failed for $cont bench='${bench:-}' project='${proj:-}' want project=$PROJECT" >&2
            return 1
        fi
    done
    return 0
}

kill2_quorum_cycle() {
    local trace_start_file="$OUT_DIR/trace-start.json"
    local wait_timeout="$((${KILL2_TRACE_START_TIMEOUT_SEC:-$((RUNNER_TIMEOUT_SEC + 120))}))"
    local polls=0 max_polls=$((wait_timeout * 5))
    while [ ! -f "$trace_start_file" ]; do
        if [ "$polls" -ge "$max_polls" ]; then
            echo "kill2: trace-start.json did not appear within ${wait_timeout}s; no fault.json written (no stop occurred)" >&2
            return 1
        fi
        sleep 0.2; polls=$((polls + 1))
    done
    local trace_start_ms
    trace_start_ms="$(sed -n 's/.*"trace_start_ts_ms"[[:space:]]*:\([0-9][0-9]*\).*/\1/p' "$trace_start_file" | head -n 1)"
    if [ -z "$trace_start_ms" ]; then
        echo "kill2: cannot parse trace_start_ts_ms from $trace_start_file; no fault.json written (no stop occurred)" >&2
        return 1
    fi
    local signal_ms=$((trace_start_ms + FAULT_OFFSET * 1000))

    sleep_until_ms "$signal_ms"

    # Resolve the CURRENT leader only now, at injection time, and pin
    # follower/survivor roles from it. A leader cached before the wait
    # is not evidence at stop time.
    local leader="" tries=0
    while [ -z "$leader" ] && [ "$tries" -lt 30 ]; do
        leader="$(current_leader || true)"
        [ -n "$leader" ] || { sleep 0.5; tries=$((tries + 1)); }
    done
    if [ -z "$leader" ]; then
        echo "kill2: no consensus leader reported at injection time; no fault.json written (no stop occurred)" >&2
        return 1
    fi
    local follower="" survivor="" n cand
    for n in $(seq 1 "${ORDERERS:-4}"); do
        cand="orderer${n}"
        [ "$cand" != "$leader" ] && { follower="$cand"; break; }
    done
    for n in $(seq 1 "${ORDERERS:-4}"); do
        cand="orderer${n}"
        if [ "$cand" != "$leader" ] && [ "$cand" != "$follower" ]; then survivor="$cand"; break; fi
    done
    if [ -z "$follower" ] || [ -z "$survivor" ]; then
        echo "kill2: could not select follower+survivor for leader $leader; no fault.json written (no stop occurred)" >&2
        return 1
    fi
    printf 'leader=%s\nfollower=%s\nsurvivor=%s\n' "$leader" "$follower" "$survivor" >"$OUT_DIR/kill2-targets.txt"
    local follower_container leader_container survivor_container
    follower_container="$(container_name_for "$follower")"
    leader_container="$(container_name_for "$leader")"
    survivor_container="$(container_name_for "$survivor")"
    if ! kill2_check_labels "$follower_container" "$leader_container" "$survivor_container"; then
        echo "kill2: pre-state label check failed leader=$leader follower=$follower survivor=$survivor; no fault.json written and no container was killed" >&2
        return 1
    fi
    # Shared Wave-0 cycle: bound-ID label recheck, before_stop height
    # probe (refuses to kill without it), SIGKILL both, restart only the
    # follower (target1), leader kept down and confirmed, resync probe.
    # The shared helper writes fault.json itself (including its
    # diagnostic no-stop shape, which finalize_manifest does not publish
    # as an injection because actual_stop_ts_ms is null there).
    #
    # Hand off with exec so KILL2_PID owns the exact injector process:
    # cancelling/reaping KILL2_PID through stop_pid_bounded then stops
    # the injector itself (no orphaned child can restart the follower
    # or write fault.json during teardown), and the helper's exit code
    # is retained as this worker's. Roles are logged here as intent
    # only; the helper supplies the stop/loss evidence.
    local probe_cmd
    printf -v probe_cmd 'bash %q' "$SCRIPT_DIR/runner/kill2-probe.sh"
    export KILL1_TARGET_ROLE="orderer-quorum"
    export KILL2_RESYNC_PROBE_CMD="$probe_cmd"
    export KILL2_PROBE_TIMEOUT_SEC="${KILL2_PROBE_TIMEOUT_SEC:-15}"
    echo "kill2: selected leader=$leader follower=$follower survivor=$survivor; handing off to shared kill2-cycle restarted(intent)=$follower kept_down(intent)=$leader"
    exec bash "$SEMINAR_DIR/scripts/netem.sh" kill2-cycle \
            "$follower_container" "$leader_container" "$survivor_container" \
            "$trace_start_file" "$FAULT_OFFSET" "$FAULT_DURATION" "$OUT_DIR/fault.json" \
            --target1-id "$follower" --target2-id "$leader" --project "$PROJECT"
}

# wait_kill2_helper: bounded wait for the kill2 worker (marker cancel
# mirrors wait_kill1_helper: without trace-start the fault never starts).
wait_kill2_helper() {
    [ -n "$KILL2_PID" ] || return 0
    if [ ! -f "$OUT_DIR/trace-start.json" ]; then
        stop_pid_bounded "$KILL2_PID" 10
        KILL2_PID=""
        log "kill2 marker waiter cancelled (no trace-start.json; runner failed pre-marker)"
        return 0
    fi
    local waited=0
    while kill -0 "$KILL2_PID" 2>/dev/null && [ "$waited" -lt 480 ]; do sleep 1; waited=$((waited + 1)); done
    if kill -0 "$KILL2_PID" 2>/dev/null; then
        MEASURE_OK=0; fail_stage "failed_measurement" "kill2_cycle_timeout"
        stop_pid_bounded "$KILL2_PID" 10
        KILL2_PID=""
        return 0
    fi
    wait "$KILL2_PID" 2>/dev/null || { MEASURE_OK=0; fail_stage "failed_measurement" "kill2_cycle_failed"; }
    KILL2_PID=""
    return 0
}

save_orderer_logs() { # save_orderer_logs: docker logs --tail=250 for every orderer into $OUT_DIR/logs/
    mkdir -p "$OUT_DIR/logs"
    local n
    for n in $(seq 1 "${ORDERERS:-4}"); do
        timeout 15 docker logs --tail=250 "$(container_name_for "orderer${n}")" >"$OUT_DIR/logs/orderer${n}.log" 2>&1 || true
        [ -f "$OUT_DIR/logs/orderer${n}.log" ] || : >"$OUT_DIR/logs/orderer${n}.log"
    done
}

# wait_kill1_helper: bounded wait for the kill1 worker; a pre-marker
# runner failure cancels and reaps the marker waiter IMMEDIATELY instead
# of burning the full wait (the fault can never start without a marker).
wait_kill1_helper() {
    [ -n "$KILL1_PID" ] || return 0
    if [ ! -f "$OUT_DIR/trace-start.json" ]; then
        stop_pid_bounded "$KILL1_PID" 10
        KILL1_PID=""
        log "kill1 marker waiter cancelled (no trace-start.json; runner failed pre-marker)"
        return 0
    fi
    local waited=0
    while kill -0 "$KILL1_PID" 2>/dev/null && [ "$waited" -lt 300 ]; do sleep 1; waited=$((waited + 1)); done
    if kill -0 "$KILL1_PID" 2>/dev/null; then
        MEASURE_OK=0; fail_stage "failed_measurement" "kill1_cycle_timeout"
        stop_pid_bounded "$KILL1_PID" 10
        KILL1_PID=""
        return 0
    fi
    wait "$KILL1_PID" 2>/dev/null || { MEASURE_OK=0; fail_stage "failed_measurement" "kill1_cycle_failed"; }
    KILL1_PID=""
    return 0
}

# write_netem_fault_json: publish the D2 final RTT triple at the
# contract path fault.json (in addition to netem.json provenance).
write_netem_fault_json() {
    [ -f "$NETEM_JSON" ] || return 0
    local target_node=""
    [ "$MODE" = "slow200" ] && target_node="$SLOW200_TARGET"
    python3 - "$OUT_DIR/fault.json" "$NETEM_JSON" "$MODE" "$target_node" <<'PYEOF' || true
import json, sys
out_path, netem_path, mode, target = sys.argv[1:5]
try:
    raw = json.load(open(netem_path))
except Exception:
    raw = {}
fault = {
    "fault_type": mode,
    "target_node": target,
    "target_role": "orderer",
    "signal_ts_ms": 0,
    "actual_stop_ts_ms": None,
    "observed_loss_ts_ms": None,
    "actual_start_ts_ms": None,
    "resync_ts_ms": None,
    "overlap_tx_count": None,
    "netem_rtt_before_ms": raw.get("netem_rtt_before_ms"),
    "netem_rtt_during_ms": raw.get("netem_rtt_during_ms"),
    "netem_rtt_after_ms": raw.get("netem_rtt_after_ms"),
}
json.dump(fault, open(out_path, "w"), indent=2)
PYEOF
}

# classify_measurement_rows: a runner that exits 0 with invalid/timed-out
# rows is a MEASUREMENT failure, classified BEFORE teardown so a
# simultaneous teardown failure can never reclassify it as retryable
# failed_teardown (teardown_ok stays independently false in manifest).
classify_measurement_rows() {
    local expected=80
    [ "$PRESET" = "full" ] && expected=720
    [ "$PRESET" = "mech90" ] && expected=360
    if ! python3 - "$OUT_DIR/raw-events.jsonl" "$expected" "$MODE" >"$OUT_DIR/measurement-classify.log" 2>&1 <<'PYEOF'
import json, sys, os
raw_path, expected, mode = sys.argv[1], int(sys.argv[2]), sys.argv[3]
assert os.path.isfile(raw_path), "raw-events.jsonl missing after successful runner exit"
rows = [json.loads(l) for l in open(raw_path) if l.strip()]
applied = sum(1 for r in rows if r.get("status") == "applied")
assert len(rows) == expected, "raw rows %d != expected timed %d" % (len(rows), expected)
if mode == "kill2":
    assert applied > 0, "kill2: no applied rows at all"
else:
    assert applied == expected, "applied %d != expected %d (invalid/mvcc/timeout/error rows present)" % (applied, expected)
print("applied %d/%d" % (applied, expected))
PYEOF
    then
        cat "$OUT_DIR/measurement-classify.log"
        MEASURE_OK=0; fail_stage "failed_measurement" "measurement_rows_invalid"
    else
        cat "$OUT_DIR/measurement-classify.log"
    fi
}

# collector_ts_bound: kill2's gate must exclude healthy scrapes whose
# request began before the stop, so ONLY kill2 uses the collector's
# per-node scrape-start bound. Every other mode (kill1 included)
# keeps the default cycle-completion bound, which alone proves the
# reported values existed at ts_ms.
collector_ts_bound() {
    if [ "$MODE" = "kill2" ]; then echo start; else echo complete; fi
}

# --- measurement: collector + (kill1 arming) + fabric runner -------------------------
if [ "$PREFLIGHT_OK" = "1" ] && [ "$MEASURE_OK" = "1" ]; then
    FABRIC_ORDERERS="$ORDERERS" COLLECT_TS_BOUND="$(collector_ts_bound)" COLLECT_INTERVAL_SEC="${COLLECT_INTERVAL_SEC:-2}" \
        bash "$SCRIPT_DIR/collect-metrics.sh" "$OUT_DIR/node-metrics.csv" "$PROJECT" "$RUNTIME_DIR" \
            >"$OUT_DIR/collect-metrics.log" 2>&1 &
    COLLECTOR_PID=$!
    log "collector pid=$COLLECTOR_PID"

    if [ "$MODE" = "kill1" ]; then
        kill1_leader_cycle >"$OUT_DIR/kill1.log" 2>&1 &
        KILL1_PID=$!
        log "kill1-leader armed pid=$KILL1_PID offset=${FAULT_OFFSET}s duration=${FAULT_DURATION}s"
    fi
    if [ "$MODE" = "kill2" ]; then
        kill2_quorum_cycle >"$OUT_DIR/kill2.log" 2>&1 &
        KILL2_PID=$!
        log "kill2-quorum armed pid=$KILL2_PID offset=${FAULT_OFFSET}s duration=${FAULT_DURATION}s"
    fi

    PEER_PORT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["peers"]["Org1"]["port"])' "$RUNTIME_DIR/ports.json" 2>/dev/null || true)"
    ADMIN_CERT="$RUNTIME_DIR/crypto-config/peerOrganizations/org1.example.com/users/Admin@org1.example.com/msp/signcerts/Admin@org1.example.com-cert.pem"
    ADMIN_KEY="$RUNTIME_DIR/crypto-config/peerOrganizations/org1.example.com/users/Admin@org1.example.com/msp/keystore/priv_sk"
    PEER_CA="$RUNTIME_DIR/crypto-config/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt"
    setsid timeout "$RUNNER_TIMEOUT_SEC" "$RUNNER_BIN" \
        --trace-dir "$TRACE_DIR" --out-dir "$OUT_DIR" \
        --peer-endpoint "127.0.0.1:$PEER_PORT" \
        --peer-server-name "peer0.org1.example.com" \
        --tls-ca-file "$PEER_CA" \
        --client-cert-file "$ADMIN_CERT" \
        --client-key-file "$ADMIN_KEY" \
        --msp-id "Org1MSP" --channel "warehouse" --chaincode "seminar" \
        --drain-timeout 180s >"$OUT_DIR/fabric-runner.log" 2>&1 &
    FOREGROUND_PID=$!
    wait "$FOREGROUND_PID"; rc=$?
    FOREGROUND_PID=""
    if [ "$rc" = "0" ]; then
        log "fabric runner ok"
    else
        cat "$OUT_DIR/fabric-runner.log"
        MEASURE_OK=0
        if [ -f "$OUT_DIR/trace-start.json" ]; then
            fail_stage "failed_measurement" "fabric_runner_failed_rc=$rc"
        else
            fail_stage "failed_preflight" "fabric_runner_failed_before_trace_start_rc=$rc"
        fi
    fi

    if [ "$MODE" = "kill1" ]; then
        wait_kill1_helper
        KILL1_TARGET_NODE="$(cat "$OUT_DIR/kill1-target.txt" 2>/dev/null || true)"
        if [ -n "$KILL1_TARGET_NODE" ] && [ -f "$OUT_DIR/trace-start.json" ]; then
            if ! docker inspect -f '{{.State.Running}}' "$(container_name_for "$KILL1_TARGET_NODE")" 2>/dev/null | grep -q true; then
                MEASURE_OK=0; fail_stage "failed_measurement" "kill1_target_not_running_after_kill1"
            fi
        fi
        [ -f "$OUT_DIR/kill1.log" ] && cat "$OUT_DIR/kill1.log" || true
    fi
    if [ "$MODE" = "kill2" ]; then
        wait_kill2_helper
        [ -f "$OUT_DIR/kill2.log" ] && cat "$OUT_DIR/kill2.log" || true
    fi
    stop_collector
    if [ "$COLLECTOR_EARLY_EXIT" = "1" ] && [ "$COLLECTOR_RC" != "0" ]; then
        MEASURE_OK=0; fail_stage "failed_measurement" "collector_exited_early_rc=$COLLECTOR_RC"
    fi
    # Series completeness: all 8 nodes healthy and spanning the window.
    TS_START_MS="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("trace_start_ts_ms",0))' "$OUT_DIR/trace-start.json" 2>/dev/null || echo 0)"
    WINDOW_MS=20000; [ "$PRESET" = "full" ] && WINDOW_MS=180000; [ "$PRESET" = "mech90" ] && WINDOW_MS=90000
    if ! python3 "$SCRIPT_DIR/runner/verify-metrics.py" "$OUT_DIR/node-metrics.csv" "$TS_START_MS" "$WINDOW_MS" "$ORDERERS" >"$OUT_DIR/metrics-series.log" 2>&1; then
        cat "$OUT_DIR/metrics-series.log"
        MEASURE_OK=0; fail_stage "failed_measurement" "collector_series_incomplete"
    else
        cat "$OUT_DIR/metrics-series.log"
    fi

    if [ "$MODE" = "kill1" ] && [ -f "$OUT_DIR/fault.json" ]; then
        # Real fault proof (runner/kill1-gate.py): overlap asserted from
        # raw submits (authoritative count via runreport --fault-out),
        # endpoint loss during outage, leader-change evidence split into
        # during-outage vs observed-after-restart, survivor progress
        # strictly inside the outage required for the 60s full preset.
        if ! python3 "$SCRIPT_DIR/runner/kill1-gate.py" "$OUT_DIR/fault.json" "$OUT_DIR/raw-events.jsonl" "$OUT_DIR/node-metrics.csv" "$FAULT_DURATION" >"$OUT_DIR/kill1-gate.log" 2>&1; then
            cat "$OUT_DIR/kill1-gate.log"
            MEASURE_OK=0; fail_stage "failed_measurement" "kill1_fault_gate_failed"
        else
            cat "$OUT_DIR/kill1-gate.log"
        fi
    fi

    # kill2 fault proof is gated AFTER emit_runreport below: the gate
    # requires the generated run-summary.json (canonical post window)
    # which only exists once the report has been emitted.

    if [ "$NETEM_APPLIED" = "1" ]; then
        RESTORE_OK=1
        : >"$OUT_DIR/netem-clear.log"
        case "$MODE" in
            rtt50)
                for sc in "${NETEM_SIDECARS[@]}"; do
                    tc_clear_delay "$sc" >>"$OUT_DIR/netem-clear.log" 2>&1 || RESTORE_OK=0
                done
                ;;
            slow200)
                tc_clear_delay "${PROJECT}-${SLOW200_TARGET}-netem" >>"$OUT_DIR/netem-clear.log" 2>&1 || RESTORE_OK=0
                ;;
        esac
        # After-ping on the SAME pair used at apply time (sidecar -> node alias).
        if [ "$RESTORE_OK" = "1" ]; then
            if [ "$MODE" = "slow200" ]; then
                AFTER_MS="$(ping_avg_remote "${PROJECT}-${SLOW200_REF}-netem" "$(node_alias "$SLOW200_TARGET")" || true)"
            else
                AFTER_MS="$(ping_avg_remote "${PROJECT}-orderer1-netem" "$(node_alias orderer2)" || true)"
            fi
            if [ -z "$AFTER_MS" ]; then RESTORE_OK=0; else
                NETEM_AFTER_MS="$AFTER_MS" python3 - "$NETEM_JSON" <<'PYEOF' || RESTORE_OK=0
import json, os, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    data = {}
data["netem_rtt_after_ms"] = int(os.environ["NETEM_AFTER_MS"])
data["error"] = None
json.dump(data, open(sys.argv[1], "w"), indent=2)
PYEOF
            fi
        fi
        if [ "$RESTORE_OK" = "1" ]; then
            python3 - "$NETEM_JSON" >"$OUT_DIR/netem-restore-check.log" 2>&1 <<'PYEOF' || RESTORE_OK=0
import json, sys
d = json.load(open(sys.argv[1]))
before, after = d.get("netem_rtt_before_ms"), d.get("netem_rtt_after_ms")
assert before is not None and after is not None, "missing before/after RTT (before=%r after=%r)" % (before, after)
assert abs(after - before) <= 15, "RTT did not return to baseline: before=%d after=%d" % (before, after)
print("RTT restored: before=%d after=%d" % (before, after))
PYEOF
        fi
        if [ "$RESTORE_OK" != "1" ]; then
            cat "$OUT_DIR/netem-clear.log" "$OUT_DIR/netem-restore-check.log" 2>/dev/null || true
            MEASURE_OK=0; fail_stage "failed_measurement" "netem_rtt_not_restored"
        else
            log "netem fault cleared, RTT restored to baseline"
        fi
    fi
fi

# Netem contract artifact + measurement classification BEFORE teardown
# (F5/F18): the RTT triple lands in fault.json, and invalid measured
# rows are failed_measurement before teardown can reclassify anything.
if [ "$PREFLIGHT_OK" = "1" ]; then
    if [ "$MODE" = "rtt50" ] || [ "$MODE" = "slow200" ]; then
        write_netem_fault_json
    fi
    if [ -f "$OUT_DIR/trace-start.json" ]; then
        classify_measurement_rows
    fi
fi

# --- teardown (bounded, always; cluster may be up from any phase) -------------------
if [ "$CLUSTER_UP" = "1" ]; then
    [ "$MODE" = "kill1" ] && [ -n "$KILL1_TARGET_NODE" ] && \
        timeout -k 2s 15s docker logs --tail=100 "$(container_name_for "$KILL1_TARGET_NODE")" >"$OUT_DIR/kill1-target.log" 2>&1 || true
fi
teardown

# --- finalize manifest + terminal report (after teardown) ------------------------------
finalize_manifest
emit_runreport

# kill2 gate (final, independent): runs only after the summary exists
# and trusts its canonical post window (top-level == window.post > 0,
# enforced inside kill2-gate.py with the summary path explicit and
# required). On failure the measurement stage is recorded (first
# existing stage/reason preserved by fail_stage) and manifest/summary
# are regenerated once so all artifacts agree.
if [ "$MODE" = "kill2" ] && [ -f "$OUT_DIR/fault.json" ]; then
    if ! python3 "$SCRIPT_DIR/runner/kill2-gate.py" "$OUT_DIR/fault.json" "$OUT_DIR/raw-events.jsonl" "$OUT_DIR/node-metrics.csv" "$FAULT_DURATION" "$OUT_DIR/run-summary.json" >"$OUT_DIR/kill2-gate.log" 2>&1; then
        cat "$OUT_DIR/kill2-gate.log"
        MEASURE_OK=0; fail_stage "failed_measurement" "kill2_fault_gate_failed"
        finalize_manifest
        emit_runreport
    else
        cat "$OUT_DIR/kill2-gate.log"
    fi
fi

if [ "$STAGE_STATUS" = "ok" ] && [ "${VALID:-false}" = "true" ] && [ "$TEARDOWN_OK" = "1" ]; then
    exit 0
fi
exit 1
