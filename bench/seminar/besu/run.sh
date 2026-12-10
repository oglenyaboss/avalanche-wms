#!/usr/bin/env bash
# Single signed-trace run on an isolated Besu QBFT cluster (4|7|10 validators).
# usage: run.sh <baseline|rtt50|slow200|kill1|kill2> <trace_dir> <out_dir>
#              [--preset full|smoke|mech90] [--nodes 4|7|10]
#              [--fault-offset-sec N] [--fault-duration-sec N] [--repeat N]
# env: SEMINAR_PROJECT (default besu-<mode>), SEMINAR_SEED (20261209),
#      SEMINAR_CHAIN_ID (31337)
#
# Flow (all Docker work under one scripts/docker-lease.sh acquisition):
#   gen-network -> compose up -> preflight (--bootstrap-and-probe once)
#   -> apply netem fault (rtt50/slow200) or arm kill1/kill2-cycle (kill modes,
#      no netem sidecars) -> collect-metrics + evmrunner --skip-bootstrap
#   -> clear netem / wait kill1 -> bounded teardown (down -v, verify-clean)
#   -> finalize manifest.json -> cmd/runreport (run-summary.json, AFTER
#      teardown, per #118 contract).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEMINAR_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LEASE_SH="$SEMINAR_DIR/scripts/docker-lease.sh"
NETEM_SH="$SEMINAR_DIR/scripts/netem.sh"
COMPOSE_FILE="$SCRIPT_DIR/compose.yaml"
SEED="${SEMINAR_SEED:-20261209}"
CHAIN_ID_ENV="${SEMINAR_CHAIN_ID:-31337}"

abs_path() { python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$1"; }

# --- argument parsing -----------------------------------------------------------
MODE=""; TRACE_DIR_ARG=""; OUT_DIR_ARG=""
PRESET="full"; FAULT_OFFSET=""; FAULT_DURATION=""; REPEAT=""; REPEAT_SET=0; NODES=4
POSITIONAL=()
usage_err() { echo "run.sh: $*" >&2; echo "usage: run.sh <baseline|rtt50|slow200|kill1|kill2> <trace_dir> <out_dir> [--preset full|smoke|mech90] [--nodes 4|7|10] [--fault-offset-sec N] [--fault-duration-sec N] [--repeat N]" >&2; exit 2; }
while [ "$#" -gt 0 ]; do
    case "$1" in
        --preset|--fault-offset-sec|--fault-duration-sec|--repeat|--nodes)
            [ "$#" -ge 2 ] || usage_err "flag $1 requires a value"
            case "$1" in
                --preset) PRESET="$2" ;;
                --fault-offset-sec) FAULT_OFFSET="$2" ;;
                --fault-duration-sec) FAULT_DURATION="$2" ;;
                --repeat) REPEAT="$2"; REPEAT_SET=1 ;;
                --nodes) NODES="$2" ;;
            esac
            shift 2 ;;
        --preset=*) PRESET="${1#--preset=}"; shift ;;
        --fault-offset-sec=*) FAULT_OFFSET="${1#--fault-offset-sec=}"; shift ;;
        --fault-duration-sec=*) FAULT_DURATION="${1#--fault-duration-sec=}"; shift ;;
        --repeat=*) REPEAT="${1#--repeat=}"; REPEAT_SET=1; shift ;;
        --nodes=*) NODES="${1#--nodes=}"; shift ;;
        -h|--help) echo "usage: run.sh <baseline|rtt50|slow200|kill1|kill2> <trace_dir> <out_dir> [--preset full|smoke|mech90] [--nodes 4|7|10] [--fault-offset-sec N] [--fault-duration-sec N] [--repeat N]" >&2; exit 2 ;;
        --*) echo "run.sh: unknown flag $1" >&2; exit 2 ;;
        *) POSITIONAL+=("$1"); shift ;;
    esac
done
if [ "${#POSITIONAL[@]}" -ne 3 ]; then
    echo "usage: run.sh <baseline|rtt50|slow200|kill1|kill2> <trace_dir> <out_dir> [--preset full|smoke|mech90] [--nodes 4|7|10] [--fault-offset-sec N] [--fault-duration-sec N]" >&2
    exit 2
fi
MODE="${POSITIONAL[0]}"; TRACE_DIR_ARG="${POSITIONAL[1]}"; OUT_DIR_ARG="${POSITIONAL[2]}"
case "$MODE" in baseline|rtt50|slow200|kill1|kill2) ;; *) echo "run.sh: unknown mode $MODE" >&2; exit 2 ;; esac
case "$PRESET" in full|smoke|mech90) ;; *) usage_err "unknown preset $PRESET" ;; esac
case "$NODES" in 4|7|10) ;; *) usage_err "--nodes must be 4|7|10, got $NODES" ;; esac
if [ "$MODE" = "kill2" ] && [ "$NODES" != "4" ]; then
    usage_err "kill2 requires --nodes 4, got $NODES"
fi
for _v in "$FAULT_OFFSET" "$FAULT_DURATION"; do
    [ -z "$_v" ] || case "$_v" in *[!0-9]*) usage_err "fault offset/duration must be non-negative integers" ;; esac
done
if [ "$REPEAT_SET" = "1" ]; then
    case "$REPEAT" in ''|*[!0-9]*|0) usage_err "--repeat must be a positive integer" ;; esac
fi
# Repeat identity: explicit --repeat wins; otherwise derive from a trailing
# rep-N out_dir component (run-all.sh cell layout); disagreement is an error.
OUT_BASE="$(basename "${OUT_DIR_ARG%/}")"
REP_FROM_DIR=""
case "$OUT_BASE" in rep-[0-9]*) REP_FROM_DIR="${OUT_BASE#rep-}" ;; esac
if [ "$REPEAT_SET" = "1" ] && [ -n "$REP_FROM_DIR" ] && [ "$REPEAT" != "$REP_FROM_DIR" ]; then
    usage_err "--repeat=$REPEAT disagrees with out_dir rep-$REP_FROM_DIR"
fi
if [ -n "$REP_FROM_DIR" ]; then REPEAT="$REP_FROM_DIR"; REPEAT_SET=1; fi
[ "$REPEAT_SET" = "1" ] || REPEAT=1
if [ "$MODE" = "kill1" ] || [ "$MODE" = "kill2" ]; then
    case "$PRESET" in
        smoke) _def_off=6; _def_dur=6 ;;
        mech90) _def_off=30; _def_dur=30 ;;
        *) _def_off=60; _def_dur=60 ;;
    esac
    [ -n "$FAULT_OFFSET" ] || FAULT_OFFSET="$_def_off"
    [ -n "$FAULT_DURATION" ] || FAULT_DURATION="$_def_dur"
fi

# --- docker lease (once, outermost) ----------------------------------------------
PROJECT_RAW="${SEMINAR_PROJECT:-besu-$MODE}"
PROJECT="$(printf '%s' "$PROJECT_RAW" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]/-/g; s/^-*//; s/-*$//')"
[ -n "$PROJECT" ] || PROJECT="besu-$MODE"
export SEMINAR_PROJECT="$PROJECT"
TRACE_DIR="$(abs_path "$TRACE_DIR_ARG")"
OUT_DIR="$(abs_path "$OUT_DIR_ARG")"
RUNTIME_DIR="$(abs_path "$SEMINAR_DIR/.runtime/$PROJECT")"

