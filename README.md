<img src="assets/icon.png" width="64" height="64" alt="">

# Ket

Ket is a fast, self-hostable analytics and marketing suite: events, crash reporting, feedback, feature flags, an AI gateway and marketing automation in one Elixir server.
Every part of it can be automated with versioned JavaScript hooks that run in self-hosted workerd, and every action is exposed through REST, an MCP server and a built-in dashboard agent.

## Status

M0 (foundation and spikes) is implemented. See [docs/plan/00-overview.md](docs/plan/00-overview.md) for the plan and [docs/plan/09-roadmap.md](docs/plan/09-roadmap.md) for what comes next. The compose file publishes the public listener on 8080 and the admin port on loopback 9090.

## Run Ket (self-host, single node)

Needs Docker with Compose. The stack is Ket (all roles, app DB = libSQL file) plus ClickHouse.

```sh
cd deploy/compose
cp .env.example .env
```

Fill in `.env`; compose refuses to start while the first two are blank:

- `KET_SECRET_KEY_BASE`: 64+ bytes. No toolchain needed: `openssl rand -base64 64 | tr -d '\n'`
- `KET_CH_PASSWORD`: any characters; values starting with `change-me` are rejected.
- Optional: `KET_PUBLIC_URL` (default `http://localhost:8080`), `KET_HTTP_HOST_PORT` (default `8080`), `KET_ADMIN_HOST_PORT` (default `9090`).

```sh
docker compose up --build -d --wait     # builds ket:local, waits for the healthchecks
curl http://127.0.0.1:9090/_health/live
curl http://127.0.0.1:9090/_health/ready   # 200 once the server and ClickHouse are up
docker compose down                     # stop, keep data
docker compose down -v                  # stop and wipe all data (ket-data, ch-data volumes)
```

The admin port is published to loopback only (`127.0.0.1:9090`). Migrations run on boot (`KET_AUTO_MIGRATE=true`).

Without compose, the image runs as is: it exposes 8080 (public) and 9090 (admin/health), keeps its data in the volume `/var/lib/ket`, and defaults `KET_PUBLIC_URL=http://localhost:8080`, `KET_DATA_DIR=/var/lib/ket` (app DB `file:/var/lib/ket/app.db`, WAL, objects) and `KET_CH_URL=http://clickhouse:8123/ket`. Only the secret and the ClickHouse credentials are required:

```sh
docker run -d -p 8080:8080 -p 127.0.0.1:9090:9090 -v ket-data:/var/lib/ket \
  -e KET_SECRET_KEY_BASE="$(openssl rand -base64 64 | tr -d '\n')" \
  -e KET_CH_URL=http://<clickhouse-host>:8123/ket -e KET_CH_USER=ket -e KET_CH_PASSWORD=<password> ket:local
```

The image runs any `ket` command: its entrypoint `bin/ket-entry` hands release commands to `bin/ket` and the rest to `Ket.CLI`, e.g. `docker run --rm -it -v ket-data:/var/lib/ket ket:local doctor`, `... schema status`, `... admin create you@example.com`, `... eval 'IO.puts 1'`; in the running container `docker exec -it ket /opt/ket/bin/ket-entry <command>` (`remote`, `analytics freeze`). Secrets can live in files instead of env vars: mount a directory at `KET_SECRETS_DIR` and fill it with `ket secrets put KET_SECRET_KEY_BASE` (the value comes from stdin). All commands: [docs/guides/self-hosting/cli.md](docs/guides/self-hosting/cli.md).

### Resource limits for scripts

The image runs as the non-root user `ket`, which cannot create cgroups, so it defaults to `KET_WORKERD_MODE=nocgroup`: workerd processes run without memory/CPU/pids limits (the watchdog still kills runaways). To enforce limits, set `KET_WORKERD_MODE=process` and run the container as root with a private cgroup namespace and `SYS_ADMIN` (`docker run --user root --cgroupns=private --cap-add SYS_ADMIN ...`), or give the container a delegated cgroup v2 subtree. If delegation fails, Ket logs a warning and runs without limits.

The crash symbolizer sidecar (`ket-symbolizer`, started on `jobs` nodes) follows the same rule with `KET_SYMBOLIZER_MODE` (image default `nocgroup`; `process` applies `KET_SYMBOLIZER_MEMORY_MAX`, default 1.5 GiB, and one CPU per `KET_SYMBOLIZER_THREADS`). It never uses the network: the server hands it local files only.

## Develop

