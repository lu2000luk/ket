# Policy harnesses (05 §15 B3–B5; 05 §8.6)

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

## B4: assignment scoring (05 §15 B4; 05 §8.6.2)

- `assign.exs`: writes 10M D = 256 vectors into `user_behavior_vectors` when the space has fewer, builds an 8-flag
  policy model (`Ket.Policies.Score.build/6`, a cap on one variant) and times the production
  `Ket.Policies.Assign.run/2` ClickHouse statements (`write_kv: false`): `policy_assign_full` (no previous
  assignment) and `policy_assign_rerun` (a day later: hysteresis keeps everyone), 3 measured runs each (B4: ≤ 5 min
  ClickHouse, ≤ 1M changed users). `KET_BENCH_KV=1` (with the app started on its Postgres app DB and
  `KET_BENCH_KV_ENV` an env id) also times 100k `$policy.` User Store writes (B4: ≥ 20k/s on Postgres).

```sh
mix run --no-start bench/policies/assign.exs
KET_BENCH_KV=1 KET_BENCH_KV_ENV=env_... mix run bench/policies/assign.exs
# Windows: scripts/dmix run --no-start bench/policies/assign.exs
```

## B5: serving overhead of a `policy` rule

`bench/flags_eval.exs` scenarios `policy_assigned` (the stored assignment, step 7p) and `policy_explore` against
`evaluate_one` (B5: +0.5 µs p50, +2 µs p99): `MIX_ENV=test mix run bench/flags_eval.exs` (Windows:
`MIX_ENV=test scripts/dmix run bench/flags_eval.exs`).
