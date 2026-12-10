#!/usr/bin/env bash
# collect-metrics.sh — poll all validators + observer into node-metrics.csv
# (14-column schema: ts_ms,node_id,role,height,connected_weight_pct,health_ok,
# peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id,
# net_rx_bytes,net_tx_bytes). cpu/mem/net come from one bounded
# `docker stats --no-stream` snapshot per cycle, concurrent with the RPC
# scans; each row is timestamped at its own height scrape (see
# fetch_node), never backdated to cycle start nor delayed to stats
# completion; the next cycle is scheduled against the interval budget
# instead of sleeping a full interval after the reads.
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
# --container <name>=<container> maps a node to its container for
# docker stats attribution (repeatable; --dynamic also registers stats).
# When a dynamic container has no published port, its URL is cleared for
# that cycle (never reuse a stale port) and it is written unreachable.
# On SIGTERM/SIGINT (or stop-file) it writes <out>.polls.json with val1's
# polls_per_block from counter deltas (null when delta_blocks == 0).
set -u

NODE_METRIC_CSV_HEADER="ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id,net_rx_bytes,net_tx_bytes"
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

# mem_to_mb "123.4MiB" -> MB numeric (empty on unknown unit)
mem_to_mb() {
    local v="$1" num unit
    num="$(printf '%s' "$v" | sed 's/[^0-9.]//g')"; unit="$(printf '%s' "$v" | tr -d ' ' | sed 's/[0-9.]//g')"
    [ -n "$num" ] || return 0
    awk -v n="$num" -v u="$unit" 'BEGIN{
        if (u=="GiB") printf "%g", n*1024
        else if (u=="MiB") printf "%g", n
        else if (u=="KiB") printf "%g", n/1024
        else if (u=="B") printf "%g", n/1048576
    }'
}

# bytes_to_int "12.3kB" -> integer bytes via %.0f (awk %d clips >=2^31
# and truncates FP, e.g. 4.1MB -> 4099999). Strict parse: the whole
# trimmed string must be <number><known-unit> (SI kB/MB/GB/TB or binary
# KiB/MiB/GiB/TiB, kept distinct); malformed/unsupported -> empty.
bytes_to_int() {
    local v num unit
    v="$(printf '%s' "$1" | tr -d '[:space:]')"
    case "$v" in *[!0-9.A-Za-z]*|"") return 0 ;; esac
    num="$(printf '%s' "$v" | sed 's/[^0-9.]//g')"
    unit="$(printf '%s' "$v" | sed 's/^[0-9.]*//')"
    case "$num" in ''|.*|*.*.*|*.) return 0 ;; esac
    [ "$num$unit" = "$v" ] || return 0
    awk -v n="$num" -v u="$unit" 'BEGIN{
        if (u=="B") printf "%.0f", n
        else if (u=="kB") printf "%.0f", n*1000
        else if (u=="MB") printf "%.0f", n*1000000
        else if (u=="GB") printf "%.0f", n*1000000000
        else if (u=="TB") printf "%.0f", n*1000000000000
        else if (u=="KiB") printf "%.0f", n*1024
        else if (u=="MiB") printf "%.0f", n*1048576
        else if (u=="GiB") printf "%.0f", n*1073741824
        else if (u=="TiB") printf "%.0f", n*1099511627776
    }'
}

# netio_to_bytes "1.23 MB / 4.56 MB" -> "<rx>|<tx>" (empty fields on failure)
netio_to_bytes() {
    local io="$1" rx tx
    rx="$(printf '%s' "$io" | awk -F/ '{print $1}')"
    tx="$(printf '%s' "$io" | awk -F/ '{print $2}')"
    printf '%s|%s' "$(bytes_to_int "$rx")" "$(bytes_to_int "$tx")"
}

