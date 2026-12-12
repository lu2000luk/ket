# Feature flags

A flag decides at run time what a user gets: a feature on or off, a variant of a page, a number, a block of remote
config. You define a flag once per project and target it per environment. Your code asks the SDK for the value:

```ts
import { init } from "@ket/js/node";

const ket = init("ket_sk_…", { host: "https://ket.example.com" });
await ket.flags.ready();

const ctx = { user: { appId: "u_42", props: { plan: "pro" } }, app: { version: "4.2.0" } };
if (ket.flags.getBool(ctx, "new-checkout", false)) {
  // the new checkout
}
const limit = ket.flags.getInt(ctx, "export-row-limit", 10000);
```

[Ship your first flag](../get-started/first-flag.md) walks through creating one. This page covers how flags work
and every tool around them.

## Definition and state

| Part | Lives in | Holds |
|---|---|---|
| Definition | the project | `key` (what code reads, never changes), name, `value_type`, variants, `client_visible`, tags, owner, lifecycle |
| State | each environment | on or off, rules, default serve, target lists, prerequisites, bucketing, overrides switch |

Change a definition with [`flags.update_definition`](../reference/api/flags/flags.update_definition.md) and a state
with [`flags.update`](../reference/api/flags/flags.update.md). A new flag is off in every environment.

### Value types and variants

| `value_type` | Values | Read with |
|---|---|---|
| `boolean` | variants `off` = `false`, `on` = `true` | `isEnabled`, `getBool` |
| `string` | any strings | `getValue`, `getString` |
| `number`, `integer` | numbers; integers within ±(2^53-1) | `getValue`, `getNumber`, `getInt` |
| `enum` | one of the flag's `enum_values` (up to 50) | `getEnum` |
| `json` | remote config, ≤ 32 KB per value (512 KB per project) | `getConfig`, `getJson` |

A flag has 1 to 20 variants; the first is the *off variant*, served while the flag is off. A read of a value of the
wrong type returns your default with the error `TYPE_MISMATCH`.

## How a flag is evaluated

For one user, Ket (or the SDK) walks these steps and stops at the first that decides:

1. **Off?** A disabled flag serves its off variant to everyone. This is the kill switch.
2. **Prerequisites.** Each prerequisite flag must serve one of the listed variants (no cycles, depth ≤ 5).
3. **Per-user override**, when the flag allows overrides.
4. **Target lists**: user ids listed per variant (up to 1 000 ids inline; upload bigger lists).
5. **Rules**, in order. Each rule has a [KEX](../reference/kex.md) condition and either serves a variant, splits a
   percentage between variants, or hands the decision to a behavior policy.
6. **Default serve**: a variant or a split for everyone no rule matched.

```json
{
  "rules": [
    {"expr": "user.props.plan == \"pro\"", "serve": "on"},
    {"expr": "true", "rollout": 25000, "split": [["on", 100000]]}
  ],
  "default_serve": {"variant": "off"}
}
```

Rollouts and splits count in thousandths of a percent: `rollout: 25000` is 25 %, and split weights add up to
100 000. A user's bucket is a hash of the flag and the *bucketing unit*, so the same user always lands in the same
place and raising a rollout from 10 % to 20 % keeps the first 10 %. `bucket_by` picks the unit: `user` (default),
`anonymous`, `usr` (the merged Ket user) or `attr:<context path>` (for example a company id).

