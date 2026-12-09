#!/usr/bin/env bash
# run.sh — one isolated avalanche bench run (issue #119).
#
#   run.sh <snow32|snow43> <baseline|rtt50|slow200|kill1> <trace_dir> <out_dir>
#        [--preset smoke|full] [--fault-offset-sec N] [--fault-duration-sec N]
#        [--owner-seed N] [--repeat N] [--project NAME]
#
# The whole run (builds, pulls, stack up/down) executes under a single
# docker-lease.sh lock owner: the outer invocation re-executes itself via
# `docker-lease.sh run`. Teardown is bounded (down -v + verify-clean), the
# terminal manifest.json is finalized before teardown completes, and
# cmd/runreport runs strictly AFTER teardown. All waits are time-bounded so
# a stuck snow43 cannot hold the host forever.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEMINAR_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LEASE="${SEMINAR_DOCKER_LEASE:-$SEMINAR_DIR/scripts/docker-lease.sh}"
NETEM="${SEMINAR_NETEM:-$SEMINAR_DIR/scripts/netem.sh}"

usage() {
    echo "usage: run.sh <snow32|snow43> <baseline|rtt50|slow200|kill1> <trace_dir> <out_dir> [--preset smoke|full] [--fault-offset-sec N] [--fault-duration-sec N] [--owner-seed N] [--repeat N] [--project NAME]" >&2
    exit 2
}

PROFILE="" MODE="" TRACE_DIR_RAW="" OUT_DIR_RAW=""
PRESET="smoke" FAULT_OFFSET="" FAULT_DURATION="" OWNER_SEED=20261209 REPEAT=1 PROJECT_OVERRIDE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --preset) PRESET="$2"; shift 2 ;;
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
case "$MODE" in baseline|rtt50|slow200|kill1) ;; *) echo "run.sh: mode $MODE want baseline|rtt50|slow200|kill1" >&2; exit 2 ;; esac
case "$PRESET" in smoke|full) ;; *) echo "run.sh: preset $PRESET want smoke|full" >&2; exit 2 ;; esac
if [ -z "$FAULT_OFFSET" ]; then [ "$PRESET" = "full" ] && FAULT_OFFSET=60 || FAULT_OFFSET=6; fi
if [ -z "$FAULT_DURATION" ]; then [ "$PRESET" = "full" ] && FAULT_DURATION=60 || FAULT_DURATION=6; fi

abs_dir() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *) printf '%s/%s' "$PWD" "$1" ;;
    esac
}
TRACE_DIR="$(abs_dir "$TRACE_DIR_RAW")"
OUT_DIR="$(abs_dir "$OUT_DIR_RAW")"

PROJECT="${PROJECT_OVERRIDE:-${SEMINAR_PROJECT:-}}"
if [ -z "$PROJECT" ]; then
    PROJECT="sem119-${PROFILE}-${MODE}-$(date +%s)-$$"
fi
PROJECT="$(printf '%s' "$PROJECT" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9-_')"

# --- single lease owner -------------------------------------------------------
if [ "${SEMINAR_LEASE_HELD:-0}" != "1" ]; then
    echo "==> run.sh: acquiring docker lease for project=$PROJECT"
    env SEMINAR_LEASE_HELD=1 SEMINAR_PROJECT="$PROJECT" \
        "$LEASE" run "$PROJECT" -- \
        bash "$SCRIPT_DIR/run.sh" "$PROFILE" "$MODE" "$TRACE_DIR" "$OUT_DIR" \
            --preset "$PRESET" --fault-offset-sec "$FAULT_OFFSET" \
            --fault-duration-sec "$FAULT_DURATION" --owner-seed "$OWNER_SEED" \
            --repeat "$REPEAT" --project "$PROJECT"
    rc=$?
    if ! "$LEASE" verify-clean "$PROJECT"; then
        echo "run.sh: verify-clean FAILED for $PROJECT" >&2
        [ "$rc" = "0" ] && rc=1
    fi
    exit "$rc"