ancestor_is_lease() {
    # Explicit contract only: an ancestor whose argv is exactly a
    # docker-lease.sh `run` invocation (the lease shell retains that cmdline
    # while holding flock), never an incidental mention in other arguments.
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
        bash "$SCRIPT_DIR/run.sh" "$MODE" "$TRACE_DIR" "$OUT_DIR" \
        --preset "$PRESET" --nodes "$NODES" --repeat "$REPEAT" "${REEXEC_EXTRA[@]+"${REEXEC_EXTRA[@]}"}"
fi
export SEMINAR_DOCKER_LEASE_HELD=1

log() { echo "run.sh[$MODE]: $*"; }
mkdir -p "$OUT_DIR" "$RUNTIME_DIR"

# Fresh attempt isolation: archive any stale attempt evidence (preserved under
# attempts/attempt-N, never deleted) so no marker/metrics/raw file from a
# previous attempt in a reused out_dir can be consumed by this attempt.
archive_stale_evidence() {
    local stale="" f n=1 dest
    for f in trace-start.json raw-events.jsonl run-summary.json manifest.json \
        node-metrics.csv proposers.csv fault.json fault-record.json \
        protocol.json platform_meta.json netem.json probe-result.json; do
        [ -e "$OUT_DIR/$f" ] && stale="$stale $f"
    done
    [ -d "$OUT_DIR/probe" ] && stale="$stale probe"
    [ -d "$OUT_DIR/logs" ] && stale="$stale __logs__"
    [ -n "$stale" ] || return 0
    while [ -e "$OUT_DIR/attempts/attempt-$n" ]; do n=$((n + 1)); done
    dest="$OUT_DIR/attempts/attempt-$n"; mkdir -p "$dest"
    for f in $stale; do
        if [ "$f" = "__logs__" ]; then mv "$OUT_DIR/logs" "$dest/logs" 2>/dev/null || true
        else mv "$OUT_DIR/$f" "$dest/" 2>/dev/null || true; fi
    done
    log "archived stale evidence:$stale -> attempts/attempt-$n"
}
archive_stale_evidence

# --- state -------------------------------------------------------------------------
STAGE_STATUS="ok"; STAGE_REASON=""
PREFLIGHT_OK=0; MEASURE_OK=1; TEARDOWN_OK=0
CLUSTER_UP=0; COLLECTOR_PID=""; KILL1_PID=""; KILL2_PID=""
NETEM_APPLIED=0; NETEM_JSON="$OUT_DIR/netem.json"
EVM_TIMEOUT_SEC="${SEMINAR_EVM_TIMEOUT_SEC:-900}"
FOREGROUND_PID=""
PLATFORM_META_SRC="$OUT_DIR/platform_meta.json"

fail_stage() { # fail_stage <stage> <reason>
    if [ "$STAGE_STATUS" = "ok" ]; then STAGE_STATUS="$1"; fi
    [ -n "$STAGE_REASON" ] || STAGE_REASON="$2"
    log "stage=$1 reason=$2"
}

parse_warmup_reason() { # parse_warmup_reason <evmrunner.log>
    # Extracts only allowlisted safe fields (operation/cause identifiers
    # and numeric rpc/reject codes) from the first warmup diagnostic
    # line; fields are charset-validated (identifiers [a-z_]+, codes
    # digits) so nothing else in the log can reach the manifest reason.
    local line op cause rr rpc out=""
    line="$(grep -m 1 'warmup seq=' "$1" 2>/dev/null || true)"
    [ -n "$line" ] || return 0
    op="$(printf '%s' "$line" | grep -oE 'operation=[a-z_]+' | head -n 1 | cut -d= -f2 || true)"
    cause="$(printf '%s' "$line" | grep -oE 'cause=[a-z_]+' | head -n 1 | cut -d= -f2 || true)"
    rpc="$(printf '%s' "$line" | grep -oE 'rpc_code=-?[0-9]+' | head -n 1 | cut -d= -f2 || true)"
    rr="$(printf '%s' "$line" | grep -oE 'reject_reason=[0-9]+' | head -n 1 | cut -d= -f2 || true)"
    [ -n "$op" ] && out="$out operation=$op"
    [ -n "$cause" ] && out="$out cause=$cause"
    [ -n "$rpc" ] && out="$out rpc_code=$rpc"
    [ -n "$rr" ] && out="$out reject_reason=$rr"
    printf '%s' "$out"
}

compose() {
    local f="$RUNTIME_DIR/compose.generated.yaml"
    [ -f "$f" ] || f="$COMPOSE_FILE"
    docker compose --project-directory "$SCRIPT_DIR" -p "$PROJECT" -f "$f" "$@"
}

compose_file() {
    local f="$RUNTIME_DIR/compose.generated.yaml"
    if [ -f "$f" ]; then printf '%s' "$f"; else printf '%s' "$COMPOSE_FILE"; fi
}

rpc_result() { # rpc_result <url> <method> <params>
    local url="$1" method="$2" params="$3" resp
    resp="$(curl -s --max-time 5 -X POST -H 'Content-Type: application/json' \
        --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}" "$url" 2>/dev/null)" || return 1
    [ -n "$resp" ] || return 1
    printf '%s' "$resp" | jq -e '.result' >/dev/null 2>&1 || return 1
    printf '%s' "$resp" | jq -c '.result'
}

validator_rpc() { # validator_rpc <valN> -> http://127.0.0.1:<port> or empty
    local port
    port="$(compose port "$1" 8545 2>/dev/null | head -n 1 | sed 's/.*://')"
    [ -n "$port" ] && printf 'http://127.0.0.1:%s' "$port"
}

stop_pid_bounded() { # stop_pid_bounded <pid> <grace_sec>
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

teardown() {
    stop_collector
    local ok=1
    if ! timeout 180 docker compose --project-directory "$SCRIPT_DIR" -p "$PROJECT" -f "$(compose_file)" --profile netem down -v --timeout 30 >"$OUT_DIR/teardown.log" 2>&1; then
        ok=0; log "compose down failed (see teardown.log)"
    fi
    CLUSTER_UP=0
    if ! "$LEASE_SH" verify-clean "$PROJECT" >>"$OUT_DIR/teardown.log" 2>&1; then
        ok=0; log "verify-clean failed (see teardown.log)"
    fi
    TEARDOWN_OK="$ok"
    [ "$ok" = "1" ] || fail_stage "failed_teardown" "teardown_or_verify_clean_failed"
}

merge_platform_meta() { # merge_platform_meta <key> <value> [key value...]
    python3 - "$PLATFORM_META_SRC" "$@" <<'PY'
import json, os, sys
path = sys.argv[1]
meta = {}
if os.path.isfile(path):
    try:
        meta = {str(k): str(v) for k, v in json.load(open(path)).items()}
    except Exception:
        meta = {}
args = sys.argv[2:]
for i in range(0, len(args) - 1, 2):
    meta[args[i]] = str(args[i + 1])
d = os.path.dirname(path)
if d:
    os.makedirs(d, exist_ok=True)
with open(path, "w") as f:
    json.dump(meta, f, indent=2); f.write("\n")
PY
}

capture_jvm_heap() {
    mkdir -p "$OUT_DIR/logs"
    local logf="$OUT_DIR/logs/val1-jvm-flags.log" cont="${PROJECT}-val1"
    local opts="" heap_bytes="" heap_mb=""
    : >"$logf"
    opts="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$cont" 2>/dev/null | sed -n 's/^JAVA_OPTS=//p' | head -n 1)"
    if [ -z "$opts" ]; then
        printf 'container=%s\nJAVA_OPTS=<none observed>\n' "$cont" >"$logf"
        log "jvm heap probe: no JAVA_OPTS observed on container; refusing to invent heap options"
        return 1
    fi
    merge_platform_meta jvm_opts "$opts"
    {
        echo "container=$cont"
        echo "JAVA_OPTS=$opts"
        echo "--- /proc/1/cmdline ---"
        timeout 20 docker exec "$cont" sh -c 'tr "\0" " " < /proc/1/cmdline; echo' 2>&1 || true
        echo "--- jcmd 1 VM.flags (live JVM) ---"
        timeout 20 docker exec "$cont" jcmd 1 VM.flags 2>&1 || true
        echo "--- java JAVA_OPTS -XX:+PrintFlagsFinal -version ---"
        timeout 30 docker exec "$cont" sh -c "exec java $opts -XX:+PrintFlagsFinal -version" 2>&1 || true
    } >>"$logf" 2>&1 || true
    heap_bytes="$(python3 - "$logf" <<'PY'
import re, sys
text = open(sys.argv[1], errors="replace").read()
for m in re.finditer(r'MaxHeapSize\s*(?::=|=)\s*([0-9]+)', text):
    print(m.group(1)); break
PY
)"
    if [ -z "$heap_bytes" ]; then
        log "jvm heap probe: no MaxHeapSize found in $logf"
        return 1
    fi
    heap_mb="$(awk -v b="$heap_bytes" 'BEGIN { if (b % 1048576 == 0) printf "%d", b/1048576; else printf "%g", b/1048576 }')"
    merge_platform_meta jvm_max_heap_mb "$heap_mb"
    if [ "$heap_bytes" -gt 805306368 ]; then
        log "jvm heap probe: MaxHeapSize $heap_bytes bytes exceeds 768MiB cap"
        return 1
    fi
    log "jvm heap probe: MaxHeapSize=$heap_bytes bytes (${heap_mb} MiB) opts=$opts"
    return 0
}

