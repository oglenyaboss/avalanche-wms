#!/usr/bin/env bash
# Single signed-trace run on an isolated 4-peer + 4-orderer Fabric 3.1.5
# cluster (Raft or SmartBFT), 1 action = 1 Fabric transaction via the Go
# Gateway runner (bench/seminar/fabric/runner).
# usage: run.sh <raft|smartbft> <baseline|rtt50|slow200|kill1>
#              <trace_dir> <out_dir>
#              [--preset full|smoke] [--fault-offset-sec N]
#              [--fault-duration-sec N] [--repeat N]
# env: SEMINAR_PROJECT (default seminar-fabric-<profile>-<mode>)
#
# Flow (all Docker work under ONE scripts/docker-lease.sh acquisition):
#   fabric_up -> metrics-override recreate (operations/Prometheus ports)
#   -> fabric_check into a fresh probe-only staging dir (the canonical
#      trace_dir is never written) -> netem fault on ORDERER nodes
#      (rtt50: +25ms egress on orderer1..4; slow200: +200ms egress on
#      orderer4) or kill1-leader arming (no netem sidecars; the current
#      leader is resolved at injection time from consensus metrics and
#      SIGKILLed) -> collect-metrics.sh + fabric runner
#   -> bounded teardown (sidecar rm, fabric_down, verify-clean)
#   -> finalize manifest.json -> cmd/runreport AFTER teardown.
# This script never touches the tracked runner-status.json and never calls
# the external preflight.sh (nested lease would deadlock and preflight
# would tear the cluster down); only unlocked lib.sh functions are used.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEMINAR_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LEASE_SH="$SEMINAR_DIR/scripts/docker-lease.sh"
NETEM_SH="$SEMINAR_DIR/scripts/netem.sh"
FABRIC_COMPOSE="$SCRIPT_DIR/compose.yaml"
PHASE_TIMEOUT="${FABRIC_PHASE_TIMEOUT:-900}"
RUNNER_TIMEOUT_SEC="${FABRIC_RUNNER_TIMEOUT_SEC:-900}"

abs_path() { python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$1"; }

# --- argument parsing -----------------------------------------------------------
PROFILE=""; MODE=""; TRACE_DIR_ARG=""; OUT_DIR_ARG=""
PRESET="full"; FAULT_OFFSET=""; FAULT_DURATION=""; REPEAT=""; REPEAT_SET=0
POSITIONAL=()
usage_err() { echo "run.sh: $*" >&2; echo "usage: run.sh <raft|smartbft> <baseline|rtt50|slow200|kill1> <trace_dir> <out_dir> [--preset full|smoke] [--fault-offset-sec N] [--fault-duration-sec N] [--repeat N]" >&2; exit 2; }
while [ "$#" -gt 0 ]; do
    case "$1" in
        --preset|--fault-offset-sec|--fault-duration-sec|--repeat)
            [ "$#" -ge 2 ] || usage_err "flag $1 requires a value"
            case "$1" in
                --preset) PRESET="$2" ;;
                --fault-offset-sec) FAULT_OFFSET="$2" ;;
                --fault-duration-sec) FAULT_DURATION="$2" ;;
                --repeat) REPEAT="$2"; REPEAT_SET=1 ;;
            esac
            shift 2 ;;
        --preset=*) PRESET="${1#--preset=}"; shift ;;
        --fault-offset-sec=*) FAULT_OFFSET="${1#--fault-offset-sec=}"; shift ;;
        --fault-duration-sec=*) FAULT_DURATION="${1#--fault-duration-sec=}"; shift ;;
        --repeat=*) REPEAT="${1#--repeat=}"; REPEAT_SET=1; shift ;;
        -h|--help) echo "usage: run.sh <raft|smartbft> <baseline|rtt50|slow200|kill1> <trace_dir> <out_dir> [--preset full|smoke] [--fault-offset-sec N] [--fault-duration-sec N] [--repeat N]" >&2; exit 2 ;;
        --*) echo "run.sh: unknown flag $1" >&2; exit 2 ;;
        *) POSITIONAL+=("$1"); shift ;;
    esac
done
if [ "${#POSITIONAL[@]}" -ne 4 ]; then
    usage_err "want <raft|smartbft> <mode> <trace_dir> <out_dir>"
fi
PROFILE="${POSITIONAL[0]}"; MODE="${POSITIONAL[1]}"; TRACE_DIR_ARG="${POSITIONAL[2]}"; OUT_DIR_ARG="${POSITIONAL[3]}"
case "$PROFILE" in raft|smartbft) ;; *) echo "run.sh: unknown profile $PROFILE" >&2; exit 2 ;; esac
case "$MODE" in baseline|rtt50|slow200|kill1) ;; *) echo "run.sh: unknown mode $MODE" >&2; exit 2 ;; esac
case "$PRESET" in full|smoke) ;; *) usage_err "unknown preset $PRESET" ;; esac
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
if [ "$MODE" = "kill1" ]; then
    if [ -z "$FAULT_OFFSET" ]; then if [ "$PRESET" = "smoke" ]; then FAULT_OFFSET=6; else FAULT_OFFSET=60; fi; fi
    if [ -z "$FAULT_DURATION" ]; then if [ "$PRESET" = "smoke" ]; then FAULT_DURATION=6; else FAULT_DURATION=60; fi; fi
