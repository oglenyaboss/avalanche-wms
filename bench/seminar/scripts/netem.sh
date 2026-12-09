#!/usr/bin/env bash
set -u

DRY_RUN=0
IFACE="${NETEM_IFACE:-eth0}"
PING_COUNT="${NETEM_PING_COUNT:-5}"
PING_TIMEOUT="${NETEM_PING_TIMEOUT_SEC:-2}"
TIMEOUT_GRACE_SEC="${NETEM_TIMEOUT_GRACE_SEC:-5}"

usage() {
    echo "usage: netem.sh [--dry-run] apply-rtt50 <sidecars...> | apply-slow200 <slow> <peer> | clear <sidecars...> | kill1-cycle <target> <peer> <trace_start_file> <offset_sec> <duration_sec> <out_fault_json>" >&2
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

write_fault_json() {
    local out_path="$1" signal_ms="$2" stop_ms="$3" loss_ms="$4" start_ms="$5" resync_ms="$6" error_msg="$7"
    local tmp_path="${out_path}.tmp.$$"
    {
        printf '{\n'
        printf '  "fault_type": "kill1",\n'
        printf '  "target_node": "%s",\n' "$(json_escape "$KILL1_TARGET")"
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
    *)
        usage
        ;;
esac
