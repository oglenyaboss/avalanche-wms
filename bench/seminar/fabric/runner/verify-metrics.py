#!/usr/bin/env python3
"""Collector series completeness gate for bench/seminar/fabric/run.sh.

Usage: verify-metrics.py <node-metrics.csv> <trace_start_ms|0> <window_ms> [orderer_count]

All required node series (peer1..4 plus orderer1..ordererN) must be
present with at least two healthy height samples each, and (when a
trace start is known) the orderer series must span the timed window:
an orderer sample at or before trace_start+10s and at or after
trace_start+window-10s. N is the optional 4th argument, else
FABRIC_ORDERERS, else inferred as the contiguous orderer range present
in the CSV (at least 4). A prematurely dead or sparse collector fails
here instead of being masked by the common reporter.
"""
import csv
import os
import sys


def required_nodes(rows, orderer_count):
    if orderer_count is None:
        env = os.environ.get("FABRIC_ORDERERS", "")
        if env.isdigit() and int(env) > 0:
            orderer_count = int(env)
    if orderer_count is None:
        present = {r["node_id"] for r in rows if r.get("role") == "orderer"}
        n = 4
        while f"orderer{n + 1}" in present:
            n += 1
        orderer_count = n
    orderers = [f"orderer{i}" for i in range(1, orderer_count + 1)]
    return orderers + ["peer1", "peer2", "peer3", "peer4"], orderer_count


def main() -> int:
    path = sys.argv[1]
    trace_start = int(sys.argv[2]) if len(sys.argv) > 2 else 0
    window_ms = int(sys.argv[3]) if len(sys.argv) > 3 else 0
    orderer_count = None
    if len(sys.argv) > 4 and sys.argv[4] not in ("", None):
        orderer_count = int(sys.argv[4])
    rows = list(csv.DictReader(open(path)))
    assert rows, "empty node-metrics.csv"
    required, orderer_count = required_nodes(rows, orderer_count)
    for node in required:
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
    print("metrics series ok: %d/%d nodes (%d orderers), %d rows"
          % (len(required), len(required), orderer_count, len(rows)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
