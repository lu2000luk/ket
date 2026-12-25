# OpenTelemetry (OTLP) ingest

Ket receives traces, logs and metrics from OpenTelemetry SDKs and the Collector over OTLP/HTTP, on the same public
listener as event ingest.

## Endpoints

| Signal | Path | Keys |
|---|---|---|
| Traces | `POST /otlp/v1/traces` | secret or publishable |
| Logs | `POST /otlp/v1/logs` | secret or publishable |
| Metrics | `POST /otlp/v1/metrics` | secret only |

- `Content-Type: application/x-protobuf` (the SDK default) or `application/json` (OTLP/JSON: hex ids;
  enums as numbers or names, lowerCamelCase or proto field names). The answer uses the request's content type.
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

gRPC is served when `KET_OTLP_GRPC_PORT` is set (usually `4317`; unset starts no listener) on edge nodes. It is
plaintext HTTP/2 (put TLS in front, as for HTTP), takes the same keys (`authorization: Bearer ket_sk_...` or
`x-ket-key`), gzip and the same limits. Overload answers `RESOURCE_EXHAUSTED` with a `RetryInfo` delay, which the
Collector's `otlp` exporter honors.

```yaml
exporters:
  otlp/ket:
    endpoint: ket.example.com:4317
    tls: { insecure: true }   # or your TLS terminator
    headers:
      authorization: Bearer ${env:KET_SECRET_KEY}
```

Cloudflare Workers export traces and logs here too, with a key of their own: see [Cloudflare Workers](cloudflare.md).

