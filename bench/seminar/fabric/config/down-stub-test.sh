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
export STUB_STATE="$TMP/stub-state"
mkdir -p "$STUB_STATE/present" "$STUB_STATE/pull_fail" "$STUB_STATE/pull_flaky"
: > "$STUB_LOG"

cat > "$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> "$STUB_LOG"
san_img() { printf '%s' "$1" | tr '/:' '__'; }
case "$1 $2" in
    "image inspect")
        img="${@: -1}"
        if [ -e "$STUB_STATE/present/$(san_img "$img")" ]; then
            case " $* " in
                *" -f "*) echo "sha256:stub-$(san_img "$img")" ;;
                *) echo "[{stub inspect ok}]" ;;
            esac
            exit 0
        fi
        exit 1 ;;
    "pull"* )
        img="$2"
        if [ -e "$STUB_STATE/pull_fail/$(san_img "$img")" ]; then
            exit 1
        fi
        flaky="$STUB_STATE/pull_flaky/$(san_img "$img")"
        if [ -f "$flaky" ]; then
            n="$(cat "$flaky")"
            if [ "$n" -gt 0 ] 2>/dev/null; then
                echo $((n - 1)) > "$flaky"
                exit 1
            fi
        fi
        mkdir -p "$STUB_STATE/present"
        : > "$STUB_STATE/present/$(san_img "$img")"
        echo "pulled $img"
        exit 0 ;;
    "build"* )
        img=""; prev=""
        for a in "$@"; do
            [ "$prev" = "-t" ] && img="$a"
            prev="$a"
        done
        if [ -n "$img" ]; then
            mkdir -p "$STUB_STATE/present"
            : > "$STUB_STATE/present/$(san_img "$img")"
        fi
        exit 0 ;;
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

# ---------------------------------------------------------------- pull images (R1)
# Stub-state helpers: presence files model the local image cache; pull_fail
# models a registry outage (e.g. EOF); pull_flaky/<img> = remaining failures.
san_img() { printf '%s' "$1" | tr '/:' '__'; }
clear_pull_state() {
    rm -rf "$STUB_STATE"
    mkdir -p "$STUB_STATE/present" "$STUB_STATE/pull_fail" "$STUB_STATE/pull_flaky"
}
mark_present() { mkdir -p "$STUB_STATE/present"; : > "$STUB_STATE/present/$(san_img "$1")"; }
mark_absent() { rm -f "$STUB_STATE/present/$(san_img "$1")"; }
mark_pull_fail() { mkdir -p "$STUB_STATE/pull_fail"; : > "$STUB_STATE/pull_fail/$(san_img "$1")"; }
count_pulls() { grep -c '^docker pull ' "$STUB_LOG" || true; }

PEER_IMG="hyperledger/fabric-peer:3.1.5"
ORDERER_IMG="hyperledger/fabric-orderer:3.1.5"
CCENV_IMG="hyperledger/fabric-ccenv:3.1.5"
FABRIC_PULL_ATTEMPTS=2 FABRIC_PULL_BACKOFF_SEC=0 FABRIC_NETEM=0

# Warm cache + registry unavailable -> zero pulls, IDs logged, rc 0.
clear_pull_state
mark_present "$PEER_IMG"; mark_present "$ORDERER_IMG"; mark_present "$CCENV_IMG"
mark_pull_fail "$PEER_IMG"; mark_pull_fail "$ORDERER_IMG"; mark_pull_fail "$CCENV_IMG"
: > "$STUB_LOG"
_fabric_pull_images 2>"$TMP/pull-warm.log"; rc=$?
[ "$rc" -eq 0 ] || fail "warm-cache pull must succeed without registry, got rc=$rc"
[ "$(count_pulls)" = "0" ] || fail "warm-cache must make zero pulls, log=$(cat "$STUB_LOG")"
grep -q "image ${PEER_IMG} id=sha256:stub-" "$TMP/pull-warm.log" || fail "warm peer image name+ID not logged: $(cat "$TMP/pull-warm.log")"
grep -q "image ${ORDERER_IMG} id=sha256:stub-" "$TMP/pull-warm.log" || fail "warm orderer image name+ID not logged"
grep -q "image ${CCENV_IMG} id=sha256:stub-" "$TMP/pull-warm.log" || fail "warm ccenv image name+ID not logged"
echo "PASS R1a: warm cache + registry fail -> zero pulls, image IDs logged"

