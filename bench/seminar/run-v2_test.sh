#!/usr/bin/env bash
# Tracked mock test for run-v2.sh (no live Docker, no fault injection).
# Platform scripts, tracegen, reporter, host sampler and docker are all
# replaced by deterministic mocks via the SEMINAR_V2_* overrides / PATH stub.
set -u
set -o pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/seminar-runv2-test.XXXXXX")"
trap '[ -n "${KEEP_TMP:-}" ] || rm -rf "$TMP"' EXIT

# Isolate the docker-lease flock of this test invocation. The lease
# script defaults to /tmp/seminar-bench-docker.lock, which is shared
# machine-wide: any unrelated holder (another seminar run/agent on
# this host) makes the bounded lease-run in run-v2.sh time out at the
# global pre/post check, failing unrelated scenarios intermittently.
# A lock file inside this invocation's fresh mktemp root keeps every
# lease acquisition of this test private (zero real Docker calls).
export SEMINAR_DOCKER_LOCK_FILE="$TMP/docker-lease.lock"

fail_count=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1" >&2; fail_count=$((fail_count + 1)); }
expect_exit() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (exit=$3 want $2)"; fi; }
expect_file() { if [ -f "$2" ]; then ok "$1"; else bad "$1 (missing file: $2)"; fi; }
expect_no_file() { if [ ! -e "$2" ]; then ok "$1"; else bad "$1 (unexpected path: $2)"; fi; }
expect_contains() { if grep -q -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1 (missing '$3' in $2)"; fi; }
expect_not_contains() { if grep -q -- "$3" "$2" 2>/dev/null; then bad "$1 (unexpected '$3' in $2)"; else ok "$1"; fi; }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2' want '$3')"; fi; }
expect_nonzero() { if [ "$2" != "0" ]; then ok "$1"; else bad "$1 (exit=0 want nonzero)"; fi; }

bash -n "$HERE/run-v2.sh" && ok "bash -n run-v2.sh" || bad "bash -n run-v2.sh"

# --- mocks ---------------------------------------------------------------------
mkdir -p "$TMP/mock/avalanche" "$TMP/mock/besu" "$TMP/mock/fabric" "$TMP/stubbin"

cat > "$TMP/mock/mock.py" <<'PY'
import fcntl, json, os, signal, sys, time
kind = sys.argv[1]; args = sys.argv[2:]
known = {"--preset", "--nodes", "--orderers", "--batch-timeout",
         "--fault-offset-sec", "--fault-duration-sec", "--project",
         "--repeat", "--owner-seed"}
flags = {}; pos = []; i = 0
while i < len(args):
    a = args[i]
    if a in known and i + 1 < len(args):
        flags[a] = args[i + 1]; i += 2
    elif a.startswith("--") and "=" in a:
        k, v = a.split("=", 1); flags[k] = v; i += 1
    else:
        pos.append(a); i += 1
if kind == "avalanche":
    profile = "avalanche-" + pos[0]; mode, trace_dir, out_dir = pos[1], pos[2], pos[3]
elif kind == "besu":
    profile = "besu-qbft"; mode, trace_dir, out_dir = pos[0], pos[1], pos[2]
else:
    profile = "fabric-" + pos[0]; mode, trace_dir, out_dir = pos[1], pos[2], pos[3]
nodes = int(flags.get("--nodes") or flags.get("--orderers") or 4)
bt = flags.get("--batch-timeout", "na")
preset = flags.get("--preset", "smoke")
project = flags.get("--project") or os.environ.get("SEMINAR_PROJECT", "")
leaf = os.path.basename(out_dir.rstrip("/"))
repeat = int(leaf[4:]) if leaf.startswith("rep-") else 1
key = "%s|%s|n%d|rep%d" % (profile, mode, nodes, repeat)
state = os.environ.get("MOCK_STATE", "/tmp/seminar-v2-mock-state")
os.makedirs(state, exist_ok=True)
count_file = os.path.join(state, key.replace("|", "_").replace("/", "_") + ".count")
count = int(open(count_file).read()) if os.path.exists(count_file) else 0
count += 1
open(count_file, "w").write(str(count))
with open(os.path.join(state, "calls.jsonl"), "a") as f:
    f.write(json.dumps({"key": key, "profile": profile, "mode": mode, "nodes": nodes,
                        "batch_timeout": bt, "preset": preset, "project": project,
                        "fault_offset": flags.get("--fault-offset-sec"),
                        "fault_duration": flags.get("--fault-duration-sec"),
                        "repeat_flag": flags.get("--repeat"),
                        "out_dir": out_dir}) + "\n")

def runner_name():
    return "fabric-runner.log" if profile.startswith("fabric-") else "evmrunner.log"

def write_logs(partial=False):
    os.makedirs(os.path.join(out_dir, "logs"), exist_ok=True)
    with open(os.path.join(out_dir, runner_name()), "w") as f:
        f.write("mock runner log %s partial=%s\n" % (key, partial))
    if partial:
        open(os.path.join(out_dir, "logs", "partial.log"), "w").write("partial\n")
    else:
        open(os.path.join(out_dir, "logs", "runner.log"), "w").write("runner logs\n")

def write_artifacts(stage, valid, with_fault):
    os.makedirs(out_dir, exist_ok=True)
    manifest = {"schema_version": "v2mock", "profile": profile, "mode": mode,
                "repeat": repeat, "preset": preset, "nodes": nodes,
                "batch_timeout": bt, "stage_status": stage}
    if profile == "fabric-smartbft":
        manifest["request_batch_max_interval"] = "200ms"
    json.dump(manifest, open(os.path.join(out_dir, "manifest.json"), "w"), indent=2)
    summary = {"schema_version": "v2mock", "profile": profile, "mode": mode,
               "repeat": repeat, "valid": valid}
    json.dump(summary, open(os.path.join(out_dir, "run-summary.json"), "w"), indent=2)
    if stage != "failed_preflight":
        with open(os.path.join(out_dir, "node-metrics.csv"), "w") as f:
            f.write("ts_ms,node_id,height\n1,val1,1\n")
        with open(os.path.join(out_dir, "raw-events.jsonl"), "w") as f:
            f.write('{"action_id":"mock"}\n')
    else:
        os.makedirs(os.path.join(out_dir, "logs"), exist_ok=True)
        open(os.path.join(out_dir, "logs", "warmup.log"), "w").write("warmup failed before marker\n")
    write_logs(partial=False)
    if with_fault:
        null_stop = bool(os.environ.get("MOCK_FAULT_NULL_STOP_MATCH") and os.environ["MOCK_FAULT_NULL_STOP_MATCH"] in key)
        fault = {"fault_type": mode, "profile": profile,
                 "actual_stop_ts_ms": None if null_stop else 1700000000000,
                 "actual_start_ts_ms": 1700000030000}
        json.dump(fault, open(os.path.join(out_dir, "fault.json"), "w"), indent=2)

# Sleep branch (in-flight cutoff / operator interruption / sampler settling).
sleep_sec = 0.0
if os.environ.get("MOCK_SLEEP_N7_SEC") and nodes == 7:
    sleep_sec = float(os.environ["MOCK_SLEEP_N7_SEC"])
if os.environ.get("MOCK_SLEEP_MATCH") and os.environ["MOCK_SLEEP_MATCH"] in key:
    sleep_sec = float(os.environ.get("MOCK_SLEEP_SEC", "30"))
if sleep_sec > 0:
    os.makedirs(out_dir, exist_ok=True)
    write_logs(partial=True)
    if os.environ.get("MOCK_HOLD_LEASE_MATCH") and os.environ["MOCK_HOLD_LEASE_MATCH"] in key:
        # Hold the SAME flock the orchestrator lease uses
        # (SEMINAR_DOCKER_LOCK_FILE): blocking acquire, errors propagate
        # (nonzero cell exit), and the ready marker is written only
        # AFTER acquisition succeeds, so marker observers know the real
        # lease is genuinely held by this cell process.
        fd = open(os.environ["SEMINAR_DOCKER_LOCK_FILE"], "r+")
        fcntl.flock(fd, fcntl.LOCK_EX)
        globals()["_lease_fd"] = fd
        open(os.path.join(state, "lease-holder"), "w").write(str(os.getpid()))
        if os.environ.get("MOCK_SEED_DOCKER_ON_SLEEP") == "1" and os.environ.get("MOCK_DOCKER_STATE"):
            ds = os.environ["MOCK_DOCKER_STATE"]
            with open(os.path.join(ds, "containers.txt"), "a") as f:
                f.write("mock-cleanup-me\t%s\n" % project)
                f.write("mock-foreign-keep\tother-project\n")
    if os.environ.get("MOCK_KILL_PARENT_MATCH") and os.environ["MOCK_KILL_PARENT_MATCH"] in key:
        os.kill(os.getppid(), signal.SIGTERM)
    if os.environ.get("MOCK_SPAWN_MATCH") and os.environ["MOCK_SPAWN_MATCH"] in key:
        # Deliberately separate-PGID same-session child that ignores TERM
        # (must be KILLed via session signaling), plus a new-session
        # bystander that must NOT be signalled at all.
        pid = os.fork()
        if pid == 0:
            os.setpgid(0, 0)
            if "_lease_fd" in globals(): os.close(globals()["_lease_fd"].fileno())
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            json.dump({"pid": os.getpid(), "pgid": os.getpgid(0), "sid": os.getsid(0)},
                      open(os.path.join(state, "separate-child.json"), "w"))
            time.sleep(60)
            os._exit(0)
        pid2 = os.fork()
        if pid2 == 0:
            os.setsid()
            if "_lease_fd" in globals(): os.close(globals()["_lease_fd"].fileno())
            json.dump({"pid": os.getpid(), "pgid": os.getpgid(0), "sid": os.getsid(0)},
                      open(os.path.join(state, "bystander.json"), "w"))
            time.sleep(60)
            os._exit(0)
    if os.environ.get("MOCK_MEMINFO_MUTATE_MATCH") and os.environ["MOCK_MEMINFO_MUTATE_MATCH"] in key:
        mf = os.environ.get("SEMINAR_V2_MEMINFO_FILE", "")
        flag = os.path.join(state, "meminfo-mutated")
        if mf and not os.path.exists(flag):
            open(flag, "w").write("1")
            open(mf, "w").write("MemTotal:       8192000 kB\nSwapTotal:     1048576 kB\nSwapFree:       946176 kB\n")
    if nodes == 7 and os.environ.get("MOCK_SLEEP_N7_SEC") and not os.environ.get("MOCK_SAMPLER_NO_WAIT"):
        # Deterministic sampler-settling sync: do not start the fixed
        # sleep until the first host-sample row actually exists (the
        # sampler is started by the orchestrator before this mock).
        csv_path = os.path.join(out_dir, "host-guard-samples.csv")
        for _ in range(250):
            try:
                if len(open(csv_path).read().splitlines()) >= 2:
                    break
            except Exception:
                pass
            time.sleep(0.02)
    time.sleep(sleep_sec)

rc = 0
if os.environ.get("MOCK_PREFLIGHT_MATCH") and os.environ["MOCK_PREFLIGHT_MATCH"] in key and count == 1:
    write_artifacts("failed_preflight", False, False)
    rc = 1
elif os.environ.get("MOCK_MEASUREMENT_MATCH") and os.environ["MOCK_MEASUREMENT_MATCH"] in key:
    write_artifacts("failed_measurement", False, mode in ("kill1", "kill2"))
    rc = 1
elif os.environ.get("MOCK_OK_INVALID_MATCH") and os.environ["MOCK_OK_INVALID_MATCH"] in key:
    # Stage ok but summary valid=false: reporter semantics classify
    # this as failed_measurement (immutable), never as valid.
    write_artifacts("ok", False, mode in ("kill1", "kill2"))
    rc = 0
elif os.environ.get("MOCK_NO_MANIFEST_MATCH") and os.environ["MOCK_NO_MANIFEST_MATCH"] in key:
    # Platform CLI/preflight death with no terminal manifest at all.
    write_logs(partial=False)
    rc = 2
else:
    write_artifacts("ok", True, mode in ("kill1", "kill2"))
sys.exit(rc)
PY

cat > "$TMP/mock/tracegen.py" <<'PY'
import hashlib, os, sys
args = sys.argv[1:]
out = args[args.index("--out") + 1]
os.makedirs(out, exist_ok=True)
open(os.path.join(out, "trace.jsonl"), "w").write('{"seq":1}\n{"seq":2}\n')
open(os.path.join(out, "warmup.jsonl"), "w").write('{"seq":0}\n')
open(os.path.join(out, "bootstrap.json"), "w").write("{}\n")
open(os.path.join(out, "probes.json"), "w").write("{}\n")
for name in ("trace.jsonl", "warmup.jsonl"):
    data = open(os.path.join(out, name), "rb").read()
    open(os.path.join(out, name.replace(".jsonl", ".sha256")), "w").write(hashlib.sha256(data).hexdigest() + "\n")
PY

cat > "$TMP/mock/reporter.py" <<'PY'
import json, os, sys
args = sys.argv[1:]
state = os.environ.get("MOCK_STATE", "/tmp/seminar-v2-mock-state")
os.makedirs(state, exist_ok=True)
with open(os.path.join(state, "reporter.log"), "a") as f:
    f.write(" ".join(args) + "\n")
out = args[args.index("--out-dir") + 1] if "--out-dir" in args else "."
json.dump({"argv": args}, open(os.path.join(out, "reporter-called.json"), "w"), indent=2)
sys.exit(1 if os.environ.get("MOCK_REPORTER_FAIL") == "1" else 0)
PY

cat > "$TMP/mock/sampler.py" <<'PY'
#!/usr/bin/env python3
import json, os, sys, time
csv_path = sys.argv[1]
if os.environ.get("MOCK_HOST_SAMPLER_SKIP_MATCH", "") and os.environ["MOCK_HOST_SAMPLER_SKIP_MATCH"] in csv_path:
    sys.exit(0)
if os.environ.get("MOCK_HOST_SAMPLER_MODE") == "garbage":
    os.makedirs(os.path.dirname(csv_path), exist_ok=True)
    with open(csv_path, "w") as f:
        f.write("timestamp_unix,host_cpu_pct,swap_used_kb\n")
        rows = ["%d,NaN,NaN", "%d,40,inf", "%d,40,", "%d,150,204800", "-5,40,204800", "%d,40,-1"]
        i = 0
        while True:
            r = rows[i % len(rows)]; i += 1
            f.write((r % int(time.time()) if r.count("%d") == 1 else r) + "\n"); f.flush()
            time.sleep(0.1)
cpu = float(os.environ.get("MOCK_HOST_CPU_PCT", "40"))
if os.environ.get("MOCK_HOST_SWAP_USED_KB"):
    swap_used = int(os.environ["MOCK_HOST_SWAP_USED_KB"])
else:
    delta_kb = int(float(os.environ.get("MOCK_HOST_SWAP_DELTA_MIB", "100")) * 1024)
    swap_used = None
    # Prefer the persisted guard baseline (orchestrator passes its path).
    guard_env = os.environ.get("SEMINAR_V2_GUARD_FILE", "")
    if guard_env and os.path.isfile(guard_env):
        try:
            base = json.load(open(guard_env)).get("swap_baseline_kb")
            if isinstance(base, int):
                swap_used = base + delta_kb
        except Exception:
            pass
    if swap_used is None:
        d = os.path.dirname(os.path.abspath(csv_path))
        for _ in range(8):
            guard = os.path.join(d, "n10-guard.json")
            if os.path.isfile(guard):
                try:
                    base = json.load(open(guard)).get("swap_baseline_kb")
                    if isinstance(base, int):
                        swap_used = base + delta_kb
                except Exception:
                    pass
                break
            d = os.path.dirname(d)
    if swap_used is None:
        mf = os.environ.get("SEMINAR_V2_MEMINFO_FILE", "/proc/meminfo")
        total = free = 0
        try:
            for line in open(mf):
                if line.startswith("SwapTotal:"):
                    total = int(line.split()[1])
                elif line.startswith("SwapFree:"):
                    free = int(line.split()[1])
        except Exception:
            pass
        swap_used = (total - free) + delta_kb
os.makedirs(os.path.dirname(csv_path), exist_ok=True)
with open(csv_path, "w") as f:
    f.write("timestamp_unix,host_cpu_pct,swap_used_kb\n")
    f.write("%d,%s,%d\n" % (int(time.time()), cpu, swap_used)); f.flush()
    while True:
        time.sleep(0.1)
        f.write("%d,%s,%d\n" % (int(time.time()), cpu, swap_used)); f.flush()
PY

cat > "$TMP/stubbin/docker" <<'PY'
#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
state = os.environ.get("MOCK_DOCKER_STATE", "")
def rows(name):
    if not state:
        return []
    p = os.path.join(state, name)
    if not os.path.isfile(p):
        return []
    out = []
    for line in open(p):
        line = line.rstrip("\n")
        if not line:
            continue
        parts = line.split("\t")
        out.append((parts[0], parts[1] if len(parts) > 1 else ""))
    return out
def write_rows(name, data):
    if state:
        with open(os.path.join(state, name), "w") as f:
            for rid, proj in data:
                f.write("%s\t%s\n" % (rid, proj))
def filtered(name):
    joined = " ".join(args)
    data = rows(name)
    marker = "label=seminar.project="
    if marker in joined:
        proj = joined.split(marker, 1)[1].split()[0].strip('"')
        return [r for r in data if r[1] == proj]
    return data
if state:
    os.makedirs(state, exist_ok=True)
    with open(os.path.join(state, "calls.log"), "a") as f:
        f.write(" ".join(args) + "\n")
if args == ["--version"]:
    print("Docker version 0.0.0-mock")
    sys.exit(0)
if os.environ.get("MOCK_DOCKER_FAIL") == "1" and args and args[0] in ("ps", "network", "volume"):
    sys.exit(1)
if args and args[0] == "ps":
    for rid, _proj in filtered("containers.txt"):
        print(rid)
elif args[:2] == ["network", "ls"]:
    for rid, _proj in filtered("networks.txt"):
        print(rid)
elif args[:2] == ["network", "rm"] and len(args) >= 3:
    rid = args[-1]
    write_rows("networks.txt", [r for r in rows("networks.txt") if r[0] != rid])
elif args[:2] == ["volume", "ls"]:
    for rid, _proj in filtered("volumes.txt"):
        print(rid)
elif args[:2] == ["volume", "rm"] and len(args) >= 3:
    rid = args[-1]
    write_rows("volumes.txt", [r for r in rows("volumes.txt") if r[0] != rid])
elif args and args[0] == "rm" and len(args) >= 2:
    rid = args[-1]
    write_rows("containers.txt", [r for r in rows("containers.txt") if r[0] != rid])
sys.exit(0)
PY
chmod +x "$TMP/stubbin/docker" "$TMP/mock/sampler.py"

for p in avalanche besu fabric; do
    printf '#!/usr/bin/env bash\nexec python3 "%s/mock.py" %s "$@"\n' "$TMP/mock" "$p" > "$TMP/mock/$p/run.sh"
    chmod +x "$TMP/mock/$p/run.sh"
done
printf '#!/usr/bin/env bash\nexec python3 "%s/tracegen.py" "$@"\n' "$TMP/mock" > "$TMP/mock/tracegen.sh"
chmod +x "$TMP/mock/tracegen.sh"
printf '#!/usr/bin/env bash\nexec python3 "%s/reporter.py" "$@"\n' "$TMP/mock" > "$TMP/mock/reporter.sh"
chmod +x "$TMP/mock/reporter.sh"

export SEMINAR_V2_AVALANCHE_RUN_SH="$TMP/mock/avalanche/run.sh"
export SEMINAR_V2_BESU_RUN_SH="$TMP/mock/besu/run.sh"
export SEMINAR_V2_FABRIC_RUN_SH="$TMP/mock/fabric/run.sh"
export SEMINAR_V2_TRACEGEN_CMD="$TMP/mock/tracegen.sh"
export SEMINAR_V2_REPORT_CMD="$TMP/mock/reporter.sh"
export SEMINAR_V2_HOST_SAMPLER_CMD="$TMP/mock/sampler.py"
export PATH="$TMP/stubbin:$PATH"

reset_controls() {
    unset MOCK_PREFLIGHT_MATCH MOCK_MEASUREMENT_MATCH MOCK_SLEEP_MATCH MOCK_SLEEP_SEC \
          MOCK_SLEEP_N7_SEC MOCK_KILL_PARENT_MATCH MOCK_HOLD_LEASE_MATCH \
          MOCK_SEED_DOCKER_ON_SLEEP MOCK_HOST_CPU_PCT MOCK_HOST_SWAP_DELTA_MIB \
          MOCK_HOST_SWAP_USED_KB MOCK_HOST_SAMPLER_SKIP_MATCH MOCK_DOCKER_FAIL \
          MOCK_HOST_SAMPLER_MODE MOCK_FAULT_NULL_STOP_MATCH MOCK_SPAWN_MATCH \
          MOCK_MEMINFO_MUTATE_MATCH SEMINAR_V2_PROC_STAT_FILE SEMINAR_V2_WATCHDOG_GRACE_SEC \
          MOCK_REPORTER_FAIL SEMINAR_V2_MEMINFO_FILE SEMINAR_V2_NOW_UNIX \
          MOCK_OK_INVALID_MATCH MOCK_SAMPLER_NO_WAIT MOCK_NO_MANIFEST_MATCH \
          SEMINAR_V2_HOST_SAMPLE_INTERVAL_SEC || true
}
fresh_scenario() {
    local name="$1"
    reset_controls
    export MOCK_STATE="$TMP/$name/state"
    export MOCK_DOCKER_STATE="$TMP/$name/docker"
    mkdir -p "$MOCK_STATE" "$MOCK_DOCKER_STATE"
    : > "$MOCK_DOCKER_STATE/containers.txt"
    : > "$MOCK_DOCKER_STATE/networks.txt"
    : > "$MOCK_DOCKER_STATE/volumes.txt"
    : > "$MOCK_DOCKER_STATE/calls.log"
}
count_calls() {
    python3 - "$MOCK_STATE/calls.jsonl" "$1" <<'PY'
import json, sys
try:
    lines = open(sys.argv[1]).read().splitlines()
except Exception:
    print(0); sys.exit(0)
n = sum(1 for l in lines if l and sys.argv[2] in json.loads(l).get("key", ""))
print(n)
PY
}
total_calls() {
    if [ -f "$MOCK_STATE/calls.jsonl" ]; then wc -l < "$MOCK_STATE/calls.jsonl" | tr -d ' '; else echo 0; fi
}
json_field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$1" "$2"; }

# --- S1: dry-run mech90 repeats=2 canonical plan --------------------------------
fresh_scenario s1
bash "$HERE/run-v2.sh" --dry-run --preset mech90 --repeats 2 \
    --out "$TMP/s1/out" --archive-dir "$TMP/s1/archive" --v1-results "$HERE/results" \
    > "$TMP/s1.log" 2>&1
expect_exit "S1 dry mech90 exit 0" 0 $?
python3 - "$TMP/s1/out/run-plan.json" "$TMP/s1/out/n10-guard.json" "$TMP/s1/out/cutoff-state.json" "$TMP/s1/out/host-info.json" <<'PY'
import hashlib, json, sys
plan = json.load(open(sys.argv[1])); guard = json.load(open(sys.argv[2]))
cutoff = json.load(open(sys.argv[3])); host = json.load(open(sys.argv[4]))
# Canonical #145-compatible plan digest: sort_keys, compact separators,
# plan_sha256 excluded (single encoding, no duplicate SHA layer).
_excl = dict(plan); _claimed = _excl.pop("plan_sha256")
_canon = json.dumps(_excl, sort_keys=True, separators=(",", ":")).encode()
assert hashlib.sha256(_canon).hexdigest() == _claimed, "plan_sha256 canonical formula mismatch"
cells = plan["cells"]
mand = [c for c in cells if not c["conditional_n10"]]
cond = [c for c in cells if c["conditional_n10"]]
assert len(mand) == 58, len(mand)
assert len(cond) == 12 and all(c["nodes"] == 10 for c in cond), cond
tuples = [(c["profile"], c["nodes"], c["batch_timeout"], c["mode"], c["repeat"]) for c in cells]
assert len(tuples) == len(set(tuples)), "duplicate cells"
raft_n4 = [c for c in cells if c["profile"] == "fabric-raft" and c["nodes"] == 4 and c["mode"] == "baseline"]
assert len(raft_n4) == 2 and all(c["exp"] == "exp_a" for c in raft_n4), raft_n4
example = [c for c in cells if c["cell_id"] == "exp_a/fabric-raft/n4/bt200ms/baseline/rep-1"]
assert example and example[0]["rel_dir"] == "exp_a/fabric-raft/n4/baseline/rep-1", example
assert example[0]["batch_timeout"] == "200ms"
evm = [c for c in cells if c["profile"] == "besu-qbft"][0]
assert evm["batch_timeout"] == "na", evm
assert plan["schema_version"] == 2 and plan["preset"] == "mech90" and plan["repeats"] == 2
assert plan["aggregation_reserve_sec"] == 120
assert guard["decision"] == "pending" and guard["n7_expected_cells"] == 24, guard
assert guard["plan_sha256"] == plan["plan_sha256"] == cutoff["plan_sha256"]
assert cutoff["cutoff_reached"] is False and cutoff["triggered_at_unix"] is None
assert cutoff["deadline_unix"] == plan["deadline_unix"]
assert cutoff["deadline_local_rfc3339"] == plan["deadline_local_rfc3339"]
assert host["run_id"] == plan["run_id"] and "base_sha" in host and host["started_at_rfc3339"]
assert host["cpu_model"] and host["cpu_count"] and host["ram_total_kb"]
PY
if [ $? -eq 0 ]; then ok "S1 plan/guard/cutoff/host canonical (58+12, no raft dup)"; else bad "S1 plan assertions"; cat "$TMP/s1.log"; fi
expect_contains "S1 dry prints fault 30+30" "$TMP/s1.log" "--fault-offset-sec 30 --fault-duration-sec 30"
expect_no_file "S1 dry-run no reporter" "$TMP/s1/out/reporter-called.json"

# --- S2: dry-run smoke fault 6+6 ---------------------------------------------------
fresh_scenario s2
bash "$HERE/run-v2.sh" --dry-run --preset smoke \
    --out "$TMP/s2/out" --archive-dir "$TMP/s2/archive" > "$TMP/s2.log" 2>&1
expect_exit "S2 dry smoke exit 0" 0 $?
expect_contains "S2 smoke fault 6+6" "$TMP/s2.log" "--fault-offset-sec 6 --fault-duration-sec 6"
expect_not_contains "S2 smoke never fault 30" "$TMP/s2.log" "--fault-offset-sec 30"
expect_eq "S2 smoke preset in plan" "$(json_field "$TMP/s2/out/run-plan.json" preset)" "smoke"

# --- S3: dry-run only A -> not_applicable ------------------------------------------
fresh_scenario s3
bash "$HERE/run-v2.sh" --dry-run --only-exp A \
    --out "$TMP/s3/out" --archive-dir "$TMP/s3/archive" > "$TMP/s3.log" 2>&1
expect_exit "S3 dry only-A exit 0" 0 $?
expect_eq "S3 guard not_applicable" "$(json_field "$TMP/s3/out/n10-guard.json" decision)" "not_applicable"
python3 -c 'import json,sys; c=json.load(open(sys.argv[1]))["cells"]; assert len(c)==6, len(c)' "$TMP/s3/out/run-plan.json" \
    && ok "S3 only-A plan has 6 cells" || bad "S3 only-A plan cell count"

# --- S4: dry-run only C includes fabric-raft bt200ms N=4 ---------------------------
fresh_scenario s4
bash "$HERE/run-v2.sh" --dry-run --only-exp C --repeats 2 \
    --out "$TMP/s4/out" --archive-dir "$TMP/s4/archive" > "$TMP/s4.log" 2>&1
expect_exit "S4 dry only-C exit 0" 0 $?
python3 - "$TMP/s4/out/run-plan.json" <<'PY'
import json, sys
cells = json.load(open(sys.argv[1]))["cells"]
mand = [c for c in cells if not c["conditional_n10"]]
cond = [c for c in cells if c["conditional_n10"]]
assert len(mand) == 48 and len(cond) == 12, (len(mand), len(cond))
raft = [c for c in cells if c["profile"] == "fabric-raft" and c["nodes"] == 4 and c["batch_timeout"] == "200ms"]
assert len(raft) == 6, raft  # 3 modes x 2 repeats, included for --only-exp C
PY
if [ $? -eq 0 ]; then ok "S4 only-C includes fabric-raft bt200ms N=4 (48+12)"; else bad "S4 only-C plan"; fi

# --- S5: v1 protection (exit 2 before any write) -----------------------------------
fresh_scenario s5
snap_results() { (cd "$HERE/results" && find . -type f -print0 | sort -z | xargs -0 sha256sum 2>/dev/null | sha256sum | awk '{print $1}'); }
before_snap="$(snap_results)"
ln -s "$HERE/results" "$TMP/results-link"
check_protected() {
    local desc="$1"; shift
    bash "$HERE/run-v2.sh" "$@" > "$TMP/s5-last.log" 2>&1
    local rc=$?
    expect_exit "S5 $desc exit 2" 2 $rc
}
check_protected "out=results non-dry" --out "$HERE/results" --archive-dir "$TMP/s5/arch1"
check_protected "out=results subdir" --out "$HERE/results/subdir-probe" --archive-dir "$TMP/s5/arch2"
check_protected "out=results/*.log" --out "$HERE/results/probe.log" --archive-dir "$TMP/s5/arch3"
check_protected "out=symlink to results" --out "$TMP/results-link" --archive-dir "$TMP/s5/arch4"
check_protected "out=symlink subpath" --out "$TMP/results-link/sub" --archive-dir "$TMP/s5/arch5"
check_protected "archive inside results" --out "$TMP/s5/ok-out" --archive-dir "$HERE/results/arch-probe"
check_protected "out=ancestor seminar" --out "$HERE" --archive-dir "$TMP/s5/arch6"
check_protected "out=run-all.sh" --out "$HERE/run-all.sh" --archive-dir "$TMP/s5/arch7"
check_protected "out=aggregate.go" --out "$HERE/report/aggregate.go" --archive-dir "$TMP/s5/arch8"
expect_eq "S5 results tree unchanged" "$(snap_results)" "$before_snap"
expect_no_file "S5 results subdir not created" "$HERE/results/subdir-probe"
expect_no_file "S5 results probe.log not created" "$HERE/results/probe.log"
expect_no_file "S5 ok-out not created on archive rejection" "$TMP/s5/ok-out"
expect_no_file "S5 seminar run-plan not created on ancestor rejection" "$HERE/run-plan.json"

# --- S6: mock kill2 + fabric warmup preflight failure archiving --------------------
fresh_scenario s6
export MOCK_PREFLIGHT_MATCH="fabric-raft|kill2|n4|rep1"
bash "$HERE/run-v2.sh" --only-exp B --preset smoke --repeats 1 \
    --out "$TMP/s6/out" --archive-dir "$TMP/s6/archive" --v1-results "$HERE/results" \
    > "$TMP/s6.log" 2>&1
expect_exit "S6 only-B kill2 run exit 0" 0 $?
unset MOCK_PREFLIGHT_MATCH
expect_file "S6 besu kill2 fault copied" "$TMP/s6/out/runs/exp_b/besu-qbft/n4/kill2/rep-1/fault.json"
expect_file "S6 besu kill2 fault archived" "$TMP/s6/archive/runs/exp_b/besu-qbft/n4/kill2/rep-1/fault.json"
expect_file "S6 fabric warmup manifest published" "$TMP/s6/out/runs/exp_b/fabric-raft/n4/kill2/rep-1/manifest.json"
expect_eq "S6 fabric warmup stage" "$(json_field "$TMP/s6/out/runs/exp_b/fabric-raft/n4/kill2/rep-1/manifest.json" stage_status)" "failed_preflight"
expect_no_file "S6 warmup fault.json NOT synthesized" "$TMP/s6/out/runs/exp_b/fabric-raft/n4/kill2/rep-1/fault.json"
expect_file "S6 fabric-runner.log archived" "$TMP/s6/archive/runs/exp_b/fabric-raft/n4/kill2/rep-1/fabric-runner.log"
expect_file "S6 logs/warmup.log archived" "$TMP/s6/archive/runs/exp_b/fabric-raft/n4/kill2/rep-1/logs/warmup.log"
expect_eq "S6 guard not_applicable (only B)" "$(json_field "$TMP/s6/out/n10-guard.json" decision)" "not_applicable"
expect_no_file "S6 trace NOT in published out" "$TMP/s6/out/trace"
expect_file "S6 trace in ignored archive" "$TMP/s6/archive/trace/trace.jsonl"
python3 - "$TMP/s6/out/raw-digests.json" "$TMP/s6/archive/runs/exp_b/fabric-raft/n4/kill2/rep-1" <<'PY'
import hashlib, json, sys
data = json.load(open(sys.argv[1]))
entry = [c for c in data["cells"] if c["rel_dir"] == "exp_b/fabric-raft/n4/kill2/rep-1"][0]
for name in ("fabric-runner.log", "logs/warmup.log"):
    actual = hashlib.sha256(open(sys.argv[2] + "/" + name, "rb").read()).hexdigest()
    assert entry["files"][name] == actual, (name, entry)
PY
if [ $? -eq 0 ]; then ok "S6 raw-digests match archived fabric log + logs/"; else bad "S6 raw-digests"; fi
expect_contains "S6 reporter contract args" "$MOCK_STATE/reporter.log" "--v1-results $HERE/results --v2-dir $TMP/s6/out --out-dir $TMP/s6/out"

# --- helper for guard scenarios ------------------------------------------------------
run_guard_case() {
    # run_guard_case <name>: only-C smoke repeats=1, sampler settling sleep on N7
    local name="$1"
    export MOCK_SLEEP_N7_SEC=0.3
    bash "$HERE/run-v2.sh" --only-exp C --preset smoke --repeats 1 \
        --out "$TMP/$name/out" --archive-dir "$TMP/$name/archive" \
        > "$TMP/$name.log" 2>&1
    local rc=$?
    unset MOCK_SLEEP_N7_SEC
    return $rc
}

# --- S7a/S7b/S7c/S7d+S7e: guard outcomes ---------------------------------------------
fresh_scenario s7a
export MOCK_HOST_CPU_PCT=85 MOCK_HOST_SWAP_DELTA_MIB=100
run_guard_case s7a; expect_exit "S7a cpu=85 run exit 0" 0 $?
python3 - "$TMP/s7a/out/n10-guard.json" <<'PY'
import json, sys
g = json.load(open(sys.argv[1]))
assert g["decision"] == "skipped_host_cpu_bound", g
assert g["peak_host_cpu_pct"] == 85.0, g
assert g["swap_delta_mib"] == 100.0, g
PY
if [ $? -eq 0 ]; then ok "S7a CPU 85.0% (>=) -> skipped_host_cpu_bound"; else bad "S7a guard"; cat "$TMP/s7a.log"; fi
expect_eq "S7a no N=10 mock calls" "$(count_calls '|n10|')" 0
expect_eq "S7a N10 cell-state skipped_guard" "$(json_field "$TMP/s7a/out/runs/exp_c/besu-qbft/n10/baseline/rep-1/cell-state.json" status)" "skipped_guard"
expect_eq "S7a N10 cell-state reason=decision" "$(json_field "$TMP/s7a/out/runs/exp_c/besu-qbft/n10/baseline/rep-1/cell-state.json" reason)" "skipped_host_cpu_bound"

fresh_scenario s7b
export MOCK_HOST_CPU_PCT=40 MOCK_HOST_SWAP_DELTA_MIB=512
run_guard_case s7b; expect_exit "S7b swap=512 run exit 0" 0 $?
python3 - "$TMP/s7b/out/n10-guard.json" <<'PY'
import json, sys
g = json.load(open(sys.argv[1]))
assert g["decision"] == "skipped_host_cpu_bound", g
assert g["swap_delta_mib"] == 512.0, g
assert g["peak_host_cpu_pct"] == 40.0, g
PY
if [ $? -eq 0 ]; then ok "S7b swap 512 MiB (>=) -> skipped_host_cpu_bound"; else bad "S7b guard"; cat "$TMP/s7b.log"; fi

fresh_scenario s7c
export MOCK_HOST_CPU_PCT=40 MOCK_HOST_SWAP_DELTA_MIB=100
export MOCK_HOST_SAMPLER_SKIP_MATCH="besu-qbft/n7/baseline/rep-1"
run_guard_case s7c; expect_exit "S7c missing-sample run exit 0" 0 $?
python3 - "$TMP/s7c/out/n10-guard.json" "$TMP/s7c/out/run-plan.json" <<'PY'
import json, sys
g = json.load(open(sys.argv[1])); plan = json.load(open(sys.argv[2]))
n7 = sum(1 for c in plan["cells"] if c["nodes"] == 7)
assert g["decision"] == "skipped_n7_evidence_incomplete", g
assert g["n7_expected_cells"] == n7 == g["n7_cells_with_samples"] + 1, g
PY
if [ $? -eq 0 ]; then ok "S7c missing N=7 sample -> skipped_n7_evidence_incomplete"; else bad "S7c guard"; cat "$TMP/s7c.log"; fi
expect_eq "S7c no N=10 calls" "$(count_calls '|n10|')" 0

fresh_scenario s7d
export MOCK_HOST_CPU_PCT=60 MOCK_HOST_SWAP_DELTA_MIB=100
run_guard_case s7d; expect_exit "S7d allow run exit 0" 0 $?
python3 - "$TMP/s7d/out/n10-guard.json" "$TMP/s7d/out/run-plan.json" <<'PY'
import json, sys
g = json.load(open(sys.argv[1])); plan = json.load(open(sys.argv[2]))
n7 = sum(1 for c in plan["cells"] if c["nodes"] == 7)
assert g["decision"] == "allow", g
assert g["n7_expected_cells"] == n7 == 12, g  # repeats=1 derived from plan, not hard-coded 24
assert g["n7_cells_with_samples"] == 12, g
PY
if [ $? -eq 0 ]; then ok "S7d/S7e cpu60+swap100 -> allow, n7_expected derived (12@rep1)"; else bad "S7d guard"; cat "$TMP/s7d.log"; fi
expect_eq "S7d N=10 cells ran (6 calls)" "$(count_calls '|n10|')" 6
expect_file "S7d N=10 manifest published" "$TMP/s7d/out/runs/exp_c/avalanche-snow43/n10/kill1/rep-1/manifest.json"
expect_no_file "S7d host-sampler.log NOT in published cell" "$TMP/s7d/out/runs/exp_c/besu-qbft/n7/baseline/rep-1/host-sampler.log"
expect_no_file "S7d samples CSV NOT in published cell" "$TMP/s7d/out/runs/exp_c/besu-qbft/n7/baseline/rep-1/host-guard-samples.csv"
expect_file "S7d host-sampler.log archived" "$TMP/s7d/archive/runs/exp_c/besu-qbft/n7/baseline/rep-1/host-sampler.log"
expect_file "S7d samples CSV archived" "$TMP/s7d/archive/runs/exp_c/besu-qbft/n7/baseline/rep-1/host-guard-samples.csv"

# --- S8: guard (f) interruption + resume preserves swap baseline ---------------------
fresh_scenario s8
printf 'MemTotal:       8192000 kB\nSwapTotal:     1048576 kB\nSwapFree:       946176 kB\n' > "$TMP/s8/meminfo-a"
printf 'MemTotal:       8192000 kB\nSwapTotal:     1048576 kB\nSwapFree:       548576 kB\n' > "$TMP/s8/meminfo-b"
export SEMINAR_V2_MEMINFO_FILE="$TMP/s8/meminfo-a"
export MOCK_HOST_CPU_PCT=40 MOCK_HOST_SWAP_USED_KB=204800
export MOCK_SLEEP_MATCH="avalanche-snow43|baseline|n7|rep1" MOCK_SLEEP_SEC=30
export MOCK_KILL_PARENT_MATCH="avalanche-snow43|baseline|n7|rep1"
bash "$HERE/run-v2.sh" --only-exp C --preset smoke --repeats 1 \
    --out "$TMP/s8/out" --archive-dir "$TMP/s8/archive" > "$TMP/s8-run1.log" 2>&1 &
opid=$!
wait $opid; rc1=$?
expect_exit "S8 operator interruption exits 130" 130 $rc1
expect_eq "S8 baseline persisted pending" "$(json_field "$TMP/s8/out/n10-guard.json" swap_baseline_kb)" "102400"
expect_eq "S8 decision still pending" "$(json_field "$TMP/s8/out/n10-guard.json" decision)" "pending"
reset_controls
export SEMINAR_V2_MEMINFO_FILE="$TMP/s8/meminfo-b"
export MOCK_HOST_CPU_PCT=40 MOCK_HOST_SWAP_USED_KB=204800 MOCK_SLEEP_N7_SEC=0.3
bash "$HERE/run-v2.sh" --only-exp C --preset smoke --repeats 1 \
    --out "$TMP/s8/out" --archive-dir "$TMP/s8/archive" --resume \
    > "$TMP/s8-run2.log" 2>&1
rc2=$?
unset MOCK_SLEEP_N7_SEC
expect_exit "S8 resume exit 0" 0 $rc2
expect_eq "S8 baseline NOT rebased on resume" "$(json_field "$TMP/s8/out/n10-guard.json" swap_baseline_kb)" "102400"
expect_eq "S8 resumed guard allow" "$(json_field "$TMP/s8/out/n10-guard.json" decision)" "allow"
expect_eq "S8 interrupted N7 cell retried (2 calls)" "$(count_calls 'avalanche-snow43|baseline|n7|rep1')" 2

# --- S9: guard (g) failed_preflight rerun recomputes decision ------------------------
fresh_scenario s9
export MOCK_HOST_CPU_PCT=40 MOCK_HOST_SWAP_DELTA_MIB=100 MOCK_SLEEP_N7_SEC=0.3
# Run1 is incomplete solely because of the failed_preflight N=7 cell (host
# evidence itself is benign); the resume rerun must recompute to allow.
export MOCK_PREFLIGHT_MATCH="besu-qbft|baseline|n7|rep1"
bash "$HERE/run-v2.sh" --only-exp C --preset smoke --repeats 1 \
    --out "$TMP/s9/out" --archive-dir "$TMP/s9/archive" > "$TMP/s9-run1.log" 2>&1
expect_exit "S9 run1 exit 0" 0 $?
expect_eq "S9 run1 guard incomplete (failed_preflight)" "$(json_field "$TMP/s9/out/n10-guard.json" decision)" "skipped_n7_evidence_incomplete"
expect_eq "S9 run1 preflight failures=1" "$(json_field "$TMP/s9/out/n10-guard.json" n7_preflight_failures)" "1"
base9="$(json_field "$TMP/s9/out/n10-guard.json" swap_baseline_kb)"
unset MOCK_PREFLIGHT_MATCH
export MOCK_HOST_CPU_PCT=40
bash "$HERE/run-v2.sh" --only-exp C --preset smoke --repeats 1 \
    --out "$TMP/s9/out" --archive-dir "$TMP/s9/archive" --resume > "$TMP/s9-run2.log" 2>&1
rc9=$?
unset MOCK_SLEEP_N7_SEC
expect_exit "S9 resume exit 0" 0 $rc9
expect_eq "S9 rerun recomputes guard to allow" "$(json_field "$TMP/s9/out/n10-guard.json" decision)" "allow"
expect_eq "S9 baseline preserved across rerun" "$(json_field "$TMP/s9/out/n10-guard.json" swap_baseline_kb)" "$base9"
expect_eq "S9 preflight cell retried once (2 calls)" "$(count_calls 'besu-qbft|baseline|n7|rep1')" 2
expect_file "S9 N=10 ran after recompute" "$TMP/s9/out/runs/exp_c/besu-qbft/n10/baseline/rep-1/manifest.json"

# --- S10: checkpoint/resume never overwrites failed_measurement ----------------------
fresh_scenario s10
export MOCK_MEASUREMENT_MATCH="fabric-raft|baseline|n4|rep1"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s10/out" --archive-dir "$TMP/s10/archive" > "$TMP/s10-run1.log" 2>&1
expect_exit "S10 run1 exit 0" 0 $?
unset MOCK_MEASUREMENT_MATCH
expect_eq "S10 run1 stage failed_measurement" "$(json_field "$TMP/s10/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/manifest.json" stage_status)" "failed_measurement"
sha_before="$(sha256sum "$TMP/s10/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/manifest.json" | awk '{print $1}')"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s10/out" --archive-dir "$TMP/s10/archive" --resume > "$TMP/s10-run2.log" 2>&1
expect_exit "S10 resume exit 0" 0 $?
expect_eq "S10 measured cell not re-called" "$(count_calls 'fabric-raft|baseline|n4|rep1')" 1
expect_eq "S10 valid cells not re-called (total)" "$(total_calls)" 3
expect_eq "S10 measured manifest sha unchanged" "$(sha256sum "$TMP/s10/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/manifest.json" | awk '{print $1}')" "$sha_before"

# --- S11: midnight rollover freezes tomorrow 07:00 on resume -------------------------
fresh_scenario s11
fake1="$(python3 -c 'import datetime; print(int(datetime.datetime(2026,12,10,23,30,tzinfo=datetime.timezone.utc).timestamp()))')"
fake2="$(python3 -c 'import datetime; print(int(datetime.datetime(2026,12,11,1,0,tzinfo=datetime.timezone.utc).timestamp()))')"
TZ=UTC SEMINAR_V2_NOW_UNIX="$fake1" bash "$HERE/run-v2.sh" --dry-run --cutoff-local 07:00 \
    --out "$TMP/s11/out" --archive-dir "$TMP/s11/archive" > "$TMP/s11-run1.log" 2>&1
expect_exit "S11 dry at 23:30 exit 0" 0 $?
python3 - "$TMP/s11/out/run-plan.json" <<'PY'
import datetime, json, sys
plan = json.load(open(sys.argv[1]))
expected = int(datetime.datetime(2026, 12, 11, 7, 0, tzinfo=datetime.timezone.utc).timestamp())
assert plan["deadline_unix"] == expected, plan["deadline_unix"]
assert plan["deadline_local_rfc3339"] == "2026-12-11T07:00:00+00:00", plan["deadline_local_rfc3339"]
PY
if [ $? -eq 0 ]; then ok "S11 23:30 + 07:00 -> tomorrow 07:00 frozen"; else bad "S11 rollover"; cat "$TMP/s11-run1.log"; fi
sha_plan11="$(sha256sum "$TMP/s11/out/run-plan.json" | awk '{print $1}')"
TZ=UTC SEMINAR_V2_NOW_UNIX="$fake2" bash "$HERE/run-v2.sh" --dry-run --resume --cutoff-local 09:00 \
    --out "$TMP/s11/out" --archive-dir "$TMP/s11/archive" > "$TMP/s11-run2.log" 2>&1
expect_exit "S11 resume dry exit 0" 0 $?
expect_eq "S11 plan unchanged on resume" "$(sha256sum "$TMP/s11/out/run-plan.json" | awk '{print $1}')" "$sha_plan11"
expect_contains "S11 frozen deadline printed on resume" "$TMP/s11-run2.log" "deadline_local_rfc3339=2026-12-11T07:00:00+00:00"

# --- S12: in-flight cutoff ------------------------------------------------------
fresh_scenario s12
# Deadline/reserve sized so the resume below (real clock against this
# frozen deadline) still has time to actually run its post-check and
# reporter under the strict F6 budgets (KILL grace inside remaining).
dl_unix=$(( $(date +%s) + 45 ))
dl_rfc="$(date -u -d "@$dl_unix" +%Y-%m-%dT%H:%M:%SZ)"
export MOCK_SLEEP_MATCH="fabric-raft|baseline|n4|rep1" MOCK_SLEEP_SEC=30
export MOCK_HOLD_LEASE_MATCH="fabric-raft|baseline|n4|rep1"
export MOCK_SEED_DOCKER_ON_SLEEP=1
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s12/out" --archive-dir "$TMP/s12/archive" \
    --aggregation-reserve-sec 18 --min-launch-margin-sec 1 \
    --deadline-rfc3339 "$dl_rfc" > "$TMP/s12.log" 2>&1 &
s12_pid=$!
# Marker sync (no sleep guess): the mock writes lease-holder only
# after seeding partial logs + docker state in its sleep branch, so
# observing that exact file proves the cell is in flight well before
# the watchdog hard stop (deadline-8s) and the mock's 30s sleep ends.
s12_marker=0
for _ in $(seq 1 200); do
    if [ -f "$MOCK_STATE/lease-holder" ]; then s12_marker=1; break; fi
    kill -0 "$s12_pid" 2>/dev/null || break
    sleep 0.05
done
# F10: while the marker says the mock cell is in flight, the REAL lease
# (SEMINAR_DOCKER_LOCK_FILE, the same file cleanup must acquire) must be
# unavailable to a non-blocking probe -- the mock holds it, and the
# marker was written only after its blocking flock succeeded. Probed
# immediately on the exact marker (no sleep), well before hard_stop.
s12_lease_blocked=0
python3 - "$SEMINAR_DOCKER_LOCK_FILE" <<'PY'
import fcntl, sys
fd = open(sys.argv[1], "r+")
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(0)
sys.exit(1)
PY
[ $? -eq 0 ] && s12_lease_blocked=1
wait "$s12_pid"; rc12=$?
expect_eq "S12/F10 same lease unavailable during marker (mock holds it)" "$s12_lease_blocked" 1
expect_eq "S12 in-flight marker observed before cutoff" "$s12_marker" 1
expect_nonzero "S12 cutoff+foreign-leftover post-check nonzero" "$rc12"
python3 - "$TMP/s12/out/cutoff-state.json" "$TMP/s12/out/run-plan.json" <<'PY'
import json, sys
cut = json.load(open(sys.argv[1])); plan = json.load(open(sys.argv[2]))
assert cut["cutoff_reached"] is True, cut
assert cut["interrupted_cell_id"] == "exp_a/fabric-raft/n4/bt200ms/baseline/rep-1", cut
assert cut["triggered_at_unix"] is not None
assert set(cut["skipped_cell_ids"]) == {c["cell_id"] for c in plan["cells"]}, cut
PY
if [ $? -eq 0 ]; then ok "S12 cutoff-state + interrupted + skipped ids"; else bad "S12 cutoff-state"; cat "$TMP/s12.log"; fi
expect_eq "S12 interrupted cell-state status" "$(json_field "$TMP/s12/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/cell-state.json" status)" "skipped_cutoff"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["interrupted_in_flight"] is True' "$TMP/s12/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/cell-state.json" \
    && ok "S12 interrupted_in_flight=true" || bad "S12 interrupted_in_flight"
for rel in "exp_a/fabric-raft/n4/rtt50/rep-1" "exp_a/fabric-raft/n4/kill1/rep-1"; do
    expect_eq "S12 remaining $rel skipped_cutoff" "$(json_field "$TMP/s12/out/runs/$rel/cell-state.json" status)" "skipped_cutoff"
    expect_no_file "S12 remaining $rel no fault.json" "$TMP/s12/out/runs/$rel/fault.json"
    expect_no_file "S12 remaining $rel no manifest" "$TMP/s12/out/runs/$rel/manifest.json"
done
expect_no_file "S12 interrupted publishes no manifest" "$TMP/s12/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/manifest.json"
expect_file "S12 partial fabric log archived" "$TMP/s12/archive/runs/exp_a/fabric-raft/n4/baseline/rep-1/fabric-runner.log"
expect_contains "S12 cleanup removed only our project container" "$MOCK_DOCKER_STATE/calls.log" "rm -f mock-cleanup-me"
expect_not_contains "S12 cleanup never removes foreign container" "$MOCK_DOCKER_STATE/calls.log" "rm -f mock-foreign-keep"
if grep -q "mock-foreign-keep" "$MOCK_DOCKER_STATE/containers.txt"; then ok "S12 foreign container preserved"; else bad "S12 foreign container preserved"; fi
if grep -q "mock-cleanup-me" "$MOCK_DOCKER_STATE/containers.txt"; then bad "S12 our container cleaned"; else ok "S12 our container cleaned from docker state"; fi
holder_pid="$(cat "$MOCK_STATE/lease-holder" 2>/dev/null || echo '')"
if [ -n "$holder_pid" ] && ! kill -0 "$holder_pid" 2>/dev/null; then ok "S12 lease-holding cell process terminated"; else bad "S12 lease-holding cell process terminated (pid=$holder_pid)"; fi
# F10: after the session terminated, the same lease is acquirable again
# (fixture probe): the orchestrator cleanup acquired it under lease to
# remove only our project above, and released it on completion.
s12_lease_free=0
python3 - "$SEMINAR_DOCKER_LOCK_FILE" <<'PY'
import fcntl, sys
fd = open(sys.argv[1], "r+")
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(1)
sys.exit(0)
PY
[ $? -eq 0 ] && s12_lease_free=1
expect_eq "S12/F10 same lease acquired by fixture after session terminated" "$s12_lease_free" 1
expect_file "S12 reporter still called after cutoff" "$TMP/s12/out/reporter-called.json"
python3 - "$TMP/s12/out/raw-digests.json" "$TMP/s12/archive/runs/exp_a/fabric-raft/n4/baseline/rep-1" <<'PY'
import hashlib, json, sys
data = json.load(open(sys.argv[1]))
entry = [c for c in data["cells"] if c["rel_dir"] == "exp_a/fabric-raft/n4/baseline/rep-1"][0]
actual = hashlib.sha256(open(sys.argv[2] + "/fabric-runner.log", "rb").read()).hexdigest()
assert entry["files"]["fabric-runner.log"] == actual, entry
PY
if [ $? -eq 0 ]; then ok "S12 partial log digest recorded"; else bad "S12 partial log digest"; fi
# Published interrupted/remaining dirs contain ONLY cell-state.json.
for rel in "exp_a/fabric-raft/n4/baseline/rep-1" "exp_a/fabric-raft/n4/rtt50/rep-1" "exp_a/fabric-raft/n4/kill1/rep-1"; do
    files_in_pub="$(find "$TMP/s12/out/runs/$rel" -type f | wc -l | tr -d ' ')"
    expect_eq "S12 only cell-state.json published for $rel" "$files_in_pub" "1"
done
# Resume preserves terminal skipped_cutoff bytes (no rewrite, no rerun).
grep -v "mock-foreign-keep" "$MOCK_DOCKER_STATE/containers.txt" > "$MOCK_DOCKER_STATE/containers.tmp" || true
mv "$MOCK_DOCKER_STATE/containers.tmp" "$MOCK_DOCKER_STATE/containers.txt"
sha_int12="$(sha256sum "$TMP/s12/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/cell-state.json" | awk '{print $1}')"
sha_rtt12="$(sha256sum "$TMP/s12/out/runs/exp_a/fabric-raft/n4/rtt50/rep-1/cell-state.json" | awk '{print $1}')"
calls12="$(total_calls)"
reset_controls
export SEMINAR_V2_NOW_UNIX=$(( $(date +%s) + 100000 ))
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s12/out" --archive-dir "$TMP/s12/archive" --resume > "$TMP/s12-resume.log" 2>&1
rc12r=$?
unset SEMINAR_V2_NOW_UNIX
expect_exit "S12 resume after cutoff exit 0" 0 $rc12r
expect_eq "S12 interrupted cell-state bytes preserved" "$(sha256sum "$TMP/s12/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/cell-state.json" | awk '{print $1}')" "$sha_int12"
expect_eq "S12 remaining cell-state bytes preserved" "$(sha256sum "$TMP/s12/out/runs/exp_a/fabric-raft/n4/rtt50/rep-1/cell-state.json" | awk '{print $1}')" "$sha_rtt12"
expect_eq "S12 resume makes no platform calls" "$(total_calls)" "$calls12"

# --- S13: global docker pre-check fail-closed -------------------------------------
fresh_scenario s13a
printf 'foreign1\told-project\n' > "$MOCK_DOCKER_STATE/containers.txt"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s13a/out" --archive-dir "$TMP/s13a/archive" > "$TMP/s13a.log" 2>&1
expect_exit "S13a leftover container fails pre-check" 1 $?
expect_eq "S13a no platform calls" "$(total_calls)" 0
expect_not_contains "S13a foreign container never removed" "$MOCK_DOCKER_STATE/calls.log" "rm -f foreign1"
if grep -q "foreign1" "$MOCK_DOCKER_STATE/containers.txt"; then ok "S13a foreign container preserved"; else bad "S13a foreign container preserved"; fi

fresh_scenario s13b
printf 'foreign-net\told-project\n' > "$MOCK_DOCKER_STATE/networks.txt"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s13b/out" --archive-dir "$TMP/s13b/archive" > "$TMP/s13b.log" 2>&1
expect_exit "S13b leftover network fails pre-check" 1 $?
expect_eq "S13b no platform calls" "$(total_calls)" 0

fresh_scenario s13c
printf 'foreign-vol\told-project\n' > "$MOCK_DOCKER_STATE/volumes.txt"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s13c/out" --archive-dir "$TMP/s13c/archive" > "$TMP/s13c.log" 2>&1
expect_exit "S13c leftover volume fails pre-check" 1 $?
expect_eq "S13c no platform calls" "$(total_calls)" 0

fresh_scenario s13d
export MOCK_DOCKER_FAIL=1
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s13d/out" --archive-dir "$TMP/s13d/archive" > "$TMP/s13d.log" 2>&1
expect_exit "S13d docker query failure fails closed" 1 $?
expect_eq "S13d no platform calls" "$(total_calls)" 0
unset MOCK_DOCKER_FAIL

# --- S14: built-in /proc sampler path -------------------------------------------------
fresh_scenario s14
export MOCK_SLEEP_N7_SEC=0.6
SEMINAR_V2_HOST_SAMPLER_CMD='' SEMINAR_V2_HOST_SAMPLE_INTERVAL_SEC=0.2 \
    bash "$HERE/run-v2.sh" --only-exp C --preset smoke --repeats 1 \
    --out "$TMP/s14/out" --archive-dir "$TMP/s14/archive" > "$TMP/s14.log" 2>&1
rc14=$?
unset MOCK_SLEEP_N7_SEC
expect_exit "S14 builtin sampler run exit 0" 0 $rc14
python3 - "$TMP/s14/out/n10-guard.json" <<'PY'
import json, sys
g = json.load(open(sys.argv[1]))
assert g["decision"] in ("allow", "skipped_host_cpu_bound"), g
assert g["n7_cells_with_samples"] == g["n7_expected_cells"] == 12, g
assert g["peak_host_cpu_pct"] is not None and g["swap_peak_kb"] is not None, g
PY
if [ $? -eq 0 ]; then ok "S14 builtin sampler produced complete N=7 evidence"; else bad "S14 builtin sampler"; cat "$TMP/s14.log"; fi
if [ "$(wc -l < "$TMP/s14/archive/runs/exp_c/besu-qbft/n7/baseline/rep-1/host-guard-samples.csv" 2>/dev/null || echo 0)" -ge 2 ]; then
    ok "S14 host-guard-samples.csv has data rows"
else
    bad "S14 host-guard-samples.csv has data rows"
fi

# --- S15: null-stop fault diagnostic-only; ok+valid=false immutable ----------
fresh_scenario s15
export MOCK_FAULT_NULL_STOP_MATCH="besu-qbft|kill2|n4|rep1"
export MOCK_OK_INVALID_MATCH="avalanche-snow32|kill2|n4|rep1"
bash "$HERE/run-v2.sh" --only-exp B --preset smoke --repeats 1 \
    --out "$TMP/s15/out" --archive-dir "$TMP/s15/archive" --v1-results "$HERE/results" \
    > "$TMP/s15.log" 2>&1
expect_exit "S15 only-B run exit 0" 0 $?
unset MOCK_FAULT_NULL_STOP_MATCH MOCK_OK_INVALID_MATCH
expect_no_file "S15 null-stop fault NOT published" "$TMP/s15/out/runs/exp_b/besu-qbft/n4/kill2/rep-1/fault.json"
expect_file "S15 null-stop fault diagnostic archived" "$TMP/s15/archive/runs/exp_b/besu-qbft/n4/kill2/rep-1/fault.json"
expect_eq "S15 ok-invalid manifest stage ok" "$(json_field "$TMP/s15/out/runs/exp_b/avalanche-snow32/n4/kill2/rep-1/manifest.json" stage_status)" "ok"
expect_eq "S15 ok-invalid summary valid=false" "$(json_field "$TMP/s15/out/runs/exp_b/avalanche-snow32/n4/kill2/rep-1/run-summary.json" valid)" "False"
sha_before15="$(sha256sum "$TMP/s15/out/runs/exp_b/avalanche-snow32/n4/kill2/rep-1/manifest.json" | awk '{print $1}')"
calls_before15="$(total_calls)"
bash "$HERE/run-v2.sh" --only-exp B --preset smoke --repeats 1 \
    --out "$TMP/s15/out" --archive-dir "$TMP/s15/archive" --v1-results "$HERE/results" --resume \
    > "$TMP/s15-resume.log" 2>&1
expect_exit "S15 resume exit 0" 0 $?
expect_eq "S15 ok-invalid cell not re-called on resume" "$(count_calls 'avalanche-snow32|kill2|n4|rep1')" 1
expect_eq "S15 resume makes no platform calls" "$(total_calls)" "$calls_before15"
expect_eq "S15 ok-invalid manifest sha unchanged" "$(sha256sum "$TMP/s15/out/runs/exp_b/avalanche-snow32/n4/kill2/rep-1/manifest.json" | awk '{print $1}')" "$sha_before15"
expect_no_file "S15 null-stop fault still NOT published after resume" "$TMP/s15/out/runs/exp_b/besu-qbft/n4/kill2/rep-1/fault.json"

# --- S16a: garbage (NaN/inf/out-of-range) sampler rows never count as evidence --
fresh_scenario s16a
export MOCK_HOST_SAMPLER_MODE=garbage
run_guard_case s16a; expect_exit "S16a garbage sampler run exit 0" 0 $?
python3 - "$TMP/s16a/out/n10-guard.json" <<'PY'
import json, sys
g = json.load(open(sys.argv[1]))
assert g["decision"] == "skipped_n7_evidence_incomplete", g
assert g["peak_host_cpu_pct"] is None, g
assert g["swap_delta_mib"] is None, g
assert g["n7_cells_with_samples"] == 0, g
PY
if [ $? -eq 0 ]; then ok "S16a NaN/garbage rows -> skipped_n7_evidence_incomplete (no fake zero allow)"; else bad "S16a guard"; cat "$TMP/s16a.log"; fi
expect_file "S16a garbage samples CSV archived" "$TMP/s16a/archive/runs/exp_c/besu-qbft/n7/baseline/rep-1/host-guard-samples.csv"
expect_eq "S16a no N=10 calls" "$(count_calls '|n10|')" 0

# --- S16b: builtin sampler with garbage /proc/stat + meminfo -> no evidence ----
fresh_scenario s16b
printf 'not-a-proc-stat\n' > "$TMP/s16b/stat-garbage"
printf 'not-a-meminfo\n' > "$TMP/s16b/meminfo-garbage"
export MOCK_SLEEP_N7_SEC=0.3 MOCK_SAMPLER_NO_WAIT=1
SEMINAR_V2_HOST_SAMPLER_CMD='' SEMINAR_V2_PROC_STAT_FILE="$TMP/s16b/stat-garbage" \
    SEMINAR_V2_MEMINFO_FILE="$TMP/s16b/meminfo-garbage" SEMINAR_V2_HOST_SAMPLE_INTERVAL_SEC=0.2 \
    bash "$HERE/run-v2.sh" --only-exp C --preset smoke --repeats 1 \
    --out "$TMP/s16b/out" --archive-dir "$TMP/s16b/archive" > "$TMP/s16b.log" 2>&1
rc16b=$?
unset MOCK_SLEEP_N7_SEC MOCK_SAMPLER_NO_WAIT
expect_exit "S16b builtin garbage /proc run exit 0" 0 $rc16b
python3 - "$TMP/s16b/out/n10-guard.json" <<'PY'
import json, sys
g = json.load(open(sys.argv[1]))
assert g["decision"] == "skipped_n7_evidence_incomplete", g
assert g["peak_host_cpu_pct"] is None, g
assert g["swap_baseline_kb"] is None, g
assert g["n7_cells_with_samples"] == 0, g
PY
if [ $? -eq 0 ]; then ok "S16b garbage /proc -> skipped_n7_evidence_incomplete, baseline missing"; else bad "S16b guard"; cat "$TMP/s16b.log"; fi
expect_eq "S16b no N=10 calls" "$(count_calls '|n10|')" 0

# --- S16c: missing pre-N7 swap baseline blocks allow despite valid samples ------
fresh_scenario s16c
export SEMINAR_V2_MEMINFO_FILE="$TMP/s16c/no-such-meminfo"
export MOCK_HOST_CPU_PCT=40 MOCK_HOST_SWAP_USED_KB=204800
run_guard_case s16c; expect_exit "S16c missing baseline run exit 0" 0 $?
python3 - "$TMP/s16c/out/n10-guard.json" <<'PY'
import json, sys
g = json.load(open(sys.argv[1]))
assert g["decision"] == "skipped_n7_evidence_incomplete", g
assert g["swap_baseline_kb"] is None, g
assert g["swap_delta_mib"] is None, g
assert g["peak_host_cpu_pct"] == 40.0, g
assert g["n7_cells_with_samples"] == g["n7_expected_cells"], g
PY
if [ $? -eq 0 ]; then ok "S16c missing pre-N7 baseline -> incomplete even with valid samples"; else bad "S16c guard"; cat "$TMP/s16c.log"; fi
expect_eq "S16c no N=10 calls" "$(count_calls '|n10|')" 0

# --- S17: supplied v1 tree + out/runs, archive/work symlink overlap, ELOOP -----
fresh_scenario s17
mkdir -p "$TMP/s17/supplied-v1/sub" "$TMP/s17/out-runs" "$TMP/s17/arch-work"
ln -s "$TMP/s17/supplied-v1" "$TMP/s17/out-runs/runs"
ln -s "$TMP/s17/supplied-v1" "$TMP/s17/arch-work/work"
ln -s loop-self "$TMP/s17/loop-self"
supplied_before="$(cd "$TMP/s17/supplied-v1" && find . | sort)"
bash "$HERE/run-v2.sh" --out "$TMP/s17/out-runs" --archive-dir "$TMP/s17/arch-ok1" \
    --v1-results "$TMP/s17/supplied-v1" > "$TMP/s17a.log" 2>&1
expect_exit "S17 out/runs symlink into supplied v1 exit 2" 2 $?
bash "$HERE/run-v2.sh" --out "$TMP/s17/out-ok2" --archive-dir "$TMP/s17/arch-work" \
    --v1-results "$TMP/s17/supplied-v1" > "$TMP/s17b.log" 2>&1
expect_exit "S17 archive/work symlink into supplied v1 exit 2" 2 $?
expect_no_file "S17 out-ok2 not created on archive/work rejection" "$TMP/s17/out-ok2"
bash "$HERE/run-v2.sh" --out "$TMP/s17/supplied-v1/sub" --archive-dir "$TMP/s17/arch-ok3" \
    --v1-results "$TMP/s17/supplied-v1" > "$TMP/s17c.log" 2>&1
expect_exit "S17 out inside supplied v1 exit 2" 2 $?
bash "$HERE/run-v2.sh" --out "$TMP/s17/out-ok4" --archive-dir "$TMP/s17/supplied-v1/arch" \
    --v1-results "$TMP/s17/supplied-v1" > "$TMP/s17d.log" 2>&1
expect_exit "S17 archive inside supplied v1 exit 2" 2 $?
bash "$HERE/run-v2.sh" --out "$TMP/s17/loop-self" --archive-dir "$TMP/s17/arch-ok5" \
    > "$TMP/s17e.log" 2>&1
expect_exit "S17 symlink loop out exit 2" 2 $?
expect_eq "S17 supplied v1 tree unchanged" "$(cd "$TMP/s17/supplied-v1" && find . | sort)" "$supplied_before"
bash "$HERE/run-v2.sh" --dry-run --out "$TMP/s17/out-valid" --archive-dir "$TMP/s17/arch-valid" \
    --v1-results "$TMP/s17/supplied-v1" > "$TMP/s17f.log" 2>&1
expect_exit "S17 valid disjoint out with supplied v1 exit 0" 0 $?
expect_file "S17 valid disjoint plan written" "$TMP/s17/out-valid/run-plan.json"

# --- S18: cutoff signaling reaches separate-PGID same-session descendants -----
fresh_scenario s18
dl_unix=$(( $(date +%s) + 20 ))
dl_rfc="$(date -u -d "@$dl_unix" +%Y-%m-%dT%H:%M:%SZ)"
export MOCK_SLEEP_MATCH="fabric-raft|baseline|n4|rep1" MOCK_SLEEP_SEC=30
export MOCK_HOLD_LEASE_MATCH="fabric-raft|baseline|n4|rep1"
export MOCK_SEED_DOCKER_ON_SLEEP=1
export MOCK_SPAWN_MATCH="fabric-raft|baseline|n4|rep1"
export SEMINAR_V2_WATCHDOG_GRACE_SEC=2
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s18/out" --archive-dir "$TMP/s18/archive" \
    --aggregation-reserve-sec 8 --min-launch-margin-sec 1 \
    --deadline-rfc3339 "$dl_rfc" > "$TMP/s18.log" 2>&1 &
s18_pid=$!
s18_marker=0
for _ in $(seq 1 200); do
    if [ -f "$MOCK_STATE/separate-child.json" ]; then s18_marker=1; break; fi
    kill -0 "$s18_pid" 2>/dev/null || break
    sleep 0.05
done
wait "$s18_pid"; rc18=$?
expect_eq "S18 separate-child marker observed before cutoff" "$s18_marker" 1
unset SEMINAR_V2_WATCHDOG_GRACE_SEC MOCK_SPAWN_MATCH
python3 - "$MOCK_STATE/separate-child.json" "$MOCK_STATE/bystander.json" <<'PY'
import json, sys
sep = json.load(open(sys.argv[1])); by = json.load(open(sys.argv[2]))
assert sep["pgid"] != sep["sid"], sep
assert sep["sid"] != by["sid"], (sep, by)
PY
if [ $? -eq 0 ]; then ok "S18 separate PGID is same-session descendant, bystander other session"; else bad "S18 session setup"; cat "$TMP/s18.log"; fi
sep_pid="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$MOCK_STATE/separate-child.json" 2>/dev/null || echo '')"
by_pid="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$MOCK_STATE/bystander.json" 2>/dev/null || echo '')"
for _ in $(seq 1 50); do
    [ -n "$sep_pid" ] && ! kill -0 "$sep_pid" 2>/dev/null && break
    sleep 0.1
