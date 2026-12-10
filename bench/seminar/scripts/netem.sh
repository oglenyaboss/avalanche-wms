#!/usr/bin/env bash
set -u

DRY_RUN=0
IFACE="${NETEM_IFACE:-eth0}"
PING_COUNT="${NETEM_PING_COUNT:-5}"
PING_TIMEOUT="${NETEM_PING_TIMEOUT_SEC:-2}"
TIMEOUT_GRACE_SEC="${NETEM_TIMEOUT_GRACE_SEC:-5}"

usage() {
    echo "usage: netem.sh [--dry-run] apply-rtt50 <sidecars...> | apply-slow200 <slow> <peer> | clear <sidecars...> | kill1-cycle <target> <peer> <trace_start_file> <offset_sec> <duration_sec> <out_fault_json> | kill2-cycle <target1> <target2> <peer> <trace_start_file> <offset_sec> <duration_sec> <out_fault_json> --target1-id <id> --target2-id <id> --project <project>" >&2
    exit 2
}

now_ms() {
    local v
    v="$(date +%s%3N 2>/dev/null || true)"
    case "$v" in
        *[!0-9]*|"")
            echo $(( $(date +%s) * 1000 ))
            ;;
        *)
            echo "$v"
            ;;
    esac
}

bounded() {
    local secs="$1"
    shift
    if ! command -v timeout >/dev/null 2>&1; then
        echo "netem.sh: GNU timeout is required for bounded execution" >&2
        return 127
    fi
    timeout -k "${TIMEOUT_GRACE_SEC}s" "${secs}s" "$@"
}

docker_exec_bounded() {
    local secs="${KILL1_DOCKER_TIMEOUT_SEC:-30}"
    bounded "$secs" docker exec "$@"
}

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

json_array() {
    local out="" item
    for item in "$@"; do
        if [ -n "$out" ]; then
            out="${out},"
        fi
        out="${out}\"$(json_escape "$item")\""
    done
    printf '[%s]' "$out"
}

ping_avg_ms() {
    local src="$1" dst="$2" out avg
    out="$(bounded 30 docker exec "$src" ping -c "$PING_COUNT" -W "$PING_TIMEOUT" "$dst" 2>/dev/null)" || return 1
    avg="$(printf '%s\n' "$out" | sed -n 's/.*rtt min\/avg\/max\/mdev = [0-9.]*\/\([0-9.]*\)\/.*/\1/p' | head -n 1)"
    if [ -z "$avg" ]; then
        avg="$(printf '%s\n' "$out" | sed -n 's/.*time=\([0-9.]*\) ms.*/\1/p' | awk '{s+=$1; n++} END {if (n>0) printf "%d", s/n}')"
    fi
    if [ -z "$avg" ]; then
        return 1
    fi
    printf '%s' "$avg" | awk '{printf "%d", $1 + 0.5}'
}

emit_netem_json() {
    local fault_type="$1" delay_ms="$2" expected_rtt="$3" before="$4" during="$5" after="$6" error_msg="$7"
    shift 7
    local sidecars_json error_json
    sidecars_json="$(json_array "$@")"
    if [ -n "$error_msg" ]; then
        error_json="\"$(json_escape "$error_msg")\""
    else
        error_json="null"
    fi
    local json
    json="$(printf '{"fault_type":"%s","dry_run":%s,"netem_delay_ms":%s,"netem_expected_rtt_added_ms":%s,"netem_rtt_before_ms":%s,"netem_rtt_during_ms":%s,"netem_rtt_after_ms":%s,"error":%s,"netem_sidecars":%s}' \
        "$(json_escape "$fault_type")" "$([ "$DRY_RUN" = "1" ] && echo true || echo false)" \
        "$([ -n "$delay_ms" ] && echo "$delay_ms" || echo null)" \
        "$([ -n "$expected_rtt" ] && echo "$expected_rtt" || echo null)" \
        "$([ -n "$before" ] && echo "$before" || echo null)" \
        "$([ -n "$during" ] && echo "$during" || echo null)" \
        "$([ -n "$after" ] && echo "$after" || echo null)" \
        "$error_json" \
        "$sidecars_json")"
    printf '%s\n' "$json"
    if [ -n "${NETEM_FAULT_JSON:-}" ] && [ "$DRY_RUN" != "1" ]; then
        printf '%s\n' "$json" >"$NETEM_FAULT_JSON"
    fi
}

tc_replace() {
    local sidecar="$1" delay_ms="$2"
    docker_exec_bounded "$sidecar" tc qdisc replace dev "$IFACE" root netem delay "${delay_ms}ms"
}

tc_delete() {
    local sidecar="$1"
    docker_exec_bounded "$sidecar" tc qdisc del dev "$IFACE" root
}

tc_state() {
    local sidecar="$1" out
    out="$(docker_exec_bounded "$sidecar" tc qdisc show dev "$IFACE" 2>/dev/null)" || return 2
    if printf '%s' "$out" | grep -q netem; then
        return 0
    fi
    return 1
}

tc_rollback() {
    local s
    for s in "$@"; do
        tc_delete "$s" || true
    done
}

apply_rtt50() {
    if [ "$#" -lt 2 ]; then
        echo "apply-rtt50 requires at least two sidecars (measurement pair)" >&2
        return 2
    fi
    if [ "$DRY_RUN" = "1" ]; then
        local cmds="" s
        for s in "$@"; do
            cmds="${cmds}docker exec ${s} tc qdisc replace dev ${IFACE} root netem delay 25ms; "
        done
        echo "dry-run apply-rtt50 delay=25ms per_node_delay=25ms expected_rtt_added_ms=50 commands: ${cmds}"
        emit_netem_json "rtt50" 25 50 "" "" "" "" "$@"
        return 0
    fi
    local before during
    if ! before="$(ping_avg_ms "$1" "$2")"; then
        echo "netem.sh: ping before apply-rtt50 failed (${1} -> ${2})" >&2
        emit_netem_json "rtt50" 25 50 "" "" "" "ping_before_failed" "$@"
        return 1
    fi
    local s
    for s in "$@"; do
        if ! tc_replace "$s" 25; then
            echo "netem.sh: tc replace failed on $s" >&2
            tc_rollback "$@"
            emit_netem_json "rtt50" 25 50 "$before" "" "" "tc_apply_failed" "$@"
            return 1
        fi
    done
    for s in "$@"; do
        tc_state "$s"
        local rc=$?
        if [ "$rc" != "0" ]; then
            echo "netem.sh: netem qdisc not confirmed on $s after apply-rtt50 (state rc=${rc})" >&2
            tc_rollback "$@"
            emit_netem_json "rtt50" 25 50 "$before" "" "" "tc_verify_failed" "$@"
            return 1
        fi
    done
    if ! during="$(ping_avg_ms "$1" "$2")"; then
        echo "netem.sh: ping during apply-rtt50 failed (${1} -> ${2})" >&2
        tc_rollback "$@"
        emit_netem_json "rtt50" 25 50 "$before" "" "" "ping_during_failed" "$@"
        return 1
    fi
    emit_netem_json "rtt50" 25 50 "$before" "$during" "" "" "$@"
}

