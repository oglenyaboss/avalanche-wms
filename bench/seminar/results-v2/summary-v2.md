# Seminar v2 report (summary-v2)

- plan_sha256: `03e961e5996eb842e846058769958c6bf9ab39b3a2434599813f651750074482`
- plan set_equal: `true` (missing_from_plan=0, extra_not_in_plan=0)
- expected_mandatory: `58`, expected_n10: `12`
- valid=50 failed_measurement=8 failed_preflight=0 skipped_cutoff=0 skipped_guard=12
- n10_status: `skipped_host_cpu_bound`
- cutoff_reached: `false`
- v1 raw_archive_loaded: `true` (verified_raw_files=58)

Notes:

- Medians are computed over NetIO-eligible repeats only (valid measurement with net_io_status=ok); other repeats keep per-cell evidence in cells[] but enter no median and no chart marker. Coverage is over eligible repeats; measurement_coverage is over valid measurements.
- NetIO: consensus nodes (validator/orderer) are separated from auxiliary nodes (observer/peer); units are decimal (1000 B = 1 KB).
- SmartBFT: genesis BatchTimeout (Fabric default 2s; verified stand value when present in pair notes) is separate from the effective SmartBFT RequestBatchMaxInterval for this stand (200ms) — neither is Raft BatchTimeout, and the plan batch_timeout field is never relabelled as genesis BatchTimeout.
- Cells with net_io_status != "ok" (zero_applied_actions / missing_net_io) are excluded from NetIO medians and chart points; their per-action value is null, never NaN/Inf.

## Exp A — batch control

| profile | nodes | batch_timeout | mode | coverage | eligible/total | cell_statuses | p50 ms | p95 ms | net KB/action/node (median) | polls/block (median) |
|---|---|---|---|---|---|---|---|---|---|---|
| fabric-raft | 4 | 200ms | baseline | complete | 2/2 | valid,valid | 209.5 | 212.5 | 40.482638888888886 | null |
| fabric-raft | 4 | 200ms | kill1 | failed | 0/2 | failed_measurement,failed_measurement | null | null | null | null |
| fabric-raft | 4 | 200ms | rtt50 | complete | 2/2 | valid,valid | 334 | 337 | 43.11805555555556 | null |

## Exp B — quorum loss (kill2)

| profile | nodes | batch_timeout | mode | coverage | eligible/total | cell_statuses | p50 ms | p95 ms | net KB/action/node (median) | polls/block (median) |
|---|---|---|---|---|---|---|---|---|---|---|
| avalanche-snow32 | 4 | na | kill2 | partial | 1/2 | valid,failed_measurement | 3065 | 36470 | 103.1986111111111 | null |
| avalanche-snow43 | 4 | na | kill2 | partial | 1/2 | valid,failed_measurement | 2090 | 31493 | 119.02430555555556 | null |
| besu-qbft | 4 | na | kill2 | failed | 0/2 | failed_measurement,failed_measurement | null | null | null | null |
| fabric-raft | 4 | 200ms | kill2 | complete | 2/2 | valid,valid | 209.5 | 2645 | 48.69629749568222 | null |
| fabric-smartbft | 4 | 2s | kill2 | complete | 2/2 | valid,valid | 164.5 | 17490.5 | 109.03502415458938 | null |

> fabric-smartbft batch_timeout=2s: genesis BatchTimeout=2s (plan batch_timeout); effective SmartBFT RequestBatchMaxInterval=200ms (this stand; separate knob, not genesis BatchTimeout)

## Exp C — scale

