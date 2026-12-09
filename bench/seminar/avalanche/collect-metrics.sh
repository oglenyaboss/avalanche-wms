#!/usr/bin/env bash
# collect-metrics.sh — poll all 4 validators + observer into node-metrics.csv
# (schema from #117: ts_ms,node_id,role,height,connected_weight_pct,health_ok,
# peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id).
#
# Prometheus counters are selected strictly by label chain="<chainID>"
# (avalanche_snowman_*), never by metric prefix alone. Connected weight comes
# only from the tracked subnet chain's own health check — never substituted
# from another chain.
#
# Sampling is parallel per cycle (a dead val4's curl timeouts must not delay
# obs1 samples inside a 6s kill window). Node IDs written are the stable
# names (val1..val4, obs1) that downstream aggregation selects on; real
# staking NodeIDs are carried in manifest platform_meta for audit.
#
# Failure policy:
#   - node unreachable (no metrics body): row with empty counters (kill1
#     outage). Before the node's first good sample, >15 unreachable cycles
#     fail collection.
#   - node reachable but mandatory counters missing (malformed scrape):
#     tolerated for <5 consecutive cycles (restart bootstrap window), then
#     collection fails loudly instead of writing misleading rows.
#
# Usage:
#   collect-metrics.sh --out node-metrics.csv --chain-id <BID> \
#     --url val1=http://127.0.0.1:PORT ... \
#     [--dynamic val4=<container>] [--interval 1] [--duration-sec 0] \
#     [--stop-file FILE]
# --dynamic re-resolves the node's published loopback port every cycle
# (Docker reassigns it on container restart, e.g. kill1-cycle start).
# On SIGTERM/SIGINT (or stop-file) it writes <out>.polls.json with val1's
# polls_per_block from counter deltas (null when delta_blocks == 0).
set -u

NODE_METRIC_CSV_HEADER="ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id"
MALFORMED_FAIL_STREAK="${COLLECT_MALFORMED_FAIL_STREAK:-5}"
UNREACHABLE_FAIL_STREAK="${COLLECT_UNREACHABLE_FAIL_STREAK:-15}"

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