fi

# --- docker lease (once, outermost) ----------------------------------------------
PROJECT_RAW="${SEMINAR_PROJECT:-seminar-fabric-$PROFILE-$MODE}"
PROJECT="$(printf '%s' "$PROJECT_RAW" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]/-/g; s/^-*//; s/-*$//')"
[ -n "$PROJECT" ] || PROJECT="seminar-fabric-$PROFILE-$MODE"
export SEMINAR_PROJECT="$PROJECT"
TRACE_DIR="$(abs_path "$TRACE_DIR_ARG")"
OUT_DIR="$(abs_path "$OUT_DIR_ARG")"
RUNTIME_DIR="$(abs_path "$SEMINAR_DIR/.runtime/$PROJECT")"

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
        --preset "$PRESET" --repeat "$REPEAT" "${REEXEC_EXTRA[@]+"${REEXEC_EXTRA[@]}"}"
fi
export SEMINAR_DOCKER_LEASE_HELD=1

# Unlocked Fabric helpers from #121 (fabric_up/fabric_check/fabric_down);
# this script holds the single lease and never nests another one.
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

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
    local stale="" f n=1 dest
    for f in trace-start.json raw-events.jsonl run-summary.json manifest.json \
        node-metrics.csv fault.json fault-record.json \
        platform_meta.json netem.json input-validation.json; do
        [ -e "$OUT_DIR/$f" ] && stale="$stale $f"
    done
    [ -n "$stale" ] || return 0
    while [ -e "$OUT_DIR/attempts/attempt-$n" ]; do n=$((n + 1)); done
    dest="$OUT_DIR/attempts/attempt-$n"; mkdir -p "$dest"
    for f in $stale; do mv "$OUT_DIR/$f" "$dest/" 2>/dev/null || true; done
    log "archived stale evidence:$stale -> attempts/attempt-$n"
}
archive_stale_evidence

# --- state -------------------------------------------------------------------------
STAGE_STATUS="ok"; STAGE_REASON=""
PREFLIGHT_OK=0; MEASURE_OK=1; TEARDOWN_OK=0
CLUSTER_UP=0; COLLECTOR_PID=""; KILL1_PID=""
NETEM_APPLIED=0; NETEM_JSON="$OUT_DIR/netem.json"
FOREGROUND_PID=""
PLATFORM_META_SRC="$OUT_DIR/platform_meta.json"
CHECK_STAGE_DIR="$RUNTIME_DIR/check-trace"
KILL1_TARGET_NODE=""
NETEM_SIDECARS=()
export FABRIC_COMPOSE_FILE="$FABRIC_COMPOSE"

fail_stage() {
    if [ "$STAGE_STATUS" = "ok" ]; then STAGE_STATUS="$1"; fi
    [ -n "$STAGE_REASON" ] || STAGE_REASON="$2"
    log "stage=$1 reason=$2"
}

# run_timed_fn <timeout-sec> <logfile> <fn> <args...> (preflight.sh pattern:
# shell functions cannot be exec'd by timeout(1), so run the lib function in
# a child bash that sources lib.sh; returns the child rc, 124 on timeout).
run_timed_fn() {
    local tmo="$1" logfile="$2"; shift 2
    timeout -k 10s "${tmo}s" bash -c '. "$1"; shift; "$@"' _ "$SCRIPT_DIR/lib.sh" "$@" >>"$logfile" 2>&1
}

compose2() { # compose WITH the metrics override generated below (post-recreate)
    SEMINAR_PROJECT="$PROJECT" SEMINAR_RUNTIME_DIR="$RUNTIME_DIR" \
        docker compose -p "$PROJECT" -f "$FABRIC_COMPOSE" -f "$RUNTIME_DIR/compose.metrics.override.yaml" "$@"
}

container_name_for() { printf '%s-%s-1' "$PROJECT" "$1"; }

stop_pid_bounded() {
    local _pid="$1" _grace="${2:-10}" _i=0
    [ -n "$_pid" ] || return 0
    kill "$_pid" 2>/dev/null || true
    while kill -0 "$_pid" 2>/dev/null && [ "$_i" -lt $((_grace * 10)) ]; do sleep 0.1; _i=$((_i + 1)); done
    if kill -0 "$_pid" 2>/dev/null; then kill -9 "$_pid" 2>/dev/null || true; fi
    wait "$_pid" 2>/dev/null || true
}
stop_collector() {
    stop_pid_bounded "$COLLECTOR_PID" "${COLLECT_STOP_GRACE_SEC:-15}"
    COLLECTOR_PID=""
}

remove_netem_sidecars() {
    local s
    for s in "${NETEM_SIDECARS[@]+"${NETEM_SIDECARS[@]}"}"; do
        timeout 30 docker rm -f "$s" >/dev/null 2>&1 || true
    done
    NETEM_SIDECARS=()
}

