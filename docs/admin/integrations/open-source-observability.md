# OpenObserve, SigNoz, Uptrace, HyperDX, ClickHouse and Elastic

If your traces, logs and metrics already live in one of these backends, Ket can read them there, copy them, and send
its own data to them. Each backend is an integration kind (`/settings/integrations`, Observability group):

| Kind | Backend | Pull and backfill | Live queries | Ket's data sent |
|---|---|---|---|---|
| `openobserve` | OpenObserve | traces, logs, metrics | traces, logs, metrics | traces, logs, metrics (OTLP) |
| `signoz` | SigNoz Cloud and self-hosted | traces, logs, metrics | traces, logs, metrics | traces, logs, metrics (OTLP) |
| `uptrace` | Uptrace Cloud and self-hosted | traces, logs, metrics | traces, logs, metrics | traces, logs, metrics (OTLP) |
| `hyperdx` | HyperDX, ClickStack | traces, logs, metrics | traces, logs, metrics | traces, logs, metrics (OTLP) |
| `otel_clickhouse` | Any ClickHouse the Collector's ClickHouse exporter writes to | traces, logs, metrics | traces, logs, metrics | none: use your Collector |
| `elastic_apm` | Elastic Observability, self-managed or Cloud | traces, logs, metrics | traces, logs, metrics | traces, logs, metrics (OTLP protobuf) |

- **Pull** copies new data into the environment every `interval_s`; **backfill** (`integrations.backfill`) copies a
  past range. Copied rows carry `source = import:<kind>`, so they never mix with what your services send to Ket.
- **Live queries** answer `/traces`, `/logs`, `obs.query` and `integrations.query` without copying anything.
- **Push**: `obs.push_guide` returns a Collector or Grafana Alloy configuration that sends the same data to the backend
  and to Ket. This is the cheapest way to have both, and the only one without a delay.

In the dashboard, the page of the integration has a tab for each: **Pull**, **Federation** (live queries, with a test
query), **Backfill** and **Forwarding**. The form that adds one shows what the kind can do and the push configuration.

## Shared settings

