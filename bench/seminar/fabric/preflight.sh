#!/usr/bin/env bash
# preflight.sh - time-boxed Fabric 3.1.5 capability gate (T4a).
#
# Takes bench/seminar/scripts/docker-lease.sh exactly once (re-exec under
# `docker-lease.sh run`), then sequentially for raft and smartbft:
#   fabric_up -> fabric_check -> fabric_down
# Every phase runs under a hard timebox: `timeout -k 30 <phase>` sends TERM
# then KILL after a 30s grace, and cleanup (fabric_down, verify-clean) is
# itself bounded the same way. Phases run in their own session/process
# group (setsid); on TERM/INT from the lease the group is terminated and
# reaped BEFORE teardown and exit, so no phase can outlive the lease.
# Outcomes are frozen atomically in capability.json next to this script:
#   status=ready        both profiles passed live probes and were torn down
#   status=unavailable  verified infrastructure incompatibility, with
#                       non-empty failed_phase (incl. FABRIC_PHASE subphase)
#                       and reason; both ready flags are false
# Deterministic code/config/compile/invocation failures (rc=3 from lib:
# configtxgen/cryptogen, chaincode package/compile/policy/bootstrap
# contract errors, probe/metrics/gateway assertions, capability not
# publishable) exit nonzero and NEVER write "unavailable".
set -u

FABRIC_DIR="$(cd "$(dirname "$0")" && pwd)"
SEMINAR_DIR="$(cd "${FABRIC_DIR}/.." && pwd)"
LEASE_SCRIPT="${SEMINAR_DIR}/scripts/docker-lease.sh"
PROJECT="${SEMINAR_PROJECT:-seminar-fabric-preflight}"
CAPABILITY_OUT="${FABRIC_CAPABILITY_OUT:-${FABRIC_DIR}/capability.json}"
PHASE_TIMEOUT="${FABRIC_PHASE_TIMEOUT:-900}"
KILL_GRACE="${FABRIC_KILL_GRACE:-30}"
DOWN_TIMEOUT="${FABRIC_DOWN_TIMEOUT:-300}"
CHECKED_AT_SHA="${CHECKED_AT_SHA:-2ac3bac}"
RUNTIME_BASE="${SEMINAR_DIR}/.runtime"
LOG_DIR="${RUNTIME_BASE}/fabric-preflight-logs"
TRACE_DIR="${RUNTIME_BASE}/fabric-preflight-probe-out"

# Fixed/effective values (lib validates them; pass through the lease).
FABRIC_TOOLS_IMAGE="${FABRIC_TOOLS_IMAGE:-seminar-fabric-tools:3.1.5}"
FABRIC_NETEM_IMAGE="${FABRIC_NETEM_IMAGE:-seminar-fabric-netem:3.1.5}"
FABRIC_CCENV_IMAGE="${FABRIC_CCENV_IMAGE:-hyperledger/fabric-ccenv:3.1.5}"
FABRIC_CHANNEL_ID="${FABRIC_CHANNEL_ID:-warehouse}"
FABRIC_CHAINCODE_NAME="${FABRIC_CHAINCODE_NAME:-seminar}"
FABRIC_CHAINCODE_VERSION="${FABRIC_CHAINCODE_VERSION:-1.0}"
FABRIC_CHAINCODE_LABEL="${FABRIC_CHAINCODE_LABEL:-seminar_1.0}"
FABRIC_ENDORSEMENT_POLICY="${FABRIC_ENDORSEMENT_POLICY:-OutOf(3, 'Org1MSP.peer', 'Org2MSP.peer', 'Org3MSP.peer', 'Org4MSP.peer')}"
FABRIC_WAIT_TIMEOUT="${FABRIC_WAIT_TIMEOUT:-300}"
FABRIC_NETEM="${FABRIC_NETEM:-0}"

