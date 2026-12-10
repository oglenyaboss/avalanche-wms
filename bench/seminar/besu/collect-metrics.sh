#!/usr/bin/env bash
# Poll all validators every COLLECT_INTERVAL_SEC (default 2s) and append:
#   <metrics_csv>   #117 NodeMetricRow schema (height, peers, health_ok,
#                   # cpu_pct, mem_mb, leader_id = latest block proposer).
#                   Unsupported Besu protocol counters (polls_total,
#                   accepted_blocks_total, connected_weight_pct) stay EMPTY:
#                   they are never synthesized from the sampler itself.
#   <proposers_csv> block_ts_ms,block_number,proposer,observed_by,observed_ts_ms
#                   one row per newly observed block (backfilled over poll
#                   gaps) with the actual block timestamp + miner/proposer.
# usage: collect-metrics.sh <metrics_csv> <proposers_csv> <rpc_url...>
# env: COLLECT_INTERVAL_SEC (2), COLLECT_CONTAINERS ("<name>..." matching the
#      RPC order, for docker stats cpu/mem; empty = those columns stay empty),
#      COLLECT_NODE_IDS (default val1..valN for the given RPC count),
#      COLLECT_MAX_SECONDS (0 = run
#      until SIGTERM/SIGINT), COLLECT_STATS_TIMEOUT_SEC (10),
#      COLLECT_DYNAMIC_CONTAINER_<n> (re-resolve node n RPC port via
#      `docker port` each cycle, e.g. after kill1/kill2 port remap; an
#      empty `docker port` result clears the stale URL for that node) or
#      COLLECT_DYNAMIC_CONTAINERS="<exact container names...>" (whitespace-
#      separated; a name applies only to the node whose COLLECT_CONTAINERS
#      entry is exactly that name, never by prefix/substring). Numbered
#      COLLECT_DYNAMIC_CONTAINER_<n> wins over the list for that node.
set -u

METRICS_CSV="${1:-}"; PROPOSERS_CSV="${2:-}"
[ -n "$METRICS_CSV" ] && [ -n "$PROPOSERS_CSV" ] || {
    echo "usage: collect-metrics.sh <metrics_csv> <proposers_csv> <rpc_url...>" >&2; exit 2; }
shift 2
[ "$#" -ge 1 ] || { echo "collect-metrics: at least one RPC URL is required" >&2; exit 2; }
RPCS=("$@")
INTERVAL="${COLLECT_INTERVAL_SEC:-2}"
case "$INTERVAL" in ''|*[!0-9]*) echo "collect-metrics: COLLECT_INTERVAL_SEC must be a non-negative integer" >&2; exit 2 ;; esac
MAX_SECONDS="${COLLECT_MAX_SECONDS:-0}"
case "$MAX_SECONDS" in ''|*[!0-9]*) echo "collect-metrics: COLLECT_MAX_SECONDS must be a non-negative integer" >&2; exit 2 ;; esac
STATS_TIMEOUT="${COLLECT_STATS_TIMEOUT_SEC:-10}"
N="${#RPCS[@]}"
if [ -n "${COLLECT_NODE_IDS:-}" ]; then
    read -r -a NODE_IDS <<<"$COLLECT_NODE_IDS"
else
    NODE_IDS=()
    _i=1
    while [ "$_i" -le "$N" ]; do NODE_IDS+=("val$_i"); _i=$((_i + 1)); done
fi
read -r -a CONTAINERS <<<"${COLLECT_CONTAINERS:-}"

for tool in jq curl python3; do command -v "$tool" >/dev/null 2>&1 || { echo "collect-metrics: $tool is required" >&2; exit 1; }; done

mkdir -p "$(dirname "$METRICS_CSV")" "$(dirname "$PROPOSERS_CSV")"
HEADER="ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id,net_rx_bytes,net_tx_bytes"
if [ ! -s "$METRICS_CSV" ]; then printf '%s\n' "$HEADER" >"$METRICS_CSV"; fi
if [ ! -s "$PROPOSERS_CSV" ]; then printf '%s\n' "block_ts_ms,block_number,proposer,observed_by,observed_ts_ms" >"$PROPOSERS_CSV"; fi

now_ms() {
    local v; v="$(date +%s%3N 2>/dev/null || true)"
    case "$v" in *[!0-9]*|"") echo $(( $(date +%s) * 1000 )) ;; *) echo "$v" ;; esac
}