done
if [ -n "$sep_pid" ] && ! kill -0 "$sep_pid" 2>/dev/null; then ok "S18 separate-PGID TERM-ignoring child terminated by session KILL"; else bad "S18 separate-PGID child terminated (pid=$sep_pid)"; fi
if [ -n "$by_pid" ] && kill -0 "$by_pid" 2>/dev/null; then
    ok "S18 setsid bystander NOT signalled (still alive)"
    kill -TERM "$by_pid" 2>/dev/null || true
    for _ in $(seq 1 50); do kill -0 "$by_pid" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$by_pid" 2>/dev/null; then kill -KILL "$by_pid" 2>/dev/null || true; fi
else
    bad "S18 setsid bystander NOT signalled (pid=$by_pid)"
fi
expect_eq "S18 interrupted cell-state skipped_cutoff" "$(json_field "$TMP/s18/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/cell-state.json" status)" "skipped_cutoff"
expect_contains "S18 cleanup removed only our project container" "$MOCK_DOCKER_STATE/calls.log" "rm -f mock-cleanup-me"
expect_not_contains "S18 cleanup never removes foreign container" "$MOCK_DOCKER_STATE/calls.log" "rm -f mock-foreign-keep"
if grep -q "mock-foreign-keep" "$MOCK_DOCKER_STATE/containers.txt"; then ok "S18 foreign container preserved"; else bad "S18 foreign container preserved"; fi

