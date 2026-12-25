# Scratchpad

The scratchpad runs a piece of script code once, as you, without saving or deploying anything. Use it to look at
data, try a bridge call before putting it in a hook, or fix one user's state by hand.

```js
const user = await utils.scratchpad.user("usr_7Hq2mZ0aL4");
console.log("user", user);
const session = await utils.scratchpad.session("8c1f0a9e-4b2d-4c55-9f0e-2a7d1b3c6e10");
return session.events.map((e) => e.name);
```

The console shows each `console.*` line, each bridge call with its duration and outcome, and the returned value.

## Open it

- **Dashboard**: **Scratchpad** in the sidebar, under **Scripts & automation**.
- **From a page**: **Open in scratchpad** on a user, event, flag, cohort, crash, session or eval dataset page, or
  **Open scratchpad (this page as context)** in the command palette. The page's entity becomes the run's context.
- **From an invocation**: **Open scratchpad** on a script's **Invocations** tab.
- **CLI**: `ket scratch <file>` (see [below](#from-the-cli)).
- **API**: [`scripts.scratch_run`](../reference/api/scripts/scripts.scratch_run.md) and
  [`scripts.scratch_stream`](../reference/api/scripts/scripts.scratch_stream.md).

Running scratches needs `scripts:write` in the environment.

## How the code runs

- The source is the **body of an async function**: top-level `await` works and `return` gives the result.
  Static `import`s, npm ones included, are allowed; npm imports are resolved for this run only (no lock is kept).
- **TypeScript or JavaScript**: pick it under **Language** (the CLI picks JavaScript for `.js`, `.mjs`, `.cjs`
  and `.jsx` files, TypeScript otherwise).
- **No `ctx`**: a scratch is not a hook. Config vars and models are not loaded.
- **Your permissions are its capabilities.** A scratch may call every bridge function whose permission you hold in
  the environment (`kv` follows `users`, `policies` follows `experiments`), plus connectors and `secrets.get` when
  you have `connectors:*` or `secrets:read`. It does not call `capabilities()`.
- **Read-only by default.** Every write is refused with `forbidden_capability` and
  `details.reason: "scratch_read_only"`; connectors only read; `utils.ext.call` is refused. `fetch` still works
  (with the [egress rules](limits.md#network)).
- **Writes**: switch to **Writes** (CLI `--write`) to let the run change data. In a production environment the
  dashboard asks you to confirm first (CLI `--confirm`). Writes are real and audited as you, `via: "scratchpad"`,
  with the run id.
- Values tagged as personal data are masked unless you have `pii:read`.

## Page context

When a run starts with a context, `utils.scratchpad.current()` loads it:

```js
const page = await utils.scratchpad.current();
if (!page || page.kind !== "user") return "open a user page first";
return page.data;
```

Loaders read any entity by id, with your permissions:

| Function | Returns |
|---|---|
| `utils.scratchpad.current()` | `{kind, id, data}` of the run's context, or `null` |
| `utils.scratchpad.args()` | the run's arguments (**Arguments** in the dashboard, `--args` in the CLI), or `null` |
| `user(id)` | the user (`usr_…` id) |
| `event(uuid)` | one event |
| `flag(key)` | the flag |
| `cohort(id)`, `insight(id)`, `crash(id)` | the entity |
| `session(id)` | `{id, events, truncated}`: the session's events, oldest first, at most 1000 |
| `dataset(id)` | `{dataset, entries, truncated}`: an eval dataset (`dst_…` id or slug) with its first 200 entries |

These exist only in the scratchpad: deployed scripts cannot call them.

## Output

The **Console** lists events in order; **Show events** filters them (**Logs**, **Calls**, **Errors**).

| Event | Content |
|---|---|
| log | level, message, attributes |
| call | bridge function, outcome, duration; arguments with secrets redacted |
| result | the returned value (JSON, truncated at 1 MiB) |
| error | name, message, stack, and build diagnostics when the code does not compile |
| done | `ok`, `error`, `timeout`, `killed`, `cancelled` or `build_failed`, with wall time, CPU time and bridge calls |

A run keeps at most 2,000 log and call events; later ones are dropped and counted. The events stay readable for
10 minutes, so a dropped connection resumes. Only the member who started a run can read or cancel it.

**Cancel** stops a run at once: its pending bridge calls fail.

## Save as a script

**Save as script** (CLI `--save <slug>`, Op [`scripts.scratch_promote`](../reference/api/scripts/scripts.scratch_promote.md))
creates a script draft whose `index.ts` is your code as `export async function main()`. It is built, not deployed.
Turn `main` into a [hook](hooks.md) and [deploy](deploying.md) it.

## From the CLI

```sh
ket scratch fix-plan.ts --env staging --context user:usr_7Hq2mZ0aL4
ket scratch backfill.ts --env production --write --confirm --args '{"dryRun": false}'
ket scratch report.ts --json > events.ndjson
ket scratch fix-plan.ts --save fix-plan
```

| Flag | Meaning |
|---|---|
| `--env <slug>` | environment (default: `defaultEnv` in `ket.config.ts`) |
| `--write` | allow writes; `--confirm` too in production |
| `--context <kind>:<id>` | the page context: `user`, `event`, `flag`, `cohort`, `insight`, `crash`, `session` or `dataset` |
| `--args <json>` | value of `utils.scratchpad.args()` |
| `--timeout <ms>` | wall time limit |
| `--json` | print each event as one JSON line |
| `--save <slug>` | create a script draft instead of running |

Logs and results go to stdout, calls and the summary to stderr. The exit code is 0 when the run ends `ok`.
Ctrl-C cancels the run.

## Limits

| | Limit |
|---|---|
| Wall time | 10 s by default, at most 30 s |
| Source | 1 MiB |
| Bridge calls | 1,500 per run (log flushes count), 20 `fetch`, 50 connector queries (`utils.app.db`, calls of `utils.ket`), 8 MiB response data |
| Rate | 30 runs a minute per member (then one every 2 s), 3 running at once |

Each run writes one audit row (`scripts.scratch_run`) with the source's hash and size, not the source.

## Next

- [Debug a script](debugging.md): open an invocation's input in the scratchpad.
- [Capabilities](capabilities.md): what deployed scripts may call.
