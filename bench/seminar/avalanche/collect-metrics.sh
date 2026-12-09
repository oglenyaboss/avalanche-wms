#!/usr/bin/env bash
# collect-metrics.sh — poll all 4 validators + observer into node-metrics.csv
# (schema from #117: ts_ms,node_id,role,height,connected_weight_pct,health_ok,
# peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id).
#
# Prometheus counters are selected strictly by label chain="<chainID>"
# (avalanche_snowman_*), never by metric prefix alone. If a node's first
# reachable /ext/metrics sample lacks a mandatory counter, collection fails
# loudly instead of writing misleading rows; a node that later dies (kill1)
# yields empty optional fields.
#
# Usage:
#   collect-metrics.sh --out node-metrics.csv --chain-id <BID> \
#     --url val1=http://127.0.0.1:PORT ... [--node-id val1=NodeID-...] \
#     [--interval 2] [--duration-sec 0] [--stop-file FILE]
# On SIGTERM/SIGINT (or stop-file) it writes <out>.polls.json with val1's
# polls_per_block from counter deltas (null when delta_blocks == 0).
set -u

NODE_METRIC_CSV_HEADER="ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id"

now_ms() {
    local v
    v="$(date +%s%3N 2>/dev/null || true)"
    case "$v" in
        *[!0-9]*|"") echo $(( $(date +%s) * 1000 )) ;;
        *) echo "$v" ;;
    esac
}

# metric_value <metrics_text> <metric_name> <chain_id>
# Prints the value of the first series whose label set contains chain="<id>".
metric_value() {
    local text="$1" metric="$2" chain_id="$3"
    printf '%s\n' "$text" | awk -v m="$metric" -v c="chain=\"${chain_id}\"" \
        'index($0, m"{") == 1 && index($0, c) > 0 {print $NF; exit}'
}

# health_percent <health_json_text> <chain_id> -> fraction 0..1 (empty if absent)
health_percent() {
    local text="$1" chain_id="$2"
    printf '%s' "$text" | jq -r --arg cid "$chain_id" '
        (.checks[$cid].message.networking.percentConnected)
        // ([.. | objects | select(has("percentConnected")) | .percentConnected] | first)
        // empty' 2>/dev/null
}

# health_bool <health_json_text> -> true/false
health_bool() {
    printf '%s' "$1" | jq -r '.healthy // false' 2>/dev/null || echo false
}

# polls_per_block_csv <csv_path> <node_id>
# Prints JSON {node_id,delta_blocks,delta_polls,polls_per_block|null} using
# first/last non-empty samples of the constant-alive validator (val1).
polls_per_block_csv() {
    local csv="$1" node_id="$2"
    awk -v node="$node_id" '
        BEGIN {FS=","; polls=0; blocks=0; fp=""; lp=""; fb=""; lb=""}
        NR==1 {for (i=1;i<=NF;i++) {col[$i]=i}; next}
        {
            if ($col["node_id"] != node) next
            p=$col["polls_total"]; a=$col["accepted_blocks_total"]
            if (a == "") a=$col["height"]
            if (p == "" || a == "") next
            if (!polls) {fp=p; fb=a}
            lp=p; lb=a; polls++
        }
        END {
            if (!polls) {printf "{\"node_id\":\"%s\",\"delta_blocks\":null,\"delta_polls\":null,\"polls_per_block\":null}\n", node; exit}
            db=lb-fb; dp=lp-fp
            if (db == 0) printf "{\"node_id\":\"%s\",\"delta_blocks\":0,\"delta_polls\":%d,\"polls_per_block\":null}\n", node, dp
            else printf "{\"node_id\":\"%s\",\"delta_blocks\":%d,\"delta_polls\":%d,\"polls_per_block\":%f}\n", node, db, dp, dp/db
        }' "$csv"
}

