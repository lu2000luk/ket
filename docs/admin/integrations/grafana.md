<!-- ket: aliases=guides/integrations/grafana.md -->
# Grafana

Ket works with Grafana five ways:

- **Ket data in Grafana**: the Ket plugin, or Grafana's Infinity data source, calls the Op `insights.frame`, so
  panels and Grafana alerting run on saved insights and KetQL.
- **Grafana alerts in Ket**: a `grafana` integration is a webhook contact point; every alert becomes a Ket
  incident (with Ket's own, on `/alerts`).
- **Annotations both ways**: the same integration keeps Ket's [chart annotations](../../guides/annotations.md)
  (deploys, releases, flags, experiments, incidents, notes) and Grafana's in step.
- **Ket dashboards in Grafana**: the integration creates the Ket Prometheus, Loki and Tempo data sources and
  generated dashboards for nodes, runtimes, requests, logs, the AI gateway, scripts and Ket itself, and keeps
  them in sync.
- **Dashboards both ways as JSON**: [import](#import-a-grafana-dashboard) a Grafana dashboard into Ket, or
  [export](#export-a-dashboard-to-grafana-json) a Ket dashboard to Grafana. No integration needed.

Alerts from Ket to Grafana IRM use the [`grafana_irm` kind](README.md#kinds) (or the `irm_url` setting of the
`grafana` kind).

Grafana's built-in Prometheus, Loki, Tempo, Jaeger and Elasticsearch data sources also work, without a plugin:
[Query APIs](../../guides/query-apis.md).

## Ket as a data source (plugin)

The Ket plugin has an insight picker, a KetQL editor with completion, dashboard variables and annotation queries,
and a backend for Grafana alerting. If you cannot install plugins that Grafana Labs has not signed (Grafana Cloud),
use [Infinity](#ket-as-a-data-source-infinity).

### Install

Get `ket-ket-datasource-<version>.zip` from the `grafana-datasource-v<version>` release of the Ket repository, or
build it (`packages/grafana-datasource/README.md`). It needs Grafana 11.6 or later. The plugin is unsigned, so
Grafana must allow its id. With Docker Compose:

```yaml
services:
  grafana:
    image: grafana/grafana:12.1.1
    environment:
      GF_PLUGINS_ALLOW_LOADING_UNSIGNED_PLUGINS: ket-ket-datasource
      KET_URL: https://ket.example.com
      KET_ENV_ID: env_…
      KET_API_KEY: ${KET_API_KEY}
    volumes:
      - ./ket-ket-datasource:/var/lib/grafana/plugins/ket-ket-datasource:ro # the unzipped folder
      - ./ket-datasource.yaml:/etc/grafana/provisioning/datasources/ket.yaml:ro
```

Without Docker, unzip it into Grafana's plugin folder (`/var/lib/grafana/plugins`), set
`allow_loading_unsigned_plugins = ket-ket-datasource` under `[plugins]` in `grafana.ini` and restart Grafana. To drop
that setting, sign the plugin for your own Grafana: the steps are in `packages/grafana-datasource/README.md`.

### Connect

[`deploy/grafana-examples/ket-datasource.yaml`](../../../deploy/grafana-examples/ket-datasource.yaml) provisions the
data source; by hand it is **Connections → Add new connection → Ket**.

| Setting | `jsonData` key | Default | |
|---|---|---|---|
| Ket URL | (`url`) | | the address the Grafana server reaches Ket at |
| API key | (`secureJsonData.apiKey`) | | a secret key, or a service account token with `insights:read`; KetQL also needs `sql:read` and `pii:read` |
| Environment ID | `envId` | the key's | required for a key that is not bound to one environment |
| Project ID | `projectId` | looked up | only when the key has no `projects:read` |
| Timeout | `timeout` | 60 | seconds, 1 to 600 |
| Maximum response | `maxResponseMB` | 64 | MB per query, 1 to 1024 |
| Concurrent queries | `maxConcurrentQueries` | 8 | per panel or alert rule, 1 to 100 |
| Private CA certificate | `tlsAuthWithCACert`, `secureJsonData.tlsCACert` | off | PEM of the CA that signed Ket's certificate |
| Skip TLS verification | `tlsSkipVerify` | off | |

Restrict the key to the Grafana server's address with an IP allowlist. **Save & test** checks the key, the
environment and whether KetQL is allowed. Everyone who can query the data source in Grafana reads Ket with this key.

### Queries

- **Insight**: pick a saved insight. The dashboard's time range and interval replace the insight's own; the
  parameters of a saved SQL insight get an input each (empty: the insight's default).
- **KetQL**: a query in Ket's [KetQL](../../guides/query-builder.md). `{date_from}`, `{date_to}` and `{interval}` are
  the dashboard's range and interval.
- **Annotations**: Ket's chart annotations (deploys, releases, flags, incidents, notes), by kind, tag or text. Use it
  in **Dashboard settings → Annotations**. Annotations made on a single Ket dashboard or insight are left out
  unless you include them.

**Format** decides what panels get. *Time series* sorts by time and turns text columns into labels, one series per
value; graphs and alert rules need it. *Table* keeps Ket's rows; *Long table* has one row per bucket and series.

```sql
SELECT toStartOfHour(timestamp) AS time, event, count() AS n
FROM events
WHERE timestamp >= {date_from} AND timestamp < {date_to} AND event IN {event:Array(String)}
GROUP BY time, event
ORDER BY time
```

### Variables

- `{plan:String}` in KetQL takes the value of the dashboard variable `plan`, bound as a parameter, so no quoting is
  needed. A multi-value variable needs an array type: `{plan:Array(String)}`. An input below the editor overrides
  the value.
- `$plan` is replaced in the text: write `'$plan'` for one value and `IN ($plan)` for a multi-value variable, whose
  values are quoted for you. Quotes inside values are escaped.
- Variables also work in parameter values, tags, the time zone and the insight field.
- A query variable of type Ket lists the first text column of its query (or the columns `text` and `value`).

### Alerting

Grafana alert rules run insight and KetQL queries in the *Time series* format, with one alert instance per series.
Dashboard variables do not exist in alert rules: write the values into the query.

An error in a panel or rule says what to change (the key's permissions, the environment, the timeout). A warning on
the panel means Ket cut the result at 100 000 rows.

## Ket as a data source (Infinity)

1. Install the Infinity plugin (`yesoreyeram-infinity-datasource` 4.1.8 or later, Grafana 11.6+), e.g.
   `GF_INSTALL_PLUGINS=yesoreyeram-infinity-datasource`.
2. Create a read-only API key in Ket with `insights:read` on the project (KetQL and SQL panels also need
   `sql:read` and `pii:read`; without `pii:read`, values of PII-tagged properties are masked). Restrict it to
   Grafana's address with an IP allowlist.
3. Provision the data source with [`deploy/grafana-examples/ket-infinity.yaml`](../../../deploy/grafana-examples/ket-infinity.yaml)
   (set `KET_URL` and `KET_API_KEY` in Grafana's environment), or add an Infinity data source by hand with
   "Bearer token" auth and your Ket URL in "Allowed hosts".
4. Optional: [`ket-dashboards.yaml`](../../../deploy/grafana-examples/ket-dashboards.yaml) provisions the
   example dashboard [`ket-product.json`](../../../deploy/grafana-examples/ket-product.json) (events per hour,
   top events, a saved insight; set the Ket URL, environment and insight variables at the top).

A panel query is a URL query with the **backend** parser, method `POST` to
`<ket>/api/v1/environments/<env_id>/insights/frame` and a JSON body:

```json
{"insight_id": "ins_…", "from": ${__from}, "to": ${__to}, "interval_ms": ${__interval_ms}, "records": true}
```

The body takes exactly one of `insight_id`, `ast` (an `insights.query` input), `ketql` (a KetQL query) or `sql`
(`{query, dialect, params, variables}`), plus:

| Field | Meaning |
|---|---|
| `from`, `to` | the dashboard range: epoch milliseconds (`${__from}`, `${__to}`) or ISO 8601; they become the `date_from` / `date_to` variables (KetQL `{date_from}`, an insight's date range) |
| `interval_ms` | `${__interval_ms}`: the insight's `interval` becomes the largest of minute, hour, day, week, month that fits |
| `variables`, `params` | other variables (`filters`, `tz`, a SQL insight's own) and query parameters; an explicit `variables.date_from` wins over `from` |
| `timezone`, `shape` | the result's zone; `wide` (default, as "View as table" shows it) or `long` (one row per bucket and series) |
| `records` | also return the rows as objects, which Infinity reads without a column list |

The answer is `{fields: [{name, type}], rows: [[…]], records?: [{…}], meta: {rows, truncated, timezone}}` with
types `time` (epoch milliseconds), `number` and `string`. Set Infinity's root selector to `records` and declare the
columns you chart (time columns as `timestamp_epoch`); the example dashboard shows both a time series and a table.
Because the backend parser runs on the Grafana server, Grafana alert rules work on these queries. At most 100 000
rows are returned (`meta.truncated`).

## Grafana alerts into Ket

1. In Ket, add a `grafana` integration (project, environment or organization). Ket shows the inbound URL and a
   signing secret once (rotate it on the integration's Inbound tab; the old one keeps working for 24 hours).
2. In Grafana, add a contact point of type **Webhook**: URL = the inbound URL, method POST, and under
   "HMAC signature" the secret. If you set a timestamp header there, enter the same header name in the
   integration's "Timestamp header" (Ket then checks `<timestamp>:<body>` and refuses requests older than five
   minutes); a custom signature header goes in "Signature header".
3. Route alerts to the contact point with a notification policy.

Each element of `alerts[]` becomes an incident of source `grafana`, keyed by the integration and its `fingerprint`: firing opens it
(a repeat counts up the open one), resolved closes it. Labels and annotations (`annotation.<key>`) are kept, with
the generator, dashboard, panel and silence links as `url.*` labels. The `severity` label sets the severity
(`critical`, `error`, `warning`, `info`; `page`/`high` count as critical, `warn` as warning; anything else is an
error).

With **forward** on, new and resolved incidents are also sent through the scope's default alert routes (set on
`/alerts` → Settings), so a Grafana alert can reach Slack, PagerDuty or an n8n flow configured in Ket. An
environment install also runs the environment's `webhooks.receive:<integration name>` script handlers with
`{source: "grafana", status, incidents, raw}`.

## Annotations both ways

Give the integration the Grafana URL and a service-account token with the Editor role (it needs
`annotations:read`, `annotations:create`, `annotations:write` and `annotations:delete`); "Test connection" reads one
annotation to check them. Then choose the direction:

| `annotations` | What happens |
|---|---|
| `push` (default) | Ket's annotations are created, changed and deleted in Grafana |
| `pull` | Grafana's annotations appear on Ket's charts |
| `both` | both, and an edit on either side reaches the other |

| Setting | Default | |
|---|---|---|
| `annotation_kinds` | every kind except `ai_routing` | the kinds to push: `manual`, `api`, `deploy`, `release`, `flag`, `experiment`, `incident`, `broadcast`, `script_deploy`, `ai_routing`, `infra` |
| `annotation_tags` | all | pull only the Grafana annotations with one of these tags |
| `dashboard_uid` | organization-wide | push to and pull from this dashboard only |
| `tags` | none | extra tags on everything Ket pushes |
| `poll_interval_s` | 60 | how often Ket reads Grafana, 15 seconds to a day; Grafana has no webhook for annotations |
| `annotation_window_days` | 7 | how far back each pull looks, up to 90 days |

An integration of an environment pushes that environment's annotations and the project-wide ones, and puts what it
pulls in that environment. An integration of a project covers all its environments. An integration of the
organization only pushes: pulled annotations need a project to go to.

### What is pushed

Annotations of the whole project. Those made on one Ket dashboard or insight stay in Ket. A pushed annotation has
the tags `ket`, `ket:<environment slug>`, `ket:<kind>` and `ket:id:<ann_…>`, then its own tags (such as
`release:4.2.0` or `flag:new-checkout`) and the extra `tags`. Filter on them in a dashboard's annotation query
("Filter by: Tags"). Keep the `ket:id:` tag: Ket recognizes its copies by it.

Hiding an annotation in Ket, or switching its kind off, removes the copy in Grafana. Showing it again creates a new
one. An incident is a region that starts when it fires and gets its end when it resolves. Incidents of organization
and instance alert rules have no project and are posted once per change.

### What is pulled

Every annotation a person or another tool wrote, as kind Grafana, with Grafana's text, time and tags. Copies of
Ket's own annotations are never imported, also when two integrations or two Ket instances share a Grafana. For
older history, run a backfill ([`integrations.backfill`](../../reference/api/integrations/integrations.backfill.md))
with the range you want.

### Edits and deletions

| Change | Result |
|---|---|
| the text, time or tags of an annotation edited on one side | the other side follows (`both`) |
| both sides edited it between two pulls | different fields: both edits are kept; the same field: the later edit wins |
| Ket's annotation deleted in Ket | deleted in Grafana |
| Ket's annotation deleted in Grafana | hidden in Ket, marked "Deleted in Grafana"; **Show on charts** creates it in Grafana again |
| Grafana's annotation deleted in Grafana | deleted in Ket at the next pull |
| Grafana's annotation hidden in Ket | stays in Grafana, and stays hidden in Ket |
| Grafana's annotation deleted in Ket (API) | stays in Grafana, and the next pull brings it back: hide it instead |

With `push`, an edit or deletion made in Grafana is not read, so Ket's next change overwrites only the fields it
changes.

### When it does not work

Failed pushes retry with backoff for about 20 minutes, then hourly until Grafana takes them, and never hold up the
change itself. Changes made while the integration is disabled wait the same way. **Sync now** sends everything that
waits at once, and any annotation from before the integration. The integration's page shows the last pull with its
counts and its error.

| Message | Fix |
|---|---|
| `an organization integration cannot pull annotations` | add the Grafana integration in the project's or the environment's settings |
| Grafana answers 401 | the token is wrong or expired: create one for the service account and save it in the integration |
| Grafana answers 403 | give the service account the Editor role |
| `… synced annotations are missing in Grafana and no other can be read there` | the token may have lost read access, so Ket deleted nothing: give the service account `annotations:read` on the dashboard. If the annotations were deleted in Grafana, click **Sync now** |

## Dashboards in Grafana

The `dashboard_sink` capability (on by default) turns a `grafana` integration into a dashboard target for each
environment of the project. Open the integration from a project environment's settings: the **Grafana
dashboards** section works on that environment. Every action is also an Op (`grafana_dashboards.*`), so scripts
and agents can do the same.

Settings of the integration:

| Setting | Default | Meaning |
|---|---|---|
| `folder` | `Ket` | the Grafana folder the dashboards go to (created when missing) |
| `ket_url` | `KET_PUBLIC_URL` | the address Grafana reaches Ket at, for the data sources |
| `drift_policy` | `overwrite` | the policy new dashboards get (below) |
| `live_push` | off | stream KRM series to Grafana Live (below) |
| `live_metrics` | CPU, memory, network | the KRM metric names Live push sends |

The token needs the Editor role on the folder; data source provisioning needs Admin.

### Data sources

**Provision data sources** (`grafana_dashboards.provision_datasources`) creates or updates three data sources
for the environment: Ket Prometheus (`/obs/v1/e/<env>/prometheus`), Ket Loki and Ket Tempo, with uids
`ket-prom-<env>`, `ket-loki-<env>`, `ket-tempo-<env>`, linked trace to logs and trace to metrics. Each run mints a
new read key (`analytics:read` on the environment, `obs` surface only) that only Grafana sees, and revokes the
previous one. Provision first: the dashboards read these uids.

### Generated dashboards

**Generate dashboards** (`grafana_dashboards.generate`) shows what it creates, then pushes:

| Key | Dashboard |
|---|---|
| `fleet` | every node: up, CPU, memory, fullest disk, network; links to `node` |
| `node` | one node (`$monitor`): CPU, load, memory, swap, disks, network, temperatures, top processes, logs |
| `containers`, `gpus` | per container and per GPU |
| `runtime-<name>` | one per language runtime in use (JVM, Node.js, Python, Go, .NET, BEAM, Ruby, PHP-FPM) |
| `requests` | trace rate, errors and p95 by service, slowest traces |
| `logs` | volume by level and service, live logs |
| `ai` | AI gateway requests, tokens, cost, p95 latency and errors by model and provider |
| `scripts` | invocations, errors and p95 duration by script and hook |
| `ket-self` | the BEAM and Ket internals of the self-monitors |

The `ai` and `scripts` dashboards read product metrics (`ket_ai_*`, `ket_script_*`); tick "Create product
metrics" to create the missing ones (their series count against the environment's product series cap). Titles
start with "Ket · ", tags are `ket` and `generated`, and each dashboard links back to its Ket page.

### Sync and drift

Ket regenerates the dashboards hourly and with **Sync now**, and pushes those whose JSON changed. Before a push it
reads Grafana's copy; when its version moved since Ket's last push (someone edited it in Grafana), the
dashboard's policy decides:

| Policy | What happens |
|---|---|
| Overwrite | Ket's version is pushed; Grafana's version history keeps the edit |
| Keep theirs | the dashboard is detached: Ket stops pushing it |
| Push a copy | Ket pushes to `<uid>-ket` and leaves the edited dashboard alone (state "Edited in Grafana") |

**Changes** shows the paths that differed. **Detach** stops pushes by hand; **Sync** on a detached dashboard
attaches it again. **Delete** removes the dashboard from Grafana and Ket (`keep_in_grafana` keeps Grafana's).

### Grafana Live

With `live_push` on, Ket sends the newest point of each `live_metrics` series every second to
`POST /api/live/push/ket_<env>` (Influx line protocol), and the `node` dashboard gets streaming panels on
`stream/ket_<env>/<metric>` that update without querying Ket.

## Import a Grafana dashboard

**Dashboards → Import Grafana dashboard** takes the JSON file Grafana exports, pasted JSON, or a URL (a page of
grafana.com such as `https://grafana.com/grafana/dashboards/1860-node-exporter-full/`, or any address that answers
the JSON). The preview shows what every panel becomes before anything is written:

| Status | Meaning |
|---|---|
| Ready | the tile shows what the panel showed |
| Partly | the tile works, the line below it says what is missing (a transformation, a second query, a gauge drawn as a number) or what an action button runs |
| Unsupported | the query uses something Ket's query language lacks; the tile keeps the query and says what, and **Edit query** fixes it |
| As a note | Ket has no chart for the panel type; a text tile says so |

Map each data source to Ket metrics, logs or traces: the queries keep their text and run on the data of your
environment. Ket picks by the source's type (Prometheus and VictoriaMetrics, Loki, Tempo, Infinity panels that call
`insights.frame`); anything else starts as "Leave out". A dashboard holds at most 50 tiles, so leave some out of a
larger one: per tile, per row, or "Keep the first 50".

| Grafana | Ket |
|---|---|
| `timeseries`, `graph`, `barchart`, `trend`, `state-timeline` | a metric tile (line, area, bar, stacked) |
| `stat`, `gauge`, `bargauge` | one number per series, colored by the thresholds |
| `table` | the series as a table |
| `logs`, a TraceQL search | a log stream, a trace list |
| several queries in a panel | one tile with up to 10 queries, PromQL, LogQL and TraceQL mixed |
| rows | headings; a repeated panel or row is made once per current value of its variable |
| units, decimals, min, max, thresholds, legend | kept |
| `label_values()`, `custom`, `interval`, `textbox`, `constant` variables | dashboard params (`$node`, `${node:regex}` and `[[node]]` work in queries and titles; a value picked from `label_values()` matches as it is written, a typed or constant one inside `=~` is a regex) |
| other variables, annotations, transformations, overrides, value mappings | not applied; kept for the export |

Only the classic dashboard JSON is read, not Grafana's v2 (`elements`) schema: in Grafana's export dialog pick the
classic model. The Ops do the same: `dashboards.import_grafana_preview`, then `dashboards.import_grafana`.

```bash
curl -X POST "$KET_URL/api/v1/projects/$PROJECT/dashboards/grafana" \
  -H "authorization: Bearer $KET_API_KEY" -H "content-type: application/json" \
  -d '{"env_id": "env_…", "url": "https://grafana.com/grafana/dashboards/1860-node-exporter-full/", "skip": ["g17"]}'
```

A download may take `KET_GRAFANA_IMPORT_TIMEOUT_MS` and be `KET_GRAFANA_IMPORT_MAX_KB` large. A Grafana on your
private network works; loopback, link-local and cloud metadata addresses are refused, so import the JSON file there.

An export of another Ket can hold action buttons. The preview names the script and job each one runs, and an imported
button always asks before it runs: leave it out when you do not trust the file.

## Export a dashboard to Grafana JSON

**Export to Grafana JSON** in a dashboard's ⋯ menu (or its row on `/dashboards`) gives a file for Grafana's
**Dashboards → New → Import** (`GET /api/v1/projects/:project_id/dashboards/:id/grafana?env_id=…`).

- **Data sources**: "Ask on import" makes Grafana ask for a Prometheus, Loki and Tempo data source; "Ket's
  provisioned" names the ones [Provision data sources](#data-sources) created.
- **Insights use**: the Infinity plugin, or Ket's own plugin (`target_plugin: ket`).

| Ket tile | Grafana panel |
|---|---|
| metric | `timeseries`, `stat` or `table` with the tile's PromQL, or the PromQL of its metric |
| log volume, log stream | `timeseries` with LogQL, `logs` |
| trace stats, trace list | `timeseries` with TraceQL metrics, a TraceQL search |
| web vitals, node status, top processes | `stat` over TraceQL, `state-timeline` and `table` over Prometheus |
| insights, KetQL and SQL queries | panels over `insights.frame` |
| external (connector) | the same query; pick the data source on import |
| text | `text`; widgets and action buttons become a note |

The dialog lists the panels that differ. Every panel carries the tile it came from (`ket`), so an export imported
back into Ket is the same dashboard. A dashboard imported from Grafana exports its original panels, with the fields
Ket does not show, for every tile you did not change.
