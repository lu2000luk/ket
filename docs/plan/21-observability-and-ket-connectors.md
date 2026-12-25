# 21 — Observability integrations both ways and Ket-to-Ket connectors

Status: v1 plan · 2026-12-04. Owner ruling R-40 (10-decisions Part 2). Roadmap track **H** (09, #397–#416). This file is binding for observability integrations with open-source and SaaS backends in both directions, Ket as an OpenTelemetry collector, Ket as a Tempo/Jaeger/Loki/Prometheus/Elasticsearch query backend, product data as metrics, zero-config tracing in the SDKs, trace, log and metric tiles on the insights dashboards, and Ket-to-Ket connectors. Where it disagrees with 12 §1 (the non-goal "no PromQL server"), 12 §2.3 (capabilities and catalog), 12 §6–§7, 13 §12.2, §15.5 and §16.2, or 02 §14 (SDK matrix and budgets), this file wins; those sections point here.

Why a new file: R-30 (12) gave Ket an OTLP receiver, OTel views, per-env OTLP export and Prometheus/Loki/Tempo as query-only data sources; R-31 (13) records Ket's own request traces into the same span store. R-40 turns that into two-way integrations with fifteen backends, adds four query APIs that other tools read Ket through, adds tracing to every SDK, and adds a new kind of connector whose other end is another Ket. Each needs its own model, limits and privacy rules, and they share one federation layer.

Vendor API facts below come from the vendors' public docs as known on 2026-12-04. Facts not re-checked against the current docs are marked **[verify]**; the build row of each kind confirms them against the docs and records fixtures before it lands.

## 1. Goals and non-goals

Goals

- **G1 Both ways with every backend.** Fifteen observability backends (8 open source, 7 SaaS) can send data to Ket, be read live by Ket, be queried by Ket without copying, be backfilled, and receive Ket's data, as far as each vendor's API allows. Each kind publishes its capability matrix.
- **G2 Ket as a collector.** OTLP received by Ket can be forwarded to any destination with per-destination rules set in the dashboard: KEX filter, sample %, PII masking, attribute drop and rename, batching, with a preview.
- **G3 Ket as a query backend.** Grafana, Jaeger UI, Prometheus and Elasticsearch clients can read Ket through Tempo/Jaeger (TraceQL subset), Loki (LogQL subset), Prometheus (PromQL subset plus remote read) and Elasticsearch `_search` (subset) APIs, under Ket's keys, permissions and masking.
- **G4 Product data as metrics.** Admin-chosen product metrics (events, users, AI, flags, crashes, feedback, revenue, scripts, requests) leave Ket by OTLP push and by a key-protected per-env Prometheus scrape, with a cardinality guard.
- **G5 Zero-config tracing.** The browser, mobile and server SDKs trace with one switch or one call; Ket's own SDK calls carry `traceparent`, so Ket's request traces join the customer's trace.
- **G6 One place to look.** Traces, logs and metrics appear as tiles on the existing insights dashboards, with shipped templates. Federated results show up in trace detail, `/traces`, `/logs`, tiles and request-trace links.
- **G7 Ket talks to Ket.** Another Ket instance is a connector: paired by a scoped share key or an approved pairing code; queried live, synced, called through the Ops the share allows, and pushed to (edge → central); typed in scripts.
- **G8 Every feature is an Op** (R-3): REST, MCP, the agent and scripts use the one registry.

Non-goals

- No separate observability area, no unified service view, no service map, no log explorer beyond `/logs` (owner: not picked).
- No full query languages: TraceQL, LogQL, PromQL and the Elasticsearch DSL are subsets (§5.3). Anything outside a subset is a `400` naming the construct, never a silently different answer.
- No script hook on the forwarding path: forwarding runs on the ingest hot path at OTLP volume; rules are declarative (§5.2).
- No "connector checkout bridge" between Ket instances (owner: not picked); peers talk only through the share's Ops and the peering endpoints.
- No live vendor accounts in tests: fake vendor servers and a second in-test Ket endpoint only (R-1 build rules).
- No benchmarks run by agents (owner rule); budgets are design targets.

## 2. What exists today

| Piece | Where | Used here for |
|---|---|---|
| Integrations framework | `Ket.Integrations` (12 §2, #230): kinds, installs, vault credentials, runs `isr_`, health, `integrations.*` Ops | every vendor kind and the `ket` peer kind are integration kinds |
| OTLP receiver and storage | 12 §6.2, #235/#236: `/otlp/v1/*`, gRPC, edge WAL record kinds, `otel_spans`, `otel_traces`, `otel_logs`, `otel_metrics` on ClickHouse, DuckDB and Doris | the store for pulled, backfilled and SDK-traced data; the input of forwarding |
| OTel views | 12 §6.4, #237: `/traces`, `/traces/$traceId`, `/logs`, `otel_metric` insight source, `otel.*` Ops | federated results merge into these views |
| Per-env OTLP export | 12 §6.3, #238: `otlp` kind (`telemetry_sink`), per-integration buffer | the base of export to every vendor and of forwarding |
| Prometheus, Loki, Tempo data sources | 12 §7.2, #241: connector driver kinds, "External query" tiles, typed clients | extended with pull, backfill and export (§3.3) |
| Grafana | 12 §7, #239/#240: `insights.frame`, Infinity, plugin | the query APIs of §5.3 add the native Grafana data sources |
| Analytics imports | 12 §9, #243: adapters, cursors, overlap windows, `events.source`, run stats | the pull pipeline and peer sync reuse cursors, runs and the import marking |
| Request traces | 13 Part B, #256–#259: `req_` ids, `traceresponse`, adopted `traceparent`, `Ket.Trace`, `request_traces` with `links`, spans in `otel_spans` (`service_name = 'ket'`) | exported (§5.1), joined to customer traces (§6.5), federated links (§4.5) |
| Keys | 01 §4.3, R-19: `sk`, `pat`, `sat`, grants, surfaces `rest`, `mcp`, `git`, `sdk` | auth of the query APIs (§5.3.1) and share keys (§8.2) |
| PII policy, DSR store registry | 06 §5.4.2, §5.6.2 | masking on forward, on the query APIs and on shares; DSR of pulled and synced rows |
| KEX | 05 §3 | forward rule filters, share row filters, push filters |
| Analytics dialects | `Ket.Analytics` (11 §3, #191–#198) | the four query-language compilers target the dialect layer, so all three backends answer |
| SDKs | 02 §14: `@ket/js` (browser, Node, edge), Go, Elixir, Android (Kotlin); iOS, React Native, Flutter, Python later | zero-config tracing (§6) |

# Part A — Observability integrations

## 3. Model

### 3.1 New capabilities (extends 12 §2.3)

| Capability | Direction | Meaning |
|---|---|---|
| `otel_pull` | in | live pull import of the vendor's spans, logs or metrics into Ket's OTel tables (§4.2) |
| `otel_backfill` | in | one-off import of a time range (§4.3) |
| `otel_federated` | in (query) | queried live by the federation layer, nothing copied (§4.4) |
| `telemetry_sink` (exists, widened) | out | export target of Ket spans, logs and metrics, now with vendor encoders (§5.1), forward rules (§5.2) and product metrics (§5.4) |
| `ket_peer` | in + out | another Ket instance (Part B) |

The push direction into Ket needs no capability: any backend's data reaches Ket through the OTLP receiver (#235), and each kind ships a push guide (§4.1).

### 3.2 Kind contract (`Ket.Integrations.Obs`)

An observability kind implements `Ket.Integrations.Kind` (12 §2.3) plus the behaviour `Ket.Integrations.Obs`:

- `matrix/0`: per capability, the signals it covers (`traces`, `logs`, `metrics`), and per signal the limits the vendor imposes (max range, page size, retention window, rate limit).
- `push_guide/2`: the guide data for §4.1 (collector config with Ket's endpoint and a masked key, vendor-specific notes).
- `pull/3` and `backfill/3`: read one page from a cursor or a time window and return normalized OTel items (§4.2).
- `query/3`: answer one **normalized query** (below) for the federation layer.
- `encode/3`: encode Ket items for export in the vendor's format (OTLP for most, §3.4).

Normalized queries (`Ket.Obs.Query`, one struct per shape) are the only contract between the federation layer, the query APIs and the kinds:

| Shape | Fields | Result |
|---|---|---|
| `trace_get` | `trace_id`, optional time hint | spans of the trace |
| `trace_search` | time range, service, span name, status, min/max duration, attribute filters, limit | trace summaries (`trace_id`, root service and name, start, duration, span and error counts) |
| `log_search` | time range, services, severity range, body text (contains / regex), attribute filters, trace id, limit, direction | log records |
| `metric_range` | metric name, label matchers, aggregation, step, time range | series `{labels, points}` |
| `labels` | signal, optional name | label or attribute names and values |

A kind that cannot express a filter natively applies it after fetching, within its page budget, and marks the result `partial: true` when the budget ran out.

### 3.3 Capability matrix

T = traces, L = logs, M = metrics. "Push" is the push guide of §4.1; every kind has one, through an OpenTelemetry Collector or Grafana Alloy fan-out that sends the same data to the vendor and to Ket.

| Kind | Type | Push | Pull | Federated | Backfill | Export |
|---|---|---|---|---|---|---|
| `jaeger` (new) | open source | T | T | T | T | T (OTLP) |
| `zipkin` (new) | open source | T | T | T | T | T (Zipkin v2 JSON) |
| `tempo` (12 §7.2, extended) | open source | T | T | T | T | T (OTLP) |
| `loki` (12 §7.2, extended) | open source | L | L | L | L | L (OTLP or push API) |
| `prometheus` (12 §7.2, extended; also Mimir, Thanos, VictoriaMetrics) | open source | M | M | M | M | M (remote write 1.0, or OTLP) |
| `openobserve` (new) | open source | T L M | T L M | T L M | T L M | T L M (OTLP) |
| `signoz` (new) | open source | T L M | T L M | T L M | T L M | T L M (OTLP) |
| `uptrace` (new) | open source | T L M | T L M | T L M | T L M | T L M (OTLP) |
| `hyperdx` (new; HyperDX / ClickStack) | open source | T L M | T L M | T L M | T L M | T L M (OTLP) |
| `otel_clickhouse` (new; any ClickHouse written by the Collector's ClickHouse exporter) | open source | T L M | T L M | T L M | T L M | — (write through the Collector) |
| `elastic_apm` (new; Elastic Observability, APM Server or managed OTLP) | open source | T L M | T L M | T L M | T L M | T L M (OTLP) |
| `datadog` (new) | SaaS | T L M | T L M | T L M | T L M (within retention) | T L M (OTLP, v2 logs, v2 series) |
| `honeycomb` (new) | SaaS | T L M | aggregates as M (Enterprise plan) | aggregates as M | aggregates as M (7 days) | T L M (OTLP) |
| `newrelic` (new) | SaaS | T L M | T L M | T L M | T L M | T L M (OTLP) |
| `axiom` (new) | SaaS | T L M | T L M | T L M | T L M | T L M (OTLP) |
| `grafana_cloud` (new; one install for the stack's Tempo, Loki and Mimir) | SaaS | T L M | T L M | T L M | T L M | T L M (OTLP gateway) |
| `dynatrace` (new) | SaaS | T L M | T L M | T L M | T L M | T L M (OTLP) |
| `betterstack` (new; Better Stack Telemetry) | SaaS | T L M | T L M | T L M | T L M | T L M (OTLP) |

`integrations.kinds` returns the matrix per kind (`matrix/0`), and the kind page renders it. An install turns on a subset in `provides` (12 §2.2), per signal.

### 3.4 Vendor APIs per kind

Auth secrets live in the vault (12 §2.1); egress goes through `Ket.Egress`; each kind's `test/2` makes one cheap read.

| Kind | Auth | Pull / federated / backfill | Export from Ket |
|---|---|---|---|
| `jaeger` | none, Basic or Bearer (reverse proxy) | query service HTTP API: `GET /api/traces/{traceID}`, `GET /api/traces?service=&operation=&tags=&start=&end=&minDuration=&limit=`, `GET /api/services`, `/api/services/{s}/operations`; Jaeger v2 also serves `/api/v3/traces` (OTLP JSON) **[verify]** | OTLP to the Jaeger v2 collector (`:4318`) |
| `zipkin` | none or Basic | `GET /api/v2/traces?serviceName=&spanName=&annotationQuery=&endTs=&lookback=&minDuration=&limit=`, `GET /api/v2/trace/{traceId}`, `GET /api/v2/services`, `/api/v2/spans` | `POST /api/v2/spans` (JSON v2; Ket encodes spans as Zipkin v2) |
| `tempo` | as 12 §7.2 (`X-Scope-OrgID`) | `/api/v2/traces/{id}`, `/api/search` (TraceQL `q`, `start`, `end`, `limit`, `spss`), `/api/v2/search/tags`, `/api/v2/search/tag/{tag}/values`; TraceQL metrics `/api/metrics/query_range` **[verify]** | OTLP (distributor `:4318`) |
| `loki` | as 12 §7.2 | `/loki/api/v1/query_range` (`direction`, `limit` ≤ 5000), `/loki/api/v1/labels`, `/label/{name}/values`; pull pages by `start` cursor and dedupes equal `(ts, line)` | `/otlp/v1/logs` (Loki ≥ 3.0) or `POST /loki/api/v1/push` |
| `prometheus` | as 12 §7.2 | `/api/v1/query_range`, `/api/v1/series`, `/api/v1/labels`; pull of chosen metric selectors at a step (default 60 s) | remote write 1.0 (`snappy` protobuf `WriteRequest`); OTLP `/api/v1/otlp/v1/metrics` on Prometheus ≥ 3 with the OTLP receiver on **[verify flag name]** |
| `openobserve` | Basic (user + token) per organization | `POST /api/{org}/_search?type=traces\|logs\|metrics` (SQL over a stream, `start_time`/`end_time` µs, `from`/`size`); PromQL `/api/{org}/prometheus/api/v1/query_range`; trace by id through `_search` on the traces stream; names from `/api/{org}/streams`, `/streams/{stream}/schema` and `/{stream}/_values` | OTLP `/api/{org}/v1/traces`, `/v1/logs`, `/v1/metrics` |
| `signoz` | `SigNoz-Api-Key` header (a service account key) | `POST /api/v5/query_range` (`requestType: raw` builder queries with `limit`/`offset`, PromQL as `time_series`); trace by id is a raw query on `trace_id`; names from `/api/v1/fields/keys`, `/api/v1/fields/values`, `/api/v2/metrics` | OTLP (self-hosted collector, or SigNoz Cloud ingest with `signoz-ingestion-key`) |
| `uptrace` | `uptrace-dsn` for ingest, a user's API token as Bearer for reads (not with SSO) | `GET /api/v1/tracing/{project_id}/spans?time_gte=&time_lt=&trace_id=&limit=` (spans and logs, `hasMore`, no order, cursor or filter); trace search through the Tempo-compatible `/api/tempo/{project_id}`; metrics through the Prometheus-compatible `/api/prometheus/{project_id}` | OTLP with `uptrace-dsn` |
| `hyperdx` / `otel_clickhouse` | ClickHouse user (read-only) | SQL over the Collector ClickHouse exporter schema (`otel_traces`, `otel_logs`, `otel_metrics_*` tables; database and table names configurable) over ClickHouse's HTTP interface | OTLP to the HyperDX / ClickStack collector with its ingestion key |
| `elastic_apm` | `Authorization: ApiKey <base64 of id:key>`, or Basic | `POST /<index>/_search` with point in time (`/_pit`) and `search_after` on `traces-apm*`, `traces-*.otel-*`, `logs-*`, `metrics-apm*`, `metrics-*.otel-*` data streams (patterns configurable) | OTLP protobuf (no JSON) to APM Server or the managed OTLP endpoint |
| `datadog` | `DD-API-KEY` + `DD-APPLICATION-KEY`, site (`datadoghq.com`, `us3`/`us5`/`ap1`/`ap2`/`uk1.datadoghq.com`, `datadoghq.eu`, `ddog-gov.com`, `us2.ddog-gov.com`) | spans `POST /api/v2/spans/events/search` (cursor paging, spans retained 15 days by default; the trace-by-id API is a preview and not used), logs `POST /api/v2/logs/events/search`, metrics `POST /api/v2/query/timeseries`; percentiles and names from `/analytics/aggregate` | traces to Datadog's OTLP intake `https://otlp.<site>/v1/traces` (generally available); logs `POST https://http-intake.logs.<site>/api/v2/logs`; metrics `POST /api/v2/series` (points at most 1 h old) |
| `honeycomb` | `X-Honeycomb-Team` (configuration key; an ingest key for export) | Query Data API (Enterprise plan; the last 7 days, 10 results a minute, exact to the minute up to 6 h): `POST /1/queries/{dataset}` then `POST /1/query_results/{dataset}` and poll `GET /1/query_results/{dataset}/{id}`: aggregates only, no raw span export; pull, backfill and federated metrics are those aggregates | OTLP to `api.honeycomb.io` (EU `api.eu1.honeycomb.io`) |
| `newrelic` | user key `API-Key` (NerdGraph); license key for ingest | NerdGraph `POST https://api.newrelic.com/graphql` (EU `api.eu.newrelic.com`, FedRAMP `gov-api.newrelic.com`) with NRQL: `FROM Span SELECT * WHERE trace.id = …`, `FROM Log …`, `FROM Metric …`; windows sized to stay under the NRQL row limit (5,000 rows, 366 buckets) | OTLP `otlp.nr-data.net` (EU `otlp.eu01.nr-data.net`, FedRAMP `gov-otlp.nr-data.net`) with `api-key` |
| `axiom` | `Authorization: Bearer` (API token) | APL `POST /v1/query/_apl?format=tabular` on the dataset's edge deployment (`{region}.aws.edge.axiom.co`) with `startTime`/`endTime`, paging by `_time`; metrics with MPL `POST /v1/query/_mpl` **[verify: public preview at Axiom]** and names from `/v1/query/metrics/info` | OTLP `/v1/traces`, `/v1/logs` with `X-Axiom-Dataset`, `/v1/metrics` with `X-Axiom-Metrics-Dataset` |
| `grafana_cloud` | Cloud access policy token; `GET https://grafana.com/api/instances/{stack}` gives the Tempo, Loki and Mimir URLs and instance ids | the `tempo`, `loki` and `prometheus` operations against the stack's endpoints | OTLP gateway from `/api/instances/{stack}/connections` (12 §6.3) |
| `dynatrace` | platform token for Grail (`storage:buckets:read`, `storage:spans:read`, `storage:logs:read`, `storage:metrics:read`); `Api-Token` for classic APIs | DQL `POST https://{env}.apps.dynatrace.com/platform/storage/query/v1/query:execute` then `query:poll` (`fetch spans`, `fetch logs`, `timeseries`); classic `GET /api/v2/metrics/query` **[verify: whether its timestamps are the starts or ends of slots is not documented]** | OTLP protobuf `https://{env}.live.dynatrace.com/api/v2/otlp/v1/*` with `Api-Token` |
| `betterstack` | source token for ingest; ClickHouse HTTP connection (user, password) for queries | SQL over `remote(<source>_logs\|_spans\|_metrics)` and `s3Cluster(primary, <source>_s3)` at `https://{region}-connect.betterstackdata.com` **[verify: the layout of an OpenTelemetry log in `raw` is not documented]** | OTLP to the source's ingesting host with `Authorization: Bearer <source token>` |

As built (Milestone H, #398): the six open-source kinds `openobserve`, `signoz`, `uptrace`, `hyperdx`, `otel_clickhouse` and `elastic_apm` are `Ket.Integrations.Obs.{OpenObserve, SigNoz, Uptrace, HyperDX, OtelClickHouse, ElasticAPM}`; `hyperdx` and `otel_clickhouse` share `Ket.Integrations.Obs.ClickHouse`. Their **[verify]** notes above were resolved against the vendors' current docs and source, and their matrices carry none. A `trace_search` by duration checks whole traces (newest spans, then the longest ones; `partial` when the vendor had more), OpenObserve logs are paged by time because no column of theirs breaks ties, and `elastic_apm` exports without a key only with `export_anonymous`.
- **Changed:** `uptrace` also pulls and backfills metrics (its Prometheus-compatible API). SigNoz has no `GET /api/v2/traces/{traceId}`; a raw v5 query on `trace_id` is used. The ClickHouse kinds do not use the 03 §12 connector driver: they send GET requests to the HTTP interface (read-only by itself, no settings, so a `readonly = 1` user works) through the same egress guard as the other kinds. Elastic takes no OTLP/JSON, so its export is protobuf.
- **Paging.** `Common.collect/4` reads vendor pages (offset, `search_after`) until the window is read or `page_size` items are in hand, and halves the vendor page when a reply passes 4 MiB. Uptrace has no cursor, so its window is halved instead (`hasMore`).
- **Metrics** are read by name only (`metric_selectors`; `metric_names` for the ClickHouse kinds). Histograms and summaries become `<name>_count` and `<name>_sum`.
- [added] Settings `timeout_s` (every observability kind, 1..60 s, default 15) and `trace_lookback_days` (1..365, default 7: how far back a trace id is looked up where the vendor needs a range). `Retry-After` is now read for every kind.
- **Limits.** Uptrace log search filters after reading at most 10 000 rows and says `partial`; Elastic text search matches whole words; attribute filters on the ClickHouse kinds need the exporter's default `Map` columns; OpenObserve and Uptrace return attribute names with underscores, as they store them.
- Secrets for reading are never sent to the ingest side: SigNoz, Uptrace, HyperDX and Elastic exports carry only their ingest credential, and a missing `export_endpoint` or DSN is an error that says what to set.
- Docs: `docs/admin/integrations/open-source-observability.md`. Tests: `Ket.Integrations.ObsOpenSourceTest` with `Ket.Test.FakeObsVendors`; the ClickHouse kinds run their SQL on the dev-deps ClickHouse.

As built (Milestone H, #399): the seven SaaS kinds are `Ket.Integrations.Obs.{Datadog, Honeycomb, NewRelic, Axiom, GrafanaCloud, Dynatrace, BetterStack}` over `Ket.Integrations.Obs.{Common, Saas}`. The **[verify]** notes above were resolved against the vendors' public docs, without a live account. Three stay, each with its reason, and are in the kind's matrix (`verify`), as is how Axiom writes a `duration` in tabular results (every documented form is read).
- **Changed:** `honeycomb` also backfills its aggregates (7 days). `axiom` uses the edge query API, because `/v1/datasets/_apl` ends on 2026-12-31. `newrelic` has a `fedramp` region.
- **Metrics are buckets.** These APIs give one value per step, and a step changes until its data is in, while a stored point is never rewritten. A pull therefore reads a step once it is `settle_s` (default 60) past its end, and consecutive pulls stay gapless at any `step_s` (`Saas.buckets/4`).
- **Paging.** Datadog by cursor. New Relic, Axiom, Dynatrace, Better Stack (and OpenObserve) by time with `Common.collect_by_time/8`; a New Relic window over 5,000 rows is reported full and the runner halves it. Honeycomb and Grail queries are started and then polled (`Saas.poll/2`) for at most `timeout_s`.
- **Secrets.** Every kind has a reading secret and an ingest secret of its own (Datadog's API key is both), and an export carries only the latter.
- **Limits.** Dynatrace takes platform tokens, not OAuth clients. Datadog text search matches whole words, and its metric queries take no regular expressions (nor do those of Dynatrace and Honeycomb). Grail queries stop at `scan_limit_gb`.
- **Partial answers.** A reply the vendor cut (Grail's scan limit or fetch timeout in `metadata.grail.notifications`, Axiom's `status.isPartial`, Datadog's `meta.status: timeout` or `meta.warnings`) never moves a cursor: `pull` and `backfill` answer `{:partial, message}`, the runner halves the window, and fails with the setting to change at the smallest one. Federated answers are `partial`. Metric queries that returned the vendor's 1,000 series count as `truncated`.
- **Datadog metrics** go out as v2 series: delta values as counts with their interval, the rest as gauges, histograms and summaries as `.count`, `.sum`, `.min`, `.max` (no distributions). **Grafana Cloud** stack lookups are cached per node for ten minutes and outlive an outage of grafana.com for a day; `encode/3` may answer `{:retry, ms}`.
- Docs: `docs/admin/integrations/saas-observability.md`. Tests: `Ket.Integrations.ObsSaasTest` with `Ket.Test.FakeObsSaas`; `betterstack` runs its SQL on the dev-deps ClickHouse.

Limits on top of the vendor's: ≤ 1 request in flight per install, the vendor's documented rate limits with 20 % headroom, `429` / `Retry-After` and `X-RateLimit-*` honoured, and per call ≤ 4 MiB reply, ≤ 10 000 items, the hook or query deadline (federated) or 60 s (pull).

## 4. Receive

### 4.1 OTLP push and guides

- **One receiver.** Pushed data lands through the #235/#236 receiver, unchanged.
- **Guides.** Op `obs.push_guide {integration | kind, signals}` returns ready-to-paste configuration with the env's OTLP endpoint and a key placeholder (or a newly minted ingest-only `sk` when `mint_key: true`, `keys:write` needed):
  - an OpenTelemetry Collector config with a `fanout` of the vendor's exporter and an `otlphttp/ket` exporter, both in the same pipelines;
  - the same for Grafana Alloy;
  - for SDK-level dual shipping, the `OTEL_EXPORTER_OTLP_*` variables and the multi-exporter setup of each server init (§6.4);
  - vendor notes, for example: the Datadog Agent receives OTLP but does not forward it, so dual shipping goes through a Collector **[verify]**; Honeycomb Refinery and Elastic APM Server are fan-out points only through a Collector in front.
- The guide pages (§18) render the same data; the dashboard's kind page shows them with copy buttons.

As built (Milestone H, #397): `obs.push_guide` is a `:write` Op (a minted key is audited; `secret_output`); the endpoint is `KET_PUBLIC_URL/otlp` (a `https://<ket-host>/otlp` placeholder without one), the key placeholder is `<KET_SECRET_KEY>`, and `mint_key` issues an `sk` with surfaces `["sdk"]`, refused for models (the token never reaches a model's context) and for keys with grants (the `keys.create` ceiling).

### 4.2 Live pull import

```
vendor API → Ket.Integrations.Obs.<Kind>.pull/3 → normalized OTel items → edge WAL (otel import record) → otel batchers → otel_spans / otel_logs / otel_metrics
```

- **Runs and cursors.** A sync run (`isr_`, kind `sync`) per install every `interval` (default 60 s, 15 s..1 h) reads from the cursor minus the overlap window (default 2 min, ≤ 1 h), per signal, and advances the cursor after the WAL ack, like 12 §9.6.
- **Marking.** New columns on the three OTel tables: `source` (`LowCardinality(String)`, default `otlp`; pulls write `import:<kind>`, peers `peer:<name>`, SDK tracing `sdk:<platform>`) and `integration_id` (UUID, zero for `otlp`). `otel_traces` carries `source` too. Views filter by source; "what Ket received" and "what Ket pulled" never blur.
- **Dedupe.** Spans by `(env_id, trace_id, span_id)`, logs by `(env_id, ts, hash(body, trace_id, span_id, service))`, metric points by `(env_id, series_hash, ts)`. Each pulled page is written with an insert deduplication token `sha256(integration, signal, page cursor)` (ClickHouse `insert_deduplication_token`, DuckDB and Doris insert tokens or labels as in 11), so a retried page is not written twice; overlap windows are filtered by a bounded anti-join over the page's keys before the WAL append.
- **Signals and filters.** Per install: signals, services (include/exclude), a KEX filter on the normalized item (§5.2 variables), metric selectors (`prometheus`, `datadog`, `newrelic` …: the admin names the metrics; Ket never pulls a whole metrics store), and a `max_items_per_min` budget (default 60 000).
- **Linking.** Pulled items go through the 12 §6.2 linking (user, session, crash and AI trace ids) and the env's PII policy, as pushed ones do.
- **Freshness.** An install whose newest pulled item is older than 3 × `interval` is `degraded` and feeds the `import.lag` alert metric (12 §4.2).

### 4.3 Backfill

`integrations.backfill {integration, signals, from, to}` starts a `backfill` run: newest window first, resumable after restarts, cancellable, with progress (items, windows, rate-limit waits). Windows shrink when a vendor page limit is hit (for example the NRQL row limit) and grow while pages stay small. The vendor's retention bounds the range (`matrix/0`); Ket's `otel.retention_days` applies to backfilled rows by their own timestamps, so a backfill older than the retention writes nothing and says so in the run.

As built (Milestone H, #397): the contract is `Ket.Integrations.Obs` (`matrix/0`, `push_guide/2`, `pull/3`, `backfill/3`, `encode/3`; `query/3` stays the `Ket.Integrations.Kind` callback, which now also takes a `Ket.Obs.Query` struct, because two behaviours cannot both declare it) with the runner in `Ket.Integrations.Obs.sync/4`; the first kinds are `jaeger` and `zipkin` (new modules) and the extended `prometheus`, `loki`, `tempo` (their `data_source` passthrough is unchanged). `integrations.kinds` returns `matrix`; `integrations.query` takes a normalized query as `{shape, ...}`; `integrations.backfill` takes `signals`. **Changed:** pulled pages are not appended to the edge WAL: `Ket.Otel.Import` runs the receiver's normalization (limits, linking, PII policy, DSR suppression, series cap), the anti-join and one `Ket.Analytics.insert_encoded/3` per page with the page's token (`obs:` + SHA-256 of install, signal and window), because a WAL batcher merges records into its own batches and could not keep a per-page token; the cursor moves after that insert. The anti-join reads only the install's own rows (`integration_id`), so dual-shipped `otlp` rows and pulled rows stay separate as §4.2 "Marking" wants. Log keys compare the body itself rather than a hash (no hash function is the same on all three dialects); Doris reads point times at second precision through its compat layer, so a sub-second point can be written twice there (the token still guards a retried page). `otel_traces.source` is the max over the trace's spans (`SimpleAggregateFunction(max, String)`, DuckDB rollup `:max`, Doris `VARCHAR MAX`); CH adds `set(100)` skip indexes on `source`, Doris and DuckDB none. A pull run is started by the 1-minute job `Ket.Integrations.Jobs.Pull` for installs whose `pull_signals` is set and whose last pull is `interval_s` old (sub-minute intervals run once a minute); `max_items_per_min` × the interval bounds a run, a `429` ends it (the next one continues), and a backfill waits `Retry-After` (≤ 60 s, 5 times). Freshness is checked by the 5-minute health job (`degraded` with the age as `last_error`). Prometheus pulls evaluate `metric_selectors` on the `step_s` grid so an overlap re-read yields the same points. Export of the obs kinds goes through `Ket.Otel.Export` for every install with `telemetry_sink` (Zipkin v2, Loki push or OTLP, Prometheus remote write 1.0 or OTLP); Ket has no metrics producer yet, so Prometheus export carries nothing until product metrics (#404-#406). **Not built here (seams):** the KEX pull filter (§5.2), the `import.lag` alert metric (the 12 §4.2 metric does not exist yet; freshness only marks `degraded`), federation and `obs.query` (#400), the query-backend APIs (#403), collector forwarding (#402), product metrics (#404-#406), `ket_peer` (#411), the dashboard kind pages (#414) and the per-kind guides (#415). The other fourteen vendor kinds plug into the same contract.

### 4.4 Federated query

`Ket.Obs.Federation` answers a normalized query (§3.2) from several sources at once without copying:

- **Sources.** `local` (Ket's own tables: pushed, pulled and SDK data, request traces), every install with `otel_federated` in the env (resolution of 12 §2.2), and every Ket peer whose share allows the signal (§9.1).
- **Fan-out.** Each source runs the query in parallel under the caller's deadline (default 10 s for views, the tile's timeout for dashboards). A source that fails or times out is reported in `sources[] {name, status, error, partial, took_ms}`; the others still answer.
- **Merge.**
  - `trace_get`: spans from all sources are merged by `span_id` (first source in the order local, peers, vendors wins on duplicates) into one tree; each span carries `source`.
  - `trace_search` and `log_search`: merged by time, deduped by trace id or log key, cut to the limit.
  - `metric_range`: series stay separate, labelled `ket_source`.
- **Cache.** Results are cached in memory per `(env, query, sources)` for `federation.cache_s` (default 30 s, 0..600; env setting). Nothing is written to the analytics stores.
- **Permissions.** The caller needs `analytics:read` in the env. Vendor data is shown under Ket's masking: values the env's PII policy detects are masked for viewers without `pii:read`, like local rows.
- **Op.** `obs.query {shape, query, sources: "all" | [names], timeout_ms}` (REST, MCP, scripts through `utils.obs`, §10). `obs.sources` lists the sources of the env with their matrix and health.

### 4.5 Where federated results appear

- **Trace detail** (`/traces/$traceId`, #237): when the trace is not local, or is local with missing parents (a span's `parent_span_id` not present), Ket runs `trace_get` against the federated sources and merges the result into the one waterfall. Each span shows a source chip; the header lists the sources asked and their status. "Import this trace" copies it into `otel_spans` (`source = import:<kind>`) through a one-trace backfill.
- **Search** (`/traces` and `/logs`): a Sources picker (default: local plus every federated source); results carry a source column.
- **Dashboard tiles** (§7): every trace, log and metric tile has a source picker.
- **Request-trace links** (13 §15.5): the `customer_trace` link of a kept request trace resolves through federation, so a Ket request trace whose `traceparent` came from a customer backend links to the customer's spans wherever they are stored. The request detail shows the customer's parent span inline when federation returns it.

**As built (#400).**
- `Ket.Obs.Federation` is its own boundary. It runs a Task.Supervisor fan-out with `Task.yield_many` under the deadline. A timed-out source reports `timeout` and a failed one reports `error`.
- Results are cached in Cachex `:ket_obs_federation`, keyed by (env, query, sources) and masked after the read, and only when every source answered `ok`. The TTL is the otel settings limit `federation_cache_s` (default 30, 0..600). That limit is in the `otel_settings` Op, not a separate `federation.cache_s`.
- At most 8 sources and 10,000 merged items. `trace_search` rows carry `sources` (every holder), and `labels` answers are a union.
- `local` (`Ket.Obs.Federation.Local`) reads `Ket.Otel.Read`/`Metrics`. It marks itself `partial` for filters its tables cannot express: attribute filters, a non-error status, regex, non-`=` matchers and limits above the local caps.
- Masking uses the env's PII policy for callers without `pii:read`. It applies to every source, local included, and covers names, status messages, bodies and attributes.
- Peers are a seam only. `config :ket, Ket.Obs.Federation, peers: Mod` (behaviour `Ket.Obs.Federation.Peers`) lists them. The Ket-to-Ket connector (#411) fills it, and the tests use a fake peer.
- Ops:
  - `obs.query` (`analytics:read`, `timeout_ms` 100..60000).
  - `obs.sources` (each source has `type`, `kind`, `signals`, `status` and `importable`, plus `max_sources`).
  - [added] `obs.import_trace {trace_id, source}` (`integrations:write`) copies one trace from a federated install into `otel_spans` through `Ket.Otel.Import`, with a per-trace token. A repeat run dedupes.
  - [added] `otel_traces.get {federated: true}` merges the missing trace or missing parents (local wins on `span_id`). Each span then carries `source`, the output carries `sources[]`, and a trace no source has stays `not_found`.
- `request_traces.get` returns `customer_parent` (the root span's parent from a federated `trace_get`, ±1 h, 3 s), or nil when nothing answers.
- The dashboard has:
  - a Sources picker and a Source column on `/traces` and `/logs` (federated rows come from `obs.query` with no paging; the `/traces` histogram stays local);
  - a partial notice;
  - the trace header's source statuses;
  - span source chips and a Source fact in the span drawer;
  - an "Import trace" button or menu;
  - "Called from" on the request detail.
- Not built here:
  - tile source pickers (#410);
  - `utils.obs` (#413, §10);
  - the dashboard Federation tab (#414);
  - the §14 DSR "data not held by Ket" list;
  - docs (#415).

## 5. Provide

### 5.1 Export of request traces

- **Continuous.** Kept request traces (13 §17.1) are spans in `otel_spans`; every `telemetry_sink` install (12 §6.3 `otlp` and each vendor kind with export) exports them with the env's other Ket spans when its signal selection includes `ket_request_traces` (default on). The vendor encoder (§3.4) is applied: OTLP for most kinds, Zipkin v2 JSON for `zipkin`, the Datadog APIs for `datadog` logs and metrics.
- **Attributes.** As 13 §15.5: `ket.link.*` and `ket.link.url`, plus `ket.request_id`. Resource attributes `service.name = ket`, `service.instance.id = <node>`, `deployment.environment.name = <env slug>`.
- **On demand.** Op `request_traces.export {request_id | trace_id, format: "otlp_json" | "otlp_proto" | "zipkin_json" | "jaeger_json", destination?}` returns the file, or sends it to an install with `telemetry_sink` (a "Send to …" menu on the request detail). Export includes the merged customer spans of §4.5 when `include_federated: true`.

As built (Milestone H, #401): the signal is named `request_traces` (the #258 name the `otlp` kind already used), not `ket_request_traces`; every observability kind that exports traces or logs now has the same `signals` setting (`Ket.Integrations.Kinds.Otlp.signals_property/1`: the Ket data it can carry, default on), so zipkin, jaeger, tempo, loki and later kinds select it like `otlp` does. `ket.request_id` is set on every exported span (not only the root) and every export resource has `service.instance.id` (the node) and `deployment.environment.name` (the env slug) next to `service.name` and `ket.env_id`. A Datadog destination is the `otlp` kind pointed at Datadog's OTLP intake with the `dd-api-key` header **[verify `dd-otlp-source`]**, until the `datadog` kind (#399) brings its own encoder through `Ket.Integrations.Obs.encode/3`. `request_traces.export` takes `id` like `request_traces.get` (req_, air_, trace or client id) at `POST /api/v1/environments/:env_id/request-traces/:id/export`; it is a `:read` Op with `audit_read` (an export leaves an audit row; with a `destination` it also needs `integrations:read`, and sends only to the env's enabled `telemetry_sink` installs that already receive this data continuously, so no egress confirmation); the output carries the file as `content` (`base64` for `otlp_proto`), `filename` `<request id>.<otlp.json|otlp.pb|zipkin.json|jaeger.json>`, or `sent` with a destination (posted once, in the install's own wire format, through `Ket.Otel.Export.deliver/3`). The spans are what `request_traces.get` shows the caller (PII masked without `pii:read`, link kinds it may not open stripped). `jaeger_json` is the Jaeger query API reply (`Ket.Integrations.Obs.Wire.jaeger/1`, span links as `FOLLOWS_FROM`), which Jaeger UI opens. **Seam (#400):** `include_federated` reads the customer's spans of the same trace from Ket's own store (pushed, pulled, SDK-traced; source `local`, placed on the request's clock through its root span); the vendor and peer sources join in `Ket.Traces.Export.customer_spans/4` through `Ket.Obs.Federation` (`trace_get`) when #400 merges. The request detail (env pages; env-less instance requests have no export) has an Export menu: four downloads, "Send to" the env's export integrations (with `integrations:read`), "Include customer spans".

### 5.2 Collector forwarding

Ket forwards received OTLP (pushed, SDK-traced and, when chosen, pulled) to destinations, with one ordered rule set per destination and env.

**Model.** App-DB table `forward_rules` (`fwr_`): `env_id`, `destination` (an `int_` with `telemetry_sink`, or a Ket peer with push, §9.4), `position`, `enabled`, `signals`, `filter` (KEX), `sample_pct`, `pii`, `attributes` (ops list), `batch`, `name`, audit fields. The destination install keeps its connection settings; rules only shape the data.

**Pipeline per destination**, in order:

1. **Signal** match.
2. **Filter**: a KEX expression (05 §3) over the item. Variables: `signal`, `service`, `name` (span or metric name), `kind`, `status`, `duration_ms`, `severity` (number), `severity_text`, `body`, `trace_id`, `sampled`, `source`, `resource.<key>`, `attrs.<key>`, `metric.kind`, `metric.unit`. Only matching items go on; a rule with an empty filter matches all.
3. **Sample %** (0..100, default 100): traces are sampled by trace id (`hash(trace_id) mod 10000 < pct × 100`), so a trace is kept or dropped whole across nodes; logs with a trace id follow their trace, other logs are sampled per record; metrics are not sampled (a rule on metrics may not set it). Errors are kept when `keep_errors: true` (default).
4. **PII**: `env_policy` (default: the env's 06 §5.4.2 detectors and actions, as stored), `raw` (no masking; trusted admins, R-1; audited), or `env_policy_plus` with extra attribute keys and an action each (`mask`, `hash` with the env salt, `drop`).
5. **Attributes**: ordered ops `drop` (glob on keys, for resource, span, log or metric attributes), `rename` (`from` → `to`), `set` (static value), `keep_only` (glob list). Metric attribute drops re-aggregate the points of collapsed series in the batch.
6. **Batch**: `max_items` (default 512, ≤ 10 000), `max_bytes` (default 1 MiB, ≤ 8 MiB), `max_delay_ms` (default 1000, ≤ 30 000), compression `gzip` (default) or none.

A destination with no rules receives nothing; the dashboard's "Forward everything" creates one empty-filter rule.

**Durability.** Forwarding reads the edge WAL's OTLP record kinds through its own cursor per destination (a WAL consumer next to the batchers), so a destination outage does not lose data while the WAL holds it. WAL segments are kept until every consumer has acked, up to `max_lag` per destination (default 15 min or 512 MiB per node, whichever comes first); past it the forwarder skips ahead, counts the drop (`ket_otel_forward_dropped_total{reason="lag"}`) and marks the install `degraded`. Retries follow 12 §6.3 (`429`/`502`/`503`/`504`, `Retry-After`, 3 attempts per batch, then the batch is dropped and counted).

**Forward only.** Env setting `otel.store`: `all` (default) or `forward_only`. With `forward_only`, received OTLP is forwarded and not written to the OTel tables (request traces and SDK linking still work for the data that is stored, such as Ket's own spans); the WAL still provides durability for the forwarders.

**Preview.** Op `forward_rules.preview {rule | rules, destination, sample}` runs unsaved rules against a sample: the last N minutes of stored items (≤ 1000) or a pasted OTLP JSON payload. It returns per item the before and after, the step that dropped it, and an estimate of items/s and bytes/s at the last hour's rate. Stats per rule (`forward_rules.stats`): matched, sampled out, sent, dropped by reason, last error.

As built (Milestone H, #402): context `Ket.Otel.Forward` (`Rule`, `Pipeline`, `Item`, `Worker`, `Stats`, `Preview`); tables `forward_rules` and `forward_rule_counts` (5-minute counts per rule, kept `KET_FORWARD_STATS_DAYS`, 7); Ops `forward_rules.list/get/create/update/delete/reorder/preview/stats`. The WAL side is reusable: `Ket.Ingest.WAL.consumer/3` starts a `Ket.Ingest.WAL.Group`, a budgeted consumer with one durable cursor per member and the `max_lag` skip (#443 uses it with its own member module). `max_lag` is `KET_FORWARD_MAX_LAG_S` / `KET_FORWARD_MAX_LAG_BYTES`. Decisions the plan left open or changed:

- **First match wins.** An item takes the destination's first enabled rule that matches; a rule with `sample_pct: 0, keep_errors: false` in front is an exclusion.
- **Retries last until `max_lag`**, not 3 attempts: with a durable cursor, dropping a batch after 3 attempts would lose data in the outages the WAL is there for. Other answers than 429/502/503/504 drop the batch (`rejected`). A `Retry-After` is honoured up to `max_lag` and holds the whole signal; without one the pause grows to 30 s. At most `KET_FORWARD_PENDING_BYTES` (16 MiB) per forwarder wait in memory.
- **Sampling hash**: the first 32 bits of SHA-256 of the hex trace id, independent of the SDKs' own trace-id ratio samplers (the same function would keep all or nothing of an already sampled stream).
- The receiver marks entries (`fwd`: hops, typed metric attributes, nanosecond times, and the raw content when a `raw` rule exists) only while the env has enabled rules; `forward_only` wraps them as `{:otel_forward, entry}`, a kind without a table. `raw` needs `pii:read`, and so does deleting, reordering or changing a rule in front of an enabled `raw` one so that more items reach it.
- The preview masks the sample before the rules run for a caller without `pii:read` and for the agent (a rename or a filter would reveal values otherwise).
- Pulled telemetry (`include_pulled`, default off) enters the WAL after its insert, in this node's log or an edge node's, and never goes back to the install it came from.
- `forward_only` needs an enabled rule with a live destination and the last enabled rule cannot go while it is set; when every destination goes off later, the ingestion warning `otel_forward_no_destination` is recorded. Signals no rule takes are listed in `warnings` of `otel_settings.*` and their items count as dropped (`unmatched`).
- Loops: `x-ket-forwarded` names the environments telemetry passed (at most 8); an env never forwards what it already forwarded (counted as `looped`; under `forward_only` dropped with the reason `loop`). The header speaks for the whole request, so a batch holds items of one hop list only.
- Re-aggregation sees one batch, so cumulative series exported at different moments can combine into a lower total; exemplars, scope attributes and schema URLs are not kept by Ket and not forwarded.
- Health goes to the env's own telemetry as `ket.forward.items|dropped|lag` and WARN log records of service `ket` (the "Collector forwarding health" template reads them).

**Seams:** a Ket peer with `push` (#411, #412) becomes a destination by joining `Ket.Otel.Export.destinations/1`; the dashboard page is #414. Limits per env are the `otel` settings `max_forward_rules` and `max_forward_destinations`.

### 5.3 Query-backend APIs

Ket serves four read-only APIs under `/obs/v1/`, routed in `KetWeb.PathDispatch` to `KetWeb.Obs.Router` on the `api` role (no session, no CSRF). Each language compiles to `Ket.Analytics` queries (11 §3), so ClickHouse, DuckDB and Doris answer the same; each request is one Op call (`obs.traceql`, `obs.logql`, `obs.promql`, `obs.es_search`), so the dashboard, MCP and scripts can run the same languages.

#### 5.3.1 Auth, tenancy and limits

- **Keys.** `Authorization: Bearer <key>` or HTTP Basic with the key as password (Grafana and Prometheus set either). Accepted kinds: `sk`, `sat`, `pat`. The key needs `analytics:read` in the env and the new key surface `obs` (01 §4.3).
- **Env.**
  - An `sk` key is env-scoped: its env is the tenant.
  - `sat` and `pat` keys name the env with `X-Scope-OrgID: <env_id>` (the multi-tenancy header Tempo, Loki and Mimir clients already send), or with the Basic user name (the env id).
  - A path form `/obs/v1/e/<env_id>/…` serves clients that can set neither.
  - A mismatch between key scope and tenant is `403`.
- **Masking.** Without `pii:read`, PII-tagged values are masked in every result (01 §4.5), and label values that are masked are not filterable by their raw value.
- **Limits** (env settings `obs_api`, defaults): max range 30 days (traces and logs) and 400 days (metrics); ≤ 5000 traces, ≤ 5000 log lines, ≤ 500 series and ≤ 11 000 points per series per query; timeout 30 s; 4 concurrent queries per key, 60 per minute per key (token bucket, `429` with `Retry-After`). Each API can be turned off per env.
- **Errors** use the emulated API's error shape (Prometheus `{"status":"error","errorType","error"}`, Loki and Tempo plain-text 400, Elasticsearch `{"error":{"type","reason"},"status"}`), with the Ket request id in a header.
- **Build info.** `status/buildinfo` endpoints report a version the clients accept **[verify per client]** and `ket` in a vendor field.

#### 5.3.2 Tempo and Jaeger (TraceQL subset)

- **Tempo** (base `/obs/v1/tempo`): `GET /api/echo`, `/api/status/buildinfo`, `/api/traces/{id}` and `/api/v2/traces/{id}` (OTLP JSON or protobuf by `Accept`), `/api/search` (`q`, `start`, `end`, `limit`, `spss`, and the legacy `tags`, `minDuration`, `maxDuration`), `/api/search/tags`, `/api/v2/search/tags`, `/api/v2/search/tag/{tag}/values`, `/api/metrics/query_range` and `/api/metrics/query` (TraceQL metrics subset).
- **Jaeger** (base `/obs/v1/jaeger`): `GET /api/services`, `/api/services/{service}/operations`, `/api/operations`, `/api/traces` (`service`, `operation`, `tags`, `start`, `end`, `minDuration`, `maxDuration`, `limit`), `/api/traces/{id}`, `/api/dependencies` (empty: no service map), so Jaeger UI and Grafana's Jaeger data source work.
- **Data.** `otel_spans` and `otel_traces`: pushed, pulled, SDK and Ket request-trace spans. `federated=1` (Ket extension) adds federated sources.

TraceQL subset:

| Supported | Not supported (400 naming it) |
|---|---|
| spanset filters `{ … }` with `&&`, `\|\|`, `!`, parentheses | `>>`/`<<` beyond one level of descendant, sibling `~` with three operands, `&>>`-style union structural operators |
| intrinsics `name`, `status`, `statusMessage`, `kind`, `duration`, `rootName`, `rootServiceName`, `traceDuration`, `span:id`, `trace:id` | `event:` and `link:` scoped attributes, `instrumentation:` scope |
| attributes `span.x`, `resource.x`, unscoped `.x`; types string, int, float, bool, duration | arrays in attribute values |
| operators `=`, `!=`, `>`, `>=`, `<`, `<=`, `=~`, `!~` (RE2 subset of 11's dialect regex) | `nil` comparisons beyond `!= nil` |
| spanset operators `&&`, `\|\|` between spansets; structural `>` (child) and `>>` (descendant) | |
| pipelines `\| count()`, `avg/min/max/sum(duration \| attr)` compared to a value, `\| select(…)`, `\| by(…)` | `\| coalesce()` |
| metrics: `rate()`, `count_over_time()`, `quantile_over_time(duration, q…)`, `histogram_over_time(duration)`, each with `by(…)` | `compare()`, exemplars |

As built (Milestone H, #403): `KetWeb.Obs` (with `KetWeb.Obs.Tempo`, `KetWeb.Obs.Jaeger`, `KetWeb.Obs.Otlp`) on the `api` role; context `Ket.Obs` (`Access`, `Settings`, `Snippets`, `TraceQL` with `Parser`, `Compile`, `Eval`); Ops `obs.traceql`, `obs_api.settings_get`, `obs_api.settings_update`, `obs_api.connect_snippet`; dashboard page Settings → Observability (env). Decisions the plan left open or changed:

- **Evaluation.** A search is two statements and an exact step in Elixir: the candidate traces (one `GROUP BY trace_id` with a `HAVING countIf(…)` per filter the query needs), then the candidates' spans with one flag column per filter and one value column per selected, grouped or aggregated field; spanset `&&`/`||`, structure and the pipeline run on those rows (`Ket.Obs.TraceQL.Eval`), so ClickHouse, DuckDB and Doris share every statement. A query with structure or a pipeline reads up to 3× `limit` candidates. Metrics are one grouped statement (buckets aligned to the window start; an instant query is one bucket). Attribute values are read with the new dialect callback `json_scalar/2`; numeric comparisons cast with `toFloat64OrNull`, and `!=` on an attribute requires the attribute.
- **The subset as parsed.** Also accepted: `<` (parent), `<<` (ancestor) and `~` (sibling, two operands), `span:parentID`, `min/max/avg/sum_over_time()`, and a filter stage `| { … }`. Refused with `details.unsupported`, besides the table: `parent.` scoped attributes, negated structural operators (`!>`), every union operator (`&>`, `&<`, `&~`), field-vs-field comparisons, arithmetic, `topk`/`bottomk`, any stage after a metrics function, and a regex with lookaround or backreferences (regexes are anchored like RE2's full match).
- **Masking.** Without `pii:read` the identity attributes (`ket.distinct_id`, `ket.anonymous_id`, `user.id`, `enduser.id`, `user.email`, `user.name`, `enduser.email`) and the env's PII-tagged keys read `[masked]`; a filter on one is `403`, and their tag values list nothing.
- **Tenancy.** An `sk` named for another env is `403`; tenants given more than one way (path, header, Basic user) that disagree are `400`, and a `sat`/`pat` with none is `400`. The Basic user names the env only when it is an env id, since Grafana always sends a user.
- **Limits** are per key and node (the `Ket.Ingest.RateLimit` table, so they hold on nodes running the edge; an `api`-only node runs unlimited, as the REST API does). The concurrency cap checks then inserts, so racing requests can pass it by a few.
- **Snippets** (`obs_api.connect_snippet`): `grafana` (Tempo and Jaeger data source provisioning), `jaeger_ui` (nginx proxy) and `curl`; Prometheus, Loki and Elasticsearch clients come with #404/#405. The "Create read key" action mints a `sat` with `analytics:read` on the env and only the `obs` surface. `federated=1` and the Loki, Prometheus and Elasticsearch APIs (#404, #405) and federation (#400) are not built: they add a handler next to `KetWeb.Obs.Tempo` and an Op next to `obs.traceql`.
- **Key surface.** New keys default to all five surfaces; the migration adds `obs` to live `sk` keys with legacy scopes that include `analytics:read` (or `all`) and to live `sk`/`sat` keys whose grants hold `analytics:read`, `analytics:*` or a role.

#### 5.3.3 Loki (LogQL subset)

Base `/obs/v1/loki`: `GET /loki/api/v1/query`, `/query_range`, `/labels`, `/label/{name}/values`, `/series`, `/index/stats`, `/status/buildinfo`, `/ready`; `GET /loki/api/v1/tail` (WebSocket, live mode at 1 s polling of the store, ≤ 1 h per connection).

- **Streams.** Labels are `service_name`, `severity_text` (also as `level`), `source`, `trace_id` and every resource attribute and log attribute with `.` replaced by `_` (Loki's OTLP mapping). Structured metadata is not modelled: all attributes are labels, filtered on the store.
- **Product events as logs.** The stream `{__ket__="events"}` exposes product events of the env as log lines (JSON of name, distinct id, properties after masking), with labels `event` and `source`, so product data is searchable from Grafana Explore. `{__ket__="requests"}` exposes kept request-trace summaries.

| Supported | Not supported |
|---|---|
| stream selectors with `=`, `!=`, `=~`, `!~` | label selectors without any positive matcher |
| line filters `\|=`, `!=`, `\|~`, `!~` (chains) | `\|> ` pattern filters, IP filters |
| parsers `\| json` (with parameters), `\| logfmt` on the body, then label filters with string and number comparisons | `\| pattern`, `\| regexp`, `\| unpack`, `\| decolorize` |
| `\| line_format` limited to `{{.label}}` substitution, `\| drop`, `\| keep`, `\| label_format` renames | template functions |
| metric queries `count_over_time`, `rate`, `bytes_over_time`, `bytes_rate`, `sum/avg/min/max/count by/without`, `topk`, `bottomk`, `quantile_over_time` on unwrapped numbers (`\| unwrap`) | `absent_over_time`, binary operations between two log metric queries |

As built (Milestone H, #404): `KetWeb.Obs.Loki` and `KetWeb.Obs.LokiTail` (WebSocket) on the `api` role; `Ket.Obs.LogQL` with `Parser`, `Compile`, `Pipeline`, `Metrics` and `Streams`; Op `obs.logql` (kinds `query_range`, `query`, `labels`, `label_values`, `series`, `stats`); the env setting `loki` and the limit `max_lines` (≤ 5000 lines per query); goldens per dialect in `test/support/golden/<dialect>/obs`. Decisions the plan left open or changed:

- **Pushdown.** The selector and the leading line and label filters (strings, numbers) compile to the store; the rest of the pipeline runs in Elixir (`Ket.Obs.LogQL.Pipeline`). A log query whose stages all compiled reads exactly `limit` lines; otherwise it reads the 50 000 newest (oldest for `forward`) lines of the range and warns when matches may be left unread. A counting metric (`count_over_time`, `rate`, `bytes_*`) whose stages all compiled counts on the store in buckets of `gcd(step, range)` that tile every window `(t − range, t]` exactly, grouped by its `by` labels when the outer aggregation names them; any other metric reads its lines (≤ 50 000, else `400` asking to narrow it) and evaluates in Ket. A metric whose lines carry `__error__` is a `400`, as in Loki.
- **Labels.** Base labels `service_name`, `severity_text`, `level` (the severity name), `trace_id`, `event_name`, plus every resource and log attribute with characters outside `[A-Za-z0-9_]` as `_` (log attributes win). Every distinct label set is a stream, so `trace_id` and per-line attributes make many small streams. The `source` label is not built for `otel_logs` (the column comes with #397); the events stream's `source` is the `$source` property. A parsed label that collides with an existing one gets `_extracted`.
- **Also accepted:** `first/last/min/max/sum/avg/stddev/stdvar_over_time` on unwrapped values (`duration()`, `bytes()` conversions), `stddev`/`stdvar` aggregations, arithmetic and comparisons (with `bool`) against numbers, label filters on durations and byte sizes with `and`/`or` and parentheses, `logfmt --strict --keep-empty`, and `vector(n)` (Grafana's health check `vector(1)+vector(1)`). Refused with `details.unsupported`, besides the table: `distinct`, `rate_counter`, `label_replace`, `sort`, set operators, subqueries, `offset`, regexes with lookaround or backreferences. A log query as an instant query is a `400`.
- **Bytes** count UTF-8 characters of the line (the same on every backend).
- **Product events and requests.** `{__ket__="events"}` labels `event`, `source`, `lib`, `os`, `browser`, `device_type`, `country_code`; the line is JSON of `event`, `uuid`, `distinct_id` and `properties`. `{__ket__="requests"}` labels `type`, `method`, `route`, `status`, `source`, `error_code`, `model`, `provider`, `node`; the line adds `request_id` (`req_…`), `trace_id`, `duration_ms`, bytes, `ip`, `user_agent`, `distinct_id`, `keep_reason`. Without `pii:read` the distinct id, IP, user agent, identity attributes and PII-tagged keys read `[masked]`, and a selector or filter on a masked label is `403`.
- **Tail** polls the store every second from the last line it sent (forward, `limit` lines per poll, `delay_for` ≤ 5 s), for at most an hour; a query error closes the socket (1011). Not built: `/loki/api/v1/index/volume`, `/detected_fields`, `/detected_labels`, `/patterns` and `/format_query` (they add routes to `KetWeb.Obs.Loki` and kinds to `obs.logql`).

#### 5.3.4 Prometheus (PromQL subset and remote read)

Base `/obs/v1/prometheus`: `GET|POST /api/v1/query`, `/api/v1/query_range`, `/api/v1/series`, `/api/v1/labels`, `/api/v1/label/{name}/values`, `/api/v1/metadata`, `/api/v1/status/buildinfo`; `POST /api/v1/read` (remote read: snappy-compressed protobuf `ReadRequest`; response type `SAMPLES`, and `STREAMED_XOR_CHUNKS` when the client accepts it), so a Prometheus server can list Ket under `remote_read`. R-45 adds KRM series, metadata and resolution routing to this API (26 §15.4).

- **Series.** `otel_metrics` rows (names normalized with the OTel → Prometheus rules: `.` → `_`, unit and `_total` suffixes) and the product metrics of §5.4. Histograms expose `_bucket`, `_sum`, `_count`; exponential histograms are converted to classic buckets at the stored bounds.
- **Subset.**

| Supported | Not supported |
|---|---|
| instant and range vector selectors with all four matchers, `offset`, `@` with a timestamp | subqueries `[1h:5m]` |
| `rate`, `irate`, `increase`, `delta`, `idelta`, `resets`, `changes`, `*_over_time` (avg, min, max, sum, count, last, quantile, stddev) | `predict_linear`, `holt_winters`, `label_replace` with regex groups beyond `$1` |
| aggregations `sum`, `avg`, `min`, `max`, `count`, `stddev`, `topk`, `bottomk`, `quantile`, `count_values` with `by`/`without` | `group_left`/`group_right` many-to-one matching |
| binary operators with scalars; one-to-one vector matching with `on`/`ignoring`; comparison operators and `bool`; `and`, `or`, `unless` | native histograms functions |
| `histogram_quantile`, `abs`, `ceil`, `floor`, `round`, `clamp*`, `time()`, `vector()`, `scalar()`, `label_join`, `sort*`, `absent` | |

As built (Milestone H, #405): `KetWeb.Obs.Prometheus` next to the Tempo and Jaeger handlers (also `/-/ready`, `/-/healthy`; form bodies count as query parameters; `buildinfo` reports 2.53.0 so Grafana enables POST, metadata and the series and label APIs); context `Ket.Obs` gains `PromQL` (with `Parser`, `Compile`, `Series`, `Eval`, `Num`) and `RemoteRead`; Op `obs.promql` (kinds `query`, `query_range`, `series`, `labels`, `label_values`, `metadata`, `read`); the `prometheus` switch, the `max_metrics_range_days` limit (default 400) and the `prometheus` connect snippet (a `remote_read` block; the `grafana` snippet adds a Prometheus data source). Decisions the plan left open or changed:

- **Evaluation.** As TraceQL: SQL reads the points of each selector (metric names resolved against the env's catalog in Elixir, `job` and attribute matchers in SQL, over the union of the windows the query needs) and evaluation is exact in Elixir with Prometheus's semantics (5 min lookback, `(t - r, t]` ranges, extrapolated `rate`/`increase`/`delta`, bucket interpolation in `histogram_quantile`, NaN and ±Inf). One query reads at most 1 000 000 points; the series and label APIs at most 10 000 series, with `warnings` when cut. Statements are ClickHouse SQL through the shared compat layer, so DuckDB and Doris run the same ones (goldens for all three).
- **Series.** `job` is `service.name`; there is no `instance` label (a series is `series_hash`, which leaves out the resource). Point attributes are labels with their keys sanitized (on a collision the first key in sort order wins). Delta temporality is accumulated into cumulative series per series; an exponential histogram's zero bucket is `le="0"` and its negative buckets have negative bounds; summaries expose `quantile`, `_sum`, `_count`. Gauges with unit `1` get `_ratio`, `{…}` units are dropped.
- **The subset as parsed.** Also accepted: `idelta`, `deriv`, `present_over_time`, `stdvar*`, `group`, `sgn`, the math and date functions, `timestamp`, `label_replace` with `$1`, `atan2`, and `@ start()`/`@ end()`. Refused with `details.unsupported` (a 400 `bad_data`): the table's right column, `double_exponential_smoothing`, and `histogram_count`/`sum`/`avg`/`fraction`/`stddev`/`stdvar`. Execution errors (duplicate label sets, many-to-one without `group_left`) are 422 `execution`.
- **Masking** as §5.3.2: identity attributes and PII-tagged keys read `[masked]` without `pii:read`, and a matcher on one is `403`.
- **Remote read.** Snappy, the `prompb` messages, CRC32C frames and Gorilla XOR chunks (≤ 120 samples each) are encoded by hand in `Ket.Obs.RemoteRead`, with the decoders a client uses (the tests decode both response types). Answers are snappy literal blocks.
- **Not built here.** Product metrics (#406) land in `otel_metrics` and so in this API unchanged; `query_exemplars`, `format_query` and KRM series, metadata and resolution routing (#555) add routes to `KetWeb.Obs.Prometheus` and kinds to `obs.promql`. Built by #555: see 26 §15.4 (as built).

#### 5.3.5 Elasticsearch `_search` subset

Base `/obs/v1/es`: `GET /` (cluster info), `GET /_mapping`, `GET /<index>/_mapping`, `GET|POST /<index>/_field_caps`, `GET|POST /<index>/_search`, `POST /_msearch` (newline-delimited, used by Grafana's Elasticsearch data source **[verify the calls and version check of the current Grafana release]**).

- **Indices** (patterns with `*` and comma lists): `ket-spans`, `ket-logs`, `ket-metrics`, `ket-events`, `ket-requests`. Documents are flattened ECS-like objects (`@timestamp`, `trace.id`, `span.id`, `service.name`, `log.level`, `message`, `attributes.*`, `resource.*`).
- **Query DSL**: `bool` (`must`, `filter`, `should` with `minimum_should_match`, `must_not`), `term`, `terms`, `match`, `match_phrase`, `range`, `exists`, `prefix`, `wildcard`, `ids`, `query_string` (Lucene subset: fields, `AND`/`OR`/`NOT`, phrases, wildcards, ranges). Other query types are a `400` with `type: parsing_exception`.
- **Aggregations**: `date_histogram` (`fixed_interval`, `calendar_interval`, `min_doc_count`, `extended_bounds`), `histogram`, `terms` (`size` ≤ 1000, `order`), `filters`, `range`, `avg`, `sum`, `min`, `max`, `value_count`, `cardinality` (approximate), `percentiles`, `top_hits` (size ≤ 100), nested two levels deep.
- **Hits**: `size` ≤ 10 000, `from` + `size` ≤ 10 000, `search_after`, `sort` on fields, `_source` includes and excludes, `track_total_hits`.

As built (Milestone H, #404): `KetWeb.Obs.Elastic` on the `api` role; `Ket.Obs.ES` with `Indices`, `Query`, `Lucene` and `Aggs`; Op `obs.es_search` (kinds `search`, `mapping`, `field_caps`); the env setting `elasticsearch`; goldens per dialect for every query clause and aggregation. Decisions the plan left open or changed:

- **Grafana's calls** (Grafana 11 Elasticsearch data source): `GET /` (the answer claims version 8.15.0 with `build_flavor: ket`), `GET /_cluster/health` (the health check, always `green`), `GET /<index>/_mapping` (the field list) and `POST /_msearch` with one `{index}` header and body per query; every answer carries `X-Elastic-Product: Elasticsearch`. `_msearch` takes ≤ 100 searches, each an `obs.es_search` call answering its own `status`.
- **One index per search.** A pattern that resolves to more than one index is `illegal_argument_exception` for `_search` (mapping and field caps take many); an index pattern that matches none is `index_not_found_exception`.
- **Fields.** Fixed fields per index (dates as epoch ms in sorts, ISO strings in `_source`), plus `attributes.*` and `resource.*` (logs, spans), `attributes.*` (metrics), `properties.*` (events); `_source` keeps dotted names (`properties.plan`, `log.level`) rather than nested objects. A field the index does not map matches nothing, as in ES. Without `pii:read` the identity fields read `[masked]` and a query, aggregation or sort on them is `security_exception` (`403`).
- **Window.** A search reads at most `max_range_days` back from now; its own `@timestamp` range narrows that. `track_total_hits` counts to 10 000 by default (`relation: gte` past it), exactly when `true`.
- **Aggregations** run one grouped statement per bucket level (`filters` and `range` one per bucket), at most 65 536 rows each, else `too_many_buckets_exception`; also `stats`, `interval` (the legacy date histogram key) and `missing` on `terms`. `date_histogram` takes `time_zone` UTC only; other zones are a `parsing_exception`. Not built: `_count`, `_async_search`, `_pit`, scroll, highlighting (accepted and ignored), `script_fields`, runtime mappings and other query or aggregation types (`parsing_exception`); the Prometheus API (#405) and federation (#400) add their handlers next to these.

### 5.4 Product data as metrics

- **Definitions.** App-DB table `product_metrics` (`pdm_`, per env): `name` (`[a-z][a-z0-9_]*`, exported as `ket_<name>` plus unit suffix), `kind` (`counter` | `gauge` | `histogram`), `source`, `labels` (allowed label keys), `interval_s` (60 default, 15..3600), `max_series` (default 1000, ≤ 50 000), `store` (also write to `otel_metrics`, default true), `enabled`, `description`.
- **Sources** (each with the labels it allows):
  - `events`: count of an event name or a KEX-filtered set; unique users; a numeric property's sum or histogram. Labels: event name, chosen properties, platform, country, client.
  - `insight`: a saved trends insight (its series and breakdowns become series and labels).
  - `ai`: AI requests, tokens, cost, latency histogram, cache hits, errors (labels: model, alias, provider, status class, `vk` key name).
  - `flags`: evaluations and exposures per flag and variant.
  - `crashes`, `feedback` (count, NPS, CSAT), `revenue`, `scripts` (invocations, errors, duration histogram per script and hook), `requests` (kept request traces per type, route and status class), `users` (active users by window).
- **Cardinality guard.** Per metric, label values beyond the top `max_series` (by the last interval's value) fold into `__other__`; label keys the admin did not choose are never exported; an env-wide cap (default 20 000 series) refuses enabling a metric that would cross it (`preview` shows the estimate); series dropped by the guard are counted (`ket_product_metric_series_dropped_total`) and shown on the metric.
- **Computation.** `Ket.Obs.ProductMetrics` (jobs role) runs each metric's query on the analytics backend every interval as one bounded query, keeps the latest values in a cache per env, and optionally writes points to `otel_metrics` with `service_name = 'ket.product'`. Counters are cumulative from the metric's creation (reset when the definition changes, with `_created` exposed).
- **Out.**
  - **Prometheus scrape**: `GET /obs/v1/metrics` (env by key or tenant header as §5.3.1), text exposition format 0.0.4, OpenMetrics 1.0 when `Accept` asks for it. A scrape reads the cache and never queries the backend. The dashboard mints a scrape key: a `sat` with `analytics:read` on the env and the `obs` surface only.
  - **OTLP push**: to every `telemetry_sink` install whose signal selection includes `ket_product_metrics`, every `interval_s`, temporality per install (`cumulative` default, `delta`).
  - **PromQL**: the same names through §5.3.4 (history from `otel_metrics` when `store` is on).
- **Ops**: `product_metrics.list/get/create/update/delete`, `product_metrics.preview` (estimated series and the current values), `product_metrics.sources` (the source catalog with label options).

As built (Milestone H, #406): context `Ket.Obs.ProductMetrics` (with `Sources`, `Exposition`), schema `Ket.Obs.ProductMetric`, job `Ket.Obs.Jobs.ProductMetrics`, handler `KetWeb.Obs.Metrics`; Ops `product_metrics.list/get/create/update/delete/preview/sources` plus `product_metrics.values` (the current series the scrape serves, PII-tagged `prop.<key>` values masked without `pii:read`); dashboard page Settings → Product metrics (env) and the `metrics` switch, `product_series` cap and `prometheus` client on Settings → Observability. Decisions the plan left open or changed:

- **Definition.** A metric is a `source` plus a `measure` (the catalog `product_metrics.sources` lists both, with each measure's fixed kind and unit), `labels`, and `params`: `filters` (label → value or `*` glob, ≤ 20), `event` and `property` (events), `insight_id` (insight), `window_s` (gauges) and `buckets` (histograms; default 5..10 000). KEX has no SQL compiler, so "a KEX-filtered set" is these structured filters. Labels are the source's columns plus `prop.<key>` for events and users (exported with the dot as an underscore), at most 10. Names may not end in `_total`, `_created`, `_bucket`, `_count`, `_sum` or `_info`; units add `_milliseconds`, `_usd` or `_tokens`. At most 200 metrics per env.
- **Cache.** The computed series live in the row's `state` (with `series_count`, `dropped_total`, `computed_at`, `last_error`), so every node serves the same values and a scrape reads only the app DB. `product_metrics` has backup class `env`.
- **Computation.** The job runs every minute (Oban cron) and, when a metric's `interval_s` is under 60, enqueues follow-ups within the minute. Counters and histograms add the window since the last computation (≤ 1 day, so a long outage loses the rest); gauges recompute over `window_s` (default the measure's window, else `interval_s`). Each metric is one statement capped at 50 001 rows. Exposures and exposed users read the daily `flag_exposures` table, so their window rounds to days. The insight source runs the saved trends insight as saved (its own range and interval) and reads each series' latest non-empty bucket; other insight kinds are refused.
- **Guard.** Label sets rank by `{last window's value, cumulative}`; the rest and any earlier `__other__` fold into one `__other__` series (sums, and averages for NPS/CSAT), and each fold adds to `dropped_total`. The env cap is `obs_api` setting `product_series` (default 20 000, 1..200 000) against the worst-case estimate (1 without labels, else `max_series + 1`) of enabled metrics.
- **Exposition.** Counters expose `<family>_total` and `<family>_created` (a separate gauge family in 0.0.4, the counter's own samples in OpenMetrics); histograms `_bucket` (cumulative, `le` as floats and `+Inf`), `_sum`, `_count` and `_created`; plus `ket_product_metric_series_dropped_total{metric}`. The `obs_api` switch `metrics` (default on) answers 403 when off.
- **OTLP push.** The `otlp` kind gains the signal `ket_product_metrics` and the config field `metrics_temporality`; delta points start at the previous computation, cumulative ones at `reset_at`. History (`store`) goes to `otel_metrics` as service `ket.product`, cumulative.
- **Late rows (review fix).** Counter and histogram windows trail `now` by `lag_ms` (default 10 s, `config :ket, Ket.Obs.ProductMetrics`) so rows still in the batcher or WAL land in the next window; on `events` and `crash_occurrences` they window on `received_at` (with `ts` at most 3 days older, for partition pruning), so SDK offline queues are counted when they arrive. Statements carry `max_execution_time` (the env's `timeout_s`, at most 50 s, under the job's 55 s cut); a timeout lands in `last_error`. Labels whose Prometheus names collide (`prop.a.b`, `prop.a_b`) are refused.
- **Not built here.** PromQL over `ket.product` history and remote read (#405: it reads `otel_metrics` and can serve the current values through `ProductMetrics.values/2`), Loki and Elasticsearch (#404) and federation (#400).

## 6. Zero-config tracing

### 6.1 Env tracing settings

Env setting `tracing` (Ops `tracing_settings.get/update`, `analytics:read` / `analytics:write`):

```json
{
  "enabled": false,
  "sample": 1.0,
  "propagate_origins": ["self"],
  "browser": {"page_load": true, "fetch": true, "xhr": true, "routes": true, "vitals": true, "interactions": false, "long_tasks": false, "resources": false},
  "mobile": {"app_start": true, "screens": true, "http": true, "frames": true},
  "event_trace_ids": true
}
```

- **Delivery.** The settings ride on `GET /f/v1/bootstrap` (as the UI Kit descriptors do, 19 §7.1), so turning tracing on in the dashboard turns it on in every browser and mobile SDK without a code change. That is the "zero config": the SDK is already installed.
- **`sample`.** Per session, from the session uuid (the same bucket as the SDK's `sampleRate`, 02 §14.3). The dashboard suggests 0.1 for production envs.
- **`propagate_origins`.** Origins (with `*` subdomain wildcards) whose requests get `traceparent`. `self` is the page's own origin. Ket's own host is always included (§6.5). Third-party origins are never added implicitly, because the header triggers a CORS preflight there.
- **`event_trace_ids`.** Events tracked while a span is active carry `$trace_id` and `$span_id` properties, so the event drawer links to the trace.
- **Data path.** SDK spans go to the OTLP receiver (#235) with the SDK's key (`pk` for browser and mobile, accepted for traces and logs, 12 §6.2) as OTLP/HTTP JSON, `source = sdk:<platform>`. Spans honour consent: none are recorded while analytics consent is missing or the user opted out (02 §14.2).
- **Resource attributes.** `service.name` (client slug, or the SDK's `service` option), `service.version` (app version), `deployment.environment.name`, `telemetry.sdk.*`, `session.id` (the Ket session id), `ket.distinct_id`, and `user.id` when identified, so the 12 §6.2 linking works.

### 6.2 Browser (`@ket/js`)

- **Lazy chunk `tracing`** (≤ 6 KB gz, size-limit gate; the core grows by ≤ 0.3 KB gz for the loader), loaded after the bootstrap says `enabled`, never on the critical path. Ket's own tracer, not the OpenTelemetry JS SDK (whose web packages are several times the budget).
- **Spans:**
  - `documentLoad` (root of the page) with children from Navigation Timing: `dns`, `connect`, `tls`, `request`, `response`, `dom_interactive`, `dom_complete`, `load`;
  - `resource` spans for scripts, styles and images when `resources: true` (sampled to ≤ 50 per page);
  - `fetch` and `xhr` client spans (method, URL with the pageview's query redaction, status, size), with `traceparent` injected on allowed origins;
  - `navigation` spans for SPA route changes (`history.pushState`, `replaceState`, `popstate`), ending at the next network idle or 10 s;
  - web vitals (LCP, INP, CLS, FCP, TTFB) as attributes and events on the page span, plus zero-duration spans `web_vital.<name>` so they can be queried;
  - `interaction` spans (click or key → the fetches it caused) when `interactions: true`; `long_task` events when `long_tasks: true`.
- **Export.** A small queue: flush at 50 spans or 5 s, `sendBeacon` on `pagehide`, the SDK's retry rules (02 §4.13).
- **Bring your own OTel.** `@ket/js/otel` (separate entry, not in the core budget) gives an exporter and resource for apps that already run OpenTelemetry JS, and makes `@ket/js` read the active OTel context instead of its own tracer.
- **Opt-out.** `init(key, {tracing: false})` disables it regardless of the env; `tracing: {fetch: false, …}` turns off parts.

### 6.3 Mobile

| SDK | Package | Automatic | One call |
|---|---|---|---|
| Android | `packages/sdk-kotlin` (`dev.ket:ket-android`) | app start (cold, warm), activity and fragment screen loads, slow and frozen frames, `HttpURLConnection` through `URL.setURLStreamHandlerFactory` **[verify feasibility]** | `KetOkHttp.install(builder)` adds the interceptor; optional Gradle plugin `dev.ket.tracing` adds it at build time by bytecode instrumentation |
| iOS | `KetTracing` product in `packages/sdk-swift` (SPM), on `opentelemetry-swift` **[verify version and license]** | app start, view controller loads, `URLSession` (swizzled, opt-out), frame drops | `.ketTraced("name")` SwiftUI modifier for screens |
| Flutter | `ket_tracing` in `packages/sdk-flutter` | app start, `Navigator` routes (observer added by `KetTracing.init`), `dart:io` HTTP through `HttpOverrides.global` | `KetDioInterceptor` for Dio |
| React Native | `@ket/react-native-tracing` in `packages/sdk-rn` | app start (native module), `fetch` and `XMLHttpRequest`, JS errors as span events | `KetTracing.navigationIntegration(navigationRef)` for React Navigation |

- iOS, Flutter and React Native have no full Ket SDK yet (#43, #137, #45 are Later). Their tracing ships first as these standalone packages with their own minimal transport (OTLP/HTTP JSON, a disk queue, the 02 §4.13 retry rules), and the full SDKs absorb them when they land.
- Each reads the env tracing settings from `GET /f/v1/bootstrap` with the `pk` key and the app's session id, and injects `traceparent` into requests to allowed origins.
- **Budgets** (02 §14.4): Android ≤ 60 KB added to the AAR; iOS `KetTracing` ≤ 400 KB arm64 **[verify after measuring opentelemetry-swift]**; Flutter and React Native packages ≤ 50 KB of Dart or JS each.

### 6.4 Server one-call init

Each language gets a small package that configures the upstream OpenTelemetry SDK with its auto-instrumentation, points the exporters at Ket's OTLP endpoint with the `sk` key, sets the resource attributes of §6.1 and a parent-based ratio sampler from the env's `sample`, and returns a shutdown function. Standard `OTEL_*` variables still override everything. Versions are pinned in each package at build **[verify every upstream version]**.

| Language | Package | Call | Instrumentation |
|---|---|---|---|
| Node | `@ket/otel` | `import "@ket/otel/register"` or `initTracing({key, host})` | `@opentelemetry/sdk-node` + `@opentelemetry/auto-instrumentations-node` |
| Python | `ket-otel` (PyPI) | `ket_otel.init(key=…, host=…)`, or `ket-otel-instrument python app.py` | `opentelemetry-distro`, `opentelemetry-instrumentation` bootstrap |
| Go | `ket.dev/go/otel` | `shutdown, err := ketotel.Init(ctx, ketotel.Config{…})` | SDK and exporters; wrappers `ketotel.Handler`, `ketotel.Transport`, `ketotel.SQL`; the eBPF auto-instrumentation is documented **[verify maturity]** |
| .NET | `Ket.OpenTelemetry` (NuGet) | `builder.Services.AddKetTracing()` | ASP.NET Core, HttpClient, SqlClient, EF Core; zero-code `OTEL_DOTNET_AUTO_*` documented |
| Ruby | `ket-otel` (gem) | `KetOtel.configure` | `opentelemetry-instrumentation-all` with `use_all` |
| PHP | `ket/otel` (Composer) | autoload registration with `KetOtel::init()` | `open-telemetry/sdk` + `ext-opentelemetry` auto-instrumentation packages |
| Java | `dev.ket:ket-otel-extension` | `-javaagent:opentelemetry-javaagent.jar -Dotel.javaagent.extensions=ket-otel-extension.jar` | the upstream Java agent; the extension sets endpoint, key, resource and sampler |
| Elixir | `ket_sdk` (`packages/sdk-elixir`) | `KetSDK.OTel.setup(key: …, host: …)` | `opentelemetry`, `opentelemetry_exporter`, and `opentelemetry_phoenix`, `opentelemetry_ecto`, `opentelemetry_finch`, `opentelemetry_req`, `opentelemetry_oban` when present |

Every package also exports logs through the OTel logs bridge where the language's SDK has one, and adds the Ket SDK's own spans (§6.5) when both are installed.

### 6.5 Ket's own SDK calls join the customer's trace

- **Outgoing.** Every Ket SDK HTTP call carries `traceparent` (and `tracestate`) from the span active at call time: flag evaluation (`/f/v1`), computed values (`/c/v1`), the AI proxy helpers (`/ai/v1`), the REST client `@ket/api` and the server SDKs' synchronous calls. Batched ingest flushes carry no `traceparent` (the flush is not part of a customer operation); each event instead carries `$trace_id` and `$span_id` (§6.1).
- **Ket side.** The `req_` request adopts the incoming `traceparent` (13 §12.2), so the kept request trace has the customer's trace id; its root span is a child of the customer's span. The CORS configuration of the edge, AI and API listeners allows the request headers `traceparent` and `tracestate` and answers preflights with `Access-Control-Max-Age: 86400`.
- **Links.** The request trace's `customer_trace` link (13 §15.5) is set whenever the trace id came from a client, resolved through federation (§4.5). The customer's trace in `/traces/$traceId` shows Ket's spans already (13 §17.1).
- **Tail decision.** New KEX variables in 13 §16.2: `trace.client_traced` (the request carried a valid `traceparent`) and `trace.client_sampled` (its sampled flag), also stored as `request_traces` columns `client_traced` and `client_sampled`. The default expression does not use them; an owner who wants every client-sampled Ket call kept writes `trace.client_sampled || …`. End users stay untrusted (R-1): an admin chooses this, a client cannot force it.

### 6.6 Opt-outs

Every SDK honours `tracing: false` (or the language's equivalent) and the env's `enabled: false`; each part has its own flag (§6.1). Tracing records nothing for opted-out users. The browser core budget (02 §14.4) is unchanged apart from the ≤ 0.3 KB loader.

**As built (#407).** Ops `tracing_settings.get` (`analytics:read`) and `tracing_settings.update` (`analytics:write`, set at the close/ti merge; it shipped with `events:write` before `analytics:write` existed) at `GET/PATCH /api/v1/environments/:env_id/tracing-settings`, also MCP; the patch merges into `env.settings["tracing"]` and is validated against the §6.1 shape (unknown keys rejected, `sample` 0..1, origins `self`, `https://host[:port]` or `*.host`). `GET /f/v1/bootstrap` carries `tracing`: `{"enabled": false}` when off, else the effective settings plus `service` (client slug) and the `otlp` path. `@ket/js` core stays at 16 KB (measured 16 272 B gz): the loader imports the lazy `tracing` chunk (measured 4 020 B gz) only after the bootstrap enables it, and never while consent is denied or the user opted out (it waits for the consent change). Vitals are zero-duration `web_vital.<name>` spans plus page-span attributes; export flushes at 50 spans or 5 s and uses `fetch(…, {keepalive: true})` on `pagehide` (a `sendBeacon` cannot carry the `Authorization` header). Spans are sent with resource attribute `ket.source = sdk:browser`. `@ket/js/otel` is a separate entry (exporter, resource, and a `Symbol.for("ket.trace.headers")` provider so `@ket/js` uses the active OTel context). `request_traces` gains `client_traced` and `client_sampled` (ClickHouse `UInt8`, Postgres `SMALLINT`, DuckDB `UTINYINT`, Doris migration 0407) and KEX `trace.client_traced` / `trace.client_sampled`. The TCF consent bridge was made lazy so the core budget holds. No dashboard page: the tracing settings are API/MCP only until the observability settings page (#414) exists.

**As built (#408).** `@ket/otel` (sdk-node 0.302.0, auto-instrumentations-node, `@ket/otel/register` and `initTracing`), `ket-otel` (Python; SDK 1.46.1 / contrib 0.67b1, `ket_otel.init` and the `ket-otel-instrument` CLI, logs through `opentelemetry.sdk.logs`), `ket.dev/go/otel` (OTel Go 1.48.0; `Init`, `EnvSettings`, `Handler`, `Transport`, `SQL`, `Logger` over `otelslog`; the eBPF agent is only mentioned in the README), `Ket.OpenTelemetry` (OTel .NET 1.21.0, targets `net10.0` because Microsoft.Extensions 11 dropped earlier targets), `ket-otel` gem (`KetOtel.configure` sets `OTEL_*` then `use_all`), `ket/otel` Composer (autoload `register.php` → `KetOtel::init()`), `dev.ket:ket-otel-extension` (an `AutoConfigurationCustomizerProvider` on SPI 1.68.0, Java 11) and `KetSdk.OTel.setup/1` in `packages/sdk-elixir` (opentelemetry 1.7.0, exporter 1.11.0, `http_protobuf`; Bandit, Phoenix, Finch, Oban and Ecto instrumented when loaded; no Elixir logs bridge, the Erlang SDK has none). Every package reads the env `sample` from the bootstrap when no explicit sample is given, uses a parent-based ratio sampler, exports to `<host>/otlp/v1/{traces,logs}` with the `sk` key, and leaves `OTEL_*` variables in charge. Node, Go and Elixir Ket SDK calls send `traceparent` from the active span; batched ingest flushes do not.

**As built (#409).** Android lives in `packages/sdk-kotlin`: `KetTracing` in core (own minimal tracer, OTLP/HTTP JSON, disk queue of ≤ 20 failed batches sent first on start, retry on 0/408/429/5xx with backoff ≤ 300 s, per-session sampling from the session id, consent gating), automatic `app_start.cold/warm`, activity and fragment `screen_load`, slow/frozen frames (API 24+); `KetOkHttp.install(builder)` and the optional Gradle plugin `dev.ket.tracing` (ASM 9.11.1, rewrites `OkHttpClient.Builder.build()` calls). `HttpURLConnection` auto-instrumentation is not built (`URL.setURLStreamHandlerFactory` can be set once per process and breaks apps or libraries that set it). OkHttp 5 forced `compileSdk 37`. The 60 KB budget is measured as the compressed class bytes the AAR grows by (32 515 B). iOS `KetTracing`, Flutter `ket_tracing` (+ `ket_tracing/dio.dart` with `KetDioInterceptor`) and `@ket/react-native-tracing` use the same own minimal tracer and transport instead of `opentelemetry-swift` (keeps the 400 KB arm64 budget without a second dependency tree); RN app start uses `appStartTime` from an optional native module (or the option), falling back to the JS bundle load time. `scripts/ci/mobile-tracing-size.mjs` prints the size report (RN 6 526 B, Flutter 18 714 B; Swift arm64 binary size is checked in the macOS CI job). CI gains jobs for the Go, Kotlin, Python, .NET, Ruby, PHP, Flutter and Swift packages; Swift, Flutter, Ruby and PHP tests were written but not run locally (toolchains opt-in).

## 7. Dashboards: tiles and templates

No new area. The insights dashboards (02 §10, #99, #155) gain tile kinds, each with a source picker (local, any federated source, or all, §4.4), dashboard variables and the existing time range:

| Tile | Query | Shows |
|---|---|---|
| `trace_stats` | service, span name, filters, or TraceQL | rate, error rate and latency percentiles over time (RED), split by a breakdown |
| `trace_list` | filters or TraceQL | the slowest or latest traces; a row opens the waterfall |
| `log_volume` | filters or LogQL | log counts over time by severity or a label |
| `log_stream` | filters or LogQL | the latest lines, live at 5 s when the dashboard is live |
| `metric` | the `otel_metric` source (#237) or PromQL | series, single value or table through the existing chart components |
| `web_vitals` | page, device, country | p75 of each vital with thresholds, from SDK tracing spans |

- **Templates.** Op `dashboards.templates` lists shipped templates; `dashboards.create_from_template {template, variables}` creates a normal dashboard. Shipped: Service overview (RED), Web performance (page load, vitals, slow fetches), Mobile performance (app start, screens, HTTP), Logs overview, Ket request traces (types, routes, p95, errors, keep reasons), AI latency and cost (product metrics and GenAI spans), Collector forwarding health. Template files live in `server/priv/dashboard_templates/*.json` and pass the insight schema checks in CI.
- Tiles reuse the External-query normalisation of 12 §7.2 for vendor results.
- R-45 adds live (streaming) boards, the `node_status` and `top_processes` tiles, KRM templates and Grafana JSON export and import (26 §16, §19).

As built (Milestone H, #410): one Op `obs.tile` (`analytics:read`, `POST /api/v1/environments/:env_id/obs/tile`, context `Ket.Obs.Tiles` on top of `Ket.Otel.Stats` and the federation) answers every tile kind with `{type, result, sources, partial, step_s}`, so a tile is a dashboard tile like any other (`Ket.Insights.ObsTiles` checks its config; `dashboards.view` lists `analytics:read` for it). Decisions the plan left open or changed:
- **Aggregates.** `trace_stats` and `log_volume` are exact over Ket's own tables (one bucketed `GROUP BY` per dialect, goldens for CH, DuckDB and Doris) and, for a federated source, counted from a sample of its search results (2,000 traces, 5,000 log lines); each group carries `source` and `sampled`, the dashboard says "Federated sources are sampled". The step aims at 120 buckets (at most 500). `trace_list` and `log_stream` are `obs.query` searches; `trace_search` gained `order: latest | slowest` (slowest has no cursor).
- **Query languages.** TraceQL (`trace_stats` with a metrics pipeline, `trace_list`) and PromQL (`metric`) run on Ket's own data through their compilers (#403, #405); a remote source is refused for them and `all` lists the remote sources as `skipped`. LogQL is not built (#404 owns the LogQL API); `log_volume` and `log_stream` take filters only.
- **Variables.** Template params live in the dashboard's `variables.params` (any dashboard can carry them; the page shows them as a params bar, Enter applies, "Save as default" stores them) and fill `${name}` in any string of a tile config before it is checked; an empty value drops the filter.
- **Templates.** `dashboards.create_from_template` takes `params` (not `variables`) and an optional `name`; the seven JSON files are compiled in and checked by the dashboard tile checks in a test, and each TraceQL and PromQL in them parses.
- **Web vitals** read spans named `web_vital.<lcp|inp|cls|fcp|ttfb>` with a numeric `web_vital.value` attribute and `url.path`, `device.type`, `geo.country.iso_code`, with the web-vitals.dev thresholds; they are local only.
- **Not built here (seams):** live log streams on live boards (R-45), vitals emitted by `@ket/js` (#407), the forwarding metrics the Collector forwarding template reads (`ket.forward.items`, `ket.forward.lag`, `ket.forward.dropped`, #402), product metrics for the AI template (#404-#406), breakdown by an arbitrary attribute (it would surface PII values), and External-query normalisation of vendor tile results (vendor results arrive through the federation's normal shapes).

# Part B — Ket-to-Ket connectors

## 8. Model

Two roles: the **remote** instance shares data and Ops; the **local** instance connects to it as an integration of kind `ket` (`int_`, capability `ket_peer`). An instance can be both, with any number of peers.

### 8.1 Shares (remote side)

App-DB table `ket_shares` (`ksh_`):

| Column | Meaning |
|---|---|
| `org_id`, `name`, `description` | owner and label |
| `projects`, `envs` | lists of ids, or `*` (all current and future) |
| `data_kinds` | subset of `events`, `users`, `sessions`, `traces`, `logs`, `metrics`, `request_traces`, `ai_requests`, `crashes`, `feedback`, `insights`, `flags`, `cohorts`, `computed` |
| `row_filters` | per data kind, a KEX expression over the row (for example `event.name in ["signup", "purchase"] && props.region == "eu"`) |
| `mode` | `read` or `read_write` |
| `ops` | glob patterns of Op names the peer may call (default: the read Ops of the chosen data kinds); in `read` mode only Ops whose metadata says `effect: read` pass |
| `allow_destructive` | Ops marked for confirmation (07 §4) callable without one; default false |
| `push` | what the peer may push: `events` (target env), `traces`, `logs`, `metrics`, `alerts`; each with a KEX filter |
| `pii` | `masked` (default: results as for a member without `pii:read`) or `raw` |
| `sql` | read-only SQL/KetQL allowed (default true when `events` or `traces` are shared) |
| `limits` | requests/min (600), concurrent queries (4), export rows/min (1 000 000), push events/s (5000) |
| `expires_at`, `ip_allow` | optional expiry; CIDR list |
| `peer_instance_id` | pinned after the first handshake (§8.4) |
| `revoked_at`, `last_used_at`, audit fields | |

Revocation and edits apply on every node within a second (the key cache broadcast, 01 §4.3). Every call through a share is an audit entry with actor `{:share, ksh_id, peer_instance_id}` and the share's request counters show in `shares.usage`.

### 8.2 Share keys

A share has one active key of the new kind `ket_shr_` (01 §4.3), stored like other keys, whose authority is exactly the share. Surfaces: `rest` (peering endpoints and Ops), `sdk` (pushed events), `obs` (query APIs) per the share's kinds. Rotation (`shares.rotate_key`, grace ≤ 30 d) follows `keys.rotate`. The admin copies the key once and pastes it into the local instance's `ket` integration.

### 8.3 Pairing by code

The second way needs no copied secret:

1. **Request.** On the local instance, an admin starts `ket_peers.pair {remote_url, requested: {projects, envs, data_kinds, mode, ops, push, duration}}`. Local generates an X25519 key pair and calls the remote's public Op `peering.request_create` (`POST /api/v1/peering/requests`) with its instance id, name, public URL, the request and the public key.
2. **Code.** The remote answers with a request id (`kpr_`), a pairing code (`KET-XXXX-XXXX`, Crockford base32, 40 bits) and a poll secret. Local shows the code.
3. **Approve.** A remote admin with `shares:admin` opens the Peering inbox (or enters the code), compares the code with the one the local admin reads out, can narrow the request (never widen it) and approves. The remote creates the share and its key and seals the key to the local public key (X25519 ECDH, HKDF-SHA256, AES-256-GCM).
4. **Finish.** Local polls `peering.request_status` (`GET /api/v1/peering/requests/:id` with the poll secret) every 5 s, opens the sealed key, stores it in the vault and runs the handshake. Rejections and expiry (24 h) end the request.

- **Opening the door.** The remote accepts requests only when its instance setting `peering.requests` allows it: `off` (default), `window` (opened from the dashboard for 30 minutes) or `on`.
- **Abuse limits.** 10 requests per hour per IP, ≤ 50 pending; requests are invisible to members without `shares:admin`.

### 8.4 Handshake and compatibility

- **Hello.** `peering.hello` (`GET /api/v1/peering/hello`, share key) returns:
  - `instance_id`, `name`, `ket_version`;
  - `peering_protocol` (`1`), `api_version` (the script and REST API date, `2026-11` today);
  - `analytics_backend` and its dialect capabilities;
  - the share summary (kinds, mode, expiry) and the remote's limits.
- **Pinning.** The local instance pins `instance_id` on first contact; a different id later is refused (`peer_identity_changed`) until an admin re-confirms. The remote pins the peer's instance id on the share the same way.
- **Re-handshake.** Every hour, after a `426 peer_upgrade_required`, and after any `409 peer_schema_changed`.
- **Protocol.** Peers speak the same `peering_protocol` major. A remote supports the current and the previous major; an older local gets `426` with the minimum version.
- **Op schema negotiation.** `peering.ops` returns the Ops the share allows with input and output JSON Schemas, each with a `schema_hash` and the Ket version it appeared in. The local instance caches them per peer (`ket_peer_schemas`, app DB). A call sends `ket-op-schema: <hash>`.
  - When hashes differ, the remote validates the input against its own schema. A compatible input (extra optional fields removed by the local client, known fields valid) runs; otherwise `400 invalid_input` with `details.reason = "peer_schema_mismatch"` and the field paths.
  - Outputs are passed through as returned; the local typed client (§10) is generated from the cached remote schemas, so types match the remote's version, not the local one.
- **Row format.** Exported rows (§9.2) are JSON objects per data kind with `schema_version`; unknown columns are dropped and missing ones defaulted on import; a remote whose `schema_version` for a kind is newer than the local's major refuses that kind in the handshake (`kinds_unsupported`), and the rest keep working.

**As built (Milestone H, #411).** Context `Ket.Peering` (facade, `Shares`, `Requests`, `Peers`, `Scope`, `Seal`, `Rows`, `Filters`, `Client`, `Instance`, `Kind`), Ops in `Ket.Ops.Peering.*`, the gate `Ket.Ops.PeerGate`; migration `20270201120001_create_ket_shares`.

- **Names.** The share Ops are `ket_shares.list/get/create/update/revoke/rotate_key/usage` at `/api/v1/orgs/:org_id/ket_shares`, because `shares.*` and `/shares` are the public dashboard links (08 §2.14). The settings Ops sit at `/api/v1/orgs/:org_id/admin/peering` like the other instance Ops. The permission resource is `shares`, org-only (owner and admin roles).
- **Actor.** Kind `:peer` (`:share` is the public link): `id` is the `ksh_`, `on_behalf_of` the peer's instance id, `share` the scope, carried in the key cache row, so an edit re-broadcasts the row. The key has no scopes of its own: the gate gives the actor the permissions of the one call it allowed. Audit rows have `actor_kind` `peer`, reads included.
- **What is never shared:** org-level and `*:admin` permissions, keys, secrets, compliance, DSR, backups, credentials (`sensitive`, `secret_output`), approvals, `ops.call`. AI-spending read Ops (`insights.ask`, `insights.summarize`, `sql.assist`) need their own pattern. Raw SQL Ops need `sql` and every kind that has rows.
- **Row filters** are checked and stored, and an Op that reads a filtered kind (also a derived one: insights, cohorts, computed over events, users, sessions) is refused with `row_filter`: Ops cannot apply them. `peering.query`, `peering.obs_query` and `peering.export` (#412) apply them. The `obs` surface is on the key, but `Ket.Obs.Access` takes no `shr` key: a Tempo, Loki or Prometheus client cannot name its instance (`ket-peer-instance`) and those APIs apply no row filters; `peering.obs_query` serves the peer (§9).
- **Pairing.** A pending request belongs to the instance; every org's `shares:admin` sees it, and it belongs to the org that decides. The code is derived from the request id, the public key, the requester's instance id and a nonce, and the local side recomputes it. The seal is bound to the request id and the instance id. The poll secret travels in the header `ket-poll-secret`. An approval masks PII and leaves `allow_destructive` off. An approval nobody claims in the TTL revokes its share. The integration is created in the environment that asked.
- **Handshake.** The remote pins the first instance that says hello (`ket_shares.update {reset_peer}` pins again), and every other endpoint needs that hello first. The local side repeats it from the integration health check. `peering.hello` also returns the environments, the row schema versions and `ops_hash`, so unchanged Op schemas are not read again. The schema hash leaves out texts. Ket does not record in which version an Op appeared: the cache keeps the peer's version per schema.
- **Derived Ops.** Each shareable read Op declares its data kinds in the gate or is listed as reading no rows (a test over the registry fails otherwise). Ops of other features that compute over a kind (experiments, policies, surveys, messaging, script logs, alert previews) need the kind and a pattern; an ad-hoc product metric needs every kind. An Op without a declaration is refused while the share has row filters.
- **Changes to the text above.** The pairing code has 60 bits (`KET-XXXX-XXXX-XXXX`): with 40 a man in the middle, who picks the id and the nonce, finds a matching code in minutes. An admin confirms a changed identity with the id they saw (`ket_peers.handshake {confirm_instance_id}`). Refused calls of a share are audited too. `http` is taken only for hosts on the private network or with `KET_PEERING_ALLOW_HTTP`.
- **Limits.** `requests_per_min` (≥ 60) is a token bucket per share over all its keys; `concurrent_queries` counts per node.
- **Settings.** `KET_PEERING_REQUESTS` (`on`/`off`, also the instance setting `peering_requests`), `KET_INSTANCE_NAME`, and `KET_PEERING_WINDOW_S`, `_REQUEST_TTL_S`, `_REQUESTS_PER_HOUR`, `_MAX_PENDING`, `_POLL_S`, `_HANDSHAKE_S`, `_TIMEOUT_MS`, `_MAX_ANSWER_MB`, `_MAX_HELLO_KB`, `_ALLOW_HTTP`, `_POLLS_PER_MIN`, `_KEEP_DAYS`, `_MAX_GRACE_DAYS` (01 §10.4). The open window's end is the `instance_settings` row `peering_window_until`.

## 9. Abilities

### 9.1 Live federated query

- **Insights and SQL.** `peering.query` runs an InsightSpec or a read-only KetQL query in a shared env. On the remote it runs as a per-share analytics user: ClickHouse and Doris with row policies built from the share's row filters (the editor-user mechanism of 02 §10.7 and #197); DuckDB through per-share filtered views on the single in-process connection. Row filters are enforced by the backend, never by the translator alone.
- **Observability.** A peer is a federation source (§4.4) for the signals it shares: `trace_get`, `trace_search`, `log_search`, `metric_range` run on the remote through `peering.obs_query`.
- **Local use.** Insights and dashboard tiles get the source "peer: `<name>` / `<project>` / `<env>`"; `/traces` and `/logs` list peers in the Sources picker; scripts use `.sql()` and the typed client (§10).

### 9.2 Sync and import

- **Mapping.** Per `ket` install: remote env → local env, the data kinds to sync, continuous or not, and backfill ranges.
- **Continuous.** A sync run every `interval` (default 60 s) calls `peering.export {kind, env, cursor, limit}`. The remote returns rows after the cursor `(ts, uuid)` minus an overlap of 10 min, with the share's row filters and masking applied.
- **Writing.** Rows enter the local import pipeline (12 §9.3):
  - events with `events.source = import:ket` and `$import_integration`;
  - OTel rows with `source = peer:<name>`;
  - users as profile updates.
  - Uuids are kept, so overlaps and repeated backfills dedupe (02 §6.7).
  - Local user ids are recomputed from distinct ids (01 §4.2), so the same person in the remote env and the local env stay separate unless the local env is the target of both.
- **Reconcile.** A daily reconcile compares hourly counts of the last 7 days and re-pulls hours that differ (late, clock-skewed events).
- **Backfill.** `integrations.backfill` with a range; newest day first, resumable, with run stats.
- **DSR follows the data.** The remote keeps a tombstone log of erased subjects (hashed distinct ids per env). `peering.dsr_log` is read by every sync run, and the local instance erases those subjects from synced rows (06 §5.6.2). With the install option `dsr_forward` (default off), a local erasure of a subject that came from the peer is sent to the remote as a `manual` DSR (14 §14) for its admins to handle.

### 9.3 Calling remote Ops

`ket_peers.op {integration, op, input}` → `peering.call` (`POST /api/v1/peering/ops/:op`) runs the Op on the remote through its registry with the share actor: the share's `ops` patterns, `mode`, `allow_destructive`, project and env scope, masking and limits apply. The result returns as the Op's output. Long-running Ops return their job handle; `ket_peers.op` with `wait: true` polls it up to the caller's deadline.

### 9.4 Push (edge → central)

A `ket` install with `push` sends local data to the remote, through the forward rules of §5.2 (destination = the peer), so filters, sampling, PII and batching are the same:

- **Events**: KPK batches to the remote's `/i/v1/batch` with the share key; the remote edge accepts a `ket_shr_` key for the env named in the share's `push.events` and checks the push filter; events keep their uuids and get `$peer` (the local instance name).
- **Traces, logs and metrics**: OTLP to the remote's `/otlp/v1/*` with the share key.
- **Alerts**: incidents (12 §4.2) as firing and resolved messages to `peering.alerts_push`; the remote treats the peer as an `alert_source` (12 §4.7), incident key `peer:<name>:<incident id>`.
- **Durability**: the WAL consumer of §5.2, so an edge instance that loses its uplink catches up within `max_lag`.

**As built (Milestone H, #412).** `Ket.Peering.{Scopes, FilterSQL, Export, Sync, Erasures, Remote, Push, Federated}` and `Ket.Analytics.Scope` with one module per backend; Ops `peering.query/obs_query/export/dsr_log/dsr_forward/alerts_push/call` (share key, REST only) and `ket_peers.op/sql/query`; table `dsr_tombstones` (migration `20270201220001`).

- **Scopes (§9.1).** Per share and environment the backend gets two login users, `ket_shr_<hex>` for raw SQL over the editor's views and `ket_shri_<hex>` for SQL Ket compiled over the tables (ClickHouse also the definer `ket_shrd_<hex>`), with row policies `env_id = … AND <filter>`; DuckDB gets two schemas of filtered views. `<hex>` hashes the share, the tables, the filters and the template, so a change makes new objects and a running query keeps the old ones; an hourly sweep drops what no share uses. A filtered kind gives only its row table: rollups cannot be filtered after the fact, and filtered merged tables (`users`, `sessions`, crashes, AI requests, feedback) are left out except in `peering.export` of users, which filters after the merge. Filters without a SQL form (cohorts, CIDR, semver, `exists`/`all`) are refused when the share is saved.
- **Masking.** With `pii: masked` raw SQL is refused (its results cannot be masked) and an insight that names a tagged property (under any name of its promoted column, also paths over tagged page paths or screens) is refused; exports and telemetry are masked. In events the promoted columns of a tagged key are empty too, for `$current_url` and `$referrer` also what ingest read from them (host, path, UTM, click ids, referring domain). `peering.query` results are not cached.
- **Federation.** A source per shared environment, named `<integration>` or `<integration>/<project>/<env>`; of several environments the ones with the local environment's slug answer `sources: "all"`. A peer answers from its own tables only, so queries do not travel on.
- **Sync (§9.2).** Runs through the import runs of the integration (`Ket.Integrations.start_due_pulls/0`), so `interval_s` is at least 60. The local side sets the range (`from` = last position − overlap), the remote pages by `(ts, key)`. A uuid the environment has, from any source, is not written again: the per-user aggregates would count it twice. Users travel as merged rows and are written as one `$set` per user, properties and day; anonymous users are not exported. The first run reconciles, so a new mapping starts with the last 7 days; an hour that differs is pulled once per remote count, because a row the local rules refuse would come back every day. The hours a run pulled are compared by the next reconcile, not by its own: their rows may still be in the WAL and would be written twice. Rows with `import:ket` or `peer:*` are not exported (two instances that copy each other would not end). Row versions of events and users are `1.1` (`groups` by type name, `properties` of users).
- **Erasures.** Tombstones are `sha256(salt:id)` with a salt per environment. A person with nothing else here gets a local `erase` request (`reference: peer:<int_>`); on DuckDB and Doris, where requests do not run, the tables that name the user are cleared. The rows the integration wrote go last: they alone tell who a hash names, so a failed run keeps its position and starts over. `dsr_forward` needs the type `manual` (#274) on the remote; without it the remote answers `unsupported_feature` and the run says so. It needs no write mode: a request changes no data.
- **Calls (§9.3).** `peering.call` runs the Op through the registry with the share actor, so the audit log has one entry, that Op's. `ket_peers.op` also needs the Op's own permission locally, `integrations:write` for anything but a read, `pii:read` when the share is raw, and a model's confirmation when the remote Op writes.
- **Push (§9.4).** A `ket` install is a destination of the forward rules (signals `events` and `alerts` besides the three of OTLP) for the kinds its share's `push` takes. Events go as JSON batches, not KPK. A peer's events carry `$peer` and `$peer_via` (the environments they were in), telemetry `x-ket-forwarded`; both end loops. The receiving side applies the push filter, `push_events_per_s` and the pinned instance id. A pushed incident notifies through the default routes of the environment and is not forwarded again.
- **Not built.** `request_traces.share_id` (§11): the audit log has every call of a share. The dashboard's Sources picker entries and the insight source "peer" are #414; scripts are §10.

## 10. Scripts

- **Peers.** `utils.ket.connect(name)` returns a client for the `ket` install `name` (resolved like integrations, 12 §2.2). It has the shape of the local script API for the namespaces the share allows (`events`, `users`, `insights`, `flags`, `computed`, `cohorts`, `crash`, `feedback`, `ai`), each method calling the matching remote Op through §9.3. A method the share does not allow throws `forbidden_capability` with `details.peer_scope`.
- **Raw Ops.** `client.op(name, input)` calls any Op the share allows, typed from the cached remote schemas.
- **SQL.** `client.sql(query, params?, opts?)` runs read-only KetQL (or the remote's raw dialect with `dialect`) through §9.1.
- **Federated queries.** `utils.obs.query(…)`, `utils.obs.promql(…)`, `utils.obs.logql(…)` and `utils.obs.traceql(…)` run `obs.query` and the §5.3 Ops in the script's env.
- **Capabilities.** `ketPeers: { [name]: "read" | "write" }` (write allows non-read Ops and pushes) and `obs: "read"`; `capabilities("all")` includes both (R-26).
- **Where.** Allowed in every hook class, bounded by the hook deadline like `utils.app.db`. In sync request-path hooks the peer call counts against the hook's time budget, and a timeout throws `deadline_exceeded`.
- **Generated types.** `ket types` adds `ketPeers` to `Register` (03 §7): per peer, its allowed Op names with input and output types from the cached schemas. Untyped projects get the open client, checked at runtime.

Types: `Ket.KetPeerClient`, `Ket.PeerMap`, `Ket.ObsUtils` and the two capabilities in `packages/script-types/index.d.ts` and the 03 §7 block. A script:

```ts
capabilities({ ketPeers: { partner: "read" }, obs: "read" });
schedules.cron("compare", "0 6 * * *").run = async () => {
  const partner = utils.ket.connect("partner");
  const { rows } = await partner.sql<{ n: number }>("SELECT count() AS n FROM events WHERE event = {e:String}", { e: "purchase" });
  const { flags } = await partner.op("flags.list", { limit: 10 });
  const slow = await utils.obs.query({ shape: "trace_search", query: { min_duration_ms: 2000 } });
  console.log("partner", { purchases: rows[0]?.n ?? 0, flags, slow: slow.result, partial: slow.partial });
};
```

**As built (Milestone H, #413).** `Ket.Peering.Script` (bridge ops `ket_peers.info/op/sql`), `utils.ket` and `utils.obs` in the shim, `Ket.Ops.ScriptTypes.TsSchema`; no table, no new Op, no new limit.

- **Client.** "Same shape as local" covers the callable part of each local namespace: `events.trigger`, `users.get`, `insights.run`, `flags.get`, `flags.override`, `computed.get/set/delete`. The local `cohorts`, `crash` and `feedback` have hooks only and `ai` runs models here, so those Ops are called with `.op`. A peer's user is a snapshot without `kv` and the other handles. `connect(name, {env})` sets the environment of every call; without it the only shared one, else the one with the local environment's slug. `env_id` and `project_id` of an input are filled in here, `org_id` by the remote (`peering.call`), and `{appId}` becomes the id that user has in the remote environment (02 §8.1).
- **SQL.** `params` are named (`{name:Type}`), as `sql.query` takes them, not positional. `dialect: "raw"` is the remote's `analytics_backend`. Rows come as objects, the `SqlResult` of `utils.app.db`.
- **Permissions.** The `ketPeers` entry is the whole local authority of a script, as `connectors` is: an admin approved it at deploy, so the per-Op permissions `ket_peers.op` asks of members are not asked again. `read` runs Ops of risk `read` only. A scratch run acts as its member, with that member's permissions. `forbidden_capability` carries `peer_scope` (`peer`, `op`, `data_kinds`, `mode`, `sql`, `pii`, `expires_at` of the last handshake) both when the cached list lacks the Op and when the peer refuses.
- **Limits.** A call and an SQL query count as connector queries of the invocation (03 §5.4). The wait is the least of the hook's remaining time, `timeoutMs` and `KET_PEERING_CALL_TIMEOUT_MS`. `utils.obs.query` cuts its per-source timeout to the remaining time, so a slow source makes the answer partial.
- **No writes** in `scripts.test` (a would-do effect; `mocks.ops["ket_peers.op:<peer>:<op>"]` answers), in hooks with cached results and in read-only scratch runs.
- **`obs`** covers the bridge ops of `metrics` too, because `obs.promql` was a bridge op of `metrics` first (26 §15.2). `utils.obs.sources()` lists the sources; `traceql` with `stepMs` is a metrics query. Without `pii`, personal data is masked as in `obs.query`.
- **Types.** `ket types` prints the cached schemas of every visible `ket` install; inputs keep what they require, outputs are optional and nullable (an output schema promises nothing), more than 6 levels are `JsonValue`. Op names stay open: one the file does not have takes any input and answers `any`.

# Part C — Common

## 11. Data model

**Analytics (ClickHouse, DuckDB and Doris; parity per 11 §4, ch-row-policy headers on every changed table):**

| Change | Notes |
|---|---|
| `otel_spans.source`, `otel_logs.source`, `otel_metrics.source` (`LowCardinality(String)`, default `otlp`), `integration_id` (UUID, zero default) | §4.2; `otel_traces.source` in the rollup; added to the sort key of none (filters use skip indexes: CH `set(100)` index on `source`, Doris bitmap, DuckDB none) |
| `otel_metrics` rows with `service_name = 'ket.product'` | product metrics with `store` (§5.4) |
| `request_traces.client_traced`, `client_sampled` (Bool), `share_id` (UUID, zero default) | §6.5; `share_id` set for requests made with a `ket_shr_` key (§8.1; not built, see §9) |
| `events.source` value `import:ket`; property `$peer` on pushed events | §9.2, §9.4 (no new column) |

**App DB (Postgres, SQLite, Turso; adapter-neutral per 01 §5.3):**

| Table | Id | Notes |
|---|---|---|
| `forward_rules` | `fwr_` | §5.2 |
| `product_metrics` | `pdm_` | §5.4 |
| `ket_shares` | `ksh_` | §8.1 |
| `peering_requests` | `kpr_` | §8.3: code hash, poll secret hash, requester instance id, URL, public key, requested and approved scope, status, expiry |
| `ket_peer_schemas` | (composite key `integration_id`, `op`) | §8.4: cached remote Op schemas and hashes |
| `api_keys` kind `shr` with `share_id` | | §8.2 |
| settings | | env `otel.store`, `federation`, `obs_api`, `tracing`; instance `peering.requests` (JSON settings columns that exist) |

**WAL.** The edge WAL gains consumers (forwarders, peer pushes) with persisted cursors and the `max_lag` retention rule (§5.2); record kinds are unchanged except the OTel import record kind for pulls (§4.2).

## 12. Ops

All are in the Op registry (REST, MCP, the agent's tools, scripts where noted), R-3.

| Op | Permission | Route | What |
|---|---|---|---|
| `integrations.kinds` (extended) | `integrations:read` | existing | adds `matrix` per kind (§3.3) |
| `obs.push_guide` | `integrations:read` (`keys:write` with `mint_key`) | `POST /api/v1/environments/:env_id/obs/push_guide` | §4.1 |
| `obs.sources` | `analytics:read` | `GET /api/v1/environments/:env_id/obs/sources` | federation sources, matrix, health |
| `obs.query` | `analytics:read` | `POST /api/v1/environments/:env_id/obs/query` | §4.4 (scripts: `utils.obs.query`) |
| `obs.traceql`, `obs.logql`, `obs.promql`, `obs.es_search` | `analytics:read` | the §5.3 routes and `POST /api/v1/environments/:env_id/obs/{traceql,logql,promql,es_search}` | §5.3 |
| `obs_api.settings_get`, `obs_api.settings_update` | `analytics:read` / `analytics:write` | `…/obs/api_settings` | limits and per-API switches |
| `obs_api.connect_snippet` | `analytics:read` | `GET …/obs/connect_snippet?client=grafana\|prometheus\|jaeger_ui\|kibana_dev` | Grafana data source provisioning YAML (Tempo, Loki, Prometheus, Elasticsearch, Jaeger), Prometheus `remote_read` and scrape configs |
| `request_traces.export` | `analytics:read` (+ `integrations:read` with a destination) | `POST …/request_traces/:id/export` | §5.1 |
| `forward_rules.list/get/create/update/delete/reorder` | `integrations:read` / `integrations:write` | `/api/v1/environments/:env_id/forward_rules` | §5.2 |
| `forward_rules.preview`, `forward_rules.stats` | `integrations:read` | `POST …/forward_rules/preview`, `GET …/forward_rules/:id/stats` | §5.2 |
| `otel_settings.update` (extended) | `analytics:write` | existing | `store: all \| forward_only` |
| `product_metrics.list/get/create/update/delete`, `product_metrics.preview`, `product_metrics.sources` | `analytics:read` / `analytics:write` | `/api/v1/environments/:env_id/product_metrics` | §5.4 |
| `tracing_settings.get`, `tracing_settings.update` | `analytics:read` / `analytics:write` | `…/tracing_settings` | §6.1 |
| `dashboards.templates`, `dashboards.create_from_template` | `insights:read` / `insights:write` | `/api/v1/projects/:prj/dashboards/templates` | §7 |
| `obs.tile` | `analytics:read` | `POST /api/v1/environments/:env_id/obs/tile` | §7 (as built) |
| `shares.list/get/create/update/revoke/rotate_key/usage` | `shares:read` / `shares:admin` | `/api/v1/orgs/:org/shares` | §8.1–§8.2; `create` and `rotate_key` are `rest`-only (the key never reaches a model) |
| `peering_requests.list/get/approve/reject` | `shares:admin` | `/api/v1/orgs/:org/peering/requests` | §8.3 |
| `peering_settings.get/update` | `instance:admin` | `/api/v1/admin/peering` | `requests: off \| window \| on`, `open_window` |
| `peering.request_create`, `peering.request_status` | public (rate-limited) / poll secret | `POST /api/v1/peering/requests`, `GET /api/v1/peering/requests/:id` | §8.3 |
| `peering.hello`, `peering.ops`, `peering.call`, `peering.query`, `peering.obs_query`, `peering.export`, `peering.dsr_log`, `peering.dsr_forward`, `peering.alerts_push` | the share key | `/api/v1/peering/*` | §8.4, §9 |
| `ket_peers.pair`, `ket_peers.pair_status`, `ket_peers.handshake`, `ket_peers.ops`, `ket_peers.op`, `ket_peers.sql`, `ket_peers.query` | `integrations:write` (pair, handshake), `integrations:read` + the Op's own local permission for reads (`analytics:read` for `sql`/`query`) | `/api/v1/environments/:env_id/ket_peers/*` | §8.3–§9.3 (scripts: `utils.ket.connect`) |

Sync, backfill, runs and health of `ket` and vendor installs use the existing `integrations.*` Ops (12 §2.4).

## 13. Permissions

- New permission resource `shares` (`read`, `write`, `delete`, `admin`; 01 §4.5): shares expose data to another instance, so creating, widening, approving and rotating need `shares:admin` at org scope (owner and admin roles); `shares:read` lists them.
- Vendor installs and forward rules use `integrations` (12 §2.4); reads of observability data use `analytics:read`, settings `analytics:write`, unmasked values `pii:read`.
- The new key surface `obs` (01 §4.3) restricts a key to the query APIs; new keys default to all surfaces, and the migration adds `obs` to existing `sk` and `sat` rows that hold `analytics:read` (they could already read the same data through REST).
- A `ket_shr_` key's authority is its share only (§8.2); it never gains member permissions.

## 14. Privacy, PII and DSR

- **Pulled, backfilled and synced rows** pass the env's PII policy (06 §5.4.2) at import, like pushed ones, and are covered by DSR erase and export through the existing `user_id` registrations of the OTel tables and `events` (06 §5.6.2).
- **Federated results** are not stored (only cached in memory ≤ 600 s) and are masked for viewers without `pii:read`; DSR of data held by a vendor stays with that vendor, and the DSR page lists the federated sources of the env as "data not held by Ket" with links.
- **Forwarding** applies `env_policy` by default; `raw` is an audited admin choice (§5.2).
- **Query APIs** mask like every response (§5.3.1).
- **Shares** default to `pii: masked`; `raw` is shown with a warning and audited. Synced data honours the remote's erasures (§9.2).
- **SDK tracing** honours consent and opt-out (§6.1); URLs use the pageview query redaction; request and response bodies are never captured; headers only `traceparent` and `tracestate`.
- **Retention** of pulled and SDK-traced rows follows `otel.retention_days` (12 §6.2).

## 15. Limits (defaults; env or instance settings)

| Area | Limit |
|---|---|
| Pull | 1 request in flight per install, ≤ 60 000 items/min, overlap ≤ 1 h, interval 15 s..1 h |
| Federation | 10 s view deadline, ≤ 8 sources per query, cache 30 s (≤ 600 s), ≤ 10 000 items merged |
| Forwarding | ≤ 32 rules per destination, ≤ 20 destinations per env, `max_lag` 15 min or 512 MiB per node, batch ≤ 10 000 items or 8 MiB |
| Query APIs | §5.3.1 |
| Product metrics | ≤ 200 metrics per env, ≤ 50 000 series per metric, 20 000 series per env, interval ≥ 15 s |
| SDK tracing | browser ≤ 300 spans per page view, ≤ 50 resource spans; mobile ≤ 1000 spans per session minute; OTLP pk requests ≤ 1 MiB (12 §6.2) |
| Shares | §8.1 `limits`; pairing 10 requests/h per IP, ≤ 50 pending |
| Peer sync | interval ≥ 15 s, ≤ 1 000 000 rows/min per share (remote limit), overlap 10 min |

## 16. Dashboard (08, `apps/web/DESIGN.md`)

- **Integrations catalog.** The Observability group lists the fifteen vendor kinds and the extended `prometheus`, `loki`, `tempo` and `otlp` kinds with their logos; each kind page shows the capability matrix (§3.3) as a compact grid, the push guide with copy buttons, and the form from its schema.
- **Install detail.** New tabs:
  - Pull (signals, services, metric selectors, interval, KEX filter);
  - Federation (on or off per signal, test query);
  - Backfill (range picker, runs);
  - Forwarding (rules for this destination).
- **Forward rules editor.** A rule list with drag reordering and an editor per rule (KEX editor with variables autocomplete, sample slider, PII mode, attribute ops table, batch fields). The **Preview** panel shows before/after per item, the dropping step, and rate estimates; per-rule stats sparkline.
- **Observability settings (env).**
  - Store or forward only, federation cache.
  - Query API switches and limits.
  - "Connect Grafana / Prometheus / Jaeger UI" with generated snippets and a "Create read key" action.
  - Product metrics: a list and an editor with source picker, labels, preview of series and current values, and the guard estimate.
  - SDK tracing settings with per-platform toggles and the propagate-origins list.
- **Views.**
  - `/traces` and `/logs` get the Sources picker and source columns.
  - Trace detail gets source chips, merged spans and "Import this trace".
  - The request detail shows the customer parent span and an "Export" menu.
- **Dashboards.** New tile kinds in the tile picker with their source picker; "New from template" on the dashboards list.
- **Shares (org settings → Sharing).** Shares list with status, peer, kinds, mode, expiry and last use. A share editor: projects/envs, kinds, KEX row filters with test against sample rows, Ops picker grouped by resource, push, PII, limits, expiry, IP allowlist. Key reveal once, rotate, revoke, usage chart.
- **Peering inbox.** Pending requests with the pairing code shown large for comparison, requested scope as a diff against what will be granted, Approve and Reject; the instance setting "Accept pairing requests" with Off, Open for 30 minutes, Always.
- **Ket peers (local).** "Connect another Ket" with two paths: paste a share key, or request pairing (shows the code and waits). The peer detail shows:
  - Overview: version, protocol, shared kinds, expiry, health;
  - Ops: the remote schemas, with a try-it form;
  - Sync: mappings, runs, reconcile;
  - Push: forward rules;
  - Queries.
- **Constraints.** No page descriptions (owner rule). Vitest with the mocked API; Playwright screenshot reviews light and dark at 1280 and 1024.

**As built (Milestone H, #414).**
- **Installs.** The page of an observability install has the tabs Overview, Pull, Federation, Backfill and Forwarding, and only those its matrix has; the add form shows the matrix and the push guide. Two settings every observability kind now takes came with it: `pull_filter` (KEX over a forward rule's variables, applied in `Ket.Otel.Import` before the anti-join; the run counts `filtered`, lists a signal it kept nothing of in `filtered_out`, keeps a trace whole when one of its spans in the page matches, and fails with the cursor in place when the filter no longer compiles; `obs.import_trace` ignores it) and `federated_signals` (which signals live queries ask it for).
- **Forward rules.** One component on every Forwarding tab (Push on a Ket): drag or arrow-key reordering, an editor sheet, and the preview of the newest stored items beside the form with the dropped ones kept in the list and the step that dropped them.
- **Observability settings (env).** Tabs Query APIs (#403), Receiver (`otel_settings`, "Only forward" asks first) and SDK tracing (`tracing_settings`). Product metrics keep their own page (#406).
- **Shares** are at `/:org/settings/ket-shares` ("Ket shares": "Shares" already names dashboard links), requests at `…/ket-shares/requests`. New Op `ket_shares.preview` (`shares:admin`, `POST /api/v1/orgs/:org_id/ket_shares/preview`): the Ops a draft allows with the reason and fix for the others, the variables and errors of its row filters, and one filter tested on the newest rows.
- **Pairing code.** Shown whole on the connecting side; the sharing side shows it without its last group, which the approver types from what the other admin reads out. Studies of code comparison find that people confirm without looking, and that having to enter the code removes that error. `peering_requests.approve` takes it as `code`, so API and MCP approvals can be checked too.
- **Peers.** Tabs Overview, Ops, Copies, Push and Queries on the install page. New Op `ket_peers.pairings` (`integrations:read`, `GET /api/v1/environments/:env_id/ket_peers/pairings`) lists the pairings an environment started. A shared environment is an insight source, `peer:<int_id>/<env_id>` in `insights.query`, `insights.run` and `insights.sources` (not in `insights.web`), for the permission of the insight Op (`insights:read`), so public dashboard links show such tiles; a peer (`:peer` actor) neither lists nor queries them. An Op the peer calls a read counts as a write unless this version knows it as a read.
- **Not built here:** the §14 list of data Ket does not hold for a data subject request, and a live preview of `pull_filter`.

## 17. Test plan (fake vendors and an in-test Ket only)

- **Fake vendors.** `Ket.Test.FakeObs` (a Bandit server in the test suite) serves recorded responses and stateful fakes per kind for the endpoints of §3.4 (auth headers checked, paging cursors, rate-limit `429`s, `Retry-After`, partial pages). Fixtures are recorded from vendor docs examples and open-source servers run locally by the developer (Jaeger, Zipkin, Tempo, Loki, Prometheus, OpenObserve, SigNoz, Uptrace, HyperDX, Elasticsearch); SaaS fixtures are built from documented examples **[verify against a real account by the owner before release, optional]**.
- **Kinds.** Per kind and signal: `test/2`, pull pages with cursor advance and overlap dedupe, backfill window resizing and resume, federated `query/3` for each shape, export encoding (OTLP goldens; Zipkin v2 and Datadog payload goldens), `429` handling.
- **Import.** Dedupe tokens make a retried page idempotent on all three backends; `source` and `integration_id` columns with three-backend parity and ch-row-policy green; freshness → `degraded`.
- **Federation.** Merge of a trace split across local, a fake Tempo and a fake peer into one tree; one source timing out still returns the rest with `partial`; cache TTL; masking for viewers without `pii:read`.
- **Forwarding.** Property tests: trace-consistent sampling across two nodes; KEX filters over every variable; PII modes; attribute ops including metric re-aggregation; batching bounds. A fake collector outage within `max_lag` loses nothing (WAL consumer), past it drops are counted. `forward_only` stores nothing. Preview equals the real pipeline on the same items.
- **Query APIs.** Golden compile tests per language and dialect (ClickHouse, DuckDB, Doris) for every supported construct, and a `400` test for every unsupported one listed. Client conformance:
  - recorded Grafana data source requests (Tempo, Loki, Prometheus, Elasticsearch, Jaeger) replayed against Ket;
  - a `promtool`-compatible remote-read client test (snappy protobuf, both response types);
  - Jaeger UI's API calls.
  - Auth: tenancy header, Basic, surface `obs`, scope mismatch `403`, rate limits.
- **Product metrics.** Each source computes on fixtures; the cardinality guard folds into `__other__`; scrape output parses with the Prometheus text parser (exposition and OpenMetrics); OTLP push goldens; scrapes never hit the backend (query counter).
- **SDK tracing.**
  - Browser: Playwright against a test page (page load, fetch, XHR, SPA routes, vitals with the `web-vitals` test harness, `traceparent` only on allowed origins, consent off records nothing), `size-limit` for the chunk and the core.
  - Android: Robolectric and instrumented tests for app start, screens and the OkHttp interceptor.
  - iOS, Flutter and React Native: unit tests per package with a mock OTLP endpoint.
  - Server inits: one smoke test per language sending a span to a mock OTLP endpoint with the right resource attributes (each runs only when its opt-in toolchain is installed, owner rule).
- **Joining traces.** An SDK call with an active span produces a Ket request trace with the customer's trace id, `client_traced`, and a `customer_trace` link; events carry `$trace_id`.
- **Ket-to-Ket**, against a second Ket endpoint started inside the test suite (`Ket.Test.PeerInstance`: a second endpoint and env on the same test node with its own instance id and keys):
  - pairing by code (approve, narrow, reject, expire, sealed key opens only with the requester's key);
  - share key scope (project, env, kinds, row filters on all three backends, read vs read-write, `allow_destructive`), revoke within a second, expiry, IP allowlist;
  - handshake pinning and `peer_identity_changed`;
  - protocol `426`, schema mismatch `400` with field paths, row `schema_version` handling;
  - federated query with row policies;
  - sync continuous plus backfill plus reconcile with uuid dedupe;
  - DSR tombstones erasing synced rows;
  - remote Ops with audit entries;
  - push of events, traces and alerts through forward rules with an uplink outage.
- **Scripts.** `utils.ket.connect`, `.op`, `.sql` and `utils.obs` against the in-test peer and fake vendors; capability refusals; deadlines in sync hooks; plan-types and hooks-dts green after the types land.
- **Dashboard.** Vitest with the mocked API for the rules editor and preview, product metric editor, shares editor and pairing flow; screenshot reviews.

## 18. Docs (markdown, R-4)

- `docs/guides/integrations/observability/<kind>.md`: one page per kind with the matrix, the push guide (Collector and Alloy configs), credentials, limits and the **[verify]** notes resolved.
- `docs/guides/opentelemetry.md` (12 §13, extended): forwarding rules, forward-only mode, federation, backfill.
- `docs/guides/query-apis.md`: connecting Grafana (Tempo, Loki, Prometheus, Elasticsearch, Jaeger data sources), Jaeger UI and Prometheus `remote_read`; the supported subsets of TraceQL, LogQL, PromQL and the Elasticsearch DSL as tables; auth and limits.
- `docs/guides/product-metrics.md`: sources, labels, the cardinality guard, scraping and OTLP push.
- `docs/sdks/tracing.md` and a tracing section per SDK guide: the env switch, opt-outs, propagate origins and CORS, budgets; one page per server init package.
- `docs/guides/ket-to-ket.md`: shares, pairing, versions and compatibility, federated query, sync, remote Ops, push (edge → central), DSR, scripts.
- Dashboard templates listed with screenshots in `docs/guides/dashboards.md`.

## 19. Risks and open questions (defaults chosen)

Risks

- Vendor APIs change and SaaS tiers gate APIs (Honeycomb's Query Data API, Datadog span retention, Grail scopes). Mitigation: fixtures, `integrations.test`, the matrix as data, `degraded` status with the vendor's message.
- Query-language subsets surprise users. Mitigation: unsupported constructs are explicit `400`s naming the construct, and the docs list the subsets.
- WAL consumers can hold disk. Mitigation: `max_lag` per destination, drops counted, the install marked `degraded`.
- Shares expose data across instances. Mitigation: org-level `shares:admin`, masked by default, backend-enforced row policies, pinning, audit, instant revoke.

Open questions (owner), with the defaults this plan implements

1. Push "capability" for vendors is a guide (Collector/Alloy fan-out) for every kind, not a vendor-side forward; vendors that cannot forward (Datadog Agent) are dual-shipped through a Collector.
2. Honeycomb gets aggregates only for pull, federation and backfill (its API has no raw export).
3. New kinds `otel_clickhouse` (any Collector ClickHouse exporter schema; serves HyperDX/ClickStack) and `grafana_cloud` (one install for a stack's Tempo, Loki and Mimir) were added.
4. The query APIs live under `/obs/v1/<api>`; the env comes from the key, `X-Scope-OrgID` or the Basic user name; a new key surface `obs` is added to existing `sk` and `sat` rows with `analytics:read`.
5. Product events are exposed as a Loki stream and an Elasticsearch index (`ket-events`), masked like the REST API.
6. Forwarding is durable through WAL consumers with `max_lag` 15 min / 512 MiB per node, then lossy with counters; `forward_only` mode exists per env.
7. Forward rules default: PII `env_policy`, sample 100 %, errors kept; a destination without rules gets nothing.
8. SDK tracing is off per env until an admin turns it on (no change on upgrade); the dashboard suggests 10 % sampling for production envs; `propagate_origins` defaults to the page's own origin plus Ket.
9. The browser tracer is Ket's own (≤ 6 KB gz lazy chunk), not OpenTelemetry JS; apps already on OTel JS use `@ket/js/otel`.
10. iOS, Flutter and React Native tracing ship as standalone packages before their full SDKs (Later rows #43, #137, #45 absorb them).
11. Batched ingest flushes carry no `traceparent`; events carry `$trace_id` and `$span_id` instead.
12. Tail decision gains `trace.client_traced` and `trace.client_sampled`, unused by the default expression.
13. Pairing requests are off by default (`peering.requests: off`); an admin opens a 30-minute window or turns them on.
14. Shares are org-level objects managed with the new `shares` resource; `allow_destructive` and `pii: raw` default off.
15. DSR follows synced data from remote to local by tombstones; forwarding local erasures to the remote is opt-in (`dsr_forward`).
16. `utils.obs` (federated and query-language access from scripts) was added next to `utils.ket.connect`.
17. All rows #397–#416 join the v1 release gate (#128 depends on them), as the other H tracks do.
