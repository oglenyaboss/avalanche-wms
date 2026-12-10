#!/usr/bin/env python3
"""kill1-leader fault gate for bench/seminar/fabric/run.sh.

Usage: kill1-gate.py <fault.json> <raw-events.jsonl> <node-metrics.csv> <duration_sec>

Evidence rules (never conflates outage liveness with post-restart recovery):
- The killed node must be recorded as consensus leader before the stop.
- Its operations endpoint must be observed lost during [stop, start]
  (collector rows with health_ok != true in the outage window).
- Timed submits must overlap the outage (computed here only as an
  assertion; the authoritative overlap_tx_count is recomputed by
  cmd/runreport via --fault-out into fault-record.json, Besu pattern).
- leader_change_during_outage: a different leader reported by the
  target-channel metrics with a sample timestamp inside [stop, start].
- leader_change_observed: a different leader at any sample after stop.
- Full mode (duration >= 30s): REQUIRES leader_change_during_outage AND
  every survivor's height to advance strictly inside (stop, start]
  beyond its last pre-stop height. Progress only after restart FAILS.
- Smoke mode (duration < 30s): requires leader_change_observed (the
  change may complete after restart; it is recorded distinctly from
  outage liveness) and survivor height advance by the end of the
  collected series (recovery progress, not outage liveness).

On success, annotates fault.json with leader_change_during_outage and
leader_change_observed (extra fields; the shared FaultRecord ignores
unknown keys) and exits 0. Any failed assertion exits 1.
"""
import csv
import json
import os
import sys


def main() -> int:
    fault_path, raw_path, metrics_path = sys.argv[1], sys.argv[2], sys.argv[3]
    duration_sec = float(sys.argv[4]) if len(sys.argv) > 4 else 6.0
    orderer_count_arg = sys.argv[5] if len(sys.argv) > 5 else ""
    fault = json.load(open(fault_path))
    stop = fault.get("actual_stop_ts_ms")
    start = fault.get("actual_start_ts_ms")
    resync = fault.get("resync_ts_ms")
    assert fault.get("target_role") == "orderer-leader", "target_role=%r" % fault.get("target_role")
    target = fault.get("target_node") or ""
    assert target.startswith("orderer"), "target_node=%r" % target
    assert stop is not None and start is not None and resync is not None, "fault stop/start/resync missing"
    assert resync >= start, "resync before start"

    try:
        raw = [json.loads(l) for l in open(raw_path) if l.strip()]
    except FileNotFoundError:
        raw = []
    overlap = sum(1 for ev in raw if stop <= int(ev.get("submit_ts_ms") or 0) <= start)
    assert overlap > 0, "no timed submits inside outage window"

    rows = list(csv.DictReader(open(metrics_path)))
    assert rows, "no node-metrics rows"

    def samples(node):
        return [(int(r["ts_ms"]), r) for r in rows
                if r["node_id"] == node and r["role"] == "orderer"]

    # Killed node was the recorded leader before the stop.
    leaders_before = {r["leader_id"] for r in rows if r["leader_id"] and int(r["ts_ms"]) <= stop}
    assert target in leaders_before, \
        "killed leader %s not recorded as leader before stop (seen=%s)" % (target, sorted(leaders_before))

    # Endpoints lost during the outage: at least one unhealthy target row.
    target_rows = samples(target)
    lost_in_outage = any(ts > stop and ts <= start and r["health_ok"] != "true"
                         for ts, r in target_rows)
    assert lost_in_outage, "killed node endpoint never observed lost during outage"

    def leader_set(lo, hi):
        return {r["leader_id"] for r in rows
                if r["leader_id"] and lo < int(r["ts_ms"]) <= hi}

    leaders_during = leader_set(stop, start)
    leaders_after = {r["leader_id"] for r in rows
                     if r["leader_id"] and int(r["ts_ms"]) > stop}
    change_during = any(l != target for l in leaders_during)
    change_observed = any(l != target for l in leaders_after)

    max_ts = max(int(r["ts_ms"]) for r in rows)
    present_orderers = sorted({r["node_id"] for r in rows if r.get("role") == "orderer"})
    if orderer_count_arg:
        survivors = [f"orderer{i}" for i in range(1, int(orderer_count_arg) + 1)]
    elif os.environ.get("FABRIC_ORDERERS", "").isdigit():
        survivors = [f"orderer{i}" for i in range(1, int(os.environ["FABRIC_ORDERERS"]) + 1)]
    else:
        survivors = present_orderers
    assert len(survivors) >= 4, "need at least 4 orderers in metrics, got %s" % survivors
    for node in survivors:
        if node == target:
            continue
        hs = [(ts, int(r["height"])) for ts, r in samples(node) if r["height"] not in ("", None)]
        assert hs, node + ": no height samples"
        before = [h for ts, h in hs if ts <= stop]
        assert before, node + ": no pre-stop height sample"
        base = before[-1]
        if duration_sec >= 30:
            inside = [h for ts, h in hs if stop < ts <= start]
            assert inside and max(inside) > base, (
                "%s did not advance DURING outage (before=%s inside_max=%s); "
                "post-restart progress is not outage liveness" % (node, base, max(inside) if inside else None))
        else:
            end_h = [h for ts, h in hs if ts <= max_ts]
            assert end_h and max(end_h) > base, \
                "%s did not advance after outage (before=%s end_max=%s)" % (node, base, max(end_h) if end_h else None)

    if duration_sec >= 30:
        assert change_during, (
            "full kill1: no different leader during outage (seen=%s); "
            "leader_change_observed=%s is post-restart recovery, not outage failover"
            % (sorted(leaders_during), change_observed))
    else:
        assert change_observed, "no leader change recorded after kill (seen=%s)" % sorted(leaders_after)

    fault["leader_change_during_outage"] = bool(change_during)
    fault["leader_change_observed"] = bool(change_observed)
    json.dump(fault, open(fault_path, "w"), indent=2)
    print("kill1 gate ok: overlap=%d target=%s leader_change_during_outage=%s "
          "leader_change_observed=%s duration=%.0fs"
          % (overlap, target, change_during, change_observed, duration_sec))
    return 0


if __name__ == "__main__":
    sys.exit(main())
