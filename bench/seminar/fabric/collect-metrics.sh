#!/usr/bin/env bash
# Poll every orderer (orderer1..orderer4) and peer (peer1..peer4) every
# COLLECT_INTERVAL_SEC (default 2s) through its operations/Prometheus
# endpoint (published on a dynamic loopback port by run.sh) and append
# #117 NodeMetricRow-schema rows to <metrics_csv>:
#   ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,
#   polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id
# height    = ledger_blockchain_height{channel="warehouse"} (real ledger
#             height on both peers and orderers; empty when unreachable).
# leader_id = current consensus leader node id derived from the orderer
#             metrics of THIS cycle: the orderer with
#             consensus_etcdraft_is_leader == 1 (Raft) or
#             orderer<consensus_BFT_leader_id> (SmartBFT); empty when no
#             orderer reports a leader. Never synthesized.
# cpu_pct/mem_mb come from bounded `docker stats --no-stream`; unsupported
# counters (connected_weight_pct, peers, polls_total,
# accepted_blocks_total) stay EMPTY.
# usage: collect-metrics.sh <metrics_csv> <project>
# env: COLLECT_INTERVAL_SEC (2), COLLECT_MAX_SECONDS (0 = until SIGTERM),
#      COLLECT_STATS_TIMEOUT_SEC (10)
set -u

METRICS_CSV="${1:-}"; PROJECT="${2:-}"
[ -n "$METRICS_CSV" ] && [ -n "$PROJECT" ] || {
    echo "usage: collect-metrics.sh <metrics_csv> <project>" >&2; exit 2; }
INTERVAL="${COLLECT_INTERVAL_SEC:-2}"
case "$INTERVAL" in ''|*[!0-9]*) echo "collect-metrics: COLLECT_INTERVAL_SEC must be a non-negative integer" >&2; exit 2 ;; esac
MAX_SECONDS="${COLLECT_MAX_SECONDS:-0}"
case "$MAX_SECONDS" in ''|*[!0-9]*) echo "collect-metrics: COLLECT_MAX_SECONDS must be a non-negative integer" >&2; exit 2 ;; esac
STATS_TIMEOUT="${COLLECT_STATS_TIMEOUT_SEC:-10}"
CHANNEL="${FABRIC_CHANNEL_ID:-warehouse}"

for tool in curl python3; do command -v "$tool" >/dev/null 2>&1 || { echo "collect-metrics: $tool is required" >&2; exit 1; }; done

mkdir -p "$(dirname "$METRICS_CSV")"
HEADER="ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id"
if [ ! -s "$METRICS_CSV" ]; then printf '%s\n' "$HEADER" >"$METRICS_CSV"; fi

now_ms() {
    local v; v="$(date +%s%3N 2>/dev/null || true)"
    case "$v" in *[!0-9]*|"") echo $(( $(date +%s) * 1000 )) ;; *) echo "$v" ;; esac
}

STOP=0
trap 'STOP=1' TERM INT

bounded() {
    local secs="$1"; shift
    timeout -k 2s "${secs}s" "$@"
}

# container_for <node_id> -> compose container name for this project
container_for() {
    case "$1" in
        orderer*) printf '%s-%s-1' "$PROJECT" "$1" ;;
        peer*)    printf '%s-peer0-org%s-1' "$PROJECT" "${1#peer}" ;;
        *)        printf '%s-%s-1' "$PROJECT" "$1" ;;
    esac
}

ops_port() { # ops_port <node_id> <container_port> -> host port or empty
    local cont; cont="$(container_for "$1")"
    bounded 5 docker port "$cont" "$2" 2>/dev/null | head -n 1 | sed 's/.*://'
}

fetch_metrics() { # fetch_metrics <node_id> <container_port> -> metrics text on stdout or rc=1
    local port; port="$(ops_port "$1" "$2")"
    [ -n "$port" ] || return 1
    bounded 5 curl -s --max-time 4 "http://127.0.0.1:${port}/metrics"
}