collect_main() {
    local out="" chain_id="" interval=2 duration_sec=0 stop_file=""
    local -a names=() urls=()
    local -A node_ids=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --out) out="$2"; shift 2 ;;
            --chain-id) chain_id="$2"; shift 2 ;;
            --interval) interval="$2"; shift 2 ;;
            --duration-sec) duration_sec="$2"; shift 2 ;;
            --stop-file) stop_file="$2"; shift 2 ;;
            --url) names+=("${2%%=*}"); urls+=("${2#*=}"); shift 2 ;;
            --node-id) node_ids["${2%%=*}"]="${2#*=}"; shift 2 ;;
            *) echo "collect-metrics.sh: unknown arg $1" >&2; return 2 ;;
        esac
    done
    [ -n "$out" ] || { echo "collect-metrics.sh: --out required" >&2; return 2; }
    [ -n "$chain_id" ] || { echo "collect-metrics.sh: --chain-id required" >&2; return 2; }
    [ "${#urls[@]}" -ge 1 ] || { echo "collect-metrics.sh: at least one --url required" >&2; return 2; }
    command -v jq >/dev/null 2>&1 || { echo "collect-metrics.sh: jq required" >&2; return 2; }
    command -v curl >/dev/null 2>&1 || { echo "collect-metrics.sh: curl required" >&2; return 2; }

    local -A seen_ok=()
    local finished=0
    finish() {
        finished=1
        polls_per_block_csv "$out" "${node_ids[val1]:-val1}" > "${out}.polls.json" 2>/dev/null || true
    }
    trap finish TERM INT

    printf '%s\n' "$NODE_METRIC_CSV_HEADER" > "$out"
    local start_ms; start_ms="$(now_ms)"
    while [ "$finished" = "0" ]; do
        if [ -n "$stop_file" ] && [ -f "$stop_file" ]; then
            break
        fi
        if [ "$duration_sec" -gt 0 ]; then
            local elapsed_ms=$(( $(now_ms) - start_ms ))
            [ "$elapsed_ms" -ge $((duration_sec * 1000)) ] && break
        fi
        local i
        for i in "${!names[@]}"; do
            local name="${names[$i]}" url="${urls[$i]}"
            local role="validator"
            [ "$name" = "obs1" ] && role="observer"
            local node_id="${node_ids[$name]:-$name}"
            local ts; ts="$(now_ms)"
            local metrics_text="" health_text=""
            metrics_text="$(curl -s -m 3 "${url}/ext/metrics" 2>/dev/null || true)"
            health_text="$(curl -s -m 3 "${url}/ext/health" 2>/dev/null || true)"

            local height="" acc="" ps="" pf="" polls=""
            if [ -n "$metrics_text" ]; then
                height="$(metric_value "$metrics_text" avalanche_snowman_last_accepted_height "$chain_id")"
                acc="$(metric_value "$metrics_text" avalanche_snowman_blks_accepted_count "$chain_id")"
                ps="$(metric_value "$metrics_text" avalanche_snowman_polls_successful "$chain_id")"
                pf="$(metric_value "$metrics_text" avalanche_snowman_polls_failed "$chain_id")"
                if [ -z "$height" ] || [ -z "$acc" ] || [ -z "$ps" ] || [ -z "$pf" ]; then
                    if [ -z "${seen_ok[$name]:-}" ]; then
                        echo "collect-metrics.sh: mandatory counters missing for ${name} chain=${chain_id} (height='${height}' accepted='${acc}' polls_succ='${ps}' polls_fail='${pf}')" >&2
                        return 1
                    fi
                else
                    seen_ok["$name"]=1
                    polls=$((ps + pf))
                fi
            fi

            local healthy="false" pct=""
            if [ -n "$health_text" ]; then
                healthy="$(health_bool "$health_text")"
                local frac
                frac="$(health_percent "$health_text" "$chain_id")"
                if [ -n "$frac" ]; then
                    pct="$(printf '%s' "$frac" | awk '{printf "%g", $1*100}')"
                fi
            fi
            printf '%s,%s,%s,%s,%s,%s,,%s,%s,,,\n' \
                "$ts" "$node_id" "$role" "$height" "$pct" "$healthy" "$polls" "$acc" >> "$out"
        done
        sleep "$interval"
    done
    polls_per_block_csv "$out" "${node_ids[val1]:-val1}" > "${out}.polls.json" 2>/dev/null || true
    trap - TERM INT
    return 0
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
    collect_main "$@"
    exit $?
fi