# --- S19: cutoff on a retry clears stale failed_preflight published set -------
fresh_scenario s19
export MOCK_PREFLIGHT_MATCH="fabric-raft|baseline|n4|rep1"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s19/out" --archive-dir "$TMP/s19/archive" > "$TMP/s19-run1.log" 2>&1
expect_exit "S19 run1 exit 0" 0 $?
unset MOCK_PREFLIGHT_MATCH
expect_file "S19 run1 failed_preflight manifest published" "$TMP/s19/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/manifest.json"
python3 - "$MOCK_STATE/calls.jsonl" <<'PY'
import json, sys
bad = 0
for line in open(sys.argv[1]):
    if not line.strip():
        continue
    e = json.loads(line)
    if int(e["key"].rsplit("rep", 1)[1]) != int(e["repeat_flag"]):
        bad += 1
assert bad == 0, bad
PY
if [ $? -eq 0 ]; then ok "S19 explicit --repeat bound to plan repeat in every platform call"; else bad "S19 repeat_flag binding"; fi
sha_plan19="$(sha256sum "$TMP/s19/out/run-plan.json" | awk '{print $1}')"
calls19="$(total_calls)"
SEMINAR_V2_NOW_UNIX=$(( $(date +%s) + 200000 )) bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s19/out" --archive-dir "$TMP/s19/archive" --resume > "$TMP/s19-run2.log" 2>&1
expect_exit "S19 resume past frozen deadline exit 0" 0 $?
expect_no_file "S19 stale failed_preflight manifest cleared from published" "$TMP/s19/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/manifest.json"
files19="$(find "$TMP/s19/out/runs/exp_a/fabric-raft/n4/baseline/rep-1" -type f | wc -l | tr -d ' ')"
expect_eq "S19 only cell-state.json published after cutoff transition" "$files19" "1"
expect_file "S19 previous attempt archived before clearing" "$TMP/s19/archive/attempts/exp_a/fabric-raft/n4/baseline/rep-1/attempt-1/manifest.json"
expect_eq "S19 frozen plan bytes unchanged on resume" "$(sha256sum "$TMP/s19/out/run-plan.json" | awk '{print $1}')" "$sha_plan19"
expect_eq "S19 resume makes no platform calls" "$(total_calls)" "$calls19"

