#!/usr/bin/env bash
# Single signed-trace run on an isolated 4-validator Besu QBFT cluster.
# usage: run.sh <baseline|rtt50|slow200|kill1> <trace_dir> <out_dir>
#              [--preset full|smoke] [--fault-offset-sec N]
#              [--fault-duration-sec N] [--repeat N]
# env: SEMINAR_PROJECT (default besu-<mode>), SEMINAR_SEED (20261209),
#      SEMINAR_CHAIN_ID (31337)
#
# Flow (all Docker work under one scripts/docker-lease.sh acquisition):
#   gen-network -> compose up -> preflight (--bootstrap-and-probe once)
#   -> apply netem fault (rtt50/slow200) or arm kill1-cycle (kill1, no netem
#      sidecars) -> collect-metrics + evmrunner --skip-bootstrap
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
PRESET="full"; FAULT_OFFSET=""; FAULT_DURATION=""; REPEAT=1
POSITIONAL=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --preset) PRESET="${2:-}"; shift 2 ;;
        --preset=*) PRESET="${1#--preset=}"; shift ;;
        --fault-offset-sec) FAULT_OFFSET="${2:-}"; shift 2 ;;
        --fault-offset-sec=*) FAULT_OFFSET="${1#--fault-offset-sec=}"; shift ;;
        --fault-duration-sec) FAULT_DURATION="${2:-}"; shift 2 ;;
        --fault-duration-sec=*) FAULT_DURATION="${1#--fault-duration-sec=}"; shift ;;
        --repeat) REPEAT="${2:-1}"; shift 2 ;;
        --repeat=*) REPEAT="${1#--repeat=}"; shift ;;
        -h|--help) echo "usage: run.sh <baseline|rtt50|slow200|kill1> <trace_dir> <out_dir> [--preset full|smoke] [--fault-offset-sec N] [--fault-duration-sec N] [--repeat N]" >&2; exit 2 ;;
        --*) echo "run.sh: unknown flag $1" >&2; exit 2 ;;
        *) POSITIONAL+=("$1"); shift ;;
    esac
done
if [ "${#POSITIONAL[@]}" -ne 3 ]; then
    echo "usage: run.sh <baseline|rtt50|slow200|kill1> <trace_dir> <out_dir> [--preset full|smoke] [--fault-offset-sec N] [--fault-duration-sec N]" >&2
    exit 2
fi
MODE="${POSITIONAL[0]}"; TRACE_DIR_ARG="${POSITIONAL[1]}"; OUT_DIR_ARG="${POSITIONAL[2]}"
case "$MODE" in baseline|rtt50|slow200|kill1) ;; *) echo "run.sh: unknown mode $MODE" >&2; exit 2 ;; esac
case "$PRESET" in full|smoke) ;; *) echo "run.sh: unknown preset $PRESET" >&2; exit 2 ;; esac
if [ "$MODE" = "kill1" ]; then
    if [ -z "$FAULT_OFFSET" ]; then if [ "$PRESET" = "smoke" ]; then FAULT_OFFSET=6; else FAULT_OFFSET=60; fi; fi
    if [ -z "$FAULT_DURATION" ]; then if [ "$PRESET" = "smoke" ]; then FAULT_DURATION=6; else FAULT_DURATION=60; fi; fi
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
    local pid="$$" depth=0 cmd
    while [ "$depth" -lt 8 ]; do
        pid="$(awk '{print $4}' "/proc/$pid/stat" 2>/dev/null || true)"
        [ -n "$pid" ] && [ "$pid" != "0" ] && [ "$pid" != "1" ] || return 1
        cmd="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
        case "$cmd" in *docker-lease.sh*) return 0 ;; esac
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
        --preset "$PRESET" --repeat "$REPEAT" "${REEXEC_EXTRA[@]+"${REEXEC_EXTRA[@]}"}"
fi
export SEMINAR_DOCKER_LEASE_HELD=1

log() { echo "run.sh[$MODE]: $*"; }
mkdir -p "$OUT_DIR" "$RUNTIME_DIR"

# --- state -------------------------------------------------------------------------
STAGE_STATUS="ok"; STAGE_REASON=""
PREFLIGHT_OK=0; MEASURE_OK=1; TEARDOWN_OK=0
CLUSTER_UP=0; COLLECTOR_PID=""; KILL1_PID=""
NETEM_APPLIED=0; NETEM_JSON="$OUT_DIR/netem.json"
PLATFORM_META_SRC="$OUT_DIR/platform_meta.json"