fi

# --- inner (lease held) -------------------------------------------------------
export SEMINAR_PROJECT="$PROJECT"
RUNTIME_DIR="$SEMINAR_DIR/.runtime/$PROJECT"
export RUNTIME_DIR
mkdir -p "$OUT_DIR" "$RUNTIME_DIR/chains"
if [ "$MODE" = "rtt50" ] || [ "$MODE" = "slow200" ]; then
    NETEM_MODE=1
else
    NETEM_MODE=0
fi

COMPLETED=0
STARTED=0
TEARDOWN_OK="false"
STAGE_CURRENT="failed_measurement"
STAGE_REASON=""
COLLECT_PID=""
KILL_PID=""
MEASURE_RC=0
SUBNET_ID=""
BLOCKCHAIN_ID=""

compose_cmd() { docker compose -p "$PROJECT" -f "$SCRIPT_DIR/compose.yaml" "$@"; }
compose_bounded() { local t="$1"; shift; timeout "$t" docker compose -p "$PROJECT" -f "$SCRIPT_DIR/compose.yaml" "$@"; }

now_ms() {
    local v; v="$(date +%s%3N 2>/dev/null || true)"
    case "$v" in *[!0-9]*|"") echo $(( $(date +%s) * 1000 )) ;; *) echo "$v" ;; esac
}

svc_port_url() {
    local svc="$1" out port
    for _ in $(seq 1 20); do
        out="$(compose_cmd port "$svc" 9650 2>/dev/null || true)"
        port="${out##*:}"
        case "$port" in *[!0-9]*|"") sleep 2 ;; *) echo "http://127.0.0.1:${port}"; return 0 ;; esac
    done
    return 1
}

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
curl_bounded_url() { timeout 15 curl -s -m 12 "$1/ext/health" 2>/dev/null || true; }

