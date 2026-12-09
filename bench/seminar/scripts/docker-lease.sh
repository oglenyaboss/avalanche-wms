#!/usr/bin/env bash
set -u

LOCK_FILE="${SEMINAR_DOCKER_LOCK_FILE:-/tmp/seminar-bench-docker.lock}"
HOLDER_FILE="${LOCK_FILE}.holder"
DOCKER_TIMEOUT_SEC="${DOCKER_LEASE_DOCKER_TIMEOUT_SEC:-30}"
TIMEOUT_GRACE_SEC="${DOCKER_LEASE_TIMEOUT_GRACE_SEC:-5}"

usage() {
    echo "usage: docker-lease.sh acquire|release|run|verify-clean <project_name> [-- <command...>]" >&2
    exit 2
}

require_flock() {
    if ! command -v flock >/dev/null 2>&1; then
        echo "docker-lease.sh: flock is required" >&2
        exit 1
    fi
}

bounded() {
    local secs="$1"
    shift
    if ! command -v timeout >/dev/null 2>&1; then
        echo "docker-lease.sh: GNU timeout is required for bounded execution" >&2
        return 127
    fi
    timeout -k "${TIMEOUT_GRACE_SEC}s" "${secs}s" "$@"
}

verify_clean() {
    local project="$1"
    local containers volumes
    if ! containers="$(bounded "$DOCKER_TIMEOUT_SEC" docker ps -a -q --filter "label=seminar.project=${project}")"; then
        echo "docker-lease.sh: docker ps query failed for project ${project}; cannot certify clean" >&2
        return 1
    fi
    if ! volumes="$(bounded "$DOCKER_TIMEOUT_SEC" docker volume ls -q --filter "label=seminar.project=${project}")"; then
        echo "docker-lease.sh: docker volume query failed for project ${project}; cannot certify clean" >&2
        return 1
    fi
    if [ -n "$containers" ] || [ -n "$volumes" ]; then
        echo "docker-lease.sh: project ${project} is not clean" >&2
        if [ -n "$containers" ]; then
            echo "containers:" >&2
            printf '%s\n' "$containers" >&2
        fi
        if [ -n "$volumes" ]; then
            echo "volumes:" >&2
            printf '%s\n' "$volumes" >&2
        fi
        return 1
    fi
    echo "clean ${project}"
    return 0
}

remove_holder_if_pid() {
    local pid="$1" recorded
    recorded="$(head -n 1 "$HOLDER_FILE" 2>/dev/null | awk '{print $1}')"
    if [ "$recorded" = "$pid" ]; then
        rm -f "$HOLDER_FILE"
    fi
}

pid_alive() {
    local pid="$1" state
    kill -0 "$pid" 2>/dev/null || return 1
    if [ -r "/proc/${pid}/stat" ]; then
        state="$(awk '{print $3}' "/proc/${pid}/stat" 2>/dev/null)"
        [ "$state" = "Z" ] && return 1
    fi
    return 0
}

ACQUIRE_CHILD_PID=""

acquire_cleanup() {
    local child="$ACQUIRE_CHILD_PID"
    if [ -n "$child" ]; then
        kill "$child" 2>/dev/null || true
        local i=0
        while pid_alive "$child" && [ $i -lt 20 ]; do
            sleep 0.1
            i=$((i + 1))
        done
        if pid_alive "$child"; then
            kill -9 "$child" 2>/dev/null || true
        fi
        wait "$child" 2>/dev/null || true
        ACQUIRE_CHILD_PID=""
    fi
    remove_holder_if_pid "$$"
}