# fetch_node <url> <chain_id> <outfile>
# Writes "<status>|<height>|<pct>|<healthy>|<polls>|<accepted>|<ts_ms>"
# (pipe: bash read with tab IFS would collapse empty fields) where
# status ∈ ok|unreachable|malformed. ts_ms is captured at this node's
# own height scrape — immediately when the /ext/metrics request
# completes, before health parsing and before any unrelated wait
# (e.g. docker stats) — so a pre-stop height can never be timestamped
# into the outage window by stats latency.
fetch_node() {
    local url="$1" chain_id="$2" outfile="$3"
    local metrics_text="" health_text=""
    metrics_text="$(curl -s -m 3 "${url}/ext/metrics" 2>/dev/null || true)"
    local scrape_ts; scrape_ts="$(now_ms)"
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
        printf 'unreachable||%s|%s|||%s\n' "$pct" "$healthy" "$scrape_ts" > "$outfile"
        return 0
    fi
    local height acc ps pf
    height="$(metric_value "$metrics_text" avalanche_snowman_last_accepted_height "$chain_id")"
    acc="$(metric_value "$metrics_text" avalanche_snowman_blks_accepted_count "$chain_id")"
    ps="$(metric_value "$metrics_text" avalanche_snowman_polls_successful "$chain_id")"
    pf="$(metric_value "$metrics_text" avalanche_snowman_polls_failed "$chain_id")"
    if [ -z "$height" ] || [ -z "$acc" ] || [ -z "$ps" ] || [ -z "$pf" ]; then
        printf 'malformed||%s|%s|||%s\n' "$pct" "$healthy" "$scrape_ts" > "$outfile"
        return 0
    fi
    printf 'ok|%s|%s|%s|%s|%s|%s\n' "$height" "$pct" "$healthy" $((ps + pf)) "$acc" "$scrape_ts" > "$outfile"
}

