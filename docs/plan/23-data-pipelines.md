# 23 — Data pipelines: actions, transformations, destinations, ELT and endpoints

Status: v1 plan · 2026-12-04. Owner ruling R-42 (10-decisions Part 2). Roadmap milestone **L · Data pipelines** (09, #435–#465), built after K. This file is binding for actions, the ingest transformation pipeline, real-time event destinations and warehouse batch exports, warehouse and SaaS sources (ELT) with the pipelines catalog, and SQL/KetQL endpoints. Where it disagrees with 02 §6.5 (enrichment order), 02 §12 (destinations, the "no streaming export" decision, imports), 02 §13 (governance settings), 03 §6.2 (`events.transform` call site), 03 §12 (warehouse drivers "later"), 08 §3.3 (event destinations), 12 §2.3 (capabilities and catalog) or the Later row #132, this file wins; those sections point here.

Why a new file: five features that each touch the ingest path, the analytics backends and the integrations framework. They share one model of "data moving in and out of Ket" (sources, steps, destinations, materialized outputs), one health surface (the catalog, §9) and one set of limits, privacy and test rules. Putting them in 02 or 12 would split that model across files.

Vendor API facts below come from the vendors' public docs as known on 2026-12-04. Facts not re-checked against the current docs are marked **[verify]**; the build row of each kind confirms them and records fixtures before it lands. Everything here works on ClickHouse, DuckDB and Doris (plan 11): every new analytics table and every query goes through `Ket.Analytics` and its dialect layer.

## 1. Goals and non-goals

Goals

- **G1 Actions.** Named, reusable definitions of "something a user did": events with property filters, or element and URL matchers on autocapture's `$elements_chain`. Each action chooses how it is evaluated: at query time (retroactive), by an ingest-time tag, or both with a backfill. Actions work in insights, funnels, cohorts, flag targeting, journeys and destination filters.
- **G2 Transformations.** One ordered pipeline per env that every event passes before storage: the existing enrichment and governance as built-in steps, template steps (GeoIP, downsampling, drop, bot filter, property filter/flatten/rename, PII hash, URL normalize and more) and script steps that run the declared `events.transform` hook. Each step has a position, an enable toggle and a test panel on sample events.
- **G3 Destinations.** Real-time per-event forwarding read from the WAL with its own cursor, retries, a dead-letter queue, a delivery log and replay; SaaS templates; script destinations (a template plus code with typed inputs); warehouse batch exports to BigQuery, Snowflake, Postgres, ClickHouse, Redshift and Databricks.
- **G4 ELT.** Warehouse, database, file and SaaS sources synced into queryable tables in the analytics backend, joinable with events, with per-table schedules, incremental cursors, schema-drift handling and a run log; one catalog page for every source, destination, export, connector and integration with its health and a sync-now button.
- **G5 Endpoints.** Named SQL/KetQL queries with typed params and versions behind a stable URL; optional scheduled or incremental materialization with freshness; monitoring (calls, p95, bytes read, CPU, errors, cost per key); response cache, rate limits, key scopes and a public or key-protected choice.
- **G6 Every feature is an Op** (R-3): REST, MCP, the agent and scripts use the one registry.

Non-goals

- No external script sources for transformations or destinations: `events.transform` and `pipelines.deliver:<name>` are not eligible for `runtime = 'external'` (R-30, 12 §5.2). n8n, Make and Zapier are reachable as webhook destinations only.
- No visual toolbar for defining actions on the customer's site (owner: not picked); element matchers are built from recent autocapture samples in the dashboard (§3.2).
- No OTel forwarding here: traces, logs and metrics are forwarded by #402 (21 §5.2). No CRM profile or lifecycle sync here: that is #120. Destinations reference both and do not duplicate them (§5.8).
- No pushing ad conversions back to ad platforms beyond the Meta Conversions API the ruling names (marketing analytics ruling: conversion push-back not picked).
- No live vendor accounts in tests: fake vendor servers only (R-1 build rules). No benchmarks run by agents (owner rule); budgets are design targets.

## 2. What exists today

| Piece | Where | Used here for |
|---|---|---|
| Autocapture and element chains | 02 §3.x, `@ket/js` (#39): `$autocapture`, `$rageclick`, `$dead_click` with `$elements_chain` (`tag.class:attr="v"nth-child="n"`, `;`-joined, innermost first, `tokenbf_v1` index) | element matchers of actions (§3.2) |
| Insight engine and cohorts | 02 §10, #30–#32, #31; dialects #194, #197 | action series, funnel steps, cohort conditions |
| Enrichment | 02 §6.5, `Ket.Ingest.Enrich` (#24) | folded into the pipeline as system steps (§4.2) |
| Governance | 02 §13: `blocked_events`, allowlists, `pii_props`, `strict_schema`, `bot_policy` | folded into the pipeline as system steps (§4.2) |
| `events.transform` hook | 03 §6.2 (declared: per batch ≤ 1000 between WAL and batcher, 200 ms / 1 s, fail-open, `{drop, set}`), `server/lib/ket/scripts/hook_catalog.ex`, `index.d.ts` | script steps (§4.5); not wired to a call site today |
| Hook roles and ordering | K: #340 roles, #341 `script_handlers.set_order`, #342 `pipelines.transform:<name>` and `pipelines.deliver:<name>` | the pipeline order drives `events.transform` order; script destinations (§5.5) |
| WAL consumers | 02 §6.6 budgeted consumers, #51; #402's per-destination cursors and `max_lag` | destination delivery (§5.2), the transform stage (§4.3) |
| Batch exports | 02 §12.1, #37: `Ket.Pipelines`, S3/GCS/Azure/HTTP/BigQuery, windows, backfill; `Ket.Pipelines.Export.Local` on DuckDB and Doris (11 §7) | warehouse batch exports (§5.6) |
| Outbound webhooks | 08 §3.3, #107: Standard Webhooks signing, retries, delivery log, redeliver | webhook destination template signing; catalog items |
| Integrations framework | 12 §2, #230: kinds, installs, vault credentials, runs `isr_`, health, `integrations.*` Ops | credentials of every destination template and source kind; new capabilities (§9.1) |
| Analytics import framework | 12 §9, #243: adapters, cursors, overlap windows, runs | cursors, runs and backfill mechanics of ELT (§6) |
| Connectors | 03 §12, #55/#56: Postgres, MySQL, ClickHouse, HTTP drivers, read-only enforcement, egress | read path of database sources (§6.5) |
| SQL insights | 02 §10.9, #155: `kind: sql` insights, KetQL, params, transforms | the authoring base of endpoints (§7) |
| API keys | 01 §4.3, R-19 (#145): grants, surfaces, IP allowlist, expiry | endpoint access (§7.3) |
| Ops alert rules | 12 §4.2, #232: metric catalog, minute evaluator | new pipeline metrics (§9.3) |

# Part A — Actions

## 3. Actions

### 3.1 Model

App-DB table `actions` (`act_`), project-level like event definitions (02 §13), so one definition serves every env:

| Column | Meaning |
|---|---|
| `project_id`, `name`, `key` | display name; `key` (`[a-z][a-z0-9_]{0,62}`, unique per project) is the stable handle in KEX, scripts and APIs |
| `description`, `tags`, `icon` | as event definitions (#363 icons) |
| `steps` | 1..50 steps, ORed: an event matches the action when any step matches (§3.2) |
| `evaluation` | `query` (default), `tagged` or `both` (§3.3) |
| `version` | bumped on every change of `steps`; tagged rows carry it |
| `verified`, `hidden`, audit fields | |

App-DB table `action_coverage` (per env, action and version): `tagged_since` (first event time tagged at ingest), `backfilled_from` (oldest event time the backfill reached), `backfill_status`, `backfill_progress`, `last_error`. It tells the planner which time ranges `event_actions` covers (§3.4).

### 3.2 Steps and matchers

A step is one of:

- **Event step**: `event` (a name, or `*` for any) plus property filters in the insight filter shape (02 §10; `eq neq in not_in contains not_contains regex not_regex gt gte lt lte is_set is_not_set`, on event, person and group properties and promoted columns).
- **Element step**: `event` in `$autocapture` (default), `$rageclick`, `$dead_click` or `$pageview`, plus any of:
  - `selector`: a CSS subset: tag, `.class`, `#id`, `[attr]`, `[attr="v"]`, `[attr^="v"]`, `[attr$="v"]`, `[attr*="v"]`, `:nth-child(n)`, descendant (space) and child (`>`) combinators, up to 10 compound selectors;
  - `text`: exact, contains or regex on the element's text;
  - `href`: exact, contains or regex on the element's `href`;
  - `url`: exact, contains or regex on `$current_url`;
  - property filters as an event step.

Matching runs in two equivalent forms:

- **Structural (Elixir)**, `Ket.Actions.Match`: the chain is parsed once per event into elements (tag, classes, id, attributes, `nth-child`, text, href) and the selector is matched right to left against the innermost-first list. Used by the ingest tagger (§3.4), destination filters (§5.3), the dashboard preview and `utils.actions.matches` (§8).
- **Query (SQL)**, `Ket.Actions.Compile`: each step compiles to a predicate; a selector compiles to one anchored regex over `elements_chain` (the same construction PostHog uses), text and href to attribute regexes, `url` to a `$current_url` predicate. Regexes are built in the RE2 subset of 11's dialect regex and rendered by the dialect: ClickHouse `match()` with the `tokenbf_v1` pre-filter on literal class and tag tokens, DuckDB `regexp_matches()`, Doris `regexp()` **[verify Doris regex engine accepts the subset unchanged]**.
- The chain attribute names (`text`, `href`, `attr__id`, `nth-child`, …) come from the one chain encoder of `@ket/js` (02 §3.x); the compiler, the Elixir matcher and the encoder share a fixture file, and a property test asserts that structural and SQL matching agree on generated chains and selectors on all three backends.

**Building element steps from samples.** Op `actions.element_samples {env, url?, text?, since}` returns recent distinct `$autocapture` chains (≤ 200) with counts; the editor renders each chain as a breadcrumb of elements where the admin clicks the parts to keep (tag, a class, the text, the href, nth-child), and the step's selector is generated from the picks. Live preview: Op `actions.preview {steps, env, range}` returns the match count per step, a daily series and 20 matching events.

### 3.3 Evaluation modes

| Mode | How a query reads it | Ingest cost | History |
|---|---|---|---|
| `query` | the compiled predicate is put into the event filter of the query (retroactive rewrite) | none | everything in retention, always current |
| `tagged` | `event_actions` rows written by the ingest tagger | one structural match per candidate event | from `tagged_since`; older ranges are empty unless a backfill runs |
| `both` | `event_actions` where covered, the predicate elsewhere | as `tagged` | full: a backfill fills `event_actions` back to retention start |

- **Planner** (`Ket.Actions.Plan`, per query and action): `query` → predicate. `tagged` → `event_actions` over the query range; the insight result carries a `coverage_note` when the range starts before `tagged_since`. `both` → `event_actions` when `[from, to]` lies inside `[backfilled_from or tagged_since, now]`, otherwise the predicate for the whole range (no union of the two paths, so results never mix definitions).
- **Reading tagged rows**: counts, unique users, sessions and funnels that need only the columns of `event_actions` read that table alone (it is ordered by `(env_id, action_id, ts)`); queries that need other event columns (breakdowns, property filters on top) join `events` by `uuid` within the same time range.
- **Changing an action** bumps `version`. Tagged rows of the old version stop being read at once; `tagged_since` restarts at the change time, and for `both` a backfill of the new version starts automatically. Old-version rows are removed by `Ket.Actions.Jobs.Cleanup` (daily, lightweight delete or partition rewrite per backend, 11 §4.4).
- Actions used as journey triggers or in flag targeting (§3.5) need ingest tags; the editor shows which uses require `tagged` or `both` and refuses `query` while such a use exists.

### 3.4 Ingest tagging and backfill

- **Where.** The tagger runs in the `events` batcher (02 §6.6) just before each insert, so it sees exactly the events that are stored, after every transformation step (§4.3), whether or not the env is in batch mode. Per env the snapshot holds the compiled structural matchers of every `tagged`/`both` action; candidates are pre-filtered by event name, so non-matching names cost one map lookup.
- **What it writes.** Analytics table `event_actions` (ClickHouse, DuckDB, Doris):

  | Column | Type |
  |---|---|
  | `env_id`, `action_id`, `action_version` | UUID, UUID, UInt32 |
  | `ts`, `uuid`, `event` | event time, event uuid, event name |
  | `user_id`, `distinct_id`, `session_id` | as `events` |
  | `tagged_at`, `source` | write time; `ingest` or `backfill` |

  ClickHouse: `ReplacingMergeTree(tagged_at)`, `ORDER BY (env_id, action_id, action_version, toDate(ts), user_id, uuid)`, TTL from the env retention like `events`; DuckDB and Doris per their 11 §4.1 mappings (Doris Unique Key on the same key). Matching is pure, so the rows of a WAL range are a function of that range: they are inserted after the batch's `events` insert with the batch's deduplication token plus `:act`, and a WAL replay of the range writes the same rows under the same token.
- **Per-user counters.** After the insert the batcher casts the matches per user to the shard owner (`Ket.Shard.record_activity`, 02 §6.9), which updates `action_counts` on the user profile (02 §9.3): `{count, first_ts, last_ts}` per action key. The cast is lossy on crash like the other activity casts; a cold load repairs the counters from `event_actions`. Flag evaluation, computed values and scripts read them (§3.5).
- **Backfill.** `actions.backfill {action, env, from?}` (automatic for `both`): job `Ket.Actions.Jobs.Backfill` on the `exports` queue (priority 2), day windows newest first, each one `INSERT INTO event_actions SELECT … FROM events WHERE env_id = … AND ts in window AND <compiled predicate>` built by the dialect; resumable, cancellable, progress in `action_coverage`; at most one backfill per env at a time (others queue).
- **Hook.** New trigger family `actions.matched:<key>` (background only, per batch of matches; role trigger per 17 §3): fires for tagged matches, e.g. to notify sales when a pricing-page action happens. It is added to `HookCatalog`, `hooks.json`, `index.d.ts` and the 03 §6.2 table by #437.

### 3.5 Where actions are used

- **Insights.** A series, funnel step, retention start/return event, stickiness, lifecycle and paths filter can be `{kind: "action", key}` (InsightSpec, 02 §10), with property filters and breakdowns on top. Experiments metrics can count actions (05).
- **Cohorts.** Conditions "performed action X at least N times in window" (dynamic cohorts, #31) compile through the planner.
- **Flag targeting.** KEX variables `user.actions.<key>.count`, `.first_seen`, `.last_seen` read the profile counters (tagged actions only); cohort-based targeting works with any mode.
- **Journeys.** Trigger "performed action" and wait-until conditions (05 journeys, #117), from the tagger's match signal; tagged actions only.
- **Destinations and webhooks.** Destination filters can list actions, evaluated structurally on each event (§5.3), with any mode.
- **SQL and KetQL.** `matches_action('<key>')` in KetQL expands through the planner; the SQL editor lists `event_actions` for the env.

# Part B — Transformations

## 4. Transformations

### 4.1 Model

App-DB table `transformation_steps` (`tfm_`), one ordered list per env:

| Column | Meaning |
|---|---|
| `env_id`, `position` | order (priority); lower runs first; `transformations.reorder` rewrites positions |
| `kind` | `system` (§4.2), `template` (§4.4) or `script` (§4.5) |
| `template` | template slug for `system` and `template` steps |
| `config` | JSON validated by the template's JSON Schema |
| `filter` | optional KEX expression (05 §3) over the event: the step only touches matching events; empty = all |
| `script_id`, `handler` | for `script` steps: the deployed script and its `events.transform` handler |
| `enabled`, `name`, `note`, audit fields | |

- **Env scope.** Each env has its own pipeline; `transformations.copy {from_env, to_env, steps?}` copies steps (script steps only when the script is deployed in the target env).
- **Snapshot.** Changes bump the env's `config_version` and broadcast `cfg:<env_id>` (02 §13), so every edge node applies a new pipeline within a second.

### 4.2 Built-in steps: enrichment and governance folded in

The existing 02 §6.5 enrichment and 02 §13 governance appear as `system` steps at the top of every pipeline, in their fixed order. They keep their behaviour and settings; the pipeline becomes the one place to see and change them.

| System step | 02 source | Toggle | Settings |
|---|---|---|---|
| Timestamps (receive time, skew, bounds) | §6.5 steps 1–3 | locked | `KET_INGEST_SKEW_THRESHOLD_MS` shown read-only |
| Identity and client | §6.5 steps 4–5 | locked | — |
| GeoIP | §6.5 step 6 | on/off | the GeoIP template's config (§4.4) |
| User agent | §6.5 step 6 | on/off | — |
| Bot classification | §6.5 step 6 | on/off | marks `$is_bot`; dropping is the Bot filter template |
| URL, UTM and referrer parsing | §6.5 step 6 | on/off | — |
| Property promotion | §6.5 step 7 | locked | — |
| Governance | §6.5 step 8, §13 | locked | `blocked_events`, `event_allowlist`, `property_allowlist`, `pii_props`, `strict_schema` (edited here and in event definitions, same settings keys) |
| Heatmap split | §6.5 step 9 | locked | — |

- Turning off GeoIP, user agent, bot classification or URL parsing is new; every other system step stays locked because later stages, identity and DSR depend on it.
- The env setting `bot_policy` (02 §13) becomes the config of the Bot filter template; migration creates that step for envs where `bot_policy` drops bots.
- User steps (templates and scripts) run after the system steps, so they see enriched, governed events: PII-tagged properties are already hashed or dropped before any user step or script sees them.

### 4.3 Execution stages

```
request → Enrich (system steps) → edge-stage user steps → WAL `events` ─────────────→ batchers (+ action tagger), hook consumer, destinations
                                                    └ env in batch mode → WAL `events_raw` → Transform stage (batch-stage steps) → WAL `events`
```

- **Edge stage.** User steps before the first enabled `script` step run inside `Ket.Ingest.Enrich` in the request, as pure functions over the decoded event, before the WAL append. Budget: ≤ 50 µs per event for all edge-stage template steps together (design target; a step over 1 ms per event in the test panel is flagged).
- **Batch stage.** From the first enabled `script` step on, every later step (scripts and templates) runs in `Ket.Ingest.Transform.Stage`, a budgeted WAL consumer on the edge role (02 §6.6). Envs with a batch stage are in **batch mode** (a flag in the env snapshot): their edge writes the enriched events to the WAL table `events_raw` instead of `events`; the stage reads `events_raw` in batches of ≤ 1000 events per env, runs the steps, appends the result to `events` with fsync, then advances its checkpoint. Downstream readers (batchers with the action tagger, the durable hook consumer, destinations) keep reading `events` and always see transformed events.
- **Exactly-once transform.** Because the stage checkpoints after its own fsynced append, a script runs once per batch; a crash between append and checkpoint re-appends the same output under the same deduplication token range (`<node>:events_raw:<segment>:<first>-<last>`), which the batchers dedupe.
- **Sync event hooks** (02 §6.9) run after the edge's WAL fsync and therefore see edge-stage output only; a script step that later drops an event does not undo a sync hook that already ran. The docs say so, and the pipeline page shows it on the first script step.
- **Latency.** Batch mode adds the stage hop (bounded by the script deadline, 200 ms default) before data is queryable; the SDK response is not delayed.
- **Lag.** The stage has a byte budget (default 2 GiB per node) and lag metric `ket_transform_stage_lag_seconds`; over budget it passes batches through untransformed (fail-open, counted as `skipped_lag`) rather than stalling ingest.
- **Metrics per step** (`transformations.stats`): events in, changed, dropped, errors, failed-open batches, p50/p95 time per event (edge) or per batch (stage), last error; kept per minute for 7 days in memory and the app DB rollup `transformation_stats_hourly` (30 days).

### 4.4 Templates

| Template | Config | Notes |
|---|---|---|
| `geoip` | provider (`maxmind_city`, `maxmind_geolite2`, `dbip_lite`, `ipinfo_lite` mmdb **[verify licenses and download terms]**), fields (country, region, city, postal code, lat/lon with precision, time zone, ASN, organization), CDN header preference (12 §3.4), drop IP after lookup | the system GeoIP step is an instance of this template |
| `downsample` | `rate` (0.01–100 %), mode `stable` (by `hash(distinct_id)`, keeps whole users) or `random` (by `hash(uuid)`, deterministic on retry), per-event-name rates, exclusions (identity events `$identify`, `$create_alias`, `$set`, `$groupidentify` are never sampled) | writes `$sample_rate`; insights get an "estimate totals" toggle that scales counts by `1 / $sample_rate` |
| `drop` | the step `filter` is the condition | drops matching events |
| `bot_filter` | known-bot UA list (shipped, updated with releases), hosting ASN list, custom UA regexes, allowlist, `$is_bot` from classification | drops bots; counted as `bot_dropped` warnings |
| `filter_properties` | `keep_only` or `drop` glob lists for properties, `$set`, `$set_once` | `$` SDK context keys kept unless listed |
| `flatten_properties` | separator (`.` or `__`), max depth, arrays (`index` or `json`) | nested objects to flat keys |
| `rename_properties` | `[{from, to}]`, on conflict `keep` or `overwrite` | also for person properties in `$set` |
| `pii_hash` | key globs and value detectors (email, phone, IP, card, IBAN; 06 §5.4.2 detectors), action `hash` (env HMAC as 02 §13), `redact` or `drop` | adds to governance; never weakens it |
| `url_normalize` | on `$current_url`, `$referrer`, `$pathname`: strip query params (all, a list, or all but UTM and click ids), lowercase host, trailing slash, id segments (numeric, UUID, hex ≥ 16) → `:id`, custom regex replacements, keep the original in `$raw_url` | re-derives `host`, `pathname` and UTM columns |
| `set_properties` | `[{key, value}]` with static values or KEX value expressions | e.g. a `plan_tier` derived from other properties |
| `rename_event` | `[{from, to}]` | event definitions follow the new names |

Templates are Elixir modules behind `Ket.Ingest.Transform.Template` (`schema/0`, `run/3` over a batch, `edge_safe?/0`); each is property-tested for idempotence where that is its nature (normalize, flatten) and for never raising.

### 4.5 Script steps (`events.transform`)

- **Wiring.** Each deployed script handler of `events.transform` in the env appears as a `script` step, created at the end of the pipeline and enabled on first deploy. The call site is the batch stage (§4.3): `events.transform` runs per batch of ≤ 1000 events, deadline 200 ms (max 1 s), **fail-open** (on error or timeout the batch passes unchanged and the step's `failed_open` counter rises), result `{drop?: ids, set?: {id: props}}` exactly as 03 §6.2 declares.
- **Order.** The handlers form a manipulator chain (17 §3); the pipeline positions are the chain order, and `script_handlers.set_order` for `events.transform` (#341) is written by `transformations.reorder`, so the two never disagree. Each script sees the output of every step before it.
- **Filters.** A step's `filter` is applied before the call, so a script only receives matching events (fewer invocations).
- **External runtime.** `events.transform` is not eligible for external sources (§1); deploy refuses such handlers (#233).
- **Invocations.** Each call is a normal invocation row with logs and spans (03 §11), `ctx.events` masked per the script's `pii` capability.

### 4.6 Test panel

Op `transformations.test {env, steps?: unsaved pipeline, sample}` runs a pipeline without side effects:

- `sample`: the last N stored events (≤ 100, filters allowed), event uuids, or pasted JSON events.
- Script steps run through `scripts.test` dry-run mode (#365): no writes, bridge reads live or mocked.
- Result per event: the event before and after each step (as a diff), the step that dropped it, per-step time, script logs, and warnings (for example a step that renames a property used by a saved insight or an action).

# Part C — Destinations

## 5. Destinations

### 5.1 Model

App-DB table `destinations` (`dsn_`, per env):

| Column | Meaning |
|---|---|
| `env_id`, `name`, `enabled`, `status` | `status`: `ok`, `degraded`, `holding`, `failing`, `paused` |
| `kind` | `template` or `script` (§5.5) |
| `template` | slug from §5.4 |
| `stream` | `events` (default), `crashes`, `feedback`, `ai_requests` |
| `integration_id` | the install holding credentials (`int_`, capability `event_destination`); several destinations may share one install |
| `inputs` | template or script input values (§5.5); secret inputs live in the vault |
| `filter` | `{events?: names, actions?: keys, kex?: expression}`; all given parts must match |
| `mapping` | template field → KEX value expression or `{{ }}` template over the event and person |
| `pii` | `env_policy` (default), `env_policy_plus` (extra keys and actions), `raw` (audited, `pipelines:admin`) as in 21 §5.2 |
| `delivery` | batch size and delay (within the template's limits), rate limit, retry policy, `on_outage` (`hold` default, `queue`), `log_bodies` (`errors` default, `all`, `none`) |
| `max_lag` | default 6 h or 2 GiB per node, whichever comes first |

### 5.2 Delivery engine

- **Reading.** `Ket.Pipelines.Destinations` runs one reader per WAL table per edge node (`events`, `crash_occurrences`, `feedback`, `ai_requests`) that fans records out to per-destination workers. Each destination keeps its own cursor (WAL position) per node in `wal/<table>/consumers/<dsn_id>` (fsynced each second, like 02 §6.6 checkpoints); WAL segments are kept until every cursor passed them or the destination's `max_lag` is exceeded.
- **Order of work per event**: stream match → filter (§5.3) → PII mode → mapping → template encoder (or the script, §5.5) → batch → send.
- **Delivery semantics.** At-least-once. Every payload carries an idempotency key derived from the event uuid where the vendor supports one (§5.4), and webhook deliveries carry it as `webhook-id`.
- **Retries.**
  - In the worker: up to 3 quick attempts (1 s, 5 s, 15 s) for retryable failures (timeouts, `408`, `429`, `5xx`; `Retry-After` honoured).
  - Then durable: an Oban job on the `destinations` queue at +1 min, +10 min, +1 h, +6 h, +12 h, so the cursor never waits on one event.
  - Then the dead-letter queue. Non-retryable failures (other `4xx`, encoder errors) go to the DLQ at once with the reason.
- **Hold instead of flooding.** When ≥ 50 % of ≥ 100 attempts in 5 min fail, or the last 20 all failed, a destination with `on_outage: hold` stops its cursor (`holding`), probes with the next event every 30 s, and resumes on success; data waits in the WAL. With `queue`, failures keep flowing into durable retries. Past `max_lag` the cursor skips ahead, the skipped time range is recorded as a **gap**, the destination turns `degraded`, and `ket_destination_skipped_total` counts the events.
- **Dead-letter queue.** App-DB table `destination_dead_letters` (`dlq_`): destination, stream, event uuid and time, `user_id`, attempts, last status and error, created at. It holds no payload: a retry re-reads the event from the analytics store and maps it with the current config. Ops `destinations.dead_letters`, `destinations.retry_dead_letters {ids | all}`, `destinations.discard_dead_letters`. Kept 30 days (env setting, ≤ 90).
- **Delivery log.** Analytics table `destination_deliveries` (ClickHouse, DuckDB, Doris): `env_id`, `destination_id`, `ts` (attempt time), `event_uuid`, `event_ts`, `user_id`, `attempt`, `status` (`ok`, `retry`, `failed`, `dead`, `skipped`), `http_status`, `duration_ms`, `error_code`, `error`, `request_excerpt` and `response_excerpt` (≤ 2 KiB each, masked, per `log_bodies`), `replay_id`. TTL 30 days (env setting 1..90). Filtered-out events are counted, not logged.
- **Replay.** `destinations.replay {destination, from, to, filter?, gaps?: true, rate_per_s?}` starts a replay run (app-DB `destination_replays`, `drp_`) that reads events from the analytics store in time order through `Ket.Analytics`, applies the current filter and mapping and sends them with the replay marker (`ket-replay: 1` header on webhooks, `$ket_replay: true` where a template has a property bag). Progress, cancel and a rate limit (default 100 events/s). "Replay gap" on the destination page starts one for a recorded gap.
- **Test send.** `destinations.test {destination | unsaved config, event?}` sends one event (a stored one or a sample) and returns the exact request, response and timing; webhook-style templates can preview without sending.

### 5.3 Filters and mapping

- **Filters**: event names, action keys (structural match, §3.2, any evaluation mode) and a KEX expression with the variables `event.name`, `event.properties.<k>`, `person.properties.<k>`, `group.<type>.<k>`, `client`, `platform`, `country`, `source`, `is_identified`. An empty filter matches every event of the stream.
- **Mapping**: each template declares its fields (with types, required flags and defaults); the admin overrides any field with a KEX value expression or a `{{ event.properties.plan }}` template. A mapping test shows the mapped payload for sample events.

### 5.4 Templates

Credentials come from the install named by `integration_id` (vault, 12 §2.1); egress through `Ket.Egress`. "Batch" is the most events per request.

| Template | Install kind | API (all **[verify]** unless noted) | Batch | Idempotency |
|---|---|---|---|---|
| `webhook` | `webhook` (12 §4.3) | `POST` JSON to a URL, Standard Webhooks signing (08 §3.3, verified), custom headers and body template, optional array batches | 1–500 | `webhook-id` = event uuid |
| `slack` | `slack` | `chat.postMessage` with a bot token, or an incoming webhook URL; text or Block Kit template | 1 | — |
| `discord` | `discord` | channel webhook execute with content and embeds | 1 | — |
| `msteams` | `msteams` | Workflows (Power Automate) webhook with an Adaptive Card; Office 365 connectors are retired | 1 | — |
| `zapier`, `make`, `n8n_webhook` | `webhook` presets | catch-hook URL `POST` | 1 | `webhook-id` |
| `amplitude` | `amplitude` (new) | HTTP V2 `POST /2/httpapi` (US `api2.amplitude.com`, EU `api.eu.amplitude.com`); Identify API for `$identify`/`$set` | ≤ 2000 events, ≤ 20 MB | `insert_id` |
| `mixpanel` | `mixpanel` (new) | `/import` with a service account, US/EU/IN residency hosts; `/engage` for profiles | ≤ 2000 | `$insert_id` |
| `ga4` | `ga4` (new) | Measurement Protocol `POST /mp/collect?measurement_id&api_secret`; `client_id` from `$device_id`, `user_id` when identified | ≤ 25 | none (documented) |
| `meta_capi` | `meta` (new) | Conversions API `POST /v{ver}/{pixel_id}/events` with an access token; `user_data` normalized and SHA-256 hashed (email, phone, external id) by Ket before sending | ≤ 1000 | `event_id` (dedupes with the pixel) |
| `segment` | `segment` (new) | Tracking API `POST /v1/batch` with the write key | ≤ 500 KB | `messageId` |
| `rudderstack` | `rudderstack` (new) | `POST <data plane>/v1/batch` | ≤ 4 MB | `messageId` |
| `posthog` | `posthog` (12 §9, out direction added) | `POST /batch/` with the project key | ≤ 20 MB | `uuid` |
| `customerio` | `customerio` (new) | Track API v2 `POST /api/v2/batch` (US/EU hosts), site id + API key | ≤ 500 KB | `id` |
| `braze` | `braze` (new) | `POST /users/track` on the instance's REST endpoint | ≤ 75 events | — |
| `hubspot` | `hubspot` (G, #120) | custom behavioral events `POST /events/v3/send` (Enterprise tiers) or timeline events | 1 | — |
| `salesforce` | `salesforce` (G, #120) | Platform Events or record create through REST Composite; Data Cloud Ingestion API optional | ≤ 200 | external id field |
| `intercom` | `intercom` (G, #120) | Data events `POST /events` (`event_name`, `created_at`, `user_id` or `email`, metadata) | 1 | — |
| `klaviyo` | `klaviyo` (new) | `POST /api/events` with a revision header | 1 (bulk API later per vendor) | `unique_id` |
| `mailchimp` | `mailchimp` (new) | member events `POST /lists/{id}/members/{hash}/events` | 1 | — |
| `loops` | `loops` (new) | `POST /api/v1/events/send` | 1 | idempotency header |
| `kafka` | `kafka` (new) | produce with `brod` **[verify version]**, SASL/PLAIN, SCRAM or mTLS; key = `distinct_id`; JSON value | ≤ 1 MB per request | event uuid header |
| `kinesis` | `aws` (new) | `PutRecords`, SigV4; partition key = `distinct_id` | ≤ 500 records | — |
| `pubsub` | `gcp` (new) | `projects.topics.publish` with a service account | ≤ 1000 messages | `uuid` attribute |
| `sqs`, `eventbridge` | `aws` | `SendMessageBatch` (≤ 10), `PutEvents` (≤ 10) | ≤ 10 | dedup id on FIFO queues |
| `google_sheets` | `gcp` | `spreadsheets.values.append` | ≤ 500 rows | — |
| `airtable` | `airtable` (new) | `POST /v0/{base}/{table}` | ≤ 10 records | — |

Each template ships a default mapping (for example Amplitude: `event_type` = event name, `user_id` = distinct id when identified, `device_id`, `time`, `event_properties`, `user_properties` from `$set`) and a JSON Schema for its inputs; the kind page lists the vendor limits the encoder enforces.

### 5.5 Script destinations

A script destination is code with typed inputs, in the style of Hog functions:

- **Code.** A script in the project repo handles `pipelines.deliver:<name>` (declared by K #342: durable adapter, batches ≤ 1000, 30 s / 15 min, retried then dead-lettered) and optionally `pipelines.transform:<name>` (mapping before delivery). The destination row (`kind: script`) names the script.
- **Inputs.** The script declares its inputs in its manifest with `pipelines.destination(name, {inputs})`; types: `string`, `number`, `integer`, `boolean`, `enum`, `string_list`, `json`, `secret` (stored in the vault, never shown again), `integration` (an install of a named kind), `kex` (evaluated per event), `mapping` (key → value expression, evaluated per event). The dashboard renders the form from the schema; `ket types` generates the input types per destination (§8).
- **Context.** This plan extends #342's context with `ctx.inputs` (resolved static inputs), per-event `mapped` values (the `kex` and `mapping` inputs), `ctx.attempt`, `ctx.replay` and `ctx.test`; the result's `failed` entries may carry `retry: false` to dead-letter at once. The filter, PII mode, cursor, retries, DLQ, log and replay of §5.2 are the same as for templates.
- **Templates.** "New from template" copies code into `scripts/destinations/<name>/` as a Ket-authored commit (03 §21) and opens the editor. Shipped script templates: one TypeScript version of every §5.4 template, a blank HTTP sender and a batched HTTP sender with backoff. "Customize as code" on a template destination converts it in place, keeping its cursor, DLQ and log.
- **Capabilities.** As any script: outbound HTTP through `utils.fetch` and egress rules, secrets from inputs; the destination's events are passed masked unless the destination's `pii` mode is `raw` and the script holds the `pii` capability.

### 5.6 Warehouse batch exports

The batch exports of 02 §12.1 (`Ket.Pipelines.Destination`, #37) gain warehouse kinds. Windows, cursors, backfill, cancel and the `exports.*` Ops stay as built; the rows are produced on every analytics backend (ClickHouse writes Parquet natively, DuckDB and Doris through `Ket.Pipelines.Export.Local`, 11 §7).

| Kind | Load path (**[verify]** per vendor) |
|---|---|
| `bigquery` (exists) | Parquet to GCS → load job; new: `write_mode: merge` through a staging table and `MERGE` on `uuid` |
| `snowflake` | Parquet to the customer's S3/GCS/Azure location (the existing object kinds) → `COPY INTO <table> FROM @<external stage> FILE_FORMAT = (TYPE = PARQUET) MATCH_BY_COLUMN_NAME = CASE_INSENSITIVE` through the SQL API v2 (`POST /api/v2/statements`, key-pair JWT) |
| `redshift` | Parquet to S3 → `COPY … FORMAT AS PARQUET IAM_ROLE '…'` through the Postgres protocol (Postgrex) or the Redshift Data API |
| `databricks` | Parquet to a Unity Catalog volume or external location → `COPY INTO` through the SQL Statement Execution API (`POST /api/2.0/sql/statements`) on a SQL warehouse |
| `postgres` | rows streamed from the backend → `COPY … FROM STDIN` into a staging table → `INSERT … ON CONFLICT (uuid) DO NOTHING` (or `DO UPDATE` for `users`) in one transaction, through the `postgres` connector driver |
| `clickhouse` (the customer's) | Parquet over HTTP `INSERT INTO <table> FORMAT Parquet`; when Ket's own backend is ClickHouse, `INSERT INTO FUNCTION remoteSecure(…)` instead |

Common to all: target tables are created on first run with mapped types (Ket shows the DDL before the first run), `write_mode` `append` (default) or `merge` on `uuid` (or the table's key), new columns added on schema change, per-table column and row filters as 02 §12.1, the run manifest stored with the run. Credentials are `int_` installs with the `backup_target`-style object credentials where a staging location is needed.

### 5.7 Webhook signing and webhooks

Webhook destinations use the 08 §3.3 signing with the destination's own `whsec_` secret and the same SDK verifiers. Management webhooks (#107) stay separate (resource events, not analytics events) and appear in the catalog next to destinations (§6.9).

### 5.8 What destinations do not duplicate

- **#402 collector forwarding** owns OTLP traces, logs and metrics with forward rules; destinations carry product events, crashes, feedback and AI requests only. Both are WAL consumers with the same cursor and `max_lag` code (`Ket.Ingest.WAL.consumer/3`), shared, not copied.
- **#120 CRM sync** owns person and company property sync and lifecycle segments to HubSpot, Salesforce, Intercom and the other G CRM kinds. The CRM destination templates send behavioural events only and reuse those installs.
- **#107 webhooks** own resource-change notifications; the `webhook` template reuses their signer and verifier.

# Part D — ELT

## 6. Warehouse and SaaS sources

### 6.1 Model

- **Source** = an integration install (`int_`) whose kind provides the new capability `warehouse_source` (12 §2.3). Credentials, health, runs (`isr_`, kinds `sync`, `backfill`, `test`) and `integrations.sync_now` come from the framework (#230).
- **Synced table** = app-DB table `warehouse_tables` (`wst_`): `integration_id`, `env_id`, `source_object` (schema.table, API object or file glob), `name` (the KetQL name), `enabled`, `mode` (§6.3), `cursor_column`, `cursor_value`, `primary_key`, `schedule` (interval 5 min..7 d, a cron expression with zone as 18 §12, or manual), `drift_policy` (§6.4), `columns` (the stored schema with per-column `pii`: `none`, `hash`, `drop`), `joins` (§6.8), `dsr` (`subject_columns` mapping or `exempt` with a reason), `retention_days`, `status`, `last_run_id`, `rows`, `bytes`.
- **Run log.** Each run is an `isr_` row; app-DB table `warehouse_table_runs` adds per table: rows read, written, deleted, bytes, cursor before and after, duration, status, error, drift entries.
- **Discovery.** `warehouse.discover {integration}` lists the source's objects with columns, types, primary keys and a suggested cursor column (an `updated_at`-like timestamp, else a monotonic id); `warehouse.preview {integration, object}` returns 50 rows.

### 6.2 Storage on the three backends

| Backend | Where | Engine | Reads see |
|---|---|---|---|
| ClickHouse | database `ket_wh`, table `w_<env hex>_<source>_<table>` | `ReplacingMergeTree(_ket_synced_at)`, `ORDER BY` the primary key (or `_ket_row_id`, a hash of the row, for keyless tables) | per-env views that dedupe by key and hide `_ket_deleted` rows |
| DuckDB | schema `ket_wh_<env hex>` | a real primary key; `INSERT OR REPLACE` upserts; deletes applied | the tables |
| Doris | database `ket_wh` | Unique Key (merge-on-write) on the primary key, sequence column `_ket_synced_at`, delete sign for deletes | the tables |

- System columns: `_ket_synced_at`, `_ket_run_id`, `_ket_deleted`, `_ket_row_id`.
- **Types** map through the dialect's type table (11 §4.2); unknown types land as strings with a drift note.
- **Full refresh** loads into a shadow table and swaps atomically (ClickHouse `EXCHANGE TABLES`, a DuckDB transaction with renames, Doris `ALTER TABLE … REPLACE WITH TABLE` **[verify]**).
- **Isolation.** Tables are per env by name; the per-env SQL editor user (02 §10.7, #13; DuckDB's parse-tree check, Doris row policies, #197) is granted only its env's warehouse tables. Dynamic tables carry their DSR and exposure decisions as metadata in `warehouse_tables` instead of migration headers, and table creation refuses a missing `dsr` decision.
- **Retention.** `retention_days` per table (default: keep), applied by the 06 retention jobs.

### 6.3 Sync modes, cursors and schedules

| Mode | Behaviour |
|---|---|
| `full_refresh` | the whole object each run, shadow swap; default for objects without a usable cursor |
| `incremental` | rows with `cursor_column > cursor_value − lookback` (default lookback 5 min for timestamps, 0 for ids), merged by primary key; default when a cursor exists |
| `append` | incremental without merge, for logs and immutable rows |
| `cdc` | Postgres only: logical replication (`pgoutput`, a publication and a slot per source) with an initial snapshot, inserts, updates and deletes applied continuously (flush every 10 s or 10 000 changes), slot lag shown; the slot is dropped when the source is deleted **[verify Postgres versions and managed-provider support]** |

- **Runs.** A scheduler (`Ket.Warehouse.Jobs.Schedule`, jobs role) enqueues per-table runs on the `imports` queue; at most 2 concurrent runs per source and 8 per instance by default. Pages are written in batches through `Ket.Analytics` writers with insert deduplication tokens `sha256(table, run, page)` (as 21 §4.2), and the cursor advances only after the page is written, so a retried run never writes twice.
- **Backfill and resync.** `warehouse.resync {table}` runs a full refresh now; `integrations.backfill` with a range re-reads an incremental table between two cursor values.
- **Sync now.** `warehouse.sync_now {table | integration}` and the catalog button (§6.9).

### 6.4 Schema drift

On every run the source schema is compared with `columns`:

| Change | `evolve` (default) | `freeze` | `strict` |
|---|---|---|---|
| new column | added (nullable) | ignored | run fails |
| removed column | kept, NULL from now on | same | run fails |
| compatible widening (int → bigint, float → double, longer varchar, int → decimal) | applied | applied | run fails |
| incompatible type change | table pauses with `schema_drift` until the admin picks `resync` (full refresh with new types) or `cast_to_string` | same | run fails |
| primary key change | table pauses with `schema_drift` | same | run fails |

Every change is a drift entry in the run log and shown on the table; the alert metric `warehouse.schema_drift` fires on a pause.

### 6.5 Database and file sources

| Kind | Read path | Incremental | Notes |
|---|---|---|---|
| `postgres` (also Supabase, Neon, AlloyDB) | `postgres` connector driver (03 §12, read-only), server-side cursors in pages of 10 000 | cursor column or `cdc` | schema from `information_schema`; TLS `verify_full` default |
| `mysql` (also MariaDB) | `mysql` connector driver | cursor column | binlog CDC not built (§17) |
| `clickhouse` (the customer's) | `clickhouse` connector driver | cursor column | |
| `redshift` | Postgres protocol; `UNLOAD` to S3 for tables over 10 M rows **[verify]** | cursor column | |
| `bigquery` | `jobs.query` with pagination, or the Storage Read API for large tables **[verify]** | cursor column | service account in the vault |
| `snowflake` | SQL API v2 statements with result partitions **[verify]** | cursor column | key-pair JWT |
| `object_files` (S3, R2, GCS, Azure Blob) | list by prefix and glob, download to the Ket data volume, read with the backend (ClickHouse `file()`, DuckDB `read_csv`/`read_json`/`read_parquet`, Doris through Stream Load) | object `LastModified` and key | CSV/TSV (header, delimiter, quote), JSON lines, Parquet; partition columns from `key=value` path parts; schema inferred from the first file |

The `mysql` and `clickhouse` drivers come from #56. The `bigquery` and `snowflake` read drivers are new connector kinds; 03 §12 listed them as later.

### 6.6 SaaS sources

| Kind | Objects (default selection in bold) | Incremental (all **[verify]**) | Rate limits honoured |
|---|---|---|---|
| `stripe` | **customers, subscriptions, invoices, charges, payment_intents, products, prices**, refunds, balance_transactions, disputes, payouts, coupons | list endpoints by `created`, plus `GET /v1/events` for updates within its 30-day window; older updates by periodic full refresh | 100 read req/s live (25 in test mode) |
| `hubspot` | **contacts, companies, deals**, tickets, line_items, owners, pipelines, associations | CRM v3 `search` on `hs_lastmodifieddate`, windows split under the 10 000-result search cap | per-app and burst limits |
| `salesforce` | any SObject the admin picks (**Account, Contact, Lead, Opportunity**) | SOQL `WHERE SystemModstamp > cursor`; Bulk API 2.0 above 50 000 rows; `queryAll` for deletes | API call allocation shown on the source |
| `zendesk` | **tickets, users, organizations**, ticket_events, ticket_metric_events, satisfaction_ratings | incremental export APIs with cursor pagination | export endpoint limits |
| `shopify` | **orders, customers, products**, inventory_items, refunds, fulfillments | GraphQL Admin API bulk operations filtered by `updated_at`; API version pinned per release | cost-based throttle |
| `intercom` | contacts, companies, conversations, tags | search on `updated_at` | per-workspace limits |
| `chargebee`, `paddle` | customers, subscriptions, invoices, transactions | `updated_at` filters | vendor limits |
| `google_sheets` | a sheet range as a table | full refresh | per-project quota |
| `airtable` | tables of a base | `LAST_MODIFIED_TIME()` filter | 5 req/s per base |
| `notion` | databases | `last_edited_time` filter | vendor limits |
| `jira`, `linear` | issues, projects, sprints/cycles, users | JQL `updated >=`; GraphQL `updatedAt` filter | vendor limits |
| `github`, `gitlab` (forge kinds of #265 gain `warehouse_source`) | issues, pull/merge requests, releases, workflow runs | `since` / `updated_after` | forge limits (`Ket.Forges`) |
| `mailchimp`, `klaviyo` | lists/members, campaigns, campaign reports; profiles, events | `since_last_changed`; cursor pagination | vendor limits |

SaaS adapters implement `Ket.Warehouse.Source` (`objects/1`, `schema/2`, `read/3` returning rows and the next cursor, `deletes/3` where the API reports them). Each kind has a fake built from documented examples (§15). Revenue analytics (#35) keeps its own Stripe webhook events; the `stripe` source is separate and can be joined with them.

### 6.7 Script sources

A Ket script can be a source: it handles the new adapter family `warehouse.pull:<source>` (manipulator adapter, durable, 30 s per page, retried; added to `HookCatalog`, `hooks.json`, `index.d.ts` and 03 §6.2 by #455). The manifest declares the tables (`warehouse.source(name, {tables: {<name>: {columns, primaryKey, cursor}}})`); the hook receives `{table, cursor, state, pageSize}` and returns `{rows, cursor, hasMore, state?}`. Modes, schedules, drift and the run log are the same as built-in kinds. Only in-Ket scripts: external runtimes are not eligible.

### 6.8 Querying and joining

- **KetQL and SQL.** Synced tables are `warehouse.<source>.<table>` in KetQL and the SQL editor (schema browser, autocomplete), and in the visual query builder's relations registry (#292).
- **Joins with events.** `joins` on a table declare keys: `{column, to: "distinct_id" | "person.<prop>" | "email" | "group.<type>"}`. Insights then offer the table's columns as properties in filters and breakdowns ("Stripe customer → plan"), compiled as a join on the latest row per key; cohorts can use them ("users whose Stripe customer is delinquent").
- **Warehouse series.** Trends can count, sum, average or count distinct over a synced table by a time column, with filters and breakdowns on its columns, next to event series on the same chart.
- **Endpoints and scripts** query them like any KetQL source (§7, §8).

### 6.9 The pipelines catalog

Op `pipelines.catalog {scope: org | project | env, filters}` returns one list of everything that moves data, each with the same health fields. Items:

- integration installs (any capability);
- synced tables and their sources;
- analytics imports (#243–#246);
- event destinations (`dsn_`) and batch export destinations (02 §12.1);
- webhook endpoints (#107);
- OTel forward destinations (#402);
- connectors (03 §12);
- Ket peers (#411);
- endpoint materializations (§7.5).

Fields: `type`, `kind` (logo), `name`, `scope`, `direction` (`in`, `out`, `query`, `both`), `status` (`ok`, `degraded`, `holding`, `failing`, `paused`, `disabled`, `syncing`, `never_run`, `schema_drift`), `last_sync_at` (last run or delivery), `lag_s` (WAL lag for destinations, cursor age for sources, staleness for materializations), `rows_last_24h` (in or out), `errors_last_24h`, `next_run_at`, `actions` (`sync_now`, `pause`, `resume`, `test`, `open`).

- Health comes from each owner's own state (no new health checks), aggregated and cached for 30 s.
- Items the member cannot read are left out.
- `pipelines.sync_now {item}` dispatches to the owner's Op.

# Part E — Endpoints

## 7. Endpoints

### 7.1 Model

App-DB table `endpoints` (`ept_`, per env):

| Column | Meaning |
|---|---|
| `env_id`, `name` | `[a-z][a-z0-9_-]{0,62}`, unique per env; part of the URL |
| `description`, `tags`, `enabled` | |
| `current_version` | the version the URL serves; publishing a new one never changes the URL |
| `access` | `public` or `key` (§7.3) |
| `key_allowlist`, `key_bindings` | §7.3 |
| `cache_ttl_s`, `swr_s` | response cache TTL (default 60, 0..86 400) and stale-while-revalidate window (default 0) |
| `rate_limits` | per key per minute (600), per IP per minute for public (60), burst |
| `limits` | timeout (10 s, ≤ 60 s), max rows (10 000, ≤ 1 000 000 for streamed CSV/JSONL), max bytes read (env setting) |
| `formats` | `json` (default), `csv`, `jsonl` |
| `cors_origins` | for browser calls of public endpoints |
| `pii` | `masked` (default) or `raw` (only with `access: key`, needs `endpoints:admin`, audited) |

App-DB table `endpoint_versions` (`epv_`):

| Column | Meaning |
|---|---|
| `endpoint_id`, `version` | 1, 2, … |
| `source` | `ketql` (default), `raw` (the backend's own SQL; marks the endpoint backend-specific), or `insight` (an InsightSpec snapshot or a saved insight id) |
| `query` | the KetQL or SQL text, with `{name:Type}` placeholders (11's neutral form) |
| `params` | typed params: `name`, `type` (`string`, `integer`, `float`, `boolean`, `date`, `datetime`, `uuid`, `enum`, `string_list`, `integer_list`), `required`, `default`, `enum`, `min`, `max`, `pattern`, `description`, `materialize` (`filter` or `none`, §7.5) |
| `columns` | output columns and types from a dry run at publish |
| `materialization` | §7.5 |
| `note`, `created_by`, `created_at` | |

- **From insights.** "Publish as endpoint" on a SQL insight (#155) copies its query and params; on a saved insight it creates an `insight` version whose params map to the date range, filters and breakdown values.
- **Versions.** `endpoints.publish {endpoint, query, params, …}` validates and dry-runs the query, then creates a version and makes it current (or not, with `make_current: false`). `endpoints.set_current` rolls back or forward. Diffs between versions are shown in the dashboard.

### 7.2 Calling

- **URL.** `GET` or `POST /ep/v1/<env_id>/<name>`; `@<version>` after the name pins a version. Params come from the query string (`GET`) or a JSON body `{params}` (`POST`). Routed by `KetWeb.PathDispatch` (prefix `/ep/v1`) to `KetWeb.Endpoints.Router` on the `api` role.
- **Validation.** Params are validated against their types (unknown params `400`), then bound as typed placeholders. They are never interpolated into the query.
- **Response.** `{data, columns, version, rows, truncated, freshness, cached, took_ms}`; `Accept: text/csv` or `?format=csv|jsonl` streams the rows.
- **Headers.** `ket-endpoint-version`, `ket-cache: hit | miss | stale | materialized`, `ket-freshness` (ISO time of the materialized data), `ket-request-id`.
- **Errors** use the API error shape (08 §3.4), with a `param` path on validation errors.
- **Execution.** The query runs as the env's SQL editor user (02 §10.7), so an endpoint can never read another env. That user is per-env DEFINER views and row policies on ClickHouse and Doris, and the parse-tree check on DuckDB.
- **OpenAPI.** `GET /ep/v1/<env_id>/openapi.json` describes the endpoints the caller may call; public endpoints are listed without a key.
- **Op.** Every call is the Op `endpoints.call`, so REST, MCP, the agent and scripts (`utils.endpoints.call`, §8) reach the same code path.

### 7.3 Access and key scopes

- **`public`.** No key. Only `pii: masked`. Making an endpoint public needs `endpoints:admin` and is audited; the dashboard shows the URL with a "public" badge.
- **`key`.** `Authorization: Bearer <key>` with an `sk`, `sat` or `pat` key that holds `endpoints:read` on the env and the new key surface `endpoints` (01 §4.3).
- **`key_allowlist`.** When non-empty, only the named keys may call the endpoint.
- **`key_bindings`.** Per key, fixed param values (`{key_id: {customer_id: 42}}`) that override and hide those params. One endpoint can then serve many customers, each key seeing only its own rows. This is the main way to embed per-customer analytics.
- **Key ceiling.** A key's IP allowlist and expiry apply (R-19); `pk` keys are never accepted.

### 7.4 Cache and rate limits

- **Cache.** Responses are cached per node (Cachex) by `(endpoint, version, normalized params, key binding)` for `cache_ttl_s`. Within `swr_s` a stale response is served while one refresh runs (singleflight, as #31). Publishing, `set_current` and a materialization refresh invalidate the endpoint's entries cluster-wide (`ep:<endpoint_id>` broadcast). `?cache=false` bypasses the cache for keys with `endpoints:write`.
- **Rate limits.** Token buckets per key and per IP (public), plus an env-wide cap (default 6000 calls/min). Over a limit: `429` with `Retry-After`, counted in monitoring.

### 7.5 Materialization

| Mode | Behaviour |
|---|---|
| `none` | every uncached call runs the query |
| `scheduled` | on a cron or interval (≥ 1 min) the query runs without the `filter` params into a table, which is then swapped in (shadow + swap as §6.2) |
| `incremental` | the version names a `cursor` column and a merge `key`; each run inserts rows with `cursor > last − lookback` (ReplacingMergeTree / Unique Key / upsert per backend); `endpoints.rebuild` runs a full build |

- **Tables.** ClickHouse database `ket_mat`, table `m_<env hex>_<endpoint>_v<version>`; DuckDB schema `ket_mat_<env hex>`; Doris database `ket_mat`. They are per env like warehouse tables. DSR is inherited: a version whose output has a subject column (`user_id`, `distinct_id`, or one mapped at publish) is erased by DSR jobs, and otherwise publish needs an `exempt` reason.
- **Params on materialized data.** Params marked `materialize: filter` must map to output columns; calls apply them as `WHERE` on the table. Other params are not allowed on a materialized version (publish refuses it).
- **Freshness.** `materialized_at` and `source_max_ts` per version, shown on the page and sent as `ket-freshness`. `max_staleness_s` with `on_stale`: `serve` (default, header marks it), `live` (fall back to the query) or `error` (`503 stale`).
- **Runs** are jobs on the `exports` queue with a run log (rows, bytes, duration, error). A failed run keeps serving the last good table and marks the endpoint `degraded` in the catalog.

### 7.6 Monitoring

Analytics table `endpoint_calls` (ClickHouse, DuckDB, Doris):

| Columns | Notes |
|---|---|
| `env_id`, `endpoint_id`, `version`, `ts`, `request_id` | |
| `key_id` (zero for public), `ip_hash` | the IP hashed with the env salt |
| `status`, `error_code`, `duration_ms`, `cache` | `cache`: `hit`, `miss`, `stale`, `materialized` |
| `rows`, `result_bytes`, `read_rows`, `read_bytes`, `cpu_ms`, `memory_bytes`, `params_hash` | resource columns per backend below |

Resource numbers per backend **[verify each]**:

- **ClickHouse**: the `X-ClickHouse-Summary` header (`read_rows`, `read_bytes`, `elapsed_ns`), with CPU and memory from `system.query_log` `ProfileEvents` read asynchronously by query id.
- **DuckDB**: the query profiler's JSON output (`enable_profiling = 'json'`): rows scanned, CPU time, operator timings.
- **Doris**: query statistics from the audit log or query profile (`scanRows`, `scanBytes`, `cpuTimeMS`, `peakMemoryBytes`).

A backend that cannot report a number stores NULL, and the UI shows "—".

- **Cost.** Env setting `endpoints.cost` `{per_gb_read, per_cpu_s, per_1k_calls, currency}`, all 0 by default. With all three at 0 the UI shows resource units instead of money. Cost per key = Σ (read GB × rate + CPU s × rate + calls × rate).
- **Views and Ops.** `endpoints.stats {endpoint?, version?, key?, range, interval}` returns calls, error rate by code, p50/p95/p99 latency, cache hit rate, bytes read, CPU, cost, top keys and top param hashes. Alert metrics `endpoint.p95_ms`, `endpoint.error_rate`, `endpoint.calls` and `endpoint.staleness_s` are added to the 12 §4.2 catalog.
- **Retention.** `endpoint_calls` is kept 90 days (env setting).

# Part F — Common

## 8. Scripts

- **Endpoints.** `utils.endpoints.call(name, params?, {version?, cache?})` runs `endpoints.call` in the script's env, typed per endpoint by `ket types` (params in, rows out).
- **Actions.** `utils.actions.list()` and `utils.actions.matches(key, event)` (the structural matcher, §3.2); `ctx.user.actions` exposes the profile counters (§3.4).
- **Warehouse.** `utils.warehouse.tables()` and `utils.warehouse.syncNow(table)`; data is read through the existing SQL client (`warehouse.<source>.<table>` in KetQL).
- **Destinations and transforms.** The `pipelines.deliver:<name>` context extension (§5.5), `pipelines.destination(name, {inputs})` in manifests, and `warehouse.pull:<source>` with `warehouse.source(name, {tables})` (§6.7). The `events.transform` types are unchanged (03 §7).
- **Capabilities.** `endpoints: "call"`, `actions: "read"`, `warehouse: "read" | "sync"`; `capabilities("all")` includes them (R-26).
- **Generated types.** `ket types` adds `endpoints` (name → params and row type from the current version's `params` and `columns`), `actions` (keys) and `destinationInputs` (destination name → input type) to `Register` (03 §7).

Types (added to `packages/script-types/index.d.ts` and the 03 §7 block together by #463; shown here unchecked until then; hooks-dts stays green because the hook families named here land with their rows #437, #448 and #455):

```ts nocheck planned script API (R-42): lands in packages/script-types/index.d.ts and the 03 §7 block with #463
type EndpointMap = RegOf<"endpoints", Record<string, { params: JsonObject; row: JsonObject }>>;
type ActionKey = RegOf<"actions", Record<string, true>> extends infer A ? Open<Extract<keyof A, string>> : string;
type DestinationInputMap = RegOf<"destinationInputs", Record<string, JsonObject>>;
interface EndpointsUtils {
  call<N extends Open<Extract<keyof EndpointMap, string>>>(
    name: N,
    params?: N extends keyof EndpointMap ? EndpointMap[N]["params"] : JsonObject,
    opts?: { version?: number; cache?: boolean; timeoutMs?: number },
  ): Promise<SqlResult<N extends keyof EndpointMap ? EndpointMap[N]["row"] : JsonObject> & { version: number; freshness: EpochMs | null; cached: boolean }>;
}
interface ActionsUtils {
  list(): Promise<ReadonlyArray<{ key: ActionKey; name: string; evaluation: "query" | "tagged" | "both" }>>;
  /** Structural match of one event against an action (any evaluation mode). */
  matches(key: ActionKey, event: KetEvent): Promise<boolean>;
}
interface WarehouseUtils {
  tables(): Promise<ReadonlyArray<{ source: string; name: string; status: string; lastSyncAt: EpochMs | null; rows: number }>>;
  syncNow(table: string): Promise<{ runId: string }>;
}
interface Utils { endpoints: EndpointsUtils; actions: ActionsUtils; warehouse: WarehouseUtils }
interface Capabilities { endpoints?: "call"; actions?: "read"; warehouse?: "read" | "sync" }
interface UserActionCounts { readonly [key: string]: { readonly count: number; readonly firstSeen: EpochMs; readonly lastSeen: EpochMs } }
/** Extends the #342 pipelines.deliver:<name> context. */
interface DestinationDeliverContext<N extends string = string> extends BaseContext {
  readonly destination: { readonly id: string; readonly name: N; readonly template: string | null };
  readonly inputs: N extends keyof DestinationInputMap ? DestinationInputMap[N] : JsonObject;
  readonly events: ReadonlyArray<KetEvent & { readonly mapped: JsonObject }>;
  readonly attempt: number;
  readonly replay: boolean;
  readonly test: boolean;
}
interface DestinationDeliverResult { delivered: number; failed?: ReadonlyArray<{ id: string; error: string; retry?: boolean }> }
interface WarehousePullContext extends BaseContext {
  readonly source: string;
  readonly table: string;
  readonly cursor: JsonValue | null;
  readonly state: JsonObject;
  readonly pageSize: number;
}
interface WarehousePullResult { rows: ReadonlyArray<JsonObject>; cursor: JsonValue | null; hasMore: boolean; state?: JsonObject }
interface ActionMatchedContext extends BaseContext { readonly action: { readonly key: ActionKey; readonly name: string }; readonly events: ReadonlyArray<KetEvent> }
```

## 9. Data model

### 9.1 Integrations (12 §2.3)

New capabilities: `event_destination` (out: real-time destination templates, §5.4) and `warehouse_source` (in: ELT sources, §6). New kinds: `amplitude`, `mixpanel`, `ga4`, `meta`, `segment`, `rudderstack`, `customerio`, `braze`, `klaviyo`, `mailchimp`, `loops`, `kafka`, `aws`, `gcp`, `airtable`, `stripe`, `zendesk`, `shopify`, `chargebee`, `paddle`, `notion`, `jira`, `linear`, `bigquery`, `snowflake`, `redshift`, `databricks`, `object_files`. Existing kinds gain capabilities: `webhook`, `slack`, `discord`, `msteams` (`event_destination`); `posthog` (`event_destination`); `postgres`/`mysql`/`clickhouse` connector-backed installs, `github`, `gitlab` (`warehouse_source`); the G CRM kinds `hubspot`, `salesforce`, `intercom` (`event_destination`, `warehouse_source`).

### 9.2 Analytics (ClickHouse, DuckDB and Doris; parity per 11 §4; ch-row-policy headers on every new migration table)

| Table | Headers | Notes |
|---|---|---|
| `event_actions` | `ket:dsr subject_columns=user_id`, `ket:sql_exposed: true` | §3.4 |
| `destination_deliveries` | `ket:dsr subject_columns=user_id`, `ket:sql_exposed: false` | §5.2 |
| `endpoint_calls` | `ket:dsr exempt=no_subject`, `ket:sql_exposed: false` | §7.6 |
| `ket_wh` tables, `ket_mat` tables | metadata in `warehouse_tables` / `endpoint_versions` (§6.2, §7.5) | dynamic, per env |

WAL: new table id `events_raw` (§4.3); new consumers (the transform stage, destination readers) with persisted cursors. `event_actions` rows are derived by the `events` batcher from each WAL range (§3.4) and need no WAL record of their own.

### 9.3 App DB (Postgres, SQLite, Turso; adapter-neutral per 01 §5.3)

| Table | Id | Notes |
|---|---|---|
| `actions` | `act_` | §3.1 |
| `action_coverage` | (composite `env_id`, `action_id`, `version`) | §3.1 |
| `transformation_steps` | `tfm_` | §4.1 |
| `transformation_stats_hourly` | (composite) | §4.3 |
| `destinations` | `dsn_` | §5.1 |
| `destination_dead_letters` | `dlq_` | §5.2 |
| `destination_replays` | `drp_` | §5.2 |
| `export_destinations` (exists) | `exr_` | new kinds (§5.6) |
| `warehouse_tables` | `wst_` | §6.1 |
| `warehouse_table_runs` | (composite `run_id`, `table_id`) | §6.1 |
| `endpoints` | `ept_` | §7.1 |
| `endpoint_versions` | `epv_` | §7.1 |
| settings | | env `transform_stage` budget, `destinations` defaults, `endpoints.cost`, `endpoints.rate_limits`; profile `action_counts` (02 §9.3) |

Alert metrics (12 §4.2): `pipeline.failing`, `destination.dead_letters`, `destination.lag_s`, `transform.failed_open`, `warehouse.sync_lag_s`, `warehouse.schema_drift`, `endpoint.p95_ms`, `endpoint.error_rate`, `endpoint.calls`, `endpoint.staleness_s`. Outbound webhook events (08 §3.3): `destination.failing`, `destination.recovered`, `warehouse.sync_failed`, `warehouse.schema_drift`, `endpoint.published`, `action.backfill_completed`.

## 10. Ops

All are in the Op registry (REST, MCP, the agent's tools, scripts where noted), R-3.

| Op | Permission | Route | What |
|---|---|---|---|
| `actions.list/get/create/update/delete` | `events:read` / `events:write` | `/api/v1/projects/:prj/actions` | §3.1 |
| `actions.preview`, `actions.element_samples` | `events:read` | `POST …/actions/preview`, `GET /api/v1/environments/:env_id/actions/element_samples` | §3.2 |
| `actions.backfill`, `actions.coverage`, `actions.cancel_backfill` | `events:write` / `events:read` | `…/environments/:env_id/actions/:key/backfill` | §3.4 |
| `transformations.list/get/create/update/delete/reorder/copy` | `pipelines:read` / `pipelines:write` | `/api/v1/environments/:env_id/transformations` | §4.1 |
| `transformations.templates` | `pipelines:read` | `GET …/transformations/templates` | schemas of §4.4 |
| `transformations.test`, `transformations.stats` | `pipelines:read` (`scripts:write` for unsaved script code) | `POST …/transformations/test`, `GET …/transformations/:id/stats` | §4.3, §4.6 |
| `destinations.list/get/create/update/delete/pause/resume` | `pipelines:read` / `pipelines:write` / `pipelines:delete` (`pipelines:admin` for `pii: raw`) | `/api/v1/environments/:env_id/destinations` | §5.1 |
| `destinations.templates`, `destinations.test`, `destinations.map_preview` | `pipelines:read` / `pipelines:write` (test sends) | `…/destinations/templates`, `…/destinations/test`, `…/destinations/map_preview` | §5.3–§5.4 |
| `destinations.deliveries`, `destinations.stats` | `pipelines:read` | `GET …/destinations/:id/deliveries`, `…/stats` | §5.2 |
| `destinations.dead_letters`, `destinations.retry_dead_letters`, `destinations.discard_dead_letters` | `pipelines:read` / `pipelines:write` | `…/destinations/:id/dead_letters` | §5.2 |
| `destinations.replay`, `destinations.replays`, `destinations.cancel_replay` | `pipelines:write` / `pipelines:read` | `…/destinations/:id/replays` | §5.2 |
| `destinations.customize_as_code` | `pipelines:write` + `scripts:write` | `POST …/destinations/:id/customize_as_code` | §5.5 |
| `export_destinations.*`, `exports.*` (existing) | existing | existing | new kinds (§5.6) |
| `warehouse.discover`, `warehouse.preview` | `pipelines:read` + `integrations:read` | `/api/v1/environments/:env_id/warehouse/discover`, `…/preview` | §6.1 |
| `warehouse.tables.list/get/create/update/delete` | `pipelines:read` / `pipelines:write` / `pipelines:delete` | `…/warehouse/tables` | §6.1 |
| `warehouse.sync_now`, `warehouse.resync`, `warehouse.runs`, `warehouse.resolve_drift` | `pipelines:write` / `pipelines:read` | `…/warehouse/tables/:id/*` | §6.3–§6.4 |
| `pipelines.catalog`, `pipelines.sync_now` | `pipelines:read` (items filtered by the owner's read permission) / the owner Op's permission | `/api/v1/{orgs/:org \| projects/:prj \| environments/:env_id}/pipelines/catalog` | §6.9 |
| `endpoints.list/get/create/update/delete` | `endpoints:read` / `endpoints:write` / `endpoints:delete` (`endpoints:admin` for `public` and `pii: raw`) | `/api/v1/environments/:env_id/endpoints` | §7.1 |
| `endpoints.publish`, `endpoints.set_current`, `endpoints.versions`, `endpoints.diff`, `endpoints.dry_run` | `endpoints:write` / `endpoints:read` | `…/endpoints/:name/versions` | §7.1 |
| `endpoints.call` | `endpoints:read` (none for `public`) | `/ep/v1/<env_id>/<name>` and `POST …/endpoints/:name/call` | §7.2 |
| `endpoints.rebuild`, `endpoints.materialization_runs` | `endpoints:write` / `endpoints:read` | `…/endpoints/:name/materialization` | §7.5 |
| `endpoints.stats`, `endpoints.snippet` | `endpoints:read` | `…/endpoints/:name/stats`, `…/snippet?lang=curl\|js\|python\|go` | §7.6 |

Integration install CRUD, credentials, health and runs use the existing `integrations.*` Ops (12 §2.4).

## 11. Permissions

- **Actions** are data definitions: `events:read` to see and use them, `events:write` to change them or run a backfill.
- **Transformations, destinations, exports and warehouse tables** use the existing `pipelines` resource. `pipelines:admin` is needed for a destination with `pii: raw`. Credentials stay under `integrations` (12 §2.4).
- **Synced data** is read with `analytics:read` / `sql:read`, like events. Unmasked PII-tagged columns need `pii:read`.
- **Endpoints** get a new permission resource `endpoints` (`read`, `write`, `delete`, `admin`; 01 §4.5), because they expose data outside the dashboard.
  - Built-in roles: owner and admin get all actions; `project_admin` and `developer` get `read`/`write`/`delete`; `analyst` gets `read`/`write`; `viewer` gets `read`.
  - `admin` (public endpoints, `pii: raw`) stays with owner, admin and `project_admin`.
- **The key surface `endpoints`** (01 §4.3) restricts a key to `/ep/v1`. New keys default to all surfaces. No migration is needed: no existing key holds `endpoints:*`.

## 12. Privacy, PII and DSR

- **Transformations** run after governance (§4.2), so user steps and scripts see PII-tagged values already hashed or dropped. `pii_hash` can only add protection. Script steps receive masked values unless the script holds the `pii` capability (03).
- **Actions.** `event_actions` holds ids only (no properties). DSR erases it by `user_id`, and profile action counters are erased with the profile.
- **Destinations.** They apply the env PII policy by default; `raw` is an audited admin choice. Meta CAPI user data is normalized and SHA-256 hashed by Ket. Delivery-log excerpts are masked, and successful deliveries log no bodies by default. Dead letters hold ids only and are erased by DSR. Replays skip events that DSR erased. Consent is honoured: events of users without analytics consent never reach the store, so destinations never see them. Destinations may further require `marketing` consent per template; this is on by default for ad and engagement templates (06 §5).
- **Warehouse tables** need a DSR decision at creation:
  - `subject_columns` maps columns to the subject (distinct id, email or user id), and DSR erase and export include those tables;
  - `exempt` records a reason (for example a product catalog).
  - Per-column `pii` hashes or drops values at import; the add-table wizard suggests tags from the 06 detectors on the preview rows.
  - Rows erased by DSR stay erased: a later incremental run filters subjects in the DSR tombstone list before writing, and the run log counts them.
- **Endpoints** mask PII-tagged columns by default; `raw` only with key access. `endpoint_calls` stores IPs hashed and no param values, only their hash. Materialized tables follow the version's DSR decision (§7.5).
- **Audit.** Changes to pipelines, destinations (`pii`, credentials), synced tables, endpoint access and publishing are audit entries.

## 13. Limits (defaults; env or instance settings)

| Area | Limit |
|---|---|
| Actions | ≤ 2000 per project, ≤ 50 steps per action, ≤ 200 `tagged`/`both` actions per env; one backfill per env at a time |
| Transformations | ≤ 50 steps per env, ≤ 10 script steps; edge-stage budget 50 µs per event; script deadline 200 ms (≤ 1 s) per batch; stage lag budget 2 GiB per node |
| Destinations | ≤ 50 per env; `max_lag` 6 h or 2 GiB per node; durable retries ≈ 19 h; DLQ and delivery log 30 days (≤ 90); replay 100 events/s default (≤ 2000) |
| Warehouse | ≤ 200 synced tables per env; ≤ 2 concurrent runs per source, 8 per instance; page 10 000 rows; schedule ≥ 5 min (CDC continuous); ≤ 500 columns per table |
| Endpoints | ≤ 500 per env; timeout 10 s (≤ 60 s); 10 000 rows (≤ 1 000 000 streamed); cache TTL ≤ 24 h; 600 calls/min per key, 60/min per IP for public, 6000/min per env; materialization ≥ 1 min; `endpoint_calls` 90 days |
| Catalog | cache 30 s; ≤ 5000 items per scope |

## 14. Dashboard (08, `apps/web/DESIGN.md`)

New nav section **Data** (`lib/nav.ts`):

- **Pipelines** (`/pipelines`). Tabs: Overview (the catalog), Sources, Transformations, Destinations.
- **Endpoints** (`/endpoints`).
- **Actions** (`/events/actions`), under People next to Definitions.

Existing pages keep their routes; the catalog links to them: webhooks, exports, connectors, integrations and `/:org/settings/integrations`.

- **Overview (catalog).**
  - A KPI strip: failing, lagging, rows in and out over 24 h, errors over 24 h.
  - One `DataGrid` grouped by direction: logo, name, type, scope, `StatusBadge`, last sync, lag, rows 24 h with a sparkline, errors.
  - Filters: type, status, scope. Row actions: Sync now, Pause/Resume, Test, Open. A failing row opens a sheet with the last error and the owner's runs.
- **Sources.**
  - A source list.
  - An add-source flow:
    1. kind picker with logos;
    2. credentials form from the kind schema;
    3. discovery: a table picker with suggested mode, cursor and key per object;
    4. per-table settings (schedule, drift policy, PII tags with detector suggestions, DSR decision, joins);
    5. first sync.
  - The source detail shows tables (status, rows, last run, next run, drift badge), runs with per-table stats, a drift entry viewer with Resync / Cast to string, and a 50-row table preview.
- **Transformations.**
  - The ordered list: built-in steps in a locked group on top, then user steps with drag reordering.
  - Each row: enable toggle, template icon, name, filter chip, a metrics sparkline, and the stage (edge or batch) shown by a divider at the first script step.
  - Step editor in a sheet (form from the template schema, KEX filter editor with autocomplete). Script steps link to the script.
  - The **Test** panel: pick a sample (recent events with filters, ids, or paste), run, and see per event a step-by-step diff (`JsonInspector` diff), the dropping step, timings and logs.
- **Destinations.**
  - A template gallery (logos, grouped: messaging, analytics, ads, CRM and engagement, streaming, storage, code).
  - The editor:
    - install picker (or create one inline);
    - inputs form from the schema;
    - filter (event and action pickers, KEX);
    - mapping table (field, default, override expression with autocomplete, preview per sample event);
    - PII mode with a consequence line for `raw`;
    - delivery settings behind "More".
  - Detail tabs: Overview (status, lag, KPIs, gaps with "Replay gap"), Deliveries (log grid with request/response excerpts), Dead letters (retry or discard selected, retry all), Replays, Settings.
  - "Customize as code" opens the script editor.
- **Exports.** The existing `/exports` page gains the warehouse kinds with a DDL preview before the first run.
- **Endpoints.**
  - The list: name, version, access badge, calls 24 h, p95, errors, freshness.
  - The editor is a `BuilderLayout` with a KetQL/SQL editor (Monaco, dialect toggle as `/sql`) and a params panel (typed rows, defaults, `materialize` flag). A run panel takes param inputs and shows the result grid or chart. Publish has a version note.
  - Tabs: Versions (list, diff, set current), Materialization (mode, schedule, cursor and key, freshness, runs, Rebuild), Monitoring (calls, p50/p95/p99, errors by code, cache hits, bytes, CPU, cost per key; top keys and params), Access (public/key with the admin gate, key allowlist picker, key bindings table, rate limits, CORS), Snippets (curl, JS, Python, Go).
- **Actions.**
  - The list: name, key, steps summary, mode badge, coverage, matches 7 d.
  - The editor: steps as cards, ORed. An element step opens the sample browser: recent chains as clickable breadcrumbs that build the selector.
  - Live preview counts per step and a daily sparkline. The mode picker states its consequences (ingest cost, history, backfill progress).
  - "Used in" lists insights, cohorts, flags, journeys and destinations.
- **Pickers.** Action pickers appear in the insight builder (series, funnel steps), cohort conditions, flag targeting KEX autocomplete (`user.actions.`) and journey triggers. Warehouse tables appear in the SQL schema browser and the query builder.
- **Constraints.**
  - No page descriptions (owner rule).
  - Vitest with the mocked API.
  - Playwright screenshot reviews, light and dark, at 1280 and 1024.

## 15. Test plan (fakes for vendors only)

- **Actions.**
  - A property test: the structural matcher equals the compiled SQL on generated chains and selectors on ClickHouse, DuckDB and Doris.
  - Shared fixtures with the `@ket/js` chain encoder.
  - The planner picks the right path per mode and coverage.
  - A tagged batch replay writes no duplicates.
  - Version change: old rows are ignored and the backfill restarts.
  - The backfill is resumable and cancellable.
  - Profile counters, cohort and flag targeting, and journey triggers work.
  - `actions.matched:<key>` fires once per match.
  - Three-backend goldens for every action query shape.
- **Transformations.**
  - Each template has property tests (no raise; idempotence where it applies).
  - The edge/batch split follows the first script step.
  - `events_raw` → stage → `events`: exactly one script run per batch across crash points (kill between append and checkpoint), and dedupe by token.
  - Fail-open on script error, timeout and lag budget.
  - Order sync with `script_handlers.set_order`.
  - System steps keep the 02 §6.5 enrichment fixtures green.
  - `bot_policy` migration.
  - The test panel equals the real pipeline on the same events.
  - Governance runs before user steps (PII never reaches a script unmasked).
- **Destinations.**
  - `Ket.Test.FakeVendors` (a Bandit server in the test suite) serves stateful fakes per template built from the vendors' documented examples. Each fake checks auth headers, request schema and batch limits, and can inject `429`, `5xx`, timeouts and partial-batch errors.
  - Kafka, Kinesis, Pub/Sub and SQS use in-test protocol fakes.
  - Cursor per destination across restarts; quick and durable retries; DLQ on non-retryable errors.
  - Hold and resume on outage; skip past `max_lag` with a recorded gap; replay of a gap and of dead letters.
  - Delivery log on three backends.
  - Idempotency keys present; Meta CAPI hashing goldens; PII modes.
  - Script destinations: typed inputs, secret inputs never returned, `retry: false`, customize-as-code keeps the cursor.
  - Warehouse export kinds against fakes:
    - the Snowflake SQL API, Databricks statements API and Redshift Data API fakes;
    - the dev-deps Postgres;
    - an in-test ClickHouse HTTP fake;
    - BigQuery load-job fixtures.
    - Each also covers merge mode and schema evolution.
- **ELT.**
  - Postgres sources against the dev-deps Postgres (a throwaway database), including `cdc` with a real publication and slot.
  - MySQL, ClickHouse, BigQuery, Snowflake and Redshift through protocol fakes or recorded fixtures; object files on the local FS object store.
  - Each SaaS kind against `Ket.Test.FakeVendors` with paging, cursors, deletes and rate limits.
  - Incremental idempotence (a retried page writes nothing twice); shadow swap on all three backends; every drift policy and change type.
  - DSR erase and export of subject-mapped tables; tombstones respected by later runs.
  - KetQL joins and warehouse series goldens on three backends; editor-user isolation (an env cannot read another env's warehouse tables).
- **Catalog.** Every item type appears with the right status mapping; permission filtering; `sync_now` dispatch.
- **Endpoints.**
  - Param validation and typed binding (injection attempts are inert).
  - Versions and pinning, `set_current`.
  - Public vs key access, the `endpoints` surface, allowlist, key bindings overriding params, `pk` refused.
  - Cache hit, miss and stale with singleflight; invalidation on publish.
  - Rate limits with `429`.
  - Materialization: scheduled swap, incremental merge, filter params, staleness modes, failed run keeps the last table.
  - `endpoint_calls` resource columns per backend (NULL where unsupported).
  - Cost per key arithmetic.
  - OpenAPI output validates.
  - Every query path on ClickHouse, DuckDB and Doris.
- **Scripts.** `utils.endpoints`, `utils.actions` and `utils.warehouse`; capability refusals; `ket types` output. plan-types and hooks-dts stay green after the types land.
- **Dashboard.** Vitest with the mocked API for the catalog, the add-source flow, the pipeline editor and test panel, the destination editor and DLQ, the endpoint editor and access tab, and the action editor with the sample browser. Screenshot reviews.

## 16. Docs (markdown, R-4)

- `docs/guides/actions.md`: steps, element matchers and the sample browser, evaluation modes and their costs, backfill, where actions are used, `actions.matched`.
- `docs/guides/transformations.md`:
  - the pipeline, built-in steps, edge and batch stages (and the sync-hook note);
  - each template with examples;
  - script transforms and ordering;
  - the test panel.
- `docs/guides/destinations.md` and `docs/guides/destinations/<template>.md`:
  - the engine (cursors, retries, hold, DLQ, log, replay), filters and mapping, PII;
  - one page per template with its vendor limits;
  - script destinations with typed inputs;
  - how destinations relate to #402 forwarding, #120 CRM sync and webhooks.
- `docs/guides/exports.md` (extended): the warehouse kinds with setup (stages, roles, grants) per vendor.
- `docs/guides/warehouse-sources.md` and `docs/guides/warehouse-sources/<kind>.md`:
  - modes, cursors, CDC setup for Postgres, schedules, drift policies, DSR decisions;
  - joins and warehouse series;
  - script sources.
- `docs/guides/pipelines-catalog.md`: statuses and what each one means per item type.
- `docs/guides/endpoints.md`:
  - params, versions, calling, access and key bindings;
  - cache and rate limits, materialization and freshness, monitoring and cost;
  - snippets.
- References generated as today (REST/OpenAPI, MCP, script API, hooks).

## 17. Risks and open questions (defaults chosen)

Risks

- **Batch mode moves the script transform off the request path.** Sync event hooks see pre-script events. Mitigation: documented, and shown on the pipeline page; the stage is fail-open, and lag passes batches through.
- **Destination WAL retention holds disk.** Mitigation: `max_lag` per destination, hold mode with probes, recorded gaps with replay from the store.
- **Vendor APIs change and tiers gate endpoints** (HubSpot behavioral events, Salesforce allocations, Shopify versions). Mitigation: fixtures, `integrations.test`, kind matrices as data, pinned API versions per release, and `degraded` with the vendor's message.
- **Dynamic warehouse tables can grow large.** Mitigation: per-table retention, limits, bytes shown in the catalog.
- **Public endpoints expose data.** Mitigation: `endpoints:admin` gate, masked only, rate limits, audit, the "public" badge, key bindings for per-customer data.

Open questions (owner), with the defaults this plan implements

1. Actions are project-level with a `key` handle; evaluation defaults to `query`. Actions used as journey triggers or in flag targeting force `tagged` or `both`.
2. Tagged rows live in a separate `event_actions` table, not in an `events` column, so backfills never mutate `events`. The planner never mixes the tagged and query paths in one result.
3. The element sample browser replaces a toolbar.
4. Enrichment and governance appear as locked or toggleable system steps at the top. GeoIP, UA, bot classification and URL parsing can now be turned off. User steps always run after governance.
5. Steps before the first script step run at the edge; the rest run in a WAL batch stage (`events_raw` → `events`). Envs without script steps keep today's path and latency.
6. Downsampling writes `$sample_rate`, and insights get an "estimate totals" toggle. Identity events are never sampled.
7. Destinations read the post-transform `events` WAL with a cursor per destination and node. `on_outage: hold` is the default, `max_lag` is 6 h / 2 GiB, then recorded gaps replayable from the store.
8. Dead letters store ids, not payloads; retries re-read and re-map. The delivery log keeps bodies only for errors by default.
9. Destination streams beyond events (crashes, feedback, AI requests) were added; streaming templates (Kafka, Kinesis, Pub/Sub, SQS, EventBridge) were added. This reverses 02 §12's "no streaming export in v1" decision for L.
10. Only Meta CAPI among ad-conversion APIs (marketing ruling: no conversion push-back otherwise).
11. Engagement and ad templates require `marketing` consent per event by default.
12. Warehouse exports to Snowflake, Redshift and Databricks load through the customer's own staging location, not Ket-hosted storage. `write_mode` defaults to `append`.
13. ELT data lives in per-env tables in the analytics backend (`ket_wh`), not in federated live queries. Federated `data_source` queries (12 §7.2) remain for live reads.
14. CDC is built for Postgres only; MySQL uses cursor incremental (no maintained Elixir binlog client **[verify]**).
15. Drift policy defaults to `evolve`; incompatible changes pause the table until the admin chooses.
16. Every synced table needs a DSR decision at creation; DSR tombstones are filtered on later runs.
17. Script sources (`warehouse.pull:<source>`) and the forge kinds as sources were added.
18. Endpoints get their own permission resource `endpoints` and key surface `endpoints`. The URL is `/ep/v1/<env_id>/<name>[@version]`.
19. Key bindings (fixed params per key) implement key scopes for per-customer data.
20. Cost per key uses env rates that default to 0; resource units are shown until rates are set.
21. Endpoint responses are cached per node with cluster-wide invalidation.
22. The Later row #132 keeps notebooks; its warehouse sources and importers part moves to L (#451–#456).
23. Rows #435–#465 do not join the v1 release gate (#128): L is built after K, as the owner ordered.
