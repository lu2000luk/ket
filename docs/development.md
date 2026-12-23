# Development

How to build and test Ket from source. For running Ket, see the [README](../README.md) and the [hosting docs](hosting/README.md).

## Prerequisites

You need Docker, [mise](https://mise.jdx.dev), and on Windows Git Bash (the scripts are POSIX shell).

```sh
mise install            # pinned Erlang, Elixir, Node, pnpm, Rust, just, workerd (ClickHouse client on Linux/macOS)
mise x -- pnpm i        # JS deps, from the repo root
```

Run tools through mise (`mise x -- <cmd>`) or an activated shell; a global pnpm may not match the pin.

## Server (Linux/macOS)

```sh
cd server
mix deps.get && mix compile --warnings-as-errors
mix test
```

## Server (Windows)

`argon2_elixir` needs a C toolchain and `muontrap` is POSIX only, so `mix compile` does not complete on plain Windows. Run every mix command through `scripts/dmix` (Git Bash), which runs the pinned Linux image (`scripts/dev.Dockerfile`, built on first use) with `deps/` and `_build/` in Docker volumes:

```sh
scripts/dmix deps.get
MIX_ENV=test scripts/dmix test
```

### The whole system on Windows

`mise x -- just dev-win` starts the dev databases, the server (container `ket-dev-server`, http://127.0.0.1:18090) and the dashboard on Vite (http://localhost:5180); `mise x -- just dev-seed` in a second terminal fills it with demo data. It first checks the tools, Docker, the ports and the disk, and lists every problem with the command that fixes it; `mise x -- just dev-check` runs only the checks. Running it again is safe: a server that is up is reused, finished downloads and builds are kept, and an unfinished one is redone.

| Setting | Default | Meaning |
|---|---|---|
| `KET_DEV_WEB_PORT`, `KET_DEV_PORT` | 5180, 18090 | the ports of the dashboard and the server |
| `KET_DEV_WAIT_SECONDS` | 900 | how long the server may take to answer (the first start compiles everything) |
| `KET_DEV_MIN_DISK_GIB` | 10, then 2 after the first build | free disk space it asks for; 0 turns the check off |
| `KET_DEV_MIN_MEMORY_GIB` | 4 | memory of Docker below which it warns; 0 turns the check off |

```sh
KET_DEV_PORT=18091 mise x -- just dev-win     # port 18090 is taken
mise x -- just dev-stop                       # stop a server left behind
mise x -- just dev-reset                      # start over with empty data (asks first)
```

## Dev dependencies

The tests need Postgres 17 and ClickHouse 25.8:

```sh
docker compose -f deploy/compose/dev-deps.yml up -d --wait     # stop: same command with `down`
```

Postgres is `postgres://ket:ket@127.0.0.1:15432/ket_dev`, ClickHouse HTTP is `http://ket:ket@127.0.0.1:18123`.

## Tests per app DB

`KET_TEST_DB` is `libsql` (default) or `postgres`.

```sh
cd server && KET_TEST_DB=libsql mix test
cd server && KET_TEST_DB=postgres mix test     # needs dev-deps; Windows: MIX_ENV=test KET_TEST_DB=postgres scripts/dmix test
```

## Opt-in suites

These are excluded by default (on Windows: `MIX_ENV=test scripts/dmix test --only ...`):

| Suite | Start first | Run |
|---|---|---|
| ClickHouse cluster (3 replicas + Keeper) | `docker compose -f deploy/compose/dev-deps.yml up -d --wait postgres` and `docker compose -f deploy/compose/ch-cluster.yml up -d --wait` | `cd server && mix test --only ch_cluster` |
| S3 SQL-editor isolation | `docker compose -f deploy/compose/ch-s3.yml up -d --wait` | `cd server && mix test --only ch_s3` |
| ClickHouse spikes (S-I1..S-I3) | the throwaway ClickHouse on port 19800 from [docs/spikes/S-I1-S-I3.md](spikes/S-I1-S-I3.md) | `cd server && KET_SPIKE_CH_PORT=19800 mix test --only ch_spike` |

Tear down each with `docker compose -f <file> down -v`. The `turso` tag runs only when `KET_TEST_TURSO_URL` is set.

## Restore drill

`node scripts/backup-drill/drill.mjs --build` (or `mise x -- just backup-drill`) builds the image, fills Ket on Postgres and ClickHouse, backs it up to a file and to fake R2 and Hugging Face stores, destroys the volumes and restores each backup, also into SQLite and DuckDB ([what it compares](hosting/backups.md#check-a-restored-instance)). It needs Docker and about 10 GB of disk; it publishes no port and removes its containers and volumes (compose project `ket-drill`) at the end.

| Flag | Default | Meaning |
|---|---|---|
| `--events` | 20000 | events in the backed-up instance |
| `--out` | `.drill` | where `result.json` (recovery time per restore), the report and the file backup go |
| `--baseline` | | the `result.json` of an earlier run to compare recovery times with; written when it does not exist |
| `--max-regression` | 20 | percent slower than the baseline that is reported as a warning |
| `--build` | | build the image first (else `ket:local`, or `KET_DRILL_IMAGE`) |
| `--keep` | | leave the containers and volumes for a look; the next run removes them |

The manual workflow `backup-drill.yml` runs it in CI against the times of the last good run. `server/test/ket/backups/drill_test.exs` covers the same restores and comparison in the normal test run.

## Rust NIF

The NIF lives in `server/native/ket_wire`, and `mix compile` builds it. Run the checks from that directory (on Windows, in the `ket-dev:4` image that `scripts/dmix` builds):

```sh
cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test
```

## Web app

The dashboard lives in `apps/web`. From the repo root: `pnpm --filter web dev`, `pnpm --filter web build`, `pnpm --filter web e2e` (build first; needs Playwright browsers).

## Docs site

`apps/docs` renders the markdown in `docs/` (except `plan/` and `spikes/`). `pnpm --filter @ket/docs build` checks every link and anchor, then prerenders every page; `pnpm --filter @ket/docs start` serves it at http://localhost:3000/docs. `pnpm --filter @ket/docs test` runs the pipeline tests and `pnpm --filter @ket/docs shots` the browser tests against a build. The sidebar comes from each folder's `README.md` link list, so a new page goes into its folder's README. Try-it panels answer from an in-browser mock built from `ket.json`, never a real instance; ```` ```tryit op=<operationId> ```` with a JSON body adds one to a guide, ```` ```tryit hook=<hook id> ```` a script that runs in the browser (a recipe's `tryit.json` next to it adds fixtures with expected effects, checked by the docs tests), and `pnpm --filter @ket/docs check:mock` runs every Op's examples through the mock. Search (`⌘K` or `/`, and `/docs/search` without JavaScript) indexes every heading section and every reference entry at build time, so a page is findable by its headings without extra work. The build also writes `llms.txt` and the `llms-full.txt` files from the pages' markdown and the data the site's docs MCP (`/docs/mcp`) answers from; `pnpm --filter @ket/docs check:mcp` runs the official MCP client against a build. Pages carry an edit link (with `DOCS_EDIT_URL`) and their last-updated date from git; a generated page's edit link opens its source, so fix the source and rerun the command shown. Release lines (`release/x.y` branches, else `vx.y.z` tags) become versions at `/docs/v/<x.y>/`, the newest at `/docs/`; `DOCS_VERSIONS=checkout` builds only your working tree. `DOCS_TARGET` builds for Cloudflare Pages, Netlify, Vercel or any static host (`static`), and `pnpm --filter @ket/docs check:targets` builds and checks all four; the manual `docs-deploy.yml` workflow deploys them. [`apps/docs/README.md`](../apps/docs/README.md) lists the settings. Most pages under `docs/reference/` are generated and committed, never edited by hand (CI fails when one is stale): the REST and MCP pages, errors, permissions and environment variables by `mix ket.docs.gen` (their prose lives in the generator), hooks by `mix ket.gen.hooks`, webhook events by `mix ket.gen.webhooks`, AI parameters by `mix ket.gen.ai_params`, the script API by `node scripts/docs/gen-script-ref.mjs` and the `bill.toml` key tables by `pnpm --filter @ket/setup-cli docs:gen`; `docs/reference/data/` holds the JSON the site renders reference pages from.

## Lint and typecheck

JS: `pnpm lint` (Biome) and `pnpm typecheck`. Server: `cd server && mix format --check-formatted && mix credo --strict && mix sobelow --config && mix deps.audit`.

## Docs and plan checkers

Plain Node scripts, after `pnpm i`:

```sh
node scripts/ci/plan-types.mjs
node --test scripts/ci/test/checks.test.mjs
node scripts/ci/plan-registry.mjs
node scripts/ci/error-fixes.mjs
node scripts/ci/ch-row-policy.mjs
```

## `just`

Run recipes with `mise x -- just <recipe>`: `dev` (dev deps + IEx), `dev-win` (everything, on Windows), `backup-drill`, `test`, `bench`, `lint`, `release`. The recipes call `mix` directly, so on Windows run the underlying `scripts/dmix` commands instead.

Benchmark harnesses and the micro-benchmark gate are described in [bench/README.md](../bench/README.md).

## Repo layout

- `server/`: the single Mix project (`lib/ket/` contexts, `lib/ket_web/` transport, `native/ket_wire/` Rust NIF, `bench/`)
- `apps/web/`: TanStack Start dashboard SPA
- `native/symbolizer/`: `ket-symbolizer`, the Rust crash symbolication sidecar (source maps, dSYM/ELF/PE/PDB/Breakpad, ProGuard)
- `packages/`, `runtime/`: pnpm workspace packages and the workerd runtime (spikes in `runtime/spikes/`)
- `packages/grafana-datasource/`: the Grafana plugin (React editors, a Go backend with its own Go pin)
- `packages/n8n-nodes-ket/`, `packages/activepieces-piece-ket/`: the n8n nodes and the Activepieces piece, outside the
  pnpm workspace (`npm ci` in each). Their actions come from `scripts/automation-nodes/operations.mjs`: after a change
  there or in the REST API run `node scripts/automation-nodes/generate.mjs`. The workflow `automation-nodes.yml`
  publishes them to npm
- `deploy/`: `docker/Dockerfile` (OTP release image), `compose/` (single node, dev deps, ClickHouse cluster and S3 test stacks)
- `scripts/`: `dmix` (mix in Docker), `ci/` (docs and plan checkers), `spikes/`
- `bench/`: k6 and fixtures; `docs/`: the plan (`docs/plan/`) and spike reports (`docs/spikes/`), markdown only
- `mise.toml`, `justfile`, `turbo.json`: toolchain pins and task entrypoints

