# Test a script

Every test runs your code as a **dry run**: reads work, writes are recorded as "would do" and never applied. (A test
of an [external script](external-scripts.md#test-it) runs the real workflow.) You can test in three places, which share the same runtime and rules:

| Where | Runs | Use it for |
|---|---|---|
| The dashboard's **Test** panel | on the server's sandbox, against the environment | trying code before you deploy, replaying a real invocation |
| `ket scripts test` with `@ket/script-test` | in a local workerd on your machine | unit tests in your repository and CI |
| [`scripts.test`](../reference/api/scripts/scripts.test.md) and [`scripts.test_cases`](../reference/api/scripts/scripts.test_cases.md) | on the server, through the API, MCP or the agent | automation, many cases at once |

```ts
// scripts/welcome.test.ts
import { test } from "node:test";
import { expect, fixtures, invoke, kv } from "@ket/script-test";

test("signup marks the user welcomed", async () => {
  const r = await invoke("events.trigger:signup", fixtures.event("signup"));
  expect(r.status).toBe("ok");
  expect(kv.get("usr_local000001", "welcomed")).toBe(true);
});
```

## The Test panel

Open a script, then the **Editor** tab. The **Test** panel sits beside the code.

1. **Code**: **Editor (unsaved)** builds what is in the editor into a version (never deployed); **Deployed in
   &lt;env&gt;** runs the live version.
2. **Hook**: one of the hooks the code registers, such as `events.trigger:signup` or `crash.report`.
3. **Reads**: **Mocks** answers every read from the mocks you give; **Live reads (writes never happen)** reads the
   environment's real data.
4. Pick the input:
   - **Fixture**: a `ctx` as JSON. Start from the hook's example and edit it.
   - **Replay**: a **captured invocation id** (`inv_…`) replays exactly what a real invocation received, or **rebuild
     from event id** builds the `ctx` from a stored event and the user as they are now.
5. **Mocks (JSON)**: `kv {key: value}`, `connectors {name: rows}`, `fetch [{url, status, body}]`,
   `ops {op: data}`.
6. **Run test**.

**Generate with AI** drafts the fixture, the mocks or both from the hook's types and your code
([`scripts.generate_test_input`](../reference/api/scripts/scripts.generate_test_input.md)); you accept or
discard the proposal.

The result shows:

| Section | What it holds |
|---|---|
| **Result** | the status and the return value |
| **Effects** | the effects the handler applied (`{"t": "crash.set_priority", "v": 5}`) |
| **Would do (not performed)** | each write: KV changes with old and new value, triggered events, fetches with method and URL, enqueued jobs |
| **Logs** | the invocation's log lines |
| **Bridge calls** | every call to Ket's data with its duration and outcome |
| **Matches the original** | for a replay: whether status, result and effects match what the real invocation did, beside the **Original output** |

### What a test may do

- Writes never happen: KV, events, user properties, computed values, flag changes, jobs, offers, journeys,
  messages and model calls become would-do entries that answer a plausible success.
- No request leaves Ket: every `fetch`, `GET` included, is a would-do entry. It answers the first `fetch` mock whose
  URL prefix (and method, when given) matches, else an empty `200`.
- With **Mocks**, a read that no mock answers fails with `unavailable`; `ctx.config` still holds the real config
  vars. With **Live reads**, reads hit the environment's data.
- Connectors are read-only, whatever the script was granted.
- `secrets.get` never reads the vault in a test. It answers from `mocks.secrets` (`{name: value}`), else fails with
  `unavailable`. Secret refs in `utils.fetch` are substituted as usual.
- Capabilities and the hook's rules are checked as in production: a call the deployed script could not make fails
  here too.

### Captured invocations

Ket keeps the `ctx` of every invocation that ended in `error`, `timeout`, `killed`, `effect_rejected` or
`invalid_result`, in every environment, for 7 days. Successful invocations are captured at 1 % outside
production and not at all in production; change the share per environment in **Script settings → Invocation
capture** ([`script_settings.update`](../reference/api/scripts/script_settings.update.md)). In the
**Invocations** tab, **Replayable** marks invocations you can replay, and an invocation's drawer has **Replay**
and **Run a test**.

PII-tagged user properties are masked in captures unless the script holds the `pii` capability, and masked again
for members without `pii:read`.

## Test from the API

`scripts.test` runs one hook once:

```sh
curl -X POST "$KET/api/v1/environments/$ENV/scripts/test" \
  -H "authorization: Bearer $KET_TOKEN" -H "content-type: application/json" \
  -d '{
    "script": "crash-alerts",
    "hook": "crash.report",
    "fixture": {"client": "server", "crash": {"fullContent": "boom"}},
    "bridge": "mock",
    "mocks": {"fetch": [{"url": "https://discord.com/api/webhooks/", "status": 204}], "secrets": {"alertsWebhook": "https://discord.com/api/webhooks/1/x"}}
  }'
```

| Input | Meaning |
|---|---|
| `script`, `version_id` or `version_key` | the deployed handler of a script (add `canary: true` for its canary), or a specific version |
| `hook` | the hook id; default the replayed invocation's |
| `fixture` | the `ctx` to invoke with |
| `from` | `{inv_id}` (exact replay) or `{event_id}` (rebuild from a stored event) |
| `bridge` | `mock` or `live_read` |
| `mocks` | `kv`, `connectors`, `fetch` (URL prefix, method, status, headers, body), `ops`, `secrets` |
| `deadline_ms` | a custom deadline |

The answer has `status`, `result`, `effects`, `would_do`, `logs`, `spans` and the wall time; a replay adds
`original` and `matches`.

`scripts.test_cases` runs a version against many cases and summarizes them: `sample` (the last `n` stored events
of the hook's event, `events.trigger` hooks), `recorded_invocations` (captured invocations replayed exactly) or
`fixtures` (a list of `ctx` objects). It returns passed, errored and timed-out counts, effects and would-do
grouped with samples, and up to 20 failures with their logs. The agent runs it before it proposes a deploy, and
deploys only after at least one case passed and none errored.

## Test cases in the repository

Put `ket.tests.json` into a script's folder and Ket runs its cases whenever a commit on the project's [git forge](../guides/git-forge-primary.md#checks-on-the-forge) changes that script. The result is the `ket/test` check on the commit or pull request.

```json
{
  "cases": [
    {
      "name": "welcomes new users",
      "hook": "events.trigger:signup",
      "ctx": { "event": { "name": "signup", "props": { "plan": "pro" } }, "user": { "id": "u1", "props": {} } },
      "mocks": { "kv": { "visits": 1 } },
      "expect": { "would_do": [{ "op": "kv.set", "key": "greeted" }] }
    }
  ]
}
```

| Field | Meaning |
|---|---|
| `hook`, `ctx` | required; as `hook` and `fixture` of `scripts.test` |
| `name` | shown when it fails |
| `mocks`, `deadline_ms` | as for `scripts.test`; the bridge is always `mock` |
| `expect.status` | default `ok` |
| `expect.result` | what the result must hold; it may have more keys |
| `expect.effects`, `expect.would_do` | each entry must match one of the case's |

Up to 200 cases per script ([`KET_GIT_TEST_MAX_CASES`](../reference/env-vars.md#ket_git_test_max_cases)), and `test_timeout_s` of the git source (120 s) for all of a commit. External and Elixir scripts are skipped.

## Test locally with `@ket/script-test`

`@ket/script-test` runs your scripts in a local workerd, the same runtime and script API build as the server,
with Node's built-in test runner. `ket init` adds it to `package.json`.

```sh
npx ket scripts test          # every *.test.ts under scripts/
npx ket scripts test welcome  # test files whose path contains "welcome"
```

Each test file runs in its own Node process. `foo.test.ts` tests `foo.ts`; a test inside `scripts/<slug>/` tests
that script's entry. `ket scripts test` also installs `test`, `describe`, `beforeEach`, `expect` and the other
test functions as globals, so test files may skip those imports.

### `invoke`

```ts
import { test } from "node:test";
import { expect, fixtures, invoke, mockFetch } from "@ket/script-test";

test("a server crash pages Discord", async () => {
  const discord = mockFetch({ "https://discord.com/api/webhooks/*": { status: 204 } });
  const r = await invoke("crash.report", fixtures.crash({ client: "server" }), {
    secrets: { alertsWebhook: "https://discord.com/api/webhooks/1/x" },
  });
  expect(r.status).toBe("ok");
  expect(r.effects).toContainEqual({ t: "crash.set_priority", v: 5 });
  expect(discord.calls).toHaveLength(1);
});
```

`invoke(hook, ctx?, options?)` runs one hook id (`crash.report`, `events.trigger:signup`,
`ai.onRequest.initialPickModel`, `….background`) and resolves to:

| Field | What it holds |
|---|---|
| `status` | `ok`, `error`, `timeout` or `effect_rejected`; an exception in the handler is `error`, never a rejection |
| `result` | the return value |
| `effects` | the applied effects |
| `logs` | `{level, msg, attrs}` lines |
| `error` | `{name, message, code, stack}` when it failed |
| `fetches` | every `fetch` and webhook helper call |
| `triggered` | every `events.trigger` call |
| `would_do` | writes, in dry run |
| `ops` | every bridge call the invocation made |

Options: `script` (the entry path; default the file `ket scripts test` pairs with the test), `secrets`, `config`,
`models`, `clients`, `flags`, `fetch`, `connectors`, `ops`, `dryRun`, `deadlineMs` and `env`.

### Fixtures

`fixtures` builds a valid `ctx` for each context type; every builder takes overrides that are deep-merged:

| Builder | Hooks |
|---|---|
| `fixtures.event(name, over)` | `events.trigger:<name>` |
| `fixtures.user(over)` | the `user` of any ctx: id `usr_local000001`, app id `user-1`, `verified: true` |
| `fixtures.crash(over)` | `crash.*` |
| `fixtures.aiRequest(over)`, `fixtures.aiResponse(over)`, `fixtures.conversation(over)` | `ai.*` |
| `fixtures.feedback(over)` | `feedback.*` |
| `fixtures.schedule(name, over)`, `fixtures.job(name, args, over)` | cron schedules and jobs |
| `fixtures.http(method, url, over)`, `fixtures.webhook(name, body, over)`, `fixtures.compute(key, over)` | routes, incoming webhooks, computed values |
| `fixtures.for(hook, over)` | the right builder for any hook id |

### Mocks and state

| Function | What it does |
|---|---|
| `mockFetch({ "https://api.example.com/*": { status: 200, body: "…" } })` | answers matching fetches; `.calls` lists what matched. Unmocked fetches fail. |
| `mockConnector(name, handlers)` | answers `utils.app.db(name)`: an operation (`get`, `sql.query`, …) → a value or a function of the payload |
| `mockOp(op, answer)` | answers any other bridge op (`ai.smart_decide`, `users.get`, `jobs.enqueue`, …); `ket_peers.op:<peer>:<op>` answers one Op of a [connected Ket](../guides/ket-to-ket.md#use-it-from-a-script) |
| `mockKv({ [user]: { key: value } })`, `kv.get(user, key)`, `kv.set(…)`, `kv.all(user)` | seed and read the local User Store |
| `configure({ … })` | defaults for every invoke of the file: `script`, `root`, `secrets`, `config`, `models`, `clients`, `flags`, `passthrough` |
| `reset()` | clears the User Store, computed values, users and every mock |

The local User Store behaves like the real one: compare-and-set updates, `incr` and idempotency keys, so an
invocation replayed with the same `ctx.invocation.idempotencyKey` changes nothing the second time. Without
`configure`, the runtime reads `dev` from your `ket.config.ts` and secrets from `.env.local`.

`expect(value)` has `toBe`, `toEqual`, `toMatchObject`, `toContain`, `toContainEqual`, `toHaveLength`, `toMatch`,
`toBeTruthy`, `toBeFalsy`, `toBeNull`, `toBeUndefined`, `toBeDefined`, the number comparisons and `toThrow`.

### What runs differently on your machine

- Deadlines: each hook gets its real default deadline, but at least 2 seconds, because a cold isolate on a laptop
  is slower. Pass `deadlineMs` to test the real budget.
- `utils.smartDecide` picks the first candidate unless you mock `ai.smart_decide` (or set `KET_DEV_AI=remote` in
  `ket dev`).
- The hook output cache (`hook({ deps })`) is a server feature: locally the handler always runs, with the same
  read-only rules.
- Unknown bridge ops answer `unavailable` unless you mock them.

### In CI

```yaml
- run: npm ci
  working-directory: ket
- run: npx ket scripts test
  working-directory: ket
- run: npx ket scripts deploy welcome --env staging --wait
  working-directory: ket
  env:
    KET_TOKEN: ${{ secrets.KET_TOKEN }}
```

`ket scripts test` exits non-zero when any test file fails. The tests need no Ket server.

## Replay from the terminal

```sh
npx ket scripts replay inv_… --env production          # on the server, against the deployed version
npx ket scripts replay inv_… --env production --local  # the captured ctx against your working copy
npx ket scripts replay evt_… --env staging             # rebuild the ctx from a stored event
```

## Next

- [Debug a script](debugging.md): find the invocation to replay.
- [Deploy a script](deploying.md): canaries catch what tests miss.
- [Recipes](../recipes/README.md): every recipe comes with its tests.