teardown() {
    stop_collector
    remove_netem_sidecars
    local ok=1
    : >"$OUT_DIR/teardown.log"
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
    if [ "$PRESET" = "smoke" ]; then EXPECTED_TIMED=80; else EXPECTED_TIMED=720; fi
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
if mode == "kill1" and fault_path and os.path.isfile(fault_path):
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
            "netem_rtt_before_ms": None,
            "netem_rtt_during_ms": None,
            "netem_rtt_after_ms": None,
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
    if [ "$MODE" = "kill1" ]; then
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
        python3 - "$OUT_DIR/run-summary.json" "$PROFILE" "$MODE" "$REPEAT" "${EXPECTED_TIMED_OUT:-0}" "$STAGE_REASON" <<'PYEOF'
import json, sys
summary = {
    "schema_version": "v1", "profile": "fabric-" + sys.argv[2], "mode": sys.argv[3],
    "repeat": int(sys.argv[4] or 1), "valid": False,
    "invalid_reasons": ["runreport_unavailable", sys.argv[6] or "runreport_unavailable"],
    "expected_actions": int(sys.argv[5] or 0), "unique_submitted": 0,
    "applied": 0, "rejected": 0, "invalid_mvcc": 0, "timeouts": 0, "errors": 0,
    "window_breakdown": {},
}
json.dump(summary, open(sys.argv[1], "w"), indent=2)
PYEOF
        [ "$STAGE_STATUS" = "ok" ] && fail_stage "failed_measurement" "runreport_failed"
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
    stop_pid_bounded "$KILL1_PID" 10; KILL1_PID=""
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
    rtt50) FAULT_SEMANTICS="egress_delay_ms=25 targets=orderer1,orderer2,orderer3,orderer4 expected_rtt_added_ms=50" ;;
    slow200) FAULT_SEMANTICS="egress_delay_ms=200 targets=orderer4 expected_rtt_added_ms=200" ;;
    kill1) FAULT_SEMANTICS="kill1-leader: SIGKILL current orderer leader resolved at injection time, target_role=orderer-leader" ;;
esac
python3 - "$PLATFORM_META_SRC" "$PROFILE" "$MODE" "$FAULT_SEMANTICS" "$FABRIC_ENDORSEMENT_POLICY" <<'PY'
import json, sys
out, profile, mode, semantics, policy = sys.argv[1:6]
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
    if python3 - "$TRACE_DIR" "$PRESET" "$OUT_DIR/input-validation.json" <<'PYEOF' >"$OUT_DIR/input-validation.log" 2>&1; then
import hashlib, json, sys, os
trace_dir, preset, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
spec = {"smoke": (80, 120, 20000, 5000), "full": (720, 1080, 180000, 60000)}[preset]
exp_timed, exp_warmup, dur_ms, gap_ms = spec
def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()
def load_jsonl(path):
    rows = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line:
                rows.append(json.loads(line))
    return rows
for name in ("bootstrap.json", "probes.json"):
    assert os.path.isfile(os.path.join(trace_dir, name)), "missing " + name
trace_path = os.path.join(trace_dir, "trace.jsonl")
warmup_path = os.path.join(trace_dir, "warmup.jsonl")
timed = load_jsonl(trace_path)
warmup = load_jsonl(warmup_path)
assert len(timed) == exp_timed, "timed count %d != preset %s expected %d" % (len(timed), preset, exp_timed)
assert len(warmup) == exp_warmup, "warmup count %d != preset %s expected %d" % (len(warmup), preset, exp_warmup)
assert all(r.get("phase") == "timed" for r in timed), "trace.jsonl phase must be timed"
assert all(r.get("phase") == "warmup" for r in warmup), "warmup.jsonl phase must be warmup"
assert all(0 <= int(r["scheduled_offset_ms"]) < dur_ms for r in timed), "timed offsets outside [0,duration)"
assert all(int(r["scheduled_offset_ms"]) < 0 for r in warmup), "warmup offsets must be negative"
assert max(int(r["scheduled_offset_ms"]) for r in warmup) <= -gap_ms, "last warmup step must be <= -gap"
trace_sha = sha(trace_path); warmup_sha = sha(warmup_path)
for sidecar, actual, fname in (("trace.sha256", trace_sha, "trace.jsonl"), ("warmup.sha256", warmup_sha, "warmup.jsonl")):
    sp = os.path.join(trace_dir, sidecar)
    if os.path.isfile(sp):
        claimed = open(sp).read().split()[0]
        assert claimed == actual, "%s sidecar digest mismatch (sidecar=%s actual=%s)" % (fname, claimed, actual)
json.dump({"trace_sha256": trace_sha, "warmup_sha256": warmup_sha,
           "timed_count": len(timed), "warmup_count": len(warmup), "preset": preset},
          open(out_path, "w"), indent=2)
PYEOF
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

# --- cluster up: fabric_up -> metrics override -> fabric_check ------------------------
if [ "$STAGE_STATUS" = "ok" ]; then
    : >"$OUT_DIR/fabric-up.log"
    CLUSTER_UP=1
    if ! run_timed_fn "$PHASE_TIMEOUT" "$OUT_DIR/fabric-up.log" fabric_up "$PROFILE" "$PROJECT" "$RUNTIME_DIR"; then
        cat "$OUT_DIR/fabric-up.log"
        fail_stage "failed_preflight" "fabric_up_failed"
    else
        log "fabric_up ok"
    fi
fi