apply_slow200() {
    if [ "$#" -ne 2 ]; then
        echo "apply-slow200 requires <slow_sidecar> <peer_sidecar>" >&2
        return 2
    fi
    local slow="$1" peer="$2"
    if [ "$DRY_RUN" = "1" ]; then
        echo "dry-run apply-slow200 delay=200ms expected_rtt_added_ms=200 commands: docker exec ${slow} tc qdisc replace dev ${IFACE} root netem delay 200ms"
        emit_netem_json "slow200" 200 200 "" "" "" "" "$slow" "$peer"
        return 0
    fi
    local before during
    if ! before="$(ping_avg_ms "$peer" "$slow")"; then
        echo "netem.sh: ping before apply-slow200 failed (${peer} -> ${slow})" >&2
        emit_netem_json "slow200" 200 200 "" "" "" "ping_before_failed" "$slow" "$peer"
        return 1
    fi
    if ! tc_replace "$slow" 200; then
        echo "netem.sh: tc replace failed on $slow" >&2
        emit_netem_json "slow200" 200 200 "$before" "" "" "tc_apply_failed" "$slow" "$peer"
        return 1
    fi
    tc_state "$slow"
    local rc=$?
    if [ "$rc" != "0" ]; then
        echo "netem.sh: netem qdisc not confirmed on $slow after apply-slow200 (state rc=${rc})" >&2
        tc_delete "$slow" || true
        emit_netem_json "slow200" 200 200 "$before" "" "" "tc_verify_failed" "$slow" "$peer"
        return 1
    fi
    if ! during="$(ping_avg_ms "$peer" "$slow")"; then
        echo "netem.sh: ping during apply-slow200 failed (${peer} -> ${slow})" >&2
        tc_delete "$slow" || true
        emit_netem_json "slow200" 200 200 "$before" "" "" "ping_during_failed" "$slow" "$peer"
        return 1
    fi
    emit_netem_json "slow200" 200 200 "$before" "$during" "" "" "$slow" "$peer"
}

clear_netem() {
    if [ "$#" -lt 1 ]; then
        echo "clear requires at least one sidecar" >&2
        return 2
    fi
    if [ "$DRY_RUN" = "1" ]; then
        local cmds="" s
        for s in "$@"; do
            cmds="${cmds}docker exec ${s} tc qdisc del dev ${IFACE} root; "
        done
        echo "dry-run clear commands: ${cmds}"
        emit_netem_json "clear" "" "" "" "" "" "" "$@"
        return 0
    fi
    local s rc failed=0 fail_error=""
    for s in "$@"; do
        if ! tc_delete "$s"; then
            echo "netem.sh: tc qdisc del failed on $s" >&2
            failed=1
            fail_error="tc_delete_failed"
        fi
    done
    for s in "$@"; do
        tc_state "$s"
        rc=$?
        if [ "$rc" = "2" ]; then
            echo "netem.sh: cannot inspect qdisc on $s after clear" >&2
            failed=1
            fail_error="tc_inspect_failed"
        elif [ "$rc" = "0" ]; then
            echo "netem.sh: netem qdisc still present on $s after clear" >&2
            failed=1
            fail_error="tc_still_present"
        fi
    done
    local after=""
    if [ "$#" -ge 2 ] && [ "$failed" = "0" ]; then
        if ! after="$(ping_avg_ms "$1" "$2")"; then
            echo "netem.sh: ping after clear failed (${1} -> ${2})" >&2
            failed=1
            fail_error="ping_after_failed"
        fi
    fi
    emit_netem_json "clear" "" "" "" "" "$after" "$fail_error" "$@"
    return "$failed"
}

rpc_block_height() {
    local url="$1"
    if [ -z "$url" ]; then
        return 1
    fi
    local out height
    out="$(bounded 5 curl -sS -X POST -H 'Content-Type: application/json' \
        --data '{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber","params":[]}' "$url" 2>/dev/null)" || return 1
    height="$(printf '%s' "$out" | sed -n 's/.*"result"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
    if [ -z "$height" ]; then
        return 1
    fi
    printf '%s' "$((height))"
}

container_running() {
    local target="$1" state
    state="$(bounded 10 docker inspect -f '{{.State.Running}}' "$target" 2>/dev/null)" || return 1
    [ "$state" = "true" ]
}

loss_probe_status() {
    local target="$1" peer="$2" rpc_reachable_before="$3" rc
    if [ -n "${KILL1_LOSS_PROBE_CMD:-}" ]; then
        bounded "${KILL1_PROBE_TIMEOUT_SEC:-10}" bash -c "$KILL1_LOSS_PROBE_CMD" >/dev/null 2>&1
        rc=$?
        if [ "$rc" = "0" ]; then
            return 0
        elif [ "$rc" = "1" ]; then
            return 1
        fi
        return 2
    fi
    if [ -n "${KILL1_RPC_URL:-}" ]; then
        if [ "$rpc_reachable_before" != "1" ]; then
            return 2
        fi
        if rpc_block_height "${KILL1_RPC_URL}" >/dev/null 2>&1; then
            return 0
        fi
        return 1
    fi
    bounded 10 docker exec "$peer" ping -c 1 -W 1 "$target" >/dev/null 2>&1
    rc=$?
    if [ "$rc" = "0" ]; then
        return 0
    elif [ "$rc" = "1" ]; then
        return 1
    fi
    return 2
}

resync_probe_status() {
    local target="$1" height_before="$2" rc
    if [ -n "${KILL1_RESYNC_PROBE_CMD:-}" ]; then
        bounded "${KILL1_PROBE_TIMEOUT_SEC:-10}" bash -c "$KILL1_RESYNC_PROBE_CMD" >/dev/null 2>&1
        rc=$?
        if [ "$rc" = "0" ]; then
            return 0
        fi
        return 1
    fi
    if [ -z "${KILL1_RPC_URL:-}" ] || [ -z "${KILL1_PEER_RPC_URL:-}" ]; then
        return 2
    fi
    if ! container_running "$target"; then
        return 1
    fi
    local height peer_height tol
    height="$(rpc_block_height "${KILL1_RPC_URL}")" || return 1
    peer_height="$(rpc_block_height "${KILL1_PEER_RPC_URL}")" || return 1
    tol="${KILL1_CATCHUP_BLOCK_TOLERANCE:-1}"
    if [ -n "$height_before" ] && [ "$height" -lt "$height_before" ]; then
        return 1
    fi
    if [ "$height" -ge $((peer_height - tol)) ]; then
        return 0
    fi
    return 1
}