STOP=0
trap 'STOP=1' TERM INT

bounded() { # bounded <secs> <cmd...> - GNU timeout is required
    local secs="$1"; shift
    timeout -k 2s "${secs}s" "$@"
}

rpc_result() { # rpc_result <url> <method> <params> -> result json (compact) or rc=1
    local url="$1" method="$2" params="$3" resp
    resp="$(curl -s --max-time 3 -X POST -H 'Content-Type: application/json' \
        --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}" "$url" 2>/dev/null)" || return 1
    [ -n "$resp" ] || return 1
    printf '%s' "$resp" | jq -e '.result' >/dev/null 2>&1 || return 1
    printf '%s' "$resp" | jq -c '.result'
}

hex_to_dec() { printf '%s' "$1" | tr -d '"' | xargs -r printf '%d' 2>/dev/null || true; }

LAST_BLOCK=-1
START_TS="$(now_ms)"

block_field() { # block_field <url> <block_ref> <field> -> string value or empty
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

net_to_bytes() { # net_to_bytes "1.5MiB" -> rounded integer bytes (empty unless strict number+unit)
    local v="${1:-}" num unit
    if [[ "$v" =~ ^[[:space:]]*([0-9]+(\.[0-9]+)?)[[:space:]]*(B|kB|KB|KiB|MB|MiB|GB|GiB)[[:space:]]*$ ]]; then
        num="${BASH_REMATCH[1]}"; unit="${BASH_REMATCH[3]}"
    else
        return 0
    fi
    awk -v n="$num" -v u="$unit" 'BEGIN{
        if (u=="B") printf "%.0f", n
        else if (u=="kB" || u=="KB") printf "%.0f", n*1000
        else if (u=="KiB") printf "%.0f", n*1024
        else if (u=="MB") printf "%.0f", n*1000000
        else if (u=="MiB") printf "%.0f", n*1048576
        else if (u=="GB") printf "%.0f", n*1000000000
        else if (u=="GiB") printf "%.0f", n*1073741824
    }'
}

snapshot_stats() { # fills STAT_CPU[i]/STAT_MEM[i]/STAT_RX[i]/STAT_TX[i] (may stay empty); bounded
    STAT_CPU=(); STAT_MEM=(); STAT_RX=(); STAT_TX=()
    local i
    for ((i = 0; i < N; i++)); do STAT_CPU[i]=""; STAT_MEM[i]=""; STAT_RX[i]=""; STAT_TX[i]=""; done
    [ "${#CONTAINERS[@]}" -eq 0 ] && return 0
    command -v docker >/dev/null 2>&1 || return 0
    local name cpu memraw netio usage rxraw txraw
    while IFS='|' read -r name cpu memraw netio; do
        [ -n "$name" ] || continue
        usage="$(printf '%s' "$memraw" | awk '{print $1}')"
        rxraw="$(printf '%s' "$netio" | awk -F/ '{print $1}')"
        txraw="$(printf '%s' "$netio" | awk -F/ '{print $2}')"
        for ((i = 0; i < N; i++)); do
            if [ "${CONTAINERS[i]:-}" = "$name" ]; then
                STAT_CPU[i]="$(printf '%s' "$cpu" | tr -d '% ')"
                STAT_MEM[i]="$(mem_to_mb "$usage")"
                STAT_RX[i]="$(net_to_bytes "$rxraw")"
                STAT_TX[i]="$(net_to_bytes "$txraw")"
            fi
        done
    done < <(bounded "$STATS_TIMEOUT" docker stats --no-stream --format '{{.Name}}|{{.CPUPerc}}|{{.MemUsage}}|{{.NetIO}}' "${CONTAINERS[@]}" 2>/dev/null)
}

record_block() { # record_block <url> <node_id> <block_number_dec> <observed_ts_ms>
    # block_ts_ms is the block's own timestamp (seconds -> ms), never the
    # observation time; observed_ts_ms records when the sampler saw it.
    local ref miner ts_hex block_ts_ms
    ref="$(printf '0x%x' "$3")"
    miner="$(block_field "$1" "$ref" miner 2>/dev/null || true)"
    [ -n "$miner" ] || miner="$(block_field "$1" "$ref" proposer 2>/dev/null || true)"
    ts_hex="$(block_field "$1" "$ref" timestamp 2>/dev/null || true)"
    block_ts_ms=""
    [ -n "$ts_hex" ] && block_ts_ms=$(( $(hex_to_dec "$ts_hex") * 1000 ))
    printf '%s,%s,%s,%s,%s\n' "$block_ts_ms" "$3" "$miner" "$2" "$4" >>"$PROPOSERS_CSV"
}

