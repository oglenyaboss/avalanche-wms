#!/usr/bin/env python3
"""kill2 quorum-loss fault gate for bench/seminar/fabric/run.sh.

Usage: kill2-gate.py <fault.json> <raw-events.jsonl> <node-metrics.csv>
                     <duration_sec> [run-summary.json]

Evidence rules (Wave 0 / #138 D5):
- fault_type kill2 with exactly 2 distinct target_nodes (orderer1..4
  on the 4-orderer topology), restarted_nodes = [follower],
  kept_down_nodes = [leader]; the pair partitions the targets.
- kept_down_confirmed true and no target_errors.
- The kept-down node is the recorded consensus leader before the stop.
- Positive ACTUAL submit overlap: raw events with submit_ts_ms inside
  [actual_stop, actual_start] (schedule alone is not evidence).
- Both targets observed unhealthy during the outage; the kept-down
  node has no healthy height sample after the stop.
- Resync: the restarted node's height after resync exceeds its last
  pre-stop height and reaches within 1 block of a survivor's height.
- Post-recovery progress computed here (anchor = submit_ts_ms, else
  observe_ts_ms, >= resync_ts_ms) must be > 0; when a run-summary is
  supplied (or sits beside fault.json), its post_recovery_applied must
  equal window_breakdown["post"].applied and that value must be > 0.
- Only timeout/error are outage losses: rejected/invalid_mvcc events
  observed inside [stop, start] fail the gate (never relabelled).

On success exits 0; any failed assertion exits 1.
"""
import csv
import json
import os
import sys


def main() -> int:
    fault_path, raw_path, metrics_path = sys.argv[1], sys.argv[2], sys.argv[3]
    summary_path = sys.argv[5] if len(sys.argv) > 5 else ""
    fault = json.load(open(fault_path))
    assert fault.get("fault_type") == "kill2", "fault_type=%r" % fault.get("fault_type")
    targets = fault.get("target_nodes") or []
    assert len(targets) == 2 and targets[0] != targets[1], "target_nodes=%r" % targets
    for t in targets:
        assert t.startswith("orderer") and t[len("orderer"):].isdigit() and 1 <= int(t[len("orderer"):]) <= 4, \
            "target_node %r not an orderer1..4 id" % t
    restarted = fault.get("restarted_nodes") or []
    kept_down = fault.get("kept_down_nodes") or []
    assert len(restarted) == 1, "restarted_nodes=%r" % restarted
    assert len(kept_down) == 1, "kept_down_nodes=%r" % kept_down
    assert set(restarted + kept_down) == set(targets), \
        "restarted/kept_down do not partition targets: %r %r vs %r" % (restarted, kept_down, targets)
    assert fault.get("kept_down_confirmed") is True, "kept_down_confirmed=%r" % fault.get("kept_down_confirmed")
    assert not (fault.get("target_errors") or {}), "target_errors=%r" % fault.get("target_errors")

    follower, leader = restarted[0], kept_down[0]
    stop = fault.get("actual_stop_ts_ms")
    start = fault.get("actual_start_ts_ms")
    loss = fault.get("observed_loss_ts_ms")
    resync = fault.get("resync_ts_ms")
    for name, v in (("actual_stop_ts_ms", stop), ("observed_loss_ts_ms", loss),
                    ("actual_start_ts_ms", start), ("resync_ts_ms", resync)):
        assert v is not None, "%s missing" % name
    assert stop <= loss <= start <= resync, "fault timestamps out of order: %r" % ((stop, loss, start, resync),)
    assert start > stop, "fault overlap window must be positive"

    try:
        raw = [json.loads(l) for l in open(raw_path) if l.strip()]
    except FileNotFoundError:
        raw = []
    overlap = sum(1 for ev in raw if 0 < (int(ev.get("submit_ts_ms") or 0)) and stop <= int(ev.get("submit_ts_ms") or 0) <= start)
    assert overlap > 0, "no ACTUAL timed submits inside outage window [stop,start]"

    for ev in raw:
        obs = int(ev.get("observe_ts_ms") or 0)
        if stop <= obs <= start and ev.get("status") in ("rejected", "invalid_mvcc"):
            raise AssertionError(
                "outage event %s has disallowed status %r (only timeout/error are outage losses)"
                % (ev.get("action_id"), ev.get("status")))

    rows = list(csv.DictReader(open(metrics_path)))
    assert rows, "no node-metrics rows"

    def samples(node):
        return [(int(r["ts_ms"]), r) for r in rows
                if r["node_id"] == node and r["role"] == "orderer"]

    leaders_before = {r["leader_id"] for r in rows if r["leader_id"] and int(r["ts_ms"]) <= stop}
    assert leader in leaders_before, \
        "kept-down leader %s not recorded as leader before stop (seen=%s)" % (leader, sorted(leaders_before))

    for t in targets:
        lost = any(stop < ts <= start and r["health_ok"] != "true" for ts, r in samples(t))
        assert lost, "target %s endpoint never observed lost during outage" % t

    kept_after = [r for ts, r in samples(leader) if ts > stop and r["health_ok"] == "true" and r["height"] not in ("", None)]
    assert not kept_after, "kept-down leader %s has healthy samples after stop" % leader

    def heights(node):
        return [(ts, int(r["height"])) for ts, r in samples(node) if r["height"] not in ("", None)]

    fol = heights(follower)
    pre = [h for ts, h in fol if ts <= stop]
    assert pre, "%s: no pre-stop height sample" % follower
    post_resync = [h for ts, h in fol if ts >= resync]
    assert post_resync and max(post_resync) > pre[-1], \
        "%s did not advance past pre-stop height %s after resync (post=%s)" % (follower, pre[-1], post_resync)

    survivors = [n for n in ("orderer1", "orderer2", "orderer3", "orderer4") if n not in targets]
    survivor_heads = []
    for n in survivors:
        hs = heights(n)
        assert hs, n + ": no height samples"
        near = [h for ts, h in hs if ts >= resync]
        if near:
            survivor_heads.append(max(near))
    if survivor_heads:
        assert max(post_resync) >= max(survivor_heads) - 1, \
            "%s height %s lags survivor head %s by more than 1 after resync" % (follower, max(post_resync), max(survivor_heads))

    def anchor(ev):
        return int(ev.get("submit_ts_ms") or 0) or int(ev.get("observe_ts_ms") or 0)

    post_applied = sum(1 for ev in raw if ev.get("status") == "applied" and anchor(ev) >= resync)
    assert post_applied > 0, "no applied events at/after resync (post-recovery progress missing)"

    if not summary_path:
        candidate = os.path.join(os.path.dirname(os.path.abspath(fault_path)), "run-summary.json")
        if os.path.isfile(candidate):
            summary_path = candidate
    if summary_path and os.path.isfile(summary_path):
        summary = json.load(open(summary_path))
        window_post = (summary.get("window_breakdown") or {}).get("post") or {}
        assert summary.get("post_recovery_applied") == window_post.get("applied"), \
            "post_recovery_applied=%r != window_breakdown.post.applied=%r" % (
                summary.get("post_recovery_applied"), window_post.get("applied"))
        assert (window_post.get("applied") or 0) > 0, "run-summary post.applied must be > 0"

    print("kill2 gate ok: overlap=%d follower=%s leader=%s post_applied=%d"
          % (overlap, follower, leader, post_applied))
    return 0


if __name__ == "__main__":
    sys.exit(main())
