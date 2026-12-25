# Develop locally

`ket dev` runs your scripts on your machine in the same runtime the server uses, rebuilds them on every save and
gives you a page to invoke any hook with a fixture.

```sh
cd ket
npx ket dev
```

```text
welcome: events.trigger:signup
crash-alerts: crash.report
built in 412 ms
ket dev: http://127.0.0.1:8787
```

Open the URL, pick a hook, edit the fixture `ctx` and press invoke. The answer shows the status, result, effects,
logs, fetches, triggered events and every bridge call.

## What runs locally

- **The runtime**: the npm `workerd` binary pinned with the server, the same host worker and the same script API
  build. When you are signed in, `ket dev` asks the server for its workerd version and warns on a mismatch. Set
  `WORKERD` to use another binary.
- **Your scripts**: every script under `scripts/`, built like the server builds them. A change to any file
  rebuilds them all within about 100 ms; test files do not trigger a rebuild. [External
  scripts](external-scripts.md) are skipped: their workflow runs in the other tool.
- **A bridge emulator** instead of Ket's data (below), unless you pass `--remote`.

## Local data

By default (`--local`) the bridge answers from memory:

| Ket feature | Local stand-in |
|---|---|
| User Store | in memory, with compare-and-set, `incr` and idempotency keys |
| Users, flags, config vars, model aliases, clients | the `dev` section of `ket.config.ts` |
| Secrets | `.env.local`, one `name=value` per line |
| Connectors | mocks only in `@ket/script-test`; in `ket dev`, a connector call fails unless you use `--remote` |
| `fetch` | real requests, but never to loopback, link-local or cloud metadata addresses |
| `events.trigger` | recorded in the result |
| `utils.smartDecide` | the first candidate; `KET_DEV_AI=remote` asks the server's decider instead |
| other ops | `unavailable` |

```ts
export default {
  url: "https://ket.example.com",
  project: "prj_…",
  environments: { dev: "env_…", production: "env_…" },
  defaultEnv: "dev",
  dev: {
    config: { maxFreeUserDiscount: 20, tokenSpendingWarn: 1000 },
    models: [{ alias: "default" }, { alias: "cheaper" }],
    clients: ["server", "web", "ios"],
    flags: { "new-checkout": true },
    users: { usr_local000001: { appId: "user-1", props: { plan: "free" } } },
    timezone: "Europe/Rome",
  },
};
```

## Remote data: `--remote`

```sh
npx ket dev --remote --env staging
```

Every bridge call goes to the environment through
[`scripts.dev_bridge`](../reference/api/scripts/scripts.dev_bridge.md): real User Store, users, flags,
connectors and config, checked against your local script's capabilities and each hook's rules. Production
environments are read-only: writes become would-do entries. `secrets.get` is refused: keep local secret values
in `.env.local`. You need `scripts:write` on the project.

## Live events: `--shadow`

```sh
npx ket dev --shadow --env staging
```

`--shadow` subscribes to the environment's live event stream and runs your local `events.trigger` handlers for
each matching event, in dry run. It prints the effects and would-do entries; nothing is applied. Users of
shadowed events count as unverified, and their properties are not loaded.

## Replay a real invocation

With `--remote` or `--shadow`, the local page can also invoke a hook with the captured `ctx` of a real
invocation (`inv_…`): the same input that failed in staging, against the code on your disk. From the terminal:

```sh
npx ket scripts replay inv_… --env staging --local
```

## Debugger

```sh
npx ket dev --inspect
```

workerd's inspector listens on `127.0.0.1:9229`. Attach Chrome DevTools (`chrome://inspect`), set breakpoints in
your TypeScript and invoke the hook from the page.

## Types

`ket dev` runs `ket types` when it starts and then every 30 seconds, rewriting `.ket/env.d.ts` only when your
project changed (a new config var, model alias, client or connector). `--types-interval <seconds>` changes the
period; `0` turns it off.

## Options

| Flag | Default | Meaning |
|---|---|---|
| `--local` | on | the in-memory bridge |
| `--remote` | off | bridge calls against `--env` |
| `--env <slug>` | `defaultEnv` | the environment for `--remote`, `--shadow` and types |
| `--port <n>` | 8787 | the local page; any free port when it is taken |
| `--inspect` | off | the DevTools inspector on 9229 |
| `--shadow` | off | run local handlers on the environment's live events, dry run |
| `--types-interval <s>` | 30 | refresh `.ket/env.d.ts`; `0` turns it off |

The local page and its API answer only `127.0.0.1` and `localhost`; a request with any other `Host` header is
refused.

## npm packages

Packages installed in `node_modules` are used as they are. Imports `node_modules` does not have resolve through
esm.sh (`KET_ESM_URL`) into `.ket/deps/` and are pinned in `.ket/deps.lock.json`. `ket scripts push` uploads that
lock, so the server pins the versions you tested. See [npm packages and files](imports.md).

## Next

- [Test a script](testing.md): the same runtime in unit tests.
- [Deploy a script](deploying.md)