# --- S20: platform failure with no manifest is non-success, diagnostic kept ----
fresh_scenario s20
export MOCK_NO_MANIFEST_MATCH="fabric-raft|baseline|n4|rep1"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s20/out" --archive-dir "$TMP/s20/archive" > "$TMP/s20.log" 2>&1
rc20=$?
unset MOCK_NO_MANIFEST_MATCH
expect_exit "S20 no-manifest platform failure exit 1" 1 $rc20
expect_no_file "S20 no manifest published for undocumented failure" "$TMP/s20/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/manifest.json"
expect_file "S20 diagnostic stdout archived" "$TMP/s20/archive/runs/exp_a/fabric-raft/n4/baseline/rep-1/run-v2-stdout.log"
expect_file "S20 diagnostic runner log archived" "$TMP/s20/archive/runs/exp_a/fabric-raft/n4/baseline/rep-1/fabric-runner.log"
expect_file "S20 reporter still called" "$TMP/s20/out/reporter-called.json"

# --- S21 (E1): pre-existing symlink entries in owned trees rejected pre-write --
fresh_scenario s21
mkdir -p "$TMP/s21/out" "$TMP/s21/v1"
echo sentinel > "$TMP/s21/v1/sentinel.log"
sha_s21_0="$(sha256sum "$TMP/s21/v1/sentinel.log" | awk '{print $1}')"
ln -s "$TMP/s21/v1/sentinel.log" "$TMP/s21/out/run-plan.json.tmp"
bash "$HERE/run-v2.sh" --dry-run --only-exp A --out "$TMP/s21/out" --archive-dir "$TMP/s21/arch" \
    --v1-results "$TMP/s21/v1" > "$TMP/s21a.log" 2>&1
