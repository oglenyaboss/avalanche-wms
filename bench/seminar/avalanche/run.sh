#!/usr/bin/env bash
# run.sh — one isolated avalanche bench run (issue #119).
#
#   run.sh <snow32|snow43> <baseline|rtt50|slow200|kill1|kill2> <trace_dir> <out_dir>
#        [--preset smoke|full|mech90] [--nodes 4|7|10] [--fault-offset-sec N] [--fault-duration-sec N]
#        [--owner-seed N] [--repeat N] [--project NAME]
#
# Repeat is inferred from a trailing rep-<N> out_dir component (matrix
# layout <root>/<profile>/<mode>/rep-<N>) unless --repeat is given.
# The whole run (builds, pulls, stack up/down) executes under a single
# docker-lease.sh lock owner; TERM/INT to this outer PID is forwarded to
# the lease owner and the inner cleanup (bounded teardown + report) is
# awaited before returning. Teardown is armed before the first
# resource-creating call. cmd/runreport runs strictly AFTER teardown on
# every terminal path (failures included); its failure propagates.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEMINAR_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LEASE="${SEMINAR_DOCKER_LEASE:-$SEMINAR_DIR/scripts/docker-lease.sh}"
NETEM="${SEMINAR_NETEM:-$SEMINAR_DIR/scripts/netem.sh}"

usage() {
    echo "usage: run.sh <snow32|snow43> <baseline|rtt50|slow200|kill1|kill2> <trace_dir> <out_dir> [--preset smoke|full|mech90] [--nodes 4|7|10] [--fault-offset-sec N] [--fault-duration-sec N] [--owner-seed N] [--repeat N] [--project NAME]" >&2
    exit 2
}

PROFILE="" MODE="" TRACE_DIR_RAW="" OUT_DIR_RAW=""
PRESET="smoke" FAULT_OFFSET="" FAULT_DURATION="" OWNER_SEED=20261209 REPEAT="" PROJECT_OVERRIDE="" NODES=4
while [ $# -gt 0 ]; do
    case "$1" in
        --preset) PRESET="$2"; shift 2 ;;
        --nodes) NODES="$2"; shift 2 ;;
        --nodes=*) NODES="${1#--nodes=}"; shift ;;
        --fault-offset-sec) FAULT_OFFSET="$2"; shift 2 ;;
        --fault-duration-sec) FAULT_DURATION="$2"; shift 2 ;;
        --owner-seed) OWNER_SEED="$2"; shift 2 ;;
        --repeat) REPEAT="$2"; shift 2 ;;
        --project) PROJECT_OVERRIDE="$2"; shift 2 ;;
        -h|--help) usage ;;
        *)
            if [ -z "$PROFILE" ]; then PROFILE="$1"
            elif [ -z "$MODE" ]; then MODE="$1"
            elif [ -z "$TRACE_DIR_RAW" ]; then TRACE_DIR_RAW="$1"
            elif [ -z "$OUT_DIR_RAW" ]; then OUT_DIR_RAW="$1"
            else echo "run.sh: unexpected arg $1" >&2; usage; fi
            shift ;;
    esac
done
[ -n "$PROFILE" ] && [ -n "$MODE" ] && [ -n "$TRACE_DIR_RAW" ] && [ -n "$OUT_DIR_RAW" ] || usage
case "$PROFILE" in snow32|snow43) ;; *) echo "run.sh: profile $PROFILE want snow32|snow43" >&2; exit 2 ;; esac
case "$MODE" in baseline|rtt50|slow200|kill1|kill2) ;; *) echo "run.sh: mode $MODE want baseline|rtt50|slow200|kill1|kill2" >&2; exit 2 ;; esac
case "$PRESET" in smoke|full|mech90) ;; *) echo "run.sh: preset $PRESET want smoke|full|mech90" >&2; exit 2 ;; esac
case "$NODES" in 4|7|10) ;; *) echo "run.sh: --nodes $NODES want 4|7|10" >&2; exit 2 ;; esac
if [ "$MODE" = "kill2" ] && [ "$NODES" != "4" ]; then
    echo "run.sh: kill2 requires --nodes 4 (got $NODES)" >&2; exit 2
fi
case "$PRESET" in
    smoke) EXPECTED_TIMED=80; EXPECTED_WARMUP=120; PRESET_DURATION_MS=20000; PRESET_GAP_MS=5000 ;;
    full) EXPECTED_TIMED=720; EXPECTED_WARMUP=1080; PRESET_DURATION_MS=180000; PRESET_GAP_MS=60000 ;;
    mech90) EXPECTED_TIMED=360; EXPECTED_WARMUP=540; PRESET_DURATION_MS=90000; PRESET_GAP_MS=30000 ;;
esac
if [ -z "$FAULT_OFFSET" ] || [ -z "$FAULT_DURATION" ]; then
    case "$PRESET" in
        full) DEF_OFF=60; DEF_DUR=60 ;;
        mech90) DEF_OFF=30; DEF_DUR=30 ;;
        *) DEF_OFF=6; DEF_DUR=6 ;;
    esac
    [ -n "$FAULT_OFFSET" ] || FAULT_OFFSET=$DEF_OFF
    [ -n "$FAULT_DURATION" ] || FAULT_DURATION=$DEF_DUR
fi
case "$FAULT_OFFSET$FAULT_DURATION$OWNER_SEED" in *[!0-9]*)
    echo "run.sh: fault offset/duration/seed must be non-negative integers" >&2; exit 2 ;; esac
MEASURE_TIMEOUT_SEC="${MEASURE_TIMEOUT_SEC:-900}"

abs_dir() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *) printf '%s/%s' "$PWD" "$1" ;;
    esac
}
TRACE_DIR="$(abs_dir "$TRACE_DIR_RAW")"
OUT_DIR="$(abs_dir "$OUT_DIR_RAW")"

OUT_LEAF="$(basename "${OUT_DIR%/}")"
case "$OUT_LEAF" in
    rep-*)
        REPEAT_FROM_DIR="${OUT_LEAF#rep-}"
        if [ -z "$REPEAT_FROM_DIR" ] || { [ -n "$REPEAT" ] && [ "$REPEAT" != "$REPEAT_FROM_DIR" ]; }; then
            echo "run.sh: repeat must match the output directory" >&2
            exit 2
        fi
        REPEAT="$REPEAT_FROM_DIR"
        ;;
    *) REPEAT="${REPEAT:-1}" ;;
esac
case "$REPEAT" in
    ''|*[!0-9]*) echo "run.sh: repeat must be a positive integer (got '$REPEAT')" >&2; exit 2 ;;
esac
[ "$REPEAT" -ge 1 ] || { echo "run.sh: repeat must be >= 1" >&2; exit 2; }

PROJECT="${PROJECT_OVERRIDE:-${SEMINAR_PROJECT:-}}"
if [ -z "$PROJECT" ]; then
    PROJECT="sem119-${PROFILE}-${MODE}-$(date +%s)-$$"
fi
PROJECT="$(printf '%s' "$PROJECT" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9-_')"

