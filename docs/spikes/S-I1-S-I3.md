# Spikes S-I1 and S-I3: override dictionary and JSON properties column

Roadmap M0 #16 (OXU-149), together with [S8](S8.md). Pass criteria (02 §18):

| Id | Question | Pass | Fallback |
|---|---|---|---|
| S-I1 | Override dictionary: `HASHED_ARRAY` vs `COMPLEX_KEY_HASHED` keys, `UPDATE_FIELD` + `WHERE`, memory at 5M rows, `ket_canon` cost on 300M rows | Q3 with `ket_canon` within budget; memory ≤ 600 MB | `QUERY` source + full reload; window 30 d |
| S-I3 | JSON column via RowBinary string insert at 500k rows/s; dot-key escaping | meets I7 (100k-row batch p99 ≤ 1 s, ≥ 150k rows/s per node) | `Map(LowCardinality(String), String)` + typed side columns |

**Status: the functional halves passed on ClickHouse 25.8.33.6 (single node). The `UPDATE_FIELD` + `WHERE` design in 02 §7.1 is wrong as written; a fix is below and it passes. Memory at 5M, `ket_canon` on 300M and the 500k rows/s insert are deferred to the end of M0 (owner instruction). The scripts are built and smoke-tested at tiny sizes, and those numbers were discarded.**

## What was built

| Piece | Where |
|---|---|
| Overrides DDL (02 §7.1), the `user_id_overrides_latest` view (the fix), `dictionary!/4` (both sources, three layouts), events DDL and generator | `server/test/support/spikes/identity.ex` (`Ket.Spikes.Identity`) |
| S-I1 tests, tag `:ch_spike` (excluded by default) | `server/test/ket/spikes/s_i1_dict_test.exs` |
| S-I3 tests, tag `:ch_spike` | `server/test/ket/spikes/s_i3_json_test.exs` |
| Performance scripts | `server/bench/s_i1_dict.exs`, `server/bench/s_i3_json_insert.exs` |

Run the tests against any single 25.8 node (the spike used its own container, not the shared dev CH):

```sh
docker run -d --name ket-s8-ch -p 127.0.0.1:19800:8123 -e CLICKHOUSE_USER=ket -e CLICKHOUSE_PASSWORD=ket \
  --ulimit nofile=262144:262144 clickhouse/clickhouse-server:25.8.33.6
cd server && KET_SPIKE_CH_PORT=19800 mix test --only ch_spike      # Windows: MIX_ENV=test KET_SPIKE_CH_PORT=19800 scripts/dmix test --only ch_spike
docker rm -f ket-s8-ch
```

## S-I1 functional results

### The 02 §7.1 `[verify]`: does `UPDATE_FIELD` + `WHERE` return the latest version? **No.**

The test `02 §7.1 as written` asserts all three failures below:

1. **The winning version is arbitrary.** A dictionary built from a ReplacingMergeTree table keeps whichever row of a key it reads last. When versions of a key sit in different unmerged parts (for example, out-of-order batchers), the dictionary returns an older version. This happens on full loads and on incremental updates alike. In a manual probe, 558 of 1000 keys were correct. Inside a single insert, `optimize_on_insert = 1` (the default) dedups the versions, which is why a one-insert test passes by accident.
2. **Unmerge is never seen.** The unmerge row has `is_deleted = 1`, so the source `WHERE 'is_deleted = 0 …'` filters it out of the incremental query, and the old `from → to` mapping stays loaded. That contradicts 02 §8.2: "Queries are correct immediately".
3. **The 90-day window never shrinks.** `WHERE created_at > now() - 90 DAY` only filters what gets loaded. Entries older than the window stay until a full reload (`SYSTEM RELOAD DICTIONARY`, which does reload fully and evicts them).

Also found:

- **`SHARDS` cannot be combined with `UPDATE_FIELD`** (`SHARDS parameter does not supports for updatable source`). 02 §8 risks proposes `HASHED_ARRAY … SHARDS 16` together with incremental refresh, which cannot work.
- **`HASHED_ARRAY` with a UUID key is silently built as `ComplexHashedArray`** (`system.dictionaries.type`). Simple-key layouts only take UInt64. So "HASHED_ARRAY vs COMPLEX_KEY_HASHED" means `COMPLEX_KEY_HASHED_ARRAY` vs `COMPLEX_KEY_HASHED`, and `dictGet(…, tuple(u), …)` and `dictGet(…, u, …)` both work.
- **The source needs `USER`/`PASSWORD`.** Without them, a local `CLICKHOUSE` source connects as `default`. On the stock image with `CLICKHOUSE_USER` set, that fails with `Authentication failed`. The 02 §7.1 DDL needs `USER '<ket admin>' PASSWORD '…'` (from config) or a dedicated dictionary user.
- `ket_canon` as a SQL UDF over `dictGetOrDefault` works, both with one argument and with `(env_id, user_id)`.

### The fix (used by the passing tests)

The dictionary reads a view that resolves the versions, instead of reading the table:

