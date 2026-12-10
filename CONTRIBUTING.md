# Contributing

Thanks for helping with Ket.

- **Set up:** [docs/development.md](docs/development.md) covers the toolchain (mise), the dev databases, and how to build and test the server and the dashboard. On Windows, run mix through `scripts/dmix`.
- **Read the plan first:** [docs/plan/](docs/plan/00-overview.md) describes how each part is meant to work, and [the roadmap](docs/plan/09-roadmap.md) says what is built and what comes next.
- **Rules the CI checks:**
  - Every context declares its Boundary.
  - Every feature is an Op, so it is reachable from REST, MCP and scripts.
  - Dependency versions are pinned exactly.
  - Generated files (OpenAPI, `ops.gen.ts`, script types) are regenerated, never edited by hand.
- **Before you open a PR:** run `mix format --check-formatted`, `mix credo --strict` and the tests you touched in `server/`, plus `pnpm lint` and `pnpm typecheck` at the root.

By contributing you agree that your work is licensed under [AGPL-3.0](LICENSE).