expect_exit "S21/E1 predictable .tmp symlink exit 2" 2 $?
expect_eq "S21/E1 sentinel sha unchanged (.tmp attack)" "$(sha256sum "$TMP/s21/v1/sentinel.log" | awk '{print $1}')" "$sha_s21_0"
expect_no_file "S21/E1 no run-plan.json written" "$TMP/s21/out/run-plan.json"
rm -f "$TMP/s21/out/run-plan.json.tmp"
mkdir -p "$TMP/s21/out/runs/exp_a/fabric-raft/n4/baseline/rep-1"
ln -s "$TMP/s21/v1/sentinel.log" "$TMP/s21/out/runs/exp_a/fabric-raft/n4/baseline/rep-1/node-metrics.csv"
bash "$HERE/run-v2.sh" --dry-run --only-exp A --out "$TMP/s21/out" --archive-dir "$TMP/s21/arch" \
    --v1-results "$TMP/s21/v1" > "$TMP/s21b.log" 2>&1
expect_exit "S21/E1 nested published artifact symlink exit 2" 2 $?
expect_eq "S21/E1 sentinel sha unchanged (nested)" "$(sha256sum "$TMP/s21/v1/sentinel.log" | awk '{print $1}')" "$sha_s21_0"
rm -rf "$TMP/s21/out/runs"
mkdir -p "$TMP/s21/arch/attempts/exp_a/fabric-raft/n4/baseline/rep-1/attempt-1/logs"
ln -s "$TMP/s21/v1/sentinel.log" "$TMP/s21/arch/attempts/exp_a/fabric-raft/n4/baseline/rep-1/attempt-1/logs/runner.log"
bash "$HERE/run-v2.sh" --dry-run --only-exp A --out "$TMP/s21/out2" --archive-dir "$TMP/s21/arch" \
    --v1-results "$TMP/s21/v1" > "$TMP/s21c.log" 2>&1
