#!/usr/bin/env bash
# Poll every orderer (orderer1..orderer4) and peer (peer1..peer4) every
# COLLECT_INTERVAL_SEC (default 2s) through its operations/Prometheus
# endpoint and append #117 NodeMetricRow-schema rows to <metrics_csv>:
#   ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,
#   polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id
# Endpoints come from the native #121 ports.json contract
# (operations_host/operations_port per peer/orderer object in
# <runtime_dir>/ports.json), re-resolved via `docker port` when a cached
# endpoint stops answering (ephemeral ports change on kill1 restart).
# height    = ledger_blockchain_height{channel="<CHANNEL>"} for the
#             TARGET channel only (never another channel's sample);
#             empty when unreachable.
# leader_id = current consensus leader node id derived from THIS cycle's
#             orderer metrics for the target channel:
#             consensus_etcdraft_is_leader == 1 (Raft) or
#             orderer<consensus_BFT_leader_id> (SmartBFT); empty when no
#             orderer reports a leader. Never synthesized.
# All eight endpoint fetches and the docker-stats snapshot run
# CONCURRENTLY within a cycle (each bounded); row timestamps are the
# observation-completion time, never backdated to cycle start.
# cpu_pct/mem_mb come from bounded `docker stats --no-stream` attributed
# by container name to the matching node; unsupported counters
# (connected_weight_pct, peers, polls_total, accepted_blocks_total)
# stay EMPTY.
# usage: collect-metrics.sh <metrics_csv> <project> [runtime_dir]
# env: COLLECT_INTERVAL_SEC (2), COLLECT_MAX_SECONDS (0 = until SIGTERM),
#      COLLECT_STATS_TIMEOUT_SEC (10), FABRIC_CHANNEL_ID (warehouse)
set -u

METRICS_CSV="${1:-}"; PROJECT="${2:-}"; RUNTIME_DIR="${3:-}"
[ -n "$METRICS_CSV" ] && [ -n "$PROJECT" ] || {
    echo "usage: collect-metrics.sh <metrics_csv> <project> [runtime_dir]" >&2; exit 2; }
INTERVAL="${COLLECT_INTERVAL_SEC:-2}"
case "$INTERVAL" in ''|*[!0-9]*) echo "collect-metrics: COLLECT_INTERVAL_SEC must be a non-negative integer" >&2; exit 2 ;; esac
MAX_SECONDS="${COLLECT_MAX_SECONDS:-0}"
case "$MAX_SECONDS" in ''|*[!0-9]*) echo "collect-metrics: COLLECT_MAX_SECONDS must be a non-negative integer" >&2; exit 2 ;; esac
STATS_TIMEOUT="${COLLECT_STATS_TIMEOUT_SEC:-10}"
CHANNEL="${FABRIC_CHANNEL_ID:-warehouse}"

for tool in curl python3 jq; do command -v "$tool" >/dev/null 2>&1 || { echo "collect-metrics: $tool is required" >&2; exit 1; }; done

mkdir -p "$(dirname "$METRICS_CSV")"
HEADER="ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id"
if [ ! -s "$METRICS_CSV" ]; then printf '%s\n' "$HEADER" >"$METRICS_CSV"; fi

now_ms() {
    local v; v="$(date +%s%3N 2>/dev/null || true)"
    case "$v" in *[!0-9]*|"") echo $(( $(date +%s) * 1000 )) ;; *) echo "$v" ;; esac
}

STOP=0
trap 'STOP=1' TERM INT

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/fabric-collect.XXXXXX")"
trap 'rm -rf "$WORKDIR"' EXIT

bounded() {
    local secs="$1"; shift
    timeout -k 2s "${secs}s" "$@"
}

NODES=(orderer1 orderer2 orderer3 orderer4 peer1 peer2 peer3 peer4)
container_for() {
    case "$1" in
        orderer*) printf '%s-%s-1' "$PROJECT" "$1" ;;
        peer*)    printf '%s-peer0-org%s-1' "$PROJECT" "${1#peer}" ;;
        *)        printf '%s-%s-1' "$PROJECT" "$1" ;;
    esac
}
CONTAINERS=()
for n in "${NODES[@]}"; do CONTAINERS+=("$(container_for "$n")"); done

