#!/usr/bin/env bash
# Poll every orderer (orderer1..ordererN, N=4|7) and peer (peer1..peer4)
# every COLLECT_INTERVAL_SEC (default 2s) through its operations/
# Prometheus endpoint and append #117/#138 NodeMetricRow-schema rows
# (14 columns) to <metrics_csv>:
#   ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,
#   polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id,
#   net_rx_bytes,net_tx_bytes
# ORDERER_COUNT comes from FABRIC_ORDERERS if set, else from the number
# of orderers in <runtime_dir>/ports.json, else 4 (8 or 11 nodes).
# height    = ledger_blockchain_height{channel="<CHANNEL>"} for the
#             TARGET channel only; empty when unreachable.
# leader_id = current consensus leader node id derived from THIS cycle's
#             orderer metrics: consensus_etcdraft_is_leader == 1 (Raft),
#             consensus_BFT_is_leader == 1, or
#             orderer<consensus_BFT_leader_id> (1..ORDERER_COUNT).
# Endpoints for ORDERERS are re-resolved LIVE on every cycle via
# `docker port` (plus a running-state inspect): a cached URL is never
# trusted blindly and never falls back to ports.json. If the container
# is stopped or `docker port` is empty, the cached URL is cleared and
# the row is written health_ok=false with an empty height - even if
# another container now answers on the freed port. Peer endpoints use
# the cached ports.json/docker resolution refreshed on fetch failure.
# cpu_pct/mem_mb/net_*_bytes come from bounded `docker stats
# --no-stream` (NetIO) attributed by container name.
# usage: collect-metrics.sh <metrics_csv> <project> [runtime_dir]
# env: COLLECT_INTERVAL_SEC (2), COLLECT_MAX_SECONDS (0 = until SIGTERM),
#      COLLECT_STATS_TIMEOUT_SEC (10), FABRIC_CHANNEL_ID (warehouse),
#      FABRIC_ORDERERS (4|7), COLLECT_TS_BOUND (complete|start)
# COLLECT_TS_BOUND selects the ts_ms evidence bound: `complete`
# (default) stamps rows with the cycle-completion OBS_TS - the only
# bound that proves reported values existed at ts_ms. `start` stamps
# each row with that node's scrape-start (captured before its live
# resolution/request), a lower bound used ONLY by kill2, where the
# gate must exclude healthy scrapes fetched before the stop; start
# stamps must never certify progress inside a window they straddle
# (kill1 keeps the default completion bound).
set -u

METRICS_CSV="${1:-}"; PROJECT="${2:-}"; RUNTIME_DIR="${3:-}"
[ -n "$METRICS_CSV" ] && [ -n "$PROJECT" ] || {
    echo "usage: collect-metrics.sh <metrics_csv> <project> [runtime_dir]" >&2; exit 2; }
INTERVAL="${COLLECT_INTERVAL_SEC:-2}"
case "$INTERVAL" in ''|*[!0-9]*) echo "collect-metrics: COLLECT_INTERVAL_SEC must be a non-negative integer" >&2; exit 2 ;; esac
MAX_SECONDS="${COLLECT_MAX_SECONDS:-0}"
case "$MAX_SECONDS" in ''|*[!0-9]*) echo "collect-metrics: COLLECT_MAX_SECONDS must be a non-negative integer" >&2; exit 2 ;; esac
STATS_TIMEOUT="${COLLECT_STATS_TIMEOUT_SEC:-10}"
TS_BOUND="${COLLECT_TS_BOUND:-complete}"
case "$TS_BOUND" in
    complete|start) ;;
    *) echo "collect-metrics: COLLECT_TS_BOUND must be complete|start, got $TS_BOUND" >&2; exit 2 ;;
esac
CHANNEL="${FABRIC_CHANNEL_ID:-warehouse}"
ORDERER_COUNT="${FABRIC_ORDERERS:-}"
if [ -z "$ORDERER_COUNT" ] && [ -n "$RUNTIME_DIR" ] && [ -f "$RUNTIME_DIR/ports.json" ]; then
    ORDERER_COUNT="$(jq -r '.orderers | keys | length' "$RUNTIME_DIR/ports.json" 2>/dev/null || true)"
fi
case "${ORDERER_COUNT:-4}" in 4|7) ORDERER_COUNT="${ORDERER_COUNT:-4}" ;;
    *) echo "collect-metrics: FABRIC_ORDERERS must be 4|7, got $ORDERER_COUNT" >&2; exit 2 ;; esac

for tool in curl python3 jq; do command -v "$tool" >/dev/null 2>&1 || { echo "collect-metrics: $tool is required" >&2; exit 1; }; done