if [ "${SEMINAR_FABRIC_PREFLIGHT_LEASED:-}" != "1" ]; then
    exec "$LEASE_SCRIPT" run "$PROJECT" -- \
        env SEMINAR_FABRIC_PREFLIGHT_LEASED=1 SEMINAR_PROJECT="$PROJECT" \
        FABRIC_PHASE_TIMEOUT="$PHASE_TIMEOUT" FABRIC_KILL_GRACE="$KILL_GRACE" \
        FABRIC_DOWN_TIMEOUT="$DOWN_TIMEOUT" FABRIC_TOOLS_IMAGE="$FABRIC_TOOLS_IMAGE" \
        FABRIC_NETEM_IMAGE="$FABRIC_NETEM_IMAGE" FABRIC_CCENV_IMAGE="$FABRIC_CCENV_IMAGE" \
        FABRIC_CHANNEL_ID="$FABRIC_CHANNEL_ID" FABRIC_CHAINCODE_NAME="$FABRIC_CHAINCODE_NAME" \
        FABRIC_CHAINCODE_VERSION="$FABRIC_CHAINCODE_VERSION" FABRIC_CHAINCODE_LABEL="$FABRIC_CHAINCODE_LABEL" \
        FABRIC_ENDORSEMENT_POLICY="$FABRIC_ENDORSEMENT_POLICY" FABRIC_WAIT_TIMEOUT="$FABRIC_WAIT_TIMEOUT" \
        FABRIC_NETEM="$FABRIC_NETEM" FABRIC_CAPABILITY_OUT="$CAPABILITY_OUT" CHECKED_AT_SHA="$CHECKED_AT_SHA" \
        "$0" "$@"
fi

# shellcheck disable=SC1091
. "${FABRIC_DIR}/lib.sh"
export FABRIC_TOOLS_IMAGE FABRIC_NETEM_IMAGE FABRIC_CCENV_IMAGE FABRIC_WAIT_TIMEOUT FABRIC_CHANNEL_ID \
       FABRIC_CHAINCODE_NAME FABRIC_CHAINCODE_VERSION FABRIC_CHAINCODE_LABEL FABRIC_ENDORSEMENT_POLICY FABRIC_NETEM

mkdir -p "$LOG_DIR" "$TRACE_DIR" "${RUNTIME_BASE}/fabric-preflight-raft" "${RUNTIME_BASE}/fabric-preflight-smartbft"

RAFT_READY=false
SMARTBFT_READY=false
CURRENT_PHASE="init"
CURRENT_LOG=""
ACTIVE_RUNTIME=""
CHILD_PID=""
CLEANUP_DONE=false

# Bounded teardown used by signal handler, failure paths and EXIT trap.
bounded_down() {
    [ -n "$ACTIVE_RUNTIME" ] || return 0
    timeout -k 10 "$DOWN_TIMEOUT" bash -c '. "$1"; shift; "$@"' _ "${FABRIC_DIR}/lib.sh" \
        fabric_down "$PROJECT" "$ACTIVE_RUNTIME" >>"$LOG_DIR/down.log" 2>&1 \
        || echo "preflight: bounded fabric_down failed for ${ACTIVE_RUNTIME}" >&2
    ACTIVE_RUNTIME=""
}

cleanup() {
    local rc=$?
    if [ "$CLEANUP_DONE" = true ]; then
        exit "$rc"
    fi
    CLEANUP_DONE=true
    trap '' TERM INT EXIT
    bounded_down
    if [ "$rc" -eq 0 ]; then
        timeout -k 10 60 "$LEASE_SCRIPT" verify-clean "$PROJECT" >>"$LOG_DIR/verify-clean.log" 2>&1 || rc=9
    fi
    exit "$rc"
}
trap cleanup EXIT

# On TERM/INT (lease termination): terminate and REAP the foreground phase
# process group first, then bounded teardown, then exit. Nothing Docker-
# related may continue after this script exits / the lease is released.
on_signal() {
    local sig_code="$1"
    trap '' TERM INT
    if [ -n "$CHILD_PID" ]; then
        local pgid="$CHILD_PID"
        kill -TERM -- "-${pgid}" 2>/dev/null || true
        local waited=0
        while [ "$waited" -lt "$KILL_GRACE" ] && kill -0 "$pgid" 2>/dev/null; do
            sleep 1
            waited=$((waited + 1))
        done
        kill -KILL -- "-${pgid}" 2>/dev/null || true
        wait "$pgid" 2>/dev/null || true
        CHILD_PID=""
    fi
    echo "preflight: interrupted (signal), phase reaped; tearing down" >&2
    exit "$sig_code"
}
trap 'on_signal 143' TERM
trap 'on_signal 130' INT