rpc_height() {
    local url="$1" res hex
    res="$(timeout 15 curl -s -m 12 -X POST -H 'Content-Type: application/json' \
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
        res="$(timeout 15 curl -s -m 12 -X POST -H 'Content-Type: application/json' \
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

stop_background() {
    [ -n "$COLLECT_PID" ] && kill "$COLLECT_PID" 2>/dev/null || true
    [ -n "$KILL_PID" ] && kill "$KILL_PID" 2>/dev/null || true
    # collect-metrics writes its sidecar on TERM via trap; give it a moment.
    [ -n "$COLLECT_PID" ] && wait "$COLLECT_PID" 2>/dev/null || true
    COLLECT_PID=""; KILL_PID=""
}

do_teardown() {
    [ "$TEARDOWN_OK" = "true" ] && return 0
    if [ "$STARTED" = "1" ]; then
        echo "==> teardown: compose down -v (bounded 180s)"
        compose_bounded 180 down -v --remove-orphans > "$OUT_DIR/teardown.log" 2>&1 || true
        STARTED=0
    fi
    if "$LEASE" verify-clean "$PROJECT" > "$OUT_DIR/verify-clean.log" 2>&1; then
        TEARDOWN_OK="true"
        echo "==> teardown: clean ($PROJECT)"
        return 0
    fi
    TEARDOWN_OK="false"
    cat "$OUT_DIR/verify-clean.log" >&2 || true
    return 1
}

trace_sha() {
    local f="$1" sf="$2"
    if [ -f "$TRACE_DIR/$sf" ]; then
        awk '{print $1}' "$TRACE_DIR/$sf"
    elif [ -f "$TRACE_DIR/$f" ]; then
        sha256sum "$TRACE_DIR/$f" | awk '{print $1}'
    else
        echo ""
    fi
}

write_manifest() {
    local stage="$1" reason="$2"
    local pm="{}"
    [ -f "$OUT_DIR/platform-meta.json" ] && pm="$(cat "$OUT_DIR/platform-meta.json")"
    pm="$(printf '%s' "$pm" | jq --arg td "$TEARDOWN_OK" --arg lease "docker-lease:$PROJECT" \
        '. + {teardown_ok: $td, docker_lease_project: $lease}')"
    local trace_start="null" expected=0 fault_json="null"
    [ -f "$OUT_DIR/trace-start.json" ] && trace_start="$(jq -c '.trace_start_ts_ms // null' "$OUT_DIR/trace-start.json")"
    [ -f "$TRACE_DIR/trace.jsonl" ] && expected="$(wc -l < "$TRACE_DIR/trace.jsonl" | tr -d ' ')"
    [ -f "$OUT_DIR/fault.json" ] && fault_json="$(jq -c '.' "$OUT_DIR/fault.json")"
    jq -n \
        --arg profile "$PROFILE" --arg mode "$MODE" --arg preset "$PRESET" \
        --argjson repeat "$REPEAT" \
        --arg trace_sha "$(trace_sha trace.jsonl trace.sha256)" \
        --arg warmup_sha "$(trace_sha warmup.jsonl warmup.sha256)" \
        --argjson expected "$expected" \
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
    [ -f "$OUT_DIR/raw-events.jsonl" ] || return 0
    [ -f "$TRACE_DIR/trace.jsonl" ] || return 0
    [ -f "$OUT_DIR/manifest.json" ] || return 0
    local args=(--trace "$TRACE_DIR/trace.jsonl" --raw "$OUT_DIR/raw-events.jsonl"
        --manifest "$OUT_DIR/manifest.json" --out "$OUT_DIR/run-summary.json")
    [ -f "$OUT_DIR/node-metrics.csv" ] && args+=(--metrics "$OUT_DIR/node-metrics.csv")
    [ -f "$OUT_DIR/fault.json" ] && args+=(--fault "$OUT_DIR/fault.json")
    if [ "$MODE" = "kill1" ]; then
        args+=(--expected-fault-offset-sec "$FAULT_OFFSET" --expected-fault-duration-sec "$FAULT_DURATION")
    fi
    echo "==> runreport (after teardown)"
    timeout 120 "$RUNTIME_DIR/runreport" "${args[@]}" > "$OUT_DIR/runreport.log" 2>&1 \
        || echo "run.sh: runreport failed (see $OUT_DIR/runreport.log)" >&2
}

finalize() {
    # finalize <stage> <reason>: teardown, terminal manifest, then runreport.
    stop_background
    do_teardown || true
    if [ "$TEARDOWN_OK" != "true" ] && [ "$1" = "ok" ]; then
        write_manifest "failed_teardown" "teardown_verify_clean_failed"
    else
        write_manifest "$1" "$2"
    fi
    run_report
}

on_exit() {
    local rc=$?
    trap - EXIT INT TERM
    if [ "$COMPLETED" != "1" ]; then
        finalize "$STAGE_CURRENT" "${STAGE_REASON:-exit_rc=$rc}"
    fi
    exit "$rc"
}
trap on_exit EXIT
trap 'STAGE_REASON="signal"; exit 130' INT TERM

fail_stage() {
    STAGE_CURRENT="$1"; STAGE_REASON="$2"
    echo "run.sh: FAIL [$1] $2" >&2
    return 1
}

inner_main() {
    echo "==> run.sh inner: profile=$PROFILE mode=$MODE preset=$PRESET project=$PROJECT"
    echo "==> trace_dir=$TRACE_DIR out_dir=$OUT_DIR runtime=$RUNTIME_DIR"
    command -v docker >/dev/null || { fail_stage failed_preflight "docker missing"; return 1; }
    command -v jq >/dev/null || { fail_stage failed_preflight "jq missing"; return 1; }
    command -v curl >/dev/null || { fail_stage failed_preflight "curl missing"; return 1; }
    [ -x "$LEASE" ] || chmod +x "$LEASE" 2>/dev/null || true
    # Stale artifacts from a previous run in the same out_dir must not leak
    # into this run (kill1-cycle keys off trace-start.json).
    rm -f "$OUT_DIR/trace-start.json" "$OUT_DIR/fault.json" "$OUT_DIR/raw-events.jsonl" \
        "$OUT_DIR/platform-meta.json" "$OUT_DIR/contracts.json" "$OUT_DIR/run-summary.json" \
        "$OUT_DIR/manifest.json" "$OUT_DIR/probe-result.json"

    export GOSUMDB="${GOSUMDB:-off}"
    echo "==> building host binaries (seminar-init, evmrunner, runreport, tracegen)"
    (cd "$SCRIPT_DIR/init" && timeout 600 go build -o "$RUNTIME_DIR/seminar-init" .) \
        || { fail_stage failed_preflight "seminar-init build failed"; return 1; }
    (cd "$SEMINAR_DIR" && timeout 600 go build -o "$RUNTIME_DIR/evmrunner" ./cmd/evmrunner \
        && timeout 300 go build -o "$RUNTIME_DIR/runreport" ./cmd/runreport \
        && timeout 300 go build -o "$RUNTIME_DIR/tracegen" ./cmd/tracegen) \
        || { fail_stage failed_preflight "bench binaries build failed"; return 1; }

    if [ ! -f "$TRACE_DIR/bootstrap.json" ] || [ ! -f "$TRACE_DIR/probes.json" ] \
        || [ ! -f "$TRACE_DIR/trace.jsonl" ] || [ ! -f "$TRACE_DIR/warmup.jsonl" ]; then
        echo "==> generating trace in $TRACE_DIR (preset=$PRESET seed=$OWNER_SEED)"
        mkdir -p "$TRACE_DIR"
        timeout 300 "$RUNTIME_DIR/tracegen" --preset "$PRESET" --seed "$OWNER_SEED" --out "$TRACE_DIR" \
            || { fail_stage failed_preflight "tracegen failed"; return 1; }
    fi

    echo "==> generating runtime keys/genesis"
    timeout 300 "$RUNTIME_DIR/seminar-init" generate --runtime-dir "$RUNTIME_DIR" --trace-dir "$TRACE_DIR" \
        || { fail_stage failed_preflight "seminar-init generate failed"; return 1; }
    mkdir -p "$RUNTIME_DIR/chains"

    echo "==> rendering phase-1 configs (no subnet tracked yet)"
    timeout 120 "$RUNTIME_DIR/seminar-init" render-configs --runtime-dir "$RUNTIME_DIR" \
        --profile "$PROFILE" --template-dir "$SCRIPT_DIR" \
        || { fail_stage failed_preflight "render phase1 failed"; return 1; }

    if [ "$NETEM_MODE" = "1" ]; then export COMPOSE_PROFILES=netem; fi

    local -a node_services=(val1 val2 val3 val4 obs1)
    local -a up_services=(val1 val2 val3 val4 obs1)
    [ "$NETEM_MODE" = "1" ] && up_services+=(val1-netem val2-netem val3-netem val4-netem)

    echo "==> compose build (subnet-node image, subnetcreate, netem sidecars)"
    compose_bounded 1200 build > "$OUT_DIR/compose-build.log" 2>&1 \
        || { cat "$OUT_DIR/compose-build.log" >&2; fail_stage failed_preflight "compose build failed"; return 1; }

    echo "==> phase 1: starting nodes (primary network bootstrap)"
    compose_bounded 300 up -d "${up_services[@]}" > "$OUT_DIR/compose-up1.log" 2>&1 \
        || { cat "$OUT_DIR/compose-up1.log" >&2; fail_stage failed_preflight "compose up phase1 failed"; return 1; }
    STARTED=1

    local VAL1_URL VAL2_URL VAL3_URL VAL4_URL OBS_URL
    VAL1_URL="$(svc_port_url val1)" || { fail_stage failed_preflight "val1 port discovery failed"; return 1; }
    VAL2_URL="$(svc_port_url val2)" || { fail_stage failed_preflight "val2 port discovery failed"; return 1; }
    VAL3_URL="$(svc_port_url val3)" || { fail_stage failed_preflight "val3 port discovery failed"; return 1; }
    VAL4_URL="$(svc_port_url val4)" || { fail_stage failed_preflight "val4 port discovery failed"; return 1; }
    OBS_URL="$(svc_port_url obs1)" || { fail_stage failed_preflight "obs1 port discovery failed"; return 1; }
    echo "==> urls val1=$VAL1_URL val2=$VAL2_URL val3=$VAL3_URL val4=$VAL4_URL obs=$OBS_URL"

    wait_healthy "$VAL1_URL" 300 "val1" || { fail_stage failed_preflight "val1 phase1 not healthy"; return 1; }
    wait_healthy "$VAL2_URL" 300 "val2" || { fail_stage failed_preflight "val2 phase1 not healthy"; return 1; }
    wait_healthy "$VAL3_URL" 300 "val3" || { fail_stage failed_preflight "val3 phase1 not healthy"; return 1; }
    wait_healthy "$VAL4_URL" 300 "val4" || { fail_stage failed_preflight "val4 phase1 not healthy"; return 1; }
    wait_healthy "$OBS_URL" 300 "obs1" || { fail_stage failed_preflight "obs1 phase1 not healthy"; return 1; }

    echo "==> creating subnet + chain + validators (subnet-create service)"
    compose_bounded 600 up subnet-create > "$OUT_DIR/subnet-create.log" 2>&1 \
        || { cat "$OUT_DIR/subnet-create.log" >&2; fail_stage failed_preflight "subnet-create failed"; return 1; }
    [ -f "$RUNTIME_DIR/subnet.json" ] || { fail_stage failed_preflight "subnet.json missing after subnet-create"; return 1; }
    SUBNET_ID="$(jq -r '.subnet_id' "$RUNTIME_DIR/subnet.json")"
    BLOCKCHAIN_ID="$(jq -r '.blockchain_id' "$RUNTIME_DIR/subnet.json")"
    echo "==> subnet=$SUBNET_ID chain=$BLOCKCHAIN_ID"

    echo "==> rendering phase-2 configs (track subnet, chain caches)"
    timeout 120 "$RUNTIME_DIR/seminar-init" render-configs --runtime-dir "$RUNTIME_DIR" \
        --profile "$PROFILE" --template-dir "$SCRIPT_DIR" \
        --subnet-id "$SUBNET_ID" --chain-id "$BLOCKCHAIN_ID" \
        || { fail_stage failed_preflight "render phase2 failed"; return 1; }

    echo "==> phase 2: recreating nodes with tracked subnet"
    compose_bounded 300 up -d --force-recreate "${up_services[@]}" > "$OUT_DIR/compose-up2.log" 2>&1 \
        || { cat "$OUT_DIR/compose-up2.log" >&2; fail_stage failed_preflight "compose up phase2 failed"; return 1; }

    VAL1_URL="$(svc_port_url val1)" || { fail_stage failed_preflight "val1 port rediscovery failed"; return 1; }
    VAL2_URL="$(svc_port_url val2)" || { fail_stage failed_preflight "val2 port rediscovery failed"; return 1; }
    VAL3_URL="$(svc_port_url val3)" || { fail_stage failed_preflight "val3 port rediscovery failed"; return 1; }
    VAL4_URL="$(svc_port_url val4)" || { fail_stage failed_preflight "val4 port rediscovery failed"; return 1; }
    OBS_URL="$(svc_port_url obs1)" || { fail_stage failed_preflight "obs1 port rediscovery failed"; return 1; }
    local CHAIN_RPC="$VAL1_URL/ext/bc/$BLOCKCHAIN_ID/rpc"
    echo "==> chain rpc=$CHAIN_RPC"

    wait_chain_live "$CHAIN_RPC" 300 || { fail_stage failed_preflight "chain not live on val1"; return 1; }
    wait_healthy "$VAL1_URL" 300 "val1-phase2" || { fail_stage failed_preflight "val1 phase2 not healthy"; return 1; }

    STAGE_CURRENT="failed_preflight"
    echo "==> preflight"
    PROFILE="$PROFILE" RUNTIME_DIR="$RUNTIME_DIR" TRACE_DIR="$TRACE_DIR" OUT_DIR="$OUT_DIR" \
    PLATFORM_META_OUT="$OUT_DIR/platform-meta.json" \
    P_RPC_URL="$VAL1_URL/ext/bc/P" RPC_URL="$CHAIN_RPC" \
    VAL1_URL="$VAL1_URL" VAL2_URL="$VAL2_URL" VAL3_URL="$VAL3_URL" VAL4_URL="$VAL4_URL" OBS_URL="$OBS_URL" \
    SUBNET_ID="$SUBNET_ID" BLOCKCHAIN_ID="$BLOCKCHAIN_ID" \
    EVMRUNNER_BIN="$RUNTIME_DIR/evmrunner" SEMINAR_INIT_BIN="$RUNTIME_DIR/seminar-init" \
    OWNER_SEED="$OWNER_SEED" SEMINAR_PROJECT="$PROJECT" \
    CONTRACT_RPC_URL="http://val1:9650/ext/bc/$BLOCKCHAIN_ID/rpc" COMPOSE_FILE="$SCRIPT_DIR/compose.yaml" \
    timeout 900 bash "$SCRIPT_DIR/preflight.sh" > "$OUT_DIR/preflight.log" 2>&1 \
        || { cat "$OUT_DIR/preflight.log" >&2; fail_stage failed_preflight "preflight failed"; return 1; }
    cat "$OUT_DIR/preflight.log"

    STAGE_CURRENT="failed_measurement"
    if [ "$MODE" = "rtt50" ]; then
        echo "==> netem apply-rtt50 (+25ms egress on val1..val4)"
        NETEM_FAULT_JSON="$OUT_DIR/netem-apply.json" \
            timeout 300 "$NETEM" apply-rtt50 \
                "$PROJECT-val1-netem" "$PROJECT-val2-netem" "$PROJECT-val3-netem" "$PROJECT-val4-netem" \
                > "$OUT_DIR/netem-apply.stdout" 2> "$OUT_DIR/netem-apply.log" \
            || { cat "$OUT_DIR/netem-apply.log" >&2; fail_stage failed_measurement "netem apply-rtt50 failed"; return 1; }
        cat "$OUT_DIR/netem-apply.stdout"
    elif [ "$MODE" = "slow200" ]; then
        echo "==> netem apply-slow200 (+200ms egress on val4)"
        NETEM_FAULT_JSON="$OUT_DIR/netem-apply.json" \
            timeout 300 "$NETEM" apply-slow200 "$PROJECT-val4-netem" "$PROJECT-val1-netem" \
                > "$OUT_DIR/netem-apply.stdout" 2> "$OUT_DIR/netem-apply.log" \
            || { cat "$OUT_DIR/netem-apply.log" >&2; fail_stage failed_measurement "netem apply-slow200 failed"; return 1; }
        cat "$OUT_DIR/netem-apply.stdout"
    fi

    # Metrics collection (background).
    local -a collect_args=(--out "$OUT_DIR/node-metrics.csv" --chain-id "$BLOCKCHAIN_ID"
        --interval 2 --stop-file "$OUT_DIR/.collect-stop")
    # NOTE: collect/kill1-probe use the fixed bridge IPs, not the dynamic
    # loopback host ports: Docker reassigns the host port when a container
    # restarts (kill1 cycle), which would stale the pre-kill URL. The fixed
    # IPs (compose ipv4_address) are stable across kill/start.
    local n node_id
    for n in val1 val2 val3 val4 obs1; do
        local url_val=""
        case "$n" in
            val1) url_val="http://10.119.0.11:9650" ;;
            val2) url_val="http://10.119.0.12:9650" ;;
            val3) url_val="http://10.119.0.13:9650" ;;
            val4) url_val="http://10.119.0.14:9650" ;;
            obs1) url_val="http://10.119.0.15:9650" ;;
        esac
        collect_args+=(--url "$n=$url_val")
        node_id="$(jq -r --arg n "$n" '.nodes[] | select(.name==$n) | .node_id' "$RUNTIME_DIR/nodes.json")"
        collect_args+=(--node-id "$n=$node_id")
    done
    rm -f "$OUT_DIR/.collect-stop"
    bash "$SCRIPT_DIR/collect-metrics.sh" "${collect_args[@]}" > "$OUT_DIR/collect.log" 2>&1 &
    COLLECT_PID=$!
    echo "==> collect-metrics pid=$COLLECT_PID"

    local kill_rc=0
    if [ "$MODE" = "kill1" ]; then
        echo "==> kill1-cycle in background (target val4, offset=${FAULT_OFFSET}s duration=${FAULT_DURATION}s)"
        KILL1_TARGET_ROLE=validator KILL1_RPC_URL="http://10.119.0.14:9650/ext/bc/$BLOCKCHAIN_ID/rpc" \
        KILL1_RESYNC_TIMEOUT_SEC="${KILL1_RESYNC_TIMEOUT_SEC:-600}" \
            "$NETEM" kill1-cycle "$PROJECT-val4" "$PROJECT-val1" "$OUT_DIR/trace-start.json" \
                "$FAULT_OFFSET" "$FAULT_DURATION" "$OUT_DIR/fault.json" \
                > "$OUT_DIR/kill1.log" 2>&1 &
        KILL_PID=$!
    fi

    echo "==> evmrunner replay (--skip-bootstrap)"
    local REGISTRY WMS
    if [ -f "$OUT_DIR/contracts.json" ]; then
        REGISTRY="$(jq -r .registry "$OUT_DIR/contracts.json")"
        WMS="$(jq -r .wms "$OUT_DIR/contracts.json")"
    else
        REGISTRY="$(docker run --rm --entrypoint cat -v "${PROJECT}_shared_state:/shared:ro" seminar119/foundry-contract-deploy:stable-0.8.28-solc /shared/registry_addr.txt 2>/dev/null | tr -d '[:space:]')"
        WMS="$(docker run --rm --entrypoint cat -v "${PROJECT}_shared_state:/shared:ro" seminar119/foundry-contract-deploy:stable-0.8.28-solc /shared/contract_addr.txt 2>/dev/null | tr -d '[:space:]')"
    fi
    MEASURE_RC=0
    timeout "${MEASURE_TIMEOUT_SEC:-900}" "$RUNTIME_DIR/evmrunner" \
        --rpc "$CHAIN_RPC" --chain-id 99999 \
        --registry "$REGISTRY" --wms "$WMS" \
        --owner-seed "$OWNER_SEED" --gas-policy auto \
        --trace-dir "$TRACE_DIR" --out-dir "$OUT_DIR" \
        --skip-bootstrap --submit-timeout 60s --drain-timeout "${DRAIN_TIMEOUT:-180s}" \
        > "$OUT_DIR/evmrunner.log" 2>&1 || MEASURE_RC=$?
    echo "==> evmrunner rc=$MEASURE_RC"
    [ "$MEASURE_RC" != "0" ] && cat "$OUT_DIR/evmrunner.log" >&2

    if [ -n "$KILL_PID" ]; then
        wait "$KILL_PID" || kill_rc=$?
        KILL_PID=""
        echo "==> kill1-cycle rc=$kill_rc"
        cat "$OUT_DIR/kill1.log" >&2 || true
        [ -f "$OUT_DIR/fault.json" ] && cat "$OUT_DIR/fault.json"
        if [ "$kill_rc" != "0" ]; then
            {
                echo "=== inspect val4:"
                docker inspect -f 'status={{.State.Status}} running={{.State.Running}} pid={{.State.Pid}} exit={{.State.ExitCode}} started={{.State.StartedAt}} finished={{.State.FinishedAt}} error={{.State.Error}}' "$PROJECT-val4" 2>&1 || true
                echo "=== top val4:"
                docker top "$PROJECT-val4" 2>&1 || true
                echo "=== logs val4 (tail 120):"
                docker logs --tail 120 "$PROJECT-val4" 2>&1 || true
            } > "$OUT_DIR/val4-diagnostics.log" 2>&1 || true
            echo "==> val4 diagnostics tail:"
            tail -40 "$OUT_DIR/val4-diagnostics.log" >&2 || true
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

    touch "$OUT_DIR/.collect-stop"
    if [ -n "$COLLECT_PID" ]; then
        # collect exits on stop-file within one interval; bound the wait.
        (sleep 10; kill "$COLLECT_PID" 2>/dev/null) &
        wait "$COLLECT_PID" || true
        COLLECT_PID=""
    fi
    [ -s "$OUT_DIR/collect.log" ] && cat "$OUT_DIR/collect.log" >&2

    if [ "$MODE" = "rtt50" ] || [ "$MODE" = "slow200" ]; then
        echo "==> netem clear"
        NETEM_FAULT_JSON="$OUT_DIR/netem-clear.json" \
            timeout 300 "$NETEM" clear \
                "$PROJECT-val1-netem" "$PROJECT-val2-netem" "$PROJECT-val3-netem" "$PROJECT-val4-netem" \
                > "$OUT_DIR/netem-clear.stdout" 2> "$OUT_DIR/netem-clear.log" || true
        if [ -f "$OUT_DIR/netem-apply.json" ] && [ -f "$OUT_DIR/netem-clear.json" ]; then
            jq -s '
                .[0] as $a | .[1] as $c | {
                    fault_type: $a.fault_type,
                    target_node: (if $a.fault_type == "slow200" then ($a.netem_sidecars[0] // "") else "" end),
                    target_role: "validator",
                    signal_ts_ms: 0,
                    netem_rtt_before_ms: $a.netem_rtt_before_ms,
                    netem_rtt_during_ms: $a.netem_rtt_during_ms,
                    netem_rtt_after_ms: $c.netem_rtt_after_ms,
                    netem_sidecars: $a.netem_sidecars
                }' "$OUT_DIR/netem-apply.json" "$OUT_DIR/netem-clear.json" > "$OUT_DIR/fault.json"
            cat "$OUT_DIR/fault.json"
        fi
    fi

    if [ "$MEASURE_RC" != "0" ]; then
        fail_stage failed_measurement "evmrunner replay rc=$MEASURE_RC"
        return 1
    fi
    if [ "$MODE" = "kill1" ] && [ "$kill_rc" != "0" ]; then
        fail_stage failed_measurement "kill1-cycle rc=$kill_rc"
        return 1
    fi
    if [ ! -f "$OUT_DIR/raw-events.jsonl" ]; then
        fail_stage failed_measurement "raw-events.jsonl missing"
        return 1
    fi

    STAGE_CURRENT="ok"
    finalize ok "measurement complete"
    COMPLETED=1
    if [ -f "$OUT_DIR/run-summary.json" ]; then
        echo "==> run summary:"; cat "$OUT_DIR/run-summary.json"
    fi
    return 0
}

inner_main
exit $?
