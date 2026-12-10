#!/usr/bin/env bash
# verify-config.sh <work_dir>
#   Generates crypto material + both genesis blocks with the Fabric 3.1.5
#   tools (cryptogen/configtxgen/configtxlator from PATH, e.g. inside the
#   tools image) from the TRACKED configs and programmatically checks the
#   decoded protobuf JSON (4 orderers, BatchTimeout 2s).
# verify-config.sh --genesis <runtime_genesis.block|.json>
#                  [--orderers 4|7] [--batch-timeout <dur>]
#                  [--profile raft|smartbft]
#   Decodes and checks a DEPLOYED runtime genesis block (configtxlator
#   from PATH for .block; .json is used as already-decoded common.Block
#   JSON): exact consenter count, sequential BFT IDs 1..N, MSP/TLS
#   identities, BatchTimeout, unchanged SmartBFT
#   request_batch_max_interval 200ms, 4 application orgs.
# Checks (both modes):
#  - channel capabilities contain V3_0 (empty protobuf message {})
#  - no global OrdererAddresses under V3_0; each ordering org carries
#    its own Endpoints
#  - WarehouseRaft: type etcdraft, N consenters, no BFT Orderers mapping
#  - WarehouseSmartBFT: type BFT, N consenter_mapping entries with IDs
#    1..N, explicit SmartBFT options
# Exit 0 = PASS. A failure here is a config bug, never infrastructure.
set -u

# --- genesis mode ---------------------------------------------------------------
if [ "${1:-}" = "--genesis" ]; then
    GENESIS=""; ORDERERS_V="4"; BATCH_V="2s"; PROFILE_V=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --genesis) [ "$#" -ge 2 ] || { echo "verify-config: --genesis requires a value" >&2; exit 2; }; GENESIS="$2"; shift 2 ;;
            --genesis=*) GENESIS="${1#--genesis=}"; shift ;;
            --orderers) [ "$#" -ge 2 ] || { echo "verify-config: --orderers requires a value" >&2; exit 2; }; ORDERERS_V="$2"; shift 2 ;;
            --orderers=*) ORDERERS_V="${1#--orderers=}"; shift ;;
            --batch-timeout) [ "$#" -ge 2 ] || { echo "verify-config: --batch-timeout requires a value" >&2; exit 2; }; BATCH_V="$2"; shift 2 ;;
            --batch-timeout=*) BATCH_V="${1#--batch-timeout=}"; shift ;;
            --profile) [ "$#" -ge 2 ] || { echo "verify-config: --profile requires a value" >&2; exit 2; }; PROFILE_V="$2"; shift 2 ;;
            --profile=*) PROFILE_V="${1#--profile=}"; shift ;;
            *) echo "verify-config: unknown argument $1" >&2; exit 2 ;;
        esac
    done
    [ -n "$GENESIS" ] && [ -f "$GENESIS" ] || { echo "verify-config: genesis block not found: ${GENESIS:-}" >&2; exit 2; }
    case "$ORDERERS_V" in 4|7) ;; *) echo "verify-config: --orderers must be 4|7, got $ORDERERS_V" >&2; exit 2 ;; esac
    if ! printf '%s' "$BATCH_V" | grep -Eq '^[1-9][0-9]*(ms|s)$'; then
        echo "verify-config: --batch-timeout must match ^[1-9][0-9]*(ms|s)$, got $BATCH_V" >&2; exit 2
    fi
    command -v python3 >/dev/null 2>&1 || { echo "verify-config: python3 required" >&2; exit 1; }
    TMPJSON=""
    case "$GENESIS" in
        *.json)
            DECODED="$GENESIS" ;;
        *)
            command -v configtxlator >/dev/null 2>&1 || { echo "verify-config: configtxlator not in PATH" >&2; exit 1; }
            TMPJSON="$(mktemp "${TMPDIR:-/tmp}/verify-genesis.XXXXXX.json")"
            trap 'rm -f "$TMPJSON"' EXIT
            configtxlator proto_decode --input "$GENESIS" --type common.Block >"$TMPJSON" || exit 1
            DECODED="$TMPJSON" ;;
    esac
    python3 - "$DECODED" "$ORDERERS_V" "$BATCH_V" "$PROFILE_V" <<'PYEOF'