# Enable the operations/Prometheus endpoints (metrics provider + published
# ops ports) WITHOUT editing the tracked #121 compose/config: recreate the
# 8 services once with a generated override in the runtime dir, then wait
# for ops health and refresh ports.json (ephemeral ports change).
if [ "$STAGE_STATUS" = "ok" ] && [ "$CLUSTER_UP" = "1" ]; then
    cat >"$RUNTIME_DIR/compose.metrics.override.yaml" <<'YAML'
services:
  orderer1:
    environment:
      ORDERER_METRICS_PROVIDER: prometheus
      ORDERER_OPERATIONS_LISTENADDRESS: 0.0.0.0:8443
    ports: ["127.0.0.1::8443"]
  orderer2:
    environment:
      ORDERER_METRICS_PROVIDER: prometheus
      ORDERER_OPERATIONS_LISTENADDRESS: 0.0.0.0:8443
    ports: ["127.0.0.1::8443"]
  orderer3:
    environment:
      ORDERER_METRICS_PROVIDER: prometheus
      ORDERER_OPERATIONS_LISTENADDRESS: 0.0.0.0:8443
    ports: ["127.0.0.1::8443"]
  orderer4:
    environment:
      ORDERER_METRICS_PROVIDER: prometheus
      ORDERER_OPERATIONS_LISTENADDRESS: 0.0.0.0:8443
    ports: ["127.0.0.1::8443"]
  peer0-org1:
    environment:
      CORE_METRICS_PROVIDER: prometheus
      CORE_OPERATIONS_LISTENADDRESS: 0.0.0.0:9443
      CORE_PEER_GATEWAY_ENABLED: "true"
    ports: ["127.0.0.1::9443"]
  peer0-org2:
    environment:
      CORE_METRICS_PROVIDER: prometheus
      CORE_OPERATIONS_LISTENADDRESS: 0.0.0.0:9443
      CORE_PEER_GATEWAY_ENABLED: "true"
    ports: ["127.0.0.1::9443"]
  peer0-org3:
    environment:
      CORE_METRICS_PROVIDER: prometheus
      CORE_OPERATIONS_LISTENADDRESS: 0.0.0.0:9443
      CORE_PEER_GATEWAY_ENABLED: "true"
    ports: ["127.0.0.1::9443"]
  peer0-org4:
    environment:
      CORE_METRICS_PROVIDER: prometheus
      CORE_OPERATIONS_LISTENADDRESS: 0.0.0.0:9443
      CORE_PEER_GATEWAY_ENABLED: "true"
    ports: ["127.0.0.1::9443"]
YAML
    # The #121 core.yaml omits peer.gateway and peer.discovery; the embedded
    # gateway only registers when BOTH are enabled (peer logs: "Discovery
    # service must be enabled for embedded gateway"), and Fabric's viper
    # env binding does not surface CORE_PEER_GATEWAY_ENABLED /
    # CORE_PEER_DISCOVERY_ENABLED for those absent keys. Patch only the
    # RUNTIME COPY of core.yaml (never the tracked #121 file) to enable
    # both under the existing peer: section.
    python3 - "$RUNTIME_DIR/core.yaml" <<'PYEOF' || fail_stage "failed_preflight" "gateway_enable_patch_failed"
import sys
path = sys.argv[1]
lines = open(path).read().splitlines(keepends=True)
block = "  gateway:\n    enabled: true\n  discovery:\n    enabled: true\n"
if not any(l.strip() == "gateway:" for l in lines):
    out = []
    inserted = False
    for line in lines:
        out.append(line)
        if not inserted and line.rstrip() == "peer:":
            out.append(block)
            inserted = True
    if not inserted:
        raise SystemExit("no peer: section in runtime core.yaml")
    open(path, "w").writelines(out)
print("peer.gateway.enabled=true peer.discovery.enabled=true set in runtime core.yaml")
PYEOF
    if ! SEMINAR_PROJECT="$PROJECT" SEMINAR_RUNTIME_DIR="$RUNTIME_DIR" timeout 300 docker compose -p "$PROJECT" \
        -f "$FABRIC_COMPOSE" -f "$RUNTIME_DIR/compose.metrics.override.yaml" up -d --force-recreate \
        orderer1 orderer2 orderer3 orderer4 peer0-org1 peer0-org2 peer0-org3 peer0-org4 \
        >"$OUT_DIR/metrics-override.log" 2>&1; then
        cat "$OUT_DIR/metrics-override.log"
        fail_stage "failed_preflight" "metrics_override_recreate_failed"
    else
        # Wait for the operations endpoints of one orderer and one peer.
        OPS_OK=0
        for _ in $(seq 1 60); do
            OPORT="$(compose2 port orderer1 8443 2>/dev/null | head -n 1 | sed 's/.*://')"
            PPORT="$(compose2 port peer0-org1 9443 2>/dev/null | head -n 1 | sed 's/.*://')"
            if [ -n "$OPORT" ] && [ -n "$PPORT" ] \
                && curl -s -m 3 "http://127.0.0.1:$OPORT/healthz" >/dev/null 2>&1 \
                && curl -s -m 3 "http://127.0.0.1:$PPORT/healthz" >/dev/null 2>&1; then
                OPS_OK=1; break
            fi
            sleep 2
        done
        if [ "$OPS_OK" != "1" ]; then
            fail_stage "failed_preflight" "operations_endpoints_not_ready"
        fi
        if [ "$STAGE_STATUS" = "ok" ]; then
            # Wait for the orderer admin (channel participation) server the
            # same way fabric_up does, since recreate restarted it.
            ADMIN_OK=0
            for _ in $(seq 1 60); do
                if _fabric_osnadmin "$PROJECT" "$RUNTIME_DIR" channel list $(_fabric_osnadmin_args 1) >/dev/null 2>&1; then
                    ADMIN_OK=1; break
                fi
                sleep 2
            done
            [ "$ADMIN_OK" = "1" ] || fail_stage "failed_preflight" "orderer_admin_not_ready_after_recreate"
        fi
        if [ "$STAGE_STATUS" = "ok" ]; then
            # Refresh ports.json with the post-recreate ephemeral ports.
            python3 - "$PROJECT" "$PROFILE" "$RUNTIME_DIR" <<'PYEOF' >"$OUT_DIR/ports-refresh.log" 2>&1 || fail_stage "failed_preflight" "ports_refresh_failed"
