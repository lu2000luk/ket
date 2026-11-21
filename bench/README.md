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
