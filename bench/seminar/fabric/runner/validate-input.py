#!/usr/bin/env python3
"""Frozen-preset input validation for bench/seminar/fabric/run.sh.

Usage: validate-input.py <trace_dir> <preset> <out_json>

Counts, schedule cadence and window come from the PRESET, never from the
input: the timed offsets must be exactly the canonical open-loop grid
[0, step, 2*step, ...] with step = duration/count (smoke 80x250ms/20s,
full 720x250ms/180s) in seq order. A zero-duration burst (all offsets 0)
is rejected even though its byte hash is self-consistent. Digests are
computed from the actual file bytes; stale sidecars must agree.
"""
import hashlib
import json
import os
import sys


def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def load_jsonl(path):
    rows = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line:
                rows.append(json.loads(line))
    return rows


def main() -> int:
    trace_dir, preset, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
    spec = {"smoke": (80, 120, 20000, 5000), "full": (720, 1080, 180000, 60000),
            "mech90": (360, 540, 90000, 30000)}[preset]
    exp_timed, exp_warmup, dur_ms, gap_ms = spec
    assert dur_ms % exp_timed == 0, "preset cadence must divide evenly"
    step = dur_ms // exp_timed
    for name in ("bootstrap.json", "probes.json"):
        assert os.path.isfile(os.path.join(trace_dir, name)), "missing " + name
    trace_path = os.path.join(trace_dir, "trace.jsonl")
    warmup_path = os.path.join(trace_dir, "warmup.jsonl")
    timed = load_jsonl(trace_path)
    warmup = load_jsonl(warmup_path)
    assert len(timed) == exp_timed, "timed count %d != preset %s expected %d" % (len(timed), preset, exp_timed)
    assert len(warmup) == exp_warmup, "warmup count %d != preset %s expected %d" % (len(warmup), preset, exp_warmup)
    assert all(r.get("phase") == "timed" for r in timed), "trace.jsonl phase must be timed"
    assert all(r.get("phase") == "warmup" for r in warmup), "warmup.jsonl phase must be warmup"
    assert all(0 <= int(r["scheduled_offset_ms"]) < dur_ms for r in timed), "timed offsets outside [0,duration)"
    # Canonical cadence (F19): exact open-loop grid in seq order.
    timed_by_seq = sorted(timed, key=lambda r: int(r["seq"]))
    offsets = [int(r["scheduled_offset_ms"]) for r in timed_by_seq]
    expected = [i * step for i in range(exp_timed)]
    assert offsets == expected, (
        "timed offsets are not the frozen preset cadence (step=%dms): "
        "first=%s last=%s distinct=%d" % (step, offsets[:3], offsets[-3:], len(set(offsets))))
    assert all(int(r["scheduled_offset_ms"]) < 0 for r in warmup), "warmup offsets must be negative"
    assert max(int(r["scheduled_offset_ms"]) for r in warmup) <= -gap_ms, "last warmup step must be <= -gap"
    trace_sha = sha(trace_path)
    warmup_sha = sha(warmup_path)
    for sidecar, actual, fname in (("trace.sha256", trace_sha, "trace.jsonl"), ("warmup.sha256", warmup_sha, "warmup.jsonl")):
        sp = os.path.join(trace_dir, sidecar)
        if os.path.isfile(sp):
            claimed = open(sp).read().split()[0]
            assert claimed == actual, "%s sidecar digest mismatch (sidecar=%s actual=%s)" % (fname, claimed, actual)
    json.dump({"trace_sha256": trace_sha, "warmup_sha256": warmup_sha,
               "timed_count": len(timed), "warmup_count": len(warmup), "preset": preset},
              open(out_path, "w"), indent=2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