metric_value() { # metric_value <metrics_text> <metric_name> -> last field of first matching sample
    local line
    line="$(printf '%s\n' "$1" | grep -E "^$2(\\{| )" | head -n 1)"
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

NODES=(orderer1 orderer2 orderer3 orderer4 peer1 peer2 peer3 peer4)
CONTAINERS=()
for n in "${NODES[@]}"; do CONTAINERS+=("$(container_for "$n")"); done

snapshot_stats() { # fills STAT_CPU/STAT_MEM by node index (may stay empty)
    STAT_CPU=(); STAT_MEM=()
    local i
    for ((i = 0; i < 8; i++)); do STAT_CPU[i]=""; STAT_MEM[i]=""; done
    command -v docker >/dev/null 2>&1 || return 0
    local name cpu memraw usage
    while IFS='|' read -r name cpu memraw; do
        [ -n "$name" ] || continue
        usage="$(printf '%s' "$memraw" | awk '{print $1}')"
        for ((i = 0; i < 8; i++)); do
            if [ "${CONTAINERS[i]:-}" = "$name" ]; then
                STAT_CPU[i]="$(printf '%s' "$cpu" | tr -d '% ')"
                STAT_MEM[i]="$(mem_to_mb "$usage")"
            fi
        done
    done < <(bounded "$STATS_TIMEOUT" docker stats --no-stream --format '{{.Name}}|{{.CPUPerc}}|{{.MemUsage}}' "${CONTAINERS[@]}" 2>/dev/null)
}

START_TS="$(now_ms)"
while [ "$STOP" = "0" ]; do
    CYCLE_START_MS="$(now_ms)"
    if [ "$MAX_SECONDS" -gt 0 ] && [ $(( (CYCLE_START_MS - START_TS) / 1000 )) -ge "$MAX_SECONDS" ]; then break; fi
    snapshot_stats

    HEIGHT=(); HEALTH=(); IS_LEADER=(); BFT_LEADER_VAL=""
    for i in 1 2 3 4; do
        node="orderer${i}"
        HEIGHT[i]=""; HEALTH[i]="false"; IS_LEADER[i]=""
        if text="$(fetch_metrics "$node" 8443)" && [ -n "$text" ]; then
            HEALTH[i]="true"
            HEIGHT[i]="$(metric_value "$text" "ledger_blockchain_height" || true)"
            IS_LEADER[i]="$(metric_value "$text" "consensus_etcdraft_is_leader" || true)"
            if [ -z "$BFT_LEADER_VAL" ]; then
                BFT_LEADER_VAL="$(metric_value "$text" "consensus_BFT_leader_id" || true)"
            fi
        fi
    done

    # Current consensus leader from this cycle's orderer metrics only.
    LEADER_ID=""
    for i in 1 2 3 4; do
        if [ "${IS_LEADER[i]:-}" = "1" ]; then LEADER_ID="orderer${i}"; break; fi
    done
    if [ -z "$LEADER_ID" ] && [ -n "$BFT_LEADER_VAL" ]; then
        case "$BFT_LEADER_VAL" in
            1|2|3|4) LEADER_ID="orderer${BFT_LEADER_VAL}" ;;
        esac
    fi

    for i in 1 2 3 4; do
        printf '%s,orderer%s,orderer,%s,,%s,,,,%s,%s,%s\n' \
            "$CYCLE_START_MS" "$i" "${HEIGHT[i]:-}" "${HEALTH[i]:-false}" \
            "${STAT_CPU[i]:-}" "${STAT_MEM[i]:-}" "$LEADER_ID" >>"$METRICS_CSV"
    done

    for i in 1 2 3 4; do
        node="peer${i}"; idx=$((i + 4))
        pheight=""; phealth=false
        if text="$(fetch_metrics "$node" 9443)" && [ -n "$text" ]; then
            phealth=true
            pheight="$(metric_value "$text" "ledger_blockchain_height" || true)"
        fi
        printf '%s,peer%s,peer,%s,,%s,,,,%s,%s,%s\n' \
            "$CYCLE_START_MS" "$i" "$pheight" "$phealth" \
            "${STAT_CPU[idx]:-}" "${STAT_MEM[idx]:-}" "$LEADER_ID" >>"$METRICS_CSV"
    done

    DEADLINE_MS=$((CYCLE_START_MS + INTERVAL * 1000))
    while [ "$STOP" = "0" ] && [ "$(now_ms)" -lt "$DEADLINE_MS" ]; do sleep 0.1; done
done
exit 0