[`flags.explain`](../reference/api/flags/flags.explain.md) (the flag's **Explain** tab) runs these steps for one user
and shows each one: which matched, which did not and why.

## Where evaluation happens

| Reader | How |
|---|---|
| Server SDKs (`ket_sk_`) | download the rules once, keep them fresh over a stream, evaluate in memory: no request per read |
| Browser and mobile SDKs (`ket_pk_`) | get values for the current user from Ket (`/f/v1/evaluate`) and live updates over a stream; only `client_visible` flags |
| OpenFeature | the [OpenFeature providers](../get-started/sdks/openfeature.md), or any OFREP client against `/ofrep/v1/evaluate/flags` |
| Scripts | `ctx.user.flags` in hooks |
| The API | [`flags.evaluate`](../reference/api/flags/flags.evaluate.md), as a secret key sees them |

A flag that needs data only Ket has (geo, User Store keys, event counts, behavioral cohorts, overrides, large
target lists, a hook) is *evaluated by Ket*: server SDKs then ask Ket for that flag and cache the answer. The flag
page shows "Evaluated by Ket" or "Evaluated in your server" with the reason.

On a server you can render the first page with flag values and hand them to the browser, so it shows the right
variant before its first request: `ket.flags.bootstrap(...)` on the server, the `bootstrap` option of `init` in the
browser.

## Exposures

Reading a flag in an SDK logs a `$flag_exposure` (once per user, flag and variant per hour). Exposures feed the
flag's **Usage** tab, [experiments](experiments.md) and the stale-flag report. `peek` and `getAll` read without an
exposure. Turn tracking off per flag with `track_exposures: false`.

## Changing flags safely

| Need | Tool |
|---|---|
| See the effect before saving | **Preview** / [`flags.dry_run`](../reference/api/flags/flags.dry_run.md): the diff and the before/after value for sample users |
| Not overwrite a colleague's edit | `expected_version` on `flags.update`: a stale editor gets `conflict` |
| Explain why | [`flags.set_state`](../reference/api/flags/flags.set_state.md) takes a `comment` kept in the history |
| Undo | **History**: [`flags.list_revisions`](../reference/api/flags/flags.list_revisions.md), [`flags.restore_revision`](../reference/api/flags/flags.restore_revision.md), [`flags.diff`](../reference/api/flags/flags.diff.md) |
| Promote staging to production | [`flags.copy_state`](../reference/api/flags/flags.copy_state.md) copies the whole state between environments |
| A second pair of eyes | require approval for `flags:write` on the environment: changes wait for another member (turning a flag off never waits) |
| Change at a set time | [`flags.schedule_change`](../reference/api/flags/flags.schedule_change.md), up to a year ahead |

### Gradual rollouts

A rollout plan raises a rule's percentage for you
([`flags.set_rollout_plan`](../reference/api/flags/flags.set_rollout_plan.md)):

```json
{"plan": {"mode": "steps", "steps": [
  {"after_ms": 0, "rollout": 5000},
  {"after_ms": 86400000, "rollout": 25000},
  {"after_ms": 172800000, "rollout": 100000}
], "business_hours": {"tz": "Europe/Rome", "days": [1, 2, 3, 4, 5], "from": "09:00", "to": "17:00"}},
 "guards": [{"metric": "purchase", "action": "pause", "max_relative_decrease": 0.05}]}
```

`mode: "linear"` adds a fixed step on a timer instead (`from`, `to`, `step`, `every_ms`). Guards watch a metric and
pause or roll back when it gets worse. A manual change to the rule, removing it or the kill switch pauses the
plan; pause, resume, advance and cancel it from the flag page or the Ops.

### Per-user overrides

Serve one user a chosen variant, for support or QA
([`flags.set_user_override`](../reference/api/flags/flags.set_user_override.md), optionally with a TTL). Overrides
apply only while the flag has `allow_user_overrides` in that environment, which makes Ket evaluate it.

## Cleaning up

[`flags.stale_report`](../reference/api/flags/flags.stale_report.md) sorts flags by lifecycle:

| Status | Means |
|---|---|
| `new` | created in the last 7 days |
| `launched` | production served one variant to ≥ 99.9 % for 14 days, unchanged for 14 days |
| `inactive` | not evaluated or exposed anywhere for 30 days |
| `expired` | a temporary flag past `expires_on` |
| `stale` | temporary and launched, inactive, expired or removed from code |
| `active` | anything else |

Upload where flag keys appear in your code from CI with
[`flags.upload_code_refs`](../reference/api/flags/flags.upload_code_refs.md) (repo, branch, commit, and
`{flag_key, path, line}` per reference). A stale flag with no reference left is `safe_to_archive`. An archived flag
keeps serving its last value for 30 days, so old app builds do not break.

## Flags in scripts

| Script API | Does |
|---|---|
| `ctx.user.flags.evaluate(key)` | the flag's value for the hook's user |
| `ctx.user.flags.get / set / clear` | that user's override (`flags.set_user_override`) |
| `flags.get(key, user)` | a value read for any user |
| `flags.flag(key).setState({enabled, rollout, comment})` | the kill switch or a rollout change; needs `allow_script_control` on the flag |
| `flags.flag(key).rollout()`, `.schedule(patch, {at})` | rollout plans and scheduled changes |
| `flags.flag(key).evaluate = async (ctx) => …` | the `flags.evaluate:<key>` hook: return a variant to override the result |

The evaluate hook runs only for flags with `hook_enabled`, on every evaluation by Ket. It must answer within
20 ms, else the normal result stands.

## Branch flags

A flag of type `branch` routes scripts to a git branch deployment: a branch name per rule, so a QA user runs the
scripts of `feature/x` while everyone else runs `main`. Branch flags are never client-visible and changing them
also needs `scripts:deploy`.

## Troubleshooting

| Symptom | Check |
|---|---|
| Always the default value | The flag is on in *this* environment; the key matches; the browser key's flag is `client_visible`; `flags.ready()` resolved before the read. |
| `NEEDS_REMOTE` or `REMOTE_TIMEOUT` | The flag is evaluated by Ket. Use `evaluateAsync`, or remove the server-only data from its rules. |
| Different values on two servers | Both have the same rules version (`fv`) and the same context. A missing `props` key reads as `null`. |
| A rule never matches | Run **Explain** for the user: a run-time error in a rule (`null < 5`) makes it not match. |
| `conflict` on save | Someone saved first. Reload and apply your change again. |
| `approval_required` | The environment requires a second member for flag changes. |

More in [troubleshooting](troubleshooting.md#flags).
