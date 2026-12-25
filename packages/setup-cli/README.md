`@ket/setup-cli` builds `ket-setup`, the host-side installer of plan 11 §12: one native binary (scriptc), zero
runtime dependencies, Docker as the only thing it touches.

- `src/term.ts` raw keys on a TTY, lines otherwise; `src/tui.ts` the consola-like kit (select with arrows and
  type-to-filter, confirm, text, masked password, spinners, ✔ ✖ ⚠ ℹ lines, numbered prompts without a TTY,
  `NO_COLOR`).
- `src/install.ts` steps 1–5 of §12.3: Docker checks, ghcr.io login (token on stdin), pull, questions
  (`src/questions.ts`), the Docker plan (`src/plan.ts`, pure), apply with health waits, the first owner account.
- `src/preflight.ts` what is checked before anything is created: engine and architecture, memory, disk, ports, storage,
  and what a registry error means; every problem carries the exact fix for the host's OS.
- `src/saved.ts` and `src/resume.ts` make a second run safe: the bill (and the mark of an unfinished restore) is kept
  in the secrets volume, and an install that stopped half-way is continued from it.
- `src/env-catalog.ts` (expert mode) is generated from `deploy/compose/.env.example`: `pnpm --filter
  @ket/setup-cli gen`; a test fails when it is stale.

Commands (from this directory):

- `pnpm test` (node:test with a fake docker), `pnpm typecheck`, `pnpm coverage` (scriptc's static check).
- `pnpm dev -- --dry-run` runs the source under Node.
- `pnpm compile` builds `dist/ket-setup` for this machine; it needs zig 0.15.2 on PATH (`mise install` here,
  `mise.toml` pins it; zig 0.14 links broken Windows binaries). Other targets: `SCRIPTC_TARGET`
  (`x86_64-linux-gnu`, `aarch64-linux-gnu.2.36`, `aarch64-macos`) plus the matching `@scriptc/runtime-*` package
  or `SCRIPTC_RUNTIME_PACK`.
- On Windows use `pnpm compile:windows`: it adds `scriptc-windows.ffi.json`, which links `bcrypt` (scriptc 0.4.16
  links it only for TLS, but `node:crypto` keys also pull in mbedTLS, which calls `BCryptGenRandom`).
- The image repository defaults to `ghcr.io/lu2000luk/ket` (`src/model.ts`); `--image` or `KET_SETUP_IMAGE`
  overrides it, `--version <tag>` picks the tag (default: the CLI's own version).
- `src/bill.ts` writes and reads `bill.toml` (11 §12.4; `src/toml.ts` is the TOML subset parser), `src/manage.ts`
  runs an existing install: `--bill` (reconcile), `upgrade`, `status`, `uninstall` (11 §12.5–§12.6).
  `test/fixtures/bill.toml` is the bill the release workflow smokes with `--dry-run`.
- `src/restore.ts` is `ket-setup restore` (13 §9): header inspect, keys, the install plan up to the databases,
  `ket backup restore --mode empty` through the image, then the Ket container.
- `.github/workflows/setup-cli.yml` (manual only) builds and zips the four targets natively per runner.
