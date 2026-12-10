#!/usr/bin/env python3
"""kill2 resync probe for avalanche/run.sh (see scripts/netem.sh kill2-cycle).

Invoked via KILL2_RESYNC_PROBE_CMD with env from the shared helper:
  KILL2_PROBE_PHASE=before_stop|resync
  KILL2_TARGET_CONTAINER_ID / KILL2_PEER_CONTAINER_ID (full Docker IDs,
  preferred) or KILL2_TARGET_CONTAINER / KILL2_PEER_CONTAINER (names)
  KILL2_HEIGHT_AT_STOP (resync only)
argv[1] is the blockchain ID (falls back to KILL2_CHAIN_ID).

before_stop: re-resolve the target's published port by container ID,
print exactly one nonnegative decimal height, exit 0 (helper refuses
to kill when this fails).
resync: print the target height and exit 0 only when it strictly
increased past KILL2_HEIGHT_AT_STOP and caught up to the peer within
one block; otherwise exit 1 with nothing on stdout.
"""
import json
import os
import subprocess
import sys
import urllib.request

bid = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("KILL2_CHAIN_ID", "")
phase = os.environ.get("KILL2_PROBE_PHASE", "")
target_ref = (os.environ.get("KILL2_TARGET_CONTAINER_ID") or os.environ.get("TARGET_CONTAINER_ID")
              or os.environ.get("KILL2_TARGET_CONTAINER") or os.environ.get("TARGET_CONTAINER") or "")
peer_ref = (os.environ.get("KILL2_PEER_CONTAINER_ID") or os.environ.get("PEER_CONTAINER_ID")
            or os.environ.get("KILL2_PEER_CONTAINER") or os.environ.get("PEER_CONTAINER") or "")


def port_for(ref):
    if not ref:
        return None
    try:
        out = subprocess.run(["docker", "port", ref, "9650"], capture_output=True,
                             text=True, timeout=5).stdout.strip().splitlines()
    except Exception:
        return None
    if not out:
        return None
    p = out[0].rsplit(":", 1)[-1].strip()
    return p if p.isdigit() else None


def height_for(ref):
    p = port_for(ref)
    if not p or not bid:
        return None
    url = "http://127.0.0.1:" + p + "/ext/bc/" + bid + "/rpc"
    req = urllib.request.Request(
        url,
        data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eth_blockNumber", "params": []}).encode(),
        headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=3) as r:
            res = json.loads(r.read()).get("result")
    except Exception:
        return None
    if not isinstance(res, str) or not res.startswith("0x"):
        return None
    try:
        return int(res, 16)
    except Exception:
        return None


if phase == "before_stop":
    h = height_for(target_ref)
    if h is None or h < 0:
        sys.exit(1)
    print(h)
    sys.exit(0)
elif phase == "resync":
    raw_stop = os.environ.get("KILL2_HEIGHT_AT_STOP") or os.environ.get("HEIGHT_AT_STOP") or ""
    try:
        at_stop = int(raw_stop)
    except Exception:
        sys.exit(1)
    try:
        tol = int(os.environ.get("KILL2_CATCHUP_BLOCK_TOLERANCE", "1"))
    except Exception:
        tol = 1
    ht = height_for(target_ref)
    hp = height_for(peer_ref)
    if ht is None or hp is None:
        sys.exit(1)
    if ht > at_stop and ht >= hp - tol:
        print(ht)
        sys.exit(0)
    sys.exit(1)
else:
    sys.exit(1)