# Cold: exactly the missing image is pulled once and verified by ID.
clear_pull_state
mark_present "$PEER_IMG"; mark_present "$CCENV_IMG"
: > "$STUB_LOG"
_fabric_pull_images 2>"$TMP/pull-cold.log"; rc=$?
[ "$rc" -eq 0 ] || fail "cold missing-orderer pull must succeed, got rc=$rc"
[ "$(count_pulls)" = "1" ] || fail "cold pull must pull exactly once, log=$(cat "$STUB_LOG")"
grep -q "^docker pull ${ORDERER_IMG}$" "$STUB_LOG" || fail "cold pull must pull orderer only, log=$(cat "$STUB_LOG")"
grep -q "image ${ORDERER_IMG} id=sha256:stub-" "$TMP/pull-cold.log" || fail "pulled orderer ID not verified/logged: $(cat "$TMP/pull-cold.log")"
echo "PASS R1b: cold missing image pulled once and verified by ID"

# Custom ccenv tag via FABRIC_CCENV_IMAGE is preserved (pull uses it).
clear_pull_state
mark_present "$PEER_IMG"; mark_present "$ORDERER_IMG"
FABRIC_CCENV_IMAGE="example.com/custom-ccenv:9.9"
: > "$STUB_LOG"
_fabric_pull_images 2>"$TMP/pull-ccenv.log"; rc=$?
FABRIC_CCENV_IMAGE="$CCENV_IMG"
[ "$rc" -eq 0 ] || fail "custom ccenv pull must succeed, got rc=$rc"
grep -q "^docker pull example.com/custom-ccenv:9.9$" "$STUB_LOG" || fail "custom ccenv tag not pulled, log=$(cat "$STUB_LOG")"
grep -q "image example.com/custom-ccenv:9.9 id=sha256:stub-" "$TMP/pull-ccenv.log" || fail "custom ccenv ID not logged"
echo "PASS R1c: FABRIC_CCENV_IMAGE tag preserved"

# Cold + pull failure -> nonzero (bounded retries), still preflight error.
clear_pull_state
mark_pull_fail "$PEER_IMG"
: > "$STUB_LOG"
_fabric_pull_images 2>"$TMP/pull-fail.log"; rc=$?
[ "$rc" -ne 0 ] || fail "cold pull failure must return nonzero"
[ "$(count_pulls)" = "2" ] || fail "cold pull must be bounded to FABRIC_PULL_ATTEMPTS=2 pulls, got $(count_pulls) log=$(cat "$STUB_LOG")"
echo "PASS R1d: absent image + pull failure stays an error (bounded)"

# Transient pull failure within budget -> retries and verifies.
clear_pull_state
mark_present "$ORDERER_IMG"; mark_present "$CCENV_IMG"
mkdir -p "$STUB_STATE/pull_flaky"
echo 1 > "$STUB_STATE/pull_flaky/$(san_img "$PEER_IMG")"
: > "$STUB_LOG"
FABRIC_PULL_ATTEMPTS=3 _fabric_pull_images 2>"$TMP/pull-flaky.log"; rc=$?
[ "$rc" -eq 0 ] || fail "transient pull failure must recover within budget, got rc=$rc"
[ "$(count_pulls)" = "2" ] || fail "transient peer pull must take exactly 2 attempts (retry once), pulls=$(count_pulls) log=$(cat "$STUB_LOG")"
echo "PASS R1e: transient pull failure recovers within bounded retry"

# Netem image build stays conditional (unchanged behavior).
clear_pull_state
mark_present "$PEER_IMG"; mark_present "$ORDERER_IMG"; mark_present "$CCENV_IMG"
FABRIC_NETEM=1
: > "$STUB_LOG"
_fabric_pull_images 2>"$TMP/pull-netem.log"; rc=$?
[ "$rc" -eq 0 ] || fail "netem-absent pull must succeed via build, got rc=$rc"
grep -q '^docker build .*seminar-fabric-netem:3.1.5' "$STUB_LOG" || fail "netem absent must trigger build, log=$(cat "$STUB_LOG")"
: > "$STUB_LOG"
_fabric_pull_images 2>/dev/null; rc=$?
[ "$rc" -eq 0 ] || fail "netem-present pull must succeed, got rc=$rc"
if grep -q '^docker build ' "$STUB_LOG"; then
    fail "netem present must not rebuild, log=$(cat "$STUB_LOG")"
fi
FABRIC_NETEM=0
echo "PASS R1f: netem build only when image absent (unchanged)"

echo "ALL PASS"