# Atomic capability publication (tmp file in dest dir + os.replace).
# Publication failure is a hard gate failure: callers must check rc.
write_capability() {
    local status="$1" failed_phase="$2" reason_file="$3" reason_fallback="$4"
    local raft_flag=false smartbft_flag=false
    if [ "$status" = ready ]; then
        raft_flag="$RAFT_READY"
        smartbft_flag="$SMARTBFT_READY"
    fi
    # On unavailable both ready flags are published false (D3 contract),
    # regardless of any earlier profile progress.
    python3 - "$CAPABILITY_OUT" "$status" "$failed_phase" "$reason_file" "$reason_fallback" \
        "$raft_flag" "$smartbft_flag" "$CHECKED_AT_SHA" "$PROJECT" \
        "$FABRIC_CHANNEL_ID" "$FABRIC_CHAINCODE_NAME" "$FABRIC_ENDORSEMENT_POLICY" <<'PYEOF' || return 1
import json, os, re, sys

(out, status, failed_phase, reason_file, reason_fallback,
 raft_ready, smartbft_ready, sha, project, channel, chaincode, policy) = sys.argv[1:13]
reason = ""
if reason_file:
    try:
        reason = open(reason_file).read()[-2000:]
    except OSError:
        reason = ""
reason = re.sub(r"-----BEGIN [^-]+-----.*?-----END [^-]+-----", "[redacted]", reason, flags=re.S).strip()
if not reason:
    reason = reason_fallback.strip()
if status == "unavailable" and not reason:
    reason = f"infrastructure failure in phase {failed_phase or 'unknown'}"
if status == "unavailable" and not failed_phase:
    failed_phase = "unknown"
data = {
    "status": status,
    "fabric_version": "3.1.5",
    "checked_at_sha": sha,
    "project": project,
    "channel_id": channel,
    "chaincode": chaincode,
    "endorsement_policy": policy,
    "profiles": {
        "raft": {"ready": raft_ready == "true", "consensus": "etcdraft", "peers": 4, "orderers": int(os.environ.get("FABRIC_ORDERERS", "4"))},
        "smartbft": {"ready": smartbft_ready == "true", "consensus": "BFT", "peers": 4, "orderers": int(os.environ.get("FABRIC_ORDERERS", "4"))},
    },
    "raft_ready": raft_ready == "true",
    "smartbft_ready": smartbft_ready == "true",
    "failed_phase": failed_phase or None,
    "reason": (reason or None) if status == "unavailable" else None,
}
parent = os.path.dirname(os.path.abspath(out))
tmp = os.path.join(parent, f".{os.path.basename(out)}.tmp{os.getpid()}")
with open(tmp, "w") as f:
    f.write(json.dumps(data, indent=2) + "\n")
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, out)
print(f"capability: status={status} failed_phase={failed_phase or '-'} -> {out}")
PYEOF
}

fail_code() {
    echo "preflight: CODE/CONFIG failure in phase ${CURRENT_PHASE} (not infrastructure unavailable); see ${CURRENT_LOG}" >&2
    exit 1
}

# Last FABRIC_PHASE marker from the current phase log (subphase detail).
last_subphase() {
    if [ -n "$CURRENT_LOG" ] && [ -f "$CURRENT_LOG" ]; then
        grep -a '^FABRIC_PHASE=' "$CURRENT_LOG" 2>/dev/null | tail -n 1 | sed 's/^FABRIC_PHASE=//; s/ .*//'
    fi
}

fail_unavailable() {
    local why="$1"
    local sub
    sub="$(last_subphase)"
    local phase_label="$CURRENT_PHASE"
    if [ -n "$sub" ] && [ "$sub" != "$CURRENT_PHASE" ]; then
        phase_label="${CURRENT_PHASE}:${sub}"
    fi
    echo "preflight: infrastructure failure in phase ${phase_label}: ${why}" >&2
    bounded_down
    local verify_note=""
    if ! timeout -k 10 60 "$LEASE_SCRIPT" verify-clean "$PROJECT" >>"$LOG_DIR/verify-clean.log" 2>&1; then
        verify_note="verify-clean failed after teardown (see verify-clean.log)"
        echo "preflight: verify-clean failed after teardown" >&2
    fi
    CURRENT_PHASE="$phase_label"
    if ! write_capability unavailable "$phase_label" "$CURRENT_LOG" "${why} ${verify_note}"; then
        echo "preflight: capability publication FAILED" >&2
        exit 9
    fi
    exit 0
}

# Run a phase command in its own session with hard timeout+kill-after.
# Sets CHILD_PID while running so TERM/INT traps can reap the group.
run_bg_phase() {
    local phase="$1" log_name="$2" timeout_s="$3"; shift 3
    CURRENT_PHASE="$phase"
    CURRENT_LOG="${LOG_DIR}/${log_name}.log"
    echo "=== phase ${phase} (timeout ${timeout_s}s, kill-after ${KILL_GRACE}s) ===" >&2
    setsid timeout -k "$KILL_GRACE" "$timeout_s" "$@" >"$CURRENT_LOG" 2>&1 &
    CHILD_PID=$!
    wait "$CHILD_PID"
    local rc=$?
    CHILD_PID=""
    cat "$CURRENT_LOG" >&2
    return "$rc"
}

