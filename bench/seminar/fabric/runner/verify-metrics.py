#!/usr/bin/env python3
"""Collector series completeness gate for bench/seminar/fabric/run.sh.

Usage: verify-metrics.py <node-metrics.csv> <trace_start_ms|0> <window_ms>

All eight required node series (orderer1..4, peer1..4) must be present
with at least two healthy height samples each, and (when a trace start
is known) the orderer series must span the timed window: an orderer
sample at or before trace_start+10s and at or after
trace_start+window-10s. A prematurely dead or sparse collector fails
here instead of being masked by the common reporter.
"""
import csv
import sys

REQUIRED = ["orderer1", "orderer2", "orderer3", "orderer4",
            "peer1", "peer2", "peer3", "peer4"]


def main() -> int:
    path = sys.argv[1]
    trace_start = int(sys.argv[2]) if len(sys.argv) > 2 else 0
    window_ms = int(sys.argv[3]) if len(sys.argv) > 3 else 0
    rows = list(csv.DictReader(open(path)))
    assert rows, "empty node-metrics.csv"
    for node in REQUIRED:
        healthy = [r for r in rows if r["node_id"] == node
                   and r["health_ok"] == "true" and r["height"] not in ("", None)]
        assert len(healthy) >= 2, \
            "%s: only %d healthy height samples (need >=2); collector series incomplete" % (node, len(healthy))
    if trace_start > 0 and window_ms > 0:
        orderer_ts = [int(r["ts_ms"]) for r in rows
                      if r["role"] == "orderer" and r["height"] not in ("", None)]
        assert orderer_ts, "no orderer height samples"
        assert min(orderer_ts) <= trace_start + 10000, \
            "orderer series starts after timed window start (min=%d trace_start=%d)" % (min(orderer_ts), trace_start)
        assert max(orderer_ts) >= trace_start + window_ms - 10000, \
            "orderer series ends before timed window end (max=%d trace_start+window=%d)" % (max(orderer_ts), trace_start + window_ms)
    print("metrics series ok: 8/8 nodes, %d rows" % len(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