# --- single lease owner, with signal forwarding -------------------------------
if [ "${SEMINAR_LEASE_HELD:-0}" != "1" ] && [ "${SEMINAR_DOCKER_LEASE_HELD:-0}" != "1" ]; then
    echo "==> run.sh: acquiring docker lease for project=$PROJECT repeat=$REPEAT nodes=$NODES"
    env SEMINAR_LEASE_HELD=1 SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_PROJECT="$PROJECT" \
        "$LEASE" run "$PROJECT" -- \
        bash "$SCRIPT_DIR/run.sh" "$PROFILE" "$MODE" "$TRACE_DIR" "$OUT_DIR" \
            --preset "$PRESET" --nodes "$NODES" --fault-offset-sec "$FAULT_OFFSET" \
            --fault-duration-sec "$FAULT_DURATION" --owner-seed "$OWNER_SEED" \
            --repeat "$REPEAT" --project "$PROJECT" &
    LEASE_PID=$!
    term_forward() {
        trap - TERM INT
        echo "run.sh: signal received, forwarding to lease owner pid=$LEASE_PID" >&2
        kill -TERM "$LEASE_PID" 2>/dev/null || true
        local waited=0
        while kill -0 "$LEASE_PID" 2>/dev/null && [ "$waited" -lt 900 ]; do
            sleep 1; waited=$((waited + 1))
        done
        if kill -0 "$LEASE_PID" 2>/dev/null; then
            kill -9 "$LEASE_PID" 2>/dev/null || true
        fi
        wait "$LEASE_PID" 2>/dev/null || true
        exit 143
    }
    trap term_forward TERM INT
    rc=0
    wait "$LEASE_PID" || rc=$?
    trap - TERM INT
    if ! "$LEASE" verify-clean "$PROJECT"; then
        echo "run.sh: verify-clean FAILED for $PROJECT" >&2
        [ "$rc" = "0" ] && rc=1
    fi
    exit "$rc"
fi

# --- inner (lease held) -------------------------------------------------------
for artifact in manifest.json run-summary.json raw-events.jsonl node-metrics.csv trace-start.json fault.json; do
    if [ -e "$OUT_DIR/$artifact" ] || [ -L "$OUT_DIR/$artifact" ]; then
        echo "run.sh: output directory contains a previous attempt ($artifact)" >&2
        exit 2
    fi
done
export SEMINAR_PROJECT="$PROJECT"
export SEMINAR_DOCKER_LEASE_HELD=1
export NODES
RUNTIME_DIR="$SEMINAR_DIR/.runtime/$PROJECT"
export RUNTIME_DIR
COMPOSE_FILE="$RUNTIME_DIR/compose.generated.yaml"
export COMPOSE_FILE
mkdir -p "$OUT_DIR" "$RUNTIME_DIR/chains"
if [ "$MODE" = "rtt50" ] || [ "$MODE" = "slow200" ]; then
    NETEM_MODE=1
else
    NETEM_MODE=0
fi

COMPLETED=0
LOGS_STARTED=0
FINALIZE_STAGE=""
FINALIZE_REASON=""
# Teardown is armed before any resource-creating call (partial compose up
# failures must still run `down -v`).
STARTED=1
TEARDOWN_DONE=0
TEARDOWN_OK="false"
STAGE_CURRENT="failed_preflight"
STAGE_REASON=""
COLLECT_PID=""
COLLECT_RC=0
KILL_PID=""
KILL_LOG="kill1.log"
MEASURE_RC=0
SUBNET_ID=""
BLOCKCHAIN_ID=""
TRACE_SHA=""
WARMUP_SHA=""
BENCH_PREFIX=""

bounded() { timeout -k 5s "$1" "${@:2}"; }

# Prefer the generated compose (per --nodes); fall back to the static
# 4-validator file for early failures before render-compose has run.
compose_file_resolved() {
    if [ -f "$COMPOSE_FILE" ]; then printf '%s' "$COMPOSE_FILE"; else printf '%s' "$SCRIPT_DIR/compose.yaml"; fi
}
compose_cmd() { docker compose --project-directory "$SCRIPT_DIR" -p "$PROJECT" -f "$(compose_file_resolved)" "$@"; }
compose_bounded() { local t="$1"; shift; timeout -k 5s "${t}s" docker compose --project-directory "$SCRIPT_DIR" -p "$PROJECT" -f "$(compose_file_resolved)" "$@"; }

now_ms() {
    local v; v="$(date +%s%3N 2>/dev/null || true)"
    case "$v" in *[!0-9]*|"") echo $(( $(date +%s) * 1000 )) ;; *) echo "$v" ;; esac
}

svc_port_url() {
    local svc="$1" out port
    for _ in $(seq 1 20); do
        out="$(compose_bounded 15 port "$svc" 9650 2>/dev/null || true)"
        port="${out##*:}"
        case "$port" in *[!0-9]*|"") sleep 2 ;; *) echo "http://127.0.0.1:${port}"; return 0 ;; esac
    done
    return 1
}

curl_bounded_url() { timeout -k 2s 15s curl -s -m 12 "$1/ext/health" 2>/dev/null || true; }

