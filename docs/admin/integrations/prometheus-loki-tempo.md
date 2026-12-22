<!-- ket: aliases=guides/integrations/prometheus-loki-tempo.md -->
# Prometheus, Loki and Tempo

Ket reads metrics, logs and traces you already keep in Prometheus (or Mimir, Thanos, VictoriaMetrics), Loki and
Tempo, including Grafana Cloud. The data stays there: every read is a live query with Ket's limits on top of the
server's own.

You can use them in four places:

- **Dashboards**: an *External query* tile draws a PromQL or LogQL range query as a chart (or a log or trace
  table) under the dashboard's time range.
- **Alert rules**: the metric *Prometheus query* (`connector_query`) evaluates a PromQL instant query every minute,
  one value per series.
- **Scripts**: `utils.app.db("<name>")` returns a typed client (`query`, `queryRange`, `logs`, `trace`,
  `search`, ...).
- **App API and MCP**: Op `connectors.query` (and `integrations.query` for an integration install).

## Connect one

Create a connector of kind `prometheus`, `loki` or `tempo` (`/connectors`, or `connectors.create`) and configure
it per environment (`connectors.configure`), so staging can read the staging Prometheus under the same name:

| Setting | Meaning |
|---|---|
| `base_url` | The API root: Prometheus up to (not including) `api/v1` (Grafana Cloud: `https://prometheus-<zone>.grafana.net/api/prom`), Loki up to `loki/api/v1`, Tempo up to `api/` (Grafana Cloud: `https://tempo-<zone>.grafana.net/tempo`) |
| `tenant` | Sent as `X-Scope-OrgID` for multi-tenant Mimir, Loki and Tempo |
| `headers` | Extra non-secret headers |
| credentials | `bearer_token`, or `username` + `password` (Grafana Cloud: the instance id and an access-policy token with `metrics:read`, `logs:read` or `traces:read`), or secret `headers` |

The connection URL form works too: `https://12345:glc_token@prometheus-prod-01-eu-west-0.grafana.net/api/prom?tenant=team-a`
puts the user info into basic auth and `tenant` into the setting. `connectors.test` runs `vector(1)` on Prometheus,
lists labels on Loki and tags on Tempo.

The same three kinds exist as integrations (`/settings/integrations`, Observability group) for teams that keep
data sources next to their other tools; an install runs the same queries through `integrations.query`
(`{"op": "query_range", "query": "...", "start": ..., "end": ..., "step": ...}`). Dashboards, alert rules and
scripts name a connector.

## Limits

| Kind | Per call |
|---|---|
| prometheus | 500 series and 200 000 points (the rest is cut, `truncated: true`); a range query may not have more than 11 000 steps per series; the call's timeout is also sent as Prometheus' `timeout` |
| loki | `limit` 1..5000 lines (default 100), at most 5000 lines in all |
| tempo | `limit` 1..100 traces (default 20); a trace keeps at most 5000 spans |
| all | 4 MiB reply (a larger one is an error, not a cut result), the connector's timeout, cache (`cache_ttl_ms`), circuit breaker and concurrency limits |

Times are unix seconds (values above 10^11 are read as milliseconds) or ISO 8601 strings. `step` is seconds or a
duration such as `30s`, `5m`, `1h`; without one Ket picks range / 250.

## Results

Prometheus queries and Loki metric queries (`rate(...)`, `count_over_time(...)`) return series:

```json
{
  "result_type": "matrix",
  "series": [{ "labels": { "job": "api" }, "points": [[1767225600, 12.5], [1767225900, 13.1]] }],
  "truncated": false,
  "warnings": []
}
```

Values are numbers; `NaN` and infinities are `null`. Loki log queries return
`{"result_type": "streams", "streams": [{"labels": {...}, "entries": [[unix_seconds, "line"]]}]}`. A Tempo trace
comes back in the shape of Ket's own trace view (`trace_id`, `spans` with `offset_ns`, `duration_ns`, `service`,
`status`, `attributes`), so the dashboard opens it in the same waterfall.

## Dashboards

*Add tile → External query*: pick the connector, what to run (range query, instant query, logs, trace search or one
trace), the query and an optional step or line limit. The tile follows the dashboard's range and refresh. In the
query, `$__interval` becomes the step, `$__range` the range (`3600s`) and `${name}` a dashboard parameter, the
way Grafana writes them:

```promql
sum by (job) (rate(http_requests_total{env="${env}"}[$__interval]))
```

Members who see the dashboard need `connectors:read` to see the tile's data.

## Alertmanager into Ket

The `prometheus` integration also receives that server's alerts: point an Alertmanager webhook receiver at its inbound
URL, see [Alertmanager](alertmanager.md#with-the-prometheus-data-source).

## Alert rules

Pick the metric *Prometheus query*, the connector and the PromQL. Each returned series is its own group (its
labels become the incident's labels, plus `env` for a project or organization rule); the comparison runs on its
value. A query that returns nothing is "no data" and follows the rule's no-data setting.

```promql
sum by (service) (rate(http_requests_total{code=~"5.."}[5m])) / sum by (service) (rate(http_requests_total[5m]))
```

with `> 0.05` fires per service when more than 5 % of its requests fail.

## Scripts

```ts nocheck needs a project with connectors named metrics, logs and traces
const prom = utils.app.db("metrics");     // a prometheus connector
const now = await prom.query('sum(up{job="api"})');
const day = await prom.queryRange("sum(rate(http_requests_total[5m]))", { start: Date.now() - 86_400_000, step: "5m" });

const loki = utils.app.db("logs");        // a loki connector
const errors = await loki.logs('{app="api"} |= "error"', { limit: 50 });

const tempo = utils.app.db("traces");     // a tempo connector
const slow = await tempo.search("{ duration > 2s }", { limit: 10 });
const trace = await tempo.trace(slow.traces[0].trace_id);
```

The script needs the connector in its `connectors` capability, like any connector. Generated types
(`ket types`) give each connector its own client (`Ket.PrometheusClient`, `Ket.LokiClient`, `Ket.TempoClient`).
