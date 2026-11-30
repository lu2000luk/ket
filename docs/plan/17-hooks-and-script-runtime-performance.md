# 17 — Hook roles and catalog expansion, request script grouping, prewarming and chain caching

Status: v1 plan · 2026-11-30. Owner ruling R-36 (10-decisions Part 2). Roadmap track **K** (09, #340–#357). This file is binding for the three hook roles (trigger, manipulator, provider) and their composition, the planned hook families of every subsystem (§5), request script grouping (`allowRequestScriptGrouping`), chain learning and prewarming (`allowPrewarming`), the grouped bundle cache and the prefill of cached hook outputs. Where it disagrees with 03 §3.3 (prewarm), §6.1–§6.3 (catalog fields, rule 1 fan-out) or 13 §16.2 (variables), this file wins; those sections point here.

Why a new file: the owner's request touches every subsystem's call sites (02, 04, 05, 06, 12–16) and the runtime core (03) at once. One file keeps the taxonomy, the catalog and the runtime changes that depend on it (a chain is computed from the catalog) in one design.

Planned hook ids in this file are written **without code spans** (plain or bold, the convention 16 uses), because CI `plan-registry` checks every code-span hook id against `packages/script-types/hooks.json` and these families are not built yet; their types are in a `ts nocheck` block (§6). When a row of §5 is built, its family goes into `HookCatalog` → `hooks.json` → `index.d.ts`, the row moves into the 03 §6.2 table with code spans, and the checks cover it from then on (§13).

## 1. Goals and non-goals

Goals

- **G1 Roles.** Every hook family declares one role: **trigger** (observe, never alters the flow), **manipulator** (rewrites or blocks data on the way in or out, or is the implementation of an adapter), **provider** (supplies a decision or a value). The role is catalog data (`role`), drives composition, docs, the dashboard badges and external-handler eligibility.
- **G2 Many hooks.** Every subsystem gets hooks in the roles that make sense for it, each with a real call site and a use case (§5: 82 new families across 13 subsystem groups, plus the 40 built ones, R-27's alias hook and J's 8 search/tool families mapped to roles).
- **G3 Grouping.** With `allowRequestScriptGrouping` (default on) a request computes the chain of script handlers it can hit, checks out one workerd process for the whole chain, loads every isolate on it at once, sends config and the shared ctx once, runs each hook point as a cheap step on that process, and batches the background triggers after the response.
- **G4 Prewarming.** With `allowPrewarming` Ket learns which chain each request shape uses and starts loading that chain as soon as a matching request arrives (at headers time), within memory limits.
- **G5 Chain caching.** Grouped bundles are cached by the script versions of the chain and invalidated by any deployment change; cached outputs of R-27 hooks are looked up for the whole chain up front so those scripts never run when their deps are unchanged.

Non-goals

- No change to the isolate model: one V8 isolate per script version × env stays (03 R2). Grouping never puts two scripts in one isolate.
- No new trust boundary: scripts stay trusted admin code (R-1); the runtime keeps protecting the server and env separation.
- No hook on every request of every type (13 §15.1 stays true): grouping applies to the request types that have request-path hooks.
- No benchmarks run by agents (owner rule); §14 lists harnesses only.

## 2. What exists today

| Piece | Where | Used here for |
|---|---|---|
| 40 hook families as data, `fanout` per family (`all`, `chain`, `pick`, `single`), `max_handlers`, `request_path`, `always_durable`, `no_background` | `Ket.Scripts.HookCatalog` → `packages/script-types/hooks.json` (03 §6.1) | the role field is added beside `fanout` (§3.3) |
| Dispatch: registry in ETS per env, canary pick, branch routing, prefilter, breaker, one invoke per handler | `Ket.Scripts.Dispatch` (03 §6.3) | grouping replaces the per-handler invoke on the request path (§7) |
| Version-affinity routing, recycle, `Runtime.prewarm/2` on deploy (`POST /prewarm` per version key on its top-2 processes) | `Ket.Scripts.Runtime`, `Router` (03 §3.3) | chain affinity and chain prewarm build on it (§7.2, §8) |
| BundleCache: disk LRU 2 GiB, sha256 → file, fetched by the host through `GET /bridge/v1/bundle/<key>` | 03 §3.1, §5.4 op 19 | grouped bundles are stored there (§9) |
| Hook output cache with `deps`, read-only bridge, key on the script version sha1 | R-27, 03 §6.4 on branch `plan/r27` (#209, #210), **not on master yet** | prefill (§10) |
| Search and tool-call hooks with roles trigger, processor, handler | R-34, 16 §5.6, §6 (planned, rows #303, #308, #309; not in `hooks.json` yet) | unified with the three roles (§3.4) |
| Request ids `req_…`, request types, the KEX trace variables | R-31, 13 §12, §16.2 (#256) | group id, prewarm shapes and the prewarm expression (§7, §8) |
| `KET_MEMORY_PROFILE=small` | Later #279 | prewarming off in that profile (§8.5) |

## 3. Taxonomy

### 3.1 Roles

| Role | Variant | Alters the flow | Returns | Composition (§4) | Examples |
|---|---|---|---|---|---|
| **trigger** | `.background` (fire-and-forget, at-most-once or durable); a few families also keep an awaited sync variant that only orders work (per-user lane) | never | nothing (ignored) | fan-out: every handler, concurrently, independent | `crash.report.background`, `events.trigger:<name>`, flags.changed:&lt;key&gt;, scripts.deployed |
| **manipulator** | sync | yes: rewrites, blocks or implements | a rewrite, a verdict (`deny`), or the adapter's output | `chain` (priority order, each sees the previous output); validators are deny-wins; adapters have one handler per key | `ai.onRequest.beforeSend`, `events.transform`, `ai.provider.convertRequest:<slug>`, ai.response.rewrite, git.beforePush |
| **provider** | sync | only through the value it supplies | a decision or a value | `pick` (first defined result wins, later handlers are not invoked) or `merge` (all handlers, object results merged) | `ai.onRequest.initialPickModel`, `flags.evaluate:<key>`, ai.onRequest.pickProvider, messaging.renderVars, cohorts.members:&lt;key&gt; |

Manipulators carry a `stage`: `pre` (before the call site acts: rewrite input, or deny), `post` (after it acted, before the result leaves: rewrite output or annotate the stored object), `adapter` (the hook **is** the implementation of something Ket would otherwise do itself: a custom AI provider, a search engine, a tool, a message channel, an event destination, an HTTP route).

The role belongs to the family's plain path. The derived `.background` variant of any family is always a trigger: it cannot change the flow (03 §6.2 already rejects the effects that only matter before the call site moves on). So `crash.report` is a manipulator (post) and `crash.report.background` a trigger.

### 3.2 Naming

New families follow one grammar per role, so a reader knows the role from the id:

- trigger: a past participle or a noun of an event, `<namespace>.<pastTense>` (scripts.deployed, crash.issueChanged, messaging.deliveryUpdated); keyed with `.<noun>(key).<pastTense>` (flags.flag(k).changed → id flags.changed:&lt;key&gt;).
- manipulator: `before<Verb>` / `after<Verb>` for pre/post (git.beforePush, crash.beforeStore), `rewrite` / `transform` for data rewrites (ai.response.rewrite), and the adapter verbs `deliver`, `send`, `handle`, `query`, `convert<X>` on a keyed object (messaging.channel(slug).send, pipelines.destination(name).deliver).
- provider: `pick<X>`, `decide<X>`, `resolve<X>`, `compute`, `evaluate`, `check`, or a noun the call site asks for (`bucketKey`, `members`, `options`, `variables`, `eligible`).

Existing ids keep their names; they map onto roles in §3.4. Hook ids keep the 03 §6.1 grammar `<family>[.background][:<key>]`; keyed families take the key from their accessor, and keys of trigger families may be `*` globs (exact keys win over globs, then the longest literal prefix, as in 16 §6.1).

### 3.3 Catalog fields (added to `Ket.Scripts.HookCatalog`, exported to `hooks.json`)

| Field | Values | Meaning |
|---|---|---|
| `role` | `trigger`, `manipulator`, `provider` | §3.1 |
| `stage` | `pre`, `post`, `adapter`, `null` | manipulators only |
| `compose` | `all`, `chain`, `deny_wins`, `single`, `pick`, `merge` | replaces `sync.fanout` (`all`/`chain`/`pick`/`single` keep their meaning; `deny_wins` and `merge` are new, §4.1); `fanout` stays as an alias for one release |
| `background_only` | bool | trigger families with no sync variant (registering the plain path is `invalid_input:background_only`, as 16 §6.1) |
| `request_chain` | `[{type, order}]` | the request types (13 §16.2 `request.type`) whose request path can reach the family and its position in that chain (§7.1) |
| `writes` | ctx paths | what a manipulator may change (`request.messages`, `request.params`, `event.props`…), used by prefill (§10.2) and by the in-host view (§7.4) |
| `cacheable` | bool | R-27 `deps` allowed (false for triggers, adapters with side effects and `http.route`) |
| `groupable` | bool | may run as a grouped step (§7); true for request-path sync families |
| `example` | TS source | one example per family, rendered into the generated reference and type-checked by `plan-types` (it lives under `docs/`) |

The dashboard (hook list, script editor), MCP (`scripts.hooks_catalog`) and the external-handler rule (12 §5: triggers are eligible, manipulators and providers are not) all read `role` from `hooks.json`; nothing hard-codes a family list.

### 3.4 Roles of the built families, R-27 and J

| Family (id) | Role | Stage / compose |
|---|---|---|
| `events.trigger:<name>`, `users.created`, `users.identified`, `users.merged`, `sessions.ended`, `feedback.surveyResponse`, `ai.satisfactionEstimated`, `ai.budgetExceeded`, `ai.eval.score` | trigger | all |
| `users.deleted`, `cohorts.entered:<k>`, `cohorts.left:<k>`, `schedules.cron:<name>`, `jobs.run:<name>`, `webhooks.receive:<name>` | trigger (always durable; the call site awaits completion, not a value) | all |
| `events.transform`, `crash.beforeGroup`, `ai.conversation.newMessage`, `ai.conversation.started`, `ai.onRequest.beforeSend`, `messaging.beforeSend` | manipulator | pre / chain |
| `crash.report`, `crash.issueCreated`, `crash.regressed`, `feedback.submitted`, `ai.onResponse`, `ai.conversation.ended` | manipulator (effects annotate the stored object) | post / all |
| `ai.provider.convertRequest:<slug>`, `ai.provider.convertResponse:<slug>`, `ai.provider.convertStream:<slug>`, `ai.provider.convertError:<slug>`, `http.route:<M> <path>`, `insights.transform:<name>` | manipulator | adapter / single (`http.route`, `insights.transform`: pick) |
| `ai.onRequest.initialPickModel`, `ai.onRequest.onError`, `flags.evaluate:<key>`, `computed.compute:<key>`, `journeys.step:<jrn>:<node>`, `policies.target:<policy>`, `policies.decide:<policy>` | provider | pick |
| ai.onRequest.resolveAlias (R-27, `plan/r27`) | provider | pick |
| **ai.toolCall.trigger.background:&lt;pattern&gt;** (J "trigger") | trigger | all, background only |
| **ai.toolCall.process:&lt;pattern&gt;** (J "processor"), **ai.search.beforeQuery**, **ai.search.afterResults** | manipulator | pre or post / chain |
| **ai.tool.handle:&lt;name&gt;** (J "handler"), **ai.search.provider:&lt;slug&gt;** | manipulator | adapter / single |
| **ai.search.pickEngine**, **ai.search.format** | provider | pick |

J's three tool-call roles are the same model: J "trigger" = trigger, J "processor" = manipulator with stage `pre`/`post`, J "handler" = manipulator with stage `adapter`. The `/ai/tools` page keeps J's badge words (Trigger, Processor, Handler) as the stage labels of those families; everywhere else the badges are Trigger, Manipulator (Pre, Post, Adapter) and Provider.

## 4. Composition, ordering and budgets

### 4.1 Composition per role

| `compose` | Role | Semantics | Shared deadline |
|---|---|---|---|
| `all` | trigger; post manipulators that only annotate | every handler runs concurrently; effects concatenated in priority order, the later write wins on conflict (03 rule 1, unchanged) | one, for sync variants |
| `chain` | manipulator pre/post | handlers run in priority order; handler n sees the ctx with handlers 1..n−1 applied (their rewrites and effects). A failed handler is skipped under fail-open (the chain continues from the last good view) or ends the chain under `onError: "closed"` | one |
| `deny_wins` | validator manipulators (git.beforePush, scripts.beforeDeploy, flags.beforeChange) | handlers run in priority order; the first `deny` ends the chain and is the verdict; rewrites are not allowed | one |
| `single` | adapter | exactly one handler per key (the provider's script, the channel's script…); a second registration is a deploy error | the hook's |
| `pick` | provider | handlers in priority order; the first defined result wins and later handlers are **not invoked** | one |
| `merge` | provider of values (renderVars, prompt variables, flags.enrichContext) | handlers run concurrently; object results are merged key by key, the lower priority number wins a conflicting key; `undefined` contributes nothing | one |

`.background` variants and background-only families always compose as `all` (independent invocations).

### 4.2 Ordering

- Order inside a hook id: `hook({priority})` ascending (default 100, as today), then script slug, then registration index.
- **Per-env order override** (new): Op `script_handlers.set_order {env_id, hook_id, scripts: [slug…]}` (`scripts:deploy`, audited, approval-gated like a deploy in protected envs) pins the order of the listed scripts for one hook id in one env; unlisted handlers keep their priority order after them. It is stored with the env's deployment snapshot, so the compiled registry (03 §6.3 step 1) carries it and a rollback restores the order of that snapshot. The dashboard hook list edits it by drag (§11.4).
- Across hook ids the order is the call site's (the `request_chain` order, §7.1); scripts cannot reorder call sites.
- `max_handlers` per role: triggers 20, manipulators `chain`/`deny_wins` 5 on the request path and 10 elsewhere, providers `pick` 3 on the request path and 10 elsewhere, `merge` 5, adapters 1 per key.

### 4.3 Per-request budgets

Per-hook deadlines exist (03 rule 6). New: one budget for all sync script work of a request, so many cheap hooks cannot add up to a slow request.

- `requestBudget` per request type in the runtime settings (§11.1): `syncMs` (wall time of all sync hook steps on the request path) and `invocations` (sync handler invocations). Defaults: `ai` 1500 ms / 24, `flags` 50 ms / 64 (an evaluate-all with many script rules), `computed` 2000 ms / 8, `fn` (`http.route`) 10000 ms / 8, `ingest` = `KET_INGEST_SYNC_HOOK_MAX_MS` / 32, `links` and `webhook` 200 ms / 4, everything else 1000 ms / 16.
- Each step gets `min(hook deadline, budget left)`. When the budget is spent, the remaining sync hooks of the request are not invoked: status `budget_exhausted`, the hook's fail mode applies (fail-open hooks keep the default, fail-closed ones fail the request with `503 hook_failed`, reason `budget_exhausted`).
- Background triggers do not count; R-27 cache hits and prefilled outputs (§10) cost nothing.
- The budget is tracked in the request's group (§7) or, ungrouped, in the request process's dictionary; the trace root gets `ket.scripts.budget_ms_left`.

### 4.4 Fail modes per role (defaults)

Triggers: logged, never affect the flow. Manipulators: fail-open (the data passes unchanged) unless the catalog says otherwise; `hook({onError: "closed"})` is allowed where blocking is the point (guardrails, redaction, validators); adapters are fail-closed for their unit of work (the attempt, the delivery, the batch) because there is no default implementation. Providers: fail-open (the built-in decision stands); webhooks.verify:&lt;name&gt;-style security providers are fail-closed. Every row of §5 states its mode.

### 4.5 Docs generation

`mix ket.gen.hooks` (exists) also writes:

- `docs/reference/hooks.md` grouped by subsystem, each family with a role badge, stage, compose, variants, timeouts, fail mode, effects, cacheable, ctx and result types and its `example`;
- `docs/reference/hook-chains.md`: per request type, the ordered chain from `request_chain` (what can run on an AI request, a flag evaluation, a webhook…), which is also what grouping computes (§7.1);
- `docs/reference/hook-roles.md`: the three role tables (all triggers, all manipulators, all providers) for browsing by role.

Stale generated files fail the existing `HookCatalog` test; the `example` blocks are type-checked by `plan-types`.

## 5. Catalog: planned families (not built; not checked)

The table below is the planned catalog. Ids are plain text on purpose (§13). Timeouts are default / max for the sync variant; "bg" = background-only family (5 s / 30 s, `hook({durable: true})` 30 s / 15 min). "durable" = always durable (runs inside a job). Request-path families are marked **RP** (03 §5.4 limits apply: 10 bridge calls, 1 fetch, 2 connector queries). Effects are new names unless they exist in 03 §7. "R-27" = may declare `deps`.

### 5.1 Ingest, events, pipelines and exports (02)

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| events.warningRaised | events.warningRaised | trigger / all | bg | 5 s / 30 s | logged | — | no | `Ket.Ingest.Warnings` opens a new warning group (kind × event × property) or a group reopens after 24 h quiet (02 §13) → post schema violations to Slack |
| events.firstSeen | events.firstSeen | trigger / all | bg | 5 s / 30 s | logged | — | no | event definitions upsert creates a new event name in the env (02 §13) → open a tracking-plan ticket |
| sessions.started | sessions.started | trigger / all | sync+bg (sync through the user's lane) | 5 s / 30 s | logged | — | no | the shard owner sees the first event of a new `$session_id` (02 §3.2) → write `last_session_start` to the User Store, enroll in a session journey |
| pipelines.transform:&lt;name&gt; | pipelines.destination(name).transform | manipulator pre / chain | sync-only | 1 s / 10 s per batch | fail-open (batch unchanged) | {drop?, set?, rename?} per event | no | `Ket.Pipelines` destination worker before encoding a batch (≤ 1000 events) for a built-in destination (02 §12, 08 §3.3) → map Ket events to a vendor schema, drop internal events |
| pipelines.deliver:&lt;name&gt; | pipelines.destination(name).deliver | manipulator adapter / single | durable | 30 s / 15 min per batch | retried → dead letter | {delivered: n, failed?: ids} | no | destination of kind `script`: the worker hands each batch to the script, which sends it (Segment destination functions) → push events to an in-house data lake API |
| exports.completed | exports.completed | trigger / all | bg | 5 s / 30 s | logged | — | no | batch or ad-hoc export finished (02 §12.1–§12.2, webhook `export.completed`) → load the file into a warehouse |

### 5.2 Users, identity, groups and cohorts (02 §8–§10)

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| users.decideMerge | users.decideMerge | provider / pick | sync-only | 20 ms / 200 ms | fail-open (merge proceeds) | `"allow" \| "deny" \| undefined` | yes | identity owner partition before applying a merge (02 §8.3) → refuse merges from shared kiosk devices or support impersonation sessions |
| users.propertyChanged:&lt;prop&gt; | users.property(name).changed | trigger / all | sync+bg (lane) | 5 s / 30 s | logged | — | no | shard owner applies a property op whose value changes (02 §9.2), with old and new value → plan downgrade notifies customer success |
| users.compute:&lt;prop&gt; | users.property(name).compute | provider / pick | sync-only, post-ack (lane) | 200 ms / 2 s | fail-open (old value kept) | the property value (JSON) | required (`deps` = the props it reads; it re-runs only when they change) | shard owner after a property op touching a dep; the value is stored as `$computed.<prop>` and is usable in KEX, cohorts and insights → `ltv_tier` from `ltv` and `country` |
| groups.identified | groups.identified | trigger / all | sync+bg | 5 s / 30 s | logged | — | no | group identify creates a group or changes its props (02 groups, #38) → create the account in a CRM |
| cohorts.members:&lt;key&gt; | cohorts.cohort(k).members | provider / pick | durable | 30 s / 15 min per page | retried; then the last membership stays | `{userId: boolean}` per page of ≤ 1000 candidates, or `{members: ids}` for a full list | no | cohort of kind `script` at each recompute (02 §10.6, `Ket.Cohorts`) → "paying customers" read from the billing DB |

### 5.3 Flags, experiments and policies (05)

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| flags.enrichContext | flags.enrichContext | provider / merge | sync-only, **RP** | 20 ms / 50 ms | fail-open (context unchanged) | `{[attr]: JsonValue}` under `context.custom.*` for KEX | yes | server-side evaluation before rule matching (05 §4.4) on `/f/v1`, OFREP and the `flags.evaluate` op; not for SDK local eval → B2B targeting by account plan from the app DB |
| flags.bucketKey:&lt;key&gt; | flags.flag(k).bucketKey | provider / pick | sync-only, **RP** | 20 ms / 50 ms | fail-open (configured `bucket_by`) | the bucketing value (string) | yes | bucketing step of server-side evaluation (05 §4.2) for flags with `bucket_by: "script"` → keep users in their old bucket after an id migration by returning the legacy id |
| flags.beforeChange | flags.beforeChange | manipulator pre / deny_wins | sync-only | 500 ms / 2 s | fail-open; `closed` allowed | `{deny: message} \| undefined` | no | before every flag write Op commits (`flags.update`, `flags.set_state`, rollout plan and scheduled change Ops), for members, agents, API keys and scripts → change freeze windows, "100 % in production needs a ticket ref" |
| flags.changed:&lt;key&gt; | flags.flag(k).changed | trigger / all | bg | 5 s / 30 s | logged | — | no | a flag state version is written (05 §2.1 `flag_revisions`; webhook `flag.updated`) with the diff → post the diff to Slack, mirror to another config system |
| flags.rolloutGuard:&lt;key&gt; | flags.flag(k).rolloutGuard | provider / pick | durable | 30 s / 2 min | retried; then the guard counts as unknown (no step) | `{healthy: boolean, reason?, value?}` | no | each guard check of a rollout plan with a `{"script": true}` guard (05 §5.2) → SLO health from an external APM |
| flags.rolloutChanged:&lt;key&gt; | flags.flag(k).rolloutChanged | trigger / all | bg | 5 s / 30 s | logged | — | no | a rollout step advances, pauses, halts or completes (05 §5.1–§5.2) → page on an auto-halt |
| flags.staleDetected | flags.staleDetected | trigger / all | bg | 5 s / 30 s | logged | — | no | the stale-flag job marks a flag stale (05 §7.2) → open a cleanup ticket for the owner |
| experiments.metric:&lt;name&gt; | experiments.metric(name).compute | provider / pick | durable | 60 s / 15 min per batch | retried; then the metric is missing for the run | `{unitId: number}` per batch of ≤ 1000 units | no | metric of kind `script` in the experiment pipeline (05 §8.2–§8.3) → revenue or retention read from the app DB |
| experiments.concluded | experiments.concluded | trigger / all | bg | 5 s / 30 s | logged | — | no | an experiment is stopped or concluded with its readout (05 §8.5) → post the result to the team channel |
| policies.halted | policies.halted | trigger / all | bg | 5 s / 30 s | logged | — | no | a behavior policy halts on harm (05 §8.6.5; webhook `policy.halted`) → page the owner |

### 5.4 AI proxy (04)

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| ai.onRequest.beforeRoute | ai.onRequest.beforeRoute | manipulator pre / chain | sync+bg, **RP** | 30 ms / 500 ms | fail-open; `closed` allowed | effects `ai.set_messages`, `ai.tag`, new `ai.set_properties`, `ai.block` | yes | between stage 1 (resolve) and stage 2 (routing rules) of 04 §7.1, so rules see the rewrite → derive `request.properties.tier` from the user so KEX rules route by it; strip unsupported attachments early |
| ai.budget.decide | ai.budget.decide | provider / pick | sync-only, **RP** | 30 ms / 500 ms | fail-open (built-in budgets decide) | `{allow} \| {deny: {code, message}} \| {model: ModelPick}` | yes | the budgets step (04 §3.2 step 4, §10.2), after built-in budgets passed → prepaid credit balance in the customer's DB; downgrade to a cheaper alias instead of denying |
| ai.onRequest.pickProvider | ai.onRequest.pickProvider | provider / pick | sync-only, **RP** | 30 ms / 500 ms | fail-open (weights and sticky) | target id or ordered ids among the filtered targets | yes | stage 6 of 04 §7.1 (target order, §7.6) → EU users to EU deployments, cost-aware choice beyond static weights |
| ai.cache.policy | ai.cache.policy | provider / pick | sync-only, **RP** | 20 ms / 100 ms | fail-open (configured policy) | `{bypass?, ttlMs?, keyExtra?}` | yes | before the exact and semantic cache lookup (04 §8.7, §25.8) → bypass for one tenant, namespace keys per tenant |
| ai.prompt.variables | ai.prompt.variables | provider / merge | sync-only, **RP** | 30 ms / 500 ms | fail-open (request variables only) | `{[var]: string \| number \| boolean}`; fills variables the request did not set | yes | managed prompt render (04 §15.1) before mustache → account name, plan and locale from user props |
| ai.messages.compact | ai.messages.compact | manipulator pre / chain | sync-only, **RP** | 300 ms / 3 s | fail-open (built-in transform) | `{messages}` | yes | the message-transform stage (04 §25.3) when the request would be truncated for the picked target → summarize old turns instead of middle-out |
| ai.guardrail:&lt;name&gt; | ai.guardrail(name).check | provider / pick | sync-only, **RP** | 50 ms / 500 ms | per guardrail config (`open` default) | `{action: "allow" \| "flag" \| "redact" \| "block", paths?, message?}` | yes | guardrail of kind `script` in a guardrail config (04 §14, #167), on input and/or output like the built-in moderation → a domain policy reused across aliases |
| ai.response.rewrite | ai.response.rewrite | manipulator post / chain | sync-only, **RP** | 50 ms / 500 ms | fail-open; `closed` → `502 hook_failed` | `{content?, redact?: paths}` | no | non-streaming response complete, before client bytes (04 §3.2; forces the buffered path for that request) → output PII redaction, appended disclaimer |
| ai.response.rewriteStream | ai.response.rewriteStream | manipulator post / chain | sync-only, **RP** | 20 ms / 200 ms per batch | fail-open; `closed` → stream ends with an error event (04 §3.5) | `{emit, state}` like `AiStreamResult` | no | each coalesced batch of client-format stream events (the 04 §4.4 convertStream batching, applied to any target) → streaming redaction of secrets or banned terms |
| ai.request.denied | ai.request.denied | trigger / all | bg | 5 s / 30 s | logged | — | no | Ket refuses a request: budget, rate limit, routing-rule deny, guardrail block, virtual-key limit (04 §10, §14) → abuse alerts, tell customer success a key hit its limit |
| ai.request.aborted | ai.request.aborted | trigger / all | bg | 5 s / 30 s | logged | — | no | client abort with partial usage (04 §3.5–§3.6) → product analytics on abandoned generations |
| ai.eval.scorer:&lt;name&gt; | ai.eval.scorer(name).score | provider / pick | durable | 30 s / 5 min per item | retried; then the item is `error` | `{score: 0..1, label?, reason?}` | yes | evaluator of kind `script` in eval runs and online sampled evals (04 §15.3, #168) → domain grading against a reference answer |
| ai.eval.runCompleted | ai.eval.runCompleted | trigger / all | bg | 5 s / 30 s | logged | — | no | an eval run finishes (#168) → fail a release pipeline when the score drops |
| ai.job.completed | ai.job.completed | trigger / all | bg | 5 s / 30 s | logged | — | no | an async AI job finishes: video generation (04 §24.4), batch (04 §25.6) → notify the end user in the app |
| ai.files.beforeStore | ai.files.beforeStore | manipulator pre / deny_wins | sync-only, **RP** | 200 ms / 2 s | fail-open; `closed` allowed | `{deny: message} \| {metadata}` | no | Files API upload before storage (04 §25.6) → refuse spreadsheets with card numbers, tag uploads by team |
| ai.realtime.sessionEnded | ai.realtime.sessionEnded | trigger / all | bg | 5 s / 30 s | logged | — | no | a realtime WebSocket session closes with usage (04 §25.7) → voice-minute accounting in the app |

### 5.5 Crashes, feedback and surveys (06)

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| crash.beforeStore | crash.beforeStore | manipulator pre / chain | sync-only | 50 ms / 500 ms | fail-open; `closed` drops the event | `{drop?, redact?: paths, set?: {tags, extra}}` | yes | crash pipeline after symbolication, before grouping and storage (06 §2.4) → scrub tokens from breadcrumbs, drop crashes of a known-bad build |
| crash.issueChanged | crash.issueChanged | trigger / all | bg | 5 s / 30 s | logged | — | no | issue state machine changes: resolved, ignored, assigned, priority, merged (06 §2.7.1) → two-way sync with a ticket tracker |
| crash.symbolicationFailed | crash.symbolicationFailed | trigger / all | bg | 5 s / 30 s | logged | — | no | missing debug files or a symbolication error, deduped per release × artifact per day (06 §2.5) → ask the mobile team to upload dSYMs |
| feedback.beforeStore | feedback.beforeStore | manipulator pre / chain | sync-only | 100 ms / 1 s | fail-open; `closed` drops | `{drop?, redact?: paths}` | yes | before feedback is stored (06 §3.3) → spam filter, redact phone numbers in free text |
| feedback.triaged | feedback.triaged | trigger / all | bg | 5 s / 30 s | logged | — | no | AI triage and clustering result written (06 §3.4) → route by category to the owning team |
| feedback.surveyEligible:&lt;key&gt; | feedback.survey(k).eligible | provider / pick | sync-only, **RP** | 20 ms / 100 ms | fail-open (targeting rules decide) | `boolean \| undefined` | yes | survey eligibility for a user when in-app content is fetched (06 §3.5, 05 §11.6) → NPS only for accounts with five seats or more in the app DB |

### 5.6 Messaging, journeys, offers and links (05 §11–§14, track G)

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| messaging.renderVars | messaging.renderVars | provider / merge | sync-only | 50 ms / 200 ms | fail-open (send without them; missing vars render empty) | `{[var]: JsonValue}` | yes | template render of each delivery (05 §11.5), before `messaging.beforeSend` → personalized fields from the app DB |
| messaging.send:&lt;slug&gt; | messaging.channel(slug).send | manipulator adapter / single | durable | 30 s / 5 min | retried → delivery `failed` | `{status: "sent" \| "failed", providerId?, error?}` | no | channel of kind `script` (05 §11.4) → in-house SMS gateway, a WhatsApp provider without a built-in kind |
| messaging.pickSendTime | messaging.pickSendTime | provider / pick | sync-only | 50 ms / 500 ms | fail-open (quiet-hours rule) | ISO timestamp within the next 7 days | yes | scheduling step after caps and quiet hours (05 §12.1–§12.2) → per-user send-time optimization |
| messaging.deliveryUpdated | messaging.deliveryUpdated | trigger / all | bg | 5 s / 30 s | logged | — | no | a delivery changes status: sent, delivered, bounced, opened, clicked, unsubscribed, complained (05 §11.3–§11.4) → CRM activity sync |
| messaging.preferencesChanged | messaging.preferencesChanged | trigger / all | sync+bg (lane) | 5 s / 30 s | logged | — | no | preference center or Op change (05 §11.8) → mirror the opt-out to an external ESP (compliance) |
| journeys.enrolled:&lt;jrn&gt; | journeys.journey(k).enrolled | trigger / all | bg | 5 s / 30 s | logged | — | no | an enrollment starts (05 §11.2) → CRM stage update |
| journeys.exited:&lt;jrn&gt; | journeys.journey(k).exited | trigger / all | bg | 5 s / 30 s | logged | — | no | an enrollment ends: completed, goal, exit criteria, removed (05 §11.2) → attribution of journey outcomes |
| offers.granted | offers.granted | trigger / all | bg | 5 s / 30 s | logged | — | no | `Ket.Offers.grant/3` writes an offer (05 §11.7) → push notification through the app's own service |
| links.resolve | links.resolve | provider / pick | sync-only, **RP** | 20 ms / 100 ms | fail-open (stored URL) | URL string | yes | `/l/<slug>` redirect of a link created with `resolve: "script"` (05 §14.2) → platform-aware deep links (App Store, Play, web) |

### 5.7 Webhooks in and out (03 §6.2, 08 §3.3)

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| webhooks.verify:&lt;name&gt; | webhooks.incoming(n).verify | provider / pick | sync-only, **RP** | 50 ms / 200 ms | **fail-closed** (401, nothing persisted) | `boolean` | no | `POST /i/v1/hooks/<whk_id>` of an incoming webhook with `verify: "script"`, before persist and 202 → vendors whose signature scheme no preset covers |
| webhooks.beforeDeliver | webhooks.beforeDeliver | manipulator pre / chain | sync-only | 200 ms / 2 s | fail-open (original body) | `{body?, skip?}` | no | outbound delivery job before signing (08 §3.3), with the endpoint in ctx → reshape payloads for a receiver, drop noisy types per endpoint |
| webhooks.deliveryFailed | webhooks.deliveryFailed | trigger / all | bg | 5 s / 30 s | logged | — | no | a delivery fails for good or an endpoint is auto-disabled (08 §3.3) → alert the receiving team |

### 5.8 Compliance (06 §5)

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| compliance.dsrCreated | compliance.dsrCreated | trigger / all | bg | 5 s / 30 s | logged | — | no | a DSR is created by any channel, incl. the data request form (06 §5.6.1, 14 §14) → open a ticket for the DPO |
| compliance.dsrExport | compliance.dsrExport | provider / merge | durable | 60 s / 15 min | retried; then the DSR is marked partial with an alert | `{sections: [{name, data}], files?: KetFile[]}` | no | DSAR access export (06 §5.6.4) gathers app-side data next to Ket's own stores (the access counterpart of `users.deleted`) → include orders from the app DB |
| compliance.dsrCompleted | compliance.dsrCompleted | trigger / all | bg | 5 s / 30 s | logged | — | no | a DSR completes (webhook `dsr.completed`) → confirmation mail through the app |
| compliance.consentChanged | compliance.consentChanged | trigger / all | sync+bg (lane) | 5 s / 30 s | logged | — | no | a consent update for a user (06 §5.3) → sync to a CMP or ESP |
| compliance.piiDetected | compliance.piiDetected | trigger / all | bg | 5 s / 30 s | logged | — | no | a new PII finding sample enters the review queue (06 §5.4.2) → alert the privacy team |

### 5.9 Scripts, deployments, jobs and git (03 §9, §10, §21)

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| scripts.beforeDeploy | scripts.beforeDeploy | manipulator pre / deny_wins | sync-only | 2 s / 10 s | fail-open; `closed` allowed | `{deny: message} \| undefined` | no | deploy sequence before activation (03 §9.3) for dashboard, CLI, git push, agent and canary changes; the gate in force is the one already deployed → freeze windows, "tests green on this version" |
| scripts.deployed | scripts.deployed | trigger / all | bg | 5 s / 30 s | logged | — | no | a deployment is activated: deploy, rollback, canary change, pause (webhook `script.deployed`) → changelog to chat |
| scripts.incident | scripts.incident | trigger / all | bg | 5 s / 30 s | logged | — | no | quarantine (03 §3.4), auto-rollback (03 §9.5) or a breaker opening (03 rule 5) → page the script's owner |
| scripts.deployRequestChanged | scripts.deployRequestChanged | trigger / all | bg | 5 s / 30 s | logged | — | no | a deploy request is created, approved or rejected (03 §21.4) → ping approvers |
| jobs.deadLettered | jobs.deadLettered | trigger / all | bg | 5 s / 30 s | logged | — | no | a job or durable hook exhausts its attempts (03 §10, `Ket.Scripts.DeadLetters`) → alert, or re-enqueue after a fix |
| git.beforePush | git.beforePush | manipulator pre / deny_wins | sync-only | 2 s / 10 s | fail-open; `closed` allowed | `{deny: message, refs?: [name]}` | no | receive-pack before ref updates are accepted (03 §21.4) → commit message policy, protected paths |
| git.pushed | git.pushed | trigger / all | bg | 5 s / 30 s | logged | — | no | refs updated (webhook `git.ref_updated`) → kick an external CI |

### 5.10 Members and audit (01 §4, 06 §5.9)

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| members.changed | members.changed | trigger / all | bg | 5 s / 30 s | logged | — | no | a member is added, removed or changes role (webhooks `member.*`) → provisioning sync |
| members.signedIn | members.signedIn | trigger / all | bg | 5 s / 30 s | logged | — | no | a dashboard sign-in, with `newDevice` and IP → security notification on a new device |
| audit.recorded:&lt;action&gt; | audit.entry(action).recorded | trigger / all | bg | 5 s / 30 s | logged | — | no | an audit entry is written (06 §5.9), key = action glob (`secrets.*`) → alert on sensitive actions |

### 5.11 Insights, reports and dashboards (02 §10.9, 15)

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| reports.beforeDeliver | reports.beforeDeliver | manipulator pre / chain | sync-only | 5 s / 30 s | fail-open (deliver as is) | `{skip?, subject?, narrative?}` | no | scheduled report run before delivery (#157, #290) → skip when nothing changed, add commentary |
| reports.delivered | reports.delivered | trigger / all | bg | 5 s / 30 s | logged | — | no | a report run is delivered (webhook `report.delivered`) → archive the frozen result |
| insights.anomalyDetected | insights.anomalyDetected | trigger / all | bg | 5 s / 30 s | logged | — | no | anomaly detection writes a finding (#115, OD-69) → custom routing by metric |
| dashboards.variableOptions:&lt;name&gt; | dashboards.variable(name).options | provider / pick | sync-only | 1 s / 5 s | fail-open (free text input) | `[{value, label}]` (≤ 1000) | yes | dashboard variable of kind `script` when a dashboard loads (#155) → customer list from the app DB |

### 5.12 Integrations, alerts, backups and request traces (12, 13)

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| integrations.transform:&lt;name&gt; | integrations.import(name).transform | manipulator pre / chain | sync-only | 1 s / 10 s per batch | fail-open (records land unchanged) | {drop?, set?} per record | no | an import run (event, survey or crash source, 12 §8–§9) before records land → map a third-party schema |
| integrations.healthChanged | integrations.healthChanged | trigger / all | bg | 5 s / 30 s | logged | — | no | an integration becomes failing or recovers (12 §2.4) → page |
| alerts.incidentChanged | alerts.incidentChanged | trigger / all | bg | 5 s / 30 s | logged | — | no | an incident opens, is acknowledged or resolves (12 §4.2) → custom on-call routing |
| backups.finished | backups.finished | trigger / all | bg | 5 s / 30 s | logged | — | no | a backup succeeds, fails or fails verification, a restore finishes (13 §10, webhooks `backup.*`, `restore.*`) → report to the ops channel |
| traces.decide | traces.decide | provider / pick | sync-only, post-response | 20 ms / 100 ms | fail-open (13 §16.4 decision) | `boolean \| undefined` (keep) | yes | `trace.decide` between steps 3 and 4 of 13 §16.4; requires a `when` prefilter → keep every trace of enterprise customers read from the app DB |
| traces.kept | traces.kept | trigger / all | bg | 5 s / 30 s | logged | — | no | a trace is kept as error, slow or forced (13 §16.4) → post the trace link to the incident channel |

### 5.13 Computed values and platform events

| Hook id | Script API | Role / compose | Variant | Timeout | Fail mode | Result / effects | R-27 | Call site → use case |
|---|---|---|---|---|---|---|---|---|
| computed.changed:&lt;key&gt; | computed.value(k).changed | trigger / all | bg | 5 s / 30 s | logged | — | no | `Ket.Computed.put` writes a value (02 §11.3; webhook `computed.updated`) → mirror to the app's cache |
| platform.trigger:&lt;type&gt; | platform.event(type).trigger | trigger / all | bg | 5 s / 30 s | logged | — | no | any type of the outbound webhook catalog (08 §3.3, `Ket.Webhooks`) is enqueued; the script gets the same envelope an endpoint would → `key.created`, `share.created`, `project.created`, `environment.*` without an HTTP endpoint |

### 5.14 Counts

| Subsystem | New families | Triggers | Manipulators | Providers |
|---|---|---|---|---|
| Ingest, events, pipelines, exports | 6 | 4 | 2 | 0 |
| Users, identity, groups, cohorts | 5 | 2 | 0 | 3 |
| Flags, experiments, policies | 10 | 5 | 1 | 4 |
| AI proxy | 16 | 5 | 5 | 6 |
| Crashes, feedback, surveys | 6 | 3 | 2 | 1 |
| Messaging, journeys, offers, links | 9 | 5 | 1 | 3 |
| Webhooks in/out | 3 | 1 | 1 | 1 |
| Compliance | 5 | 4 | 0 | 1 |
| Scripts, deployments, jobs, git | 7 | 5 | 2 | 0 |
| Members, audit | 3 | 3 | 0 | 0 |
| Insights, reports, dashboards | 4 | 2 | 1 | 1 |
| Integrations, alerts, backups, traces | 6 | 4 | 1 | 1 |
| Computed, platform events | 2 | 2 | 0 | 0 |
| **Total** | **82** | **45** | **16** | **21** |

Search and tools (16) add J's 8 families (1 trigger, 5 manipulators, 2 providers) on their own track; R-27 adds one provider. With the 40 built families, the v1 catalog has 131 families.

Not added, on purpose: a per-event property provider (`events.transform` already sets properties per batch), a crash assignee provider (`crash.report` has `crash.assign`), a referral conversion trigger (`events.trigger:$referral_converted` is the documented path, 05 §14.1), sign-in providers (a script could lock every admin out), exposure triggers (volume; exposures are events and `events.trigger` covers them).

## 6. Types (planned; land in `@ket/script-types` with their rows)

```ts nocheck planned types (R-36): each lands in packages/script-types/index.d.ts and the 03 §7 block with its #342–#349 row
type HookRole = "trigger" | "manipulator" | "provider";
type HookStage = "pre" | "post" | "adapter";
type DenyVerdict = { deny: string } | undefined;

// 5.1 ingest
interface IngestWarningContext extends BaseContext { warning: { kind: string; event: string | null; property: string | null; count: number; sample: JsonValue } }
interface EventDefinitionContext extends BaseContext { definition: { name: string; firstSeenAt: string; sdk: string | null } }
interface DestinationBatchContext extends BaseContext { destination: { name: string; kind: string }; events: ReadonlyArray<KetEvent> }
type DestinationTransformResult = { drop?: string[]; set?: Record<string, JsonObject>; rename?: Record<string, string> } | undefined;
type DestinationDeliverResult = { delivered: number; failed?: string[] };
interface ExportContext extends BaseContext { export: { id: string; kind: "batch" | "adhoc"; format: string; rows: number; url: string | null } }
// 5.2 users
interface MergeDecisionContext extends BaseContext { from: HookUser; into: HookUser; reason: "identify" | "alias" }
interface PropertyChangeContext extends BaseContext { user: HookUser; property: string; old: JsonValue | null; new: JsonValue | null }
interface ComputeUserPropertyContext extends BaseContext { user: HookUser; property: string }
interface GroupContext extends BaseContext { group: { type: string; key: string; props: JsonObject; created: boolean } }
interface CohortMembersContext extends BaseContext { cohort: { key: string; id: string }; candidates: ReadonlyArray<string> | null; page: number }
type CohortMembersResult = Record<string, boolean> | { members: string[] };
// 5.3 flags
interface FlagContextEnrich extends BaseContext { user: HookUser | null; flags: ReadonlyArray<string>; context: JsonObject }
interface FlagBucketContext extends BaseContext { user: HookUser | null; flag: { key: string; bucketBy: string } }
interface FlagChangeContext extends BaseContext { flag: { key: string }; actor: { kind: string; id: string }; change: JsonObject; comment: string | null }
interface RolloutGuardContext extends BaseContext { flag: { key: string }; plan: JsonObject; step: number }
type RolloutGuardResult = { healthy: boolean; reason?: string; value?: number };
interface ExperimentMetricContext extends BaseContext { experiment: { key: string }; metric: { name: string }; units: ReadonlyArray<{ id: string; variant: string; exposedAt: string }> }
// 5.4 AI
type BudgetDecision = { allow: true } | { deny: { code: string; message: string } } | { model: ModelPick } | undefined;
type CachePolicy = { bypass?: boolean; ttlMs?: number; keyExtra?: string } | undefined;
type GuardrailVerdict = { action: "allow" | "flag" | "redact" | "block"; paths?: string[]; message?: string } | undefined;
type ResponseRewrite = { content?: string; redact?: string[] } | undefined;
interface AiDeniedContext extends AiRequestContext { denial: { reason: "budget" | "rate_limit" | "rule" | "guardrail" | "key_limit"; code: string } }
interface EvalScorerContext extends BaseContext { item: { input: JsonValue; output: JsonValue; reference: JsonValue | null }; run: { id: string } }
// 5.5–5.13: one ctx per row, named <Subject>Context; results as in §5
```

Each row's ctx extends the existing `BaseContext` (env, config, logs, utils) and reuses `HookUser`, `AiRequestContext`, `ModelPick` and `KetFile`; nothing here adds a second declaration of an existing type (the single-source rule of 03 §7 holds).

## 7. Request script grouping (`allowRequestScriptGrouping`)

### 7.1 Chain resolution

At request entry, once the request type, env and route are known (and for AI after the body is parsed, so the requested model is known), `Ket.Scripts.Group.resolve/2` computes the request's **chain**:

1. From the env's compiled registry (03 §6.3 step 1), take every hook id whose family has this request type in `request_chain`, in `order`.
2. Narrow by facts known now: the AI alias's possible targets (only the `ai.provider.*` scripts of custom providers among them), the flags the request evaluates (only `flags.evaluate:<key>` and flags.bucketKey:&lt;key&gt; of those flags, all of them for an evaluate-all), the route's `http.route` or `computed.compute` key.
3. Resolve each handler's version: the canary pick for the request's bucketing unit (user, else request id) and branch routing (03 §21.7, flag evaluations memoized for the request). Stable and canary chains are different chains.
4. Drop handlers whose `when` prefilter is false on what is known at entry (re-checked at the step with the full ctx).

Example, an AI chat request with a conversation: ai.onRequest.beforeRoute → ai.budget.decide → `ai.conversation.started` / `ai.conversation.newMessage` → `ai.onRequest.initialPickModel` → ai.onRequest.resolveAlias (R-27) → ai.onRequest.pickProvider → ai.cache.policy → ai.messages.compact → `ai.onRequest.beforeSend` → `ai.provider.convertRequest:<slug>` → (upstream) → `ai.provider.convertStream:<slug>` / ai.response.rewriteStream → `ai.onResponse`; `ai.onRequest.onError` on the error path; J's tool hooks inside the tool loop; then the triggers (`ai.onResponse.background`, `ai.conversation.newMessage.background`, J's tool-call triggers, ai.request.aborted).

The chain id is the first 12 hex of SHA-1 over the ordered `(hook id, version key, priority)` list plus the registry version. It names the grouped bundle (§9) and is what prewarming learns (§8).

Grouping applies when the chain has at least `grouping.minHandlers` sync handlers (default 2) or one sync handler plus background triggers; a single-hook request keeps the plain path (one invoke is already one checkout).

### 7.2 One checkout per request

Ungrouped, every handler is a router pick, an in-flight slot, a config-ref check, a ctx encode and a UDS round trip (03 §3.3, §4). Grouped:

- **Process pick**: rendezvous hash on the chain id (top two, least loaded, the 03 §3.3 rule with `chain_id` in place of `version_key`). All steps of the request run on that process.
- **Open** (`POST /group/open`, at chain resolution, not awaited by the request): `{group: req_…, chain, keys: [version keys], config: full | {v}, base: {user, request summary, env}}`. The host fetches the grouped bundle once (`GET /bridge/v1/bundle/group/<chain>`, §9), loads every isolate of the chain in parallel with `env.LOADER.get(key, …)` (per-version keys, so isolates are shared with ungrouped work and other chains), and keeps a session `{base, keys, deadline}` for the request (TTL = request deadline + 5 s). The first step waits only for the isolates it needs.
- **Step** (`POST /group/step`, one per hook point, on a kept-alive connection): `{hook, handlers: [{inv, key, deadline_ms, opts}], compose, ctx: delta}`. The ctx carries only the hook's own fields; the session's `base` supplies user, request summary and config. The host runs the handlers by `compose` (§4.1) inside the process and returns per-handler `{status, result, effects, logs, cpu_ms, bridge}`.
- **Background** (`POST /group/background`, after the response is sent, 13 `post_response` phase): every non-durable trigger handler the request fired, in one call, each with its own invocation id; the host runs them concurrently (`Promise.allSettled`) and answers per handler. Durable triggers keep their path (hook WAL or Oban, 03 §10); they are not batched.
- **Close** (`POST /group/close`) at request end, or the TTL.

The group holds no in-flight slot of its own: each handler invocation counts against `KET_SCRIPTS_MAX_INFLIGHT` while it runs, as today. Load shedding (03 §6.3) is unchanged per handler.

### 7.3 Isolation inside one process

Grouping changes how many round trips and picks a request costs, not what a script can see or do:

- **Globals and npm code**: each script version runs in its own isolate (loader key `scv_<id>:<sha12>:<env8>`, 03 R2). The group only decides that the request's isolates live on the same process; no module, global or prototype is shared between scripts.
- **Capabilities and grants**: every handler invocation in a step has its own `inv_…` in `:ket_inflight` with its own deployment grants, the variant's op allowlist and its own limits (03 §5.3). The bridge checks each call against that entry exactly as ungrouped; a script's bridge handle carries its own invocation id, so script A can never act with script B's grants.
- **Deadlines and CPU**: each handler has its own deadline (host `withDeadline`, Elixir watchdog). A CPU-bound handler blocks the process as it would ungrouped (one event loop per process, 03 §3.1); the watchdog kills the process, every in-flight handler fails `killed`, the group is marked broken, and the request's remaining steps run ungrouped on other processes (§7.6). Suspicion points and quarantine stay per version.
- **Failures**: a handler that throws or times out produces its own error result; the host catches it per handler and the step continues by `compose` (fail-open skips it, `closed` ends the chain). One script's exception never discards another's result.
- **Canaries**: the chain is resolved after the canary pick, so two versions of one script never run in one request; both versions may be loaded on the same process for different requests, as today.
- **Env separation**: a group belongs to one env (the loader keys carry `env8`); a chain never spans envs.

### 7.4 Composition in the host, authority in Elixir

To save round trips the host runs a `chain` or `pick` step itself: for `pick` it stops at the first defined result (later handlers are not invoked, as ungrouped); for `chain` it builds handler n's ctx from n−1's output with `applyView(hook, ctx, output)`, a pure function generated from `hooks.json` (`writes` paths and effect shapes) into `@ket/script-runtime`, the same code the shim uses for local `ctx.set*` views. Results are pre-validated in the host with validators generated from the same `result_schema`.

Elixir stays the authority: it re-validates every handler's result and effects (03 rule 7), applies effects through the owning context, and checks that the host's view of each chain step equals its own application. A mismatch (which the differential tests make a bug, §12) increments `ket_scripts_group_mismatch_total`, discards the step's outputs and re-runs that step ungrouped, so the request still gets the ungrouped result.

### 7.5 Tracing and logs

- Spans per hook stay separate (13 §15.1): `script <slug> <hook>` per handler, with `script.invoke` replaced by `script.step` children; new spans `script.group.open` (attributes `ket.chain`, `ket.prewarmed`, `ket.prefill_hits`, `ket.isolates_loaded`) and `script.group.background` (`ket.phase = post_response`, one child per trigger handler).
- `script_invocations` rows stay one per handler; new columns `chain_id`, `grouped`, `prewarmed`, `prefilled` (§11.2).
- 13 §16.2 gains `scripts.chain_id` (string) and `scripts.grouped` (bool) for trace expressions.

### 7.6 Fallbacks

The ungrouped path is always available and correct: grouping off (setting or `KET_SCRIPTS_GROUPING=off`), chain under `minHandlers`, open failed, process killed mid-request, a step mismatch, a hook not in the computed chain (a conditional hook the narrowing dropped), a remote scripts node (03 §6.3 cluster rule: the group opens on the scripts node the edge forwards to; a node without the `scripts` role forwards each step there with `:erpc`, the group lives on the scripts node).

### 7.7 Settings

`allowRequestScriptGrouping` is on by default, settable at instance, org and env level (env ?? org ?? instance ?? default), with an override per request type (`grouping.requestTypes: {ai: true, flags: true, computed: true, fn: true, ingest: false, …}`; ingest's sync event hooks run in per-user lanes at the shard owner, not on the request, so they are not grouped). `KET_SCRIPTS_GROUPING=off` is an instance kill switch that wins over every setting.

## 8. Chain learning and prewarming (`allowPrewarming`)

### 8.1 Shapes

A **shape** is what is known about a request early, at two moments:

- **headers shape** (in `KetWeb.PathDispatch`, after route match, auth and env resolution, before the body is read): `(env, request.type, request.route, request.method, auth.kind)`;
- **body shape** (after parsing): the headers shape plus `ai.model` (the requested model or alias) for AI, the evaluated flag keys hash for flag requests, the route or compute key for `fn`/`computed`.

### 8.2 Learning

Every request with a script chain records `(shape → chain id actually used)`, where "actually used" is the set of handlers that were invoked or answered from cache (the computed chain of §7.1 is what *can* run; learning keeps what *did* run, so conditional hooks and prefilters are reflected). Recording is free for the first `prewarm.learnRequests` (default 20) requests of a shape, then sampled 1 in 16. Per node, ETS `:ket_chain_stats` keeps per shape the top 4 chains with decayed counts (half-life 10 min). Every 60 s each node upserts its hot shapes into the app-DB table `script_chain_stats (env_id, shape_hash, shape JSON, chain_id, version_keys, hits, last_seen_at)` so a restarted node starts warm. A shape is **hot** when it saw ≥ 1 request/min over the last 10 min and its top chain has ≥ `prewarm.minShare` (default 0.8) of its requests.

### 8.3 Prewarm on arrival

When a request matches the prewarm settings (§8.4) and its headers shape is hot, PathDispatch casts `Group.prewarm(chain, req_id)` before reading the body: the chain's process is picked (§7.2) and `POST /group/open` is sent with the learned version keys, so the isolates load while the body is read and parsed. When the body shape confirms the chain, the real open reuses the session (same `req_…`); when the computed chain differs, the session is extended with the missing keys and the miss is counted (`prewarm.outcome = mismatch`). TLS and HTTP/2 are terminated before PathDispatch, so headers time is the earliest point Ket sees a request.

Prewarm also runs:

- on deploy: learned chains containing a redeployed script are remapped to the new version keys and opened on their processes (the deploy's 5 s readiness bound of 03 §3.3 includes them);
- on process ready: the 32 hottest chains previously routed to it (replacing the per-version rule of 03 §3.3 when grouping is on);
- on boot: hot shapes from `script_chain_stats` seen in the last 24 h.

### 8.4 Settings

Global (instance) settings, overridable per env:

```json
{
  "allowPrewarming": true,
  "prewarm": {
    "match": { "all": true, "envs": [], "requestTypes": [], "expression": "" },
    "learnRequests": 20, "minShare": 0.8, "maxHotChains": 64
  }
}
```

A request is prewarmed when `allowPrewarming` resolves true for its env and it matches: `all`, or its env is in `envs`, or its type is in `requestTypes`, or `expression` (KEX) is true. The expression uses the 13 §16.2 variables that exist at headers time (`request.type`, `request.route`, `request.method`, `request.ip`, `request.user_agent`, `request.sdk`, `request.hour`, `request.weekday`, `geo.*`, `auth.*`, `env.*`, `project.id`, and `user.id` when a header names the user); the others are null there, so comparisons with them are false (OD-47). Example: `request.type == "ai" && auth.kind == "sk"`. Env-level settings can turn prewarming off or narrow `requestTypes`.

### 8.5 Memory

OSS workerd never evicts isolates (03 §1), so prewarming spends memory that only a process recycle returns. Bounds:

- at most `maxHotChains` hot chains per env are prewarmed, LRU by request rate;
- at most `KET_SCRIPTS_PREWARM_MAX_ISOLATES` (default 64, half of the 128 isolate cap) isolates per process are loaded by prewarming; prewarm never triggers a recycle by itself, it stops at the bound;
- a chain cold for 30 min is no longer prewarmed (its isolates leave with the next recycle, 03 §3.3).

With `KET_MEMORY_PROFILE=small` (Later #279) prewarming is off (`KET_SCRIPTS_PREWARM` defaults to `auto` = on except in the small profile), boot prewarm is skipped and the dashboard shows the toggle disabled with the reason; learning keeps running (one ETS table, sampled), so switching the profile back resumes warm. Grouping stays on in the small profile: it holds no memory beyond a session map entry per in-flight request. #279's idle targets are measured with prewarming off; the idle baseline job reports prewarmed isolates as their own line.

## 9. Grouped bundle cache and invalidation

- **Format**: one file per chain: a header (format version, chain id, the ordered version keys, per-version module offsets and sha256) followed by each version's built bundle (03 §9.2) as stored, plus the compiled step plan (hook order, compose, handler lists, deadlines, compiled `when` prefilters as KIR). The host uses the header to serve `LOADER.get(key, …)` for each version from the one fetch.
- **Key**: SHA-1 over the sorted version-key sha1s, the registry version, the HookCatalog version and the host API version. Built lazily on the first open of a chain on a node, written to BundleCache (disk LRU; grouped bundles may use at most 25 % of its 2 GiB).
- **Invalidation**: the key is content-addressed, so a new script version, a registry change or a catalog change produce a new key; nothing stale can be served. In addition, every change that alters chain resolution (deploy, rollback, canary start/stop/percentage, pause, quarantine, branch-flag change, handler order override, hook registry reload) is broadcast on PubSub `scripts:registry` (03 §6.3) and each node drops the learned chain entries and step plans that contain an affected `(script, env)`; old grouped bundles age out of the LRU.
- **Sessions in flight** keep the chain they opened with (a request never switches version mid-flight; the canary and stable rules already guarantee this per request).

## 10. Prefill of cached outputs (R-27)

### 10.1 Rule

At group open, for every handler in the chain whose registration declares `deps` (R-27), Ket computes the R-27 key and looks it up, all keys in one `Cachex` multi-get. A hit is attached to the step plan; at that step the handler is not invoked and its stored result and effects are applied (the R-27 hit path, now resolved up front). A handler whose every hook is a hit is left out of the isolate list, so its isolate is not even loaded.

### 10.2 Only stable deps are prefilled

A dep path is prefilled only when no earlier manipulator in the chain may write it (catalog `writes`, §3.3): `user.*`, `config`, `env` and request fields that no earlier hook rewrites are known at open; `request.messages` after a beforeRoute handler, or `input.*` of a later step, are not. Handlers with any unstable dep are looked up at their step, as plain R-27 does. This keeps prefill identical to the ungrouped result: the fingerprint is always computed from the same values the handler would have seen.

### 10.3 Invalidation

Inherited from R-27: the key holds the script version sha1, so a redeploy misses; TTL and `scripts.cache.clear` apply. Prefill adds no store of its own. Bypass rules of R-27 (tests, replays, dry runs, scratch) also bypass prefill.

## 11. Settings, Ops, observability and dashboard

### 11.1 Settings object

Stored in `instance_settings` (key `scripts.runtime`), the org's `settings.scripts.runtime` and the env's `settings.scripts.runtime`; resolution env ?? org ?? instance ?? default, field by field.

| Field | Default | Scope |
|---|---|---|
| `allowRequestScriptGrouping` | `true` | instance, org, env |
| `grouping.requestTypes` | all request types with request-path hooks except `ingest` | instance, org, env |
| `grouping.minHandlers` | 2 | instance |
| `allowPrewarming` | `true` (off in the small memory profile) | instance, org, env |
| `prewarm.match` | `{all: true}` | instance (env may narrow) |
| `prewarm.learnRequests` / `minShare` / `maxHotChains` | 20 / 0.8 / 64 | instance |
| `requestBudget.<type>` | §4.3 | instance, org, env |

### 11.2 Ops (registry, so REST, MCP and agent tools, R-3)

| Op | Permission | Effect |
|---|---|---|
| `script_runtime_settings.get` | `scripts:read` | effective settings for a scope with the source of each field |
| `script_runtime_settings.update` | `scripts:admin` (instance scope: `instance:admin`) | patch at a scope, audited |
| `script_runtime_settings.test` | `scripts:read` | evaluates the prewarm match and the computed chain for a sample request description (type, route, env, model, user) |
| `script_chains.list`, `script_chains.get` | `scripts:read` | hot chains per env: shape, chain id, scripts and hooks in order, req/min, warm processes, prewarm hit rate |
| `script_chains.forget` | `scripts:deploy` | drops a learned chain (it is learned again if traffic continues) |
| `script_runtime.stats` | `scripts:read` | grouping rate, checkouts saved, prewarm hit/mismatch/late, prefill hits, budget exhaustions, mismatch count, per env and node |
| `script_handlers.set_order` | `scripts:deploy` | §4.2 |
| `scripts.hooks_catalog` | `scripts:read` | exists; each family gains `role`, `stage`, `compose`, `background_only` and a `role` filter |

Scripts reach none of these except the read Ops (allowlists of 03 §5.4 unchanged).

### 11.3 Observability

- `script_invocations` (ClickHouse, DuckDB, Doris per R-25) gains `chain_id String`, `grouped UInt8`, `prewarmed UInt8`, `prefilled UInt8` (migration with the existing `ket:dsr` and `ket:sql_exposed` headers).
- Metrics: `ket_scripts_group_opens_total{env, outcome}`, `ket_scripts_checkouts_saved_total{env}` (handler invocations minus process picks), `ket_scripts_prewarm_total{env, outcome = hit | late | mismatch | miss}`, `ket_scripts_prefill_total{env, outcome = hit | miss | unstable}`, `ket_scripts_budget_exhausted_total{env, type}`, `ket_scripts_group_mismatch_total`.
- Ops alert metrics (12 §4.2) gain `scripts.prewarm_hit_rate` and `scripts.group_mismatch`.

### 11.4 Dashboard (`apps/web/DESIGN.md`, R-24)

- **Scripts → Runtime settings** (env page, with an instance version under `/admin`): two toggles with one-line consequences ("Each request loads its scripts once and runs them on one process", "Matching requests start loading their scripts before the body arrives; uses up to N isolates per process"), the prewarm match editor (all, envs, request types, KEX with 13 §16.2 autocomplete and the `test` Op), request budgets per type, and stats cards (grouping rate, checkouts saved per minute, prewarm hit rate, prefill hit rate, budget exhaustions). No page description copy.
- **Hot chains** table: shape, chain (script chips in order with role badges), req/min, warm processes, hit rate, Forget.
- **Hook list and script editor**: role badges and stage, the per-request-type chain view (from `hook-chains`), and the per-env order editor (drag) for multi-handler hooks.
- Invocation drawer: chain id, grouped, prewarmed, prefilled chips; the request trace link (13) shows the group spans.

## 12. Correctness tests

- **Grouped ≡ ungrouped** (differential, `test/ket/scripts/group_differential_test.exs` with real workerd): for a corpus of chains (every request type, 1–5 handlers per hook, every compose kind, fail-open and closed handlers, throwing, slow and invalid-result handlers, canary and branch routing), the same requests run with grouping on and off must produce identical call-site results, effects, applied state, invocation statuses and bridge side effects (KV writes compared by idem key). A StreamData property generates chains from the catalog.
- **Isolation**: a script writing a global sees nothing of another script's globals in the same group; a bridge call with script A's handle inside a grouped step fails A's grants, not B's; a handler killed by the watchdog fails only the in-flight handlers, and the rest of the request completes ungrouped.
- **Invalidation**: after deploy, rollback, canary change, pause, quarantine, branch-flag change and order override, no request uses the old chain, step plan or grouped bundle; learned chains are remapped and prewarmed.
- **Prefill respects deps**: changing a declared dep misses; a dep written by an earlier manipulator is never prefilled; prefilled and step-time hits give the same result as invoking; bypass contexts never prefill.
- **Budgets**: a chain over `syncMs` skips the rest with each hook's fail mode; triggers are unaffected.
- **Prewarm**: headers-time prewarm loads the chain before the first step (asserted with a slow body); matching rules (all, env, type, expression with null variables); the isolate bound holds; the small profile disables it.
- **Roles**: `background_only` and sync-only deploy errors; `deny_wins`, `merge` and `pick` semantics; external eligibility from `role`.

## 13. Plan-registry, hooks-dts and plan-types

- Until a family is built, it appears only here and only as plain text, and its types only in the `ts nocheck` block of §6. `plan-registry` checks code spans only, `plan-types` skips `ts nocheck` blocks and `hooks-dts` reads `index.d.ts` and `hooks.json`, so master stays green with this plan merged (checked when this file was written: all three pass).
- When a row of §5 is built (#342–#349): the family is added to `HookCatalog` with its role fields, `mix ket.gen.hooks` regenerates `hooks.json` and the references, its types go into `index.d.ts` and the 03 §7 block, its row moves to the 03 §6.2 table (with code spans) and is deleted from §5 here; from then on `plan-registry` and `hooks-dts` check it.
- New env vars (`KET_SCRIPTS_GROUPING`, `KET_SCRIPTS_PREWARM`, `KET_SCRIPTS_PREWARM_MAX_ISOLATES`) are registered in 01 §10.4. No new id prefix: the group id is the request's `req_…`, chain ids are hashes.

## 14. Performance (design targets; harnesses built, not run)

- Grouped AI request with 3 sync hooks: ≤ 1 process pick and ≤ 1 config send instead of 3; added latency per step ≤ the plain invoke's p50 minus 30 % (the router pick, ctx base encode and config check removed); harness `server/bench/scripts/group_steps.exs`.
- Flag evaluate-all with 12 script rules: one step with 12 handlers instead of 12 invokes; harness `server/bench/scripts/group_flags.exs`.
- Headers-time prewarm: first-step isolate wait ≤ 1 ms p99 for a hot chain when the body takes ≥ 5 ms to arrive; harness `server/bench/scripts/prewarm_arrival.exs`.
- Learning overhead ≤ 2 µs per request after warm-up (one sampled ETS update).

## 15. Docs (markdown, R-4)

`docs/guides/scripts/hook-roles.md` (roles, naming, composition, ordering and the order editor, budgets, fail modes, external eligibility), `docs/guides/scripts/runtime-performance.md` (grouping, prewarming, bundle cache, prefill, memory profile, settings and their consequences, reading the stats), one recipe per subsystem batch (§5.1–§5.13), and the generated `hooks.md`, `hook-chains.md` and `hook-roles.md` (§4.5).

## 16. Risks and open questions (defaults chosen)

1. **Grouping default per request type** — default on for every type with request-path hooks except `ingest` (lanes). Alternative: AI only first.
2. **Prewarming default** — `allowPrewarming` on with `match.all` (features default yes), bounded by §8.5; off in the small profile. Alternative: off until a member enables it.
3. **Host composition vs Elixir round trips** — default: the host composes `chain` and `pick` steps with generated views and validators, Elixir re-validates and falls back on mismatch (§7.4). Alternative: one round trip per handler inside the session (safer, fewer savings).
4. **Holding processes per request** — a group never holds an in-flight slot between steps; a long streaming AI request keeps only its session entry. Risk: chain affinity loads a version on more processes than version affinity; mitigated by the isolate cap and recycle.
5. **Sign-in and auth providers** — not added (lock-out risk). Alternative: a members.beforeSignIn validator with a break-glass bypass for owners.
6. **ai.response.rewrite forces buffering** of a non-streaming response that could otherwise pass through; the deploy diff shows it. Alternative: only on the translated path.
7. **R-27 dependency** — prefill (#353) needs #209/#210 from `plan/r27`; until they merge, #353 waits and grouping ships without prefill.
8. **J unification** — J's badge words (Trigger, Processor, Handler) stay on `/ai/tools` as stage labels; when #308/#309 build J's families they set `role` and `stage` per §3.4.