| profile | nodes | batch_timeout | mode | coverage | eligible/total | cell_statuses | p50 ms | p95 ms | net KB/action/node (median) | polls/block (median) |
|---|---|---|---|---|---|---|---|---|---|---|
| avalanche-snow43 | 4 | na | baseline | complete | 2/2 | valid,valid | 1073.5 | 2067 | 81.79375 | 20.965644820295985 |
| avalanche-snow43 | 4 | na | kill1 | complete | 2/2 | valid,valid | 1302 | 6556.5 | 120.75208333333333 | 2014.1666666666665 |
| avalanche-snow43 | 4 | na | rtt50 | complete | 2/2 | valid,valid | 1444.5 | 2406 | 81.31944444444446 | 21.875 |
| avalanche-snow43 | 7 | na | baseline | complete | 2/2 | valid,valid | 971.5 | 1941 | 82.37896825396825 | 20.988636363636363 |
| avalanche-snow43 | 7 | na | kill1 | complete | 2/2 | valid,valid | 1202 | 3757.5 | 81.56150793650794 | 69.15 |
| avalanche-snow43 | 7 | na | rtt50 | complete | 2/2 | valid,valid | 1448 | 2408.5 | 81.42063492063492 | 22.05681818181818 |
| avalanche-snow43 | 10 | na | baseline | failed | 0/2 | skipped_guard,skipped_guard | null | null | null | null |
| avalanche-snow43 | 10 | na | kill1 | failed | 0/2 | skipped_guard,skipped_guard | null | null | null | null |
| avalanche-snow43 | 10 | na | rtt50 | failed | 0/2 | skipped_guard,skipped_guard | null | null | null | null |
| besu-qbft | 4 | na | baseline | complete | 2/2 | valid,valid | 610 | 867.5 | 20.298611111111114 | null |
| besu-qbft | 4 | na | kill1 | complete | 2/2 | valid,valid | 664.5 | 4200.5 | 18.069791666666667 | null |
| besu-qbft | 4 | na | rtt50 | complete | 2/2 | valid,valid | 700.5 | 1144 | 19.239583333333336 | null |
| besu-qbft | 7 | na | baseline | complete | 2/2 | valid,valid | 564.5 | 946.5 | 36.617063492063494 | null |
| besu-qbft | 7 | na | kill1 | complete | 2/2 | valid,valid | 740.5 | 4026.5 | 31.52218412698413 | null |
| besu-qbft | 7 | na | rtt50 | complete | 2/2 | valid,valid | 788.5 | 1147 | 37.670634920634924 | null |
| besu-qbft | 10 | na | baseline | failed | 0/2 | skipped_guard,skipped_guard | null | null | null | null |
| besu-qbft | 10 | na | kill1 | failed | 0/2 | skipped_guard,skipped_guard | null | null | null | null |
| besu-qbft | 10 | na | rtt50 | failed | 0/2 | skipped_guard,skipped_guard | null | null | null | null |
| fabric-raft | 7 | 200ms | baseline | complete | 2/2 | valid,valid | 211 | 214.5 | 35.72063492063492 | null |
| fabric-raft | 7 | 200ms | kill1 | failed | 0/2 | failed_measurement,failed_measurement | null | null | null | null |
| fabric-raft | 7 | 200ms | rtt50 | complete | 2/2 | valid,valid | 335 | 339.5 | 38.400000000000006 | null |
| fabric-smartbft | 4 | 2s | baseline | complete | 2/2 | valid,valid | 110.5 | 200.5 | 54.12847222222223 | null |
| fabric-smartbft | 4 | 2s | kill1 | complete | 2/2 | valid,valid | 115.5 | 208 | 52.07881944444444 | null |
| fabric-smartbft | 4 | 2s | rtt50 | complete | 2/2 | valid,valid | 250 | 376.5 | 56.270833333333336 | null |
| fabric-smartbft | 7 | 2s | baseline | complete | 2/2 | valid,valid | 118.5 | 209.5 | 77.54563492063492 | null |
| fabric-smartbft | 7 | 2s | kill1 | complete | 2/2 | valid,valid | 118 | 211.5 | 60.19484126984127 | null |
| fabric-smartbft | 7 | 2s | rtt50 | complete | 2/2 | valid,valid | 258 | 386.5 | 76.15079365079364 | null |

> fabric-smartbft batch_timeout=2s: genesis BatchTimeout=2s (plan batch_timeout); effective SmartBFT RequestBatchMaxInterval=200ms (this stand; separate knob, not genesis BatchTimeout)