# health_percent <health_json_text> <chain_id> -> fraction 0..1 (empty if the
# tracked chain's own networking reading is absent; never another chain's).
health_percent() {
    local text="$1" chain_id="$2"
    printf '%s' "$text" | jq -r --arg cid "$chain_id" \
        '.checks[$cid].message.networking.percentConnected // empty' 2>/dev/null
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

# fetch_node <url> <chain_id> <outfile>
# Writes "<status>|<height>|<pct>|<healthy>|<polls>|<accepted>" (pipe:
# bash read with tab IFS would collapse empty fields) where
# status ∈ ok|unreachable|malformed.
fetch_node() {
    local url="$1" chain_id="$2" outfile="$3"
    local metrics_text="" health_text=""
    metrics_text="$(curl -s -m 3 "${url}/ext/metrics" 2>/dev/null || true)"
    health_text="$(curl -s -m 3 "${url}/ext/health" 2>/dev/null || true)"
    local healthy="false" pct=""
    if [ -n "$health_text" ]; then
        healthy="$(health_bool "$health_text")"
        local frac
        frac="$(health_percent "$health_text" "$chain_id")"
        if [ -n "$frac" ]; then
            pct="$(printf '%s' "$frac" | awk '{printf "%g", $1*100}')"
        fi
    fi
    if [ -z "$metrics_text" ]; then
        printf 'unreachable||%s|%s||\n' "$pct" "$healthy" > "$outfile"
        return 0
    fi
    local height acc ps pf
    height="$(metric_value "$metrics_text" avalanche_snowman_last_accepted_height "$chain_id")"
    acc="$(metric_value "$metrics_text" avalanche_snowman_blks_accepted_count "$chain_id")"
    ps="$(metric_value "$metrics_text" avalanche_snowman_polls_successful "$chain_id")"
    pf="$(metric_value "$metrics_text" avalanche_snowman_polls_failed "$chain_id")"
    if [ -z "$height" ] || [ -z "$acc" ] || [ -z "$ps" ] || [ -z "$pf" ]; then
        printf 'malformed||%s|%s||\n' "$pct" "$healthy" > "$outfile"
        return 0
    fi
    printf 'ok|%s|%s|%s|%s|%s\n' "$height" "$pct" "$healthy" $((ps + pf)) "$acc" > "$outfile"
}

collect_main() {
    local out="" chain_id="" interval=1 duration_sec=0 stop_file=""
    local -a names=() urls=()
    local -A dyn_container=() node_ids=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --out) out="$2"; shift 2 ;;
            --chain-id) chain_id="$2"; shift 2 ;;
            --interval) interval="$2"; shift 2 ;;
            --duration-sec) duration_sec="$2"; shift 2 ;;
            --stop-file) stop_file="$2"; shift 2 ;;
            --url) names+=("${2%%=*}"); urls+=("${2#*=}"); shift 2 ;;
            --dynamic) dyn_container["${2%%=*}"]="${2#*=}"; shift 2 ;;
            --node-id) node_ids["${2%%=*}"]="${2#*=}"; shift 2 ;;
            *) echo "collect-metrics.sh: unknown arg $1" >&2; return 2 ;;
        esac
    done
    [ -n "$out" ] || { echo "collect-metrics.sh: --out required" >&2; return 2; }
    [ -n "$chain_id" ] || { echo "collect-metrics.sh: --chain-id required" >&2; return 2; }
    [ "${#urls[@]}" -ge 1 ] || { echo "collect-metrics.sh: at least one --url required" >&2; return 2; }
    command -v jq >/dev/null 2>&1 || { echo "collect-metrics.sh: jq required" >&2; return 2; }
    command -v curl >/dev/null 2>&1 || { echo "collect-metrics.sh: curl required" >&2; return 2; }

    local tmpdir
    tmpdir="$(mktemp -d)"
    local -A seen_ok=() malformed_streak=() unreachable_streak=()
    local finished=0 collect_rc=0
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

        # Re-resolve dynamic published ports (post-restart remap).
        local i
        for i in "${!names[@]}"; do
            local nm="${names[$i]}"
            if [ -n "${dyn_container[$nm]:-}" ]; then
                local port
                port="$(timeout -k 2s 5s docker port "${dyn_container[$nm]}" 9650 2>/dev/null | head -n 1 | sed 's/.*://' || true)"
                case "$port" in
                    *[!0-9]*|"") ;;
                    *) urls[$i]="http://127.0.0.1:${port}" ;;
                esac
            fi
        done

        # Parallel fetch: a dead node's timeouts must not delay others.
        local -a pids=()
        for i in "${!names[@]}"; do
            fetch_node "${urls[$i]}" "$chain_id" "$tmpdir/$i.tsv" &
            pids+=($!)
        done
        for i in "${!pids[@]}"; do
            wait "${pids[$i]}" 2>/dev/null || true
        done

        local cycle_failed=0
        for i in "${!names[@]}"; do
            local name="${names[$i]}"
            local role="validator"
            [ "$name" = "obs1" ] && role="observer"
            local node_id="${node_ids[$name]:-$name}"
            local ts; ts="$(now_ms)"
            local status="" height="" pct="" healthy="false" polls="" acc=""
            IFS='|' read -r status height pct healthy polls acc < "$tmpdir/$i.tsv" || true

            case "$status" in
                ok)
                    seen_ok["$name"]=1
                    malformed_streak["$name"]=0
                    unreachable_streak["$name"]=0
                    ;;
                malformed)
                    malformed_streak["$name"]=$(( ${malformed_streak[$name]:-0} + 1 ))
                    if [ -z "${seen_ok[$name]:-}" ] || [ "${malformed_streak[$name]}" -ge "$MALFORMED_FAIL_STREAK" ]; then
                        echo "collect-metrics.sh: mandatory counters missing on reachable ${name} (streak=${malformed_streak[$name]})" >&2
                        cycle_failed=1
                    fi
                    ;;
                *)
                    if [ -z "${seen_ok[$name]:-}" ]; then
                        unreachable_streak["$name"]=$(( ${unreachable_streak[$name]:-0} + 1 ))
                        if [ "${unreachable_streak[$name]}" -ge "$UNREACHABLE_FAIL_STREAK" ]; then
                            echo "collect-metrics.sh: ${name} unreachable before first good sample (streak=${unreachable_streak[$name]})" >&2
                            cycle_failed=1
                        fi
                    fi
                    ;;
            esac

            printf '%s,%s,%s,%s,%s,%s,,%s,%s,,,\n' \
                "$ts" "$node_id" "$role" "$height" "$pct" "$healthy" "$polls" "$acc" >> "$out"
        done

        if [ "$cycle_failed" = "1" ]; then
            collect_rc=1
            break
        fi
        sleep "$interval"
    done
    polls_per_block_csv "$out" "${node_ids[val1]:-val1}" > "${out}.polls.json" 2>/dev/null || true
    trap - TERM INT
    rm -rf "$tmpdir"
    return $collect_rc
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
    collect_main "$@"
    exit $?
fi