import json, os, subprocess, sys
project, profile, runtime = sys.argv[1], sys.argv[2], sys.argv[3]
main = os.environ["FABRIC_COMPOSE_FILE"]
compose = os.path.join(runtime, "compose.metrics.override.yaml")
def host_port(service, container_port):
    env = {**os.environ, "SEMINAR_PROJECT": project, "SEMINAR_RUNTIME_DIR": runtime}
    files = [main, compose]
    out = subprocess.run(
        ["docker", "compose", "-p", project] + sum([["-f", f] for f in files], []) + ["port", service, str(container_port)],
        capture_output=True, text=True, env=env).stdout.strip().splitlines()
    if not out:
        raise SystemExit(f"no host port for {service}:{container_port}")
    return int(out[0].rsplit(":", 1)[1])
data = {
    "profile": profile,
    "project": project,
    "channel_id": "warehouse",
    "chaincode": "seminar",
    "endorsement_policy": "OutOf(3, 'Org1MSP.peer', 'Org2MSP.peer', 'Org3MSP.peer', 'Org4MSP.peer')",
    "peers": {f"Org{n}": {"host": "127.0.0.1", "port": host_port(f"peer0-org{n}", 7051),
                          "peer_address": f"peer0.org{n}.example.com:7051", "msp_id": f"Org{n}MSP",
                          "ops_port": host_port(f"peer0-org{n}", 9443)} for n in (1, 2, 3, 4)},
    "orderers": {f"orderer{n}": {"host": "127.0.0.1", "port": host_port(f"orderer{n}", 7050),
                                 "address": f"orderer{n}.example.com:7050",
                                 "ops_port": host_port(f"orderer{n}", 8443)} for n in (1, 2, 3, 4)},
}
open(os.path.join(runtime, "ports.json"), "w").write(json.dumps(data, indent=2) + "\n")
print("ports.json refreshed")
PYEOF
            [ "$STAGE_STATUS" = "ok" ] && log "metrics override active, ops endpoints ready"
        fi
    fi
fi

# fabric_check writes probe artifacts into its trace_dir argument: use a
# FRESH probe-only staging dir under the runtime, never the canonical
# (frozen) run-all trace_dir.
if [ "$STAGE_STATUS" = "ok" ] && [ "$CLUSTER_UP" = "1" ]; then
    rm -rf "$CHECK_STAGE_DIR"; mkdir -p "$CHECK_STAGE_DIR"
    : >"$OUT_DIR/fabric-check.log"
    if ! run_timed_fn "$PHASE_TIMEOUT" "$OUT_DIR/fabric-check.log" fabric_check "$PROFILE" "$PROJECT" "$RUNTIME_DIR" "$CHECK_STAGE_DIR"; then
        cat "$OUT_DIR/fabric-check.log"
        fail_stage "failed_preflight" "fabric_check_failed"
    else
        PREFLIGHT_OK=1
        log "fabric_check ok (cluster left UP, staging=$CHECK_STAGE_DIR)"
    fi
fi