fail_stage() { # fail_stage <stage> <reason>
    if [ "$STAGE_STATUS" = "ok" ]; then STAGE_STATUS="$1"; fi
    [ -n "$STAGE_REASON" ] || STAGE_REASON="$2"
    log "stage=$1 reason=$2"
}

compose() { docker compose -p "$PROJECT" -f "$COMPOSE_FILE" "$@"; }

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

stop_collector() {
    if [ -n "$COLLECTOR_PID" ]; then
        kill "$COLLECTOR_PID" 2>/dev/null || true
        wait "$COLLECTOR_PID" 2>/dev/null || true
        COLLECTOR_PID=""
    fi
}

teardown() {
    stop_collector
    local ok=1
    if ! timeout 180 docker compose -p "$PROJECT" -f "$COMPOSE_FILE" --profile netem down -v --timeout 30 >"$OUT_DIR/teardown.log" 2>&1; then
        ok=0; log "compose down failed (see teardown.log)"
    fi
    CLUSTER_UP=0
    if ! "$LEASE_SH" verify-clean "$PROJECT" >>"$OUT_DIR/teardown.log" 2>&1; then
        ok=0; log "verify-clean failed (see teardown.log)"
    fi
    TEARDOWN_OK="$ok"
    [ "$ok" = "1" ] || fail_stage "failed_teardown" "teardown_or_verify_clean_failed"
}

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

BIN_DIR="$RUNTIME_DIR/bin"; mkdir -p "$BIN_DIR"
EVMRUNNER_BIN="${SEMINAR_EVMRUNNER_BIN:-$BIN_DIR/evmrunner}"
RUNREPORT_BIN="${SEMINAR_RUNREPORT_BIN:-$BIN_DIR/runreport}"
if [ "$STAGE_STATUS" = "ok" ]; then
    (cd "$SEMINAR_DIR" && go build -o "$EVMRUNNER_BIN" ./cmd/evmrunner && go build -o "$RUNREPORT_BIN" ./cmd/runreport) \
        >"$OUT_DIR/build.log" 2>&1 || fail_stage "failed_preflight" "go_build_failed"
fi

# --- network + cluster up ---------------------------------------------------------------
if [ "$STAGE_STATUS" = "ok" ]; then
    SEMINAR_DOCKER_LEASE_HELD=1 bash "$SCRIPT_DIR/gen-network.sh" "$TRACE_DIR" "$RUNTIME_DIR" \
        >"$OUT_DIR/gen-network.log" 2>&1 || fail_stage "failed_preflight" "gen_network_failed"
fi

PROFILE_ARGS=()
[ "$MODE" != "kill1" ] && PROFILE_ARGS=(--profile netem)
if [ "$STAGE_STATUS" = "ok" ]; then
    if compose "${PROFILE_ARGS[@]}" up -d >>"$OUT_DIR/compose-up.log" 2>&1; then
        CLUSTER_UP=1
    else
        fail_stage "failed_preflight" "compose_up_failed"
    fi
fi

RPC1=""; RPC2=""; RPC3=""; RPC4=""
if [ "$CLUSTER_UP" = "1" ]; then
    READY=0
    for _ in $(seq 1 90); do
        RPC1="$(validator_rpc val1)"
        if [ -n "$RPC1" ] && rpc_result "$RPC1" eth_chainId '[]' >/dev/null 2>&1; then
            VJSON="$(rpc_result "$RPC1" qbft_getValidatorsByBlockNumber '["latest"]' 2>/dev/null || true)"
            if [ "$(printf '%s' "$VJSON" | jq -r 'length // 0' 2>/dev/null)" = "4" ]; then READY=1; break; fi
        fi
        sleep 2
    done
    if [ "$READY" != "1" ]; then
        fail_stage "failed_preflight" "validators_not_ready"
        docker logs --tail=30 "${PROJECT}-val1" >"$OUT_DIR/val1.log" 2>&1 || true
    else
        RPC2="$(validator_rpc val2)"; RPC3="$(validator_rpc val3)"; RPC4="$(validator_rpc val4)"
        log "cluster ready rpc1=$RPC1"
    fi
fi

# --- preflight (step 1+2, P256 proof, one-time bootstrap) --------------------------------
if [ "$STAGE_STATUS" = "ok" ]; then
    if RPC_URL="$RPC1" SEMINAR_DOCKER_LEASE_HELD=1 SEMINAR_EVMRUNNER_BIN="$EVMRUNNER_BIN" \
        bash "$SCRIPT_DIR/preflight.sh" "$TRACE_DIR" "$OUT_DIR" >"$OUT_DIR/preflight.log" 2>&1; then
        PREFLIGHT_OK=1
        log "preflight ok"
    else
        cat "$OUT_DIR/preflight.log"
        fail_stage "failed_preflight" "preflight_failed"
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
    local i j src
    for i in 1 2 3 4; do
        src="${PROJECT}-val${i}-netem"
        for j in 1 2 3 4; do
            docker exec "$src" sh -c "grep -q 'val${j}-netem' /etc/hosts 2>/dev/null || echo '172.28.120.1${j} ${PROJECT}-val${j}-netem' >> /etc/hosts" 2>/dev/null || true
        done
    done
}

