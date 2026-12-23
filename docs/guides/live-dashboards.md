# Dashboards: templates, variables and live boards

A dashboard puts insights, metrics, traces, logs and machines on one page with one time range. Start from a template,
let viewers pick a service or a node, and make it live when you want to watch it.

Create one under **Dashboards → New dashboard** or **From template**. Tiles, layout and private dashboards are described
in [custom views](custom-views.md#tiles), which use the same editor.

## Templates

A template becomes a normal dashboard of the project, yours to change.

| Template | Key | Asks for |
|---|---|---|
| Service overview | `service_overview` | a service |
| Logs overview | `logs_overview` | a service |
| Web performance | `web_performance` | a page |
| Mobile performance | `mobile_performance` | an app |
| AI latency and cost | `ai_latency_cost` | |
| Ket request traces, Collector forwarding health | `ket_request_traces`, `collector_forwarding` | |
| Cloudflare worker, Cloudflare AI Gateway | `cloudflare_worker`, `cloudflare_ai_gateway` | a Worker |
| Railway service | `railway_service` | a service |
| Fleet, Node overview | `krm_fleet`, `krm_node_overview` | nodes |
| Containers, GPUs, Health checks | `krm_containers`, `krm_gpus`, `krm_checks` | nodes |
| BEAM, .NET, Go, JVM, Node.js, PHP-FPM, Python, Ruby | `krm_beam`, `krm_dotnet`, `krm_go`, `krm_jvm`, `krm_nodejs`, `krm_php_fpm`, `krm_python`, `krm_ruby` | nodes, a runtime target |
| Ket self | `krm_ket_self` | nodes |

The templates for machines, Railway services and Workers start as live boards.

```sh
curl -X POST "$KET_URL/api/v1/projects/$PROJECT_ID/dashboards/templates" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"template": "logs_overview", "params": {"service": "checkout"}}'
```

To keep a dashboard of your own as a file, use **Export** (`dashboards.export`). Grafana JSON goes
[in](../admin/integrations/grafana.md#import-a-grafana-dashboard) and
[out](../admin/integrations/grafana.md#export-a-dashboard-to-grafana-json).

## Observability tiles

| Tile | Shows |
|---|---|
| Metric | an OpenTelemetry or node metric by name with filters and grouping, or several PromQL, LogQL and TraceQL queries on one chart |
| Trace stats, Trace list | requests, error rate and p95 of root spans; the latest or slowest traces |
| Log volume, Log stream | log lines over time by severity, service or source; the newest lines |
| Web vitals | LCP, INP, CLS, FCP and TTFB with their rating |
| Node status, Top processes | the state of [machines](../hosting/krm/README.md); what uses their CPU and memory |

The [Query APIs](query-apis.md) page lists what each query language supports. A tile can also query your own Prometheus,
Loki or Tempo: [Prometheus, Loki and Tempo](../admin/integrations/prometheus-loki-tempo.md).

## Variables

Variables are the controls at the top. Everyone can change them for their own view; **Save as default** changes what
others start from.

`range`, `date_from`, `date_to`, `interval` and `filters` apply to every tile. **Params** are values you name. A tile reads
one as `${name}`:

```text
sum by (route) (rate(http_server_requests_total{job="${service}"}[$__rate_interval]))
```

`$__interval`, `$__rate_interval` and `$__range` follow the time range, as in Grafana.

A param can offer its values as a list. `param_sources` says where they come from:

| `kind` | Values |
|---|---|
| `krm_monitor` | the environment's nodes |
| `krm_label` | the values of `label` on the node metric `metric` |
| `prom_label` | the values of a metric label, among the series `query` selects |
| `loki_label` | the values of a log label, among the streams `query` selects |
| `options` | the fixed list in `options` |

```sh
curl -X PUT "$KET_URL/api/v1/projects/$PROJECT_ID/dashboards/$DASHBOARD_ID/variables" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"variables": {"range": "24h", "params": {"service": "checkout"},
       "param_sources": {"service": {"kind": "prom_label", "label": "job",
         "query": "http_server_requests_total", "title": "Service"}}}}'
```

This call replaces all variables. With `"multi": true` a viewer can pick several values; they arrive joined with `|`, so
compare with `=~`: `job=~"${service}"`.

## Live boards

Switch **Live** on in a dashboard and its numbers move as data arrives. **Update every** takes 1 to 60 seconds (5 at first)
and **Window** 5 minutes to 6 hours (15 minutes at first). Saved on the dashboard, it is live for everyone:

```sh
curl -X PUT "$KET_URL/api/v1/projects/$PROJECT_ID/dashboards/$DASHBOARD_ID/live" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"live": true, "live_step": 5, "live_window_s": 900}'
```

| Tile | While live |
|---|---|
| Metric by name, Node status, Top processes | streams at the step |
| Metric with `rate` or `increase`, or with a query | runs again every 10 seconds or more |
| everything else | runs again every 10 seconds or more |

A gap in the line means no data arrived, for example while a node was away. A hidden browser tab pauses the stream and
fills the missing part when you come back.

**Disconnected** means the stream could not be opened. Behind a reverse proxy, check that it does not buffer
responses: [Running behind a reverse proxy](../hosting/reverse-proxy.md).

### Read the stream yourself

[`live_metrics.stream`](../reference/api/events/live_metrics.stream.md) sends Server-Sent Events: one `backfill` per
subscription, then `points` with the values that changed, `status` when a node changes state, and `error`.

```sh
curl -N -G "$KET_URL/api/v1/environments/$ENV_ID/live/metrics" \
  -H "Authorization: Bearer $KET_KEY" \
  --data-urlencode 'subs=[{"id": "load", "source": "krm", "metric": "system.cpu.load_average.1m", "agg": "avg", "by": ["monitor"]}]' \
  --data-urlencode 'step_s=5' --data-urlencode 'window_s=900'
```

`agg` is `avg`, `min`, `max`, `sum`, `count`, `last` or `p95`; `source` is `krm` or `otel`. A stream holds 50
subscriptions and an environment 200 at a time. Beyond that the answer is `rate_limited`: close boards nobody
watches, or put fewer metric tiles on one.

## Who sees what

A dashboard needs `insights:read`. A tile whose data you may not read is left out and counted instead of shown empty.
Changing a dashboard needs `insights:write`.
