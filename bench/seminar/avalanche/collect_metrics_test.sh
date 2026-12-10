#!/usr/bin/env bash
# Unit tests for collect-metrics.sh pure parsers (sourced, main not run).
set -u
cd "$(dirname "$0")"
# shellcheck disable=SC1091
source ./collect-metrics.sh

fail=0
check() {
    local desc="$1" got="$2" want="$3"
    if [ "$got" = "$want" ]; then
        echo "PASS: $desc"
    else
        echo "FAIL: $desc got='$got' want='$want'"
        fail=1
    fi
}

CHAIN="2oYxKEK7WLJXCBAVKDqy2r6JCEjE8FWMzShJ8CqQb4gYqKQ2z3"
OTHER="11111111111111111111111111111111111111111111111LpoYY"
METRICS=$(cat <<EOF
# HELP avalanche_snowman_polls_successful x
avalanche_snowman_polls_successful{chain="${OTHER}"} 9999
avalanche_snowman_polls_successful{chain="${CHAIN}"} 120
avalanche_snowman_polls_failed{chain="${OTHER}"} 9999
avalanche_snowman_polls_failed{chain="${CHAIN}"} 30
avalanche_snowman_blks_accepted_count{chain="${OTHER}"} 9999
avalanche_snowman_blks_accepted_count{chain="${CHAIN}"} 42
avalanche_snowman_last_accepted_height{chain="${CHAIN}"} 42
EOF
)

check "polls_successful only selected chain" "$(metric_value "$METRICS" avalanche_snowman_polls_successful "$CHAIN")" "120"
check "polls_failed only selected chain" "$(metric_value "$METRICS" avalanche_snowman_polls_failed "$CHAIN")" "30"
check "accepted only selected chain" "$(metric_value "$METRICS" avalanche_snowman_blks_accepted_count "$CHAIN")" "42"
check "missing metric empty" "$(metric_value "$METRICS" avalanche_snowman_blks_built "$CHAIN")" ""

HEALTH=$(printf '{"healthy":true,"checks":{"P":{"message":{"networking":{"percentConnected":1}}},"%s":{"message":{"networking":{"percentConnected":0.75}}}}}' "$CHAIN")
check "health percent from tracked chain only" "$(health_percent "$HEALTH" "$CHAIN")" "0.75"
check "health percent missing tracked chain -> empty (no substitution)" "$(health_percent '{"healthy":true,"checks":{"P":{"message":{"networking":{"percentConnected":1}}}}}' "$CHAIN")" ""
check "health bool" "$(health_bool "$HEALTH")" "true"

# fetch_node classification against a stub HTTP server (files under ext/).
SRVROOT=$(mktemp -d)
mkdir -p "$SRVROOT/ext"
printf '%s\n' "$METRICS" > "$SRVROOT/ext/metrics"
printf '%s' "$HEALTH" > "$SRVROOT/ext/health"
python3 -m http.server 18965 --bind 127.0.0.1 --directory "$SRVROOT" >/dev/null 2>&1 &
SRV_PID=$!
sleep 1
fetch_node "http://127.0.0.1:18965" "$CHAIN" "$SRVROOT/out.tsv"
OUT=$(cat "$SRVROOT/out.tsv")
case "$OUT" in
    ok*) echo "PASS: fetch ok classification" ;;
    *) echo "FAIL: fetch ok classification got=$OUT"; fail=1 ;;
esac
printf 'avalanche_snowman_last_accepted_height{chain="%s"} 5\n' "$CHAIN" > "$SRVROOT/ext/metrics"
fetch_node "http://127.0.0.1:18965" "$CHAIN" "$SRVROOT/out.tsv"
OUT=$(cat "$SRVROOT/out.tsv")
case "$OUT" in
    malformed*) echo "PASS: fetch malformed classification" ;;
    *) echo "FAIL: fetch malformed classification got=$OUT"; fail=1 ;;