Prerequisites: Docker, [mise](https://mise.jdx.dev), and on Windows Git Bash (the scripts are POSIX shell).

```sh
mise install            # pinned Erlang, Elixir, Node, pnpm, Rust, just, workerd (ClickHouse client on Linux/macOS)
mise x -- pnpm i        # JS deps, from the repo root
```

Run tools through mise (`mise x -- <cmd>`) or an activated shell; a global pnpm may not match the pin.

**Server (Linux/macOS)**

```sh
cd server
mix deps.get && mix compile --warnings-as-errors
mix test
```

**Server (Windows)**: `argon2_elixir` needs a C toolchain and `muontrap` is POSIX only, so `mix compile` does not complete on plain Windows. Run every mix command through `scripts/dmix` (Git Bash), which runs the pinned Linux image (`scripts/dev.Dockerfile`, built on first use) with `deps/` and `_build/` in Docker volumes:

```sh
scripts/dmix deps.get
MIX_ENV=test scripts/dmix test
```

**Dev dependencies** (Postgres 17 and ClickHouse 25.8, needed by the tests):

```sh
docker compose -f deploy/compose/dev-deps.yml up -d --wait     # stop: same command with `down`
```

Postgres is `postgres://ket:ket@127.0.0.1:15432/ket_dev`, ClickHouse HTTP is `http://ket:ket@127.0.0.1:18123`.

**Tests per app DB**: `KET_TEST_DB` is `libsql` (default) or `postgres`.

```sh
cd server && KET_TEST_DB=libsql mix test
cd server && KET_TEST_DB=postgres mix test     # needs dev-deps; Windows: MIX_ENV=test KET_TEST_DB=postgres scripts/dmix test
```

**Opt-in suites** (excluded by default; Windows: `MIX_ENV=test scripts/dmix test --only ...`):

| Suite | Start first | Run |
|---|---|---|
| ClickHouse cluster (3 replicas + Keeper) | `docker compose -f deploy/compose/dev-deps.yml up -d --wait postgres` and `docker compose -f deploy/compose/ch-cluster.yml up -d --wait` | `cd server && mix test --only ch_cluster` |
| S3 SQL-editor isolation | `docker compose -f deploy/compose/ch-s3.yml up -d --wait` | `cd server && mix test --only ch_s3` |
| ClickHouse spikes (S-I1..S-I3) | the throwaway ClickHouse on port 19800 from [docs/spikes/S-I1-S-I3.md](docs/spikes/S-I1-S-I3.md) | `cd server && KET_SPIKE_CH_PORT=19800 mix test --only ch_spike` |

Tear down each with `docker compose -f <file> down -v`. The `turso` tag runs only when `KET_TEST_TURSO_URL` is set.

**Rust NIF** (`server/native/ket_wire`; `mix compile` builds it). Checks, from that directory (on Windows run them in the `ket-dev:4` image that `scripts/dmix` builds):

```sh
cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test
```

**Web app** (`apps/web`, from the repo root): `pnpm --filter web dev`, `pnpm --filter web build`, `pnpm --filter web e2e` (build first; needs Playwright browsers).

**Lint and typecheck**: `pnpm lint` (Biome), `pnpm typecheck`. Server: `cd server && mix format --check-formatted && mix credo --strict && mix sobelow --config && mix deps.audit`.

**Docs and plan checkers** (plain Node, after `pnpm i`):

```sh
node scripts/ci/plan-types.mjs
node --test scripts/ci/test/checks.test.mjs
node scripts/ci/plan-registry.mjs
node scripts/ci/ch-row-policy.mjs
```

**`just`** (`mise x -- just <recipe>`): `dev` (dev deps + IEx), `test`, `bench`, `lint`, `release`. The recipes call `mix` directly, so on Windows run the underlying `scripts/dmix` commands instead.

## Benchmarks

Each spike has a harness, built and smoke-tested but not yet run for numbers. They are meant for the reference runner (Linux, 4 vCPU / 8 GB), run from the repo root; results are recorded in [docs/plan/10-decisions.md](docs/plan/10-decisions.md). Details and pass criteria are in `docs/spikes/`. Do not run them on a dev laptop and quote the output. The CI micro-benchmark gate is described in [bench/README.md](bench/README.md).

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

## Repo layout

- `server/`: the single Mix project (`lib/ket/` contexts, `lib/ket_web/` transport, `native/ket_wire/` Rust NIF, `bench/`)
- `apps/web/`: TanStack Start dashboard SPA
- `native/symbolizer/`: `ket-symbolizer`, the Rust crash symbolication sidecar (source maps, dSYM/ELF/PE/PDB/Breakpad, ProGuard)
- `packages/`, `runtime/`: pnpm workspace packages and the workerd runtime (spikes in `runtime/spikes/`)
- `deploy/`: `docker/Dockerfile` (OTP release image), `compose/` (single node, dev deps, ClickHouse cluster and S3 test stacks)
- `scripts/`: `dmix` (mix in Docker), `ci/` (docs and plan checkers), `spikes/`
- `bench/`: k6 and fixtures; `docs/`: the plan (`docs/plan/`) and spike reports (`docs/spikes/`), markdown only
- `mise.toml`, `justfile`, `turbo.json`: toolchain pins and task entrypoints

## License

AGPL-3.0. See [LICENSE](LICENSE).
