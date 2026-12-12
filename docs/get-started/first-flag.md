# Ship your first flag

A feature flag decides at runtime whether a user gets a feature. A flag is defined once per project and turned
on, targeted and rolled out per environment. This page creates `new-checkout`, turns it on in `dev` and reads it
from code.

## 1. Create the flag

In the dashboard, open **Flags → New flag**:

- **Key** `new-checkout`: what your code reads; it never changes.
- **Type** boolean (the variants `off` = `false` and `on` = `true`). Flags can also hold a string, a number, an
  integer, one value of a list, or JSON.
- **Visible to client SDKs** on, so browsers and mobile apps with a public key receive it. Leave it off for flags
  only your servers read.

A new flag is off in every environment and serves its first variant, `off`.

## 2. Turn it on in `dev`

Switch the flag on for `dev` in the flag list. To target instead of turning it on for everyone, open the flag and
add rules in its **Environments** tab: `user.props.plan == "pro"` serves `on` to pro users, and a rollout of
25 % serves `on` to a stable quarter of everyone else. Each change is versioned in **History**.

## 3. Read it

In the browser, with the public key of `dev`:

```ts
import { init } from "@ket/js";

const ket = init("ket_pk_…", { host: "http://localhost:8080" });

if (ket.flags.isEnabled("new-checkout")) {
  // the new checkout
}
```

The browser SDK keeps a live connection, so switching the flag takes effect without a reload. On a server, the
SDK downloads the rules once and evaluates locally, with no request per read:

```ts
import { init } from "@ket/js/node";

const ket = init("ket_sk_…", { host: "http://localhost:8080" });
await ket.flags.ready();

const user = { user: { appId: "u_42", props: { plan: "pro" } } };
if (ket.flags.getBool(user, "new-checkout", false)) {
  // the new checkout
}
```

Every read logs a `$flag_exposure` event (once per user, flag and variant an hour), which experiments and the
flag's **Usage** tab use.

## 4. The same from the API

Every dashboard action is an API call. With a personal token (`ket_pat_…`, from **Account → Access tokens**):

```sh
curl -X POST http://localhost:8080/api/v1/projects/prj_…/flags \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"key": "new-checkout", "name": "New checkout", "value_type": "boolean", "client_visible": true}'

curl -X POST http://localhost:8080/api/v1/environments/env_…/flags/new-checkout/toggle \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"enabled": true}'
```

The [`flags.create`](../reference/api/flags/flags.create.md) and
[`flags.toggle`](../reference/api/flags/flags.toggle.md) pages list every field, and the same operations are MCP
tools for Claude and other agents.

## Next

- [Experiments](../reference/api/experiments/README.md) run on flags: variants, goal metrics, results.
- OpenFeature clients work through [`@ket/openfeature-web` and `@ket/openfeature-server`](sdks/openfeature.md).
- [Troubleshooting](troubleshooting.md#a-flag-always-returns-its-default) when a flag keeps its default.
