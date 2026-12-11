# Ket — notes for agents

Layout (docs/plan/01-architecture.md §3.1): `server/` is the single Mix project (OTP app `:ket`, contexts in `lib/ket/`, transport in `lib/ket_web/`); `apps/web` is the TanStack Start SPA and `apps/docs` the docs site (React Router 8, plan 30); `packages/*` and `runtime/*` are pnpm workspace packages; `deploy/` holds Docker/compose/Helm; `docs/` is markdown only. Empty directories carry a one-line README naming the roadmap step (docs/plan/09-roadmap.md) that fills them.

## Toolchain

- `mise install` installs the pinned versions in `mise.toml` (Erlang 29.1.2, Elixir 1.20.5-otp-29, Node 24.22.3, pnpm 10.34.9, Rust 1.100.0, just, workerd; ClickHouse binary on Linux/macOS only).
- Run tools through mise (`mise x -- <cmd>`) or an activated shell; a global pnpm may not match the pin.

## Commands

- Fetch and compile server: `cd server && mix deps.get && mix compile --warnings-as-errors`
- Server tests: `cd server && mix test`
- JS deps (repo root): `pnpm i`; web build: `pnpm --filter web build`; JS lint: `pnpm lint`; typecheck: `pnpm typecheck`
- Dev deps: `docker compose -f deploy/compose/dev-deps.yml up -d --wait` (stop: `... down`)
  - Postgres 17.12: `postgres://ket:ket@127.0.0.1:15432/ket_dev`
  - ClickHouse 25.8.33.6 HTTP: `http://ket:ket@127.0.0.1:18123`
- Task wrappers: `just dev | test | bench | lint | release` (see `justfile`).

## Windows

`argon2_elixir` needs a C toolchain (on Windows: MSVC `nmake`/`cl`) and `muontrap` is POSIX only, so `mix compile` of the server does not complete on plain Windows. On Windows run every mix command through `scripts/dmix` (Git Bash), e.g. `scripts/dmix deps.get`, `MIX_ENV=test scripts/dmix test`. It runs the pinned Linux image (Elixir, OTP, C, Rust 1.100) with `deps/` and `_build/` in the main checkout's Docker volumes, so builds are incremental. In a git worktree each run is ephemeral (throwaway volumes seeded from the main checkout's, gone when the run ends); `DMIX_PERSIST=1` keeps per-worktree volumes, and `scripts/dmix --clean` must delete them before the worktree goes. Worktrees share the main checkout's node_modules through `node <main>/scripts/wt-link.mjs` (never `pnpm i` there) and are removed only with `wt-link.mjs --remove`: Git for Windows deletes through junctions. `just dev-win` runs the whole system in dev mode (server in that image on :18090, dashboard on Vite at http://localhost:5180, data in `ket_dev`); `just dev-seed` fills it with demo data (login and keys in `.dev/`). Inside the container the dev deps are at host `$KET_DEPS_HOST` (`host.docker.internal`); test config must read the host from `KET_DEPS_HOST`, defaulting to `127.0.0.1`.

## Owner rulings (docs/plan/10-decisions.md Part 2, binding)

- Self-host only, trusted: one owner per install, all script authors and members are trusted admins; no cloud, billing or tenant sandboxing. End users of customer apps stay untrusted.
- No MVP tier: only v1 and later.
- Every feature usable by scripts or the dashboard is also in the app API (same Op registry).
- Docs are markdown in the repo, the source of truth for prose; the docs site `apps/docs` (React Router 8, plan 30) renders them (R-50 reverses the old "no docs site"). Try-it panels run only against an in-browser mock. Docker is the main distribution; single-file binaries, the setup CLI and the `ket-docs` image come from manual workflows (R-25).
- Every feature change also updates its docs (guides/reference prose and regenerated reference data) in the same change (R-51).
- License AGPL-3.0.

## Rules

- Every context declares a Boundary: a top module with `use Boundary, deps: [...], exports: [...]`. A cross-context call needs the callee in `deps` and the module in its `exports`; `mix compile --warnings-as-errors` fails otherwise (proved by `server/test/ket/boundary_test.exs`).
- Pin exact versions; verify they exist before adding them.
- Do not edit `docs/plan/*` unless the task is a plan change.
