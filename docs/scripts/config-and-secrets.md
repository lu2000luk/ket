# Config vars and secrets

Config vars and secrets keep settings out of your code. Both have one value per environment, so the same script
version reads staging values in staging and production values in production.

```ts
capabilities({ kv: "write" });

events.event("checkout").trigger.background = async (ctx) => {
  // a config var: plain data, typed, visible in the dashboard
  if (ctx.config.maxFreeUserDiscount > 0) ctx.log.info("discounts on");

  // a secret: a reference the bridge swaps for the value when the request leaves Ket
  await utils.fetch(secrets.ref("crmApi"), {
    method: "POST",
    headers: { authorization: `Bearer ${secrets.ref("crmToken")}` },
    json: { user: ctx.user?.appId ?? null, event: ctx.event.name },
  });
};
```

Use a **config var** for anything you may want to read in a log: limits, thresholds, feature switches, model
names. Use a **secret** for anything you would not paste in a chat: API tokens, webhook URLs, passwords.

## Config vars

A config var has a key, a type and an optional default. Each environment may set its own value; an environment
without a value gets the default, and a var with neither is `null`.

| Field | Rule |
|---|---|
| Key | `[A-Za-z_][A-Za-z0-9_]{0,63}`, kept verbatim: `maxFreeUserDiscount` stays `maxFreeUserDiscount` |
| Type | `string`, `number`, `boolean` or `json` (any JSON value except `null`) |
| Value | must match the type; at most 16 KiB of JSON |
| Per environment | at most 64 KiB of config in total |
| Per project | at most 500 vars |

Scripts read them on `ctx.config`:

```ts
events.event("signup").trigger = async (ctx) => {
  const limit: number = ctx.config.maxFreeUserDiscount ?? 20;
  ctx.log.info("discount limit", { limit });
};
```

`ctx.config` is loaded with the invocation; reading it costs no bridge call. A change is live for the next
invocation: there is nothing to redeploy.

### Manage config vars

In the dashboard: **Scripts & automation → Config vars**. The table shows each var's default and its value in
the current environment; **ctx.config in &lt;env&gt;** shows the object scripts receive there. **Unset** removes
the environment's value so the default applies again.

The same actions are operations, so the REST API, MCP clients and the agent can do them:

| Operation | What it does |
|---|---|
| [`config_vars.create`](../reference/api/scripts/config_vars.create.md) | a new var with its type, default and optional first values per environment |
| [`config_vars.update`](../reference/api/scripts/config_vars.update.md) | change the description or default; rename (`new_key`) or retype when every stored value fits |
| [`config_vars.set_value`](../reference/api/scripts/config_vars.set_value.md) | set one environment's value (confirmed in production) |
| [`config_vars.unset_value`](../reference/api/scripts/config_vars.unset_value.md) | drop one environment's value |
| [`config_vars.resolve`](../reference/api/scripts/config_vars.resolve.md) | the config one environment's scripts see |
| [`config_vars.list`](../reference/api/scripts/config_vars.list.md), [`config_vars.get`](../reference/api/scripts/config_vars.get.md), [`config_vars.delete`](../reference/api/scripts/config_vars.delete.md) | read and remove |

```sh
curl -X POST "$KET/api/v1/projects/$PRJ/config_vars" \
  -H "authorization: Bearer $KET_TOKEN" -H "content-type: application/json" \
  -d '{"key":"maxFreeUserDiscount","type":"number","default":20}'
```

> [!WARNING]
> Renaming a var does not rename it in your code. Scripts that read the old key get `undefined` after the rename.

### Typed config