expect_exit "S21/E1 archive attempt log symlink exit 2" 2 $?
expect_no_file "S21/E1 out2 not created on archive rejection" "$TMP/s21/out2"
bash "$HERE/run-v2.sh" --dry-run --only-exp A --out "$TMP/s21/ov" --archive-dir "$TMP/s21/ov/arch" \
    --v1-results "$TMP/s21/v1" > "$TMP/s21d.log" 2>&1
expect_exit "S21/E1 archive inside out exit 2" 2 $?
expect_no_file "S21/E1 overlapping out not created" "$TMP/s21/ov"
bash "$HERE/run-v2.sh" --dry-run --only-exp A --out "$TMP/s21/ov2" --archive-dir "$TMP/s21/ov2" \
    --v1-results "$TMP/s21/v1" > "$TMP/s21e.log" 2>&1
expect_exit "S21/E1 out==archive exit 2" 2 $?
TMPDIR="$TMP/s21/v1" bash "$HERE/run-v2.sh" --dry-run --only-exp A --out "$TMP/s21/out3" --archive-dir "$TMP/s21/arch3" \
    --v1-results "$TMP/s21/v1" > "$TMP/s21f.log" 2>&1
expect_exit "S21/E1 TMPDIR into v1 exit 2" 2 $?
expect_eq "S21/E1 sentinel sha unchanged (all)" "$(sha256sum "$TMP/s21/v1/sentinel.log" | awk '{print $1}')" "$sha_s21_0"
bash "$HERE/run-v2.sh" --dry-run --only-exp A --out "$TMP/s21/out-ok" --archive-dir "$TMP/s21/arch-ok" \
    --v1-results "$TMP/s21/v1" > "$TMP/s21g.log" 2>&1
expect_exit "S21/E1 ordinary disjoint dry run exit 0" 0 $?
expect_file "S21/E1 ordinary plan written" "$TMP/s21/out-ok/run-plan.json"

# --- S22 (E2): project identity unique/stable under long run_id ------------------
fresh_scenario s22
longid22="v2-20261210T182557-3f7ce170-plus-a-deliberately-long-tail-that-forced-truncation"
export MOCK_SLEEP_N7_SEC=0.3
export MOCK_PREFLIGHT_MATCH="avalanche-snow43|baseline|n7|rep1"
bash "$HERE/run-v2.sh" --only-exp all --preset smoke --repeats 2 --run-id "$longid22" \
    --out "$TMP/s22/out" --archive-dir "$TMP/s22/archive" > "$TMP/s22-run1.log" 2>&1
expect_exit "S22/E2 all repeat2 long-id run1 exit 0" 0 $?
unset MOCK_PREFLIGHT_MATCH
python3 - "$MOCK_STATE/calls.jsonl" <<'PY'
import json, re, sys
entries = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert len(entries) == 58, len(entries)
projects = [e["project"] for e in entries]
assert len(set(projects)) == len(projects), "project collision in run1"
assert all(len(p) <= 63 and re.fullmatch(r"[a-z0-9_-]+", p) for p in projects), projects[:3]
def proj(key):
    return [e["project"] for e in entries if e["key"] == key][0]
assert proj("avalanche-snow43|baseline|n7|rep1") != proj("avalanche-snow43|baseline|n7|rep2")
PY
if [ $? -eq 0 ]; then ok "S22/E2 run1 project names unique (58), <=63, snow43 n7 reps distinct"; else bad "S22/E2 run1 project uniqueness"; cat "$TMP/s22-run1.log"; fi
bash "$HERE/run-v2.sh" --only-exp all --preset smoke --repeats 2 --run-id "$longid22" \
    --out "$TMP/s22/out" --archive-dir "$TMP/s22/archive" --resume > "$TMP/s22-run2.log" 2>&1
rc22=$?
unset MOCK_SLEEP_N7_SEC
expect_exit "S22/E2 resume exit 0" 0 $rc22
python3 - "$MOCK_STATE/calls.jsonl" <<'PY'
import json, re, sys
entries = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert len(entries) == 71, len(entries)  # 58 + preflight retry + 12 conditional n10
projects = [e["project"] for e in entries]
assert len(set(projects)) == 70, (len(set(projects)), len(projects))
assert all(len(p) <= 63 and re.fullmatch(r"[a-z0-9_-]+", p) for p in projects)
def proj(key):
    return [e["project"] for e in entries if e["key"] == key][0]
assert proj("avalanche-snow43|baseline|n10|rep1") != proj("avalanche-snow43|baseline|n10|rep2")
rerun = [e["project"] for e in entries if e["key"] == "avalanche-snow43|baseline|n7|rep1"]
assert len(rerun) == 2 and rerun[0] == rerun[1], rerun
PY
if [ $? -eq 0 ]; then ok "S22/E2 70 cells repeat2 projects unique overall, n10 reps distinct, stable on resume"; else bad "S22/E2 resume project uniqueness/stability"; cat "$TMP/s22-run2.log"; fi

# --- S23 (E3): missing docker lease fails closed before any platform call --------
fresh_scenario s23
SEMINAR_DOCKER_LEASE="$TMP/s23/no-such-lease.sh" bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s23/out" --archive-dir "$TMP/s23/archive" > "$TMP/s23.log" 2>&1
expect_exit "S23/E3 missing lease pre-check exit 1" 1 $?
expect_eq "S23/E3 no platform calls without lease" "$(total_calls)" 0
expect_contains "S23/E3 refusing unleased diagnostic" "$TMP/s23.log" "refusing unleased global docker check"
fresh_scenario s23b
SEMINAR_V2_USE_LEASE=0 bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s23b/out" --archive-dir "$TMP/s23b/archive" > "$TMP/s23b.log" 2>&1
expect_exit "S23/E3 explicit USE_LEASE=0 bypass run exit 0" 0 $?
expect_eq "S23/E3 bypass made 3 platform calls" "$(total_calls)" 3

# --- S24 (F1/F9): effective lease lock/holder + temp ancestry both ways ---
fresh_scenario s24
mkdir -p "$TMP/s24/v1" "$TMP/s24/tmp-ancestor/v1" "$TMP/s24/scratch-disjoint"
printf 'previous measurement\n' > "$TMP/s24/v1/measurement.log"
sha24="$(sha256sum "$TMP/s24/v1/measurement.log" | awk '{print $1}')"
SEMINAR_DOCKER_LOCK_FILE="$TMP/s24/v1/measurement.log" bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s24/out1" --archive-dir "$TMP/s24/arch1" --v1-results "$TMP/s24/v1" > "$TMP/s24a.log" 2>&1
expect_exit "S24/F1 lock inside v1 exit 2" 2 $?
expect_eq "S24/F1 sentinel unchanged (lock in v1)" "$(sha256sum "$TMP/s24/v1/measurement.log" | awk '{print $1}')" "$sha24"
expect_no_file "S24/F1 no out created before lock rejection" "$TMP/s24/out1"
ln -s "$TMP/s24/v1/measurement.log" "$TMP/s24/lease.lock.holder"
SEMINAR_DOCKER_LOCK_FILE="$TMP/s24/lease.lock" bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s24/out2" --archive-dir "$TMP/s24/arch2" --v1-results "$TMP/s24/v1" > "$TMP/s24b.log" 2>&1
expect_exit "S24/F1 holder symlink into v1 exit 2" 2 $?
expect_eq "S24/F1 sentinel unchanged (holder symlink)" "$(sha256sum "$TMP/s24/v1/measurement.log" | awk '{print $1}')" "$sha24"
expect_no_file "S24/F1 no out created (holder)" "$TMP/s24/out2"
ln -s "$TMP/s24/v1/measurement.log" "$TMP/s24/link.lock"
SEMINAR_DOCKER_LOCK_FILE="$TMP/s24/link.lock" bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s24/out3" --archive-dir "$TMP/s24/arch3" --v1-results "$TMP/s24/v1" > "$TMP/s24c.log" 2>&1
expect_exit "S24/F1 lock symlink into v1 exit 2" 2 $?
expect_eq "S24/F1 sentinel unchanged (lock symlink)" "$(sha256sum "$TMP/s24/v1/measurement.log" | awk '{print $1}')" "$sha24"
ln -s lockloop "$TMP/s24/lockloop"
SEMINAR_DOCKER_LOCK_FILE="$TMP/s24/lockloop" bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s24/out4" --archive-dir "$TMP/s24/arch4" --v1-results "$TMP/s24/v1" > "$TMP/s24d.log" 2>&1
expect_exit "S24/F1 lock symlink loop (ELOOP) exit 2" 2 $?
TMPDIR="$TMP/s24/tmp-ancestor" bash "$HERE/run-v2.sh" --dry-run --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s24/out5" --archive-dir "$TMP/s24/arch5" --v1-results "$TMP/s24/tmp-ancestor/v1" > "$TMP/s24e.log" 2>&1
expect_exit "S24/F9 TMPDIR ancestor of supplied v1 exit 2" 2 $?
expect_no_file "S24/F9 no plan on TMPDIR-ancestor rejection" "$TMP/s24/out5/run-plan.json"
GOTMPDIR="$TMP/s24/tmp-ancestor" bash "$HERE/run-v2.sh" --dry-run --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s24/out6" --archive-dir "$TMP/s24/arch6" --v1-results "$TMP/s24/tmp-ancestor/v1" > "$TMP/s24f.log" 2>&1
expect_exit "S24/F9 GOTMPDIR ancestor of supplied v1 exit 2" 2 $?
TMPDIR="$TMP/s24/scratch-disjoint" bash "$HERE/run-v2.sh" --dry-run --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s24/out7" --archive-dir "$TMP/s24/arch7" --v1-results "$TMP/s24/v1" > "$TMP/s24g.log" 2>&1
expect_exit "S24/F9 valid disjoint explicit TMPDIR exit 0" 0 $?
expect_file "S24/F9 disjoint scratch plan written" "$TMP/s24/out7/run-plan.json"
SEMINAR_DOCKER_LOCK_FILE="$TMP/s24/external.lock" bash "$HERE/run-v2.sh" --dry-run --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s24/out8" --archive-dir "$TMP/s24/arch8" --v1-results "$TMP/s24/v1" > "$TMP/s24h.log" 2>&1
expect_exit "S24/F1 legit external temp lock preserved exit 0" 0 $?

# --- S25 (F2): successful N=7 retry without samples must not authorize N=10 ---
fresh_scenario s25
rel25="exp_c/besu-qbft/n7/baseline/rep-1"
export MOCK_HOST_CPU_PCT=40 MOCK_HOST_SWAP_DELTA_MIB=100 MOCK_SLEEP_N7_SEC=0.3
export MOCK_PREFLIGHT_MATCH="besu-qbft|baseline|n7|rep1"
bash "$HERE/run-v2.sh" --only-exp C --preset smoke --repeats 1 \
    --out "$TMP/s25/out" --archive-dir "$TMP/s25/archive" > "$TMP/s25-run1.log" 2>&1
expect_exit "S25/F2 run1 (preflight N7) exit 0" 0 $?
unset MOCK_PREFLIGHT_MATCH
export MOCK_HOST_SAMPLER_SKIP_MATCH="besu-qbft/n7/baseline/rep-1"
bash "$HERE/run-v2.sh" --only-exp C --preset smoke --repeats 1 \
    --out "$TMP/s25/out" --archive-dir "$TMP/s25/archive" --resume > "$TMP/s25-run2.log" 2>&1
rc25=$?
unset MOCK_SLEEP_N7_SEC MOCK_HOST_SAMPLER_SKIP_MATCH
expect_exit "S25/F2 retry-without-samples exit 0" 0 $rc25
expect_eq "S25/F2 guard incomplete after sample-less retry" "$(json_field "$TMP/s25/out/n10-guard.json" decision)" "skipped_n7_evidence_incomplete"
expect_eq "S25/F2 samples counted for current attempts only (11/12)" "$(json_field "$TMP/s25/out/n10-guard.json" n7_cells_with_samples)" "11"
expect_eq "S25/F2 no N=10 calls" "$(count_calls '|n10|')" 0
expect_eq "S25/F2 retried cell called twice" "$(count_calls 'besu-qbft|baseline|n7|rep1')" 2
expect_eq "S25/F2 retried cell now published ok" "$(json_field "$TMP/s25/out/runs/$rel25/manifest.json" stage_status)" "ok"
expect_file "S25/F2 prior samples retained only in attempts" "$TMP/s25/archive/attempts/$rel25/attempt-1/host-guard-samples.csv"
expect_no_file "S25/F2 stale CSV absent from archive/runs current" "$TMP/s25/archive/runs/$rel25/host-guard-samples.csv"

# --- S26 (F3): terminal staging attempts recovered on resume, no rerun --------
fresh_scenario s26
bash "$HERE/run-v2.sh" --dry-run --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s26/out" --archive-dir "$TMP/s26/archive" > "$TMP/s26-dry.log" 2>&1
expect_exit "S26/F3 dry-run exit 0" 0 $?
rel26a="exp_a/fabric-raft/n4/baseline/rep-1"; rel26b="exp_a/fabric-raft/n4/rtt50/rep-1"
mkdir -p "$TMP/s26/archive/work/$rel26a" "$TMP/s26/archive/work/$rel26b"
printf '{"stage_status":"failed_measurement"}\n' > "$TMP/s26/archive/work/$rel26a/manifest.json"
printf '{"valid":false}\n' > "$TMP/s26/archive/work/$rel26a/run-summary.json"
printf "runner-a\n" > "$TMP/s26/archive/work/$rel26a/fabric-runner.log"
printf '{"stage_status":"ok"}\n' > "$TMP/s26/archive/work/$rel26b/manifest.json"
printf '{"valid":true}\n' > "$TMP/s26/archive/work/$rel26b/run-summary.json"
sha26a_m="$(sha256sum "$TMP/s26/archive/work/$rel26a/manifest.json" | awk '{print $1}')"
sha26a_s="$(sha256sum "$TMP/s26/archive/work/$rel26a/run-summary.json" | awk '{print $1}')"
sha26b_m="$(sha256sum "$TMP/s26/archive/work/$rel26b/manifest.json" | awk '{print $1}')"
sha_plan26="$(sha256sum "$TMP/s26/out/run-plan.json" | awk '{print $1}')"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s26/out" --archive-dir "$TMP/s26/archive" --resume > "$TMP/s26-run.log" 2>&1
expect_exit "S26/F3 resume exit 0" 0 $?
expect_eq "S26/F3 failed_measurement published exact bytes" "$(sha256sum "$TMP/s26/out/runs/$rel26a/manifest.json" | awk '{print $1}')" "$sha26a_m"
expect_eq "S26/F3 failed_measurement summary exact bytes" "$(sha256sum "$TMP/s26/out/runs/$rel26a/run-summary.json" | awk '{print $1}')" "$sha26a_s"
expect_eq "S26/F3 valid published exact bytes" "$(sha256sum "$TMP/s26/out/runs/$rel26b/manifest.json" | awk '{print $1}')" "$sha26b_m"
expect_eq "S26/F3 valid stage ok" "$(json_field "$TMP/s26/out/runs/$rel26b/manifest.json" stage_status)" "ok"
expect_file "S26/F3 recovered runner log archived" "$TMP/s26/archive/runs/$rel26a/fabric-runner.log"
expect_eq "S26/F3 zero calls for recovered failed cell" "$(count_calls 'fabric-raft|baseline|n4|rep1')" 0
expect_eq "S26/F3 zero calls for recovered valid cell" "$(count_calls 'fabric-raft|rtt50|n4|rep1')" 0
expect_eq "S26/F3 only unrecovered cell ran" "$(count_calls 'fabric-raft|kill1|n4|rep1')" 1
expect_eq "S26/F3 frozen plan bytes unchanged" "$(sha256sum "$TMP/s26/out/run-plan.json" | awk '{print $1}')" "$sha_plan26"

