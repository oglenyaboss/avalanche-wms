#!/usr/bin/env bash
set -u

LOCK_FILE="${SEMINAR_DOCKER_LOCK_FILE:-/tmp/seminar-bench-docker.lock}"
HOLDER_FILE="${LOCK_FILE}.holder"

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

verify_clean() {
    local project="$1"
    local containers volumes
    containers="$(docker ps -a -q --filter "label=seminar.project=${project}" 2>/dev/null || true)"
    volumes="$(docker volume ls -q --filter "label=seminar.project=${project}" 2>/dev/null || true)"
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

acquire() {
    local project="$1"
    : >>"$LOCK_FILE"
    exec 9>"$LOCK_FILE"
    flock 9
    printf '%s\n' "$$" >"$HOLDER_FILE"
    trap 'rm -f "$HOLDER_FILE"; exit 0' TERM INT
    echo "acquired ${project} pid=$$ lock=${LOCK_FILE}" >&2
    while true; do
        sleep 3600 9>&- &
        wait $! 2>/dev/null || true
    done
}

release() {
    local project="$1"
    if [ ! -f "$HOLDER_FILE" ]; then
        echo "docker-lease.sh: no holder recorded for ${project}" >&2
        return 1
    fi
    local pid
    pid="$(cat "$HOLDER_FILE" 2>/dev/null || true)"
    if [ -z "$pid" ]; then
        rm -f "$HOLDER_FILE"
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
    while [ $i -lt 100 ]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            break
        fi
        sleep 0.1
        i=$((i + 1))
    done
    rm -f "$HOLDER_FILE"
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
    : >>"$LOCK_FILE"
    exec flock "$LOCK_FILE" "$@"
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