`ket types` writes `.ket/env.d.ts` from the project's vars, so `ctx.config.maxFreeUserDiscount` is a `number` in
your editor, and `number | null` when the var has no default. `ket dev` refreshes the file every 30 seconds. See
[Develop locally](local-development.md#types).

## Secrets

A secret has a name and one encrypted value per environment.

| Field | Rule |
|---|---|
| Name | `[A-Za-z_][A-Za-z0-9_-]{0,63}` |
| Value | 1 byte to 64 KiB of UTF-8, write-only |
| Scope | the project: every script of the project may use every secret of the project |

Values are encrypted at rest with the install's keyring. The dashboard and the API show only metadata: which
environments have a value, its version and a short fingerprint that changes when the value changes.

### `secrets.ref`: use a secret without seeing it

`secrets.ref(name)` returns a placeholder URL, `https://ket-secret.invalid/<name>`. The bridge replaces it with
the environment's value when the request leaves Ket, so the plaintext never enters your script.

```ts
crash.report.background = async (ctx) => {
  // the whole URL is the secret: a Slack or Discord webhook
  await utils.slackWebhook(secrets.ref("opsSlack"), { text: `New crash: ${ctx.issue.title}` });

  // a secret base URL with a path after it
  await utils.fetch(`${secrets.ref("statusApi")}/incidents`, { method: "POST", json: { title: ctx.issue.title } });

  // a secret inside a header value
  await utils.fetch("https://api.example.com/v1/alerts", {
    method: "POST",
    headers: { "x-api-key": secrets.ref("exampleApiKey") },
    json: { issue: ctx.issue.shortId },
  });
};
```

Where a ref is replaced:

- **At the start of the URL**: `ref` or `ref + "/path?query"`. A ref later in the URL is sent as written and
  never looked up, because URLs often carry end-user input.
- **Anywhere in a header value**: `Bearer <ref>` works.
- In connector credentials that name a secret.

The `sign` option of `utils.fetch` and `utils.webhook` takes a secret **name**: Ket computes the Standard Webhooks
signature on the server, and the signing key never enters the script.

Responses come back with every substituted value replaced by its ref again, so an upstream that echoes your
request cannot leak the value into your script. Global `fetch(secrets.ref("x"))` works too: the ref is a valid
URL that only the bridge can resolve.

An unknown secret name fails the call with `not_found` (reason `secret`).

### `secrets.get`: the plaintext

```ts
events.event("signup").trigger.background = async (ctx) => {
  const key = await secrets.get("mailerKey"); // plaintext, for an SDK that wants the raw value
  ctx.log.info("mailer configured", { length: key.length });
};
```

Use `secrets.get` only for npm SDKs that need the raw string. Ket scrubs every value it handed out (and every
value it substituted) from that invocation's logs, errors and captured ctx: each exact match of 6 bytes or more
becomes `[secret:<name>]`. A transformed copy (base64, a substring) is not caught, so prefer `secrets.ref`.

### Manage secrets

In the dashboard: **Scripts & automation → Secrets**. **Set** writes the value for the current environment,
**Rotate** writes a new version, **Reveal** shows the value (audited), **Delete** erases every value.

| Operation | What it does |
|---|---|
| [`secrets.create`](../reference/api/scripts/secrets.create.md) | a new name, optionally with first values `{env_id: value}` |
| [`secrets.rotate`](../reference/api/scripts/secrets.rotate.md) | set or replace one environment's value; the previous version stays valid 24 h for work already running, or is revoked at once with `revoke_previous: true` |
| [`secrets.list`](../reference/api/scripts/secrets.list.md) | names, per-environment versions and fingerprints, never values |
| [`secrets.reveal`](../reference/api/scripts/secrets.reveal.md) | the plaintext; needs `secrets:reveal`, REST only, audited without the value |
| [`secrets.delete`](../reference/api/scripts/secrets.delete.md) | erase every value; the name can be reused |

```sh
curl -X POST "$KET/api/v1/projects/$PRJ/secrets/alertsWebhook/rotate" \
  -H "authorization: Bearer $KET_TOKEN" -H "content-type: application/json" \
  -d '{"env_id":"env_…","value":"https://discord.com/api/webhooks/…"}'
```

The agent and MCP clients can create, rotate and delete secrets, but never receive a plaintext: `secrets.reveal`
is not one of their tools.

> [!TIP]
> A value leaked? Rotate it with **Revoke the previous value now** (or `revoke_previous: true`). The old value stops
> working at once instead of after 24 hours.

## Local runs

`ket dev` and `ket scripts test` never read the server's secrets. They read `.env.local` next to `ket.config.ts`,
one `name=value` per line, and the `dev.config` object of `ket.config.ts` for config vars:

```sh
# ket/.env.local (git-ignored by ket init)
alertsWebhook=https://discord.com/api/webhooks/1/test
```

See [Develop locally](local-development.md#local-data).

## Next

- [npm packages and files](imports.md): SDKs that need `secrets.get`.
- [Limits](limits.md#network): where scripts may send requests.