> fabric-smartbft batch_timeout=2s: genesis BatchTimeout=2s (plan batch_timeout); effective SmartBFT RequestBatchMaxInterval=200ms (this stand; separate knob, not genesis BatchTimeout)

> fabric-smartbft batch_timeout=2s: genesis BatchTimeout=2s (plan batch_timeout); effective SmartBFT RequestBatchMaxInterval=200ms (this stand; separate knob, not genesis BatchTimeout)

> fabric-smartbft batch_timeout=2s: genesis BatchTimeout=2s (plan batch_timeout); effective SmartBFT RequestBatchMaxInterval=200ms (this stand; separate knob, not genesis BatchTimeout)

> fabric-smartbft batch_timeout=2s: genesis BatchTimeout=2s (plan batch_timeout); effective SmartBFT RequestBatchMaxInterval=200ms (this stand; separate knob, not genesis BatchTimeout)

> fabric-smartbft batch_timeout=2s: genesis BatchTimeout=2s (plan batch_timeout); effective SmartBFT RequestBatchMaxInterval=200ms (this stand; separate knob, not genesis BatchTimeout)

### Exp C scale series

- avalanche-snow43 mode=baseline: N=4 net=81.79375 p95ms=2067 src=exp_c; N=7 net=82.37896825396825 p95ms=1941 src=exp_c; N=10 net=null p95ms=null src=exp_c
- avalanche-snow43 mode=kill1: N=4 net=120.75208333333333 p95ms=6556.5 src=exp_c; N=7 net=81.56150793650794 p95ms=3757.5 src=exp_c; N=10 net=null p95ms=null src=exp_c
- avalanche-snow43 mode=rtt50: N=4 net=81.31944444444446 p95ms=2406 src=exp_c; N=7 net=81.42063492063492 p95ms=2408.5 src=exp_c; N=10 net=null p95ms=null src=exp_c
- besu-qbft mode=baseline: N=4 net=20.298611111111114 p95ms=867.5 src=exp_c; N=7 net=36.617063492063494 p95ms=946.5 src=exp_c; N=10 net=null p95ms=null src=exp_c
- besu-qbft mode=kill1: N=4 net=18.069791666666667 p95ms=4200.5 src=exp_c; N=7 net=31.52218412698413 p95ms=4026.5 src=exp_c; N=10 net=null p95ms=null src=exp_c
- besu-qbft mode=rtt50: N=4 net=19.239583333333336 p95ms=1144 src=exp_c; N=7 net=37.670634920634924 p95ms=1147 src=exp_c; N=10 net=null p95ms=null src=exp_c
- fabric-raft mode=baseline: N=4 net=40.482638888888886 p95ms=212.5 src=exp_a_reused; N=7 net=35.72063492063492 p95ms=214.5 src=exp_c
- fabric-raft mode=kill1: N=4 net=null p95ms=null src=exp_a_reused; N=7 net=null p95ms=null src=exp_c
- fabric-raft mode=rtt50: N=4 net=43.11805555555556 p95ms=337 src=exp_a_reused; N=7 net=38.400000000000006 p95ms=339.5 src=exp_c
- fabric-smartbft mode=baseline: N=4 net=54.12847222222223 p95ms=200.5 src=exp_c; N=7 net=77.54563492063492 p95ms=209.5 src=exp_c
- fabric-smartbft mode=kill1: N=4 net=52.07881944444444 p95ms=208 src=exp_c; N=7 net=60.19484126984127 p95ms=211.5 src=exp_c
- fabric-smartbft mode=rtt50: N=4 net=56.270833333333336 p95ms=376.5 src=exp_c; N=7 net=76.15079365079364 p95ms=386.5 src=exp_c

N=10 status: `skipped_host_cpu_bound` (skipped/partial N=10 cells are preserved above with their cell statuses, not dropped).

Charts: charts/kill1-mechanisms-timeline.svg, charts/batch-control-raft-smartbft.svg, charts/kill2-quorum-recovery.svg, charts/scale-n4-n7-n10.svg