# --- S27 (F4): missing baseline after N=7 began must fail closed --------------
fresh_scenario s27
bash "$HERE/run-v2.sh" --dry-run --only-exp C --preset smoke --repeats 1 \
    --out "$TMP/s27/out" --archive-dir "$TMP/s27/archive" > "$TMP/s27-dry.log" 2>&1
expect_exit "S27/F4 dry-run exit 0" 0 $?
python3 - "$TMP/s27" <<'PY'
import json, sys
from pathlib import Path
root = Path(sys.argv[1])
cells = json.loads((root / 'out/run-plan.json').read_text())['cells']
n7 = [c for c in cells if c['nodes'] == 7]
last_n7 = n7[-1]
for c in cells:
    if c is last_n7 or c['conditional_n10']:
        continue
    pub = root / 'out/runs' / c['rel_dir']; pub.mkdir(parents=True, exist_ok=True)
    (pub / 'manifest.json').write_text('{"stage_status":"ok"}')
    (pub / 'run-summary.json').write_text('{"valid":true}')
    if c['nodes'] == 7:
        arc = root / 'archive/runs' / c['rel_dir']; arc.mkdir(parents=True, exist_ok=True)
        (arc / 'host-guard-samples.csv').write_text('1,40,614400\n')
guard = root / 'out/n10-guard.json'
if guard.exists():
    guard.unlink()
print("last_n7=" + last_n7['profile'] + "|" + last_n7['mode'])
PY
printf 'MemTotal:       8192000 kB\nSwapTotal:     614400 kB\nSwapFree:       0 kB\n' > "$TMP/s27/meminfo"
export SEMINAR_V2_MEMINFO_FILE="$TMP/s27/meminfo" MOCK_HOST_SWAP_USED_KB=614400 MOCK_HOST_CPU_PCT=40
bash "$HERE/run-v2.sh" --only-exp C --preset smoke --repeats 1 \
    --out "$TMP/s27/out" --archive-dir "$TMP/s27/archive" --resume > "$TMP/s27-run.log" 2>&1
rc27=$?
unset SEMINAR_V2_MEMINFO_FILE MOCK_HOST_SWAP_USED_KB
expect_exit "S27/F4 resume exit 0" 0 $rc27
python3 - "$TMP/s27/out/n10-guard.json" <<'PY'
import json, sys
g = json.load(open(sys.argv[1]))
assert g['decision'] == 'skipped_n7_evidence_incomplete', g
assert g['swap_baseline_kb'] is None, g
assert g['swap_delta_mib'] is None, g
PY
if [ $? -eq 0 ]; then ok "S27/F4 no rebasing after N=7 began (+600 MiB swap) -> incomplete"; else bad "S27/F4 guard"; cat "$TMP/s27-run.log"; fi
expect_eq "S27/F4 no N=10 calls" "$(count_calls '|n10|')" 0
expect_eq "S27/F4 last N=7 cell ran once" "$(count_calls 'fabric-smartbft|kill1|n7|rep1')" 1

# S27b/S27c (F4/P1): a guard whose plan_sha256 does not match the frozen
# plan (S27b), or whose baseline is a JSON string rather than a number
# (S27c, correct SHA), is not an accepted persisted baseline in either
# consumer: after N=7 began it is never recaptured/rebased, the exact
# guard decision is incomplete with baseline null, and N=10 never runs.
seed_s27_family() {
    local name="$1" mode="$2" rcx
    bash "$HERE/run-v2.sh" --dry-run --only-exp C --preset smoke --repeats 1 \
        --out "$TMP/$name/out" --archive-dir "$TMP/$name/archive" > "$TMP/$name-dry.log" 2>&1
    expect_exit "$name/F4 dry-run exit 0" 0 $?
    python3 - "$TMP/$name" "$mode" <<'PY'
import json, sys
from pathlib import Path
root = Path(sys.argv[1]); mode = sys.argv[2]
plan = json.loads((root / 'out/run-plan.json').read_text())
cells = plan['cells']; n7 = [c for c in cells if c['nodes'] == 7]; last_n7 = n7[-1]
for c in cells:
    if c is last_n7 or c['conditional_n10']:
        continue
    pub = root / 'out/runs' / c['rel_dir']; pub.mkdir(parents=True, exist_ok=True)
    (pub / 'manifest.json').write_text('{"stage_status":"ok"}')
    (pub / 'run-summary.json').write_text('{"valid":true}')
    if c['nodes'] == 7:
        arc = root / 'archive/runs' / c['rel_dir']; arc.mkdir(parents=True, exist_ok=True)
        (arc / 'host-guard-samples.csv').write_text('1,40,614400\n')
if mode == 'other-sha':
    guard = {"schema_version": 2, "plan_sha256": "deadbeef" * 8, "decision": "allow", "swap_baseline_kb": 614400}
else:
    guard = {"schema_version": 2, "plan_sha256": plan['plan_sha256'], "decision": "allow", "swap_baseline_kb": "614400"}
(root / 'out/n10-guard.json').write_text(json.dumps(guard))
PY
    printf 'MemTotal:       8192000 kB\nSwapTotal:     614400 kB\nSwapFree:       0 kB\n' > "$TMP/$name/meminfo"
    export SEMINAR_V2_MEMINFO_FILE="$TMP/$name/meminfo" MOCK_HOST_SWAP_USED_KB=614400 MOCK_HOST_CPU_PCT=40
    bash "$HERE/run-v2.sh" --only-exp C --preset smoke --repeats 1 \
        --out "$TMP/$name/out" --archive-dir "$TMP/$name/archive" --resume > "$TMP/$name-run.log" 2>&1
    rcx=$?
    unset SEMINAR_V2_MEMINFO_FILE MOCK_HOST_SWAP_USED_KB
    expect_exit "$name/F4 resume exit 0" 0 $rcx
    python3 - "$TMP/$name/out/n10-guard.json" <<'PY'
import json, sys
g = json.load(open(sys.argv[1]))
assert g['decision'] == 'skipped_n7_evidence_incomplete', g
assert g['swap_baseline_kb'] is None, g
assert g['swap_delta_mib'] is None, g
PY
    if [ $? -eq 0 ]; then ok "$name/F4 malformed/other-SHA baseline rejected -> incomplete, baseline null"; else bad "$name/F4 guard"; cat "$TMP/$name-run.log"; fi
    expect_file "$name/F4 failed-baseline marker written (no recapture)" "$TMP/$name/archive/.swap-baseline-failed"
    expect_eq "$name/F4 no N=10 calls" "$(count_calls '|n10|')" 0
    expect_eq "$name/F4 last N=7 cell ran once" "$(count_calls 'fabric-smartbft|kill1|n7|rep1')" 1
}
fresh_scenario s27b; seed_s27_family s27b other-sha
fresh_scenario s27c; seed_s27_family s27c string-baseline

# --- S28 (F5): wrong archive on resume rejected pre-write, digests intact -----
fresh_scenario s28
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s28/out" --archive-dir "$TMP/s28/archive" > "$TMP/s28-run1.log" 2>&1
expect_exit "S28/F5 run1 exit 0" 0 $?
sha28="$(sha256sum "$TMP/s28/out/raw-digests.json" | awk '{print $1}')"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s28/out" --archive-dir "$TMP/s28/different" --resume > "$TMP/s28-wrong.log" 2>&1
expect_exit "S28/F5 wrong explicit archive exit 2" 2 $?
expect_eq "S28/F5 raw-digests bytes unchanged (wrong archive)" "$(sha256sum "$TMP/s28/out/raw-digests.json" | awk '{print $1}')" "$sha28"
expect_no_file "S28/F5 wrong archive dir not created" "$TMP/s28/different"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s28/out" --resume > "$TMP/s28-omitted.log" 2>&1
expect_exit "S28/F5 omitted original custom archive exit 2" 2 $?
expect_eq "S28/F5 raw-digests bytes unchanged (omitted archive)" "$(sha256sum "$TMP/s28/out/raw-digests.json" | awk '{print $1}')" "$sha28"
# P2: deleting one indexed archive file while KEEPING the archive-side
# binding must still fail closed on resume (exit 2, index untouched);
# the fixture file is restored before the identical-archive resume.
lost28="$(python3 - "$TMP/s28/out/raw-digests.json" "$TMP/s28/archive" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); e = d['cells'][0]; rel = e['rel_dir']; k = sorted(e['files'])[0]; arch = sys.argv[2]
if k.startswith('attempts/'):
    att, inner = k[len('attempts/'):].split('/', 1); print(f"{arch}/attempts/{rel}/{att}/{inner}")
else:
    print(f"{arch}/runs/{rel}/{k}")
PY
)"
mv "$lost28" "$lost28.lostbak"
expect_file "S28/P2 archive binding kept while indexed file lost" "$TMP/s28/archive/.run-v2-binding.json"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s28/out" --archive-dir "$TMP/s28/archive" --resume > "$TMP/s28-lost.log" 2>&1
expect_exit "S28/P2 lost indexed file exit 2 despite kept binding" 2 $?
expect_eq "S28/P2 raw-digests bytes unchanged (lost indexed file)" "$(sha256sum "$TMP/s28/out/raw-digests.json" | awk '{print $1}')" "$sha28"
mv "$lost28.lostbak" "$lost28"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s28/out" --archive-dir "$TMP/s28/archive" --resume > "$TMP/s28-resume.log" 2>&1
expect_exit "S28/F5 identical archive resume exit 0" 0 $?
expect_eq "S28/F5 identical archive skips previous cells" "$(total_calls)" 3
expect_eq "S28/F5 raw-digests bytes unchanged (identical resume)" "$(sha256sum "$TMP/s28/out/raw-digests.json" | awk '{print $1}')" "$sha28"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert len(d["cells"])==3, d' "$TMP/s28/out/raw-digests.json" \
    && ok "S28/F5 digest entries preserved (3)" || bad "S28/F5 digest entries preserved"

# --- S29 (F6/P3): deadline bounds a SIGTERM-ignoring reporter strictly ------
fresh_scenario s29
# Reporter ignores SIGTERM and records that the stage was reached; only
# the timeout KILL backstop can stop it, and that grace is budgeted
# INSIDE the remaining time, so the run must finish by the deadline.
printf '#!/usr/bin/env python3\nimport signal, time\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\nopen("%s/reporter-started", "w").write("started")\ntime.sleep(30)\n' "$TMP/s29" > "$TMP/s29/reporter-sleep.py"
chmod +x "$TMP/s29/reporter-sleep.py"
dl29_unix=$(( $(date +%s) + 8 ))
dl29_rfc="$(date -u -d "@$dl29_unix" +%Y-%m-%dT%H:%M:%SZ)"
SEMINAR_V2_REPORT_CMD="$TMP/s29/reporter-sleep.py" bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s29/out" --archive-dir "$TMP/s29/archive" \
    --aggregation-reserve-sec 2 --min-launch-margin-sec 1 --deadline-rfc3339 "$dl29_rfc" > "$TMP/s29.log" 2>&1
rc29=$?; fin29=$(date +%s)
expect_nonzero "S29/P3 SIGTERM-ignoring reporter exit nonzero" "$rc29"
expect_not_contains "S29/P3 no complete claim past deadline" "$TMP/s29.log" "run-v2: complete"
expect_file "S29/P3 reporter stage reached (marker)" "$TMP/s29/reporter-started"
if [ "$fin29" -le "$dl29_unix" ]; then ok "S29/P3 reporter KILLed by frozen deadline (grace inside budget)"; else bad "S29/P3 reporter bounded by deadline (fin=$fin29 dl=$dl29_unix)"; cat "$TMP/s29.log"; fi

fresh_scenario s29b
printf '#!/usr/bin/env python3\nimport os, signal, sys, time\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\nargs = sys.argv[1:]\nstate = os.environ.get("MOCK_DOCKER_STATE", "")\nif args and args[0] == "ps" and state:\n    cf = os.path.join(state, "pscount")\n    n = int(open(cf).read()) if os.path.exists(cf) else 0\n    n += 1\n    open(cf, "w").write(str(n))\n    if n >= 2:\n        open(os.path.join(state, "postcheck-started"), "w").write("started")\n        time.sleep(8)\nos.execv("%s/stubbin/docker", ["docker"] + args)\n' "$TMP" > "$TMP/s29b/docker-slow"
chmod +x "$TMP/s29b/docker-slow"
dl29b_unix=$(( $(date +%s) + 10 ))
dl29b_rfc="$(date -u -d "@$dl29b_unix" +%Y-%m-%dT%H:%M:%SZ)"
SEMINAR_V2_DOCKER_CMD="$TMP/s29b/docker-slow" bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s29b/out" --archive-dir "$TMP/s29b/archive" \
    --aggregation-reserve-sec 2 --min-launch-margin-sec 1 --deadline-rfc3339 "$dl29b_rfc" > "$TMP/s29b.log" 2>&1
rc29b=$?; fin29b=$(date +%s)
expect_nonzero "S29b/P3 slow post-check exit nonzero" "$rc29b"
expect_not_contains "S29b/P3 no complete claim (post-check)" "$TMP/s29b.log" "run-v2: complete"
expect_file "S29b/P3 post-check stage reached (marker)" "$MOCK_DOCKER_STATE/postcheck-started"
if [ "$fin29b" -le "$dl29b_unix" ]; then ok "S29b/P3 post-check bounded by frozen deadline (grace inside budget)"; else bad "S29b/P3 post-check bounded by deadline (fin=$fin29b dl=$dl29b_unix)"; cat "$TMP/s29b.log"; fi

# --- S30 (F8): local cutoff resolved on the target date across DST ------------
fresh_scenario s30
now30ny="$(TZ=America/New_York date -d '2026-10-31 23:30:00' +%s)"
TZ=America/New_York SEMINAR_V2_NOW_UNIX="$now30ny" bash "$HERE/run-v2.sh" --dry-run --only-exp A --cutoff-local 07:00 \
    --out "$TMP/s30/out-ny" --archive-dir "$TMP/s30/arch-ny" > "$TMP/s30a.log" 2>&1