esac
fetch_node "http://127.0.0.1:1" "$CHAIN" "$SRVROOT/out.tsv"
OUT=$(cat "$SRVROOT/out.tsv")
case "$OUT" in
    unreachable*) echo "PASS: fetch unreachable classification" ;;
    *) echo "FAIL: fetch unreachable classification got=$OUT"; fail=1 ;;
esac
# Field alignment regression: empty fields must not shift (tab IFS collapses).
fetch_node "http://127.0.0.1:1" "$CHAIN" "$SRVROOT/out.tsv"
IFS='|' read -r _st _h _pct _health _polls _acc _ts < "$SRVROOT/out.tsv"
check "unreachable row alignment height empty" "$_h" ""
check "unreachable row alignment healthy field" "$_health" "false"
case "$_ts" in *[!0-9]*|"") echo "FAIL: unreachable scrape ts numeric got='$_ts'"; fail=1 ;; *) echo "PASS: unreachable scrape ts numeric" ;; esac
kill $SRV_PID 2>/dev/null || true
rm -rf "$SRVROOT"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
{
    echo "$NODE_METRIC_CSV_HEADER"
    echo "1000,val1,validator,10,100,true,,200,10,1.5,10,,100,200"
    echo "2000,val1,validator,25,100,true,,650,25,2,20,,300,400"
    echo "2000,obs1,observer,25,100,true,,650,25,2,20,,300,400"
} > "$TMP/m.csv"
OUT=$(polls_per_block_csv "$TMP/m.csv" val1)
case "$OUT" in
    *'"delta_blocks":15'*'"delta_polls":450'*'"polls_per_block":30.000000'*)
        echo "PASS: val1 polls_per_block delta" ;;
    *) echo "FAIL: val1 polls_per_block delta got=$OUT"; fail=1 ;;
esac

{
    echo "$NODE_METRIC_CSV_HEADER"
    echo "1000,val1,validator,10,100,true,,200,10,1.5,10,,100,200"
    echo "2000,val1,validator,10,100,true,,500,10,1,1,,1,1"
} > "$TMP/z.csv"
OUT=$(polls_per_block_csv "$TMP/z.csv" val1)
case "$OUT" in
    *'"polls_per_block":null'*) echo "PASS: zero delta_blocks -> null" ;;
    *) echo "FAIL: zero delta_blocks -> null got=$OUT"; fail=1 ;;
esac

check "header has 14 columns" "$(printf '%s' "$NODE_METRIC_CSV_HEADER" | awk -F, '{print NF}')" "14"
check "mem_to_mb MiB" "$(mem_to_mb '12.5MiB')" "12.5"
check "mem_to_mb GiB" "$(mem_to_mb '1.5GiB')" "1536"
check "netio bytes" "$(netio_to_bytes '1.5MB / 2kB')" "1500000|2000"
check "netio zero" "$(netio_to_bytes '0B / 0B')" "0|0"
check "bytes 3GB not clipped by %d" "$(bytes_to_int '3GB')" "3000000000"
check "bytes 4.1MB FP rounds not truncates" "$(bytes_to_int '4.1MB')" "4100000"
check "bytes 1.5kB" "$(bytes_to_int '1.5kB')" "1500"
check "bytes binary KiB distinct" "$(bytes_to_int '2KiB')" "2048"
check "bytes binary MiB distinct" "$(bytes_to_int '1MiB')" "1048576"
check "bytes binary GiB distinct" "$(bytes_to_int '1GiB')" "1073741824"
check "bytes unsupported unit empty" "$(bytes_to_int '12XB')" ""
check "bytes malformed alpha empty" "$(bytes_to_int 'abc')" ""
check "bytes malformed two dots empty" "$(bytes_to_int '1.2.3MB')" ""
check "bytes missing unit empty" "$(bytes_to_int '12')" ""
check "bytes empty empty" "$(bytes_to_int '')" ""
check "netio GB/MB live-smoke values" "$(netio_to_bytes '3GB / 4.1MB')" "3000000000|4100000"

exit $fail