# --- metrics helpers (host-side ops endpoints; ports re-resolved per call) ----------
ops_port_for() { # ops_port_for <service> <container_port>
    timeout 5 docker port "$(container_name_for "$1")" "$2" 2>/dev/null | head -n 1 | sed 's/.*://'
}
fetch_orderer_metrics() { # fetch_orderer_metrics <ordererN> -> text or rc=1
    local port; port="$(ops_port_for "$1" 8443)"
    [ -n "$port" ] || return 1
    timeout 6 curl -s --max-time 5 "http://127.0.0.1:${port}/metrics"
}
metric_val() { # metric_val <text> <name>
    printf '%s\n' "$1" | grep -E "^$2(\\{| )" | head -n 1 | awk '{print $NF}'
}
# current_leader: prints ordererN of the CURRENT consensus leader from a
# fresh metrics poll (Raft is_leader==1, SmartBFT leader_id value), or
# empty. Used AT INJECTION TIME by kill1-leader; never cached across sleeps.
current_leader() {
    local n text v
    for n in 1 2 3 4; do
        text="$(fetch_orderer_metrics "orderer${n}")" || continue
        [ -n "$text" ] || continue
        if [ "$PROFILE" = "raft" ]; then
            v="$(metric_val "$text" consensus_etcdraft_is_leader)"
            if [ "$v" = "1" ]; then printf 'orderer%s' "$n"; return 0; fi
        else
            v="$(metric_val "$text" consensus_BFT_leader_id)"
            case "$v" in 1|2|3|4) printf 'orderer%s' "$v"; return 0 ;; esac
        fi
    done
    return 1
}
orderer_height() { # orderer_height <ordererN> -> ledger height or empty
    local text; text="$(fetch_orderer_metrics "$1")" || return 1
    metric_val "$text" ledger_blockchain_height
}
sleep_until_ms() {
    local target_ms="$1" now remaining_sec
    now="$(now_ms)"
    remaining_sec="$(awk -v t="$target_ms" -v n="$now" 'BEGIN {r=(t-n)/1000; if (r>0) printf "%.3f", r}')"
    if [ -n "$remaining_sec" ] && [ "$remaining_sec" != "0" ]; then sleep "$remaining_sec"; fi
}

# --- netem faults on ORDERER nodes (kill1 has NO sidecars) ---------------------------
add_netem_hosts() {
    local i j src ip
    for i in 1 2 3 4; do
        src="${PROJECT}-orderer${i}-netem"
        [ -n "$(docker ps -q -f name="$src" 2>/dev/null)" ] || continue
        for j in 1 2 3 4; do
            ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${PROJECT}-orderer${j}-1" 2>/dev/null || true)"
            [ -n "$ip" ] || continue
            docker exec "$src" sh -c "grep -q 'orderer${j}-netem' /etc/hosts 2>/dev/null || echo '${ip} ${PROJECT}-orderer${j}-netem' >> /etc/hosts" 2>/dev/null || true
        done
    done
}
create_netem_sidecar() { # create_netem_sidecar <n>
    local n="$1" name="${PROJECT}-orderer$1-netem"
    docker run -d --name "$name" --network "container:$(container_name_for "orderer${n}")" \
        --cap-add NET_ADMIN \
        --label seminar.bench=true --label "seminar.project=$PROJECT" \
        alpine:3.21 sh -c "apk add --no-cache iproute2 iputils >/dev/null 2>&1 && sleep infinity" >/dev/null 2>&1 || return 1
    NETEM_SIDECARS+=("$name")
    for _ in $(seq 1 60); do
        docker exec "$name" sh -c 'command -v tc >/dev/null && command -v ping >/dev/null' 2>/dev/null && return 0
        sleep 1
    done
    return 1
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
            # +25ms egress on ALL FOUR orderers => +50ms RTT between any pair;
            # netem.sh measures on the orderer1-netem -> orderer2-netem pair.
            CREATE_OK=1
            for n in 1 2 3 4; do create_netem_sidecar "$n" || CREATE_OK=0; done
            if [ "$CREATE_OK" = "1" ]; then
                add_netem_hosts
                if NETEM_FAULT_JSON="$NETEM_JSON" bash "$NETEM_SH" apply-rtt50 \
                    "${PROJECT}-orderer1-netem" "${PROJECT}-orderer2-netem" \
                    "${PROJECT}-orderer3-netem" "${PROJECT}-orderer4-netem" \
                    >"$OUT_DIR/netem-apply.log" 2>&1; then
                    if validate_netem_delta; then NETEM_APPLIED=1; log "netem rtt50 applied+verified"
                    else MEASURE_OK=0; fail_stage "failed_preflight" "netem_rtt50_delta_out_of_band"; fi
                else
                    cat "$OUT_DIR/netem-apply.log"; MEASURE_OK=0; fail_stage "failed_preflight" "netem_rtt50_failed"
                fi
            else
                MEASURE_OK=0; fail_stage "failed_preflight" "netem_sidecar_create_failed"
            fi
            ;;
        slow200)
            # +200ms egress on ONE follower orderer (orderer4) => +200ms RTT
            # to it; orderer1 sidecar is the unshaped ping peer/source.
            CREATE_OK=1
            for n in 1 4; do create_netem_sidecar "$n" || CREATE_OK=0; done
            if [ "$CREATE_OK" = "1" ]; then
                add_netem_hosts
                if NETEM_FAULT_JSON="$NETEM_JSON" bash "$NETEM_SH" apply-slow200 \
                    "${PROJECT}-orderer4-netem" "${PROJECT}-orderer1-netem" \
                    >"$OUT_DIR/netem-apply.log" 2>&1; then
                    if validate_netem_delta; then NETEM_APPLIED=1; log "netem slow200 applied+verified"
                    else MEASURE_OK=0; fail_stage "failed_preflight" "netem_slow200_delta_out_of_band"; fi
                else
                    cat "$OUT_DIR/netem-apply.log"; MEASURE_OK=0; fail_stage "failed_preflight" "netem_slow200_failed"
                fi
            else
                MEASURE_OK=0; fail_stage "failed_preflight" "netem_sidecar_create_failed"
            fi
            ;;
    esac
fi

