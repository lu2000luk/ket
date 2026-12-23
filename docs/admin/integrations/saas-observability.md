# Datadog, Honeycomb, New Relic, Axiom, Grafana Cloud, Dynatrace and Better Stack

If your traces, logs and metrics already live in one of these services, Ket can read them there, copy them, and send
its own data to them. Each service is an integration kind (`/settings/integrations`, Observability group):

| Kind | Pull and backfill | Live queries | Ket's data sent |
|---|---|---|---|
| `datadog` | traces, logs, metrics | traces, logs, metrics | traces (OTLP), logs (v2 intake), metrics (v2 series) |
| `honeycomb` | metrics (aggregates) | metrics (aggregates) | traces, logs, metrics (OTLP) |
| `newrelic` | traces, logs, metrics | traces, logs, metrics | traces, logs, metrics (OTLP) |
| `axiom` | traces, logs, metrics | traces, logs, metrics | traces, logs, metrics (OTLP) |
| `grafana_cloud` | traces, logs, metrics | traces, logs, metrics | traces, logs, metrics (OTLP) |
| `dynatrace` | traces, logs, metrics | traces, logs, metrics | traces, logs, metrics (OTLP) |
| `betterstack` | traces, logs, metrics | traces, logs, metrics | traces, logs, metrics (OTLP) |