# Native ports.json endpoint for a node: prints host:port or empty.
ports_endpoint() { # ports_endpoint <node>
    [ -n "$RUNTIME_DIR" ] && [ -f "$RUNTIME_DIR/ports.json" ] || return 0
    local node="$1" key host port
    case "$node" in
        orderer*) key=".orderers.${node}" ;;
        peer*)    key=".peers.Org${node#peer}" ;;
        *)        return 0 ;;
    esac
    host="$(jq -r "${key}.operations_host // ${key}.host // empty" "$RUNTIME_DIR/ports.json" 2>/dev/null || true)"
    port="$(jq -r "${key}.operations_port // empty" "$RUNTIME_DIR/ports.json" 2>/dev/null || true)"
    [ -n "$host" ] && [ -n "$port" ] && [ "$port" != "null" ] && printf '%s:%s' "$host" "$port"
}
# Docker-resolved endpoint (internal ops port convention 8443/9443).
docker_endpoint() { # docker_endpoint <node>
    local cont="$1" cport="$2" port
    cont="$(container_for "$1")"
    port="$(bounded 5 docker port "$cont" "$cport" 2>/dev/null | head -n 1 | sed 's/.*://')"
    [ -n "$port" ] && printf '127.0.0.1:%s' "$port"
}

# ENDPOINTS[i] cache, resolved lazily per cycle and refreshed on failure.
# resolve_endpoint sets RESOLVED_EP (no command substitution: the cache
# update must happen in the main shell).
declare -a ENDPOINTS=("" "" "" "" "" "" "" "")
RESOLVED_EP=""
resolve_endpoint() { # resolve_endpoint <index>
    local i="$1" ep="${ENDPOINTS[$1]:-}"
    if [ -z "$ep" ]; then
        ep="$(ports_endpoint "${NODES[i]}")"
        if [ -z "$ep" ]; then
            case "${NODES[i]}" in
                orderer*) ep="$(docker_endpoint "${NODES[i]}" 8443)" ;;
                peer*)    ep="$(docker_endpoint "${NODES[i]}" 9443)" ;;
            esac
        fi
        ENDPOINTS[i]="$ep"
    fi
    RESOLVED_EP="$ep"
}
refresh_endpoint() { # refresh_endpoint <index> after a failed fetch
    ENDPOINTS[$1]=""
    resolve_endpoint "$1"
}

metric_value() { # metric_value <metrics_text> <metric_name> (target channel only)
    local line
    line="$(printf '%s\n' "$1" | grep -E "^$2\\{[^}]*channel=\"${CHANNEL}\"[^}]*\\}" | head -n 1)"
    if [ -z "$line" ]; then
        line="$(printf '%s\n' "$1" | grep -E "^$2(\\{| )" | grep -v 'channel="' | head -n 1)"
    fi
    [ -n "$line" ] || return 1
    printf '%s' "$line" | awk '{print $NF}'
}

mem_to_mb() {
    local v="$1" num unit
    num="$(printf '%s' "$v" | sed 's/[^0-9.]//g')"; unit="$(printf '%s' "$v" | sed 's/[0-9.]//g')"
    [ -n "$num" ] || return 0
    awk -v n="$num" -v u="$unit" 'BEGIN{
        if (u=="GiB") printf "%g", n*1024
        else if (u=="MiB") printf "%g", n
        else if (u=="KiB") printf "%g", n/1024
        else if (u=="B") printf "%g", n/1048576
    }'
}

