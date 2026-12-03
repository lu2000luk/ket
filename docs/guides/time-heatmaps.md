# Time heatmaps

A time heatmap shows when something happens: a weekday × hour punch card, a day-of-month × hour grid, a
date × hour grid or a GitHub-style calendar, with row and column totals, segment toggles ("All traffic | Bots")
and a one-line summary such as "Busiest on Mon around 16, in your time zone". It runs on ClickHouse, DuckDB and
Doris with the same results. Plan: `docs/plan/15-insight-charts-views-and-export.md` §3.

## Make one

Insights → New → kind **Time heatmap**. Pick one series (`Any event` is first in the event picker), the measure,
the axes, the aggregate, the time zone, the week start, the colour scale and the segments. The query lives in
`?q=` like every insight, so the URL is shareable. Save it as an insight or add it to a dashboard.

The same spec runs through `insights.query` (REST `POST /api/v1/environments/:env_id/query`, MCP
`insights_query`):

```jsonc
{
  "kind": "time_heatmap",
  "date_range": { "from": "-28d" },
  "series": [ { "event": "$any", "math": "total" } ],
  "exclude_bots": true,
  "time_heatmap": {
    "axes": "weekday_hour",
    "aggregate": "sum",
    "timezone": "viewer",
    "week_start": "locale",
    "scale": "sqrt",
    "marginals": true, "summary": true,
    "segments": [
      { "key": "all",  "label": "All traffic" },
      { "key": "bots", "label": "Bots", "bots": "only" }
    ]
  }
}
```

## Axes

| `axes` | Rows × columns | One cell is | Longest range |
|---|---|---|---|
| `weekday_hour` | 7 weekdays × 24 hours | every occurrence of that weekday and hour | any |
| `monthday_hour` | 31 days of the month × 24 hours | every occurrence of that day and hour | any |
| `date_hour` | dates × 24 hours | one hour | 92 days |
| `calendar` | weeks × 7 weekdays | one day | 3 years |

The builder warns before running a `date_hour` range over 92 days or a `calendar` over 3 years.

## Measures and aggregate

- `math`: `total`, `unique_users`, `unique_sessions`, or `sum avg min max median p90 p95 p99` of a numeric
  property (`prop`). `dau`, `wau`, `mau`, `per_user_avg` and `first_time` are refused: they mean nothing per cell.
- Filters, cohorts, test-account and bot exclusion work as in trends. `compare`, `formula` and `breakdown` are
  refused (segments replace breakdowns here).
- `aggregate: "sum"` (default): the measure over every event in the cell. Uniques are distinct counts over the
  cell, never sums of daily counts.
- `aggregate: "average"`: the measure per occurrence of the cell (per Monday 16:00 in the range), so a range with
  five Mondays and four Sundays compares fairly. Ket counts the occurrences from the range and the zone; an hour
  with no events counts as 0. Row, column and grand totals are per day.
- `sampling` works for `total` and property `sum` (values scaled); automatic sampling does not apply.

## Segments

Up to 6 named segments, each a set of extra `filters` plus `bots` (`exclude` default, `include`, `only`). All
segments come from **one scan**, so the toggle above the chart never re-queries. With no segments there is one
implicit segment. In the builder, "Add bots segment" adds "All traffic" and "Bots" at once; drag handles or arrow
keys reorder them. On a dashboard the selected segment stays in the URL (`?seg.<tileId>=`).

## Time zone, week start and locale

- `timezone`: `project` (default), `viewer` (the browser's zone, sent with each run; a share-link viewer, a report
  or an API call without one gets the project's) or an IANA name such as `Europe/Rome`. The result's
  `meta.timezone` and `meta.timezone_source` say which zone was used.
- Buckets follow the zone's wall clock: a spring-forward day has no 02:00 and a fall-back day counts 01:00 twice.
  The `average` denominator knows both.
- The server always returns ISO weekdays (1 = Monday … 7 = Sunday). The chart rotates them to the viewer's first
  day of the week (`Intl.Locale#getWeekInfo`, else Monday) or to `week_start` (`monday`, `sunday`, `saturday`),
  and uses the locale's weekend (else Saturday/Sunday) for the summary rules. The client sends a non-default
  weekend as `time_heatmap.weekend`; nothing locale-specific is saved in the insight.
- Ranges in zones with a sub-hour offset (Asia/Kolkata, Asia/Kathmandu, Australia/Adelaide) read raw events instead
  of the hourly rollup; the results are the same, only slower.

## Summary line

The server returns facts, the browser phrases them. Rules, first match wins:

| `summary.kind` | When | Text |
|---|---|---|
| `sparse` | fewer than 20 events or fewer than 5 non-zero cells | "Not enough data yet" |
| `flat` | the largest cell is at most 1.5 × the mean of non-zero cells | "Spread evenly across the week" |
| `weekday_band` | weekdays hold ≥ 85 % and their peaks fall in one 1–4 hour band | "Busiest on weekdays between 9 and 12" |
| `weekend` | the weekend holds ≥ 60 % | "Busiest on weekends around 11" |
| `peak` | otherwise | "Busiest on Mon around 16" (or "between 14 and 17") |
| `peak_day` | `calendar` and `date_hour` | "Busiest on 3 Nov" |

The band is the run of neighbouring hours (wrapping midnight, at most 4) whose cells reach 70 % of the peak. The
line ends with ", in your time zone" when the viewer's zone was used, or with the project zone's name when it
differs from the viewer's.

## Reading the chart

- Darker cells hold more; the "Less … More" legend shows the minimum and maximum. `scale` (`sqrt` default,
  `linear`, `log`) changes how fast the colour ramps.
- Bars above the grid are column totals, numbers on the right row totals (`marginals: false` hides both).
- Hover or focus a cell for its value, its share of the row and the zone. The grid is keyboard navigable: arrows,
  Home/End (Ctrl for the corners), PageUp/PageDown, Escape hides the tooltip. "View as table" shows the numbers.
- Narrow tiles transpose the grid (hours as rows) once the cells would get too small; very narrow tiles hide the
  totals.

## From SQL

Any SQL insight can be drawn as a time heatmap, which covers `ai_requests`, `crashes`, `feedback`, `otel_*` and
every other table of the SQL editor. Return a row key, a column key and a value (and optionally a segment):

```sql
SELECT toDayOfWeek(timestamp, 0, {tz}) AS dow,
       toHour(timestamp, {tz})         AS hour,
       count()                         AS n,
       if(http_status >= 400, 'Failed', 'Succeeded') AS kind
FROM ai_requests
WHERE timestamp BETWEEN {date_from} AND {date_to}
GROUP BY dow, hour, kind
```

with `viz: {"type": "time_heatmap", "axes": "weekday_hour", "row": "dow", "col": "hour", "value": "n",
"segment": "kind"}`: each distinct `kind` becomes a segment. `{tz}` is `variables.tz` when the call sets it, else the project's zone, else UTC.
Totals and the summary are then computed from the cells by summing, so for distinct counts the totals are sums of
cell counts, not distinct counts. `calendar` SQL results get no summary.

In the SQL editor itself the `time_heatmap` viz can also bucket a timestamp column (`x`) in the browser.

## Export and scripts

Time heatmaps export like every insight (see [Exporting](exporting.md)): CSV and XLSX get one row per segment,
row and column (zeros included). Scripts read the same table with `insights.run(id)`.