```sql
CREATE VIEW ket.user_id_overrides_latest {on_cluster} AS
SELECT env_id, from_user_id,
  argMax(if(is_deleted = 1, from_user_id, to_user_id), version) AS to_user_id,   -- unmerged → maps to itself
  max(created_at) AS created_at
FROM ket.user_id_overrides GROUP BY env_id, from_user_id;

CREATE DICTIONARY ket.user_overrides_dict {on_cluster} (from_user_id UUID, to_user_id UUID)
PRIMARY KEY from_user_id
SOURCE(CLICKHOUSE(TABLE 'user_id_overrides_latest' DB 'ket' USER '…' PASSWORD '…'
  WHERE 'created_at > now() - INTERVAL 90 DAY' UPDATE_FIELD 'created_at' UPDATE_LAG 15))
LIFETIME(MIN 20 MAX 40) LAYOUT(COMPLEX_KEY_HASHED());   -- or HASHED_ARRAY() (= ComplexHashedArray), no SHARDS
```

The incremental query becomes `SELECT … FROM view WHERE … AND created_at >= <last update − lag>`. The filter applies to `max(created_at)` after the `GROUP BY`, so each changed key arrives once, already at its latest version. `ket_canon` stays `(u) -> dictGetOrDefault('ket.user_overrides_dict', 'to_user_id', tuple(u), u)`.

Verified for each of the three layouts (`COMPLEX_KEY_HASHED`, `HASHED_ARRAY`, `COMPLEX_KEY_HASHED_ARRAY` keyed `(env_id, from_user_id)`):
- Initial load: 1000 keys with 3 versions each, inserted newest first in separate parts. All 1000 are at their latest version.
- After one incremental refresh: 300 superseded keys, 100 unmerged keys (each now maps to itself) and 100 new keys are all correct (1100 out of 1100).
- `ket_canon` on 8k generated events (2 envs × 1000 persons, 400 merged): `uniqExact(user_id) = 2400`, `uniqExact(ket_canon(user_id)) = 2000`, and no unmerged id changes.

The fix has costs and rules the plan must take on:
- **The view aggregates the whole overrides table on every refresh** (every 20–40 s on every node). At 5M rows that is a 5M-row `GROUP BY`, which the bench measures as "incremental refresh". If it is too expensive, the alternatives are the plan's fallback (`QUERY` source + full reload every 60 s, which pays the same aggregation plus a full rebuild) or a longer `LIFETIME`. Note that a `QUERY` source cannot be combined with `UPDATE_FIELD`: CH appends `WHERE …` to the query text, which is a syntax error after `GROUP BY` (verified).
- **`created_at` must be the time of the decision write**, set no earlier than `UPDATE_LAG` before the row becomes visible in CH. A row that lands later than its `created_at` + `UPDATE_LAG` is missed until the next full reload. The batcher delay must stay below `UPDATE_LAG` (15 s), or `created_at` must be stamped at insert time. Unmerge and supersede rows need a new `created_at`. The squash marker row keeps the old one (the mapping does not change).
- **A daily `SYSTEM RELOAD DICTIONARY ket.user_overrides_dict ON CLUSTER`** (for example after the squash) is needed to drop entries that have left the window.
- The `(env_id, from_user_id)` key changes the UDF signature to `ket_canon(env_id, user_id)`. Derived ids already contain the env (02 §8.1), so that key buys nothing unless memory says otherwise.

## S-I3 functional results

The 02 §7.2 `events` table (`properties JSON(max_dynamic_paths = 512)`, including the `idx_conv` index on a JSON subcolumn) was fed through `ch` with `FORMAT RowBinary`, the `properties` type declared as `String`, and `input_format_binary_read_json_as_string = 1`.

| Case | Result |
|---|---|
| Nested object, arrays, int/float/bool/string | Round-trips (`toString(properties)`, then decode). The subcolumn `properties.nested.x.y` works, `dynamicType(properties.n)` = `Int64`, and the `idx_conv` index expression (`properties.$ai_conversation_id::String`, 02 §7.2 `[verify]`) is accepted, and a filter on that subcolumn works (index use not checked). |
| `null` values and `{}` | **Dropped**: the key disappears on read. Anything that has to tell "absent" from `null` cannot rely on `properties`. |
| Key `a.b`, no escaping | Stored as nested `a → b`: `{"a.b":1}` reads back as `{"a":{"b":1}}`. |
| `{"a.b":1,"a":{"b":2}}`, no escaping | `Duplicate path found during parsing JSON object: a.b`, and **the whole batch is rejected** (the other row of the batch was not inserted). |
| `json_type_escape_dots_in_keys = 1` (exists on 25.8, tier Production) on insert and select | Round-trips `a.b` next to `a.b` nested, `x.y.z`, `.lead`, `trail.`, `a..b`, a nested `k.v` and `$current.url`. It is stored as `a%2Eb` and addressed as ``properties.`a%2Eb` ``. **A SELECT without the setting returns the escaped keys** (`{"a%2Eb":1,"o":{"k%2Ev":true}}`). |
| Literal `%2E` in a key, with escaping | Not injective: `{"a%2Eb":1}` reads back as `{"a.b":1}`, and `{"a%2Eb":1,"a.b":2}` is a duplicate-path error. |
| Duplicate key `{"k":1,"k":2}` (see [S4.md](S4.md) ruling 3) | Rejected by default (whole batch). With `type_json_skip_duplicated_paths = 1`, the first one wins (`{"k":1}`), and the same applies to `a.b` against nested `a.b` without escaping. |