launch_collector() {
    local containers_str="" node_ids_str="" dyn3="" dyn4="" dyn_list="" _i
    for _i in $(seq 1 "$NODES"); do
        containers_str="${containers_str} ${PROJECT}-val${_i}"
        node_ids_str="${node_ids_str} val${_i}"
    done
    containers_str="${containers_str# }"; node_ids_str="${node_ids_str# }"
    if [ "$MODE" = "kill1" ]; then dyn4="${PROJECT}-val4"; fi
    if [ "$MODE" = "kill2" ]; then dyn3="${PROJECT}-val3"; dyn4="${PROJECT}-val4"; fi
    [ -n "$dyn3" ] && dyn_list="$dyn_list $dyn3"
    [ -n "$dyn4" ] && dyn_list="$dyn_list $dyn4"
    dyn_list="${dyn_list# }"
    COLLECT_CONTAINERS="$containers_str" COLLECT_NODE_IDS="$node_ids_str" \
    COLLECT_DYNAMIC_CONTAINER_3="$dyn3" COLLECT_DYNAMIC_CONTAINER_4="$dyn4" COLLECT_DYNAMIC_CONTAINERS="$dyn_list" \
    COLLECT_INTERVAL_SEC="${COLLECT_INTERVAL_SEC:-2}" \
        bash "$SCRIPT_DIR/collect-metrics.sh" "$OUT_DIR/node-metrics.csv" "$OUT_DIR/proposers.csv" \
            "${RPCS[@]}" >"$OUT_DIR/collect-metrics.log" 2>&1 &
    COLLECTOR_PID=$!
}

save_validator_logs() {
    mkdir -p "$OUT_DIR/logs"
    [ "${CLUSTER_UP:-1}" = "1" ] || return 0
    local i cont
    for ((i = 1; i <= NODES; i++)); do
        cont="${PROJECT}-val${i}"
        timeout 30 docker logs --tail=250 "$cont" >"$OUT_DIR/logs/val${i}.log" 2>&1 || true
        [ -s "$OUT_DIR/logs/val${i}.log" ] || printf '# no docker logs captured for %s\n' "$cont" >"$OUT_DIR/logs/val${i}.log"
        if ! grep -Ei 'qbft|round|proposer|block' "$OUT_DIR/logs/val${i}.log" >"$OUT_DIR/logs/val${i}-qbft.log" 2>/dev/null; then
            printf '# no lines matching qbft|round|proposer|block in docker logs --tail=250 for %s\n' "$cont" >"$OUT_DIR/logs/val${i}-qbft.log"
        fi
        [ -s "$OUT_DIR/logs/val${i}-qbft.log" ] || printf '# empty qbft excerpt for %s\n' "$cont" >"$OUT_DIR/logs/val${i}-qbft.log"
    done
}

netem_sidecars() {
    local i
    for ((i = 1; i <= NODES; i++)); do
        printf '%s\n' "${PROJECT}-val${i}-netem"
    done
}

