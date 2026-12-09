#!/usr/bin/env bash
# deploy-contracts.sh — ConsortiumRegistry -> SignedMappingWMS via Foundry.
# Runs inside ghcr.io/foundry-rs/foundry:stable (compose service contract-deploy).
# Contracts are mounted read-only; forge out/cache are writable under /tmp.
# OWNER_PRIVATE_KEY is the trace-seed owner key (derived host-side by
# seminar-init owner-key); it is only passed through the environment.
set -euo pipefail

RPC_URL="${RPC_URL:?RPC_URL required (container-internal chain RPC)}"
OWNER_PRIVATE_KEY="${OWNER_PRIVATE_KEY:?OWNER_PRIVATE_KEY required}"

echo "==> Waiting for Subnet-EVM RPC at $RPC_URL"
READY=false
for i in $(seq 1 60); do
  if cast chain-id --rpc-url "$RPC_URL" > /dev/null 2>&1; then
    READY=true
    break
  fi
  sleep 5
done
[ "$READY" = "true" ] || { echo "FATAL: Subnet-EVM RPC not ready after 5 min" >&2; exit 1; }

CHAIN_ID=$(cast chain-id --rpc-url "$RPC_URL")
echo "==> Subnet-EVM ready, chainID=$CHAIN_ID"

cd /contracts
export FOUNDRY_OUT=/tmp/forge-out
export FOUNDRY_CACHE_PATH=/tmp/forge-cache
mkdir -p "$FOUNDRY_OUT" "$FOUNDRY_CACHE_PATH"

OWNER_ADDR=$(cast wallet address --private-key "$OWNER_PRIVATE_KEY")
echo "==> Deployer (trace owner): $OWNER_ADDR"

live_addr() {
  local file=$1 existing code
  [ -s "$file" ] || return 0
  existing=$(tr -d '[:space:]' < "$file")
  [ -n "$existing" ] || return 0
  if ! code=$(cast code "$existing" --rpc-url "$RPC_URL" 2>&1); then
    echo "FATAL: cast code for $existing failed: $code" >&2
    exit 1
  fi
  if [ "${#code}" -gt 4 ]; then
    echo "$existing"
  else
    echo "FATAL: stale $(basename "$file") ($existing has no code) — chain was reset while shared volume survived" >&2
    exit 1
  fi
}

REG=$(live_addr /shared/registry_addr.txt || true)
if [ -n "$REG" ]; then
  echo "==> ConsortiumRegistry already deployed at $REG — skipping"
else
  echo "==> Deploying ConsortiumRegistry"
  OUT=$(forge create ConsortiumRegistry \
    --rpc-url "$RPC_URL" \
    --private-key "$OWNER_PRIVATE_KEY" \
    --broadcast \
    --json)
  REG=$(echo "$OUT" | grep -oE '"deployedTo"[[:space:]]*:[[:space:]]*"0x[0-9a-fA-F]+"' | head -n 1 | sed -E 's/.*"(0x[0-9a-fA-F]+)"/\1/')
  OWNER_ONCHAIN=$(cast call "$REG" "owner()(address)" --rpc-url "$RPC_URL")
  [ "${OWNER_ONCHAIN,,}" = "${OWNER_ADDR,,}" ] || { echo "FAIL: owner() = $OWNER_ONCHAIN want $OWNER_ADDR" >&2; exit 1; }
  echo -n "$REG" > /shared/registry_addr.txt
  echo "==> Deployed ConsortiumRegistry at $REG"
fi

CONTRACT=$(live_addr /shared/contract_addr.txt || true)
if [ -n "$CONTRACT" ]; then
  REG_ONCHAIN=$(cast call "$CONTRACT" "registry()(address)" --rpc-url "$RPC_URL") || REG_ONCHAIN=""
  [ "${REG_ONCHAIN,,}" = "${REG,,}" ] || { echo "FAIL: $CONTRACT registry()=$REG_ONCHAIN want $REG" >&2; exit 1; }
  echo "==> SignedMappingWMS already deployed at $CONTRACT — skipping"
else
  echo "==> Deploying SignedMappingWMS"
  OUT=$(forge create SignedMappingWMS \
    --rpc-url "$RPC_URL" \
    --private-key "$OWNER_PRIVATE_KEY" \
    --broadcast \
    --json \
    --constructor-args "$REG")
  ADDR=$(echo "$OUT" | grep -oE '"deployedTo"[[:space:]]*:[[:space:]]*"0x[0-9a-fA-F]+"' | head -n 1 | sed -E 's/.*"(0x[0-9a-fA-F]+)"/\1/')
  STATUS=$(cast call "$ADDR" "itemStatus(uint256)(uint8)" 0 --rpc-url "$RPC_URL")
  [ "$STATUS" = "0" ] || { echo "FAIL: itemStatus(0) = $STATUS" >&2; exit 1; }
  REG_ONCHAIN=$(cast call "$ADDR" "registry()(address)" --rpc-url "$RPC_URL")
  [ "${REG_ONCHAIN,,}" = "${REG,,}" ] || { echo "FAIL: registry() = $REG_ONCHAIN want $REG" >&2; exit 1; }
  echo -n "$ADDR" > /shared/contract_addr.txt
  CONTRACT="$ADDR"
  echo "==> Deployed SignedMappingWMS at $ADDR"
fi

echo -n "$RPC_URL" > /shared/rpc_url.txt
echo "==> ConsortiumRegistry: $REG"
echo "==> SignedMappingWMS:   $CONTRACT"
echo "OK"