import json, sys

def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)

path, want_n, want_batch, want_profile = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]

def channel_group(p):
    d = json.load(open(p))
    return d["data"]["data"][0]["payload"]["data"]["config"]["channel_group"]

_DUR_UNITS = {"ns": 1, "us": 10**3, "\u00b5s": 10**3, "\u03bcs": 10**3, "ms": 10**6, "s": 10**9, "m": 60 * 10**9, "h": 3600 * 10**9}

def duration_ns(v):
    # Real configtxlator shape for BatchTimeout.value: {"timeout": "200ms"}.
    if isinstance(v, dict):
        if "timeout" in v:
            return duration_ns(v["timeout"])
        fail(f"unparseable duration object {v!r} (want timeout key)")
    if isinstance(v, (int, float)):
        return int(v)
    s = str(v).strip()
    if s == "0":
        return 0
    total = 0
    pos = 0
    import re as _re
    for m in _re.finditer(r"([0-9]+(?:\.[0-9]*)?)(ns|us|\u00b5s|\u03bcs|ms|s|m|h)", s):
        if m.start() != pos:
            fail(f"unparseable duration {v!r}")
        total += int(round(float(m.group(1)) * _DUR_UNITS[m.group(2)]))
        pos = m.end()
    if pos != len(s) or pos == 0:
        fail(f"unparseable duration {v!r}")
    return total

def check_common(name, cg):
    caps = cg.get("values", {}).get("Capabilities", {}).get("value", {}).get("capabilities", {})
    if caps.get("V3_0") != {}:
        fail(f"{name}: V3_0 capability must be present as empty message {{}} (got {caps.get('V3_0')!r} in {caps!r})")
    if "OrdererAddresses" in cg.get("values", {}):
        fail(f"{name}: global OrdererAddresses present in channel_group.values (forbidden under V3_0)")
    orderer = cg.get("groups", {}).get("Orderer", {})
    ovals = orderer.get("values", {})
    if "OrdererAddresses" in ovals:
        fail(f"{name}: global OrdererAddresses present in orderer group values (forbidden under V3_0)")
    bt = ovals.get("BatchTimeout", {}).get("value") if isinstance(ovals.get("BatchTimeout"), dict) else None
    if bt is None:
        fail(f"{name}: BatchTimeout missing from Orderer group values (have {sorted(ovals)})")
    bt_timeout = bt.get("timeout") if isinstance(bt, dict) else bt
    if bt_timeout is None:
        fail(f"{name}: BatchTimeout value want timeout field, got {bt!r}")
    if duration_ns(bt_timeout) != duration_ns(want_batch):
        fail(f"{name}: BatchTimeout want {want_batch!r} got {bt!r}")
    orgs = orderer.get("groups", {})
    want_ordering = {f"Org{n}Orderer" for n in range(1, want_n + 1)}
    if set(orgs) != want_ordering:
        fail(f"{name}: ordering group orgs want {sorted(want_ordering)} got {sorted(orgs)}")
    for n in range(1, want_n + 1):
        org = f"Org{n}Orderer"
        vals = orgs[org].get("values", {})
        if "MSP" not in vals:
            fail(f"{name}: {org} MSP missing")
        msp_name = vals.get("MSP", {}).get("value", {}).get("config", {}).get("name")
        if msp_name != f"Org{n}OrdererMSP":
            fail(f"{name}: {org} MSP name want Org{n}OrdererMSP got {msp_name!r}")
        eps = vals.get("Endpoints", {}).get("value", {}).get("addresses", [])
        if eps != [f"orderer{n}.org{n}.example.com:7050"]:
            fail(f"{name}: {org} Endpoints want own orderer endpoint got {eps!r}")
    app = cg.get("groups", {}).get("Application", {}).get("groups", {})
    if set(app) != {f"Org{n}" for n in (1, 2, 3, 4)}:
        fail(f"{name}: application orgs want Org1..Org4 got {sorted(app)}")
    for n in (1, 2, 3, 4):
        org = f"Org{n}"
        vals = app[org].get("values", {})
        if "MSP" not in vals:
            fail(f"{name}: {org} MSP missing")
        anchors = vals.get("AnchorPeers", {}).get("value", {}).get("anchor_peers", [])
        if len(anchors) != 1 or anchors[0].get("host") != f"peer0.org{n}.example.com":
            fail(f"{name}: {org} AnchorPeers unexpected {anchors!r}")
    return ovals.get("ConsensusType", {}).get("value", {})

