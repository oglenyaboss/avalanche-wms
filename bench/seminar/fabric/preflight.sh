#!/usr/bin/env bash
# preflight.sh - time-boxed Fabric 3.1.5 capability gate (T4a).
#
# Takes bench/seminar/scripts/docker-lease.sh exactly once (re-exec under
# `docker-lease.sh run`), then sequentially for raft and smartbft:
#   fabric_up -> fabric_check -> fabric_down
# Every infrastructure phase (tools build, image pulls, up, channel join,
# chaincode lifecycle, probes) runs under a 900s timeout with guaranteed
# fabric_down cleanup (trap) and a final `docker-lease.sh verify-clean`.
# Outcomes are frozen in capability.json next to this script:
#   status=ready        both profiles passed live probes and were torn down
#   status=unavailable  verified infrastructure incompatibility, with
#                       failed_phase + reason (this is a completed gate)
# Code/config failures (config verify, PROBE_MISMATCH) exit 1 and NEVER
# write "unavailable".
set -u

FABRIC_DIR="$(cd "$(dirname "$0")" && pwd)"
SEMINAR_DIR="$(cd "${FABRIC_DIR}/.." && pwd)"
LEASE_SCRIPT="${SEMINAR_DIR}/scripts/docker-lease.sh"
PROJECT="${SEMINAR_PROJECT:-seminar-fabric-preflight}"
CAPABILITY_OUT="${FABRIC_CAPABILITY_OUT:-${FABRIC_DIR}/capability.json}"
PHASE_TIMEOUT="${FABRIC_PHASE_TIMEOUT:-900}"
CHECKED_AT_SHA="${CHECKED_AT_SHA:-2ac3bac}"
RUNTIME_BASE="${SEMINAR_DIR}/.runtime"
LOG_DIR="${RUNTIME_BASE}/fabric-preflight-logs"
TRACE_DIR="${RUNTIME_BASE}/fabric-preflight-traces"

if [ "${SEMINAR_FABRIC_PREFLIGHT_LEASED:-}" != "1" ]; then
    exec "$LEASE_SCRIPT" run "$PROJECT" -- \
        env SEMINAR_FABRIC_PREFLIGHT_LEASED=1 SEMINAR_PROJECT="$PROJECT" FABRIC_PHASE_TIMEOUT="$PHASE_TIMEOUT" \
        "$0" "$@"
fi

# shellcheck disable=SC1091
. "${FABRIC_DIR}/lib.sh"
export FABRIC_TOOLS_IMAGE FABRIC_CCENV_IMAGE FABRIC_WAIT_TIMEOUT FABRIC_CHANNEL_ID \
       FABRIC_CHAINCODE_NAME FABRIC_CHAINCODE_VERSION FABRIC_CHAINCODE_LABEL FABRIC_ENDORSEMENT_POLICY

mkdir -p "$LOG_DIR" "$TRACE_DIR" "${RUNTIME_BASE}/fabric-preflight-raft" "${RUNTIME_BASE}/fabric-preflight-smartbft"

RAFT_READY=false
SMARTBFT_READY=false
CURRENT_PHASE="init"
CURRENT_LOG=""
ACTIVE_RUNTIME=""

cleanup() {
    local rc=$?
    # Guaranteed teardown of whichever profile may still be up.
    if [ -n "$ACTIVE_RUNTIME" ]; then
        fabric_down "$PROJECT" "$ACTIVE_RUNTIME" >/dev/null 2>&1 || true
    fi
    if [ "$rc" -eq 0 ]; then
        "$LEASE_SCRIPT" verify-clean "$PROJECT" >/dev/null 2>&1 || rc=9
    fi
    exit "$rc"
}
trap cleanup EXIT

write_capability() {
    local status="$1" failed_phase="$2" reason_file="$3"
    python3 - "$CAPABILITY_OUT" "$status" "$failed_phase" "$reason_file" \
        "$RAFT_READY" "$SMARTBFT_READY" "$CHECKED_AT_SHA" "$PROJECT" <<'PYEOF'
import json, re, sys

out, status, failed_phase, reason_file, raft_ready, smartbft_ready, sha, project = sys.argv[1:9]
reason = ""
if reason_file:
    try:
        reason = open(reason_file).read()[-2000:]
    except OSError:
        reason = ""
# No private material in logs we persist: drop PEM blocks defensively.
reason = re.sub(r"-----BEGIN [^-]+-----.*?-----END [^-]+-----", "[redacted]", reason, flags=re.S)
data = {
    "status": status,
    "fabric_version": "3.1.5",
    "checked_at_sha": sha,
    "project": project,
    "channel_id": "warehouse",
    "chaincode": "seminar",
    "endorsement_policy": "OutOf(3, 'Org1MSP.peer', 'Org2MSP.peer', 'Org3MSP.peer', 'Org4MSP.peer')",
    "profiles": {
        "raft": {"ready": raft_ready == "true", "consensus": "etcdraft", "peers": 4, "orderers": 4},
        "smartbft": {"ready": smartbft_ready == "true", "consensus": "BFT", "peers": 4, "orderers": 4},
    },
    "raft_ready": raft_ready == "true",
    "smartbft_ready": smartbft_ready == "true",
    "failed_phase": failed_phase or None,
    "reason": reason or None,
}
open(out, "w").write(json.dumps(data, indent=2) + "\n")
print(f"capability: status={status} failed_phase={failed_phase or '-'} -> {out}")
PYEOF
}