| Setting | Meaning |
|---|---|
| `base_url` | The backend's API (each kind's section says which) |
| `pull_signals` | Which of `traces`, `logs`, `metrics` to pull |
| `services`, `exclude_services` | Keep or skip services by name; the backend applies the filter |
| `pull_filter` | Copy only items this [KEX](../../reference/kex.md) expression is true for, with the variables of a [forward rule](../../guides/opentelemetry.md#forwarding-to-other-backends): `signal != "logs" \|\| severity >= 13`. It is asked of every signal, and only logs have a `severity`: without `signal != "logs"` the example drops all traces and metrics. A trace stays whole when one of its spans (in the same read) matches. Ket applies the filter after reading, so the backend still answers for every item; a run counts what it left out as `filtered` and names a signal it kept nothing of in `filtered_out`. A filter this version of Ket cannot read stops the pull without losing anything. "Import this trace" ignores the filter |
| `federated_signals` | Which signals live queries ask this backend for (default: all it can answer) |
| `interval_s`, `overlap_s` | Pull every 15 to 3600 seconds (default 60), re-reading the last 0 to 3600 seconds (default 120) for late data; duplicates are dropped |
| `max_items_per_min`, `page_size` | The pull budget (default 60 000) and the items per read (at most 10 000) |
| `timeout_s` | The limit of one request, 1 to 60 seconds (default 15) |
| `trace_lookback_days` | How far back a trace is looked up by its id, 1 to 365 days (default 7) |
| `export_endpoint` | Where Ket sends its own data, when that is not `base_url` |
| `signals` | Which of Ket's data is sent (script spans, AI spans, script logs, crash logs, request traces) |

Metrics are pulled by name: without `metric_selectors` (or `metric_names`) no metric is copied. A backend that answers
`429` stops a pull until its next run; a backfill waits the time the backend asks for (at most a minute, five times).
A window with more items than one read holds is split in half until it fits.

## OpenObserve

`base_url` is the server without a path (`https://api.openobserve.ai`, `http://openobserve:5080`). Set `organization`,
`traces_stream` and `logs_stream` when they are not `default`. Credentials: `username` (an email) and `password`: a
user's, or a service account's email and token.

`metric_selectors` are PromQL selectors, read every `step_s` seconds through OpenObserve's Prometheus API.

OpenObserve stores attribute names in lower case with underscores: `http.route` becomes `http_route`, and the resource
attribute `k8s.pod.name` becomes `service_k8s_pod_name`. Copied items keep those names (resource attributes without
the `service_` prefix); filters accept either form.

## SigNoz

`base_url` is SigNoz itself (`https://<tenant>.<region>.signoz.cloud`, `http://signoz:8080`). `api_key` is a service
account key with the viewer role; Ket sends it as `SigNoz-Api-Key`. Ket uses the v5 query API, so SigNoz must be a
version that has `/api/v5/query_range`.

`metric_selectors` are PromQL. Quote OpenTelemetry names: `{"http.server.request.duration.count"}`.

To send Ket's data, set `export_endpoint` to the collector (`http://<host>:4318`) or to
`https://ingest.<region>.signoz.cloud` with the `ingestion_key`.

## Uptrace

`base_url` is `https://api.uptrace.dev`, or your server (`http://uptrace:14318`). `project_id` is the number in the
project's URL and `bearer_token` a user's API token. Uptrace tokens do not work for users who sign in with SSO.

`metric_selectors` are PromQL. To send Ket's data, set `dsn` to the project's DSN; Ket sends only the DSN there, never
the user token.

Uptrace's spans API has no filter and no order. Ket therefore reads a time range and filters logs itself: a log search
over a range with more than 10 000 rows is marked `partial`, so narrow the range. Attribute names come back with
underscores.

## HyperDX and ClickStack

Ket reads ClickStack's ClickHouse directly. `base_url` is the ClickHouse HTTP interface (`http://<host>:8123`) and
`username` / `password` a ClickHouse user, best one that can only read:

```sql
CREATE USER ket IDENTIFIED BY '<password>' SETTINGS readonly = 1, max_execution_time = 30;
GRANT SELECT ON default.* TO ket;
```

To send Ket's data, set `export_endpoint` to ClickStack's collector (`http://<host>:4318`) and `ingestion_key` to the
key of the HyperDX team settings.

`metric_names` lists what to pull. A histogram or summary `x` is copied as `x_count` and `x_sum`. `database` and the
table settings (`traces_table`, `logs_table`, `gauge_table`, `sum_table`, `histogram_table`, `exp_histogram_table`,
`summary_table`) default to ClickStack's names.

Ket sends each statement in the URL. Behind a proxy with a short request line (nginx: 8 KB), many metric names can
answer `414`: raise it (`large_client_header_buffers 4 64k;`) or split the names over two installs.

## ClickHouse with the Collector's schema

`otel_clickhouse` is the same reader for a ClickHouse your own Collector fills through the `clickhouse` exporter. Set
`database` when it is not `default`, and the table settings when you renamed the tables. The exporter's experimental
JSON columns (`json: true`) can be read, but not filtered by attribute.

It has no export: send Ket's data to your Collector with an [`otlp` install](../../guides/opentelemetry.md#exporting-to-your-own-backend).
Grafana Alloy has no ClickHouse exporter, so its push guide goes through a Collector.

## Elastic Observability

`base_url` is Elasticsearch (`https://<host>:9200`), not Kibana. `api_key` is the encoded key or `id:key`; it needs
`read` and `view_index_metadata` on the index patterns. `username` and `password` work instead of a key.

| Setting | Default |
|---|---|
| `traces_index` | `traces-apm*,traces-*.otel-*` |
| `logs_index` | `logs-*` |
| `metrics_index` | `metrics-apm*,metrics-*.otel-*` |

Ket reads both kinds of documents Elastic keeps: those of APM Server (ECS fields) and those of the OpenTelemetry data
streams. `metric_selectors` are metric names. A metric query without an aggregation gives each service's average per
step. A text search (`contains`) matches whole words.

To send Ket's data, set `export_endpoint` to APM Server (`https://<host>:8200`) or to the managed OTLP endpoint. The
same `api_key` is used when it may write APM events; set `secret_token` for an APM Server that uses one, or
`export_anonymous` for one that takes data without authentication. A user and password only read Elasticsearch.

## Query one from a script or the API

Every kind answers the same query shapes:

```json
{
  "id": "signoz",
  "query": {
    "shape": "log_search",
    "services": ["checkout"],
    "contains": "declined",
    "min_severity": 17,
    "limit": 50
  }
}
```

Send it with `integrations.query`. `obs.query` asks every connected backend and Ket itself at once. `partial: true` in
an answer means that the backend had more than Ket could read or check for this query.

A `trace_search` by `min_duration_ms` or `order: slowest` compares whole traces. When the backend has more matching
spans than Ket reads, it looks at the newest traces and those with the longest spans, and the answer is `partial`:
narrow the time range or name a service.
