#!/usr/bin/env bash
# Two-phase kill2 resync probe for the shared scripts/netem.sh kill2-cycle
# helper (invoked there as KILL2_RESYNC_PROBE_CMD with
# KILL2_PROBE_PHASE=before_stop|resync).
#   before_stop: read the TARGET height from a freshly resolved endpoint
#     and print exactly one nonnegative decimal; exit nonzero if unreadable
#     (the shared helper then refuses to kill).
#   resync: print the target height only when it has strictly increased
#     past KILL2_HEIGHT_AT_STOP and caught up to the peer within one
#     block; otherwise exit nonzero with no height printed.
# Endpoints are resolved fresh on every invocation via `docker port`
# (container IDs preferred: KILL2_TARGET_CONTAINER_ID /
# KILL2_PEER_CONTAINER_ID; names retained for diagnostics only).
set -u

CHANNEL="${FABRIC_CHANNEL_ID:-warehouse}"
TARGET_REF="${KILL2_TARGET_CONTAINER_ID:-${KILL2_TARGET_CONTAINER:-}}"
PEER_REF="${KILL2_PEER_CONTAINER_ID:-${KILL2_PEER_CONTAINER:-}}"
[ -n "$TARGET_REF" ] && [ -n "$PEER_REF" ] || exit 1

height_for() { # height_for <container-id-or-name> -> ledger height or rc=1
    local ref="$1" port text line val
    port="$(timeout 5 docker port "$ref" 8443 2>/dev/null | head -n 1 | sed 's/.*://')"
    [ -n "$port" ] || return 1
    case "$port" in *[!0-9]*) return 1 ;; esac
    text="$(timeout 6 curl -s --max-time 5 "http://127.0.0.1:${port}/metrics" 2>/dev/null)" || return 1
    [ -n "$text" ] || return 1
    line="$(printf '%s\n' "$text" | grep -E "^ledger_blockchain_height\{[^}]*channel=\"${CHANNEL}\"[^}]*\}" | head -n 1)" || return 1
    [ -n "$line" ] || return 1
    val="$(printf '%s' "$line" | awk '{print $NF}')"
    case "$val" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$val"
}

case "${KILL2_PROBE_PHASE:-}" in
    before_stop)
        h="$(height_for "$TARGET_REF")" || exit 1
        printf '%s\n' "$h"
        exit 0
        ;;
    resync)
        case "${KILL2_HEIGHT_AT_STOP:-}" in ''|*[!0-9]*) exit 1 ;; esac
        th="$(height_for "$TARGET_REF")" || exit 1
        ph="$(height_for "$PEER_REF")" || exit 1
        if [ "$th" -gt "$KILL2_HEIGHT_AT_STOP" ] && [ "$th" -ge $((ph - 1)) ]; then
            printf '%s\n' "$th"
            exit 0
        fi
        exit 1
        ;;
    *)
        exit 1
        ;;
esac
