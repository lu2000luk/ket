# Policy delta fit harness (05 §15 B3; 05 §8.6.3)

Not run yet. Nothing here is executed by CI or by the test suite. Run it only when the benchmark is scheduled on
the reference hardware (4 vCPU / 8 GB / NVMe, one ClickHouse node; OD-38, OD-39).

- `gen.exs`: on the behavior bench database (run `bench/behavior/gen.exs` first: `user_event_counts` for 10M
  users), adds `flag_exposures` for 1M exposed units over 8 candidate flags (variants off/a/b; 70 % explore-arm
  splits, 10 % experiment splits, 15 % targeting matches, 5 % policy-served), first exposures over the 56 fit days.
- `run.exs`: the production `Ket.Policies.Fit.run/5` for a D = 256 space, `policy_fit_randomized` and
  `policy_fit_observational`, 3 measured runs each (B3: ≤ 3 min ClickHouse), then the estimators alone over one
  fit's statistics rows (B3: ≤ 50 ms).

```sh
cd server
export KET_BENCH_CH_URL='http://ket:ket@<ch-host>:8123/ket_bench_behavior'
mix run --no-start bench/behavior/gen.exs
mix run --no-start bench/policies/gen.exs
mix run --no-start bench/policies/run.exs
```

Windows (Git Bash, the pinned Linux image; the dev deps host is `host.docker.internal`):

```sh
export KET_BENCH_CH_URL='http://ket:ket@host.docker.internal:18123/ket_bench_behavior'
scripts/dmix run --no-start bench/behavior/gen.exs
scripts/dmix run --no-start bench/policies/gen.exs
scripts/dmix run --no-start bench/policies/run.exs
```
