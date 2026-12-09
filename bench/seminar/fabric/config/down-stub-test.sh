#!/usr/bin/env bash
# Stub-Docker regression test for fabric_down ownership (F1) and failure
# propagation (F10), plus fixed-config validation (F20). No real Docker:
# a fake `docker` in PATH records every call. Run directly:
#   bash bench/seminar/fabric/config/down-stub-test.sh
# Exits 0 only if all assertions pass.
set -u

FABRIC_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/runtime/logs"
export STUB_LOG="$TMP/docker-calls.log"
export STUB_COMPOSE_DOWN_RC="${STUB_COMPOSE_DOWN_RC:-0}"
export STUB_NETWORK_RM_RC="${STUB_NETWORK_RM_RC:-0}"
: > "$STUB_LOG"

cat > "$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> "$STUB_LOG"
case "$1 $2" in
    "images -q")
        echo "img123"; exit 0 ;;
    "ps -aq")
        # One container from our recorded package image, one foreign
        # container that merely shares the ancestor query result.
        echo "cc123"; echo "foreign999"; exit 0 ;;
    "inspect -f")
        # args: inspect -f <fmt> <id>
        case "${@: -1}" in
            cc123) echo "seminar_1.0-abc123hash-deadbeef" ;;
            foreign999) echo "ubuntu:24.04" ;;
            *) echo "unknown" ;;
        esac
        exit 0 ;;
    "rm -f")
        exit 0 ;;
    "compose -p"|"compose --profile")
        case "$*" in
            *down*) exit "${STUB_COMPOSE_DOWN_RC:-0}" ;;
            *) echo "stub compose" ; exit 0 ;;
        esac ;;
    "network inspect")
        exit 0 ;;
    "network rm")
        exit "${STUB_NETWORK_RM_RC:-0}" ;;
    "network"*)
        exit 0 ;;
    *)
        exit 0 ;;
esac
EOF
chmod +x "$TMP/bin/docker"
export PATH="$TMP/bin:$PATH"

# shellcheck disable=SC1091
. "${FABRIC_DIR}/lib.sh"

printf 'seminar_1.0:abc123hash\n' > "$TMP/runtime/chaincode-package-id.txt"

fail() { echo "FAIL: $1" >&2; exit 1; }

# F1: only the container from our recorded package image is removed.
: > "$STUB_LOG"
fabric_down sem121stub "$TMP/runtime" >/dev/null 2>&1 || fail "fabric_down should succeed on stub happy path"
grep -q "rm -f cc123" "$STUB_LOG" || fail "recorded package container cc123 not removed"
if grep -q "rm -f foreign999" "$STUB_LOG"; then
    fail "foreign container foreign999 must never be removed (F1)"
fi
echo "PASS F1: foreign container untouched, recorded cc container removed"

# F10: compose down failure propagates.
STUB_COMPOSE_DOWN_RC=1 fabric_down sem121stub "$TMP/runtime" >/dev/null 2>&1 \
    && fail "fabric_down must fail when compose down fails (F10)"
echo "PASS F10a: compose down failure propagated"

# F10: network rm failure propagates.
STUB_NETWORK_RM_RC=1 fabric_down sem121stub "$TMP/runtime" >/dev/null 2>&1 \
    && fail "fabric_down must fail when network rm fails (F10)"
echo "PASS F10b: network rm failure propagated"

# F20: non-fixed channel config is rejected before any docker resource.
: > "$STUB_LOG"
FABRIC_CHANNEL_ID=custom fabric_up raft sem121stub "$TMP/runtime" >/dev/null 2>&1
rc=$?
# fabric_up reads the global at call time; reset for cleanliness.
FABRIC_CHANNEL_ID=warehouse
[ "$rc" -eq 3 ] || fail "fabric_up with FABRIC_CHANNEL_ID=custom must return 3, got ${rc} (F20)"
if grep -q "compose" "$STUB_LOG"; then
    fail "fabric_up must not touch docker compose on config mismatch (F20)"
fi
echo "PASS F20: non-fixed FABRIC_CHANNEL_ID rejected rc=3 before docker"

echo "ALL PASS"