acquire() {
    local project="$1"
    if ! : >>"$LOCK_FILE" 2>/dev/null; then
        echo "docker-lease.sh: cannot open lock file ${LOCK_FILE}" >&2
        exit 1
    fi
    if ! exec 9>"$LOCK_FILE" 2>/dev/null; then
        echo "docker-lease.sh: cannot open lock descriptor for ${LOCK_FILE}" >&2
        exit 1
    fi
    if ! flock 9; then
        echo "docker-lease.sh: flock failed for ${LOCK_FILE}" >&2
        exit 1
    fi
    if ! printf '%s %s\n' "$$" "$project" >"$HOLDER_FILE" 2>/dev/null; then
        echo "docker-lease.sh: cannot write lease holder record ${HOLDER_FILE}" >&2
        exit 1
    fi
    trap 'acquire_cleanup; exit 0' TERM INT
    echo "acquired ${project} pid=$$ lock=${LOCK_FILE}" >&2
    while true; do
        sleep 3600 9>&- </dev/null >/dev/null 2>&1 &
        ACQUIRE_CHILD_PID=$!
        wait "$ACQUIRE_CHILD_PID" 2>/dev/null || true
        ACQUIRE_CHILD_PID=""
    done
}

release() {
    local project="$1"
    if [ ! -f "$HOLDER_FILE" ]; then
        echo "docker-lease.sh: no holder recorded for ${project}" >&2
        return 1
    fi
    local line pid owner
    line="$(head -n 1 "$HOLDER_FILE" 2>/dev/null || true)"
    pid="${line%% *}"
    if [ "$line" = "$pid" ]; then
        owner=""
    else
        owner="${line#* }"
    fi
    case "$pid" in
        ''|*[!0-9]*)
            echo "docker-lease.sh: lease holder pid '${pid}' for ${project} is malformed" >&2
            return 1
            ;;
    esac
    if [ "$pid" -le 0 ]; then
        echo "docker-lease.sh: lease holder pid '${pid}' for ${project} is not positive" >&2
        return 1
    fi
    if [ "$owner" != "$project" ]; then
        echo "docker-lease.sh: lease is held by project '${owner}', refusing release for '${project}'" >&2
        return 1
    fi
    if [ -r "/proc/${pid}/cmdline" ]; then
        if ! tr '\0' ' ' <"/proc/${pid}/cmdline" | grep -q "docker-lease.sh acquire"; then
            echo "docker-lease.sh: recorded holder pid ${pid} is not a lease holder, refusing to kill" >&2
            return 1
        fi
    fi
    kill "$pid" 2>/dev/null || true
    local i=0
    while pid_alive "$pid" && [ $i -lt 100 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    if pid_alive "$pid"; then
        kill -9 "$pid" 2>/dev/null || true
        i=0
        while pid_alive "$pid" && [ $i -lt 20 ]; do
            sleep 0.1
            i=$((i + 1))
        done
    fi
    if pid_alive "$pid"; then
        echo "docker-lease.sh: holder pid ${pid} for ${project} still running after bounded wait; lease not released" >&2
        return 1
    fi
    remove_holder_if_pid "$pid"
    echo "released ${project}"
    return 0
}

run_locked() {
    local project="$1"
    shift
    if [ "${1:-}" = "--" ]; then
        shift
    fi
    if [ "$#" -eq 0 ]; then
        usage
    fi
    if ! : >>"$LOCK_FILE" 2>/dev/null; then
        echo "docker-lease.sh: cannot open lock file ${LOCK_FILE}" >&2
        exit 1
    fi
    if ! exec 9>"$LOCK_FILE" 2>/dev/null; then
        echo "docker-lease.sh: cannot open lock descriptor for ${LOCK_FILE}" >&2
        exit 1
    fi
    if ! flock 9; then
        echo "docker-lease.sh: flock failed for ${LOCK_FILE}" >&2
        exit 1
    fi
    "$@" 9>&- &
    local child=$!
    trap 'kill "$child" 2>/dev/null; wait "$child" 2>/dev/null; exit 130' TERM INT
    local rc=0
    wait "$child" || rc=$?
    trap - TERM INT
    exit "$rc"
}

cmd="${1:-}"
if [ -z "$cmd" ]; then
    usage
fi
shift
project="${1:-}"
if [ -z "$project" ]; then
    usage
fi
shift

require_flock
case "$cmd" in
    acquire)
        acquire "$project"
        ;;
    release)
        release "$project"
        ;;
    run)
        run_locked "$project" "$@"
        ;;
    verify-clean)
        verify_clean "$project"
        ;;
    *)
        usage
        ;;
esac