def check_raft(name, cg, ct):
    if ct.get("type") != "etcdraft":
        fail(f"{name}: ConsensusType.type want etcdraft got {ct.get('type')!r}")
    consenters = ct.get("metadata", {}).get("consenters", [])
    if len(consenters) != want_n:
        fail(f"{name}: consenters want {want_n} got {len(consenters)}")
    hosts = sorted(c.get("host") for c in consenters)
    want = [f"orderer{i}.org{i}.example.com" for i in range(1, want_n + 1)]
    if hosts != want:
        fail(f"{name}: consenters want {want} got {hosts!r}")
    for c in consenters:
        if c.get("port") != 7050:
            fail(f"{name}: consenter {c.get('host')} port want 7050 got {c!r}")
        for f in ("client_tls_cert", "server_tls_cert"):
            if not c.get(f):
                fail(f"{name}: consenter {c.get('host')} missing {f}")
    # Each orderer must present its OWN TLS signer per field: the same
    # nonempty bytes repeated on a different orderer is one identity
    # certifying every consenter. Equality within one node (client ==
    # server, the deployed shape) is allowed.
    for f in ("client_tls_cert", "server_tls_cert"):
        seen = {}
        for c in consenters:
            v = json.dumps(c.get(f), sort_keys=True)
            if v in seen:
                fail(f"{name}: {f} for {c.get('host')} duplicates {seen[v]} (per-orderer TLS identity required)")
            seen[v] = c.get('host')
    if "Orderers" in cg["groups"]["Orderer"].get("values", {}):
        fail(f"{name}: BFT Orderers mapping must be absent")
    print(f"PASS {name}: V3_0, etcdraft, {want_n} consenters, BatchTimeout={want_batch}, OrdererEndpoints, no global Addresses")

def check_bft(name, cg, ct):
    if ct.get("type") != "BFT":
        fail(f"{name}: ConsensusType.type want BFT got {ct.get('type')!r}")
    mapping = cg["groups"]["Orderer"].get("values", {}).get("Orderers", {}).get("value", {}).get("consenter_mapping", [])
    if len(mapping) != want_n:
        fail(f"{name}: consenter_mapping want {want_n} got {len(mapping)}")
    for i, entry in enumerate(mapping, start=1):
        if entry.get("id") != i or entry.get("host") != f"orderer{i}.org{i}.example.com" or entry.get("port") != 7050 or entry.get("msp_id") != f"Org{i}OrdererMSP":
            fail(f"{name}: consenter_mapping[{i}] unexpected {entry!r}")
        for field in ("identity", "client_tls_cert", "server_tls_cert"):
            if not entry.get(field):
                fail(f"{name}: consenter_mapping[{i}] missing {field}")
    # Per-field uniqueness across orderers: one shared signer/TLS bytes
    # for every consenter would certify seven identities that do not
    # exist. Equality within one node (client == server) is allowed.
    for field in ("identity", "client_tls_cert", "server_tls_cert"):
        seen = {}
        for entry in mapping:
            v = json.dumps(entry.get(field), sort_keys=True)
            if v in seen:
                fail(f"{name}: consenter_mapping {field} for {entry.get('host')} duplicates {seen[v]} (per-orderer identity required)")
            seen[v] = entry.get('host')
    opts = ct.get("metadata", {})
    want_opts = {
        "request_batch_max_count": "500",
        "request_batch_max_bytes": "10485760",
        "request_batch_max_interval": "200ms",
        "request_forward_timeout": "1s",
        "request_complain_timeout": "2s",
        "view_change_resend_interval": "500ms",
        "view_change_timeout": "3s",
        "leader_heartbeat_timeout": "2s",
        "leader_heartbeat_count": "2",
    }
    for k, v in want_opts.items():
        if opts.get(k) != v:
            fail(f"{name}: SmartBFT option {k} want {v!r} got {opts.get(k)!r}")
    print(f"PASS {name}: V3_0, BFT, {want_n} consenter_mapping IDs 1..{want_n}, BatchTimeout={want_batch}, SmartBFT options incl. request_batch_max_interval=200ms, OrdererEndpoints, no global Addresses")