write_kill1_probe() { # write_kill1_probe <path>
    cat >"$1" <<'PROBEPY'
import json, os, subprocess, sys, urllib.request
c4, c1, arm = sys.argv[1], sys.argv[2], int(sys.argv[3])
def port(c):
    try:
        out = subprocess.run(["docker", "port", c, "8545"], capture_output=True, text=True, timeout=5).stdout.strip().splitlines()
    except Exception:
        return None
    return out[0].rsplit(":", 1)[1] if out else None
def height(c):
    p = port(c)
    if not p:
        return None
    req = urllib.request.Request("http://127.0.0.1:" + p, data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eth_blockNumber", "params": []}).encode(), headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=3) as r:
            return int(json.loads(r.read())["result"], 16)
    except Exception:
        return None
tol = int(os.environ.get("KILL1_CATCHUP_BLOCK_TOLERANCE", "1"))
h1 = height(c1); h4 = height(c4)
print("resync-probe val4=%s val1=%s arm=%s tol=%s" % (h4, h1, arm, tol), file=sys.stderr)
sys.exit(0 if (h1 is not None and h4 is not None and h4 >= arm and h4 >= h1 - tol) else 1)
PROBEPY
}

write_kill2_probe() { # write_kill2_probe <path>; two-phase shared-helper contract:
    # KILL2_PROBE_PHASE=before_stop|resync, ends resolved via the exported
    # KILL2_TARGET_CONTAINER_ID / KILL2_PEER_CONTAINER_ID; stdout is exactly
    # one decimal target height on success and nothing on failure.
    cat >"$1" <<'PROBEPY'
import json, os, subprocess, sys, urllib.request
def port_of(candidates):
    for c in candidates:
        if not c:
            continue
        try:
            out = subprocess.run(["docker", "port", c, "8545"], capture_output=True, text=True, timeout=5).stdout.strip().splitlines()
        except Exception:
            continue
        if out:
            return out[0].rsplit(":", 1)[1]
    return None
def height(candidates):
    p = port_of(candidates)
    if not p:
        return None
    req = urllib.request.Request("http://127.0.0.1:" + p, data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eth_blockNumber", "params": []}).encode(), headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=3) as r:
            return int(json.loads(r.read())["result"], 16)
    except Exception:
        return None
target = [os.environ.get("KILL2_TARGET_CONTAINER_ID"), os.environ.get("TARGET_CONTAINER_ID"), os.environ.get("KILL2_TARGET_CONTAINER"), os.environ.get("TARGET_CONTAINER")]
peer = [os.environ.get("KILL2_PEER_CONTAINER_ID"), os.environ.get("PEER_CONTAINER_ID"), os.environ.get("KILL2_PEER_CONTAINER"), os.environ.get("PEER_CONTAINER")]
phase = os.environ.get("KILL2_PROBE_PHASE", "")
ht = height(target)
if ht is None:
    print("kill2-probe target unreachable phase=%s" % phase, file=sys.stderr)
    sys.exit(1)
if phase == "before_stop":
    print(ht)
    sys.exit(0)
if phase == "resync":
    hp = height(peer)
    tol = int(os.environ.get("KILL2_CATCHUP_BLOCK_TOLERANCE", "1"))
    print("kill2-probe target=%s peer=%s tol=%s" % (ht, hp, tol), file=sys.stderr)
    if hp is not None and ht >= hp - tol:
        print(ht)
        sys.exit(0)
    sys.exit(1)
print("kill2-probe unknown phase=%r" % phase, file=sys.stderr)
sys.exit(1)
PROBEPY
}

cancel_kill2_premarker() {
    [ "$MODE" = "kill2" ] || return 1
    [ -n "$KILL2_PID" ] || return 1
    [ -f "$OUT_DIR/trace-start.json" ] && return 1
    log "kill2: run ended before trace-start marker; cancelling helper pid=$KILL2_PID (cannot inject pre-marker)"
    stop_pid_bounded "$KILL2_PID" 10
    KILL2_PID=""
    return 0
}

launch_kill2_cycle() {
    printf -v KILL2_RESYNC_PROBE_CMD 'python3 %q' "$K2_PROBE_PY"
    KILL1_TARGET_ROLE=validator \
    KILL2_RESYNC_PROBE_CMD="$KILL2_RESYNC_PROBE_CMD" \
    KILL2_CATCHUP_BLOCK_TOLERANCE="${KILL2_CATCHUP_BLOCK_TOLERANCE:-1}" \
    KILL2_TRACE_START_TIMEOUT_SEC="$((EVM_TIMEOUT_SEC + 120))" \
        bash "$NETEM_SH" kill2-cycle "${PROJECT}-val3" "${PROJECT}-val4" "${PROJECT}-val1" \
            "$OUT_DIR/trace-start.json" "$FAULT_OFFSET" "$FAULT_DURATION" "$OUT_DIR/fault.json" \
            --target1-id val3 --target2-id val4 --project "$PROJECT" \
            >"$OUT_DIR/kill2.log" 2>&1 &
    KILL2_PID=$!
}

clear_rtt50_netem() {
    local -a _sidecars
    mapfile -t _sidecars < <(netem_sidecars)
    bash "$NETEM_SH" clear "${_sidecars[@]}" >"$OUT_DIR/netem-clear.log" 2>&1
}

kill1_survivor_gate() { # kill1_survivor_gate <fault.json> <node-metrics.csv> <proposers.csv> <validator-map.json> <victim_ids_csv>
    python3 - "$1" "$2" "$3" "$4" "$5" <<'PYEOF'
import csv, json, sys
fault = json.load(open(sys.argv[1]))
stop, start = fault.get("actual_stop_ts_ms"), fault.get("actual_start_ts_ms")
assert stop is not None and start is not None, "fault stop/start missing"
vmap = json.load(open(sys.argv[4]))
by_id = {v["id"]: str(v["address"]).lower() for v in vmap["validators"]}
assert by_id, "validator-map has no validators"
victims = {v for v in sys.argv[5].split(",") if v}
assert victims and victims <= set(by_id), "victims %r not in validator-map" % victims
survivors = [vid for vid in by_id if vid not in victims]
rows = list(csv.DictReader(open(sys.argv[2])))
for node in survivors:
    samples = [(int(r["ts_ms"]), int(r["height"])) for r in rows
               if r["node_id"] == node and r["height"] not in ("", None)]
    assert samples, node + ": no height samples"
    before = [h for ts, h in samples if ts <= stop]
    inside = [h for ts, h in samples if ts <= start]
    assert before and inside and max(inside) > before[-1], \
        "%s did not advance across outage (before=%s inside_max=%s)" % (node, before[-1] if before else None, max(inside) if inside else None)
prows = list(csv.DictReader(open(sys.argv[3])))
survivor_addrs = {by_id[s] for s in survivors}
hits = [r for r in prows if r.get("block_ts_ms") and stop <= int(r["block_ts_ms"]) <= start
        and r["proposer"].lower() in survivor_addrs]
assert hits, "no survivor-proposed block inside outage interval"
print("survivor gate ok: survivors=%s survivor blocks in outage=%d first=%s" % (",".join(survivors), len(hits), hits[0]["block_number"]))
PYEOF
}

kill2_gate() { # kill2_gate <fault.json> <proposers.csv> <gate.json> <platform_meta.json>
    python3 - "$1" "$2" "$3" "$4" <<'PYEOF'
import csv, json, os, sys
fault = json.load(open(sys.argv[1]))
stop, start = fault.get("actual_stop_ts_ms"), fault.get("actual_start_ts_ms")
assert stop is not None and start is not None, "fault stop/start missing"
rows = list(csv.DictReader(open(sys.argv[2])))
ts_list = []
by_number = {}
duplicate_conflict = False
for r in rows:
    v = r.get("block_ts_ms")
    n_raw = r.get("block_number")
    if v in ("", None) or n_raw in ("", None):
        continue
    try:
        ts_v = int(v); num_v = int(n_raw)
    except Exception:
        continue
    if num_v < 0:
        continue
    ts_list.append(ts_v)
    if num_v in by_number and by_number[num_v] != ts_v:
        duplicate_conflict = True
    by_number[num_v] = ts_v
ts_list.sort()
inside = [ts for ts in ts_list if stop <= ts <= start]
after = [ts for ts in ts_list if ts > start]
pre_nums = [num for num, ts in by_number.items() if ts < stop]
post_nums = [num for num, ts in by_number.items() if ts > start]
pre_num = max(pre_nums) if pre_nums else None
post_num = min(post_nums) if post_nums else None
adjacent = pre_num is not None and post_num is not None and post_num == pre_num + 1
stall = len(inside) == 0 and start > stop and not duplicate_conflict
resumed = post_num is not None and not duplicate_conflict
observed = bool(stall and resumed and adjacent)
gate = {
    "qbft_outage_stall_observed": observed,
    "stall_observed": observed,
    "blocks_in_outage": len(inside),
    "blocks_after_start": len(after),
    "first_block_after_start_ts_ms": after[0] if after else None,
    "actual_stop_ts_ms": stop,
    "actual_start_ts_ms": start,
    "resync_ts_ms": fault.get("resync_ts_ms"),
    "pre_block_number": pre_num,
    "post_block_number": post_num,
    "adjacent_pre_post": bool(adjacent),
    "duplicate_conflict": duplicate_conflict,
    "checked_via": "proposers.csv block_ts_ms (independent of node-metrics CYCLE_START_MS)",
}
out = sys.argv[3]
d = os.path.dirname(out)
if d:
    os.makedirs(d, exist_ok=True)
with open(out, "w") as f:
    json.dump(gate, f, indent=2); f.write("\n")
meta_path = sys.argv[4]
meta = {}
if os.path.isfile(meta_path):
    try:
        meta = {str(k): str(v) for k, v in json.load(open(meta_path)).items()}
    except Exception:
        meta = {}
meta["qbft_outage_stall_observed"] = "true" if observed else "false"
md = os.path.dirname(meta_path)
if md:
    os.makedirs(md, exist_ok=True)
with open(meta_path, "w") as f:
    json.dump(meta, f, indent=2); f.write("\n")
print("kill2 gate: stall=%s resumed=%s blocks_in_outage=%d blocks_after=%d" % (stall, resumed, len(inside), len(after)))
sys.exit(0 if observed else 1)
PYEOF
}

finalize_manifest() {
    # Actual hashes from input validation when available; otherwise hash the
    # actual files now. Expected timed count always comes from the preset,
    # never from the input under test.
    TRACE_SHA=""; WARMUP_SHA=""
    if [ "$PRESET" = "smoke" ]; then EXPECTED_TIMED=80; elif [ "$PRESET" = "mech90" ]; then EXPECTED_TIMED=360; else EXPECTED_TIMED=720; fi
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
python3 - "$OUT_DIR/manifest.json" "$MODE" "$PRESET" "$REPEAT" "$TRACE_SHA" "$WARMUP_SHA" \
    "$EXPECTED_TIMED" "$STAGE_STATUS" "$STAGE_REASON" "$TEARDOWN_OK" \
    "$PLATFORM_META_SRC" "$OUT_DIR/fault.json" "$NETEM_JSON" "$OUT_DIR/trace-start.json" \
    "$PROJECT" "$RPC1" "$NODES" <<'PY'
import json, os, sys
(out_path, mode, preset, repeat, trace_sha, warmup_sha, expected,
 stage_status, stage_reason, teardown_ok, meta_src, fault_path,
 netem_path, trace_start_path, project, rpc1, nodes) = sys.argv[1:18]
meta = {}
if meta_src and os.path.isfile(meta_src):
    try: meta = {str(k): str(v) for k, v in json.load(open(meta_src)).items()}
    except Exception: meta = {}
meta["teardown_ok"] = "true" if str(teardown_ok) == "1" else "false"
meta["node_count"] = str(nodes)
meta["project"] = project
meta["rpc_url"] = rpc1
meta.setdefault("besu_image", "hyperledger/besu:26.11.3")
fault = None
if mode in ("kill1", "kill2") and fault_path and os.path.isfile(fault_path):
    try:
        raw = json.load(open(fault_path))
        fault = {
            "fault_type": mode,
            "target_node": raw.get("target_node") or ("val4" if mode == "kill1" else "val3"),
            "target_role": "validator",
            "signal_ts_ms": raw.get("signal_ts_ms") or 0,
            "actual_stop_ts_ms": raw.get("actual_stop_ts_ms"),
            "observed_loss_ts_ms": raw.get("observed_loss_ts_ms"),
            "actual_start_ts_ms": raw.get("actual_start_ts_ms"),
            "resync_ts_ms": raw.get("resync_ts_ms"),
            "overlap_tx_count": raw.get("overlap_tx_count"),
            "netem_rtt_before_ms": None,
            "netem_rtt_during_ms": None,
            "netem_rtt_after_ms": None,
        }
        if mode == "kill2":
            fault["target_nodes"] = raw.get("target_nodes") or []
            fault["target_containers"] = raw.get("target_containers") or []
            fault["restarted_nodes"] = raw.get("restarted_nodes") or []
            fault["kept_down_nodes"] = raw.get("kept_down_nodes") or []
            fault["recovery_start_ts_ms"] = raw.get("recovery_start_ts_ms")
            fault["kept_down_confirmed"] = bool(raw.get("kept_down_confirmed"))
            if raw.get("target_errors"):
                fault["target_errors"] = raw.get("target_errors")
    except Exception:
        fault = None
elif mode in ("rtt50", "slow200") and netem_path and os.path.isfile(netem_path):
    try:
        raw = json.load(open(netem_path))
        fault = {
            "fault_type": mode,
            "target_node": "" if mode == "rtt50" else "val4",
            "target_role": "validator",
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
    "profile": "besu",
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
}

emit_runreport() {
    # Terminal report: ALWAYS attempted after teardown, even when inputs are
    # missing (final runreport reports missing_trace/missing_raw_events as a
    # valid:false summary rather than failing to emit one).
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
        # --fault-out is the standard boundary: runreport recomputes the
        # authoritative overlap_tx_count into fault-record.json. We do not
        # write that claim ourselves into manifest/fault.json beforehand.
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
        python3 - "$OUT_DIR/run-summary.json" "$MODE" "$REPEAT" "$EXPECTED_TIMED" "$STAGE_REASON" <<'PYEOF'
import json, sys
summary = {
    "schema_version": "v1", "profile": "besu", "mode": sys.argv[2],
    "repeat": int(sys.argv[3] or 1), "valid": False,
    "invalid_reasons": ["runreport_unavailable", sys.argv[5] or "runreport_unavailable"],
    "expected_actions": int(sys.argv[4] or 0), "unique_submitted": 0,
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
    # Bounded interruption cleanup: stop children, tear the cluster down and
    # emit manifest+terminal report BEFORE the lease shell (parent) exits and
    # releases flock. Teardown itself is timeout-bounded.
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
    stop_pid_bounded "$KILL2_PID" 10; KILL2_PID=""
    if [ -f "$OUT_DIR/trace-start.json" ]; then
        fail_stage "failed_measurement" "interrupted_by_signal"
    else
        fail_stage "failed_preflight" "interrupted_by_signal"
    fi
    save_validator_logs
    teardown
    if declare -F finalize_manifest >/dev/null 2>&1 && declare -F emit_runreport >/dev/null 2>&1; then
        finalize_manifest
        emit_runreport
    fi
    exit 143
}
trap on_signal TERM INT

# --- preparation: trace + binaries ---------------------------------------------------
for tool in jq curl python3 docker go; do
    command -v "$tool" >/dev/null 2>&1 || { log "missing tool: $tool"; fail_stage "failed_preflight" "missing_tool_$tool"; }
done

if [ "$STAGE_STATUS" = "ok" ]; then
    if [ ! -f "$TRACE_DIR/bootstrap.json" ] || [ ! -f "$TRACE_DIR/trace.jsonl" ]; then
        log "generating trace (${PRESET}, seed=${SEED}) into $TRACE_DIR"
        mkdir -p "$TRACE_DIR"
        (cd "$SEMINAR_DIR" && go run ./cmd/tracegen --preset "$PRESET" --seed "$SEED" --out "$TRACE_DIR") \
            >"$OUT_DIR/tracegen.log" 2>&1 || fail_stage "failed_preflight" "tracegen_failed"
    fi
fi

# --- input shape + provenance validation (before any cluster/Docker work) ---
# Expected counts/schedules come from the selected preset, never from the
# input: a smoke trace under --preset full (or vice versa) is rejected here.
# Both digests are computed from the actual files; sidecars, when present,
# must agree with them.
if [ "$STAGE_STATUS" = "ok" ]; then
    if python3 - "$TRACE_DIR" "$PRESET" "$OUT_DIR/input-validation.json" <<'PYEOF' >"$OUT_DIR/input-validation.log" 2>&1; then
import hashlib, json, sys, os
trace_dir, preset, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
spec = {"smoke": (80, 120, 20000, 5000), "full": (720, 1080, 180000, 60000), "mech90": (360, 540, 90000, 30000)}[preset]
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
EVMRUNNER_BIN="${SEMINAR_EVMRUNNER_BIN:-$BIN_DIR/evmrunner}"
RUNREPORT_BIN="${SEMINAR_RUNREPORT_BIN:-$BIN_DIR/runreport}"
if [ "$STAGE_STATUS" = "ok" ]; then
    (cd "$SEMINAR_DIR" && go build -o "$EVMRUNNER_BIN" ./cmd/evmrunner && go build -o "$RUNREPORT_BIN" ./cmd/runreport) \
        >"$OUT_DIR/build.log" 2>&1 || fail_stage "failed_preflight" "go_build_failed"
fi

# --- network + cluster up ---------------------------------------------------------------
if [ "$STAGE_STATUS" = "ok" ]; then
    SEMINAR_DOCKER_LEASE_HELD=1 bash "$SCRIPT_DIR/gen-network.sh" "$TRACE_DIR" "$RUNTIME_DIR" --nodes "$NODES" \
        >"$OUT_DIR/gen-network.log" 2>&1 || fail_stage "failed_preflight" "gen_network_failed"
fi
IP_PREFIX="${SEMINAR_BESU_IP_PREFIX:-}"
if [ "$STAGE_STATUS" = "ok" ]; then
    [ -s "$RUNTIME_DIR/subnet.txt" ] && IP_PREFIX="$(cat "$RUNTIME_DIR/subnet.txt")"
    if [ -z "$IP_PREFIX" ]; then
        fail_stage "failed_preflight" "bench_subnet_missing"
    else
        export SEMINAR_BESU_IP_PREFIX="$IP_PREFIX"
        # A stale network from a crashed attempt under our own project label
        # may carry the old prefix: remove only that labelled network.
        NET_SUBNET="$(timeout 15 docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' "${PROJECT}-net" 2>/dev/null || true)"
        if [ -n "$NET_SUBNET" ] && [ "$NET_SUBNET" != "${IP_PREFIX}.0/24" ]; then
            NET_LABEL="$(timeout 15 docker network inspect -f '{{index .Labels "seminar.project"}}' "${PROJECT}-net" 2>/dev/null || true)"
            if [ "$NET_LABEL" = "$PROJECT" ]; then
                timeout 30 docker network rm "${PROJECT}-net" >>"$OUT_DIR/compose-up.log" 2>&1 \
                    || fail_stage "failed_preflight" "stale_own_network_remove_failed"
            else
                fail_stage "failed_preflight" "network_name_not_owned_by_project"
            fi
        fi
    fi
fi

PROFILE_ARGS=()
if [ "$MODE" != "kill1" ] && [ "$MODE" != "kill2" ]; then PROFILE_ARGS=(--profile netem); fi
if [ "$STAGE_STATUS" = "ok" ]; then
    if compose "${PROFILE_ARGS[@]}" up -d >>"$OUT_DIR/compose-up.log" 2>&1; then
        CLUSTER_UP=1
    else
        fail_stage "failed_preflight" "compose_up_failed"
    fi
fi

RPC1=""; RPC2=""; RPC3=""; RPC4=""; RPCS=()
if [ "$CLUSTER_UP" = "1" ]; then
    READY=0
    for _ in $(seq 1 90); do
        RPC1="$(validator_rpc val1)"
        if [ -n "$RPC1" ] && rpc_result "$RPC1" eth_chainId '[]' >/dev/null 2>&1; then
            VJSON="$(rpc_result "$RPC1" qbft_getValidatorsByBlockNumber '["latest"]' 2>/dev/null || true)"
            if [ "$(printf '%s' "$VJSON" | jq -r 'length // 0' 2>/dev/null)" = "$NODES" ]; then READY=1; break; fi
        fi
        sleep 2
    done
    if [ "$READY" != "1" ]; then
        fail_stage "failed_preflight" "validators_not_ready"
        docker logs --tail=30 "${PROJECT}-val1" >"$OUT_DIR/val1.log" 2>&1 || true
    else
        RPCS=()
        for _i in $(seq 1 "$NODES"); do
            RPCS+=("$(validator_rpc "val${_i}")")
        done
        RPC1="${RPCS[0]:-}"; RPC2="${RPCS[1]:-}"; RPC3="${RPCS[2]:-}"; RPC4="${RPCS[3]:-}"
        log "cluster ready nodes=$NODES rpc1=$RPC1"
    fi
fi

# --- preflight (step 1+2, P256 proof, one-time bootstrap) --------------------------------
if [ "$STAGE_STATUS" = "ok" ]; then
    if RPC_URL="$RPC1" SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_EVMRUNNER_BIN="$EVMRUNNER_BIN" \
        bash "$SCRIPT_DIR/preflight.sh" "$TRACE_DIR" "$OUT_DIR" --nodes "$NODES" --runtime-dir "$RUNTIME_DIR" >"$OUT_DIR/preflight.log" 2>&1; then
        PREFLIGHT_OK=1
        log "preflight ok"
    else
        cat "$OUT_DIR/preflight.log"
        fail_stage "failed_preflight" "preflight_failed"
    fi
fi

# Full-mesh readiness: every validator must see all others as peers
# before measurement. The final evmrunner warms up in seconds, so without
# this gate a kill1/kill2 can land while static-node mesh is still forming
# and survivors cannot reach QBFT quorum inside the outage.
if [ "$PREFLIGHT_OK" = "1" ]; then
    merge_platform_meta node_count "$NODES"
    MESH_OK=0
    for _ in $(seq 1 90); do
        ALL_PEERS=1
        for _u in "${RPCS[@]}"; do
            _p="$(rpc_result "$_u" net_peerCount '[]' 2>/dev/null | tr -d '"' || true)"
            _pd="$(printf '%s' "$_p" | xargs -r printf '%d' 2>/dev/null || echo 0)"
            [ "${_pd:-0}" -ge $((NODES - 1)) ] 2>/dev/null || ALL_PEERS=0
        done
        [ "$ALL_PEERS" = "1" ] && { MESH_OK=1; break; }
        sleep 2
    done
    if [ "$MESH_OK" = "1" ]; then
        log "cluster mesh complete (all validators peerCount>=$((NODES - 1)))"
    else
        PREFLIGHT_OK=0
        fail_stage "failed_preflight" "cluster_mesh_incomplete"
    fi
fi

if [ "$PREFLIGHT_OK" = "1" ]; then
    if ! capture_jvm_heap; then
        PREFLIGHT_OK=0
        fail_stage "failed_preflight" "jvm_heap_unverified_or_over_cap"
    fi
fi

# Chain id / contract addresses from preflight platform_meta when available.
CHAIN_ID="$CHAIN_ID_ENV"; REGISTRY_ADDR=""; WMS_ADDR=""
if [ -f "$PLATFORM_META_SRC" ]; then
    CHAIN_ID="$(jq -r '.chain_id // empty' "$PLATFORM_META_SRC")"
    REGISTRY_ADDR="$(jq -r '.registry_address // empty' "$PLATFORM_META_SRC")"
    WMS_ADDR="$(jq -r '.wms_address // empty' "$PLATFORM_META_SRC")"
    [ -n "$CHAIN_ID" ] || CHAIN_ID="$CHAIN_ID_ENV"
fi

add_netem_hosts() {
    # netem.sh pings sidecar container names; service:netns sidecars are not
    # DNS-registered under those names, so seed /etc/hosts with the fixed
    # bench IPs (compose.yaml) mapped to every sidecar container name.
    local i j src ip
    for i in $(seq 1 "$NODES"); do
        src="${PROJECT}-val${i}-netem"
        for j in $(seq 1 "$NODES"); do
            ip="${SEMINAR_BESU_IP_PREFIX:-172.28.120}.$((10 + j))"
            docker exec "$src" sh -c "grep -q 'val${j}-netem' /etc/hosts 2>/dev/null || echo '${ip} ${PROJECT}-val${j}-netem' >> /etc/hosts" 2>/dev/null || true
        done
    done
}

validate_netem_delta() {
    # Measured fault delivery: before present, during present, no helper
    # error, and during-before inside the acceptance band for the mode.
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
    out="$(timeout -k 2s 30s docker exec "$1" ping -c "${NETEM_PING_COUNT:-5}" -W "${NETEM_PING_TIMEOUT_SEC:-2}" "$2" 2>/dev/null)" || return 1
    avg="$(printf '%s\n' "$out" | sed -n 's/.*rtt min\/avg\/max\/mdev = [0-9.]*\/\([0-9.]*\)\/.*/\1/p' | head -n 1)"
    [ -n "$avg" ] || return 1
    printf '%s' "$avg" | awk '{printf "%d", $1 + 0.5}'
}

# --- netem faults (before measurement; kill1/kill2 have NO sidecars) ------------------------------
if [ "$PREFLIGHT_OK" = "1" ]; then
    case "$MODE" in
        rtt50)
            # wait until sidecars installed tc/ping (apk on first start)
            for _ in $(seq 1 30); do
                docker exec "${PROJECT}-val1-netem" sh -c 'command -v tc >/dev/null && command -v ping >/dev/null' 2>/dev/null && break
                sleep 1
            done
            add_netem_hosts
            mapfile -t _sidecars < <(netem_sidecars)
            if NETEM_FAULT_JSON="$NETEM_JSON" bash "$NETEM_SH" apply-rtt50 \
                "${_sidecars[@]}" \
                >"$OUT_DIR/netem-apply.log" 2>&1; then
                if validate_netem_delta; then NETEM_APPLIED=1; log "netem rtt50 applied+verified"
                else MEASURE_OK=0; fail_stage "failed_preflight" "netem_rtt50_delta_out_of_band"; fi
            else
                cat "$OUT_DIR/netem-apply.log"; MEASURE_OK=0; fail_stage "failed_preflight" "netem_rtt50_failed"
            fi
            ;;
        slow200)
            for _ in $(seq 1 30); do
                docker exec "${PROJECT}-val4-netem" sh -c 'command -v tc >/dev/null && command -v ping >/dev/null' 2>/dev/null && break
                sleep 1
            done
            add_netem_hosts
            if NETEM_FAULT_JSON="$NETEM_JSON" bash "$NETEM_SH" apply-slow200 \
                "${PROJECT}-val4-netem" "${PROJECT}-val1-netem" \
                >"$OUT_DIR/netem-apply.log" 2>&1; then
                if validate_netem_delta; then NETEM_APPLIED=1; log "netem slow200 applied+verified"
                else MEASURE_OK=0; fail_stage "failed_preflight" "netem_slow200_delta_out_of_band"; fi
            else
                cat "$OUT_DIR/netem-apply.log"; MEASURE_OK=0; fail_stage "failed_preflight" "netem_slow200_failed"
            fi
            ;;
    esac
fi

# --- measurement: collector + (kill1/kill2 arming) + evmrunner timed ------------------------------
if [ "$PREFLIGHT_OK" = "1" ] && [ "$MEASURE_OK" = "1" ]; then
    launch_collector
    log "collector pid=$COLLECTOR_PID"

    if [ "$MODE" = "kill1" ]; then
        ARM_HEX="$(rpc_result "$RPC4" eth_blockNumber '[]' 2>/dev/null | tr -d '"' || echo 0)"
        ARM_HEIGHT="$(printf '%s' "$ARM_HEX" | xargs -r printf '%d' 2>/dev/null || echo 0)"
        log "kill1 pre-arm val4 height=$ARM_HEIGHT rpc4=$RPC4"
        # docker start reassigns the ephemeral RPC port, so netem's static
        # RPC-URL resync probe would never see the restarted node. Override
        # with a probe that re-discovers both ports, requires a LIVE peer
        # height, and requires val4 caught up to peer-height minus the final
        # helper tolerance (KILL1_CATCHUP_BLOCK_TOLERANCE, default 1).
        PROBE_PY="$RUNTIME_DIR/kill1-resync-probe.py"
        write_kill1_probe "$PROBE_PY"
        KILL1_RESYNC_PROBE_CMD="python3 $PROBE_PY ${PROJECT}-val4 ${PROJECT}-val1 ${ARM_HEIGHT:-0}"
        KILL1_TARGET_ROLE=validator KILL1_RPC_URL="$RPC4" KILL1_RESYNC_PROBE_CMD="$KILL1_RESYNC_PROBE_CMD" \
        KILL1_CATCHUP_BLOCK_TOLERANCE="${KILL1_CATCHUP_BLOCK_TOLERANCE:-1}" \
        KILL1_TRACE_START_TIMEOUT_SEC="$((EVM_TIMEOUT_SEC + 120))" \
            bash "$NETEM_SH" kill1-cycle "${PROJECT}-val4" "${PROJECT}-val1" \
                "$OUT_DIR/trace-start.json" "$FAULT_OFFSET" "$FAULT_DURATION" "$OUT_DIR/fault.json" \
                >"$OUT_DIR/kill1.log" 2>&1 &
        KILL1_PID=$!
        log "kill1-cycle armed pid=$KILL1_PID offset=${FAULT_OFFSET}s duration=${FAULT_DURATION}s"
    fi

    if [ "$MODE" = "kill2" ]; then
        # Two-phase probe for the shared helper: the helper exports
        # KILL2_PROBE_PHASE, KILL2_HEIGHT_AT_STOP (resync only) and the full
        # bound container IDs; the probe resolves fresh ports from those IDs
        # (docker start remaps val3's ephemeral port), never a static URL.
        K2_PROBE_PY="$RUNTIME_DIR/kill2-resync-probe.py"
        write_kill2_probe "$K2_PROBE_PY"
        launch_kill2_cycle
        log "kill2-cycle armed pid=$KILL2_PID offset=${FAULT_OFFSET}s duration=${FAULT_DURATION}s"
    fi

    setsid timeout "$EVM_TIMEOUT_SEC" "$EVMRUNNER_BIN" \
        --rpc "$RPC1" --chain-id "$CHAIN_ID" \
        --registry "$REGISTRY_ADDR" --wms "$WMS_ADDR" \
        --owner-seed "$SEED" --gas-policy zero \
        --trace-dir "$TRACE_DIR" --out-dir "$OUT_DIR" \
        --skip-bootstrap --retry-nonce-too-distant-warmup >"$OUT_DIR/evmrunner.log" 2>&1 &
    FOREGROUND_PID=$!
    wait "$FOREGROUND_PID"; rc=$?
    FOREGROUND_PID=""
    if [ "$rc" = "0" ]; then
        log "evmrunner timed run ok"
    else
        cat "$OUT_DIR/evmrunner.log"
        MEASURE_OK=0
        if [ -f "$OUT_DIR/trace-start.json" ]; then
            fail_stage "failed_measurement" "evmrunner_failed_rc=$rc"
        else
            # No trace-start marker: failure occurred in warmup before the
            # measured window opened. Marker absence alone does not prove
            # a transient infrastructure cause, so the run stays terminal
            # (failed_measurement, never resumable here) while the precise
            # safe fields from the warmup diagnostic distinguish the seam:
            # estimation vs broadcast, numeric RPC code, numeric contract
            # reject reason, or exhausted nonce backpressure.
            fail_stage "failed_measurement" "warmup_failed_rc=$rc$(parse_warmup_reason "$OUT_DIR/evmrunner.log")"
        fi
    fi
    if [ "$MODE" = "kill1" ] && [ -n "$KILL1_PID" ]; then
        # bounded wait for resync detection inside kill1-cycle
        waited=0
        while kill -0 "$KILL1_PID" 2>/dev/null && [ "$waited" -lt 240 ]; do sleep 1; waited=$((waited + 1)); done
        if kill -0 "$KILL1_PID" 2>/dev/null; then
            MEASURE_OK=0; fail_stage "failed_measurement" "kill1_cycle_timeout"
            stop_pid_bounded "$KILL1_PID" 10
        fi
        wait "$KILL1_PID" 2>/dev/null || { MEASURE_OK=0; fail_stage "failed_measurement" "kill1_cycle_failed"; }
        KILL1_PID=""
        # val4 must really be back before teardown judgement
        if ! docker inspect -f '{{.State.Running}}' "${PROJECT}-val4" 2>/dev/null | grep -q true; then
            MEASURE_OK=0; fail_stage "failed_measurement" "val4_not_running_after_kill1"
        fi
    fi
    if [ "$MODE" = "kill2" ]; then
        cancel_kill2_premarker || true
    fi
    if [ "$MODE" = "kill2" ] && [ -n "$KILL2_PID" ]; then
        waited=0
        while kill -0 "$KILL2_PID" 2>/dev/null && [ "$waited" -lt 240 ]; do sleep 1; waited=$((waited + 1)); done
        if kill -0 "$KILL2_PID" 2>/dev/null; then
            MEASURE_OK=0; fail_stage "failed_measurement" "kill2_cycle_timeout"
            stop_pid_bounded "$KILL2_PID" 10
        fi
        wait "$KILL2_PID" 2>/dev/null || { MEASURE_OK=0; fail_stage "failed_measurement" "kill2_cycle_failed"; }
        KILL2_PID=""
        if ! docker inspect -f '{{.State.Running}}' "${PROJECT}-val3" 2>/dev/null | grep -q true; then
            MEASURE_OK=0; fail_stage "failed_measurement" "val3_not_running_after_kill2"
        fi
        if docker inspect -f '{{.State.Running}}' "${PROJECT}-val4" 2>/dev/null | grep -q true; then
            MEASURE_OK=0; fail_stage "failed_measurement" "val4_not_kept_down_after_kill2"
        fi
    fi
    stop_collector

    if [ "$MODE" = "kill1" ] && [ -f "$OUT_DIR/fault.json" ]; then
        # Surviving validators (validator-map.json minus the victim) must
        # demonstrably produce blocks INSIDE the outage. Submit overlap
        # alone (the runreport gate) does not prove consensus progress.
        if ! kill1_survivor_gate "$OUT_DIR/fault.json" "$OUT_DIR/node-metrics.csv" "$OUT_DIR/proposers.csv" "$RUNTIME_DIR/validator-map.json" "val4" >"$OUT_DIR/kill1-survivor-gate.log" 2>&1; then
            cat "$OUT_DIR/kill1-survivor-gate.log"
            MEASURE_OK=0; fail_stage "failed_measurement" "kill1_survivors_did_not_advance"
        else
            cat "$OUT_DIR/kill1-survivor-gate.log"
        fi
    fi

    if [ "$MODE" = "kill2" ] && [ -f "$OUT_DIR/fault.json" ]; then
        # Independent quorum-loss gate on real block timestamps from
        # proposers.csv (never node-metrics CYCLE_START_MS): no block may
        # appear inside [actual_stop, actual_start] on 2/4, and blocks must
        # resume after actual_start. The sampled CSV outage_stall_observed
        # from runreport is an estimate, not this gate.
        if ! kill2_gate "$OUT_DIR/fault.json" "$OUT_DIR/proposers.csv" "$OUT_DIR/logs/qbft-kill2-gate.json" "$PLATFORM_META_SRC" >"$OUT_DIR/kill2-gate.log" 2>&1; then
            cat "$OUT_DIR/kill2-gate.log"; cat "$OUT_DIR/logs/qbft-kill2-gate.json" 2>/dev/null || true
            MEASURE_OK=0; fail_stage "failed_measurement" "kill2_outage_stall_not_observed"
        else
            cat "$OUT_DIR/kill2-gate.log"
        fi
        # val3 resync is proven by the helper's two-phase probe (resync_ts_ms
        # in fault.json); post-recovery applied is gated by runreport
        # (kill2_post_applied_zero) and rechecked after emit_runreport below.
        if ! jq -e '.resync_ts_ms != null' "$OUT_DIR/fault.json" >/dev/null 2>&1; then
            MEASURE_OK=0; fail_stage "failed_measurement" "kill2_val3_resync_missing"
        fi
    fi

    if [ "$NETEM_APPLIED" = "1" ]; then
        RESTORE_OK=1
        case "$MODE" in
            rtt50)
                # All N sidecars are shaped; clear exactly those N (the
                # helper then measures the after-ping on the val1->val2 pair).
                clear_rtt50_netem || RESTORE_OK=0
                ;;
            slow200)
                # Only val4 is shaped: clear ONLY val4 (clearing the unshaped
                # peer fails in the final helper). The after-RTT is then
                # measured by a separate calibrated ping val1-netem -> val4-netem.
                bash "$NETEM_SH" clear "${PROJECT}-val4-netem" \
                    >"$OUT_DIR/netem-clear.log" 2>&1 || RESTORE_OK=0
                ;;
        esac
        if [ "$MODE" = "slow200" ] && [ "$RESTORE_OK" = "1" ]; then
            AFTER_MS="$(ping_avg_remote "${PROJECT}-val1-netem" "${PROJECT}-val4-netem" || true)"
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
            # merge helper-measured netem_rtt_after_ms from the clear log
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

