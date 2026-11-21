# Behavior vector harness (05 §15 B1, B2; 02 §9.6)

Not run yet. Nothing here is executed by CI or by the test suite. Run it only when the benchmark is scheduled on
the reference hardware (4 vCPU / 8 GB / NVMe, one ClickHouse node; OD-38, OD-39).

- `gen.exs`: migrates a ClickHouse database with the production DDL and fills `user_event_counts` for 10M users
  over the 28 days before today (24 `(event, day)` rows per user, 300 event names with a log-uniform head), plus
  50k raw events received in the last hour (the users the incremental pass rescores).
- `run.exs`: the production statements of `Ket.Behavior.Compute` for a D = 256 space (192 named event rates and 64
  hash buckets, `log1p_zscore`): the statistics pass once, then `behavior_full` (B1: every user, ≤ 15 min, ≤ 2 GB
  per query) and `behavior_incr` (B2: users active in the last hour, ≤ 2 min), 3 measured runs each, printing p50
  and the peak `memory_usage` of the inserts from `system.query_log`.

PCA and k-means are not in B1/B2: they run on a ≤ 100k sample through `Ket.Behavior.Kernels` (B6,
`bench/native/behavior_kernels.exs`).

```sh
cd server
export KET_BENCH_CH_URL='http://ket:ket@<ch-host>:8123/ket_bench_behavior'
mix run --no-start bench/behavior/gen.exs
mix run --no-start bench/behavior/run.exs
```

Windows (Git Bash, the pinned Linux image; the dev deps host is `host.docker.internal`):

```sh
export KET_BENCH_CH_URL='http://ket:ket@host.docker.internal:18123/ket_bench_behavior'
scripts/dmix run --no-start bench/behavior/gen.exs
scripts/dmix run --no-start bench/behavior/run.exs
```

Smoke run (do not report its numbers): `KET_BENCH_USERS=100_000 KET_BENCH_ACTIVE=1000` for gen.exs and
`KET_BENCH_ITER=1` for run.exs.
