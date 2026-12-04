# OpenTelemetry (OTLP) ingest

Ket receives traces, logs and metrics from OpenTelemetry SDKs and the Collector over OTLP/HTTP, on the same public
listener as event ingest. Plan: 12 §6.2.

## Endpoints

| Signal | Path | Keys |
|---|---|---|
| Traces | `POST /otlp/v1/traces` | secret or publishable |
| Logs | `POST /otlp/v1/logs` | secret or publishable |
| Metrics | `POST /otlp/v1/metrics` | secret only |

- `Content-Type: application/x-protobuf` (the SDK default) or `application/json` (OTLP/JSON: hex ids, integer
  enums, lowerCamelCase keys). The answer uses the request's content type.
- `Content-Encoding`: `gzip`, `deflate` or `zstd`.
- Key: `Authorization: Bearer <key>`, `x-ket-key: <key>` or `?k=<key>`.
- Body: up to 10 MiB (1 MiB with a publishable key), after decompression too.

## SDK and Collector setup

SDKs read the standard variables:

```sh
OTEL_EXPORTER_OTLP_ENDPOINT=https://ket.example.com/otlp
OTEL_EXPORTER_OTLP_HEADERS="Authorization=Bearer ket_sk_..."
OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf
```

Collector:

```yaml
exporters:
  otlphttp/ket:
    endpoint: https://ket.example.com/otlp
    headers:
      Authorization: Bearer ${env:KET_SECRET_KEY}
service:
  pipelines:
    traces: { receivers: [otlp], exporters: [otlphttp/ket] }
    logs: { receivers: [otlp], exporters: [otlphttp/ket] }
    metrics: { receivers: [otlp], exporters: [otlphttp/ket] }
```

gRPC (`:4317`) is not served yet (roadmap #236): use `otlphttp`.

## Linking to users, sessions, crashes and AI calls

- User: the first of `ket.distinct_id`, `user.id`, `enduser.id` (an identified user) or `ket.anonymous_id` (an
  anonymous one), from the span or log attributes, then the resource attributes. Ket derives the same `user_id` as
  for events from the same id.
- Session: `session.id` or `ket.session_id` when it is a UUID (a Ket session id).
- Crashes keep the Sentry `contexts.trace.trace_id`; AI proxy requests keep the `traceparent` they were called with
  (`ai_requests.trace_id`, `span_id`), so a trace links to both.

## Limits and partial success

Per environment, with `otel_settings.get` / `otel_settings.update` (`PATCH /api/v1/environments/{env_id}/otel-settings`):

| Setting | Default | Range |
|---|---|---|
| `enabled` | true | false refuses every request (403) |
| `accept_publishable_keys` | true | false: secret keys only |
| `max_items` (spans, log records or data points per request) | 10 000 | 1 to 50 000 |
| `max_attributes` (per item, per resource) | 128 | 1 to 1024 |
| `max_attribute_value_bytes` | 4096 | 64 to 65 536 |
| `max_log_body_bytes` | 65 536 | 256 to 1 048 576 |
| `max_span_events`, `max_span_links` | 128 | 0 to 1024 |
| `max_series_per_metric` | 10 000 | 1 to 1 000 000 |

Attributes, events and links past a limit are dropped and counted in the item's `dropped`; long strings are cut.
Rejected items (past `max_items`, spans without valid ids, items without a time, items the PII policy drops,
items of erased subjects, new metric series past the cap) are counted in the answer's `partial_success`
(`rejected_spans`, `rejected_log_records`, `rejected_data_points`) with an `error_message` that names the reasons.
Each reason is also an ingestion warning (`otel_series_limit`, `otel_invalid_id`, `otel_too_many_items`, ...).

Overload answers 429 (publishable-key rate limit) or 503 (ingest shedding load) with `Retry-After`; OTLP
exporters retry both.

## Viewing traces, logs and metrics

- **Traces** (`/traces`, sidebar Reliability): newest first, with the root span, duration, span and error counts and
  the user. Filter by service, root-span text, errors, user or a duration bucket (click a bar of the duration
  histogram); the time range and filters live in the URL. Live mode refetches every 5 seconds. A row opens the
  waterfall: spans in tree order coloured by service, keyboard navigation (arrows or j/k, Left/Right collapse,
  Enter opens the span drawer with attributes, events, links, resource and the span's logs). The page lists the
  AI proxy requests and crashes that carry the trace id, and the trace's logs.
- **Logs** (`/logs`): body text search, minimum severity, service, `key=value` attribute filters, a trace or span
  (`?trace_id=`, `?span_id=`), the time range and live mode. A row opens the record with its trace link.
- **Metrics**: Insights → New → OTel metric. Pick a metric, aggregation (avg, sum, min, max, count, last, p50, p90,
  p99, increase), group by an attribute (or `service.name`), attribute filters, interval and range. Saved metric
  insights go on dashboards and scheduled reports like any insight.
- **Users**: the user page has a Traces tab.

The same reads are Ops (REST, MCP, scripts): `otel_traces.list`, `otel_traces.get`, `otel_logs.search`,
`otel_metrics.names` and `otel_metrics.query`, all with `analytics:read`.

## Storage, privacy and retention

Data lands in `otel_spans`, `otel_traces` (one row per trace, day and user), `otel_logs` and `otel_metrics` on
ClickHouse, DuckDB or Doris, through the edge WAL like events. Attributes, span events, status messages and log
bodies go through the environment's PII policy (event property rules). A DSR erasure deletes the subject's spans,
traces and logs; metric points hold no subject ids. Retention policy kinds: `otel` (spans, traces and logs, 14 days)
and `otel_metrics` (90 days).
