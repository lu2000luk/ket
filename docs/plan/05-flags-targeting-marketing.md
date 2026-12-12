# 05 — Flags, targeting, experiments, marketing

Status: draft v1 · 2026-11-20 · owner of this file: principal engineer (flags/growth) · updated for the owner answers in [10-decisions.md](10-decisions.md) Part 2 (binding; R-n / OD-nn below cite them)
Scope: feature flags, remote config, the targeting expression language, rollouts, flag delivery to SDKs (streaming, local eval, SSR bootstrap), user-targeted automation via scripts, experiments and their stats engine, and the marketing suite (journeys, campaigns, channels, in-app messages, offers, attribution, referrals, audience sync, frequency caps, quiet hours, consent-aware sending).
Conventions: [01-architecture.md](01-architecture.md) §15–§16 are binding. **[verify]** = fact to re-check at kickoff. **[added]** = feature not in the owner's spec. Out of scope here and only referenced: ingest/WAL internals, cohort computation, user profiles and identity, script runtime internals, the UI kit, consent records (Compliance), surveys storage (Feedback).

Owning contexts: `Ket.Flags`, `Ket.Experiments`, `Ket.Messaging` (marketing lives here, per 01 §3.2). New sub-modules are listed in §17.

---

## 0. Decisions at a glance

