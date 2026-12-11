# Exporting insights, dashboards and reports

Any insight, dashboard tile, dashboard, view and report run can be downloaded as a file, from the dashboard, the
REST API, MCP and scripts. Every server export runs as the caller, masks PII the caller may not read, and writes a
sensitive-read audit row. Plan: `docs/plan/15-insight-charts-views-and-export.md` §6.

## Formats

| Format | What you get | Status |
|---|---|---|
| `csv` | the table "View as table" shows: UTF-8, header row, ISO 8601 times in the export zone, raw numbers; cells starting with `= + - @`, tab or CR get a leading `'` so spreadsheets never run them as formulas | available |
| `xlsx` | sheet **Data** (typed cells: numbers, dates as dates, percentages, text as inline strings so nothing is a formula; bold frozen header, autofilter, column widths) and sheet **Query** (name, id, kind, env, absolute range and zone, filters, sampling, generated at and by) | available; the Chart sheet waits for PNG |
| `json` | `{columns, rows, truncated}`: the shaped table (what scripts' `insights.run` reads) | available |
| `svg` | the chart drawn on the server (ECharts, same theme tokens and chart rules as the screen) | available |
| `png` | the chart as an image | from the browser (see below); the server answers `unavailable` until the render worker gets its PNG step |
| `pdf` | title, meta line, chart, summary and table | the server answers `unavailable` until the render worker gets its PDF step |

`shape: "long"` turns a wide table into one row per (bucket, series[, breakdown]). Time heatmaps export one row
per segment, row and column, zeros included.

Server charts are drawn by ECharts, not by the screen's uPlot: they follow the same tokens and rules, not the same
pixels. For an exact copy of what you see, use the browser PNG.

## From the dashboard

- **Insight page, builder and SQL editor**: the Export menu in the header (shortcut `E`): Download CSV, XLSX, PNG,
  PDF, Copy image, Export options…. It exports the query as it is on screen, unsaved edits included.
- **Insight tiles**: the Export submenu of the tile menu, with the dashboard's range, interval and filters applied.
- **Dashboards and views** (bands too): ⋯ → Export XLSX or Export image.
- **Reports**: the run page and the report page have an Export menu (XLSX, CSV, image).
- **PNG and Copy image** with theme Current and size As shown are taken from the screen in your browser: no Op,
  no audit row (they hold only pixels you already see). Another theme or size is rendered on the server; while
  the server has no PNG step, the browser rasterizes the server's SVG.
- **Export options…**: format, theme (Current, Light, Dark), scale 1×–3×, size presets (As shown, Slide
  1920 × 1080, Document 1200 × 675, Square 1080, Custom), rows (wide or long) for CSV/XLSX, table/chart/details
  for PDF and XLSX, paper (Letter in US/CA/MX/PH/CL/CO/VE locales, else A4) and orientation. The last choices are
  remembered in the browser.
- CSV downloads at once. XLSX, PDF and every dashboard export run in the background: a toast follows them and
  offers Download when the file is written. Members with `data:export` also find them on `/exports` for 7 days.

## Limits

| | |
|---|---|
| Rows | 100 000 per insight export (SQL sources: 99 999 rows and 16 MiB of data); the file says `truncated` (output, JSON body, XLSX Query sheet; CSV has no marker row) |
| Bigger raw data | `exports.create` (streamed CSV/JSONL/Parquet, `data:export`) |
| XLSX | 1 000 000 rows per sheet |
| Inline bytes | `inline: true` returns `content_base64` up to 8 MiB |
| Dashboards | at most 50 tiles (the dashboard limit); always queued |
| Dashboard / report image | at most 16 384 px tall |
| Render worker | `KET_RENDER_MAX_CONCURRENCY` renders per node (default 2); others wait up to 10 s, then `render_busy` (429); a render error is `render_failed` (422) |
| Kept | 7 days; signed download links last 24 h |

## Permissions, PII and audit

| Export | Needs |
|---|---|
| `insights.export` | `insights:read`; SQL sources also `sql:read` and `pii:read` (scripts pass on `sql:read`) |
| `dashboards.export` | `insights:read`; tiles you may not read are left out and named "hidden" on the cover |
| `reports.export` | `insights:read` |
| `shares.export` | the share token of a link made with downloads allowed |
| `exports.get_adhoc`, `exports.download` | `data:export`, or `insights:read` for your own insight/dashboard/report exports |

- Exports run the query as you. Without `pii:read` (agents never hold it) a breakdown on a PII-tagged property
  gets `[pii 1]`, `[pii 2]`, … labels in every format, chart labels included. Share links always mask. Scripts
  mask unless they hold `pii: true`.
- Every successful server export writes an audit row `read:insights.export`, `read:dashboards.export`,
  `read:reports.export` or `read:shares.export` with the format, the source (insight id, AST hash, SQL SHA-256,
  dashboard, report or run id), rows, bytes, truncation and surface; never the data or the SQL text. Refused or
  failed exports write none.
- Every export, sync or not, is an ad-hoc export row (`exr_`), listed and kept 7 days. Async ones send the
  `export.succeeded` / `export.failed` webhook events.

## REST

Insight (exactly one of `insight_id`, `ast`, `sql`):

```sh
curl -X POST -H "authorization: Bearer $KET_TOKEN" -H 'content-type: application/json' \
  "$KET_URL/api/v1/environments/$ENV/insights/export" \
  -d '{"insight_id": "ins_01jdcweeklytraffic00000000", "format": "csv",
       "variables": {"date_from": "-28d"}, "timezone": "Europe/Rome"}'
# → {"status": "done", "name": "...", "content_type": "text/csv", "bytes": 1234, "rows": 168,
#    "truncated": false, "url": "https://ket.example.com/api/v1/objects/…", "export_id": "exr_…", "expires_at": "…"}
```

```tryit op=insights.export
{"env_id": "env_01h455vb4pex5vsknk084sn02q", "insight_id": "ins_01h455vb4pex5vsknk084sn02q", "format": "csv",
 "variables": {"date_from": "-28d"}, "timezone": "Europe/Rome"}
```

Other inputs: `viz`, `theme` (`light`, `dark` or `{background, accent, contrast}`), `scale`, `width`, `height`,
`locale`, `segment` (a time heatmap segment), `title`, `include` (`{table, chart, metadata}`), `shape`, `paper`,
`orientation`, `params` (SQL), `inline`, and `async: true` (returns `{"status": "running", "export_id": …}`; poll
`GET /api/v1/environments/:env_id/adhoc_exports/:id`, download from `…/adhoc_exports/:id/download`).

Dashboard or view (`id` is a `dsh_` id or a view key; a view exports your effective layout):

```sh
curl -X POST -H "authorization: Bearer $KET_TOKEN" -H 'content-type: application/json' \
  "$KET_URL/api/v1/environments/$ENV/dashboards/overview/export" \
  -d '{"format": "xlsx", "variables": {"range": "7d"}, "wait": true}'
```

Formats `xlsx` (one sheet per tile plus Query) and `svg` (the whole grid as one image with a cover header);
`png` and `pdf` answer `unavailable` for now. Without `wait` the call returns `{status: "running", export_id}`;
with `wait: true` it returns the link (and `content_base64` with `inline: true`). The export freezes the visible
tiles, the variables, your masking and the clock at call time. A failing tile is named in the file, never fails it.

Report run (`run_id` defaults to the newest run with results):

```sh
curl -X POST -H "authorization: Bearer $KET_TOKEN" -H 'content-type: application/json' \
  "$KET_URL/api/v1/environments/$ENV/reports/$REPORT/export" -d '{"format": "csv"}'
```

Formats `xlsx`, `csv` (a zip with one CSV per tile), `svg`; `png`/`pdf` answer `unavailable` for now. The file is
built from the run's frozen results, never re-queried, and masked again with your set if you lack `pii:read`.

## MCP

The tools are `insights_export`, `dashboards_export` and `reports_export`, with the same inputs. They return the
signed link; a `png` result of at most 1 MiB comes back as an image content block so the model can look at the
chart (once the server renders PNG).

## Scripts

Capability `insights: "read"` (included in `capabilities("all")`):

```ts
// every Monday at 08:00: post last month's traffic table to Discord
capabilities({ insights: "read" });
schedules.cron("weekly-traffic", "0 8 * * 1").run = async () => {
  const file = await insights.export({ insight: "ins_01jdcweeklytraffic00000000" }, { format: "csv", range: "28d" });
  await utils.discordWebhook(secrets.ref("opsDiscord"), { content: "Traffic, last 4 weeks", files: [file] });
};
```

- `insights.run(id, opts)` returns `{columns, data, meta: {name, rows, truncated, exportId}}` (an audited, masked
  JSON export).
- `insights.export({insight} | {dashboard} | {report}, opts)` returns a `KetFile` (≤ 8 MiB). The format type
  lists `csv xlsx png pdf`; `svg` and `json` also work at run time, and `png`/`pdf` fail with `unavailable` until
  the server renders them. `range: "28d"`
  becomes `variables.date_from: "-28d"`. Dashboard exports wait within the call, so a sync hook may hit its
  deadline: use jobs and schedules. A report takes `{format, runId}`.
- Files posted through `utils.discordWebhook` go through `net.fetch`, whose request body is capped at 1 MiB.

## Report attachments

A report (`reports.create`/`update`, report editor switches) sets `attachments`, by default
`{"inline_charts": true, "xlsx": false, "csv": false, "pdf": false}`. Each run builds its files from the frozen
results and keeps them 7 days:

- **Email**: up to 20 chart images inline (SVG for now), plus the XLSX/CSV attachments; up to 15 MiB of files per
  message, the rest as links.
- **Slack** with a bot token: the text, then each file uploaded to the channel. An incoming-webhook Slack gets links.
- **Webhooks**: `files: [{name, title, content_type, bytes, url, expires_at}]` in the `report.run` payload.
- `pdf: true` answers `unavailable` until the PDF step lands. A file that cannot be built is left out; the text
  still goes.

Report results are masked unless the report's creator is a member with `pii:read` and every delivery is an email
to members who all hold `pii:read`. SQL tiles mask the cells of columns named like a PII-tagged property.

## Share-link exports

A share link made with **Allow downloads** (`shares.create` with `allow_export: true` and `export_formats`, any of
`csv xlsx png pdf`, default `["csv", "png"]`) shows an Export menu to its viewers. The public Op `shares.export`
(`POST /api/v1/shares/export`, REST only, the token is the credential) exports one tile (`tile_id`, `insight` for
an insight share) the way the share shows it: masked, rate limited to 10 a minute and 4 at once per link, audited
with the link as the actor. A link without downloads answers `not_found`; a format it does not allow,
`invalid_input`. Downloads are set when the link is made (there is no update). "Download PNG" on a share rasterizes
the server's SVG in the viewer's browser.

## Fonts

Server charts use the fonts the render worker ships. `KET_RENDER_FONTS_DIR` (extra `.ttf`/`.otf` files, at most
64 MiB, e.g. Noto CJK for Chinese, Japanese, Korean, Arabic or emoji labels) is reserved for the PNG and PDF steps
and is not read yet; SVG exports name their fonts and the viewer's system draws them.