# --- netem faults (before measurement; kill1 has NO sidecars) ------------------------------
if [ "$PREFLIGHT_OK" = "1" ]; then
    case "$MODE" in
        rtt50)
            # wait until sidecars installed tc/ping (apk on first start)
            for _ in $(seq 1 30); do
                docker exec "${PROJECT}-val1-netem" sh -c 'command -v tc >/dev/null && command -v ping >/dev/null' 2>/dev/null && break
                sleep 1
            done
            add_netem_hosts
            if NETEM_FAULT_JSON="$NETEM_JSON" bash "$NETEM_SH" apply-rtt50 \
                "${PROJECT}-val1-netem" "${PROJECT}-val2-netem" "${PROJECT}-val3-netem" "${PROJECT}-val4-netem" \
                >"$OUT_DIR/netem-apply.log" 2>&1; then
                NETEM_APPLIED=1; log "netem rtt50 applied"
            else
                cat "$OUT_DIR/netem-apply.log"; MEASURE_OK=0; fail_stage "failed_measurement" "netem_rtt50_failed"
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
                NETEM_APPLIED=1; log "netem slow200 applied"
            else
                cat "$OUT_DIR/netem-apply.log"; MEASURE_OK=0; fail_stage "failed_measurement" "netem_slow200_failed"
            fi
            ;;
    esac
fi

# --- measurement: collector + (kill1 arming) + evmrunner timed ------------------------------
if [ "$PREFLIGHT_OK" = "1" ] && [ "$MEASURE_OK" = "1" ]; then
    COLLECT_CONTAINERS="${PROJECT}-val1 ${PROJECT}-val2 ${PROJECT}-val3 ${PROJECT}-val4" \
    COLLECT_INTERVAL_SEC="${COLLECT_INTERVAL_SEC:-2}" \
    COLLECT_DYNAMIC_CONTAINER_4="$([ "$MODE" = "kill1" ] && echo "${PROJECT}-val4" || true)" \
        bash "$SCRIPT_DIR/collect-metrics.sh" "$OUT_DIR/node-metrics.csv" "$OUT_DIR/proposers.csv" \
            "$RPC1" "$RPC2" "$RPC3" "$RPC4" >"$OUT_DIR/collect-metrics.log" 2>&1 &
    COLLECTOR_PID=$!
    log "collector pid=$COLLECTOR_PID"

    if [ "$MODE" = "kill1" ]; then
        ARM_HEX="$(rpc_result "$RPC4" eth_blockNumber '[]' 2>/dev/null | tr -d '"' || echo 0)"
        ARM_HEIGHT="$(printf '%s' "$ARM_HEX" | xargs -r printf '%d' 2>/dev/null || echo 0)"
        log "kill1 pre-arm val4 height=$ARM_HEIGHT rpc4=$RPC4"
        # docker start reassigns the ephemeral RPC port, so netem's static
        # RPC-URL resync probe would never see the restarted node. Override
        # with a probe that re-discovers both ports and requires val4 height
        # to be back within 30 blocks of val1 (and >= arm height).
        PROBE_PY="$RUNTIME_DIR/kill1-resync-probe.py"
        cat >"$PROBE_PY" <<'PROBEPY'