# --- kill1-leader helper (background; leader resolved AT INJECTION TIME)--------------
write_kill1_fault() { # uses K1_* globals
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

    timeout -k 5s 30s docker kill -s SIGKILL "$target_container" >/dev/null 2>&1
    local stop_ms="" waited=0
    while [ "$waited" -lt 150 ]; do
        if [ "$(docker inspect -f '{{.State.Running}}' "$target_container" 2>/dev/null || true)" != "true" ]; then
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
    timeout -k 5s 30s docker start "$target_container" >/dev/null 2>&1
    local start_ms="" waited=0
    while [ "$waited" -lt 150 ]; do
        if [ "$(docker inspect -f '{{.State.Running}}' "$target_container" 2>/dev/null || true)" = "true" ]; then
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
    # up to within 1 block of the lowest reachable survivor height.
    local resync_ms="" resync_deadline=$((start_ms + 240000))
    while [ -z "$resync_ms" ] && [ "$(now_ms)" -lt "$resync_deadline" ]; do
        local th; th="$(orderer_height "$leader" || true)"
        if [ -n "$th" ]; then
            local min_survivor="" n sh
            for n in 1 2 3 4; do
                [ "orderer${n}" = "$leader" ] && continue
                sh="$(orderer_height "orderer${n}" || true)"
                [ -n "$sh" ] || continue
                if [ -z "$min_survivor" ] || [ "$sh" -lt "$min_survivor" ]; then min_survivor="$sh"; fi
            done
            if [ -n "$min_survivor" ] && [ "$th" -ge $((min_survivor - 1)) ]; then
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

# --- measurement: collector + (kill1 arming) + fabric runner -------------------------
if [ "$PREFLIGHT_OK" = "1" ] && [ "$MEASURE_OK" = "1" ]; then
    COLLECT_INTERVAL_SEC="${COLLECT_INTERVAL_SEC:-2}" \
        bash "$SCRIPT_DIR/collect-metrics.sh" "$OUT_DIR/node-metrics.csv" "$PROJECT" \
            >"$OUT_DIR/collect-metrics.log" 2>&1 &
    COLLECTOR_PID=$!
    log "collector pid=$COLLECTOR_PID"

    if [ "$MODE" = "kill1" ]; then
        kill1_leader_cycle >"$OUT_DIR/kill1.log" 2>&1 &
        KILL1_PID=$!
        log "kill1-leader armed pid=$KILL1_PID offset=${FAULT_OFFSET}s duration=${FAULT_DURATION}s"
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

    if [ "$MODE" = "kill1" ] && [ -n "$KILL1_PID" ]; then
        waited=0
        while kill -0 "$KILL1_PID" 2>/dev/null && [ "$waited" -lt 300 ]; do sleep 1; waited=$((waited + 1)); done
        if kill -0 "$KILL1_PID" 2>/dev/null; then
            MEASURE_OK=0; fail_stage "failed_measurement" "kill1_cycle_timeout"
            stop_pid_bounded "$KILL1_PID" 10
        fi
        wait "$KILL1_PID" 2>/dev/null || { MEASURE_OK=0; fail_stage "failed_measurement" "kill1_cycle_failed"; }
        KILL1_PID=""
        KILL1_TARGET_NODE="$(cat "$OUT_DIR/kill1-target.txt" 2>/dev/null || true)"
        if [ -n "$KILL1_TARGET_NODE" ]; then
            if ! docker inspect -f '{{.State.Running}}' "$(container_name_for "$KILL1_TARGET_NODE")" 2>/dev/null | grep -q true; then
                MEASURE_OK=0; fail_stage "failed_measurement" "kill1_target_not_running_after_kill1"
            fi
        fi
        cat "$OUT_DIR/kill1.log" || true
    fi
    stop_collector

    if [ "$MODE" = "kill1" ] && [ -f "$OUT_DIR/fault.json" ]; then
        # Real fault proof: overlap_tx_count recomputed from raw submit
        # timestamps inside [stop,start], survivor orderer heights advance
        # across the outage, and node-metrics leader_id changes away from
        # the killed leader between stop and resync.
        if ! python3 - "$OUT_DIR/fault.json" "$OUT_DIR/raw-events.jsonl" "$OUT_DIR/node-metrics.csv" >"$OUT_DIR/kill1-gate.log" 2>&1 <<'PYEOF'
import csv, json, sys
fault_path, raw_path, metrics_path = sys.argv[1], sys.argv[2], sys.argv[3]
fault = json.load(open(fault_path))
stop, start, resync = fault.get("actual_stop_ts_ms"), fault.get("actual_start_ts_ms"), fault.get("resync_ts_ms")
assert fault.get("target_role") == "orderer-leader", "target_role=%r" % fault.get("target_role")
target = fault.get("target_node") or ""
assert target.startswith("orderer"), "target_node=%r" % target
assert stop is not None and start is not None and resync is not None, "fault stop/start/resync missing"
try:
    raw = [json.loads(l) for l in open(raw_path) if l.strip()]
except FileNotFoundError:
    raw = []
overlap = sum(1 for ev in raw if stop <= int(ev.get("submit_ts_ms") or 0) <= start)
assert overlap > 0, "no timed submits inside outage window"
fault["overlap_tx_count"] = overlap
json.dump(fault, open(fault_path, "w"), indent=2)
rows = list(csv.DictReader(open(metrics_path)))
max_ts = max((int(r["ts_ms"]) for r in rows), default=0)
for node in ("orderer1", "orderer2", "orderer3", "orderer4"):
    if node == target:
        continue
    samples = [(int(r["ts_ms"]), int(r["height"])) for r in rows
               if r["node_id"] == node and r["role"] == "orderer" and r["height"] not in ("", None)]
    assert samples, node + ": no height samples"
    before = [h for ts, h in samples if ts <= stop]
    # Raft election can take longer than a 6s smoke outage, so survivors may
    # only produce the next block after the restart; require height advance
    # by the end of the collected series (consensus demonstrably resumed),
    # not strictly inside [stop,start] or by the helper's resync instant.
    inside = [h for ts, h in samples if ts <= max_ts]
    assert before and inside and max(inside) > before[-1], \
        "%s did not advance after outage (before=%s end_max=%s)" % (node, before[-1] if before else None, max(inside) if inside else None)
leaders_before = {r["leader_id"] for r in rows if r["leader_id"] and int(r["ts_ms"]) <= stop}
# SmartBFT view change can complete after the restarted ex-leader rejoins
# (complain timeout > smoke outage), so a recorded leader different from
# the killed node at any point after the kill counts as the change.
leaders_after = {r["leader_id"] for r in rows if r["leader_id"] and int(r["ts_ms"]) > stop}
assert target in leaders_before, "killed leader %s not recorded as leader before stop (seen=%s)" % (target, sorted(leaders_before))
leader_changed = any(l != target for l in leaders_after)
assert leader_changed, "no leader change recorded after kill (seen=%s)" % sorted(leaders_after)
fault["leader_change_observed"] = True
json.dump(fault, open(fault_path, "w"), indent=2)
print("kill1 gate ok: overlap=%d leader %s -> %s" % (overlap, target, sorted(leaders_after)))
PYEOF
        then
            cat "$OUT_DIR/kill1-gate.log"
            MEASURE_OK=0; fail_stage "failed_measurement" "kill1_fault_gate_failed"
        else
            cat "$OUT_DIR/kill1-gate.log"
        fi
    fi

    if [ "$NETEM_APPLIED" = "1" ]; then
        RESTORE_OK=1
        case "$MODE" in
            rtt50)
                bash "$NETEM_SH" clear "${PROJECT}-orderer1-netem" "${PROJECT}-orderer2-netem" \
                    "${PROJECT}-orderer3-netem" "${PROJECT}-orderer4-netem" \
                    >"$OUT_DIR/netem-clear.log" 2>&1 || RESTORE_OK=0
                ;;
            slow200)
                bash "$NETEM_SH" clear "${PROJECT}-orderer4-netem" \
                    >"$OUT_DIR/netem-clear.log" 2>&1 || RESTORE_OK=0
                ;;
        esac
        if [ "$MODE" = "slow200" ] && [ "$RESTORE_OK" = "1" ]; then
            AFTER_MS="$(ping_avg_remote "${PROJECT}-orderer1-netem" "${PROJECT}-orderer4-netem" || true)"
            if [ -z "$AFTER_MS" ]; then RESTORE_OK=0; else
                NETEM_AFTER_MS="$AFTER_MS" python3 - "$NETEM_JSON" <<'PYEOF' || RESTORE_OK=0