fmt_opt() { if [ -n "$1" ]; then printf '%s' "$1"; else printf 'null'; fi; }

KILL2_INTERRUPTED=0
KILL2_INTERRUPT_SIGNAL=""
KILL2_TARGET_ERRORS_JSON=""
KILL2_RESTARTED_NODE=""
KILL2_RECOVERY_START_MS=""
KILL2_KEPT_DOWN_CONFIRMED_STATE=""
KILL2_TARGET1_ID=""
KILL2_TARGET2_ID=""
KILL2_TARGET1_CONTAINER=""
KILL2_TARGET2_CONTAINER=""

KILL2_BOUND_TARGET1_ID=""
KILL2_BOUND_TARGET2_ID=""
KILL2_BOUND_PEER_ID=""
KILL2_EXPECTED_PROJECT=""
KILL2_INSPECT_ID=""
KILL2_PROBE_HEIGHT_OUT=""

kill2_on_signal() {
    KILL2_INTERRUPTED=1
    KILL2_INTERRUPT_SIGNAL="$1"
}

kill2_interrupt_exit_code() {
    if [ "$KILL2_INTERRUPT_SIGNAL" = "INT" ]; then
        echo 130
    else
        echo 143
    fi
}

kill2_sleep_sec() {
    local secs="$1" deadline_ms now_ms_v remaining_ms chunk
    deadline_ms="$(awk -v s="$secs" -v n="$(now_ms)" 'BEGIN {printf "%.0f", n + s * 1000}')"
    while [ "$KILL2_INTERRUPTED" != "1" ]; do
        now_ms_v="$(now_ms)"
        remaining_ms=$((deadline_ms - now_ms_v))
        if [ "$remaining_ms" -le 0 ]; then
            break
        fi
        chunk="$(awk -v r="$remaining_ms" 'BEGIN {c = r / 1000; if (c > 0.2) c = 0.2; printf "%.3f", c}')"
        sleep "$chunk"
    done
    [ "$KILL2_INTERRUPTED" != "1" ]
}

kill2_sleep_until_ms() {
    local target_ms="$1" now_v remaining_ms chunk
    while [ "$KILL2_INTERRUPTED" != "1" ]; do
        now_v="$(now_ms)"
        remaining_ms=$((target_ms - now_v))
        if [ "$remaining_ms" -le 0 ]; then
            break
        fi
        chunk="$(awk -v r="$remaining_ms" 'BEGIN {c = r / 1000; if (c > 0.2) c = 0.2; printf "%.3f", c}')"
        sleep "$chunk"
    done
    [ "$KILL2_INTERRUPTED" != "1" ]
}

kill2_add_target_error() {
    local key="$1" msg="$2" entry
    entry="\"$(json_escape "$key")\":\"$(json_escape "$msg")\""
    if [ -z "$KILL2_TARGET_ERRORS_JSON" ]; then
        KILL2_TARGET_ERRORS_JSON="{$entry}"
    else
        KILL2_TARGET_ERRORS_JSON="${KILL2_TARGET_ERRORS_JSON%?},${entry}}"
    fi
}

container_stopped_confirmed() {
    local target="$1" state
    state="$(bounded 10 docker inspect -f '{{.State.Running}}' "$target" 2>/dev/null)" || return 1
    [ "$state" = "false" ]
}

kill2_inspect_container() {
    local name="$1" error_key="$2" expected_project="$3" out id state bench proj extra
    KILL2_INSPECT_ID=""
    out="$(bounded 10 docker inspect -f '{{.Id}}|{{.State.Running}}|{{index .Config.Labels "seminar.bench"}}|{{index .Config.Labels "seminar.project"}}' "$name" 2>/dev/null)" || { kill2_add_target_error "$error_key" "inspect_failed"; return 1; }
    case "$out" in
        *$'\n'*) kill2_add_target_error "$error_key" "malformed_inspect_response"; return 1 ;;
    esac
    IFS='|' read -r id state bench proj extra <<< "$out"
    if [ -n "${extra:-}" ] || [ -z "${id:-}" ] || [ -z "${state:-}" ] || [ -z "${bench:-}" ]; then
        kill2_add_target_error "$error_key" "malformed_inspect_response"
        return 1
    fi
    case "$id" in
        "<no value>"|"{}") kill2_add_target_error "$error_key" "malformed_inspect_response"; return 1 ;;
    esac
    if [ "$state" = "false" ]; then
        kill2_add_target_error "$error_key" "not_running"
        return 1
    fi
    if [ "$state" != "true" ]; then
        kill2_add_target_error "$error_key" "malformed_inspect_response"
        return 1
    fi
    if [ "$bench" != "true" ]; then
        kill2_add_target_error "$error_key" "bench_label_mismatch"
        return 1
    fi
    if [ "$proj" != "$expected_project" ]; then
        kill2_add_target_error "$error_key" "project_label_mismatch"
        return 1
    fi
    KILL2_INSPECT_ID="$id"
    return 0
}

kill2_verify_bound_container() {
    local name="$1" bound_id="$2" error_key="$3" expected_project="$4"
    kill2_inspect_container "$name" "$error_key" "$expected_project" || return 1
    if [ "$KILL2_INSPECT_ID" != "$bound_id" ]; then
        kill2_add_target_error "$error_key" "container_replaced"
        return 1
    fi
    return 0
}

