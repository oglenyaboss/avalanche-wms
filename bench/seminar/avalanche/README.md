# Avalanche seminar bench (issue #119)

Isolated 4-validator + observer AvalancheGo v1.14.0 / Subnet-EVM v0.8.0 stand
with `sybil-protection-enabled=true`, absolute subnet validator weights
`[100,100,100,100]`, `beta=20`, and two Snow profiles (`snow32`: k=3, alpha=2;
`snow43`: k=4, alpha=3) — a 2-profile pilot subset of issue #86
(`experiment_scope: "pilot_subset_snow32_snow43_of_issue_86"` in every manifest).

## Run

```bash
bench/seminar/avalanche/run.sh <snow32|snow43> <baseline|rtt50|slow200|kill1> \
    <trace_dir> <out_dir> --preset smoke|full \
    [--fault-offset-sec N] [--fault-duration-sec N] [--owner-seed N] [--repeat N]
```

The whole run (builds/pulls, stack up/down) executes under one
`scripts/docker-lease.sh` lock owner. Modes:

- `baseline` — no fault.
- `rtt50` — netem sidecars (profile `netem`, `network_mode: service:<node>`)
  add +25ms egress on val1..val4 (+50ms RTT).
- `slow200` — +200ms egress on val4 only.
- `kill1` — `netem.sh kill1-cycle` SIGKILLs val4 at
  `trace_start + offset` for `duration` (netem sidecars are NOT started).

Flow: generate runtime keys/genesis (`init generate`) → phase 1 nodes up
(primary bootstrap) → `subnet-create` service creates subnet/chain and adds
the 4 validators (weight 100, end derived from primary validators) →
phase 2 recreate with `--track-subnets` → `preflight.sh` (validators/health
100%, Foundry contract deploy, 160-byte P-256 probe at `0x100`, evmrunner
bootstrap-and-probe with 1-item gas proof) → `collect-metrics.sh` +
evmrunner replay (+ fault) → bounded teardown (`down -v`, `verify-clean`) →
terminal `manifest.json` → `cmd/runreport` → `run-summary.json`.

Artifacts per run in `<out_dir>`: `manifest.json`, `run-summary.json`,
`raw-events.jsonl`, `node-metrics.csv` (+ `.polls.json` val1 polls/block
sidecar), `fault.json`, `platform-meta.json`, `contracts.json`, logs.

## Layout

- `init/` — nested Go module (`bench/seminar/avalanche/init`). Host binary
  (`generate`, `render-configs`, `owner-key`) avoids avalanchego `genesis`/
  wallet imports (v1.14.0 `genesis.init` panics under Go ≥1.25 stdlib json);
  `cmd/subnetcreate` (wallet SDK) builds in `golang:1.24` Docker image.
  Owner-key derivation replicates `bench/seminar/common` DeployerKey exactly
  (golden-vector tested) without linking go-ethereum (libevm C-symbol clash).
- `compose.yaml` — 5 nodes, dynamic loopback ports `127.0.0.1::9650`, labels
  `seminar.bench=true` + `seminar.project=${SEMINAR_PROJECT}` on all
  containers/volumes, fixed bench IPs `<prefix>.11-15` where the /24 prefix
  is allocated under the lease (`seminar-init pick-subnet`, overlap-checked
  against existing docker networks, never touching foreign ones) and
  exported as `SEMINAR_BENCH_IP_PREFIX`. Avalanchego requires IP literals
  for bootstrap/public-ip. Collector and kill1 probes re-resolve val4's
  published loopback port after restart (Docker remaps it on start) — no
  bridge-IP routing from the host is assumed.
- `node-config.snow32.json` / `node-config.snow43.json` — AvalancheGo node
  configs (snow params live here, NOT in Subnet-EVM chain-config),
  `health-check-frequency: "1s"`. `chain-config.json` — per-chain Subnet-EVM
  caches (`trie-clean-cache: 64`, `trie-dirty-cache: 64`, `snapshot-cache: 32`)
  rendered to `chains/<blockchainID>/config.json` via `chain-config-dir`.
- `contract-deploy/` — Foundry image with solc 0.8.28 pre-cached at build
  time (bench network has no reliable egress DNS at deploy time);
  `deploy-contracts.sh` is compile-only (keyless): artifacts go to the
  shared volume and the host-side `init/cmd/deployer` signs/submits with
  the trace-seed owner key held only in host process memory (never in
  Docker metadata, container env, or argv).
- `preflight.sh`, `collect-metrics.sh`, `collect_metrics_test.sh`, `run.sh`.

- `node-metrics.csv` uses stable node names (`val1`..`val4`, `obs1`) as
  `node_id` (what downstream aggregation selects on); the real staking
  NodeIDs are recorded in manifest `platform_meta` (`validator_node_ids`,
  `val1_node_id`, `observer_node_id`) for audit. Sampling is parallel per
  cycle so a dead val4 cannot hide obs1's stop-window health profile;
  connected weight comes only from the tracked chain's own health check.

Runtime keys/genesis live only under `bench/seminar/.runtime/<project>/`
(gitignored); never commit them.

## Notes

- Health thresholds: snow32 min-connected = 73.33%, snow43 = 80%. With 1 of 4
  validators down (75% connected) snow32 observer stays healthy, snow43
  observer goes unhealthy while val1..val3 keep finalizing — this is the
  expected #86 pilot signal, not a consensus failure.
- `kill1` on val4 is explicitly marked (`target_role: validator`,
  `target_node: <project>-val4`).