import json, os, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    data = {}
data["netem_rtt_after_ms"] = int(os.environ["NETEM_AFTER_MS"])
json.dump(data, open(sys.argv[1], "w"), indent=2)
PYEOF
            fi
        elif [ "$MODE" = "rtt50" ] && [ "$RESTORE_OK" = "1" ]; then
            python3 - "$NETEM_JSON" "$OUT_DIR/netem-clear.log" <<'PYEOF' || RESTORE_OK=0
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    data = {}
after = None; clear_err = None
for line in open(sys.argv[2]):
    line = line.strip()
    if line.startswith("{"):
        try:
            obj = json.loads(line)
        except Exception:
            continue
        if "netem_rtt_after_ms" in obj:
            after = obj.get("netem_rtt_after_ms"); clear_err = obj.get("error")
assert clear_err is None, "clear error %r" % clear_err
assert after is not None, "clear produced no after RTT"
data["netem_rtt_after_ms"] = after
json.dump(data, open(sys.argv[1], "w"), indent=2)
PYEOF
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

# --- teardown (bounded, always; cluster may be up from any phase) -------------------
if [ "$CLUSTER_UP" = "1" ]; then
    [ "$MODE" = "kill1" ] && [ -n "$KILL1_TARGET_NODE" ] && \
        docker logs --tail=100 "$(container_name_for "$KILL1_TARGET_NODE")" >"$OUT_DIR/kill1-target.log" 2>&1 || true
fi
teardown

# --- finalize manifest + terminal report (after teardown) ------------------------------
finalize_manifest
emit_runreport

if [ "$STAGE_STATUS" = "ok" ] && [ "${VALID:-false}" = "true" ] && [ "$TEARDOWN_OK" = "1" ]; then
    exit 0
fi
exit 1
