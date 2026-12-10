# Grafana

Ket works with Grafana three ways:

- **Ket data in Grafana**: Grafana's Infinity data source calls the Op `insights.frame`, so panels and Grafana
  alerting run on saved insights, insight queries and KetQL.
- **Grafana alerts in Ket**: a `grafana` integration is a webhook contact point; every alert becomes a Ket
  incident (with Ket's own, on `/alerts`).
- **Ket changes in Grafana**: the same integration posts annotations for deploys, flag changes, release deploys,
  experiments and incidents.

Alerts from Ket to Grafana IRM use the [`grafana_irm` kind](README.md#kinds) (or the `irm_url` setting of the
`grafana` kind). A Ket plugin for Grafana with its own query editor is planned separately; Infinity works today.

## Ket as a data source (Infinity)

1. Install the Infinity plugin (`yesoreyeram-infinity-datasource` 4.1.8 or later, Grafana 11.6+), e.g.
   `GF_INSTALL_PLUGINS=yesoreyeram-infinity-datasource`.
2. Create a read-only API key in Ket with `insights:read` on the project (KetQL and SQL panels also need
   `sql:read` and `pii:read`; without `pii:read`, values of PII-tagged properties are masked). Restrict it to
   Grafana's address with an IP allowlist.
3. Provision the data source with [`deploy/grafana/provisioning/ket-infinity.yaml`](../../../deploy/grafana/provisioning/ket-infinity.yaml)
   (set `KET_URL` and `KET_API_KEY` in Grafana's environment), or add an Infinity data source by hand with
   "Bearer token" auth and your Ket URL in "Allowed hosts".
4. Optional: [`ket-dashboards.yaml`](../../../deploy/grafana/provisioning/ket-dashboards.yaml) provisions the
   example dashboard [`ket-product.json`](../../../deploy/grafana/dashboards/ket-product.json) (events per hour,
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

Each element of `alerts[]` becomes an incident of source `grafana`, keyed by its `fingerprint`: firing opens it
(a repeat counts up the open one), resolved closes it. Labels and annotations (`annotation.<key>`) are kept, with
the generator, dashboard, panel and silence links as `url.*` labels. The `severity` label sets the severity
(`critical`, `error`, `warning`, `info`; `page`/`high` count as critical, `warn` as warning; anything else is an
error).

With **forward** on, new and resolved incidents are also sent through the scope's default alert routes (set on
`/alerts` → Settings), so a Grafana alert can reach Slack, PagerDuty or an n8n flow configured in Ket. An
environment install also runs the environment's `webhooks.receive:<integration name>` script handlers with
`{source: "grafana", status, incidents, raw}`.

## Annotations from Ket

Give the integration the Grafana URL and a service-account token with the Editor role
(`annotations:create`); "Test connection" reads one annotation to check them. Optional: a dashboard UID (else the
annotations are organization-wide), the annotated events and extra tags.

| Event | When |
|---|---|
| `deploys` | a script deploy or rollback, canary steps, promotions and rollbacks, a quarantined script |
| `flags` | flag rule changes, halted rollouts, failed scheduled changes |
| `releases` | a release deploy (`releases.deploy`) |
| `experiments` | an experiment started, stopped or concluded |
| `incidents` | an incident fires (a point) and resolves (a region from firing to resolved) |

Every annotation is tagged `ket`, the environment slug and the event kind, plus details such as
`script:<slug>` or `release:<version>`; filter on them in a dashboard's annotation query ("Filter by: Tags").
Failed posts retry with backoff for about 20 minutes and never hold up the change itself.