expect_exit "S30/F8 NY dry exit 0" 0 $?
expect_eq "S30/F8 Oct31 23:30 -> Nov1 07:00 EST exact" "$(json_field "$TMP/s30/out-ny/run-plan.json" deadline_local_rfc3339)" "2026-11-01T07:00:00-05:00"
now30yek="$(TZ=Asia/Yekaterinburg date -d '2026-12-10 23:30:00' +%s)"
TZ=Asia/Yekaterinburg SEMINAR_V2_NOW_UNIX="$now30yek" bash "$HERE/run-v2.sh" --dry-run --only-exp A --cutoff-local 07:00 \
    --out "$TMP/s30/out-yek" --archive-dir "$TMP/s30/arch-yek" > "$TMP/s30b.log" 2>&1
expect_exit "S30/F8 Yekaterinburg dry exit 0" 0 $?
expect_eq "S30/F8 Dec10 23:30 -> Dec11 07:00+05 exact" "$(json_field "$TMP/s30/out-yek/run-plan.json" deadline_local_rfc3339)" "2026-12-11T07:00:00+05:00"

# --- S31 (R1): fresh plan must not claim a nonempty existing archive --------
fresh_scenario s31
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s31/out" --archive-dir "$TMP/s31/arc" > "$TMP/s31-run1.log" 2>&1
expect_exit "S31/R1 smoke run1 exit 0" 0 $?
sha_bind31="$(sha256sum "$TMP/s31/arc/.run-v2-binding.json" | awk '{print $1}')"
sha_idx31="$(sha256sum "$TMP/s31/out/raw-digests.json" | awk '{print $1}')"
tree31="$(find "$TMP/s31/arc" -type f | sort)"
bash "$HERE/run-v2.sh" --only-exp A --repeats 1 --preset mech90 \
    --out "$TMP/s31/out2" --archive-dir "$TMP/s31/arc" > "$TMP/s31-other.log" 2>&1
expect_exit "S31/R1 fresh mech90 against smoke archive exit 2" 2 $?
expect_eq "S31/R1 archive binding unchanged" "$(sha256sum "$TMP/s31/arc/.run-v2-binding.json" | awk '{print $1}')" "$sha_bind31"
expect_eq "S31/R1 raw-digests unchanged" "$(sha256sum "$TMP/s31/out/raw-digests.json" | awk '{print $1}')" "$sha_idx31"
expect_eq "S31/R1 archive tree unchanged" "$(find "$TMP/s31/arc" -type f | sort)" "$tree31"
expect_no_file "S31/R1 no fresh out created" "$TMP/s31/out2"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s31/out" --archive-dir "$TMP/s31/arc" --resume > "$TMP/s31-next.log" 2>&1
expect_exit "S31/R1 original smoke resume exit 0" 0 $?
expect_eq "S31/R1 resume recovered nothing foreign (no new calls)" "$(total_calls)" 3
python3 - "$MOCK_STATE/calls.jsonl" <<'PY'
import json, sys
bad = [l for l in open(sys.argv[1]) if l.strip() and json.loads(l).get("preset") == "mech90"]
assert not bad, bad
PY
if [ $? -eq 0 ]; then ok "S31/R1 no foreign (mech90) measurement exists"; else bad "S31/R1 foreign measurement"; fi
mkdir -p "$TMP/s31/empty-arc"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s31/out3" --archive-dir "$TMP/s31/empty-arc" > "$TMP/s31-empty.log" 2>&1
expect_exit "S31/R1 empty supplied archive dir accepted exit 0" 0 $?

# --- S32 (R2): interrupted retry keeps archive resumable, history indexed ---
fresh_scenario s32
rel32="exp_a/fabric-raft/n4/baseline/rep-1"
export MOCK_PREFLIGHT_MATCH='fabric-raft'
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s32/out" --archive-dir "$TMP/s32/arc" > "$TMP/s32-run1.log" 2>&1
expect_exit "S32/R2 run1 (preflight) exit 0" 0 $?
unset MOCK_PREFLIGHT_MATCH
sha_warm32="$(sha256sum "$TMP/s32/arc/runs/$rel32/logs/warmup.log" | awk '{print $1}')"
export MOCK_SLEEP_MATCH='fabric-raft|rtt50' MOCK_SLEEP_SEC=2 MOCK_KILL_PARENT_MATCH='fabric-raft|rtt50'
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s32/out" --archive-dir "$TMP/s32/arc" --resume > "$TMP/s32-run2.log" 2>&1
rc32=$?
reset_controls
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s32/out" --archive-dir "$TMP/s32/arc" --resume > "$TMP/s32-run3.log" 2>&1
rc32b=$?
expect_eq "S32/R2 second cell retry interrupted (130)" "$rc32" 130
expect_exit "S32/R2 next resume after interruption exit 0" 0 $rc32b
expect_not_contains "S32/R2 no indexed-file-missing rejection" "$TMP/s32-run3.log" "indexed archive file missing"
python3 - "$TMP/s32/out/raw-digests.json" "$rel32" "$sha_warm32" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); rel, sha = sys.argv[2], sys.argv[3]
entry = next((c for c in d["cells"] if c.get("rel_dir") == rel), None)
assert entry, d
hits = [k for k, v in entry["files"].items() if k.startswith("attempts/") and k.endswith("logs/warmup.log") and v == sha]
assert hits, entry["files"]
PY
if [ $? -eq 0 ]; then ok "S32/R2 old warmup SHA indexed under historical attempts key"; else bad "S32/R2 historical digest"; fi
expect_file "S32/R2 historical warmup copy present" "$TMP/s32/arc/attempts/$rel32/attempt-1/logs/warmup.log"
expect_eq "S32/R2 recovered baseline not rerun (2 calls)" "$(count_calls 'fabric-raft|baseline|n4|rep1')" 2
expect_eq "S32/R2 interrupted rtt50 retried once more (3 calls)" "$(count_calls 'fabric-raft|rtt50|n4|rep1')" 3
expect_eq "S32/R2 kill1 completed on final resume (2 calls)" "$(count_calls 'fabric-raft|kill1|n4|rep1')" 2
expect_eq "S32/R2 rtt50 now published ok" "$(json_field "$TMP/s32/out/runs/exp_a/fabric-raft/n4/rtt50/rep-1/manifest.json" stage_status)" "ok"

# --- S33 (R3): current-only indexed evidence preserved before replacement ---
fresh_scenario s33
rel33="exp_a/fabric-raft/n4/baseline/rep-1"
export MOCK_PREFLIGHT_MATCH='fabric-raft|baseline'
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s33/out" --archive-dir "$TMP/s33/arc" > "$TMP/s33-run1.log" 2>&1
expect_exit "S33/R3 run1 (warmup preflight) exit 0" 0 $?
unset MOCK_PREFLIGHT_MATCH
sha_warm33="$(sha256sum "$TMP/s33/arc/runs/$rel33/logs/warmup.log" | awk '{print $1}')"
python3 - "$TMP/s33/out/raw-digests.json" "$rel33" "$sha_warm33" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); rel, sha = sys.argv[2], sys.argv[3]
entry = next(c for c in d["cells"] if c.get("rel_dir") == rel)
assert entry["files"].get("logs/warmup.log") == sha, entry
PY
if [ $? -eq 0 ]; then ok "S33/R3 prior diagnostic indexed in current cell"; else bad "S33/R3 prior diagnostic indexed"; fi
mv "$TMP/s33/arc/work" "$TMP/s33/not-restored"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s33/out" --archive-dir "$TMP/s33/arc" --resume > "$TMP/s33-run2.log" 2>&1
expect_exit "S33/R3 retry without prior staging exit 0" 0 $?
python3 - "$TMP/s33/out/raw-digests.json" "$rel33" "$sha_warm33" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); rel, sha = sys.argv[2], sys.argv[3]
entry = next((c for c in d["cells"] if c.get("rel_dir") == rel), None)
assert entry, d
hits = [k for k, v in entry["files"].items() if k.startswith("attempts/") and k.endswith("logs/warmup.log") and v == sha]
assert hits, entry["files"]
assert "logs/warmup.log" not in entry["files"], entry["files"]
PY
if [ $? -eq 0 ]; then ok "S33/R3 original warmup SHA indexed under attempts after replacement"; else bad "S33/R3 preserved digest"; fi
expect_no_file "S33/R3 no stale warmup in current archive cell" "$TMP/s33/arc/runs/$rel33/logs/warmup.log"
expect_eq "S33/R3 retried cell now published ok" "$(json_field "$TMP/s33/out/runs/$rel33/manifest.json" stage_status)" "ok"

# --- S34 (R4): stubborn post-check query must not survive the deadline ------
fresh_scenario s34
cat > "$TMP/s34/docker-slow" <<EOF
#!/usr/bin/env python3
import os, signal, sys, time
args = sys.argv[1:]
cf = "$TMP/s34/pscount"
pf = "$TMP/s34/query.pid"
if args and args[0] == "ps":
    n = int(open(cf).read()) if os.path.exists(cf) else 0
    n += 1
    open(cf, "w").write(str(n))
    if n >= 2:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        open(pf, "w").write(str(os.getpid()))
        time.sleep(20)
os.execv("$TMP/stubbin/docker", ["docker"] + args)
EOF
chmod +x "$TMP/s34/docker-slow"
sleep 60 &
bystander34=$!
dl34_unix=$(( $(date +%s) + 10 ))
dl34_rfc="$(date -u -d "@$dl34_unix" +%Y-%m-%dT%H:%M:%SZ)"
SEMINAR_V2_DOCKER_CMD="$TMP/s34/docker-slow" bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s34/out" --archive-dir "$TMP/s34/arc" \
    --aggregation-reserve-sec 2 --min-launch-margin-sec 1 --deadline-rfc3339 "$dl34_rfc" > "$TMP/s34.log" 2>&1
rc34=$?; fin34=$(date +%s)
if kill -0 "$bystander34" 2>/dev/null; then ok "S34/R4 unrelated bystander unaffected"; else bad "S34/R4 bystander killed"; fi
kill "$bystander34" 2>/dev/null || true
wait "$bystander34" 2>/dev/null || true
expect_nonzero "S34/R4 stubborn post-check query exit nonzero" "$rc34"
expect_not_contains "S34/R4 no complete claim (query survivor)" "$TMP/s34.log" "run-v2: complete"
expect_file "S34/R4 post-check query stage reached (pidfile)" "$TMP/s34/query.pid"
if [ "$fin34" -le "$dl34_unix" ]; then ok "S34/R4 orchestrator bounded by frozen deadline"; else bad "S34/R4 bounded by deadline (fin=$fin34 dl=$dl34_unix)"; cat "$TMP/s34.log"; fi
wait34=$(( dl34_unix - $(date +%s) + 1 ))
[ "$wait34" -gt 0 ] && sleep "$wait34"
pid34=""
[ -f "$TMP/s34/query.pid" ] && read -r pid34 < "$TMP/s34/query.pid" || true
survivor34=0
if [ -n "$pid34" ] && kill -0 "$pid34" 2>/dev/null; then
    state34="$(awk '{print $3}' "/proc/$pid34/stat" 2>/dev/null || true)"
    [ "$state34" != "Z" ] && survivor34=1
fi
if [ "$survivor34" -eq 0 ]; then ok "S34/R4 stubborn query PID dead after frozen deadline"; else bad "S34/R4 stubborn query PID $pid34 survived deadline"; kill -KILL "$pid34" 2>/dev/null || true; fi

# --- S35 (R5): TMPDIR parent of owned roots allowed, protected still blocked -
fresh_scenario s35
mkdir -p "$TMP/s35/scratch" "$TMP/s35/v1-elsewhere"
TMPDIR="$TMP/s35/scratch" bash "$HERE/run-v2.sh" --dry-run --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s35/scratch/out" --archive-dir "$TMP/s35/scratch/arc" --v1-results "$TMP/s35/v1-elsewhere" > "$TMP/s35a.log" 2>&1
expect_exit "S35/R5 TMPDIR parent of out+archive exit 0" 0 $?
expect_file "S35/R5 scratch-parent plan written" "$TMP/s35/scratch/out/run-plan.json"
mkdir -p "$TMP/s35/scratch/v1"
TMPDIR="$TMP/s35/scratch" bash "$HERE/run-v2.sh" --dry-run --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s35/out2" --archive-dir "$TMP/s35/arc2" --v1-results "$TMP/s35/scratch/v1" > "$TMP/s35b.log" 2>&1
expect_exit "S35/R5 TMPDIR ancestor of supplied v1 exit 2" 2 $?
expect_no_file "S35/R5 no plan on protected-ancestor rejection" "$TMP/s35/out2/run-plan.json"
TMPDIR="$TMP/s35/out-eq" bash "$HERE/run-v2.sh" --dry-run --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s35/out-eq" --archive-dir "$TMP/s35/arc3" --v1-results "$TMP/s35/v1-elsewhere" > "$TMP/s35c.log" 2>&1
expect_exit "S35/R5 TMPDIR equal to owned out exit 2" 2 $?
expect_no_file "S35/R5 no out created on TMPDIR==out rejection" "$TMP/s35/out-eq"

# --- S36 (R6): present index without plan SHA rejected; absent is distinct --
fresh_scenario s36
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s36/out" --archive-dir "$TMP/s36/arc" > "$TMP/s36-run1.log" 2>&1
expect_exit "S36/R6 run1 exit 0" 0 $?
python3 - "$TMP/s36/out/raw-digests.json" <<'PY'
import json, sys
p = sys.argv[1]; idx = json.load(open(p)); del idx["plan_sha256"]; json.dump(idx, open(p, "w"))
PY
sha_idx36="$(sha256sum "$TMP/s36/out/raw-digests.json" | awk '{print $1}')"
sha_bind36="$(sha256sum "$TMP/s36/arc/.run-v2-binding.json" | awk '{print $1}')"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s36/out" --archive-dir "$TMP/s36/arc" --resume > "$TMP/s36-next.log" 2>&1
expect_exit "S36/R6 resume with present index missing plan SHA exit 2" 2 $?
expect_eq "S36/R6 index bytes unchanged after rejection" "$(sha256sum "$TMP/s36/out/raw-digests.json" | awk '{print $1}')" "$sha_idx36"
expect_eq "S36/R6 binding bytes unchanged after rejection" "$(sha256sum "$TMP/s36/arc/.run-v2-binding.json" | awk '{print $1}')" "$sha_bind36"
expect_eq "S36/R6 no platform calls after rejection" "$(total_calls)" 3
rm -f "$TMP/s36/out/raw-digests.json"
bash "$HERE/run-v2.sh" --only-exp A --preset smoke --repeats 1 \
    --out "$TMP/s36/out" --archive-dir "$TMP/s36/arc" --resume > "$TMP/s36-absent.log" 2>&1
expect_exit "S36/R6 absent index is distinct (resume exit 0)" 0 $?
python3 - "$TMP/s36/out/run-plan.json" "$TMP/s36/out/raw-digests.json" <<'PY'
import json, sys
plan = json.load(open(sys.argv[1])); idx = json.load(open(sys.argv[2]))
assert idx["plan_sha256"] == plan["plan_sha256"], idx
assert len(idx["cells"]) == 3, idx
PY
if [ $? -eq 0 ]; then ok "S36/R6 regenerated index carries frozen plan SHA (3 cells)"; else bad "S36/R6 regenerated index"; fi

echo "---"
if [ "$fail_count" -ne 0 ]; then
    echo "run-v2_test: $fail_count failure(s)" >&2
    exit 1
fi
echo "run-v2_test: all checks passed"