collect_main() {
    local out="" chain_id="" interval=1 duration_sec=0 stop_file=""
    local -a names=() urls=()
    local -A dyn_container=() node_ids=() node_container=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --out) out="$2"; shift 2 ;;
            --chain-id) chain_id="$2"; shift 2 ;;
            --interval) interval="$2"; shift 2 ;;
            --duration-sec) duration_sec="$2"; shift 2 ;;
            --stop-file) stop_file="$2"; shift 2 ;;
            --url) names+=("${2%%=*}"); urls+=("${2#*=}"); shift 2 ;;
            --dynamic) dyn_container["${2%%=*}"]="${2#*=}"; node_container["${2%%=*}"]="${2#*=}"; shift 2 ;;
            --container) node_container["${2%%=*}"]="${2#*=}"; shift 2 ;;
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

        local cycle_start_ms
        cycle_start_ms="$(now_ms)"  # scheduling budget anchor only; rows are timestamped after reads

        # Re-resolve dynamic published ports (post-restart remap). A node
        # whose container publishes nothing gets its URL cleared this
        # cycle — never reuse the previous port (stale-URL trap).
        local i
        for i in "${!names[@]}"; do
            local nm="${names[$i]}"
            if [ -n "${dyn_container[$nm]:-}" ]; then
                local port
                port="$(timeout -k 2s 5s docker port "${dyn_container[$nm]}" 9650 2>/dev/null | head -n 1 | sed 's/.*://' || true)"
                case "$port" in
                    *[!0-9]*|"") urls[$i]="" ;;
                    *) urls[$i]="http://127.0.0.1:${port}" ;;
                esac
            fi
        done

        # One bounded docker stats snapshot per cycle, concurrent with the
        # RPC scans below (a serialized snapshot stretched the live cycle
        # to ~3.2s at a 1s interval). Exit is tracked: a failed/timed-out
        # snapshot leaves this cycle's stats fields empty (preserved
        # behavior) and never fails the cycle.
        local -A stat_cpu=() stat_mem=() stat_rx=() stat_tx=()
        local stats_pid="" stats_rc=0 stats_file="$tmpdir/stats.txt"
        : > "$stats_file"
        if [ "${#node_container[@]}" -gt 0 ] && command -v docker >/dev/null 2>&1; then
            local -a stats_containers=()
            for i in "${!names[@]}"; do
                [ -n "${node_container[${names[$i]}]:-}" ] && stats_containers+=("${node_container[${names[$i]}]}")
            done
            if [ "${#stats_containers[@]}" -gt 0 ]; then
                ( timeout -k 2s 5s docker stats --no-stream --format '{{.Name}}|{{.CPUPerc}}|{{.MemUsage}}|{{.NetIO}}' "${stats_containers[@]}" >"$stats_file" 2>/dev/null ) &
                stats_pid=$!
            fi
        fi

        # Parallel fetch: a dead node's timeouts must not delay others.
        # fetch_start is the fallback row ts for fetchers that do not
        # report their own scrape ts (request-boundary start).
        local -a pids=()
        local -A fetch_start=()
        for i in "${!names[@]}"; do
            if [ -z "${urls[$i]:-}" ]; then
                # Cleared dynamic endpoint: detection time is now.
                printf 'unreachable||%s|%s|||%s\n' "" "false" "$(now_ms)" > "$tmpdir/$i.tsv"
            else
                fetch_start[$i]="$(now_ms)"
                fetch_node "${urls[$i]}" "$chain_id" "$tmpdir/$i.tsv" &
                pids+=($!)
            fi
        done
        for i in "${!pids[@]}"; do
            wait "${pids[$i]}" 2>/dev/null || true
        done

        if [ -n "$stats_pid" ]; then
            wait "$stats_pid" 2>/dev/null || stats_rc=$?
            if [ "$stats_rc" = "0" ] && [ -s "$stats_file" ]; then
                local sname scpu smem snetio srx stx susage
                while IFS='|' read -r sname scpu smem snetio; do
                    [ -n "$sname" ] || continue
                    susage="$(printf '%s' "$smem" | awk '{print $1}')"
                    IFS='|' read -r srx stx < <(netio_to_bytes "$snetio")
                    for i in "${!names[@]}"; do
                        if [ "${node_container[${names[$i]}]:-}" = "$sname" ]; then
                            stat_cpu["${names[$i]}"]="$(printf '%s' "$scpu" | tr -d '% ')"
                            stat_mem["${names[$i]}"]="$(mem_to_mb "$susage")"
                            stat_rx["${names[$i]}"]="$srx"
                            stat_tx["${names[$i]}"]="$stx"
                        fi
                    done
                done < "$stats_file"
            fi
            stats_pid=""
        fi

        local cycle_failed=0
        for i in "${!names[@]}"; do
            local name="${names[$i]}"
            local role="validator"
            [ "$name" = "obs1" ] && role="observer"
            local node_id="${node_ids[$name]:-$name}"
            local ts=""
            local status="" height="" pct="" healthy="false" polls="" acc="" node_ts=""
            IFS='|' read -r status height pct healthy polls acc node_ts < "$tmpdir/$i.tsv" || true
            ts="${node_ts:-${fetch_start[$i]:-$(now_ms)}}"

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

            printf '%s,%s,%s,%s,%s,%s,,%s,%s,%s,%s,,%s,%s\n' \
                "$ts" "$node_id" "$role" "$height" "$pct" "$healthy" "$polls" "$acc" \
                "${stat_cpu[$name]:-}" "${stat_mem[$name]:-}" "${stat_rx[$name]:-}" "${stat_tx[$name]:-}" >> "$out"
        done

        if [ "$cycle_failed" = "1" ]; then
            collect_rc=1
            break
        fi
        # Schedule against the interval budget: sleep only the remainder
        # (nothing when the reads already overran), so the cadence stays
        # ~interval instead of interval+work.
        local cycle_end_ms interval_ms sleep_ms
        cycle_end_ms="$(now_ms)"
        interval_ms="$(awk -v s="$interval" 'BEGIN {printf "%d", s*1000}')"
        sleep_ms=$(( interval_ms - (cycle_end_ms - cycle_start_ms) ))
        if [ "$sleep_ms" -gt 0 ]; then
            sleep "$(awk -v m="$sleep_ms" 'BEGIN {printf "%.3f", m/1000}')"
        fi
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
