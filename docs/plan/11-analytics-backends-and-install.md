# 11 — Analytics backends, data migration and install

Status: v1 plan · 2026-11-25. Owner rulings R-25 (10-decisions Part 2). Roadmap track **I** (09, #191–#207). This file is binding for the analytics backend abstraction, `ket migrate`, the single-file binaries and the setup CLI; where it disagrees with 01 §6 / §10 or 08 §6, this file wins (R-25 supersedes the "no single binary" half of OD-85).

## 1. Goals and non-goals

Goals

- **G1 Selectable analytics DB.** `KET_ANALYTICS_DB` = `clickhouse` (default, unchanged behaviour) | `duckdb` (embedded in the BEAM, the whole system in one container) | `doris` (Apache Doris: MySQL wire protocol for queries, HTTP Stream Load for ingest).
- **G2 Full parity** on DuckDB and Doris: every ingest writer, every insight kind (trends, funnels incl. correlation, retention, paths, stickiness, lifecycle, web, revenue, groups, experiments, release health, AI and script observability), rollups, retention TTLs, DSAR erasure and pseudonymization, physical purge, cohort materialization, the user/group/property/KV stores, identity overrides and squash/unmerge, crash/feedback/AI/script-log tables, batch exports, SQL insights and the SQL editor in **each backend's own dialect**.
- **G3 One seam.** Every analytics call in `server/lib` goes through `Ket.Analytics`; no context outside the backend modules names a ClickHouse pool, `Ch`, RowBinary or a CH-only function.
- **G4 `ket migrate <from> <to>`** moves an install between app-DB kinds (`turso | sqlite | postgres`) or between analytics kinds (`clickhouse | duckdb | doris`), interactive or scripted, resumable, verified, never deleting the source.
- **G5 Any ket command through Docker** (`docker run ghcr.io/<owner>/ket migrate clickhouse duckdb`, `remote`, `eval`, `setup`, ...).
- **G6 Single-file binaries** (Burrito) for Linux x64, Linux arm64, macOS arm64, bundling workerd, esbuild, tsc, `ket-symbolizer` and every NIF, built natively per runner by a manually triggered workflow.
- **G7 Setup CLI** (`ket-setup`): checks Docker and ghcr.io auth, pulls the image, asks every question in a consola-like TUI, creates only Docker containers, one network and Docker volumes, writes an optional `bill.toml` without secrets, re-runs unattended from it (install and upgrade), uninstalls cleanly. Built for Windows x64, Linux x64/arm64, macOS arm64 by a manually triggered workflow.

Non-goals

- No cluster mode for DuckDB: it is one file owned by one BEAM node. Cluster mode stays ClickHouse (`KET_CH_CLUSTER`) and Doris (native FE/BE distribution). Boot refuses `duckdb` with more than one node (§6.4).
- No live dual-write or zero-downtime cut-over between backends; `ket migrate` needs the server stopped or a write freeze (§10).
- No Doris container in CI or tests: Doris is proven with golden SQL and wire-level fakes only (R-25). No ClickHouse or Doris inside the single-file binary.
- No native Windows Ket (POSIX-only deps: `muontrap`, workerd cgroup modes); Windows runs Ket through Docker, the setup CLI is the only Windows-native artifact.
- No new analytics features: track I changes where data lives, not what Ket computes.
- No benchmarks run by agents (owner rule); the existing `bench-load` harness gains a `--backend` switch only.

## 2. What exists today (the surface the abstraction must cover)

Read for this plan (paths under `server/`):

| Area | Code | ClickHouse specifics used |
|---|---|---|
| Pools, connection, migrate entry | `lib/ket/ch.ex` (`Ket.CH`: pools `Ket.CH.Write` 4, `Ket.CH.Read` 16, `Ket.CH.Batch` 4, `Ket.CH.Repo` via `ecto_ch`; `insert_rowbinary/4`, `conn_opts/1`, `pending?/1`, `migrate/3`) | HTTP `ch` client, pool settings (`async_insert=0`, `readonly=2`, memory/time limits) |
| Migrator | `lib/ket/ch/migrator.ex`, `priv/ch/migrations/0001…0175` (30 files), `mix ket.ch.migrate` | template vars `{database} {cluster} {on_cluster} {engine} {canon_fn} {dict_user} {dict_password}`, `-- ket:cluster_only`, bookkeeping `schema_migrations`, `system.functions` |
| DDL | 16 `ReplacingMergeTree` (3 with `(version, is_deleted)`), 10 `AggregatingMergeTree`, 2 `SummingMergeTree`, 8 `MergeTree`, 12 materialized views, 1 dictionary, 1 SQL UDF (`ket_canon`), `Distributed` `events_dist`, `JSON(max_dynamic_paths=512)`, 147 `LowCardinality`, `Enum8`, `IPv6`, `Map`, `Array`, skip indexes (`bloom_filter`, `tokenbf_v1`, `ngrambf_v1`, `minmax`), `PARTITION BY toYYYYMM`, `SAMPLE BY cityHash64(distinct_id)`, per-row saturating TTLs (`0175_ttl_saturate.sql`), block number/offset columns | |
| Headers | `-- ket:sql_exposed: true\|false`, `-- ket:dsr subject_columns=… mode=delete\|pseudonymize\|delete_objects_then_rows` / `exempt=…` read at compile time by `Ket.Compliance.DSR.CH` and the `ch-row-policy` CI job | |
| Ingest writers | `lib/ket/ingest/rows.ex` (routing to 9 tables, column lists and CH types, insert settings), `lib/ket/ingest/batcher.ex` (100k rows / 16 MiB / 1 s, `insert_deduplication_token`, row bisection on reject), `lib/ket/ingest/wal.ex` (WAL holds normalized events; batchers encode), `lib/ket/ingest/warnings.ex` | `Ch.RowBinary.encode_rows/2`, `input_format_binary_read_json_as_string`, `type_json_skip_duplicated_paths`, `json_type_escape_dots_in_keys` |
| Other writers | `users/identity/store.ex` (`async_insert=1, wait_for_async_insert=1`), `ai/observe/writer.ex`, `scripts/observe/writer.ex`, `ai/semantic_cache.ex`, `ai/satisfaction/store.ex`, `ai/evals/results.ex`, `behavior/compute.ex`, `cohorts.ex`, `revenue/record.ex`, `policies/assign.ex`, `compliance/object_refs.ex`, `crashes/*` | `INSERT … SELECT`, lightweight `DELETE`, `ALTER TABLE … UPDATE` |
| Query layer | `lib/ket/query/**` (7.5k lines: `trends`, `funnels` (one `arrayFold` instead of `windowFunnel`), `retention`, `paths`, `stickiness`, `lifecycle`, `web`, `groups`, `correlation`, `filter`, `prop`, `range`, `sampling`, `limits`, `executor`), `lib/ket/query/ketql.ex` + `ketql/lexer.ex` (KetQL → CH SQL, raw `dialect: "clickhouse"`), `lib/ket/query/sql/users.ex` + `priv/ch/sql_views/{shared,env}.sql` (per-env CH users, row policies, DEFINER views), `lib/ket/insights.ex`, `insights/sql.ex`, `insights/async.ex` | `{name:Type}` params, `FINAL` (54 sites), `SAMPLE`, `ARRAY JOIN` / `arrayJoin`, `LIMIT n BY`, `WITH FILL`, `argMax`/`argMin`/`argMaxIf`, `uniq*`, `-State/-Merge/-If` combinators, `quantile(s)`, `windowFunnel`, `retention`, `lagInFrame`, `toStartOf*`, `toTimeZone`, JSON subcolumns and `JSONExtract*`/`JSONAllPathsWithTypes`, `EXPLAIN ESTIMATE`, `KILL QUERY`, `system.processes`/`query_log` |
| Cohorts | `lib/ket/cohorts.ex`, `cohorts/definition.ex` (`windowFunnel`), `cohorts/actors.ex` (`ARRAY JOIN`) | versioned `ReplacingMergeTree(version, is_deleted)` swap |
| Retention, DSAR | `compliance/retention/stores.ex` (06 §5.5.2), `compliance/dsr/ch.ex`, `compliance/dsr.ex` (`APPLY DELETED MASK IN PARTITION`), `compliance/jobs/physical_purge.ex`, `users/jobs/squash.ex`, `users/unmerge.ex` | lightweight `DELETE` (`lightweight_deletes_sync`), mutations (`mutations_sync`), `system.parts`, `system.mutations` |
| Exports | `pipelines.ex`, `pipelines/export.ex` | `INSERT INTO FUNCTION s3/azureBlobStorage/url/file` |
| Boot, health, config | `boot.ex` (migrate before pools), `health.ex` (`SELECT 1` on Write/Read), `config.ex` (`KET_CH_*`) | |

62 files name `Ket.CH` today. `Ket.CH.Repo` (`ecto_ch`) has no caller outside `lib/ket/ch` and is deleted in #191.

App DB (for the app-DB half of `ket migrate`): `lib/ket/repo.ex` (`Ket.Repo` facade, `schemes/0` = `postgres postgresql file libsql libsql+replica`, `blob/1`, `transact_write/2`), `repo/pg.ex`, `repo/lite.ex` + `lite_adapter.ex` (`ecto_libsql`), `repo/dialect.ex`; one Ecto migration set for both families (01 §5.3).

## 3. The `Ket.Analytics` seam

### 3.1 Modules

```
lib/ket/analytics.ex                 Boundary top: facade + backend selection (exports Dialect, Schema, Capabilities, Table)
lib/ket/analytics/backend.ex         @behaviour Ket.Analytics.Backend
lib/ket/analytics/dialect.ex         @behaviour Ket.Analytics.Dialect (SQL fragments per construct)
lib/ket/analytics/schema.ex          table specs: columns, logical types, key, engine kind, TTL, rollups, headers
lib/ket/analytics/rollups.ex         the 12 MV definitions as backend-neutral specs (source, group key, aggregates)
lib/ket/analytics/janitor.ex         TTL and fixed-retention deletes for backends without native TTL
lib/ket/analytics/freeze.ex          write freeze (§10.5)
lib/ket/analytics/ch/…               today's Ket.CH, Ket.CH.Migrator, SQL.Users (moved, renamed)
lib/ket/analytics/duckdb/…           DuckDB backend (duckdbex 0.7.1)
lib/ket/analytics/doris/…            Doris backend (MyXQL 0.9.0 already locked + Finch Stream Load)
priv/ch/migrations/                  unchanged path (template source of truth for headers)
priv/duckdb/migrations/              same version numbers, DuckDB DDL
priv/doris/migrations/               same version numbers, Doris DDL
priv/{duckdb,doris}/sql_views/       per-env editor views (DuckDB: views only; Doris: views + users + row policies)
priv/doris/udf/ket-udf.jar           Java UDAF jar (§7.6), built from native/doris-udf
```

`Ket.CH` keeps its module name as the ClickHouse backend's connection module (`Ket.Analytics.CH` aliases it) so the diff stays mechanical; its Boundary becomes internal to `Ket.Analytics` (`deps: [Ket.Analytics]` in every former caller, `Ket.CH` exported to nobody). The boundary test (`test/ket/boundary_test.exs`) gains a case proving a context that names `Ket.CH` fails to compile.

### 3.2 Behaviour

```elixir
defmodule Ket.Analytics.Backend do
  @type table :: atom
  @type rows :: [[term]]                     # value lists in Ket.Analytics.Schema column order
  @type stmt :: {iodata, params :: map}       # params by name; the dialect renders placeholders

  # lifecycle
  @callback child_specs(config :: keyword) :: [Supervisor.child_spec()]
  @callback migrate(config :: keyword) :: [pos_integer]           # idempotent, forward-only
  @callback pending?(config :: keyword) :: boolean
  @callback ping(pool :: :write | :read) :: :ok | {:error, term}
  @callback capabilities() :: Ket.Analytics.Capabilities.t()
  @callback dialect() :: module                                  # a Ket.Analytics.Dialect

  # writes (all pass Ket.Analytics.Freeze first)
  @callback insert(table, rows, opts :: keyword) :: :ok | {:error, term}            # opts: token, sync
  @callback insert_select(table, stmt, opts :: keyword) :: :ok | {:error, term}
  @callback delete(table, where :: stmt, opts :: keyword) :: {:ok, non_neg_integer} | {:error, term}
  @callback update(table, set :: stmt, where :: stmt, opts :: keyword) :: :ok | {:error, term}
  @callback purge_physical(table, opts :: keyword) :: :ok | {:error, term}

  # reads
  @callback query(stmt, opts :: keyword) :: {:ok, Ket.Query.Result.t()} | {:error, Ket.Error.t()}
  @callback stream(stmt, opts :: keyword) :: Enumerable.t()        # exports, migrate
  @callback cancel(query_id :: String.t()) :: :ok
  @callback estimate(stmt, opts :: keyword) :: {:ok, map} | {:error, Ket.Error.t()}

  # SQL editor isolation (02 §10.7.4)
  @callback editor_ensure(env_id :: String.t(), opts :: keyword) :: {:ok, keyword} | {:error, Ket.Error.t()}
  @callback editor_drop(env_id :: String.t(), opts :: keyword) :: :ok
  @callback editor_check(sql :: String.t(), env_id :: String.t()) :: :ok | {:error, Ket.Error.t()}

  # export sinks (02 §12.1)
  @callback export(stmt, sink :: map, format :: atom, opts :: keyword) :: {:ok, map} | {:error, term}
end
```

Options shared by every call: `:pool` (`:write | :read | :batch`), `:query_id`, `:limits` (the `Ket.Query.Limits` map, translated per backend), `:comment` (the `log_comment` JSON), `:database`. The facade `Ket.Analytics` resolves the backend once at boot (`:persistent_term`) and exposes the same functions without the backend argument. Errors map to the existing `%Ket.Error{}` kinds (`query_timeout`, `query_too_large`, `query_memory`, `query_cancelled`, `bad_regex`, `analytics_unavailable`) so `Ket.Query.Executor` callers see no difference.

### 3.3 Capabilities

`Ket.Analytics.Capabilities` is a struct the backend returns; code branches on flags, never on the backend name.

| Flag | ClickHouse | DuckDB | Doris | Used by |
|---|---|---|---|---|
| `cluster` | yes (`KET_CH_CLUSTER`) | no | yes (native) | boot preflight, `ket migrate`, migrator vars |
| `native_ttl` | yes | no → `Ket.Analytics.Janitor` | partial (fixed-TTL tables by dynamic partitions; per-row → Janitor) | Retention.Stores, Janitor |
| `insert_dedup` | `:token` | `:token_table` | `:label` | Batcher, migrate |
| `rollups` | `:mv` | `:writer` (same transaction) | `:writer` (labeled transaction) | Rollups, Batcher |
| `uniq_state` | `:sketch` | `:exploded` | `:hll` | Dialect `merge/3`, migrate reseed |
| `delete_predicate` | `:any` | `:any` | `:any` on Unique/Duplicate, `:key_only` on Aggregate | DSR, Retention |
| `update` | `:mutation` (async, `mutations_sync`) | `:sync` | `:sync` (Unique tables only) | Squash, Unmerge, DSR pseudonymize |
| `physical_purge` | `:mask` (`APPLY DELETED MASK`) | `:rewrite` | `:compaction` | PhysicalPurge |
| `fold` | `:native` (`arrayFold`) | `:native` (`list_reduce` with initial) | `:udaf` (`ket_funnel`) | Funnels |
| `canon` | `:udf` (`ket_canon` + dictionary) | `:macro` (`ket_canon` macro over a map table) | `:join` (rewrite to a join) | Filter, every user-counting compiler |
| `editor_isolation` | `:db_users` | `:parse_tree` | `:db_users` | Insights.SQL |
| `server_export` | `[:s3, :azure, :url, :file]` | `[:file]` (+ Ket upload) | `[:s3]` (+ Ket upload for the rest) | Pipelines.Export |
| `sample` | `:sample_clause` | `:hash_predicate` | `:hash_predicate` | Sampling, Funnels, Correlation |
| `async_query` | yes (`query_id`, `system.processes`) | yes (Ket-side registry, interrupt) | yes (`trace_id`, `KILL QUERY`) | Insights.Async |

### 3.4 Dialect: how the SQL is produced

Two ways to reach three dialects were weighed: (a) compilers keep emitting ClickHouse SQL and a transpiler rewrites it; (b) compilers emit portable SQL and call a dialect module for every non-portable construct. **(b) is chosen**: the compilers already build SQL from small helpers (`Filter`, `Prop`, `Range`, `Params`), a transpiler over arbitrary CH SQL would be a parser Ket does not have, and golden SQL per backend makes every construct reviewable.

- `Ket.Analytics.Dialect` callbacks, one per construct of §4 (about 60): `param(name, type)`, `final(table)`, `sample(table, fraction)`, `canon(expr)` (returns `{expr, joins}`), `prop(path, type)`, `user_prop(...)`, `time_bucket(unit, expr, tz)`, `to_tz(expr, tz)`, `date_diff(unit, a, b)`, `arg_max(v, k, cond \\ nil)`, `arg_min/3`, `uniq(expr, :approx | :exact, cond)`, `merge(kind, col)` (state reads of rollups), `quantiles(expr, qs, cond, :approx | :exact)`, `count_if/1`, `sum_if/2`, `array_join(expr, alias)`, `list_map/2`, `list_filter/2`, `list_sort/2`, `list_slice/3`, `list_has/2`, `group_list/2`, `fold(list, lambda_ir, init)`, `window_funnel(window, ts, conds)`, `retention(conds)`, `lag(expr, n, default)`, `limit_by(n, keys)`, `fill(series_spec)`, `regex_match/2`, `regex_extract/3`, `regex_replace_all/3`, `hash64/1`, `uuid_v7_time/1`, `json_text/2`, `json_keys/1`, `if/3`, `multi_if/1`, `if_null/2`, `settings(limits)`, `explain_estimate/1`, `quote_ident/1`.
- `Ket.Analytics.Dialect.CH` returns exactly today's text, so ClickHouse golden SQL of every existing compile test (`test/ket/query/*_compile_test.exs`) is byte-identical before and after #191: that is the refactor's proof.
- CI lint `analytics-dialect` (`scripts/ci/analytics-dialect.mjs`, added to the plan-registry job family, 01 §3.4): outside `lib/ket/analytics/**`, no string literal in `lib/**` may contain a ClickHouse-only token (`FINAL`, `SAMPLE `, `ARRAY JOIN`, `arrayJoin(`, `windowFunnel(`, `argMax`, `uniq`, `toStartOf`, `JSONExtract`, `{…:Type}` placeholders, `FORMAT `, `SETTINGS`, `ALTER TABLE`, `system.`); a per-file allowlist with a reason covers ClickHouse-only features that stay ClickHouse-only (the `clickhouse` connector of 03 §12, which talks to a *customer's* ClickHouse).
- KetQL (`Ket.Query.KetQL`) becomes dialect-aware: the lexer gains DuckDB (`::` casts, `$1`, `->>`, `list[1]`) and Doris (backticks, `?`) token rules; sugar rewrites call the dialect (`properties.plan.tier` → `properties.plan.tier` on CH, `json_extract_string(properties, '$."plan"."tier"')` on DuckDB, `properties['plan']['tier']` on Doris); `dialect:` accepts `ketql` and the active backend's raw name (`clickhouse`, `duckdb` or `doris`). A raw query in another backend's dialect is refused with `invalid_input` naming the active dialect. Saved SQL insights (02 §10.9) store `dialect`; after `ket migrate` to another backend, raw insights of the old dialect are flagged `needs_rewrite` (listed by `ket migrate` and in the dashboard), KetQL ones keep working.

### 3.5 How the ClickHouse code moves (#191, no behaviour change)

1. Add `Ket.Analytics` + behaviour + `Dialect.CH` + `Capabilities`; implement `Ket.Analytics.CH` by delegating to today's functions.
2. Split `Ket.Ingest.Rows` into the neutral part (`rows/3`, `columns/1`, logical `types/1`, routing) and the encoder (`Ket.Analytics.CH.RowBinary.encode/2`, today's `Ch.RowBinary.encode_rows` call); `Batcher` calls `Ket.Analytics.insert(table, rows, token: …)`; row bisection on reject stays in the batcher (backend-neutral: it re-calls `insert` with halves).
3. Move `Ket.CH.Migrator` under `Ket.Analytics.CH.Migrator` (same file template rules); `Ket.Boot` calls `Ket.Analytics.migrate/1`; `mix ket.ch.migrate` becomes `mix ket.analytics.migrate` (old task kept as an alias for one release).
4. Move `Ket.Query.SQL.Users` to `Ket.Analytics.CH.Editor`; `Ket.Insights.SQL` calls `editor_ensure/2`.
5. Rewrite callers group by group (each a reviewable commit, CH golden SQL unchanged after each): query compilers; cohorts; users/identity/squash/unmerge/links/subject; compliance (DSR, retention, object refs, records, physical purge); AI (observe, spend, satisfaction, semantic cache, evals); scripts observe + stored counts; crashes, feedback, revenue, policies, behavior, experiments, flags lifecycle, groups, events discover, ops (volume, schemas, insights query), pipelines + export, health, ingest warnings.
6. `Ket.Config`: `KET_ANALYTICS_DB` (default `clickhouse`); `KET_CH_*` unchanged and required only when the backend is `clickhouse`.
7. Delete `Ket.CH.Repo` and the `ecto_ch` dependency if nothing else needs it (verify with `mix xref`).

The DSR store ids stay `ch:<table>` (they are persisted in DSR reports and audit rows); only their implementation is backend-neutral.

**As built (track I, #191).**

- *Calls.* Statements are `{sql, params}`; every call takes `conn:` (a pool atom `:read` / `:write` / `:batch`, or a connection a test started), so the former `Ch.query(conn, sql, params, opts)` sites became `Ket.Analytics.query({sql, params}, conn: conn, ...)` one for one. The behaviour also has `configured?/1`, `running?/0`, `database/1`, `encode/2` + `insert_encoded/3` (the batcher keeps sizing, hashing and bisecting opaque encoded rows), `row_env/1`, `query!/2`, `progress/2`, `editor_forget/2`; `insert/3` takes `:columns` and `:types` (the Schema's logical types) and `:token`. `export/4` is not in the behaviour yet: `Ket.Pipelines.Export` keeps its ClickHouse sink SQL until #195/#198 give the other backends their sinks. The RowBinary encoder is `Ket.Analytics.CH.encode/2` (no separate module).
- *Errors.* `%Ket.Analytics.Error{kind, code, message}` with `kind` in `timeout | row_limit | memory | cancelled | bad_regex | rejected | failed`; callers (executor, batcher bisection, ad-hoc exports) branch on `kind`, `code` stays the backend's code (`details.ch_code`, logs). `Ket.Error.ch_unavailable/2` matches it by shape (its boundary has no deps).
- *Placeholders.* `{name:Type}` (logical types of `Ket.Query.Params`) is the neutral placeholder form of a Ket statement; `Dialect.param/2` writes it and `Dialect.render/2` turns it into the backend's own placeholders before a statement runs (ClickHouse: unchanged). So the `analytics-dialect` lint does not flag `{…:Type}`: rewriting ~470 sites in ~90 files to call `param/2` would change no SQL and give a second backend nothing a one-function renderer does not.
- *Lint baseline.* `scripts/ci/analytics-dialect.mjs` scans string literals (not docs, comments, regex sigils or interpolated code). The query compilers (`lib/ket/query/**` except KetQL) are fully behind the dialect; the files that still write ClickHouse SQL inline are listed in `scripts/ci/analytics-dialect.baseline.txt` with their count and the issue that moves them (#194/#197 for reads and KetQL, #195/#198 for stores). The count is a ratchet: more or fewer hits both fail until the baseline is edited. `allow` lines: the `clickhouse` connector and two OpenAPI description strings.
- *Schema.* `Ket.Analytics.Schema` is parsed at compile time from `priv/ch/migrations` by `Ket.Analytics.Schema.Parser` (CREATE TABLE, `AS` copies, ADD/MODIFY/DROP COLUMN with `AFTER`, MODIFY TTL, headers, `-- ket:cluster_only`); logical types are the ClickHouse type names until #193 maps them. `rollups/0` lists the 12 MVs (name, source, target); the aggregate specs of `Ket.Analytics.Rollups`, `Janitor` (#193) and `Freeze` (#200) are not part of #191.
- *Proof.* `Ket.Test.Golden` (`test/support/golden.ex`) records the SQL, params and settings of every compile the `*_compile_test` files and `test/ket/analytics/ch_golden_test.exs` make (keyed by a hash of the input) under `test/support/golden/clickhouse/`; they were recorded before the refactor and pass unchanged after it. The golden-update env var of `translate_test.exs` rewrites them; #192 adds `mix ket.golden.update` and the other dialects.
- *Config, health.* `KET_ANALYTICS_DB` accepts the names `Ket.Analytics.names/0` has (only `clickhouse` until #193/#196 add theirs); `KET_CH_URL` is required in production only with `clickhouse`. The readiness check of the read pool is named after the backend (`clickhouse`, unchanged). `Capabilities` also carries `name`.

## 4. Feature mapping

Every ClickHouse feature Ket uses, with the DuckDB 2.0.1 (bundled by duckdbex 0.7.1) and Doris equivalents. "Gap" rows say how parity is reached. Items marked **[verify]** are checked against the pinned versions when the issue starts (the DuckDB ones in the real test suite, the Doris ones against the Doris SQL manual of the pinned release, recorded in the issue).

### 4.1 Table engines and storage

| ClickHouse | DuckDB | Doris | Gap and closure |
|---|---|---|---|
| `MergeTree` (ingest_warnings, heatmap_points, script_invocations, script_logs, object_refs, policy_assignments, ai_semantic_cache, ai_eval_results) | plain table, rows in insertion order; no partitions (row-group zone maps on `ts`) | Duplicate Key model, key = the CH `ORDER BY` prefix, `AUTO PARTITION BY RANGE (date_trunc(ts, 'month'))`, `DISTRIBUTED BY HASH(env_id) BUCKETS AUTO` | none |
| `ReplacingMergeTree` without version, key contains a unique id (events, crash_occurrences, feedback, ai_requests, ai_bodies, consent_records, release_sessions) | append-only; retries are made exact by the insert-token table (§4.4). Tables that are legitimately re-written by key (release_sessions, crash_occurrences on regroup, feedback on triage [as built #194]) get `PRIMARY KEY` on the CH key and `INSERT OR REPLACE` | Unique Key model, merge-on-write (`enable_unique_key_merge_on_write = true`), key = CH `ORDER BY`; events are Unique (not Duplicate) so squash/unmerge/pseudonymize can `UPDATE` them | DuckDB events have no PK (ART index on 100M+ rows is too costly); dedup comes from tokens, which is stricter than CH's eventual merge |
| `ReplacingMergeTree(version)` / `(version, is_deleted)` (user_id_overrides, user_properties, group_properties, cohort_members, user_kv_changes, revenue_events, user_behavior_vectors, ai_satisfaction_estimates, feedback_texts) | `PRIMARY KEY (CH key)`; writer `INSERT … ON CONFLICT DO UPDATE SET … WHERE excluded.version >= t.version`; `is_deleted` kept as a column | Unique Key MoW with `"function_column.sequence_col" = "version"`; `is_deleted` kept as a column | DuckDB rejects two rows with one key in one `INSERT … ON CONFLICT` **[verify]**: the writer pre-reduces a batch by key (`arg_max` by version) in the staging select |
| `FINAL` (54 read sites) | `final/1` renders the bare table, plus `is_deleted = 0` where the table has it | same (MoW reads are already merged) | none |
| `AggregatingMergeTree` + `-State` columns (users, user_devices, sessions, event_hourly, web_hourly, group_activity, flag_exposures, ai_spend_daily, ai_spend_15m, release_health_daily) | "merge table": `PRIMARY KEY (CH key)`, one plain column per state: `argMin/argMax(v, k)` → columns `c` and `c__k`; `uniq(x)` → `x` added to the key ("exploded rollup", §7.3); merged by `ON CONFLICT DO UPDATE` expressions | Aggregate Key model: `SUM`, `MIN`, `MAX`, `REPLACE_IF_NOT_NULL` (for `any`), `HLL_UNION` (for `uniq`), `AGG_STATE<min_by(…)>` / `AGG_STATE<max_by(…)>` with `GENERIC` aggregation for `argMin/argMax` **[verify AGG_STATE on Aggregate Key columns]** | Reads go through `Dialect.merge(kind, col)`: CH `argMaxMerge(c)`, DuckDB `arg_max(c, c__k)`, Doris `max_by_merge(c)` |
| `SimpleAggregateFunction(sum/min/max/any)` | upsert `t.c + excluded.c`, `least`, `greatest`, `coalesce(t.c, excluded.c)` | `SUM`, `MIN`, `MAX`, `REPLACE_IF_NOT_NULL` | `any` is arbitrary in CH; "first non-null" (DuckDB) and "last non-null" (Doris) are both valid `any` |
| `SummingMergeTree` (user_event_counts, flag_eval_counts) | merge table with `SUM` upserts | Aggregate Key `SUM` | none |
| Materialized views `… TO target` (12) | no triggers: the writer runs each rollup's `INSERT INTO target SELECT … FROM staging GROUP BY … ON CONFLICT DO UPDATE` in the batch transaction (§7.2) | same, inside one labeled explicit transaction after the Stream Load into a staging table (§7.5) **[verify `BEGIN WITH LABEL` + multi-table `INSERT INTO … SELECT` on the pinned release]** | `Ket.Analytics.Rollups` holds one spec per MV (source table, filter, group key, aggregates); CH DDL is generated from it too and compared with the existing migrations in a test, so the three backends cannot drift |
| Dictionary `user_overrides_dict` (latest-version view, 90-day incremental) + `CREATE FUNCTION ket_canon` (`dictGetOrDefault`) | table `user_overrides_map (env_id, from_user_id PRIMARY KEY …, to_user_id)` maintained by the overrides writer and squash in the same transaction; `CREATE OR REPLACE MACRO ket_canon(u) AS coalesce((SELECT to_user_id FROM user_overrides_map m WHERE m.from_user_id = u), u)` (decorrelated to a hash join by the planner) | same map table (Unique Key); Doris has no SQL-bodied functions with subqueries, so `Dialect.canon/1` returns `coalesce(m.to_user_id, e.user_id)` plus a `LEFT JOIN user_overrides_map m ON …` the compiler adds once per scope | map table holds the full latest mapping (the CH dictionary's 90-day filter is an incremental-load filter, not a semantic one), so results match |
| `KET_CH_CANON_FN` (server-global name) | ignored: macros live in the database file | ignored: no function | config warns when set with another backend |
| `Distributed` + `ON CLUSTER` + `Replicated*` | none; boot refuses multiple nodes | native: tablets, `"replication_num" = KET_DORIS_REPLICATION`; `{on_cluster}` and `{engine}` render empty | none |
| `PARTITION BY toYYYYMM(ts)` | none | auto range partitions by month | DuckDB retention deletes are row deletes (Janitor), not partition drops |
| `ORDER BY` / primary key | `PRIMARY KEY` only where §4.1 says; otherwise insertion order | key columns (Duplicate/Unique/Aggregate) + bucket hash | none |
| `SAMPLE BY cityHash64(distinct_id)`, `SAMPLE 0.1` | `sample/2` → `WHERE hash(distinct_id) % 10000 < 1000` (per-user, deterministic like CH) | `(SELECT * FROM t WHERE pmod(murmur_hash3_64(distinct_id), 10000) < 1000) AS t` (as built, track I: `pmod`, since the hash is signed and `%` keeps its sign; a subquery, since callers append WHERE/JOIN) | hash values differ per backend; nothing persisted depends on them |
| Per-row TTL `toDateTime(least(ts + toIntervalDay(retention_days), …))`, fixed TTLs (7/30/90/180/400 days, `expires_at + 1 h`) | `Ket.Analytics.Janitor` (jobs role, hourly, chunked by day): `DELETE FROM t WHERE <ttl expr> < now()` per table from the schema spec, then `CHECKPOINT` | per-row TTL → Janitor `DELETE`; fixed-TTL Duplicate tables (`script_logs`, `ingest_warnings`, `ai_eval_results`) → `dynamic_partition.start = -N` by day | CH TTL is merge-time (lazy) too, so "gone within an hour" is the same contract; saturation (0175) is expressed in the spec and rendered per dialect |
| Codecs, `LowCardinality`, `Enum8` | `VARCHAR` (automatic dictionary/FSST compression); enums stored as their names | `VARCHAR` (dictionary encoding), `"compression" = "zstd"` | CH returns enum names already, so values match |
| Skip indexes `bloom_filter`, `tokenbf_v1`, `ngrambf_v1`, `minmax` | none (zone maps only); DuckDB installs are small by design | `bloom_filter_columns`, `INDEX … USING NGRAM_BF`, `USING INVERTED` for `pathname` | performance only |
| Block number/offset columns (`enable_block_number_column`) | not needed (`UPDATE` is native) | not needed | none |
| `BACKUP … TO Disk('backups')` (`ch_maint`, 01 §10.3) | `CHECKPOINT`, then copy the file under the writer lock (`Ket.Analytics.DuckDB.Backup`), into the same backups target | `BACKUP SNAPSHOT … TO <repository>` (S3 repository) documented; Ket triggers it when a repository is configured | Doris local-disk backups are not offered (Doris backups need a repository) |

### 4.2 Types

| ClickHouse | DuckDB | Doris |
|---|---|---|
| `UUID` | `UUID` | `VARCHAR(36)` lowercase canonical (shortcut: 2× the bytes of `LARGEINT`; switch if Doris storage becomes the bottleneck) |
| `DateTime64(3, 'UTC')`, `DateTime`, `Date`, `Date32` | `TIMESTAMP` (UTC by convention, ms precision kept by the writer), `DATE` | `DATETIME(3)`, `DATE` |
| `JSON(max_dynamic_paths = 512)` | `JSON` (built-in json extension, statically linked **[verify in the duckdbex build]**) | `VARIANT` |
| `Map(K, V)`, `Array(T)`, `Tuple` | `MAP`, `T[]`, `STRUCT` | `MAP`, `ARRAY`, `STRUCT` |
| `IPv6` | `VARCHAR` (canonical text; the `inet` extension is not loaded) | `IPV6` |
| `UInt8..UInt64`, `Int*`, `Float64`, `Decimal` | `UTINYINT..UBIGINT`, `INTEGER`, `DOUBLE`, `DECIMAL` | `TINYINT..LARGEINT` (unsigned widened one size), `DOUBLE`, `DECIMAL` |
| `AggregateFunction(...)` | §4.1 merge-table columns | `HLL`, `AGG_STATE<…>` |

### 4.3 Query functions and clauses

| ClickHouse | DuckDB | Doris | Gap and closure |
|---|---|---|---|
| `{name:Type}` bound params | prepared statement `$name` (duckdbex `prepare_statement` / `execute_statement`) | MyXQL server-side prepared `?` **[verify `enable_server_side_prepared_statement`]**; fallback `Ket.Analytics.Doris.Inline` typed literal renderer (strings via `quote/1` only, numbers/dates formatted from Elixir types) | the inliner is covered by a fuzz test with hostile strings |
| `argMax`/`argMin`/`argMaxIf` | `arg_max(v, k)`, `arg_min`, `arg_max(v, k) FILTER (WHERE c)` | `max_by(v, k)`, `min_by`; `-If` as `max_by(if(c, v, NULL), if(c, k, NULL))` **[verify null skipping]** | none |
| `uniq`, `uniqCombined`, `uniqExact`, `uniqMerge` | `count(DISTINCT x)` (exact; CH `uniq` is exact below 65 536 values, so the shared suite matches); `uniqMerge` on rollups → `count(DISTINCT x)` over the exploded key | `approx_count_distinct(x)`, `count(DISTINCT x)`, `HLL_UNION_AGG(c)` | DuckDB is never less exact than CH |
| `countIf`, `sumIf`, other `-If` | `count(*) FILTER (WHERE c)`, `sum(x) FILTER (WHERE c)` | `sum(CASE WHEN c THEN 1 ELSE 0 END)`, `sum(CASE WHEN c THEN x END)` | none |
| `quantile(s)`, `quantileExact`, `quantile(s)StateIf` + `-Merge` in one statement | `quantile_cont(x, [qs]) FILTER (…)` (exact); the dialect flattens State/Merge pairs (no persisted quantile states exist in the schema) | `percentile_approx(x, q)`, `percentile(x, q)` (exact), `percentile_array(x, [qs])` | none |
| `arrayJoin(e)` / `ARRAY JOIN e AS a` | `unnest(e)` / `CROSS JOIN unnest(e) AS t(a)` | `LATERAL VIEW explode(e) t AS a` | the dialect returns a FROM fragment, compilers no longer splice `ARRAY JOIN` |
| `arrayMap`, `arrayFilter`, `arraySort`, `arraySlice`, `arrayEnumerate`, `has`, `groupArray`, `groupArraySorted`, `tupleElement`, `mapKeys`, `splitByChar` | `list_transform`, `list_filter`, `list_sort`, `list_slice` (1-based), `generate_subscripts`, `list_contains`, `list(x ORDER BY …)`, `struct_extract`, `map_keys`, `string_split` | `array_map`, `array_filter`, `array_sort`/`array_sortby`, `array_slice`, `array_enumerate`, `array_contains`, `collect_list` (+ sort), `struct_element`, `map_keys`, `split_by_string` | Doris lambdas take scalar functions only (3.x docs); none of Ket's lambdas aggregate |
| `arrayFold` (ordered/strict funnels, `Ket.Query.Funnels`) | `list_reduce(list, lambda, initial)` **[verify the 3-argument form on 2.0.1]**; fallback a recursive CTE over the sorted step list | **gap: Doris has no fold.** Closed by the Java UDAF `ket_funnel` (§7.6) that runs the same greedy state machine over `(ts, step_mask)` pairs and returns the furthest attempt's timestamps | the Elixir reference implementation of the fold (`Ket.Query.Funnels.Oracle`, new, test-only) is the differential oracle for all three |
| `windowFunnel` (cohort two-step rule, experiments) | the fold above (two steps) | native `window_funnel(window, 'default', ts, c1, c2)` | none |
| `retention(c0, c1, …)` | `[bool_or(c0), bool_or(c0) AND bool_or(c1), …]` | native `retention(c0, c1, …)` | none |
| `lagInFrame` / window frames | `lag(x, n, default) OVER (…)` | `lag(x, n, default) OVER (…)` | CH `lagInFrame` respects the frame; Ket's uses are unbounded-preceding frames, where both equal `lag` |
| `LIMIT n BY k` (5 sites) | `QUALIFY row_number() OVER (PARTITION BY k ORDER BY …) <= n` | subquery with `row_number()` and an outer `WHERE rn <= n` | none |
| `WITH FILL` (12 sites) | `LEFT JOIN` against `range(from, to, step)` | `LEFT JOIN` against the `numbers("number" = "n")` table function | `Dialect.fill/1` returns the join |
| `toStartOf{Minute,FiveMinutes,Hour,Day,Week,Month,Year,Interval}`, `toTimeZone`, `dateDiff` | `date_trunc`, `time_bucket`, `timezone(tz, ts)` (ICU, statically linked **[verify]**), `date_diff` | `date_trunc`, `date_floor`, `convert_tz` (BE needs tz data, checked at migrate time), `timestampdiff` | ISO-Monday weeks are explicit in every dialect (01 §4.9) |
| JSON subcolumns `properties.a.b`, `::String`, `JSONExtract*`, `JSONAllPathsWithTypes`, `json_type_escape_dots_in_keys` | `json_extract_string(properties, '$."a"."b"')`, `json_extract(…)::T`, `json_keys`, `json_structure` over a sample for typed properties | `properties['a']['b']`, `cast(… AS T)`, `json_extract_string` on text columns, `variant_type()` for typed properties **[verify]** | dotted keys are quoted path segments in every dialect, so `%2E` escaping stays a Ket-side rule |
| `toDayOfWeek(ts, 0, tz)`, `toHour(ts, tz)`, `toDayOfMonth(ts, tz)`, `toDate(ts, tz)`, `GROUPING SETS` + `grouping()` (time heatmap, 15 §3.7) | `isodow(timezone(tz, ts))`, `hour(…)`, `day(…)`, `CAST(timezone(tz, ts) AS DATE)`, `GROUPING SETS` + `GROUPING()` | `(dayofweek(convert_tz(ts, 'UTC', tz)) + 5) % 7 + 1`, `hour(…)`, `dayofmonth(…)`, `date(…)`, `GROUPING SETS` + `GROUPING_ID()` | Doris `dayofweek` starts on Sunday, so the dialect rotates it to ISO; goldens per dialect |
| `cityHash64`, `sipHash64` | `hash()` | `murmur_hash3_64` | values differ; used for sampling and sort keys only |
| `match`, `extract`, `replaceRegexpAll` (RE2) | `regexp_matches`, `regexp_extract`, `regexp_replace(…, 'g')` (RE2) | `regexp`, `regexp_extract`, `regexp_replace` | Doris regex engine differences are covered by golden tests on Ket's own patterns; user regexes keep the 256-byte cap |
| `multiIf`, `if`, `ifNull`, `toUInt64`, `UUIDv7ToDateTime` | `CASE`, `coalesce`, casts, `Dialect.uuid_v7_time/1` (`make_timestamp_ms` from the first 48 bits) | `CASE`, `ifnull`, casts, `from_millisecond(conv(substr(replace(id, '-', ''), 1, 12), 16, 10))` | none |
| `EXPLAIN ESTIMATE` (SQL editor `estimate/2`) | `EXPLAIN (FORMAT JSON)` cardinality estimates | `EXPLAIN` row estimates | estimates differ in quality; the response says which backend estimated |
| `FORMAT JSONCompact` / `RowBinaryWithNamesAndTypes` results | duckdbex rows + column types | MyXQL rows + column types | the editor's `columns[].type` uses backend type names |
| `system.functions/columns/databases/tables/parts/mutations/processes/query_log` | `duckdb_functions()`, `duckdb_columns()`, `duckdb_tables()`; no mutations (synchronous); a Ket-side running-query registry | `information_schema.*`, `SHOW PROCESSLIST`, `SHOW ALTER`, audit log table | the few Ket call sites become backend callbacks (`ping`, `cancel`, `estimate`, migrator bookkeeping) |
| `KILL QUERY WHERE query_id = …` | `Duckdbex.interrupt/1` on the statement's connection **[verify the API in 0.7.1]**, from a timer process | `KILL QUERY '<query_id>'` with `SET session_context = 'trace_id:<id>'` | none |

### 4.4 Writes, settings and limits

| ClickHouse | DuckDB | Doris | Gap and closure |
|---|---|---|---|
| `insert_deduplication_token` + `non_replicated_deduplication_window` | table `ket_insert_tokens (token PRIMARY KEY, at)`: the batch and its token commit in one transaction; a replayed token is a no-op; Janitor drops tokens older than 7 days | Stream Load `label` = token (a reused label is rejected as already loaded, which the writer treats as success) **[verify label retention vs. the 20 GiB WAL replay horizon]** | none |
| RowBinary over HTTP (`Ch.RowBinary`) | Appender into a `TEMP` staging table (duckdbex appender), then `INSERT INTO t SELECT … FROM staging` | JSON lines (`format: json`, `read_json_by_line: true`, `strict_mode: true`, explicit `columns`) to `/api/<db>/<table>/_stream_load` on the FE, following the 307 to a BE | Elixir JSON encoding of 100k rows costs CPU; `ket_native` may add a JSON-lines encoder under R-17 if a budget misses |
| `async_insert=1, wait_for_async_insert=1` (identity store) | direct transactional insert | `group_commit = sync_mode` | none |
| `input_format_binary_read_json_as_string`, `type_json_skip_duplicated_paths` | the writer passes JSON text; duplicate keys are removed by `Ket.Ingest` before encoding (first wins, as in the NIF) | same | none |
| Lightweight `DELETE` (`lightweight_deletes_sync`) | `DELETE` (synchronous, transactional) | `DELETE FROM t WHERE …` on Unique/Duplicate; Aggregate tables use select-keys-then-delete-by-key (§7.4) | none |
| `ALTER TABLE … UPDATE` (`mutations_sync`), squash per partition, unmerge, DSR pseudonymize | `UPDATE` per month chunk in its own transaction | `UPDATE` on Unique tables (events, consent_records and every pseudonymized table are Unique in Doris for this reason) | none |
| `APPLY DELETED MASK IN PARTITION` (physical purge, 06 §5.6) | `Ket.Analytics.DuckDB.Compact`: tables with deleted rows are rewritten (`CREATE TABLE t__new AS SELECT …`, swap, `CHECKPOINT`) in the purge window | full compaction of the affected tablets **[verify the admin statement or BE HTTP API on the pinned release]** | DuckDB rewrite is O(table); acceptable at DuckDB scale, documented |
| `INSERT INTO FUNCTION s3/azureBlobStorage/url/file` (exports, rows never pass through Ket) | `COPY (…) TO '<tmp>' (FORMAT parquet\|csv\|json)` in the Ket data volume, then `Ket.Storage`/Finch upload; no `httpfs` (no runtime extension download) | `SELECT … INTO OUTFILE "s3://…"` for S3 sinks; other sinks page through Ket (`stream/2`) | non-S3 Doris exports pass through Ket at lower throughput; documented |
| Pool settings `readonly=2`, `max_execution_time`, `max_memory_usage`, `max_rows_to_read`, `max_result_rows` + `result_overflow_mode=throw`, external group-by/sort, `max_threads=0`, `use_query_cache=0`, `log_comment`, `query_id` | read connections refuse non-`SELECT` (statement type from `json_serialize_sql`); timeout via interrupt; one `memory_limit` (`KET_DUCKDB_MEMORY_LIMIT`) and `threads` (`KET_DUCKDB_THREADS`) per database, `temp_directory` in the data volume for spilling; result rows capped by the outer `LIMIT`; `max_rows_to_read` has no equivalent and is covered by `max_range_days` + the timeout; `log_comment` goes to Ket telemetry only | read user with `SELECT_PRIV` only; session vars `query_timeout`, `exec_mem_limit`, `enable_spill`, `sql_select_limit`; workload group `ket_interactive` / `ket_batch` per pool | the DuckDB rows-to-read gap is accepted (single small node) |
| Per-env SQL users, `CONST` setting, DEFINER views, row policies, profiles `ket_sql` / `ket_sql_export` (02 §10.7.4) | **gap: no users.** Closed in Ket: `editor_check/2` parses with `json_serialize_sql` and accepts only `SELECT` trees whose every base-table reference is a view in schema `ket_sql_<hex>` of the caller's env (views filter `env_id` literally), with no table functions, `ATTACH`, `COPY`, `PRAGMA`, `SET`, `INSTALL`, `LOAD`; the editor connection runs with `enable_external_access = false`, `lock_configuration = true` | per-env user `ket_sql_<hex>` with `SELECT_PRIV` on database `ket_sql_<hex>` only, views over the base tables, `CREATE ROW POLICY … USING (env_id = '<env>')` on the base tables for that user **[verify view privilege semantics]**; export user via a second workload group | DuckDB isolation is a Ket-side check, not a database boundary; acceptable under R-1 (members are trusted, the check prevents mistakes across envs) and tested with the existing row-policy bypass cases |

## 5. Configuration (registered in 01 §10.4)

| Var | Default | Meaning |
|---|---|---|
| `KET_ANALYTICS_DB` | `clickhouse` | `clickhouse`, `duckdb` or `doris` |
| `KET_DATA_DIR` | `/var/lib/ket` | base of the default paths (`app.db`, `wal/`, `objects/`, `geoip/`, `symcache/`, `analytics.duckdb`); a single-file binary defaults it to `$XDG_DATA_HOME/ket` (Linux) or `~/Library/Application Support/Ket` (macOS) |
| `KET_SECRETS_DIR` | — | a directory of one file per secret var (`<dir>/KET_SECRET_KEY_BASE`, …): a file supplies its var when the env var is unset; the setup CLI mounts its secrets volume there |
| `KET_DUCKDB_PATH` | `<KET_DATA_DIR>/analytics.duckdb` | DuckDB database file (must be on the durable volume) |
| `KET_DUCKDB_MEMORY_LIMIT` / `KET_DUCKDB_THREADS` | 50 % of the cgroup memory limit (or of RAM) / schedulers online | DuckDB `memory_limit`, `threads` |
| `KET_DUCKDB_BACKUPS` | `2` | daily backup copies of the DuckDB file kept in `backups/` next to it, 0 = none (added in #193) |
| `KET_DORIS_URL` / `KET_DORIS_READ_URL` | — | `mysql://user:pass@fe-host:9030/ket` (queries, DDL); optional second FE for reads |
| `KET_DORIS_HTTP_URL` | `http://<KET_DORIS_URL host>:8030` | FE HTTP endpoint for Stream Load (redirects to BEs; the BE addresses must be reachable from Ket) |
| `KET_DORIS_USER` / `KET_DORIS_PASSWORD` | — | replace the userinfo of `KET_DORIS_URL`, like `KET_CH_USER` / `KET_CH_PASSWORD` |
| `KET_DORIS_REPLICATION` | `1` | `replication_num` of every Ket table (3 for a production Doris cluster) |
| `KET_DORIS_UDF_URL` | `<KET_PUBLIC_URL>/_ket/doris/ket-udf.jar` | where Doris BEs fetch the `ket_funnel` UDAF jar (Ket serves the bundled jar there, checksum in the DDL); set to a file or mirror URL when BEs cannot reach Ket |

Boot preflight (`Ket.Config.preflight/2`): `duckdb` with `KET_CH_CLUSTER`, a `KET_CLUSTER_STRATEGY` other than `none`, or `KET_ROLES` other than `all` is refused (one node owns the file); `KET_DUCKDB_PATH` must be an absolute writable path on a non-tmpfs mount; `doris` needs `KET_DORIS_URL`; `KET_CH_URL` set with another backend logs a warning (it is ignored). `deploy/compose/.env.example` lists the new vars (its completeness test already exists).

## 6. Migrations and schema per backend

### 6.1 Files

- `priv/ch/migrations/NNNN_name.sql` stays the source of truth for headers (`ket:sql_exposed`, `ket:dsr`) and versions.
- `priv/duckdb/migrations/NNNN_name.sql` and `priv/doris/migrations/NNNN_name.sql` carry the same versions and names. A version with nothing to do on a backend (e.g. `0175_ttl_saturate` on DuckDB, where TTLs live in the schema spec) is a file holding `-- ket:noop <reason>`. Template vars: `{database}` on both, `{replication}` and `{udf_url}` / `{udf_md5}` on Doris.
- Test `analytics_migrations_parity_test.exs`: every CH version exists for both backends; every `CREATE TABLE` exists in all three with the same column names in the same order (types per §4.2) and the same headers; every rollup spec in `Ket.Analytics.Rollups` matches the CH MV text it replaces.
- `Ket.Analytics.Schema` (generated at compile time from the CH migrations plus a small per-table override map) supplies the column lists, logical types, keys, TTL expressions and rollups the writers, Janitor, DSR and `ket migrate` use, so none of them hard-codes a table again.

### 6.2 Migrator per backend

- DuckDB: one transaction per version (DuckDB DDL is transactional), bookkeeping `schema_migrations`; runs inside the owning node at boot before the pools start (same place as today).
- Doris: statements one by one (DDL is not transactional), each idempotent (`IF NOT EXISTS`, `ADD COLUMN IF NOT EXISTS` where supported, else guarded by an `information_schema.columns` check the migrator does), bookkeeping `schema_migrations` (Unique Key). After the last version: `CREATE GLOBAL FUNCTION ket_funnel … PROPERTIES ("file" = "{udf_url}", "md5" = "{udf_md5}", "type" = "JAVA_UDF", …)` if missing or if the md5 changed.
- `Ket.Boot` lock and order are unchanged; `Ket.Analytics.migrate/1` dispatches.

## 7. Backend designs

### 7.1 ClickHouse

Unchanged: today's pools, RowBinary writer, MVs, dictionary, UDF, per-env users. Only call sites move (§3.5). ClickHouse stays the default and the reference for result parity.

### 7.2 DuckDB

- **Process model.** One database handle per node, opened by `Ket.Analytics.DuckDB.Owner` (supervised; the file lock makes a second node fail fast). One writer connection (serialized through a GenServer; DuckDB allows one writer transaction at a time anyway) and a pool of 4 read connections plus 1 editor connection. duckdbex runs queries on dirty CPU/IO schedulers, so long scans do not block the BEAM.
- **Batch write** (`insert/3` from the batcher): `BEGIN`; if the token exists in `ket_insert_tokens` → `ROLLBACK`, return `:ok`; append rows into `TEMP stage_<table>`; `INSERT INTO <table> SELECT … FROM stage`; for each rollup whose source is `<table>`: its spec's `INSERT … SELECT … GROUP BY … ON CONFLICT DO UPDATE`; insert the token; `COMMIT`. A row that fails a cast fails the transaction, and the batcher's existing bisection isolates it.
- **Exploded rollups.** For a rollup with `uniq` columns the DuckDB table adds the uniq argument(s) to its key: `event_hourly (env_id, event, hour, user_id) count …`; reads use `sum(count)` and `count(DISTINCT user_id)`. Two uniq columns over different values (`web_hourly` visitors + sessions) put both in the key. Row count = distinct (key, value) tuples per hour, far below raw events. Seed columns for migrated history: §10.4.
- **Identity.** `user_overrides_map` upserted with the override rows; squash and unmerge update events in month chunks; `ket_canon` is a macro.
- **TTL and purge.** `Ket.Analytics.Janitor` hourly; `Compact` in the physical-purge window; `CHECKPOINT` after large deletes.
- **Backups.** `Backup` job: `CHECKPOINT`, file copy under the writer lock to the backups target; restore = stop, replace file, start.
- **Extensions.** Only statically linked ones (`json`, `icu`, `parquet`); `autoinstall_known_extensions = false`, `autoload_known_extensions = false`, so a query never downloads code.
- **Single container.** `KET_ANALYTICS_DB=duckdb` + `KET_APP_DB_URL=file:…` + local object storage = one container, one volume. This is the default of the setup CLI's "try it" answers and of the binary's first-run hint.

### 7.3 DuckDB rollup reads

`Dialect.DuckDB.merge(:uniq, col)` is `count(DISTINCT <col>) + coalesce(sum(<col>__seed), 0)`; `merge(:arg_max, c)` is `arg_max(c, c__k)`; `merge(:sum, c)` is `sum(c)`. Rollup reads that CH answers with `-Merge` over many rows therefore stay one aggregate per column.

**As built (track I, #193).**

- *Driver.* `duckdbex` 0.7.1 downloads its precompiled NIF (`cc_precompiler`, DuckDB v2.0.1, `json`/`icu`/`parquet` linked); no C++ build. [verify] results: the 3-argument `list_reduce` works, but 2.0.1 rejects the `x -> e` lambda arrow, so `Dialect.DuckDB` rewrites the compilers' lambdas to `lambda x: e`; two rows with one key in one `INSERT … ON CONFLICT` do not fail (the first wins), the writer still reduces a batch to one row per key; there is no interrupt API, so a read runs under a Ket-side timeout (the statement finishes in the background), `cancel/2` is a no-op and `async_query` is false; `search_path` cannot be set globally, so every connection sets it (and `TimeZone = 'UTC'`).
- *Process model.* `Ket.Analytics.DuckDB.Owner` holds the handle and the one writer connection (writes are calls into it); reads open a connection per statement on the shared handle instead of a fixed pool of 4 + 1 (no pool to size, same parallelism). The owner refuses to start on a node connected to others; `Ket.Config` refuses `duckdb` with `KET_CH_CLUSTER` or `KET_ROLES` other than all, preflight checks `KET_DUCKDB_PATH` (absolute, writable, not tmpfs) and warns about set `KET_CH_URL` / `KET_CH_CANON_FN`.
- *Migrations.* No DuckDB database predates #193, so `priv/duckdb/migrations` creates every table at its final ClickHouse columns in the version that created it; versions that only add columns, change TTLs or settings, or (re)create MVs are `-- ket:noop <reason>`. A later ClickHouse migration needs its own DuckDB file (`ALTER TABLE … ADD COLUMN`, appended last: the parity test compares column order, so give the CH side no `AFTER` or relax that check then). `Ket.Analytics.DuckDB.Layout` maps each Schema table to its stored form (`:append` / `:replace` / `:versioned` / `:merge`, key, types, merge kinds) and is what the writer, Janitor and DDL agree on. Enums are DuckDB `ENUM`s ordered by their ClickHouse values (not VARCHAR: same names on read, order-preserving comparisons, bad values rejected); a writer may send the value or the name. Non-Nullable columns default to ClickHouse's zero values.
- *Merge tables.* `argMax`/`argMin` states are `c` + `c__k` (`±infinity` when an `-If` matched nothing), `uniq` states are exploded into the key with a `c__seed` column (11 §7.3); a `uniqIf` that does not match stores the max UUID (`Layout.sentinel/0`, never a v4/v7 id), which `merge(:uniq, c)` filters. `Ket.Analytics.Rollups` holds the 10 MVs as aggregate specs with DuckDB expressions (Doris adds its own in #196); `analytics_rollups_test.exs` checks every target column against ClickHouse's MVs on the same rows, instead of generating CH DDL from the specs.
- *Identity.* `user_overrides_map` is a view over `user_id_overrides` (which keeps one row per key) rather than a second table the writers maintain: same content, no drift; `ket_canon(u)` is a schema macro.
- *Janitor, tokens, backups.* `ket_insert_tokens (token, inserted_at)`. `Ket.Analytics.Janitor` (hourly, `ch_maint`) renders each Schema TTL to DuckDB (`Layout.ttl_expired/1`, the optional `Dialect.ttl_expired/1`), deletes, drops tokens older than 7 days and checkpoints. Deletes run in slices of 100k rows (`:chunk`), one writer call each, so ingest interleaves (row slices instead of day slices: no TTL column needed); a checkpoint an open read transaction refuses is skipped by the purge (reclaimed at the next) and retried by the backup, then forced. Reads return `:timeout` on time while the statement finishes on its dirty scheduler; the observe writers send content tokens (`Ket.Analytics.content_token/2`), so a retry after a timeout that committed is dropped. `Ket.Analytics.Jobs.Backup` (daily) copies the checkpointed file into `backups/` next to it, keeping `KET_DUCKDB_BACKUPS` (added, default 2, 0 = off) copies. The behaviour gained `describe/2` (the ingest boot check `Ket.Ingest.Rows.verify/2` is backend-neutral now) and `backup/1` (`{:ok, :none}` on ClickHouse).
- *Left to later issues.* The SQL editor (`editor_*` answer `unsupported_feature`), `window_funnel/3` and `fill/3`, typed result values (UUIDs read back as text) and the remaining insight constructs are #194, which also moves the inline ClickHouse SQL of `Ket.Cohorts` onto `insert_select/3`; `purge_physical/2` is a `CHECKPOINT` until #195's rewrite; `KET_DATA_DIR` (the path default is `/var/lib/ket/analytics.duckdb` until then) is #199.

**As built (track I, #194): the DuckDB query dialect.**

- *A ClickHouse shim instead of ~470 dialect call sites.* §3.4 (b) stands for the constructs whose meaning differs, but the compilers (and the inline SQL of the stores, the observe readers, revenue, experiments, KetQL output) keep writing ClickHouse function names and DuckDB reads that text through a shim with two halves: `priv/duckdb/compat.sql`, schema macros named like the ClickHouse functions (`toStartOfDay`, `argMaxIf`, `countIf`, `arrayMap`, `groupBitmapStateIf`, `formatDateTime`, `JSONExtractString`, …; re-applied after every migrate with `CREATE OR REPLACE`, not a migration version), and `Ket.Analytics.DuckDB.Compat`, syntax rewrites of Ket's own statements: parametric aggregates (`quantile(0.5)(x)`, `windowFunnel(w)(…)`, `groupUniqArray(n)(x)`, quantile State/Merge pairs), JSON sub-columns, tuple indexes (`t.1`, `f(…).2`), `ARRAY JOIN`, `LIMIT n BY`, `multiIf` of any length, lambdas over several arrays (`arrayMap((a, b) -> …, A, B)` over the indexes), `FINAL`, the `-Merge` state reads of the merge tables (as `Dialect.DuckDB.merge/2`), backtick names, and scalar `WITH x AS name` (evaluated first, inlined as literals). Literals and comments are masked, so their text never changes; a raw `duckdb` editor query skips the shim. ClickHouse SQL stays byte-identical except one ordering (below), and Doris (#197) picks its own path.
- *New dialect constructs* where the text alone cannot say it: `fill/6` (`WITH FILL` as a union with a grid of buckets in the local calendar; keys may carry defaults, so an empty result still gets every bucket under one default key like ClickHouse), `shift_local/4` and `local_date/1` (ClickHouse arithmetic follows a DateTime's own zone; a DuckDB TIMESTAMP is a zoneless UTC instant), `add_days/2` (date-typed), `histogram/1` (`sumMap([x], [1])`), `tz_offset/2`, `funnel_states/1` and `inline_alias/2` (the funnel fold: DuckDB has no alias inside an expression, `list_reduce` takes typed initial states), plus `window_funnel/3` (a fold over the group's matching events).
- *Zones.* The backend sets the DuckDB variable `ket_tz` from the statement's `tz` parameter; the shim's calendar macros (`addDays`, `subtractMonths`, …) step the local wall clock of that zone, which is the zone every compiler converts to before such arithmetic. Macros bind their argument once through a one-element lambda: a macro repeating its argument grows exponentially when calls nest (found as 30 s binds).
- *Reads.* A read connection runs SELECTs only (the statement types from `json_serialize_sql`; EXPLAIN/DESCRIBE of a SELECT pass); `max_execution_time` is the Ket-side timeout; `max_result_rows` with the default `throw` mode is enforced on the result; `max_memory_usage`, `max_rows_to_read` and `log_comment` have no per-query DuckDB equivalent (the §4.4 gap; their tests are ClickHouse-only). Results are typed back like ClickHouse's (UUID columns as 16 bytes, from `DESCRIBE`).
- *SQL editor.* `Ket.Analytics.DuckDB.Editor`: per env a schema `ket_sql_<hex>` of the ClickHouse views' names and columns (`priv/duckdb/sql_views/env.sql`, `env_id` literal in each, `GROUP BY ALL` because DuckDB binds a GROUP BY name to a source column first), and every editor statement checked on DuckDB's parse tree before it runs: one SELECT; table references only the env's views (bare or qualified) or CTEs, never another schema, catalog or a file name; table functions only `range`, `generate_series`, `unnest`; no function reading tables, files, settings or the process (`ket_canon`, `query`, `json_execute_serialized_sql`, `read_*`, `duckdb_*`, `getenv`, `current_setting`, …). The scalar-WITH select is checked too. The statement runs with search path `ket_sql_<hex>,ket` (the shim for KetQL); results come back as ClickHouse's JSONCompact body with DuckDB type names; `EXPLAIN ESTIMATE` is DuckDB's cardinality estimate. Ket's own editor statements (`sql.schema`'s catalog read) pass `trusted: true`. `enable_external_access = false` is not set: it is database-global and would stop Ket's own `COPY` exports (#195); the check refuses every file-reading function and replacement scan instead. Isolation is Ket's check, acceptable under R-1 (§4.4); `test/ket/insights/sql_duckdb_test.exs` holds the bypass cases the ClickHouse pentest has that DuckDB can express (base tables bare, quoted, in subqueries, CTEs, lateral joins and IN, catalog-qualified, the other env's schema, information_schema, catalog and file table functions, `query()`, `ket_canon`, serialized-SQL execution, settings, DESCRIBE, two statements, ATTACH/COPY/PRAGMA/SET/INSTALL/DDL/DML), each refused in both dialects with no env B marker in the error; the ClickHouse pentest stays ClickHouse-only (users, row policies, profiles).
- *KetQL and raw SQL.* `dialect:` accepts `ketql` and the active backend's name; another backend's raw dialect is `invalid_input` naming the active one (`dialect must be ketql or duckdb`). KetQL output is ClickHouse SQL, which DuckDB runs through the shim. The Op schemas list `duckdb`; saved SQL insights accept it. `needs_rewrite` after a migrate is #200.
- *Cohorts* write members with `insert_select/3` (`:columns`, which the ClickHouse backend now honours); static id lists are a request-body `input()` where the new capability `body_input` says so (ClickHouse), else one array parameter.
- *Two ClickHouse changes.* The funnel breakdown rank orders by `countIf(level >= 1)` instead of the alias `c1` defined after it in the same select (DuckDB binds an alias only after its definition); the funnel fold is printed by `Dialect.fold/3` and `funnel_states/1` with the same text. Funnel correlation ranks features by `greatest(odds, 1 / odds)` instead of `abs(log(odds))` (the same order): ClickHouse's `log` is a fast approximation, so a ratio and its reciprocal (7.5 and 2/15) ranked apart on ClickHouse and tied on DuckDB; a division is exact on both, so they tie and fall back to the feature keys. The ClickHouse goldens were re-recorded; those are the only diffs.
- *Parameters* are inlined as literals right before a DuckDB statement runs (`Compat.literal/1`, inside the CAST the placeholder already is): DuckDB does not bind a parameter inside a `list_reduce` lambda, which the funnel fold is. A subquery's scalar `WITH` (a compiled insight inside a cohort's INSERT) is hoisted to the statement's own, so its names must be unique in the statement (they are: `now_ts`, `from_ts`, …).
- *Binary strings.* ClickHouse `String` columns that hold compressed bytes (`ai_bodies.request`/`response`, `crash_occurrences.payload`) are BLOB in the DuckDB schema (a VARCHAR rejects non-UTF-8): `Layout` lists them, the writer stages their bytes as hex and unhexes them in the cast; the readers already select `hex(…)` on both backends.
- *Behavior spaces and policies* (05 §8.6) run on DuckDB too: `Ket.Behavior.Compute.query/4` sends its and `Ket.Policies`' `INSERT INTO t (cols) …` / `DELETE FROM t WHERE …` through `insert_select/3` / `delete/3` (DuckDB's read connections run SELECTs only and its writer keeps the layout), the vector count of a run is read back by version (the backend-neutral form of ClickHouse's written-rows summary), and the fit sample packs decoded rows when a backend has no raw RowBinary. Shim additions: `sumMap` (sorted keys, zero sums left out like ClickHouse), `murmurHash3_32` (bit-exact x86_32, so feature-hash buckets match), `log1p`, `stddevPopStableForEach` (two passes), `L2Norm`, `L2SquaredDistance`, two-argument `cityHash64`; `Compat` rewrites `map(k1, v1, …)` to `map([k…], [v…])` and drops `CAST(x, 'Tuple(…)')` (no DuckDB name without field names). Three DuckDB semantics the ClickHouse SQL relied on are written out where they mattered: an outer join's missing side is NULL, not the type default (`coalesce(p.ph, 0)`, `vec || []`); `greatest`/`least` skip NULLs, so an out-of-range element (`m.2[0]`, NULL on DuckDB, 0 on ClickHouse) is `coalesce(…, 0)`; a bare name binds to a source column before a same-named alias. `avg` of a boolean is `avg(toFloat64(…))` and the cluster argmin no longer aliases inside the expression.
- *Known gaps, left to the issues that own the code.* Property discovery and the editor's typed properties read JSON paths two levels / one level deep (`distinctJSONPathsAndTypes`, `JSONAllPathsWithTypes` macros). The store modules' tests that drive ClickHouse below `Ket.Analytics` (`dsr_test`, `retention_ch_test`, `squash_test`, `squash_job_test`, `unmerge_test`, `pipelines_test`, `pipelines_extra_test`) run on ClickHouse only (`backends: [:clickhouse]`); DuckDB's stores are #195's, with their own tests. The other shared-suite files that still called `Ch.query!`/`Ch.start_link` on the fixture (users read, links, identity, consent records, feedback, crash attachments, replay, canary, bridge, warnings, AI accounting/semantic/realtime) use `Ket.QueryFixture.exec!/4` / `db_conn/1` and run on both. Open on DuckDB at the end of #194: `identity_test` "replay does not undo an unmerge" returns early on DuckDB (`Ket.Users.Unmerge` writes through a read connection; #195 rewrites unmerge and drops the guard), and three `ai_semantic_test` cases (a stored row of the same prompt is not found by the next search; the store reports `:ok`; root cause not found, left to #195). Fixed in review: `Ket.Policies.Assign` reads `vec` as Float64 on both engines (DuckDB kept FLOAT arithmetic against decimal literals, so a user at the 10 % hysteresis margin switched there only), and the one-argument `JSONExtractString` macro returns '' for non-JSON text instead of failing the scan.
- *Tests.* The shared suite runs every insight file, cohorts, experiments, revenue, groups and the observe readers on DuckDB with result parity against ClickHouse; fixture SQL written for ClickHouse runs on both through `Ket.QueryFixture.exec!/4` (an `INSERT … SELECT|VALUES` goes through `insert_select/3`, so the writer applies the layout and rollups like ClickHouse's MVs) and `F.str/2` literals. A test that measures a ClickHouse-only limit keeps its ClickHouse half and says why. Sampled results differ per backend by design (another hash), so the sampling tests compare SQL, not rows.
**As built (track I, #195).** The stores run on DuckDB through `Ket.Analytics` and the dialect; ClickHouse keeps its statements (the dialect callbacks return the text it had).

- *Dialect.* Optional store callbacks (`str`, `now64`, `from_unix_s`, `to_datetime`, `to_unix_ms`, `time_ms`, `add_days`, `lower`, `to_float`, `position`, `in_list`, `lookup`, `list_concat`, `json_array_field`, `json_row`, `star_except`, `tuple_gt`) and `merge(:arg_max_if, _)`; Doris implements them with #198. `in_list` is `list_contains` on DuckDB (a bound list cannot follow `IN`); `tuple_gt` expands a keyset seek column by column (a DuckDB row value is a STRUCT); `json_array_field` answers `[]` for text that is no JSON, as `JSONExtract*` does. `Ket.Analytics.insert_select/3` takes `columns:` on both backends.
- *DSR.* `Ket.Compliance.DSR.CH` deletes through `Ket.Analytics.delete/3` and pseudonymizes through `update/4`; access exports read columns from `describe/2` and order by the Schema key columns, leaving DuckDB's `<col>__k` merge keys out. The crash store's object keys are `:crash_keys` (rendered per dialect).
- *Physical purge (`:rewrite`).* A DSR delete or pseudonymization (`mark: true` on `delete/3` / `update/4`, from `DSR.CH`) marks its table in `ket_purge_pending` (new DuckDB-only table in `0001_overrides.sql`) before the write, so a committed erase is never left unmarked; TTL and retention deletes do not mark. `DSR.physical_purge/1` calls `purge_physical(table)` per DSR table on backends without `:mask`; while any mark is pending, `Ket.Analytics.DuckDB.Compact` rebuilds the whole database into a fresh file (`Owner.rebuild/3`: `FORCE CHECKPOINT`, `ATTACH` a temp file, `COPY FROM DATABASE`, the marks cleared in the copy, `DETACH`, rename over the database file, reopen) and the other tables find nothing pending. Fixed in review: an in-place delete-and-reinsert plus `CHECKPOINT`/`VACUUM` frees the old blocks without zeroing them, so the erased values stayed readable in the file. The rebuild is O(database) on the writer (ingest waits) and only runs when a DSR erased something; copies in `backups/` keep erased data until they rotate out (`KET_DUCKDB_BACKUPS`). The hourly Janitor still only checkpoints (`purge_physical(:all)`).
- *Retention.* `Retention.Stores` and `ObjectRefs` delete through `Ket.Analytics.delete/3` with dialect SQL; on `rollups: :writer` backends a rollup row is already merged, so the per-user sweeps compare `last_seen` / `retention_days` columns instead of the ClickHouse `GROUP BY … HAVING` over partial states.
- *Squash and unmerge (`update: :sync`).* `Ket.Users.Jobs.Squash.Sync`: one `UPDATE events SET user_id = (SELECT to_user_id …)` per month that still holds merged-away ids (pending overrides; every live override in the current month), the unmerge restore, `user_properties` copied with `insert_select` (versioned upsert) and the old rows deleted, then the pending overrides get `squashed = 1, version = version + 1` in place (one row per key, the map is a view: no dictionary reload). `Unmerge` writes its tombstone with `insert_select` (it replaces the merge row on DuckDB) and restores with a bound `UPDATE`; backends with sync updates keep one override row per key, so `restore_since/2` reads the deleted rows directly.
- *Batch exports.* `Ket.Analytics.copies_exports?/0` (the optional `export/4` callback) switches `Ket.Pipelines.Export` to `Ket.Pipelines.Export.Local`: per-table SELECTs that canonicalize user ids before grouping (HAVING repeats the aggregates), `DESCRIBE` with inlined parameters typed back to ClickHouse names (filters, manifest and schema hash unchanged), `COPY (…) TO` a temp file on a read connection (`Ket.Analytics.DuckDB.Export`; Parquet/CSV/JSON lines with the destination's compression), then Ket uploads it: S3/GCS SigV4 `PUT` (`Sign.sigv4/4` gained `body:`), Azure Shared Key `PUT` (`Sign.azure/4` gained `body:` and `headers:`), `http` `POST`; a `file` destination is written in place under `config :ket, Ket.Pipelines, file_root:` (default `user_files/` beside the DuckDB file). The `export_destinations.test` probe uploads the same way and also removes a `file` probe. A `file` destination is written to a random `.part-*` name beside the target and renamed on success (a COPY that outlives its timeout never writes the file a retry writes). shortcut: an upload holds one file in memory (one window of one table); a file above `config :ket, Ket.Pipelines, max_upload_bytes:` (default 256 MB) fails the run with an error instead of exhausting the node. Retry tokens (`Ket.Analytics.content_token/2`) are nil on ClickHouse, whose writers never sent one.
- *Tests.* `test/ket/compliance/duckdb_stores_test.exs`: every batched DSR store exports and erases a seeded subject from every subject table (bystander kept, objects gone, consent pseudonymized), the purge clears the marks; retention policy, rollup sweep and object purges; squash/unmerge round trip; every table's export on DuckDB, a filtered file export, Parquet read back, S3/Azure/http uploads against a Bandit fake that recomputes both signatures.
- *Not on DuckDB yet.* `Ket.Users.Identity.Store` (identity reads with `IN {ids:Array(UUID)}`) and `Ket.Compliance.Records` (consent ledger listing) keep ClickHouse SQL; the full `DSR.create` → `DeleteBatcher` flow on DuckDB therefore waits for the identity port (#194 / #207 verification). Until then `DSR.create/3` answers `unsupported_feature` on any backend but ClickHouse, so no request is accepted that would stall.

### 7.4 Doris

- **Pools.** MyXQL pools `Write` (4), `Read` (16), `Batch` (4) against the FE (`KET_DORIS_URL`, `KET_DORIS_READ_URL`), each session initialized with the pool's session vars and workload group; Finch pool for Stream Load.
- **Batch write.** Stream Load the batch into `stage_<table>` (Duplicate Key, partitioned by day, `dynamic_partition.start = -2`) with `label = token` and an extra `_batch` column = token; then `BEGIN WITH LABEL 'r:<token>'`, `INSERT INTO <table> SELECT … FROM stage_<table> WHERE _batch = '<token>'`, one `INSERT INTO <rollup> SELECT … GROUP BY …` per rollup, `COMMIT`. A replay finds both labels used and returns `:ok`. Tables without rollups load straight into the target with the label (one round trip).
- **Small writes** (identity overrides, cohort swaps, AI observe, script logs): `INSERT INTO … VALUES` with `group_commit = sync_mode` (or `async_mode` for logs).
- **Delete paths.** Unique/Duplicate tables: `DELETE FROM t WHERE …`. Aggregate tables (`users`, `sessions`, …): `SELECT <key> FROM t WHERE <predicate>` in pages of 10k, then `DELETE FROM t WHERE env_id = … AND (<key>) IN (…)`; DSR and retention call one backend function, so the path is invisible to them.
- **Canon join.** Every compiler that counts by canonical user already funnels through `Ket.Query.Filter`/`Prop`; the Doris dialect returns a join that the compiler places once per `FROM` scope (the `canon` capability tells compilers to collect joins).
- **Editor.** `priv/doris/sql_views/{shared,env}.sql` like the CH templates: per-env database of views, user, row policies, workload group; password = HMAC as today.
- **Stream Load errors.** The response JSON (`Status`, `Message`, `ErrorURL`, `NumberFilteredRows`) maps to `{:error, …}`; `Label Already Exists` with a finished status is success; filtered rows under `strict_mode` fail the batch so bisection finds the bad row.

### 7.5 Doris explicit transaction fallback

If `BEGIN WITH LABEL` + multi-table `INSERT … SELECT` is not available on the pinned Doris release ([verify] at #196 start), the fallback is: rollups become Doris **async materialized views** over the target table with partition-incremental refresh every minute (`REFRESH AUTO ON SCHEDULE EVERY 1 MINUTE`), and rollup reads add the not-yet-refreshed tail from the base table (`WHERE ts > last_refresh`). The rollup reads stay behind `Dialect.merge/2`, so the choice is internal to the Doris backend. The issue records which path shipped.

**As built (track I, #196).**

- *§7.5 choice: the labeled transaction.* Doris 2.1+ explicit transactions take `INSERT INTO … SELECT` into several tables of one database under `BEGIN WITH LABEL`, which is all the batch write needs (it reads only the already committed staging rows), so the async-MV fallback is not built. Rollup sources are `events`, `ai_requests`, `release_sessions` and `user_id_overrides` (whose "rollup" is `user_overrides_map`, the dictionary stand-in); their batches go `stage_<table>` (Stream Load, label `ket_s_<h>`, constant column `_batch = <h>`, day partitions kept 2 days) → `BEGIN WITH LABEL ket_r_<h>` → copy + one statement per rollup (`Ket.Analytics.Doris.Rollups`) → `COMMIT`; `<h>` is 40 hex of sha256(token), since Ket tokens hold `@`/`.` and labels take `[A-Za-z0-9_]`. A used label at `BEGIN` or `COMMIT` is a replay and returns `:ok`. Other tables are one Stream Load labeled `ket_<h>`; unlabeled writes use `group_commit: sync_mode` (staged tables get a random token instead).
- *Stream Load client* (`Ket.Analytics.Doris.StreamLoad`, Finch): JSON lines with positional keys `c0…` mapped by `jsonpaths` + `columns` (backquoted names), `strict_mode`, `max_filter_ratio = 0`; the FE's 307 is followed with the same credentials (≤ 3 hops). The FE gets a bodyless probe with `Expect: 100-continue` (the FE requires the header and redirects without reading a body); only the BE receives the body. Every load carries `timezone: UTC` and every pool session `SET time_zone = '+00:00'`. A staging load must be visible before its transaction reads it: `Publish Timeout` or a `COMMITTED` existing job is retryable there (success for direct loads). A used transaction label is a replay only when `SHOW TRANSACTION WHERE LABEL` says `VISIBLE`/`COMMITTED` (a `PREPARE` label is retryable). The migrator waits for each `ADD COLUMN` schema-change job and a failed `ket_funnel` registration only logs a warning (review fixes, track I). Filtered rows / data-quality messages → `:rejected` (bisected by the batcher; the `ErrorURL`, which serves row data, is never echoed); a running label, 5xx and transport errors → retryable.
- *DDL.* `priv/doris/migrations` has all 30 versions; a table's first version creates it at its final shape and the ALTER-only versions up to 0175 are `ket:noop` with a reason (no Doris install predates them); from 0176 on a version mirrors ClickHouse and `ALTER TABLE … ADD COLUMN` is skipped when `information_schema.columns` has the column. Doris needs the key columns first, so `ai_spend_daily/15m` (`app`), `ai_satisfaction_estimates` (`message_id`), `release_sessions` (`seq`) and `user_behavior_vectors` (`user_id`) move key columns forward; writers name their columns, and the batcher's column check (`Ket.Analytics.verify_columns/4`, new callback, ClickHouse keeps its ordered type check) compares the column set on Doris. Fixed TTLs of server-clocked Duplicate tables (`ingest_warnings` 30, `script_invocations` 30, `script_logs` 7, `ai_eval_results` 90, `policy_assignments` 180 days) are dynamic day partitions; every other TTL is the Janitor's. Distribution is `HASH(<most distinct key column>) BUCKETS AUTO`, never `env_id` alone (one env would land in one tablet). `FixedString` columns hold lowercase hex.
- *Queries.* Parameters are always inlined (`Dialect.Doris.render/2`, fuzz-tested), so no prepared-statement setting is needed; `max_execution_time` / `max_memory_usage` become a `SET_VAR` hint; `query_id` → `SET session_context = 'trace_id:<id>'`, cancel = `KILL QUERY '<id>'` (prefix: the ids this node registered); `stream/3` reads the result and chunks it (JSONEachRow, CSV) until #198's paged sinks; `estimate/2` is `EXPLAIN`.
- *Left to later issues:* the query dialect beyond fragments, the UDAF jar and the editor (#197; `editor_ensure` answers `unavailable`), key-paged deletes on Aggregate tables, exports and the canon join rewrite (#198). `purge_physical` is a no-op: Doris compacts deleted rows away itself **[verify]** a full-compaction trigger. **[verify on the pinned release]**: `AGG_STATE<max_by(…)>` column syntax and nullability, `hll_hash(NULL)` (the statements use `hll_empty()` instead), string → `VARIANT` parsing on Stream Load, `VARCHAR(65533)` key columns.

**As built (track I, #198).** The #195 store layer (DSR, retention, Janitor, squash/unmerge, exports) runs on Doris unchanged in shape; the Doris parts are behind the backend and the dialect. Tests: `test/ket/compliance/doris_stores_test.exs` against `Ket.Test.FakeMySQL`, every statement a golden in `test/support/golden/doris/stores/`.

- *Dialect.* The optional store callbacks (`str` → `cast(… AS STRING)`, `from_unix_s` → `from_second`, `to_unix_ms` → `milliseconds_diff(x, '1970-01-01 00:00:00')`, `add_days` → `days_add`, `position` → `locate`, `in_list` → `array_contains`, `lookup` → `array_position` + `element_at`, `json_array_field` → `json_extract` cast to `ARRAY<STRING>`, `json_row` → `json_object`, `star_except` → `* EXCEPT (…)`, `tuple_gt` expanded) plus `merge(:arg_max_if, _)` and `ttl_expired/1` (the DuckDB TTL rewriter with Doris functions, `Layout.ttl_sql/2` takes the call mapping).
- *Deletes* (`Ket.Analytics.Doris.Delete`, models read from `priv/doris/migrations` at compile time). Unique (merge-on-write) tables: one `DELETE` with any predicate. Duplicate and Aggregate tables: a predicate that is a conjunction of `col op literal` / `IN` / `IS NULL` (key columns only on Aggregate) is one `DELETE` (`array_contains([…], c)` becomes `c IN (…)`, `from_second(n)` a literal); anything else is key-paged: `SELECT DISTINCT <identity> … LIMIT 10000`, then one `DELETE … AND last IN (…)` per key prefix until a page is short. Added: Duplicate tables are paged too (Doris takes only conjunctions there), with the identity = key + the scalar columns the predicate names, so rows equal on it all match the predicate and no bystander goes. A Janitor delete carries `ttl: true` and is a no-op on the five dynamic-partition tables; the token step runs only on `insert_dedup: :token_table`.
- *Canonical map.* Writes to `user_id_overrides` outside a batch (unmerge's tombstone, the squash's mark, DSR deletes) re-derive `user_overrides_map` rows whose version moved and drop the rows whose override is gone, so the canon join never maps through an unmerged or erased id. `insert_select/3` takes `columns:` on Doris too; `update/4` takes `from:` on Doris and DuckDB.
- *Squash.* `Squash.Sync` is shared: months are `year(ts) * 100 + month(ts)` and the rewrite is `UPDATE events SET user_id = o.to_user_id FROM (<overrides>) AS o WHERE …` (Doris takes no correlated subquery in `SET`; DuckDB runs the same statement).
- *Exports.* `copies_exports?/0` is now "the database cannot write every destination kind", so Doris goes through `Ket.Pipelines.Export.Local`. Canon join rewrite: the source becomes `(SELECT t.<cols>, coalesce(m.to_user_id, t.user_id) AS user_id FROM src AS t LEFT JOIN user_overrides_map AS m …) AS c`. Doris cannot describe a query, so the columns come from a `LIMIT 0` read typed from the schema spec. Parquet to S3/GCS is `SELECT … INTO OUTFILE 's3://bucket/<dir>/<run>-0_' FORMAT AS PARQUET PROPERTIES (…)` (endpoint, region, path style from the destination URL); Doris names the file, so the manifest lists the names from the result row (`URL` + `FileNumber`) instead of `<run>-0.parquet`. Every other export pages through Ket (`LIMIT 50000 OFFSET n` ordered by the table's key among the selected columns) into CSV or JSON lines, gzip/zstd at the end, and Ket uploads it; Parquet to a non-S3 destination fails as a setting error. Derived tables get an alias on this path (` AS ket_s`; ClickHouse statements unchanged) and the stats read `count(*)`.
- *Describe, backup.* `describe/2` answers the schema's logical types for the `DESCRIBE` names (DSR exports leave aggregate states out); `backup/1` is `{:ok, :none}` (Doris backs up to its own repository).
- **[verify on the pinned release]**: `DELETE … WHERE EXISTS (…)` / `NOT EXISTS` on merge-on-write tables, `UPDATE … FROM (subquery)`, `* EXCEPT`, `INTERVAL (expr) DAY`, `json_extract` → `ARRAY<STRING>` cast, `json_object` over DATETIME values, AGG_STATE columns through a `LEFT JOIN` subquery, the OUTFILE result row's `URL` (prefix vs. full name) and `compress_type` for Parquet. Not moved yet: the other `#195 #198` baseline files (AI observe/satisfaction stores, feedback store, ingest warnings, policy assignments, identity store, consent records) keep ClickHouse SQL.

### 7.6 `ket_funnel` UDAF (Doris only)

- Source `native/doris-udf/` (Java 17, Maven-free `javac` + `jar` build script so the toolchain is one JDK, pinned in `mise.toml` under an opt-in `[tools]` profile per the SDK-toolchain rule). One class implementing Doris's Java UDAF contract (`create`, `add`, `merge`, `serialize`, `deserialize`, `getValue`, `destroy`).
- Input `(ts_ms BIGINT, step_mask BIGINT, window_ms BIGINT, mode TINYINT, excl_mask BIGINT)`, output `ARRAY<BIGINT>`: the furthest attempt's step timestamps, same layout the CH `arrayFold` returns, so the rest of the funnel SQL is shared.
- Tests: JUnit-free golden runner (`java -cp … KetFunnelGolden fixtures.json`) fed by the Elixir oracle's fixture file in CI; the jar's md5 is pinned in the Doris migration.
- The jar is not committed: the image build, the binaries workflow and CI build it into `priv/doris/udf/`; dev builds get it from `just doris-udf`. Without a JDK the Doris backend still compiles; funnels on Doris then fail with `capability_missing` in dev only.

**As built (track I, #197).**

- *Query dialect: a Ket-side rewrite, not fragments only.* §3.4 chose compilers that call the dialect for every construct; as on DuckDB (#194, schema macros), the compilers keep writing ClickHouse SQL and call the dialect only where the statement's shape differs (`fill/6`, now a callback taking the body, keys and defaults, the same signature #194 uses; `array_join/2`, `sample/2`, `final/1`, `merge/2`, the fold). `Ket.Analytics.Doris.Compat.rewrite/1` turns the rest into Doris SQL when a statement runs (`Dialect.rewrite/2`, an optional callback; ClickHouse has none, so its SQL and goldens are byte-identical): ~150 ClickHouse functions (conversions, time, `-If`/`-State`/`-Merge` aggregates through Doris `_state`/`_merge` combinators, parametric aggregates, arrays and lambdas, tuples as `struct`, bitmaps, `erfc` by Abramowitz-Stegun 7.1.26), scalar `WITH … AS name` (inlined), `LIMIT n BY` (a `row_number()` window), select-list `arrayJoin` and inline `ARRAY JOIN` (`LATERAL VIEW explode`), `FINAL`, join strictness, `WITH FILL` sites not routed through `fill/6` (revenue), JSON sub-columns (`properties['k']`, `%2E` decoded), an alias on every derived table, and an outer `ORDER BY` where Doris could drop a derived table's order. Instants are UTC `DATETIME`s; a `tz` argument wraps the calendar step in `convert_tz` (the Doris dialect's time fragments follow the same rule now). A statement still calling a ClickHouse function without a mapping is refused with `capability_missing` (501) before it is sent (`Compat.unsupported/1`); every compiler golden has none. The Doris goldens (`test/support/golden/doris/<group>/`) record the rewritten SQL; DuckDB's fill when #194 registers its backend. Canonical ids stay `ket_canon(…)` for #198's join rewrite. **[verify on the pinned release]**: `INTERVAL n MILLISECOND` (whole seconds are emitted as `SECOND`), `array_sort` over structs (`groupArraySorted`, paths), lambdas over aggregate results (`sumMap`, stickiness), window functions over aggregate aliases.
- *UDAF.* `native/doris-udf` (`KetFunnel`, Java 8 bytecode from any JDK 17+, so Doris 2.1 BEs on JDK 8 and 3.x on 17 both load it; `build.sh` uses `javac` + `jar` only, fixed entry dates, no manifest: two builds give the same md5). The signature is `ket_funnel(BIGINT ts_ms, BIGINT mask, BIGINT window_ms, TINYINT mode, STRING masks)`: the exclusion masks are per level (`excl_mask/3` of levels 1..n, comma-separated), since one exclusion mask cannot say which levels an exclusion spans. It returns the furthest attempt's step times, so a Doris funnel reads `level = size(st)`, `times = st`; the per-user rows reach it unsorted and it sorts by `(ts, mask)`. The golden runner (`KetFunnelGolden`, no JUnit) drives the UDAF contract as Doris does (two states, serialize, deserialize, merge, getValue) over `test/support/golden/doris/udf/funnel_oracle.json` (the oracle's 200 funnels, seed 192, written by `Ket.Analytics.DorisUdfTest`); CI job `doris-udf`. The md5 is the bundled jar's, computed at migrate time. Ket serves the jar at `GET /_ket/doris/ket-udf.jar` (`KET_DORIS_UDF_URL`'s default); the image build installs Debian's JDK 21 in its build stage only.
- *Editor.* `Ket.Analytics.Doris.Editor` with `priv/doris/sql_views/{shared,env}.sql`: per env a view database `ket_sql_<hex>` (the ClickHouse views, canonical ids from `user_overrides_map`), users `ket_sql_<hex>` / `ket_sqlx_<hex>` with `SELECT_PRIV` on it only, their caps as Doris user properties (`query_timeout` 60 / 1800 s, `exec_mem_limit`, `max_user_connections`) plus workload groups `ket_sql` / `ket_sql_export`, and a `RESTRICTIVE` row policy `env_id = '<env>'` per base table and user. The template hash lives in `<database>.ket_editor_envs` (Doris databases take no comment); another version drops and rebuilds the view database. A query runs as the env user on a connection of its own; `format: "JSONCompact"` returns the ClickHouse-shaped body the editor reads. `dialect` accepts `ketql` or the active backend's raw name (`doris` here; another backend's is refused); a raw query is not rewritten, only Ket's `SELECT * FROM (…) LIMIT` wrapper gets its alias. `sql.translate` returns the Doris SQL of a KetQL query.

## 8. Test strategy

- **Shared analytics suite.** The existing CH-backed tests (60 files use `Ket.QueryFixture`) move onto `Ket.AnalyticsCase`, a case template parameterized by backend tag: `@moduletag backend: :clickhouse | :duckdb`. `Ket.QueryFixture` becomes backend-neutral (migrate a throwaway database, insert fixtures through `Ket.Analytics.insert/3`, drop). `mix test` runs ClickHouse as today (dev deps) and DuckDB in-process (a temp file per test module); `mix test --only backend:duckdb` needs no containers. Every insight kind, cohorts, DSR, retention, Janitor, identity squash/unmerge, rollups, exports (file sink) and the SQL editor isolation cases run on both.
- **Result parity.** For each insight fixture the suite asserts the DuckDB result equals the ClickHouse result (exact for counts; fixtures stay below 65 536 distinct values so CH `uniq` is exact).
- **Doris: golden SQL per dialect.** Every compiler test that asserts SQL today asserts three goldens (`test/support/golden/{clickhouse,duckdb,doris}/<case>.sql`); `mix ket.golden.update` regenerates them; review reads the diff. DDL goldens cover every Doris migration.
- **Doris: fake MySQL server.** `Ket.Test.FakeMySQL` (exists, used by connectors) gains Doris behaviour: `BEGIN WITH LABEL`, `SHOW PROCESSLIST`, `KILL QUERY`, session vars, `information_schema` answers for the migrator; its handler returns canned result sets keyed by golden SQL, so the Doris backend's pools, error mapping, migrator idempotency, editor DDL and delete-by-key paging run end to end.
- **Doris: fake Stream Load.** `Ket.Test.FakeStreamLoad` (Bandit on a random port): FE endpoint answering 307 to its BE endpoint, `Expect: 100-continue`, label bookkeeping (duplicate label → `Label Already Exists`), `strict_mode` row rejection with `ErrorURL`, timeouts and 5xx for the batcher's backoff tests; it records bodies so tests assert the JSON lines.
- **UDAF.** Differential test: Elixir oracle vs CH `arrayFold` (real), DuckDB `list_reduce` (real), Java UDAF (golden runner) on the same 200 generated funnels.
- **CH as today**, including `:ch_cluster` and `:ch_s3` tags; the CH goldens prove #191 is a pure refactor.
- **Migrate.** `ket migrate` tests run CH→DuckDB, DuckDB→CH (real), CH→Doris and DuckDB→Doris (fakes), sqlite→postgres, postgres→sqlite (real, dev deps) and turso (`:turso` tag as today): interruption at a random batch then resume, verification failure on a tampered target, refusal when the target is non-empty.
- **Single-container smoke** (CI job `smoke-duckdb`): the image with `KET_ANALYTICS_DB=duckdb`, SQLite app DB, ingest a fixture batch, query a trend, run a DSR erase; no other container.
- Agents build sparingly (memory rule): one compile + targeted tests per issue, the full matrix once in #207.

**As built (track I, #192).**

- *Case.* `Ket.AnalyticsCase` (`test/support/analytics_case.ex`) wraps `ExUnit.Case` (or `Ket.RepoCase` with `repo: true`) with ExUnit `parameterize`: a module runs once per registered backend (`Ket.Analytics.names/0`, ClickHouse first), `%{backend: name}` in the context, and each run sets that backend for its `setup_all` and test processes through the new `Ket.Analytics.with_backend/2` / `put_backend/1` (a process override of `KET_ANALYTICS_DB`; calls that take an explicit boot config ignore it). `backends: [...]` limits a module. ExUnit does not filter on parameters, so the case reads the `backend:` include/exclude filters when the file compiles: `--only backend:duckdb` runs only that backend's parameter and tags the module with it, `--exclude backend:x` drops one. All 59 test files that use `Ket.QueryFixture` use the case; `Ket.QueryFixture.setup_db/1` and `read_conn/1` dispatch on the backend (ClickHouse only until #193 adds DuckDB, so today every module runs once). As built (track I): the "60 files" above counted one file that no longer uses the fixture; 59 did at #192. Test files that drive ClickHouse below `Ket.Analytics` (the driver, `Ket.CH.Migrator`, DDL, cluster and spike tests, `Ch.start_link` in crashes/pipeline, crash_raw, user_kv, ingest/batcher, wal_chaos, analytics_test, boot_ready, error_ch_unavailable, connectors/clickhouse, ai_evals, edge_enrich) stay on `ExUnit.Case`/`Ket.RepoCase` as ClickHouse-only by design; a later backend ports a behaviour by adding a case test, not by parameterizing them. Spawned work inherits the process override: `Task` processes through `$callers`, the insight cache's watchdog and hot refresh through `Ket.Analytics.bind/1`.
- *Parity.* `parity(result, key)` records the normalized result (insight `meta` dropped, floats to 9 significant digits, errors to their code) of the n-th call with `key` in a test; the run of the same test on another backend must produce the same value (as built #194: floats compare within 1e-8 relative instead of at 9 digits, which flip at a rounding boundary between two engines' libm; ClickHouse's `log` is a fast approximation, about 1e-10 relative, which moves a correlation p-value by about 1e-9). The insight test helpers (`test/ket/insights/*_test.exs` `run`) pipe every result through it.
- *Goldens.* `Ket.Test.Golden.check!/3` takes a compile function and runs it once per dialect under `with_backend/2`, writing or comparing `test/support/golden/<dialect>/`; a dialect that refuses a construct pins the error instead. `mix ket.golden.update [files]` (test env via `preferred_envs`) runs the `:golden`-tagged tests with the golden-update env var set, first removing the registered dialects' `.sql` files when no file is named. `duckdb/` and `doris/` fill when #193/#196 register their backends.
- *Oracle.* `Ket.Query.Funnels.Oracle` (`test/support/funnels_oracle.ex`) implements the fold from the moduledoc rule; `Ket.Query.Funnels.fold_sql/2` exposes the compiler's fold expression (same text), and `test/ket/query/funnels_oracle_test.exs` checks it against the oracle on 200 generated funnels (seed 192) on each backend. `Oracle.to_json/1` writes the fixture file the Doris UDAF golden runner reads (#197).

## 9. Release command surface and Docker passthrough

### 9.1 Commands

`bin/ket` (the release script) keeps its built-in commands: `start`, `start_iex`, `daemon`, `daemon_iex`, `eval`, `rpc`, `remote`, `stop`, `restart`, `pid`, `version`. Ket adds, through `Ket.CLI.main/1`:

| Command | What it does |
|---|---|
| `ket migrate <from> <to> [flags]` | §10 |
| `ket schema up` / `ket schema status` | app DB + analytics schema migrations (today's `Ket.Release.migrate()`, 08 §6), status lists pending versions per store |
| `ket doctor` | the 08 §6 preflight (ulimits, disk, cgroups, DB reachability, clock skew, backend capabilities) |
| `ket secrets put <NAME>` / `ket secrets list` | write a secret (stdin, never argv) into `KET_SECRETS_DIR`; list names only |
| `ket admin create <email>` | today's `Ket.Release.create_admin/1` |
| `ket analytics freeze` / `ket analytics unfreeze` / `ket analytics status` | the write freeze (§10.5) through the running node (`rpc`) |
| `ket setup` | prints where the setup CLI is and how to run it (it needs the host's Docker, so it cannot run inside the container) |
| `ket backup create\|list\|inspect\|verify\|restore` | Ket backups and restore, also on a stopped instance (13 §9, R-31) |
| `ket help [command]` | usage |

`Ket.CLI` starts only what a command needs (repo, analytics client, no listeners, no roles). Prompts use `Ket.CLI.Prompt` (line input, hidden input via `:io.get_password/0`, select by number or arrow keys when the terminal is a TTY, ANSI colors off when `NO_COLOR` is set or stdout is not a TTY).

### 9.2 Dispatch

- Image: `ENTRYPOINT ["/opt/ket/bin/ket-entry"]`, `CMD ["start"]`. `ket-entry` (a POSIX sh overlay in `rel/overlays/bin/`) execs `/opt/ket/bin/ket "$@"` when `$1` is a built-in release command, otherwise `/opt/ket/bin/ket eval 'Ket.CLI.main(System.argv())' "$@"` (the release's `eval` passes the trailing args to `System.argv/0`; no extra env var). So `docker run --rm -it ghcr.io/<owner>/ket migrate clickhouse duckdb`, `docker run … eval 'IO.puts 1'`, `docker exec -it ket /opt/ket/bin/ket remote` all work.
- Burrito binary (§11): `Ket.Application.start/2` checks `Burrito.Util.Args.argv()`: empty or `start` → normal boot; a Ket command → `Ket.CLI.main/1` then `System.halt/1`; `remote`/`rpc`/`eval` are mapped to the same functions the release script uses (`:erl_call`-free: `Ket.CLI.Remote` connects as a hidden node with the cookie from `KET_ERLANG_COOKIE` or the release cookie in the data dir).
- `mix release` gains `releases: [ket: [include_executables_for: [:unix], overlays: ["rel/overlays"], steps: [:assemble] ++ burrito_steps()]]`; `burrito_steps/0` is empty unless `BURRITO_TARGET` is set, so the Docker build is unchanged.

As built (track I, #199):

- `bin/ket eval` keeps a config error instead of halting (config/runtime.exs sees `RELEASE_COMMAND=eval`, stores it under `:ket, :config_error` and skips the disk preflight), so `help`, `version`, `setup` and `secrets` work on an unconfigured install; `schema`, `admin` and `analytics` print the error and exit 1; `doctor` reports it as its first check. Exit codes: 0 ok, 1 failed, 2 usage.
- Added: `ket secrets rm <NAME>`, `ket version`, `ket admin create … --org SLUG --name NAME --password-file F --reset` (`Ket.Accounts.create_admin/3`: owner of the named org, created when missing; default the only org, or a new org `default`; audited `admin.create` by `system`/`cli`). Secret names are `KET_[A-Z0-9_]+`; `put` writes `<dir>/.<NAME>.tmp` with mode 0600 and renames it.
- `KET_SECRETS_DIR` files are read by `Ket.Config.with_secrets_dir/1` before `from_env/2` (a set or non-blank env var wins; one trailing newline stripped). `KET_DATA_DIR` (absolute) fills the unset `KET_APP_DB_URL` (`file:<dir>/app.db`), `KET_WAL_DIR`, `KET_STORAGE_URL`, `KET_GEOIP_DB`, `KET_GEOIP_ASN_DB` and `KET_SYMCACHE_DIR`; the image sets `KET_DATA_DIR=/var/lib/ket` instead of `KET_APP_DB_URL`. #193 adds `analytics.duckdb` under it (`boot[:data_dir]`).
- `ket migrate` parses and validates §10.1 here (`Ket.CLI.Migrate.parse/1`: kinds, same family, `--resume`/`--restart` exclusive) and calls `engine.run(%{from, to, family, opts}, cli_opts)` on `config :ket, :migrate_engine` (default `Ket.Migrate`, #200/#201), which returns the exit code; until then it exits 2.
- `ket analytics freeze|unfreeze|status` call `Ket.Analytics.Freeze.freeze("cli")`, `unfreeze("cli")` and `status()` on the running node through `Ket.CLI.Remote` (#200 provides the module; an older node answers "no such function").
- `ket doctor` checks: config, `Ket.Config.preflight/2`, open files (warn below 65 536), free disk under `KET_DATA_DIR` and `KET_WAL_DIR` (error < 1 GiB, warn < 5 GiB), cgroup v2 delegation when a sidecar mode is `process`, esbuild/tsc/ket-symbolizer, and online the app DB, ClickHouse version and cluster, clock skew (warn > 2 s, error > `KET_INGEST_SKEW_THRESHOLD_MS`) and pending schema versions. The 08 §7 "backups on the same disk" warning waits for a backup target setting (none exists yet).
- The Burrito half of §9.2 (argv mapping in `Ket.Application`, `burrito_steps/0`) is #202.

## 10. `ket migrate`

### 10.1 Usage

```
ket migrate <from> <to> [--from-url URL] [--to-url URL] [--from-password-file F] [--to-password-file F]
                        [--tables a,b] [--batch-rows N] [--resume | --restart] [--yes] [--verify-only] [--json]

kinds: app DB      turso | sqlite | postgres
       analytics   clickhouse | duckdb | doris
```

`<from>` and `<to>` must be the same family. Same kind on both sides is allowed (move to another server).

### 10.2 Prompts (interactive)

For each side, in order: connection fields per kind, prefilled from the current environment when that side's kind is the configured one (e.g. `from = clickhouse` and `KET_ANALYTICS_DB = clickhouse` → fields from `KET_CH_URL`, `KET_CH_USER`, `KET_CH_PASSWORD`); passwords are hidden and never echoed back; after each side a connection test (`ping` + version + capabilities) prints ✓/✗ and loops back on failure.

| Kind | Fields (default) |
|---|---|
| `clickhouse` | URL (`http://127.0.0.1:8123`), user (`default`), password, database (`ket`), cluster (empty) |
| `duckdb` | file path (`<KET_DATA_DIR>/analytics.duckdb`; must not be open by a running Ket) |
| `doris` | FE host, query port (`9030`), HTTP port (`8030`), user (`root`), password, database (`ket`), replication (`1`) |
| `sqlite` | file path (`<KET_DATA_DIR>/app.db`) |
| `turso` | URL (`libsql://…`), auth token; embedded replica path (empty) |
| `postgres` | URL or host (`127.0.0.1`), port (`5432`), database (`ket`), user, password, sslmode (`require`; `disable` only with `KET_ALLOW_INSECURE_DB`) |

Then: a plan screen (tables, source row counts, estimated size, batch size, target state) and `Proceed? (y/N)`. `--yes` skips it; without a TTY every field must come from flags or the environment, or the command exits 2 naming the missing field.

### 10.3 Preconditions

- **Stopped or frozen.** App-DB migrations need the server stopped: the command checks the app DB's node heartbeat rows and the boot lock, and refuses while a node heartbeated in the last 30 s. Analytics migrations accept either stopped or `ket analytics freeze` (§10.5).
- Source schema is at this build's latest version (else: "run `ket schema up` first"); the target is migrated to the same version by the command itself.
- Target is empty of Ket rows, or holds a checkpoint of the same run (resume). Never writes to the source, never deletes it.
- Disk check for DuckDB and SQLite targets (free space ≥ 1.5 × source estimate).

### 10.4 Engine

- **Order.** App DB: tables in foreign-key order (from the Ecto schema), Oban tables last (only `available`/`scheduled`/`retryable` jobs). Analytics: base tables first, then aggregating tables (§ below).
- **Batches.** Keyset pagination over each table's key (`WHERE (k1, k2, …) > (…) ORDER BY k1, k2, … LIMIT N`, default 50 000 rows analytics / 2 000 app DB), read through `stream/2` (analytics) or `Repo.query` (app DB), written through the target backend's bulk path (`insert/3` with token `migrate:<run>:<table>:<batch>`, or `insert_all` in one transaction per batch). Values pass through the logical types of `Ket.Analytics.Schema` / the Ecto schema (`Ket.Repo.blob/1` for SQLite BLOBs, UUID text ↔ binary, JSON text ↔ `JSON`/`VARIANT`).
- **Checkpoint.** Table `ket_migrate_runs (run_id, table, last_key, rows_done, done, started_at, updated_at)` in the **target**, upserted in the same transaction (DuckDB, app DBs) or right after the labeled load (Doris, ClickHouse; the token makes a repeat harmless). `--resume` (the default when a run exists) continues from `last_key`; `--restart` truncates the target's Ket tables after a typed confirmation.
- **Aggregating tables.** Same backend kind on both sides: states are copied as-is (CH → CH via `SELECT … FORMAT RowBinary` of the state columns). Across kinds: base tables are copied, then for each rollup: buckets newer than the oldest retained base row are **rebuilt** from the migrated base tables (`insert_select` of the rollup spec, chunked by month); older buckets and the non-time-keyed aggregates (`users`, `user_devices`, `group_activity`, `flag_exposures`) are **reseeded** from finalized source values (`-Merge` per column): `argMin/argMax` keys use the row's own first/last timestamp column, `sum/min/max/any` are exact, `uniq` becomes the `<col>__seed` count (all three backends carry `__seed` columns on uniq rollups, default 0, and `Dialect.merge(:uniq, …)` adds them). Reseeded uniq values are exact per bucket but add across buckets instead of deduplicating; the summary prints how many buckets were reseeded.
- **Progress.** One line per table, redrawn on a TTY: `events  12,400,000 / 31,050,112  40 %  182k rows/s  ETA 1m42s`; with `--json`, one JSON object per second on stdout for scripts.
- **Verify.** Per table: row counts (source vs target; for rebuilt rollups the sum of a count column), plus a checksum over 1 000 keys sampled at fixed quantiles of the key range (hash of the row's logical values). `--verify-only` runs only this. A mismatch exits 3 with the table list; nothing is deleted on either side.
- **Finish.** Prints the env changes to switch (`KET_ANALYTICS_DB=duckdb`, `KET_DUCKDB_PATH=…`, or `KET_APP_DB_URL=…`), and, when a `bill.toml` is in the working directory, offers to update it (the setup CLI's file, §12.6). Raw SQL insights in the old dialect are listed (`needs_rewrite`).

As built (track I, #201, app DB half): `Ket.Migrate` dispatches by family; `Ket.Migrate.AppDB` runs the app DB kinds. Each side is an anonymous dynamic `Ket.Repo.PG` / `Ket.Repo.Lite` (so sqlite → sqlite and postgres → postgres work); a missing Postgres target database is created. "In use" is `Ket.Boot.in_use/2`: a row in the new `ket_node_heartbeats` table (`Ket.Boot.Heartbeat`, every node with an app DB, 10 s beat, deleted on a clean stop) newer than 30 s, or a held migrate lock; both sides are checked. Table order and keys come from the source's catalog (`pg_catalog` / `pragma_table_info`, `pragma_foreign_key_list`), not the Ecto schemas; a self-reference (`environments.identity_link_env_id`) or an FK cycle is copied as NULL and set in a fix-up pass after every table. A table without a primary key pages by `OFFSET` and verifies as a full multiset. `ket_migrate_runs` uses the column `table_name` (`table` is reserved) plus a `#fixups` row; `last_key` is the key's Erlang term, base64. SQLite source values are read with `typeof` so BLOB and TEXT stay apart; the mapping (uuid/bytea ↔ BLOB, jsonb and arrays ↔ JSON text, bool ↔ 0/1, timestamps ↔ ISO-8601 `…Z`) is `Ket.Migrate.AppDB.Values`. A NULL into a NOT NULL target column with a default takes the default (Oban's SQLite `attempted_by`); verify treats such a column as equal. Postgres targets get their serial sequences set past the copied ids. `--json` prints one progress object per table per second. The `bill.toml` offer rewrites only its `[app_db]` table (postgres/turso: `url = { secret = "KET_APP_DB_URL", … }` plus a `ket secrets put` hint); `--yes` accepts it. Interruption is tested by raising after a committed batch (`:on_batch`), not by killing the VM.

### 10.5 Analytics write freeze

- Op `analytics.freeze` / `analytics.unfreeze` (permission `instance:admin`, R-3: REST, MCP, dashboard and the CLI), stored in the app DB and broadcast over PubSub.
- Frozen: batchers stop flushing (the WAL keeps accepting, as during a ClickHouse outage, 01 §6.3; the 503 gate at 80 % of `KET_WAL_MAX_BYTES` still applies), Oban queues that write analytics (`cohorts`, `compliance`, `identity`, `exports`, `analytics_maint`) pause, direct writers (`Ket.Analytics.insert/3` outside the batchers) buffer up to 10 000 rows per writer in memory and then drop with `ket_analytics_frozen_dropped_total` (script and AI observe logs only; identity and cohorts go through paused jobs).
- After `ket migrate`, the operator switches `KET_ANALYTICS_DB` and restarts: the WAL drains into the **new** backend, so events received during the migration are not lost.

As built (track I, #200):

- **Freeze.** `Ket.Analytics.Freeze`: a row in the app-DB table `analytics_freezes` (migration `20261225200000`), broadcast on `Ket.PubSub` and kept per node in `:persistent_term`; a node that starts later loads the row (`{Ket.Analytics.Freeze, load: true}` after Oban in `Ket.Application`). Ops `analytics.freeze`, `analytics.unfreeze` and (added) `analytics.freeze_status`, permission `instance:admin`, scope org, exposure REST + MCP (`/api/v1/orgs/:org_id/admin/analytics/freeze|unfreeze`). The queues paused are the ones that exist: `cohorts`, `compliance`, `exports`, `ch_maint` (squash, reconcile, Janitor, backup) and `rollups` (behavior vectors); there is no `identity` or `analytics_maint` queue. Besides the batchers (no WAL read, no flush, not reported stuck), every write through `Ket.Analytics` (`insert`, `insert_encoded`, `insert_select`, `delete`, `update`, `purge_physical`) returns `%Ket.Analytics.Error{kind: :frozen}` while frozen, so the identity store, user KV, feedback and other direct writers fail like during an outage instead of writing behind the copy. The script and AI observe writers keep 10 000 rows per table while frozen and count the rest in `ket_analytics_frozen_dropped_total{table}`.
- **Engine.** `Ket.Analytics.Migrate` (inside the `Ket.Analytics` boundary, so no other context names a driver) moves the data; `Ket.Migrate.Analytics` is the command (sides from `--from-url`/`--to-url`, prompts or the environment, the connection test, preconditions, plan screen, progress, verify, the env lines to switch). `Ket.Migrate.run/2` dispatches app-DB kinds to `Ket.Migrate.AppDB` (#201) when present. Doris URLs carry the HTTP port and replication as query params (`mysql://u:p@fe:9030/ket?http_port=8030&replication=3`).
- **Source never written.** A ClickHouse source connection runs with `readonly = 2`; a DuckDB source is opened `access_mode = READ_ONLY` (`Ket.Analytics.DuckDB.Owner` `:read_only`, which also skips `CREATE SCHEMA`); a Doris source only gets `SELECT`s.
- **Keyset.** The key is every column named in the table's ClickHouse `ORDER BY` (inside expressions too: `toDate(ts)` keys on `ts`), compared as a spelled-out lexicographic `OR` chain (no row-value syntax, which Doris lacks); a full batch whose last key has more rows reads that whole key group into the batch. ClickHouse sources are read `FINAL` (not plain `MergeTree`), tombstones (`is_deleted = 1`) are skipped, JSON columns are read as text (`toJSONString`, `CAST … AS VARCHAR/STRING`). shortcut: the keyset orders by the bare columns, not the sorting-key expressions (`toDate(ts)`, `cityHash64(distinct_id)`), so a backend cannot read in order and each batch top-N-sorts the rest of the table (O(N²/batch) row reads); order by the exact sorting-key expressions once installs of hundreds of millions of rows migrate.
- **Checkpoint.** `ket_migrate_runs` is created by the command in the target (not a migration, so the three migration sets keep their parity), written after each batch (DuckDB too: the batch token, not a shared transaction, makes the repeat exact). shortcut: on a ClickHouse target a replayed batch is deduplicated only on tables with a `non_replicated_deduplication_window` (0040); a crash between an insert and its checkpoint can double that one batch elsewhere, which verification then reports.
- **Rollups.** Every target's write path first rebuilds them from the copied base rows (ClickHouse MVs, the DuckDB and Doris writers). Then (review fix, track I) ClickHouse → ClickHouse empties each rollup and copies the source's merged states (`FINAL`, keyset pages, `FORMAT RowBinary` both ways). On a DuckDB target (from ClickHouse or DuckDB) every source key is compared with the rebuilt one and the difference is merged in through the writer: a missing key whole, sums and uniq counts by the part the rebuild lacks, min/max/any/arg_* by the source value (ClickHouse `-Merge`/`SimpleAggregateFunction` per column type, the argMax/argMin key from the rollup's own first/last timestamp column; DuckDB `arg_max(c, c__k)`, uniq = distinct + `__seed`). Other pairs (a Doris target, DuckDB/Doris → ClickHouse, Doris → DuckDB) carry only the rebuilt keys and need `--accept-rollup-loss` (refused before either side is opened, so a refusal leaves the target untouched; `--verify-only` migrates no target schema and creates no checkpoint table). `verify` compares finalized key counts per rollup: a difference exits 3, except a warning for an accepted lossy pair. shortcut: values per rollup key are not compared, only key counts; add a sampled finalized-value checksum when a pair's merge is in doubt.
- **Verify.** Base tables: counts and the checksum of up to 1 000 keys taken every `count / 1000` rows in key order (rows normalized: 16-byte UUIDs, millisecond timestamps, JSON decoded without nulls and empty objects). The Doris tests verify counts only (the fake keeps no rows; the loaded JSON lines are asserted instead). Not built: listing `needs_rewrite` raw SQL insights (saved insights keep no dialect yet, §3.4) and editing `bill.toml` (the command prints the line to change).
- **Preconditions.** Refuses when a node heartbeated in the last 30 s (`ket_node_heartbeats`, #201) and no freeze is stored; when the heartbeats cannot be read (no table before #201) and no freeze is stored it asks "Is every Ket node stopped?" (`--yes` without a TTY); without an app DB in the environment it only warns. The two sides must name different databases (kind, lower-cased host with loopback names folded, effective port, database; DuckDB by absolute path), so `--restart` cannot empty the source.
- **Freeze quiesce and restart (review fix, track I).** `freeze` returns once this node's batchers finished their insert in flight (`GenServer.call(pid, :quiesce)` on the `Ket.Cluster` group `:ket_analytics_writers`; other nodes quiesce on the broadcast). A frozen batcher starts no insert at all (a retry or the next piece of a bisected batch waits) and leaves its buffer to the WAL on a graceful stop. The stored freeze survives the restart onto the new backend: the command's last lines say to run `ket analytics unfreeze` after it, which drains the WAL there. A target with Ket rows and no run is refused; `--restart` empties it (typed `restart` on a TTY, `--yes` without one). The DuckDB disk check uses `df -Pk` against the ClickHouse `system.parts` size or the DuckDB file size; unknown sizes only warn.

## 11. Single-file binaries (Burrito)

- Burrito 1.6.0 (Hex, latest at 2026-11-25), Zig at the version Burrito 1.6.0 requires, both pinned (`mix.exs`, `mise.toml`). Targets: `linux_x64` (glibc), `linux_arm64`, `macos_arm64`.
- **Natively per runner, no cross-compiling**: `ubuntu-24.04`, `ubuntu-24.04-arm`, `macos-15` (arm64). Each runner builds ERTS-matched NIFs from source: `ket_wire`, `ket_native` (Rust 1.100), `ecto_libsql` (Rust), `argon2_elixir` (C), `duckdbex` (C++17, DuckDB 2.0.1), and any other `elixir_make`/`rustler` dep; `ket-symbolizer` (cargo); then downloads workerd, esbuild and the native tsc for that platform from npm with pinned sha256 (the Dockerfile's sums plus the darwin-arm64 ones), and places them in `rel/overlays/bin/` and `rel/overlays/tsc/`.
- Defaults inside a binary (`Ket.Config` detects Burrito): `KET_WORKERD_BIN`, `KET_ESBUILD_BIN`, `KET_TSC_BIN`, `KET_SYMBOLIZER_BIN` point into the unpacked payload; `KET_WORKERD_MODE` and `KET_SYMBOLIZER_MODE` = `nocgroup` on macOS and when no delegated cgroup exists; `KET_DATA_DIR` per §5; GeoIP files are not bundled (the monthly refresh job downloads them on first start when `KET_GEOIP_AUTO_UPDATE` is on).
- The binary is named `ket-server` (the npm `ket` script CLI of 03 §15 already owns `ket` on a developer PATH) and runs every `ket` command (§9.2): `./ket-server migrate …`, `./ket-server remote`; with no arguments it starts the server. First start with no `KET_APP_DB_URL` and no analytics config prints the minimal single-node setup (`KET_ANALYTICS_DB=duckdb`, SQLite) and exits 1, because ClickHouse stays the default.
- Workflow `.github/workflows/binaries.yml`: `on: workflow_dispatch` (input `ref`, default the current tag), matrix of the three runners; steps: checkout, `mise install` (Erlang, Elixir, Rust, Zig, Node, pnpm), `pnpm i && pnpm --filter web build` (the dashboard is part of the release), `mix deps.get --only prod`, `BURRITO_TARGET=<t> MIX_ENV=prod mix release`, smoke test (`./ket-server version`, `./ket-server doctor --offline`, `./ket-server eval 'Ket.Analytics.DuckDB.selftest()'`), zip `ket-server-<version>-<target>.zip` (binary + `LICENSE` + `NOTICE` + `SHA256SUMS`), `actions/upload-artifact`. No release publishing step (manual).
- macOS: the binary is unsigned (Gatekeeper needs `xattr -d com.apple.quarantine`, documented); signing and notarization are Later.

As built (track I, #202):

- Burrito 1.6.0 requires **Zig 0.16.0** (its README still says 0.15.2; `Burrito.pre_check` refuses anything else), pinned in `mise.binaries.toml` (loaded with `MISE_ENV=binaries`, which the workflow sets) instead of `mise.toml`, so a plain `mise install` does not download it (SDK-toolchain rule); Burrito is a `only: :prod, runtime: false` dep, so the release carries none of it. `Ket.CLI.Standalone` reads the two runtime facts Burrito would give (`__BURRITO`, `:init.get_plain_arguments/0`) itself.
- Burrito treats every Linux target as a cross build (musl ERTS from its CDN, NIFs recompiled with `zig cc`). Each target therefore sets `custom_erts: :code.root_dir()` (the runner's own glibc/macOS ERTS) and `skip_nifs: true` (the NIFs `mix release` just built natively).
- Burrito boots with `-s elixir start_cli`, which would read the arguments as script files once the boot finishes, so a command runs synchronously inside `Ket.Application.start/2` and halts. `eval EXPR` evaluates locally; `rpc EXPR`, `stop`, `restart`, `pid` go to the running node through `Ket.CLI.Remote`; `remote` attaches an IEx shell to it (`:shell.start_interactive/1`); `start_iex`, `daemon`, `daemon_iex` exit 2 (use systemd/launchd). Every other word goes to `Ket.CLI.run/2`; config/runtime.exs keeps the config error for them as for `bin/ket eval`.
- The server inside the binary starts distribution itself (no release script): node `RELEASE_NODE` (default `ket`), loopback only (`inet_dist_use_interface`, `epmd -daemon` with `ERL_EPMD_ADDRESS=127.0.0.1`), cookie `KET_ERLANG_COOKIE`, else `<KET_DATA_DIR>/COOKIE` (32 random bytes, base32, mode 0600, created on first start). `Ket.CLI.Remote` reads the same file after `KET_ERLANG_COOKIE` and `RELEASE_COOKIE`. A failure only logs a warning.
- `Ket.Config.standalone_env/2` fills the unset vars: `KET_DATA_DIR`, `KET_PUBLIC_URL=http://localhost:8080`, the four sidecar paths under `RELEASE_ROOT` (`bin/workerd`, `bin/esbuild`, `bin/ket-symbolizer`, `tsc/lib/tsc`), and `nocgroup` modes on macOS or without a delegated cgroup v2 subtree (`Ket.Config.cgroup_delegated?/2`, shared with `ket doctor`). The first-start hint (`Ket.Config.first_run/2`) is printed when none of `KET_APP_DB_URL`, `KET_ANALYTICS_DB`, `KET_CH_URL` is set.
- GeoIP: `Ket.Ingest.Geo.default_path?/1` also counts `<KET_DATA_DIR>/geoip/<file>` as the default path, so the daily refresh job downloads the files into the binary's data dir (before, only `/var/lib/ket/geoip` was refreshed).
- `scripts/binaries/sidecars.sh <target>` downloads workerd, esbuild and tsc with pinned sha256 (Dockerfile sums plus the darwin-arm64 ones) and builds `ket-symbolizer` into `server/rel/overlays` (gitignored). The workflow copies the dashboard build (`apps/web/dist/client`) to `server/priv/static/app` before the release. The smoke step runs with `KET_ANALYTICS_DB=duckdb`, a random `KET_SECRET_KEY_BASE` and `KET_DATA_DIR` under the runner temp dir, and also runs `help`.

## 12. Setup CLI (`ket-setup`)

### 12.1 Build

- Source `packages/setup-cli` (pnpm workspace package, private, **zero runtime dependencies**; dev dependency `scriptc@0.4.16` only). TypeScript using only the Node APIs scriptc supports.
- **Feasibility gate first** (#203 step 1): a prototype touching every API the CLI needs (`child_process.spawn` with piped stdin, raw-mode TTY input, `fs`, `crypto.randomBytes`, `fetch` or `https`, `process.env`, signals) is run through `scriptc coverage`; then `scriptc` (and `--dynamic` with QuickJS if static compile reports blockers) must produce a working binary on all four targets. If it cannot, the CLI is written in **Zig** (same Zig pin as Burrito) with the same TUI behaviour and the same flows; the issue records the result in 10-decisions.
- TUI kit (in the package, ~400 lines, consola-like): `select` (arrows, enter, type-to-filter), `confirm` (y/n, default shown), `text` (default in grey, validation message inline), `password` (masked), spinners, colored status lines (`✔ ✖ ⚠ ℹ`), `NO_COLOR` and non-TTY fallbacks (numbered prompts on plain stdin).
- Workflow `.github/workflows/setup-cli.yml`: `workflow_dispatch`, matrix `windows-2025` (x64), `ubuntu-24.04`, `ubuntu-24.04-arm`, `macos-15`; build, smoke `ket-setup --version` and `ket-setup --bill test/fixtures/bill.toml --dry-run`, upload `ket-setup-<version>-<target>.zip`.

### 12.2 Commands

`ket-setup` (= `install`), `ket-setup --bill <file>` (unattended install or upgrade), `ket-setup upgrade [--version X]`, `ket-setup status`, `ket-setup uninstall [--volumes]`, `ket-setup restore [--from <url> | <file>] [--bill <file>]` (fresh install from a backup, 13 §9), flags `--name <install>` (default `ket`), `--version <tag>` (default: the CLI's own version), `--dry-run` (print the docker commands), `--yes`, `--expert`.

### 12.3 Install flow

1. **Docker.** `docker version --format json`: client present, daemon reachable, server ≥ 24; Linux: user can access the socket (else explain `docker` group / rootless); prints engine, OS, arch, CPUs, memory. Fails with a clear next step, never installs Docker.
2. **ghcr.io auth.** `docker manifest inspect ghcr.io/<owner>/ket:<tag>`; on `unauthorized`/`denied`: explain that the image is private, ask GitHub username and a token with scope `read:packages` (masked), run `docker login ghcr.io -u <user> --password-stdin`, retry once. The token is never written by the CLI (Docker's credential store keeps it).
3. **Pull** `ghcr.io/<owner>/ket:<tag>` with a spinner and layer progress.
4. **Questions** (defaults in brackets; every answer can come from the bill):

| # | Prompt | Choices / default |
|---|---|---|
| 1 | Install name (prefix of every container, volume, network) | `ket` |
| 2 | Analytics database | ClickHouse (default) / DuckDB (embedded, single container) / Doris |
| 3 | Is it already running? (ClickHouse, Doris) | No (run it in containers) / Yes |
| 3a | Yes → connection | ClickHouse: URL, user, password, database `ket`, cluster; Doris: FE host, query port 9030, HTTP port 8030, user, password, database `ket`, replication 1; a connection test before continuing |
| 3b | No → containers | ClickHouse: image `clickhouse/clickhouse-server:25.8.33.6`, volume `<name>-clickhouse`, memory limit (default 50 % of Docker's memory); Doris: FE + BE images (pinned in the CLI), volumes `<name>-doris-fe`, `<name>-doris-be`; checks `vm.max_map_count ≥ 2000000` through a throwaway container and prints the host command if it is too low (the CLI never changes the host) |
| 4 | App database | SQLite file (default) / Turso / Postgres |
| 5 | Running? (Turso, Postgres) | No (run it in a container) / Yes |
| 5a | Yes → connection | Turso: URL, auth token; Postgres: host, port 5432, database `ket`, user, password, sslmode |
| 5b | No → containers | Postgres `postgres:17.12` with volume `<name>-postgres` and a generated password; Turso: `libsql-server` (sqld) image pinned in the CLI with volume `<name>-libsql` and a generated auth token |
| 6 | Secret key base | Generate (default, 64 random bytes) / Paste |
| 7 | Encryption keyring | Generate (default, one 32-byte key) / Paste |
| 8 | Storage | Docker volume `<name>-data` (default) / existing named volume / S3-compatible (`KET_STORAGE_URL` fields + access key + secret) |
| 9 | Ports | public `8080`, admin `9090` bound to `127.0.0.1` (default) or all interfaces; database ports not published (default) / published on `127.0.0.1` |
| 10 | Public URL | `http://localhost:<public port>` |
| 11 | Expert settings? | No (default) / Yes → every `KET_*` of 01 §10.4 grouped as in that table, each with its default and meaning, editable; only values changed from their defaults are written |
| 12 | Summary | everything above (secrets shown as `generated` / `pasted`), `Create? (Y/n)` |

5. **Create** (each step a spinner line, `--dry-run` prints them instead): network `<name>` (bridge); volumes (`<name>-data`, `<name>-secrets`, database volumes); secrets written into `<name>-secrets` by a throwaway `docker run --rm -i -v <name>-secrets:/s --entrypoint sh <ket image> -c 'umask 077; cat > /s/<VAR>'` per secret (stdin, never argv); database containers with healthchecks, then wait healthy; Ket container `<name>` with `--restart unless-stopped`, the data volume at `/var/lib/ket`, the secrets volume read-only at `/run/ket-secrets`, `KET_SECRETS_DIR=/run/ket-secrets`, the chosen `KET_*` non-secret values as `-e`, ports; wait for `/readyz` on the admin port through `docker exec` and print the first-run setup link (08 §6, the `ket_setup_…` token from the logs). Every object carries labels `io.ket.install=<name>` and `io.ket.setup-version=<v>`.
6. **Bill.** `Write bill.toml to <cwd>? (Y/n)`.

Nothing is created on the host outside Docker: no files except the optional `bill.toml`, no services, no host directories (bind mounts are offered only in expert mode).

### 12.4 `bill.toml`

Schema version 1. Lists every choice; never contains a secret: a secret is `{ secret = "<VAR>" }`, meaning "the file `<VAR>` in the install's secrets volume", with `source = "generated" | "pasted"` for the record.

```toml
# Written by ket-setup 1.0.0 on 2026-11-25. No secrets: they live in the Docker volume ket-secrets.
schema = 1
name = "ket"

[image]
repo = "ghcr.io/<owner>/ket"
tag = "1.0.0"

[network]
name = "ket"

[ket]
container = "ket"
public_url = "https://analytics.example.com"
public_port = 8080
admin_port = 9090
admin_bind = "127.0.0.1"
data_volume = "ket-data"
secrets_volume = "ket-secrets"
secret_key_base = { secret = "KET_SECRET_KEY_BASE", source = "generated" }
encryption_keys = { secret = "KET_ENCRYPTION_KEYS", source = "generated" }

[storage]
kind = "volume"                # volume | s3
# s3 only: url = { secret = "KET_STORAGE_URL", source = "pasted" }   (the URL carries the credentials)

[analytics]
kind = "clickhouse"            # clickhouse | duckdb | doris
managed = true                 # true: ket-setup runs it in containers
image = "clickhouse/clickhouse-server:25.8.33.6"
container = "ket-clickhouse"
volume = "ket-clickhouse"
memory = "4g"
publish_port = false
url = "http://ket-clickhouse:8123/ket"
user = "ket"
password = { secret = "KET_CH_PASSWORD", source = "generated" }

[app_db]
kind = "sqlite"                # sqlite | turso | postgres
managed = false
path = "/var/lib/ket/app.db"

[env]                          # expert mode: only values changed from their defaults
KET_LOG_LEVEL = "debug"
KET_WAL_MAX_BYTES = "40GiB"
```

An S3 `KET_STORAGE_URL` holds credentials, so it is stored as a secret, not in the bill. The CLI parses TOML with its own ~200-line subset parser (tables, inline tables, strings, integers, booleans, arrays of strings, comments); anything else is an error with line and column.

### 12.5 `--bill` (unattended) and upgrades

- `ket-setup --bill bill.toml` runs steps 1–5 without questions. A secret referenced but missing from the secrets volume is asked for on a TTY, or generated when `source = "generated"`, or fails without a TTY (`--yes` never invents a pasted secret).
- Re-run = reconcile: existing objects with the install label are compared with the bill; unchanged ones are kept; a changed Ket setting or image tag recreates only the Ket container (same volumes); a changed database image recreates that container after a confirmation (or `--yes`); a removed component is reported, never deleted (only `uninstall` deletes).
- **Upgrade** = edit `[image] tag` (or `ket-setup upgrade --version X`, which also rewrites the bill): pull, `docker run --rm <new image> schema status` against the live databases to show pending migrations, stop and recreate the Ket container; Ket migrates at boot (`KET_AUTO_MIGRATE`). Rollback = put the old tag back only when no migration ran (the CLI says so before recreating).
- `ket-setup status`: containers, health, image tags, volumes and sizes, bill drift.

### 12.6 Uninstall

`ket-setup uninstall [--name ket] [--bill f]` stops and removes the containers and the network carrying `io.ket.install=<name>`; volumes stay unless `--volumes`, which lists them with sizes and requires typing the install name. ghcr credentials and images are left alone (`--images` also removes the pulled images). `bill.toml` is never deleted.

## 13. Dashboard

- Instance health and settings pages (08 §6, `/admin/health`, instance settings) show the analytics backend, its version, capabilities (§3.3), freeze state, last Janitor and backup runs; the Op `instance.analytics_info` (permission `instance:admin`) serves it (R-3).
- SQL editor: Monaco language mode and completion per active dialect (`clickhouse`, `duckdb`, `doris`), the dialect toggle shows `KetQL` and the active raw dialect only, the schema browser shows backend type names, docs links open the dialect's KetQL page; saved raw insights flagged `needs_rewrite` show a banner with "convert to KetQL" guidance.
- Built against the mocked API (Vitest, memory rule), styled per `apps/web/DESIGN.md` (R-24).

## 14. Risks

1. **Parity drift across three SQL dialects.** About 60 constructs times three backends, used by 7.5k lines of compilers. Mitigation: CH goldens byte-identical through #191; one dialect module per backend; the `analytics-dialect` lint; the DuckDB real suite asserts results equal to ClickHouse; Doris goldens reviewed in every PR that touches a compiler.
2. **Doris is never run for real.** Fakes prove the protocol and the SQL text, not Doris semantics (MoW sequence columns, `AGG_STATE` on Aggregate Key columns, `BEGIN WITH LABEL` with multi-table inserts, row policies on views, UDAF loading, label retention). Mitigation: every such point is marked [verify] and checked against the pinned release's manual at issue start, with the fallback of §7.5 for transactions; the docs mark Doris "tested by fakes" until an owner runs it; a `ket doctor --backend` self-test runs the real round trips on an owner's Doris (insert, rollup, delete, funnel UDAF, editor user) and reports failures.
3. **Doris funnels depend on a Java UDAF.** It needs Java UDF support enabled on the BEs and network reach from BE to `KET_DORIS_UDF_URL`. Mitigation: migrator checks and fails with a precise message, the jar can be served from any URL or file, the differential test keeps its logic identical to the fold.
4. **Burrito plus native NIFs on three platforms.** DuckDB's C++ build is long and memory-hungry, macOS runners differ (`muontrap`, workerd without cgroups), Burrito unpacks to a cache dir that must stay writable, and the release grows past 200 MB. Mitigation: native builds per runner (no cross), a smoke step per binary, `nocgroup` defaults off Linux, documented unpack dir, cache `_build`/`deps` per runner.
5. **scriptc maturity.** 0.4.x supports a subset of TS/Node; raw-mode TTY input and child processes are the likely blockers. Mitigation: the feasibility gate is the first step of #203, with the Zig fallback decided there, before any TUI work.
6. **`ket migrate` of aggregates across backends is lossy for old uniq history** (reseeded counts add across buckets). Mitigation: rebuild from base data wherever base rows exist, seed columns for older buckets, the summary prints the reseeded bucket count, same-backend migrations copy states exactly.
7. **DuckDB SQL editor isolation is a Ket-side parse-tree check, not a database boundary.** Mitigation: R-1 (members are trusted), `enable_external_access = false`, `lock_configuration = true`, the existing bypass test cases run against it, KetQL rewrites every source.
8. **DuckDB single writer.** Ingest batches, rollups, Janitor deletes and squash share one writer; a long squash stalls ingest flushes. Mitigation: chunked transactions (month or 50k rows), WAL buffering absorbs stalls, the batcher health metric shows the lag; DuckDB is positioned for single-node and testing installs.
9. **Write freeze leaks.** A direct writer missed by the freeze would write to the old backend after the copy. Mitigation: every write path goes through `Ket.Analytics` (lint), the freeze is checked in the facade, `ket migrate` verifies counts after the freeze and refuses to finish if source counts changed during the run.
10. **Setup CLI and Doris host requirements.** Doris BEs need `vm.max_map_count` and swap settings the CLI must not change. Mitigation: detect and print the exact host command; offer DuckDB or ClickHouse instead.
