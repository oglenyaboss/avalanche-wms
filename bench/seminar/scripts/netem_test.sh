#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
NETEM="${SCRIPT_DIR}/netem.sh"

PASS=0
FAIL=0
SUITE_ROOT="$(mktemp -d)"
CASE_NUM=0

cleanup() {
    rm -rf "$SUITE_ROOT"
}
trap cleanup EXIT

ok() {
    PASS=$((PASS + 1))
    echo "PASS: $1"
}

not_ok() {
    FAIL=$((FAIL + 1))
    echo "FAIL: $1"
}

check() {
    local desc="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        ok "$desc"
    else
        not_ok "$desc"
    fi
}

json_field_is() {
    local file="$1" expr="$2"
    python3 - "$file" "$expr" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
expr = sys.argv[2]
try:
    result = eval(expr, {}, {"d": d})
except Exception as e:
    print(e, file=sys.stderr)
    sys.exit(1)
sys.exit(0 if result else 1)
PY
}

setup_state() {
    CASE_NUM=$((CASE_NUM + 1))
    ROOT="$SUITE_ROOT/case-$CASE_NUM"
    export NETEM_SHIM_STATE="$ROOT/state"
    mkdir -p "$ROOT/bin" "$NETEM_SHIM_STATE"
    cat >"$ROOT/bin/docker" <<'SHIM'
#!/usr/bin/env bash
set -u
STATE="${NETEM_SHIM_STATE:?}"
mkdir -p "$STATE"
echo "docker $*" >>"$STATE/calls.log"
resolve_name() {
    case "$1" in
        *[!0-9a-f]*|"") printf '%s' "$1" ;;
        *)
            if [ "${#1}" -eq 64 ]; then
                for f in "$STATE"/*.id; do
                    [ -f "$f" ] || continue
                    if [ "$(cat "$f")" = "$1" ]; then
                        basename "$f" .id
                        return
                    fi
                done
            fi
            printf '%s' "$1"
            ;;
    esac
}
cmd="${1:-}"
if [ "$#" -gt 0 ]; then shift; fi
last=""
for a in "$@"; do last="$a"; done
case "$cmd" in
    inspect)
        fmt=""
        container=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -f|--format) fmt="${2:-}"; shift 2 ;;
                --format=*) fmt="${1#--format=}"; shift ;;
                *) container="$1"; shift ;;
            esac
        done
        container="$(resolve_name "$container")"
        if [ -n "${SHIM_INSPECT_FAIL_AFTER_KILL_CONTAINER:-}" ] && [ "$container" = "$SHIM_INSPECT_FAIL_AFTER_KILL_CONTAINER" ] && [ -f "$STATE/$container.killed" ]; then
            echo "inspect failed (shim)" >&2
            exit 1
        fi
        if [ ! -f "$STATE/$container.running" ]; then
            echo "No such object: $container" >&2
            exit 1
        fi
        case "$fmt" in
            *'"running"'*)
                python3 - "$STATE/$container" <<'PYEOF'
import json, os, sys
base = sys.argv[1]
def read(name):
    try:
        with open(base + "." + name) as fh:
            return fh.read()
    except FileNotFoundError:
        return ""
print(json.dumps({"id": read("id").strip(), "running": read("running") == "true", "bench": read("bench"), "project": read("project")}))
PYEOF
                ;;
            *State.Running*) cat "$STATE/$container.running" ;;
            *seminar.bench*) cat "$STATE/$container.bench" 2>/dev/null || echo true ;;
            *seminar.project*) cat "$STATE/$container.project" 2>/dev/null || echo proj ;;
            *.Id*) cat "$STATE/$container.id" 2>/dev/null || printf 'id-%s' "$container" ;;
            *) echo "{}" ;;
        esac
        ;;
    kill)
        container="$(resolve_name "$last")"
        if [ -n "${SHIM_FAIL_KILL_CONTAINER:-}" ] && [ "$container" = "$SHIM_FAIL_KILL_CONTAINER" ]; then
            echo "docker kill failed (shim)" >&2
            exit 1
        fi
        printf 'false' >"$STATE/$container.running"
        : >"$STATE/$container.killed"
        ;;
    start)
        container="$(resolve_name "$last")"
        printf 'true' >"$STATE/$container.running"
        rm -f "$STATE/$container.killed"
        port="$(cat "$STATE/$container.port" 2>/dev/null || echo 31000)"
        printf '%s' $((port + 1)) >"$STATE/$container.port"
        if [ -n "${SHIM_HEIGHT_AFTER_START:-}" ]; then
            printf '%s' "$SHIM_HEIGHT_AFTER_START" >"$STATE/$container.height"
        fi
        ;;
    exec)
        # docker exec <peer> ping -c 1 -W 1 <target>
        last="$(resolve_name "$last")"
        if [ -f "$STATE/$last.running" ] && [ "$(cat "$STATE/$last.running")" != "true" ]; then
            exit 1
        fi
        exit 0
        ;;
    *)
        echo "docker shim: unsupported command $cmd" >&2
        exit 1
        ;;
esac
SHIM
    chmod +x "$ROOT/bin/docker"
    cat >"$ROOT/bin/curl" <<'CURLSHIM'
#!/usr/bin/env bash
echo "curl $*" >>"${NETEM_SHIM_STATE:?}/calls.log"
exit 1
CURLSHIM
    chmod +x "$ROOT/bin/curl"
    for c in proj-val1 proj-val3 proj-val4; do
        printf 'true' >"$NETEM_SHIM_STATE/$c.running"
        printf 'true' >"$NETEM_SHIM_STATE/$c.bench"
        printf 'proj' >"$NETEM_SHIM_STATE/$c.project"
        printf '100' >"$NETEM_SHIM_STATE/$c.height"
        case "$c" in
            proj-val1) printf '%064d' 1 >"$NETEM_SHIM_STATE/$c.id" ;;
            proj-val3) printf '%064d' 3 >"$NETEM_SHIM_STATE/$c.id" ;;
            proj-val4) printf '%064d' 4 >"$NETEM_SHIM_STATE/$c.id" ;;
        esac
        printf '31003' >"$NETEM_SHIM_STATE/$c.port"
    done
    : >"$NETEM_SHIM_STATE/calls.log"
    local now_ms
    now_ms="$(date +%s%3N)"
    printf '{"trace_start_ts_ms": %s}\n' "$now_ms" >"$ROOT/trace-start.json"
    export PATH="$ROOT/bin:$PATH"
    unset SHIM_FAIL_KILL_CONTAINER SHIM_INSPECT_FAIL_AFTER_KILL_CONTAINER SHIM_HEIGHT_AFTER_START KILL2_RESYNC_PROBE_CMD KILL2_HEIGHT_AT_STOP KILL1_RESYNC_PROBE_CMD || true
}

run_netem() {
    timeout 30 bash "$NETEM" "$@"
}

echo "== kill2-cycle happy path =="
setup_state
export KILL2_RESYNC_TIMEOUT_SEC=10
export KILL2_POLL_INTERVAL_SEC=0.1
export KILL2_RESYNC_PROBE_CMD='
if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then
    printf "%s" "$(( $(cat "$NETEM_SHIM_STATE/before_probe_count" 2>/dev/null || echo 0) + 1 ))" > "$NETEM_SHIM_STATE/before_probe_count"
    echo "probe before_stop $KILL2_TARGET_CONTAINER $KILL2_PEER_CONTAINER" >> "$NETEM_SHIM_STATE/calls.log"
    cat "$NETEM_SHIM_STATE/$KILL2_TARGET_CONTAINER.height"
    exit 0
fi
echo "probe resync $KILL2_TARGET_CONTAINER $KILL2_PEER_CONTAINER height_at_stop=$KILL2_HEIGHT_AT_STOP" >> "$NETEM_SHIM_STATE/calls.log"
printf "%s" "$KILL2_HEIGHT_AT_STOP" > "$NETEM_SHIM_STATE/resync_height_at_stop"
hfile="$NETEM_SHIM_STATE/$KILL2_TARGET_CONTAINER.height"
cfile="$NETEM_SHIM_STATE/resync_probe_count"
n=$(cat "$cfile" 2>/dev/null || echo 0); n=$((n + 1)); printf "%s" "$n" > "$cfile"
if [ "$n" -ge 2 ]; then printf "101" > "$hfile"; fi
cat "$hfile"
'
port_before="$(cat "$NETEM_SHIM_STATE/proj-val3.port")"
run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj
rc=$?
if [ "$rc" -eq 0 ]; then ok "happy path exits 0"; else not_ok "happy path exits 0 (rc=$rc)"; fi
check "fault_type is kill2" json_field_is "$ROOT/fault.json" "d.get('fault_type') == 'kill2'"
check "target_nodes logical ids" json_field_is "$ROOT/fault.json" "d.get('target_nodes') == ['val3', 'val4']"
check "target_containers docker names" json_field_is "$ROOT/fault.json" "d.get('target_containers') == ['proj-val3', 'proj-val4']"
check "restarted_nodes only val3" json_field_is "$ROOT/fault.json" "d.get('restarted_nodes') == ['val3']"
check "kept_down_nodes val4" json_field_is "$ROOT/fault.json" "d.get('kept_down_nodes') == ['val4']"
check "kept_down_confirmed true" json_field_is "$ROOT/fault.json" "d.get('kept_down_confirmed') is True"
check "timestamps ordered present" json_field_is "$ROOT/fault.json" "d.get('actual_stop_ts_ms') and d.get('observed_loss_ts_ms') and d.get('actual_start_ts_ms') and d.get('resync_ts_ms') and d['actual_stop_ts_ms'] <= d['observed_loss_ts_ms'] <= d['actual_start_ts_ms'] <= d['resync_ts_ms']"
check "both SIGKILLs issued" grep -q "docker kill -s SIGKILL 0000000000000000000000000000000000000000000000000000000000000003" "$NETEM_SHIM_STATE/calls.log"
check "second SIGKILL issued" grep -q "docker kill -s SIGKILL 0000000000000000000000000000000000000000000000000000000000000004" "$NETEM_SHIM_STATE/calls.log"
if grep -q "docker start 0000000000000000000000000000000000000000000000000000000000000004" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "target2 is never started"
else
    ok "target2 is never started"
fi
check "target1 started" grep -q "docker start 0000000000000000000000000000000000000000000000000000000000000003" "$NETEM_SHIM_STATE/calls.log"
check "target1 port changed on restart" test "$(cat "$NETEM_SHIM_STATE/proj-val3.port")" != "$port_before"
check "resync required height>height_at_stop (frozen first probe rejected)" test "$(cat "$NETEM_SHIM_STATE/resync_probe_count")" -ge 2
check "before_stop probe ran exactly once before kills" test "$(cat "$NETEM_SHIM_STATE/before_probe_count")" = "1"
check "resync received numeric height_at_stop from before_stop" test "$(cat "$NETEM_SHIM_STATE/resync_height_at_stop")" = "100"
probe_line="$(grep -n "probe before_stop" "$NETEM_SHIM_STATE/calls.log" | head -n 1 | cut -d: -f1)"
kill_line="$(grep -n "docker kill -s SIGKILL 0000000000000000000000000000000000000000000000000000000000000003" "$NETEM_SHIM_STATE/calls.log" | head -n 1 | cut -d: -f1)"
check "before_stop probe logged before first kill" test -n "$probe_line" -a -n "$kill_line" -a "$probe_line" -lt "$kill_line"

echo "== kill2-cycle project mismatch =="
setup_state
printf 'other-proj' >"$NETEM_SHIM_STATE/proj-val4.project"
run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj
rc=$?
if [ "$rc" -ne 0 ]; then ok "project mismatch exits nonzero"; else not_ok "project mismatch exits nonzero"; fi
if grep -q "docker kill" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "project mismatch issues no docker kill"
else
    ok "project mismatch issues no docker kill"
fi
check "project mismatch recorded in fault.json" json_field_is "$ROOT/fault.json" "d.get('fault_type') == 'kill2' and 'val4' in (d.get('target_errors') or {})"

echo "== kill2-cycle missing exact dotted labels fail closed =="
setup_state
rm -f "$NETEM_SHIM_STATE/proj-val4.bench" "$NETEM_SHIM_STATE/proj-val4.project"
run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj
rc=$?
if [ "$rc" -ne 0 ]; then ok "missing exact labels exits nonzero"; else not_ok "missing exact labels exits nonzero"; fi
if grep -q "docker kill" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "missing exact labels issues no docker kill"
else
    ok "missing exact labels issues no docker kill"
fi

echo "== kill2-cycle missing container id fails closed =="
setup_state
rm -f "$NETEM_SHIM_STATE/proj-val3.id"
run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj
rc=$?
if [ "$rc" -ne 0 ]; then ok "missing id exits nonzero"; else not_ok "missing id exits nonzero"; fi
if grep -q "docker kill" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "missing id issues no docker kill"
else
    ok "missing id issues no docker kill"
fi

echo "== kill2-cycle duplicate resolved IDs fail closed =="
setup_state
cat "$NETEM_SHIM_STATE/proj-val3.id" >"$NETEM_SHIM_STATE/proj-val4.id"
run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj
rc=$?
if [ "$rc" -ne 0 ]; then ok "duplicate resolved id exits nonzero"; else not_ok "duplicate resolved id exits nonzero"; fi
if grep -q "docker kill" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "duplicate resolved id issues no docker kill"
else
    ok "duplicate resolved id issues no docker kill"
fi

echo "== kill2-cycle name replacement during baseline probe fails before kill =="
setup_state
export KILL2_RESYNC_PROBE_CMD='
if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then
    printf "%064d" 9 > "$NETEM_SHIM_STATE/$KILL2_TARGET_CONTAINER.id"
    printf "other-proj" > "$NETEM_SHIM_STATE/$KILL2_TARGET_CONTAINER.project"
    echo 100
else
    echo 101
fi'
run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj
rc=$?
if [ "$rc" -ne 0 ]; then ok "replacement during probe exits nonzero"; else not_ok "replacement during probe exits nonzero"; fi
if grep -q "docker kill" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "replacement during probe issues no docker kill"
else
    ok "replacement during probe issues no docker kill"
fi

echo "== kill2-cycle second kill failure =="
setup_state
export SHIM_FAIL_KILL_CONTAINER=proj-val4
export KILL2_RESYNC_PROBE_CMD='if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then echo 100; else echo 101; fi'
run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj
rc=$?
if [ "$rc" -ne 0 ]; then ok "second kill failure exits nonzero"; else not_ok "second kill failure exits nonzero"; fi
check "second kill failure in target_errors" json_field_is "$ROOT/fault.json" "'val4' in (d.get('target_errors') or {})"
if grep -q "docker start" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "kill failure restarts nothing"
else
    ok "kill failure restarts nothing"
fi

echo "== kill2-cycle inspect error is not a stop =="
setup_state
export SHIM_INSPECT_FAIL_AFTER_KILL_CONTAINER=proj-val4
export KILL2_RESYNC_PROBE_CMD='if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then echo 100; else echo 101; fi'
run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj
rc=$?
if [ "$rc" -ne 0 ]; then ok "inspect failure after kill exits nonzero"; else not_ok "inspect failure after kill exits nonzero"; fi
check "unconfirmed stop in target_errors" json_field_is "$ROOT/fault.json" "'val4' in (d.get('target_errors') or {})"
if grep -q "docker start" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "inspect failure restarts nothing"
else
    ok "inspect failure restarts nothing"
fi

echo "== kill2-cycle empty before_stop baseline fails before kill =="
setup_state
export KILL2_RESYNC_PROBE_CMD='if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then exit 0; fi; echo 101'
run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj
rc=$?
if [ "$rc" -ne 0 ]; then ok "empty before_stop exits nonzero"; else not_ok "empty before_stop exits nonzero"; fi
if grep -q "docker kill" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "empty before_stop issues no docker kill"
else
    ok "empty before_stop issues no docker kill"
fi
check "empty before_stop diagnosed in fault.json" json_field_is "$ROOT/fault.json" "d.get('error') == 'resync_baseline_unavailable' and 'val3' in (d.get('target_errors') or {})"

echo "== kill2-cycle exit-0 empty resync output fails closed =="
setup_state
export KILL2_RESYNC_TIMEOUT_SEC=10
export KILL2_RESYNC_PROBE_CMD='if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then echo 100; exit 0; fi; exit 0'
run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj
rc=$?
if [ "$rc" -ne 0 ]; then ok "empty resync output exits nonzero"; else not_ok "empty resync output exits nonzero"; fi
check "empty resync has no resync_ts and is diagnosed" json_field_is "$ROOT/fault.json" "d.get('resync_ts_ms') is None and d.get('error') == 'resync_probe_unavailable' and 'val3' in (d.get('target_errors') or {})"
check "empty resync still restarted only target1" grep -q "docker start 0000000000000000000000000000000000000000000000000000000000000003" "$NETEM_SHIM_STATE/calls.log"

echo "== kill2-cycle pre-state recheck after wait =="
setup_state
export KILL2_RESYNC_PROBE_CMD='if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then echo 100; else echo 101; fi'
timeout 30 bash "$NETEM" kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 2 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj &
pid=$!
sleep 0.5
printf 'other-proj' >"$NETEM_SHIM_STATE/proj-val3.project"
wait "$pid"
rc=$?
if [ "$rc" -ne 0 ]; then ok "label change during wait exits nonzero"; else not_ok "label change during wait exits nonzero"; fi
if grep -q "docker kill" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "label change during wait issues no docker kill"
else
    ok "label change during wait issues no docker kill"
fi
check "recheck failure diagnosed" json_field_is "$ROOT/fault.json" "d.get('error') == 'pre_state_failed'"

echo "== kill2-cycle SIGTERM during pre-stop probe =="
setup_state
export KILL2_RESYNC_PROBE_CMD='if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then sleep 2; echo 100; else echo 101; fi'
bash "$NETEM" kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj &
pid=$!
sleep 0.5
kill -TERM "$pid" 2>/dev/null || true
wait "$pid"
rc=$?
if [ "$rc" -eq 143 ]; then ok "SIGTERM during probe exits 143"; else not_ok "SIGTERM during probe exits 143 (rc=$rc)"; fi
if grep -q "docker kill" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "SIGTERM during probe issues no docker kill"
else
    ok "SIGTERM during probe issues no docker kill"
fi

echo "== kill2-cycle SIGTERM =="
setup_state
export KILL2_RESYNC_PROBE_CMD='if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then echo 100; else echo 101; fi'
bash "$NETEM" kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 30 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj &
pid=$!
tries=0
while ! grep -q "docker kill -s SIGKILL 0000000000000000000000000000000000000000000000000000000000000004" "$NETEM_SHIM_STATE/calls.log" 2>/dev/null && [ "$tries" -lt 50 ]; do
    sleep 0.1
    tries=$((tries + 1))
done
kill -TERM "$pid" 2>/dev/null || true
wait "$pid"
rc=$?
if [ "$rc" -eq 143 ]; then ok "SIGTERM exits 143 promptly"; else not_ok "SIGTERM exits 143 promptly (rc=$rc)"; fi
if grep -q "docker start" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "SIGTERM starts no container"
else
    ok "SIGTERM starts no container"
fi

echo "== kill2-cycle SIGINT direct background =="
setup_state
export KILL2_RESYNC_PROBE_CMD='if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then echo 100; else echo 101; fi'
bash "$NETEM" kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 30 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj &
pid=$!
tries=0
while ! grep -q "docker kill -s SIGKILL 0000000000000000000000000000000000000000000000000000000000000004" "$NETEM_SHIM_STATE/calls.log" 2>/dev/null && [ "$tries" -lt 50 ]; do
    sleep 0.1
    tries=$((tries + 1))
done
kill -INT "$pid" 2>/dev/null || true
wait "$pid"
rc=$?
if [ "$rc" -eq 130 ]; then ok "direct SIGINT exits 130"; else not_ok "direct SIGINT exits 130 (rc=$rc)"; fi
if grep -q "docker start" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "direct SIGINT starts no container"
else
    ok "direct SIGINT starts no container"
fi

echo "== kill2-cycle SIGTERM during delayed resync probe =="
setup_state
export KILL2_RESYNC_TIMEOUT_SEC=10
export KILL2_RESYNC_PROBE_CMD='if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then echo 100; else touch "$NETEM_SHIM_STATE/resync-started"; sleep 5; echo 101; fi'
bash "$NETEM" kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj &
pid=$!
tries=0
while [ ! -f "$NETEM_SHIM_STATE/resync-started" ] && [ "$tries" -lt 100 ]; do
    sleep 0.1
    tries=$((tries + 1))
done
check "delayed probe entered the resync phase" test -f "$NETEM_SHIM_STATE/resync-started"
t0="$(date +%s%3N)"
kill -TERM "$pid" 2>/dev/null || true
wait "$pid"
rc=$?
t1="$(date +%s%3N)"
if [ "$rc" -eq 143 ]; then ok "TERM during resync probe exits 143"; else not_ok "TERM during resync probe exits 143 (rc=$rc)"; fi
check "TERM during resync probe is prompt" test $((t1 - t0)) -lt 1500
check "TERM during resync probe claims no resync" json_field_is "$ROOT/fault.json" "d.get('resync_ts_ms') is None and d.get('error') == 'interrupted'"

echo "== kill2-cycle exact project values with pipe and trailing newline =="
for suffix_case in pipe newline; do
    setup_state
    if [ "$suffix_case" = "pipe" ]; then
        printf 'proj|' >"$NETEM_SHIM_STATE/proj-val3.project"
    else
        printf 'proj\n' >"$NETEM_SHIM_STATE/proj-val3.project"
    fi
    run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
        --target1-id val3 --target2-id val4 --project proj
    rc=$?
    if [ "$rc" -ne 0 ]; then ok "project suffix $suffix_case exits nonzero"; else not_ok "project suffix $suffix_case exits nonzero"; fi
    if grep -q "docker kill" "$NETEM_SHIM_STATE/calls.log"; then
        not_ok "project suffix $suffix_case issues no docker kill"
    else
        ok "project suffix $suffix_case issues no docker kill"
    fi
    check "project suffix $suffix_case diagnosed as mismatch" json_field_is "$ROOT/fault.json" "(d.get('target_errors') or {}).get('val3') == 'project_label_mismatch'"
done

echo "== kill2-cycle env without SIGINT reset support =="
setup_state
mkdir -p "$ROOT/noenvbin"
cat >"$ROOT/noenvbin/env" <<'ENVSHIM'
#!/usr/bin/env bash
for a in "$@"; do
    case "$a" in
        --default-signal*) echo "env: unsupported option --default-signal" >&2; exit 1 ;;
    esac
done
exec /usr/bin/env "$@"
ENVSHIM
chmod +x "$ROOT/noenvbin/env"
PATH="$ROOT/noenvbin:$PATH" timeout 30 bash "$NETEM" kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" --target1-id val3 --target2-id val4 --project proj >"$ROOT/noenv.out" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then ok "unsupported env live exits nonzero"; else not_ok "unsupported env live exits nonzero"; fi
check "unsupported env diagnostic mentions --default-signal" grep -q "default-signal" "$ROOT/noenv.out"
if grep -q "docker" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "unsupported env makes no docker call"
else
    ok "unsupported env makes no docker call"
fi
PATH="$ROOT/noenvbin:$PATH" bash "$NETEM" kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" --target1-id val3 --target2-id val4 --project proj --dry-run >/dev/null 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then ok "unsupported env still allows dry-run"; else not_ok "unsupported env still allows dry-run (rc=$rc)"; fi

echo "== kill2-cycle second target stops during baseline probe =="
setup_state
export KILL2_RESYNC_PROBE_CMD='if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then printf "false" > "$NETEM_SHIM_STATE/proj-val4.running"; echo 100; else echo 101; fi'
run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj
rc=$?
if [ "$rc" -ne 0 ]; then ok "target2 stopped during baseline exits nonzero"; else not_ok "target2 stopped during baseline exits nonzero"; fi
if grep -q "docker kill" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "target2 stopped during baseline issues no kill"
else
    ok "target2 stopped during baseline issues no kill"
fi
check "target2 stop reported as per-target not_running" json_field_is "$ROOT/fault.json" "d.get('error') == 'pre_state_failed' and (d.get('target_errors') or {}).get('val4') == 'not_running'"

echo "== kill2-cycle without custom probe ignores RPC/static fallbacks =="
setup_state
export KILL2_RPC_URL='http://127.0.0.1:9'
export KILL2_HEIGHT_AT_STOP=100
run_netem kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj
rc=$?
if [ "$rc" -ne 0 ]; then ok "no custom probe exits nonzero"; else not_ok "no custom probe exits nonzero"; fi
if grep -q "curl" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "no custom probe never runs curl"
else
    ok "no custom probe never runs curl"
fi
if grep -qE "docker (kill|start)" "$NETEM_SHIM_STATE/calls.log"; then
    not_ok "no custom probe issues no kill/start"
else
    ok "no custom probe issues no kill/start"
fi
check "no custom probe diagnosed baseline unavailable" json_field_is "$ROOT/fault.json" "d.get('error') == 'resync_baseline_unavailable'"

echo "== kill2-cycle basename invocation =="
setup_state
export KILL2_RESYNC_PROBE_CMD='if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then echo 100; else echo 101; fi'
(cd "$SCRIPT_DIR" && timeout 30 bash netem.sh kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" --target1-id val3 --target2-id val4 --project proj)
rc=$?
if [ "$rc" -eq 0 ]; then ok "basename live invocation succeeds"; else not_ok "basename live invocation succeeds (rc=$rc)"; fi
(cd "$SCRIPT_DIR" && bash netem.sh kill2-cycle a b p /unused/trace 0 1 /unused/fault --target1-id a --target2-id b --project proj --dry-run) >/dev/null 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then ok "basename dry-run succeeds"; else not_ok "basename dry-run succeeds (rc=$rc)"; fi

echo "== kill2-cycle TERM after resync deadline during in-flight probe =="
setup_state
export KILL2_RESYNC_TIMEOUT_SEC=1
export KILL2_RESYNC_PROBE_CMD='if [ "$KILL2_PROBE_PHASE" = "before_stop" ]; then echo 100; else echo resync-started >> "$NETEM_SHIM_STATE/calls.log"; sleep 5; echo 101; fi'
bash "$NETEM" kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault.json" \
    --target1-id val3 --target2-id val4 --project proj &
pid=$!
tries=0
while ! grep -q "resync-started" "$NETEM_SHIM_STATE/calls.log" 2>/dev/null && [ "$tries" -lt 100 ]; do
    sleep 0.1
    tries=$((tries + 1))
done
sleep 1.15
t0="$(date +%s%3N)"
kill -TERM "$pid" 2>/dev/null || true
wait "$pid"
rc=$?
t1="$(date +%s%3N)"
if [ "$rc" -eq 143 ]; then ok "TERM after deadline exits 143"; else not_ok "TERM after deadline exits 143 (rc=$rc)"; fi
check "TERM after deadline is prompt" test $((t1 - t0)) -lt 1500
check "TERM after deadline reports interrupted without resync" json_field_is "$ROOT/fault.json" "d.get('resync_ts_ms') is None and d.get('error') == 'interrupted'"

echo "== kill1-cycle regression =="
setup_state
export KILL1_RESYNC_PROBE_CMD='true'
export KILL1_POLL_INTERVAL_SEC=0.1
run_netem kill1-cycle proj-val3 proj-val1 "$ROOT/trace-start.json" 0 1 "$ROOT/fault1.json"
rc=$?
if [ "$rc" -eq 0 ]; then ok "kill1-cycle still exits 0"; else not_ok "kill1-cycle still exits 0 (rc=$rc)"; fi
check "kill1 fault_type unchanged" json_field_is "$ROOT/fault1.json" "d.get('fault_type') == 'kill1' and d.get('target_node') == 'proj-val3' and 'target_nodes' not in d"
dry_out="$(bash "$NETEM" --dry-run kill1-cycle tgt peer "$ROOT/trace-start.json" 60 60 "$ROOT/dry.json" | tail -n 1)"
if [ "$dry_out" = '{"fault_type":"kill1","dry_run":true,"target_node":"tgt","peer_node":"peer","expected_offset_sec":60,"expected_duration_sec":60}' ]; then
    ok "kill1-cycle --dry-run output unchanged"
else
    not_ok "kill1-cycle --dry-run output unchanged (got: $dry_out)"
fi
dry2_out="$(bash "$NETEM" kill2-cycle proj-val3 proj-val4 proj-val1 "$ROOT/trace-start.json" 30 30 "$ROOT/dry2.json" --dry-run --target1-id val3 --target2-id val4 --project proj | tail -n 1)"
printf '%s\n' "$dry2_out" >"$ROOT/dry2.out"
check "kill2-cycle --dry-run reports kill2" json_field_is "$ROOT/dry2.out" "d.get('fault_type') == 'kill2' and d.get('target_nodes') == ['val3', 'val4']"

echo "netem_test: $PASS passed, $FAIL failed"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