# --- teardown (bounded, always; validator logs are saved BEFORE down -v) ----
if [ "$MODE" = "kill1" ]; then
    RPC4="$(validator_rpc val4)"
    log "val4 height after kill1 wait: $(rpc_result "$RPC4" eth_blockNumber '[]' 2>/dev/null || echo unreachable) rpc4=$RPC4"
fi
if [ "$MODE" = "kill2" ]; then
    RPC3="$(validator_rpc val3)"
    log "val3 height after kill2 wait: $(rpc_result "$RPC3" eth_blockNumber '[]' 2>/dev/null || echo unreachable) rpc3=$RPC3"
fi
save_validator_logs
teardown

# --- finalize manifest + terminal report (after teardown) ------------------------------
finalize_manifest
emit_runreport

KILL2_POST_OK=1
if [ "$MODE" = "kill2" ]; then
    POST_REC="$(jq -r '.post_recovery_applied // 0' "$OUT_DIR/run-summary.json" 2>/dev/null || echo 0)"
    POST_WB="$(jq -r '.window_breakdown["post"].applied // 0' "$OUT_DIR/run-summary.json" 2>/dev/null || echo 0)"
    if [ "$POST_REC" != "$POST_WB" ] || [ "${POST_REC:-0}" -le 0 ] 2>/dev/null; then
        KILL2_POST_OK=0
        log "kill2 post-recovery check failed: post_recovery_applied=$POST_REC window_post_applied=$POST_WB"
    else
        log "kill2 post-recovery ok: post_recovery_applied=$POST_REC"
    fi
fi

if [ "$STAGE_STATUS" = "ok" ] && [ "${VALID:-false}" = "true" ] && [ "$TEARDOWN_OK" = "1" ] && [ "$KILL2_POST_OK" = "1" ]; then
    exit 0
fi
exit 1