On a machine that runs KRM, apps can send to its local receiver without a key and keep their data through an outage of
Ket: see [OpenTelemetry from local apps](../hosting/krm/custom-collection.md#opentelemetry-from-local-apps-otlp_local).

## Linking to users, sessions, crashes and AI calls

- User: the first of `ket.distinct_id`, `user.id`, `enduser.id` (an identified user) or `ket.anonymous_id` (an
  anonymous one), from the span or log attributes, then the resource attributes. Ket derives the same `user_id` as
  for events from the same id.
- Session: `session.id` or `ket.session_id` when it is a UUID (a Ket session id).
- Crashes keep the Sentry `contexts.trace.trace_id`; AI proxy requests keep the `traceparent` they were called with
  (`ai_requests.trace_id`, `span_id`), so a trace links to both.

## Limits and partial success

Per environment, in the environment's settings → **Observability** → **Receiver**, or with `otel_settings.get` /
`otel_settings.update` (`PATCH /api/v1/environments/{env_id}/otel-settings`):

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
| `store` | `all` | `forward_only`: keep nothing, only forward ([below](#keeping-nothing-in-ket)) |
| `max_forward_rules` (per destination) | 32 | 1 to 200 |
| `max_forward_destinations` | 20 | 1 to 100 |
| `federation_cache_s` (seconds a live answer of another backend is reused) | 30 | 0 (off) to 600 |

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

Grafana: the `grafana` connect snippet provisions Prometheus, Loki and Tempo data sources with the uids
`ket-prom-<env>`, `ket-loki-<env>` and `ket-tempo-<env>`. Snippets from before this release named the Prometheus
source `ket-prometheus-<env>`: delete that data source (or change its uid to `ket-prom-<env>`) after provisioning
the new snippet, and repoint saved dashboards that still use the old uid. Jaeger UI, a Prometheus server and
Elasticsearch clients can read Ket too: [Query APIs](query-apis.md). For boards inside Ket start from a
[template](live-dashboards.md#templates).

### From a script

`utils.obs` queries the same data in a [script](../scripts/writing.md), together with every connected backend
([open source](../admin/integrations/open-source-observability.md), hosted, or [another Ket](ket-to-ket.md)):

```ts
capabilities({ obs: "read", notify: ["ops"] });

schedules.cron("slow-checkout", "*/15 * * * *").run = async () => {
  const start = utils.now() - utils.minutes(15);
  const slow = await utils.obs.traceql('{ resource.service.name = "checkout" && duration > 2s }', { start, limit: 5 });
  const found = await utils.obs.query({ shape: "log_search", query: { services: ["checkout"], min_severity: "error", from_ms: start } });
  if (found.partial) console.warn("a source did not answer", { sources: found.sources });
  await utils.notify("ops", { title: "Checkout", text: JSON.stringify({ slow, logs: found.result }).slice(0, 1500) });
};
```

| Function | Answers |
|---|---|
| `query({ shape, query, sources, timeoutMs })` | `obs.query`: Ket and every source at once. A source that fails or is slow is named in `sources` and the others still answer |
| `sources()` | the sources by name, with their signals and health |
| `promql(query, { start, end, stepMs })` | Ket's metrics; one instant without `start` |
| `logql(query, { start, end, limit })` | Ket's logs, by default of the last hour |
| `traceql(query, { start, end, limit, stepMs })` | Ket's traces; with `stepMs` a metrics query such as `{ } \| rate()` |

No query waits longer than the hook has left. Personal data is masked unless the script has the `pii` capability.

## Storage, privacy and retention

Data lands in `otel_spans`, `otel_traces` (one row per trace, day and user), `otel_logs` and `otel_metrics` on
ClickHouse, DuckDB or Doris, through the edge WAL like events. Attributes, span events, status messages and log
bodies go through the environment's PII policy (event property rules). A DSR erasure deletes the subject's spans,
traces and logs; metric points hold no subject ids. Retention policy kinds: `otel` (spans, traces and logs, 14 days)
and `otel_metrics` (90 days).

## Forwarding to other backends

Ket can pass the telemetry it receives on to other backends, like a Collector in front of them: filtered, sampled,
scrubbed and reshaped per destination.

1. Install the destination: an `otlp` integration, an observability one (Tempo, Loki, Datadog, ...) or another Ket
   ([Ket to Ket](ket-to-ket.md#send-data-as-it-comes-in)).
2. Add a forward rule for it with `forward_rules.create`
   (`POST /api/v1/environments/{env_id}/forward_rules`), or in the dashboard on the integration's **Forwarding** tab. A
   destination without rules receives nothing.

```json
{
  "destination": "tempo",
  "name": "checkout traces",
  "signals": ["traces"],
  "filter": "service == \"checkout\" && duration_ms > 50",
  "sample_pct": 10,
  "pii": { "mode": "env_policy_plus", "keys": [{ "key": "user.*", "action": "hash" }] },
  "attributes": [
    { "op": "drop", "keys": ["http.request.header.*"] },
    { "op": "set", "on": "resource", "key": "team", "value": "shop" }
  ],
  "batch": { "max_items": 512, "max_delay_ms": 1000 }
}
```

An item takes the destination's **first enabled rule** whose signals and filter match, and only that one. To exclude
something, put a rule with `"sample_pct": 0, "keep_errors": false` first (`forward_rules.reorder`, or drag it there; with
the keyboard, focus the handle and use the arrow keys).

The parts of a rule, in the order they run:

| Field | What it does |
|---|---|
| `signals` | `traces`, `logs`, `metrics`; default: all three, as far as the destination receives them. Another Ket also takes `events` (the environment's analytics events) and `alerts` (its incidents, when they fire and when they are resolved) |
| `filter` | a [KEX](../reference/kex.md) expression; only items it is true for go on. Variables: `signal`, `service`, `name`, `kind`, `status`, `duration_ms`, `severity` (number), `severity_text`, `body`, `trace_id`, `sampled`, `source`, `user` (of an event), `resource.<key>`, `attrs.<key>`, `metric.kind`, `metric.unit` |
| `include_pulled` | also telemetry other integrations pulled in and data another Ket sent here, never back to the one it came from |
| `sample_pct`, `keep_errors` | the share of traces to keep. The trace id decides, the same way on every node, so a trace is kept or dropped whole and its logs follow it; logs without a trace are sampled one by one. Error spans and logs from `ERROR` on are kept unless `keep_errors` is false. Events are sampled by user. Metrics and alerts are not sampled |
| `pii` | `env_policy` (default): what Ket stores, after the environment's PII policy. `raw`: as received (needs `pii:read`, audited; not for events and alerts). `env_policy_plus`: the policy, then `mask`, `hash` or `drop` for the keys you list |
| `attributes` | `drop`, `keep_only`, `rename` and `set`, in order, `on` the item's `attributes` (default) or the `resource`. `*` in a key matches anything |
| `batch` | `max_items` (512, up to 10 000), `max_bytes` (1 MiB, up to 8 MiB), `max_delay_ms` (1000, up to 30 000), `compression` |

When a rule removes what told metric series apart, their points are combined within the batch: delta sums and
histograms are added, cumulative ones add the newest point of each series, gauges keep the newest. Cumulative series
that are exported at different moments can still land in different batches and then show a lower total: use delta
temporality for metrics whose labels you drop, or put the series in one export.

`forward_rules.preview` runs a draft on the newest stored items or on a pasted OTLP/JSON request and answers every item
before and after, the step that kept it back and the expected rate. Nothing is sent. The rule editor shows this beside
the form while you type, for the newest stored items. Without `pii:read` (and always for
the agent) the sample is masked before the rules run, so a filter on a masked key sees `[masked]`.

Without `pii:read` a rule in front of an enabled `raw` one cannot be deleted, turned off, moved behind it or made to
match other items: more would leave as received.

### When a destination is down

Forwarding reads the edge's write-ahead log with its own position per destination, so an outage or a restart loses
nothing: a refused batch (429, 502, 503, 504 or no connection) is sent again, with a growing pause of at most 30 seconds
or after the destination's own `Retry-After`, which holds back everything of that signal. A destination may be behind by 15 minutes (`KET_FORWARD_MAX_LAG_S`) or 512 MiB of log per
node (`KET_FORWARD_MAX_LAG_BYTES`), whichever comes first. Past that the oldest items are dropped and counted, and the
integration shows `degraded`. Per destination and environment 16 MiB wait in memory (`KET_FORWARD_PENDING_BYTES`), the
rest in the log. Any other answer drops the batch. Delivery is at least once: after a restart or a rule
change some items are sent twice. Turning the integration off gives up its position.

What happened is in:

- `forward_rules.stats`: matched, sampled out, sent and dropped (`lag`, `rejected`, `error`) per rule, and the last error;
  kept 7 days (`KET_FORWARD_STATS_DAYS`, up to 30 are shown)
- the metrics `ket.forward.items`, `ket.forward.dropped` and `ket.forward.lag` of service `ket` in the environment, and
  the dashboard template "Collector forwarding health"
- the ingestion warning `otel_forward_dropped`, by reason
- on `/metrics`: `ket_otel_forward_sent_total`, `ket_otel_forward_dropped_total{reason}`,
  `ket_otel_forward_looped_total` and `ket_otel_forward_lag_seconds`

Not forwarded: exemplars, scope attributes and schema URLs, which Ket does not keep; Ket's own request traces (the
`request_traces` signal of the integration exports those) and KRM's data. Requests carry `x-ket-forwarded` with the
environments they passed (at most 8), so two Kets that forward to each other do not loop. Items that came different ways
are sent in separate requests.

### Keeping nothing in Ket

`otel_settings.update` with `"store": "forward_only"` stops storing received telemetry: it is only forwarded. Trace, log
and metric pages, and alerts on them, then get no new data. It needs an enabled rule whose destination is on, and the
last such rule cannot be removed while it is set. The write-ahead log still protects the items on their way.

What no rule takes is lost: `otel_settings.get` and `.update` list the signals without a rule in `lost_signals` (and as sentences in `warnings`), and their
items are counted as dropped with the reason `unmatched` (`loop` for items that already went through this environment).
An item your filters leave out is not counted.

## Exporting to your own backend

An `otlp` integration sends an environment's own telemetry to any OTLP/HTTP backend (Grafana Cloud, Tempo, Jaeger,
Honeycomb, an OpenTelemetry Collector). Install it at org, project or env level like any integration (settings page
or `integrations.create`); every env it resolves in exports. Ket's own process telemetry (`KET_TELEMETRY_OTLP_*`,
`/metrics`) is separate: see [Operating Ket](../hosting/operations.md).

OpenObserve, SigNoz, Uptrace, HyperDX and Elastic have kinds of their own, which also read what is stored there:
see [Open-source observability backends](../admin/integrations/open-source-observability.md). So do Datadog, Honeycomb,
New Relic, Axiom, Grafana Cloud, Dynatrace and Better Stack: see
[SaaS observability backends](../admin/integrations/saas-observability.md).

| Setting | Default | Meaning |
|---|---|---|
| `endpoint` | — | Base URL; Ket appends `/v1/traces` and `/v1/logs` |
| `protocol` | `http/protobuf` | or `http/json` |
| `compression` | `gzip` | or `none` |
| `headers` (credential) | — | Sent with every request, e.g. `Authorization` |
| `signals` | `script_spans`, `ai_spans`, `script_logs` | add `crash_logs` for crash occurrences as log records, `request_traces` for [request traces](request-analysis.md), `ket_product_metrics` for [product metrics](product-metrics.md) |
| `sample_ratio` | `1` | share of traces kept, by trace id; errors are always kept |
| `bridge_spans` | `true` | a child span per bridge call of a script |
| `ai_content` | `false` | prompt and completion content, only for requests logged with bodies |
| `service_name` | `ket` | the `service.name` resource attribute (`ket.env_id` is set too) |

Grafana Cloud: endpoint `https://otlp-gateway-<region>.grafana.net/otlp`, header
`Authorization: Basic <base64 of instance-id:token>`. A Collector: its `otlp` receiver's HTTP port, e.g.
`http://collector:4318`.

What is exported:

- **Script invocations**: a span `ket.script <slug> <hook>` per invocation (attributes `ket.hook`, `ket.hook.class`,
  `ket.script`, `ket.script.id`, `ket.script.version_id`, `ket.deployment.id`, `ket.script.runtime`,
  `ket.invocation.id`, `ket.invocation.status`, `ket.invocation.attempt`, `ket.invocation.cold`, `ket.bridge.calls`,
  `ket.effects`, `ket.request_id`, `user.id`, `error.type`), status error for `error`, `timeout`, `killed` and
  `effect_rejected`; child spans `ket.bridge <op>`. When the invocation ran inside a traced request it joins that
  trace; otherwise the trace id is derived from the invocation id.
- **AI proxy requests**: a client span `<operation> <model>` with the GenAI semantic conventions
  (`gen_ai.operation.name`, `gen_ai.provider.name`, `gen_ai.request.model`, `gen_ai.response.model`,
  `gen_ai.usage.input_tokens`, `gen_ai.usage.output_tokens`, `gen_ai.response.finish_reasons`,
  `gen_ai.conversation.id`; schema URL `https://opentelemetry.io/schemas/1.37.0`) plus `ket.ai.*` (request id,
  alias, route reason, cache reads, cost in micros). A request that carried a `traceparent` joins that trace as its
  child. With `ai_content`, `gen_ai.input.messages` and `gen_ai.output.messages` carry the redacted bodies (16 KiB
  each), and only for requests stored at log level `full` by users who did not opt out.
- **Script logs**: one log record per line on the invocation's span (`ket.log.<key>` for the line's attributes).
- **Crash occurrences** (`crash_logs`): an `ERROR` (`FATAL` for fatal crashes) log record with `exception.type`,
  `exception.message`, `code.function.name` and `ket.crash.*`, on the crash's trace when the SDK sent one.

Delivery: a buffer per integration and env, flushed every second or at 512 items. Answers 429, 502, 503 and 504 (and
connection errors) are retried after `Retry-After` (at most 30 s; 1 s, 2 s without one), three attempts in all; then
the batch is dropped and counted in `ket_otlp_export_dropped_total{signal,reason}`
(`ket_otlp_export_sent_total{signal}` counts deliveries). Telemetry export is lossy by design; Ket's own rows stay.
"Test connection" sends one span named `ket.integration.test`; the 5-minute health check posts an empty request.