kill2_probe_height() {
    local phase="$1" target="$2" peer="$3" height_before="${4:-}" rc=0 out trimmed lines out_file probe_pid
    KILL2_PROBE_HEIGHT_OUT=""
    export KILL2_TARGET_CONTAINER="$target"
    export KILL2_PEER_CONTAINER="$peer"
    export KILL2_TARGET_CONTAINER_ID="${KILL2_BOUND_TARGET1_ID:-}"
    export KILL2_PEER_CONTAINER_ID="${KILL2_BOUND_PEER_ID:-}"
    export TARGET_CONTAINER_ID="${KILL2_BOUND_TARGET1_ID:-}"
    export PEER_CONTAINER_ID="${KILL2_BOUND_PEER_ID:-}"
    export KILL2_PROBE_PHASE="$phase"
    export TARGET_CONTAINER="$target"
    export PEER_CONTAINER="$peer"
    if [ "$phase" = "resync" ]; then
        export KILL2_HEIGHT_AT_STOP="$height_before"
        export HEIGHT_AT_STOP="$height_before"
    fi
    export KILL2_TARGET1_CONTAINER="${KILL2_TARGET1_CONTAINER:-$target}"
    export KILL2_TARGET2_CONTAINER="${KILL2_TARGET2_CONTAINER:-}"
    export KILL2_TARGET1_ID="${KILL2_TARGET1_ID:-}"
    export KILL2_TARGET2_ID="${KILL2_TARGET2_ID:-}"
    if ! command -v timeout >/dev/null 2>&1; then
        return 2
    fi
    out_file="$(mktemp "${TMPDIR:-/tmp}/netem-kill2-probe.XXXXXX")" || return 2
    timeout -k "${TIMEOUT_GRACE_SEC:-5}s" "${KILL2_PROBE_TIMEOUT_SEC:-10}s" bash -c "$KILL2_RESYNC_PROBE_CMD" >"$out_file" 2>/dev/null &
    probe_pid=$!
    while kill -0 "$probe_pid" 2>/dev/null; do
        if [ "$KILL2_INTERRUPTED" = "1" ]; then
            kill -TERM "$probe_pid" 2>/dev/null || true
            break
        fi
        sleep 0.05
    done
    wait "$probe_pid" 2>/dev/null || rc=$?
    out="$(cat "$out_file" 2>/dev/null || true)"
    rm -f "$out_file"
    if [ "$KILL2_INTERRUPTED" = "1" ]; then
        return 1
    fi
    if [ "$rc" != "0" ]; then
        return 1
    fi
    trimmed="$(printf '%s\n' "$out" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | awk 'NF {print}')"
    lines="$(printf '%s\n' "$trimmed" | awk 'NF {c++} END {print c + 0}')"
    if [ -z "$trimmed" ] || [ "$lines" != "1" ]; then
        return 2
    fi
    case "$trimmed" in
        *[!0-9]*) return 2 ;;
    esac
    KILL2_PROBE_HEIGHT_OUT="$trimmed"
    return 0
}

kill2_resync_probe_status() {
    local target="$1" peer="$2" height_before="$3" rc=0 height_after="" target_url peer_url height peer_height
    if [ -z "${KILL2_BOUND_TARGET1_ID:-}" ] || [ -z "${KILL2_BOUND_PEER_ID:-}" ]; then
        return 2
    fi
    if [ -n "${KILL2_RESYNC_PROBE_CMD:-}" ]; then
        case "$height_before" in
            ""|*[!0-9]*) return 2 ;;
        esac
        kill2_probe_height resync "$target" "$peer" "$height_before" || rc=$?
        if [ "$rc" = "2" ]; then
            return 2
        fi
        if [ "$rc" != "0" ]; then
            return 1
        fi
        height_after="$KILL2_PROBE_HEIGHT_OUT"
        if [ "$height_after" -le "$height_before" ]; then
            return 1
        fi
    else
        case "$height_before" in
            ""|*[!0-9]*) return 2 ;;
        esac
        target_url="${KILL2_RPC_URL:-${KILL1_RPC_URL:-}}"
        peer_url="${KILL2_PEER_RPC_URL:-${KILL1_PEER_RPC_URL:-}}"
        if [ -z "$target_url" ] || [ -z "$peer_url" ]; then
            return 2
        fi
        height="$(rpc_block_height "$target_url")" || return 1
        peer_height="$(rpc_block_height "$peer_url")" || return 1
        if [ "$height" -le "$height_before" ]; then
            return 1
        fi
        if [ "$height" -lt $((peer_height - 1)) ]; then
            return 1
        fi
    fi
    if [ "$KILL2_INTERRUPTED" = "1" ]; then
        return 1
    fi
    kill2_verify_bound_container "$target" "$KILL2_BOUND_TARGET1_ID" "${KILL2_TARGET1_ID:-$target}" "$KILL2_EXPECTED_PROJECT" || return 2
    kill2_verify_bound_container "$peer" "$KILL2_BOUND_PEER_ID" "$peer" "$KILL2_EXPECTED_PROJECT" || return 2
    if [ "$KILL2_INTERRUPTED" = "1" ]; then
        return 1
    fi
    return 0
}

write_fault_json() {
    local out_path="$1" signal_ms="$2" stop_ms="$3" loss_ms="$4" start_ms="$5" resync_ms="$6" error_msg="$7"
    local fault_type="${8:-kill1}"
    local target_node_value="${KILL1_TARGET:-}"
    if [ "$fault_type" = "kill2" ] && [ -n "${KILL2_TARGET1_CONTAINER:-}" ]; then
        target_node_value="$KILL2_TARGET1_CONTAINER"
    fi
    local tmp_path="${out_path}.tmp.$$"
    {
        printf '{\n'
        printf '  "fault_type": "%s",\n' "$(json_escape "$fault_type")"
        printf '  "target_node": "%s",\n' "$(json_escape "$target_node_value")"
        printf '  "target_role": "%s",\n' "$(json_escape "${KILL1_TARGET_ROLE:-}")"
        printf '  "signal_ts_ms": %s,\n' "$(fmt_opt "$signal_ms")"
        printf '  "actual_stop_ts_ms": %s,\n' "$(fmt_opt "$stop_ms")"
        printf '  "observed_loss_ts_ms": %s,\n' "$(fmt_opt "$loss_ms")"
        printf '  "actual_start_ts_ms": %s,\n' "$(fmt_opt "$start_ms")"
        printf '  "resync_ts_ms": %s,\n' "$(fmt_opt "$resync_ms")"
        printf '  "overlap_tx_count": %s,\n' "$(fmt_opt "${KILL1_OVERLAP_TX_COUNT:-}")"
        printf '  "netem_rtt_before_ms": null,\n'
        printf '  "netem_rtt_during_ms": null,\n'
        printf '  "netem_rtt_after_ms": null'
        if [ "$fault_type" = "kill2" ]; then
            local target_nodes_json target_containers_json restarted_json kept_down_json
            if [ -n "${KILL2_TARGET1_ID:-}" ] && [ -n "${KILL2_TARGET2_ID:-}" ]; then
                target_nodes_json="$(json_array "$KILL2_TARGET1_ID" "$KILL2_TARGET2_ID")"
            elif [ -n "${KILL2_TARGET1_ID:-}" ]; then
                target_nodes_json="$(json_array "$KILL2_TARGET1_ID")"
            else
                target_nodes_json="[]"
            fi
            if [ -n "${KILL2_TARGET1_CONTAINER:-}" ] && [ -n "${KILL2_TARGET2_CONTAINER:-}" ]; then
                target_containers_json="$(json_array "$KILL2_TARGET1_CONTAINER" "$KILL2_TARGET2_CONTAINER")"
            elif [ -n "${KILL2_TARGET1_CONTAINER:-}" ]; then
                target_containers_json="$(json_array "$KILL2_TARGET1_CONTAINER")"
            else
                target_containers_json="[]"
            fi
            if [ -n "${KILL2_RESTARTED_NODE:-}" ]; then
                restarted_json="$(json_array "$KILL2_RESTARTED_NODE")"
            else
                restarted_json="[]"
            fi
            if [ -n "${KILL2_TARGET2_ID:-}" ]; then
                kept_down_json="$(json_array "$KILL2_TARGET2_ID")"
            else
                kept_down_json="[]"
            fi
            printf ',\n  "target_nodes": %s,\n' "$target_nodes_json"
            printf '  "target_containers": %s,\n' "$target_containers_json"
            printf '  "restarted_nodes": %s,\n' "$restarted_json"
            printf '  "kept_down_nodes": %s,\n' "$kept_down_json"
            printf '  "recovery_start_ts_ms": %s,\n' "$(fmt_opt "${KILL2_RECOVERY_START_MS:-}")"
            if [ "${KILL2_KEPT_DOWN_CONFIRMED_STATE:-}" = "1" ]; then
                printf '  "kept_down_confirmed": true,\n'
            else
                printf '  "kept_down_confirmed": false,\n'
            fi
            if [ -n "${KILL2_TARGET_ERRORS_JSON:-}" ]; then
                printf '  "target_errors": %s' "$KILL2_TARGET_ERRORS_JSON"
            else
                printf '  "target_errors": {}'
            fi
        fi
        if [ -n "$error_msg" ]; then
            printf ',\n  "error": "%s"\n' "$(json_escape "$error_msg")"
        else
            printf '\n'
        fi
        printf '}\n'
    } >"$tmp_path"
    mv "$tmp_path" "$out_path"
}