mkdir -p "$(dirname "$METRICS_CSV")"
HEADER="ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id,net_rx_bytes,net_tx_bytes"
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

NODES=()
for _n in $(seq 1 "$ORDERER_COUNT"); do NODES+=("orderer${_n}"); done
NODES+=(peer1 peer2 peer3 peer4)
container_for() {
    case "$1" in
        orderer*) printf '%s-%s-1' "$PROJECT" "$1" ;;
        peer*)    printf '%s-peer0-org%s-1' "$PROJECT" "${1#peer}" ;;
        *)        printf '%s-%s-1' "$PROJECT" "$1" ;;
    esac
}
CONTAINERS=()
for n in "${NODES[@]}"; do CONTAINERS+=("$(container_for "$n")"); done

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
docker_endpoint() { # docker_endpoint <node> <container-port>
    local cont="$1" cport="$2" port
    cont="$(container_for "$1")"
    port="$(bounded 5 docker port "$cont" "$cport" 2>/dev/null | head -n 1 | sed 's/.*://')"
    case "$port" in ''|*[!0-9]*) return 0 ;; esac
    printf '127.0.0.1:%s' "$port"
}

# ENDPOINTS[i] cache. Peers resolve lazily (docker port first, then
# ports.json) and refresh on failure. Orderers resolve LIVE every
# cycle in resolve_orderer_live (never ports.json).
declare -a ENDPOINTS=()
for _i in "${!NODES[@]}"; do ENDPOINTS[$_i]=""; done
RESOLVED_EP=""
resolve_endpoint() { # resolve_endpoint <index> (peers / initial)
    local i="$1" ep="${ENDPOINTS[$1]:-}"
    if [ -z "$ep" ]; then
        ep="$(docker_endpoint "${NODES[i]}" 9443)"
        [ -n "$ep" ] || ep="$(ports_endpoint "${NODES[i]}")"
        ENDPOINTS[i]="$ep"
    fi
    RESOLVED_EP="$ep"
}
resolve_orderer_live() { # resolve_orderer_live <index>: fresh docker port every cycle
    local i="$1" cont running ep
    ENDPOINTS[i]=""
    RESOLVED_EP=""
    cont="$(container_for "${NODES[i]}")"
    running="$(bounded 5 docker inspect -f '{{.State.Running}}' "$cont" 2>/dev/null || true)"
    [ "$running" = "true" ] || return 0
    ep="$(docker_endpoint "${NODES[i]}" 8443)"
    [ -n "$ep" ] || return 0
    ENDPOINTS[i]="$ep"
    RESOLVED_EP="$ep"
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

netio_to_bytes() { # netio_to_bytes <value-with-unit> -> integer bytes or empty (Docker NetIO is decimal go-units)
    local v="$1" num unit mult
    v="$(printf '%s' "$v" | tr -d ' ')"
    num="$(printf '%s' "$v" | sed 's/[^0-9.]//g')"; unit="$(printf '%s' "$v" | sed 's/[0-9.]//g')"
    case "$num" in
        ''|*[!0-9.]*|.*.*) return 0 ;;
    esac
    case "$unit" in
        B) mult=1 ;;
        kB|KB) mult=1000 ;;
        MB) mult=$((1000*1000)) ;;
        GB) mult=$((1000*1000*1000)) ;;
        TB) mult=$((1000*1000*1000*1000)) ;;
        KiB) mult=1024 ;;
        MiB) mult=$((1024*1024)) ;;
        GiB) mult=$((1024*1024*1024)) ;;
        TiB) mult=$((1024*1024*1024*1024)) ;;
        *) return 0 ;;
    esac
    awk -v n="$num" -v m="$mult" 'BEGIN{printf "%.0f", n*m}'
}

