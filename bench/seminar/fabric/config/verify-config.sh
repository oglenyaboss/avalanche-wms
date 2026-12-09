#!/usr/bin/env bash
# verify-config.sh <work_dir>
# Generates crypto material + both genesis blocks with the Fabric 3.1.5
# tools (cryptogen/configtxgen/configtxlator from PATH, e.g. inside the
# tools image) and programmatically checks the decoded protobuf JSON:
#  - channel capabilities contain V3_0 (empty protobuf message {})
#  - no global OrdererAddresses under V3_0; OrdererOrg carries Endpoints
#  - WarehouseRaft: type etcdraft, 4 consenters, no BFT Orderers mapping
#  - WarehouseSmartBFT: type BFT, 4 consenter_mapping entries, explicit
#    SmartBFT options in ConsensusType.metadata.options-equivalent fields
# Exit 0 = PASS for both profiles. A failure here is a config bug, never an
# infrastructure "unavailable" signal.
set -u

WORK_DIR="${1:-}"
if [ -z "$WORK_DIR" ]; then
    echo "usage: verify-config.sh <work_dir>" >&2
    exit 2
fi
CONFIG_DIR="$(cd "$(dirname "$0")" && pwd)"
for b in cryptogen configtxgen configtxlator; do
    command -v "$b" >/dev/null 2>&1 || { echo "verify-config: $b not in PATH" >&2; exit 1; }
done
command -v python3 >/dev/null 2>&1 || { echo "verify-config: python3 required" >&2; exit 1; }

mkdir -p "$WORK_DIR"
cp "$CONFIG_DIR/configtx.yaml" "$CONFIG_DIR/crypto-config.yaml" "$WORK_DIR/"
export FABRIC_CFG_PATH="$WORK_DIR"

cd "$WORK_DIR" || exit 1
rm -rf crypto-config raft.block bft.block raft.json bft.json
cryptogen generate --config=crypto-config.yaml --output=crypto-config >/dev/null || {
    echo "verify-config: cryptogen failed" >&2; exit 1; }
configtxgen -profile WarehouseRaft -channelID warehouse -outputBlock raft.block >/dev/null 2>&1 || {
    echo "verify-config: configtxgen WarehouseRaft failed" >&2; exit 1; }
configtxgen -profile WarehouseSmartBFT -channelID warehouse -outputBlock bft.block >/dev/null 2>&1 || {
    echo "verify-config: configtxgen WarehouseSmartBFT failed" >&2; exit 1; }
configtxlator proto_decode --input raft.block --type common.Block > raft.json || exit 1
configtxlator proto_decode --input bft.block --type common.Block > bft.json || exit 1

python3 - raft.json bft.json <<'PYEOF'
import json, sys

def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)

def channel_group(path):
    d = json.load(open(path))
    cfg = d["data"]["data"][0]["payload"]["data"]["config"]
    return cfg["channel_group"]

def check_common(name, cg):
    caps = cg.get("values", {}).get("Capabilities", {}).get("value", {}).get("capabilities", {})
    if "V3_0" not in caps:
        fail(f"{name}: V3_0 capability missing (got {caps!r})")
    orderer = cg.get("groups", {}).get("Orderer", {})
    ovals = orderer.get("values", {})
    if "OrdererAddresses" in ovals:
        fail(f"{name}: global OrdererAddresses present (forbidden under V3_0)")
    orgs = orderer.get("groups", {})
    if "OrdererOrg" not in orgs:
        fail(f"{name}: OrdererOrg missing from orderer group")
    eps = orgs["OrdererOrg"].get("values", {}).get("Endpoints", {}).get("value", {}).get("addresses", [])
    if len(eps) != 4:
        fail(f"{name}: OrdererOrg Endpoints want 4 addresses got {eps!r}")
    app = cg.get("groups", {}).get("Application", {}).get("groups", {})
    for n in (1, 2, 3, 4):
        org = f"Org{n}"
        if org not in app:
            fail(f"{name}: {org} missing from application group")
        vals = app[org].get("values", {})
        if "MSP" not in vals:
            fail(f"{name}: {org} MSP missing")
        anchors = vals.get("AnchorPeers", {}).get("value", {}).get("anchor_peers", [])
        if len(anchors) != 1 or anchors[0].get("host") != f"peer0.org{n}.example.com":
            fail(f"{name}: {org} AnchorPeers unexpected {anchors!r}")
    return ovals.get("ConsensusType", {}).get("value", {})

raft = channel_group(sys.argv[1])
ct = check_common("raft", raft)
if ct.get("type") != "etcdraft":
    fail(f"raft: ConsensusType.type want etcdraft got {ct.get('type')!r}")
consenters = ct.get("metadata", {}).get("consenters", [])
hosts = sorted(c.get("host") for c in consenters)
want = [f"orderer{i}.example.com" for i in (1, 2, 3, 4)]
if hosts != want:
    fail(f"raft: consenters want {want} got {hosts!r}")
if "Orderers" in raft["groups"]["Orderer"].get("values", {}):
    fail("raft: BFT Orderers mapping must be absent")
print("PASS raft: V3_0, etcdraft, 4 consenters, OrdererEndpoints, no global Addresses")

bft = channel_group(sys.argv[2])
ct = check_common("smartbft", bft)
if ct.get("type") != "BFT":
    fail(f"smartbft: ConsensusType.type want BFT got {ct.get('type')!r}")
mapping = bft["groups"]["Orderer"].get("values", {}).get("Orderers", {}).get("value", {}).get("consenter_mapping", [])
if len(mapping) != 4:
    fail(f"smartbft: consenter_mapping want 4 got {len(mapping)}")
for i, entry in enumerate(mapping, start=1):
    if entry.get("id") != i or entry.get("host") != f"orderer{i}.example.com" or entry.get("port") != 7050 or entry.get("msp_id") != "OrdererMSP":
        fail(f"smartbft: consenter_mapping[{i}] unexpected {entry!r}")
    for field in ("identity", "client_tls_cert", "server_tls_cert"):
        if not entry.get(field):
            fail(f"smartbft: consenter_mapping[{i}] missing {field}")
opts = ct.get("metadata", {})
want_opts = {
    "request_batch_max_count": "500",
    "request_batch_max_bytes": "10485760",
    "request_batch_max_interval": "200ms",
    "leader_heartbeat_timeout": "1m0s",
    "view_change_timeout": "20s",
}
for k, v in want_opts.items():
    if opts.get(k) != v:
        fail(f"smartbft: SmartBFT option {k} want {v!r} got {opts.get(k)!r}")
print("PASS smartbft: V3_0, BFT, 4 consenter_mapping, explicit SmartBFT options, OrdererEndpoints, no global Addresses")
PYEOF
