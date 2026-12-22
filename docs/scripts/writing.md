# Write a script

You can write scripts in the dashboard editor, in a `ket/` folder of your own repository with the `ket` CLI, or
by pushing to the project's git repository. All three build the same way on the server. A workflow in n8n, Node-RED,
Activepieces or Windmill can handle hooks too: see [External scripts](external-scripts.md).

```ts
// scripts/welcome.ts
capabilities({ kv: "write" });

events.event("signup").trigger = async (ctx) => {
  if (!ctx.user) return;
  await ctx.user.kv.set("welcomed", true);
  ctx.log.info("welcomed", { user: ctx.user.id });
};
```

## Anatomy of a script

A script is a module. At module scope it does three things, in any order:

1. **Declares capabilities** once: `capabilities({ … })`. See [Capabilities](capabilities.md).
2. **Registers handlers** by assigning functions to hook paths: `crash.report = …`,
   `events.event("signup").trigger.background = …`, `schedules.cron("nightly", "0 3 * * *").run = …`.
3. **Sets options** by wrapping a handler in `hook(options, fn)`.

```ts
capabilities({ kv: "read", events: ["churn_risk"] });

// sync: the next event hook of this user waits for it
events.event("cancel_clicked").trigger = hook({ timeoutMs: 2000 }, async (ctx) => {
  if (!ctx.user) return;
  const plan = await ctx.user.kv.get("plan");
  if (plan === "pro") await events.trigger("churn_risk", ctx);
});

// background: never awaited
events.event("cancel_clicked").trigger.background = async (ctx) => {
  ctx.log.info("cancel clicked", { user: ctx.user?.appId ?? null });
};
```

One script may register any number of hooks. Every hook a script registers, its options and its capabilities are
read once, when Ket builds the version; the version page lists them. Assigning `undefined` unregisters a path.

A handler is an `async (ctx) => result` function:

- `ctx` is the [context](context-and-effects.md): the user, the event or request, config vars, a logger.
- The return value matters only for hooks that pick something (a model, a flag variant, an HTTP response).
  Everything else returns nothing.
