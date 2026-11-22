`@ket/cli` (`ket`, 03 §15): `login`, `init`, `types`, `dev`, `scripts list|test|push|deploy|rollback|logs|replay|dead-letters`.
`ket --help` lists the flags.

- Server: `--url`, `KET_URL` or `url` in `ket.config.ts`. Token: `KET_TOKEN` (a `ket_sat_` key in CI) or `ket login`
  (device flow, or a pasted `ket_pat_`), stored per server in `<config dir>/ket/credentials.json` (mode 0600).
- Local runtime (`@ket/cli/local`): the same host build, capnp template and vendored script runtime as the server
  (`assets/` in the published package, the repo files in the workspace), the npm `workerd` (override: `WORKERD`), and
  a bridge emulator. `ket dev --remote` sends bridge ops to Op `scripts.dev_bridge`; `KET_DEV_AI=remote` only sends
  `smartDecide`. npm imports missing from `node_modules` resolve through esm.sh (`KET_ESM_URL`) into `.ket/deps/`,
  pinned in `.ket/deps.lock.json`, which `ket scripts push` uploads.
- Secrets for local runs: `.env.local`, one `name=value` per secret.
- Tests: `pnpm --filter @ket/cli test` (fake Ket server, fake esm.sh, real workerd).
