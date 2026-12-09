#!/usr/bin/env bash
# Poll all validators every COLLECT_INTERVAL_SEC (default 2s) and append:
#   <metrics_csv>   #117 NodeMetricRow schema (height, peers, health_ok,
#                   # cpu_pct, mem_mb, leader_id = latest block proposer)
#   <proposers_csv> ts_ms,block_number,proposer,observed_by
#                   one row per newly observed block (backfilled over poll
#                   gaps) with the actual block miner/proposer - no estimates.
# usage: collect-metrics.sh <metrics_csv> <proposers_csv> <rpc_url...>
# env: COLLECT_INTERVAL_SEC (2), COLLECT_CONTAINERS ("<name>..." matching the
#      RPC order, for docker stats cpu/mem; empty = those columns stay empty),
#      COLLECT_NODE_IDS ("val1 val2 val3 val4"), COLLECT_MAX_SECONDS (0 = run
#      until SIGTERM/SIGINT).
set -u

METRICS_CSV="${1:-}"; PROPOSERS_CSV="${2:-}"
[ -n "$METRICS_CSV" ] && [ -n "$PROPOSERS_CSV" ] || {
    echo "usage: collect-metrics.sh <metrics_csv> <proposers_csv> <rpc_url...>" >&2; exit 2; }
shift 2
[ "$#" -ge 1 ] || { echo "collect-metrics: at least one RPC URL is required" >&2; exit 2; }
RPCS=("$@")
INTERVAL="${COLLECT_INTERVAL_SEC:-2}"
MAX_SECONDS="${COLLECT_MAX_SECONDS:-0}"
read -r -a NODE_IDS <<<"${COLLECT_NODE_IDS:-val1 val2 val3 val4}"
read -r -a CONTAINERS <<<"${COLLECT_CONTAINERS:-}"
N="${#RPCS[@]}"

for tool in jq curl python3; do command -v "$tool" >/dev/null 2>&1 || { echo "collect-metrics: $tool is required" >&2; exit 1; }; done

mkdir -p "$(dirname "$METRICS_CSV")" "$(dirname "$PROPOSERS_CSV")"
HEADER="ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id"
if [ ! -s "$METRICS_CSV" ]; then printf '%s\n' "$HEADER" >"$METRICS_CSV"; fi
if [ ! -s "$PROPOSERS_CSV" ]; then printf '%s\n' "ts_ms,block_number,proposer,observed_by" >"$PROPOSERS_CSV"; fi

now_ms() {
    local v; v="$(date +%s%3N 2>/dev/null || true)"
    case "$v" in *[!0-9]*|"") echo $(( $(date +%s) * 1000 )) ;; *) echo "$v" ;; esac
}

STOP=0
trap 'STOP=1' TERM INT

rpc_result() { # rpc_result <url> <method> <params> -> result json (compact) or rc=1
    local url="$1" method="$2" params="$3" resp
    resp="$(curl -s --max-time 3 -X POST -H 'Content-Type: application/json' \
        --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}" "$url" 2>/dev/null)" || return 1
    [ -n "$resp" ] || return 1
    printf '%s' "$resp" | jq -e '.result' >/dev/null 2>&1 || return 1
    printf '%s' "$resp" | jq -c '.result'
}

hex_to_dec() { printf '%s' "$1" | tr -d '"' | xargs -r printf '%d' 2>/dev/null || true; }

declare -a POLLS
for ((i = 0; i < N; i++)); do POLLS[i]=0; done
LAST_BLOCK=-1
START_TS="$(now_ms)"

block_field() { # block_field <url> <block_ref_json> <field> -> string value or empty
    local res
    res="$(rpc_result "$1" eth_getBlockByNumber "[\"$2\",false]")" || return 1
    printf '%s' "$res" | jq -r ".${3} // empty"
}

