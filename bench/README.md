# Bench runner

`.github/workflows/bench.yml` (`bench-micro`) runs every `server/bench/*.exs` three times on a self-hosted runner
labelled `ket-bench`, on PRs labelled `perf` and nightly (01 §11.3). Each script must write
`{"<scenario>": {"median": ns, "p99": ns}}` to `$KET_BENCH_OUT` (see `server/bench/noop.exs`).
`mix ket.bench.compare` fails the PR when the median across runs is more than 10 % slower than the baseline
(p99: 20 %). The baseline is the newest Actions cache entry saved from the default branch; the nightly run
(or `workflow_dispatch` on the default branch) refreshes it. Without a baseline the gate only warns.

Runner setup (reference spec, OD-39: 4 vCPU / 8 GB / NVMe, fixed instance type, nothing else running):

1. Linux x86-64 host or VM, Docker not required. Install `git`, `curl`, `build-essential`; mise installs the rest.
2. Create a runner in the repo settings (Actions, Runners) and register it with the extra label `ket-bench`.
   Run it as a service under a dedicated user.
3. Pin the CPU governor to `performance` and disable turbo/boost if the host allows it.
4. Use the runner for nothing else; shared GitHub-hosted runners are too noisy for a 10 % gate.
5. Set the repository variable `KET_BENCH_RUNNER` to `true` (Settings, Secrets and variables, Actions, Variables).
   Until it is set the job is skipped, so runs do not queue for a runner that does not exist.

Gate logic is unit-tested on fixture JSON: `server/test/mix/tasks/ket.bench.compare_test.exs`.

## Spike harnesses

Each spike has a harness, built and smoke-tested but not yet run for numbers. They are meant for the reference runner (Linux, 4 vCPU / 8 GB), run from the repo root; results are recorded in [docs/plan/10-decisions.md](../docs/plan/10-decisions.md). Details and pass criteria are in `docs/spikes/`. Do not run them on a dev laptop and quote the output. The micro-benchmark gate is described above.

| Spike | Command |
|---|---|
| S1 Oban throughput | `cd server && MIX_ENV=test KET_TEST_DB=libsql mix run bench/oban.exs` (also `KET_TEST_DB=postgres KET_TEST_PG_DB=ket_bench`) |
| S2 workerd isolates | `mise x -- pnpm --filter @ket/spike-s2 bench --versions 10000` |
| S4 wire decode | `cd server && mix run --no-start bench/wire_decode.exs` |
| S5/S6/S7 workerd restart, bridge, runaway | `server/bench/s5_s7/run.sh s5 --n 200` (also `s6 --n 500000 --conc 64`, `s7 --n 100`) |
| S8 squash on cluster | `docker compose -f deploy/compose/ch-cluster.yml up -d --wait`, then `cd server && mix run --no-start bench/s8_squash.exs 1000000000 2000000 mutation` |
| S-AI-1 SSE concurrency | `server/bench/s_ai_1/run.sh 10000` |
| S-I1 / S-I3 ClickHouse | `cd server && KET_SPIKE_CH_PORT=19800 mix run --no-start bench/s_i1_dict.exs 5000000 300000000` and `.../s_i3_json_insert.exs 10000000` |
| S-UI charts, grid, route | `pnpm --filter web bench` (parts: `bench:charts`, `bench:sizes`, `bench:grid`, `bench:route`) |

