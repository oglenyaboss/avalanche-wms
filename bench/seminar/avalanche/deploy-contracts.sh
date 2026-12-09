#!/usr/bin/env bash
# deploy-contracts.sh — COMPILE-ONLY contract build via Foundry.
# Runs inside the contract-deploy image (compose service contract-deploy).
# No key, no RPC, no broadcast happen here: artifacts are copied to the
# shared volume and the host-side deployer (init/cmd/deployer) signs and
# submits the deployment transactions with the owner key kept in host
# process memory only. Contracts are mounted read-only; forge out/cache are
# writable under /tmp (FOUNDRY_OUT/FOUNDRY_CACHE_PATH).
set -euo pipefail

cd /contracts
export FOUNDRY_OUT="${FOUNDRY_OUT:-/tmp/forge-out}"
export FOUNDRY_CACHE_PATH="${FOUNDRY_CACHE_PATH:-/tmp/forge-cache}"
mkdir -p "$FOUNDRY_OUT" "$FOUNDRY_CACHE_PATH" /shared/artifacts

echo "==> forge build (ConsortiumRegistry, SignedMappingWMS)"
forge build ConsortiumRegistry.sol SignedMappingWMS.sol

for name in ConsortiumRegistry SignedMappingWMS; do
  art="$FOUNDRY_OUT/$name.sol/$name.json"
  [ -s "$art" ] || { echo "FATAL: artifact missing: $art" >&2; exit 1; }
  cp "$art" "/shared/artifacts/$name.json"
  echo "==> artifact /shared/artifacts/$name.json ($(stat -c %s "/shared/artifacts/$name.json") bytes)"
done
echo "OK"