sleep_until_ms() {
    local target_ms="$1" now remaining_sec
    now="$(now_ms)"
    remaining_sec="$(awk -v t="$target_ms" -v n="$now" 'BEGIN {r=(t-n)/1000; if (r>0) printf "%.3f", r}')"
    if [ -n "$remaining_sec" ] && [ "$remaining_sec" != "0" ]; then
        sleep "$remaining_sec"
    fi
}

kill1_cycle() {
    if [ "$#" -ne 6 ]; then
        echo "kill1-cycle requires <target_container> <peer_container> <trace_start_file> <offset_sec> <duration_sec> <out_fault_json>" >&2
        return 2
    fi
    local target="$1" peer="$2" trace_start_file="$3" offset_sec="$4" duration_sec="$5" out_json="$6"
    KILL1_TARGET="$target"
    export KILL1_TARGET
    if ! printf '%s' "$offset_sec" | grep -qE '^[0-9]+$' || ! printf '%s' "$duration_sec" | grep -qE '^[0-9]+$'; then
        echo "kill1-cycle: offset_sec and duration_sec must be non-negative integers" >&2
        return 2
    fi
    if [ "$DRY_RUN" = "1" ]; then
        echo "dry-run kill1-cycle target=${target} peer=${peer} trace_start_file=${trace_start_file} offset_sec=${offset_sec} duration_sec=${duration_sec} out=${out_json} commands: docker kill -s SIGKILL ${target}; docker start ${target}"
        printf '{"fault_type":"kill1","dry_run":true,"target_node":"%s","peer_node":"%s","expected_offset_sec":%s,"expected_duration_sec":%s}\n' \
            "$(json_escape "$target")" "$(json_escape "$peer")" "$offset_sec" "$duration_sec"
        return 0
    fi

    local wait_timeout="${KILL1_TRACE_START_TIMEOUT_SEC:-300}"
    local polls=0
    local max_polls=$((wait_timeout * 5))
    while [ ! -f "$trace_start_file" ]; do
        if [ "$polls" -ge "$max_polls" ]; then
            write_fault_json "$out_json" "" "" "" "" "" "trace_start_timeout"
            echo "kill1-cycle: trace start file ${trace_start_file} did not appear within ${wait_timeout}s" >&2
            return 1
        fi
        sleep 0.2
        polls=$((polls + 1))
    done

    local trace_start_ms
    trace_start_ms="$(sed -n 's/.*"trace_start_ts_ms"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$trace_start_file" | head -n 1)"
    if [ -z "$trace_start_ms" ]; then
        write_fault_json "$out_json" "" "" "" "" "" "trace_start_parse_failed"
        echo "kill1-cycle: cannot parse trace_start_ts_ms from ${trace_start_file}" >&2
        return 1
    fi

    local signal_ms=$((trace_start_ms + offset_sec * 1000))

    sleep_until_ms "$signal_ms"

    local height_before="" rpc_reachable_before=0
    if [ -n "${KILL1_RPC_URL:-}" ]; then
        if height_before="$(rpc_block_height "${KILL1_RPC_URL}")"; then
            rpc_reachable_before=1
        else
            height_before=""
        fi
    fi

    local docker_timeout="${KILL1_DOCKER_TIMEOUT_SEC:-30}"
    local kill_rc=0
    bounded "$docker_timeout" docker kill -s SIGKILL "$target" >/dev/null 2>&1 || kill_rc=$?
    local stop_ms=""
    if [ "$kill_rc" = "0" ] && ! container_running "$target"; then
        stop_ms="$(now_ms)"
    else
        echo "kill1-cycle: SIGKILL not delivered to ${target} (rc=${kill_rc}, running=$(container_running "$target" && echo yes || echo no))" >&2
        if ! container_running "$target"; then
            bounded "$docker_timeout" docker start "$target" >/dev/null 2>&1 || true
        fi
        write_fault_json "$out_json" "$signal_ms" "" "" "" "" "kill_not_delivered"
        return 1
    fi

    local start_target_ms=$((stop_ms + duration_sec * 1000))
    local loss_ms="" loss_unavailable=0 probe_rc
    while [ -z "$loss_ms" ] && [ "$(now_ms)" -lt "$start_target_ms" ]; do
        loss_probe_status "$target" "$peer" "$rpc_reachable_before"
        probe_rc=$?
        if [ "$probe_rc" = "1" ]; then
            loss_ms="$(now_ms)"
            break
        elif [ "$probe_rc" = "2" ]; then
            loss_unavailable=1
        fi
        local poll_sleep_s="${KILL1_POLL_INTERVAL_SEC:-0.5}"
        local now_after_probe remaining_ms sleep_sec
        now_after_probe="$(now_ms)"
        remaining_ms=$((start_target_ms - now_after_probe))
        if [ "$remaining_ms" -le 0 ]; then
            break
        fi
        sleep_sec="$(awk -v cap="$remaining_ms" -v want="$poll_sleep_s" 'BEGIN {w=cap/1000; if (want < w) w=want; printf "%.3f", w}')"
        sleep "$sleep_sec"
    done

    sleep_until_ms "$start_target_ms"
    local start_rc=0
    bounded "$docker_timeout" docker start "$target" >/dev/null 2>&1 || start_rc=$?
    local start_ms=""
    if [ "$start_rc" != "0" ] || ! container_running "$target"; then
        echo "kill1-cycle: docker start not delivered for ${target} (rc=${start_rc})" >&2
        write_fault_json "$out_json" "$signal_ms" "$stop_ms" "$loss_ms" "" "" "start_not_delivered"
        return 1
    fi
    start_ms="$(now_ms)"

    local resync_ms="" resync_error=""
    if [ -z "${KILL1_RESYNC_PROBE_CMD:-}" ] && [ -n "${KILL1_RPC_URL:-}" ] && [ -z "${KILL1_PEER_RPC_URL:-}" ]; then
        resync_error="resync_peer_rpc_unset"
    elif [ -z "${KILL1_RESYNC_PROBE_CMD:-}" ] && [ -z "${KILL1_RPC_URL:-}" ]; then
        resync_error="resync_probe_unavailable"
    else
        local resync_timeout="${KILL1_RESYNC_TIMEOUT_SEC:-180}"
        local resync_deadline_ms=$((start_ms + resync_timeout * 1000))
        while [ -z "$resync_ms" ]; do
            resync_probe_status "$target" "$height_before"
            probe_rc=$?
            if [ "$probe_rc" = "0" ]; then
                resync_ms="$(now_ms)"
                break
            elif [ "$probe_rc" = "2" ]; then
                resync_error="resync_probe_unavailable"
                break
            fi
            if [ "$(now_ms)" -ge "$resync_deadline_ms" ]; then
                break
            fi
            sleep "${KILL1_POLL_INTERVAL_SEC:-0.5}"
        done
        if [ -z "$resync_ms" ] && [ -z "$resync_error" ]; then
            resync_error="resync_not_detected"
        fi
    fi

    local error_msg=""
    if [ -n "$resync_error" ] && [ "$resync_error" != "resync_not_detected" ]; then
        error_msg="$resync_error"
    elif [ -z "$loss_ms" ] && [ "$loss_unavailable" = "1" ]; then
        error_msg="loss_probe_unavailable"
    elif [ -z "$loss_ms" ]; then
        error_msg="observed_loss_not_detected"
    elif [ -n "$resync_error" ]; then
        error_msg="$resync_error"
    fi
    write_fault_json "$out_json" "$signal_ms" "$stop_ms" "$loss_ms" "$start_ms" "$resync_ms" "$error_msg"
    if [ -n "$error_msg" ]; then
        echo "kill1-cycle: ${error_msg}" >&2
        return 1
    fi
    return 0
}

