# 18 — Script testing for every entry point, and jobs as crons

Status: v1 plan · 2026-12-01. Owner ruling R-37 (10-decisions Part 2). Roadmap track **K** (09, #364–#372). This file is binding for the script editor's Test panel (entry-point discovery from unsaved code, per-kind inputs, "build ctx from", run options, saved test cases, the agent tab and the results), the test fields of the hook catalog, cron schedules that run jobs (in code and from the dashboard) and the schedule views of the Jobs page. Where it disagrees with 03 §6.2 (`schedules.cron:<name>`, `jobs.run:<name>`), 03 §10 (cron paths), 03 §14.4 (test harness), 07 §5.9 (test cases) or 08 §2.4 (test runner panel), this file wins; those sections point here.

Owner requests (2026-12-01): "plan making that sidebar allow testing jobs and other script features" (the Test sidebar of the script editor, with a script that registers `jobs.job("crash-alert").run` and reads `ctx.job.args`) and "Also allow jobs to be ran as crons".

Planned names (hook families not in `hooks.json` yet, new script-API members) are written without code spans or in `ts nocheck` blocks, as 17 does, so `plan-registry`, `plan-types` and `hooks-dts` stay green (§14).

## 1. Goals and non-goals

Goals

- **T1 Every entry point is testable.** The Test panel lists every handler of the code in the editor, saved or not: hooks of every family (built, G, J, K and R-38 families as they land), jobs, cron schedules, job schedules, HTTP routes, incoming webhooks, computed keys, flags, policies, AI hooks, crash and feedback hooks.
- **T2 The right input for each kind.** A form generated from the hook's ctx type (job args, a fire time, an HTTP request, a signed webhook, a user, an event, an AI request, an issue…), with a JSON toggle that edits the same value.
- **T3 Real data in one click.** The ctx can be built from a fixture, a captured past invocation or a real entity of the env.
- **T4 Safe by default, real when asked.** Dry run is the default; reads can be live or mocked; deployed jobs and schedules can be run for real behind a confirmation and the deploy permission.
- **T5 Tests version with the code.** Saved test cases are files in the script's directory of the project repo, run by "Run all", by `scripts.test_cases`, by the CLI and by `@ket/script-test`.
- **T6 Jobs as crons.** A job runs on a schedule declared in code (`jobs.job(name).cron(…)`) or added in the dashboard, with args, time zone, catch-up and an overlap policy; exactly one run per fire across nodes.

Non-goals

- No new runtime path: every test run goes through `scripts.test` / `scripts.test_cases` on the sandbox pool (03 §14.4); "run for real" goes through the existing Ops (`jobs.enqueue`, `script_schedules.run`).
- No load testing from the panel (owner rule: no benchmarks unless asked).
- `schedules.cron:<name>` stays as it is; job schedules are an addition, not a replacement.

## 2. What exists today

| Piece | Where | Gap |
|---|---|---|
| Test panel: Fixture / Replay tabs, Code (Editor unsaved / Deployed), Hook field, Reads (Mocks / Live), ctx fixture, Mocks, AI wand | `apps/web/src/components/scripts/test-panel.tsx` | hooks come from `manifestHooks(lastBuild)` (`apps/web/src/lib/scripts.ts`), i.e. the **last saved** build, so an unsaved `jobs.job("crash-alert")` is missing; the fixture default is an event `{"event": {"name": "signup", "props": {}}}` whatever the hook; no per-kind input |
| Op `scripts.test` (dry run, `would_do`, mocks, `bridge: mock \| live_read`, `fixture`, `from.inv_id`, `from.event_id`, version by key, id or deployed handler) | `server/lib/ket/ops/scripts/observability.ex`, `Ket.Scripts.Replay` | `source` is still refused ("needs the build pipeline (#52)") although #52 is built; no per-kind harness (signatures, HTTP response, job decision) |
| Op `scripts.test_cases` (sources `sample`, `recorded_invocations`, `fixtures`) | `server/lib/ket/ops/scripts/authoring.ex`, `Ket.Scripts.TestCases` | no UI; no saved cases; no assertions beyond ok/error |
| Op `scripts.generate_test_input` (AI wand: ctx, mocks) | 08 §2.9, #174 | not kind-aware, no assertions |
| `@ket/script-test` (local workerd runner with fixtures, mocks and a small expect) | `packages/script-test` | its fixture format is not shared with the dashboard |
| Hook catalog with `ctx_schema` (the d.ts interface name), `keyed`, `request_path`, `always_durable` per family; 41 built families | `Ket.Scripts.HookCatalog` → `packages/script-types/hooks.json` | no test input schema, no example ctx |
| Cron schedules: `schedules.cron(name, expr, {timezone}).run = hook({catchUp}, fn)`, minute tick, `script_schedules` rows synced from the registry, unique `schedule_key`, CAS on `next_run_at`, catch-up ≤ 100 per tick, DST rules | `Ket.Scripts.Schedules`, `Ket.Scripts.Jobs.Cron`, 03 §6.2, §10 | a schedule runs only its own hook; it cannot run a job with args; no dashboard-made schedules |
| Ops `script_schedules.list \| update \| run` (update = the enabled toggle) | `server/lib/ket/ops/scripts/schedules.ex` | no create, delete, edit of cron/args, preview |
| Jobs: `jobs.job(name).run`, `jobs.enqueue(name, args, {delayMs, runAt, uniqueKey, maxAttempts, user})`, `JobContext.job {id, name, args, enqueuedAt}`, `ctx.invocation.attempt`, backoff `min(2^n·5, 3600) + rand(5)` s, dead letters | 03 §6.2, §10.2, `packages/script-types/index.d.ts` | no args schema, no `maxAttempts` on the job, no schedule info in the ctx |
| `/jobs` page: script cron schedules (pause, resume, run now) and dead letters | `apps/web/src/routes/$org.$project.$env.jobs.tsx` | no jobs list, no next runs, no "Add schedule" |

## 3. Entry points

### 3.1 What an entry point is

An entry point is one handler registration of a script, identified by its hook id (03 §6.1 grammar `<family>[.background][:<key>]`): `jobs.run:<name>`, `schedules.cron:<name>`, `http.route:<M> <path>`, `webhooks.receive:<name>`, `computed.compute:<key>`, `flags.evaluate:<key>`, `events.trigger:<name>`, `policies.target:<policy>`, `policies.decide:<policy>`, `ai.onRequest.beforeSend`, `crash.report`, `feedback.submitted`, `dataset.preprocess` and every other family of `hooks.json`, plus the **job schedules** of §11 (an entry point of their own that runs `jobs.run:<job>` with the schedule's args). Families that land later (G: journeys.node and messaging.provider.send / messaging.provider.callback, rows #213/#219 on `plan/g`; J: the search and tool-call families of 16 §5–§6; K: the 82 families of 17 §5; R-38: ui.props, 19 §8) become entry points automatically through the catalog, with no panel change.

### 3.2 Discovery from the editor's code

- New Op `scripts.entry_points` (`scripts:read`, environment scope, `dry_run`): input `{env_id, script?, files, entry, runtime}` (the editor's working set, unsaved) or `{env_id, version_id}`. It runs the first two build steps of 03 §9.2 (esbuild bundle with the pinned deps of the script's lock, no `script_versions` row) and the manifest extraction on a sandbox workerd process, and returns per handler: `hook`, `family`, `key`, `variant` (`sync` / `background`), `group` and `icon` (from the catalog, §4), `label` (the key, the route, the job name), `schedule` (cron handlers and job schedules: `cron`, `timezone`, `catchUp`, `args`, `next` = the next 3 fire times), `job` (`argsSchema`, `maxAttempts`, `overlap`), `deployed` (a handler with this hook id of this script is live in the env, and its version key) and the test fields of §4 (`test_kind`, `test_input`, `test_example`). Build or manifest errors return `diagnostics` and no list.
- Cost: the result is cached by the sha256 of `(files, entry, lock, api_version)` in the node's ETS for 1 h and the bundle in `BundleCache`, so a later "Run" of the same code reuses the bundle (`scripts.test` with `source` hits the cache, §3.3). Extraction has the build's 10 s timeout and its sandbox limits; at most 2 concurrent extractions per member (`429 rate_limited` beyond).
- Elixir scripts (`runtime: "elixir"`): the handler list comes from the compiled module's `hooks/0` (03 §13) through `script_versions.create` in draft mode; their schedules keep 03's limitation (no Elixir schedule declaration yet).
- The editor calls it 800 ms after the last edit while the Test tab is open, and on save. While a build fails the panel keeps the last good list, marked "stale" with the first diagnostic; a removed handler that a saved case targets shows the case under "Orphaned".

### 3.3 `scripts.test` runs the editor's code

`scripts.test` accepts `source` (the field exists; today it answers `unavailable`) as `{files, entry}`: the Op builds through the same cached path as §3.2 and runs the result as an undeployed version with the manifest's capabilities, as `scripts.test_cases` already does for `version_id` (`live_read_undeployed`). The panel stops creating a `script_versions` row per run (`build()` today): "Editor (unsaved)" sends the files, "Deployed" sends `script`.

### 3.4 Picker

- One combobox grouped by catalog `group` (Events, Users & cohorts, Jobs & schedules, HTTP & webhooks, Flags & experiments, Computed, AI proxy, AI search & tools, Crashes & feedback, Messaging & journeys, UI, Data & datasets, Platform), each item with its `icon` (lucide name from the catalog), the label, a role badge (17 §3.1) and a "deployed" dot. Type to filter over id, label and key; arrows, Enter; selected item grouped at the top on open (Linear picker rule, DESIGN.md).
- The panel opens on the handler under the cursor in the editor (the registration nearest the caret), else the first entry point. The URL keeps the chosen hook (`?test=<hook id>`).
- An "All entry points" view lists every entry point with its saved cases and their last results (§8).

## 4. Catalog test fields (added to `Ket.Scripts.HookCatalog`, exported to `hooks.json`)

| Field | Values | Meaning |
|---|---|---|
| `group` | one of the §3.4 groups | picker grouping and docs grouping |
| `icon` | a lucide icon name | picker and Jobs page icon |
| `test_kind` | `event`, `job`, `schedule`, `http`, `webhook`, `user_context`, `ai_request`, `ai_response`, `crash`, `feedback`, `entity`, `raw` | which form of §5 the panel shows and which harness `scripts.test` runs |
| `test_input` | JSON Schema (draft 2020-12 subset: object, string, number, integer, boolean, array, enum, const, oneOf, `format: date-time \| uri \| email`, `x-ket-picker: user \| event \| issue \| occurrence \| feedback \| ai_request \| flag \| webhook_endpoint \| dataset`) | the form's fields; written in HookCatalog next to `ctx_schema`, generated into `hooks.json` by `mix ket.gen.hooks` |
| `test_example` | a JSON value valid against `test_input` | the default input; it must also produce a ctx that type-checks against `ctx_schema` |
| `entity` | `event`, `user`, `issue`, `occurrence`, `feedback`, `ai_request`, `conversation`, `flag`, `webhook_delivery`, `dataset`, `null` | the real entity "Build ctx from" (§6) offers for this family |

**Check.** New CI script `scripts/ci/hook-test-inputs.mjs`, run by the plan-checks workflow after `hooks-dts`: every family in `hooks.json` has `group`, `icon`, `test_kind`, `test_input` and `test_example`; the example validates against the schema; the ctx the harness builder of its `test_kind` makes from the example (a pure function shipped as `packages/script-types/test-ctx.mjs`) type-checks against the family's `ctx_schema` with `tsc --strict --noEmit` (the way `plan-types` compiles snippets); the deliberately broken fixture in `scripts/ci/test/checks.test.mjs` fails it. A family cannot land in `hooks.json` without its test fields, so every G, J, K and R-38 family carries them from the row that builds it (§4.1).

### 4.1 Test kinds of the planned families

Rows that build these families add the fields; the kinds are fixed here so the forms exist before them.

| Families (where planned) | `test_kind` | Input |
|---|---|---|
| ingest, users, groups, cohorts, sessions, computed (17 §5.1, §5.2, §5.13) | `event`, `user_context` or `entity` | an event, a user, a group, a cohort membership diff |
| flags, experiments, policies (17 §5.3) | `user_context` (evaluate, enrichContext, bucketKey, rolloutGuard), `entity` (changed, concluded, halted) | user + context; a flag change |
| AI requests and responses (17 §5.4), J search and tool-call families (16 §5–§6) | `ai_request`, `ai_response` | a body from the request log or built; for tools: a tool call; for search: a query and results |
| crashes, feedback, surveys (17 §5.5) | `crash`, `feedback` | an issue, an occurrence, a feedback item, a survey response |
| messaging, journeys, offers, links (17 §5.6), G's journeys.node and messaging.provider.send / callback | `entity` (delivery, enrollment), `raw` (provider callback body) | a message + recipient; a journey enrollment and node settings; a provider callback request |
| webhooks in and out, scripts, jobs, git, members, audit, platform events (17 §5.7, §5.9, §5.10, §5.13) | `webhook` (verify), `entity` | a signed request; a deployment, push, member or audit row; an outbound event envelope |
| reports, insights, dashboards, integrations, alerts, backups, traces (17 §5.11, §5.12) | `entity` | a report run, an anomaly, an import batch, an incident, a backup, a request trace |
| `dataset.preprocess` (built, #362) | `entity` | a dataset and a batch range |
| R-38's ui.props (19 §8) | `user_context` | a user and the UI's trigger context |

## 5. Per-kind input forms

The form is generated from `test_input` (fields in schema order, `x-ket-picker` fields as pickers, nested objects as fieldsets, arrays as repeatable rows); a "JSON" toggle shows the same value as JSON (Monaco, schema-validated, with completion), and switching back keeps it. Rarely used fields sit behind "+ More fields" until set (DESIGN.md "Have an opinion").

| `test_kind` | Form | What the harness does | Extra result |
|---|---|---|---|
| `job` (`jobs.run:<name>`, job schedules) | **args** as a form from the job's `args` schema (§11.1), else JSON; **attempt** (1..max) and **max attempts** (default the job's `maxAttempts`, else 20); **user** (picker, optional); **unique key**; **enqueued at** | builds `JobContext` with `job {id: "test", name, args, enqueuedAt, attempt, maxAttempts, schedule}` and `ctx.invocation.attempt`; validates args against the schema first (an invalid arg is a form error, not a run) | **Decision**: `completed`, `retry` (the next attempt and its backoff, "attempt 3 of 20 in ~45 s"), `discard` (last attempt failed → dead letter) or `snooze` / `cancel` when the job returns one; **Enqueued**: the `jobs.enqueue` calls in `would_do` with name, args and options, each with "Test this job with these args" (opens that job's entry point with the args filled) |
| `schedule` (`schedules.cron:<name>`) | **fire time** (default the next occurrence) and **time zone** (default the schedule's), the next 5 fire times listed live, **catch-up run** toggle (the fire time is in the past, as a backfilled occurrence) | builds `ScheduleContext` with `schedule {name, cron, scheduledAt}` | the fire time in the schedule's zone and in UTC, DST notes |
| `http` (`http.route:<M> <path>`) | **request builder**: method (fixed by the key), path with the route params filled (`/x/:id` → a field per param), query rows, header rows, body with content type (JSON, form, text, binary from a file ≤ 1 MB), auth (none, a publishable or secret key of the env) | runs the route as the edge would (`/c/v1/fn/<script>/<path>`): CORS, rate limit and auth checks reported, not enforced | **Response viewer**: status, headers, body (pretty / raw / preview for HTML and images), size and wall time; **Copy as curl** to the real URL of the env (`https://<host>/c/v1/fn/<script>/<path>` with the headers and body; secret keys replaced by a `$SECRET_KEY` shell variable) |
| `webhook` (`webhooks.receive:<name>`) | **endpoint** (the env's `whk_` bound to the name), **raw body**, header rows, **signing preset** from the endpoint's scheme (`standard_webhooks`, `stripe`, `github`, `gitlab`, `gitea`, `slack`, `shopify`, `twilio`, `jwt`, `basic`, `hmac`, 03 §10) that signs the body **on the server with the endpoint's secret** (the secret never reaches the browser), an **invalid signature** toggle (wrong secret, stale timestamp, missing header) | runs `Ket.Webhooks.verify_incoming/4` first; a rejected request returns the reason and the status the edge would answer (401) without invoking the hook; an accepted one invokes it with the persisted-request ctx | verification result (scheme, timestamp skew, which check failed) |
| `user_context` (`computed.compute:<key>`, `flags.evaluate:<key>`, `policies.target:<policy>`, `policies.decide:<policy>`, user-scoped families) | **user** picker (search by id, app id, email for members with `pii:read`; recent users; the env's test users), **context** overrides (props, device, app, geo) as rows; computed: route **params**; flags: the **flag** and its current rules shown read-only | builds the ctx through the call site's builder (`Ket.Scripts.HookUser`, the flag evaluator, the policy target builder) | flags: the variant the whole evaluation would serve with this result; computed: the cached value it would replace and its TTL |
| `event` (`events.trigger:<name>`, `events.transform`, event-driven families) | **a real event** (search the env's events of that name, last 20 listed) or **a built one**: name (fixed by the key), props as a form from the tracking plan's definition when there is one, else rows; time, user | builds the ctx from the stored event or the built one, as `from.event_id` does | `events.transform`: the event as stored after the rewrite, a diff view |
| `ai_request` (`ai.onRequest.*`, `ai.provider.convertRequest:<slug>`, `ai.conversation.*`) | **from the request log** (`ai_requests.list` picker, filtered by model, key, status) or **built**: model, Chat Completions body (messages, tools, params), key, user | builds the AI ctx at the hook's lifecycle stage (04 §7.1) | the route trace from this hook to the upstream call; the upstream body for converters |
| `ai_response` (`ai.onResponse`, `ai.provider.convertResponse:<slug>`, `ai.provider.convertStream:<slug>`, `ai.provider.convertError:<slug>`) | a logged request with its response, or a built upstream response / stream chunks / error | as above, after the upstream call | client-format output in all four formats (04) |
| `crash` (`crash.*`) | **an issue** or **an occurrence** picker | builds the crash ctx from the stored occurrence | grouping fingerprint after `crash.beforeGroup` |
| `feedback` (`feedback.*`) | **a feedback item** or **a survey response** picker | builds the feedback ctx | — |
| `entity` | the family's `entity` picker | the call site's ctx builder for that entity | — |
| `raw` | JSON only | ctx as given | — |

Every form has "Reset to example" (the catalog `test_example`) and "Generate" (the agent, §9).

## 6. Build ctx from

A segmented control above the form: **Fixture** (the form / JSON, or a saved case), **Past invocation** (a list of captured invocations of this hook in the env, `script_invocations.list` filtered by hook, status and time, with their ctx; replays are exact and compared with what the invocation returned, as `from.inv_id` does today), **Real entity** (the `entity` picker of §4). The Replay tab of today becomes "Past invocation".

`scripts.test` input `from` gains `entity: {kind, id}` beside `inv_id` and `event_id` (`event_id` stays as an alias of `{kind: "event"}`). The server rebuilds the ctx with the call site's builder for that entity "as of now" and returns the built ctx in `ctx` so the panel can show and edit it ("Edit as fixture" copies it into the form).

## 7. Run options

| Option | Default | Meaning |
|---|---|---|
| Mode **Dry run** | on | writes (`kv`, `events.trigger`, `jobs.enqueue`, `net.fetch` with a non-GET method, Ops with side effects) are captured in `would_do`, never applied (03 §14.4) |
| Reads **Mocks** / **Live** | Mocks for fixtures, Live for past invocations and real entities | `bridge: mock \| live_read`; Live reads the env's real data with the caller's permissions, never wider |
| **Mocks** editor | the catalog example's mocks | `kv`, `connectors`, `fetch`, `ops` answers (03 §14.4 shape); a "Record from live" button runs once with live reads and saves what was read as mocks |
| Code **Editor (unsaved)** / **Deployed** / **Canary** | Editor | `source` / `script` / `script` + `canary` |
| **Deadline** | the hook's default | `deadline_ms` |
| **Run for real** | off; shown only for a **deployed** job or schedule entry point and a member with `scripts:deploy` | job: `jobs.enqueue` with the form's args and options (run now or at a time); schedule: `script_schedules.run`. A confirmation names the env, the script version that will run (the deployed one, never the editor's), the args, and "this applies its writes"; protected envs (03 §21.4) also require typing the env slug. Audited as the underlying Op. The result tab follows the real invocation live (`script_invocations.get`) |

## 8. Saved test cases

### 8.1 Files in the repo

A case is a JSON file in the script's directory: `scripts/<slug>/tests/<entry>/<case>.json`, where `<entry>` is the hook id made path-safe (`jobs.run:crash-alert` → `jobs.run--crash-alert`, `http.route:GET /x/:id` → `http.route--GET--x--_id`) and `<case>` a slug. Cases version, branch, review and deploy with the code; the build ignores `tests/**` (03 §9.2 bundles from the entry, and the 200-file / 1 MB limits count source files only).

```json
{
  "$schema": "https://<host>/schemas/script-test-case.v1.json",
  "entry": "jobs.run:crash-alert",
  "name": "retries after a Slack 500",
  "input": { "args": { "issueId": "iss_example" }, "attempt": 2, "maxAttempts": 5 },
  "from": null,
  "bridge": "mock",
  "mocks": { "fetch": [{ "url": "https://hooks.slack.com/", "method": "POST", "status": 500 }] },
  "expect": {
    "status": "error",
    "decision": "retry",
    "would_do": { "contains": [{ "op": "net.fetch", "method": "POST" }] },
    "logs": { "contains": ["slack 500"] },
    "max_wall_ms": 500
  }
}
```

`expect` keys: `status`, `result` (deep partial match; matchers `{"$any": true}`, `{"$regex": "…"}`, `{"$gt"|"$gte"|"$lt"|"$lte": n}`, `{"$len": n}`), `effects` and `would_do` (`contains` / `equals` / `none`), `enqueued` (job calls), `decision` (jobs), `response` (`status`, `headers`, `body` with the same matchers; HTTP), `verification` (`accepted` / `rejected` + reason; webhooks), `logs` (`contains`, `not_contains`), `max_wall_ms`. `from` may name a real entity or a captured invocation; such cases are marked "uses env data" and skipped by the CLI against another env unless `--allow-env-data`.

### 8.2 Saving and running

- "Save as test case" on any result writes the file into the editor's working set with `expect` prefilled from the actual output (status, decision, response status, result as a partial match, would_do ops); the normal Save commits it with the code. No separate write path: API and CLI users add the same files through `script_versions.create`, the repo or the agent.
- The panel's **Cases** list (per entry point, and "All entry points") shows each case with its last result (pass, fail with the first failing assertion, error), "Run", "Run all" (this entry point, or the whole script), "Duplicate", "Delete".
- `scripts.test_cases` gains `cases.source = "saved"` with `filter: {entries?, names?}`: it reads the cases from the version's tree (`version_id`), the given `files` (the editor's working set) or the deployed version's tree, runs each as `scripts.test` with its input, and returns per case `passed`, the assertion results (`[{path, expected, actual, ok}]`) and the run output; the existing counts stay. Up to 200 cases per call; the response streams per-case progress to the panel.
- Project setting `scripts.require_tests` (default **off**, in Scripts → Settings): when on, `scripts.deploy` refuses with `precondition_failed` (reason `tests_failed`, the failing cases listed) if any saved case of the version fails. The agent's deploy precondition (07 §5.9) also counts saved cases.
- CLI: `ket scripts test [<slug>] [--env <env>] [--entry <hook>]` runs `scripts.test_cases` with the local files (`packages/cli`); `@ket/script-test` reads the same case files (`runCases("scripts/<slug>/tests")`), so cases run offline in a local workerd too.

## 9. Agent tab

The panel's Agent tab (the shared helper of #174, workspace kind `script`) gains three actions, all through Ops (so MCP and the API can do the same):

- **Generate input** for the selected entry point: `scripts.generate_test_input` takes `hook`, `test_kind` and `target: "input" | "mocks" | "expect" | "case"`; the model gets the catalog `test_input` schema, the ctx type, the handler's source and (when allowed) recent real entities, and answers a value validated against the schema. Results land as proposals on the fields (Accept / Reject), as today.
- **Write assertions**: from the current result, proposes `expect` for a case (what should hold, not only what happened: e.g. "a 500 from Slack must retry").
- **Cases for every entry point**: proposes one to three cases per entry point (happy path, edge case, failure path) as a diff card of new files under `tests/`, run before they are shown so each card says pass/fail.

## 10. Results

Tabs: **Result** (status, result value or the HTTP response viewer, the job decision, webhook verification), **Effects**, **Would do** (writes, fetches, enqueued jobs with "Test this job"), **Logs**, **Spans** (the invocation's span waterfall). The header shows the invocation id (`inv_…`, opens the invocation drawer), the wall time, the version key, and for `http` / `webhook` / `ai_*` runs the request id `req_…` with a link to its trace and flamegraph (R-31, 13 §12). A result from a saved case shows its assertions first (pass/fail per assertion, expected vs actual diff). "Save as test case" and "Copy as fixture" sit in the header.

## 11. Jobs as crons in code

### 11.1 Script API

Chosen form: **`jobs.job(name).cron(expr, opts)`** next to `.run`. Why: the schedule sits next to the job it runs and shares its name and its `args` type, so the args are type-checked against the job's `A`; one job can have several schedules with different args; the job stays enqueueable and testable by itself; and nothing new is needed in the hook grammar (the schedule enqueues `jobs.run:<job>`, an existing family). The manifest form (a schedule entry with `job` + `args`) is what this call compiles to, so both forms exist: code writes it, the dashboard writes the same shape in the database (§12), and a manifest written by hand (Elixir scripts, a later `ket.json`) uses it directly.

```ts nocheck planned script API (R-37): lands in packages/script-types/index.d.ts and the 03 §7 block with #367
interface JobDef<A extends JsonObject = JsonObject> {
  args?: JsonSchemaObject;                    // JSON Schema of the args; validated on enqueue, cron and dashboard schedules
  maxAttempts?: number;                       // default 20 (03 §10.2)
  timeoutMs?: number;                         // ≤ 15 min
  overlap?: "allow" | "skip" | "queue";       // default "allow" for enqueues, "skip" for cron fires (see §11.3)
}
interface JobCronOpts<A extends JsonObject> {
  name?: string;                              // default the job name; required for a second cron of the same job
  args?: A;                                   // checked against JobDef.args at deploy
  timezone?: string;                          // IANA, default Etc/UTC
  catchUp?: boolean;                          // run missed occurrences after downtime (≤ 100 per tick)
  uniqueKey?: string;                         // extra Oban unique key part (default the occurrence)
  overlap?: "allow" | "skip" | "queue";       // default "skip"
  enabled?: boolean;                          // default true; the dashboard toggle overrides per env
}
interface JobHandle<A extends JsonObject> {
  get run(): HookPoint<JobContext<A>>; set run(h: HookSlot<JobContext<A>>);
  cron(expr: string, opts?: JobCronOpts<A>): JobHandle<A>;     // chainable: several crons
}
interface JobsApi {
  job<A extends JsonObject = JsonObject>(name: string, def?: JobDef<A>): JobHandle<A>;
}
interface JobContext<A extends JsonObject = JsonObject> extends BaseContext {
  readonly job: {
    readonly id: string; readonly name: string; readonly args: Readonly<A>; readonly enqueuedAt: EpochMs;
    readonly attempt: number; readonly maxAttempts: number;
    readonly schedule: { readonly name: string; readonly cron: string; readonly scheduledAt: EpochMs; readonly source: "code" | "dashboard" } | null;
  };
}

// example
jobs.job<{ channel: string; days: number }>("digest", {
  args: { type: "object", properties: { channel: { type: "string" }, days: { type: "integer", minimum: 1 } }, required: ["channel"] },
  maxAttempts: 5,
})
  .cron("0 8 * * 1-5", { name: "weekday-digest", args: { channel: "#team", days: 1 }, timezone: "Europe/Rome" })
  .cron("0 9 * * 1", { name: "weekly-digest", args: { channel: "#team", days: 7 }, timezone: "Europe/Rome" })
  .run = async (ctx) => { /* ctx.job.args.channel, ctx.job.schedule?.name */ };
```

`args` is enforced at three places: `jobs.enqueue` (bridge op and Op: `invalid_input` with the JSON pointer of the first error), deploy (each cron's `args` against the job's schema: a deploy error), dashboard schedules (§12, at save and when a deploy changes the schema).

### 11.2 Manifest and registry

The manifest gains `jobs: {<name>: {argsSchema, maxAttempts, timeoutMs, overlap}}` and `schedules: [{name, job, args, cron, timezone, catchUp, uniqueKey, overlap, enabled}]` (validated by `Ket.Scripts.Manifest`: cron parsed by `Ket.Scripts.Schedules.parse/1`, ≤ 50 schedules per script, args ≤ 16 KB). The env registry carries them like `schedules.cron:<name>` handlers carry `schedule` today. `Ket.Scripts.Schedules.tick/2` step 1 syncs one `script_schedules` row per (script, schedule name) with `kind = 'job'`; step 2 fires a due job row by inserting one `Ket.Scripts.Jobs.Invoke` job for `jobs.run:<job>` with the row's args (instead of a `Cron` job for `schedules.cron:<name>`), unique on the same `schedule_key = <env>:<script_id>:<name>:<occurrence ISO>`, then advances `next_run_at` with the existing compare-and-set. `schedules.cron:<name>` rows keep `kind = 'hook'`. A schedule name is unique per script across both kinds.

### 11.3 Overlap

Per schedule: `skip` (default for cron fires: the occurrence is skipped and logged `skipped_overlap` when a run of the same schedule is `available`, `scheduled`, `executing` or `retryable`; Oban unique over those states on `{env, script, schedule}`), `queue` (unique over `available` and `scheduled` only, so at most one waits behind the running one) or `allow` (no extra uniqueness). Retries of a fire count as running for `skip`. Enqueues through `jobs.enqueue` use the job's `overlap` (default `allow`, today's behaviour).

## 12. Job schedules from the dashboard

### 12.1 Model

`script_schedules` (03 §9.1) gains: `id` (`ssc_…`, new primary key; the old `(env_id, script_id, name)` stays unique), `kind` (`hook` | `job`), `job` (job name), `args jsonb`, `overlap`, `source` (`code` | `dashboard`), `paused_reason` (`null` | `job_missing` | `args_invalid` | `script_paused`), `created_by`, `updated_by`. A dashboard schedule is a row with `source = 'dashboard'`, `kind = 'job'`, per env, targeting a job of the env's **deployed** script. The tick's sync step (03 §10.1) never deletes `dashboard` rows; when the env's registry no longer has the job (a deploy dropped or renamed it), the row gets `paused_reason = 'job_missing'` and does not fire; when its args no longer validate against a changed schema, `args_invalid`. Such rows stay paused until a member resumes them (the Jobs page shows "the job is back" when a later deploy brings it back with valid args). Paused and quarantined scripts keep today's rule (rows kept, occurrences pass). Exactly one run per fire across nodes comes from the existing mechanism: occurrences are unique on `schedule_key` (`<env>:<ssc id>:<occurrence ISO>` for dashboard rows) and `next_run_at` advances by compare-and-set, so concurrent ticks on several nodes, restarts and leader changes insert each occurrence once.

### 12.2 Ops (registry, so REST, MCP, scripts' read allowlist and agent tools, R-3)

| Op | Permission | Effect |
|---|---|---|
| `script_schedules.list` | `scripts:read` | exists; gains `id`, `kind`, `job`, `args`, `overlap`, `source`, `paused_reason`, the next 3 fire times, the last run (`inv_id`, status, finished at) and a `job` / `script` filter |
| `script_schedules.create` | `scripts:deploy` | `{env_id, script, job, name, cron, timezone?, args?, enabled?, catch_up?, overlap?}`; validates cron, zone, job presence in the env's registry and args against the job's schema; audited; approval-gated like a deploy in protected envs (03 §21.4) |
| `script_schedules.update` | `scripts:deploy` | exists (enabled); gains `cron`, `timezone`, `args`, `catch_up`, `overlap`, `name` for `dashboard` rows (`code` rows accept only `enabled`, as today); clears `paused_reason` on resume when the job and args are valid again; audited with before/after |
| `script_schedules.delete` | `scripts:deploy` | `dashboard` rows only (`code` rows: `invalid_input:schedule_in_code`); audited |
| `script_schedules.run` | `scripts:deploy` | exists; works for `job` rows (enqueues with the row's args) |
| `script_schedules.preview` | `scripts:read` | `{cron, timezone?, from?, n?}` → `{valid, error?, text, next: [ISO], warnings}`: `text` is the human-readable description in the member's locale ("At 08:00, Monday through Friday (Europe/Rome)"), `next` the next n (≤ 20) fire times, `warnings` for DST gaps and repeats, schedules that fire more than once a minute or never; written in Elixir (`Ket.Scripts.CronText`, no dependency) so API, MCP and the dashboard share it |
| `script_jobs.list` | `scripts:read` | every job of the env's registry: name, script, `argsSchema`, `maxAttempts`, `overlap`, its schedules, runs in the last 24 h by status, dead letters, the last run |

## 13. Dashboard

### 13.1 Test panel (script editor side column, `apps/web/DESIGN.md`)

From top to bottom: the entry-point picker (§3.4); "Build ctx from" (§6); the kind form with its JSON toggle (§5); run options in one row (Dry run / Live reads / Mocks / Code / ⋯ for deadline and canary), "Run" (⌘↵) and, for deployed jobs and schedules, "Run for real…" in the split menu; results (§10); the Cases list (§8). The Agent tab sits beside it as today. The fixture default is the catalog example of the chosen entry point, never a fixed event. No description copy; field labels only.

### 13.2 Jobs page (`/jobs`)

- **Upcoming**: the next fires in the coming 24 h across all schedules as a compact timeline (time, schedule, job or hook), so a member sees what runs next.
- **Schedules** table: name, target (job with an args summary, or the schedule hook), the cron's human text with the expression in a tooltip, time zone, next run (relative, absolute on hover), last run (status chip linking to the invocation), source chip (Code / Dashboard), an enabled switch, paused reason when set, and a ⋯ menu (Run now, Edit, Duplicate, Delete for dashboard rows; Open in editor for code rows).
- **Jobs** table (`script_jobs.list`): job name, script, args schema summary, schedules count, runs in 24 h by status, dead letters, ⋯ (Add schedule, Enqueue…, Test → the editor's Test panel on `jobs.run:<name>`).
- **Add schedule** sheet (from the Jobs table, the Schedules table header, or the script page): job picker (deployed jobs of the env), name, **cron builder** (presets every N minutes, hourly at :mm, daily at hh:mm, weekdays, weekly on chosen days, monthly on day n, and a custom expression field; editing the fields writes the expression and a parseable expression fills the fields), the human-readable preview and the next 5 fire times from `script_schedules.preview` (debounced 250 ms), time zone combobox (default the project's zone), **args form** from the job's schema with a JSON toggle, enabled, catch-up, overlap (skip if running / queue one / allow). Save is `script_schedules.create` / `update`.
- **Dead letters** stays.
- The script page lists the script's schedules (both sources) and its jobs.

## 14. Plan-registry, hooks-dts and plan-types

- No new hook family. The test fields, the job definition and the cron API are written in `ts nocheck` or plain until #364/#367 build them; `jobs.run:<name>` and `schedules.cron:<name>` are built families and stay in code spans.
- New id prefix `ssc` (dashboard and code schedule rows) is registered in 01 §4.2. No new env var, no new permission resource.
- `scripts/ci/hook-test-inputs.mjs` joins `.github/workflows/plan-checks.yml` with #364.

## 15. Correctness tests

- Discovery: an unsaved `jobs.job("x").run` and `.cron(…)` appear in `scripts.entry_points` with their schedule and args schema; a build error keeps the last list stale; the cache key changes with the lock.
- Harnesses: one test per `test_kind` with the catalog example; the job decision for attempt < max (retry with the 03 §10.2 backoff), = max (discard), and `snooze` / `cancel` returns; webhook presets sign with the endpoint secret and every invalid toggle is rejected before invocation; the HTTP harness returns the response the edge would send (status, headers, body) and "copy as curl" reproduces it against a running node; `entity` builders equal the call site's ctx for the same entity.
- Saved cases: matchers, `contains` / `equals` / `none`, path-safe entry names round-trip; `require_tests` blocks a deploy with a failing case; the CLI and `@ket/script-test` give the same pass/fail as `scripts.test_cases` for the same files.
- Job crons: code and dashboard schedules fire `jobs.run:<job>` with their args once per occurrence with two nodes ticking concurrently (property test over random tick interleavings and a crash between insert and CAS); overlap `skip` / `queue` / `allow`; DST gap and repeat; catch-up limits; a deploy that drops the job pauses dashboard rows with `job_missing` and a schema change with `args_invalid`; resume clears it only when valid.
- Every catalog family has test fields (`hook-test-inputs.mjs`), and its broken fixture fails.

## 16. Docs (markdown, R-4)

`docs/guides/scripts/testing.md` (entry points, kinds and their forms, build ctx from, dry run vs live vs real, saved cases and their format, Run all, `require_tests`, the CLI and `@ket/script-test`, the agent), `docs/guides/scripts/jobs-and-schedules.md` (jobs with args schemas, `jobs.job(name).cron`, dashboard schedules, overlap, catch-up, time zones and DST, exactly-once firing, paused reasons), the case file JSON Schema in `docs/reference/script-test-case.md`, and the test fields in the generated `hooks.md`.

## 17. Risks and open questions (defaults chosen)

1. **Discovery cost** — the editor builds the code on every pause in typing while the Test tab is open (cached by source hash, ≤ 2 per member). Alternative: build only on save or on "Refresh".
2. **Cron form** — `jobs.job(name).cron(…)` compiles to the manifest `schedules` entry; `schedules.cron` stays. Alternative: deprecate `schedules.cron` in favour of arg-less job crons.
3. **Default overlap** — `skip` for cron fires, `allow` for enqueues. Alternative: `queue` for crons.
4. **Dropped jobs** — a dashboard schedule whose job disappears stays paused (`job_missing`) until a member resumes it, even after the job returns. Alternative: resume automatically when the job and valid args come back.
5. **Case files location** — `scripts/<slug>/tests/<entry>/<case>.json`, one file per case for clean diffs. Alternative: one `tests.json` per script.
6. **`require_tests`** — off by default. Alternative: on for production envs.
7. **Run for real** — offered only for deployed jobs and schedules, and runs the deployed version, never the editor's code. Alternative: also allow running other durable hooks (`webhooks.receive`) for real.