cg = channel_group(path)
ct = check_common("genesis", cg)
ctype = ct.get("type")
if want_profile == "raft":
    check_raft("genesis(raft)", cg, ct)
elif want_profile == "smartbft":
    check_bft("genesis(smartbft)", cg, ct)
elif ctype == "etcdraft":
    check_raft("genesis(raft)", cg, ct)
elif ctype == "BFT":
    check_bft("genesis(smartbft)", cg, ct)
else:
    fail(f"genesis: unknown ConsensusType.type {ctype!r}")
PYEOF
    exit $?
fi

# --- legacy tracked-config mode ---------------------------------------------------
WORK_DIR="${1:-}"
if [ -z "$WORK_DIR" ]; then
    echo "usage: verify-config.sh <work_dir> | --genesis <block> [--orderers 4|7] [--batch-timeout <dur>]" >&2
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
    return d["data"]["data"][0]["payload"]["data"]["config"]["channel_group"]

def check_common(name, cg):
    caps = cg.get("values", {}).get("Capabilities", {}).get("value", {}).get("capabilities", {})
    if caps.get("V3_0") != {}:
        fail(f"{name}: V3_0 capability must be present as empty message {{}} (got {caps.get('V3_0')!r} in {caps!r})")
    if "OrdererAddresses" in cg.get("values", {}):
        fail(f"{name}: global OrdererAddresses present in channel_group.values (forbidden under V3_0)")
    orderer = cg.get("groups", {}).get("Orderer", {})
    ovals = orderer.get("values", {})
    if "OrdererAddresses" in ovals:
        fail(f"{name}: global OrdererAddresses present in orderer group values (forbidden under V3_0)")
    orgs = orderer.get("groups", {})
    want_ordering = {f"Org{n}Orderer" for n in (1, 2, 3, 4)}
    if set(orgs) != want_ordering:
        fail(f"{name}: ordering group orgs want {sorted(want_ordering)} got {sorted(orgs)}")
    for n in (1, 2, 3, 4):
        org = f"Org{n}Orderer"
        vals = orgs[org].get("values", {})
        if "MSP" not in vals:
            fail(f"{name}: {org} MSP missing")
        eps = vals.get("Endpoints", {}).get("value", {}).get("addresses", [])
        if eps != [f"orderer{n}.org{n}.example.com:7050"]:
            fail(f"{name}: {org} Endpoints want own orderer endpoint got {eps!r}")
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
want = [f"orderer{i}.org{i}.example.com" for i in (1, 2, 3, 4)]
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
    if entry.get("id") != i or entry.get("host") != f"orderer{i}.org{i}.example.com" or entry.get("port") != 7050 or entry.get("msp_id") != f"Org{i}OrdererMSP":
        fail(f"smartbft: consenter_mapping[{i}] unexpected {entry!r}")
    for field in ("identity", "client_tls_cert", "server_tls_cert"):
        if not entry.get(field):
            fail(f"smartbft: consenter_mapping[{i}] missing {field}")
opts = ct.get("metadata", {})
want_opts = {
    "request_batch_max_count": "500",
    "request_batch_max_bytes": "10485760",
    "request_batch_max_interval": "200ms",
    "request_forward_timeout": "1s",
    "request_complain_timeout": "2s",
    "view_change_resend_interval": "500ms",
    "view_change_timeout": "3s",
    "leader_heartbeat_timeout": "2s",
    "leader_heartbeat_count": "2",
}
for k, v in want_opts.items():
    if opts.get(k) != v:
        fail(f"smartbft: SmartBFT option {k} want {v!r} got {opts.get(k)!r}")
print("PASS smartbft: V3_0, BFT, 4 consenter_mapping, explicit SmartBFT options, OrdererEndpoints, no global Addresses")
PYEOF
