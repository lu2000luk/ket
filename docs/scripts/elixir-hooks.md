# Elixir hooks

An Elixir hook is a module that Ket compiles on the server and loads into the running BEAM. It handles the same
hooks as a JavaScript script, with the same ids, options, effects and invocation records, but it runs inside the
server itself, without a sandbox.

```elixir
defmodule Hooks do
  use Ket.Hooks

  @impl true
  def hooks, do: [{"crash.report", priority: 10}, {"events.trigger.background:signup", []}]

  @impl true
  def handle("crash.report", _ctx, _api), do: {:ok, nil, [%{"t" => "crash.set_priority", "v" => 5}]}

  def handle("events.trigger.background:signup", ctx, api) do
    {:ok, _} =
      Ket.Hooks.API.call(api, "user.kv.incr", %{
        "user" => ctx["user"]["id"],
        "key" => "signups",
        "idem" => ctx["event"]["id"]
      })

    {:ok, nil, []}
  end
end
```

Use Elixir hooks for logic that needs in-process speed, for on-premise integrations a JavaScript script cannot
reach well (LDAP, internal Erlang services), and to give JavaScript scripts extra functions through
`utils.ext`. For everything else, JavaScript scripts are simpler to write, test and review.

> [!CAUTION]
> Elixir hooks are trusted operator code. They can call any function of the Ket release, read any data and stop
> the node. Declared capabilities are shown in the deploy diff, but the BEAM cannot enforce them. Only instance
> admins (organization owners and admins) can build, load and test them.

## The module

The entry module is named `Hooks` and does `use Ket.Hooks`. It implements:

| Callback | Returns |
|---|---|
| `hooks/0` | `[{hook_id, opts}]`: the hook ids it handles (`.background` and keyed ids included) and their options |
| `handle(hook_id, ctx, api)` | `{:ok, result, effects}` or `{:error, reason}` |
| `ext_functions/0` (optional) | `[{name, fun}]`: functions JavaScript scripts call as `utils.ext.<name>(args)` |
| `capabilities/0` (optional) | the capabilities it asks for, shown in the deploy diff |

- **`ctx`** is the same JSON-shaped snapshot a JavaScript hook gets, with string keys, plus `config`.
- **`effects`** are the same wire effects: `%{"t" => "crash.set_priority", "v" => 5}`.
- **`result`** must match the hook's result type, as in JavaScript (`nil` for hooks without one).
- **Options** in `hooks/0` use snake case: `priority`, `timeout_ms`, `durable`, `fail_mode`, `sample`, `decide`,
  `ttl_ms`, `auth`, `when`, `cors`, `rate_limit`.

Raising, throwing or returning `{:error, reason}` fails the invocation exactly like a JavaScript throw: its
effects are discarded and the hook's fail mode applies.

### `Ket.Hooks.API`

The third argument gives the handler the same operations as the script bridge, bound to the invocation's
environment and counted against the same [limits](limits.md):

| Function | What it does |
|---|---|
| `call(api, op, args)` | runs a bridge op (`"user.kv.get"`, `"user.kv.incr"`, `"events.trigger"`, `"appdb.query"`, `"net.fetch"`, …) with string-keyed `args` |
| `secret(api, name_or_ref)` | the plaintext of a project secret, scrubbed from the invocation's logs |
| `discord_webhook(api, url_ref, msg, files)` | `utils.discordWebhook`: pass a secret ref so the URL never enters the module |
| `notify(api, integration, msg)` | `utils.notify` through a notification channel |
| `log(api, level, message)` | a log line (`:debug`, `:info`, `:warn`, `:error`) |
| `remaining_ms(api)` | milliseconds left before the deadline |

### Functions for JavaScript

```elixir
defmodule Hooks do
  use Ket.Hooks

  @impl true
  def hooks, do: []

  @impl true
  def handle(_hook, _ctx, _api), do: {:error, :unknown_hook}

  @impl true
  def ext_functions,
    do: [{"ldapGroups", fn %{"uid" => uid} -> {:ok, MyCompany.Ldap.groups(uid)} end}]
end
```