mem_to_mb() { # mem_to_mb "123.4MiB" -> MB numeric (empty on unknown unit)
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

snapshot_stats() { # fills STAT_CPU[i]/STAT_MEM[i] (may stay empty)
    STAT_CPU=(); STAT_MEM=()
    local i
    for ((i = 0; i < N; i++)); do STAT_CPU[i]=""; STAT_MEM[i]=""; done
    [ "${#CONTAINERS[@]}" -eq 0 ] && return 0
    command -v docker >/dev/null 2>&1 || return 0
    local line name cpu memraw usage
    while IFS='|' read -r name cpu memraw; do
        [ -n "$name" ] || continue
        usage="$(printf '%s' "$memraw" | awk '{print $1}')"
        for ((i = 0; i < N; i++)); do
            if [ "${CONTAINERS[i]:-}" = "$name" ]; then
                STAT_CPU[i]="$(printf '%s' "$cpu" | tr -d '% ')"
                STAT_MEM[i]="$(mem_to_mb "$usage")"
            fi
        done
    done < <(docker stats --no-stream --format '{{.Name}}|{{.CPUPerc}}|{{.MemUsage}}' "${CONTAINERS[@]}" 2>/dev/null)
}

record_block() { # record_block <url> <node_id> <block_number_dec> <ts_ms>
    local miner
    miner="$(block_field "$1" "$(printf '0x%x' "$3")" miner 2>/dev/null || true)"
    [ -n "$miner" ] || miner="$(block_field "$1" "$(printf '0x%x' "$3")" proposer 2>/dev/null || true)"
    printf '%s,%s,%s,%s\n' "$4" "$3" "$miner" "$2" >>"$PROPOSERS_CSV"
}

refresh_dynamic_urls() {
    # After docker kill/start the published ephemeral RPC port changes; if
    # COLLECT_DYNAMIC_CONTAINER_<n> is set for node n, re-resolve its port.
    local i var cont port
    for ((i = 0; i < N; i++)); do
        var="COLLECT_DYNAMIC_CONTAINER_$((i + 1))"
        cont="${!var:-}"
        [ -n "$cont" ] || continue
        port="$(docker port "$cont" 8545 2>/dev/null | head -n 1 | sed 's/.*://')"
        [ -n "$port" ] && RPCS[i]="http://127.0.0.1:$port"
    done
}

while [ "$STOP" = "0" ]; do
    refresh_dynamic_urls
    TS="$(now_ms)"
    if [ "$MAX_SECONDS" -gt 0 ] && [ $(( (TS - START_TS) / 1000 )) -ge "$MAX_SECONDS" ]; then break; fi
    snapshot_stats

    for ((i = 0; i < N; i++)); do
        URL="${RPCS[i]}"; NODE="${NODE_IDS[i]:-node$((i + 1))}"
        POLLS[i]=$((POLLS[i] + 1))
        height=""; peers=""; health=false; leader=""
        if h="$(rpc_result "$URL" eth_blockNumber '[]')" 2>/dev/null; then
            height="$(printf '%s' "$h" | jq -r '.')" ; height="$(hex_to_dec "$height")"
            health=true
            leader="$(block_field "$URL" latest miner 2>/dev/null || true)"
        fi
        if p="$(rpc_result "$URL" net_peerCount '[]')" 2>/dev/null; then
            peers="$(hex_to_dec "$(printf '%s' "$p" | jq -r '.')")"
        fi
        printf '%s,%s,validator,%s,,%s,%s,%s,%s,%s,%s,%s\n' \
            "$TS" "$NODE" "$height" "$health" "$peers" "${POLLS[i]}" "$height" \
            "${STAT_CPU[i]:-}" "${STAT_MEM[i]:-}" "$leader" >>"$METRICS_CSV"
    done

    # Proposer backfill from the first reachable node: record every block
    # between the last recorded height and the current head, with its actual
    # miner. Only block numbers are used - nothing is estimated.
    for ((i = 0; i < N; i++)); do
        URL="${RPCS[i]}"; NODE="${NODE_IDS[i]:-node$((i + 1))}"
        if h="$(rpc_result "$URL" eth_blockNumber '[]')" 2>/dev/null; then
            CUR="$(hex_to_dec "$(printf '%s' "$h" | jq -r '.')")"
            [ -n "$CUR" ] || continue
            if [ "$LAST_BLOCK" -lt 0 ]; then
                record_block "$URL" "$NODE" "$CUR" "$TS"
                LAST_BLOCK="$CUR"
            elif [ "$CUR" -gt "$LAST_BLOCK" ]; then
                n=$((LAST_BLOCK + 1))
                while [ "$n" -le "$CUR" ]; do
                    record_block "$URL" "$NODE" "$n" "$TS"
                    n=$((n + 1))
                done
                LAST_BLOCK="$CUR"
            fi
            break
        fi
    done

    # interruptible sleep
    slept=0
    while [ "$STOP" = "0" ] && [ "$slept" -lt "$INTERVAL" ]; do sleep 0.2; slept=$(awk -v a="$slept" -v b=0.2 'BEGIN{print a+b}'); done
done
exit 0