Pull, backfill, live queries and push work as they do for the
[open-source backends](open-source-observability.md), with the same
[shared settings](open-source-observability.md#shared-settings) and the same
[query shapes](open-source-observability.md#query-one-from-a-script-or-the-api). Two things differ:

- **No URL to set.** The site, region or environment decides the address. `base_url` and `export_endpoint` replace it
  behind a proxy (Better Stack needs both: its hosts differ per source).
- **Two secrets.** One reads, the other sends Ket's data. Set only the one you need. Ket never sends the reading secret
  with exported data. Datadog's API key is the exception: Datadog wants it for both.

These services bill by query, by scanned data or by request rate. Raise `interval_s`, or pull fewer signals
(`pull_signals`), when a pull costs too much.

A service may stop a query early, at a scan limit or a timeout, and return only part of the data. Ket then does not
count the time range as read: it asks for smaller ranges, and if the smallest is still too much, the run fails with the
setting to change. A live query marks such an answer as `partial`.

## Metrics

Metrics are pulled by name, one value per step and series:

| Setting | Meaning |
|---|---|
| `step_s` | The width of a step in seconds (default 60; Honeycomb at least 60, Better Stack at least 15) |
| `settle_s` | How long after its end a step is read, 0 to 3600 seconds (default 60) |

A step still changes while its data arrives, and Ket does not change a point it has stored. It therefore reads a step
once it is `settle_s` old, so pulled metrics are about two minutes behind with the defaults. Raise `settle_s` when
your services send late. Live queries have no such delay.

Dynatrace and Honeycomb return at most 1,000 series per query. A run that reached this limit has `truncated` in its
stats: split by fewer labels (`metric_labels`, `breakdowns`), because the series over the limit are missing.

`grafana_cloud` reads the stack's Prometheus API, where this does not apply: it has `step_s` only.

## Datadog

| Setting | Meaning |
|---|---|
| `site` | `datadoghq.com` (default), `us3`, `us5`, `ap1`, `ap2` or `uk1` before `.datadoghq.com`, `datadoghq.eu`, `ddog-gov.com`, `us2.ddog-gov.com` |
| `api_key` | An API key (Organization settings, API keys) |
| `application_key` | For reading. Scopes `apm_read`, `logs_read_data`, `timeseries_query`, `metrics_read` |
| `metric_queries` | What to pull, e.g. `avg:system.cpu.user{*} by {service,host}` |

- Datadog keeps spans for 15 days by default, so a trace backfill reaches no further back.
- A text search (`contains`) matches whole words. Metric queries take no regular expressions.
- Ket sends delta sums as Datadog counts, everything else as gauges. A histogram or summary becomes the metrics
  `<name>.count` and `<name>.sum`, and `<name>.min` and `<name>.max` when it has them. Its buckets and quantiles are not
  sent, so Datadog shows no percentiles of it.
- Datadog refuses points more than an hour old: metrics that Ket could not send for an hour are lost.

## Honeycomb

Honeycomb's API returns aggregates, not spans or log lines. Ket reads those aggregates as metrics. To have the traces
and logs in both, use the push guide (`obs.push_guide`).

The API needs Honeycomb's Enterprise plan. It answers for the last 7 days and runs 10 queries a minute, and each pull
and each live query takes one.

| Setting | Meaning |
|---|---|
| `region` | `us` (default) or `eu` |
| `api_key` | A configuration key that may "Manage Queries and Columns" and "Run Queries" |
| `ingest_key` | An ingest key, to send Ket's data |
| `dataset` | The dataset to read; `__all__` (default) reads the environment |
| `aggregates` | Calculations as Honeycomb writes them (default `COUNT` and `P95(duration_ms)`) |
| `breakdowns` | Columns to split by (default `service.name`) |
| `metrics_dataset` | Where Ket's metrics are sent (default `ket-metrics`) |

A live query names a calculation (`P95(duration_ms)`), or a column together with an `aggregation`.

## New Relic

| Setting | Meaning |
|---|---|
| `region` | `us` (default), `eu` or `fedramp` |
| `account_id` | The account to read |
| `user_key` | A user key (`NRAK-...`), for reading |
| `license_key` | A license key, to send Ket's data |
| `metric_names`, `metric_labels` | The metrics to pull and the attributes to split them by (default `service.name`) |

- One query returns at most 5,000 rows. Ket reads a fuller window in halves.
- Span events are read by trace, for the spans that have some.
- New Relic keeps times in milliseconds: copied spans start on a whole millisecond.

## Axiom

| Setting | Meaning |
|---|---|
| `edge` | Where the datasets live: `us-east-1` (default) or `eu-central-1` |
| `traces_dataset`, `logs_dataset`, `metrics_dataset` | The dataset of each signal, read and exported to. The metrics dataset must be of kind metrics |
| `api_token` | A token with the Query permission on these datasets |
| `ingest_token` | A token with the Ingest permission |
| `metric_names` | The metrics to pull |

Metrics are read with MPL, which Axiom offers as a public preview.

## Grafana Cloud

| Setting | Meaning |
|---|---|
| `stack` | The `<stack>` of `<stack>.grafana.net` |
| `read_token` | An access policy token. Scopes `stacks:read`, `traces:read`, `logs:read`, `metrics:read` |
| `write_token` | An access policy token. Scopes `stacks:read`, `traces:write`, `logs:write`, `metrics:write` |
| `log_selector`, `metric_selectors`, `step_s` | As for [`loki` and `prometheus`](prometheus-loki-tempo.md) |

Ket asks Grafana Cloud for the addresses of the stack's Tempo, Loki, Mimir and OTLP gateway. If the gateway is not found,
set `export_endpoint` to the address on the stack's OpenTelemetry tile. Ket keeps these addresses for ten minutes. While
grafana.com does not answer, it goes on with the ones it has (for up to a day), and data without one waits and is sent
again.

## Dynatrace

| Setting | Meaning |
|---|---|
| `environment` | The `abc12345` of `abc12345.apps.dynatrace.com` |
| `platform_token` | For reading. Scopes `storage:buckets:read`, `storage:spans:read`, `storage:logs:read`, `storage:metrics:read` |
| `ingest_token` | To send Ket's data. Scopes `openTelemetryTrace.ingest`, `logs.ingest`, `metrics.ingest` |
| `metric_names`, `metric_labels` | The metrics to pull and the dimensions to split them by (default `service.name`) |
| `scan_limit_gb` | What one query may scan, 1 to 5000 GB (default 500). Dynatrace bills by scanned bytes. A pull that needs more reads shorter ranges |
| `metrics_api` | `grail` (default), or `classic` for the Metrics API v2 |
| `api_token`, `classic_url` | For `classic`: an API token with `metrics.read`, and the address when it is not `<environment>.live.dynatrace.com` |

With `classic`, `metric_names` takes metric selectors, and steps are whole minutes. OAuth clients are not supported: create
a platform token.

## Better Stack

| Setting | Meaning |
|---|---|
| `base_url` | The query address, e.g. `https://eu-nbg-2-connect.betterstackdata.com` (Integrations, Connect ClickHouse HTTP client) |
| `username`, `password` | Of that connection |
| `source` | The source's table name without `_logs`, e.g. `t123456_production` |
| `export_endpoint` | The source's ingesting host |
| `source_token` | The source's token |
| `metric_names` | The metrics to pull |

Create the source with the OpenTelemetry platform: one source then takes traces, logs and metrics.