refresh_dynamic_urls() {
    local i var cont port dyn_name
    for ((i = 0; i < N; i++)); do
        var="COLLECT_DYNAMIC_CONTAINER_$((i + 1))"
        cont="${!var:-}"
        if [ -z "$cont" ]; then
            for dyn_name in ${COLLECT_DYNAMIC_CONTAINERS:-}; do
                if [ "$dyn_name" = "${CONTAINERS[i]:-}" ]; then cont="${CONTAINERS[i]}"; break; fi
            done
        fi
        [ -n "$cont" ] || continue
        port="$(bounded 5 docker port "$cont" 8545 2>/dev/null | head -n 1 | sed 's/.*://')"
        if [ -n "$port" ]; then
            RPCS[i]="http://127.0.0.1:$port"
        else
            RPCS[i]=""
        fi
    done
}

while [ "$STOP" = "0" ]; do
    refresh_dynamic_urls
    CYCLE_START_MS="$(now_ms)"
    if [ "$MAX_SECONDS" -gt 0 ] && [ $(( (CYCLE_START_MS - START_TS) / 1000 )) -ge "$MAX_SECONDS" ]; then break; fi
    snapshot_stats

    for ((i = 0; i < N; i++)); do
        URL="${RPCS[i]}"; NODE="${NODE_IDS[i]:-node$((i + 1))}"
        height=""; peers=""; health=false; leader=""
        if h="$(rpc_result "$URL" eth_blockNumber '[]')" 2>/dev/null; then
            height="$(printf '%s' "$h" | jq -r '.')" ; height="$(hex_to_dec "$height")"
            health=true
            leader="$(block_field "$URL" latest miner 2>/dev/null || true)"
        fi
        if p="$(rpc_result "$URL" net_peerCount '[]')" 2>/dev/null; then
            peers="$(hex_to_dec "$(printf '%s' "$p" | jq -r '.')")"
        fi
        # polls_total and accepted_blocks_total are unsupported by Besu here:
        # leave them empty instead of publishing sampler-derived counters.
        printf '%s,%s,validator,%s,,%s,%s,,,%s,%s,%s,%s,%s\n' \
            "$CYCLE_START_MS" "$NODE" "$height" "$health" "$peers" \
            "${STAT_CPU[i]:-}" "${STAT_MEM[i]:-}" "$leader" "${STAT_RX[i]:-}" "${STAT_TX[i]:-}" >>"$METRICS_CSV"
    done

    # Proposer backfill from the first reachable node: record every block
    # between the last recorded height and the current head with its actual
    # miner and block timestamp. Nothing is estimated.
    for ((i = 0; i < N; i++)); do
        URL="${RPCS[i]}"; NODE="${NODE_IDS[i]:-node$((i + 1))}"
        if h="$(rpc_result "$URL" eth_blockNumber '[]')" 2>/dev/null; then
            CUR="$(hex_to_dec "$(printf '%s' "$h" | jq -r '.')")"
            [ -n "$CUR" ] || continue
            OBSERVED_TS="$(now_ms)"
            if [ "$LAST_BLOCK" -lt 0 ]; then
                record_block "$URL" "$NODE" "$CUR" "$OBSERVED_TS"
                LAST_BLOCK="$CUR"
            elif [ "$CUR" -gt "$LAST_BLOCK" ]; then
                n=$((LAST_BLOCK + 1))
                while [ "$n" -le "$CUR" ]; do
                    record_block "$URL" "$NODE" "$n" "$OBSERVED_TS"
                    n=$((n + 1))
                done
                LAST_BLOCK="$CUR"
            fi
            break
        fi
    done

    # Interruptible sleep until the next cycle deadline (integer ms math).
    DEADLINE_MS=$((CYCLE_START_MS + INTERVAL * 1000))
    while [ "$STOP" = "0" ] && [ "$(now_ms)" -lt "$DEADLINE_MS" ]; do sleep 0.1; done
done
exit 0