- Effects that change what Ket does next (a crash priority, a conversation's model) are methods on `ctx`.

### Logging

```ts
crash.report.background = async (ctx) => {
  ctx.log.info("crash seen", { issue: ctx.issue.shortId, release: ctx.crash.release });
};
```

`ctx.log.debug|info|warn|error(message, attrs?)` goes to the invocation's log. `console.*` does not: in a
deployed script it reaches only the server's own log (prefixed `workerd <pool>-<n>:`); only the
[scratchpad](scratchpad.md) shows it. Each invocation
keeps up to 256 lines and 64 KiB; later lines are replaced by one `[logs truncated]` line. Log lines are kept 7
days and searchable in the script's **Invocations** tab. Secret values and secret-looking strings are redacted
before storage.

### Errors

A handler that throws fails its invocation (status `error`). What happens next depends on the hook's fail mode:
the call site continues, the request fails, or the job retries. See [Hooks](hooks.md#on-error-and-timeout).

Errors from Ket itself (a refused bridge call, a missing secret) have `name` `"KetError"`, a `code` and `details`:

```ts
capabilities({ kv: "write" });

events.event("signup").trigger = async (ctx) => {
  try {
    await ctx.user?.kv.set("$internal", 1); // keys starting with "$" are reserved
  } catch (e) {
    const err = e as Error & { code?: string; details?: Record<string, unknown> };
    if (err.name === "KetError") ctx.log.warn("refused", { code: err.code ?? null });
    else throw e;
  }
};
```

## Write in the dashboard

1. Open **Scripts & automation → Scripts** and press **New script**. Give it a name and a slug (lowercase
   letters, digits, `-` and `_`; also its folder `scripts/<slug>` in git) and choose where it runs: in Ket
   (JavaScript or [Elixir](elixir-hooks.md)) or in [another tool](external-scripts.md).
2. The **Editor** tab opens with the script's files. **Add file** adds another module; the entry is `index.ts`.
   The editor type-checks against the script API and the pinned npm packages as you type.
3. The **Branch** picker chooses where **Save** commits. On a free branch, Save only commits. On an environment
   branch (`env/production`), Save also deploys, or opens a deploy request when the environment is protected.
4. **Test** runs the editor's code once with a fixture or a captured invocation, without deploying it. See
   [Test a script](testing.md).
5. **Deploy** builds the code and deploys it to an environment, stable or as a canary. See
   [Deploy a script](deploying.md).

Diagnostics of the last build show under the editor. A failed build lists each error with its file and line.

## Write with the CLI

The `ket` CLI keeps scripts in a folder of your repository, next to your app's code.

```sh
npx @ket/cli init --url https://ket.example.com --project prj_… --env dev=env_…,production=env_…
cd ket
npm i
npx ket login
npx ket types
npx ket dev
```

`ket init` creates:

```text
ket/
  ket.config.ts          server, project and environment ids, local dev data
  scripts/welcome.ts     an example script
  scripts/welcome.test.ts
  tsconfig.json          extends @ket/script-types/tsconfig
  tsconfig.test.json
  package.json           @ket/cli, @ket/script-test and @ket/script-types as dev dependencies
  .env.local             secrets for local runs (git-ignored)
  .gitignore
```

`ket.config.ts`:

```ts
export default {
  url: "https://ket.example.com",
  project: "prj_…",
  environments: { dev: "env_…", production: "env_…" },
  defaultEnv: "dev",
  dev: { config: {}, models: [{ alias: "default" }], clients: ["server", "web"] },
};
```

| Key | Meaning |
|---|---|
| `url` | the Ket server (`--url` and `KET_URL` override it) |
| `project` | the `prj_` id |
| `environments` | slug → `env_` id; `--env <slug>` looks it up |
| `defaultEnv` | the environment used without `--env` |
| `scripts` | the scripts folder, relative to the config (default `scripts`) |
| `dev` | what local runs see: `config`, `models`, `clients`, `flags`, `users`, `timezone` |

Scripts are `scripts/<slug>.ts` or `scripts/<slug>/index.ts`. `ket scripts list` prints the slugs it finds.
Then:

| Command | What it does |
|---|---|
| `ket types` | writes `.ket/env.d.ts`: your config vars, model aliases, clients, connectors and other project names as types |
| `ket dev` | runs your scripts locally on every save ([Develop locally](local-development.md)) |
| `ket scripts test` | runs `*.test.ts` files ([Test a script](testing.md)) |
| `ket scripts push` | builds a version of each script on the server, without deploying |
| `ket scripts deploy <slug> --env <env>` | pushes and deploys ([Deploy a script](deploying.md)) |

`ket login` signs in with the device flow (or a pasted `ket_pat_` token) and stores the token per server in your
user config folder. In CI, set `KET_TOKEN` to a `ket_sat_` service key instead.

## Write with git

Every project has a git repository served by Ket: `git clone https://<host>/<org>/<project>.git`. Scripts live
in `scripts/<slug>/`. A push to `env/<env>` deploys; a push to any other branch builds. See
[Deploy with git](git.md).

## Write with the agent

The agent writes scripts through the same operations: it creates a version, tests it with `scripts.test` and
`scripts.test_cases`, and proposes a deploy that you confirm. Its deploys never grant new capabilities without a
member's approval.

## Types

`@ket/script-types` declares every global, hook and `ctx` type. Hook paths autocomplete, and a typo in a hook name
is a type error. `ket types` adds your project's own names: `ctx.config.maxFreeUserDiscount` becomes a `number`,
`ctx.models("cheaper")` checks the alias, `utils.app.db("main")` knows the connector's kind.

The full list of globals is in the [script API reference](../reference/scripts/README.md); hooks are in the
[hook reference](../reference/hooks.md).

## Next

- [Test a script](testing.md)
- [Develop locally](local-development.md)
- [Recipes](../recipes/README.md): complete scripts to start from.
