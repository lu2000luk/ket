# Query builder and agent help

The SQL page (`/sql`) has two tabs: **Builder**, a no-code editor over every table the SQL editor exposes, and
**SQL**, the KetQL / raw SQL editor. The builder writes the same KetQL you would type, so it runs on ClickHouse,
DuckDB and Doris with the editor's isolation, and you can switch between the tabs at any time. The Ket agent helps
in both. Plan: `docs/plan/15-insight-charts-views-and-export.md` §7 and §8.

## Building a query

A new builder query starts from `events`, "last 7 days", a count per day sorted by day, limit 100. Each part is a
row of chips; click a chip to edit it in a popover (changes apply as you type), or use `+` to add one.

| Row | What it does |
|---|---|
| Source | the table: `events`, `users`, `sessions`, `groups`, `crashes`, `feedback`, `ai_requests`, `flag_exposures`, `cohort_members`, `heatmap_points`, `otel_*`, … Changing it starts over on that source. |
| Join | a known relation (below); no free join conditions |
| Columns | fields of the source and its joins, or a formula |
| Filter | type-aware conditions, nested "all"/"any" groups up to 3 deep |
| Summarize | measures, group-by fields and a time bucket |
| Sort, Limit | by any output name; limit up to 10 000 |

Fields come from `sql.schema`, with a type icon and the property's description: event properties on sources that
have `properties`, user properties once "their user" is joined or read, session columns once "their session" is.

### Filters by type

| Type | Operators (`op`) |
|---|---|
| text | `eq neq contains not_contains starts_with ends_with regex in nin is_set is_not_set` (`contains` ignores case) |
| number | `eq neq gt gte lt lte between in nin is_set is_not_set` |
| date/time | `in_last` (`{n, unit}`), `between`, `before`, `after`, `on`, `this` (day/week/month/year), `in_range` (the dashboard range), `is_set`, `is_not_set` |
| boolean | `is_true is_false is_set is_not_set` |
| array | `has has_any is_set is_not_set` |
| ids | `eq neq in nin is_set is_not_set` (prefixed ids work as shown) |
| user | `in_cohort not_in_cohort` |

Absolute times are UTC; `on`, `this` and time buckets take an optional zone. A condition
`{"op": "dashboard_filters"}` applies the dashboard's filters when the query is a tile.

### Measures

`count`, distinct count (`uniq`), `sum avg min max median p75 p90 p95 p99`, count with a condition (`count_if`);
time buckets from minute to year in an optional zone; `having` conditions on measures.

### Formulas

A computed column: arithmetic, comparisons, `if`, `coalesce`, `round floor ceil abs`, `lower upper trim concat
substring length`, `toDate`, date parts (`year month day weekday hour`), `dateDiff`, `extract` (a regex group).
Insert functions from the palette and fields from "Insert field". Anything outside that list is shown as an error
inside the formula editor. A bare property reads as text; in arithmetic it reads as a number.

### Relations

| Choice | From | Gives |
|---|---|---|
| their user | events, sessions, crashes, feedback, ai_requests, flag_exposures | `user.properties.*` |
| their session | events | `session.*` |
| their events (aggregated) | users, sessions | a per-user/per-session measure, optionally within the last N days |
| their crashes / feedback / AI requests (aggregated) | users | the same |
| the conversation | ai_requests | a measure over the requests of the same conversation |

A user with no matching rows reads NULL from an aggregated join on every backend. "Their group" is not offered in
the builder (there is no group property list to pick from); a query that already uses `groups.*` keeps its chips.

### Limits

8 joins, 50 columns, 100 conditions, depth 3, 20 measures, 10 group keys, 20 having rows, 10 sort keys, 1 000
values in a list, formulas ≤ 2 000 bytes, limit ≤ 10 000.

## Preview, run, save

Every change cancels the preview in flight and, after 400 ms, builds the query and estimates it; above a billion
rows read the preview waits for "Run anyway". The preview runs with `LIMIT` at most 100. **Run full query**
(⌘/Ctrl+Enter anywhere in the builder) runs it as built. The result panel is the editor's: Table, Chart (picked
for the result's shape: a time bucket → line, one group and one measure → bar list, one number → number), the
dialect SQL. Save as an SQL insight (the builder state is saved with it, so it reopens in the Builder tab), add to
a dashboard, or export (see [Exporting](exporting.md)).