kill2_cycle() {
    if [ "$#" -lt 7 ]; then
        echo "kill2-cycle requires <target1_container> <target2_container> <peer_container> <trace_start_file> <offset_sec> <duration_sec> <out_fault_json> --target1-id <logical1> --target2-id <logical2> --project <expected_project>" >&2
        return 2
    fi
    local target1="$1" target2="$2" peer="$3" trace_start_file="$4" offset_sec="$5" duration_sec="$6" out_json="$7"
    shift 7
    local target1_id="" target2_id="" expected_project=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --target1-id)
                if [ "$#" -lt 2 ]; then echo "kill2-cycle: --target1-id requires a value" >&2; return 2; fi
                target1_id="$2"; shift 2 ;;
            --target1-id=*)
                target1_id="${1#*=}"; shift ;;
            --target2-id)
                if [ "$#" -lt 2 ]; then echo "kill2-cycle: --target2-id requires a value" >&2; return 2; fi
                target2_id="$2"; shift 2 ;;
            --target2-id=*)
                target2_id="${1#*=}"; shift ;;
            --project)
                if [ "$#" -lt 2 ]; then echo "kill2-cycle: --project requires a value" >&2; return 2; fi
                expected_project="$2"; shift 2 ;;
            --project=*)
                expected_project="${1#*=}"; shift ;;
            --dry-run)
                DRY_RUN=1; shift ;;
            *)
                echo "kill2-cycle: unknown argument $1" >&2; return 2 ;;
        esac
    done
    KILL2_TARGET1_CONTAINER="$target1"
    KILL2_TARGET2_CONTAINER="$target2"
    KILL2_TARGET1_ID="$target1_id"
    KILL2_TARGET2_ID="$target2_id"
    KILL2_TARGET_ERRORS_JSON=""
    KILL2_RESTARTED_NODE=""
    KILL2_RECOVERY_START_MS=""
    KILL2_KEPT_DOWN_CONFIRMED_STATE=""
    KILL2_BOUND_TARGET1_ID=""
    KILL2_BOUND_TARGET2_ID=""
    KILL2_BOUND_PEER_ID=""
    KILL2_EXPECTED_PROJECT="$expected_project"
    KILL2_INTERRUPTED=0
    KILL2_INTERRUPT_SIGNAL=""
    KILL1_TARGET="$target1"
    export KILL1_TARGET
    if ! printf '%s' "$offset_sec" | grep -qE '^[0-9]+$' || ! printf '%s' "$duration_sec" | grep -qE '^[0-9]+$'; then
        echo "kill2-cycle: offset_sec and duration_sec must be non-negative integers" >&2
        return 2
    fi
    if [ "$DRY_RUN" = "1" ]; then
        echo "dry-run kill2-cycle target1=${target1} target2=${target2} peer=${peer} trace_start_file=${trace_start_file} offset_sec=${offset_sec} duration_sec=${duration_sec} out=${out_json} commands: docker kill -s SIGKILL ${target1}; docker kill -s SIGKILL ${target2}; docker start ${target1}"
        local _tn="[]" _tc="[]"
        if [ -n "$target1_id" ] && [ -n "$target2_id" ]; then _tn="$(json_array "$target1_id" "$target2_id")"; fi
        if [ -n "$target1" ] && [ -n "$target2" ]; then _tc="$(json_array "$target1" "$target2")"; fi
        printf '{"fault_type":"kill2","dry_run":true,"target_nodes":%s,"target_containers":%s,"target1_container":"%s","target2_container":"%s","peer_container":"%s","expected_offset_sec":%s,"expected_duration_sec":%s}\n' \
            "$_tn" "$_tc" "$(json_escape "$target1")" "$(json_escape "$target2")" "$(json_escape "$peer")" "$offset_sec" "$duration_sec"
        return 0
    fi
    if [ -z "$target1_id" ] || [ -z "$target2_id" ] || [ -z "$expected_project" ] || [ "$target1" = "$target2" ] || [ "$peer" = "$target1" ] || [ "$peer" = "$target2" ] || [ "$target1_id" = "$target2_id" ]; then
        kill2_add_target_error "$target1" "invalid_arguments"
        write_fault_json "$out_json" "" "" "" "" "" "invalid_arguments" "kill2"
        echo "kill2-cycle: invalid arguments (ids/project required, containers and logical ids distinct, peer distinct from targets)" >&2
        return 2
    fi
    trap 'kill2_on_signal INT' INT
    trap 'kill2_on_signal TERM' TERM

    local pre_failed=0 bound1_container_id="" bound2_container_id="" bound_peer_container_id=""
    kill2_inspect_container "$target1" "$target1_id" "$expected_project" || pre_failed=1
    bound1_container_id="$KILL2_INSPECT_ID"
    kill2_inspect_container "$target2" "$target2_id" "$expected_project" || pre_failed=1
    bound2_container_id="$KILL2_INSPECT_ID"
    kill2_inspect_container "$peer" "$peer" "$expected_project" || pre_failed=1
    bound_peer_container_id="$KILL2_INSPECT_ID"
    KILL2_BOUND_TARGET1_ID="$bound1_container_id"
    KILL2_BOUND_TARGET2_ID="$bound2_container_id"
    KILL2_BOUND_PEER_ID="$bound_peer_container_id"
    if [ -n "$bound1_container_id" ] && [ -n "$bound2_container_id" ] && [ -n "$bound_peer_container_id" ]; then
        if [ "$bound1_container_id" = "$bound2_container_id" ] || [ "$bound1_container_id" = "$bound_peer_container_id" ] || [ "$bound2_container_id" = "$bound_peer_container_id" ]; then
            kill2_add_target_error "$target1_id" "duplicate_container_id"
            pre_failed=1
        fi
    fi
    if [ "$KILL2_INTERRUPTED" = "1" ]; then
        write_fault_json "$out_json" "" "" "" "" "" "interrupted" "kill2"
        return "$(kill2_interrupt_exit_code)"
    fi
    if [ "$pre_failed" != "0" ]; then
        write_fault_json "$out_json" "" "" "" "" "" "pre_state_failed" "kill2"
        echo "kill2-cycle: pre-state check failed; no container was killed" >&2
        return 1
    fi

    local wait_timeout="${KILL2_TRACE_START_TIMEOUT_SEC:-${KILL1_TRACE_START_TIMEOUT_SEC:-300}}"
    local polls=0
    local max_polls=$((wait_timeout * 5))
    while [ ! -f "$trace_start_file" ] && [ "$KILL2_INTERRUPTED" != "1" ]; do
        if [ "$polls" -ge "$max_polls" ]; then
            write_fault_json "$out_json" "" "" "" "" "" "trace_start_timeout" "kill2"
            echo "kill2-cycle: trace start file ${trace_start_file} did not appear within ${wait_timeout}s" >&2
            return 1
        fi
        kill2_sleep_sec "0.2" || true
        polls=$((polls + 1))
    done
    if [ "$KILL2_INTERRUPTED" = "1" ]; then
        write_fault_json "$out_json" "" "" "" "" "" "interrupted" "kill2"
        return "$(kill2_interrupt_exit_code)"
    fi

    local trace_start_ms
    trace_start_ms="$(sed -n 's/.*"trace_start_ts_ms"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$trace_start_file" | head -n 1)"
    if [ -z "$trace_start_ms" ]; then
        write_fault_json "$out_json" "" "" "" "" "" "trace_start_parse_failed" "kill2"
        echo "kill2-cycle: cannot parse trace_start_ts_ms from ${trace_start_file}" >&2
        return 1
    fi
    local signal_ms=$((trace_start_ms + offset_sec * 1000))
    if ! kill2_sleep_until_ms "$signal_ms"; then
        write_fault_json "$out_json" "$signal_ms" "" "" "" "" "interrupted" "kill2"
        return "$(kill2_interrupt_exit_code)"
    fi

    local pre_recheck_failed=0
    kill2_verify_bound_container "$target1" "$bound1_container_id" "$target1_id" "$expected_project" || pre_recheck_failed=1
    kill2_verify_bound_container "$target2" "$bound2_container_id" "$target2_id" "$expected_project" || pre_recheck_failed=1
    kill2_verify_bound_container "$peer" "$bound_peer_container_id" "$peer" "$expected_project" || pre_recheck_failed=1
    if [ "$KILL2_INTERRUPTED" = "1" ]; then
        write_fault_json "$out_json" "$signal_ms" "" "" "" "" "interrupted" "kill2"
        return "$(kill2_interrupt_exit_code)"
    fi
    if [ "$pre_recheck_failed" != "0" ]; then
        write_fault_json "$out_json" "$signal_ms" "" "" "" "" "pre_state_failed" "kill2"
        echo "kill2-cycle: pre-state recheck failed; no container was killed" >&2
        return 1
    fi

    local height_at_stop="" baseline_rc=0
    if [ -n "${KILL2_RESYNC_PROBE_CMD:-}" ]; then
        kill2_probe_height before_stop "$target1" "$peer" "" || baseline_rc=$?
        if [ "$baseline_rc" = "0" ]; then
            height_at_stop="$KILL2_PROBE_HEIGHT_OUT"
        fi
    elif [ -n "${KILL2_HEIGHT_AT_STOP:-}" ]; then
        case "${KILL2_HEIGHT_AT_STOP}" in
            ""|*[!0-9]*) height_at_stop="" ;;
            *) height_at_stop="${KILL2_HEIGHT_AT_STOP}" ;;
        esac
    elif [ -n "${KILL2_RPC_URL:-}" ] || [ -n "${KILL1_RPC_URL:-}" ]; then
        height_at_stop="$(rpc_block_height "${KILL2_RPC_URL:-${KILL1_RPC_URL:-}}")" || height_at_stop=""
    fi
    if [ -n "$height_at_stop" ]; then
        if ! kill2_verify_bound_container "$target1" "$bound1_container_id" "$target1_id" "$expected_project" || ! kill2_verify_bound_container "$peer" "$bound_peer_container_id" "$peer" "$expected_project"; then
            height_at_stop=""
        fi
    fi
    if [ "$KILL2_INTERRUPTED" = "1" ]; then
        write_fault_json "$out_json" "$signal_ms" "" "" "" "" "interrupted" "kill2"
        return "$(kill2_interrupt_exit_code)"
    fi
    case "$height_at_stop" in
        ""|*[!0-9]*)
            kill2_add_target_error "$target1_id" "resync_baseline_unavailable"
            write_fault_json "$out_json" "$signal_ms" "" "" "" "" "resync_baseline_unavailable" "kill2"
            echo "kill2-cycle: numeric height_at_stop baseline unavailable; no container was killed" >&2
            return 1
            ;;
    esac

    local docker_timeout="${KILL2_DOCKER_TIMEOUT_SEC:-${KILL1_DOCKER_TIMEOUT_SEC:-30}}"
    local -a _tcons=("$bound1_container_id" "$bound2_container_id")
    local -a _tids=("$target1_id" "$target2_id")
    local kill_failed=0 _i _c _id _rc _confirmed _tries
    for _i in 0 1; do
        _c="${_tcons[$_i]}"
        _id="${_tids[$_i]}"
        _rc=0
        bounded "$docker_timeout" docker kill -s SIGKILL "$_c" >/dev/null 2>&1 || _rc=$?
        if [ "$_rc" != "0" ]; then
            kill2_add_target_error "$_id" "kill_failed"
            kill_failed=1
            continue
        fi
        _confirmed=0
        _tries=0
        while [ "$_tries" -lt 25 ] && [ "$KILL2_INTERRUPTED" != "1" ]; do
            if container_stopped_confirmed "$_c"; then
                _confirmed=1
                break
            fi
            kill2_sleep_sec "0.2" || true
            _tries=$((_tries + 1))
        done
        if [ "$KILL2_INTERRUPTED" = "1" ]; then
            write_fault_json "$out_json" "$signal_ms" "" "" "" "" "interrupted" "kill2"
            return "$(kill2_interrupt_exit_code)"
        fi
        if [ "$_confirmed" != "1" ]; then
            kill2_add_target_error "$_id" "kill_not_confirmed"
            kill_failed=1
        fi
    done
    if [ "$kill_failed" != "0" ]; then
        write_fault_json "$out_json" "$signal_ms" "" "" "" "" "kill_not_delivered" "kill2"
        echo "kill2-cycle: SIGKILL not confirmed for both targets; no container was restarted" >&2
        return 1
    fi
    local stop_ms loss_ms start_target_ms
    stop_ms="$(now_ms)"
    loss_ms="$stop_ms"
    start_target_ms=$((stop_ms + duration_sec * 1000))
    if ! kill2_sleep_until_ms "$start_target_ms"; then
        write_fault_json "$out_json" "$signal_ms" "$stop_ms" "$loss_ms" "" "" "interrupted" "kill2"
        return "$(kill2_interrupt_exit_code)"
    fi

    local start_rc=0 start_ms=""
    bounded "$docker_timeout" docker start "$bound1_container_id" >/dev/null 2>&1 || start_rc=$?
    if [ "$start_rc" != "0" ] || ! container_running "$bound1_container_id"; then
        kill2_add_target_error "$target1_id" "start_not_delivered"
        write_fault_json "$out_json" "$signal_ms" "$stop_ms" "$loss_ms" "" "" "start_not_delivered" "kill2"
        echo "kill2-cycle: docker start not delivered for ${target1} (rc=${start_rc})" >&2
        return 1
    fi
    start_ms="$(now_ms)"
    KILL2_RESTARTED_NODE="$target1_id"
    KILL2_RECOVERY_START_MS="$start_ms"

    if container_stopped_confirmed "$bound2_container_id"; then
        KILL2_KEPT_DOWN_CONFIRMED_STATE=1
    else
        kill2_add_target_error "$target2_id" "kept_down_not_confirmed"
        write_fault_json "$out_json" "$signal_ms" "$stop_ms" "$loss_ms" "$start_ms" "" "kept_down_not_confirmed" "kill2"
        echo "kill2-cycle: ${target2} is not confirmed stopped after restart of ${target1}" >&2
        return 1
    fi

    local resync_ms="" resync_error="" probe_rc
    local resync_timeout="${KILL2_RESYNC_TIMEOUT_SEC:-${KILL1_RESYNC_TIMEOUT_SEC:-180}}"
    local resync_deadline_ms
    resync_deadline_ms="$(awk -v t="$resync_timeout" -v n="$start_ms" 'BEGIN {printf "%.0f", n + t * 1000}')"
    while [ -z "$resync_ms" ]; do
        if [ "$KILL2_INTERRUPTED" = "1" ]; then
            write_fault_json "$out_json" "$signal_ms" "$stop_ms" "$loss_ms" "$start_ms" "" "interrupted" "kill2"
            return "$(kill2_interrupt_exit_code)"
        fi
        kill2_resync_probe_status "$target1" "$peer" "$height_at_stop"
        probe_rc=$?
        if [ "$probe_rc" = "0" ]; then
            if [ "$KILL2_INTERRUPTED" = "1" ]; then
                write_fault_json "$out_json" "$signal_ms" "$stop_ms" "$loss_ms" "$start_ms" "" "interrupted" "kill2"
                return "$(kill2_interrupt_exit_code)"
            fi
            resync_ms="$(now_ms)"
            break
        elif [ "$probe_rc" = "2" ]; then
            kill2_add_target_error "$target1_id" "resync_probe_invalid_output"
            resync_error="resync_probe_unavailable"
            break
        fi
        if [ "$(now_ms)" -ge "$resync_deadline_ms" ]; then
            break
        fi
        kill2_sleep_sec "${KILL2_POLL_INTERVAL_SEC:-0.5}" || true
    done
    if [ -z "$resync_ms" ] && [ -z "$resync_error" ]; then
        resync_error="resync_not_detected"
    fi
    local error_msg=""
    if [ -n "$resync_error" ]; then
        error_msg="$resync_error"
    elif [ -n "$KILL2_TARGET_ERRORS_JSON" ]; then
        error_msg="target_errors"
    fi
    write_fault_json "$out_json" "$signal_ms" "$stop_ms" "$loss_ms" "$start_ms" "$resync_ms" "$error_msg" "kill2"
    if [ -n "$error_msg" ]; then
        echo "kill2-cycle: ${error_msg}" >&2
        return 1
    fi
    return 0
}

args=()
for a in "$@"; do
    if [ "$a" = "--dry-run" ]; then
        DRY_RUN=1
    else
        args+=("$a")
    fi
done
if [ "${#args[@]}" -eq 0 ]; then
    usage
fi
cmd="${args[0]}"
rest=("${args[@]:1}")
case "$cmd" in
    apply-rtt50)
        apply_rtt50 "${rest[@]}"
        ;;
    apply-slow200)
        apply_slow200 "${rest[@]}"
        ;;
    clear)
        clear_netem "${rest[@]}"
        ;;
    kill1-cycle)
        kill1_cycle "${rest[@]}"
        ;;
    kill2-cycle)
        if [ -z "${NETEM_KILL2_SIGINT_REEXEC:-}" ] && env --default-signal=INT true 2>/dev/null; then
            export NETEM_KILL2_SIGINT_REEXEC=1
            if [ "$DRY_RUN" = "1" ]; then
                exec env --default-signal=INT "$0" kill2-cycle --dry-run "${rest[@]}"
            else
                exec env --default-signal=INT "$0" kill2-cycle "${rest[@]}"
            fi
        fi
        kill2_cycle "${rest[@]}"
        ;;
    *)
        usage
        ;;
esac
