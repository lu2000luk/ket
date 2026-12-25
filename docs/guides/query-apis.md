# Query APIs: Tempo, Jaeger, Loki, Prometheus, Elasticsearch

Ket answers the read APIs of five observability tools over the data it stores, so Grafana, Jaeger UI, a Prometheus
server or your own scripts can query it without a plugin. The same languages work in Ket itself: in the Explore
editors, dashboard tiles and [scripts](../reference/scripts/observability-queries.md).

| API | Base path under `/obs/v1` | Reads |
|---|---|---|
| Tempo (TraceQL) | `/tempo` | spans |
| Jaeger | `/jaeger` | spans |
| Loki (LogQL) | `/loki` | logs, events, request traces |
| Prometheus (PromQL, remote read) | `/prometheus` | metrics, [product metrics](product-metrics.md), [machines](../hosting/krm/README.md) |
| Elasticsearch | `/es` | spans, logs, metrics, events, request traces |

`/obs/v1/metrics` is a scrape endpoint for [product metrics](product-metrics.md#scrape-them).

## Connect a client

1. Open **Settings → Observability** and choose **Create read key**. Any secret, service account or personal key with
   `analytics:read` and the `obs` [surface](../admin/keys.md) works.
2. Pick the client under **Connect** and copy the snippet. It is filled in with your URL, environment and key.
   [`obs_api.connect_snippet`](../reference/api/events/obs_api.connect_snippet.md) returns the same text for `grafana`,
   `prometheus`, `jaeger_ui` and `curl`.

```sh
export KET_OBS_KEY=ket_sk_…
export OBS="$KET_URL/obs/v1/e/$ENV_ID"

curl -G -H "Authorization: Bearer $KET_OBS_KEY" "$OBS/tempo/api/search" \
  --data-urlencode 'q={ status = error } | count() > 1'

curl -G -H "Authorization: Bearer $KET_OBS_KEY" "$OBS/loki/loki/api/v1/query_range" \
  --data-urlencode 'query={level="error"} |= "timeout"' --data-urlencode 'since=1h'

curl -H "Authorization: Bearer $KET_OBS_KEY" "$OBS/prometheus/api/v1/query" \
  --data-urlencode 'query=sum by (job) (rate(http_server_requests_total[5m]))'

curl -H "Authorization: Bearer $KET_OBS_KEY" -H "Content-Type: application/json" "$OBS/es/ket-events/_search" \
  -d '{"size": 0, "aggs": {"events": {"terms": {"field": "event"}}}}'
```

For Grafana also see [Grafana](../admin/integrations/grafana.md): the Ket plugin, generated dashboards and alerts.

### Name the environment

An environment key already belongs to one environment. Other keys name it in one of three ways:

- in the path: `/obs/v1/e/<env_id>/tempo`, which works with every client
- in the header `X-Scope-OrgID: <env_id>`, Grafana's tenant header
- as the user name of Basic authentication, with the key as the password

A key that names another environment than its own gets `403`.

### Personal data

Without `pii:read`, fields that identify people (user ids, email addresses, IPs and attributes your
[privacy settings](opentelemetry.md#storage-privacy-and-retention) mark) read `[masked]`, and a query that filters on
one is refused with `403`. Create the key without `pii:read` for shared dashboards.

## Tempo

Trace lookup (`/api/traces/<id>`, `/api/v2/traces/<id>`), search (`/api/search`), tags and their values, and metrics
(`/api/metrics/query_range`, `/api/metrics/query`).

| TraceQL | Works | Refused |
|---|---|---|
| Fields | `name`, `status`, `statusMessage`, `kind`, `duration`, `rootName`, `rootServiceName`, `traceDuration`, `span:id`, `trace:id`, `span:parentID`, `span.*`, `resource.*`, `.*` | `event:`, `link:`, `instrumentation:`, `parent.*` |
| Comparisons | `=` `!=` `>` `>=` `<` `<=` `=~` `!~`, `!= nil` | other uses of `nil`, look-around in a regex |
| Combining spans | `&&` `\|\|` `>` `>>` `<` `<<` `~` | negated and union forms, such as `!>>` and `&>>` |
| Pipeline | `count` `avg` `min` `max` `sum` with a comparison, `select`, `by` | `coalesce`, arithmetic |
| Metrics | `rate`, `count_over_time`, `min`/`max`/`avg`/`sum`/`quantile`/`histogram_over_time`, `by (…)` | `compare`, `topk`, `bottomk`, exemplars |

## Jaeger

Services, operations, trace search and trace lookup of Jaeger's `/api`, as used by Jaeger UI and Grafana's Jaeger data
source. The dependency graph is always empty.

## Loki

Range and instant queries, labels and their values, series, index statistics and live tail (a WebSocket, open for an
hour at most).

Stream labels are `service_name`, `level`, `severity_text`, `trace_id`, `event_name` and the log's attributes, with
dots written as `_`. Two more streams read other Ket data as log lines: `{__ket__="events"}` for analytics events and
`{__ket__="requests"}` for request traces.

| LogQL | Works | Refused |
|---|---|---|
| Line filters | `\|=` `!=` `\|~` `!~` | |
| Parsers and stages | `json`, `logfmt`, `line_format` with label names, `label_format`, `drop`, `keep`, label filters | `pattern`, `regexp`, `unpack`, `decolorize`, functions in `line_format` |
| Metrics | the `_over_time` functions, `rate`, `bytes_rate`, aggregations with `by`/`without` | `absent_over_time`, `offset`, subqueries, `label_replace`, `sort`, an operator between two metrics |

A query reads at most 50 000 lines, newest first. Narrow the range or the filter when a result says it was cut. The endpoints for log volume, detected fields and patterns do not exist, so Grafana hides those panels.

## Prometheus

`query`, `query_range`, `series`, `labels`, label values, `metadata` and `buildinfo`, and remote read.

Names follow the OpenTelemetry rules: dots become `_`, and units and `_total` are added
(`http.server.request.duration` in seconds is `http_server_request_duration_seconds`).

| `job` | Holds |
|---|---|
| a service name | the metrics that service sent over [OTLP](opentelemetry.md) |
| `ket.product` | [product metrics](product-metrics.md) |
| `krm` | machines; `instance` and `monitor` are the node's name. [All names](../reference/krm-metrics.md) |
| `railway`, `cloudflare` | [platform monitors](../hosting/krm/platform-monitors.md#metrics) |

| PromQL | Works | Refused |
|---|---|---|
| Selectors | all four matchers, ranges, `offset`, `@` | subqueries `[1h:5m]` |
| Functions | `rate`, `irate`, `increase`, `delta`, `idelta`, `deriv`, `resets`, `changes`, `*_over_time`, `histogram_quantile`, `label_replace`, `label_join`, `absent`, `sort`, math and date functions | `predict_linear`, `holt_winters`, `double_exponential_smoothing`, native histogram functions |
| Aggregations | `sum`, `avg`, `min`, `max`, `count`, `group`, `stddev`, `stdvar`, `topk`, `bottomk`, `quantile`, `count_values`, with `by`/`without` | |
| Operators | arithmetic, comparison with `bool`, `and`, `or`, `unless`, one-to-one matching with `on`/`ignoring` | `group_left`, `group_right` |

One query reads at most 1 000 000 points.

To query Ket from an existing Prometheus server, add it as remote read. Prometheus does not expand variables here:
write the key itself, or use `credentials_file`:

```yaml
remote_read:
  - url: https://ket.example.com/obs/v1/e/env_…/prometheus/api/v1/read
    name: ket
    read_recent: true
    authorization:
      type: Bearer
      credentials_file: /etc/prometheus/ket-key
```

## Elasticsearch

`_search`, `_msearch`, `_mapping` and `_field_caps` over five indices: `ket-spans`, `ket-logs`, `ket-metrics`,
`ket-events` and `ket-requests`. A search reads one index. It presents itself as version 8.15.0, which Grafana's data
source accepts.

| | Works | Refused |
|---|---|---|
| Queries | `bool`, `term`, `terms`, `match`, `match_phrase`, `range`, `exists`, `prefix`, `wildcard`, `ids`, `query_string` | other query types |
| Aggregations, two levels deep | `date_histogram` in UTC, `histogram`, `terms` (up to 1000), `filters`, `range`, `avg`, `sum`, `min`, `max`, `stats`, `value_count`, `cardinality`, `percentiles`, `top_hits` (up to 100) | others, other time zones |
| Endpoints | | `_count`, `_async_search`, `_pit`, scroll, `script_fields`, runtime mappings |

## Limits

Under **Settings → Observability**, or [`obs_api.settings_update`](../reference/api/events/obs_api.settings_update.md):

| Setting | Default | |
|---|---|---|
| `tempo`, `jaeger`, `loki`, `prometheus`, `elasticsearch`, `metrics` | on | a switch per API |
| `max_range_days`, `max_metrics_range_days` | 30, 400 | how far back a query reads; the second is for metrics |
| `max_traces`, `max_lines`, `max_series`, `max_points` | 5000, 5000, 500, 11 000 | the size of an answer |
| `timeout_s` | 30 | |
| `concurrency`, `rate_per_minute` | 4, 60 | per key; a Grafana board with many panels may need more |

## Errors

Errors have the shape of the API you called, so clients show them. The header `ket-request-id` finds the request in Ket.

| Status | Why | Do |
|---|---|---|
| `400` naming a function or operator | outside the subset above | rewrite the query |
| `401` | no key, or a wrong one | send `Authorization: Bearer <key>` |
| `403` | the API is switched off, the key lacks `analytics:read` or the `obs` surface or is for another environment, or the query filters on a masked field; the message says which | the switch, another key or another query |
| `404` | the path is not one Ket serves | check the base path |
| `429` | over the rate or concurrency of the key | raise the limits, or refresh less often |

## Related

- [OpenTelemetry (OTLP) ingest](opentelemetry.md): get traces, logs and metrics in
- [Dashboards](live-dashboards.md): PromQL tiles and variables
- [Prometheus, Loki and Tempo](../admin/integrations/prometheus-loki-tempo.md): the other direction, reading your own
  servers from Ket