| # | Decision | Choice | Why (short) |
|---|---|---|---|
| F1 | Targeting language | **KEX** ("Ket expressions", confirmed OD-45): a strict, typed **subset of CEL syntax**, parsed and type-checked only on the server (and in the dashboard editor), compiled to a small JSON IR (**KIR**) that every SDK interprets. | CEL syntax is well known to people and LLMs; shipping a full CEL parser/checker in every SDK is too heavy (browser budget 4 KB for flags) and CEL's int/uint/double split does not map to JS. JSONLogic has no shared semantics between implementations. One IR + golden vectors = identical results everywhere. |
| F2 | Bucketing hash | **MurmurHash3 x86_32, seed 0**, over UTF-8 of `"ket1." + salt + "." + purpose + "." + unit`, bucket = `floor(h × 100000 / 2³²)` → 0..99 999 (0.001 % resolution). | Synchronous in every runtime (SHA-1 in browsers/edge workers is async-only via SubtleCrypto); ~40 LOC per language; good avalanche (FNV-1a needs GrowthBook's double-hash workaround). |
| F3 | Who evaluates | Server SDKs: **local eval** of `local`-locality flags from a downloaded rule payload. Client SDKs (browser/mobile): **never receive rules**; they get **evaluated values** for their context. Flags that need server data (KV, behavioral cohorts, geo, hooks, user overrides) are `server`-locality and are evaluated by Ket. | Rules leak business logic and PII lists; local eval is only safe on trusted servers. |
| F4 | Update delivery | **SSE** (`text/event-stream`) for both SDK kinds. Server SDKs get rule `patch` events; client SDKs hold a context-bound stream where **Ket re-evaluates per connection on change and pushes only changed values**. Polling with ETag as fallback. | SSE passes through proxies/CDNs, resumes with `Last-Event-ID`, cheap on BEAM (one process per connection). Pushing values avoids a thundering herd of re-evaluate requests. |
| F5 | Exposure logging | `$flag_exposure` events, deduped in SDK per (unit, flag, variant) per 1 h, routed by ingest to CH `flag_exposures`. Evaluation *counts* (not exposures) aggregated per minute into `flag_eval_counts` for lifecycle. | Experiments need exposures; stale detection needs cheap counts. |
| F6 | Experiments | Assignment is a flag rule. Stats engine in pure Elixir (`Ket.Experiments.Stats`): frequentist (Welch z, delta method), **CUPED**, **sequential** (asymptotic confidence sequences), **Bayesian** (Gaussian on relative lift), SRM check. Sufficient statistics computed in ClickHouse. | Closed-form math, no Nx; CH does the heavy aggregation. |
| F7 | Journeys/campaigns | One engine for triggered journeys and broadcasts: a versioned JSON graph interpreted by Elixir, each step an Oban job; script steps are durable hooks. Visual builder in the dashboard: a free canvas on `@xyflow/react` (drag, drop, manual wiring, a "tidy up" action; no forced auto-layout, R-28). | Durable, observable, restartable; no codegen. |
| F8 | Channels | Ket is not an MTA/push gateway. v1 channels: email via Swoosh adapters (SES, Postmark, Resend, SendGrid, Mailgun, SMTP via `gen_smtp`) **plus email providers registered by scripts** (Elixir or JS, hook family `messaging.provider.*`, §11.4.1), webhook via `Ket.Webhooks.Deliver`, Slack/Discord via `Ket.Alerts.Channels`, in-app native over the flag stream. Later (R-28, roadmap Later #133): mobile push (APNs/FCM, token registration), Web Push (RFC 8291/8292), SMS (Twilio, Vonage). | Boring, provider-backed; script providers cover any ESP without a release. |
| F9 | Send-time policy | Every send passes one pipeline: consent → subscription → suppression → frequency cap → quiet hours → `messaging.beforeSend` hook → render → provider. Journeys, broadcasts and the transactional Op `messages.send` (§11.3.1) all enter it. | One place to enforce law and taste. |
| F10 | API parity (R-3) | Every capability in this plan is an Op (§16) and is therefore reachable through the secret-key app REST API (`/api/v1`, generated from the same Op registry, ADR-31), the dashboard, scripts (bridge ops) and MCP. Nothing is script-only or dashboard-only. | One registry, one permission check, one audit path. |

Open questions — none. F1 is signed off (OD-45); F3 stands with the local-eval budget the owner set (OD-50).

Risks
- F1 means Ket owns a language spec and its conformance suite (§3 Risks).

---

## 1. Feature table

Tier = **v1** or **later** (R-2; there is no MVP tier). Unmarked = owner-listed; **[added]** = added for competitive parity. Every row is an Op or a set of Ops (§16), so each feature is usable from the secret-key app REST API as well as from the dashboard, scripts and MCP (R-3).

| Area | Feature | Tier | Reference |
|---|---|---|---|
| Flags | Boolean flags | v1 | all |
| | Multivariate (string/number) flags **[added]** | v1 | LaunchDarkly, GrowthBook |
| | Integer and enum flags (typed values: `integer` = whole numbers, `enum` = one of a declared list of members; R-14) **[added]** | v1 | OpenFeature integer, Statsig/Unleash enums |
| | JSON flags = remote config (with optional JSON Schema validation) **[added]** | v1 | Firebase RC, Statsig dynamic configs |
| | Branch flags (`value_type = 'branch'`): any number of flags, each scoped to scripts/hooks, route invocations to git branch deployments with per-script overrides (R-15, 03 §21.7) | v1 | Vercel preview routing |
| | Percentage rollouts with stable hashing | v1 | all |
| | Incremental rollouts (step plans, linear +x %/period) | v1 | LaunchDarkly progressive rollouts |
| | Auto-halt / auto-rollback on guard-metric regression **[added]** | v1 | LaunchDarkly guarded rollouts, Statsig |
| | Targeting by expression (KEX, OD-45) | v1 | — |
| | Individual targets (id lists per variant) **[added]** | v1 | LaunchDarkly |
| | Segments = cohorts in rules (property cohorts local; behavioral cohorts server) **[added]** | v1 | all |
| | Per-user overrides: from scripts (`ctx.user.flags`), from the dashboard user page (visible + editable, audited, OD-53) and from the app API | v1 | Statsig |
| | Global state changes from scripts (`flags.flag(k).setState`) and the app API (`flags.update` / `flags.toggle`) | v1 | — |
| | `flags.evaluate` sync hook (script decides variant) | v1 | — |
| | Kill switch (one-click / API / script / per-flag fast path) | v1 | all |
| | Prerequisite flags **[added]** | v1 | LaunchDarkly |
| | Per-environment state, copy/compare between envs **[added]** | v1 | LaunchDarkly |
| | Flag revisions, diff, restore **[added]** | v1 | LaunchDarkly |
| | Scheduled changes **[added]** | v1 | LaunchDarkly |
| | Approvals on protected envs **[added]** | v1 | LaunchDarkly |
| | Lifecycle: temporary/permanent, owner, expiry, stale detection; archived flags serve their last value for 30 d (OD-49) **[added]** | v1 | LaunchDarkly, Unleash |
| | Code references (`ket flags scan` in CI) **[added]** | v1 | LaunchDarkly code refs |
| | Exposure logging | v1 | all |
| | Evaluation reasons + `flags.explain` (trace for a context) **[added]** | v1 | LaunchDarkly |
| | SSE streaming to SDKs | v1 | LaunchDarkly |
| | Server SDK local evaluation (JS/Node, Go, Python, JVM) | v1 | all |
| | SSR/edge bootstrap (no flicker) **[added]** | v1 | LaunchDarkly, PostHog |
| | Edge runtimes (Workers/Vercel/Deno) entrypoint **[added]** | v1 | GrowthBook |
| | Rules webhook (push payload to customer's edge KV on change) **[added]** | v1 | Vercel Edge Config integrations |
| | OpenFeature providers + OFREP endpoints **[added]** | v1 | OpenFeature |
| | Flag-aware crash reports (active variants on `$crash`, issue ↔ flag correlation, one-click kill) **[added]** | v1 | Sentry + LD integration |
| Experiments **[added]** | A/B/n experiments on flags | v1 | Statsig, GrowthBook, Eppo |
| | Metric library: conversion, count/sum (mean), ratio, funnel-step; AI metrics (cost, satisfaction) | v1 | — |
| | Frequentist + CUPED + sequential testing (default engine, OD-48) | v1 | Statsig, GrowthBook |
| | Bayesian engine (chance to win, risk), selectable per experiment (OD-48) | v1 | GrowthBook |
| | Guardrail metrics, SRM check, multiple-testing correction | v1 | Statsig |
| | Winsorization (cap at percentile) | v1 | Statsig |
| | Mutually exclusive layers, global holdouts | v1 | Statsig layers, Eppo |
| | Power / MDE / duration calculator | v1 | all |
| | Sticky assignment (persist first assignment server-side) | v1 | GrowthBook sticky bucketing |
| | Per-user behavior policies: behavior vectors, per-variant delta vectors (randomized or adjusted observational), multiple weighted targets, `policy` flag rule, explore/holdout with presets, guardrails (R-16, §8.6) | v1 | uplift modelling, contextual bandits |
| | Quantile metrics, dimension slicing beyond 1 level, bandits (Thompson), arbitrary CUPED covariates | later | Statsig, Eppo |
| Automation | Events → script → User Store → app reads pattern (documented, typed) | v1 | — |
| | Offers (structured discounts: grant/expire/redeem, the `suggestedDiscount` pattern as a first-class object) **[added]** | v1 | Braze promo codes |
| Marketing **[added]** (v1, OD-09) | Journeys (triggered: event, cohort enter/exit, API) with wait/branch/split/send/action/script/exit nodes | v1 | Customer.io, Braze Canvas |
| | Broadcast campaigns (one-off/recurring to a cohort) | v1 | Customer.io |
| | Visual journey builder | v1 | all |
| | Journey goals, conversion attribution, A/B split nodes with stats | v1 | Customer.io |
| | Channels: email, in-app, webhook, Slack/Discord | v1 | — |
| | Email providers registered by scripts (Elixir or JS): send and optional callback parsing, selectable in channel connections (R-28) | v1 | — |
| | Transactional send API: Op `messages.send` (one template to one user; sk, scripts, MCP/agent with confirmation; idempotency key) (R-28) | v1 | Customer.io transactional API |
| | Channels: mobile push (APNs/FCM, device token registration), web push, SMS (R-28) | later | Braze |
| | Templates (Liquid + MJML), locales, preview, test send; code editor with live preview | v1 | all |
| | Templates stored in the project's git repository (HTML/MJML/text files by path, pinned per deploy) (R-28) | v1 | — |
| | Template variables: the script ctx namespace (user, event, journey vars, flags, offers, project/env, link helpers, locale, time) | v1 | Customer.io Liquid |
| | In-app messages (banner, modal, slide-in, tooltip, full-screen, custom JSON) | v1 | Braze, Intercom |
| | In-app surveys / NPS / CSAT rendering (storage owned by Feedback) | v1 | PostHog surveys |
| | Subscription topics, Ket-hosted preference center (OD-51), one-click unsubscribe (RFC 8058) | v1 | Customer.io |
| | Suppression list (bounces, complaints, unsubscribes) | v1 | all |
| | Frequency capping (per user/channel/category, per journey) | v1 | Braze |
| | Quiet hours (user time zone) | v1 | Braze |
| | Consent-aware sending (purpose + channel) | v1 | — |
| | Lifecycle segments (new/activated/engaged/at-risk/dormant/resurrected/churned), `$cohort_entered`/`$cohort_exited` events | v1 | Amplitude, Braze |
| | CRM / reverse-ETL sync of cohort membership and person properties: signed webhook, HubSpot, Salesforce, Intercom, Twenty (R-28) | v1 | Hightouch, Census |
| | UTM capture, channel classification (incl. AI Assistant), first/last-touch attribution | v1 | Amplitude, GA |
| | Multi-touch attribution (linear, position-based, time-decay) | later | Amplitude |
| | Referral programs (codes, links, attribution, reward hook) | v1 | — |
| | Tracked short links | v1 | Bitly-style |
| | Landing-page / campaign analytics (UTM × goal dashboards) | v1 (on web analytics) | PostHog web |
| | Send-time optimization (learned best hour per user) | later | Braze |
| | Cohort → ad platform audience sync (Meta, Google) | later (OD-52) | Amplitude Audiences, Hightouch |
| | Conversion APIs (Meta CAPI, Google Data Manager events) | later (OD-52) | — |
| | Ad spend import, ROAS | later (OD-52) | — |
| | Landing-page builder / CMS | not planned | — |

Open questions — none (messaging tier: OD-09; ad sync and ROAS: OD-52; push later, script providers, CRM sync in v1, repo templates, `messages.send`: R-28).

Risks
- The marketing suite is a product on its own (Customer.io scale). Mitigation: one journey engine for everything, providers for delivery, strict v1/later tiering.

---

## 2. Data model (app DB)

Postgres shown; SQLite mapping per 01 §5.3 (uuid → BLOB, jsonb → TEXT). All tables follow 01 conventions (plural, `inserted_at/updated_at/deleted_at`). Every mutation writes `audit_entries` in the same transaction and bumps `environments.config_version` when it changes anything the snapshot contains.

### 2.1 Flags

```sql
-- Definition: project level (key, type, variants, lifecycle metadata).
CREATE TABLE flags (
  id              uuid PRIMARY KEY,                 -- flg_
  project_id      uuid NOT NULL REFERENCES projects(id),
  key             text NOT NULL,                    -- [a-z0-9][a-z0-9_.-]{0,99}; what SDKs use
  name            text NOT NULL,
  description     text,
  value_type      text NOT NULL CHECK (value_type IN ('boolean','string','number','integer','enum','json','branch')),
  variants        jsonb NOT NULL,                   -- [{"key":"off","value":false,"name":..,"description":..}, ...] max 20
  value_schema    jsonb,                            -- optional JSON Schema (json flags)
  enum_values     jsonb,                            -- enum flags only: ordered member list ["small","medium","large"], 1..50, each [A-Za-z0-9_.-]{1,64}, unique
  branch_scope    jsonb,                            -- branch flags only: selectors ["checkout", "pricing-*#http.route:*"] (03 §21.7), 1..50
  branch_priority integer,                          -- branch flags only: unique per project among branch flags; lower wins ties
  salt            text NOT NULL,                    -- 8 random base62 chars, fixed at create; survives key rename
  lifecycle       text NOT NULL DEFAULT 'temporary' CHECK (lifecycle IN ('temporary','permanent')),
  owner_member_id uuid REFERENCES members(id),
  tags            jsonb NOT NULL DEFAULT '[]',
  expires_on      date,                             -- temporary flags: when it should be removed
  client_visible  boolean NOT NULL DEFAULT true,    -- may be returned to pk (client) SDKs
  archived_at     timestamp(6),                     -- last value served for 30 d after this (§7.2, OD-49)
  inserted_at     timestamp(6) NOT NULL,
  updated_at      timestamp(6) NOT NULL,
  deleted_at      timestamp(6),
  UNIQUE (project_id, key)
);

-- State: environment level (enabled, rules, targets, rollout). One row per (flag, env).
CREATE TABLE flag_env_states (
  flag_id         uuid NOT NULL REFERENCES flags(id),
  env_id          uuid NOT NULL REFERENCES environments(id),
  version         integer NOT NULL DEFAULT 1,       -- bumped on every change; in payload + exposures
  enabled         boolean NOT NULL DEFAULT false,   -- false = kill switch: serve off_variant
  off_variant     text NOT NULL,                    -- variant key served when disabled / prereq failed
  default_serve   jsonb NOT NULL,                   -- {"variant":"off"} | {"rollout":100000,"split":[["on",100000]]}
  rules           jsonb NOT NULL DEFAULT '[]',      -- §4.4 rule objects incl. KEX source + compiled KIR
  targets         jsonb NOT NULL DEFAULT '{}',      -- {"on": ["user-1", ...]}; > 1000 ids moved to flag_target_sets
  prerequisites   jsonb NOT NULL DEFAULT '[]',      -- [{"flag":"other","variants":["on"]}]
  bucket_by       text NOT NULL DEFAULT 'user',     -- 'user' (default, OD-46) | 'anonymous' | 'usr' | 'attr:<path>'
  track_exposures boolean NOT NULL DEFAULT true,
  hook_enabled    boolean NOT NULL DEFAULT false,   -- run flags.evaluate:<key> hook (forces server locality)
  allow_user_overrides boolean NOT NULL DEFAULT false, -- honor $flags.<key> in the User Store (forces server locality)
  allow_script_control boolean NOT NULL DEFAULT false, -- scripts may call setState
  locality        text NOT NULL,                    -- derived by compiler: 'local' | 'server'
  updated_by      text,                             -- actor id
  inserted_at     timestamp(6) NOT NULL,
  updated_at      timestamp(6) NOT NULL,
  PRIMARY KEY (flag_id, env_id)
);

-- Large id lists (individual targets or `in` sets > 1000 items). One row per item; loaded into ETS sets.
CREATE TABLE flag_target_sets (
  set_id      uuid NOT NULL,                        -- referenced from rules/targets
  env_id      uuid NOT NULL,
  value       text NOT NULL,
  PRIMARY KEY (set_id, value)
);

-- Immutable revision log for diff/restore (full state JSON, not a diff).
CREATE TABLE flag_revisions (
  id           uuid PRIMARY KEY,                    -- UUIDv7, internal (no public prefix needed; exposed as flag+version)
  flag_id      uuid NOT NULL,
  env_id       uuid,                                -- null = definition revision
  version      integer NOT NULL,
  state        jsonb NOT NULL,
  actor_kind   text NOT NULL,
  actor_id     text NOT NULL,
  comment      text,
  inserted_at  timestamp(6) NOT NULL,
  UNIQUE (flag_id, env_id, version)
);

-- Scheduled changes and incremental rollout plans (steps and guards), all v1.
CREATE TABLE flag_scheduled_changes (
  id           uuid PRIMARY KEY,                    -- fsc_
  flag_id      uuid NOT NULL, env_id uuid NOT NULL,
  run_at       timestamp(6) NOT NULL,
  patch        jsonb NOT NULL,                      -- same shape as flags.update input
  status       text NOT NULL CHECK (status IN ('pending','applied','failed','cancelled')),
  created_by   text NOT NULL,
  applied_at   timestamp(6),
  error        text,
  inserted_at  timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL
);
CREATE INDEX flag_scheduled_changes_due ON flag_scheduled_changes (status, run_at);

CREATE TABLE flag_rollout_plans (
  id           uuid PRIMARY KEY,                    -- frp_
  flag_id      uuid NOT NULL, env_id uuid NOT NULL,
  rule_id      text NOT NULL,                       -- which rule's rollout (or '$default')
  plan         jsonb NOT NULL,                      -- §5.1
  guards       jsonb NOT NULL DEFAULT '[]',         -- §5.2
  status       text NOT NULL CHECK (status IN ('active','paused','halted','completed','cancelled')),
  current_step integer NOT NULL DEFAULT 0,
  next_at      timestamp(6),
  halt_reason  jsonb,
  inserted_at  timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL,
  UNIQUE (flag_id, env_id, rule_id)
);
CREATE INDEX flag_rollout_plans_due ON flag_rollout_plans (status, next_at);

CREATE TABLE flag_code_refs (                       -- uploaded by `ket flags scan`
  project_id uuid NOT NULL, repo text NOT NULL, branch text NOT NULL,
  flag_key text NOT NULL, path text NOT NULL, line integer NOT NULL,
  commit_sha text NOT NULL, inserted_at timestamp(6) NOT NULL,
  PRIMARY KEY (project_id, repo, branch, flag_key, path, line)
);
```

**Branch flags (R-15).** A variant value is a branch name, `{"base": "<branch>" | null, "scripts": {"<slug>": "<branch>"}}` or `null` (no routing). Branch flags are always `client_visible = false` and `hook_enabled = false` (a `flags.evaluate` script choosing which scripts run is circular), may not carry a `policy` rule, and are evaluated only by script dispatch (03 §21.7) and `flags.explain`; an sk caller may read one as JSON. A variant may name a branch an env lacks: it falls back (03 §21.7) and the flag page shows `branch_missing` per env. Changing a branch flag's env state needs `scripts:deploy` on the env as well as `flags:write`, because routing is a deploy. R-14 typed accessors are unchanged.

Rules for writes: a flag state change is one transaction: update `flag_env_states` (`version += 1`), insert `flag_revisions`, insert `audit_entries`, bump `environments.config_version`; after commit broadcast `cfg:<env_id>` with `{:cfg_changed, :flags, version}`. Transaction touches ≤ 5 rows plus target-set diffs (≤ 1000 per tx; larger uploads chunk across tx with a staging `set_id` swap).

**Target-set uploads (built).** `flags.upload_targets` stages ids (array or CSV, ≤ 10,000 per call, ≤ 1,000,000 per set) under a new `set_id` recorded in `flag_target_uploads (set_id, env_id, flag_id, variant, count, committed_at)`; the committing call swaps `targets[variant]` to `{"set": set_id, "count": n}` (`mode` replace or add). A state may only name committed sets of its own flag and env; replaced sets are kept so older revisions stay restorable; `flags.copy_state` duplicates sets into the target env. Revisions use an internal UUIDv7 id without a public prefix. `value_schema` is validated by Ket's own JSON Schema subset (§9).

### 2.2 Experiments

```sql
CREATE TABLE metrics (                              -- met_, project level
  id          uuid PRIMARY KEY,
  project_id  uuid NOT NULL,
  key         text NOT NULL,
  name        text NOT NULL,
  kind        text NOT NULL CHECK (kind IN ('conversion','mean','ratio','funnel','quantile')),
  definition  jsonb NOT NULL,                       -- §8.2
  direction   text NOT NULL DEFAULT 'increase' CHECK (direction IN ('increase','decrease')),
  winsorize_pct numeric,                            -- e.g. 0.99
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6),
  UNIQUE (project_id, key)
);

CREATE TABLE experiments (                          -- exp_
  id            uuid PRIMARY KEY,
  project_id    uuid NOT NULL,
  env_id        uuid NOT NULL,                      -- experiments run in one env
  key           text NOT NULL,
  name          text NOT NULL,
  hypothesis    text,
  flag_id       uuid NOT NULL REFERENCES flags(id),
  rule_id       text NOT NULL,                      -- the flag rule that assigns
  layer_id      uuid,                               -- lyr_
  layer_range   jsonb,                              -- [start,end) in 0..100000
  unit          text NOT NULL DEFAULT 'user',       -- = flag bucket_by
  control_variant text NOT NULL,
  primary_metric_id uuid NOT NULL,
  secondary_metric_ids jsonb NOT NULL DEFAULT '[]',
  guardrail_metric_ids jsonb NOT NULL DEFAULT '[]',
  analysis      jsonb NOT NULL,                     -- default engine frequentist+sequential+CUPED (OD-48): {"engine":"frequentist|bayesian","alpha":0.05,"sequential":true,"n_star":5000,"cuped":true,"cuped_days":14,"window_hours":null,"prior_sd":0.3,"correction":"holm"}
  status        text NOT NULL CHECK (status IN ('draft','running','stopped','concluded','archived')),
  started_at    timestamp(6), stopped_at timestamp(6),
  decision      jsonb,                              -- {"ship":"treatment","by":"mem_..","at":..}
  inserted_at   timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL,
  UNIQUE (project_id, env_id, key)
);

CREATE TABLE experiment_results (                   -- cached analysis output
  experiment_id uuid NOT NULL,
  computed_at   timestamp(6) NOT NULL,
  window_end    timestamp(6) NOT NULL,
  result        jsonb NOT NULL,                     -- §8.4
  PRIMARY KEY (experiment_id, computed_at)
);

CREATE TABLE layers (                               -- lyr_; holdouts are layers with kind='holdout'
  id uuid PRIMARY KEY, project_id uuid NOT NULL, env_id uuid NOT NULL,
  key text NOT NULL, kind text NOT NULL CHECK (kind IN ('layer','holdout')),
  salt text NOT NULL, holdout_pct integer,          -- 0..100000 for holdouts
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL,
  UNIQUE (project_id, env_id, key)
);
```

As built (Milestone C, #68): migration `create_experiments` with the four tables. Added columns: `experiments.gate` (the KIR the payload prepends to the bound rule while running), `frozen` (the rule's `expr`/`rollout`/`split`/`salt` at start), `holdout_opt_out`, `stop_on_guardrail`, `analyzed_at`; `layers.name`; `metrics.description`. `metrics.winsorize_pct` is a float in (0.5, 1); the unique key indexes of `metrics` skip soft-deleted rows. `analysis` is stored with every setting filled (`Ket.Experiments.Stats.settings/1` plus `cuped_days`, `window_hours`).

### 2.3 Messaging / marketing (v1, OD-09, R-28)

```sql
CREATE TABLE channel_connections (                  -- chn_, env level
  id           uuid PRIMARY KEY,
  env_id       uuid NOT NULL,
  channel      text NOT NULL CHECK (channel IN ('email','webhook','slack','discord')),  -- push/webpush/sms are added by their later migration (R-28)
  provider     text NOT NULL,                       -- ses|postmark|resend|sendgrid|mailgun|smtp|webhook|slack|discord|script:<slug> (§11.4.1)
  name         text NOT NULL,
  config       jsonb NOT NULL,                      -- from address, region, rate_per_s, ...; script providers: fields of the provider's config_schema,
                                                    --   secret fields hold project secret names, handed to the script as secrets.ref URLs
  secret_ct    bytea,                               -- Ket.Vault envelope (kid inside); NULL for script providers (secrets via secrets.ref, 03 §11)
  is_default   boolean NOT NULL DEFAULT false,
  verified_at  timestamp(6),                        -- test send / domain check passed
  inserted_at  timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6)
);

CREATE TABLE message_templates (                    -- tpl_, project level
  id           uuid PRIMARY KEY, project_id uuid NOT NULL,
  key          text NOT NULL, name text NOT NULL,
  channel      text NOT NULL,                       -- email|in_app|webhook|slack|discord
  category     text NOT NULL CHECK (category IN ('marketing','transactional','operational')),
  topic_id     uuid,                                -- sub_ subscription topic (marketing only)
  source       text NOT NULL DEFAULT 'stored' CHECK (source IN ('stored','repo')),   -- §11.5.1
  repo_paths   jsonb,                               -- source 'repo' only: {"default_locale":"en","locales":{"en":{"body":"templates/welcome/en.mjml","text":"templates/welcome/en.txt"}}}
  vars_schema  jsonb NOT NULL DEFAULT '{}',         -- JSON Schema of `vars` plus {"kv":[allowlisted User Store keys],"event_counts":[..]} (§11.5.2)
  current_version integer NOT NULL DEFAULT 0,
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6),
  UNIQUE (project_id, key)
);
CREATE TABLE message_template_versions (            -- immutable
  template_id  uuid NOT NULL, version integer NOT NULL,
  content      jsonb NOT NULL,                      -- stored: {"locales":{"en":{"subject":..,"mjml"|"html":..,"text":..}}, "default_locale":"en", "vars_schema":{...}}
                                                    -- repo:   {"source":"repo","commit":"<sha>","blobs":{"templates/welcome/en.mjml":"<blob sha>",..}} (one row per distinct blob set, §11.5.1)
  compiled     jsonb NOT NULL,                      -- MJML→HTML done at save (raw-HTML fallback when the NIF is unavailable); Liquid parse validated
  created_by   text NOT NULL, inserted_at timestamp(6) NOT NULL,
  PRIMARY KEY (template_id, version)
);

CREATE TABLE subscription_topics (                  -- sub_, project level
  id uuid PRIMARY KEY, project_id uuid NOT NULL, key text NOT NULL, name text NOT NULL,
  channels jsonb NOT NULL,                          -- ["email","in_app"]
  default_status text NOT NULL CHECK (default_status IN ('opted_in','opted_out')),  -- opt-in regions override (§12.4)
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL,
  UNIQUE (project_id, key)
);
CREATE TABLE user_subscriptions (
  env_id uuid NOT NULL, user_id uuid NOT NULL, topic_id uuid NOT NULL, channel text NOT NULL,
  status text NOT NULL CHECK (status IN ('opted_in','opted_out')),
  source text NOT NULL,                             -- 'preference_center','one_click','api','sdk','import'
  updated_at timestamp(6) NOT NULL,
  PRIMARY KEY (env_id, user_id, topic_id, channel)
);
CREATE TABLE suppressions (
  env_id uuid NOT NULL, channel text NOT NULL, address_hash bytea NOT NULL,  -- sha256(normalized address)
  reason text NOT NULL CHECK (reason IN ('hard_bounce','complaint','unsubscribe_all','manual','invalid')),
  inserted_at timestamp(6) NOT NULL,
  PRIMARY KEY (env_id, channel, address_hash)
);

CREATE TABLE journeys (                             -- jrn_, env level (journeys are stateful)
  id uuid PRIMARY KEY, project_id uuid NOT NULL, env_id uuid NOT NULL,
  key text NOT NULL, name text NOT NULL,
  kind text NOT NULL CHECK (kind IN ('triggered','broadcast')),
  status text NOT NULL CHECK (status IN ('draft','live','paused','archived')),
  live_version integer, draft jsonb NOT NULL,       -- draft graph (§11.1)
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6),
  UNIQUE (env_id, key)
);
CREATE TABLE journey_versions (
  journey_id uuid NOT NULL, version integer NOT NULL,
  graph jsonb NOT NULL, compiled jsonb NOT NULL,    -- KEX compiled, templates pinned to versions
  published_by text NOT NULL, inserted_at timestamp(6) NOT NULL,
  PRIMARY KEY (journey_id, version)
);
CREATE TABLE journey_enrollments (                  -- enr_
  id uuid PRIMARY KEY, env_id uuid NOT NULL, journey_id uuid NOT NULL, version integer NOT NULL,
  user_id uuid NOT NULL,
  node text NOT NULL, step_seq integer NOT NULL DEFAULT 0,
  state text NOT NULL CHECK (state IN ('active','waiting','completed','exited','failed')),
  waiting_for text,                                 -- event name for wait_until nodes
  next_at timestamp(6),
  vars jsonb NOT NULL DEFAULT '{}',                 -- ≤ 16 KB: trigger props, split arm, setVar values, custom node outputs under "nodes" (≤ 4 KB per node, §11.1.1)
  goal_reached_at timestamp(6),
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL
);
CREATE INDEX journey_enrollments_user ON journey_enrollments (env_id, user_id, journey_id);
CREATE INDEX journey_enrollments_wait ON journey_enrollments (env_id, waiting_for, user_id) ;

CREATE TABLE in_app_messages (                      -- iam_, env level
  id uuid PRIMARY KEY, project_id uuid NOT NULL, env_id uuid NOT NULL,
  key text NOT NULL, kind text NOT NULL CHECK (kind IN ('banner','modal','slide_in','tooltip','fullscreen','survey','custom')),  -- 'survey' only places a srv_ (§11.6)
  status text NOT NULL CHECK (status IN ('draft','live','paused','archived')),
  spec jsonb NOT NULL,                              -- §11.6
  starts_at timestamp(6), ends_at timestamp(6),
  version integer NOT NULL DEFAULT 1,
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL,
  UNIQUE (env_id, key)
);

CREATE TABLE offers (                               -- ofr_, project level definition
  id uuid PRIMARY KEY, project_id uuid NOT NULL, key text NOT NULL, name text NOT NULL,
  kind text NOT NULL CHECK (kind IN ('percent_off','amount_off_micros','trial_days','custom')),
  constraints jsonb NOT NULL,                       -- {"min":0,"max":50,"default_ttl_ms":604800000,"max_active_per_user":1,"eligible":"<kex>"}
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6),
  UNIQUE (project_id, key)
);

CREATE TABLE referral_programs (                    -- rfp_
  id uuid PRIMARY KEY, env_id uuid NOT NULL, key text NOT NULL,
  destination_url text NOT NULL, conversion_event text NOT NULL,
  rules jsonb NOT NULL,                             -- {"window_days":30,"max_rewards_per_referrer":50,"block_same_device":true}
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL,
  UNIQUE (env_id, key)
);
CREATE TABLE referral_codes (                       -- ref_
  code text PRIMARY KEY,                            -- 8 chars Crockford base32, globally unique
  env_id uuid NOT NULL, program_id uuid NOT NULL, user_id uuid NOT NULL,
  inserted_at timestamp(6) NOT NULL,
  UNIQUE (program_id, user_id)
);
CREATE TABLE tracked_links (                        -- lnk_
  slug text PRIMARY KEY, env_id uuid NOT NULL, destination_url text NOT NULL,
  utm jsonb NOT NULL DEFAULT '{}', created_by text NOT NULL,
  inserted_at timestamp(6) NOT NULL, expires_at timestamp(6)
);
CREATE TABLE sync_destinations (                    -- sdn_, env level: one connected CRM or webhook (ad platforms later, OD-52)
  id uuid PRIMARY KEY, env_id uuid NOT NULL, name text NOT NULL,
  kind text NOT NULL CHECK (kind IN ('webhook','hubspot','salesforce','intercom','twenty')),  -- 'meta','google_ads','tiktok','linkedin' come with the later migration
  config jsonb NOT NULL,                            -- base_url (Twenty self-host, Salesforce instance), webhook url, api_version, object ("contact"|"lead"|"person"), rate_per_s
  secret_ct bytea NOT NULL,                         -- Ket.Vault envelope: API key / private-app token / OAuth refresh token / webhook signing secret
  verified_at timestamp(6),                         -- sync_destinations.test passed
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6)
);
CREATE TABLE audience_syncs (                       -- asy_: one cohort (and a property set) → one destination
  id uuid PRIMARY KEY, env_id uuid NOT NULL, destination_id uuid NOT NULL,   -- sdn_
  kind text NOT NULL CHECK (kind IN ('crm','ad_audience')),          -- 'ad_audience' is later (OD-52)
  cohort_id uuid NOT NULL,
  membership jsonb NOT NULL,                        -- crm: {"mode":"property"|"list"|"tag","name":"ket_trial_users"}: how membership is written (§14.3)
  properties jsonb NOT NULL DEFAULT '[]',           -- [{"from":"plan","to":"ket_plan"}, {"from":"$lifecycle","to":"lifecycle_stage"}]: selected person props → remote fields
  match_on text NOT NULL DEFAULT 'email' CHECK (match_on IN ('email','app_user_id')),  -- app_user_id = a remote external-id field
  on_exit text NOT NULL DEFAULT 'unset' CHECK (on_exit IN ('unset','delete','keep')),   -- what leaving the cohort does remotely
  destination_ref text,                             -- remote list / tag / property id, created on the first run
  schedule text NOT NULL DEFAULT 'every_1h',        -- every_15m|every_1h|every_6h|daily|manual
  status text NOT NULL CHECK (status IN ('active','paused','failing')),
  last_synced_at timestamp(6), last_result jsonb,   -- {"added","updated","removed","failed","errors":[≤ 20]}
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6)
);
```

Script providers (§11.4.1) need no table: a deployed `messaging.provider.send:<slug>` handler in the env is the registration, and its manifest entry carries the label and `config_schema`; `channel_connections.provider = 'script:<slug>'` selects it. `messages.send` (§11.3.1) needs no table either: its idempotency keys live in `Ket.Idempotency` and its sends are `deliveries` rows.

As built (Milestone G, #116): migration `create_messaging` creates `channel_connections`, `subscription_topics`, `user_subscriptions`, `suppressions` and, added, `message_deliveries` (`dlv_`, env level): the app-DB half of the delivery log, one row per message to one user with the step-1 dedupe key (`idempotency_key`, unique per env; the delivery id when the caller gives none), the rendered `message` until the provider took it (then NULL; it carries `vars`, the address and the cap reservation time), the provider message id callbacks look up (index `(connection_id, provider_message_id)`), `address_hash`, `status`/`reason`, `attempts`, `sent_at` and `history` (`[{status, reason, at}]`, at most 50). Every status change also writes one CH `deliveries` row (§2.4) through the `Ket.Messaging.Log` batcher (1 s or 10k rows per insert, telemetry `[:ket, :messaging, :delivery]`). The SMTP provider's server field is `relay` (not `host`, which is the SES endpoint URL override); every provider also takes `rate_per_s`. `suppressions` stores the hash only, so `suppressions.list` shows hashes and `address` looks one up. Backups cover the five tables; DSR deletes and retention (`deliveries`, default 180 days) cover the CH table.

SQLite note: `journey_enrollments` is the only high-write table here. On the SQLite family, step transitions are coalesced (the step job updates the row in the same batched transaction as its Oban completion, ≤ 50 ms window). Throughput ceiling is documented in §15 (F13); deployments above ~100k monthly active marketing recipients are told to use Postgres.

As built (Milestone G, #117): migration `create_journeys` creates `journeys` (`jrn_`, env level, unique `(env_id, key)`; added `draft_rev`, bumped on every draft save and checked by `journeys.update_draft {expected_rev}`), `journey_versions` (`(journey_id, version)` with the frozen `graph` and its `compiled` form: checked nodes, stored templates pinned to their version, the event names it watches; test-mode snapshots of the draft are negative versions), `journey_enrollments` (`enr_`; added `vars["$splits"]`, `vars["$offer"]`, `vars["$resume"]` engine keys, `event` (the trigger or awaited event), `test`, `test_to` and `trace` for test runs) and, added, `journey_node_counts` (per `(journey, version, node, port, status)` counters in 8 shards, the stats' source instead of CH `deliveries`). Step transitions are not coalesced with the Oban completion on the SQLite family: one transaction per step (F13 measures it). Backups cover the four tables.

### 2.4 ClickHouse tables owned here

```sql
CREATE TABLE IF NOT EXISTS ket.flag_exposures {on_cluster}
(
  env_id          UUID,
  ts              DateTime64(3, 'UTC'),
  flag_id         UUID,
  flag_key        LowCardinality(String),
  flag_version    UInt32,
  variant         LowCardinality(String),
  reason          LowCardinality(String),   -- TARGETING_MATCH|SPLIT|DEFAULT|DISABLED|PREREQUISITE_FAILED|OVERRIDE|TARGET|HOOK|POLICY|ERROR
  rule_id         LowCardinality(String),
  experiment_id   UUID,                     -- zero UUID when none (no Nullable on hot tables)
  policy_model    UInt32,                   -- policy model version that served this (0 = none; added by migration, §8.6)
  unit            String,                   -- the bucketing unit string
  user_id         UUID,                     -- resolved usr_ (zero if unknown at ingest)
  app_user_id     String,
  anonymous_id    String,
  session_id      UUID,
  client_id       UUID,
  source          LowCardinality(String),   -- 'remote'|'sdk_local'|'bootstrap'|'edge'|'message' (template flag reads, §11.5.2)
  sdk             LowCardinality(String),   -- 'js/1.4.0'
  retention_days  UInt16
)
ENGINE = {engine}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, flag_key, toDate(ts), user_id, ts)
TTL toDateTime(ts) + toIntervalDay(retention_days);

CREATE TABLE IF NOT EXISTS ket.flag_eval_counts {on_cluster}
(
  env_id    UUID,
  ts        DateTime64(3, 'UTC'),           -- truncated to the minute
  flag_key  LowCardinality(String),
  variant   LowCardinality(String),
  source    LowCardinality(String),
  evals     UInt64
)
ENGINE = {summing_engine}                   -- SummingMergeTree / ReplicatedSummingMergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, flag_key, ts, variant, source)
TTL toDateTime(ts) + INTERVAL 400 DAY;

CREATE TABLE IF NOT EXISTS ket.deliveries {on_cluster}   -- one row per status transition
(
  env_id           UUID,
  ts               DateTime64(3, 'UTC'),
  delivery_id      UUID,                    -- dlv_
  user_id          UUID,
  channel          LowCardinality(String),
  provider         LowCardinality(String),
  connection_id    UUID,
  template_id      UUID,
  template_version UInt32,
  journey_id       UUID,
  journey_version  UInt32,
  node_id          LowCardinality(String),
  topic            LowCardinality(String),
  category         LowCardinality(String),
  source           LowCardinality(String),  -- journey|broadcast|api|script|agent|test (R-28; added by migration)
  status           LowCardinality(String),  -- queued|deferred|suppressed|sent|delivered|opened|clicked|bounced|complained|failed|unsubscribed
  reason           LowCardinality(String),  -- consent|topic|suppressed|cap|quiet_hours|hook_cancel|provider_error|...
  provider_message_id String,
  cost_micros      Int64,
  retention_days   UInt16
)
ENGINE = {engine}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, toDate(ts), journey_id, delivery_id, ts)
TTL toDateTime(ts) + toIntervalDay(retention_days);
```

`flag_eval_counts` keeps the 01 §6.4 rules (env_id first in `ORDER BY`, `ts` holds the minute). `{summing_engine}` is a new migration template variable (cross-dependency on `Ket.CH.Migrator`).

Decided here (plan defaults, not owner questions): a flag definition exists in every env of its project, disabled by default (no staging-only flags); a flag has at most 20 variants.

Value types (R-14): `boolean`, `string`, `number` (float64), `integer` and `enum`, plus `json` (remote config, §9). Every variant value must match `value_type`, checked at save by `flags.create`/`flags.update`:
- `integer`: a whole number in the JS-safe range −(2^53−1)..2^53−1 (so every SDK, including the browser, reads it exactly); `1.0` is accepted and stored as `1`, `1.5` is rejected. On the wire and in payloads it is a JSON number; KPK and OFREP carry it as an integer.
- `enum`: a string that is one of `enum_values`. Removing or renaming a member that a variant, a per-user override (`$flags.<key>`), a scheduled change or a running experiment still uses is rejected with `conflict` listing the users; adding members is always allowed. A `flags.evaluate` hook (§4.4 step 9) and script `setState`/overrides go through the same check. Enum flags serve the member string, so SDKs without typed accessors still work.
- The type is fixed after create (changing it would break callers); create a new flag instead.

Open questions — none.

Risks
- JSON `rules` column is queried only by id, never by JSON path (01 §5.3); "find flags using cohort X" is answered by a derived `flag_dependencies` in-memory index built from snapshots, not SQL.

---

### 2.5 Behavior policies (§8.6)

```sql
CREATE TABLE policies (                       -- pol_ (environment level, like experiments)
  id uuid PRIMARY KEY, project_id uuid NOT NULL REFERENCES projects(id), env_id uuid NOT NULL REFERENCES environments(id),
  key text NOT NULL, name text NOT NULL, definition jsonb NOT NULL,   -- §8.6.1
  salt text NOT NULL,                         -- explore/holdout bucketing, fixed at create
  status text NOT NULL CHECK (status IN ('draft','learning','active','paused','halted')),
  experiment_id uuid REFERENCES experiments(id),   -- auto-created policy vs explore vs holdout experiment (§8.6.5)
  current_model integer, halt_reason jsonb,
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6),
  UNIQUE (env_id, key));

CREATE TABLE policy_models (                  -- plm_
  id uuid PRIMARY KEY, policy_id uuid NOT NULL REFERENCES policies(id), version integer NOT NULL,
  space_model_version integer NOT NULL,
  delta_source text NOT NULL CHECK (delta_source IN ('randomized','observational')),
  biased boolean NOT NULL,                    -- true if any served delta came from observational data
  deltas jsonb NOT NULL,                      -- {flag: {variant: {n, source, delta:[D], se:[D], clusters:{c: {...}}}}}; > 1 MB → Ket.Storage ref
  scorers jsonb NOT NULL,                     -- [{assignment, beta:[D], c, cluster?}] (§8.6.2)
  diagnostics jsonb NOT NULL,                 -- srm, excluded units, overlap trimming, learning state per variant
  fitted_at timestamp(6) NOT NULL, UNIQUE (policy_id, version));
```

CH `ket.policy_assignments` (`-- ket:sql_exposed: true`, row policy, `-- ket:dsr` user-keyed):

```sql
CREATE TABLE IF NOT EXISTS ket.policy_assignments {on_cluster}
(
  env_id UUID, policy_id UUID, model_version UInt32, ts DateTime64(3, 'UTC'),
  user_id UUID, assignment Map(LowCardinality(String), LowCardinality(String)),
  margin Float32, sigma Float32, cluster UInt16, changed UInt8
)
ENGINE = {engine}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, policy_id, user_id, ts)
TTL toDateTime(ts) + INTERVAL 180 DAY;
```

As built (Milestone C, #152): CH migration `0152_policy_assignments`: `assignment` is `Map(String, String)` (no
LowCardinality: the SQL editor view casts nothing), added `since DateTime64(3, 'UTC')` (when the user's current
assignment began, for `min_dwell_days`), engine `MergeTree`; the table is in the SQL editor (`policy_assignments`
view, row policy, grant). `flag_exposures` gains `policy_model` (`SimpleAggregateFunction(max, UInt32)`, from
`$policy_model`). App DB migration `20261202152000_policy_assignment_state`: `policies.assigned_model`,
`assigned_at` (the last completed assignment run: its model and ClickHouse run time) and `assign_watermark` (the
newest vector version it scored).

## 3. KEX — the targeting expression language

### 3.1 Decision record

| Option | Pros | Cons | Verdict |
|---|---|---|---|
| Full CEL ([cel-spec](https://github.com/google/cel-spec)) in every SDK | Standard, conformance suite exists | Each SDK needs parser + checker; JS libs exist (`@marcbachmann/cel-js`, `cel-js` [npm](https://www.npmjs.com/package/@marcbachmann/cel-js)) but Swift/Kotlin/Python libs vary in completeness; CEL int64/uint64/double semantics differ from JS numbers; protobuf types irrelevant here | No |
| CEL in Elixir via [`celixir`](https://readme.hex.pm/celixir/0.3.0) | ~97 % cel-spec conformance, Apache-2.0 | 0.3.0, young; compiles each expression to a module with `Module.create/3` — thousands of flags × envs would grow the code table and need purging on every change | No (for runtime). Could be used as a test oracle for the shared subset. |
| JSONLogic | Already an IR, many libs | No normative semantics; libs disagree on truthiness/types; unreadable for humans and the agent | No |
| GrowthBook-style Mongo conditions ([spec](https://docs.growthbook.io/lib/build-your-own)) | Simple, proven | Verbose; no arithmetic/time math; owner wants "expression eval" | No |
| **CEL-syntax subset → server compile → KIR interpreted by SDKs** | Readable syntax that LLMs already write; heavy work (parse, type-check, constant-fold, cost limit) only on the server; SDK interpreter ~300 LOC; one golden vector suite | We own the semantics and the conformance suite | **Yes** (owner confirmed the KEX subset, OD-45; full CEL compatibility is not a public promise) |

KEX source is what members and the agent write and what the dashboard shows. KIR is what is stored next to it, shipped to server SDKs, and evaluated. Every valid KEX expression is also a valid CEL expression with the same meaning on the values we support (the subset rule); this keeps docs simple ("KEX is CEL minus X") and lets `celixir`/cel-go act as a differential oracle in tests.

### 3.2 Grammar (EBNF)

```ebnf
Expr      = Cond ;
Cond      = Or [ "?" Or ":" Cond ] ;
Or        = And { "||" And } ;
And       = Rel { "&&" Rel } ;
Rel       = Add [ RelOp Add ] ;                 (* non-associative: a < b < c is a parse error *)
RelOp     = "==" | "!=" | "<" | "<=" | ">" | ">=" | "in" ;
Add       = Mul { ( "+" | "-" ) Mul } ;
Mul       = Unary { ( "*" | "/" | "%" ) Unary } ;
Unary     = ( "!" | "-" ) Unary | Member ;
Member    = Primary { "." Ident [ "(" [ Args ] ")" ] | "[" Expr "]" } ;
Primary   = Ident [ "(" [ Args ] ")" ] | "(" Expr ")" | "[" [ Args ] "]" | Literal ;
Args      = Expr { "," Expr } ;
Literal   = Number | String | "true" | "false" | "null" ;
Number    = Digits [ "." Digits ] [ ( "e" | "E" ) [ "+" | "-" ] Digits ] ;   (* no hex, no u suffix *)
String    = '"' { Char | Escape } '"' | "'" { Char | Escape } "'" ;            (* \\ \" \' \n \t \uXXXX; no raw/bytes strings *)
Ident     = ( Letter | "_" ) { Letter | Digit | "_" } ;                          (* reserved: in, true, false, null, has *)
```

Not supported (vs CEL): map literals, message construction, bytes, uint, `?.` optionals, comprehension macros other than `exists`/`all` on lists, `type()`, durations/timestamps as distinct runtime types (they are numbers in epoch-ms, see below), string escapes beyond the list above.

Limits (compile errors when exceeded): source ≤ 4 KB; AST ≤ 500 nodes; nesting ≤ 32; list literal ≤ 1000 items (bigger lists become target sets uploaded separately); `exists`/`all` only over context lists, which SDKs cap at 100 elements at eval time.

### 3.3 Type system

| Type | Values | Notes |
|---|---|---|
| `null` | `null` | Missing attributes evaluate to `null`. |
| `bool` | `true`, `false` | No truthiness: `&&`, `||`, `!`, `?:` require `bool`. |
| `number` | IEEE-754 double | One numeric type (matches JS). Integers exact up to 2⁵³. `%` is defined only for integers. Division by zero → error. |
| `string` | UTF-8 | Comparison is by Unicode code point (not locale). `size()` counts code points. |
| `list<T>` | context lists, list literals | `in` membership, `exists`, `all`, `size()`. |
| `version` | produced by `semver(s)` | SemVer 2.0 precedence; comparison operators only. Invalid string → error. |
| `dyn` | unknown property type | Checked at runtime. |

Time: `now()` returns epoch-ms (number) at evaluation start (one value per evaluation, so all rules see the same time). `days(n)`, `hours(n)`, `minutes(n)` return ms. `time("2026-12-01T00:00:00Z")` is constant-folded at compile time to a number. This matches the script API's epoch-ms convention (01 §15).

Static typing: the compiler knows the types of built-in attributes (§3.5) and of user/event properties declared in the schema registry (`Ket.Events`). Unknown properties are `dyn`. A comparison whose static types can never match (`user.props.age == "x"` where `age` is declared number) is a compile error; with `dyn` it is a runtime check.

Runtime error semantics (normative, owner-confirmed OD-47, simpler than CEL's error absorption): any runtime type error (e.g., `null < 5`, `"a" + 1`, bad semver, `%` on non-integers) **aborts the evaluation of the current rule condition, and the rule does not match**. The evaluator records `eval_error` (counter per flag + rule; the reason detail on `explain`). It never throws to the caller. Equality is total: `==`/`!=` between different types is `false`/`true`, never an error, so `user.props.plan != "free"` is `true` for a user without `plan`. Use `has(user.props.plan)` to test presence.

Precedence and associativity are CEL's: `?:` < `||` < `&&` < relations < `+ -` < `* / %` < unary < member/index/call. `&&` and `||` short-circuit left to right. (CEL allows commutative error absorption; we evaluate left to right and stop at the first error, which yields "rule does not match" in both semantics for every expression where CEL would return a bool or an error. The differential test in §3.8 proves this on the subset.)

### 3.4 Functions and methods

| Function | Signature | Locality | Notes |
|---|---|---|---|
| `has(path)` | macro → bool | local | Presence test for `user.props.x`, `ctx.x`, etc. |
| `size(x)` / `x.size()` | string\|list → number | local | |
| `s.startsWith(p)`, `s.endsWith(p)`, `s.contains(p)` | string → bool | local | |
| `s.lower()`, `s.upper()` | string → string | local | ASCII + Unicode simple case mapping (no locale). |
| `s.matches(re)` | string, const string → bool | local | `re` must be a literal in the **portable regex subset**: literals, `.`, classes `[...]`, `\d \w \s` (ASCII), anchors `^ $`, groups `( )` `(?: )`, alternation, quantifiers `* + ? {m,n}` (greedy). No backrefs, lookaround, named groups, flags, Unicode classes. Validated at compile; behaves identically on RE2, ECMAScript, ICU, java.util.regex, Python `re`. |
| `semver(s)` | string → version | local | |
| `now()`, `days(n)`, `hours(n)`, `minutes(n)`, `time(lit)` | → number | local | |
| `list.exists(x, pred)`, `list.all(x, pred)` | macros | local | |
| `ip.inCidr(lit)` | string → bool | server | Request IP only exists server-side. |
| `inCohort("key")` | → bool | local if cohort is a KEX property cohort with only local vars; else server | Property cohorts are inlined at compile; behavioral cohorts look up membership. |
| `bucket(salt)` | → number 0..99999 | local | Exposes the hash for custom splits (`bucket("promo-x") < 5000`). Unit = flag's `bucket_by`. |
| `inLayer("key", start, end)` | → bool | local | Emitted by experiments, rarely written by hand. |

### 3.5 Variables (evaluation context)

| Root | Fields | Source in remote eval (Ket) | Source in SDK local eval | Locality |
|---|---|---|---|---|
| `user` | `appId`, `anonymousId`, `props.<k>` | request context, missing `props` filled from profile (request wins) | SDK context only | local |
| `user` | `id` (Ket `usr_`) | identity graph | — | server |
| `user` | `kv.<k>`, `flags`, `offers` | User Store (`UserKV`, shard) | — | server |
| `user` | `counts["<event>"]`, `firstSeen`, `lastSeen` | shard counters / profile | — | server |
| `user` | `profile.<k>` | stored profile properties | — | server |
| `group` | `<type>.id`, `<type>.props.<k>` | context + group profile | context | local (props from context) |
| `device` | `id`, `os`, `osVersion`, `type`, `model`, `locale`, `timezone` | context + UA/enrichment | context | local |
| `app` | `version`, `build` | context | context | local |
| `client` | `"web"`, `"ios"` … (slug) | key binding / context | SDK config | local |
| `geo` | `country`, `region`, `city`, `continent` | GeoIP of request IP (DB-IP Lite bundled, MaxMind optional, OD-35) | — | server |
| `request` | `ip`, `userAgent` | request | — | server |
| `ctx` | `<k>` custom attributes | request | caller | local |
| `env` | `"production"` … (env kind) | snapshot | rule payload | local |

The compiler computes `locality` per rule and per flag: a flag is `server` if any rule, target set over 50k ids, override, prerequisite, or the hook needs server data. The dashboard shows the badge "Evaluated by Ket" vs "Evaluated in your server" with the reason.

### 3.6 KIR (compiled IR) — wire format

JSON, designed to be interpreted with one `switch` per node. A node is `null | boolean | number | string | [op, ...args]`: literals (including strings) are bare JSON scalars, an array is always an operation whose element 0 is the opcode, and list literals use the `list` opcode, so there is no ambiguity.

| Opcode | Form | Meaning |
|---|---|---|
| `v` | `["v", "user.props.plan"]` | Variable path (dot path; bracket keys already resolved at compile into the path array form `["v", ["user","props","a.b"]]` when keys contain dots). |
| `has` | `["has", path]` | Presence. |
| `list` | `["list", a, b, ...]` | List literal. |
| `set` | `["set", "s3"]` | Reference to payload `sets.s3` (membership only). |
| `==` `!=` | `[op, a, b]` | Total equality (deep for lists). |
| `<` `<=` `>` `>=` | `[op, a, b]` | number×number or string×string; else error. |
| `v<` `v<=` `v>` `v>=` `v==` | `[op, a, b]` | SemVer comparisons (args are strings; parse at eval, memoized per string). Emitted when the checker sees `semver()` on either side. |
| `in` | `["in", a, listOrSet]` | Membership. |
| `and` `or` | `[op, a, b, ...]` | n-ary short-circuit. |
| `not` | `["not", a]` | |
| `?:` | `["?:", c, a, b]` | |
| `+` `-` `*` `/` `%` `neg` | arithmetic | `+` also concatenates strings (string+string only). |
| `fn` | `["fn", name, ...args]` | `size`, `startsWith`, `endsWith`, `contains`, `lower`, `upper`, `now`. |
| `re` | `["re", a, "x0"]` | Regex from payload `regex.x0`. |
| `exists` `all` | `[op, list, "x", body]` | Binds `x` in body (`["v","x"]` resolves to the bound element first). |
| `bucket` | `["bucket", salt]` | §4.1. |
| `layer` | `["layer", "lyrSalt", start, end]` | §8.6. |
| `seg` | `["seg", "c1"]` | Inlined property cohort from payload `segments.c1` (shared sub-expression). |
| `srv` | `["srv", kind, ref]` | Server-only lookup (`cohort`, `kv`, `geo`, …). Never present in payloads sent to SDKs (flag would be `server` locality). |

Example — KEX `user.props.plan == "free" && semver(app.version) >= semver("2.3.0") && !(geo.country in ["CN","RU"])` → KIR (server snapshot):

```json
["and",
  ["==", ["v","user.props.plan"], "free"],
  ["v>=", ["v","app.version"], "2.3.0"],
  ["not", ["in", ["srv","geo","country"], ["list","CN","RU"]]]]
```

Compile pipeline (`Ket.Flags.Expr`): tokenize + parse (NimbleParsec) → AST with source spans → resolve identifiers against §3.5 + schema registry → type-check → constant-fold (`time()`, `days()`, literal arithmetic) → cost check → emit KIR + locality + list of referenced cohorts/sets/regexes. Errors carry `{line, col, message, hint}` for the editor and the agent. The dashboard editor (coss `Input` inline, Monaco with a KEX Monarch grammar when expanded; 08 §2.4) calls `flags.validate_expression` on debounce (≤ 5 ms server time); a TS port of the parser for instant syntax highlighting MAY come later.

### 3.7 Evaluators

- **Elixir (`Ket.Flags.Eval.KIR`)**: KIR is converted at snapshot compile into tagged tuples (`{:and, [..]}`, `{:eq, a, b}`, `{:var, ["user","props","plan"]}`) and evaluated by a pattern-matching interpreter. No closures and no runtime modules: closures stored in ETS would be copied with their captured environment on every lookup; generated modules would need code purging. Errors use `throw({:kex_error, reason})` caught at the rule boundary. Target sets and lists > 32 items are stored as separate ETS keys `{:kex_set, env_id, set_id, value}` in table `:ket_flag_sets` and checked with `:ets.member/2` — the snapshot term never carries big lists, so per-request ETS copies stay small (§6.1).
- **SDKs**: a recursive interpreter over the JSON node (JS ~ 2.5 KB gz incl. murmur3 and semver). Sets become native hash sets at payload load; regexes compiled once at load. Variables are resolved by walking the context object; results memoized per evaluation for repeated paths.

### 3.8 Conformance

`packages/flag-vectors/` (new package, language-neutral JSON):
- `hash.json` — murmur3 and bucket vectors (§4.1).
- `kex.json` — ~1500 cases `{source, kir, context, expect: true|false|"error"}` generated from a hand-written seed list plus property-based expansion (StreamData) and checked by the Elixir evaluator; CI fails if any SDK disagrees.
- `flags.json` — full flag payloads + contexts + expected `{variant, value, reason, ruleId}`, covering every value type including `integer` (safe-range edges) and `enum` (typed getters with a default outside the members → `TYPE_MISMATCH`).
- Differential fuzzing (nightly): random KEX within the subset → Elixir evaluator vs `cel-go` (via a tiny Go harness in `bench/`) on contexts without `null` comparisons; any mismatch is a bug in one of them or a hole in the subset definition.

Decided: a runtime type error makes the rule not match (OD-47); evaluation continues with the next rule. KEX has no user-defined functions; reusable logic is a property cohort (`inCohort`).

Open questions — none.

Risks
- We own a language. Mitigation: it is a subset of a standard, the IR is tiny, and the vector suite is the spec. Scope creep (map literals, string formatting, optionals) is rejected unless an SDK interpreter stays ≤ 3 KB gz.
- Regex portability: the subset validator must be conservative; a regex that behaves differently across engines (e.g., `\w` and Unicode) would silently diverge. `\w` etc. are ASCII-only by definition and tested in vectors.

---

## 4. Bucketing, flag model, evaluation algorithm

### 4.1 Hash specification (normative)

```
unit   := UTF-8 string chosen by bucket_by (see 4.2); numbers are formatted as integers in base 10
          (non-integers are not valid units); empty string = missing
input  := "ket1." || salt || "." || purpose || "." || unit          (UTF-8 bytes, no NUL)
purpose:= "r" (rollout inclusion) | "v" (variant choice) | "l" (layer/holdout) | "b" (KEX bucket())
h      := MurmurHash3_x86_32(input, seed = 0)                       (unsigned 32-bit)
bucket := floor(h * 100000 / 2^32)                                  (integer 0..99999)
```

- Percentages are stored as integers in **0..100000** (1 = 0.001 %). "in rollout" ⇔ `bucket_r < rollout`.
- `h * 100000 < 2^49`, so JS doubles compute it exactly: `Math.floor(h * 100000 / 4294967296)`.
- Rollout and variant use **different purposes** so changing the rollout percentage never reshuffles which variant an included unit gets, and changing variant weights never changes who is included.
- Increasing a rollout only adds units (monotonic); decreasing only removes the highest buckets.
- The salt is per flag (`flags.salt`) so different flags are independent; `rule.salt` MAY override it for an independent rollout on one rule. Experiments use the flag salt; layers/holdouts use the layer salt.

Golden vectors (computed with a reference implementation; `mm3("hello") = 0x248bfa47` sanity check):

| input | h | bucket |
|---|---|---|
| `ket1.k7Qz2mPa.r.user-42` | `0xec6c4ab2` | 92352 |
| `ket1.k7Qz2mPa.v.user-42` | `0xe204a3d6` | 88288 |
| `ket1.k7Qz2mPa.r.user-43` | `0x362ca13c` | 21161 |
| `ket1.k7Qz2mPa.r.anon_9f8e7d` | `0x3d2ed744` | 23899 |
| `ket1.Lx01Ab9Z.l.user-42` | `0x73539f91` | 45049 |
| `ket1.k7Qz2mPa.r.café` (bytes end `…63 61 66 c3 a9`) | `0xfffe2b23` | 99997 |

Variant choice: a split is a list of `[variant_key, weight]` with integer weights summing to 100000. Ranges are cumulative in list order: variant i owns `[Σw<i, Σw≤i)`. Pick the variant whose range contains `bucket_v`. (Integer arithmetic only — avoids the float rounding issue GrowthBook documents for `coverage × weight`.)

### 4.2 Bucketing unit (`bucket_by`)

| Value | Unit | Stable across login? | Locality |
|---|---|---|---|
| `user` (default, OD-46) | `user.appId` if set, else `user.anonymousId` | No — may change at identify | local |
| `anonymous` | `user.anonymousId` | Yes per device; ignores login | local |
| `usr` | Ket `usr_` id (identity-merged) | Yes across devices after merge | server |
| `attr:<path>` | any context path, e.g. `attr:group.company.id` (B2B), `attr:device.id` | depends | local if path is local |

The default is `user` (OD-46). Because it can change at identify, the dashboard shows a hint on a flag with a rollout or split when its exposures show the same anonymous id under two variants across an identify.

Missing unit when a rollout or split is needed → the rule is treated as "not in rollout" and evaluation falls through (reason detail `missing_unit`). Experiments additionally support **sticky assignment**: first assignment is written to the User Store `$exp.<exp_key>` = variant and wins over hashing afterwards (server locality; SDK local eval of a sticky experiment requires the caller to pass `stickyAssignments` from its own store, same pattern as GrowthBook's sticky bucketing service).

### 4.3 Flag payload (what server SDKs download; `/f/v1/rules`)

```json
{
  "v": 1,
  "env": "env_01jdc...",
  "version": 18342,                         // environments.config_version
  "generatedAt": 1795132800000,
  "flags": [
    {
      "key": "new-checkout",
      "id": "flg_01jd...",
      "fv": 12,                             // flag_env_states.version
      "type": "boolean",
      "salt": "k7Qz2mPa",
      "enabled": true,
      "variants": [["off", false], ["on", true]],
      "off": "off",
      "prereq": [["payments-v2", ["on"]]],
      "targets": [["on", ["set", "s0"]]],
      "rules": [
        { "id": "r1", "if": ["==", ["v","user.props.plan"], "pro"], "serve": "on" },
        { "id": "r2", "if": true, "rollout": 25000, "split": [["on", 100000]] }
      ],
      "default": { "serve": "off" },
      "bucketBy": "user",
      "track": true,
      "locality": "local",
      "exp": null                           // or {"id":"exp_..","rule":"r2"} → exposures carry experiment_id
    },
    { "key": "vip-offer", "locality": "server", "type": "json", "fv": 3 }  // stub: SDK must ask Ket
  ],
  "sets":     { "s0": ["user-1", "user-2"] },
  "regex":    { "x0": "^.*@acme\\.com$" },
  "segments": { "c1": ["and", ["==", ["v","user.props.plan"], "pro"], [">", ["v","user.props.seats"], 10]] }
}
```

Integer flags carry `"type": "integer"`; enum flags carry `"type": "enum", "enum": ["small", "medium", "large"]` so SDKs can validate a caller's default and codegen can emit a union type.

Flags with a `policy` rule are `server` locality (stub in the payload). Branch flags (R-15) are never in client payloads; server payloads carry them as `"type": "branch"` stubs with `server` locality.

Size budget: ≤ 256 KB gzip per env (P7). Over budget → compile warning in the dashboard; sets > 50k items force `server` locality for that flag.

### 4.4 Evaluation algorithm (normative; identical in Elixir and SDKs)

```
evaluate(flag, ctx, memo):
  1  if flag missing                       → (caller default, ERROR:flag_not_found)
  2  if flag.locality == server and evaluator is SDK-local → delegate to remote (§6.3)
  3  if !flag.enabled                      → (off, DISABLED)
  4  for (pkey, allowed) in flag.prereq:     (depth ≤ 5, DAG checked at compile)
        r = evaluate(flags[pkey], ctx, memo) (memoized per evaluation)
        if r.variant ∉ allowed             → (off, PREREQUISITE_FAILED)
  5  [server] if allow_user_overrides and override = user.kv["$flags." + key] and not expired
        → (override.variant, OVERRIDE)
  6  for (variant, set) in flag.targets: if unit ∈ set → (variant, TARGET)
  7  for rule in flag.rules (in order):
        ok = eval_kir(rule.if, ctx)          (runtime error → ok = false, count eval_error)
        if !ok: continue
        if rule.serve:                     → (rule.serve, TARGETING_MATCH, rule.id)
        u = unit(flag.bucketBy, ctx); if u missing: continue
        if bucket(rule.salt||flag.salt, "r", u) >= rule.rollout: continue
        v = pick(rule.split, bucket(flag.salt, "v", u)) → (v, SPLIT, rule.id)
 7p   [server] a rule with `policy` (§8.6.4) instead of serve/rollout, after its `if` matched:
        u = unit(flag.bucketBy, ctx); if u missing: continue
        if policy.status ∉ {learning, active} or eval_kir(policy.exclude, ctx)
                                                             → (rule.policy.fallback, POLICY, rule.id, detail POLICY_OFF)
        b = bucket(policy.salt, "x", u)
        if b < policy.holdout_bp × 10                       → (rule.policy.fallback, POLICY, rule.id, detail POLICY_HOLDOUT)
        if b < (policy.holdout_bp + policy.explore_bp) × 10 → (pick_uniform(policy variants of this flag,
                                                                bucket(policy.salt, "v:" + flag.key, u)), SPLIT, rule.id + "#explore")
        a = user.kv["$policy." + policy.key]                 (already in the eval profile, no extra round trip)
        if a and policy.status == active and age(a.m) ≤ max_model_age and a.a[flag.key] is a variant
                                                             → (a.a[flag.key], POLICY, rule.id)
        else                                                 → (rule.policy.fallback, POLICY, rule.id, detail POLICY_LEARNING)
  8  same as 7 for flag.default (condition always true; if not in rollout → (off, DEFAULT))
  9  [server] if hook_enabled: run hook flags.evaluate:<key> (sync, awaited, R-5) with deadline (default 20 ms for flags);
        returned variant key (valid) replaces result, reason HOOK; timeout/error → keep step-8 result.
        A flags.evaluate:<key>.background registration (R-5) only observes the result; its return value is ignored.
 10  exposure: if flag.track and caller is not "peek" → record (dedupe §7)
```

R-43 (24 §16) inserts step **5a** between 5 and 6: a flag linked to an early access feature in `alpha`, `beta` or `ga` serves the feature's opt-in variant to users enrolled in it (User Store `$early.<key>`, or the opt-in sets in the rules payload for local evaluation), reason `EARLY_ACCESS`; opt-outs serve off during alpha and beta. Plan 24 wins where it differs.

Result type everywhere: `{key, value, variant, reason, ruleId?, flagVersion, errorCode?}`. Reasons map to OpenFeature's (`TARGETING_MATCH`, `SPLIT`, `DEFAULT`, `DISABLED`, `ERROR`, plus `STATIC`/`CACHED` on client SDKs) with Ket-specific detail in `reasonDetail` (`PREREQUISITE_FAILED`, `OVERRIDE`, `TARGET`, `HOOK`, `POLICY`, `POLICY_HOLDOUT`, `POLICY_LEARNING`, `POLICY_OFF`). `POLICY` maps to OpenFeature `TARGETING_MATCH`.

As built (Milestone C, #72, `Ket.Scripts.FlagHook`): step 9 runs inside the evaluator's per-evaluation memo (a prerequisite sees its hooked result) for a `hook_enabled` flag whose result the rules served (`TARGETING_MATCH`, `SPLIT`, `DEFAULT`); decided: not after `DISABLED`, `PREREQUISITE_FAILED`, a per-user `OVERRIDE` (explicit operator intent wins), an archived flag's `STATIC`, `UNVERIFIED` or `ERROR`. A returned variant other than the served one is served as `TARGETING_MATCH` / `reasonDetail: HOOK`, without rule or experiment (a script's choice is not randomized); the same variant keeps the result, experiment included. Budget: 20 ms per handler (`hook({timeoutMs})` up to 50 ms), and all hooks of one request share 50 ms; past it the remaining flags keep their rules' result. Decisions (a variant or "keep", never a failure) are cached 60 s per node by (env, flag, fv, handler registry version, unit, rules' variant). `.background` fires with the final result on every evaluation that ran step 9 (not from `flags.explain`). Every server evaluation path runs it: `/f/v1/evaluate`, OFREP, the client stream, the `flags.evaluate` Op (`hooks: false` skips) and bridge op (not from inside a `flags.evaluate` hook), `flags.explain` (trace step `hook`: `match` / `keep` / `skip`; uncached). Telemetry `[:ket, :flags, :hook]` (`outcome`: `hook`, `keep`, `cached`, `failed`, `budget`). Harness: `server/bench/flags/hook_latency.exs`.

As built (Milestone C, #152), step 7p: the result reason is `TARGETING_MATCH` with detail `POLICY`, `POLICY_HOLDOUT`,
`POLICY_LEARNING` or `POLICY_OFF` (as `OVERRIDE` is), the explore arm `SPLIT` with no detail; every 7p result carries
`policy_model` (`policyModel` on the wire, `$policy_model` on exposures): `a.m` for a served assignment, else the
policy's assignment model. The payload rule is `{id, if, policy: {id, key, fallback, salt, status, holdoutBp,
exploreBp, variants (this flag's candidate variants), exclude (KIR), model, modelAt, maxAgeMs}}` (`Ket.Flags.Store`
reads the policy schemaless; a deleted policy is `status: "missing"`); "age(a.m)" is the age of the model the last
completed assignment run used (`modelAt` = its `fitted_at`): every run re-confirms unchanged users, so their entries
need no rewrite. An exclude that fails to compile or evaluate excludes (fallback); a policy without variants for the
flag serves the fallback. `flags.explain` traces the rule with `policy`, `arm`, `bucket`, `detail`. SDK evaluators
need no 7p: a flag with a `policy` rule is always a `server` stub in their payload (`NEEDS_REMOTE`);
`packages/flag-vectors` `serverCases` cover 7p for the server.

Kill switch fast path: `flags.toggle` (Op) writes only `enabled`, skips recompilation (the snapshot keeps the compiled rules and flips one field) so it propagates on the fast path (target p99 ≤ 500 ms to all nodes, §15 F4).

Open questions — none (default `bucket_by` = `user`, OD-46; type error → rule does not match, OD-47).

Risks
- Murmur3 implementations differ in tail handling bugs in some ecosystems; every SDK must pass `hash.json` including non-multiple-of-4 lengths and non-ASCII units.

---

## 5. Rollouts: incremental, scheduled, guarded

### 5.1 Plans (v1: steps, linear plans and guards)

```json
// flag_rollout_plans.plan
{ "mode": "steps",
  "steps": [ {"at": "2026-12-01T09:00:00Z", "rollout": 1000},
             {"after_ms": 86400000, "rollout": 10000},
             {"after_ms": 86400000, "rollout": 50000},
             {"after_ms": 86400000, "rollout": 100000} ],
  "business_hours": {"tz": "Europe/Rome", "days": [1,2,3,4,5], "from": "09:00", "to": "17:00"} }   // optional: only advance inside
{ "mode": "linear", "from": 1000, "to": 100000, "step": 10000, "every_ms": 86400000, "start_at": "..." }  // "+10%/day"
```

Execution: `Ket.Flags.Jobs.RolloutTick` runs every minute (static Oban cron); it selects `flag_rollout_plans WHERE status='active' AND next_at <= now()` (keyset, ≤ 500 per tick), and for each plan runs its guards, then applies the next step through the normal `flags.update` code path as actor `%Ket.Actor{kind: :system, on_behalf_of: <plan creator>}` (audited, revisioned, config_version bump). Idempotency: Oban `unique: [keys: [:plan_id, :step]]`; the update is conditional on `current_step` (compare-and-set in the UPDATE's WHERE).

A manual edit of the rule's rollout pauses the plan (`status='paused'`, reason `manual_override`) — the plan never silently fights a human.

As built (Milestone C, #65): `Ket.Flags.Rollouts` + `Ket.Flags.Jobs.RolloutTick`. A step is due at its `at`, or `after_ms` after the previous step was applied (the first: after the plan was set; neither = at once); `linear` expands to `from, from + step, …, to` (at most 1000 steps, `every_ms` ≥ 60 s), the first at `start_at` or at once. `business_hours` windows are `[from, to)` local time on ISO weekdays, DST gaps resolved forward. A plan may carry `split` for its rule; without it the rule keeps its split and a `serve` rule (or a `{"variant"}` default) becomes `[[variant, 100000]]`. Setting a plan replaces any plan of that rule and applies a first step that is already due; a later first step is checked by a rolled-back write. The tick applies one step per plan per tick inline (no per-plan Oban job): the compare-and-set on `current_step` is the idempotency, and a step that fails pauses the plan (`halt_reason.reason = error`). Steps write through `Ket.Flags.Store.update/5` as actor `system` with `on_behalf_of` = the creator and audit `flags.rollout_step`. Besides `manual_override` (any write by someone else that changes the rule's rollout or split), removing the rule pauses the plan (`rule_missing`) and so does the kill switch (`kill_switch`). Ops: `flags.set_rollout_plan` (with `dry_run`), `flags.get_rollout_plan`, `flags.list_rollout_plans`, `flags.pause_rollout`, `flags.resume_rollout`, `flags.cancel_rollout`, `flags.advance_rollout` (apply the next step now), addressed by flag key + rule id (`$default`); scripts reach them as `flags.flag(k).rollout(ruleId)` and `flags.rolloutPlans()`. `guards` are validated and stored; their evaluation is #70.

### 5.2 Guards and auto-halt

Build order (OD-54): the experiments stats module (`Ket.Experiments.Stats`, §8.4) is built first; guards are a thin layer on top of its sequential engine, not a separate statistics implementation.

```json
// flag_rollout_plans.guards
[ {"metric": "$crash_rate",       "max_relative_increase": 0.10, "max_absolute": 0.02, "min_units": 500, "action": "rollback"},
  {"metric": "met_01jd...",       "max_relative_decrease": 0.05, "action": "pause"},
  {"metric": "$ai_error_rate",    "max_relative_increase": 0.20, "action": "pause"} ]
```

Built-in guard metrics: `$crash_rate` (units with ≥ 1 `$crash` after first exposure ÷ exposed units), `$error_event_rate` (custom event name parameter), `$ai_error_rate` (`$ai_request` with error status ÷ requests), `$ai_latency_p95` (later), `$satisfaction` (mean satisfaction estimate, AI plan). Any metric from the metric library may be used.

Comparison: treatment = units in the rollout (bucket < rollout) and exposed; control = units that matched the rule's condition but were **not** in the rollout (exposures with `reason=DEFAULT` after this rule, rule id recorded as `$fallthrough:<rule>`). This is a valid randomized comparison because inclusion is hash-randomized. Test: the experiments sequential engine (§8.3) on relative difference with α = 0.05 one-sided; halt when the confidence sequence's lower bound of the regression exceeds the threshold **or** the absolute cap is exceeded with ≥ `min_units`. Checks run every 5 minutes per active plan (`Ket.CH.Batch` pool, one query per plan, ≤ 2 s).

Halt actions: `pause` (stop advancing), `rollback` (set rule rollout to 0 → everyone gets the fall-through), plus always: alert via `Ket.Alerts` (owner + flag owner), audit entry by `:system`, banner on the flag page with the evidence (metric values, CS bounds, query link). Resume is manual.

As built (Milestone C, #70): `Ket.Experiments.Guards` (in `Ket.Experiments`, which already depends on `Ket.Flags`; `Ket.Flags.Rollouts` exposes `guarded_due/2`, `record_guards/3`, `halt/4`). Marking the control group: while a plan with guards is `active`, its rule (or `$default`) is listed in the payload row's `guard`, the flag is served with `server` locality (SDK payloads carry a stub, so every evaluation goes through Ket's evaluator and no SDK needed a change) and the server-form rule carries `"guard": true`; `Ket.Flags.Eval` then gives a DEFAULT result after that rule's rollout miss the rule id `$fallthrough:<rule>` (`$fallthrough:$default` for the default), which SDKs report as `$rule_id` in exposures. The window opens when the plan is set (`flag_rollout_plans.started_at`); units exposed in both arms (the rollout grew past them) are left out. Per guard `Ket.Experiments.SQL` computes the two arms' sufficient statistics (built-ins: `$crash_rate` from `crash_occurrences`, `$ai_error_rate` = errored (`status` `error` or `upstream_aborted`) over all `ai_requests` per unit as a ratio, `$error_event_rate` = conversion on the guard's `event`; library metrics by `met_` id or key, quantile metrics refused) and `Ket.Experiments.Stats.harm/4` runs the sequential test: `max_relative_increase` t breaches when the confidence sequence's lower bound of the relative difference is above t, `max_relative_decrease` t when its upper bound is below -t, `max_absolute` a when the treatment's rate is above a with at least `min_units` (default 100) treatment units. `$ai_latency_p95` and `$satisfaction` are not built (no latency quantile guard and no satisfaction store yet); guard metrics are validated at set. Checks: `Ket.Experiments.Jobs.Guards` every 5 minutes (queue `default`) for plans not checked in the last 4 minutes; every check stores its evidence on the plan (`guards_checked_at`, `guard_results`, shown by `flags.get_rollout_plan`); Op `flags.check_rollout_guards` runs one now (`dry_run`: report only; its ClickHouse queries run before the write transaction). A breach halts the plan: `rollback` when any breached guard says so, else `pause`; status `halted`, `halt_reason` `{reason: guard, action, guards: [evidence]}`, audit `flags.rollout_halted` (actor `system` on behalf of the plan's creator), webhook `flag.rollout_halted` (the alert; `Ket.Alerts` does not exist yet, webhooks stand in). Resume (`flags.resume_rollout`) continues with the next step.

### 5.3 Scheduled changes

`flag_scheduled_changes` rows applied by the same per-minute job; the patch is validated at creation and **re-validated** at apply time (a flag/cohort may have changed); failure → `status='failed'` + alert. Conflicts (two changes same minute) apply in `inserted_at` order.

As built (Milestone C, #70): `Ket.Flags.Schedules`, run by `Ket.Flags.Jobs.RolloutTick` after the rollout steps. `patch` takes the `flags.update` state fields plus `enabled`, written in one new state version through `Ket.Flags.Store.patch/4` as actor `system` on behalf of the creator (audit `flags.scheduled_change_applied`, `applied_version` recorded); `run_at` must be in the future and at most a year ahead; validation at create (and at `flags.update_scheduled_change`) is a rolled-back write. The tick applies everything pending and overdue (at most 500 per tick), so a change whose minute passed while no node ran applies on the first tick after the restart; `pending` to `applied` is a compare-and-set inside the applying transaction, so overlapping ticks apply a change once. A change that no longer applies is `failed` with the error, audited `flags.scheduled_change_failed` and announced by the `flag.scheduled_change_failed` webhook (the alert). Added columns: `comment`, `applied_version`, `cancelled_by`. Ops: `flags.schedule_change` (`dry_run`), `flags.update_scheduled_change`, `flags.cancel_scheduled_change`, `flags.get_scheduled_change`, `flags.list_scheduled_changes`; scripts: `flags.flag(k).schedule(patch, {at})`, `flags.flag(k).scheduledChanges()`, `flags.scheduledChanges()`, `flags.scheduledChange(id)`.

Approvals on protected envs (as built, Milestone C, #70): generic, in `Ket.Ops.Approvals` (table `approval_requests`, `apr_`). An Op declared `approval: true` is gated where its environment's `settings.require_approval` (Op `environments.protection_update`) lists its permission: `flags.update`, `flags.toggle` (turning a flag **off** never waits: the kill switch), `flags.copy_state`, `flags.restore_revision`, `flags.upload_targets` (the committing call), `flags.set_rollout_plan`, `flags.resume_rollout`, `flags.advance_rollout`, `flags.schedule_change`, `flags.update_scheduled_change`. A gated call by anyone but `system` (rollout steps and scheduled changes were gated when they were set) is stored (op, the caller's params, the flag state version as `base`) and answered `approval_required` (409, the request in `details.approval_request`); agents and MCP get the request instead of `confirmation_required`; an identical pending request of the same caller is reused; webhook `approval.requested`. `approval_requests.approve` (a member in a dashboard session, not the requester, with the request's permission; REST only) runs the stored call as the approver on behalf of the requester (the Op's audit entry carries `approval_request`): `applied` with the output, or `failed` (no longer valid, or the flag's state version moved since the request, unless `force`). `approval_requests.reject` (the requester withdraws). Requests expire after 14 days; webhook `approval.decided`. `approval_requests.list` / `.get` need `projects:read`. Pause, cancel and the kill switch turning a flag off are never gated. `journeys.publish` joins when journeys exist; project-level flag Ops (`flags.update_definition`, `flags.archive`) are not gated.

Decided: guard checks run only for plans that have guards configured; a plan without guards costs no CH queries. The stats module is always present (OD-54), so guards never depend on experiments being enabled.

Open questions — none.

Risks
- Guards on rare events (crashes on low-traffic apps) will rarely reach significance; the absolute cap is the practical safety net. Docs must say so.

---

## 6. Delivery: evaluation endpoints, snapshots, streaming, SSR

### 6.1 Server-side snapshot (`Ket.Flags.Snapshot`, implements `Ket.Cache.Snapshot`)

- `load(env_id)` reads `flags` + `flag_env_states` + referenced cohorts (property definitions) + target sets for the env, compiles KIR → tuples, and writes:
  - `:ket_cfg` key `{:flags, env_id}` → `{version, %{index: %{key => slot}, client_keys: [...], payload_etag}}` (small),
  - `:ket_flags` key `{env_id, flag_key}` → compiled flag tuple (one ETS row per flag, so evaluating one flag copies one flag),
  - `:ket_flag_sets` rows for sets,
  - pre-rendered, gzipped rule payload `{:flags_payload, env_id}` → `{version, etag, gz_binary}` (refc binary shared, never copied — served with `send_resp` directly).
- Reload on `cfg:<env_id>` with kind `:flags` (debounced 10 ms per 01 §5.5). Toggle-only changes patch one row (no recompile).
- Memory: ~1.5 KB per flag compiled + sets at ~40 B/item → 1000 flags ≈ 1.5 MB/env. A self-hosted install (R-1) has tens of envs, so every env's snapshot stays resident (50 envs × 1000 flags ≈ 75 MB plus sets); there is no per-env eviction.

- Built: `:ket_flags_snapshot` (one row per env: version, per-key `{client_visible, server}` index, the SDK payload) plus `:ket_flags` (one `ordered_set` row per flag); a single-flag evaluation reads that flag and its prerequisites only. A toggle is patched in place when its config version directly follows the row's (`{:flag_toggled, ...}` broadcast before `:cfg_changed`). Anti-entropy: every 30 s each loaded env's `config_version` is compared with the database and a stale env is reloaded, so a node that missed a broadcast converges.

### 6.2 Endpoints (edge listener, `KetWeb.Edge`)

| Method & path | Auth | Purpose | Response |
|---|---|---|---|
| `POST /f/v1/evaluate` | pk (+ `ket-user-token`) or sk | Evaluate all (or `keys[]`) flags for a context. pk: only `client_visible` flags; sk: all. Also returns eligible in-app messages and active offers when asked (`include: ["messages","offers"]`). **Identity rule (01 §4.7)**: with pk and no valid user token for `context.user.appId`, server-locality flags and flags with per-user overrides return the env default with reason `UNVERIFIED`, `offers`/`messages` return `[]`, and no experiment exposure is recorded, so another user's state can neither be enumerated nor polluted. | `{version, flags: {key: {value, variant, reason, ruleId, fv}}, messages?, offers?}` |
| `GET /f/v1/rules` | sk | Rule payload for local eval (§4.3). `If-None-Match` → 304. | gzip JSON |
| `GET /f/v1/stream` | sk | Server-SDK SSE (§6.4). | `text/event-stream` |
| `POST /f/v1/stream` | pk or sk | Client-SDK SSE with context in body (§6.4). | `text/event-stream` |
| `POST /f/v1/exposures` | pk or sk | Explicit exposure batch (SDKs normally use `/i/v1/batch`). | `{accepted}` |
| `POST /ofrep/v1/evaluate/flags/{key}`, `POST /ofrep/v1/evaluate/flags` | sk or pk | OpenFeature Remote Evaluation Protocol ([spec repo](https://github.com/open-feature/protocol)) **[verify bulk path and current spec version — OFREP is still marked work-in-progress]** | OFREP shapes |

These `/f/v1` routes are the hot evaluation path only. Managing flags, experiments, overrides, offers and campaigns goes through the generated `/api/v1` Ops (§16) with the same secret key (R-3).

Request context (JSON, camelCase keys inside `context` because they are SDK data, snake_case envelope):

```json
{ "context": { "user": {"appId":"u_42","anonymousId":"a_9f","props":{"plan":"free"}},
               "device": {"os":"iOS","osVersion":"18.2"}, "app": {"version":"2.4.1"}, "ctx": {"cart_value": 42} },
  "keys": ["new-checkout"], "include": ["offers"], "exposures": "auto" }
```

Remote eval path (P6): auth (ETS) → user-token verify (≈ 2 µs, 01 §4.7) → snapshot → profile fill only if any requested flag is `server` locality or `props` are referenced but missing (`Ket.Users` shard call with 5 ms deadline, fallback to request props) → evaluate → encode (`Jason` with pre-encoded variant values cached per flag) → append exposures to WAL (async handoff, not on the response path).

Built additions: `/f/v1/evaluate`, `/f/v1/rules` and OFREP take tokens from their own rate buckets (pk 10,000/s per key, 200/s per IP; sk 20,000/s), separate from event ingest. OFREP also accepts the key in `X-API-Key`. `POST /f/v1/overrides` (sk) is the server SDK's `setUserOverride` (§19): `{user: {appId}, key, variant | null, ttlMs?}`, run as the `flags.set_user_override` / `flags.clear_user_override` Ops. `exposures: "auto"` records exposures for the flags named in `keys` (a caller naming flags reads them) and none without `keys`.

### 6.3 SDK local evaluation (server SDKs)

- On init: `GET /f/v1/rules` then open `GET /f/v1/stream?since=<version>`. Until the first payload: `ready()` pending; evaluations return caller defaults with reason `ERROR:not_ready` (configurable `initTimeoutMs`, default 2 s).
- `server`-locality flags: the SDK calls `POST /f/v1/evaluate` with `keys` = the server flags needed, batched per context, cached per (context hash) for `serverFlagTtlMs` (default 30 s) and invalidated on stream patches touching those keys. The call has a 50 ms timeout; on timeout → caller default + reason `ERROR:remote_timeout`.
- As built (Milestone B): after a failed `/f/v1/evaluate` the server SDK sends no new one for any context for 1 s, 2 s, 4 s … (cap 60 s, jitter 0.5–1×); reads meanwhile serve the default (`evaluateAsync`: `REMOTE_ERROR`). An evaluate result carries `track: false` when the served flag has exposure tracking off (absent otherwise, and on `ERROR` / `UNVERIFIED`), and the SDKs log no `$flag_exposure` for it.
- Exposures: SDK enqueues to its event queue (non-blocking, O(1)); dedupe LRU of 50k `(unit, flag, variant)` with 1 h TTL.
- Eval counts: per-minute `(flag, variant) → count` map flushed as one `$flag_eval_summary` internal event (ingest routes it to `flag_eval_counts`).
- Offline/air-gapped: SDK accepts `rulesPath` (file) and works without a stream (`ket flags export` CLI writes it).

### 6.4 Streaming protocol (SSE)

Server SDK stream (`GET /f/v1/stream`, `Authorization: Bearer ket_sk_…`, optional `Last-Event-ID: <version>`):

```
retry: 2000

id: 18342
event: put
data: {"v":1,"version":18342,"flags":[...],"sets":{...},"regex":{...},"segments":{...}}

id: 18343
event: patch
data: {"version":18343,"base":18342,"upsert":[{flag...}],"delete":["old-flag"],"sets":{"s4":[...]},"setsDelete":["s0"]}

event: ping
data: {"t":1795132925000}
```

- If `Last-Event-ID` ≥ the oldest patch kept in the node's patch ring (last 100 versions per env, in ETS), the node replays patches; else sends `put`.
- If the SDK sees `base` ≠ its version → it drops the stream and refetches `/f/v1/rules`.
- `ping` every 25 s (keeps proxies from closing idle connections); SDK reconnects with jittered backoff (0.5 s → 30 s) after 60 s without data.

Client SDK stream (`POST /f/v1/stream`, pk; browsers use `fetch()` with a streaming body reader, since `EventSource` cannot POST):

```
event: values
data: {"version":18342,"flags":{"new-checkout":{"value":true,"variant":"on","reason":"SPLIT","fv":12}}}

event: changed
data: {"version":18343,"flags":{"new-checkout":{"value":false,"variant":"off","reason":"DISABLED","fv":13}}}

event: message          (in-app message push, §11.6)
data: {"id":"iam_...","kind":"modal","spec":{...}}
```

Server side: each stream is one process (Bandit chunked response). Per node, one `Ket.Flags.StreamHub` per env with listeners: it subscribes to `cfg:<env_id>` once and keeps listener pids in an ETS bag `{env_id, pid}`. On a flag change it messages listeners in batches of 500 with 5 ms gaps (spreads CPU; 20k listeners → 200 ms). Each client-stream process holds its context (≤ 4 KB) and last sent values, re-evaluates only the changed flags (µs each), and writes `changed` only if a value changed. Server-SDK streams just write the pre-encoded patch binary (shared refc binary, no per-connection encoding).

Identity change on a client (`identify`, `setContext`): the SDK closes and reopens the stream with the new context (one round trip; values arrive in the `values` event).

Fallback: if streaming fails 3 times, SDKs poll (`/f/v1/rules` with ETag for server SDKs every 30 s; `/f/v1/evaluate` for client SDKs every 60 s and on app foreground).

### 6.5 SSR / edge bootstrap

```ts nocheck SDK usage fragment (createKet, html, readJson undeclared)
// server (Node/Bun/Deno or edge worker)
const boot = await ket.flags.bootstrap({ user: { appId: "u_42" } });   // local eval; server flags fetched in one call
html += `<script id="__ket" type="application/json">${safeJson(boot)}</script>`;

// browser
const ket = createKet({ host: "https://ket.example.internal", key: "ket_pk_…", bootstrap: readJson("#__ket") });  // host is required (OD-75)
ket.flags.isEnabled("new-checkout");   // synchronous, from bootstrap, no flicker; reason "STATIC" until stream "values" arrives
```

`boot = {version, contextHash, flags: {key: {value, variant, reason, fv}}}`. Exposures for bootstrapped values are logged once by the **browser** on first read (source `bootstrap`), not by the server, so SSR pages that are never viewed do not create exposures. If the browser's context hash differs (e.g., the cookie's anonymous id) the client re-evaluates.

Edge runtimes (`@ket/js/edge`): local eval in an isolate with the rules payload cached in memory with stale-while-revalidate 30 s (no streams in short-lived isolates). Optional rules webhook: on every version change Ket POSTs the gzipped payload to a customer URL (signed, HMAC-SHA256 header `ket-signature`), so they can push it into their edge KV.

Decided: there is no separate relay (LaunchDarkly Relay Proxy equivalent). For app servers that cannot reach the main install, a Ket node with `KET_ROLES=edge` placed near them *is* the relay; air-gapped servers use `rulesPath` (§6.3).

Rules webhook, as built (Milestone C, #72, `Ket.Flags.RulesWebhook`): the outbound webhook event `flags.rules_changed` (`Ket.Webhooks`, so Standard Webhooks `webhook-signature` signing, retries and the delivery log instead of a separate `ket-signature`), object `{env_id, version, etag, payload, payload_omitted}` with the SDK payload as JSON (not gzip: the envelope is JSON); a flag change queues it only when an endpoint subscribes, coalesced per env for 1 s; above 256 KiB `payload` is null and the receiver fetches `/f/v1/rules`. `@ket/js/edge` `handleRulesWebhook(request, {secret, key, cache})` verifies it and writes the edge client's `flags.cache` entry (`rulesCacheKey(key)`), never replacing newer rules.

Edge, as built **[added]**: `@ket/js/edge` defaults to `flags.stream: false`; the first read after `swrMs` (30 s) refetches the rules in the background with `If-None-Match`, through the request's `waitUntil`. An optional shared cache (`flags.cache`, Workers KV shape `get` / `put(key, value, {expirationTtl})`) holds `{at, etag, payload}` under `ket:flags:rules:<hash>`: read at init and before each refetch (a copy fresher than `swrMs` replaces the request), written on every change. The edge build fetches nothing, sets no timer and draws no random value at construction (Workers forbid them in global scope, where `init()` usually runs): the rules load on first use (`ready()`, a read, `bootstrap`). Server clients expose `flags.onChange(keys => …)` (changed keys after each update; all keys for the first rules or a sets/segments/regex change) and `flags.info(key)` (type, enum, locality) for the OpenFeature provider.

Open questions — none.

Risks
- Many long-lived client streams per node (mobile apps in foreground) — budget F7 caps it; overload sheds by refusing new streams with `503` + `retry: 60000` (SDK falls back to polling).
- Corporate proxies that buffer `text/event-stream`: mitigated by 2 KB padding comment on connect and the polling fallback.

---

## 7. Exposure logging, lifecycle, stale flags

### 7.1 Exposures

Event `$flag_exposure`, properties: `$flag` (key), `$flag_id`, `$variant`, `$reason`, `$rule_id`, `$flag_version`, `$experiment_id?`, `$unit`, `$eval_source`. Ingest routes it to `ket.flag_exposures` (not `events`) — 1 row per exposure. Deduplication: SDK (1 h per unit/flag/variant); server remote eval dedupes per (unit, flag, variant) per node with an ETS LRU (1 M entries, 1 h). Exact duplicates beyond that are harmless (analysis uses first exposure per unit).

Exposure is logged **when the app reads the value** (`isEnabled/getValue`), not when Ket evaluates all flags for a context (`evaluate` returns many flags; the client SDK logs only accessed ones). Remote-only callers (curl) can pass `"exposures": "all"|"none"|"auto"`.

Crash correlation: SDKs attach `$active_flags` (`{key: variant}` of flags read in the session, ≤ 50) to `$crash` events; the crash plan shows "crashes by variant", and the flag page shows crash-free rate by variant with a kill button.

### 7.2 Lifecycle and stale detection

`Ket.Flags.Jobs.Lifecycle` (daily): computes per flag from `flag_eval_counts` (last 30 d, all envs):

| Status | Rule |
|---|---|
| `new` | created < 7 d ago |
| `active` | default |
| `launched` | ≥ 99.9 % of evaluations in production returned one variant for 14 d **and** no state change in 14 d |
| `inactive` | 0 evaluations in all envs for 30 d |
| `expired` | `lifecycle='temporary'` and `expires_on` < today |
| `stale` | temporary and (launched or inactive or expired) |

Effects: badge in the list; weekly digest to the flag owner (via `Ket.Alerts`); the agent can propose cleanup (archive + code changes) but archiving requires confirm. Code refs (`ket flags scan --repo . --branch main` in CI) list where a key appears (regex over SDK call patterns, configurable); "stale + 0 refs" = safe to archive. Archived flags keep returning their last served value for 30 d (`reason STATIC`, OD-49) before being removed from payloads, so a forgotten call site does not change behavior instantly. The "last value" is the flag's per-env state frozen at archive time (rules still evaluate, so per-user variants do not flip); after 30 d the flag leaves the payload and callers get their own default (`ERROR:flag_not_found`). `flags.restore` within the 30 d brings it back unchanged.

As built (Milestone C, #71, `Ket.Flags.Lifecycle`, `Ket.Flags.Jobs.Lifecycle`):
- Usage: ingest routes `$flag_eval_summary` (`$evals: [{flag_key, variant, source, evals}]`, ≤ 10,000 entries) into `flag_eval_counts` at the event's minute (CH migration 0160, `{engine}SummingMergeTree`, so no `{summing_engine}` variable). The lifecycle reads evaluations and exposures: `inactive` = no evaluation and no exposure in 30 d; `launched` takes production's evaluations when the SDKs report them, else exposures. Decided (the Risks row): a flag has usage data when it tracks exposures somewhere or when the project's SDKs sent any summary in the 30 d; without data it is `no_data`, never `inactive`/`launched` (SDKs without summaries: Go, Kotlin server).
- Added signal `refs_removed`: an upload (`flags.upload_code_refs`) that removes a live flag's last reference in the project stamps `refs_removed_at`; while it has no reference a temporary flag counts as stale (stale = temporary and launched, inactive, expired or refs_removed).
- `flags.stale_report` (on demand) pages by key (`limit`/`after`), filters `status` and `safe_to_archive`, with `archived: true` lists archived flags (status `archived`, `payload_until` = archived_at + 30 d, `served`), and returns `flag_id`, `evaluations_30d`, `refs_removed(_at)`, `stale_since`, `checked_at`.
- Stored check: app table `flag_lifecycle_states (flag_id PK, project_id, status, checked_at, stale_since, refs_removed_at, refs_notified_at, archive_ended_for, timestamps)`. The daily job (03:15 UTC, queue `default`) and Op `flags.check_lifecycle` store each live flag's status (the badge: `lifecycle_status` on `flags.list` / `flags.get`) and `stale_since`.
- Notifications: no `Ket.Alerts` or mailer exists, so they are webhook events (08 §3.3) on the project's first production env (else its first env; org-level endpoints get them too): `flag.stale` (once when a flag becomes stale), `flag.code_refs_removed` (once per removal), `flag.archive_ended`, and the weekly digest `flag.stale_digest` (Mondays 08:30 UTC, per project, flags grouped by `owner_member_id`; `flags.check_lifecycle {digest: true}` sends it now). Telemetry `[:ket, :flags, :lifecycle, :notify]` (meta `type`).
- Archive end (OD-49): `Ket.Flags.Payload` already drops a flag 30 d after `archived_at`, but snapshots and streams rebuild only on a config change, so the hourly task (and `flags.check_lifecycle`) bumps the config version of every env of the project once per archive (`archive_ended_for` = the handled `archived_at`) and the SDKs get a `delete` patch. `flags.restore` stays allowed after the 30 d (the flag comes back unchanged); a new archive starts new 30 d. SDK tests (sdk-js client and server, openfeature-server, Go, Kotlin core and server, Elixir) cover STATIC while served, then the caller's default.
- Added Op `flags.code_refs` (paged list of a key's references). Not built: the agent cleanup proposal (code changes) and the e-mail digest (no mailer); the dashboard badge and stale list wait for track F.

Open questions — none (archive behavior: OD-49).

Risks
- `flag_eval_counts` relies on SDKs reporting summaries; old SDK versions without it make flags look `inactive`. Lifecycle shows "no data from SDK < x.y" instead of `inactive` when the env has such SDKs (from the `sdk` column of recent events).

---

## 8. Experiments **[added]**

### 8.1 Model and assignment

An experiment binds to one flag rule (`experiments.rule_id`). Starting it (Op `experiments.start`) freezes that rule's split and condition (edits require `experiments.restart`, which resets the analysis window and warns about carry-over). Exposures for that rule carry `experiment_id`. Assignment = the hash split (§4.1), so local eval in server SDKs works for experiments with local-locality rules.

- **Layers** (mutually exclusive experiments): a layer has a salt; each experiment claims a disjoint `[start,end)` of the layer bucket; the compiler prepends `["layer", salt, start, end]` to the rule condition.
- **Holdouts**: a holdout layer with `holdout_pct`; every experiment in the env (opt-out per experiment) gets `!inLayer(holdout, 0, pct)` prepended; holdout users are reported as a long-term control.
- **Units**: user (`bucket_by=user|usr|anonymous`; default `user`, OD-46) in v1; group-unit experiments later (need group analytics).

### 8.2 Metric definitions (`metrics.definition`)

```json
{"kind":"conversion", "event":"purchase", "where":"<kex over event props>", "window_hours":168}          // y ∈ {0,1}
{"kind":"mean", "event":"purchase", "agg":"sum", "property":"revenue_micros", "window_hours":168}         // y = Σ prop (or count)
{"kind":"ratio", "numerator":{"event":"purchase","agg":"sum","property":"revenue_micros"},
                 "denominator":{"event":"$session_start","agg":"count"}}                                   // Σy / Σx per arm
{"kind":"funnel", "steps":[{"event":"cart_view"},{"event":"checkout"},{"event":"purchase"}], "window_hours":24}
{"kind":"mean", "source":"$ai_request", "agg":"sum", "property":"cost_micros"}                            // AI cost per user
{"kind":"mean", "source":"$satisfaction", "agg":"avg", "property":"score"}                                 // satisfaction estimate
```

Metric `where` filters reuse KEX (compiled to CH SQL by `Ket.Query` — cross-dependency: a KEX→SQL predicate compiler for event properties).

### 8.3 Pipeline

1. `Ket.Experiments.Jobs.Analyze` (Oban, queue `rollups`): hourly for running experiments (daily after 14 d), on demand from the UI (rate limited to 1/min per experiment).
2. One CH query per metric on `Ket.CH.Batch` computes **sufficient statistics per variant**: `n, Σy, Σy², Σx, Σx², Σxy` (x = CUPED covariate or ratio denominator) — never per-user rows to Elixir.
3. `Ket.Experiments.Stats` (pure Elixir) computes results; written to `experiment_results`; UI reads the latest row.

Sufficient-statistics query (conversion/mean, CUPED covariate = same metric in the 14 d before first exposure):

```sql
WITH
  exposed AS (
    SELECT user_id,
           argMin(variant, ts)  AS variant,
           min(ts)              AS first_ts,
           uniqExact(variant)   AS n_variants
    FROM ket.flag_exposures
    WHERE env_id = {env:UUID} AND flag_key = {flag:String}
      AND experiment_id = {exp:UUID}
      AND ts >= {start:DateTime64(3)} AND ts < {end:DateTime64(3)}
    GROUP BY user_id
    HAVING n_variants = 1                                -- multi-exposed units are excluded (and counted)
  ),
  per_unit AS (
    SELECT e.user_id, e.variant,
           sumIf(toFloat64(ev.value), ev.ts >= e.first_ts
                 AND ev.ts < e.first_ts + toIntervalHour({window_h:UInt32}))              AS y,
           sumIf(toFloat64(ev.value), ev.ts <  e.first_ts
                 AND ev.ts >= e.first_ts - toIntervalDay({cuped_days:UInt16}))           AS x
    FROM exposed AS e
    LEFT JOIN (
      SELECT user_id, ts, {value_expr} AS value            -- 1 for counts/conversion, a property for sums
      FROM ket.events
      WHERE env_id = {env:UUID} AND event = {metric_event:String}
        AND ts >= {start:DateTime64(3)} - toIntervalDay({cuped_days:UInt16})
        AND ts <  {end:DateTime64(3)} + toIntervalHour({window_h:UInt32})
        AND {where_sql}
    ) AS ev ON ev.user_id = e.user_id
    GROUP BY e.user_id, e.variant
  )
SELECT variant,
       count()                         AS n,
       sum(yv)                         AS sum_y,
       sum(yv * yv)                    AS sum_y2,
       sum(x)                          AS sum_x,
       sum(x * x)                      AS sum_x2,
       sum(yv * x)                     AS sum_xy
FROM (SELECT variant, x, {conversion} ? toFloat64(y > 0) : least(y, {cap:Float64}) AS yv FROM per_unit)
GROUP BY variant
SETTINGS max_execution_time = 120, join_algorithm = 'grace_hash';
```

(`{cap}` = winsorization cap from a prior `quantile(p)` query when `winsorize_pct` is set; `{conversion}` is a compile-time boolean, shown as a ternary for brevity.) The query relies on `events` sort key `(env_id, event, toDate(ts), user_id, ts)` so each metric reads only its event's granules.

### 8.4 Statistics (`Ket.Experiments.Stats`)

Default for new experiments (OD-48): frequentist with sequential testing and CUPED on; Bayesian is available as a per-experiment choice (`analysis.engine = "bayesian"`). This module is built before rollout guards, which reuse it (OD-54).

Per variant: `m = Σy/n`, `s² = (Σy² − n·m²)/(n−1)`.

- **CUPED**: pooled `θ = cov(y,x)/var(x)` over all variants; adjusted mean `m̃ᵢ = mᵢ − θ(x̄ᵢ − x̄)`; adjusted variance `s̃ᵢ² = s_yᵢ² + θ² s_xᵢ² − 2θ·cov_xyᵢ`. Skipped (θ=0) when the pre-period has < 100 units with x > 0.
- **Ratio metrics**: `R = Σy/Σx`; delta method `var(R) = (1/(n·x̄²))·(s_y² − 2R·cov_xy + R²·s_x²)`.
- **Effect**: absolute `Δ = m_t − m_c`, `se_Δ = √(s_t²/n_t + s_c²/n_c)`; relative lift `L = Δ/m_c`, `var(L) ≈ s_t²/(n_t·m_c²) + m_t²·s_c²/(n_c·m_c⁴)`.
- **Frequentist (fixed horizon)**: z = L/se_L; two-sided p; CI `L ± z₁₋α/₂·se_L`. With > 1 treatment arm: Holm–Bonferroni on the primary metric; Benjamini–Hochberg across secondary metrics (flagged as exploratory).
- **Sequential (default on)**: asymptotic confidence sequence as used by GrowthBook ([docs](https://docs.growthbook.io/statistics/sequential), Waudby-Smith et al. 2023): half-width `σ̂·√N·√( 2(Nρ²+1)/(N²ρ²) · ln(√(Nρ²+1)/α) )`, `ρ = √((−2 ln α + ln(−2 ln α + 1))/N*)`, `N` = total units, `N*` = tuning (default 5000, fixed per experiment). "Significant" when the CS excludes 0; safe to peek at every refresh.
- **Bayesian**: prior on relative lift `N(0, τ²)` (default τ = 0.3; `prior_sd: null` = flat). Posterior `μ = (L/v)/(1/v + 1/τ²)`, `σ² = 1/(1/v + 1/τ²)` with `v = var(L)`. Chance to beat control `P = Φ(μ/σ)`; risk of shipping treatment `E[max(0,−L)] = σφ(μ/σ) − μΦ(−μ/σ)` (sign flipped for `direction = decrease`); 95 % credible interval.
- **SRM**: χ² of observed `n` vs configured weights, df = k−1; p < 0.001 → red banner, results marked untrustworthy.
- **Guardrails**: one-sided test for harm at α = 0.05 (sequential); breach → banner + alert; does not auto-stop (owner can opt into "stop on guardrail breach").
- **Power/MDE**: `n_per_arm = 2(z₁₋α/₂ + z₁₋β)²·s²/Δ²` from the metric's last-30-d baseline (CH query), shown before start.
- Numerics: `Φ`, `Φ⁻¹` via Acklam's rational approximation refined by one Newton step; χ² p-value via regularized gamma. Golden tests: results must match GrowthBook's `gbstats` (MIT) for the same sufficient statistics within 1e-6 on 200 fixtures (fixtures generated once with gbstats and committed).

Result shape (`experiment_results.result`):

```json
{"srm":{"p":0.41,"ok":true},"multi_exposed":124,
 "metrics":[{"metric":"met_..","role":"primary","variants":[
   {"variant":"off","n":50211,"mean":0.0412,"mean_cuped":0.0410},
   {"variant":"on","n":50034,"mean":0.0437,"lift":0.0607,"ci":[0.012,0.110],"p":0.016,"cs":[0.004,0.118],
    "chance_to_win":0.992,"risk":0.0003,"significant":true}]}]}
```

As built (Milestone C, #68):
- **Assignment** (`Ket.Experiments`, `Ket.Flags.Store`): an experiment binds a rule with a split of at least two variants; one running experiment per flag. `Ket.Flags.Store` reads running experiments schemaless (Experiments depends on Flags): the payload row carries `experiment` (exposures through the rule get the `exp_` id) and the rule's condition becomes `["and", gate, cond]`, `gate` = the layer range and `["not", ["layer", salt, 0, pct]]` per holdout of the env (a holdout change re-gates running experiments). A `flags.update` that changes the bound rule's `expr`, `rollout`, `split` or `salt` (or drops it) is a `conflict`; stop, edit, `experiments.restart`. Holdout units are not reported as a long-term control yet (needs holdout exposures; later).
- **Metrics** (`Ket.Experiments.Definition`): `where` takes insight filters (`Ket.Query.Ast.Filter`, event/user/group/cohort scopes) instead of KEX: the KEX→SQL predicate compiler does not exist. `mean` with `agg: "avg"` is analyzed as the ratio Σproperty / Σevents (delta method); `source` is an alias of `event`; quantile metrics are per-unit (`quantile_unit`); event-level quantiles exist in the engine and `experiments.compute`, not in the pipeline.
- **Pipeline** (`Ket.Experiments.SQL`): `exposed` reads the real `flag_exposures` (AggregatingMergeTree by day): per canonical user (`ket_canon`, unresolved zero ids skipped) the first exposure in `[started_at, stopped_at or now)`; multi-variant units are excluded and counted. Per metric one statement (plus one for the winsorization cap, `quantileExact`): conversion `y > 0`, funnel `windowFunnel` after exposure, ratio denominator in `x`, CUPED `x` = the same metric over `cuped_days` before exposure, `x_pos` = units with x > 0; quantiles are interpolated from the sorted per-unit values (shortcut noted in the module). `Ket.Experiments.Jobs.Analyze` (queue `rollups`, cron minute 29): running experiments hourly, daily after 14 days. Alerts: webhook events `experiment.guardrail_breached` (a running experiment with `stop_on_guardrail` is also stopped) and `experiment.srm_mismatch`.
- **Statistics** (`Ket.Experiments.Stats`, `Stats.GB`, `Stats.Dist`): the per-metric math follows gbstats 0.8.0 exactly, which settles details the text above leaves open: Welch **t** (Satterthwaite df), not z, for the fixed-horizon test; CUPED θ is pooled over the two arms of each comparison (gbstats `compute_theta`), not all variants, and falls back to the plain mean when either joint variance is 0; proportions use p(1 − p); the sequential p is the e-value's inverse (eq. 155); the Bayesian prior is N(prior_mean, prior_sd²) on the relative lift, risk = [E[max(0, L)], E[max(0, −L)]] swapped for decrease metrics; SRM skips zero weights with df = k − 1. Golden tests: `server/test/fixtures/experiments/gbstats_golden.json`, generated once by `gen_gbstats.py` (gbstats 0.8.0): 200 analyses match within 1e-6, plus gbstats one-sided tests and SRM, scipy distribution values, Holm/BH and power references. Per treatment: `effect` (`lift` when relative), fixed `ci`/`p`, with sequential `cs`/`p_sequential`; `significant` uses the sequential p when on, Holm-adjusted across arms for the primary (`correction` `holm` | `bh` | `none`), BH across secondaries × arms (`exploratory`); `outcome` win | loss | inconclusive by `direction`. Guardrails: fixed horizon one-sided t-test at `guardrail_alpha`; sequential: the CS at 2α must exclude 0 on the harmful side. Bayesian significance: chance to win ≥ 1 − α (win) or ≤ α (loss). Power: α′ = α / (arms − 1) (Bonferroni across arms); sequential needs about 20-30 % more units (not modelled). Added: `difference_type` `absolute` (and `scaled` in the engine), `prior_mean`, `guardrail_alpha`, `srm_alpha`; Ops `experiments.analyze` (on demand, 1/min), `experiments.compute` (the engine on caller-supplied statistics), `experiments.get/list/archive`, `metrics.get/delete`, `layers.get/delete`; the scripts API `experiments` (03 §7 types: `get/list/results/analyze/start/stop/conclude/compute/power/metrics`, capability `experiments: "read" | "write"`).

### 8.5 Lifecycle

`draft → running → stopped → concluded`. Conclude asks "ship which variant?" and performs `flags.update` (rule serves the winner to 100 %) with confirmation; the experiment keeps results read-only.

Decided: default engine frequentist + sequential + CUPED, Bayesian selectable (OD-48). The CUPED covariate is the same metric in the pre-period in v1; arbitrary covariates are later (§1).

As built (Milestone C, #69):
- **Banners** (`Ket.Experiments.Stats.banners/5`): every result carries `banners`, most severe first, `{level, code, message, metric?, key?, variant?}`: `srm_mismatch` and `guardrail_breached` (error), `stopped_on_guardrail` (error, added by the analysis that stopped it), `multi_exposed` (warning, > 1 % of units), `low_sample` (info, a variant under 100 units), `metric_error` (info, a comparison the engine could not compute). `guardrails.breached` entries carry the metric `key`. As built (review fixes): `guardrail_untested` (warning) and `guardrails.untested` list guardrail comparisons the harm test could not compute (zero control mean or variance, e.g. an error event absent in control) while the treatment mean moves toward harm; the readout then says harm is not ruled out and turns `ship` into `inconclusive`. An analysis whose experiment was stopped, concluded or restarted while ClickHouse ran is discarded (`conflict`), and the readout ignores results from before the current window.
- **Alerts**: `experiment.guardrail_breached` fires only for metric × variant pairs not breached in the previous analysis of the current window (`new`, plus all `breached` and `stopped`); `experiment.srm_mismatch` only after a passing (or no) previous analysis. Added webhook events `experiment.started` (`restart` flag), `experiment.stopped` (`reason`) and `experiment.concluded` (`decision`).
- **Stop on breach**: column `experiments.stop_reason` (`manual` | `guardrail`, migration `add_experiment_stop_reason`); the guardrail stop is audited as the system actor (`experiments.stop`).
- **Read-only after conclude**: a concluded experiment takes one final analysis when none ran since it stopped; after that `experiments.analyze` is a `conflict`.
- **Readout** (`Ket.Experiments.Readout`, Op `experiments.readout`, 07 §3.6): verdict `no_data` | `untrustworthy` | `guardrail_breached` | `ship` | `keep_control` | `inconclusive`, `recommended_variant`, facts per metric × treatment, the banners and a templated narrative from the same facts (so it cannot contradict a significance flag); the LLM narrative plugs in with the agent. `experiments.conclude` is the 07 §3.6 `experiments.ship_variant`. Scripts API: `experiments.readout(key)`, `experiments.restart(key)`.
- Test: `server/test/ket/experiments/e2e_test.exs` runs the fixture `test/fixtures/experiments/e2e_checkout.json` end to end (exposures → metrics → pipeline → results with a harmed guardrail → stop → conclude ships via `flags.update`) over Ops, REST and an MCP actor. Holdout units as a long-term control still wait for holdout exposures (`flag_exposures` has no bucketing-unit column).

Open questions — none.

Risks
- The exposure→events join on `user_id` requires exposures to carry the resolved `usr_`; anonymous-only exposures that are identified later need the identity map. Dependency on the Users plan (§18); fallback is joining on `anonymous_id` too (`OR` join is expensive → two queries unioned).
- Experiment analysis load on CH: 100 running experiments × 10 metrics hourly = 1000 queries/h. On the 4 vCPU reference node (F11 est. 40 s p50 per large experiment, 2 concurrent) that is more than an hour of work per hour for large experiments, so the hourly cadence is best-effort: `Analyze` jobs are bounded by the `rollups` queue and the `Ket.CH.Batch` pool (01), skip a run if the previous one for that experiment is still queued, and the UI shows the result's `computed_at`. Caching the `exposed` CTE as a temporary table per run keeps each metric query cheap.

---

### 8.6 Behavior policies (R-16)

A **policy** (`pol_`, env level) personalizes flags per user: each user has a behavior vector `v` (02 §9.6); one or more weighted **targets** live in the same space ("users' behavior when buying"); for each candidate flag variant Ket estimates the average **delta vector** Δ that variant causes; per user, Ket serves the variants whose deltas move `v` closest to the targets. This is uplift modelling / a contextual bandit in the owner's geometry: with one target dimension ("purchase rate") it is classic per-user uplift targeting. Everything is a ClickHouse batch job except serving, which is one User Store read in the evaluator.

#### 8.6.1 Definition (config, Ops, REST, MCP and scripts all edit the same object, R-3)

```jsonc
// policies.definition
{
  "space": "bsp_..",
  "candidates": [                                   // ≤ 8 flags; control = the flag's off/fallback variant
    {"flag": "discount-banner", "variants": ["off", "ten", "twenty"], "cost": {"ten": 0.05, "twenty": 0.12}},
    {"flag": "new-onboarding",  "variants": ["off", "on"]}
  ],
  "targets": [                                      // any number, weighted
    {"key": "buyer",   "weight": 1.0, "kind": "conditioned", "event": "purchase", "lookback_days": 7},   // mean vector of users in the 7 d before a purchase
    {"key": "engaged", "weight": 0.5, "kind": "cohort", "cohort": "coh_.."},                          // cohort centroid
    {"key": "manual",  "weight": 0.3, "kind": "manual", "dims": {"evt:checkout_view": 1.5}},          // sparse, z-units; distance only over named dims
    {"key": "ltv",     "weight": 0.5, "kind": "script"}                                               // hook policies.target:<policy key>
  ],
  "dim_weights": {"evt:purchase": 3.0},             // diagonal metric W, default 1
  "distance": "sq_euclidean",                       // | "cosine" (no linear shortcut; scored directly in CH, slower)
  "exclude": "user.props.plan == 'enterprise'",     // KEX: never personalized (served fallback)
  "caps": {"discount-banner.twenty": 0.15},         // max share of assigned users per variant
  "delta_source": "randomized",                     // | "observational" (§8.6.3)
  "explore_bp": 1000, "holdout_bp": 500,            // basis points; Balanced preset
  "min_margin_z": 1.0,                              // serve a non-control assignment only if improvement > z·σ
  "min_dwell_days": 7, "hysteresis": 0.1,           // anti-flapping
  "use_clusters": true,                             // per-cluster deltas when the space has clusters
  "max_model_age_days": 14, "refit": "daily"
}
```

Shares: `explore_bp` and `holdout_bp` are each 0..5000 with a sum ≤ 5000, and at least one is > 0 (else `invalid_input:no_comparison_arm`, since the guardrails need a comparison arm). The dashboard offers presets that only fill these numbers; config, Ops, REST and scripts (`policies.policy(k).update`) can set any valid value:

| Preset | Explore | Holdout | `min_margin_z` | For |
|---|---|---|---|---|
| Conservative | 5 % | 10 % | 2.0 | revenue-sensitive flags: more users on the known fallback, fewer and surer personalizations |
| **Balanced** (default) | 10 % | 5 % | 1.0 | most policies |
| Aggressive | 20 % | 2 % | 0.5 | fast learning on low-risk flags |

#### 8.6.2 Scoring

For an assignment `a` (one variant per candidate flag; Δ_a = Σ of its flags' deltas, additive in v1) and user vector `v`:

`S(a; v) = Σ_j α_j · Σ_k w_k m_jk (v_k + Δ_ak − t_jk)² + λ_a` (`α_j` target weight, `m_jk` = 1 if target j defines dim k, `λ_a` = sum of variant costs).

The metric is a weighted squared distance, so the improvement over control is **linear in v**: `G_a(v) = S(control; v) − S(a; v) = −Σ_k β_ak v_k − c_a` with `β_ak = 2 w_k Δ_ak Σ_j α_j m_jk` and `c_a = Σ_k w_k Σ_j α_j m_jk (Δ_ak² − 2 Δ_ak t_jk) + λ_a`. A fitted policy is therefore ≤ 64 linear scorers (greedy over flags: take the best single flag change, add the next while `G` still grows, instead of 2⁸ combinations). Uncertainty `σ_a(v)² = Σ_k (∂G/∂Δ_ak)² se_ak²` with `∂G/∂Δ_ak = −2 w_k Σ_j α_j m_jk (v_k + Δ_ak − t_jk)`; `a` is served only if `G_a(v) > min_margin_z · σ_a(v)`, else control. Caps: candidates sorted by margin fill up to the cap. With clusters, scorers are per cluster.

Assignment (`Ket.Policies.Jobs.Assign`, after each fit and hourly for newly scored users): one CH statement over `user_behavior_vectors` (`dotProduct(vec, β)` per scorer) writes `ket.policy_assignments` and, **for changed users only**, the reserved User Store key `$policy.<policy key>` = `{"m": model_version, "a": {"discount-banner": "ten", "new-onboarding": "off"}, "at": ms}` via `Ket.UserKV.put_reserved/5` (02 §9.5). Hysteresis: a user switches only if the new margin beats the current one by `hysteresis` and the current assignment is older than `min_dwell_days`. Users without a vector get fallback until the hourly job scores them (≤ 2 h).

As built (Milestone C, #152):
- **Targets** (`Ket.Policies.Targets`, at each fit, in the fit's space model units): `conditioned` = the mean
  windowed vector (`Ket.Behavior.Compute.windowed/4`) of up to 100k users over the `lookback_days` before their latest
  `event` in the space window; `cohort` = the centroid of the members' current vectors (`coh_` ids); `manual` = the
  named model dims (`m` = 1 only there; unknown names listed); `script` waits for the `policies.target` hook (#153)
  and is skipped. Stored in `diagnostics.scoring` (`targets` with `t`, `m`, `n`; `skipped`).
- **Scorer set** (`Ket.Policies.Score`): only exploitable variants; every combination when there are ≤ 64, else per
  seed (the population mean vector and each cluster's) the greedy path's prefixes plus the single changes ranked by
  their best seed gain, capped at 64. Combination gains use the exact cross terms (Δ adds, so G of a combination is
  still linear in v). A scorer stores `assignment` (the full map), `key` (variants joined by `|`), `cluster`,
  `beta`, `c` and the σ map `sa`, `sb` (σ² = Σ (sa_k v_k + sb_k)²); per-cluster scorers only for clusters with an
  exploitable cluster delta (cluster 0 = global, serves the rest), dropped beyond ~500k stored floats. `cosine`
  policies store `delta`, `se`, `lambda` and are scored directly in the same ClickHouse statement. A user gets the
  largest G with G > 0 and G > `min_margin_z`·σ (ties: first scorer), else control.
- **Caps**: users whose best holds a capped variant are ranked by margin; past `cap × users of the run` they take
  their best scorer without a capped variant, else control (per run; an hourly run caps within its batch).
- **Hysteresis** against the latest row up to the last completed run: switch when there is no previous assignment,
  when the current one is no longer servable (not in the scorer set; at once, no dwell), or when `since` is
  ≥ `min_dwell_days` old and G_new ≥ G_current + `hysteresis`·|G_current| (G of the current assignment under the
  new model; control = 0). Only users whose assignment key changed get `$policy.<key>` (idempotent per run); a user
  without an entry whose assignment is control keeps the rule's fallback (detail `POLICY_LEARNING`). A full run moves
  previous non-control users who lost their vector to control. Runs: `Ket.Policies.Jobs.Assign` (queue `rollups`)
  after each fit that leaves the policy active (full), hourly at :47 (incremental: vectors newer than the watermark;
  full when the model changed), and `policies.assign`; one run per policy at a time (a `:global` lock). A run needs
  the policy model's space model to be the space's current one (else `conflict`: refit). The `policies.decide` hook
  is #153.

#### 8.6.3 Deltas (`Ket.Policies.Jobs.Fit`, daily)

Δ for flag `f`, variant `x` vs control `c` is the per-dimension difference in post-exposure behavior, estimated from sufficient statistics in CH (per flag, variant, cluster, dim: `n, Σy, Σy², Σx, Σx², Σxy` via `sumForEach`; one query per policy, never per-user rows to Elixir). Windows: first exposure `t0`; pre vector over `[t0 − 28 d, t0)`, post vector over `[t0 + 2 d, t0 + 16 d)` (2 d burn-in against novelty), both with the space normalization current at `t0` (versions are never mixed). Multi-exposed units (two variants) are excluded and counted.

`delta_source` (per policy) chooses the data:
- **`randomized`** (default): only randomized assignments — exposures with reason `SPLIT` from the policy's explore arm (`rule_id = '<rule>#explore'`) or from an experiment on that flag (`experiment_id` set). Estimator: CUPED per dimension in `Ket.Experiments.Stats` (`θ_k = cov(y_k, x_k)/var(x_k)`, `Δ_k = (ȳ_xk − θ_k x̄_xk) − (ȳ_ck − θ_k x̄_ck)`, `se_k` per §8.4), SRM χ² on the explore arm (p < 0.001 → model not used).
- **`observational`**: additionally non-random switches (`TARGETING_MATCH`, `TARGET`, `OVERRIDE`, `HOOK`, rollout `SPLIT` without an experiment, script `setState` changes), with statistical adjustment: a propensity model `p(x | pre-vector, cluster)` (L2 logistic regression on a ≤ 100k sample in `Ket.Native`), overlap trimming to `p ∈ [0.05, 0.95]`, and an inverse-propensity-weighted difference-in-differences per dimension; `se` by the sandwich estimator, inflated × 1.5. Randomized data wins for a variant whenever it alone reaches the minimum samples. A model with any observational delta has `biased = true`: the policy page, the delta heatmap, `policies.explain`, the script `PolicyExplain.biased` and MCP results carry a **"possibly biased (observational)"** badge, because unmeasured confounders can remain. Policy-served exposures (`POLICY`) are never used in either mode (feedback loop).

Then for both: empirical-Bayes shrinkage `Δ̃_k = Δ_k · τ_k² / (τ_k² + se_k²)`; per-cluster deltas shrink toward the global one, `Δ̃_c = w_c Δ_c + (1 − w_c) Δ_global`, `w_c = n_c / (n_c + 500)`. A variant is exploitable only with n ≥ 1000 per arm globally (≥ 200 per arm per cluster) over ≥ 7 days; below that the policy is in **learning** state (non-explore users get fallback). Each fit writes a `policy_models` row; serving accepts an assignment only while its model is ≤ `max_model_age_days` old.

As built (Milestone C, #151):
- **Context** `Ket.Policies` (migration `20261201151000_create_policies`; added `policies.project_id`, `policies.fitted_at`): CRUD and the definition check (`Ket.Policies.Definition`, every §8.6.1 field, `preset` as input sugar; shares without a comparison arm are `invalid_input` with `details.reason = "no_comparison_arm"`), candidates checked against the env (flag exists, not `branch`, listed variants exist; `control` per candidate, default the flag's off variant when listed, else the first). Fits: `Ket.Policies.Fit` (pure estimators in `Ket.Policies.Deltas`, SQL in `Ket.Policies.SQL`), `Ket.Policies.Jobs.Fit` (queue `rollups`, daily 03:53 UTC for `learning`/`active` policies with `refit: daily`, 3 attempts). Status: a usable fit moves a `learning`/`active` policy to `active` when a variant is exploitable, else `learning`; `start`/`pause`/`halt` are #152/#153.
- **Exposure reasons**: CH migration `0151_flag_exposure_reason` adds `flag_exposures.reason` and `reason_detail` (ingest routes `$reason` and the new `$reason_detail`). Randomized = `SPLIT` with an experiment id or a rule id ending in `#explore` (any policy's explore arm: its assignment is random either way); policy-served = reason `POLICY` or a `POLICY*` detail; `ERROR`/`UNVERIFIED`/`STATIC`/`CACHED` are dropped; everything else (including `DEFAULT`, the natural control) is non-random. A unit counts by its first usable exposure; policy-served first exposures and multi-variant units are excluded and counted (`diagnostics.excluded`).
- **Windows and normalization**: units with a `t0` day in `[today − 15 − 56, today − 15)` (the whole post window is past). Pre and post vectors (`Ket.Behavior.Compute.windowed/4`) are computed from raw data with **the fit's one space model** (the space's current version, `space_model_version`), not the model current at each `t0`: a new model every 7 days would otherwise split units across versions, and deltas must be in the units serving scores. Rates are per day of each window (28 / 14 days), User Store dims take the latest value before the window end, a unit with no events in a window gets the zero-raw vector. The cluster is the pre-period cluster.
- **Estimators**: CUPED reuses `Stats.GB` (θ pooled over the two arms, per dim). Observational: one L2 logistic propensity model per (flag, variant) comparison on `[pre vector, one-hot pre cluster]` over a ≤ 100k sample (split evenly over the flags that need one), applied in CH; Hájek IPW DiD with the robust (sandwich) variance, × 1.5; `naive` (unadjusted post difference) is stored next to it. Shrinkage: `τ_k² = max(0, mean over the fit's variants of Δ_k² − se_k²)`; per-cluster `n_c` = the smaller arm. Exploitable: both arms ≥ 1000 units and first exposures spanning ≥ 7 days (clusters ≥ 200 per arm); `diagnostics.learning` gives the reasons, units still needed, an ETA from the observed rate and the per-dim MDE (2.8 se). SRM: explore-arm units per listed variant vs equal shares; p < 0.001 → `diagnostics.state = blocked`, stored, not made current. `biased` = any observational delta. Deltas above 1 MB go to `Ket.Storage` (`{"$storage": key}`), above 20 MB the fit fails (B7). Ops `policies.models` and `policies.model` **[added]** read the fits; `policies.fit` queues, or runs with `wait: true`.
- B3 harness: `server/bench/policies/` (not run).

As built (Milestone C, #154, clusters and per-cluster deltas):
- **Clusters per vector** (02 §9.6, #150): k-means++ then Lloyd in `ket_native` on the fit sample, `cluster` (1-based) stored on every `user_behavior_vectors` row; the fit's pre-period cluster comes from the same centroids. Added: `Ket.Behavior.clusters/3` and Op `behavior_spaces.clusters` (share of the fit sample, stored vectors per cluster, centroid, the input features with the largest |centroid value|, back-projected through the PCA when the space reduces); scripts `behavior.clusters(space)` (capability `policies: "read"`) and `behavior.vector(user, space)` (`users: "read"`, top 32 dims).
- **Per-cluster deltas**: per (flag, variant, cluster) the same estimator as the global one within the pre-period cluster, shrunk `Δ̃_c = w_c Δ_c + (1 − w_c) Δ̃_global`, exploitable at ≥ 200 units per arm when the global variant is exploitable (built in #151, tested here with clusters on). Added diagnostics: `space.cluster_sizes` and `heterogeneity[flag][variant]` = Cochran's Q per dim of the raw cluster estimates around their inverse-variance mean, summed over dims with `Σ (m_k − 1)` df and its χ² `p` (dims treated as independent): a small `p` says the clusters really respond differently.
- **Per-cluster scoring** (`Ket.Policies.Scorers`, pure): `build/3` (targets → `w`, `a_k = Σ α_j m_jk`, `b_k = Σ α_j m_jk t_jk`; manual targets from the definition, other kinds passed resolved), `linear/1` (the §8.6.2 scorers `β`, `c` per (cluster, flag, variant), cluster 0 = global; sq_euclidean only), `decide/4` (greedy over flags, margin test `G > min_margin_z · σ` at each step, `cosine` scored directly with its analytic gradient). A user in cluster `c` uses a variant's cluster delta when that cluster estimate is exploitable, with `se = √(w_c² se_c² + (1 − w_c)² se_g²)`, else the global one; `clusters: false` is the global-Δ baseline. The batch assignment, caps and hysteresis that call it are #152.

#### 8.6.4 Serving: the `policy` rule

A `policy` rule works with every flag value type except `branch` (R-14 unchanged) and is added to a candidate flag's env rules like any rule; `flags.update` validates that the policy lists that flag and the variants exist, and the compiler marks the flag `server` locality:

```jsonc
{ "id": "r3", "if": ["!", ["inCohort", "c_staff"]], "policy": {"id": "pol_..", "fallback": "off"} }
```

As built (Milestone C, #152): `flags.update` (`Ket.Flags.Store`) accepts the policy by `pol_` id or key (stored as the id),
checks that it is a live policy of the env listing the flag with variants the flag has; `Ket.Flags.Check` checks the
shape (`policy` excludes `serve`/`rollout`/`split`/`salt`; `fallback` a variant; never on a `branch` flag) and
derives `server` locality. Every change of the serving state (status, definition, delete, a new assignment model)
rebuilds the env payload (`Ket.Flags.Store.refresh/1`). `$policy.` writes notify the user's open flag streams like
`$flags.` writes.

Evaluation is §4.4 step 7p. Per-flag explore hashes (`"v:" + flag.key`) give a factorial design across the policy's flags, so interaction effects can be measured later. A `flags.evaluate:<key>` hook (step 9) still runs after and can override; `policies.decide` is the batch-time hook.

#### 8.6.5 Evaluation and guardrails

`policies.start` creates an experiment (§8) on the policy's primary flag with three arms defined by the policy bucket — `holdout` (fallback), `explore` (random) and `policy` (exploit) — and metrics: `$policy_distance` (target distance computed from post-period vectors) plus any experiment metrics the owner adds (e.g. purchase conversion). The bucket split is random, so policy vs explore and policy vs holdout are valid comparisons with the existing engine (sequential + CUPED, OD-48); with `holdout_bp = 0` the comparison arm is explore. Guardrails reuse §5.2 guards on that experiment: a guardrail metric breach, SRM, or the `policy` arm worse than the comparison arm on the primary metric (one-sided, sequential) → status `halted`, every user gets fallback, alert and webhook `policy.halted`. Plus caps, `exclude`, the kill switch (`flags.toggle`), max model age and the learning state. The docs say it plainly: "closer to the buyer vector" is a proxy; a policy is judged on the real outcome metric of its experiment and halts on harm.

As built (Milestone C, #152): the lifecycle Ops `policies.start` (draft, paused or halted → `learning`, or `active` when
the current model is ready), `policies.pause` (`learning`/`active` → `paused`: everyone gets the fallback),
`policies.resume` (paused or halted → learning/active, `halt_reason` cleared) and `policies.halt` (manual,
`halt_reason = {reason: "manual", note, at}`). The auto-created experiment, the guardrails and `policy.halted` are #153.

As built (Milestone C, #153):
- **The experiment** (`Ket.Experiments.run_policy_experiment/2`; migration `20261203153000_policy_experiments`:
  `experiments.policy_id`, and "one running experiment per flag" now counts only experiments without one) is created
  by the first `policies.start` (key `policy-<key>`, on the first candidate flag) and restarted (a fresh analysis
  window) by every later start or resume and by a share change in `policies.update`; `policies.delete` stops it
  (`stop_reason` `policy_deleted`). It binds no flag rule (the payload ignores it, so a regular experiment may run on
  the same flag). Arms by the policy's bucket from the primary flag's exposures through the policy's rules:
  `explore` (rule `<rule>#explore`), `holdout` (`POLICY_HOLDOUT`), `policy` (`POLICY` and `POLICY_LEARNING`: the
  exploit bucket, intention to treat); `POLICY_OFF` (excluded, paused, halted) is in no arm. Zero-share arms are left
  out; the control is `holdout`, or `explore` with `holdout_bp = 0`. Each result also carries `vs_explore` (policy vs
  explore) when both comparison arms exist. The experiment lifecycle Ops refuse it; `experiments.update` takes its
  name, metrics and analysis settings.
- **Metrics**: `$policy_distance` is the project's built-in metric `ket-policy-distance` (`{"builtin":
  "policy_distance"}`, direction decrease, created on first use, not editable): per unit the current model's target
  distance `Σ_k (a_k v_k² − 2 b_k v_k) + c` of the user's current vector in the model's space model
  (`Ket.Policies.Score.distance/1`); units without such a vector are left out. shortcut: the current vector, not a
  post-exposure window, and the squared distance for cosine policies too. `policies.start` / `policies.resume` take
  `primary_metric` (default `ket-policy-distance`, which otherwise stays a secondary), `secondary_metrics`,
  `guardrail_metrics`; the primary is also a guardrail, so "worse on the primary metric" is the same one-sided,
  sequential harm test.
- **Guardrails** (`Ket.Policies.check/3`; `Ket.Policies.Jobs.Guard` hourly at :17, queue `rollups`; Op
  `policies.check` **[added]**, at most 1/min): SRM failure → `halt_reason.reason = "srm"`; a breached guardrail of
  the `policy` arm → `guardrail`, or `primary_metric` when it is the primary. Explore-arm breaches never halt (random
  variants are expected to cost something). The halt is `halt/3` with the breached metrics and the experiment id;
  every halt (manual too, as the member) fires the webhook `policy.halted` and the guardrail ones log a warning
  (the alert). Caps, `exclude`, the kill switch, max model age and the learning state were #152.
- **Reads**: Op `policies.results` (the latest analysis, readout, arms and shares, control, the serving model's
  `biased` / badge); `policies.explain` also returns `badge`.
- Not built here: the `/policies` dashboard pages (presets, bias badge), left for the dashboard track.

#### 8.6.6 Scripts

Hooks `policies.target:<policy>` and `policies.decide:<policy>` (03 §6.2) and the script API `behavior.vector`, `policies.policy(k)` (03 §7, capability `policies`):

```ts
capabilities({ policies: "write", users: "read" });

policies.policy("checkout").target = async () => ({ dims: { "evt:purchase": 2, "evt:checkout_view": 1.5 } });

policies.policy("checkout").decide = async (ctx) => {
  const out: Record<string, Ket.PolicyAssignment | null> = {};
  for (const u of ctx.batch) if ((u.dims["evt:refund"] ?? 0) > 2) out[u.userId] = null;   // never personalize heavy refunders
  return out;
};

schedules.cron("holiday-mode", "0 0 20 12 *").run = async () => {
  await policies.policy("checkout").update({ exploreBp: 500, holdoutBp: 1000, deltaSource: "randomized" });   // Conservative
};
```

As built (Milestone C, #153): the hooks run through `Ket.Scripts.Dispatch.run_job/4` (always durable: inside the
fit or assignment job; `config :ket, Ket.Policies, hooks:` swaps the runner). `policies.target:<key>`: once per
`script` target per fit; ctx `policy: {key, target, dims}` (the model's dim names); `{dims}` resolves like a manual
target, `{cohort: "coh_…"}` like a cohort one; undefined or another shape skips it (`hook_undefined`,
`hook_invalid`); a failure fails the fit before its last attempt, then keeps the target the current model used
(`"stale": true`, else skipped `hook_failed`). `policies.decide:<key>`: per batch of up to 1000 *changed* users of an
assignment run (those about to get a `$policy.` write), ctx `batch: [{userId, dims (full vector by dim name), current
(previous assignment or null), scores (the model's best 8 {assignment, margin})}]`; overrides: an assignment (missing
flags keep the model's choice) or null (the rule's fallback: the entry's `a` is `{}`); unknown users, flags or
variants and overrides past a cap (`cap × users of the run`) are ignored and counted (`policies.assign` run
`decide: {batches, overridden, invalid, failed}`); overrides are stored as a correction row 1 ms after the run, so
hysteresis and explain see them. A failure fails the run before its last attempt, then the model's choice stands.
Script API: `policies.policy(k).target` / `.decide` (keyed hook slots), `.results()` (`policies.results`) and
`.check()` (`policies.check`).

#### 8.6.7 Failure modes

CH down → fit/assign jobs retry (Oban); serving keeps the last assignments until max model age, then fallback. Space model version change → deltas of the old version are not mixed. Not enough data → learning state, shown with the power estimate from `experiments.power`. Identity merge → the target user's assignment wins (KV merge rule, 02 §9.5). Feedback loops → `POLICY` exposures never feed deltas. A 10M-user env with daily churn of `$policy.` writes needs Postgres (User Store sizing, 02 §9.5). Budgets B1–B7 (§15). Later: tiny autoencoder embeddings (≤ 20 MB), Thompson-sampling exploration, real-time in-request vector updates, measured interaction effects, group-unit policies.

## 9. Remote config

Remote config is a `json` flag (`value_type='json'`), with:
- optional `value_schema` (JSON Schema 2020-12 subset validated server-side at save by `ex_json_schema` **[verify draft support]**; fallback: our own validator for the subset types/required/enum/min/max),
- value size ≤ 32 KB per variant, ≤ 512 KB per env in total,
- SDK helpers `getConfig<T>(key, default)` (typed via codegen: `ket flags codegen --lang ts` emits a `.d.ts` mapping flag keys to value types — v1; `integer` flags map to `number` and `enum` flags to the union of their members, e.g. `"small" | "medium" | "large"`).

Everything else (targeting, rollouts, streaming, exposures off by default for configs) is the flag machinery.

Decided (built): `value_schema` is validated by Ket's own documented 2020-12 subset (`Ket.Flags.Schema`: type, enum, const, properties, required, additionalProperties, items, min/max items/length/properties, uniqueItems, minimum/maximum and the exclusive forms, multipleOf, pattern, anyOf/allOf/oneOf/not; annotations ignored); other keywords are refused at save. The only Elixir 2020-12 library (`jsv`) would add four dependencies. SDKs expose `getConfig(key, default)` (browser, server) and `useConfig` (React): a json flag's object or array, else the default.

Open questions — none. Risks — customers using remote config as a database (large values); the size caps are hard limits.

---

## 10. User-targeted automation (events → script → state → app)

The owner's pattern: a script reacts to behavior, writes per-user state, the app reads it. This plan owns the *flag/offer side* and the documented pattern; the scripting plan owns the runtime and `.d.ts`.

### 10.1 Sequence

```
App ──event "eventId"──▶ /i/v1 ──WAL──▶ Ket.Scripts.Dispatch (event has active hook)
   ──▶ workerd: events.event("eventId").trigger(ctx)
         ├─ utils.app.db("kv").get(...)        bridge appdb.query  (customer DB)
         ├─ ctx.user.kv.set("suggestedDiscount", fn)  bridge user.kv.cas (shard owner, CAS)
         ├─ ctx.user.flags.set("vip-offer","on",{ttlMs})  = user.kv.cas on "$flags.vip-offer"
         └─ ctx.user.offers.grant("discount", {value: 10})  bridge offers.grant → validated, stored at "$offer.discount"
   ◀── effects/logs
App reads later:
   a) server: ket.users.kv.get(userId, "suggestedDiscount")       (sk; User Store plan)
   b) any SDK: flag "vip-offer" (server locality, reason OVERRIDE) via /f/v1/evaluate or stream
   c) any SDK: ket.offers.active() → included in /f/v1/evaluate (include:["offers"])
```

Parity (R-3): each script effect above has an app API Op with the same validation and audit, so an app server can do the same thing without a script: `flags.set_user_override` / `flags.clear_user_override`, `offers.grant` / `offers.revoke` / `offers.redeem`, `flags.update` / `flags.toggle` (the API form of `setState`) and `journeys.enroll` (§16). The bridge ops and the Ops share one implementation.

Change propagation to an open client stream: User Store writes in the `$flags.` / `$offer.` namespaces publish `uflag:<env_id>:<usr_id>` on the shard owner node; the stream process for that user (subscribed on connect when it has server-locality flags) re-evaluates and pushes `changed`. So a script granting an offer reaches a connected app in ≤ 1 s.

### 10.2 The owner's example, normalized (types in `@ket/script-types`)

```ts
events.event("eventId").trigger = async (ctx) => {
  if (ctx.user?.verified && ctx.userTriggerCount > 10) {   // unverified pk identities never earn offers (01 §4.7)
    const plan = await utils.app.db("kv").get("plan:" + ctx.user.appId);
    if (plan === "free") {
      await ctx.user.kv.set("suggestedDiscount", (old) =>
        Math.min(utils.int(old) + 5, ctx.config.maxFreeUserDiscount)); // +5 per trigger, capped (OD-03)
      // structured alternative:
      // await ctx.user.offers.grant("free_user_discount", { value: 10, ttlMs: utils.days(7) });
    }
  }
};

// Script toggling a flag globally (flag must have allow_script_control):
crash.report = async (ctx) => {
  if (ctx.client === ctx.clients("server") && ctx.issue.newInRelease) {
    ctx.setPriority(5);                                    // 5 = most urgent (OD-06)
    await flags.flag("new-checkout").setState({ enabled: false, comment: "auto-kill: new server crash" });
  }
};

// flags.evaluate hook: sync (R-5), last-step override, server locality, deadline 20 ms
flags.flag("smart-paywall").evaluate = async (ctx) => {
  if ((ctx.user?.counts["paywall_dismissed"] ?? 0) > 3) return "soft";
  return; // keep the rule result
};
```

### 10.3 Script API additions in this scope (requested from 03; the only declaration is 03 §7)

This plan publishes no TypeScript of its own. Requested and merged into `@ket/script-types` (03 §7):

| Requested | Landed in 03 §7 as |
|---|---|
| JSON-capable `FlagValue` (number, object, array, null) | `type FlagValue = JsonValue` |
| `FlagResult` with OpenFeature-style reasons | `FlagResult` (adds reason `UNVERIFIED`, 01 §4.7) |
| `ctx.user.flags` (per-user overrides) | `HookUser.flags: UserFlags { get, set, clear, evaluate }` → bridge op `flags.override` (only writer of `$flags.`) |
| `ctx.user.offers` | `HookUser.offers: UserOffers { active, grant, revoke }` → bridge ops `offers.grant` / `offers.revoke` (only writers of `$offer.`) |
| `ctx.user.counts` | `HookUser.counts` (triggering event + `prefetch.eventCounts`) |
| `ctx.crash.issue.newInRelease` | `ctx.issue.newInRelease` (issue lives at `ctx.issue`) |
| env-level `flags.get(k).setState(...)` | **`flags.flag(k).setState(...)`** (bridge op `flags.set_state`), so `flags.get(k, user)` stays a value read |
| `flags.flag(k).evaluate` returning a variant key | `FlagHandle.evaluate: HookSlot<FlagContext, string \| undefined>`; ctx exposes `result: FlagResult` |
| `journeys.enroll`, `journeys.journey(k).step(n)` | `JourneysApi`; `enroll` (capability `journeys` → `messaging:send`, R-28). The per-journey step handler `journeys.journey(k).step(n).run` was replaced by custom nodes (R-28, §11.1.1): `journeys.node(slug, def).run = async (ctx) => ({port, data})` (hook `journeys.node:<slug>`) |
| `messaging.send` **[added, R-28]** | `MessagingApi.send` → bridge op `messages.send` (capability `messaging` → `messaging:send`, §11.3.1) |
| script email providers **[added, R-28]** | `MessagingApi.provider(slug, def)` with `.send` / `.callback` (hooks `messaging.provider.send:<slug>`, `messaging.provider.callback:<slug>`, §11.4.1) |
| `messaging.onBeforeSend(fn)` | assignment style **`messaging.beforeSend = async (ctx) => …`** (hook `messaging.beforeSend`, sync 50 ms; `messaging.beforeSend.background` observes only, R-5); no `onX(fn)` registration anywhere |
| `HookUser` | `interface HookUser extends User { counts; flags; offers }` (also `verified`) |

As built (Milestone C, #67): `flags.flag(k).setState` is the Op `flags.set_state` run as the script actor (03 §5.4 as-built note); its toggle path patches the snapshot in place, so the change reaches `/f/v1/stream` listeners (server `patch`, client `changed`) well within 1 s, proved end to end with workerd in `test/ket/scripts/flags_script_e2e_test.exs`. `ctx.user.flags.get` reads through bridge op `flags.get_override`.

As built (try-instance follow-ups): a per-user override set by `ctx.user.flags.set` / `flags.override` is stored whatever the flag's state, but evaluation serves it only while the flag has `allow_user_overrides` on in that env (default off) **and** is enabled (step 3, disabled, comes before step 5, overrides). So it is never silent: `flags.set_user_override` returns `allow_user_overrides`, `ignored`, `ignored_reason` and a `warning` naming each failing condition, and the bridge op `flags.override` writes that warning as a `warn` line to the invocation log (`script_logs`). Statically, the build (`Ket.Scripts.FlagLint`) finds literal keys of `flags.set("<key>", …)` / `flags.override(<user>, "<key>", …)`, records them in the manifest (`flag_overrides`) and adds a `source: "flags"` warning diagnostic listing the environments where the flag is missing or has `allow_user_overrides` off; `scripts.deploy` (and rollback/promote/pause/resume) returns `warnings` for the target env. Computed keys are not detected. The TSDoc of `UserFlags.set` and `FlagsApi.override` states both conditions.

### 10.4 Per-user overrides on the user page (OD-53)

The dashboard user page has a **Flag overrides** panel listing every `$flags.*` entry for the user in the current env: flag key, variant, source (`script:scv_…`, `journey:jrn_…`, `member:mem_…`, `api:key_…`), set time, expiry. Members with `flags:write` can add, change (variant, TTL) or clear an override. Every change goes through `flags.set_user_override` / `flags.clear_user_override`, writes an `audit_entries` row (actor, user, flag, old → new variant), and appears in the flag's history. The panel shows "overrides ignored" when the flag has `allow_user_overrides = false`. The panel is read through `flags.list_user_overrides`, which the app API exposes too (R-3).

As built (Milestone C, #66): `flags.list_user_overrides` is paged by flag key (`limit`/`after`) and carries what the panel needs: per override the flag's name and variant keys, `allow_user_overrides`, `ignored` with `ignored_reason` (`flag_missing`, `archived`, `variant_missing`, `overrides_disabled`, `flag_disabled`: a disabled flag serves off before step 5), plus `available_flags` (the flags honouring overrides here, the add choices) and `can_write` (the caller has `flags:write`). Expired entries are not listed. Added Ops: `flags.list_flag_overrides` (the users holding an override of one flag, by `usr_` id, read from `user_kv_entries` through a partial index, so a write shows after its owner's flush), `flags.clear_flag_overrides` (`flags:write`; up to `limit` users per call, `more` says to call again; one audit row listing the users) and `flags.list_override_history` (`flags:read`; the override audit rows, newest first, filtered by flag key and/or user: "the flag's history" of OD-53). Audit rows carry `flag_key`, `user_id`, `variant` and `expires_at` as `[old, new]`. The scripts' bridge op `flags.override` now runs `flags.set_user_override` / `flags.clear_user_override` as the script actor (one implementation, R-3 parity): the same validation (variant key, archived flag, TTL ≤ 365 d), `source: "script:scv_…"` and an audit row; `ctx.user.flags.get` returns the stored `source`/`setAt` too. The user page panel itself is track F.

Open questions — none (example 2 uses `Math.min`, OD-03; overrides visible + editable + audited, OD-53).

Risks
- Per-user overrides make a flag `server` locality, which removes the sub-ms local path for that flag. The dashboard must say so at the moment a member enables "allow overrides".

---

## 11. Marketing: journeys, campaigns, channels, in-app (v1, OD-09) **[added]**

Every journey, broadcast, template, channel, in-app message, offer and subscription action below is an Op (§16) and so is available from the app API, the dashboard, scripts and MCP alike (R-3).

### 11.1 Journey graph (stored in `journeys.draft`, frozen in `journey_versions.graph`)

```json
{
  "schema": 1,
  "trigger": { "type": "event", "event": "signup_completed", "where": "user.props.plan == 'free'" },
  //  | {"type":"cohort_entered","cohort":"coh_.."} | {"type":"cohort_exited","cohort":"coh_.."}
  //  | {"type":"broadcast","cohort":"coh_..","at":"2026-12-01T09:00:00Z","recurrence":null|"rrule:FREQ=WEEKLY;BYDAY=MO"}
  //  | {"type":"api"}                       (journeys.enroll Op / script journeys.enroll)
  "entry": { "reentry": "never" | "after_exit" | {"cooldown_ms": 2592000000}, "max_concurrent_per_user": 1,
             "audience": "!inCohort('paying')", "consent_purpose": "marketing" },
  "exit_on": [ { "event": "subscription_started" } ],
  "on_error": "fail",                                 // or "exit": what a custom node error without an "error" port does (§11.1.1)
  "goal":    { "event": "subscription_started", "within_ms": 1209600000 },
  "start": "n1",
  "nodes": {
    "n1": { "type": "wait", "duration_ms": 86400000, "next": "n2" },
    "n2": { "type": "branch", "cases": [ { "if": "user.counts['project_created'] == 0", "next": "n3" } ], "else": "n9" },
    "n3": { "type": "send", "channel": "email", "template": "tpl_..", "next": "n4" },
    "n4": { "type": "split", "arms": [ { "key": "a", "weight": 50000, "next": "n5" }, { "key": "b", "weight": 50000, "next": "n6" } ] },
    "n5": { "type": "wait_until", "event": "project_created", "timeout_ms": 259200000, "next": "n9", "timeout_next": "n7" },
    "n6": { "type": "action", "action": "kv.set", "key": "suggestedDiscount", "value": 10, "next": "n9" },
    "n7": { "type": "custom", "node": "lead_score", "settings": { "plan": "{{ user.props.plan }}", "min": 40 },
            "ports": { "hot": "n8", "cold": "n9", "error": null } },        // ports from the node definition; null = ends here (exit)
    "n8": { "type": "grant_offer", "offer": "ofr_..", "value": 15, "ttl_ms": 604800000, "next": "n9" },
    "n9": { "type": "exit" }
  }
}
```

Node types: `wait` (duration, or `until_local_time` such as "next 10:00 in the user's time zone"), `wait_until` (event with timeout), `branch` (KEX over server context: profile, kv, counts, cohorts, and `nodes.<id>.output.*` of earlier custom nodes; first matching case wins), `split` (hash on `ket1.<journey salt>.j.<usr_id>`, deterministic, so A/B arms are analyzable like experiments), `send` (channel + template + optional topic override), `in_app` (queue an in-app message or place a survey into the user's inbox), `action` (`kv.set`, `kv.delete`, `flag.override`, `event.track`, `webhook`), `grant_offer`, `custom` (a script-registered node with its own input form and named output ports, §11.1.1), `exit`. Every node may carry `"canvas": {"x", "y"}` (builder position only; ignored by the engine, §11.9).

The generic `script` node and its per-journey step handler (`journeys.journey(k).step(n).run`) are replaced by `custom` nodes (R-28): one concept. A one-off step is a custom node used once; there is no per-journey step hook any more.

Validation at publish (`journeys.publish`): the graph is acyclic except through `wait` nodes (a loop must wait ≥ 1 h); every `next` and every port target exists; templates exist and stored ones are pinned to their current version (repo templates follow the env's deployed commit, §11.5.1); KEX compiles (server locality allowed); total nodes ≤ 200; for each `custom` node: its definition is deployed in the env, `settings` validate against the definition's `input` schema (bindings are type-checked against the variable namespace), every declared output port is wired or explicitly `null`, and every `nodes.<id>.output.<path>` that later nodes or templates read exists in the definition's `output` schema. The published version pins each definition's `schema_hash` (sha256 of `input`, `output`, `outputs`).

#### 11.1.1 Custom nodes (n8n-style, R-28)

A script registers a node type; journeys use it as many times as they like, each with its own settings:

```ts nocheck excerpt; the declaration is 03 §7 (JourneysApi.node)
journeys.node("lead_score", {
  name: "Lead score", icon: "gauge",
  input:  { type: "object", required: ["plan"], properties: { plan: { type: "string" }, min: { type: "number", default: 50 } } },
  outputs: ["hot", "cold", "error"],                 // named ports, shown as branches on the canvas
  output: { type: "object", properties: { score: { type: "number" } } },
  execution: "durable", maxAttempts: 3,
}).run = async (ctx) => {
  const r = await utils.fetch("https://scoring.internal/v1/score", { method: "POST", body: JSON.stringify({ user: ctx.user.appId, plan: ctx.input.plan }) });
  const { score } = (await r.json()) as { score: number };
  return { port: score >= ctx.input.min ? "hot" : "cold", data: { score } };
};
```

- **Hook**: `journeys.node:<slug>` (03 §6.2), JS or Elixir alike (Elixir declares the same definition in `hooks/0` options). The definition is extracted into the deploy manifest; the canvas palette lists every custom node deployed in the env (Op `journeys.node_types`: built-ins plus custom nodes with name, icon, schemas, ports and the providing script). Two scripts registering one slug in an env → deploy error `conflict`.
- **Inputs**: the settings sheet is generated from `input` (JSON Schema: string, number, integer, boolean, enum, object, array; `title`/`description`/`default` used as labels). Each field is a literal or a binding written as Liquid over the template variable namespace (§11.5.2: `user`, `event` (the trigger event), `vars`, `nodes.<id>.output`, `journey`, `flags`, `offers`, `project`, `env`, `now`, `tz`, `locale`); bindings are resolved when the node runs, coerced to the field type and validated against `input`. The resolved object is `ctx.input`.
- **Execution**: `execution: "sync"` runs the handler inside the step job with a deadline (default 5 s, max 30 s) and no retries; `"durable"` (default) gives it its own job: the enrollment waits (`state = 'waiting'`, `waiting_for = 'node:<id>'`), timeout default 30 s / max 15 min, `maxAttempts` 1..20 (default 3) with exponential backoff (Oban). The invocation's `idempotencyKey` is `sha256(enrollment_id, node, step_seq)`, stable across attempts, so KV writes are once and non-GET `net.fetch` carries an `Idempotency-Key` (03 §6.3). There is no `.background` variant (the enrollment needs the port).
- **Result**: `{port, data?}`. `port` must be one of `outputs`; `data` is validated against `output` (≤ 4 KB JSON) and stored at `vars.nodes.<nodeId>.output`, readable by later nodes (`branch` KEX, custom-node bindings) and by templates (`{{ nodes.n7.output.score }}`). `ctx.setVar(k, v)` (effect `journeys.set_var`) writes `vars.<k>` as before.
- **Errors**: a throw, a timeout after the last attempt, an undeclared port or `data` failing the schema follows the node's `error` port when it declares one (with `vars.nodes.<id>.error = {code, message}`), else the journey's `on_error` applies: `fail` (default; enrollment `failed`, counted on the node) or `exit`. A definition whose `schema_hash` changed incompatibly since publish (port removed, a used output field removed, a new required input) errors with `schema_mismatch`; the deploy diff warns before that happens and lists the live journeys that use the node.
- **Test mode and stats**: `journeys.test` records every node run (resolved input, port, data or error, duration, `inv_` id with its logs) and `journeys.test_run` returns them for the n8n-style execution view in the builder (kept 7 days). Live runs count per node and per port in the node stats (`$journey_step` carries `$port`, `$status`, `$duration_ms`).

As built (Milestone G, #219): `Ket.Scripts.JourneyNode` normalizes and checks the definition (`name` ≤ 80, `icon` default `puzzle`, top-level `input` fields of the listed types, 1..20 unique `outputs`, default `["next"]`; `sync` takes no `maxAttempts`; unknown fields are an error) when the manifest is checked (option `node`), and `schema_hash` is the SHA-256 of the canonical JSON of `[input, output, outputs]`. Hook catalog row 36 is `journeys.node` (keyed, sync only, one handler, fail mode closed, timeout 5 s up to 15 min, effect `journeys.set_var`, result `JourneyNodeResult`); it took the index of the never-released `journeys.step`, and the script API's `journeys.journey(k).step(n)` is gone. `Ket.Messaging.Journeys.CustomNodes` lists the registered nodes from the dispatch registry, is a deploy check (`conflict` when another script in the env registers the slug), checks a `custom` node at validate/publish (deployed, settings against the schema, binding roots against the template namespace and the earlier nodes' locals, every port wired and no extra port) and runs it. `nodes.<id>.output.<field>` references in `branch` cases, custom settings and `send` templates must name an earlier custom node and a field of its `output`; the compiled node keeps the fields used so `schema_mismatch` also covers a removed used field. A durable node waits on a `Ket.Messaging.Jobs.Node` job (unique on `(enrollment_id, step_seq)`, Oban `max_attempts` from the definition); a failure before the last attempt returns an error so Oban retries with its backoff, and the last one follows the `error` port or `on_error`. Test-mode trace entries of a custom node carry `input`, `data`, `error` and `attempt`. `journeys.node_types` gives each custom node its `node` slug, schemas, execution, `timeout_ms`, `max_attempts`, `script`, `schema_hash`, `conflict` and `used_by` (live and paused journeys with `current`, `compatible` or `mismatch`), which stands in for the deploy diff warning. Dashboard: the settings form (literal controls by type, bindings from variable chips) and the execution view are components the journey builder mounts; the custom nodes are listed on /hooks (`?tab=nodes`). Not built: the deploy diff warning and `inv_` ids in trace entries.


### 11.2 Engine (`Ket.Messaging.Journeys`)

- **Trigger intake**: `Ket.Messaging.Journeys.Triggers` keeps, per env, an ETS set of event names that start journeys or satisfy `wait_until`/`exit_on`/`goal`. It is the same mechanism as script hook dispatch: the ingest handoff only forwards events whose name is in the set. Cohort enter/exit arrive as `$cohort_entered`/`$cohort_exited` events (`$cohort` = `coh_` id, `$cohort_key`) that cohort materialization emits from its membership diff (the same diff that fires `cohorts.entered:<k>` hooks); building them is a prerequisite of journeys (roadmap #217).
- **Enroll**: check entry rules (reentry, concurrency via the `journey_enrollments_user` index, audience KEX, consent) → insert enrollment + first step job in one transaction.
- **Step job** `Ket.Messaging.Jobs.Step` (queue `messaging`), args `{enrollment_id, node, step_seq}`, `unique: [keys: [:enrollment_id, :step_seq]]`. It loads the enrollment and returns `:ok` without doing anything if `step_seq` no longer matches (the enrollment moved on, e.g. the awaited event arrived). Otherwise it executes the node, updates the enrollment (`node`, `step_seq + 1`, `state`, `next_at`) and inserts the next job (with `scheduled_at` for waits) in the same transaction.
- **wait_until**: sets `state='waiting', waiting_for=<event>` and schedules the timeout job. When the trigger intake sees a matching event for a waiting user, it advances the enrollment (CAS on `step_seq`) and inserts the `next` job; the timeout job then no-ops.
- **exit_on / goal**: matching events mark `exited` / `goal_reached_at`; exit cancels future steps through the same `step_seq` CAS.
- **Broadcasts**: at `at`, `Ket.Messaging.Jobs.BroadcastPlan` pages the cohort membership (keyset, 1000 users per page) and inserts one `BroadcastChunk` job per page; each chunk enrolls its users with `insert_all` (one transaction per chunk). Recurrence uses the per-minute scheduler pattern (01 §7.5).
  As built (Milestone G, #118, `Ket.Messaging.Broadcasts`): a broadcast is a `kind = broadcast` journey; `broadcasts.create` builds the one-node shortcut (trigger, one `send` node, exit) from `cohort` and `template` (plus `channel`, `topic`, `connection`, `locale`) or takes a full graph. `broadcasts.schedule` writes `at` (default now, at most a minute past) and `recurrence` into the draft trigger, publishes it (approval-gated, `confirm: always`, `dry_run` with the audience estimate and `eta_seconds`) and sets `journeys.next_run_at`. `recurrence` is an RRULE subset (`FREQ=DAILY|WEEKLY|MONTHLY`, `INTERVAL`, `BYDAY`, `BYMONTHDAY`, `COUNT`, `UNTIL`; UTC, at the time of day of `at`; a late tick skips missed occurrences). The per-minute `Jobs.BroadcastTick` starts due live broadcasts with a compare-and-set on `journeys.run_seq` (`last_run` holds the run's `state` planning | planned | empty | cancelled, `planned`, `chunks`, times). `BroadcastPlan` pages the cohort (`Ket.Cohorts.members/3`) 50 pages per job with a continuation; plan and chunk jobs are unique per `(journey, run, page)` and enrollment ids derive from `(journey, run, user)`, so re-runs enroll nobody twice; the run's version is the live version when it starts. Entry rules are not evaluated per recipient (the pipeline's consent, topic, unsubscribe, suppression, cap and quiet-hour checks apply); sends record `source = broadcast`. `broadcasts.cancel` clears the schedule, marks runs up to the current one cancelled (`journeys.cancelled_run`; their pending jobs do nothing) and exits live enrollments. The ETA assumes 300 enrollments/s (SQLite family) or 475/s (Postgres). F16 harness: `server/bench/broadcast_enqueue.exs` (in place of `e2e/broadcast_1m`, never run in CI).
- **Versioning**: active enrollments stay on their version; publishing a new version affects new enrollments only. "Migrate active enrollments" (later) maps old node ids to new ones.
- **Custom nodes**: run as §11.1.1 says; a durable one is a `Ket.Messaging.Jobs.Node` job whose completion advances the enrollment through the same `step_seq` CAS.
- **Test mode**: `journeys.test` enrolls a chosen test user with all waits compressed (×1/1000, min 1 s) and sends only to the invoking member's own address; custom-node runs are recorded for the execution view (§11.1.1).
- **Observability**: per-node counters (entered, exited, waiting, errors, per-port counts for split, branch and custom nodes) from CH `deliveries` plus `$journey_step` events (`$journey`, `$node`, `$version`, `$port`, `$status`, `$duration_ms`) written to `events`, so journeys can be analyzed with normal insights and funnels.

As built (Milestone G, #117): `Ket.Messaging.Journeys` (context), `Journeys.Graph` (validate and compile), `Journeys.Engine`, `Journeys.Nodes`, `Journeys.Triggers`, jobs `Step` and `Resume`. Ops (toolset `messaging`): `journeys.create`, `update_draft`, `validate` (saved draft or an unsaved `graph`; errors carry `node` and `field`, unreachable nodes are warnings), `estimate_audience`, `publish` (`messaging:send`, confirm always, approval-gated, `dry_run` returns validation and the audience estimate), `pause`, `resume`, `archive`, `enroll` (`messaging:send`; also the scripts' `journeys.enroll` bridge op), `test`, `test_run`, `node_types`, `list`, `get`, `versions`, `enrollments`, `stats`; MCP resource `ket://env/{env_id}/journeys/{id}`. Decisions: the trigger index is a Cachex entry per env (10 s TTL, dropped on the publishing node at publish/pause/resume/archive), fed by `Ket.Ingest.FanOut.after_ack/2` (`config :ket, Ket.Ingest.FanOut, journeys: …`; never `/import` batches; unverified app ids in an env requiring verified identity change nothing); an event-triggered enrollment's id derives from the journey and the event uuid, so a re-delivered event enrolls once. A step runs its side effect first, idempotent under the step key (send dedupe key, User Store `idem`, deterministic event uuids), then commits the enrollment move, the next job and the counters in one transaction with a compare-and-set on `step_seq`: a step re-run after a jobs node died mid-run replays the effect and sends nothing twice (chaos test in `test/ket/messaging/journeys_test.exs`). Pause parks each enrollment at its next step (`waiting_for = "$resume"`); resume re-queues them (`Jobs.Resume`, 500 per job); archive exits every live enrollment. `$journey_step` events (props as above plus `$journey_id`, `$node_type`, `$enrollment`) go through server ingest on an edge node with a deterministic uuid; test runs and anonymous users emit none. `in_app` nodes append to the user's `$inbox` key (at most 20, TTL); `grant_offer` writes `$offer.<key>` directly (the offers table is #119); `action` covers `kv.set`, `kv.delete`, `flag.override`, `event.track`, `webhook` (no Liquid in action values). Not built here: `broadcast` triggers (#118, `broadcasts.schedule`), custom nodes (#219, built as §11.1.1 says), "migrate active enrollments". Seams for tests: `config :ket, Ket.Messaging.Journeys, clock:, profiles:, emit:`. Harnesses (never run in CI): `server/bench/journey_steps.exs` (F13) and `server/bench/journey_trigger.exs` (F13b, in place of `e2e/journey_trigger`).

### 11.3 Send pipeline (`Ket.Messaging.Send.deliver/2`)

```
deliver(%Send{env, user_id, channel, template_version, vars, event, category, topic, source, journey_ref, idempotency_key})
 1 dedupe:        idempotency_key = sha256(journey_id, enrollment_id, node, step_seq) (journeys, broadcasts)
                  | sha256(env, "messages.send", caller key) (§11.3.1) → skip if already sent
 2 address:       email: Ket.Users.addresses(env, user_id, :email) → normalized address | none → suppressed:no_address;
                  webhook / Slack / Discord: the connection's target (no per-user address); in_app: the user's inbox (no address)
 3 consent:       marketing → Ket.Compliance.consent?(env, user_id, :marketing) (purpose bit, plus the $marketing_opt_out profile flag, §12.3) else suppressed:consent
 4 topic:         user_subscriptions(topic, channel) or topic default (region-adjusted) → suppressed:topic
 5 suppression:   suppressions(channel, sha256(normalized address)) → suppressed:list
 6 frequency cap: Ket.Messaging.Caps.check_and_reserve(env, user_id, channel, category, journey_id) → suppressed:cap | deferred
 7 quiet hours:   Ket.Messaging.QuietHours.next_allowed(env, user tz, channel) → later? reschedule at that time + jitter(0..10 min), status deferred
 8 hook:          messaging.beforeSend (sync, deadline 50 ms, fail-open) → cancel → suppressed:hook_cancel; setVar merges vars
                  (messaging.beforeSend.background, R-5, runs after the decision and cannot cancel)
 9 render:        Liquid (Solid) over {user: profile props, kv (allowlisted keys), vars, offer, links}; MJML already compiled at template save
10 links:         rewrite <a href> to signed click URLs (/l/v1/c/<token>); open pixel only if env setting + 'analytics' consent
11 provider send: adapter.send(connection, message) via Ket.Egress; per-connection token bucket (rate_per_s); 429/5xx → Oban retry with backoff (max 5);
                  provider script:<slug> → hook messaging.provider.send:<slug> (§11.4.1) with the same retry rules
12 record:        deliveries row (sent | failed); $message_sent event; cap reservation released on failure
```

Category `transactional` skips steps 3–4 and 6–7 (it still honors hard-bounce/complaint suppression). `operational` (security, legal notices) skips 3–7. The v1 channels are `email`, `in_app`, `webhook`, `slack` and `discord`; mobile push, web push and SMS join this pipeline when they ship (later, R-28).

As built (Milestone G, #116, `Ket.Messaging.Send`): `deliver/2` decides steps 1–8 synchronously and records the outcome as a `message_deliveries` row (`queued`, `deferred` or `suppressed`); `Ket.Messaging.Jobs.Deliver` (queue `messaging`, 5 attempts, backoff 10 s, 1 min, 5 min, 30 min) runs steps 11–12. Decisions taken: step 2 reads the profile's `$email` (or `email`), and a `message.to.email` given by the caller wins (address lookup by `Ket.Users.addresses` comes with the template layer); step 3: `$marketing_opt_out` true suppresses, false passes, unset falls back to the region mode of the profile's country (`opt_out` grants marketing; `opt_in`, `cookieless` and an unknown region do not); step 4 runs only for marketing sends that name a topic, and an unknown (or deleted) topic is `suppressed:topic`; step 5 applies to email (marketing: every reason; transactional: `hard_bounce`, `complaint`, `unsubscribe_all`); step 6 under `on_cap: defer` is `deferred` with reason `cap`, re-checked when the job runs (still capped: snoozed); step 7 is `deferred` with reason `quiet_hours`; a cap reservation is released when the hook cancels or the send fails. A deferred or retried delivery re-runs steps 3–5 in the job before the provider call (`Send.recheck/1`; consent only when the analytics store has the profile, the topic check with the country recorded at enqueue as fallback) and becomes `suppressed` with that reason. The `.background` variant of step 8 fires after the sync hook with the final vars. The profile comes from the caller (`profile`, as journeys and broadcasts have it) or the analytics store. Steps 9–10 (render, links) and script providers belong to #211 and #213: `message` is passed in already rendered. A send without a connection for its channel, an invalid category or user, and `in_app` (no provider send) are errors that record nothing. `$message_sent` events come with the template layer; the delivery log and the CH `deliveries` rows record every decision now. Harness: `server/bench/send_pipeline.exs` (F14, never run in CI).

#### 11.3.1 Transactional send: Op `messages.send` (R-28)

One template to one user, through the pipeline above. Callers: sk/sat keys on `/api/v1` (`POST /api/v1/environments/:env_id/messages`), scripts (bridge op `messages.send`, script API `messaging.send(...)`, capability `messaging`, 03 §5.4), the dashboard, and MCP/agent tools.

```
messages.send {template: "tpl_…" | key, user: usr_… | {app_id}, channel?, vars?, event?: {name, props}, locale?, idempotency_key}
  → {delivery_id: "dlv_…", status: "queued" | "suppressed" | "deferred", reason?, replayed: bool}
```

- **Category**: the template must be `transactional` or `operational`; a `marketing` template is `invalid_input` (reason `category`), because marketing reaches users through journeys and broadcasts, where caps and quiet hours apply. The pipeline then applies that category's rules (transactional: no consent, topic, cap or quiet-hour checks; hard-bounce, complaint and `unsubscribe_all` suppression still apply).
- **Validation**: `vars` is checked against the template's `vars_schema` before anything is queued (`invalid_input` with the schema errors); an unknown user is `not_found`; a user without an address for the channel returns `status: suppressed, reason: no_address` (no error, so retries do not loop).
- **Idempotency**: `idempotency_key` (≤ 255 chars; REST also accepts the `Idempotency-Key` header; scripts default to `<invocation.idempotencyKey>:<call seq>`) is stored in `Ket.Idempotency` for 24 h per env: the same key with the same arguments returns the first result with `replayed: true`, the same key with different arguments is `conflict`. It also becomes the pipeline's step-1 dedupe key, so a retry after a timeout never sends twice.
- **Queueing**: the Op inserts the delivery job and returns at once (`queued`); the rest of the pipeline runs in the job. `deliveries.source` records `api`, `script` or `agent`.
- **Permission and confirmation**: `messaging:send`, env scope. `never` for sk/sat callers and scripts; `always` for agent/MCP actors (the agent never messages end users without a human click, §16). The dashboard's "Send test" stays `templates.send_test` (own address only).

As built (Milestone G, #212, `Ket.Messaging.Transactional`, Op `Ket.Ops.Messaging.MessagesSend`): the REST input names the recipient `user_id` or `app_id` (the bridge op keeps `user: usr_… | {app_id}`) and the template `template`; it adds `connection_id` and `dry_run`. Risk `egress`, `confirm: :always`, `dry_run: true`: the agent card and the MCP confirmation show the dry run, which renders the message for the recipient (`preview`: channel, template, version, locale, subject, preheader, html, text, data, unknown_vars) and sends nothing (`status: dry_run`). The send runs in the Op's `prepare/3`, outside the write transaction, so `messaging.beforeSend` never runs under the app DB write lock. `idempotency_key` is claimed in `Ket.Idempotency` with scope `messages.send:<env_id>` and the hash of every argument but the key; a refused call (bad vars, unknown user, marketing template) releases the key. The unknown-user check reads the analytics profile (`Ket.Users.Read.get/3`): no events and no properties is `not_found`, a store error is `unavailable` (retry), and the profile read is passed to the pipeline (read once). `deliveries.source` is `script` for script actors, `agent` for agent/MCP actors, else `api`. The `Idempotency-Key` header stays the generic `/api/v1` replay (01 §9.4: the stored response verbatim); the body field gives `replayed: true`. Bridge op `messages.send` (`Ket.Scripts.Bridge.Handlers.messages_send/2`): without `idem` (an Elixir hook passing none) the key is `<invocation>:messages.send:<bridge call number>`; it is a write for scratch runs, cached hooks and `scripts.test` (would-do `{delivery_id: "dlv_test", status: "queued"}` unless mocked), and it is not in the op allowlist of any `messaging.*` hook (`HookCatalog`, a loop). Capabilities: `messaging: true` and `journeys: true` both grant `messaging:send` (`Ket.Scripts.Capabilities.grants/1`), the Elixir capability `messaging:send` maps to both, and `Ket.Authz` lets a script actor hold that one special permission.

### 11.4 Channels and providers

| Channel | Providers | Library | Tier |
|---|---|---|---|
| Email | Amazon SES, Postmark, Resend, SendGrid, Mailgun, SMTP | Swoosh adapters (`AmazonSES`, `Postmark`, `Resend`, `Sendgrid`, `Mailgun`, `SMTP`) ([Swoosh](https://hexdocs.pm/swoosh/Swoosh.html)) **[verify Resend adapter module name in the pinned version]** | v1 |
| In-app | Ket (SDK renders) | — | v1 |
| Webhook | any HTTPS | `Ket.Webhooks.Deliver` (Standard Webhooks signing, retries; the `Ket.Pipelines` worker) | v1 |
| Slack / Discord | incoming webhooks (Slack `botToken` for files, R-13) | `Ket.Alerts.Channels` | v1 |
| Email (script provider) | any ESP or internal mail service, implemented by an Elixir or JS script (§11.4.1) | hook family `messaging.provider.*` | v1 (R-28) |
| Mobile push | APNs (token auth, HTTP/2), FCM HTTP v1, with SDK device-token registration | `pigeon` 2.x ([hex](https://hex.pm/packages/pigeon/2.1.0)) | later (R-28, roadmap Later #133) |
| Web push | VAPID (RFC 8292) + aes128gcm (RFC 8291) | `web_push_ex` / `web_push` ([hexdocs](https://hexdocs.pm/web_push_ex/readme.html)) **[verify maturity]**; fallback in-house with `:crypto` (ECDH P-256 + HKDF + AES-GCM, ~200 LOC, tested against the RFC 8291 §5 vector) | later |
| SMS | Twilio, Vonage | in-house thin adapters (one HTTPS POST each) | later |

Email adapters are Swoosh 1.x (`Swoosh.Adapters.AmazonSES`, `Postmark`, `Resend` **[verify module name]**, `Sendgrid`, `Mailgun`, `SMTP` over `gen_smtp`); the SMTP adapter reuses the TLS options of `Ket.Alerts.SMTP`. Tests run each adapter against fakes (§21), never a real ESP.

Provider callbacks (delivered / bounced / complained / opened / clicked as reported by the provider): `POST /api/v1/messaging/callbacks/<provider>/<chn_id>` with provider-specific signature checks (SES via SNS message signature, Postmark basic auth, Resend/SendGrid/Mailgun webhook signatures); script providers use `/api/v1/messaging/callbacks/script/<chn_id>` and verify in their callback hook (§11.4.1). A hard bounce or complaint inserts into `suppressions`. Callback handlers write `deliveries` rows through the batcher, never synchronously to CH.

As built (Milestone G, #116): email goes through Swoosh 1.30 (`AmazonSES`, `Postmark`, `Resend`, `Sendgrid`, `Mailgun`, `SMTP` with `gen_smtp` 1.3; the Resend module name is `Swoosh.Adapters.Resend`). HTTP adapters post through `Ket.Messaging.Email.ApiClient` (`Ket.Egress`, private targets allowed on a trusted install, loopback refused). Every email carries `Message-ID: <dlv_…@ket>` (the SMTP provider message id). 429/5xx and transport errors retry; other 4xx, SES error codes other than throttling or AWS-side failures, and SMTP permanent failures are `provider_rejected`. Webhook connections name a `Ket.Webhooks` endpoint of the env or org (`config.endpoint_id`); each message is one `message.sent` webhook delivery (new event type), so signing and retries are the webhook pipeline's. Slack and Discord post through `Ket.Alerts.Channels`; their 4xx (not 429) is a rejection. Callback checks: Postmark basic auth (`webhook_user`/`webhook_password` secrets), Resend Svix headers through the Standard Webhooks check (`webhook_secret`, 5 min tolerance), SendGrid ECDSA over timestamp + body (`webhook_public_key`), Mailgun HMAC of timestamp + token (`webhook_signing_key`, 15 min), SES SNS signatures v1/v2 with the certificate fetched once per URL from `sns.<region>.amazonaws.com`, a required `topic_arn` match (without it SES callbacks are refused: any AWS account can sign for its own topic), and `SubscriptionConfirmation` confirmed by fetching its `SubscribeURL` (SNS hosts only). A connection without its verification secret refuses every callback (401). Events update the delivery found by provider message id (a repeat of the current status is ignored); hard bounces, complaints and provider unsubscribes add `hard_bounce`, `complaint` or `unsubscribe_all` suppressions. `channels.test` sends one message outside the pipeline and sets `verified_at`; a config or secret change clears it. Added Ops: `suppressions.add`, `messaging_settings.get`/`.update` (caps, `on_cap`, quiet hours, `opt_in_everywhere`). Tests use `Ket.Test.FakeESP` and `Ket.Test.FakeSMTP`, never a real ESP.

#### 11.4.1 Email providers registered by scripts (R-28)

An Elixir or JS script can add an email provider; it then appears in `channels.providers` and in the channel connection form next to the six built-ins.

```ts nocheck excerpt; the declaration is 03 §7 (MessagingApi.provider)
messaging.provider("acme_mail", {
  label: "Acme Mail",
  configSchema: { type: "object", required: ["apiKey", "from"],
                  properties: { apiKey: { type: "string", format: "ket-secret" }, from: { type: "string", format: "email" } } },
}).send = async (ctx) => {
  const r = await utils.fetch("https://api.acme-mail.example/v1/send", {
    method: "POST",
    headers: { authorization: `Bearer ${ctx.connection.config.apiKey}` },   // a secrets.ref URL; Ket substitutes it (03 §5.5)
    body: JSON.stringify({ to: ctx.message.to.email, subject: ctx.message.subject, html: ctx.message.html, text: ctx.message.text }),
  });
  if (r.status === 429 || r.status >= 500) return { status: "retry", retryAfterMs: 60_000 };
  if (!r.ok) return { status: "rejected", reason: `acme ${r.status}` };
  return { status: "sent", providerMessageId: ((await r.json()) as { id: string }).id };
};
```

- **Registration**: hook `messaging.provider.send:<slug>` (required) and `messaging.provider.callback:<slug>` (optional), 03 §6.2. The definition (`label`, `configSchema`, `channel: "email"`) is extracted into the deploy manifest, like a cron expression. A provider is available in an env while a deployment there has its send handler; one slug has one handler per env (a second registration is a deploy `conflict`). Selecting it is `channels.connect` with `provider: "script:<slug>"` (`messaging:admin`); the connection form is generated from `configSchema`.
- **Secrets**: fields with `format: "ket-secret"` take the name of a project secret (03 §11), never a value. Before invoking, Ket replaces each such field in `ctx.connection.config` with its `secrets.ref` URL, so the script hands it to `net.fetch` (substituted in Elixir, masked in logs) or, in Elixir, to `Ket.Hooks.API.secret/1`. `channel_connections.secret_ct` stays NULL.
- **Send ctx**: `connection {id, name, config}`, `message {deliveryId, to {email, name}, from, replyTo, subject, html, text, headers (incl. List-Unsubscribe and List-Unsubscribe-Post for marketing), category, topic, tags}` and `user` (the `HookUser` snapshot). The message is rendered and link-rewritten (steps 9–10) before the hook runs; the script only transports it.
- **Result → delivery status**: `{status: "sent", providerMessageId?, costMicros?}` → `sent`; `{status: "rejected", reason, suppress?: "hard_bounce" | "invalid"}` → `failed` with reason `provider_rejected`, no retry (and a `suppressions` row when `suppress` is set); `{status: "retry", retryAfterMs?}` → Oban retry with backoff (max 5 attempts, then `failed:provider_error`). A throw, a timeout or an invalid result counts as `retry` (fail-closed: the message is never reported sent). Sync timeout 10 s, max 30 s; the delivery job waits. No `.background` variant.
- **Callback**: `POST /api/v1/messaging/callbacks/script/<chn_id>` runs `messaging.provider.callback:<slug>` with the raw request (`method`, `headers`, `body` text, `query`) and the connection. The script verifies the signature (`utils.verifyHmac`, its secrets) and returns `{events: [{providerMessageId, status: "delivered" | "bounced" | "complained" | "opened" | "clicked" | "unsubscribed", ts?, bounce?: "hard" | "soft"}], response?: {status, body}}`; Ket maps the events to `deliveries` rows and suppressions exactly as for built-in callbacks. Timeout 2 s / 10 s; an error or timeout answers 500 so the provider retries. Without a callback handler the endpoint answers 404.
- **JS and Elixir alike**: both runtimes register through the same catalog (Elixir lists the ids and the definition in `hooks/0`, 03 §13), so an Elixir provider may call Swoosh or Finch directly while a JS provider uses `net.fetch`. JS support costs nothing extra (same hook family, `net.fetch` already exists), so it is in v1.

As built (Milestone G, #213, `Ket.Messaging.ScriptProviders`): the definition rides on the send registration as hook option `provider` (`{label, configSchema?, channel?: "email"}`; the JS shim's `messaging.provider(slug, def).send = …` merges it in, Elixir lists `{"messaging.provider.send:<slug>", provider: %{label, config_schema}}` in `hooks/0`); the manifest refuses a send hook without it, the option anywhere else, a slug outside `[A-Za-z0-9_.-]{1,64}` and `.background` ids, and warns on a callback without a send handler. Both families are sync-only, `max_handlers` 1, fail-closed, never cached (03 §6.4), with every bridge op except `messages.send`. Availability is read from the env's installed handler registry, so `channels.providers` lists a provider (`source: "script"`, `script`, `callbacks` true when a callback handler is deployed, `config_schema` = its `configSchema` plus Ket's `rate_per_s`) exactly while a deployment has its send handler. `channels.connect` validates `config` against the schema with the integration schema subset (`Ket.Integrations.Schema`), a `ket-secret` field must be a secret name and `secrets` must be empty. A deploy check (`Ket.Scripts.Deployments` `deploy_checks`) refuses with `conflict` a script registering a `messaging.provider.*` slug another script of the env already handles. A send without a deployed handler, a throw, a timeout and an invalid result are all `retry`; `rejected` with `suppress` adds the delivery's hashed address to the env's suppressions; `costMicros` lands in `message_deliveries.cost_micros`; `retryAfterMs` is advisory (the delivery job's backoff applies) and callback event `ts` is not used. A `bounced` event without `bounce` counts as soft. The callback endpoint refuses a non-UTF-8 body (the hook gets text), answers the hook's `response` as `text/plain` when it sets one, else `{events, applied}`. `channels.test` works for script connections (no user in the ctx). Elixir hooks read a secret's plaintext with `Ket.Hooks.API.secret(api, ref_or_name)`. Tests: an Elixir provider and a JS provider on workerd against `FakeESP`, never a real ESP.

Email compliance is built in: every marketing email carries `List-Unsubscribe: <https://…/p/v1/u/<token>>, <mailto:…>` and `List-Unsubscribe-Post: List-Unsubscribe=One-Click` (RFC 8058; Gmail and Yahoo require one-click unsubscribe for bulk senders — [Customer.io notes](https://docs.customer.io/messaging/channels/email/deliverability/custom-unsubscribe-links/)). The one-click POST is processed synchronously (the opt-out is committed before the 200). `marketing` templates must contain `{{ ket.unsubscribe_url }}` and a postal-address footer (CAN-SPAM); both are validated at save.

### 11.5 Templates

- Language: Liquid via `solid` 1.x (strict parsing, MIT; [hex](https://hex.pm/packages/solid/1.0.0/files)). Unknown variables are render errors in previews and test sends and render empty (and are counted) in production.
- Email markup: MJML compiled to HTML via the `mjml` package (Rust `mrml` NIF, precompiled binaries; [hexdocs](https://hexdocs.pm/mjml/readme.html)) **[verify the precompiled NIF targets cover our Docker base (glibc/musl, arm64)]**. When the NIF cannot load on a target, `templates.capabilities` reports `mjml: false`, MJML templates are rejected at save with `template_invalid` (reason `mjml_unavailable`) and raw-HTML templates still work; the editor switches to the raw-HTML mode.
- Locales: per-locale content, chosen by `user.props.$locale` → device locale → default locale.
- Variables schema (`vars_schema`) declared per template; journeys, `messages.send` callers and scripts are checked against it.
- Preview (`templates.render_preview` for a chosen user, a chosen locale and sample `vars`/`event`) and test send (`templates.send_test`, only to the member's own address).
- Validation at save (both sources): Liquid parses, MJML compiles, every variable resolves against §11.5.2 and `vars_schema`; `marketing` email templates must contain `{{ ket.unsubscribe_url }}` and the postal-address footer `{{ ket.postal_address }}` (CAN-SPAM).
- Parsed templates are cached in ETS by `(template_version, locale)`; rendering is per message (target ≤ 1 ms for a 50 KB email).
- **Dashboard editing** (08): code plus live preview. Monaco with Liquid-in-MJML / Liquid-in-HTML highlighting and completion of the §11.5.2 namespace, a preview pane per locale (desktop/mobile width, plain-text tab), the user/vars picker for preview data, validation markers from the save check, and "Send test". Repo templates open read-only with "Edit in the repo browser" (03 §21, 08 §13).

#### 11.5.1 Template sources: stored or repo (R-28)

- `source: 'stored'` (default): content lives in `message_template_versions`; each save is a new immutable version; journeys pin the version at publish.
- `source: 'repo'`: content lives in the project's git repository (03 §21) as plain files referenced by path in `repo_paths`: `.mjml` (MJML), `.html` (raw HTML), `.txt` (text part), `.json` (in-app content or a webhook/Slack/Discord body). A file may start with front matter (`---` / `subject:` / `preheader:` / `---`); the subject and preheader are Liquid too. Paths are resolved in the commit an env runs: `refs/ket/deployed/<env>` (the head of `env/<env>` once its deploy request is approved). So the content is pinned per deploy: a push to `env/staging` changes what staging sends, production keeps its commit until its own deploy.
- On every ref update that moves an env's deployed commit (03 §21.4 step 2), changed `templates/**` paths referenced by repo templates are validated like a save (Liquid, MJML, variables, CAN-SPAM for marketing); a failure fails the push (`ng <ref> template invalid: templates/welcome/en.mjml: <first error>`). A valid new blob set becomes a new `message_template_versions` row (`content.source = 'repo'`, commit, blob shas) and the env's current version of that template moves to it. Deliveries record that version, so every send stays traceable to a commit.
- Journeys that use a repo template follow the env's deployed commit (the deploy is the pin) instead of a version frozen at publish.
- Preview, validation and test send work the same for both sources; the preview of a repo template can also render a given branch or commit (`templates.render_preview {ref}`).

#### 11.5.2 Template variables (R-28)

Templates see the same data a JS script's ctx would have about the recipient, built by the same code: `Ket.Messaging.Templates.Context` calls the script ctx builder (`Ket.Scripts.HookUser` and the ctx assembly of `Ket.Scripts.Dispatch`), so names and shapes match 03 §7. Objects that come from the script ctx keep its camelCase names; Ket's helpers under `ket.` are snake_case.

| Variable | Content |
|---|---|
| `user` | the recipient: `id` (`usr_`), `appId`, `anonymousId`, `verified`, `createdAt`, `lastSeenAt`, `props` (customer properties verbatim; the recipient's own PII is visible to their own message), `counts` (the trigger event plus the names in `vars_schema.event_counts`), `devices`, `cohorts` (keys of the in-memory cohorts the user is in), `kv` (only keys listed in `vars_schema.kv`; `$`-reserved keys never) |
| `traits` | Ket-derived person traits: `locale`, `timezone`, `country`, `lifecycle` (§12.4 segment), `initialUtm`, `latestUtm` |
| `event` | the event that triggered the message (journey trigger, `wait_until` match, or the `event` given to `messages.send`): `name`, `ts`, `props`; `null` for broadcasts |
| `vars` | enrollment vars (trigger props, `setVar` values from scripts and `messaging.beforeSend`), or the `vars` of `messages.send` |
| `nodes` | journey only: `nodes.<id>.output` of earlier custom nodes (§11.1.1) |
| `journey` | journey only: `key`, `version`, `node`, `enrollmentId` |
| `flags` | `flags.<key>`: the flag's value evaluated for the recipient (server locality allowed); only keys the template references are evaluated (found in the Liquid AST at save); exposures are logged with source `message` |
| `offers` | the recipient's active offers by key (`value`, `kind`, `expiresAt`); `offer` = the offer granted by the preceding `grant_offer` node, if any |
| `project`, `env` | `project.{id, slug, name, timezone}`, `env.{id, slug, kind}` |
| `config` | the env's config vars (03 §11; non-secret by definition) |
| `message` | `channel`, `category`, `topic`, `templateKey`, `templateVersion`, `deliveryId` |
| `ket` | `unsubscribe_url`, `preferences_url` (§11.8), `postal_address` (env setting), `referral_url` (the default referral program, §14.1) |
| `locale`, `now`, `tz` | the chosen locale, the render time (ISO 8601 UTC) and the recipient's IANA time zone (`$timezone`, else the project's) |

Not exposed: secrets (no `secrets` object; a `secrets.ref` URL in content is never substituted), other users (no lookups, no cohort member lists), connectors and app DBs, events other than the trigger, AI calls, KV keys outside the allowlist, script invocation internals (`invocation`, `log`, model and client registries).

Filters: the standard Liquid filters of `solid`, plus `date: "<strftime>", tz?` (defaults to `tz`), `money: "<ISO 4217>"` (minor units or micros with `unit: "micros"`, locale-formatted), `number` (locale grouping), `json` (JSON-encode), `utm: "<campaign>"` (append UTMs to a URL unless it has some), `track_link: "<lnk slug>"` (a tracked short link, §14.2), `notrack` (exempt a URL from click rewriting), `raw` (no escaping).

Escaping:
- HTML and MJML bodies: every `{{ }}` output is HTML-escaped unless `| raw` is the last filter. Save-time validation warns on `raw` applied to `user.*`, `event.*` or `vars.*` (end-user controlled).
- `href`/`src` values built from variables must be `http(s):` or `mailto:` URLs, else they render as `#` (no `javascript:`).
- Subject, preheader and headers: not HTML-escaped, but CR/LF and control characters are stripped (no header injection).
- Text parts: no escaping. JSON bodies (webhook, Slack, Discord, in-app content): every output is JSON-string escaped; `| json` emits a JSON value.
- Links: after rendering, `<a href>` URLs are rewritten to signed click URLs (step 10) except `notrack` ones and `ket.unsubscribe_url`/`ket.preferences_url`.

As built (Milestone G, #211, `Ket.Messaging.Templates`): migration `create_message_templates` (`message_templates`, `tpl_`, project level; `message_template_versions` keyed `(template_id, version)` with `content`, `compiled` and, for repo versions, `digest` = sha256 over the paths and blob ids, unique per template). Stored content is `{default_locale, locales: {<locale>: {subject, preheader, mjml | html, text, json}}}` (email: `subject` and `mjml` or `html`; Slack/Discord: `text`, `subject` as the title; webhook: `json`, `subject`; in-app: `json`; at most 50 locales, 512 KiB per part). MJML is compiled once at save (`mjml` 6.0.0 NIF, precompiled for x86_64 and aarch64 on glibc and musl, NIF 2.15/2.16, so the Docker bases are covered; `config :ket, Ket.Messaging.Templates.MJML, available: false` forces the fallback); `compiled` keeps the HTML with its Liquid. `repo_paths` is `{default_locale, locales: {<locale>: {body, text?}}}`, the body's extension picks the part (`.mjml`, `.html`, `.json`, `.txt`), front matter is `subject:` / `preheader:` lines (values may be quoted); a repo version records `created_by: git:<commit>`, `content.commit` and `content.blobs`. The push check is a `Ket.Scripts.GitDeploy` tree check (`config :ket, Ket.Scripts.GitDeploy, tree_checks: [...]`) on every update of `env/<slug>`; a template whose files are not in the commit is skipped. Added: Op `templates.validate` (the save check without saving, the editor's markers); `templates.get {env_id}` reads the version an env's deployed commit holds; `templates.render_preview {content}` renders unsaved content (version 0); `templates.send_test` for webhook/Slack/Discord goes to the connection's target, in-app has none. `vars_schema` is the `Ket.Flags.Schema` subset plus `kv` and `event_counts` name lists; `Ket.Messaging.Send` checks a template send's `vars` against it (`invalid_input`, field `vars`), takes the template's category and topic, and a render failure records `failed:render_error`. Liquid `render` tags (partials) are refused. Unknown variables in sends render empty and emit telemetry `[:ket, :messaging, :template, :unknown_vars]`. Marketing email gets `List-Unsubscribe` and `List-Unsubscribe-Post` headers. The env messaging setting `postal_address` backs `{{ ket.postal_address }}`. Click tokens carry the delivery id, link index and URL under an HMAC (key derived from `secret_key_base`), so `GET /l/v1/c/<token>` redirects without a lookup and moves the delivery to `clicked`; without `KET_PUBLIC_URL` links are not rewritten. Parsed templates are cached per node in Cachex by `(template, version, locale, part)` (10k entries).

### 11.6 In-app messages and surveys

`in_app_messages.spec`:

```json
{ "trigger": { "event": "$pageview", "where": "ctx.path.startsWith('/billing')" },
  //  or {"screen":"Paywall"} | {"flag":"new-checkout","variant":"on"} | {"manual":true}
  "audience": "inCohort('trial_users') && user.props.plan == 'free'",          // server KEX, evaluated by Ket
  "content": { "title": "…", "body": "…", "image": "att_…",
               "buttons": [ {"label": "Upgrade", "action": {"type": "url", "url": "/upgrade"}} ], "theme": "auto" },
  //  kind 'custom' → arbitrary JSON handed to the app's own renderer
  "survey": "srv_…",                                                           // kind 'survey': places this survey; questions, targeting and cooldown stay in Ket.Feedback
  "frequency": { "max_impressions": 3, "per_ms": 604800000, "min_gap_ms": 86400000, "dismiss_forever": true },
  "priority": 50, "delay_ms": 2000, "variants_flag": "paywall-copy" }          // A/B content via a multivariate flag
```

Delivery: Ket evaluates eligibility (`audience`, schedule, caps from User Store `$iam.<key>` counters) in `/f/v1/evaluate` (`include:["messages"]`) and on the client stream (a `message` event when eligibility flips). The SDK evaluates the **trigger** locally (event / screen / URL match). Trigger `where` is KEX restricted to `ctx`/`device`/`app` variables, so the browser SDK can run it with a micro-evaluator (≤ 1.5 KB gz, lazy-loaded with the renderer). Impressions, clicks and dismissals are events `$message_shown`, `$message_clicked`, `$message_dismissed`; the server increments caps on `$message_shown`. Journey `in_app` nodes push into a per-user inbox (`$inbox` KV list, ≤ 20 entries, with TTL) delivered the same way. Surveys keep Milestone E's own targeting and delivery (06 §3.5: `surveys.*` state with KEX `when`, percentage and cooldown, served through `/f/v1/evaluate` `include:["surveys"]`). The in-app `survey` kind only **places or triggers** a `srv_`: it shows that survey at the message's trigger, a journey `in_app` node can put it in the inbox, and the survey's own cooldown and answered-once rules still apply. Both paths use one SDK renderer (the survey UI inside `@ket/js/in-app`); responses are `ket.feedback` items with `source = "survey"`, owned by Feedback.

Renderer: `@ket/js/in-app` lazy chunk (≤ 15 KB gz, Shadow DOM so no CSS leaks either way, keyboard-accessible, focus trap for modals, honors `prefers-reduced-motion`), React host component in `@ket/react` (`<KetInAppHost/>`), native components in the native mobile SDKs as they ship (Android first, then iOS, OD-11).

As built (Milestone G, #214, `Ket.Messaging.InApp`): migration `create_in_app_messages` (`iam_`, env level, unique `(env_id, key)`) adds `compiled`: the KIR of `audience` and of the trigger `where` (with its regex table), compiled once at write. Statuses `draft` → `live` ⇄ `paused` → `archived`; every change bumps `version` and tells open client streams. Validation (`Ket.Messaging.InApp.Spec`): the trigger is exactly one of `event`, `screen`, `url` (a path glob, `*` any run; added), `flag`+`variant` or `manual`; `where` compiles against `ctx`/`device`/`app` and must stay inside the opcodes the SDK micro-evaluator runs (`v has list` comparisons, arithmetic, `and or not ?:`, `fn` string methods, `re`, `exists`/`all`); `content.image` and button URLs are http(s) or root-relative (an `att_` image is not taken yet), ≤ 3 buttons with action `dismiss`, `url` (`new_tab`) or `event` (not a `$` name), a tooltip needs `content.anchor` (CSS selector); kind `survey` resolves `survey` (id or key) to the `srv_`; added `category` (`marketing` default, or `transactional`) and `variants` (content overrides per variant of `variants_flag`). Eligibility, in order: window (`starts_at`/`ends_at`), `frequency` from `$iam.<key>` (`n`, `last`, `recent` impression times, `dismissed`, `clicked`), marketing consent (as Send step 3: `user.props.$marketing_opt_out` true skips, false passes, unset follows the consent mode of the request's `geo.country`, so only `opt_out` regions are served; topics are not checked) and the env's `in_app` caps (§11.3, `Ket.Messaging.Caps`, reserved on `$message_shown`), `audience`, then for kind `survey` the survey's own active state, targeting and cooldown (`Ket.Feedback.Surveys.place/4`; `$message_shown` starts its cooldown). At most 20 served, highest `priority` first. Identity: the caller is served when verified (user token or sk) or anonymous-only; a claimed `appId` without proof gets `[]`, and its events change no state (the `Ket.Feedback.Surveys` rule). Wire form (`/f/v1/evaluate`, the stream, `in_app.evaluate`): `id key version kind priority delayMs trigger content` with `trigger.where` as KIR plus `trigger.regex`, and `variant`, `survey`, `surveyDef` (the survey's wire form), `dismissForever` (`frequency.dismiss_forever`) when set. The client stream body takes `include:["messages"]` and then sends a `message` event per change, the wire form with `eligible: true` for a new or changed version and `{id, eligible: false}` when one drops out, recomputed on `iam:<env>` changes, the user's `$iam.`/`$inbox` writes (now notifying keys) and flag changes. The inbox (`$inbox`, ≤ 20 entries `{key, at, expires_at, read}`, TTL 30 days default) is served by `include:["inbox"]` (added; archived messages and unplaceable surveys are left out) and changed by `$message_shown`/`$message_dismissed` with `$inbox: true` (read / removed). `$message_*` events are applied after the ingest ack by a `Ket.Ingest.FanOut` observer (config `observers`), idempotent per event uuid; imports are skipped. Added Ops: `in_app.evaluate` (dry run for a context, trusted), `in_app.inbox_add` (`messaging:send`, confirm always for agents; what a journey `in_app` node will call) and `in_app.inbox_get`. SDK: `ket.messages` (`onMessage`, `show`, `open`, `inbox`, `eligible`, `refresh`, `shown`, `clicked`, `dismissed`; option `messages: {auto, colorScheme, container, theme, survey}`); the chunk `@ket/js/in-app` holds the manager, the renderer (theme through `--ket-iam-*` CSS variables) and `kir-lite.ts`; one message is on screen at a time and each version shows once per page; a `dismissForever` dismissal is also kept in localStorage (`ket_iam_dismissed`, per user), since without analytics consent the edge drops `$message_dismissed`. Changing a `live` message with `in_app.update` also needs `messaging:send`. F17 is a harness only: `bench/k6/flags_eval_messages.js` (never run in CI).

### 11.7 Offers

As built (Milestone G, #119, `Ket.Growth.Offers`): kinds `percent_off` (0..100), `amount_off_micros` (whole, >= 0), `trial_days` (1..3650) and `custom` (a JSON object value); `constraints` keys `min`, `max`, `default_ttl_ms`, `max_active_per_user` (active offers of any key, this one included) and `eligible` (KEX over the flag context, User Store and profile filled). A grant is `granted`, `exists` (an active grant is kept unless `replace`) or `ineligible`. Expiry is the User Store entry TTL, swept by the User Store sweeper: no `OfferSweep` job. A redeemed grant keeps its TTL (an untimed one 30 days). Events `$offer_granted` / `$offer_redeemed` / `$offer_revoked` carry `offer`, `source`, `value` and are sent only for users with an app user id. Ops added beyond §16: `offers.get`, `offers.archive` (no new grants; existing ones stay) and `offers.stats` (grant to redeem per offer and source). `include: ["offers"]` serves a pk only client-visible grants, and only to a verified or anonymous-only caller; KEX `user.offers` is the unredeemed grants as key => value.

Definitions live in `offers`; grants live in the User Store at `$offer.<key>` = `{value, grantedAt, expiresAt, source: "script:scv_..|journey:jrn_..|api", redeemedAt?}`. A grant checks `constraints` (value range, `max_active_per_user`, `eligible` KEX). Read: `/f/v1/evaluate` with `include:["offers"]` (pk sees only offers marked client-visible), or server SDK `ket.offers.active(user)` (Op `offers.list_active`). Redeem: server SDK `ket.offers.redeem(user, key, {orderId})` (Op `offers.redeem`, sk only; CAS, so a double redemption fails) → `$offer_redeemed` event. Expiry is applied lazily at read, plus a daily sweep job for KV hygiene. Reporting: grant → redeem conversion per source.

### 11.8 Preference center (OD-51)

Ket hosts the preference center: `GET /p/v1/prefs/<token>` renders a small server-side page (Phoenix template, no SPA, works without JS) listing the project's subscription topics per channel with toggles and "unsubscribe from all"; `POST` saves and commits before responding. `<token>` is an HMAC over `{env, usr, exp}` (90 d), embedded in every marketing message as `{{ ket.preferences_url }}`; no login. The page uses the project name and an optional logo and accent color from env settings. Apps that want their own page use the same Ops through the app API: `subscriptions.get_user` / `subscriptions.set_user` (source `api`).

As built (Milestone G, #118, `KetWeb.Preferences`): the pages are plain HTML from the plug (no Phoenix template, no script; CSP `default-src 'none'`, `no-store`, `noindex`), served on the `edge` role like click links. The preference form posts `s[<topic>][<channel>]=1` per checked box; saving records every shown topic and channel (checked `opted_in`, else `opted_out`, source `preference_center`) in one transaction. Region defaults show as unchecked boxes for users who need an opt-in. "Unsubscribe from all" opts out of every topic and channel and adds a `user_unsubscribes` row (env, user): every marketing send is then `suppressed` with reason `unsubscribed` (send pipeline step 4, also for sends without a topic) until the user opts in to any topic (page, `subscriptions.set_user`, which also takes `unsubscribe_all: true | false`; `subscriptions.get_user` returns `unsubscribed_all`). One-click unsubscribe is `/p/v1/u/<token>`: a GET only shows a confirmation (mail scanners open links); a POST unsubscribes synchronously and answers a mail client's `List-Unsubscribe=One-Click` body with an empty 200. Its token may carry the message's topic (`{env, usr, exp, topic}`; `{{ ket.unsubscribe_url }}` adds the send's topic), and then only that topic is left on all its channels; without a topic (or a topic since deleted) it is "unsubscribe from all". Branding: `messaging_settings` `preference_center: {logo_url (https), accent_color (#rrggbb)}`; button text is black or white by the accent's luminance, and the default accent follows the light/dark scheme.

### 11.9 Journey builder (R-28)

The builder is a **free canvas** on `@xyflow/react` 12.x: members drag nodes from the palette (built-in node types plus the env's custom nodes, §11.1.1), place them anywhere and wire ports to inputs by hand. There is no forced auto-layout; positions are saved per node (`canvas: {x, y}` in the draft graph) and survive reloads. Following `apps/web/DESIGN.md`:
- menus grow from their trigger (the palette from the "+" button or a dragged-out edge, the node menu from the node), with no centered modal pickers;
- selecting a node opens its **settings side sheet** (template picker with preview for `send`, KEX editor for `branch`, the schema-generated form for `custom` nodes, with binding chips for variables);
- keyboard: arrows move the selection, `Enter` opens the sheet, `Delete` removes, `Cmd/Ctrl+C/V/D` copy, paste and duplicate, `Cmd/Ctrl+Z` undo, `/` opens the palette, `F` fits the view;
- **Tidy up** (one action, undoable) runs a layered left-to-right layout (`@dagrejs/dagre` **[verify version]**) once, on demand; it never runs by itself;
- validation errors from `journeys.validate` appear on the nodes and ports they concern; unwired ports are drawn open;
- live stats per node and port overlay the canvas for published versions; test-mode runs open the execution view (input/output per node, §11.1.1).

As built (G leftovers, #215): `@xyflow/react` 12.12.1 and `@dagrejs/dagre` 3.1.3. The draft graph is the one source of truth (`apps/web/src/lib/journeys.ts`, pure edits); React Flow nodes are derived from it. The trigger card's position lives in a builder-only top-level `canvas: {trigger: {x, y}}` (the engine ignores it like node `canvas`). The draft autosaves 800 ms after the last edit through `journeys.update_draft` with `expected_rev`; a conflict offers a reload. `journeys.validate` runs on the same debounced draft, `journeys.stats` (toggle) on the live version, and Test (`journeys.test_run`, polled every second until it ends) highlights the visited nodes and edges and opens the run in the execution view. Undo keeps 100 steps; a drag is one step; sheet edits of one field within a second merge. Keys add `Mod+Shift+Z`/`Mod+Y` redo, `Mod+A` select all and `Shift`+arrows (40 px; arrows move 8 px). An edge dropped on empty canvas opens the palette there and wires the new node. Publish needs a saved draft without errors and shows `journeys.publish` `dry_run` (audience, entries per day) first.

Open questions — none (preference center: Ket-hosted, OD-51; send-time optimization: later, §1).

Risks
- SQLite family + journeys: each step is an Oban job plus a row update; at ~300 steps/s (F13) large broadcasts are slow. Documented; broadcasts show an ETA computed from audience size.
- Deliverability depends on the customer's provider reputation and sending domain; Ket never sends from a domain of its own.

---

## 12. Frequency caps, quiet hours, consent, lifecycle segments

### 12.1 Frequency capping (`Ket.Messaging.Caps`)

Config (env settings, overridable per journey/template):

```json
{ "caps": [ {"channel": "email", "category": "marketing", "max": 3, "per_ms": 604800000},
            {"channel": "*",     "category": "marketing", "max": 1, "per_ms": 14400000},
            {"channel": "in_app","category": "marketing", "max": 2, "per_ms": 86400000} ],
  "on_cap": "drop" }                                   // or "defer"
// a cap uses `per_ms` (rolling) or `"window": "minute|hour|day|week|month|year"` (calendar-aligned, 01 §4.9), e.g. {"channel":"email","category":"marketing","max":10,"window":"month"}
```

State: per-user counters in the `Ket.Shard` owner partition, key `{env, usr, :cap, channel, category}` → a ring of 32 day-buckets plus 24 hour-buckets of counts, and one counter per calendar window in use (`minute` windows use a sparse 60-bucket ring; `week`, `month`, `year` are single counters keyed by window start, 01 §4.9). `check_and_reserve` is one owner call: sum each window, compare with every applicable cap, increment if allowed, return a reservation id; a failed provider send releases it. Owner serialization makes it race-free. Counters flush to the app DB with the shard's batched writes (01 §7.3). p99 ≤ 2 ms (P14).

As built (Milestone G, #116): the owner state is the persisted shard field `:mc`, per `{channel, category}` the send times (ms) of the newest sends (at most the largest applicable `max`, none older than a year) instead of bucket rings; it is exact for rolling and calendar windows and serves `"*"` caps by summing channels. A capped send gets the earliest time every violated cap allows another send (`{:capped, retry_at_ms}`). Caps apply to marketing sends only (§11.3); per-journey and per-template overrides come with journeys and templates. A cap check that fails (shard unavailable) defers the send by a minute instead of sending.

### 12.2 Quiet hours (`Ket.Messaging.QuietHours`)

Env setting `{"channels": ["slack","discord"], "from": "21:00", "to": "08:00", "fallback_tz": "<project tz>"}` (default `channels: []`; push and SMS join the default list when they ship, R-28). User time zone comes from profile `$timezone` (IANA, captured by SDKs), else the fallback. `next_allowed(now, tz)` uses the `tz` library **[verify; alternative `tzdata`]**. Email has no quiet hours by default. Deferred sends get +0–10 min jitter so 08:00 is not a burst.

### 12.3 Consent-aware sending

Consent has two levels and no new dimension (R-28):
- **Purpose** (built, `Ket.Compliance.Consent`, 06 §5.3): the per-event consent bits `analytics`, `marketing`, `personalization`, `replay`, `ai_logging`, enforced at the edge by region mode, and the profile flag `$marketing_opt_out` that the edge sets when a user denies `marketing` by choice (a recorded state or GPC) and clears on a later grant. A marketing send needs the user's last recorded `marketing` purpose to be granted (or the region mode to default it on) **and** `$marketing_opt_out` not set. Open/click tracking needs `analytics` (without it links are not rewritten and no pixel is added).
- **Channel**: per-channel opt-in/out is the subscription topics (`user_subscriptions`, topic × channel), set by the preference center, one-click unsubscribe, the app API or the SDK. There is no per-channel consent bit.
- Lookups go through `Ket.Compliance.consent?(env, usr, purpose)` over the shard's cached profile (no app DB on the send path). Region defaults: for users whose `geo.country` is in an `opt_in` region of the consent config (EEA, CH, GB, BR by default), or when the env setting "opt-in required everywhere" is on, topics default to `opted_out` until an explicit opt-in (double opt-in email flow optional per topic).
- There is no `ads` purpose; ad audience sync (later, OD-52) will gate on `marketing` unless Compliance adds a purpose then. CRM sync (§14.3) is the customer's own processing and is not gated by `marketing`, but it carries `$marketing_opt_out` as a property and propagates DSR deletes.

### 12.4 Lifecycle segments

Built-in dynamic cohorts created per env on first use (the Cohorts plan owns the definitions; this plan specifies them):

| Segment | Default definition (editable) |
|---|---|
| `$new` | first seen ≤ 7 d ago |
| `$activated` | did the env's activation event (setting) within 7 d of first seen |
| `$engaged` | active on ≥ 3 distinct days in the last 14 d |
| `$at_risk` | was engaged in the previous 28 d window, ≤ 1 active day in the last 14 d |
| `$dormant` | no activity for 30–90 d |
| `$resurrected` | active today after ≥ 30 d inactive |
| `$churned` | no activity for > 90 d |

Entry/exit events (`$cohort_entered` / `$cohort_exited` with `$cohort` and `$cohort_key`) are emitted by cohort materialization for every dynamic cohort whose membership diff a journey trigger, wait or exit watches (or that has `emit_events: true`), at most once per user per refresh; they trigger journeys (for example a win-back journey on `$at_risk`). The segment a user is in is exposed as the person trait `$lifecycle` (templates: `traits.lifecycle`; CRM sync: a selectable property).

> As built (Milestone G, #217): cohorts gain an optional `key` (unique per project; `$cohort_key`, the `cohorts.entered:<key>` / `cohorts.left:<key>` hook key, falling back to the `coh_` id; `$…` keys are the built-ins) and `emit_events`. A dynamic cohort is watched when `emit_events` is on or a script handles its hooks (journey watchers set `emit_events` until journeys add their own check); its diff against the previous run (none on the first run) is computed just before the run writes, then gives `$cohort_entered` / `$cohort_exited` (`$cohort`, `$cohort_key`, `$cohort_name`; server ingest, deterministic uuid per cohort, version, user and kind) for members with an app user id, and the always-durable hooks for every member. The seven segments are `$`-keyed dynamic cohorts the 15-minute cron creates in every project (definitions editable, key fixed, not deletable), built on new `activity` rules (distinct days with any event in a window that ends `offset_days` ago; `first` = first seen) and a `behavior` `first_seen_within` rule; activity leaves out `$cohort_*` events. Defaults chosen: the activation event is `$identify`; `$at_risk` = ≥ 3 active days in the 28 days before the last 14 and ≤ 1 in the last 14; `$resurrected` = active today, none in the 30 days before, some activity earlier. `$lifecycle` is a user property (value without `$`) written by each env-wide run for changed users only, one segment per user in the order resurrected, new, at_risk, engaged, dormant, churned, activated; users in none have it unset.

Decided: quiet hours do not apply to in-app messages (they show only while the user is using the app).

Open questions — none.

Risks
- Wrong or missing `$timezone` sends messages at night. Fallback is the project time zone; SDK auto-capture is on by default.

---

## 13. Attribution, UTM, web/landing analytics

### 13.1 Capture (SDK + ingest; this plan defines the properties)

The browser SDK, on each page load with a new URL, parses `utm_source, utm_medium, utm_campaign, utm_term, utm_content, utm_id`, click ids `gclid, gbraid, wbraid, fbclid, msclkid, ttclid, li_fat_id, twclid, rdt_cid`, and `ket_ref` (referral) into properties on `$pageview` and `$session_start` (`$session_utm_*`). Ingest enrichment (cross-dependency) adds `$referrer`, `$referring_domain`, `$channel_type`, and maintains person properties `$initial_utm_*`, `$initial_referring_domain`, `$initial_channel_type` (set-once) and `$latest_*`.

`$channel_type` is the built `Ket.Query.Channels` classification (02 §3.6: GA4-style default channel group computed at query time, so a list change reclassifies history without a backfill). R-28 adds one rule, **AI Assistant**, before `Organic Search` and `Referral`: referring domain or `utm_source` brand in chatgpt.com, chat.openai.com, perplexity.ai, gemini.google.com, claude.ai, copilot.microsoft.com, deepseek.com, meta.ai, grok.com, you.com, phind.com (list version 2). Perplexity moves from the search list to this one. The classification is not editable per project in v1 (no `channels.json`); a project-editable list is later.

Mobile: SDKs accept install-referrer / deep-link parameters (`ket.attribution.setCampaign({...})`); automatic install attribution is later.

As built (Milestone G, #119): `Ket.Query.Channels` list version 2 adds AI Assistant as rule 11 (referring domain or `utm_source` host in the list above, `www.` stripped, or a `utm_source` brand chatgpt, openai, perplexity, claude, gemini, copilot, deepseek, grok, phind). The browser SDK sends `ket_ref` as the set-once person property `$referred_by`; `setCampaign` and install attribution are not built.

### 13.2 Attribution reports

Conversion = goal event (+ KEX filter). Touchpoints = sessions with a non-Direct `$channel_type` (or with UTM) inside the lookback window (default 30 d) before the conversion, per `usr_`. Models: first-touch, last-touch, last non-direct (v1); linear, position-based 40/20/40, time-decay with 7 d half-life (later). Implemented as a `Ket.Query` template (cross-dependency) of this shape:

> R-41b: linear, time-decay and position-based are built in G with the attribution explorer (22 §10.5, #540–#541); 22 wins where it differs.

```sql
SELECT t.2 AS channel, t.3 AS campaign,
       sum(credit)                 AS conversions,
       sum(credit * c_revenue)     AS revenue_micros
FROM (
  SELECT c.user_id, c.revenue AS c_revenue,
         arrayFilter(x -> x.1 >= c.ts - toIntervalDay({lookback:UInt16}) AND x.1 <= c.ts, tp.tps) AS touch,
         {model_credit_fn}(touch) AS credits                  -- last-touch: [0, …, 0, 1]
  FROM conversions AS c
  ANY LEFT JOIN (SELECT user_id, groupArray((ts, channel, campaign)) AS tps
                 FROM touchpoints GROUP BY user_id) AS tp USING (user_id)
)
ARRAY JOIN touch AS t, credits AS credit

As built (Milestone G, #119, `Ket.Query.Attribution`, Op `attribution.report`): a conversion is a goal (an event name or a `$pageview` path glob, as web analytics goals) in the range, per canonical user; touchpoints are the user's sessions (bots excluded) started within `lookback_days` (1..90, default 30) before it, Direct ones included, so first and last touch can be Direct while `last_non_direct` skips them (with only non-Direct touches last touch and last non-direct would be the same model). A conversion without a touch is credited to Direct. One statement credits all three models through `argMinIf` / `argMaxIf` and an ARRAY JOIN, not the `{model_credit_fn}` array shape. Rows group by `channel`, `campaign`, `source`, `source_medium` or `channel_campaign`; revenue is the sum of the conversion events' numeric `revenue_property` (default `revenue`, no currency conversion).
GROUP BY channel, campaign
```

### 13.3 Landing-page / campaign analytics

As built (Milestone G, #119): Ops `campaigns.report` (per UTM campaign x channel of the sessions started in the range, conversions and revenue attributed by `model`, default `last_non_direct`) and `landing_pages.report` (per entry page x channel), both on the web analytics session table (`Ket.Query.Web`). The link auto-tagging belongs to the send pipeline (#116).

Built on the analytics plan's web analytics: a **Campaigns** dashboard (UTM campaign × channel → sessions, visitors, bounce rate, goal conversions, attributed revenue), **Landing pages** (entry `$pathname` × channel → conversion rate), and UTM auto-tagging of journey/broadcast links (`utm_source=ket&utm_medium=<channel>&utm_campaign=<journey key>&utm_content=<node>` unless the link already has UTMs).

Open questions — none (ad spend import and ROAS are later, OD-52).

Risks
- Ad blockers strip click ids and block analytics hosts; mitigated by serving ingest from the customer's own hostname (01 §1; one hostname for ingest and AI proxy, OD-86).

---

## 14. Referrals, tracked links, CRM and audience sync

### 14.1 Referrals

- `ket.referrals.code(programKey)` (SDK, identified users) or the `referrals.code` Op returns a stable code per (program, user): 8 Crockford base32 chars from a CSPRNG, retry on collision.
- Share URL `https://<edge>/r/<code>` → 302 to `destination_url?ket_ref=<code>`. The edge path has no app-DB call: codes are cached per env in Cachex (1 h) after the first hit. A `$referral_click` event (IP hash, UA) goes to the WAL.
- The browser SDK stores `ket_ref` (first touch, 30 d) and sends `$referred_by` (set-once person property) on identify.
- When the referred user performs `conversion_event` within `window_days`, Ket emits `$referral_converted` `{program, referrer_usr, referred_usr}` after fraud checks (self-referral by same usr/device/IP hash; reward caps). Rewards are granted by a script hook (`events.trigger:$referral_converted`) or a journey triggered by that event; Ket does not hard-code reward logic.

As built (Milestone G, #119, `Ket.Growth.Referrals`): programs (`referral_programs`, `rfp_`) carry `rules` `window_days` (1..365, default 30), `max_rewards_per_referrer` and `block_same_device` (default true), and a status `active` / `paused` (a paused program's link answers 404). The redirect cache is per node in ETS keyed by code, an hour, dropped on every node when a program changes. `Ket.Growth.Jobs.ReferralConversions` (every 10 min) finds referred users by `properties.ket_ref` or `ket_ref=` in the event URL (no SDK storage needed), takes their first `conversion_event` within `window_days` of the first referred event, and records every outcome once in `referral_conversions` (`converted`, `self_referral`, `same_device`, `capped`), the dedupe and cap ledger; it reads from a per-program cursor with an hour of overlap. Fraud checks: the same canonical user, a shared `device_id` (shortcut: no IP-hash check, the ingest does not keep one per user). `$referral_converted` also carries `code` and `referrer_app_user_id`. Op `referrals.get_program` added.

### 14.2 Tracked links

`links.create` → `https://<edge>/l/<slug>` (7-char slug) → 302 with UTMs appended; each click emits `$link_click`. Links inside journey/broadcast messages are per-recipient signed tokens instead (`/l/v1/c/<token>`, HMAC over `{dlv, url_index}`), so the redirect needs no DB lookup; the URL list is stored with the template version.

As built (Milestone G, #119, `Ket.Growth.Links`): `tracked_links` rows have an `lnk_` id and a slug unique across the install (7 random base62 characters, or a custom 3-64 `[A-Za-z0-9_-]`); `utm` keys source, medium, campaign, term, content, id; optional `expires_at`. Ops `links.get` and `links.update` added; archived or expired links answer 404. `$link_click` (and `$referral_click`) use the cookieless daily visitor id of `Ket.Compliance.Cookieless`. The per-recipient signed `/l/v1/c/<token>` links belong to the send pipeline (#116).

Added (owner request, self-hosted redirects): Op `redirects.resolve` lets a customer's own server or edge function resolve a slug or referral code and record the click with the forwarded visitor (`Ket.Growth.Redirects`, shared with `/l` and `/r`); `links.settings_get`/`links.settings_update` set per-env `links_base_url`/`referrals_base_url` so Ket shows `<base>/<slug>` and `<base>/<code>`. Guide: `docs/guides/self-hosted-redirects.md`.

As built (owner request, click filters): env setting `link_filters` (UA substring or `/regex/`, IP/CIDR v4+v6, and preset allow-/blocklists; allow wins) is applied by `Ket.Growth.ClickFilters` in `Ket.Growth.Redirects` for `/l`, `/r` and `redirects.resolve` (`reason`, `rule`); filtered visits still redirect and are stored as `$link_click_filtered`/`$referral_click_filtered` (`links.stats.filtered`, `referrals.stats.filtered_clicks`); presets live in `Ket.Ingest.Bots`; Ops `links.filter_presets`, `links.filter_test`; per-link `click_filters` switch.

### 14.3 CRM sync (v1, R-28) and ad audience sync (later, OD-52)

One engine, `Ket.Messaging.Sync`, runs every `audience_syncs` row on its schedule (`Ket.Messaging.Jobs.AudienceSync`, unique per row). CRM sync (kind `crm`) is v1; ad audiences (kind `ad_audience`, below) are later.

**CRM sync run** (kind `crm`):
1. Read the cohort members (keyset pages of 1000 from Cohorts) with their match key (`email` or `app_user_id`) and the selected person properties; users without the match key are skipped and counted.
2. Diff against the last synced state in CH `ket.audience_sync_members` (`env_id, ts, sync_id, user_id, id_hash, props_hash UInt64, sign Int8`, `CollapsingMergeTree`): **adds** (new members), **updates** (members whose `props_hash` changed) and **removes** (left the cohort, or deleted by a DSR).
3. Write through the destination adapter in its batch size, rate-limited per destination (`config.rate_per_s`), and record the new state rows only for records the destination accepted. Per-record failures are kept in `last_result.errors` (≤ 20) and retried next run; a run with only failures for 3 runs marks the sync `failing` and raises an alert (`Ket.Alerts.notify`).
4. Membership is written as the sync's `membership.mode`: `property` (a boolean or multi-select field named `membership.name`), `list` (a static list or segment the adapter creates on the first run, id in `destination_ref`) or `tag`. `on_exit`: `unset` clears the property / removes from list or tag (default), `delete` deletes the remote record (only for records Ket created, tracked by `ket_created` in the state), `keep` leaves it.
5. A DSR delete removes the user from every sync on the next run (immediately for DSR-priority runs), by `on_exit = delete` semantics regardless of the setting, and the remote id is forgotten.

| Destination (`sync_destinations.kind`) | Auth | Records and membership | Batch / limits |
|---|---|---|---|
| `webhook` (generic reverse-ETL) | Standard Webhooks signature (secret in `secret_ct`), sent with `Ket.Webhooks.Deliver` | `POST` of `{sync, run, adds:[{match, user_id, props}], updates:[…], removes:[…]}`; the receiver applies it | ≤ 500 records per request; retries per `Ket.Webhooks.Deliver` |
| `hubspot` | private-app token (Bearer) | contacts by email: `POST /crm/v3/objects/contacts/batch/upsert` (`idProperty: email`); membership as a contact property or a static list (`/crm/v3/lists/{listId}/memberships/add|remove`) **[verify at build time]** | 100 per batch; 100 requests per 10 s per app **[verify]** |
| `salesforce` | OAuth 2.0 (refresh token or JWT bearer) on the instance in `config.base_url` | `Contact` or `Lead` upserted by an external-id field (`Ket_User_Id__c` or email) through sObject Collections (`PATCH /services/data/vXX.X/composite/sobjects/<Object>/<ExternalIdField>`); membership as a checkbox/picklist field or a Campaign membership **[verify]** | 200 per call; daily API quota shown on the sync page |
| `intercom` | access token (Bearer) | contacts by `external_id` or email (search, then create/update `POST /contacts`, `PUT /contacts/{id}`), custom data attributes; membership as a tag (`POST /contacts/{id}/tags`) **[verify]** | one record per call; ~1000 calls/min **[verify]** |
| `twenty` (open source CRM, [API docs](https://docs.twenty.com/developers/api-and-webhooks/api)) | API key (Bearer) on `config.base_url` (Twenty cloud `https://api.twenty.com` or a self-hosted host) | `Person` records; batch upsert through the GraphQL core API (`/graphql`, plural mutation), REST `/rest/people` for single reads; Ket creates its custom fields (`ketUserId`, membership field) on the first run through the metadata API (`/rest/metadata`) | ≤ 60 records per batch; 100 requests/min on Twenty cloud |

Each adapter implements the `Ket.Messaging.Sync.Destination` behaviour (`test/1`, `ensure_schema/2`, `upsert/3`, `remove/3`, `membership/4`). Tests run only against the mock CRM server (§21); no live CRM is called in CI. `sync_destinations.test` checks credentials and permissions with one harmless read.

As built (Milestone G, #120): `Ket.Messaging.Sync` is its own top-level Boundary (beside `Ket.Messaging`), job `Ket.Messaging.Sync.Jobs.AudienceSync` (queue `audience_sync`, cron tick every 15 minutes enqueues the due rows; unique per sync). The last synced state is the app-DB table `audience_sync_members` (`sync_id, user_id, id_hash, props_hash, remote_id, ket_created, dsr`), not a CH CollapsingMergeTree: it works on every analytics backend and carries the remote id and `ket_created` that `on_exit` and DSR need; the diff reads a cohort page (`Ket.Cohorts.export/3`, 1000 per page) and its state rows and compares `props_hash` (SHA-256 of the match value and the sorted mapped properties), then `Ket.Cohorts.members_among/4` finds the state rows that left. A run is refused while the cohort is not materialized (never diff against an empty cohort). The webhook adapter signs with `Ket.Webhooks.sign/4` and posts synchronously (the receiver may answer `{"failed":[{user_id, error}]}` for partial failures), not through `Ket.Webhooks.Deliver`. Salesforce takes `auth: refresh_token` or `jwt` (RS256 assertion signed with the stored private key); the external-id field must exist (not auto-created). HubSpot creates its boolean membership property and the `ket_user_id` id property when matching on `app_user_id`; Twenty's schema setup creates `ketUserId`, the membership field and mapped fields through the metadata API. Failing syncs alert through webhook events `crm_sync.failing` / `crm_sync.recovered` (also an alert-rule event metric). DSR: the store `app:audience_sync_members` blanks the hashes and queues a DSR-only run of every sync holding the user, which deletes Ket-created records and unsets membership on others, then forgets the remote id; DSR-only runs also run while the sync is paused. Added Ops: `sync_destinations.get`, `audiences.resume_sync`, `audiences.list_sync_members`. Destination credentials are sealed with `Ket.Vault` and write-only (`secret_keys` lists which are set). Tests: `Ket.Test.FakeCRM` (all five APIs: auth, batch limits, 429/503 with `Retry-After`, partial failures, Twenty metadata). F20 harness: `server/bench/messaging/crm_sync_diff.exs` (the Elixir diff of one page; not run).

**Ad audience sync** (kind `ad_audience`, later, OD-52). Design kept so the later work has a target; nothing below ships in v1. The same job runs:
1. Read current cohort members (keyset pages from Cohorts) ∩ `marketing` consent (§12.3) ∩ users with the needed identifiers.
2. Normalize and hash: email trimmed + lowercased → SHA-256 hex; phone → E.164 → SHA-256; mobile advertiser ids raw. Meta requires SHA-256 of normalized identifiers ([Meta custom audiences](https://developers.facebook.com/docs/marketing-api/audiences/guides/custom-audiences)); Google's Data Manager API is the newer ingestion path for Customer Match ([field mappings](https://developers.google.com/data-manager/api/devguides/audiences/google-ads/customer-match/upgrade/field-mappings)) **[verify which Google API to target at build time]**.
3. Diff against the last synced set in CH `ket.audience_sync_members` (`env_id, ts, sync_id, user_id, id_hash, sign Int8`, `CollapsingMergeTree`) → adds and removes.
4. Upload in provider batch sizes (Meta: `POST`/`DELETE /{audience_id}/users`; Google Data Manager: ingest/remove requests, which have no partial failure, so batches are validated locally first). Write the new state rows on success.
5. A DSR delete of a user sends a removal on the next sync (immediately for DSR-priority syncs).

Decided: when ad audience sync is built (later, OD-52), Meta and Google come first; TikTok/LinkedIn on demand. CRM sync ships in v1 with exactly the five destinations above (R-28).

Open questions — none.

Risks
- Platform and CRM API churn and app review. Each destination sits behind the `Ket.Messaging.Sync.Destination` behaviour and is optional; CRM adapters are tested only against the mock server, so the first real connection may still hit an API detail (the `[verify]` marks above).

---

## 15. Performance budgets

Reference node per 01 §11 and OD-39: **4 vCPU / 8 GB RAM / NVMe**, single-node headline (OD-38), TLS terminated at the load balancer (OD-59). Rows tighten or add to 01 §11.1 (P6, P7, P8, P14, P26) at equal hardware; where a throughput here is lower than the current 01 row, the 01 row (still on 8 vCPU) is the one to re-base. Rows marked **(est.)** were re-based from the earlier 8 vCPU / 16 GB draft and must be confirmed by the listed benchmark before they are published: CPU-bound throughput was scaled by about 0.4–0.5 (fewer cores, plus the co-located app DB and ClickHouse on the single-node headline), memory-bound limits by the RAM ratio, and single-request latency, single-core work and SDK-side numbers (which run on the customer's servers) were left unchanged.

| # | Path | Throughput | p50 | p99 | Memory | Design lever | Bench id |
|---|---|---|---|---|---|---|---|
| F1 | SDK local eval, one flag (Node, Go, JVM; 5 rules ≈ 30 KIR nodes) | — | 1 µs | **10 µs** (OD-50; P7 must match) | payload ≤ 256 KB gz/env; in memory ≤ 4× gz size | pre-parsed KIR, sets as hash sets, regex precompiled, memoized var paths | `sdk-js` vitest bench `flags/eval`, `go test -bench Eval`, JMH `EvalBench` |
| F1b | SDK local eval, one flag (Python, Ruby) | — | 5 µs | **40 µs** (OD-50) | same | same | `pytest-benchmark eval` |
| F2 | Elixir eval, one flag | — | 1.5 µs | 5 µs | — | tuple IR + pattern-match interpreter; one ETS row per flag; `:ets.member` for sets | `bench/flag_eval.exs` |
| F3 | Remote eval `/f/v1/evaluate`, 20 local-locality flags | 20k req/s (est.) | 0.5 ms | 3 ms (P6) | all env snapshots resident, ≈ 1.5 MB per 1000 flags (§6.1) | ETS only, no profile call unless needed, pre-encoded values | `k6/flags_eval` |
| F3b | Remote eval, 20 flags incl. server-locality (profile + KV) | 8k req/s (est.) | 1 ms | **5 ms** | — | shard call with 5 ms deadline + fallback | `k6/flags_eval_server` |
| F4 | Propagation: commit → snapshot on all nodes | — | 50 ms | 300 ms (toggle) / 1 s (other) | — | PubSub; toggle fast path without recompile | `e2e/config_propagation` |
| F4b | Propagation: commit → SDK holds the new value (server SDK via SSE; client SDK via stream) | — | 150 ms | **1 s** (≤ 20k streams/env/node, est.) | — | pre-encoded patch binary; StreamHub batched fan-out (fan-out time is set by the 500/5 ms batching, not by core count) | `bench/sse-fanout` (Go harness) |
| F5 | Snapshot compile, env with 1000 flags | — | 10 ms | 50 ms | ≤ 2 MB/1000 flags + 40 B per set item | incremental: only changed flags recompiled | `bench/flag_snapshot.exs` |
| F6 | KEX compile/validate (editor round trip, server time) | — | 0.3 ms | 5 ms (500-node expr) | — | NimbleParsec; only ETS lookups | `bench/kex_compile.exs` |
| F7 | SSE connections per node | 25k concurrent (est.; memory-bound) | — | — | ≤ 16 KB/conn incl. Bandit + process (≈ 400 MB at 25k); idle CPU ≤ 2 % | one process per conn, hibernate after write, 25 s pings, TLS at the LB | `bench/sse-fanout --idle` |
| F8 | Exposure overhead | SDK enqueue ≤ 0.3 µs; server handoff ≤ 2 µs | — | — | dedupe LRU 50k (SDK) / 1M (node) | async handoff to WAL | SDK benches, `bench/exposure.exs` |
| F9 | SSR `bootstrap()`, 20 local flags | — | 30 µs | 200 µs | — | local eval + JSON encode | `sdk-js` bench `bootstrap` |
| F10 | Browser SDK flags module | — | — | — | ≤ 4 KB gz (P26); in-app renderer lazy ≤ 15 KB gz | client SDK carries no KIR interpreter (values only) | size-limit in CI |
| F11 | Experiment analysis: 1M exposed units, 10 metrics, 30 d, 100M metric events (CH on the reference node) | 2 concurrent (est.) | 40 s (est.) | 240 s (est.) | ≤ 2 GB per CH query; grace hash join spills to NVMe | sufficient stats in CH, temp table for the exposed set, grace hash join | `bench/query_fixtures` scenario `exp_analysis` |
| F12 | Stats compute in Elixir, per experiment | — | 0.2 ms | 10 ms | — | closed-form formulas | `bench/stats.exs` |
| F13 | Journey step execution per jobs node | PG ≥ 1k steps/s (est.); SQLite ≥ 300 steps/s (single writer, unchanged) | 5 ms | 50 ms (excl. provider) | — | one tx per step, Oban unique | `bench/journey_steps.exs` |
| F13b | Trigger event → first step executed | — | 300 ms | 2 s | — | ingest handoff + immediate job | `e2e/journey_trigger` |
| F14 | Send pipeline steps 1–10 (excl. provider) | 500 sends/s/node (est.) | 3 ms | 20 ms | template cache ≤ 64 MB | ETS consent/suppression caches, shard caps | `bench/send_pipeline.exs` |
| F15 | Frequency-cap check-and-reserve | 50k ops/s (est.) | 50 µs local | 2 ms (P14) | ≤ 400 B per user per channel | shard owner serialization | `bench/user_kv` variant `caps` |
| F16 | Broadcast enqueue, 1M recipients | — | — | ≤ 10 min (PG, est.) / ≤ 60 min (SQLite) | — | chunked `insert_all`, keyset cohort paging | `e2e/broadcast_1m` (nightly) |
| F17 | In-app eligibility added to `/f/v1/evaluate` | — | +0.1 ms | +0.3 ms | — | eligibility precompiled per env | `k6/flags_eval_messages` |
| F18 | Redirects `/r/<code>`, `/l/<slug>` | 10k req/s (est.) | 0.3 ms | 3 ms | — | Cachex, click event to WAL | `k6/redirects` |
| F19 | Audience sync diff, 10M members (later, OD-52) | — | — | ≤ 20 min (est.) | — | CH-side anti-join, streamed upload | `bench/audience_diff` (later) |
| F20 | CRM sync diff, 1M members × 10 properties (excl. destination time) | — | — | ≤ 2 min (est.) | ≤ 1 GB per CH query | CH-side anti-join on `(user_id, props_hash)`, streamed pages | `bench/crm_sync_diff` against the mock CRM |
| F21 | Script email provider: pipeline overhead around the hook (excl. the script's own HTTP call) | — | 1 ms | 5 ms | — | invoke with the rendered message, no extra render | `bench/send_pipeline.exs` variant `script_provider` |
| B1 | Behavior vectors: full recompute, 10M users, D = 256, 28 d (02 §9.6) | — | — | ≤ 15 min (est.) | ≤ 2 GB per CH query | one INSERT SELECT over `user_event_counts` | `bench/query_fixtures` scenario `behavior_full` (as built: `server/bench/behavior/run.exs`, #150) |
| B2 | Behavior vectors: hourly incremental (users active last hour) | — | — | ≤ 2 min (est.) | — | same statement, user filter | `bench/query_fixtures` scenario `behavior_incr` (as built: `server/bench/behavior/run.exs`, #150) |
| B3 | Policy delta fit (8 flags, 1M exposed units) | — | — | ≤ 3 min CH (est.); Elixir stats ≤ 50 ms | — | sufficient stats via `sumForEach` | `bench/query_fixtures` scenario `policy_fit` (as built: `server/bench/policies/run.exs`, #151) |
| B4 | Policy assignment scoring, 10M users | KV diff writes ≥ 20k/s on PG (est.) | — | ≤ 5 min CH (est.); ≤ 1M changed users per run | — | linear scorers, `dotProduct` in CH, changed users only | `bench/query_fixtures` scenario `policy_assign` (as built: `server/bench/policies/assign.exs`, #152) |
| B5 | Serving overhead of a `policy` rule | — | +0.5 µs | +2 µs over F2; F3b unchanged | — | assignment read from the eval profile | `bench/flag_eval.exs` variant `policy` (as built: `server/bench/flags_eval.exs` scenarios `policy_assigned`, `policy_explore`, #152) |
| B6 | `Ket.Native` kernels: k-means++ (100k × 64, K = 32, 20 iter) / PCA (D = 256) | — | — | ≤ 3 s / ≤ 200 ms dirty CPU (est.), chunked ≤ 100 ms per call | packed `f32` binaries | Rust kernels (01 §11.4) | `bench/native/behavior_kernels.exs` |
| B7 | Model artifacts per space or policy | — | — | ≤ 20 MB (owner cap; linear models ≤ 1 MB) | — | size check in the fit job | fit job assertion |

Benchmark notes
- SDK eval benches run on the same dedicated runner as Benchee and gate PRs in each SDK package with the same 10 % median rule. Reference runtimes: Node 24, a current Go release, JDK 21. They measure the SDK, not the Ket node, so OD-39 does not change them.
- `bench/sse-fanout` is a small Go program (no dependency on a k6 SSE extension): it opens N streams, changes a flag through the API, and records commit → receive latency per connection. Commit time comes from the API response header `x-ket-commit-ts`. The load generator runs on a separate machine so it does not take cores from the reference node.
- k6 scenarios encode the thresholds (e.g. `p(99)<3` for F3) mirrored from this table.
- Sending throughput (F14) bounds a 1M broadcast to ≈ 35 min of sending after enqueue (F16); provider rate limits are usually lower.

Open questions — none (F1/F1b: OD-50; reference hardware: OD-39).

Risks
- F4b (1 s to SDKs) holds only up to 20k streams per env per node; beyond that, fan-out batching stretches delivery. Mitigation: add edge nodes (streams spread by the load balancer) and measure it in `bench/sse-fanout`.
- F11 depends on CH join performance for large exposure sets on a 4 vCPU node; if grace hash join misses 240 s, fall back to pre-aggregating per-user metric values in a nightly rollup table.
- Every (est.) row can move once measured; the first benchmark run on the reference node replaces them and this table is updated in the same PR.

---

## 16. Ops, MCP tools, agent

Every action is an Op (01 §9.3). The secret-key app REST API (`/api/v1`, OpenAPI), the dashboard, MCP and agent tools (`.` → `_`) and script bridge ops are all generated from or call the same registry (ADR-31), so every row below is available to an app server with an sk that holds the permission (R-3). Confirm levels apply to interactive actors (members, agent, MCP); sk callers have no dialog. Confirm levels: `never`, `production` (env kind production), `destructive`, `always`.

| Op | Permission | Scope | Confirm | Dry run |
|---|---|---|---|---|
| `flags.list`, `flags.get` | `flags:read` | project/env | never | — |
| `flags.create` | `flags:write` | project | never | yes |
| `flags.update_definition` (name, variants, schema, lifecycle) | `flags:write` | project | destructive if variants are removed | yes |
| `flags.update` (env state: rules, rollout, targets, prereqs) | `flags:write` | env | production | yes (diff + affected-users estimate) |
| `flags.toggle` (kill switch) | `flags:write` | env | production for agent/MCP; members get a one-click kill with no dialog | — |
| `flags.set_state` **[added, #67]** (script `setState` on the API: enabled and/or one rule's rollout percent, with a comment kept in the revision; scripts need `allow_script_control`) | `flags:write` | env | production | — |
| `flags.copy_state` (env → env) | `flags:write` | env | production | yes |
| `flags.archive`, `flags.restore` | `flags:write` | project | destructive | — |
| `flags.restore_revision` | `flags:write` | env | production | yes |
| `flags.explain` (evaluate for a context or a real user, full trace) | `flags:read` | env | never | — |
| `flags.validate_expression` | `flags:read` | project | never | — |
| `flags.list_user_overrides` (user page panel, §10.4) | `flags:read` | env | never | — |
| `flags.set_user_override`, `flags.clear_user_override` (audited, OD-53) | `flags:write` | env | never | — |
| `flags.schedule_change`, `flags.cancel_scheduled_change` | `flags:write` | env | production | yes |
| `flags.set_rollout_plan`, `flags.pause_rollout`, `flags.resume_rollout` | `flags:write` | env | production | yes |
| `flags.stale_report`, `flags.upload_code_refs` | `flags:read`, `flags:write` | project | never | — |
| `metrics.create`, `metrics.update`, `metrics.list` | `experiments:write`, `experiments:read` | project | never | yes |
| `experiments.create`, `.update`, `.start`, `.stop`, `.restart`, `.conclude` | `experiments:write` | env | production (start/stop/restart/conclude) | yes |
| `experiments.results`, `experiments.power` | `experiments:read` | env | never | — |
| `layers.create`, `.update`, `.list` (layers and holdouts) | `experiments:write`, `experiments:read` | env | production (update) | yes |
| `behavior_spaces.create/update/delete/list/get` (02 §9.6) | `experiments:write` / `experiments:read` | project | delete: destructive | yes |
| `behavior_spaces.recompute`, `behavior_spaces.status` | `experiments:write` / `experiments:read` | env | never | — |
| `behavior_spaces.models` **[added]**, `behavior_spaces.vectors` **[added]** (02 §9.6) | `experiments:read` / `users:read` | env | never | — |
| `behavior_spaces.clusters` **[added]** (#154: cluster shares, centroids, defining features) | `experiments:read` | env | never | — |
| `behavior.vector_get` (one user) | `users:read` | env | never | — |
| `policies.create/update/delete/list/get` (§8.6; `update` covers shares, presets, `delta_source`, targets) | `experiments:write` / `experiments:read`; attaching the `policy` rule is `flags.update` (`flags:write`) | env | update: production | yes |
| `policies.start/pause/resume/halt` | `experiments:write` | env | production | — |
| `policies.fit`, `policies.assign` (manual run, long-running) | `experiments:write` | env | never | — |
| `policies.models` **[added]**, `policies.model` **[added]** (fitted deltas, diagnostics, bias badge) | `experiments:read` | env | never | — |
| `policies.explain` (one user), `policies.results`, `policies.preview` (dry run: shares, caps, margins on a sample) | `experiments:read` | env | never | — |
| `templates.create`, `.update`, `.render_preview`, `.send_test`, `.validate`, `.list`, `.get`, `.versions`, `.archive` (stored and repo sources, §11.5.1; `render_preview` takes a user, locale, sample `vars`/`event` and, for repo templates, a `ref`) | `messaging:write` (`list`/`get`/`versions`: `messaging:read`) | project | archive: destructive | preview is dry |
| `templates.capabilities` (MJML NIF available, filters, the §11.5.2 namespace for editor completion) | `messaging:read` | project | never | — |
| `messages.send` (transactional, one template to one user, idempotency key; §11.3.1) | `messaging:send` | env | never for sk/sat callers and scripts; **always** for agent/MCP | — |
| `deliveries.list`, `deliveries.get` (delivery log with status history) | `messaging:read` | env | never | — |
| `channels.connect`, `.update`, `.test`, `.remove`, `.list` | `messaging:admin` (`list`: `messaging:read`) | env | destructive (remove) | — |
| `channels.providers` (built-in providers plus script providers deployed in the env, with label and `configSchema`, §11.4.1) | `messaging:read` | env | never | — |
| `topics.*`, `suppressions.list`, `suppressions.remove` | `messaging:write` | project/env | destructive (remove) | — |
| `subscriptions.get_user`, `subscriptions.set_user` (custom preference pages, §11.8) | `messaging:read`, `messaging:write` | env | never | — |
| `journeys.create`, `.update_draft`, `.validate`, `.estimate_audience` | `messaging:write` | env | never | yes |
| `journeys.publish` | `messaging:send` | env | **always** | yes (audience size, sends/day estimate) |
| `journeys.pause`, `.resume`, `.archive` | `messaging:send` | env | production | — |
| `journeys.test` (test user, compressed waits), `journeys.test_run` (per-node execution records, §11.1.1) | `messaging:write` | env | never | — |
| `journeys.node_types` (palette: built-in node types plus custom nodes deployed in the env, §11.1.1) | `messaging:read` | env | never | — |
| `journeys.list`, `.get`, `.versions`, `.stats` (per node and port) | `messaging:read` | env | never | — |
| `journeys.enroll` (API trigger) | `messaging:send` | env | never for sk/sat callers; always for agent/MCP | — |
| `in_app.create`, `.update`, `.publish`, `.pause`, `.archive`, `.list`, `.get` | `messaging:write`, `messaging:send` (publish), `messaging:read` (list/get) | env | publish: production; **always** for agent/MCP | yes |
| `broadcasts.create`, `.schedule`, `.cancel`, `.list` (broadcast journeys with a one-node shortcut) | `messaging:write`; `schedule` needs `messaging:send` | env | schedule: **always** | yes (audience size) |
| `offers.create`, `offers.update`, `offers.grant`, `offers.revoke`, `offers.redeem` | `offers:write` | project/env | never | yes |
| `offers.list`, `offers.list_active` (per user) | `offers:read` | project/env | never | — |
| `referrals.create_program`, `referrals.update_program`, `referrals.list_programs`, `referrals.code`, `referrals.stats` | `messaging:write`, `messaging:read` | env | never | — |
| `links.create`, `links.list`, `links.stats`, `links.archive` | `messaging:write`, `messaging:read` | env | never | — |
| `attribution.report`, `campaigns.report`, `landing_pages.report` (§13.2–§13.3) | `insights:read` | env | never | — |
| `sync_destinations.create`, `.update`, `.test`, `.remove`, `.list` (CRM / webhook connections, §14.3) | `messaging:admin` (`list`: `messaging:read`) | env | destructive (remove) | — |
| `audiences.create_sync`, `.update_sync`, `.run_sync`, `.pause_sync`, `.delete_sync`, `.list_syncs`, `.get_sync`, `.preview_sync` (kind `crm` v1, R-28; kind `ad_audience` later, OD-52) | `audiences:sync` (`list_syncs`/`get_sync`/`preview_sync`: `messaging:read`) | env | always (first run), destructive (delete) | yes (`preview_sync`: counts and 10 sample records) |

New permissions to register (01 §4.5): `experiments:read|write`, `messaging:read|write|send|admin`, `offers:read|write`, `audiences:sync` (CRM sync in v1, R-28). Script capabilities map onto them (03 §9.4): `journeys` and `messaging` → `messaging:send` (R-28; `journeys.enroll` and `messages.send` reach end users, so `messaging:write` is not enough), `offers` → `offers:write`. Role mapping (RBAC for dashboard members stays under R-1): `developer` gets flags/experiments/offers write and `messaging:write` (not `send`); `analyst` gets `experiments:write` and read elsewhere; `project_admin` gets everything.

Built additions (Milestone C, #70): `flags.update_scheduled_change`, `flags.get_scheduled_change`, `flags.list_scheduled_changes` (§5.3), `flags.check_rollout_guards` (`flags:write`, env, production, §5.2), `approval_requests.list`, `.get` (`projects:read`, env), `.approve`, `.reject` (REST only, a second member, §5.3).

Built additions to the table: `flags.list_flag_overrides`, `flags.list_override_history` (`flags:read`, env) and `flags.clear_flag_overrides` (`flags:write`, env) (§10.4); `flags.get_rollout_plan`, `flags.list_rollout_plans` (`flags:read`), `flags.cancel_rollout` and `flags.advance_rollout` (`flags:write`, env, production) next to `flags.set_rollout_plan` / `flags.pause_rollout` / `flags.resume_rollout` (§5.1); `flags.list_revisions` and `flags.diff` (revisions, or this env against another; `flags:read`, env), `flags.dry_run` (the dry run of `flags.update` / `copy_state` / `restore_revision`: the change applied in a rolled-back transaction, sample contexts or users evaluated before and after; `flags:read`, env), `flags.upload_targets` (`flags:write`, env, production). `flags.explain` returns the §4.4 step trace (`steps`: each prerequisite, the override, each target list and rule with its outcome, up to the deciding step).
Built additions (Milestone C, #68): `metrics.get`, `metrics.delete` (destructive), `experiments.get`, `.list`, `.archive`, `.analyze` (`experiments:write`, env), `.compute` (`experiments:read`, env), `layers.get`, `layers.delete` (destructive). Built additions to the table: `flags.list_revisions` and `flags.diff` (revisions, or this env against another; `flags:read`, env), `flags.dry_run` (the dry run of `flags.update` / `copy_state` / `restore_revision`: the change applied in a rolled-back transaction, sample contexts or users evaluated before and after; `flags:read`, env), `flags.upload_targets` (`flags:write`, env, production). `flags.explain` returns the §4.4 step trace (`steps`: each prerequisite, the override, each target list and rule with its outcome, up to the deciding step).
Added (Milestone C, #71): `flags.check_lifecycle` (`flags:write`, project: the daily lifecycle check now, §7.2) and `flags.code_refs` (`flags:read`, project).

Built additions (Milestone C, #152): `policies.assignment` **[added]** (a user's stored assignment and their row of the
last run; `experiments:read`, env). `policies.assign` queues a run or, with `wait`, runs it in the call (long-running).
`policies.start/pause/resume/halt` and `policies.explain`/`policies.preview` as in the table; `policies.results` is #153.
Added (#102, for the dashboard flag page): `flags.exposures` (`flags:read`, env; daily exposures and distinct users per variant over 1..90 days from `flag_exposures`); the code references come from `flags.code_refs`. Added (#102 review): `flags.update` takes an optional `expected_version` and fails with `conflict` when the env state moved on (the editor sends it, and on a newer version offers to carry only its changed fields over); `flags.update_definition` takes `clear` (`owner_member_id`, `expires_on`, `description`, `value_schema`) to unset optional fields, since an omitted field is kept.

Agent behavior: the agent can draft any flag, journey, template or custom-node wiring and can run `flags.explain`, `journeys.estimate_audience` and `templates.render_preview`. Any Op that reaches real end users or third-party systems with their data (`journeys.publish`, `journeys.enroll`, `messages.send`, `in_app.publish`, `broadcasts.schedule`, the first `audiences.run_sync`) is `confirm: always` for `:agent`/`:mcp` actors regardless of env kind: **the agent never messages end users without a human click**. The confirmation of `messages.send` shows the rendered message for the recipient. MCP resources added: `ket://env/<env_id>/flags` (rule payload, read-only), `ket://docs/kex` (the KEX markdown reference, served by the docs MCP, R-4), `ket://env/<env_id>/journeys/<jrn_id>/graph`.

Decided: `flags.toggle` in production has no confirmation dialog for members (incident speed); agent/MCP actors confirm per the standard levels (OD-67).

Open questions — none.

Risks
- Agent-drafted journeys can look correct and still target the wrong audience. Mitigation: `journeys.publish` dry run always shows audience size and a sample of 10 recipients before the human confirms.

---

## 17. Elixir module layout (this scope)

```
Ket.Flags                         public API: list/get/create/update/toggle/explain
Ket.Flags.{Flag, EnvState, Revision, ScheduledChange, RolloutPlan}       schemas
Ket.Flags.Expr                    KEX tokenizer/parser (NimbleParsec), checker, constant folder, KIR emitter
Ket.Flags.Expr.Regex              portable regex subset validator
Ket.Flags.KIR                     KIR → tuple compiler; Ket.Flags.KIR.Eval interpreter
Ket.Flags.Hash                    murmur3_x86_32 in pure Elixir (binary pattern matching), bucket/3
Ket.Flags.Eval                    evaluate/3, evaluate_all/3 (hot path, ETS only)
Ket.Flags.Snapshot                Ket.Cache.Snapshot impl; ETS :ket_flags, :ket_flag_sets; payload prerender
Ket.Flags.{Stream, StreamHub}     SSE handlers (server + client) and fan-out
Ket.Flags.Exposures               dedupe LRU, WAL handoff
Ket.Flags.Lifecycle               stale computation
Ket.Flags.Jobs.{RolloutTick, ScheduledChanges, Lifecycle}
KetWeb.Edge.{FlagsController, FlagsStream, OFREPController}
Ket.Experiments                   public API
Ket.Experiments.{Experiment, Metric, Layer, Result}
Ket.Experiments.SQL               sufficient-statistics query builder
Ket.Experiments.Stats.{Frequentist, Sequential, Bayesian, CUPED, Ratio, SRM, Power, Normal}
Ket.Experiments.Jobs.Analyze
Ket.Messaging                     public API
Ket.Messaging.Journeys.{Graph, Engine, Triggers, Broadcast, CustomNodes}
Ket.Messaging.Send                pipeline §11.3; Send.Transactional (messages.send, §11.3.1)
Ket.Messaging.Channels            behaviour + Email (Swoosh), Webhook (Ket.Webhooks.Deliver), Slack/Discord (Ket.Alerts.Channels), InApp;
                                  Providers.Script (messaging.provider.* hooks, §11.4.1); Push, WebPush, SMS (later, R-28)
Ket.Messaging.Templates           Solid + MJML (raw-HTML fallback), Templates.{Context, Filters, Escape, Repo}, caches
Ket.Messaging.{Caps, QuietHours, Suppressions, Subscriptions, InApp, Offers, Referrals, Links, Callbacks}
Ket.Messaging.Sync                CRM / audience sync engine; Sync.Destination behaviour + Webhook, HubSpot, Salesforce, Intercom, Twenty;
                                  Meta, GoogleAds (later)
Ket.Messaging.Jobs.{Step, Node, BroadcastPlan, BroadcastChunk, Deliver, AudienceSync, OfferSweep}
KetWeb.Edge.RedirectController    /r, /l
KetWeb.PreferencesController      /p/v1 (Ket-hosted preference center, one-click unsubscribe; OD-51)

As built (Milestone G, #119): offers, referrals and links are the `Ket.Growth` context (`Ket.Growth.{Offers, Referrals, Links, DSRStore}`, `Ket.Growth.Jobs.ReferralConversions`), not `Ket.Messaging.{Offers, Referrals, Links}`: none of it depends on the send pipeline, and journeys reach it through Ops and events. No `OfferSweep` job (User Store TTL). The redirects are `KetWeb.Edge.Redirect`; the reports are `Ket.Query.Attribution` and `Ket.Insights.Attribution`. DSR store `app:referrals` covers codes and conversions.
```

Dependencies added (v1): `nimble_parsec` (KEX), `solid` (Liquid), `mjml` (NIF), `swoosh` + `gen_smtp`, `tz` **[verify]**, `ex_json_schema` **[verify draft support]**; dashboard: `@xyflow/react` 12.x and `@dagrejs/dagre` (tidy up) **[verify versions]**; later: `pigeon` 2.x (mobile push, R-28) and a web-push library or in-house code.

Open questions — none.

Risks
- `Ket.Messaging` is large; `boundary` must keep `Journeys`, `Send` and `Sync` from reaching into each other's internals, or it becomes a ball of mud. Exported modules are listed explicitly in its boundary config.

---

## 18. Cross-dependencies (interfaces this plan needs; the owners design them)

| From | Interface needed |
|---|---|
| 01 architecture registry | Register ID prefixes `fsc` (flag scheduled change), `frp` (rollout plan), `met` (metric), `lyr` (layer/holdout), `chn` (channel connection), `sub` (subscription topic), `enr` (journey enrollment), `iam` (in-app message), `ofr` (offer), `rfp` (referral program), `ref` (referral code), `lnk` (tracked link), `asy` (audience sync), `sdn` (sync destination, R-28). Register edge routes `/ofrep/v1/*`, `/r/<code>`, `/l/<slug>`, `/l/v1/c/<token>`, `/p/v1/*`. PubSub topic `uflag:<env_id>:<usr_id>`. CH migration variable `{summing_engine}`. Permissions from §16. New package `packages/flag-vectors`. (01 says prefixes are added there first; this plan uses them as proposed until then.) |
| Ingest | Route `$flag_exposure` → `ket.flag_exposures` and `$flag_eval_summary` → `ket.flag_eval_counts`. Event tap for journey triggers/waits (event-name set in ETS, same as hook dispatch). Enrichment: UTM and click-id properties, `$referrer`, `$referring_domain`, `$channel_type`, `$timezone`; set-once `$initial_*`. Resolve `user_id` (usr_) on exposure rows at ingest. |
| Users | `Ket.Users.profile(env, unit_ref, deadline_ms)` → props map (≤ 5 ms, cached). Identity resolution `app_user_id`/`anonymous_id` → `usr_`. `Ket.Users.addresses(env, usr, :email)` → normalized email (phone and push tokens come with the later channels, R-28). `$timezone`, `$locale`. |
| Cohorts | Cohort kind `kex` (property-only, KEX definition, evaluable locally) besides behavioral cohorts. `Ket.Cohorts.member?(env, coh, usr)` O(1) in memory with a freshness timestamp. Keyset membership pages (with selected person properties, for CRM sync). `$cohort_entered` / `$cohort_exited` events from the materialization diff (§12.4; a prerequisite of journeys, roadmap #217). Built-in lifecycle cohorts (§12.4). |
| User Store (`UserKV`) / Shard | Reserved namespaces `$flags.`, `$offer.`, `$exp.`, `$iam.`, `$inbox` (writable only through these features). Change notifications for those namespaces on `uflag:<env>:<usr>`. Cap counters (day/hour buckets) as a shard data type. Trigger counts readable as `user.counts`. |
| Scripts | Hook ids `flags.evaluate:<flag_key>` (sync; default deadline 20 ms for flags), `messaging.beforeSend` (sync, 50 ms) and its `.background` variant (R-5), and, without `.background` variants (R-28): `journeys.node:<slug>` (custom journey nodes, §11.1.1; replaces `journeys.step`), `messaging.provider.send:<slug>` and `messaging.provider.callback:<slug>` (script email providers, §11.4.1). Manifest extraction of the node and provider definitions. Script-API sugar `ctx.user.flags` over bridge op `flags.override` (plain `user.kv.*` cannot write `$`-keys). Bridge ops: `flags.set_state` (checks `allow_script_control`; audited as `:script`), `journeys.enroll` and `messages.send` (both `messaging:send`, R-28), `offers.grant`/`offers.revoke` (validate constraints server-side, so they cannot be plain KV sugar). All merged into 03 §5.4/§7 (§10.3 lists them). `HookUser` exposes `counts`, `kv`, `flags`, `offers`, `verified`. The template context reuses the script ctx builder (§11.5.2). |
| Compliance | `Ket.Compliance.consent?(env, usr, purpose, channel)`, cached. DSR delete/export covers `journey_enrollments`, `user_subscriptions`, `suppressions` (hashed; kept for compliance), `referral_codes`, offers in KV, `flag_exposures`, `deliveries`, and audience-sync removals. |
| Query | KEX → SQL predicate compiler for event/person properties (metric filters, journey audience estimates). Attribution query templates. Campaign and landing-page dashboards on web analytics. |
| Feedback | Survey definitions (`srv_`), targeting, cooldown and response storage (built in Milestone E); the in-app `survey` kind only places a survey and shares the SDK renderer (§11.6). |
| Git (03 §21) | Read a path at an env's deployed commit (`Ket.Git.read_blob(repo, "refs/ket/deployed/<env>", path)`), a hook in `ref_update` step 2 that validates changed `templates/**` files, and blob shas for template version identity (§11.5.1). |
| Crashes | SDKs attach `$active_flags` to `$crash`; crash UI breaks down by variant; `crash.report` ctx exposes `ctx.issue.newInRelease` (used in §10.2; merged in 03 §7). |
| AI | `$satisfaction` and `$ai_request` fields (`cost_micros`, `status`, `score`) usable as metrics and guards. |
| Alerts | `Ket.Alerts.notify(kind, target, payload)` for rollout halts, guardrail breaches, stale digests, failed scheduled changes. |
| Pipelines | Webhook delivery worker (`Ket.Webhooks.Deliver`: signing, retries) reused for the webhook channel, the rules webhook and the `webhook` sync destination. |
| Authz / Ops | Generic approval requests on protected envs, consumed by `flags.update` and `journeys.publish`. Every Op in §16 exposed on `/api/v1` for sk callers (R-3), including `flags.list_user_overrides`, `offers.redeem`, `offers.list_active`, `subscriptions.get_user/set_user`, `layers.*`. |
| SDK plan | Each server SDK implements murmur3, the KIR interpreter, the evaluation algorithm, the SSE client, exposure dedupe, eval summaries and bootstrap, and passes `packages/flag-vectors`. Client SDKs: value store, stream client, bootstrap hydration, exposure on read, in-app trigger micro-evaluator and lazy renderer. |
| UI plan | Flag editor with the KEX editor (inline: coss `Input` + server-side `flags.validate_expression`; expanded: the shared Monaco editor with a KEX Monarch grammar, 08 §2.4. One editor stack, no CodeMirror), rollout plan editor, explain view, experiment result charts (chart library per the UI plan), journey builder as a free canvas on `@xyflow/react` 12.x (MIT, [npm](https://www.npmjs.com/package/@xyflow/react)) **[verify version at kickoff]** per §11.9, template editor (Monaco, Liquid + MJML, per-locale live preview, §11.5). coss ui has no flow or chart components. |
| Docs plan | Markdown pages listed in §20 (R-4). |

Decided: the User Store plan enforces the `$`-namespace reservations (`$flags.`, `$offer.`, `$exp.`, `$iam.`, `$inbox`); this plan registers the names.

Open questions — none.

Risks
- The heaviest dependency is identity resolution on exposures (Users/Ingest). Without it, experiments on anonymous-then-identified users undercount conversions.

---

## 19. SDK surface (normative names; the SDK plan owns packaging)

```ts
// @ket/js (browser) and @ket/react
type FlagValue = boolean | string | number | null | { [k: string]: unknown } | unknown[];
interface EvaluationDetails<T> {
  key: string; value: T; variant?: string; reason: string; reasonDetail?: string;
  ruleId?: string; flagVersion?: number; errorCode?: string;
}
interface KetFlagsClient {
  ready(): Promise<void>;
  isEnabled(key: string, defaultValue?: boolean): boolean;                   // logs exposure
  getValue<T extends FlagValue>(key: string, defaultValue: T): T;              // logs exposure
  getDetails<T extends FlagValue>(key: string, defaultValue: T): EvaluationDetails<T>;
  peek<T extends FlagValue>(key: string, defaultValue: T): T;                  // no exposure
  getInt(key: string, defaultValue: number): number;                           // integer flags; non-integer value → default, errorCode TYPE_MISMATCH
  getEnum<T extends string>(key: string, defaultValue: T): T;                  // enum flags; value outside the flag's members → default, errorCode TYPE_MISMATCH
  getAll(): Record<string, EvaluationDetails<FlagValue>>;                      // no exposure
  onChange(key: string | "*", cb: (d: EvaluationDetails<FlagValue>) => void): () => void;
  setOverrides(local: Record<string, FlagValue>): void;                        // dev/test only
}
// React: useFlag(key, default), useFlagDetails(key, default), useConfig<T>(key, default),
//        <KetFlag name="x" variant="on">…</KetFlag>

// @ket/js/server (Node/Bun/Deno); mirrored in Go/Python/JVM
interface EvalContext {
  user?: { appId?: string; anonymousId?: string; props?: Record<string, unknown> };
  group?: Record<string, { id: string; props?: Record<string, unknown> }>;
  device?: Record<string, unknown>;
  app?: { version?: string; build?: string };
  ctx?: Record<string, unknown>;
  stickyAssignments?: Record<string, string>;
}
interface KetServerFlags {
  ready(): Promise<void>;
  evaluate<T extends FlagValue>(ctx: EvalContext, key: string, defaultValue: T): EvaluationDetails<T>;
  //  sync; a server-locality flag returns the cached remote value or the default with reason ERROR:needs_remote
  evaluateAsync<T extends FlagValue>(ctx: EvalContext, key: string, defaultValue: T): Promise<EvaluationDetails<T>>;
  bootstrap(ctx: EvalContext, opts?: { keys?: string[] }): Promise<KetBootstrap>;
  setUserOverride(user: { appId: string }, key: string, variant: string, opts?: { ttlMs?: number }): Promise<void>;
  close(): Promise<void>;
}
interface KetBootstrap { version: number; contextHash: string; flags: Record<string, EvaluationDetails<FlagValue>> }

// @ket/js marketing surface (browser; the renderer is the lazy chunk @ket/js/in-app, §11.6). No push token API in v1 (R-28).
interface InAppMessage {
  id: string; key: string; version: number;
  kind: "banner" | "modal" | "slide_in" | "tooltip" | "fullscreen" | "survey" | "custom";
  content: Record<string, unknown>;   // kind "custom": the app's own JSON
  survey?: string;                    // kind "survey": the srv_ to show with the shared survey renderer
  priority: number;
}
interface KetMessagesClient {
  /** Called before Ket renders; return false to render it yourself (kind "custom" always comes here). */
  onMessage(cb: (m: InAppMessage) => boolean | void): () => void;
  show(key: string): Promise<boolean>;                      // trigger {"manual": true} messages
  inbox(): Promise<InAppMessage[]>;                         // the $inbox list filled by journey in_app nodes
  shown(id: string): void; clicked(id: string, button?: number): void; dismissed(id: string): void;   // for self-rendered messages
}
interface KetMarketingClient {
  subscriptions: {
    get(): Promise<Record<string, Record<string, "opted_in" | "opted_out">>>;            // topic → channel → status (needs a verified user, 01 §4.7)
    set(topic: string, channel: string, status: "opted_in" | "opted_out"): Promise<void>;
  };
  referrals: { code(programKey: string): Promise<{ code: string; url: string }> };
  attribution: { setCampaign(utm: Partial<Record<"source" | "medium" | "campaign" | "term" | "content" | "id", string>>): void };
}
// React: <KetInAppHost/> renders queued messages and surveys; useInbox()
```

As built (Milestone G, #214): the client is `ket.messages` (not under `KetMarketingClient`) and adds `open(m)` (show an inbox entry), `eligible()` and `refresh()`; `InAppMessage` also carries `delayMs`, `trigger` (`event`/`screen`/`url`/`flag`+`variant`/`manual`, `where` as KIR), `variant`, `surveyDef` and, for inbox entries, `inbox: {at, read}`. `<KetInAppHost render/>` draws a message itself when `render` returns a node (reported through `shown`/`clicked`/`dismissed`), else Ket's renderer does; `useInbox()` returns `{messages, loading, error, refresh, open, dismiss}`.

OpenFeature providers: `@ket/openfeature-web`, `@ket/openfeature-server`, and Go/Java/Python providers wrapping the SDKs (local eval), plus OFREP for languages without a Ket SDK.

As built **[added]**: `@ket/openfeature-server` resolves through `evaluateAsync` with Ket's typed checks (a number read of an `integer` flag checks integers, a string read of an `enum` flag checks members), passes Ket reasons through, maps `FLAG_NOT_FOUND` / `TYPE_MISMATCH` / `NOT_READY` / `PARSE_ERROR` to the OpenFeature errors of the same name (others to `GENERAL`), puts `ruleId`, `flagVersion`, `flagId`, `experimentId`, `reasonDetail`, `enum` in `flagMetadata`, emits READY / `ConfigurationChanged` from `flags.onChange`, and sends `track` as a Ket event. Context: `targetingKey` → `user.appId`, `anonymousId` → `user.anonymousId`, `group` / `device` / `app` / `ctx` / `stickyAssignments` pass through, other attributes are user props. `@ket/openfeature-web` follows the static-context paradigm: `onContextChange` identifies (or resets) the browser client to the `targetingKey` and re-evaluates.

Decided: server SDKs keep the sync `evaluate()` (most flags are local and hot paths need sync); `evaluateAsync()` is documented for server-locality flags. Every SDK client takes an explicit `host` (OD-75); there is no default Ket host.

Built: `@ket/js/server` also has `clearUserOverride(user, key)` and `getConfig(ctx, key, default)`; `bootstrap()` evaluates locally (every payload flag carries `clientVisible`) and calls Ket only for client-visible server-locality flags.

Open questions — none.

Risks
- Native mobile SDKs (Android first, then iOS, OD-11) need a persisted value cache for offline starts; without it, cold starts without network return defaults.

---

## 20. Docs deliverables (this scope)

Docs are markdown files in the repo (`docs/`), latest version only (R-4, OD-78). There is no docs site or docs domain; `llms.txt` and the docs MCP serve these files, and generated references are committed as markdown.
- **Feature flags**: concepts (definition vs env state, variants, locality); quickstart per SDK; SSR bootstrap guide (React, Next.js, TanStack Start); edge runtimes; kill switches; prerequisites; rollouts and guarded rollouts; scheduled changes; lifecycle, stale flags, archive behavior (30 d, OD-49) and `ket flags scan`; per-user overrides (scripts, user page, app API); exposures; OpenFeature/OFREP; migration guides from LaunchDarkly, PostHog and GrowthBook (concept and rule-syntax mapping tables).
- **KEX reference** (`docs/reference/kex.md`): grammar, types, operators, functions, variables table with locality, error semantics (OD-47), and a cookbook of 30 examples. Interactive trial lives in the dashboard flag editor (`flags.validate_expression` + `flags.explain`), which the page links to; there is no docs playground.
- **Bucketing spec**: §4.1 verbatim with vectors, for people writing their own SDK.
- **HTTP/stream reference**: `/f/v1/*` endpoints (generated to markdown from OpenAPI) and a hand-written SSE events page.
- **Experiments**: setup, metrics, reading results, a statistics methodology page (formulas from §8.4 with citations; default engine per OD-48), SRM, CUPED, sequential testing, Bayesian, power calculator.
- **Automation**: the events → script → User Store/flag/offer → app pattern with the normalized examples, each shown both as a script and as app API calls (R-3); script API pages for `flags`, `ctx.user.flags`, `ctx.user.offers`, `journeys`, `messaging` (generated to markdown from `@ket/script-types`), including the `.background` hook suffix (R-5).
- **Marketing**: channel setup per provider; writing an email provider script (JS and Elixir, send and callback, error mapping); deliverability checklist (SPF, DKIM, DMARC, one-click unsubscribe); journeys reference (every node type) and the builder; writing custom journey nodes (definition, ports, schemas, test mode); templates (stored vs repo, the variable namespace, Liquid filters, escaping rules, MJML); transactional sends with `messages.send` (REST, scripts, idempotency); in-app messages and surveys; preference center (hosted page and custom-page Ops); frequency caps; quiet hours; consent; lifecycle segments; CRM sync per destination (HubSpot, Salesforce, Intercom, Twenty, signed webhook payload); attribution and UTM conventions; referrals; tracked links.
- **API reference**: every Op in §16 (generated to markdown). New error codes: `invalid_expression`, `flag_not_found`, `prerequisite_cycle`, `experiment_locked`, `journey_invalid`, `template_invalid`, `consent_required`, `channel_unverified`.

Every code sample is typechecked by the docs CI job (01 §3.4).

Open questions — none.

Risks
- The statistics methodology page is a commitment; any change to formulas needs a CHANGELOG entry and a recompute of cached results (docs keep only the latest version, so the changelog is the history).

---

## 21. Testing strategy

- **Conformance**: `packages/flag-vectors` runs in Elixir and every SDK in CI (the `wire-conformance` job is extended to include it).
- **Property tests** (StreamData): raising a rollout never removes a unit; splits are independent of rollout; uniformity (χ² over 1M synthetic units per salt, p > 0.001); Elixir and JS agree on random flags and contexts (JS runs in a long-lived Node port).
- **Differential**: KEX vs cel-go, nightly (§3.8).
- **Stats**: gbstats golden fixtures (§8.4). Nightly A/A simulation: 10k simulated A/A experiments from synthetic data; false-positive rate within [4 %, 6 %] at α = 5 % for fixed horizon, and ≤ 5 % for sequential with a peek at every refresh.
- **Journeys**: engine tests with a fake clock (Oban testing in `:manual` mode); a chaos test kills jobs nodes mid-broadcast and asserts no duplicate sends (idempotency key) and no lost enrollments.
- **Send pipeline**: every Swoosh adapter against fakes only: a local fake SMTP server (`gen_smtp` server in `Ket.Test.FakeSMTP`) and a fake ESP HTTP server (`Ket.Test.FakeESP`, Bandit, answering the SES, Postmark, Resend, SendGrid and Mailgun request shapes from recorded fixtures, including 429/5xx and bounce callbacks with their signatures); the same fakes run in `bench/mock-provider`. Webhook and Slack/Discord channels against the existing webhook test receiver. Script providers: one JS provider (workerd) and one Elixir provider against `FakeESP`, covering every result → status mapping, throw/timeout = retry, and callback parsing. `messages.send`: idempotency replay and conflict, category rejection, agent confirmation.
- **Templates**: golden renders per source (stored, repo at two commits), escaping cases (HTML, attribute URLs, header CR/LF, JSON bodies), the MJML-unavailable fallback, unknown-variable behavior in preview vs production, and a push that breaks a repo template being refused.
- **Custom journey nodes**: JS and Elixir nodes with sync and durable execution, port routing, output schema violations to the `error` port or `on_error`, retries with one idempotency key, schema-hash mismatch after a redeploy, test-mode execution records.
- **CRM sync**: every destination adapter against **one mock CRM server** (`Ket.Test.FakeCRM`, Bandit) that implements the used endpoints of HubSpot, Salesforce, Intercom and Twenty (auth, batch limits, rate-limit responses, partial failures) and the signed-webhook receiver; diff correctness (adds, updates on property change, removes, DSR delete) on fixture cohorts; no live CRM in CI.
- **E2E** (Playwright): create a flag → an SDK test page flips within 1 s; a member edits a user's override on the user page → an `audit_entries` row exists and the SDK test page shows the new variant (OD-53); a test-mode journey email reaches the fake SMTP server; a journey built on the canvas (drag, wire, tidy up) publishes and runs a custom node in test mode.
- **API parity** (R-3): a CI check fails if an Op used by this plan's dashboard screens or script bridge ops has no `/api/v1` route in the generated OpenAPI document.

Open questions — none.

Risks
- The cel-go differential harness adds a Go toolchain to CI; acceptable because Go is already needed for the Go SDK and `bench/sse-fanout`.

---

## 22. Delivery plan (tracks)

One v1 release, no date; work runs as parallel tracks (OD-88). There is no MVP slice (R-2). Inside a track, steps are ordered; across tracks only the listed dependencies apply.

| Track · step | Content | Depends on | Exit criteria |
|---|---|---|---|
| A1 Flags core | Flag data model, KEX compiler + KIR, Elixir evaluator, hash, snapshot, `/f/v1/evaluate`, `/f/v1/rules`, flag Ops on `/api/v1` + dashboard CRUD, kill switch, prerequisites, revisions, `flags.explain`, flag-vectors | — | F2, F3, F5, F6 met; vectors green |
| A2 Delivery + SDKs | SSE (server + client), server SDK local eval (JS/Node, Go, Python, JVM), React SDK, SSR bootstrap, edge entrypoint, rules webhook, OpenFeature/OFREP, exposures → CH, remote config | A1 | F1, F1b, F4, F4b, F7, F9, F10 met |
| A3 Flag operations | Per-user overrides (scripts, user page, app API; OD-53), `flags.evaluate` hook, script `setState`, step/linear rollout plans, scheduled changes, approvals, lifecycle/stale + code refs, archive behavior (OD-49), crash correlation | A1 | override/audit e2e green |
| B1 Stats module | Metrics, sufficient-statistics SQL, `Ket.Experiments.Stats` (frequentist, sequential, CUPED, Bayesian, SRM, power) — built first (OD-54) | A1 (exposures from A2) | F11, F12; gbstats parity; A/A simulation passes |
| B2 Experiments + guards | Experiment lifecycle, layers/holdouts, sticky assignment, results UI; rollout guards and auto-halt on top of B1 | B1, A3 | guard simulations pass |
| C1 Messaging | Channels (email with the six Swoosh adapters and script providers, webhook, Slack/Discord, in-app), templates (stored and repo, variables, MJML/Liquid), send pipeline, `messages.send`, consent/caps/quiet hours/suppressions, subscriptions + Ket-hosted preference center, journeys with custom nodes + free-canvas builder, broadcasts, offers, referrals, links, UTM/attribution, lifecycle segments and cohort events, CRM sync (five destinations). Roadmap section G splits it into rows #116–#120 and #211–#219 (R-28, R-29). | A1 (in-app needs A2 streams) | F13–F18, F20, F21 |
| Later | Mobile push (APNs/FCM, token registration), web push, SMS (R-28), ad audience sync, conversion APIs, ad spend/ROAS (OD-52), multi-touch attribution, bandits, quantile metrics, arbitrary CUPED covariates, send-time optimization, group-unit experiments | — | — |

Open questions — none (build order: OD-54; messaging in v1: OD-09; roadmap shape: OD-88).

Risks
- Track C is the largest. Mitigation: it starts in parallel with A from day one and depends only on A1 (and A2 for in-app streams).

---

## 23. Owner answers applied in this file

| Topic | Answer |
|---|---|
| Targeting language | KEX subset of CEL syntax compiled to KIR (OD-45) |
| Default `bucket_by` | `user` (OD-46) |
| Runtime type error in a rule | Rule does not match (OD-47) |
| Default experiment engine | Frequentist + sequential + CUPED; Bayesian available (OD-48) |
| Archived flags | Serve last value for 30 d (OD-49) |
| SDK local-eval p99 | 10 µs/flag; 40 µs Python/Ruby (OD-50) |
| Preference center | Ket-hosted (OD-51) |
| Ad audience sync, ROAS | Later (OD-52) |
| Per-user overrides on the user page | Visible + editable, audit-logged (OD-53) |
| Build order | Stats module first, guards on top (OD-54) |
| Example 2 cap | `Math.min` (OD-03) |
| Messaging | v1 (OD-09) |
| Marketing scope rulings (2026-11-30) | Swoosh with six adapters plus script-registered email providers; mobile push later; CRM sync in v1 (webhook, HubSpot, Salesforce, Intercom, Twenty; mock CRM only); free-canvas journey builder with custom n8n-style nodes replacing the `script` node; templates stored or in the git repo, with the script ctx variable namespace; transactional `messages.send`; purpose-level consent plus topics; `messaging:send` for `journeys.enroll`; AI Assistant channel, no editable channels list (R-28) |
| Reference hardware | 4 vCPU / 8 GB / NVMe; §15 re-based (OD-39) |
| Tiers, deployment, API, docs, hooks | v1/later only (R-2); self-host only (R-1); app API parity (R-3); markdown docs (R-4); sync hooks + `.background` (R-5) |

No owner questions remain open for this scope.

## 24. Global risks

- **Semantic drift across SDKs** is the main correctness risk of local eval. Mitigation: one IR, the vector suite as the spec, differential fuzzing, SDK CI gates.
- **Streaming scale**: long-lived connections dominate edge memory, more so on an 8 GB reference node. Mitigation: F7 budget, shedding to polling, scaling the `edge` role separately.
- **SQLite family limits for marketing**: journeys and broadcasts are write-heavy. Mitigation: documented ceilings, Postgres recommended above them, chunked writes.
- **Statistics credibility**: wrong stats destroy trust. Mitigation: published methodology, gbstats parity, A/A simulations in CI.
- **Legal exposure in messaging** (consent, unsubscribe, quiet hours). Mitigation: one send pipeline whose checks cannot be bypassed, message categories, and every send decision recorded in `deliveries.reason`.
- **Dependency maturity**: `solid`, the `mjml` NIF (raw-HTML fallback), `tz`, `ex_json_schema` each have a stated fallback, as do the later `pigeon` and web push libraries; track A1 only adds `nimble_parsec`.
- **Third-party APIs tested only by fakes** (ESPs, CRMs, R-28): fixtures can drift from the real APIs. Mitigation: fixtures recorded from the providers' documented examples, `[verify]` marks re-checked at build, and `sync_destinations.test` / `channels.test` run against the real service when a member connects it.