START_TS="$(now_ms)"
while [ "$STOP" = "0" ]; do
    CYCLE_START_MS="$(now_ms)"
    if [ "$MAX_SECONDS" -gt 0 ] && [ $(( (CYCLE_START_MS - START_TS) / 1000 )) -ge "$MAX_SECONDS" ]; then break; fi

    # Concurrent bounded snapshot: docker stats + 8 endpoint fetches.
    ( bounded "$STATS_TIMEOUT" docker stats --no-stream --format '{{.Name}}|{{.CPUPerc}}|{{.MemUsage}}' "${CONTAINERS[@]}" >"$WORKDIR/stats.txt" 2>/dev/null ) &
    STATS_PID=$!
    FETCH_PIDS=()
    for i in 0 1 2 3 4 5 6 7; do
        resolve_endpoint "$i"; ep="$RESOLVED_EP"
        if [ -n "$ep" ]; then
            ( timeout -k 2s 5s curl -s --max-time 4 "http://${ep}/metrics" >"$WORKDIR/node${i}.txt" 2>/dev/null; echo $? >"$WORKDIR/node${i}.rc" ) &
        else
            ( : >"$WORKDIR/node${i}.txt"; echo 1 >"$WORKDIR/node${i}.rc" ) &
        fi
        FETCH_PIDS+=($!)
    done
    wait "$STATS_PID" 2>/dev/null
    for p in "${FETCH_PIDS[@]}"; do wait "$p" 2>/dev/null; done
    OBS_TS="$(now_ms)"

    # Stats attributed by container name to the matching node index.
    STAT_CPU=("" "" "" "" "" "" "" ""); STAT_MEM=("" "" "" "" "" "" "" "")
    if [ -f "$WORKDIR/stats.txt" ]; then
        while IFS='|' read -r name cpu memraw; do
            [ -n "$name" ] || continue
            usage="$(printf '%s' "$memraw" | awk '{print $1}')"
            for i in 0 1 2 3 4 5 6 7; do
                if [ "${CONTAINERS[i]:-}" = "$name" ]; then
                    STAT_CPU[i]="$(printf '%s' "$cpu" | tr -d '% ')"
                    STAT_MEM[i]="$(mem_to_mb "$usage")"
                fi
            done
        done <"$WORKDIR/stats.txt"
    fi

    HEIGHT=("" "" "" "" "" "" "" ""); HEALTH=("false" "false" "false" "false" "false" "false" "false" "false")
    IS_LEADER=""; BFT_LEADER_VAL=""
    for i in 0 1 2 3 4 5 6 7; do
        rc="$(cat "$WORKDIR/node${i}.rc" 2>/dev/null || echo 1)"
        if [ "$rc" = "0" ] && [ -s "$WORKDIR/node${i}.txt" ]; then
            HEALTH[i]="true"
            HEIGHT[i]="$(metric_value "$(cat "$WORKDIR/node${i}.txt")" "ledger_blockchain_height" || true)"
            if [ "$i" -lt 4 ]; then
                v="$(metric_value "$(cat "$WORKDIR/node${i}.txt")" "consensus_etcdraft_is_leader" || true)"
                [ "$v" = "1" ] && IS_LEADER="orderer$((i + 1))"
                vb="$(metric_value "$(cat "$WORKDIR/node${i}.txt")" "consensus_BFT_is_leader" || true)"
                [ "$vb" = "1" ] && IS_LEADER="orderer$((i + 1))"
                if [ -z "$BFT_LEADER_VAL" ]; then
                    BFT_LEADER_VAL="$(metric_value "$(cat "$WORKDIR/node${i}.txt")" "consensus_BFT_leader_id" || true)"
                fi
            fi
        else
            refresh_endpoint "$i"
        fi
    done

    LEADER_ID="$IS_LEADER"
    if [ -z "$LEADER_ID" ]; then
        case "$BFT_LEADER_VAL" in
            1|2|3|4) LEADER_ID="orderer${BFT_LEADER_VAL}" ;;
        esac
    fi

    for i in 0 1 2 3 4 5 6 7; do
        node="${NODES[i]}"
        case "$node" in
            orderer*) role="orderer" ;;
            *) role="peer" ;;
        esac
        printf '%s,%s,%s,%s,,%s,,,,%s,%s,%s\n' \
            "$OBS_TS" "$node" "$role" "${HEIGHT[i]:-}" "${HEALTH[i]:-false}" \
            "${STAT_CPU[i]:-}" "${STAT_MEM[i]:-}" "$LEADER_ID" >>"$METRICS_CSV"
    done

    DEADLINE_MS=$((CYCLE_START_MS + INTERVAL * 1000))
    while [ "$STOP" = "0" ] && [ "$(now_ms)" -lt "$DEADLINE_MS" ]; do sleep 0.1; done
done
exit 0
