#!/usr/bin/env bash
# Regression tests for docker-lease.sh (acquire/release/run/verify-clean).
# Self-contained: stub docker is generated in a temp dir; no live Docker needed.
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LEASE="$SCRIPT_DIR/docker-lease.sh"
TMP="$(mktemp -d)"
PASS=0
FAIL=0
TRACKED_PIDS=()

cleanup() {
    local pid
    for pid in "${TRACKED_PIDS[@]:-}"; do
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
    done
    rm -rf "$TMP"
}
trap cleanup EXIT

chk() {
    local name="$1" expect="$2" got="$3"
    if [ "$expect" = "$got" ]; then
        echo "PASS $name"
        PASS=$((PASS + 1))
    else
        echo "FAIL $name want=$expect got=$got"
        FAIL=$((FAIL + 1))
    fi
}

mkdir -p "$TMP/bin" "$TMP/state"
cat >"$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
state="${DOCKER_STUB_STATE:?}"
if [ -f "$state/daemon_fail" ]; then
    exit 1
fi
exit 0
STUB
chmod +x "$TMP/bin/docker"
export PATH="$TMP/bin:$PATH"
export DOCKER_STUB_STATE="$TMP/state"

# T1: acquire child is tracked, detached from stdout/fd9, and reaped on release.
export SEMINAR_DOCKER_LOCK_FILE="$TMP/t1.lock"
bash "$LEASE" acquire projT >"$TMP/t1.out" 2>"$TMP/t1.err" &
holder=$!
TRACKED_PIDS+=("$holder")
sleep 0.5
child="$(pgrep -P "$holder" 2>/dev/null | head -n 1 || true)"
chk "T1 acquire spawned tracked sleep child" "yes" "$([ -n "$child" ] && echo yes || echo no)"
TRACKED_PIDS+=("$child")
fd1="$(readlink "/proc/${child}/fd/1" 2>/dev/null || true)"
chk "T1 child stdout detached to /dev/null" "/dev/null" "$fd1"
if [ -e "/proc/${child}/fd/9" ]; then
    chk "T1 child fd9 closed" "closed" "open"
else
    chk "T1 child fd9 closed" "closed" "closed"
fi
bash "$LEASE" release projT >/dev/null 2>&1
rc=$?
chk "T1 release rc" 0 "$rc"
wait "$holder" 2>/dev/null
rc=$?
chk "T1 holder exits rc" 0 "$rc"
if kill -0 "$child" 2>/dev/null; then
    state="$(awk '{print $3}' "/proc/${child}/stat" 2>/dev/null || true)"
    if [ "$state" = "Z" ]; then
        chk "T1 sleep child reaped (not running)" "dead" "dead"
    else
        chk "T1 sleep child reaped (not running)" "dead" "alive"
    fi
else
    chk "T1 sleep child reaped (not running)" "dead" "dead"
fi
chk "T1 holder record removed" "gone" "$([ -f "$TMP/t1.lock.holder" ] && echo present || echo gone)"
unset SEMINAR_DOCKER_LOCK_FILE

# T2: release rejects malformed holder pids without claiming success.
export SEMINAR_DOCKER_LOCK_FILE="$TMP/t2.lock"
for bad in abc 0 -1 12x; do
    printf '%s projT\n' "$bad" >"$TMP/t2.lock.holder"
    out="$(bash "$LEASE" release projT 2>&1)"
    rc=$?
    chk "T2 release rejects pid '$bad'" 1 "$rc"
    case "$out" in
        *released*) chk "T2 no success claim for pid '$bad'" "no-released" "released" ;;
        *) chk "T2 no success claim for pid '$bad'" "no-released" "no-released" ;;
    esac
done
unset SEMINAR_DOCKER_LOCK_FILE

# T3: release of a wrong project is refused and the holder survives.
export SEMINAR_DOCKER_LOCK_FILE="$TMP/t3.lock"
bash "$LEASE" acquire projA >/dev/null 2>&1 &
holder=$!
TRACKED_PIDS+=("$holder")
sleep 0.5
bash "$LEASE" release projB >/dev/null 2>&1
rc=$?
chk "T3 wrong-project release rc" 1 "$rc"
if kill -0 "$holder" 2>/dev/null; then
    chk "T3 holder alive after wrong-project release" "alive" "alive"
else
    chk "T3 holder alive after wrong-project release" "alive" "dead"
fi
bash "$LEASE" release projA >/dev/null 2>&1
rc=$?
chk "T3 owner release rc" 0 "$rc"
wait "$holder" 2>/dev/null
unset SEMINAR_DOCKER_LOCK_FILE

# T4: run does not leak the lock fd to background descendants.
export SEMINAR_DOCKER_LOCK_FILE="$TMP/t4.lock"
start_ms="$(date +%s%3N)"
bash "$LEASE" run projT -- bash -c 'sleep 3 &'
rc=$?
elapsed_ms=$(( $(date +%s%3N) - start_ms ))
chk "T4 run with background descendant rc" 0 "$rc"
if [ "$elapsed_ms" -lt 2000 ]; then
    chk "T4 run returned promptly" "fast" "fast"
else
    chk "T4 run returned promptly" "fast" "slow:${elapsed_ms}ms"
fi
timeout 2 bash "$LEASE" run projT -- true
rc=$?
chk "T4 next run not blocked" 0 "$rc"
unset SEMINAR_DOCKER_LOCK_FILE

# T5: verify-clean fails closed when Docker is unavailable.
touch "$TMP/state/daemon_fail"
out="$(bash "$LEASE" verify-clean projT 2>&1)"
rc=$?
chk "T5 verify-clean daemon-fail rc" 1 "$rc"
case "$out" in
    *"clean projT"*) chk "T5 no clean claim" "no-clean" "clean" ;;
    *) chk "T5 no clean claim" "no-clean" "no-clean" ;;
esac

echo "docker-lease.test: pass=${PASS} fail=${FAIL}"
[ "$FAIL" = "0" ]