```ts
events.event("login").trigger.background = async (ctx) => {
  const groups = await utils.ext.ldapGroups({ uid: ctx.user?.appId ?? "" });
  ctx.log.info("groups", { groups });
};
```

`utils.ext.<name>` looks in the Elixir versions deployed in the environment first, then in compiled plugins.

## Build, load and deploy

Elixir hooks share the JavaScript lifecycle: a script with runtime `elixir`, versions, deployments, canaries,
rollbacks and quarantine.

1. Create the script with runtime **Elixir** (**Scripts → New script**, or
   [`scripts.create`](../reference/api/scripts/scripts.create.md) with `runtime: "elixir"`).
2. Upload `.ex` files whose entry module is `Hooks`
   ([`script_versions.create`](../reference/api/scripts/script_versions.create.md), or `ket scripts push`).
   Ket compiles them with a 10 s timeout and reads the manifest from `hooks/0`. A compile error fails the
   version with its diagnostics.
3. Deploy it like any version ([Deploy a script](deploying.md)). Each node loads the compiled modules on the
   version's first call there.

Each version's modules are namespaced (`KetHooks.V<hex>.Hooks`), so staging and production, or stable and canary,
can run different versions at once. Only the Ket release is available as a dependency: `Ket.Hooks.API`,
Elixir and OTP, `Jason`, `Finch`. There is no Hex install.

The **Hooks** page has an **Elixir hook modules** tab for the lower-level workflow, through the
`elixir_hooks.*` operations: **New Elixir hook version** builds one, **Load** loads it on every node (no
restart), **Test** dry-runs one hook with a ctx you paste, **Unload** removes it.

### Test

[`elixir_hooks.test`](../reference/api/scripts/elixir_hooks.test.md) runs one hook once with a given ctx, under
the hook's deadline and heap limit. Reads run against the environment; writes through `Ket.Hooks.API` (KV,
events, properties, flag overrides, `net.fetch`) are returned as `would_do` instead of being performed.

> [!WARNING]
> Ket functions the module calls directly are not intercepted by the dry run: they run for real.

`ket dev` and `@ket/script-test` run JavaScript only.

## Limits

- Each invocation runs in its own process with the hook's deadline and a heap limit of about 64 MB. These limits
  catch bugs (an endless list, a slow call); they do not contain hostile code.
- A version that keeps timing out is quarantined like a JavaScript version.
- Cron schedules are not available to Elixir scripts yet: `schedules.cron` handlers are skipped.
- Git pushes of Elixir scripts fail their build; use the dashboard, the API or `ket scripts push`.

## Compiled plugins

Code that needs NIFs or Hex packages cannot be compiled from source on the server. Build it as an OTP
application against the same Erlang/OTP and Elixir as the release, with `ket_plugin_api: 1` in its `.app`
environment, and put it in [`KET_PLUGINS_DIR`](../reference/env-vars.md#ket_plugins_dir).

- Ket loads plugins at boot. After copying a new build, call
  [`plugins.reload`](../reference/api/scripts/plugins.reload.md) (instance admins, audited) to load them again
  without a restart, while the plugin is idle.
- [`plugins.list`](../reference/api/scripts/plugins.list.md) shows each app's status, load error, hook ids and
  ext functions. An app without `ket_plugin_api` is a library on the code path.
- A plugin implements the same `Ket.Hooks` behaviour. Deploy it through an Elixir script's
  `script_versions.create` with `plugin: "<app>"`. A plugin runs one version at a time, so it deploys on the
  stable track only.
- With [`KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS`](../reference/env-vars.md#ket_allow_dashboard_upload_elixir_plugins)
  set, instance admins can edit `.ex` and `.exs` files in the plugins directory from the dashboard
  (`plugin_files.*`); you still build the app before reloading.

[`KET_PLUGINS_ENABLED=false`](../reference/env-vars.md#ket_plugins_enabled) turns Elixir hooks and plugins off.

## Next

- [Hooks](hooks.md): the rules every handler follows.
- [Hook reference](../reference/hooks.md): ids, deadlines and effects.
