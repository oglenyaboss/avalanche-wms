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

HEALTH=$(printf '{"healthy":true,"checks":{"%s":{"message":{"networking":{"percentConnected":0.75}}}}}' "$CHAIN")
check "health percent from chain check" "$(health_percent "$HEALTH" "$CHAIN")" "0.75"
check "health bool" "$(health_bool "$HEALTH")" "true"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
{
    echo "$NODE_METRIC_CSV_HEADER"
    echo "1000,val1,validator,10,100,true,,200,10,,,"
    echo "2000,val1,validator,25,100,true,,650,25,,,"
    echo "2000,obs1,observer,25,100,true,,650,25,,,"
} > "$TMP/m.csv"
OUT=$(polls_per_block_csv "$TMP/m.csv" val1)
case "$OUT" in
    *'"delta_blocks":15'*'"delta_polls":450'*'"polls_per_block":30.000000'*)
        echo "PASS: val1 polls_per_block delta" ;;
    *) echo "FAIL: val1 polls_per_block delta got=$OUT"; fail=1 ;;
esac

{
    echo "$NODE_METRIC_CSV_HEADER"
    echo "1000,val1,validator,10,100,true,,200,10,,,"
    echo "2000,val1,validator,10,100,true,,500,10,,,"
} > "$TMP/z.csv"
OUT=$(polls_per_block_csv "$TMP/z.csv" val1)
case "$OUT" in
    *'"polls_per_block":null'*) echo "PASS: zero delta_blocks -> null" ;;
    *) echo "FAIL: zero delta_blocks -> null got=$OUT"; fail=1 ;;
esac

exit $fail
