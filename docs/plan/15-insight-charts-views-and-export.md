# 15 — Time heatmaps, custom views, export and the visual query builder

Status: v1 plan · 2026-11-30. Owner ruling R-33 (10-decisions Part 2). Roadmap track **I** (09, #280–#297). This file is binding for the `time_heatmap` insight kind, the extra share/target vizzes, the customizable area views built on dashboards, file export of insights, dashboards and report runs, the visual query builder and the agent help in the SQL editor and the builder. Where it disagrees with 02 §10.2, §10.7, §10.9, §12.2, 07 §5.10 or 08 §2.2, §2.5, §2.14, §13, this file wins; those sections point here.

Why a new file: the requests share one model (an insight or KetQL spec drawn as a tile, rendered on screen and on the server, built without code or with the agent) and touch 02, 03, 07, 08 and 11 at once. Writing them into five plans would split one design across them.

## 1. Goals and non-goals

Goals

- **G1 Time heatmap.** Any event series, OTel metric (once #237 lands) or SQL result drawn as a weekday × hour punch card, a day-of-month × hour grid, a date × hour grid or a calendar, with marginal totals, segment toggles ("All traffic | Bots"), the project's or the viewer's time zone, a one-line summary ("Busiest on Mon around 16, in your time zone"), on ClickHouse, DuckDB and Doris.
- **G2 Custom views.** The env Overview and the area overviews (web analytics, AI, AI spend, revenue, reliability, releases, feedback, experiments, flags) become dashboards made of insight tiles and built-in widgets. Ket ships the default layouts; admins change them for the project, members keep a personal variant, anyone resets; any dashboard can be pinned to the sidebar for everyone.
- **G3 Export.** Any insight, dashboard tile, dashboard and report run as CSV, XLSX, PNG or PDF, from the dashboard, the REST API, MCP and scripts, with PII rules, row limits and a sensitive-read audit row.
- **G4 Visual query builder.** A no-code builder over every table the SQL editor exposes (sources, columns with typed properties, type-aware filters, aggregations with group-by and time buckets, known relations as plain choices, sort, limit, formulas, live preview and chart) that writes the same KetQL as the editor, switches both ways with it, and saves as an insight or tile.
- **G5 Agent help with queries.** In the SQL editor and the builder: write from a description, explain, fix an error, optimize, convert dialects, sentence → builder state; answers arrive as diffs the member accepts or rejects, read-only by default.

Non-goals

- No pixel-identical server copy of the on-screen uPlot canvas: the server renders the same spec with the same tokens through ECharts (§6.2).
- No headless browser in the image (Chromium would break the single-container DuckDB install and the single-file binaries, R-25).
- No box plot, scatter, world map or small multiples in this track (§4 lists them as options).
- No free join conditions in the builder (only the known relations of §7.3) and no write statements anywhere.
- No free-form pixel layout: tiles keep the ordered 12-column flow of the as-built dashboards (02 §10.9).
- No benchmarks run by agents (owner rule); budgets get harnesses only.

## 2. What exists today

| Piece | Where | Used here for |
|---|---|---|
| The screenshot card ("When traffic arrives", "Busiest on …", "Flagged and blocked") | **not in Ket**: no string, component or Op matches; the Italian day names (lun … dom) suggest another product's UI. The closest Ket concepts are bots (`is_bot`, ingest bot policy) and blocked AI requests | the target look of §3.9 |
| Insight kinds `trends funnel retention funnel_correlation stickiness lifecycle paths` + `sql` | `Ket.Query.Vocab.kinds/0`, `Ket.Query.*`, `insights.query`/`insights.run` | the new kind joins them |
| Click/scroll `heatmap` (page heatmaps) | 02 §10.3, `heatmap_points` | unrelated; the new kind is named `time_heatmap` to keep them apart |
| Charts | `apps/web/src/components/charts`: `TimeSeries` (uPlot), `Bars`, `Funnel`, `RetentionGrid` (the retention heatmap), `Sankey` (ECharts, lazy), `Sparkline`, `BarList`, `ChartFrame` | `TimeHeatmap` is added beside them |
| Viz types | `viz.type` `line area bar stacked number table` (02 §10.9); UiBlock `pie` in transforms only | §4 adds `pie donut treemap gauge bar_list time_heatmap` |
| Dashboards | `Ket.Insights.Dashboards` (`dsh_`, ≤ 50 tiles `insight text stat view`, `w` 1–12, `h` 1–8, variables), Ops `dashboards.*`, the 12-column page with S/M/L/full and move earlier/later | views are dashboards rows (§5) |
| Overview pages | `/` (KPI strip, one chart, top events, top issues, activity; widgets hidden without permission), `/web` (`insights.web`), `/ai/spend`, `/releases`, `/revenue`; `/ai` is in the page map but not built | become views (§5.2) |
| Pins | `ket:nav:pins:<member>:<project>` in localStorage (any page, per browser) | kept; shared pins added (§5.7) |
| Export | `ChartFrame` client CSV; `sql.download` (CSV/JSON ≤ 99 999 rows, 16 MiB, audited `read:sql.download`); `exports.create` ad-hoc (`exr_`, CSV/JSON/Parquet to `Ket.Storage`, 7 days, `exports.download`); `cohorts.export`; report runs freeze results, **no chart images** (R-20, Later #190) | §6 builds on the ad-hoc export store and replaces the client CSV |
| SQL editor | `/sql`: Monaco with KetQL/raw dialects, `sql.schema` completion, schema browser with `sql.column_values`, `sql.estimate`, `sql.translate`, async runs, history, CSV/JSON download, params, viz picker (`sql-chart.tsx`), save as SQL insight; error markers from `details.line/column` | the visual builder is a second tab on it (§7) |
| Agent | side panel (07 §5), `insights.ask` NL → InsightSpec fast path (#113), SQL + transform path with result blocks and proposals (#156), helpers with a `workspace` for the scratchpad and the script editor (08 §13, #174), recorded-fixture evals | §8 adds the SQL editor and builder workspaces |
| Renderer | none on the server; workerd sandbox pool (`KET_SCRIPTS_SANDBOX_PROCS`) runs capability-free transforms | the render worker runs there (§6.3) |

## 3. Time heatmap insight (`kind: time_heatmap`)

### 3.1 Spec

```jsonc
{
  "kind": "time_heatmap",
  "date_range": { "from": "-28d", "to": null },
  "series": [ { "event": "$any", "math": "total" } ],          // exactly one series; "$any" = every event (also valid in trends)
  "filters": [], "exclude_bots": true, "exclude_test_accounts": true,
  "time_heatmap": {
    "axes": "weekday_hour",          // | "monthday_hour" | "date_hour" | "calendar"
    "aggregate": "sum",              // | "average" (per occurrence of the cell, §3.2)
    "timezone": "viewer",            // | "project" (default) | an IANA name
    "week_start": "locale",          // | "monday" | "sunday" | "saturday"
    "scale": "sqrt",                 // colour scale: | "linear" | "log"
    "marginals": true, "summary": true,
    "segments": [                    // ≤ 6; the first is selected by default; none = one implicit segment
      { "key": "all",  "label": "All traffic" },
      { "key": "bots", "label": "Bots", "bots": "only", "filters": [] }
    ]
  }
}
```

| `axes` | Rows × columns | Cell | Range limit |
|---|---|---|---|
| `weekday_hour` (punch card) | 7 weekdays × 24 hours | all occurrences of that weekday and hour | any |
| `monthday_hour` | 31 days of month × 24 hours | all occurrences of that day of month and hour | any |
| `date_hour` | dates × 24 hours | one hour | ≤ 92 days (2 208 cells) |
| `calendar` | weeks (columns) × 7 weekdays (rows), GitHub style | one day | ≤ 3 years (1 096 cells) |

The viewer time zone comes from the client (`Intl.DateTimeFormat().resolvedOptions().timeZone`) as `date_range.timezone` when `timezone` is `viewer`; the server echoes the zone it used in `meta.timezone`. A share-link viewer, a report and an API call without a zone get the project's.

### 3.2 Measures and aggregation

`math`: `total`, `unique_users`, `unique_sessions`, and `sum avg min max median p90 p95 p99` of a numeric property (`prop`); `dau wau mau per_user_avg first_time` are rejected (`invalid_input`, they have no meaning per cell). Series filters, global filters, cohorts and test-account exclusion work as in trends. Sources: events (any event, `$any`), the OTel metric source of 12 §6.4 once #237 lands (`source: "otel_metric"`), and SQL insights (§3.8).

- `sum`: the measure over every event that falls in the cell. Uniques are distinct counts over the cell, never sums of per-day counts.
- `average`: the measure per occurrence of the cell (per Monday 16:00 in the range), so a range with five Mondays and four Sundays compares fairly. The denominator is the number of occurrences in the range and zone, computed by Ket from the bounds (empty hours count as 0), not from the rows. Uniques average the per-occurrence distinct counts.

### 3.3 Segments

A segment is a named set of extra filters plus `bots` (`exclude` default, `include`, `only`). All segments are computed in **one scan**: each becomes a conditional aggregate column (`countIf(cond_k)`, `uniqIf(user, cond_k)`, …), so switching the toggle never re-queries. The base WHERE keeps bots when any segment wants them. Ket's default overview tile uses "All traffic | Bots"; the AI view uses "All requests | Errors and blocked" over `ai_requests` (a SQL tile, §3.8). Segments replace breakdowns for this kind (`breakdown` is rejected).

### 3.4 Time zone, week start, locale

- Rows follow the viewer's locale: day names from `Intl.DateTimeFormat(locale, {weekday: "short"})`, the first day from `Intl.Locale#getWeekInfo().firstDay` (fallback Monday, R-12), the weekend from `weekInfo.weekend` (fallback Saturday/Sunday); `week_start` overrides the first day. The server always returns ISO weekdays (1 = Monday … 7 = Sunday); rotation is display only.
- Hours use the locale's hour cycle (`16` or `4 PM`), axis ticks every 6 hours as in the screenshot.
- DST: buckets come from the zone's wall clock, so a spring-forward day has no 02:00 cell occurrence (the `average` denominator knows) and a fall-back day counts 01:00 twice.

### 3.5 Result

```jsonc
{
  "kind": "time_heatmap",
  "axes": "weekday_hour",
  "rows": [1, 2, 3, 4, 5, 6, 7], "cols": [0, 1, "…", 23],     // calendar: dates (rows = weekdays, cols = ISO week starts)
  "segments": [
    { "key": "all", "label": "All traffic",
      "cells": [[1, 16, 4], [1, 17, 3]],                        // [row, col, value]; zero cells left out
      "row_totals": [[1, 7]], "col_totals": [[16, 4], [17, 3]], "total": 7,
      "summary": { "kind": "peak", "row": 1, "col": 16, "value": 4, "share": 0.57, "band": [16, 17] } }
  ],
  "meta": { "timezone": "Europe/Rome", "timezone_source": "viewer", "aggregate": "sum", "rollup": false, "cached": false }
}
```

Marginals are computed in the same statement with `GROUPING SETS ((row, col), (row), (col), ())`, so the row and column totals of uniques are distinct counts too.

### 3.6 Summary line

The server returns facts, the client and the render worker phrase them in the viewer's locale (message keys, numbers and day names through `Intl`). Rules, in order, tested on fixtures:

| `summary.kind` | When | Text (en) |
|---|---|---|
| `sparse` | total < 20, or fewer than 5 non-zero cells | "Not enough data yet" |
| `flat` | the largest cell ≤ 1.5 × the mean of non-zero cells | "Spread evenly across the week" |
| `weekday_band` | the locale's weekdays hold ≥ 85 % of the total and their peak hours fall in one 1–4 h band | "Busiest on weekdays between 9 and 12" |
| `weekend` | the locale's weekend holds ≥ 60 % | "Busiest on weekends around 11" |
| `peak` | otherwise | "Busiest on Mon around 16" (band of ≥ 3 hours: "between 14 and 17") |
| `peak_day` | `calendar` / `date_hour` | "Busiest on 3 Nov" (`date_hour`: "… around 16") |

The band is the run of consecutive hours (wrapping midnight, ≤ 4) around the peak hour whose cells reach ≥ 70 % of the peak. Suffix: ", in your time zone" when the zone came from the viewer; ", Europe/Rome time" when the project zone differs from the viewer's; nothing when they match.

### 3.7 Compilation and parity (`Ket.Query.TimeHeatmap`)

ClickHouse, `weekday_hour`, `sum`, two segments:

```sql
SELECT toDayOfWeek(ts, 0, {tz:String}) AS r,          -- ISO: 1 = Monday
       toHour(ts, {tz:String})        AS c,
       countIf(is_bot = 0)            AS s0,           -- "All traffic"
       countIf(is_bot = 1)            AS s1,           -- "Bots"
       grouping(r, c)                 AS g             -- 0 cell, 1 row total, 2 column total, 3 grand total
FROM ket.events
WHERE env_id = {env:UUID} AND ts >= {from:DateTime64(3)} AND ts < {to:DateTime64(3)}
GROUP BY GROUPING SETS ((r, c), (r), (c), ())
SETTINGS group_by_use_nulls = 1, log_comment = {lc:String}
```

`average` wraps an inner `GROUP BY toStartOfHour(ts, tz)` (or `toDate` for `calendar`) and divides the outer sums by the Elixir-computed occurrence counts. `unique_users` uses `uniqIf(ket_canon(user_id), cond)`; property maths use the 02 §10.3 maths with `-If`.

| Piece | ClickHouse | DuckDB | Doris |
|---|---|---|---|
| ISO weekday | `toDayOfWeek(ts, 0, tz)` | `isodow(timezone(tz, ts))` | `(dayofweek(convert_tz(ts, 'UTC', tz)) + 5) % 7 + 1` |
| hour / day of month / date | `toHour(ts, tz)`, `toDayOfMonth(ts, tz)`, `toDate(ts, tz)` | `hour(…)`, `day(…)`, `CAST(timezone(tz, ts) AS DATE)` | `hour(…)`, `dayofmonth(…)`, `date(convert_tz(…))` |
| grouping sets + marker | `GROUPING SETS`, `grouping()`, `group_by_use_nulls = 1` | `GROUPING SETS`, `GROUPING()` | `GROUPING SETS`, `GROUPING_ID()` |
| conditional aggregates | `countIf`, `uniqIf`, `sumIf`, `quantileIf` | `FILTER (WHERE …)` | `CASE` forms (11 §4.3) |

Planner: `event_hourly` (02 §7.5) serves `math: total` with only event filters, bots excluded and no segment filters, **when the zone's offset is a whole hour for the whole range** (the UTC hour buckets then map exactly to local hours; Asia/Kolkata, Asia/Kathmandu or Australia/Adelaide read raw events). DuckDB reads its exploded rollup and Doris its aggregate table the same way (11 §7.3, §7.4). Sampling follows 02 §10.4 (`meta.sampled`, values scaled). The cache key includes the zone and the week start is not part of it (display only).

**As built (#280).** `Ket.Query.TimeHeatmap` compiles, `Ket.Insights.TimeHeatmap` shapes; the differences from the text above:

- The grouping sets are written `GROUP BY CUBE(r, c)` (the same sets `(r, c), (r), (c), ()` on all three dialects; the Doris rewrite reads a bare `(r, c)` as a tuple) over an inner `SELECT` that projects `r`, `c`, the measure input and one boolean column per segment; a rolled-up key is NULL (ClickHouse `group_by_use_nulls = 1`), so no `grouping()` marker is needed.
- Keys are integers everywhere: `date_hour` rows are the local day number, `calendar` columns the ISO week index `(day number + 3) div 7`; the shaper returns them as ISO dates (`calendar` columns are the weeks' Mondays). DuckDB gained `toHour`, `toDayOfMonth`, `toDayOfWeek` macros in `priv/duckdb/compat.sql`; Doris already rewrote them.
- `average`: the inner query groups per occurrence key (`intDiv(epoch + s, 3600)`, `s` the zone's sub-hour offset at the range start, so a +05:30 hour or a fall-back 01:00 is one key each; the local day for `calendar`), an occurrence without a matching event is 0. Cells divide by their occurrences; row, column and grand totals divide by the local days they span ("per day"). The range and the occurrences are resolved in Elixir (`bounds/1`, `occurrences/4`) the way `Range.with_sql/4` resolves them in the database.
- `timezone` default `project` ignores `date_range.timezone`; `viewer` takes it (falling back to the project's); an IANA name is fixed. `meta` carries `timezone`, `timezone_source` (`viewer`, `project`, `zone`), `project_timezone`, `aggregate`, `plans`, `rollup`, `sampled`.
- Added: `time_heatmap.weekend` (ISO days, default `[6, 7]`): the client sends its locale's weekend so the `weekday_band`/`weekend` rules match the viewer's week. Summary facts: `band` is the first and last hour (inclusive); `peak_day` carries `date` (and `col` for `date_hour`, the busiest day's busiest hour), `weekend` carries `col` and `share`. The `sparse` threshold reads events (the per-day `average` total times the days).
- Explicit `sampling` works for `total`/`sum` (scaled); automatic sampling does not apply to the kind. `compare`, `formula` and `breakdown` are rejected. Series event `$any` also works in trends (raw and `event_hourly`), and the auto-sampling estimate then reads every event.

### 3.8 SQL insights and other sources

A SQL insight (02 §10.9) gets `viz: {"type": "time_heatmap", "axes": "weekday_hour", "row": "dow", "col": "hour", "value": "n", "segment": "kind"?}` and returns those columns; KetQL gains `{tz}` (the viewer or project zone, bound like `{date_from}`) so `toDayOfWeek(timestamp, 0, {tz})` works on every dialect's translation. Marginals and the summary are then computed by Ket from the cells (sums; the builder says so for distinct counts). This covers `ai_requests`, `crashes`, `feedback`, `otel_*` and any table in `ket_sql`.

**As built (#280).** KetQL `{tz}` binds `variables.tz`, else the project's zone (the SQL Ops pass it), else UTC. `insights.run` of a SQL insight whose `viz.type` is `time_heatmap` adds `time_heatmap` to the SQL result: the §3.5 shape from the `row`/`col`/`value`/`segment` columns (optional `axes`, `weekend`), with summed totals and the summary (`calendar` SQL results get none: their keys are free text).

### 3.9 Chart (`components/charts/time-heatmap.tsx`)

Built in SVG (≤ 2 208 cells), inside `ChartFrame` like every chart.

- **Layout** (the screenshot): title top-left, the segment `SegmentedControl` top-right (selection in `?seg.<tileId>=` on dashboards, in the AST's display state in the builder), the grid with day labels left, hour ticks below (0, 6, 12, 18), column-total bars above the grid aligned to the cells (zero → no bar), row totals right as numbers (zero → blank), the summary line in the frame's footer above the time-zone line. Square cells, 3 px gaps, radius 3, cell size `(width − labels − marginal) / columns` clamped to 10–28 px; `date_hour` scrolls vertically inside the tile with sticky hour ticks.
- **Colour**: empty cells use `--muted`; non-zero cells mix `--chart-1` from 22 % to 100 % over the `scale` of value/max in OKLCH, so every theme triple (DESIGN.md "Theming") gets its own ramp; the peak step is ≥ 3:1 against empty cells in light and dark; a "Less ▢▢▢▢ More" legend with the min and max values; marginal bars use `--chart-1` at 45 %, the hovered row/column at 100 %.
- **Hover and keyboard**: a tooltip on the popover surface (`Mon 16:00–17:00 · 4 events · 57 % of Monday · Europe/Rome`); the hovered cell's column bar and row total highlight. The grid is `role="grid"` with roving focus (arrows, Home/End, PageUp/PageDown), each cell's accessible name is its tooltip text, the summary is on `aria-describedby`, and "View as table" shows rows × hours with totals.
- **Narrow**: below 480 px of tile width the grid transposes (hours as rows, days as columns) and the marginals swap; below 300 px marginals hide. Reduced motion changes nothing (no motion is used).
- **Tiles**: an `insight`/`query` tile draws the chart at its size; a `stat` tile of this kind shows the summary line and the peak cell's value.

**As built (#281).** `components/charts/time-heatmap.tsx` draws the grid; the display model is pure in `lib/insights/time-heatmap.ts` (week info, rotation, labels, colour level, cell text, summary phrasing), fixtures for every summary rule and grid in `time-heatmap.fixtures.ts` (Vitest and the screenshot harness). Differences from the text above:

- Three stacked SVGs (column bars, the grid with row labels and totals, hour ticks) inside one sideways scroll pane; the grid part scrolls vertically above 31 rows, so the ticks stay in view (the "sticky" ticks). The tooltip sits outside the scroll panes.
- Colours mix in OKLab (`color-mix(in oklab, …)`), as `HeatGrid` does: `--muted` is achromatic, and an OKLCH mix with a hue of 0 detours through red.
- Locale: UI text stays English (`t()`, R-12); the week's first day, weekend and the hour cycle come from `navigator.language` (`Intl.Locale#getWeekInfo`, fallback Monday and Sat/Sun). The client sends that weekend as `time_heatmap.weekend` when it is not Sat/Sun, and the viewer zone as `date_range.timezone`, both at send time only (`withViewer`), never into the saved AST or `?q=`.
- Calendars are re-bucketed into the display week (a Sunday-first locale gets Sunday columns from the server's ISO weeks); the table view reads weeks × weekdays.
- Transposition below 480 px applies to `weekday_hour`, `monthday_hour` and `calendar`, and only once the columns would drop under the 10 px cell (a 470 px punch card keeps its 24 columns); `date_hour` is already dates × hours (tall, narrow). In a tile the cells also shrink (to 10 px) to fit the tile's height; rows that still do not fit scroll inside the grid, and tick labels that would overlap are skipped.
- Tooltip units: "events", "users" or "sessions" for the counting maths, the number alone for property maths and SQL values. Keyboard: arrows, Home/End (Ctrl for the grid's corners), PageUp/PageDown (first/last row), Escape hides the tooltip; the focused cell gets a 2 px ring stroke.
- The SQL editor's browser-bucketed `time_heatmap` viz (`x` timestamp, optional `y`) draws through the same component, with peak facts computed in the browser (`peakFacts`: sparse, else peak and band); a saved SQL insight's server shape (`insights.run` `time_heatmap`) is drawn as is.
- Dashboards keep a tile's segment in `?seg.<tileId>=` (the dashboard route keeps `seg.*` keys); other pages keep it in the tile's state. A `stat` tile shows the first segment's peak cell value with the summary line as its footer.

### 3.10 Builder

A "Time heatmap" kind tab: one series row (`Any event` first in the event picker, measure), axes, aggregate (Total / Average per occurrence), time zone (Project / Viewer / pick), week start (Locale / Monday / Sunday / Saturday), colour scale, segments (name + filters + bots, "Add bots segment" preset, ≤ 6, drag to reorder), marginals and summary switches. The AST stays in `?q=` as for every kind.

**As built (#281).** The kind is an entry of the builder's kind menu (`KINDS`), its options in `components/insights/time-heatmap-options.tsx`. The series editor offers `$any` first and only the maths of §3.2; `interval` is never sent. A picked zone is free text with the `Intl.supportedValuesOf("timeZone")` suggestions. Segments reorder by drag handle or arrow keys (`useReorder`); "Add bots segment" adds "All traffic" first when the list is empty and hides once a bots-only segment exists. The builder flags a `date_hour` range over 92 days and a `calendar` over 3 years before running.

## 4. Other chart types

Added (viz only on results the queries already return, drawn by ECharts in the lazy chunk the sankey already loads, and by the same option builders on the server, §6.3):

| `viz.type` | Kinds | Draws |
|---|---|---|
| `pie`, `donut` | trends with a breakdown, SQL (label + value) | each breakdown value's share of the range total (≤ 12 slices + "Other") |
| `treemap` | trends with a breakdown, SQL (path columns + value) | the same shares as nested rectangles; SQL may give 2 levels |
| `gauge` | trends `number`, SQL first number | the value against `viz.target` (and optional `viz.min`, `viz.bands`) |
| `bar_list` | trends with a breakdown, SQL | the `BarList` of the dashboards and web pages as an insight viz |
| `time_heatmap` | `time_heatmap`, SQL | §3.9 |

As built (#282): SQL results got every viz above in the SQL chart (`sql-chart.tsx`, merge 01152cee). Trends insights draw `pie`, `donut`, `treemap`, `gauge` and `bar_list` by turning the result into a small SQL-shaped table (series · breakdown value → its range total, the formula's when set) and drawing it with the same SQL chart (`components/insights/share-viz.tsx`), so both share the option builders, the largest-first order and the "Other" rule (pie/donut 12 slices by default, `viz.limit` sets top N for every share viz). A treemap of several series with a breakdown nests the breakdown values under their series. `gauge` takes the first total; `viz.target` is a tick on the arc (and rounds the default range up), `viz.bands` is `[{to, tone: good|warn|bad}]`, each band colouring the arc up to `to` in the success/warning/destructive tokens, and the value's band colours the progress arc; SQL gauges take the same fields. The builder's viz picker lists them with an options popover (top N, or range/target/bands); tiles, shared views and frozen report runs draw them; a tile's ⋯ menu has "View as table" (for SQL tiles too). The server stores `viz` as given (no new validation); the `insights.create/update` query schema lists the viz types.

Options not added (each needs a new query shape; a later row if the owner wants them): **box plot** (per-bucket min/p25/median/p75/max of a property; trends would gain a `box` math), **scatter** (two measures per breakdown value or per user, server-sampled ≤ 20k points, 08 §2.2), **world map** (`GeoMap` still lacks pinned world geometry, 08 §2.2), **small multiples** (one mini chart per breakdown value). The calendar heatmap is the `calendar` axes of §3; the retention heatmap (`RetentionGrid`), sankey (paths) and number-with-sparkline (`stat` tile, `number` viz) exist.

## 5. Custom views

### 5.1 Model: views are dashboards rows

No second system: a view is a `dashboards` row with a `view_key`. Migration (both app-DB dialects, 01 §5):

```sql
ALTER TABLE dashboards ADD COLUMN view_key text;        -- overview | web | ai | ai_spend | revenue | reliability | releases | feedback | experiments | flags; NULL = a normal dashboard
ALTER TABLE dashboards ADD COLUMN owner_id text;        -- mem_…: a member's personal variant of a view, or a private dashboard; NULL = shared
ALTER TABLE dashboards ADD COLUMN base_version integer; -- the Ket default layout version a view row was copied from
ALTER TABLE dashboards ADD COLUMN sidebar text;         -- JSON {"pinned": true, "position": 3, "icon": "chart-line"} on shared rows
CREATE UNIQUE INDEX dashboards_view_key ON dashboards (project_id, view_key, coalesce(owner_id, ''))
  WHERE view_key IS NOT NULL AND deleted_at IS NULL;
```

Views are project level like dashboards; their tiles run in the current env. Private dashboards (`owner_id` set, `view_key` NULL) are listed and readable only by their owner.

Two tile types join `insight text stat view`:

```jsonc
{ "id": "t1", "type": "query", "title": "When traffic arrives", "w": 12, "h": 3,
  "query": { "kind": "time_heatmap", "date_range": {"from": "-28d"}, "series": [{"event": "$any", "math": "total"}],
             "time_heatmap": {"axes": "weekday_hour", "timezone": "viewer",
                              "segments": [{"key": "all", "label": {"msg": "view.segment.all_traffic"}},
                                           {"key": "bots", "label": {"msg": "view.segment.bots"}, "bots": "only"}]}},
  "viz": {"type": "time_heatmap"}, "lock": {"range": "28d"} }
{ "id": "t2", "type": "widget", "widget": "issues.top_unresolved", "config": {"limit": 5}, "w": 6, "h": 3 }
```

- `query`: an inline insight spec (any AST kind, or `{"sql": {...}}` with a viz) so defaults need no saved insights; its menu has "Save as insight" (turns it into an `insight` tile).
- `widget`: a component from the closed **widget catalog** (`Ket.Insights.Widgets`); each entry names its Op(s), the permission, allowed sizes and a config schema. v1 catalog, from today's pages: `kpi` (metric key: `events`, `active_users`, `pageviews`, `visitors`, `sessions`, `bounce_rate`, `session_duration`, `ai_requests`, `ai_spend`, `ai_tokens`, `ai_cache_hit`, `ai_latency_p95`, `ai_error_rate`, `crash_free_users`, `crash_free_sessions`, `open_issues`, `new_issues`, `feedback_score`, `feedback_count`, `mrr`, `arr`, `churn`), `kpi_strip` (KPIs whose selected one drives one large chart, the overview pattern), `events.top`, `issues.top_unresolved`, `releases.health`, `audit.recent`, `onboarding.checklist`, `web.pages`, `web.entry_exit`, `web.sources` (referrers, channels, UTM), `web.devices`, `web.locations`, `web.vitals`, `web.goals`, `web.live`, `ai.spend_by`, `ai.spend_windows`, `ai.errors_by_provider`, `ai.latency`, `ai.top_models`, `feedback.sentiment`, `feedback.recent`, `experiments.running`, `flags.recent_changes`, `flags.stale`, `revenue.movements`.
- Labels in shipped layouts are message keys (`{"msg": …}`) so they follow the viewer's language; a saved copy keeps them until someone edits the text.
- `lock`: a tile may pin `range` and/or `interval` (live visitors: 5 min; the heatmap: 28 days); otherwise dashboard variables apply.
- `action` (as built 2026-12-01, 08 §2.5): a button with a small form that runs a deployed script's `jobs.run:<job>` with the form's values as args (`dashboards.run_action`, `jobs:write`).

### 5.2 Views and default layouts

| `view_key` | Page | Shape | Default layout (v1) |
|---|---|---|---|
| `overview` | `/` | full page | KPI strip (events, active users, AI requests, AI spend, crash-free users) driving one chart; "When traffic arrives" (§5.1 example); top events; top unresolved issues; recent activity; onboarding checklist while incomplete |
| `web` | `/web` | full page | KPI strip (visitors, pageviews, sessions, bounce, duration) and chart; live visitors; pages; entry/exit; sources; devices; locations; vitals; goals; `$pageview` time heatmap by visitors |
| `ai` | `/ai` (new route) | full page | KPI strip (spend, requests, tokens, cache hit, p95 latency, error rate); spend by model; errors by provider; latency; top models; requests time heatmap (SQL over `ai_requests`, "All requests \| Errors and blocked") |
| `ai_spend` | `/ai/spend` | full page | today's spend page split into widgets (windows, spend by alias/model/provider/key/user/app) |
| `revenue` | `/revenue` | full page | MRR/ARR/churn KPIs and chart, movements |
| `reliability` | `/issues` | band above the list | crash-free users and sessions, new issues, regressions |
| `releases` | `/releases` | band | release health, adoption |
| `feedback` | `/feedback` | band | volume, sentiment, score trend |
| `experiments` | `/experiments` | band | running, significant, guardrail breaches |
| `flags` | `/flags` | band | recent changes, stale flags |

A **band** is a view of at most 2 rows of tiles above an area's list; it collapses (`ket:panel:view:<key>`) and keeps the list's URL state. Defaults live in `Ket.Insights.Views.Defaults` with a `version` per key; a test validates every default tile (AST check, widget config, permission known) on every build.

### 5.3 Resolution and permissions

- Effective layout for a member: their personal row ?? the project's shared row ?? Ket's default. `dashboards.view` returns it with `source` (`personal`, `project`, `default`), `default_version`, `update_available` (`base_version` < the shipped version) and `hidden_tiles`.
- Who edits what: the shared row of a view, the sidebar pins and "Use as Overview" need **`insights:admin`** (owner, admin, project_admin; a new action on the registered `insights` resource); a personal variant and reset of one's own need `insights:read`; normal dashboards keep `insights:write`.
- Hidden tiles: tiles whose Op permission the viewer lacks (widget catalog permission; `insights:read`; SQL tiles also `sql:read` and `pii:read`) are removed from every `dashboards.get`, `dashboards.view` and `dashboards.run` response and counted in `hidden_tiles`, never sent as empty frames. Saving a layout re-inserts the tiles the saver could not see at their previous positions (by tile id), so an editor never deletes what they cannot see.
- Edits serialise as today (`expected_updated_at` → `conflict`). Each save, reset and pin is audited with the tile diff.
- New default versions: `update_available` shows "Review new default" in the view's menu: a list of added/removed tiles with "Add new tiles" (appends them) or "Replace with default".

### 5.4 Editing

"Customize" in the page header (pencil icon, ≥ `md` only) switches the grid to edit mode: tiles get a drag handle (`@dnd-kit/sortable`; keyboard: Space lifts, arrows move, Space drops, Escape cancels, moves announced), width snaps to twelfths by dragging the right edge or S/M/L/Full in the tile menu, height by the bottom edge in rows, remove with Undo toast, "Add tile" (insight, new inline query through the builder in a sheet, widget from the catalog grouped by area, text). The save bar offers "Save for everyone" (with `insights:admin`), "Save for me" and Discard; the view menu has "Reset my layout", "Reset to Ket default" (`insights:admin`), "Save as dashboard" and the new-default review. A view shows a quiet "Personal" badge in the header meta when the personal row is in use.

### 5.5 Variables and time range

Views take the dashboard variables of 02 §10.9 (`range`, `date_from`, `date_to`, `interval`, `filters`, `params`); the range stays in `?range=` with the view's default (overview 7d), filters are chips in the header and apply to every AST/SQL tile and to the widgets that take filters (the catalog says which). Tile `lock` wins over variables. "Save as default" stores variables on the row the member may edit (shared or personal).

### 5.6 Narrow layout

Below `lg` one column (as built), KPI tiles two per row; bands show their first 2 tiles below `md` with "Show all"; editing is unavailable below `md` (the Customize action is not rendered); the time heatmap transposes (§3.9).

### 5.7 Sidebar and project home

- Shared pins: `sidebar.pinned` on a shared dashboard (normal or view) lists it for everyone in a "Dashboards" nav group in `position` order (`insights:admin`; set from the dashboard's menu "Pin for everyone"). Personal pins stay as built (localStorage).
- "Use as Overview" on a dashboard (`insights:admin`) copies its tiles and variables into the shared `overview` row (`dashboards.view_save` with `from_dashboard_id`); "Save as dashboard" on a view does the reverse.

### 5.8 Performance

- **Batched runs**: `dashboards.run` (`{id | view, tile_ids?, variables, wait_ms (default 1500, ≤ 10 000), refresh, swr}`) runs the visible tiles of a dashboard or view in one request: widgets sharing an Op call are grouped (all `web.*` tiles → one `insights.web` call with only the sections needed; KPIs of one source → one call), identical specs are deduplicated, groups run concurrently under the env's interactive limit (4, 02 §10.5) in tile order, results ready within `wait_ms` come back inline, the rest as `insights.query_result` handles the client polls (one batched call) or receives on `/socket` `query:<id>`.
- **Viewport first**: the client sends the tiles in view first and the others when they come within 400 px (IntersectionObserver).
- **Stale-while-revalidate**: with `swr` (default for views) an expired cached result is returned at once with `stale: true` and refreshed in the background; the tile shows its age.
- **Warm-up**: `Ket.Insights.Jobs.RefreshDashboard` also refreshes the shared views of envs where a view was opened in the last 7 days, with their default variables, every 15 minutes, staggered. Widget results are cached per node for 60 s keyed by widget, config, variables, env and the caller's permission fingerprint.
- Budget UP16 (08 §2.12): a warm view paints every above-the-fold tile ≤ 1.0 s p95 after navigation.

**As built (Milestone F, owner item 3o, pulled forward from #283/#285 for the Overview only).** Migration adds
`view_key`, `owner_id`, `base_version` and the unique index; `sidebar` (shared pins) and private dashboards are not
built yet. View rows never appear in `dashboards.list/get` (nor reports and shares). Tile types `query` (AST only;
inline SQL tiles wait for #284) and `widget`, plus `lock`, are accepted on every dashboard; a report drops widget
tiles and freezes a query tile like an unsaved insight. `Ket.Insights.Widgets` ships the Overview's widgets
(`kpi_strip`, `kpi` with metrics `events`, `ai_requests`, `ai_spend`; `events.top`, `issues.top_unresolved`,
`audit.recent`); a widget lists permissions of which the viewer needs any one. `Ket.Insights.Views.Defaults` ships
`overview` v1 (KPI strip, top events, top issues, recent activity; no time heatmap or onboarding checklist until
#280 and a checklist widget exist). Ops `dashboards.views`, `dashboards.view` (`include_default`),
`dashboards.view_save` (`scope`, `tiles`, `variables`, `from_dashboard_id`, `restore_id`, `base_version`,
`expected_updated_at`), `dashboards.view_reset`, `dashboards.widgets`; all `insights:read`, the `project` scope
checks `insights:admin` inside the Op. `restore_id` puts back whole a row a reset removed (the reset's Undo, so
tiles the restorer cannot see survive); `view_save` itself has no agent undo. The hidden-tile rule also applies to
normal dashboards: `dashboards.get`, `list` and every write's response leave such tiles out (`hidden_tiles`), and
`dashboards.update` (tiles) and `layout_update` keep them at their places. Decided: "Save for everyone" also drops the saver's personal row, so they see
what they saved; hidden-tile merge uses the saver's widget permissions. Dashboard UI: `/` reads the view (a member
without `insights:read` or on an error gets Ket's default read-only), "Customize" from `md` with drag handles
(native drag, arrow keys), the size menu and a resize corner instead of `@dnd-kit` (not a dependency), add tile
(insight, text, widget), Discard / "Save for me" / "Save for everyone", ⋯ "Reset my layout" and "Reset to Ket
default" with Undo, "Review new default" when `update_available` (new tiles and the ones not in Ket's default; "Add new tiles" or
"Replace with default", into a personal copy without `insights:admin`), "Save as dashboard"; "Use as Overview" in a
dashboard's ⋯ menu. Not yet: the other area views and bands, `dashboards.run`, filters chips and "Save as default"
variables on views, the inline-query builder sheet.

**As built (#283, views backend).** Migration `20261231162830` adds `sidebar` (JSON, `jsonb` on Postgres). Shared
pins: `sidebar` `{"pinned", "position" 1..999}` on `dashboards.create/update` (a change needs `insights:admin`, null
unpins) and `dashboards.list` `pinned: true` (every pinned shared dashboard by position, one page); pins are for
normal dashboards only (views already have their nav entries), and a row with an `owner_id` cannot be pinned.
Private dashboards: `private: true` on create/update sets `owner_id` to the calling member (keys and scripts have
none: `invalid_input`); other members get `not_found` from every `dashboards.*` Op, `dashboards.run_action`,
`dashboards.view_save` `from_dashboard_id`, `shares.create` and `reports.create/update` with a dashboard source,
and `dashboards.list` leaves them out of the page and `total`; making someone else's shared dashboard private needs
`insights:admin`. Output gains `private` and `sidebar`. `Ket.Insights.Views.Defaults` ships every view of §5.2 at
version 1 with a `shape` (`page` or `band`, returned by `dashboards.view(s)`); a band save over two rows of the
12-column flow is `invalid_input`. Not in the defaults until #280: the time heatmap tiles (Overview, `web`, `ai`);
the Overview stays at v1 (KPI strip of events, AI requests, AI spend). `Ket.Insights.Widgets` holds the whole v1
catalog of §5.1 with configs (`limit`, `by` for `web.sources/devices/locations/entry_exit` and `ai.spend_by`),
plus KPIs `regressions`, `experiments_running`, `experiments_significant`, `guardrail_breaches` for the bands;
web and revenue widgets and KPIs need `insights:read`, crash-free KPIs and `releases.health` `releases:read`,
`onboarding.checklist` `projects:read`. Inline SQL `query` tiles (`{"kind": "sql", ...}`, checked as a saved SQL
insight) are accepted now; a report freezes them through `sql.query`. SQL tiles (inline or a saved SQL insight)
are hidden without `sql:read` and `pii:read` (scripts pass on `sql:read`).

**As built (#284, batched runs and warm views).** `dashboards.run` is one Op on one route,
`POST /api/v1/environments/:env_id/dashboards/:id/run`, where `id` is a `dsh_` id or a view key (no separate
`…/views/:view_key/run`). `Ket.Ops.Dashboards.Runner` plans each visible tile as the Op calls the dashboard makes
for it (saved AST insights through `insights.query` with the variables applied, saved SQL insights through
`insights.run`, inline queries through `insights.query`/`sql.query`, catalog widgets through their Ops:
`events.volume`, `ai_spend.query`/`ai_spend.current`, `issues.list`, `release_health.get`, `audit.list`,
`feedback.list`, `experiments.list`, `flags.list`/`flags.stale_report`, `revenue.query`, `projects.get`,
`insights.web_live`, `insights.web`); every call runs as the caller through `Ket.Ops.run/4`, so each keeps its own
permission check and PII masking. The response lists each tile's group ids and a `groups` map (`{op, status: done
| failed | running, result | error | query_id, stale, cached, computed_at}`), so a shared call is sent once.
`insights.web` gains `sections` (overview, series, pages, tables, vitals, engagement, outbound, not_found, goals;
only those statements run); every web call of one run with the same range, interval and filters merges into one
(sections joined, the largest `limit` capped at 25, `compare` when a web KPI asks for it). The KPI `active_users`
reads web visitors (there is no all-events series yet). Groups run in tile order at most the env's
`max_env_concurrency` at once in a task that outlives the request; only those not done in `wait_ms` open
`insights.query_result` handles (`Ket.Insights.Async.open/2`, so the per-node cap of 200 counts only slow groups). The run cache is `Ket.Insights.TileCache` (per node,
fresh 60 s, kept 24 h for `swr`, at most 256 MiB and 20 000 entries, a result over 8 MiB is not kept, past a bound the oldest entries go, one
background refresher per key). A cached `sql.query`/`insights.run` group still writes the caller's `read:` audit row
(outcome `cached`, 06 §5.9); its key leaves the
clock out (relative ranges stay relative), so a stale entry is found after the minute moves. Warm-up: a view open
(`dashboards.run` by anyone but the system) is recorded in `dashboard_view_opens` (one row per env and view, at most
one write per 2 minutes and node); the cron `Ket.Ops.Dashboards.Jobs.WarmViews` (every 15 min) queues one
`WarmView` per view opened in the last 7 days, staggered over the 15 minutes on `rollups`, which runs the shared
layout with its default variables as the system (whose permission fingerprint is a full-access member's). The
jobs live in the Ops layer (they call Ops), not in `Ket.Insights.Jobs.RefreshDashboard`; the caches being per node,
a warm-up warms the node that runs it. The client still calls the widget Ops itself until #285 switches the views to
`dashboards.run` (viewport-first `tile_ids`); the UP16 harness is `apps/web/bench/view.spec.ts`
(`pnpm --filter web bench:view`).

**As built (#285, views UI).** Every view of §5.2 is drawn by one shell (`components/dashboards/view-page.tsx`):
`ViewPage` for the Overview, `/web`, `/ai` (new, "AI overview" in the AI nav), `/ai/spend` and `/revenue`, and
`ViewBand` above the lists of `/issues` (reliability), `/releases`, `/feedback`, `/experiments` and `/flags`
(collapsible, the state per member in local storage; no band without `insights:read`, or when the view fails).
The former pages stay whole as explorers at `/web/explore`, `/ai/spend/explore` and `/revenue/explore`, which the
views link as "Explore". Widget tiles of a view or a dashboard read `dashboards.run` through `RunProvider`
(`components/dashboards/view-run.tsx`): tiles are asked as they come within 400 px of the viewport (all at once
without `IntersectionObserver`), in batches of at most 50 `tile_ids`, and running groups are polled through
`insights.query_result`; when the run fails, the Overview's widgets (events and AI KPIs, top events and issues,
activity) fall back to their own Op calls. Insight, query and text tiles still
fetch themselves. Each group of the `dashboards.run` response also carries the call's `input`, which the client
needs to tell this period's call from the previous one and one `issues.list` from another. The catalog widgets are
in `widgets.tsx` (KPIs, top events and issues, activity) and `widgets-area.tsx` (web tables with a breakdown switch,
vitals, goals, live, spend by and spend windows, provider health, release health, feedback, experiments, flags,
MRR movements, onboarding). Data gaps in #284's plan, as built: `ai.errors_by_provider` runs `ai_status.get` and is
drawn as provider health; `flags.recent_changes` reads a page of 100 `flags.list` rows and sorts them by
`updated_at` on the client; the KPI `ai_cache_hit` runs `ai_spend.cache` for both periods. `ai.latency` and the
KPIs `ai_latency_p95`, `ai_error_rate`, `experiments_significant` and `guardrail_breaches` have no data source yet
(`ai_spend.query` has no latency or errors; significance needs the analysis), so they are left out like hidden
tiles; `web.goals` shows its empty state until goals have a project config. Edit mode keeps the native drag and
keyboard moves of 3o (no `@dnd-kit`); "Add tile" adds an insight, a KetQL query (`sql:read`), text, a KPI or any
catalog widget; a band save is refused past two rows. "Customize" is not rendered below `md`; a band there shows its
first two tiles and "Show all". Dashboards gain "Pin for everyone" (`insights:admin`, `sidebar.pinned`; listed under
"Dashboards" in every member's sidebar) and "Make private" / "Share with the project", with their badges. The time
heatmap defaults of §5.2 wait for a layout version bump.

## 6. Export

### 6.1 Formats

| Format | Content |
|---|---|
| CSV | the result table exactly as "View as table" shows it (one shaper, §6.3): RFC 4180, UTF-8, header row, ISO 8601 times in the export zone, numbers unformatted, text cells starting with `= + - @` tab or CR defused with a leading `'` (as `sql.download`); `shape: long` gives one row per (bucket, series[, breakdown]) instead |
| XLSX | sheet **Data** (typed cells: numbers, dates as serials with a date style, text as inline strings so nothing is a formula; bold frozen header, autofilter, column widths); sheet **Chart** with the chart PNG anchored at A1 (`chart`, default on); sheet **Query** (name, id, kind, env, absolute range and zone, filters in words, segments, the AST or SQL text (SQL only with `sql:read`), sampled/cached facts, generated at and by, Ket version) |
| PNG | the chart: on screen ("as shown", client) or rendered (server) with `theme` light/dark (the member's theme triple or the defaults), `scale` 1–3, `width` × `height` (default 960 × 540) |
| PDF | page 1: title, description, a meta line (env · absolute range · zone · filters · segment), the chart (PNG at 2×), the summary line when the kind has one, then the table (repeated header, page numbers, "generated at … by …" footer); A4 or Letter (default from the locale), portrait or landscape |

Dashboards and views: **PDF** (multi-page: a cover header with name, env, range, filters, generated at; tiles in grid order scaled to the page width, a tile never split across pages, text tiles as text, optional appendix with every tile's table), **PNG** (the whole grid as one image, ≤ 16 384 px tall, else `invalid_input` suggesting PDF) and **XLSX** (one Data sheet per tile, named by tile title, plus Query). Report runs: §6.8.

As built (Milestone I, #289): `dashboards.export` formats are `xlsx` and `svg` (the whole grid as one image, the PNG's stand-in until the worker's image step lands); `png` and `pdf` answer `unavailable` like `insights.export`. `Ket.Exports.Grid` holds the layout both use: `place/1` (the dashboard's 12-column CSS grid auto-placement, 104 px rows, 16 px gaps), `pages/3` (breaks only at row boundaries no tile crosses, bands of rows packed in grid order, a band taller than a page alone on a page and scaled to fit, page 1 shortened by the cover) for the PDF step, and `svg/2` (cover header with name, env · range · zone · generated at, and the hidden tiles by title; worker charts nested in their tiles, tables and text tiles drawn as text). XLSX: one sheet per tile with data (insight, stat, view and query tiles as `insights.export` shapes them; a widget tile as the first list of rows of its first catalog call, or the call's object as one row), plus Query (dashboard, id, env, variables, hidden and failed tiles, truncated, generated at); text and action tiles have no sheet. A tile that fails is named in Query and drawn as its error in the image; it never fails the file.

### 6.2 Where rendering happens (decision)

| Need | Where | Why |
|---|---|---|
| "Download PNG" / "Copy image" of what is on screen, current theme | **client**: `modern-screenshot` `domToPng` of the `ChartFrame` body (canvases included) at `scale` × devicePixelRatio, toolbar excluded | instant, exactly what the member sees, no server cost |
| PNG in another theme/size, PDF, XLSX chart sheet, dashboard PDF/PNG, API, MCP, scripts, reports | **server**: the render worker (§6.3) | one renderer for every headless caller; no DOM needed; same output whoever asks |
| CSV, XLSX bytes | **server** (Elixir encoders over the shaper's table) | audited, limits enforced, streams large results |

Rejected: a headless Chromium (Gotenberg-style) sidecar, which would make PDFs identical to the screen but adds ~1 GB, breaks the one-container DuckDB install and the single-file binaries (R-25) and is one more process to secure; client-only PDF (`jspdf`), which cannot serve the API, reports or scripts; reusing a reports renderer, because none exists (reports have no images, R-20). Cost of the decision: server charts are drawn by ECharts, not uPlot, so they match the DESIGN.md chart rules and theme tokens but not the screen pixel for pixel; screenshot reviews compare both (§11).

### 6.3 Render worker

- **`packages/chart-render`** (TypeScript, no DOM): `table(spec, result)` → `{columns, rows}` (moved from `apps/web/src/components/charts/data.ts`; the UI's "View as table", the client CSV fallback and every export use it), `option(spec, result, tokens, size, locale, tz)` → an ECharts option per kind and viz (DESIGN.md chart rules: dashed gridlines, 11px axis labels, series colours from `--chart-1…10`, previous period dashed), `heatmap(…)` for `time_heatmap` with the marginals and summary of §3, and `derive(theme)` (the theme derivation moved from `apps/web/src/lib/theme-derive.ts`, so a member's custom theme renders the same on the server).
- **`runtime/render`**: a Ket-owned worker bundled into the image beside the shim and loaded on the **sandbox pool** (`KET_SCRIPTS_SANDBOX_PROCS`) with zero capabilities, like transforms, so exports never slow production hooks. Pipeline: `chart-render` → `echarts.init(null, null, {renderer: "svg", ssr: true, width, height})` + `renderToSVGString()` → `@resvg/resvg-wasm` → PNG; PDF with `pdf-lib` + `@pdf-lib/fontkit` (embedded, subset fonts; vector text, PNG charts). Fonts: Inter (OFL, static TTF vendored in `runtime/render/fonts`) plus every `.ttf`/`.otf` in `KET_RENDER_FONTS_DIR` (e.g. Noto CJK; ≤ 64 MiB total), loaded once per process.
- Input ≤ 16 MiB / 100 000 rows (the transform cap), output ≤ 64 MiB; 20 s CPU per render, 256 MiB memory; at most `KET_RENDER_MAX_CONCURRENCY` renders per node (default 2), the rest queue (`429 render_busy` after 10 s for sync calls).
- Pins (verified on npm 2026-11-30, all ≥ 2 weeks old): `echarts` 6.1.0 (Apache-2.0, already in `apps/web`), `@resvg/resvg-wasm` 2.6.2 (MPL-2.0), `pdf-lib` 1.17.1 (MIT), `@pdf-lib/fontkit` 1.1.1 (MIT); client `modern-screenshot` 4.7.0 (MIT), `@dnd-kit/core` 6.3.1, `@dnd-kit/sortable` 10.0.0, `@dnd-kit/utilities` 3.2.2 (MIT, React ≥ 16.8 peers).
- **As built (Milestone I, #286)**: `packages/chart-render` (`@ket/chart-render`, no DOM, no runtime dependencies; `apps/web` reads it through tsconfig paths) holds `theme.ts` (moved from `lib/theme-derive.ts`), `options.ts` (the ECharts builders moved from `components/charts/options.ts`, plus `sankeyOption`, which the dashboard sankey now uses, and `heatmapOption` with marginal bars), `data.ts` (the columnar helpers of `components/charts/data.ts`), `sql.ts` (the SQL viz model and `chartData` from `lib/sql.ts`), `types.ts` (the insight result types), `format.ts` and the new `table.ts` / `chart.ts`; the old app paths re-export them. `table(result)` / `sqlTable(result, viz)` give typed columns (`time` epoch seconds, `number`, `ratio` 0..1, `pct` 0..100, `duration` s, `text`) and raw rows; retention exports its cohort grid (the curve is `retentionCurveTable`), time heatmaps one row per (segment,) row × column with zeros; `toLong` is `shape: long`. The dashboard's "View as table" uses it for trends, funnels (steps, time to convert, trends), the retention curve, stickiness, lifecycle and paths (`ShapedTable` in `chart-frame.tsx`); the time heatmap keeps its wide grid table and the correlation view its own table. `insightOption` / `sqlOption` draw every kind and viz (time series as lines over formatted buckets, LTTB-downsampled to 2 points per px; previous period dashed; `number` as text). `chartTheme(triple)` gives hex colours from `derive`.
- **As built (#286)**: `runtime/render` (`@ket/render`) bundles `src/worker.ts` with esbuild into the committed `server/priv/runtime/render/render.js` (about 700 KB, the ECharts modules it uses; a Vitest fails when it is stale). `Ket.Scripts.Render.render/2` (in `Ket.Scripts`, because `Ket.Insights` uses `Ket.Exports` and must not depend on the scripts runtime) serves it under `ket-render:<sha12>:-` and invokes it on the sandbox pool (the default pool only on a node without sandbox processes) with no bridge context. `Ket.Scripts.Runtime.invoke/4` gained `:max_body` (16 MiB for renders); the host answer stays capped at 8 MiB, so SQL results without a chart are encoded in Elixir from their rows. Slots: `KET_RENDER_MAX_CONCURRENCY` (default 2) per node, then up to 10 s of waiting, then `render_busy` (429); a worker exception is `render_failed` (422). **Not built** (agents may not add packages to the lockfile): the PNG (`@resvg/resvg-wasm`) and PDF (`pdf-lib` + `@pdf-lib/fontkit`) steps, the vendored Inter and `KET_RENDER_FONTS_DIR` (the fonts only feed those steps); the worker returns SVG and tables until they land. The 256 MiB memory cap needs the cgroup mode of the sandbox processes; the 20 s limit is the invocation deadline the watchdog enforces.

### 6.4 XLSX writer (`Ket.Exports.Xlsx`)

In-house over OTP `:zip`, no dependency: `elixlsx` 0.6.0 (the maintained Hex writer) cannot embed images. Parts: content types, workbook, styles (header bold, date and percent formats), one sheet XML per sheet written streaming to a temp file, a drawing + relationship for the Chart sheet's PNG, core properties. Strings are `inlineStr`, so no formula ever evaluates. ≤ 1 000 000 data rows per sheet (Excel's limit is 1 048 576); sheet names sanitized to 31 characters and unique. Tested by reading the files back with a fixture reader and by a schema check of every part.

As built (#286): `Ket.Exports.Xlsx.write(path, sheets, opts)` takes `{:table, name, columns, rows}` (typed cells: `time` as serials in the workbook zone with a `yyyy-mm-dd hh:mm:ss` style, `ratio`/`pct` as 0..1 with a percent style, booleans, inline strings; a bold frozen header, an autofilter with its `_xlnm._FilterDatabase` name, widths from the first 100 rows; rows streamed to the sheet file, `:max_rows` ≤ 1 000 000 with the cut sheets returned in `truncated`), `{:image, name, png, {w, h}}` (a one-cell anchor at A1) and `{:pairs, name, [{label, value}]}` (the Query sheet). The test reader checks that every part is well-formed XML (xmerl). `Ket.Exports.Csv.encode(columns, rows, zone)` writes CSV (ISO 8601 times in the zone, formula defusing); `sql.download` uses it too.

### 6.5 Limits

| | Sync (default) | Async (`async: true` or above sync) |
|---|---|---|
| Rows / data | ≤ 100 000 rows, ≤ 16 MiB result data, ≤ 30 s | CSV ≤ 10M rows (the ad-hoc export limit, 02 §12.2); XLSX ≤ 1M rows per sheet |
| PDF table | ≤ 2 000 rows, then "N more rows in CSV/XLSX" | same |
| PNG | ≤ 4 096 × 4 096 px at scale 1, ≤ 40 MP after scale | same |
| Dashboards | always async | ≤ 50 tiles (the dashboard limit), ≤ 60 pages |

Async exports are ad-hoc export rows (`exr_`, `Ket.Pipelines.AdhocExport`, source `insight_file` or `dashboard_file`, formats `csv xlsx png pdf`), stored 7 days, fetched with `exports.get_adhoc` / `exports.download`, announced by the `export.succeeded` / `export.failed` webhook events and a toast; truncation is stated in the file (`truncated` in the Query sheet, the PDF note, an `x-ket-truncated: true` header on sync downloads).

As built (Milestone I, #287): one row limit for both paths, 100 000 rows (`config :ket, Ket.Ops.Insights.Export, max_rows:` in tests): SQL results come through `Ket.Insights.SQL.download/3` (format `"rows"`), which caps at 99 999 rows and 16 MiB, so bigger raw data stays with `exports.create` (streamed CSV/JSONL/Parquet, `data:export`); `async: true` moves the same work into `Ket.Pipelines.Jobs.Adhoc` (no automatic switch above the sync limit, and async needs no `data:export`). Every export, sync included, is an `adhoc_exports` row (`exr_`, source `insight_file`, formats widened to `csv json xlsx svg png pdf` by a table rebuild): a sync call records the file it wrote (`Ket.Pipelines.record_adhoc/3`, no webhook) so it is listed and kept 7 days like the async ones. Truncation shows as `truncated` in the output, the JSON body and the XLSX Query sheet; CSV has no marker row.

As built (#289): `dashboards.export` rows are source `dashboard_file` (formats `xlsx svg png pdf`), always queued; the call freezes the visible tiles, the variables, the caller's masking set and the clock (relative ranges are as of the call), and the job runs the tiles as `system` with that masking (widget Ops are called directly with it, as `pii_output` Ops mask). `wait: true` runs the job's work within the call (`Ket.Pipelines.perform_adhoc/3`; the queued job then finds the row done) and returns `status: done` with the link (`inline: true`: also `content_base64` ≤ 8 MiB) or `status: failed` with `error`. The 50-tile and 60-page limits: dashboards already hold at most 50 tiles; the page count waits for the PDF step.

### 6.6 Permissions, PII and audit

- `insights.export` needs `insights:read`; SQL sources also `sql:read` and `pii:read` (as `insights.run`); async exports above the sync row limit need `data:export` (bulk data, as `exports.create`). `dashboards.export` needs `insights:read` and leaves out the tiles the caller may not read (§5.3), listing them as "hidden" on the cover.
- Exports run the query as the caller, so PII-tagged breakdown values are masked without `pii:read` (OD-26) in every format, including chart labels in PNG/PDF; share-link exports always mask; scripts mask unless they hold `pii: true`.
- Every server export writes a sensitive-read audit row (06 §5.9) `read:insights.export` or `read:dashboards.export`: format, source (insight id, AST hash, SQL SHA-256, dashboard id), rows, bytes, truncated, outcome, surface; never the data or SQL text. The client "as shown" PNG and "Copy image" call no Op and write no row (they hold only pixels the member is already looking at); the `ChartFrame` CSV moves to `insights.export`, so every data file is audited.
- As built (#287): the audit row is written by `Ket.Ops` (`audit_read: true`) for successful calls only (`outcome` is `done` or `running`; a refused or failed export writes none). Masking: without `pii:read` (agents always) a breakdown on a PII-tagged property gets `[pii 1]`, `[pii 2]`, … labels (one per distinct value, so series stay apart) before the table and the chart are drawn; SQL sources need `pii:read` anyway (scripts pass on `sql:read`, as `sql.query`). The creator of an `insight_file` row reads it with `exports.get_adhoc` / `exports.download` holding only `insights:read` (the Ops' `self_service?/3`).

### 6.7 Ops

`insights.export` input: `{insight_id | ast | sql: {dialect, query, params}, viz?, format, theme?: "light" | "dark" | {background, accent, contrast}, scale?, width?, height?, locale?, timezone?, variables?, segment?, title?, include?: {table, chart, metadata}, shape?: "wide" | "long", paper?, orientation?, async?, inline?}`. Output (sync): `{status: "done", name, content_type, bytes, rows, truncated, url}` where `url` is a signed object link (24 h, `<KET_PUBLIC_URL>/api/v1/objects/<token>`) and, with `inline: true` and ≤ 8 MiB, `content_base64`; async: `{status: "running", export_id}`. MCP tool `insights_export` returns the link and, for PNG ≤ 1 MiB, an MCP image content block so the agent can look at the chart. `dashboards.export` takes `{id | view, format: "pdf" | "png" | "xlsx", variables, theme, paper, orientation, appendix}` and is always async.

As built (#287): `insights.export` takes exactly one of `insight_id`, `ast` or `sql` (`{query, dialect, params, variables}`); `variables` `date_from`/`date_to`/`interval` also override an AST's range and interval, `timezone` its range zone. Formats today: `csv`, `xlsx` (Data and Query sheets; the Chart sheet waits for PNG), `json` (`{columns, rows, truncated}`: the shaped table, which the scripts' `insights.run` reads) and `svg` (the render worker's chart); `png` and `pdf` answer `unavailable` until the worker has its PNG/PDF steps (§6.3 as built), and `paper`/`orientation` are accepted for them. The sync output also carries `export_id` and `expires_at`. SQL columns are typed in Elixir (numbers, `Date`/`DateTime` as epoch seconds in the column's zone, else text), insight tables come from the worker's shaper; `shape: long` is applied in Elixir. MCP: a `png` call gets `inline: true` and a result with `content_type: image/png` and ≤ 1 MiB of PNG becomes an image content block (`Ket.MCP.tool_result/1`), ready for when PNG lands. `dashboards.export` is #289.

As built (#289): `dashboards.export` input is `{id (dsh_ id or view key), format, variables, theme (light | dark), locale, timezone, paper, orientation, appendix, title, wait, inline}`; output `{status, export_id, name, content_type, tiles, hidden (titles)}` plus the link fields when waited. A view exports the caller's effective layout (personal, project or default). Audit `read:dashboards.export`: format, `{dashboard_id, view_key}`, export id, tile and hidden counts, bytes, outcome, surface. Dashboard and view ⋯ menus (bands too) have Export XLSX and Export image for every reader (`insights:read`); a loading toast follows the row (`exports.get_adhoc`) and offers Download when it is written. The UP17 harness is `server/bench/insights/export.exs` (outside the `bench-micro` gate, which runs `bench/*.exs`).

### 6.8 Reports get chart images (R-20 changed)

Report runs (#157) render from their frozen results, never re-querying: email gets the chart tiles as inline PNGs (CID, ≤ 20 per run) and an optional PDF/XLSX/CSV attachment (`reports.attachments`: `{"pdf": true, "xlsx": false, "csv": false, "inline_charts": true}`); Slack with a bot token uploads the PNGs/PDF through the external file upload API (R-13); incoming-webhook Slack and webhooks get signed links to the run's files; the run page and the report page (latest run) get an **Export** menu with PDF, XLSX, PNG and CSV (owner 2026-11-30): PDF as for dashboards (§6.6) from the frozen tiles, XLSX one sheet per tile plus Query, PNG the whole run as one image (≤ 16 384 px tall, else PDF suggested), CSV a zip of per-tile CSVs; Op `reports.export` (`{run_id | report_id, format}`, same render worker, audit and PII rules as `dashboards.export`), REST/MCP/scripts like the other exports. The #157 shortcut (PII frozen unmasked) ends here: frozen results are masked unless the report's creator holds `pii:read` and every recipient is a member with `pii:read`. Later #190 keeps only sandboxed iframe view components.

As built (Milestone I, #290): `reports.attachments` (migration `20261231190290`, nil = defaults) is `{inline_charts: true, xlsx: false, csv: false, pdf: false}` over what the report sets; `pdf: true` answers `unavailable` until the render worker has its PDF step, and the chart images are the worker's **SVG** (the PNG's stand-in, as `dashboards.export`). `Ket.Ops.Reports.Files` builds every file from the frozen document: `charts/2` (≤ 20, tiles that draw no chart left out), `file/3` `xlsx` (a sheet per tile with data plus Query: report, window, zone, PII masked, failed tiles), `zip` (one `<n>-<title>.csv` per tile) and `svg` (the run on the dashboard grid, `Ket.Exports.Grid`, ≤ 16 384 px). A run stores its files beside the frozen document (`report-runs/<run>-<n>.<ext>`), signs them for 7 days and lists them in `summary.files`; a file that cannot be built is left out and the text still goes. Email (`Ket.Alerts.SMTP`) becomes `multipart/mixed` → `multipart/related` (text and HTML alternatives, the charts as `cid:chart-<n>.svg`) plus the attachments, ≤ 15 MiB of files per message (the rest as links in the text); Slack with a bot token posts the text, then `files.getUploadURLExternal` per file, the upload, and one `files.completeUploadExternal` to the channel; an incoming-webhook Slack gets `<url|name>` links; webhooks get `files: [{name, title, content_type, bytes, url, expires_at}]` in the `report.run` JSON. Masking at run time: the creator must be a member (`mem_`) with `pii:read` and every delivery an email whose recipients are all such members; otherwise the project's PII-tagged properties mask insight breakdowns (`[pii n]`, as `insights.export`) and, since SQL results carry no property tags, SQL tiles lose their rows (a `pii_hidden` tile error, "hidden" in the message, as shares hide SQL tiles); the facts and the narrative are computed from the masked tiles; the document and `summary` carry `masked`. `reports.export` (`POST /api/v1/environments/:env_id/reports/:id/export`, `{id, run_id?, format: xlsx | csv | svg | png | pdf, theme, inline}`; `run_id` defaults to the newest run with frozen results; `png`/`pdf` `unavailable`) writes within the call (source `report_file`, `csv` stored as format `zip`) and returns the signed link like `insights.export`; it masks again with the caller's set when the caller lacks `pii:read` (an unmasked run stays unmasked only for `pii:read` holders), audits `read:reports.export` (format, report and run ids, export id, tiles, rows, bytes, masked, outcome, surface) and is the bridge op behind the scripts' `insights.export({report: "rpt_…"}, {format, runId?})`. The run and report pages have an Export menu (XLSX, CSV, image) for every reader; the report editor has the attachment switches. `report_runs.get` still returns the frozen document as stored (masked or not) to any `insights:read` holder.

### 6.9 Share links

`share_links` gains `allow_export boolean NOT NULL DEFAULT false` and `export_formats` (default `["csv", "png"]`, any of `csv xlsx png pdf`). With it, the public `shares.export` Op (token as credential, stored definitions only as `shares.view`) exports the shared insight or dashboard, masked, rate limited to 10 per minute per token and 4 concurrent renders per token, audited with the `shl_` id as the actor.

As built (Milestone I, #291): `shares.create` takes `allow_export` and `export_formats` (sorted, deduplicated; the share row and `shares.list` show both); there is no update Op, so a link's downloads are set when it is made. `shares.export` (`POST /api/v1/shares/export`, REST only, refused in a batch) takes `{token, tile_id, format, range, theme, width, height, locale, timezone, shape, inline}` plus the signed-embed params, and exports **one tile** (`tile_id`, default `insight` for an insight share) through `insights.export`'s pipeline (`Export.spec/3` + `Export.sync/4`): the same AST `shares.view` runs (range, dashboard filters, locked and signed filters), the share actor's `mask_pii` set (a share never holds `pii:read`), a sync `exr_` row with `created_by` the `shl_` id, kept one hour instead of 7 days (link viewers are untrusted; the signed link never outlives the file) and a `read:shares.export` audit row with the link as the actor. The whole-dashboard file waits for `dashboards.export` (#289). Formats follow `insights.export`: `png`/`pdf` answer `unavailable` until the render worker has its image step, so `svg` is accepted wherever `png` is allowed and the viewer's "Download PNG" rasterizes that SVG in the browser (2×, the page's theme); the share dialog offers CSV, Excel and PNG only. A link without `allow_export` is `not_found`; a format outside `export_formats` is `invalid_input` naming the allowed ones. Limits: `KetWeb.OpsRouter` charges the usual share buckets and then `RateLimit.check_share_export/1` (10 per minute, burst 10, per token and node); `Shares.slot(id, :share_export, fun)` allows 4 renders at once per link, apart from the 4 view queries. `shares.view` returns `share.export_formats` (empty without `allow_export`); the public page shows an Export menu in the header of an insight share and on each runnable chart tile of a dashboard share.

### 6.10 UX (DESIGN.md)

- Insight page, builder and SQL insight: an "Export" header action (download icon, secondary, 32 high) opening a menu: Download CSV, Download XLSX, Download PNG, Download PDF, separator, Copy image, Export options… (shortcut from the action registry). Tile menu: an Export submenu with the same items. Dashboard and view overflow: Export PDF, Export PNG, Export XLSX.
- Export options dialog: format `SegmentedControl`; theme Current / Light / Dark; scale 1× 2× 3×; size presets (Slide 1920 × 1080, Document 1200 × 675, Square 1080, Custom); for PDF/XLSX table, chart and query details checkboxes, paper and orientation; a live thumbnail; primary "Export". The dialog remembers the last choices in `ket:export`.
- A sync export downloads at once; a long or async one shows a toast with progress and a Download action, and is listed on `/exports` for 7 days. Errors use `QueryError` copy with the limit that was hit.
- As built (Milestone I, #288): `components/exports/export-menu.tsx` (`ExportMenu` in the header of the insight page and builder, which share `InsightEditor`, and of the SQL editor; `ExportSubmenu` in every insight tile's menu; `ExportDialog`) over `lib/exports.ts`. Every surface exports the query as it is on screen: the builder sends its current AST (unsaved edits included) under the saved name, the SQL editor its current `sql` input, a tile its AST under the dashboard's range, interval and filters (`withVariables`) or, for SQL tiles, `insight_id` with the dashboard's `variables` and `params`. CSV is sync (the signed link downloads); XLSX and PDF are sent with `async: true` and one toast follows the `exr_` row (`exports.get_adhoc` every 1.5 s) to a Download action (`exports.download`); a sync call slower than 800 ms gets a loading toast. PNG and Copy image are taken from the screen (`captureElement` added to `@ket/ui/feedback`, which already depends on `modern-screenshot`; the web app reaches it through its `@ket/ui/*` path, so no lockfile change) when the theme is Current and the size As shown, with the `ChartFrame` toolbar and tile menus left out (`data-export-skip`); otherwise the server renders it (`format: png, inline: true`), and while the server answers `unavailable` the dialog falls back to its `svg` rasterized in the browser. The options dialog adds "As shown" to the size presets and a Rows choice (`shape` wide/long) for CSV/XLSX; paper defaults to Letter for US/CA/MX/PH/CL/CO/VE locales; the thumbnail is one capture of the chart in a frame of the chosen aspect (PNG size or paper), not a themed render (that would write an export and audit row per change). Shortcut: `E` (action `export`, bound by the header menu). The `ChartFrame` CSV stays for charts that are not insights (Overview, AI spend, flags, cohorts, users, issues): they have no Op to export through; insight charts never had one and now use the menu. `/exports` lists the rows only for `data:export` holders (`exports.list_adhoc` has no self-service listing yet); dashboard and view exports are #289.

## 7. Visual query builder

A no-code builder on the `/sql` page ("Builder | SQL" tabs) for people who cannot write SQL, covering every table the SQL editor exposes. It produces **KetQL**, so it runs through `sql.query` on ClickHouse, DuckDB and Doris with the editor's isolation (02 §10.7.4, 11 §4.3) and adds no access path.

### 7.1 What it reuses

`sql.schema` (views, columns, typed event/person/group properties, cohorts, group types), `sql.column_values` (value suggestions), `events.list_definitions` / `events.list_properties` (descriptions, verified and hidden flags, types), `sql.translate` (the dialect SQL shown beside the builder), `sql.estimate`, `sql.query` / `sql.query_result` / `sql.query_cancel` (async preview), `sql.history`, the insight builder's config-row components and `PropertyFilter` operators (`components/insights/filters.tsx`, `vocab.ts`), the date range picker, `components/sql/sql-chart.tsx` (viz picker, now with the §4 vizzes), the SQL save dialog, add-to-dashboard and the §6 export menu.

### 7.2 Builder state (`Ket.Query.Builder`)

```jsonc
{
  "source": "events",                                   // any ket_sql view: events, users, user_properties_latest, user_kv_latest, sessions, groups,
                                                        // crashes, feedback, ai_requests, flag_exposures, cohort_members, heatmap_points, otel_*, request_traces
  "joins": [ { "relation": "events.user" } ],           // known relations only (§7.3)
  "columns": [ { "ref": "events.timestamp" }, { "ref": "events.properties.plan" },
               { "ref": "user.properties.country", "as": "Country" },
               { "formula": "round(properties.amount / 100, 2)", "as": "Amount", "type": "Float64" } ],
  "filters": { "all": [ { "ref": "events.event", "op": "eq", "value": "purchase" },
                         { "ref": "events.timestamp", "op": "in_last", "value": {"n": 30, "unit": "day"} },
                         { "any": [ { "ref": "user", "op": "in_cohort", "value": "coh_01jdcpowerusers0000000000" },
                                    { "ref": "user.properties.plan", "op": "in", "value": ["pro", "team"] } ] } ] },
  "summarize": { "measures": [ { "fn": "count" }, { "fn": "uniq", "ref": "events.user_id", "as": "Buyers" },
                               { "fn": "p95", "ref": "events.properties.amount" } ],
                 "group_by": [ { "ref": "user.properties.country" } ],
                 "bucket": { "ref": "events.timestamp", "unit": "day" },     // any WindowUnit, in {tz}
                 "having": [] },
  "sort": [ { "ref": "Buyers", "dir": "desc" } ], "limit": 100,
  "viz": { "type": "bar", "x": "Country", "y": ["Buyers"] }
}
```

- **Operators by type** (from the property's type in the definitions, else the column type): text `eq neq contains not_contains starts_with ends_with regex in nin is_set is_not_set`; number `eq neq gt gte lt lte between in is_set`; date/time `in_last` (n units), `between` (absolute), `before`, `after`, `on`, `this` (day/week/month/year in the project zone), `is_set`; boolean `is_true is_false`; arrays `has has_any`; ids `eq in` (prefixed ids decoded, 02 §10.7.2); `in_cohort` / `not_in_cohort` on any user reference. Nested `all`/`any` groups to depth 3.
- **Measures**: `count`, `uniq` (distinct), `sum avg min max median p75 p90 p95 p99`, `count_if` (count with a filter); time `bucket` by minute … year; `having` on measures.
- **Formula helper** (computed columns): a small expression editor with a function palette from one whitelist that prints on every dialect: arithmetic, comparison, `if`, `coalesce`, `round floor ceil abs`, `lower upper trim concat substring length`, `toDate` and date parts (`year month day weekday hour`), `dateDiff`, `extract` (regex group). Columns are inserted by name from a picker; anything outside the whitelist is an inline error.
- Defaults (opinionated): source `events`, a "last 7 days" time filter already present, the first summarize is `count` per day, limit 100, sort by the first measure; joins, `having`, formulas and nested groups stay behind "+" until used.

### 7.3 Relations

`Ket.Query.Builder.Relations` lists the joins offered as plain choices; each prints the KetQL sugar or join the editor would use:

| Choice | From → to | KetQL |
|---|---|---|
| "their user" | events, sessions, crashes, feedback, ai_requests, flag_exposures → users | `user.properties.*` sugar / `LEFT JOIN users USING (user_id)` |
| "their session" | events → sessions | `session.*` sugar |
| "their group (company, …)" | events → groups (per group type) | `groups.<type>.properties.*` sugar |
| "their events" (aggregated) | users, sessions → events | a per-user/per-session subquery with the chosen measure (e.g. events in the last 30 days) |
| "their crashes / feedback / AI requests" (aggregated) | users → crashes, feedback, ai_requests | the same aggregated subquery |
| "the conversation" | ai_requests → ai requests of the same conversation (aggregated) | grouped subquery |

No free join conditions: a question that needs one goes to the SQL tab (or the agent, §8).

### 7.4 Two-way switch with the SQL editor

- **Builder → SQL**: always. `sql.build` prints canonical KetQL from the state (stable formatting, one join or sugar per relation, bound `{date_from}`/`{date_to}`/`{filters}`/`{tz}` where dashboard variables apply) and returns the dialect SQL through the translator. The SQL tab opens on that text.
- **SQL → builder**: `sql.unbuild` parses KetQL with the existing parser (`Ket.Query.KetQL`) and maps the AST onto the state when every node fits (one source view, known relations, whitelisted functions, filters/aggregates/sort/limit the model has). Otherwise it returns `{fits: false, reasons: [{line, column, message}]}` and the Builder tab shows the query read-only with the first reason ("Uses a window function"); raw dialect queries never fit. A round trip build → unbuild → build is byte-identical (property test on generated states).
- A saved SQL insight made in the builder stores the `builder` state next to its query; the query text stays authoritative (an edit in the SQL tab re-derives the state or drops it when it no longer fits).

**As built (Milestone I, #292).** `Ket.Query.Builder` (`cast/1`, `build/1`, `unbuild/1`, `relations/1`, `operators/0`, `measures/0`, `limits/0`) with `Builder.{Expr, Refs, Relations, Formula, Unbuild}`; differences from §7.2–§7.4:
- *Parser.* `Ket.Query.KetQL` is token-level and has no expression AST, so `Builder.Expr` parses the builder's subset of KetQL (precedence OR, AND, NOT, comparisons/IN/BETWEEN/IS NULL, `+ -`, `* / %`, unary minus) from KetQL's tokens; anything else is a reason at its token (window functions, WITH, UNION, subqueries in FROM, LIKE, CASE, DISTINCT, table aliases, `JOIN … ON`, `::`, OFFSET, query parameters, functions outside the whitelist, unknown views). Hand-written neighbours fit: `COUNT(*)`, `count(DISTINCT x)` (a `uniq`), `GROUP BY` an alias or a position, `ORDER BY` an alias, `now()` in a last-N filter, a trailing `;`.
- *Canonical text.* One clause per line; every compound operand parenthesized; property reads wrapped by position (`toString(p)` as text, `toFloat64OrNull(toString(p))` as a number, `parseDateTime64BestEffortOrNull(toString(p))` as a time; columns keep their type). In a summary or with an aggregated join, source columns are qualified (`events.event`), so a ClickHouse output alias never shadows a column. Default output names: a bucket is its unit, a group key the last segment of its ref, measures `count`, `count_if`, `<fn>_<column>`; repeats get `_2`. `uniq` prints `uniqExact`, `median`/`pNN` print `quantile(q)(x)`; `contains` prints `positionCaseInsensitiveUTF8(x, 'v') > 0`; booleans print `toUInt8(col) = 1` (columns) or `toString(p) = 'true'` (properties).
- *Time.* There is no `{tz}` variable: a bucket, `on` and `this` take an optional `tz` printed as a literal (`toStartOfDay(ts, 'Europe/Rome')`, `this` compares `toStartOfX(ts[, tz])` with `toStartOfX(now64()[, tz])`); absolute times (`before`, `after`, `between`, `on`'s date) are UTC text. `in_range` prints `ts BETWEEN {date_from} AND {date_to}`, and a condition `{"op": "dashboard_filters"}` prints `{filters}`. Operators per type also give `is_not_set` everywhere and `nin` for numbers and ids.
- *Formulas.* The palette names map to KetQL (`trim` → `trimBoth`, `length` → `lengthUTF8` (characters), `year/month/day/weekday/hour` → `toYear/toMonth/toDayOfMonth/toDayOfWeek/toHour` with an optional zone, `extract(s, re)` → `regexpExtract(s, re, 1)`); a bare property reads as text, arithmetic reads it as a number. `type` on a formula column is kept for display only. Limits (`limits/0`): 8 joins, 50 columns, 100 conditions, depth 3, 20 measures, 10 group keys, 20 having, 10 sort, 1000 values, `limit` ≤ 10000, formulas ≤ 2000 bytes.
- *Relations.* Sugar relations (`events.user`, `events.session`, `events.group` with `type`; offered where the source view has that sugar) print nothing of their own: their columns print the sugar. Aggregated ones print `LEFT JOIN (SELECT key, toNullable(measure) AS name … FROM view [WHERE timestamp >= (now64() - INTERVAL n UNIT)] GROUP BY key) AS their_<name> USING (key)`; `toNullable` makes a user with no rows read NULL on ClickHouse too (its LEFT JOIN default is 0), as on DuckDB and Doris. "their user" from other sources is the same `user.*` sugar, not a `LEFT JOIN users`.
- *Ops.* `sql.build` also returns the normalized `state` and the source's `relations`; with no `variables` it shows the SQL for the last 7 days. `sql.unbuild` reasons carry `position` (byte offset) besides `line`/`column`. A saved SQL insight's `builder` is kept when it prints the (trimmed) query, re-derived from the query when it does not, and dropped when the query does not fit or is raw; an invalid state is `invalid_input`.
- *Backends.* DuckDB gains macros `toMonth`, `toDayOfMonth`, `toHour`, `toDayOfWeek`, `regexpExtract`, `hasAny`, `lengthUTF8` and `JSONExtract` (the `user.properties`/`groups` sugar had none on DuckDB; it returns the JSON value as text); Doris renames `regexpExtract` to `regexp_extract`. Known differences the tests normalize: `toString` of an unset user property is `''` on ClickHouse and NULL on DuckDB; a zoned bucket is local wall time on ClickHouse and the UTC instant on DuckDB; ClickHouse sugar joins (`session.*`) read 0 for a missing row. Goldens per dialect: `test/support/golden/*/builder/`.

### 7.5 Preview, chart, save

Every change debounces (400 ms) a preview run of the generated KetQL with `LIMIT` ≤ 100 (async, cancelled on the next change; `sql.estimate` warns above 1 billion rows read before running); the result table and a chart (`sql-chart.tsx`, viz chosen automatically: a bucket → line, one group-by and one measure → bar list, one number → number) sit in the sticky result column. ⌘Enter runs the full query (editor cap 10 000 rows). Save as an SQL insight, add to a dashboard (tile `insight` or inline `query`), export (§6), open in the SQL tab, ask the agent (§8).

### 7.6 Permissions and PII

The builder is a client of the SQL Ops: `sql:read` to open it, results and value suggestions need `pii:read` as raw SQL does (02 §10.7.4, review 6), runs are audited `read:sql.query` and kept in `sql.history`. `sql.build` and `sql.unbuild` return text only and need `sql:read`.

### 7.7 UX (DESIGN.md)

`BuilderLayout`: the 360 config column with inline rows (`Source [Events ▾]`, `+ Join`, `Columns [timestamp] [plan] [+]`, `Filter [event = purchase] [last 30 days] [+]`, `Summarize [Count ▾] by [+] per [day ▾]`, `Sort`, `Limit`) and the sticky result. Keyboard-first: every row is reachable with Tab, comboboxes filter as you type and show each field's type icon and description, `+` opens the add menu of the focused section, Backspace on a focused chip removes it, ⌘Enter runs, ⌘K lists the builder actions; screen readers get the row labels and a live region with the row count after each preview. Builder / SQL `PageTabs` in the page header; the dialect switch stays on the SQL tab.

**As built (Milestone I, #293).** `components/sql/query-builder.tsx` (`BuilderConfig`) over `lib/query-builder.ts` (the state types, the fields a picker offers, operators by type, output names, `readyState`, `previewQuery`); the route `/sql` holds the switch, the preview loop and saving. Differences from §7.5–§7.7:
- *Tabs.* "Builder | SQL" are state tabs under the page header (an underline `TabsList`), not link `PageTabs`: the mode lives in the per-env draft (`ket:sql:draft:<env>`, which now also keeps the builder state), so a saved insight's `?insight=` URL stays the only search param. The page opens on the tab last used; a saved SQL insight with a `builder` state opens on the Builder tab.
- *Rows.* Every part is a chip whose editor is a popover that applies as you edit; a chip added from a `+` menu opens at once and is dropped when it closes still empty. Half-made rows stay on screen but are left out of what `sql.build` gets (`readyState`), and so are sort keys and having rows naming an output that is gone. Fields come from `sql.schema` (columns typed by their column type; event properties on the views with `properties`; user properties once "their user" is joined or read; session columns once "their session" is; aggregated joins' measures) with a type icon and type hint; the `user` field takes `in_cohort`/`not_in_cohort` with the schema's cohorts. "their group" is not offered (there is no group property vocabulary to pick from); a query read back with `groups.*` keeps its refs as chips. An aggregated join edits its first measure, `within` and alias. Formulas: a comment-sized textarea, the function palette inserting `fn()` at the caret, an "Insert field" picker, a required name; a `columns.N.formula` build error shows inside the formula editor, any other build error under the config. `in_range` is offered for time fields; dashboard variables a built query reads run with the last 7 days.
- *Defaults.* Source `events`, "last 7 days", count per day, **sorted by the day ascending** (not by the first measure: a time series reads oldest first), limit 100. Changing the source starts over on that source (keeping the limit).
- *Preview.* Every change cancels the preview in flight and, after 400 ms, builds (`sql.build`) and checks `sql.estimate` (above 1 billion rows the preview waits for "Run anyway"; an estimate error runs anyway); the preview is the built query with its last `LIMIT` capped at 100. The last result stays on screen while the next preview runs. "Run full query" (⌘/Ctrl+Enter anywhere in the builder) runs the built query as is. The result column is the editor's result panel (Table, Chart with the automatic chart for the result's shape, the dialect SQL), so save-chart, add to dashboard and Export work the same; Export and Save use the built KetQL, and Save stores `builder` (the state `sql.build` normalized).
- *Switch.* Builder → SQL builds now if the debounced build has not answered, then opens the KetQL in the SQL tab. SQL → Builder keeps the state when the text is still what the builder wrote; otherwise `sql.unbuild` reads it, and a query that does not fit shows read-only (the text, the first reason as "Line l, column c: message", "Edit in SQL" and "Start a new builder query"; starting over replaces the SQL text on the next switch).
- *Keyboard.* `+` (actions `builder:add`) opens the add menu of the focused section or nested group; Backspace/Delete (`builder:remove`) on a chip removes it and moves focus to the row's first chip or `+`; ⌘K lists "Builder: add filter/columns/summarize/sort", "run full query" and "open in SQL" through a small page-actions registry (`lib/page-actions.ts`, a "This page" group in the palette). One persistent polite live region announces "Preview: n rows" / "n rows" after each run.

## 8. Agent help with queries

The dashboard agent (07 §5, the side panel) helps in the SQL editor and the visual builder. It never lives on its own page.

### 8.1 Inline (fast path, `sql.assist`)

One structured-output call to `ket.agent.fast` (like `insights.ask`, 07 §5.10) for quick tasks without a conversation:

| `task` | Input | Output |
|---|---|---|
| `write` | a description (+ the current query or builder state) | KetQL, or a builder state in the builder |
| `explain` | the query | a short explanation keyed to line ranges |
| `fix` | the query and the error (`details.line/column`, message) | the fixed query |
| `optimize` | the query, `sql.estimate` totals | a cheaper equivalent and why |
| `convert` | the query, from/to dialect (KetQL, ClickHouse, DuckDB, Doris) | the converted query |

Context: the editor text or builder state, dialect, selection, the last error, and the schema digest of `sql.schema` (views, columns, top properties with types, cohorts; cached per env `config_version`). Every returned query is validated with `sql.translate` (parse and names) and `sql.estimate` before it is shown, with one repair round trip on failure; `confidence < 0.6` offers "Continue in the agent panel" with the attempt. The result is shown as a diff to apply or dismiss; nothing runs: running it is a normal `sql.query` by the member. Permission `sql:read` and `agent:read`.

Surfaces: a "Fix" action on the editor's error marker and on the builder's error row; "Explain", "Optimize" and "Convert to …" in the editor's overflow and on a selection; in the builder, an "Ask" bar above the config column ("purchases per country last month") that turns a sentence into builder state (`task: write`, `target: builder`, validated through `sql.build`).

**As built (Milestone I, #294).** `Ket.Agent.SQLAssist` behind `sql.assist` (toolset `insights`, risk `read`, audited `read:sql.assist`, MCP `sql_assist`, not an agent tool; 30 calls a minute per member). Differences and decisions:
- *Input.* `task`, `target` (`editor` default, `builder` for `write` and `fix`), `prompt`, `query`, `dialect`, `to_dialect`, `selection` (text), `error` `{message, line, column}`, `state`, `estimate`, `params`, `variables` (absent: the last 7 days, as `sql.build`). A builder state is shown to the model as its canonical KetQL too, and the builder's state format is documented to the model by `sql.build`'s description.
- *Model answer.* `{query, state, summary, explanation: [{from_line, to_line, text}], confidence}`; explanation ranges are clamped to the explained text (selection, else query) and out-of-range items dropped. A builder answer may give KetQL instead of state; it is read with `sql.unbuild`.
- *Validation.* As the caller: builder state through `Builder.cast/build`, then `sql.translate` and `sql.estimate` (an estimate that cannot run, busy or unreachable, is no estimate rather than an error; `query_failed` and `invalid_input` are errors). `optimize` without totals measures the original first (`baseline_estimate`). A conversion to a raw dialect the active backend does not run cannot be checked: it returns with `validated: false`. A query still invalid after the one repair is never returned (`status: failed`, `query: null`).
- *Hand-off.* No run is started: `escalation` (`low_confidence`, `invalid`) and `handoff.message` (the request, the current query, the attempt and its errors) seed a new conversation in the agent panel; the member sends it.
- *Digest.* `sql.schema` cut to 40 views × 60 columns, 200 properties, 100 cohorts, group type names and the dialect, cached per `(env_id, config_version)` for 10 minutes; without a backend the view names alone (not cached).
- *UI.* The editor's toolbar gets an Assist menu (Write, Explain, Optimize, Convert to …; Explain works on the selection), the run error gets Fix, and every proposal opens as a line diff against the editor text with Apply / Dismiss (Apply replaces the text as one undoable edit; nothing runs). The builder's Ask bar (`components/sql/assist.tsx`, `BuilderAskBar`) shows the state change as added, removed and changed rows; #293 mounts it in the Builder tab.
- *Evals.* `bench/agent-evals/cases/sql_assist/*.json` run in `test/agent_eval/insights_eval_test.exs`: `sql.schema`, `sql.translate` and `sql.estimate` replay from each case's `tool_replay` (a list answers call by call, `{"$error": …}` is an error); builder state is cast and printed for real and proposals must parse as KetQL.

### 8.2 In the agent panel (helper)

The SQL page and the builder get the agent helper of 08 §13 (`components/agent/helper.tsx`, ⌘J): every message carries a new `workspace` kind `{kind: "sql", query, dialect, selection, error, last_result_meta}` or `{kind: "query_builder", state, generated_query, error}`. The agent uses `sql_schema`, `sql_column_values`, `sql_translate`, `sql_estimate` and `sql_query` (read-only, as the member) and answers changes with a new agent-only tool **`workspace_propose`** (`{text}` or `{state}` plus a summary): the panel shows a proposal card with the diff against the current editor text (Monaco diff) or the builder state (added, removed and changed rows), **Accept into editor** / Reject, consistent with the 07 §5.7 cards; accepting changes only the page's buffer (nothing is saved or run), and the run continues with "accepted" or "rejected: reason". Saving as an insight, adding to a dashboard and scheduling stay ordinary write proposals (#156).

**As built (Milestone I, #295).**
- *Where.* Not an embedded helper beside the editor: the SQL page registers its editor (SQL tab) or builder (Builder tab) as the *page workspace* (`components/agent/workspace.tsx`, `useRegisterPageWorkspace`), and the side panel's conversation (⌘J, and the hand-offs of `sql.assist` and "Create with agent") attaches it to every message instead of the editor's insert-target context. Members need `agent:read`; deciding a card needs `agent:write`, as every card.
- *Workspace.* `{kind: "sql", query, dialect, selection, error: {message, line, column}, last_result_meta: {columns, rows, truncated}}` and `{kind: "query_builder", state, generated_query, error}` (`agent.runs_create` / `agent.messages_send`; `Ket.Agent.Workspace` turns them into the `<workspace>` block, which names `sql_schema`, `sql_query` and, through `ops_call`, `sql_translate`, `sql_estimate`, `sql_column_values`).
- *`workspace_propose`.* An agent-local tool offered in every mode (ask included): `{text, dialect (default ketql)}` (≤ 256 KiB) or `{state}` plus `summary`. A state is cast and printed by `Ket.Query.Builder` (as `sql.build`), an invalid one is refused to the model; its canonical KetQL rides along as `query`. The card is a `proposal.created` with `kind: "workspace"`, op `workspace.propose` and risk read, with an id of the run's own rather than an `action_proposals` row (nothing runs on the server); the member decides it with `agent.proposals_decide`, approve resolves it `applied` and answers the agent "accepted: the member put it into the editor/builder (nothing was saved or run)", reject answers "not applied: rejected by the member: <note>", a message instead answers it not applied. The dashboard applies an accepted card at the click (`AgentWorkspace.accept`): text replaces the editor (switching from the builder to the SQL tab, dialect included), a state replaces the builder (switching to it). The diff is the inline assist's line diff and builder row diff (`WorkspaceProposalPreview`), not a Monaco diff editor.
- *Evals.* `bench/agent-evals/cases/sql_helper/*.json` (cassettes `bench/agent-evals/cassettes/<id>.json`, `upstream_responses` in order) run in `test/agent_eval/insights_eval_test.exs`: `agent.runs_create` with the workspace, `sql.query` from `tool_replay` (a list answers call by call, `$error` an error: `Ket.Agent.Tools` replay), the harness deciding each card from the case's `decisions`. Cases: propose → accept → run → fix the error → accept → run (ask mode); an invalid builder state refused then a valid one accepted; a reject with a reason then a second proposal (propose mode).

### 8.3 Evals

Recorded fixtures at $0 (OD-72), same runner as #113/#156: `bench/agent-evals/cases/sql_assist/*.json` (write, explain, fix with an error, optimize with estimate totals, convert KetQL → DuckDB and Doris, sentence → builder state), graded deterministically (parses, names valid, result equal to the fixture's ground truth via `tool_replay`), and `cases/sql_helper/*.json` (panel: propose a diff for the editor, accept, run, iterate on an error; builder: propose a state).

## 9. Ops and permissions

| Op | Permission | Scope | HTTP | Notes |
|---|---|---|---|---|
| `insights.query`, `insights.run` (changed) | as today | env | as today | kind `time_heatmap`, `$any` series, vizzes of §4 |
| `insights.export` | `insights:read` (+ `sql:read`, `pii:read` for SQL; `data:export` above the sync rows) | env | `POST /api/v1/environments/:env_id/insights/export` | §6.7; MCP `insights_export` |
| `dashboards.export` | `insights:read` | env | `POST /api/v1/environments/:env_id/dashboards/:id/export` | async, `exr_` |
| `dashboards.run` | `insights:read` | env | `POST /api/v1/environments/:env_id/dashboards/:id/run`, `POST …/views/:view_key/run` | §5.8 |
| `dashboards.views` | `insights:read` | project | `GET /api/v1/projects/:project_id/views` | every view key with the caller's source and `update_available` |
| `dashboards.view` | `insights:read` | project | `GET /api/v1/projects/:project_id/views/:view_key` | effective layout, `include_default` |
| `dashboards.view_save` | `insights:read` (personal), `insights:admin` (project) | project | `PUT /api/v1/projects/:project_id/views/:view_key` | `scope`, `tiles`, `variables`, `from_dashboard_id`, `expected_updated_at` |
| `dashboards.view_reset` | same as save | project | `DELETE /api/v1/projects/:project_id/views/:view_key` | `scope` |
| `dashboards.widgets` | `insights:read` | project | `GET /api/v1/projects/:project_id/widgets` | the catalog with permissions and config schemas |
| `dashboards.update` (changed) | `insights:write`; `sidebar` needs `insights:admin` | project | as today | `owner_id` (private), `sidebar` |
| `shares.create` (changed), `shares.export` (public) | as `shares.*` | env | `POST /api/v1/shares/export` | §6.9 |
| `reports.create/update` (changed) | as today | env | as today | `attachments` (§6.8) |
| `reports.export` (as built, #290) | `insights:read` | env | `POST /api/v1/environments/:env_id/reports/:id/export` | §6.8; sync, `exr_` source `report_file` |
| `sql.build` | `sql:read` | env | `POST /api/v1/environments/:env_id/sql/build` | builder state → KetQL + dialect SQL (§7.4) |
| `sql.unbuild` | `sql:read` | env | `POST /api/v1/environments/:env_id/sql/unbuild` | KetQL → state or `{fits: false, reasons}` |
| `sql.assist` | `sql:read` + `agent:read` | env | `POST /api/v1/environments/:env_id/sql/assist` | §8.1; MCP `sql_assist`; never runs the query |
| `agent.runs_create`, `agent.messages_send` (changed) | as today | | as today | `workspace` kinds `sql`, `query_builder`; agent-only tool `workspace_propose` (§8.2) |
| `insights.create/update` (changed) | as today | project | as today | SQL insights store the optional `builder` state |
| `exports.get_adhoc`, `exports.download` (changed) | `data:export`, or the creator with `insights:read` for `insight_file`/`dashboard_file` rows | env | as today | |

As built (Milestone I, #292): `sql.build` and `sql.unbuild` are registered as in the table (toolset `insights`, risk `read`, MCP `sql_build`/`sql_unbuild`); see §7.4's as-built note for their extra output fields.

`insights:admin` is added to the built-in owner, admin and project_admin roles (01 §4.5: a new action on the registered `insights` resource).

## 10. Script API

Scripts get capability `insights: "read"` (03 §7; `capabilities("all")` includes it, R-26) with `insights.run(id, opts)` (the saved insight's table and meta, as the script, masked unless `pii: true`) and `insights.export({insight} | {dashboard}, opts)` → a `KetFile` (≤ 8 MiB, the bridge file cap) to pass to `utils.discordWebhook` files or `utils.slackWebhook` attachments. Dashboard exports wait for the async job, so they belong in jobs and schedules (a sync hook hits its deadline). Both are bridge ops of the same-named Ops (`insights.run`, `insights.export`, `dashboards.export`).

As built (#287): bridge ops `insights.run` and `insights.export` (capability `insights:read`) run the Ops; `dashboards.export` answers `unavailable` until #289. As built (#289): the bridge op `dashboards.export` runs the Op; the shim's `insights.export({dashboard}, opts)` sends `wait: true, inline: true` and returns a `KetFile` (formats xlsx and svg today), so a dashboard export in a hook runs within that hook's deadline. The shim's `insights.run(id, opts)` calls `insights.export` with `format: "json"` and returns `{columns, data, meta: {name, rows, truncated}}` (so it is masked and audited like any export; review fix: it passes `store: false`, so a read stores no file, `adhoc_exports` row or link), `insights.export({insight}, opts)` asks for `inline: true` and returns a `KetFile`; `range: "28d"` becomes `variables.date_from: "-28d"`. The `@ket/script-types` format union still lists `csv xlsx png pdf` (the 03 §7 block is authoritative); `json` and `svg` work at run time. A file passed to `utils.discordWebhook` still goes through `net.fetch`, whose bridge request body is capped at 1 MiB, so files near the 8 MiB `KetFile` cap cannot be posted yet. Tested in the shim's Vitest suite with a fake bridge (the plan's weekly Discord example, PNG bytes in the multipart body), not through `scripts.test` on workerd.

```ts
// every Monday at 08:00: post the traffic punch card to Discord
capabilities({ insights: "read" });
schedules.cron("weekly-traffic", "0 8 * * 1").run = async () => {
  const png = await insights.export({ insight: "ins_01jdcweeklytraffic00000000" }, { format: "png", theme: "dark", scale: 2, range: "28d" });
  await utils.discordWebhook(secrets.ref("opsDiscord"), { content: "Traffic, last 4 weeks", files: [png] });
};
```

## 11. Test strategy

- Query: three-backend parity on the shared suite (CH, DuckDB real; Doris goldens) for every axes × measure × aggregate, segments in one scan, marginals of uniques equal to distinct counts, DST days in Europe/Rome and America/New_York, +05:30 and +05:45 zones forcing raw reads, `average` denominators with empty hours, summary facts on fixtures.
- Charts and views: Vitest with the mocked API (time heatmap rendering, keyboard grid, transpose, segment toggle, edit mode, hidden-tile merge on save, personal/project/default resolution); screenshot reviews light and dark at 1280/1024/768 (DESIGN.md harness) for the heatmap, every view and the export dialog; server PNG goldens next to the client screenshots for the same fixtures.
- Query builder: build → unbuild → build byte-identical on generated states; every operator × type and relation prints KetQL that translates and runs on CH and DuckDB and matches Doris goldens; non-fitting queries return reasons; PII masking and audit as `sql.query`; Vitest of the builder rows, keyboard paths and the two-way switch; screenshot reviews.
- Agent: `sql.assist` validation and repair with the mock provider; the eval cases of §8.3 on recorded fixtures.
- Export: CSV/XLSX round trips (formula-looking strings stay text, dates typed, image part present), PDF text extraction (title, range, table header), PNG decode and size, limits and truncation markers, masking without `pii:read`, audit rows for every server format, share-link rate limits.

## 12. Docs (markdown, R-4)

`docs/guides/time-heatmaps.md` (axes, measures, segments, zones, summary rules, SQL viz), `docs/guides/custom-views.md` (views, bands, defaults, permissions, pins, "Use as Overview"), `docs/guides/query-builder.md` (sources, relations, operators, formulas, switching to SQL, agent help and its tasks), `docs/guides/exporting.md` (formats, limits, PII, audit, API/MCP/script examples, report attachments, share-link exports, fonts via `KET_RENDER_FONTS_DIR`), and the generated REST/MCP/script references.

As built (#296): the four guides exist and are linked from `docs/guides/README.md`; the agent help is in `query-builder.md` (no separate guide). They describe what is built: `png`/`pdf` server exports, the XLSX Chart sheet and `KET_RENDER_FONTS_DIR` are documented as not yet available (§6.3 as built), and the dashboard's PNG comes from the browser. The generated REST/MCP/script references are #121's `mix ket.docs.gen`, which does not exist yet; the guides give the routes, MCP tool names and script calls by hand.

## 13. Risks and open questions (defaults chosen)

- **Server charts differ from screen charts** (ECharts vs uPlot). Default: accept, same tokens and rules, side-by-side screenshot review; the client "as shown" PNG covers exact copies.
- **Fonts**: labels in scripts Inter lacks (CJK, Arabic, emoji) render as boxes in server PNG/PDF until the operator adds fonts to `KET_RENDER_FONTS_DIR`. Default: ship Inter only (image size); the exporting guide says how to add Noto.
- **`pdf-lib` is unmaintained since 2021**. It is small, pure JS and runs inside the zero-capability sandbox on Ket-generated input only. Fallback: replace the PDF step with an SVG→PDF path if a bug blocks us.
- **Owner intent of "custom dashboard view"**: the plan reads it as customizable area views. The narrower reading (only pin any dashboard as a sidebar page and pick one as the home) is a subset: §5.7 delivers it even if the view rows were dropped.
- **Builder coverage**: tables the views expose change with plans 12/13 (`otel_*`, `request_traces`); the source list is read from `sql.schema`, so new views appear without builder code, but relations need a registry entry. Default: relations only for the tables listed in §7.3.
- **Agent proposals for editor text** are not Ops (nothing on the server changes), so they do not create `action_proposals` rows; the run transcript records the card and the decision. Default: keep them client-side; audit stays on the runs the member makes.
- Default view range 7d and heatmap range 28d; `insights:admin` for shared views; private dashboards included; report attachments off by default except `inline_charts`.
- `getWeekInfo()` is missing in some browsers; the fallback is Monday (R-12) with the weekend Saturday/Sunday.
