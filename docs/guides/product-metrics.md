# Product metrics

A product metric turns what happens in your product into a Prometheus series: sign-ups per platform, revenue, AI cost,
crashes, NPS. Your existing monitoring can then chart and alert on it next to CPU and latency.

## Create one

Open **Settings → Product metrics**, pick a source and a measure, and watch the preview. Or:

```sh
curl -X POST "$KET_URL/api/v1/environments/$ENV_ID/product_metrics" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"name": "signups", "source": "events", "measure": "count",
       "params": {"event": "signup"}, "labels": ["platform"], "max_series": 100}'
```

It is exported as:

```text
ket_signups_total{platform="iOS"} 1204
ket_signups_total{platform="Android"} 987
```

The name gets the prefix `ket_`, a unit and, for a counter, `_total`. The measure decides the kind.

| Source | Counters | Gauges | Histograms |
|---|---|---|---|
| `events` | `count`, `sum` of a numeric property | `unique_users` | `histogram` of a numeric property |
| `insight` (a saved trends insight) | | `value`, the latest one | |
| `ai` | `requests`, `errors`, `tokens`, `input_tokens`, `output_tokens`, `cost`, `cache_hits` | | `latency`, `ttft` |
| `flags` | `evaluations` | `exposures`, `exposed_users` | |
| `crashes` | `occurrences` | `users` | |
| `feedback` | `responses` | `nps`, `csat` | |
| `revenue` | `revenue`, `refunds`, `payments` | | |
| `scripts` | `invocations`, `errors` | | `duration` |
| `requests` (kept [request traces](request-analysis.md)) | `requests`, `errors` | | `duration` |
| `users` | | `active` | |

`product_metrics.sources` lists every measure with its unit and labels.

| Setting | Default | |
|---|---|---|
| `labels` | none | up to 10; `events` and `users` also take `prop.<property>` |
| `params.filters` | none | up to 20 of `{"label": "value"}`, with `*` as a wildcard |
| `params.window_s` | the interval; one day for active users and flag exposures | the time a gauge looks back |
| `params.buckets` | 5 ms to 10 s | upper bounds of a histogram |
| `interval_s` | 60 | how often it is computed (15 to 3600) |
| `max_series` | 1000 | label sets kept; the rest add up under `__other__` |
| `store` | on | also keeps the points in Ket |

A label with many values (a user id, a URL) makes many series and an expensive bill in some backends. The preview shows how
many a metric has; `ket_product_metric_series_dropped_total` counts what was folded. An environment has at most 200
metrics and 20 000 series together (`product_series` in the [settings](query-apis.md#limits)).

Counters run about 10 seconds behind, so late events are counted.

## Scrape them

`GET /obs/v1/metrics` answers in the Prometheus text format, or OpenMetrics when the client asks for it. It reads
values already computed, so scraping often costs nothing. Use a key with `analytics:read` and the `obs` surface:

```yaml
scrape_configs:
  - job_name: ket-product
    scrape_interval: 60s
    scheme: https
    metrics_path: /obs/v1/e/env_…/metrics
    authorization:
      credentials_file: /etc/prometheus/ket-key
    static_configs:
      - targets: ["ket.example.com"]
```

**Settings → Observability → Connect → Prometheus** gives this block filled in.

## Push them

An [`otlp` integration](opentelemetry.md#exporting-to-your-own-backend) with the signal `ket_product_metrics` receives
every metric at its interval. `metrics_temporality` is `cumulative` unless the backend wants `delta`.

## Use them in Ket

Stored metrics belong to the service `ket.product`: query them with [PromQL](query-apis.md#prometheus), put them on a
[dashboard](live-dashboards.md).

```text
sum by (platform) (increase(ket_signups_total{job="ket.product"}[1h]))
```

## When a metric looks wrong

| You see | Why |
|---|---|
| no series | nothing matched in the interval: check the event name and filters in the preview |
| a series named `__other__` | more label sets than `max_series` |
| fewer requests than your logs show | `requests` counts the traces that were kept, not every request |
| a counter that starts at 0 | counters count from the moment the metric was created; use `increase` or `rate` |