import json, subprocess, sys, urllib.request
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
h4 = height(c4); h1 = height(c1)
print("resync-probe val4=%s val1=%s arm=%s" % (h4, h1, arm), file=sys.stderr)
sys.exit(0 if (h4 is not None and h4 >= arm and (h1 is None or h4 >= h1 - 30)) else 1)
PROBEPY
        KILL1_RESYNC_PROBE_CMD="python3 $PROBE_PY ${PROJECT}-val4 ${PROJECT}-val1 ${ARM_HEIGHT:-0}"
        KILL1_TARGET_ROLE=validator KILL1_RPC_URL="$RPC4" KILL1_RESYNC_PROBE_CMD="$KILL1_RESYNC_PROBE_CMD" \
            bash "$NETEM_SH" kill1-cycle "${PROJECT}-val4" "${PROJECT}-val1" \
                "$OUT_DIR/trace-start.json" "$FAULT_OFFSET" "$FAULT_DURATION" "$OUT_DIR/fault.json" \
                >"$OUT_DIR/kill1.log" 2>&1 &
        KILL1_PID=$!
        log "kill1-cycle armed pid=$KILL1_PID offset=${FAULT_OFFSET}s duration=${FAULT_DURATION}s"
    fi

    if timeout "${SEMINAR_EVM_TIMEOUT_SEC:-900}" "$EVMRUNNER_BIN" \
        --rpc "$RPC1" --chain-id "$CHAIN_ID" \
        --registry "$REGISTRY_ADDR" --wms "$WMS_ADDR" \
        --owner-seed "$SEED" --gas-policy zero \
        --trace-dir "$TRACE_DIR" --out-dir "$OUT_DIR" \
        --skip-bootstrap >"$OUT_DIR/evmrunner.log" 2>&1; then
        log "evmrunner timed run ok"
    else
        rc=$?
        cat "$OUT_DIR/evmrunner.log"
        MEASURE_OK=0; fail_stage "failed_measurement" "evmrunner_failed_rc=$rc"
    fi
    if [ "$MODE" = "kill1" ] && [ -n "$KILL1_PID" ]; then
        # bounded wait for resync detection inside kill1-cycle
        waited=0
        while kill -0 "$KILL1_PID" 2>/dev/null && [ "$waited" -lt 240 ]; do sleep 1; waited=$((waited + 1)); done
        if kill -0 "$KILL1_PID" 2>/dev/null; then
            MEASURE_OK=0; fail_stage "failed_measurement" "kill1_cycle_timeout"
            kill "$KILL1_PID" 2>/dev/null || true
        fi
        wait "$KILL1_PID" 2>/dev/null || { MEASURE_OK=0; fail_stage "failed_measurement" "kill1_cycle_failed"; }
        KILL1_PID=""
        # val4 must really be back before teardown judgement
        if ! docker inspect -f '{{.State.Running}}' "${PROJECT}-val4" 2>/dev/null | grep -q true; then
            MEASURE_OK=0; fail_stage "failed_measurement" "val4_not_running_after_kill1"
        fi
    fi
    stop_collector

    if [ "$MODE" = "kill1" ] && [ -f "$OUT_DIR/fault.json" ] && [ -f "$OUT_DIR/raw-events.jsonl" ]; then
        # Authoritative overlap is recomputed by runreport (#118); mirror the
        # same count here (timed submits in [stop,start]) so fault.json and
        # manifest.fault.overlap_tx_count are observable without it.
        python3 - "$OUT_DIR/fault.json" "$OUT_DIR/raw-events.jsonl" <<'PYEOF' || true
import json, sys
try:
    fault = json.load(open(sys.argv[1]))
    stop = fault.get("actual_stop_ts_ms"); start = fault.get("actual_start_ts_ms")
    if stop is not None and start is not None:
        overlap = 0
        for line in open(sys.argv[2]):
            line = line.strip()
            if not line: continue
            ev = json.loads(line)
            if ev.get("phase") and ev.get("phase") != "timed": continue
            ts = ev.get("submit_ts_ms") or 0
            if stop <= ts <= start: overlap += 1
        fault["overlap_tx_count"] = overlap
        json.dump(fault, open(sys.argv[1], "w"), indent=2)
except Exception:
    pass
PYEOF
    fi

    if [ "$NETEM_APPLIED" = "1" ]; then
        case "$MODE" in
            rtt50) bash "$NETEM_SH" clear "${PROJECT}-val1-netem" "${PROJECT}-val2-netem" "${PROJECT}-val3-netem" "${PROJECT}-val4-netem" >"$OUT_DIR/netem-clear.log" 2>&1 || true ;;
            slow200) bash "$NETEM_SH" clear "${PROJECT}-val4-netem" "${PROJECT}-val1-netem" >"$OUT_DIR/netem-clear.log" 2>&1 || true ;;
        esac
        # merge netem_rtt_after_ms into netem.json for the manifest
        python3 - "$NETEM_JSON" "$OUT_DIR/netem-clear.log" <<'PY' || true
import json, sys
try:
    data=json.load(open(sys.argv[1]))
except Exception:
    data={}
after=None
for line in open(sys.argv[2]):
    line=line.strip()
    if line.startswith("{"):
        try:
            obj=json.loads(line)
            if obj.get("netem_rtt_after_ms") is not None:
                after=obj["netem_rtt_after_ms"]
        except Exception:
            pass
if after is not None:
    data["netem_rtt_after_ms"]=after
json.dump(data, open(sys.argv[1],"w"), indent=2)
PY
    fi
fi