Half-made rows stay on screen but are left out of the query until they are complete.

## Switching to SQL and back

- **Builder → SQL**: always works; the SQL tab opens on the canonical KetQL (one clause per line).
- **SQL → Builder**: if the text is still what the builder wrote, the state stays. Otherwise Ket reads the KetQL
  back. A query the builder cannot hold (window functions, `WITH`, `UNION`, subqueries in `FROM`, `LIKE`, `CASE`,
  `DISTINCT`, aliases, `JOIN … ON`, functions outside the formula list, raw dialect SQL, …) opens read-only with the
  first reason ("Line 3, column 8: uses a window function"), **Edit in SQL** and **Start a new builder query**.
- A saved insight keeps its builder state only while the state still prints its query; an edit in the SQL tab
  re-derives it or drops it.

## Keyboard

Tab reaches every row; pickers filter as you type. `+` opens the add menu of the focused section or group;
Backspace or Delete on a chip removes it. ⌘K lists "Builder: add filter / columns / summarize / sort", "run full
query" and "open in SQL". A live region announces "Preview: n rows" after each run.

## Permissions

The builder is a client of the SQL Ops: `sql:read` to open it; results and value suggestions need `pii:read` as raw
SQL does. Runs are audited `read:sql.query` and kept in the SQL history.

## Agent help

### Assist (one call, no conversation)

In the SQL tab the toolbar's **Assist** menu offers Write, Explain (the selection, or the whole query), Optimize and
Convert to KetQL / ClickHouse / DuckDB / Doris; a run error gets **Fix**. In the Builder tab the **Ask** bar turns a
sentence ("purchases per country last month") into builder rows.

Every answer shows as a diff (a line diff for text; added, removed and changed rows for the builder) with Apply /
Dismiss. Apply replaces the text as one undoable edit; nothing runs or saves. Before you see it, Ket checks the
query (translate and estimate, as you) with one repair attempt; a query still invalid is never shown. When the
answer is unsure or invalid, "Continue in the agent panel" opens a conversation seeded with your request and the
attempt.

Needs `sql:read` and `agent:read`; 30 calls a minute per member; audited `read:sql.assist`.

### In the agent panel

Open the side panel (⌘J) on the SQL page: every message carries the editor (query, dialect, selection, last error,
last result's columns and row count) or the builder (state, generated KetQL, error). The agent can read the schema,
look up values, translate, estimate and run read-only queries as you, and proposes changes as a card with the diff:
**Accept into editor** replaces the editor text or the builder state (switching tabs if needed); Reject asks for a
reason the agent sees. Nothing is saved or run by accepting. Deciding a card needs `agent:write`. Saving as an
insight, adding to a dashboard or scheduling stay ordinary approval proposals.

## API and MCP

| Op | REST | MCP | Does |
|---|---|---|---|
| `sql.build` | `POST /api/v1/environments/:env_id/sql/build` | `sql_build` | builder `state` (+ `variables`) → canonical KetQL, the dialect SQL, the normalized state and the source's relations |
| `sql.unbuild` | `POST /api/v1/environments/:env_id/sql/unbuild` | `sql_unbuild` | KetQL → state, or `{fits: false, reasons: [{line, column, position, message}]}` |
| `sql.assist` | `POST /api/v1/environments/:env_id/sql/assist` | `sql_assist` | `task` `write`, `explain`, `fix`, `optimize`, `convert`; `target` `editor` or `builder` |
| `sql.query` | `POST /api/v1/environments/:env_id/sql` | `sql_query` | runs the KetQL |

```sh
curl -X POST -H "authorization: Bearer $KET_TOKEN" -H 'content-type: application/json' \
  "$KET_URL/api/v1/environments/$ENV/sql/build" -d '{
    "state": {
      "source": "events",
      "filters": {"all": [{"ref": "events.event", "op": "eq", "value": "purchase"},
                          {"ref": "events.timestamp", "op": "in_last", "value": {"n": 30, "unit": "day"}}]},
      "summarize": {"measures": [{"fn": "uniq", "ref": "events.user_id", "as": "Buyers"}],
                    "bucket": {"ref": "events.timestamp", "unit": "day"}},
      "limit": 100
    }}'
```

`sql.build` and `sql.unbuild` return text only and need `sql:read`. `sql.build`'s description documents the full
state format.
