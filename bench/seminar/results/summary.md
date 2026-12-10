# Seminar benchmark aggregate

- preset: `full`
- expected_repeats: `3`
- expected_timed_actions: `720`
- fault_offset_sec: `60`
- fault_duration_sec: `60`
- trace_sha256: `1894bfa42f0cbbf3266db2ba51d7f58e160357a0c5ca46cd0e59e4df47c77710`
- warmup_sha256: `8f6b27c23d15a4dd94103cb02de517514c94b37ab4978e0d4822a80c4404ba49`
- matrix_complete: `true`
- fabric_initial_status: `ready`
- fabric_status: `measurement_failed`
- fabric_reason: `fabric measured failure: fabric-raft/kill1/rep-1, fabric-raft/kill1/rep-2, fabric-raft/kill1/rep-3`

## Pairs

| profile | mode | valid_repeats | complete | submit p50 median ms | submit p95 median ms | stall median s | drain median s | polls/block median |
|---|---|---|---|---|---|---|---|---|
| avalanche-snow32 | baseline | 1,2,3 | true | 1084 | 2054 | 3.518 | 1.795 | 20.719101123595507 |
| avalanche-snow32 | rtt50 | 1,2,3 | true | 1498 | 2413 | 2.715 | 1.963 | 21.61111111111111 |
| avalanche-snow32 | slow200 | 1,2,3 | true | 1737 | 2717 | 3.107 | 1.999 | 23.137931034482758 |
| avalanche-snow32 | kill1 | 1,2,3 | true | 1285 | 4440 | 9.957 | 0.395 | 183.9 |
| avalanche-snow43 | baseline | 1,2,3 | true | 976 | 1843 | 3.421 | 0 | 20.651685393258425 |
| avalanche-snow43 | rtt50 | 1,2,3 | true | 1477 | 2426 | 2.714 | 2.039 | 21.7 |
| avalanche-snow43 | slow200 | 1,2,3 | true | 1894 | 2860 | 2.978 | 2.021 | 21.831460674157302 |
| avalanche-snow43 | kill1 | 1,2,3 | true | 1182 | 7047 | 10.027 | 0.126 | 1821.1176470588234 |
| besu-qbft | baseline | 1,2,3 | true | 565 | 921 | 2.889 | 0.64 | null |
| besu-qbft | rtt50 | 1,2,3 | true | 688 | 1146 | 3.4 | 0.946 | null |
| besu-qbft | slow200 | 1,2,3 | true | 613 | 1072 | 4.264 | 0.623 | null |
| besu-qbft | kill1 | 1,2,3 | true | 718 | 4037 | 6.294 | 0.031 | null |
| fabric-raft | baseline | 1,2,3 | true | 1014 | 2012 | 4.029 | 1.019 | null |
| fabric-raft | rtt50 | 2,3 | false | null | null | null | null | null |
| fabric-raft | slow200 | 1,2,3 | true | 1211 | 2017 | 4.029 | 1.519 | null |
| fabric-raft | kill1 |  | false | null | null | null | null | null |
| fabric-smartbft | baseline | 1,2,3 | true | 111 | 200 | 3.091 | 0 | null |
| fabric-smartbft | rtt50 | 1,3 | false | null | null | null | null | null |
| fabric-smartbft | slow200 | 1,2,3 | true | 109 | 198 | 2.019 | 0 | null |
| fabric-smartbft | kill1 | 1,2,3 | true | 115 | 205 | 2.022 | 0 | null |

Raw repeat values, medians and min-max ranges are in summary.json.

## Invalid cells

- fabric-raft/rtt50/rep-1 stage=failed_preflight reasons=applied_count_mismatch;missing_action_ids;missing_raw_events;missing_trace_start_ts_ms;stage_reason:fabric_runner_failed_before_trace_start_rc=1;stage_status_not_ok
- fabric-raft/kill1/rep-1 stage=failed_measurement reasons=applied_count_mismatch;stage_reason:measurement_rows_invalid;stage_status_not_ok
- fabric-raft/kill1/rep-2 stage=failed_measurement reasons=applied_count_mismatch;stage_reason:measurement_rows_invalid;stage_status_not_ok
- fabric-raft/kill1/rep-3 stage=failed_measurement reasons=applied_count_mismatch;stage_reason:measurement_rows_invalid;stage_status_not_ok
- fabric-smartbft/rtt50/rep-2 stage=failed_preflight reasons=applied_count_mismatch;missing_action_ids;missing_raw_events;missing_trace_start_ts_ms;stage_reason:fabric_runner_failed_before_trace_start_rc=1;stage_status_not_ok

## Publication notes

- Besu `node-metrics.csv` timestamps (`ts_ms`) are sampling-cycle starts, not the wall times each node was probed; they are not valid evidence of exact fault/height chronology. The aggregates above compare independent runner event latencies/metrics - do not conflate them with Besu CSV sample times.
- Besu `leader_id` is the same-run indexed proposer for the exact block height (`proposers.csv` in the run's runtime dir); heights with no indexed proposer are left blank.
- `overlap_tx_count` in the nine Besu/Fabric kill1 manifests is the finalized value from the corresponding runtime `fault-record.json`, validated against archived timed submissions in the inclusive actual stop-start interval.