# --- teardown (bounded, always) --------------------------------------------------------------
if [ "$MODE" = "kill1" ]; then
    docker logs --tail=200 "${PROJECT}-val4" >"$OUT_DIR/val4.log" 2>&1 || true
    RPC4="$(validator_rpc val4)"
    log "val4 height after kill1 wait: $(rpc_result "$RPC4" eth_blockNumber '[]' 2>/dev/null || echo unreachable) rpc4=$RPC4"
fi
teardown

# --- finalize manifest ---------------------------------------------------------------------------
TRACE_SHA=""; WARMUP_SHA=""
[ -f "$TRACE_DIR/trace.sha256" ] && TRACE_SHA="$(awk '{print $1}' "$TRACE_DIR/trace.sha256")"
[ -f "$TRACE_DIR/warmup.sha256" ] && WARMUP_SHA="$(awk '{print $1}' "$TRACE_DIR/warmup.sha256")"
[ -n "$TRACE_SHA" ] && [ -f "$TRACE_DIR/trace.jsonl" ] && TRACE_SHA="$(sha256sum "$TRACE_DIR/trace.jsonl" | awk '{print $1}')"
EXPECTED_TIMED=0
[ -f "$TRACE_DIR/trace.jsonl" ] && EXPECTED_TIMED="$(wc -l <"$TRACE_DIR/trace.jsonl" | tr -d ' ')"

python3 - "$OUT_DIR/manifest.json" "$MODE" "$PRESET" "$REPEAT" "$TRACE_SHA" "$WARMUP_SHA" \
    "$EXPECTED_TIMED" "$STAGE_STATUS" "$STAGE_REASON" "$TEARDOWN_OK" \
    "$PLATFORM_META_SRC" "$OUT_DIR/fault.json" "$NETEM_JSON" "$OUT_DIR/trace-start.json" \
    "$PROJECT" "$RPC1" <<'PY'
import json, os, sys
(out_path, mode, preset, repeat, trace_sha, warmup_sha, expected,
 stage_status, stage_reason, teardown_ok, meta_src, fault_path,
 netem_path, trace_start_path, project, rpc1) = sys.argv[1:17]
meta = {}
if meta_src and os.path.isfile(meta_src):
    try: meta = {str(k): str(v) for k, v in json.load(open(meta_src)).items()}
    except Exception: meta = {}
meta["teardown_ok"] = "true" if str(teardown_ok) == "1" else "false"
meta["project"] = project
meta["rpc_url"] = rpc1
meta.setdefault("besu_image", "hyperledger/besu:26.11.3")
fault = None
if mode == "kill1" and fault_path and os.path.isfile(fault_path):
    try:
        raw = json.load(open(fault_path))
        fault = {
            "fault_type": "kill1",
            "target_node": "val4",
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

# --- terminal report (strictly AFTER teardown) -----------------------------------------------------
REPORT_ARGS=(--trace "$TRACE_DIR/trace.jsonl" --raw "$OUT_DIR/raw-events.jsonl"
    --manifest "$OUT_DIR/manifest.json" --metrics "$OUT_DIR/node-metrics.csv"
    --out "$OUT_DIR/run-summary.json")
if [ "$MODE" = "kill1" ]; then
    REPORT_ARGS+=(--fault "$OUT_DIR/fault.json"
        --expected-fault-offset-sec "$FAULT_OFFSET"
        --expected-fault-duration-sec "$FAULT_DURATION")
fi
if [ -f "$TRACE_DIR/trace.jsonl" ] && [ -f "$OUT_DIR/raw-events.jsonl" ]; then
    if "$RUNREPORT_BIN" "${REPORT_ARGS[@]}" >"$OUT_DIR/runreport.log" 2>&1; then
        VALID="$(jq -r '.valid // false' "$OUT_DIR/run-summary.json" 2>/dev/null || echo false)"
        APPLIED="$(jq -r '.applied // 0' "$OUT_DIR/run-summary.json" 2>/dev/null || echo 0)"
        log "run-summary valid=$VALID applied=$APPLIED stage=$STAGE_STATUS teardown_ok=$TEARDOWN_OK"
    else
        log "runreport failed (see runreport.log)"; cat "$OUT_DIR/runreport.log"
        [ "$STAGE_STATUS" = "ok" ] && fail_stage "failed_measurement" "runreport_failed"
        VALID=false
    fi
else
    log "runreport skipped: missing trace/raw inputs (stage=$STAGE_STATUS)"
    VALID=false
fi

if [ "$STAGE_STATUS" = "ok" ] && [ "${VALID:-false}" = "true" ] && [ "$TEARDOWN_OK" = "1" ]; then
    exit 0
fi
exit 1