Answer to the 02 §7.2 `[verify]`: **use `json_type_escape_dots_in_keys = 1`** on the batcher's insert settings, and on every read that returns `properties` as JSON (the query layer, KetQL, exports). The edge-side `a\.b` rewrite fallback is not needed. Also recommended:
- **Set `type_json_skip_duplicated_paths = 1` on the events insert.** One bad row must not fail a 100k-row batch. The NIF already keeps the first write for top-level keys (S4 ruling 3), and this setting matches that for the nested and `%2E` cases the NIF does not see. Whether CH reports the skipped paths anywhere (for an ingestion warning) was not checked.
- The query layer translates a user path `a.b` as a literal key to ``properties.`a%2Eb` ``. A literal `%2E` in an SDK key is lossy, so the SDK spec (#19) should reject or rewrite `%` in property keys.

## Deferred measurements

Run once at the end of M0 on the reference node (4 vCPU / 8 GB, OD-39), in a single-node CH container (as above, or the dev CH with `KET_SPIKE_CH_PORT=18123` if nothing else runs on it):

```sh
cd server && KET_SPIKE_CH_PORT=19800 mix run --no-start bench/s_i1_dict.exs 5000000 300000000   # Windows: scripts/dmix run --no-start ...
cd server && KET_SPIKE_CH_PORT=19800 mix run --no-start bench/s_i3_json_insert.exs 10000000
```

`bench/s_i1_dict.exs [OVERRIDES] [EVENTS]` (defaults 5M, 300M) generates 4 envs with every person merged, so half of each person's events carry the anonymous id. For each layout it prints:

| Output | Checks |
|---|---|
| `bytes_allocated`, B/key, full load ms (`SYSTEM RELOAD`) | **≤ 600 MB** (02 §18) and **≤ 512 MiB** (02 §8 budget, `KET_CH_OVERRIDE_DICT_MAX_BYTES` default) |
| incremental refresh duration after 1 % of the keys get new versions | the cost of the view `GROUP BY` on every refresh (recorded, no threshold) |
| `uniq(user_id)` against `uniq(ket_canon(user_id))` over all events, median of 5, wall time and CPU time from `system.query_log` | **≤ 30 ns/row CPU** (the 02 §10.8 estimate is 10–30 ns) |

The S-I1 "Q3 with `ket_canon` within budget" criterion itself belongs to `bench/query_fixtures` Q3 (02 §16), which does not exist yet. This script gives the per-row cost that Q3 will add.

`bench/s_i3_json_insert.exs [ROWS]` (default 10M) pre-encodes up to 10 distinct 100k-row RowBinary blocks. It uses 16 columns: properties are the KPK web fixture's context plus properties as JSON text, about 620 B/row. It inserts them with 4 concurrent connections (the `Ket.CH.Write` pool size), with `input_format_binary_read_json_as_string = 1`, `json_type_escape_dots_in_keys = 1` and `insert_deduplicate = 0` (the blocks repeat), and prints rows/s plus batch p50/p99. Checks: **≥ 500k rows/s** (S-I3), and **batch p99 ≤ 1 s at ≥ 150k rows/s** (I7). Encoding is outside the timed part because the edge pays it.

Smoke runs (`s_i1_dict.exs 2000 20000`, `s_i3_json_insert.exs 200000`, both on a Windows Docker VM shared with the 3-replica cluster) proved the scripts work. Their numbers were discarded.

## Fallbacks

- **S-I1**, in order: (1) the view source above with a longer `LIFETIME`; (2) the plan's fallback, a `QUERY` source with `argMax … GROUP BY` and a full reload every 60 s (no `UPDATE_FIELD`, because it cannot combine with `QUERY`); (3) a 30-day window (02 §8 risks: 90 → 30 → 7 days, with the squash twice daily). If memory is over budget, the layout is the lever (`HASHED_ARRAY` = `ComplexHashedArray` against `COMPLEX_KEY_HASHED`). `SHARDS` is unavailable with incremental refresh.
- **S-I3**: if the insert rate or p99 misses, first try larger blocks and more concurrent inserts and check `max_dynamic_paths`. Then fall back to `properties Map(LowCardinality(String), String)` (values JSON-encoded) plus typed side columns for the hot paths, which also removes the dot and duplicate-path issues. The Map variant was not built or measured here.

## Unverified

- All numbers (memory, refresh cost, ns/row, insert rate).
- Dictionary behaviour on the 3-replica cluster: each replica loads its own copy from its local view. That should be equivalent, but it was not run there.
- Behaviour across CH versions newer than 25.8 (dictionary row order, the escaping setting's output form).