START_TS="$(now_ms)"
while [ "$STOP" = "0" ]; do
    CYCLE_START_MS="$(now_ms)"
    if [ "$MAX_SECONDS" -gt 0 ] && [ $(( (CYCLE_START_MS - START_TS) / 1000 )) -ge "$MAX_SECONDS" ]; then break; fi

    ( bounded "$STATS_TIMEOUT" docker stats --no-stream --format '{{.Name}}|{{.CPUPerc}}|{{.MemUsage}}|{{.NetIO}}' "${CONTAINERS[@]}" >"$WORKDIR/stats.txt" 2>/dev/null ) &
    STATS_PID=$!
    FETCH_PIDS=()
    declare -a NODE_TS=()
    for i in "${!NODES[@]}"; do NODE_TS[i]=""; done
    for i in "${!NODES[@]}"; do
        # Per-node scrape-start (lower bound): captured immediately
        # BEFORE this node's live endpoint resolution and request.
        # Used as ts_ms only under COLLECT_TS_BOUND=start (kill2);
        # under the default completion bound it is unused and rows
        # carry OBS_TS, so a result completing after a restart can
        # never be stamped inside the outage it straddles.
        NODE_TS[i]="$(now_ms)"
        case "${NODES[i]}" in
            orderer*) resolve_orderer_live "$i"; ep="$RESOLVED_EP" ;;
            *) resolve_endpoint "$i"; ep="$RESOLVED_EP" ;;
        esac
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

    declare -a STAT_CPU=() STAT_MEM=() STAT_RX=() STAT_TX=()
    for i in "${!NODES[@]}"; do STAT_CPU[i]=""; STAT_MEM[i]=""; STAT_RX[i]=""; STAT_TX[i]=""; done
    if [ -f "$WORKDIR/stats.txt" ]; then
        while IFS='|' read -r name cpu memraw netraw; do
            [ -n "$name" ] || continue
            usage="$(printf '%s' "$memraw" | awk '{print $1}')"
            rxraw="$(printf '%s' "$netraw" | awk -F/ '{print $1}')"
            txraw="$(printf '%s' "$netraw" | awk -F/ '{print $2}')"
            for i in "${!NODES[@]}"; do
                if [ "${CONTAINERS[i]:-}" = "$name" ]; then
                    STAT_CPU[i]="$(printf '%s' "$cpu" | tr -d '% ')"
                    STAT_MEM[i]="$(mem_to_mb "$usage")"
                    STAT_RX[i]="$(netio_to_bytes "$rxraw")"
                    STAT_TX[i]="$(netio_to_bytes "$txraw")"
                fi
            done
        done <"$WORKDIR/stats.txt"
    fi

    declare -a HEIGHT=() HEALTH=()
    for i in "${!NODES[@]}"; do HEIGHT[i]=""; HEALTH[i]="false"; done
    IS_LEADER=""; BFT_LEADER_VAL=""
    for i in "${!NODES[@]}"; do
        rc="$(cat "$WORKDIR/node${i}.rc" 2>/dev/null || echo 1)"
        if [ "$rc" = "0" ] && [ -s "$WORKDIR/node${i}.txt" ]; then
            HEALTH[i]="true"
            HEIGHT[i]="$(metric_value "$(cat "$WORKDIR/node${i}.txt")" "ledger_blockchain_height" || true)"
            if [ "$i" -lt "$ORDERER_COUNT" ]; then
                v="$(metric_value "$(cat "$WORKDIR/node${i}.txt")" "consensus_etcdraft_is_leader" || true)"
                [ "$v" = "1" ] && IS_LEADER="orderer$((i + 1))"
                vb="$(metric_value "$(cat "$WORKDIR/node${i}.txt")" "consensus_BFT_is_leader" || true)"
                [ "$vb" = "1" ] && IS_LEADER="orderer$((i + 1))"
                if [ -z "$BFT_LEADER_VAL" ]; then
                    BFT_LEADER_VAL="$(metric_value "$(cat "$WORKDIR/node${i}.txt")" "consensus_BFT_leader_id" || true)"
                fi
            fi
        else
            ENDPOINTS[i]=""
            HEIGHT[i]=""; HEALTH[i]="false"
        fi
    done

    LEADER_ID="$IS_LEADER"
    if [ -z "$LEADER_ID" ]; then
        case "$BFT_LEADER_VAL" in
            ''|*[!0-9]*) ;;
            *) if [ "$BFT_LEADER_VAL" -ge 1 ] && [ "$BFT_LEADER_VAL" -le "$ORDERER_COUNT" ]; then
                   LEADER_ID="orderer${BFT_LEADER_VAL}"
               fi ;;
        esac
    fi

    for i in "${!NODES[@]}"; do
        node="${NODES[i]}"
        case "$node" in
            orderer*) role="orderer" ;;
            *) role="peer" ;;
        esac
        row_ts="$OBS_TS"
        [ "$TS_BOUND" = "start" ] && row_ts="${NODE_TS[i]:-$OBS_TS}"
        printf '%s,%s,%s,%s,,%s,,,,%s,%s,%s,%s,%s\n' \
            "$row_ts" "$node" "$role" "${HEIGHT[i]:-}" "${HEALTH[i]:-false}" \
            "${STAT_CPU[i]:-}" "${STAT_MEM[i]:-}" "$LEADER_ID" "${STAT_RX[i]:-}" "${STAT_TX[i]:-}" >>"$METRICS_CSV"
    done

    DEADLINE_MS=$((CYCLE_START_MS + INTERVAL * 1000))
    while [ "$STOP" = "0" ] && [ "$(now_ms)" -lt "$DEADLINE_MS" ]; do sleep 0.1; done
done
exit 0
