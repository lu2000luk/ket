# Insight benchmark harness (02 §16, Q2-Q5, Q7)

Not run yet. Nothing here is executed by CI or by the test suite. Run it only when the benchmark is scheduled
on the reference hardware (4 vCPU / 8 GB / NVMe, one ClickHouse node; OD-38, OD-39).

- `gen.exs`: fills a ClickHouse database with synthetic events shaped like `ds-1b` (90 days, 20M users, 200
  event names with a heavy head, 12 properties per event, 3 % `$autocapture` with an element chain). Generation
  runs inside ClickHouse, in batches. Defaults to 1_000_000_000 rows.
- `run.exs`: runs the insight ASTs (trends DAU over 30 d, rollup-served trend, funnel 3 steps, retention 8 weeks,
  stickiness and lifecycle over 30 d by day, paths top-50 edges over 7 days with automatic sampling)
  through `Ket.Insights.run/2` N times and prints p50 and p95 against the plan budgets.
- `export.exs`: UP17 (08 §2.12, 15 §6): one worker chart, a 20-tile dashboard image and workbook (no queries).
  `cd server && MIX_ENV=test mix run bench/insights/export.exs` (Windows: `MIX_ENV=test scripts/dmix run
  bench/insights/export.exs`); the chart jobs need workerd.

## Prerequisites

- ClickHouse 25.8 LTS reachable over HTTP, with a user that may create databases (`ket`/`ket` in dev deps).
  The reference run uses a dedicated node, not the dev container.
- The server compiled in the test env (`cd server && mix deps.get && mix compile`).

## Commands

Linux or macOS, from the repo root:

```sh
cd server
export KET_BENCH_CH_URL='http://ket:ket@<ch-host>:8123/ket_bench_1b'

# 1. fill the database (1B rows; expect hours and about 200 GB compressed)
mix run --no-start bench/insights/gen.exs

# 2. measure (20 measured runs per query after one warm-up run)
mix run --no-start bench/insights/run.exs
```

Windows (Git Bash, through the pinned Linux image; the dev deps host is `host.docker.internal`):

```sh
export KET_BENCH_CH_URL='http://ket:ket@host.docker.internal:18123/ket_bench_1b'
scripts/dmix run --no-start bench/insights/gen.exs
scripts/dmix run --no-start bench/insights/run.exs
```

A smoke run to check the scripts work (1M rows, 3 measured runs). Do not report its numbers:

```sh
KET_BENCH_EVENTS=1_000_000 KET_BENCH_CH_URL='http://ket:ket@127.0.0.1:18123/ket_bench_smoke' \
  mix run --no-start bench/insights/gen.exs
KET_BENCH_ITER=3 KET_BENCH_CH_URL='http://ket:ket@127.0.0.1:18123/ket_bench_smoke' \
  mix run --no-start bench/insights/run.exs
```

## Environment

| Variable | Default | Meaning |
|---|---|---|
| `KET_BENCH_CH_URL` | `http://ket:ket@127.0.0.1:18123/ket_bench` | ClickHouse URL; the path is the database |
| `KET_BENCH_EVENTS` | `1_000_000_000` | gen: rows to write |
| `KET_BENCH_BATCH` | `10_000_000` | gen: rows per `INSERT ... SELECT` |
| `KET_BENCH_SEED` | `42` | gen: same seed, same data |
| `KET_BENCH_ENV` | `00000000-0000-0000-0000-0000000000b1` | env UUID both scripts use |
| `KET_BENCH_ITER` | `20` | run: measured iterations per query |
| `KET_BENCH_CANON` | `ket_canon_<database>` | run: canonical-id function (gen creates it under the same name) |
| `KET_BENCH_ONLY` | all | run: comma-separated query names |

## Reading the output

`run.exs` prints one line per query: `p50_ms`, `p95_ms`, the plan budget and `within` / `OVER`. A query shows
`unsupported` when the planner rejects the AST with `invalid_input` (funnel and retention are in
`Ket.Query.Vocab.kinds/0` but their planners may still reject an AST; a rejected AST must never print a timing),
and `error: <code>` when ClickHouse fails it (for example the 30 s execution limit).

## Known gaps

- The plan's `mix ket.bench.gen --dataset ds-1b --seed 42` (RowBinary writer, stored as a CH `BACKUP` for
  nightly restores) is not built. `gen.exs` is the SQL-side stand-in; its data is close to `ds-1b` but not
  identical: the event draw is log-uniform (about Zipf s = 1, not 1.1); the 2M merges are overrides for users
  1..2M (each user's events split half anonymous, half identified), so 2M..5M are identified without an
  anonymous history and the squash has not run (rows keep their pre-merge `user_id`); an event's identity
  columns are `anonymous_id` or `app_user_id`, never both for the same row except identified rows of merged
  users, which carry both.
- `gen.exs` writes no `$pageview`/`$screen` events, so the paths row (Q5) runs on event nodes only, with the
  generator's 30-minute session ids.
- The query-cache hit path (Q8) is not in the runner. Q3 runs twice (unsampled with `auto_sampling: false`, and
  at `sampling: 0.1` against the sampled budget); Q5 (paths) relies on automatic sampling above the 100M-row
  estimate (02 §10.4), as the `insights.query` Op does.
- `ds-100m`, `query_fixtures` and the 3-node cluster run are out of scope here.
- Web analytics (`insights.web`, #38) has no row in 02 §16, and `gen.exs` writes no `$pageview` sessions, so the
  runner has no web entry. Add one (and pageview sessions to the generator) when a web budget is set.