fail_code() {
    echo "preflight: CODE/CONFIG failure in phase ${CURRENT_PHASE} (not infrastructure unavailable); see ${CURRENT_LOG}" >&2
    exit 1
}

fail_unavailable() {
    local why="$1"
    echo "preflight: infrastructure failure in phase ${CURRENT_PHASE}: ${why}" >&2
    if [ -n "$ACTIVE_RUNTIME" ]; then
        fabric_down "$PROJECT" "$ACTIVE_RUNTIME" >>"$LOG_DIR/down.log" 2>&1 || true
        ACTIVE_RUNTIME=""
    fi
    if ! "$LEASE_SCRIPT" verify-clean "$PROJECT" >>"$LOG_DIR/verify-clean.log" 2>&1; then
        echo "preflight: verify-clean failed after teardown" >&2
        cat "$LOG_DIR/verify-clean.log" >>"$CURRENT_LOG" 2>/dev/null || true
    fi
    write_capability unavailable "$CURRENT_PHASE" "$CURRENT_LOG"
    exit 0
}

# run_timed_fn <phase_name> <log_name> <fn> <args...> - functions cannot be
# exec'd by timeout(1), so run the lib function in a child bash that sources
# lib.sh. Returns cmd rc (124 on timeout).
run_timed_fn() {
    local phase="$1" log_name="$2"; shift 2
    CURRENT_PHASE="$phase"
    CURRENT_LOG="${LOG_DIR}/${log_name}.log"
    echo "=== phase ${phase} (timeout ${PHASE_TIMEOUT}s) ===" >&2
    timeout "$PHASE_TIMEOUT" bash -c '. "$1"; shift; "$@"' _ "${FABRIC_DIR}/lib.sh" "$@"         >"$CURRENT_LOG" 2>&1
    local rc=$?
    cat "$CURRENT_LOG" >&2
    return "$rc"
}

# run_timed <phase_name> <log_name> <cmd...> ; sets CURRENT_*; returns cmd rc (124 on timeout)
run_timed() {
    local phase="$1" log_name="$2"; shift 2
    CURRENT_PHASE="$phase"
    CURRENT_LOG="${LOG_DIR}/${log_name}.log"
    echo "=== phase ${phase} (timeout ${PHASE_TIMEOUT}s) ===" >&2
    timeout "$PHASE_TIMEOUT" "$@" >"$CURRENT_LOG" 2>&1
    local rc=$?
    cat "$CURRENT_LOG" >&2
    return "$rc"
}

target_arch() {
    case "$(uname -m)" in
        aarch64|arm64) echo arm64 ;;
        x86_64|amd64) echo amd64 ;;
        *) echo "$(uname -m)" ;;
    esac
}

# --- Phase: tools_build (infrastructure) ---
run_timed tools_build tools-build \
    docker build --build-arg "TARGETARCH=$(target_arch)" \
        -t "$FABRIC_TOOLS_IMAGE" "${FABRIC_DIR}/tools" \
    || fail_unavailable "tools image build failed or timed out"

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

    run_timed_fn "up_${profile}" "up-${profile}" fabric_up "$profile" "$PROJECT" "$runtime" \
        || fail_unavailable "fabric_up ${profile} failed or timed out"

    CURRENT_PHASE="check_${profile}"
    CURRENT_LOG="${LOG_DIR}/check-${profile}.log"
    echo "=== phase check_${profile} (timeout ${PHASE_TIMEOUT}s) ===" >&2
    timeout "$PHASE_TIMEOUT" bash -c '. "$1"; shift; "$@"' _ "${FABRIC_DIR}/lib.sh" \
        fabric_check "$profile" "$PROJECT" "$runtime" "$TRACE_DIR" \
        >"$CURRENT_LOG" 2>&1
    rc=$?
    cat "$CURRENT_LOG" >&2
    if [ "$rc" -eq 3 ]; then
        # PROBE_MISMATCH: chaincode/logic bug, never infrastructure status.
        fail_code
    elif [ "$rc" -ne 0 ]; then
        fail_unavailable "fabric_check ${profile} failed (rc=${rc}) or timed out"
    fi

    CURRENT_PHASE="down_${profile}"
    CURRENT_LOG="${LOG_DIR}/down-${profile}.log"
    echo "=== phase down_${profile} ===" >&2
    timeout 300 bash -c '. "$1"; shift; "$@"' _ "${FABRIC_DIR}/lib.sh" \
        fabric_down "$PROJECT" "$runtime" >"$CURRENT_LOG" 2>&1
    rc=$?
    cat "$CURRENT_LOG" >&2
    if [ "$rc" -ne 0 ]; then
        fail_unavailable "fabric_down ${profile} failed (rc=${rc})"
    fi
    ACTIVE_RUNTIME=""

    if [ "$profile" = raft ]; then RAFT_READY=true; else SMARTBFT_READY=true; fi
    echo "preflight: profile ${profile} ready and torn down" >&2
done

CURRENT_PHASE="verify_clean"
CURRENT_LOG="${LOG_DIR}/verify-clean.log"
if ! "$LEASE_SCRIPT" verify-clean "$PROJECT" >"$CURRENT_LOG" 2>&1; then
    fail_unavailable "docker-lease verify-clean failed after teardown"
fi
cat "$CURRENT_LOG" >&2

write_capability ready "" ""
echo "preflight: READY (raft + smartbft) capability written to ${CAPABILITY_OUT}" >&2
exit 0