wait_healthy() {
    local url="$1" timeout_s="$2" label="$3" deadline
    deadline=$(( $(date +%s) + timeout_s ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if curl_bounded_url "$url" | jq -e '.healthy == true' >/dev/null 2>&1; then
            return 0
        fi
        sleep 3
    done
    echo "run.sh: $label ($url) not healthy within ${timeout_s}s" >&2
    return 1
}

rpc_height() {
    local url="$1" res hex
    res="$(timeout -k 2s 15s curl -s -m 12 -X POST -H 'Content-Type: application/json' \
        --data '{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber","params":[]}' "$url" 2>/dev/null || true)"
    hex="$(printf '%s' "$res" | jq -r '.result // empty' 2>/dev/null || true)"
    case "$hex" in 0x[!0-9a-fA-F]*|"") return 1 ;; esac
    case "$hex" in 0x*) echo $((16#${hex#0x})) ;; *) return 1 ;; esac
}

wait_chain_live() {
    # Subnet-EVM produces blocks on demand (height stays 0 until the first
    # tx), so liveness = chainId + blockNumber answer, not height growth.
    local rpc="$1" timeout_s="$2" deadline res cid
    deadline=$(( $(date +%s) + timeout_s ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        res="$(timeout -k 2s 15s curl -s -m 12 -X POST -H 'Content-Type: application/json' \
            --data '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' "$rpc" 2>/dev/null || true)"
        cid="$(printf '%s' "$res" | jq -r '.result // empty' 2>/dev/null || true)"
        if [ "$cid" = "0x1869f" ] && rpc_height "$rpc" >/dev/null 2>&1; then
            return 0
        fi
        sleep 3
    done
    echo "run.sh: chain RPC $rpc did not answer chainId=99999 within ${timeout_s}s" >&2
    return 1
}

# cancel_kill_helper <pid>: TERM the fault helper exactly once, bounded
# wait, then reap it exactly once. Callers clear KILL_PID after return;
# the pid is never aliased into a second variable.
cancel_kill_helper() {
    local _pid="$1" _waited=0
    [ -n "$_pid" ] || return 0
    kill -TERM "$_pid" 2>/dev/null || true
    while kill -0 "$_pid" 2>/dev/null && [ "$_waited" -lt 10 ]; do
        sleep 1; _waited=$((_waited + 1))
    done
    kill -9 "$_pid" 2>/dev/null || true
    wait "$_pid" 2>/dev/null || true
}

stop_background() {
    [ -n "$KILL_PID" ] && cancel_kill_helper "$KILL_PID"
    KILL_PID=""
    if [ -n "$COLLECT_PID" ]; then
        touch "$OUT_DIR/.collect-stop" 2>/dev/null || true
        local waited=0
        while kill -0 "$COLLECT_PID" 2>/dev/null && [ "$waited" -lt 15 ]; do
            sleep 1; waited=$((waited + 1))
        done
        kill "$COLLECT_PID" 2>/dev/null || true
        wait "$COLLECT_PID" 2>/dev/null || COLLECT_RC=$?
        COLLECT_PID=""
    fi
}

do_teardown() {
    [ "$TEARDOWN_DONE" = "1" ] && return 0
    TEARDOWN_DONE=1
    local ok=1 down_rc=0
    echo "==> teardown: compose down -v (bounded 180s)"
    compose_bounded 180 down -v --remove-orphans > "$OUT_DIR/teardown.log" 2>&1 || down_rc=$?
    [ "$down_rc" = "0" ] || ok=0
    if ! "$LEASE" verify-clean "$PROJECT" >> "$OUT_DIR/teardown.log" 2>&1; then
        ok=0
    fi
    # The shared lease checks containers+volumes; the project network must
    # also be gone (a leftover bridge blocks the next run's /24).
    local nets
    nets="$(timeout -k 5s 30s docker network ls -q --filter "label=seminar.project=${PROJECT}" 2>/dev/null || echo QUERY_FAILED)"
    if [ "$nets" = "QUERY_FAILED" ] || [ -n "$nets" ]; then
        echo "run.sh: project network remains after down: $nets" >> "$OUT_DIR/teardown.log"
        ok=0
    fi
    if [ "$ok" = "1" ]; then
        TEARDOWN_OK="true"
        echo "==> teardown: clean ($PROJECT)"
        return 0
    fi
    TEARDOWN_OK="false"
    cat "$OUT_DIR/teardown.log" >&2 || true
    return 1
}

write_manifest() {
    local stage="$1" reason="$2"
    # Fallback hashes from actual bytes when input validation never ran
    # (early failures); validated runs always carry the validated values.
    if [ -z "$TRACE_SHA" ] && [ -f "$TRACE_DIR/trace.jsonl" ]; then
        TRACE_SHA="$(sha256sum "$TRACE_DIR/trace.jsonl" | awk '{print $1}')"
    fi
    if [ -z "$WARMUP_SHA" ] && [ -f "$TRACE_DIR/warmup.jsonl" ]; then
        WARMUP_SHA="$(sha256sum "$TRACE_DIR/warmup.jsonl" | awk '{print $1}')"
    fi
    local pm="{}"
    [ -f "$OUT_DIR/platform-meta.json" ] && pm="$(cat "$OUT_DIR/platform-meta.json")"
    pm="$(printf '%s' "$pm" | jq --arg td "$TEARDOWN_OK" --arg lease "docker-lease:$PROJECT" --arg node_count "$NODES" \
        '. + {teardown_ok: $td, docker_lease_project: $lease, node_count: $node_count}')"
    local trace_start="null" fault_json="null"
    [ -f "$OUT_DIR/trace-start.json" ] && trace_start="$(jq -c '.trace_start_ts_ms // null' "$OUT_DIR/trace-start.json" 2>/dev/null || echo null)"
    [ -f "$OUT_DIR/fault.json" ] && fault_json="$(jq -c '.' "$OUT_DIR/fault.json" 2>/dev/null || echo null)"
    jq -n \
        --arg profile "$PROFILE" --arg mode "$MODE" --arg preset "$PRESET" \
        --argjson repeat "$REPEAT" \
        --arg trace_sha "$TRACE_SHA" \
        --arg warmup_sha "$WARMUP_SHA" \
        --argjson expected "$EXPECTED_TIMED" \
        --argjson trace_start "$trace_start" \
        --arg stage "$stage" --arg reason "$reason" \
        --argjson fault "$fault_json" \
        --argjson platform_meta "$pm" \
        --argjson teardown_ok "$([ "$TEARDOWN_OK" = "true" ] && echo true || echo false)" \
        '{
            schema_version: "v1",
            profile: $profile,
            mode: $mode,
            repeat: $repeat,
            preset: $preset,
            trace_sha256: $trace_sha,
            warmup_sha256: $warmup_sha,
            expected_timed_actions: $expected,
            actions_per_tx: 1,
            trace_start_ts_ms: $trace_start,
            stage_status: $stage,
            stage_reason: $reason,
            teardown_ok: $teardown_ok,
            platform_meta: $platform_meta
        } + (if $fault != null then {fault: $fault} else {} end)' \
        > "$OUT_DIR/manifest.json.tmp" && mv "$OUT_DIR/manifest.json.tmp" "$OUT_DIR/manifest.json"
}

run_report() {
    # Always attempted after teardown, on every terminal path. Missing
    # inputs are data for the reporter (it emits invalid reasons), not a
    # reason to skip. Failure to WRITE the summary propagates.
    if [ ! -x "$RUNTIME_DIR/runreport" ]; then
        echo "run.sh: runreport binary missing, attempting bounded rebuild" >&2
        (cd "$SEMINAR_DIR" && timeout -k 5s 300s go build -o "$RUNTIME_DIR/runreport" ./cmd/runreport) \
            >> "$OUT_DIR/runreport.log" 2>&1 || true
    fi
    [ -x "$RUNTIME_DIR/runreport" ] || { echo "run.sh: runreport unavailable" >&2; return 1; }
    local args=(--trace "$TRACE_DIR/trace.jsonl" --raw "$OUT_DIR/raw-events.jsonl"
        --manifest "$OUT_DIR/manifest.json" --out "$OUT_DIR/run-summary.json"
        --metrics "$OUT_DIR/node-metrics.csv")
    if [ "$MODE" = "kill1" ] || [ "$MODE" = "kill2" ]; then
        args+=(--fault "$OUT_DIR/fault.json"
            --expected-fault-offset-sec "$FAULT_OFFSET" --expected-fault-duration-sec "$FAULT_DURATION")
    fi
    echo "==> runreport (after teardown)"
    timeout -k 5s 120s "$RUNTIME_DIR/runreport" "${args[@]}" >> "$OUT_DIR/runreport.log" 2>&1
    local rc=$?
    [ "$rc" = "0" ] || echo "run.sh: runreport failed rc=$rc (see $OUT_DIR/runreport.log)" >&2
    return $rc
}

save_node_logs() {
    # Captured at most once: a signal mid-capture re-enters finalize via
    # EXIT, which must progress straight to teardown/report, not repeat
    # the long bounded log capture.
    [ "$LOGS_STARTED" = "1" ] && return 0
    LOGS_STARTED=1
    mkdir -p "$OUT_DIR/logs"
    local _i _node
    for _i in $(seq 1 "$NODES"); do
        _node="val$_i"
        timeout -k 5s 30s docker logs --tail 200 "$PROJECT-$_node" > "$OUT_DIR/logs/$_node.log" 2>&1 || true
        [ -f "$OUT_DIR/logs/$_node.log" ] || : > "$OUT_DIR/logs/$_node.log"
    done
    timeout -k 5s 30s docker logs --tail 200 "$PROJECT-obs1" > "$OUT_DIR/logs/obs1.log" 2>&1 || true
    [ -f "$OUT_DIR/logs/obs1.log" ] || : > "$OUT_DIR/logs/obs1.log"
}

finalize() {
    # finalize <stage> <reason>: teardown, terminal manifest, then runreport.
    # The first stage/reason wins across a signal re-entry. COMPLETED is
    # set only after teardown + report, so a signal during log capture
    # re-enters via EXIT and still runs teardown/report exactly once
    # (LOGS_STARTED skips recapture; TEARDOWN_DONE guards the down).
    if [ -z "$FINALIZE_REASON" ]; then FINALIZE_STAGE="$1"; FINALIZE_REASON="$2"; fi
    stop_background
    save_node_logs
    local td_rc=0
    do_teardown || td_rc=$?
    local stage="$FINALIZE_STAGE" reason="$FINALIZE_REASON"
    if [ "$TEARDOWN_OK" != "true" ]; then
        if [ "$stage" = "ok" ]; then
            stage="failed_teardown"; reason="teardown_failed_rc=$td_rc"
        fi
    fi
    write_manifest "$stage" "$reason" || return 1
    local rr_rc=0
    run_report || rr_rc=$?
    COMPLETED=1
    return $rr_rc
}

on_exit() {
    local rc=$?
    trap - EXIT INT TERM
    if [ "$COMPLETED" != "1" ]; then
        finalize "${FINALIZE_STAGE:-$STAGE_CURRENT}" "${FINALIZE_REASON:-${STAGE_REASON:-exit_rc=$rc}}" || rc=1
    fi
    exit "$rc"
}
trap on_exit EXIT
trap 'STAGE_REASON="${STAGE_REASON:-signal}"; exit 130' INT TERM

fail_stage() {
    STAGE_CURRENT="$1"; STAGE_REASON="$2"
    echo "run.sh: FAIL [$1] $2" >&2
    return 1
}

validate_inputs() {
    # Preset cardinality/schedule + actual-content hashes (F7/F10). Sidecar
    # digests, when present, must match the actual file bytes.
    python3 - "$TRACE_DIR" "$PRESET" "$EXPECTED_TIMED" "$EXPECTED_WARMUP" \
        "$PRESET_DURATION_MS" "$PRESET_GAP_MS" "$OUT_DIR/input-validation.json" <<'PYEOF'
import hashlib, json, os, sys
trace_dir, preset = sys.argv[1], sys.argv[2]
exp_timed, exp_warmup = int(sys.argv[3]), int(sys.argv[4])
duration_ms, gap_ms, out_path = int(sys.argv[5]), int(sys.argv[6]), sys.argv[7]
def rows(name):
    path = os.path.join(trace_dir, name)
    assert os.path.isfile(path), f"missing {name}"
    out = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line:
                out.append(json.loads(line))
    return out
def sha(name):
    h = hashlib.sha256()
    with open(os.path.join(trace_dir, name), "rb") as f:
        h.update(f.read())
    return h.hexdigest()
for f in ("bootstrap.json", "probes.json"):
    assert os.path.isfile(os.path.join(trace_dir, f)), f"missing {f}"
timed = rows("trace.jsonl"); warmup = rows("warmup.jsonl")
assert len(timed) == exp_timed, f"timed rows {len(timed)} != preset {preset} {exp_timed}"
assert len(warmup) == exp_warmup, f"warmup rows {len(warmup)} != preset {preset} {exp_warmup}"
assert all(0 <= a["scheduled_offset_ms"] < duration_ms for a in timed), "timed offset outside [0,duration)"
assert all(a["scheduled_offset_ms"] < 0 for a in warmup), "warmup offset must be negative"
assert max(a["scheduled_offset_ms"] for a in warmup) <= -gap_ms, "last warmup step must be <= -gap"
trace_sha, warmup_sha = sha("trace.jsonl"), sha("warmup.jsonl")
for sidecar, actual, fname in (("trace.sha256", trace_sha, "trace.jsonl"), ("warmup.sha256", warmup_sha, "warmup.jsonl")):
    sp = os.path.join(trace_dir, sidecar)
    if os.path.isfile(sp):
        claimed = open(sp).read().split()[0]
        assert claimed == actual, f"{sidecar} digest mismatch (sidecar={claimed} actual={actual})"
with open(out_path, "w") as f:
    json.dump({"trace_sha256": trace_sha, "warmup_sha256": warmup_sha,
               "timed_count": len(timed), "warmup_count": len(warmup), "preset": preset}, f, indent=2)
print(f"inputs ok: timed={len(timed)} warmup={len(warmup)} preset={preset}")
PYEOF
}

netem_delta_check() {
    # $1=apply json $2=mode: error null, before/during present, delta in band.
    python3 - "$1" "$2" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
before, during, err = d.get("netem_rtt_before_ms"), d.get("netem_rtt_during_ms"), d.get("error")
assert err is None, f"netem error {err!r}"
assert before is not None and during is not None, f"missing before/during RTT before={before!r} during={during!r}"
lo, hi = (40, 65) if sys.argv[2] == "rtt50" else (185, 220)
delta = during - before
assert lo <= delta <= hi, f"RTT delta {delta} outside [{lo},{hi}]"
print(f"netem delta {delta} ms within [{lo},{hi}]")
PYEOF
}

ping_avg_remote() {
    local out avg
    out="$(timeout -k 2s 30s docker exec "$1" ping -c "${NETEM_PING_COUNT:-5}" -W "${NETEM_PING_TIMEOUT_SEC:-2}" "$2" 2>/dev/null)" || return 1
    avg="$(printf '%s\n' "$out" | sed -n 's/.*rtt min\/avg\/max\/mdev = [0-9.]*\/\([0-9.]*\)\/.*/\1/p' | head -n 1)"
    [ -n "$avg" ] || return 1
    printf '%s' "$avg" | awk '{printf "%d", $1 + 0.5}'
}

inner_main() {
    echo "==> run.sh inner: profile=$PROFILE mode=$MODE preset=$PRESET nodes=$NODES repeat=$REPEAT project=$PROJECT"
    echo "==> trace_dir=$TRACE_DIR out_dir=$OUT_DIR runtime=$RUNTIME_DIR"
    for tool in docker jq curl python3 go; do
        command -v "$tool" >/dev/null || { fail_stage failed_preflight "$tool missing"; return 1; }
    done
    rm -f "$OUT_DIR/platform-meta.json" "$OUT_DIR/contracts.json"

    export GOSUMDB="${GOSUMDB:-off}"
    echo "==> building host binaries (seminar-init, deployer, evmrunner, runreport, tracegen)"
    (cd "$SCRIPT_DIR/init" && timeout -k 5s 600s go build -o "$RUNTIME_DIR/seminar-init" . \
        && timeout -k 5s 600s go build -o "$RUNTIME_DIR/deployer" ./cmd/deployer) \
        || { fail_stage failed_preflight "seminar-init/deployer build failed"; return 1; }
    (cd "$SEMINAR_DIR" && timeout -k 5s 600s go build -o "$RUNTIME_DIR/evmrunner" ./cmd/evmrunner \
        && timeout -k 5s 300s go build -o "$RUNTIME_DIR/runreport" ./cmd/runreport \
        && timeout -k 5s 300s go build -o "$RUNTIME_DIR/tracegen" ./cmd/tracegen) \
        || { fail_stage failed_preflight "bench binaries build failed"; return 1; }

    if [ ! -f "$TRACE_DIR/bootstrap.json" ] || [ ! -f "$TRACE_DIR/probes.json" ] \
        || [ ! -f "$TRACE_DIR/trace.jsonl" ] || [ ! -f "$TRACE_DIR/warmup.jsonl" ]; then
        echo "==> generating trace in $TRACE_DIR (preset=$PRESET seed=$OWNER_SEED)"
        mkdir -p "$TRACE_DIR"
        timeout -k 5s 300s "$RUNTIME_DIR/tracegen" --preset "$PRESET" --seed "$OWNER_SEED" --out "$TRACE_DIR" \
            || { fail_stage failed_preflight "tracegen failed"; return 1; }
    fi

    echo "==> validating trace inputs against preset=$PRESET"
    if ! validate_inputs > "$OUT_DIR/input-validation.log" 2>&1; then
        cat "$OUT_DIR/input-validation.log" >&2
        fail_stage failed_preflight "input_shape_mismatch"
        return 1
    fi
    TRACE_SHA="$(jq -r .trace_sha256 "$OUT_DIR/input-validation.json")"
    WARMUP_SHA="$(jq -r .warmup_sha256 "$OUT_DIR/input-validation.json")"
    echo "    trace_sha256=$TRACE_SHA warmup_sha256=$WARMUP_SHA"

    echo "==> generating runtime keys/genesis"
    timeout -k 5s 300s "$RUNTIME_DIR/seminar-init" generate --runtime-dir "$RUNTIME_DIR" --trace-dir "$TRACE_DIR" --nodes "$NODES" \
        || { fail_stage failed_preflight "seminar-init generate failed"; return 1; }
    timeout -k 5s 60s "$RUNTIME_DIR/seminar-init" render-compose --runtime-dir "$RUNTIME_DIR" --nodes "$NODES" \
        || { fail_stage failed_preflight "render-compose failed"; return 1; }
    mkdir -p "$RUNTIME_DIR/chains"

    echo "==> allocating bench subnet (lease-serialized, overlap-checked)"
    BENCH_PREFIX="$(timeout -k 5s 180s "$RUNTIME_DIR/seminar-init" pick-subnet \
        --runtime-dir "$RUNTIME_DIR" --project "$PROJECT")" \
        || { fail_stage failed_preflight "bench subnet allocation failed"; return 1; }
    export SEMINAR_BENCH_IP_PREFIX="$BENCH_PREFIX"
    echo "    bench prefix=$BENCH_PREFIX"

    echo "==> rendering phase-1 configs (no subnet tracked yet)"
    timeout -k 5s 120s "$RUNTIME_DIR/seminar-init" render-configs --runtime-dir "$RUNTIME_DIR" \
        --profile "$PROFILE" --template-dir "$SCRIPT_DIR" --nodes "$NODES" \
        || { fail_stage failed_preflight "render phase1 failed"; return 1; }

    if [ "$NETEM_MODE" = "1" ]; then export COMPOSE_PROFILES=netem; fi

    local -a up_services=() VAL_NAMES=()
    local _i
    for _i in $(seq 1 "$NODES"); do VAL_NAMES+=("val$_i"); up_services+=("val$_i"); done
    up_services+=(obs1)
    [ "$NETEM_MODE" = "1" ] && for _i in $(seq 1 "$NODES"); do up_services+=("val${_i}-netem"); done

    echo "==> compose build (subnet-node image, subnetcreate, foundry, netem sidecars)"
    compose_bounded 1200 build > "$OUT_DIR/compose-build.log" 2>&1 \
        || { cat "$OUT_DIR/compose-build.log" >&2; fail_stage failed_preflight "compose build failed"; return 1; }

    echo "==> phase 1: starting nodes (primary network bootstrap)"
    compose_bounded 300 up -d "${up_services[@]}" > "$OUT_DIR/compose-up1.log" 2>&1 \
        || { cat "$OUT_DIR/compose-up1.log" >&2; fail_stage failed_preflight "compose up phase1 failed"; return 1; }

    local -A NODE_URL=()
    local _node _var
    for _node in "${VAL_NAMES[@]}" obs1; do
        NODE_URL["$_node"]="$(svc_port_url "$_node")" || { fail_stage failed_preflight "$_node port discovery failed"; return 1; }
        if [ "$_node" != "obs1" ]; then _var="${_node/val/VAL}_URL"; printf -v "$_var" '%s' "${NODE_URL[$_node]}"; else OBS_URL="${NODE_URL[$_node]}"; fi
    done
    echo "==> urls: ${NODE_URL[*]}"

    for _node in "${VAL_NAMES[@]}" obs1; do
        wait_healthy "${NODE_URL[$_node]}" 300 "$_node" || { fail_stage failed_preflight "$_node phase1 not healthy"; return 1; }
    done

    echo "==> creating subnet + chain + validators (subnet-create service)"
    compose_bounded 600 up subnet-create > "$OUT_DIR/subnet-create.log" 2>&1 \
        || { cat "$OUT_DIR/subnet-create.log" >&2; fail_stage failed_preflight "subnet-create failed"; return 1; }
    [ -f "$RUNTIME_DIR/subnet.json" ] || { fail_stage failed_preflight "subnet.json missing after subnet-create"; return 1; }
    SUBNET_ID="$(jq -r '.subnet_id' "$RUNTIME_DIR/subnet.json")"
    BLOCKCHAIN_ID="$(jq -r '.blockchain_id' "$RUNTIME_DIR/subnet.json")"
    echo "==> subnet=$SUBNET_ID chain=$BLOCKCHAIN_ID"

    echo "==> rendering phase-2 configs (track subnet, chain caches)"
    timeout -k 5s 120s "$RUNTIME_DIR/seminar-init" render-configs --runtime-dir "$RUNTIME_DIR" \
        --profile "$PROFILE" --template-dir "$SCRIPT_DIR" --nodes "$NODES" \
        --subnet-id "$SUBNET_ID" --chain-id "$BLOCKCHAIN_ID" \
        || { fail_stage failed_preflight "render phase2 failed"; return 1; }

    echo "==> phase 2: recreating nodes with tracked subnet"
    compose_bounded 300 up -d --force-recreate "${up_services[@]}" > "$OUT_DIR/compose-up2.log" 2>&1 \
        || { cat "$OUT_DIR/compose-up2.log" >&2; fail_stage failed_preflight "compose up phase2 failed"; return 1; }

    for _node in "${VAL_NAMES[@]}" obs1; do
        NODE_URL["$_node"]="$(svc_port_url "$_node")" || { fail_stage failed_preflight "$_node port rediscovery failed"; return 1; }
        if [ "$_node" != "obs1" ]; then _var="${_node/val/VAL}_URL"; printf -v "$_var" '%s' "${NODE_URL[$_node]}"; else OBS_URL="${NODE_URL[$_node]}"; fi
    done
    local CHAIN_RPC="${NODE_URL[val1]}/ext/bc/$BLOCKCHAIN_ID/rpc"
    echo "==> chain rpc=$CHAIN_RPC"

    wait_chain_live "$CHAIN_RPC" 300 || { fail_stage failed_preflight "chain not live on val1"; return 1; }
    wait_healthy "${NODE_URL[val1]}" 300 "val1-phase2" || { fail_stage failed_preflight "val1 phase2 not healthy"; return 1; }

    STAGE_CURRENT="failed_preflight"
    echo "==> preflight"
    for _i in $(seq 1 10); do printf -v "VAL${_i}_URL" '%s' "${NODE_URL[val${_i}]:-}"; export "VAL${_i}_URL"; done
    OBS_URL="${NODE_URL[obs1]}"; export OBS_URL
    PROFILE="$PROFILE" RUNTIME_DIR="$RUNTIME_DIR" TRACE_DIR="$TRACE_DIR" OUT_DIR="$OUT_DIR" \
    PLATFORM_META_OUT="$OUT_DIR/platform-meta.json" \
    P_RPC_URL="${NODE_URL[val1]}/ext/bc/P" RPC_URL="$CHAIN_RPC" \
    SUBNET_ID="$SUBNET_ID" BLOCKCHAIN_ID="$BLOCKCHAIN_ID" \
    EVMRUNNER_BIN="$RUNTIME_DIR/evmrunner" SEMINAR_INIT_BIN="$RUNTIME_DIR/seminar-init" \
    DEPLOYER_BIN="$RUNTIME_DIR/deployer" \
    OWNER_SEED="$OWNER_SEED" SEMINAR_PROJECT="$PROJECT" NODES="$NODES" \
    COMPOSE_FILE="$COMPOSE_FILE" \
    timeout -k 5s 900s bash "$SCRIPT_DIR/preflight.sh" > "$OUT_DIR/preflight.log" 2>&1 \
        || { cat "$OUT_DIR/preflight.log" >&2; fail_stage failed_preflight "preflight failed"; return 1; }
    cat "$OUT_DIR/preflight.log"

    # Netem shaping is setup: failures here are failed_preflight, and the
    # measured delta must already be in band before measurement starts.
    if [ "$MODE" = "rtt50" ]; then
        echo "==> netem apply-rtt50 (+25ms egress on val1..val$NODES)"
        local -a _rtt_sidecars=()
        for _i in $(seq 1 "$NODES"); do _rtt_sidecars+=("$PROJECT-val${_i}-netem"); done
        NETEM_FAULT_JSON="$OUT_DIR/netem-apply.json" \
            timeout -k 5s 300s "$NETEM" apply-rtt50 \
                "${_rtt_sidecars[@]}" \
                > "$OUT_DIR/netem-apply.stdout" 2> "$OUT_DIR/netem-apply.log" \
            || { cat "$OUT_DIR/netem-apply.log" >&2; fail_stage failed_preflight "netem apply-rtt50 failed"; return 1; }
        if ! netem_delta_check "$OUT_DIR/netem-apply.json" rtt50 > "$OUT_DIR/netem-delta-check.log" 2>&1; then
            cat "$OUT_DIR/netem-delta-check.log" >&2
            fail_stage failed_preflight "netem_rtt50_delta_out_of_band"
            return 1
        fi
        cat "$OUT_DIR/netem-apply.stdout"
    elif [ "$MODE" = "slow200" ]; then
        echo "==> netem apply-slow200 (+200ms egress on val4)"
        NETEM_FAULT_JSON="$OUT_DIR/netem-apply.json" \
            timeout -k 5s 300s "$NETEM" apply-slow200 "$PROJECT-val4-netem" "$PROJECT-val1-netem" \
                > "$OUT_DIR/netem-apply.stdout" 2> "$OUT_DIR/netem-apply.log" \
            || { cat "$OUT_DIR/netem-apply.log" >&2; fail_stage failed_preflight "netem apply-slow200 failed"; return 1; }
        if ! netem_delta_check "$OUT_DIR/netem-apply.json" slow200 > "$OUT_DIR/netem-delta-check.log" 2>&1; then
            cat "$OUT_DIR/netem-delta-check.log" >&2
            fail_stage failed_preflight "netem_slow200_delta_out_of_band"
            return 1
        fi
        cat "$OUT_DIR/netem-apply.stdout"
    fi

    STAGE_CURRENT="failed_measurement"

    # Metrics collection (background): loopback published ports; in kill
    # modes the target's port is re-resolved every cycle (Docker remaps
    # it on kill/start restart) and cleared while stopped.
    local -a collect_args=(--out "$OUT_DIR/node-metrics.csv" --chain-id "$BLOCKCHAIN_ID"
        --interval 1 --stop-file "$OUT_DIR/.collect-stop")
    for _node in "${VAL_NAMES[@]}" obs1; do
        collect_args+=(--url "$_node=${NODE_URL[$_node]}" --container "$_node=$PROJECT-$_node")
    done
    if [ "$MODE" = "kill1" ]; then
        collect_args+=(--dynamic "val4=$PROJECT-val4")
    elif [ "$MODE" = "kill2" ]; then
        collect_args+=(--dynamic "val3=$PROJECT-val3" --dynamic "val4=$PROJECT-val4")
    fi
    rm -f "$OUT_DIR/.collect-stop"
    bash "$SCRIPT_DIR/collect-metrics.sh" "${collect_args[@]}" > "$OUT_DIR/collect.log" 2>&1 &
    COLLECT_PID=$!
    echo "==> collect-metrics pid=$COLLECT_PID"

    local kill_rc=0
    if [ "$MODE" = "kill1" ]; then
        # Arm height (val4 must be at/above this after restart) + strict
        # two-node resync probe that re-resolves both published ports on
        # every probe (restart-safe without bridge-IP routing).
        local ARM_HEIGHT="" probe_py="$RUNTIME_DIR/kill1-resync-probe.py"
        ARM_HEIGHT="$(rpc_height "${NODE_URL[val4]}/ext/bc/$BLOCKCHAIN_ID/rpc" || true)"
        cat > "$probe_py" <<'PROBEPY'
import json, os, subprocess, sys, urllib.request
c4, c1, arm = sys.argv[1], sys.argv[2], int(sys.argv[3] or 0)
def port(c):
    try:
        out = subprocess.run(["docker", "port", c, "9650"], capture_output=True, text=True, timeout=5).stdout.strip().splitlines()
    except Exception:
        return None
    return out[0].rsplit(":", 1)[1] if out else None
def height(c, bid):
    p = port(c)
    if not p:
        return None
    url = "http://127.0.0.1:" + p + "/ext/bc/" + bid + "/rpc"
    req = urllib.request.Request(url, data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eth_blockNumber", "params": []}).encode(), headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=3) as r:
            return int(json.loads(r.read())["result"], 16)
    except Exception:
        return None
bid = os.environ["KILL1_CHAIN_ID"]
tol = int(os.environ.get("KILL1_CATCHUP_BLOCK_TOLERANCE", "1"))
h1 = height(c1, bid); h4 = height(c4, bid)
print("resync-probe val4=%s val1=%s arm=%s tol=%s" % (h4, h1, arm, tol), file=sys.stderr)
sys.exit(0 if (h1 is not None and h4 is not None and h4 >= arm and h4 >= h1 - tol) else 1)
PROBEPY
        echo "==> kill1-cycle in background (target val4, offset=${FAULT_OFFSET}s duration=${FAULT_DURATION}s arm_height=${ARM_HEIGHT:-unset})"
        KILL1_TARGET_ROLE=validator \
        KILL1_CHAIN_ID="$BLOCKCHAIN_ID" \
        KILL1_RPC_URL="${NODE_URL[val4]}/ext/bc/$BLOCKCHAIN_ID/rpc" \
        KILL1_PEER_RPC_URL="$CHAIN_RPC" \
        KILL1_RESYNC_PROBE_CMD="python3 $probe_py $PROJECT-val4 $PROJECT-val1 ${ARM_HEIGHT:-0}" \
        KILL1_CATCHUP_BLOCK_TOLERANCE="${KILL1_CATCHUP_BLOCK_TOLERANCE:-1}" \
        KILL1_RESYNC_TIMEOUT_SEC="${KILL1_RESYNC_TIMEOUT_SEC:-600}" \
        KILL1_TRACE_START_TIMEOUT_SEC="$((MEASURE_TIMEOUT_SEC + 120))" \
            "$NETEM" kill1-cycle "$PROJECT-val4" "$PROJECT-val1" "$OUT_DIR/trace-start.json" \
                "$FAULT_OFFSET" "$FAULT_DURATION" "$OUT_DIR/fault.json" \
                > "$OUT_DIR/kill1.log" 2>&1 &
        KILL_PID=$!
        echo "    kill1 pid=$KILL_PID"
    elif [ "$MODE" = "kill2" ]; then
        # kill2: SIGKILL val3+val4, restart only val3. The shared helper
        # (scripts/netem.sh) binds full container IDs, requires a numeric
        # KILL2_HEIGHT_AT_STOP from the before_stop phase (refuses to kill
        # otherwise), and in resync requires strict height increase plus
        # catch-up to val1 within one block. No outage outcome is forced:
        # snow32 may keep finalizing with 2/4 — runreport records that
        # neutrally (outage_stall_observed is evidence, not a gate here).
        local probe_py="$SCRIPT_DIR/kill2-resync-probe.py"
        [ -f "$probe_py" ] || { echo "run.sh: kill2 probe $probe_py missing" >&2; return 1; }
        local kill2_probe_cmd=""
        printf -v kill2_probe_cmd 'python3 %q %q' "$probe_py" "$BLOCKCHAIN_ID"
        echo "==> kill2-cycle in background (targets val3,val4 restart val3 only, offset=${FAULT_OFFSET}s duration=${FAULT_DURATION}s)"
        KILL_LOG="kill2.log"
        KILL1_TARGET_ROLE=validator \
        KILL2_CHAIN_ID="$BLOCKCHAIN_ID" \
        KILL2_RESYNC_PROBE_CMD="$kill2_probe_cmd" \
        KILL2_CATCHUP_BLOCK_TOLERANCE="${KILL2_CATCHUP_BLOCK_TOLERANCE:-1}" \
        KILL2_RESYNC_TIMEOUT_SEC="${KILL2_RESYNC_TIMEOUT_SEC:-600}" \
        KILL2_TRACE_START_TIMEOUT_SEC="$((MEASURE_TIMEOUT_SEC + 120))" \
            "$NETEM" kill2-cycle "$PROJECT-val3" "$PROJECT-val4" "$PROJECT-val1" "$OUT_DIR/trace-start.json" \
                "$FAULT_OFFSET" "$FAULT_DURATION" "$OUT_DIR/fault.json" \
                --target1-id val3 --target2-id val4 --project "$PROJECT" \
                > "$OUT_DIR/kill2.log" 2>&1 &
        KILL_PID=$!
        echo "    kill2 pid=$KILL_PID"
    fi

    echo "==> evmrunner replay (--skip-bootstrap)"
    local REGISTRY WMS
    REGISTRY="$(jq -r .registry "$OUT_DIR/contracts.json")"
    WMS="$(jq -r .wms "$OUT_DIR/contracts.json")"
    MEASURE_RC=0
    timeout -k 5s "${MEASURE_TIMEOUT_SEC}s" "$RUNTIME_DIR/evmrunner" \
        --rpc "$CHAIN_RPC" --chain-id 99999 \
        --registry "$REGISTRY" --wms "$WMS" \
        --owner-seed "$OWNER_SEED" --gas-policy auto \
        --trace-dir "$TRACE_DIR" --out-dir "$OUT_DIR" \
        --skip-bootstrap --submit-timeout 60s --drain-timeout "${DRAIN_TIMEOUT:-180s}" \
        > "$OUT_DIR/evmrunner.log" 2>&1 || MEASURE_RC=$?
    echo "==> evmrunner rc=$MEASURE_RC"
    [ "$MEASURE_RC" != "0" ] && cat "$OUT_DIR/evmrunner.log" >&2

    if [ -n "$KILL_PID" ]; then
        if [ "$MODE" = "kill2" ] && [ "$MEASURE_RC" != "0" ] && [ ! -f "$OUT_DIR/trace-start.json" ]; then
            # Replay failed before the trace-start marker: the helper is
            # still parked on its marker deadline (MEASURE_TIMEOUT+120s)
            # and fault injection is marker-gated, so nothing has been
            # killed. Cancel + reap it promptly instead of waiting out
            # that deadline; keep its log, fabricate no fault.json.
            echo "run.sh: replay failed before trace-start marker; cancelling kill2 helper pid=$KILL_PID"
            cancel_kill_helper "$KILL_PID"
            KILL_PID=""
            kill_rc=1
            echo "==> kill2-cycle cancelled rc=$kill_rc"
            cat "$OUT_DIR/$KILL_LOG" >&2 || true
        else
        wait "$KILL_PID" || kill_rc=$?
        KILL_PID=""
        echo "==> $MODE-cycle rc=$kill_rc"
        cat "$OUT_DIR/$KILL_LOG" >&2 || true
        [ -f "$OUT_DIR/fault.json" ] && cat "$OUT_DIR/fault.json"
        if [ "$MODE" = "kill2" ] && [ "$kill_rc" = "0" ]; then
            # Restart-safe postconditions (helper already proved resync):
            # val3 running, val4 still stopped before teardown.
            _v3run="$(timeout -k 5s 15s docker inspect -f '{{.State.Running}}' "$PROJECT-val3" 2>/dev/null || true)"
            _v4run="$(timeout -k 5s 15s docker inspect -f '{{.State.Running}}' "$PROJECT-val4" 2>/dev/null || true)"
            _kd="$(jq -r '.kept_down_confirmed // false' "$OUT_DIR/fault.json" 2>/dev/null || echo false)"
            if [ "$_v3run" != "true" ] || [ "$_v4run" != "false" ] || [ "$_kd" != "true" ]; then
                echo "run.sh: kill2 postcondition failed val3_running=$_v3run val4_running=$_v4run kept_down_confirmed=$_kd" >&2
                kill_rc=1
            fi
        fi
        if [ "$kill_rc" != "0" ]; then
            {
                echo "=== inspect val4:"
                timeout -k 5s 15s docker inspect -f 'status={{.State.Status}} running={{.State.Running}} pid={{.State.Pid}} exit={{.State.ExitCode}} started={{.State.StartedAt}} finished={{.State.FinishedAt}} error={{.State.Error}}' "$PROJECT-val4" 2>&1 || true
                echo "=== port val4:"
                timeout -k 5s 15s docker port "$PROJECT-val4" 9650 2>&1 || true
                echo "=== top val4:"
                timeout -k 5s 15s docker top "$PROJECT-val4" 2>&1 || true
                echo "=== logs val4 (tail 120):"
                timeout -k 5s 30s docker logs --tail 120 "$PROJECT-val4" 2>&1 || true
            } > "$OUT_DIR/val4-diagnostics.log" 2>&1 || true
            echo "==> val4 diagnostics tail:"
            tail -40 "$OUT_DIR/val4-diagnostics.log" >&2 || true
        fi
        fi
    fi

    # Fill overlap_tx_count from raw-events (runreport recomputes it
    # authoritatively; the record carries the same number for evidence).
    if [ -f "$OUT_DIR/fault.json" ] && [ -f "$OUT_DIR/raw-events.jsonl" ]; then
        local fstop fstart overlap tmpf
        fstop="$(jq -r '.actual_stop_ts_ms // empty' "$OUT_DIR/fault.json")"
        fstart="$(jq -r '.actual_start_ts_ms // empty' "$OUT_DIR/fault.json")"
        if [ -n "$fstop" ] && [ -n "$fstart" ]; then
            overlap="$(jq -s --argjson s "$fstop" --argjson e "$fstart" \
                '[.[] | select(.phase == "timed" and .submit_ts_ms >= $s and .submit_ts_ms <= $e)] | length' \
                "$OUT_DIR/raw-events.jsonl")"
            tmpf="$OUT_DIR/fault.json.tmp"
            jq --argjson ov "$overlap" '.overlap_tx_count = $ov' "$OUT_DIR/fault.json" > "$tmpf" \
                && mv "$tmpf" "$OUT_DIR/fault.json"
            echo "==> fault overlap_tx_count=$overlap"
        fi
    fi

    # Stop collector and propagate its exit code (F11).
    touch "$OUT_DIR/.collect-stop"
    if [ -n "$COLLECT_PID" ]; then
        local waited=0
        while kill -0 "$COLLECT_PID" 2>/dev/null && [ "$waited" -lt 15 ]; do
            sleep 1; waited=$((waited + 1))
        done
        kill "$COLLECT_PID" 2>/dev/null || true
        wait "$COLLECT_PID" 2>/dev/null || COLLECT_RC=$?
        COLLECT_PID=""
    fi
    echo "==> collect-metrics rc=$COLLECT_RC"
    [ -s "$OUT_DIR/collect.log" ] && cat "$OUT_DIR/collect.log" >&2

    # Kill1 window evidence gate: obs1 must have ≥1 sample strictly inside
    # [actual_stop, actual_start] (parallel 1s sampling makes this robust);
    # its health VALUE is profile-dependent evidence, not a pass/fail here.
    if [ "$MODE" = "kill1" ] && [ -f "$OUT_DIR/fault.json" ]; then
        if ! python3 - "$OUT_DIR/node-metrics.csv" "$OUT_DIR/fault.json" <<'PYEOF'
import csv, json, sys
rows = list(csv.DictReader(open(sys.argv[1])))
fault = json.load(open(sys.argv[2]))
stop, start = fault["actual_stop_ts_ms"], fault["actual_start_ts_ms"]
hits = [r for r in rows if r["node_id"] == "obs1" and r["ts_ms"] and stop <= int(r["ts_ms"]) <= start]
assert hits, "no obs1 sample inside stop..start window"
print("obs1 window samples: %d (health=%s pct=%s)" % (len(hits), hits[0]["health_ok"], hits[0]["connected_weight_pct"]))
PYEOF
        then
            MEASURE_RC=1
            echo "run.sh: obs1 window evidence missing" >&2
        fi
    fi

    # Netem restore: clear exactly the shaped nodes, same RTT pair, restore
    # must return to baseline (measurement-stage failure if not).
    if [ "$MODE" = "rtt50" ] || [ "$MODE" = "slow200" ]; then
        local restore_ok=1 after_ms=""
        if [ "$MODE" = "rtt50" ]; then
            echo "==> netem clear (all shaped: val1..val$NODES)"
            local -a _clear_sidecars=()
            for _i in $(seq 1 "$NODES"); do _clear_sidecars+=("$PROJECT-val${_i}-netem"); done
            NETEM_FAULT_JSON="$OUT_DIR/netem-clear.json" \
                timeout -k 5s 300s "$NETEM" clear \
                    "${_clear_sidecars[@]}" \
                    > "$OUT_DIR/netem-clear.stdout" 2> "$OUT_DIR/netem-clear.log" || restore_ok=0
        else
            echo "==> netem clear (only shaped val4; pair val1->val4 measured separately)"
            timeout -k 5s 300s "$NETEM" clear "$PROJECT-val4-netem" \
                > "$OUT_DIR/netem-clear.stdout" 2> "$OUT_DIR/netem-clear.log" || restore_ok=0
            if [ "$restore_ok" = "1" ]; then
                after_ms="$(ping_avg_remote "$PROJECT-val1-netem" "$PROJECT-val4-netem" || true)"
                [ -n "$after_ms" ] || restore_ok=0
            fi
        fi
        if [ "$restore_ok" = "1" ] && [ -f "$OUT_DIR/netem-apply.json" ]; then
            if [ "$MODE" = "rtt50" ]; then
                python3 - "$OUT_DIR/netem-apply.json" "$OUT_DIR/netem-clear.json" <<'PYEOF' || restore_ok=0
import json, sys
apply_d = json.load(open(sys.argv[1])); clear_d = json.load(open(sys.argv[2]))
assert clear_d.get("error") is None, f"clear error {clear_d.get('error')!r}"
assert clear_d.get("netem_rtt_after_ms") is not None, "clear produced no after RTT"
merged = dict(apply_d)
merged["netem_rtt_after_ms"] = clear_d["netem_rtt_after_ms"]
json.dump(merged, open(sys.argv[1], "w"), indent=2)
PYEOF
            else
                NETEM_AFTER_MS="$after_ms" python3 - "$OUT_DIR/netem-apply.json" <<'PYEOF' || restore_ok=0
import json, os, sys
d = json.load(open(sys.argv[1]))
d["netem_rtt_after_ms"] = int(os.environ["NETEM_AFTER_MS"])
json.dump(d, open(sys.argv[1], "w"), indent=2)
PYEOF
            fi
        fi
        if [ "$restore_ok" = "1" ]; then
            python3 - "$OUT_DIR/netem-apply.json" > "$OUT_DIR/netem-restore-check.log" 2>&1 <<'PYEOF' || restore_ok=0
import json, sys
d = json.load(open(sys.argv[1]))
before, after, err = d.get("netem_rtt_before_ms"), d.get("netem_rtt_after_ms"), d.get("error")
assert err is None, f"netem error {err!r}"
assert before is not None and after is not None, f"missing before/after RTT before={before!r} after={after!r}"
assert abs(after - before) <= 15, f"RTT did not return to baseline: before={before} after={after}"
print(f"RTT restored: before={before} after={after}")
PYEOF
        fi
        if [ -f "$OUT_DIR/netem-apply.json" ]; then
            jq '{
                    fault_type: .fault_type,
                    target_node: (if .fault_type == "slow200" then (.netem_sidecars[0] // "") else "" end),
                    target_role: "validator",
                    signal_ts_ms: 0,
                    netem_rtt_before_ms: .netem_rtt_before_ms,
                    netem_rtt_during_ms: .netem_rtt_during_ms,
                    netem_rtt_after_ms: .netem_rtt_after_ms,
                    netem_sidecars: .netem_sidecars
                }' "$OUT_DIR/netem-apply.json" > "$OUT_DIR/fault.json" || true
        fi
        if [ "$restore_ok" != "1" ]; then
            cat "$OUT_DIR/netem-clear.log" "$OUT_DIR/netem-restore-check.log" 2>/dev/null || true
            fail_stage failed_measurement "netem_rtt_not_restored"
            return 1
        fi
        [ -f "$OUT_DIR/fault.json" ] && cat "$OUT_DIR/fault.json"
    fi

    if [ "$MEASURE_RC" != "0" ]; then
        fail_stage failed_measurement "evmrunner replay rc=$MEASURE_RC"
        return 1
    fi
    if [ "$COLLECT_RC" != "0" ]; then
        fail_stage failed_measurement "collect-metrics rc=$COLLECT_RC"
        return 1
    fi
    if [ "$MODE" = "kill1" ] && [ "$kill_rc" != "0" ]; then
        fail_stage failed_measurement "kill1-cycle rc=$kill_rc"
        return 1
    fi
    if [ "$MODE" = "kill2" ] && [ "$kill_rc" != "0" ]; then
        fail_stage failed_measurement "kill2-cycle rc=$kill_rc"
        return 1
    fi
    if [ ! -f "$OUT_DIR/raw-events.jsonl" ]; then
        fail_stage failed_measurement "raw-events.jsonl missing"
        return 1
    fi

    STAGE_CURRENT="ok"
    finalize ok "measurement complete"
    local fin_rc=$?
    if [ "$fin_rc" != "0" ]; then
        echo "run.sh: finalize/runreport failed rc=$fin_rc" >&2
        return 1
    fi
    if [ -f "$OUT_DIR/run-summary.json" ]; then
        echo "==> run summary:"; cat "$OUT_DIR/run-summary.json"
    fi
    if [ "$MODE" = "kill2" ]; then
        # Terminal kill2 gate, after the final report: require genuine
        # valid output with positive, consistent post-recovery applied
        # counts. outage_stall_observed is measured evidence and is NOT
        # gated on. Manifest stage stays as written; callers map
        # ok+invalid to failed measurement via this nonzero exit.
        local _post_ok
        _post_ok="$(jq -r 'if (.valid == true) and (.post_recovery_applied == .window_breakdown.post.applied) and (.post_recovery_applied > 0) then "yes" else "no" end' "$OUT_DIR/run-summary.json" 2>/dev/null || echo no)"
        if [ "$_post_ok" != "yes" ]; then
            echo "run.sh: kill2 post-recovery gate failed (see run-summary.json)" >&2
            return 1
        fi
    fi
    return 0
}

inner_main
exit $?