run_timed() {
    local phase="$1" log_name="$2"; shift 2
    run_bg_phase "$phase" "$log_name" "$PHASE_TIMEOUT" "$@"
}

run_timed_fn() {
    local phase="$1" log_name="$2"; shift 2
    run_bg_phase "$phase" "$log_name" "$PHASE_TIMEOUT" \
        bash -c '. "$1"; shift; "$@"' _ "${FABRIC_DIR}/lib.sh" "$@"
}

target_arch() {
    case "$(uname -m)" in
        aarch64|arm64) echo arm64 ;;
        x86_64|amd64) echo amd64 ;;
        *) echo "$(uname -m)" ;;
    esac
}

# --- Phase: tools_build (infra, unless deterministic Dockerfile error) ---
run_timed tools_build tools-build \
    bash -c 'docker build --build-arg "TARGETARCH=$1" -t "$2" "$3" && docker build -f "$3/netem.Dockerfile" -t "$4" "$3"' \
    _ "$(target_arch)" "$FABRIC_TOOLS_IMAGE" "${FABRIC_DIR}/tools" "$FABRIC_NETEM_IMAGE"
rc=$?
if [ "$rc" -ne 0 ]; then
    if grep -Eiq "dockerfile parse|unknown instruction|syntax error|failed to solve.*process.*did not complete.*\"/(bin/sh|bin/bash)\"|missing \"as\"|unknown flag" "$CURRENT_LOG"; then
        fail_code
    fi
    fail_unavailable "tools/netem image build failed or timed out (rc=${rc})"
fi

# --- Phase: config_verify (CODE - failure is never "unavailable") ---
mkdir -p "${LOG_DIR}/verify-work"
run_timed config_verify config-verify \
    docker run --rm -v "${FABRIC_DIR}/config:/config:ro" -v "${LOG_DIR}:/work" \
        "$FABRIC_TOOLS_IMAGE" bash /config/verify-config.sh /work/verify-work \
    || fail_code
grep -q "PASS smartbft" "$CURRENT_LOG" || fail_code

# --- Per-profile live preflight ---
for profile in raft smartbft; do
    runtime="${RUNTIME_BASE}/fabric-preflight-${profile}"
    ACTIVE_RUNTIME="$runtime"

    run_timed_fn "up_${profile}" "up-${profile}" fabric_up "$profile" "$PROJECT" "$runtime"
    rc=$?
    if [ "$rc" -eq 3 ]; then
        fail_code
    elif [ "$rc" -ne 0 ]; then
        fail_unavailable "fabric_up ${profile} failed or timed out (rc=${rc})"
    fi

    run_timed_fn "check_${profile}" "check-${profile}" \
        fabric_check "$profile" "$PROJECT" "$runtime" "$TRACE_DIR"
    rc=$?
    if [ "$rc" -eq 3 ]; then
        # Deterministic code/config/probe failure: never unavailable.
        fail_code
    elif [ "$rc" -ne 0 ]; then
        fail_unavailable "fabric_check ${profile} failed or timed out (rc=${rc})"
    fi

    run_bg_phase "down_${profile}" "down-${profile}" "$DOWN_TIMEOUT" \
        bash -c '. "$1"; shift; "$@"' _ "${FABRIC_DIR}/lib.sh" \
        fabric_down "$PROJECT" "$runtime"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        fail_unavailable "fabric_down ${profile} failed (rc=${rc})"
    fi
    ACTIVE_RUNTIME=""

    if [ "$profile" = raft ]; then RAFT_READY=true; else SMARTBFT_READY=true; fi
    echo "preflight: profile ${profile} ready and torn down" >&2
done

CURRENT_PHASE="verify_clean"
CURRENT_LOG="${LOG_DIR}/verify-clean.log"
if ! timeout -k 10 60 "$LEASE_SCRIPT" verify-clean "$PROJECT" >"$CURRENT_LOG" 2>&1; then
    fail_unavailable "docker-lease verify-clean failed after teardown"
fi
cat "$CURRENT_LOG" >&2

if ! write_capability ready "" "" ""; then
    echo "preflight: capability publication FAILED" >&2
    exit 9
fi
echo "preflight: READY (raft + smartbft) capability written to ${CAPABILITY_OUT}" >&2
exit 0
