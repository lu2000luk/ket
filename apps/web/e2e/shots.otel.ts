// Screenshot fixtures of the OpenTelemetry views (12 §6.4, #237): traces list, a trace's waterfall and span drawer,
// logs, the user page's Traces tab and an `otel_metric` insight. Deterministic, realistic data keyed by Op name,
// spread into SHOTS by shots.manifest.ts.
import { peopleOps } from "./people.fixtures";
import type { Fixture, Shot } from "./shots.manifest";
import { workerDetail } from "./shots.requests";

const NOW = Math.floor(Date.now() / 60_000) * 60_000;
const ago = (ms: number) => new Date(NOW - ms).toISOString();
const MS = 1_000_000;
const TRACE = "4bf92f3577b34da6a3ce929d0e0e4736";
const USER = "usr_01jada";

const ROOTS: [string, string, number, number, number][] = [
  ["POST /api/checkout", "storefront", 1840, 23, 1],
  ["GET /api/products", "storefront", 86, 6, 0],
  ["GET /api/cart", "storefront", 142, 9, 0],
  ["POST /api/payments/intent", "payments", 612, 14, 0],
  ["GET /api/search", "search", 238, 11, 0],
  ["process order.created", "orders-worker", 3120, 31, 2],
  ["GET /health", "storefront", 2.4, 1, 0],
  ["POST /api/login", "auth", 410, 8, 0],
  ["GET /api/recommendations", "recs", 920, 17, 0],
  ["POST /api/cart/items", "storefront", 188, 10, 0],
  ["GET /api/orders/:id", "orders", 64, 5, 0],
  ["sync inventory", "inventory-cron", 12_400, 140, 0],
];

const traces = ROOTS.map(([root_name, root_service, duration_ms, span_count, error_count], i) => ({
  // a 32-hex id per trace, the first one the trace of the detail shots
  trace_id:
    i === 0
      ? TRACE
      : `${(0x5a3c91d2 + i * 0x1f3b7).toString(16)}e1c04b7d9a2f63${String(i).padStart(10, "0")}`,
  start: ago(i * 47_000 + 12_000),
  duration_ms,
  root_service,
  root_name,
  span_count,
  error_count,
  user_id: i % 3 === 0 ? USER : null,
}));

const HISTOGRAM = [
  [1, 2, 4],
  [2, 4, 18],
  [32, 64, 96],
  [64, 128, 212],
  [128, 256, 340],
  [256, 512, 188],
  [512, 1024, 74],
  [1024, 2048, 31],
  [2048, 4096, 9],
  [8192, 16384, 2],
].map(([min_ms, max_ms, count]) => ({ min_ms, max_ms, count }));

type SpanSeed = [
  id: string,
  parent: string | null,
  name: string,
  service: string,
  kind: string,
  startMs: number,
  durMs: number,
  status?: string,
];
const SEEDS: SpanSeed[] = [
  ["a1", null, "POST /api/checkout", "storefront", "server", 0, 1840],
  ["a2", "a1", "auth.verify_session", "storefront", "internal", 4, 22],
  ["a3", "a2", "GET session:{id}", "redis", "client", 6, 3.1],
  ["a4", "a1", "GET /api/cart", "storefront", "client", 30, 118],
  ["a5", "a4", "GET /api/cart", "cart", "server", 34, 108],
  ["a6", "a5", "SELECT cart_items", "postgres", "client", 40, 61],
  ["a7", "a1", "POST /api/payments/intent", "storefront", "client", 160, 1240, "error"],
  ["a8", "a7", "POST /api/payments/intent", "payments", "server", 166, 1228, "error"],
  ["a9", "a8", "POST https://api.stripe.com/v1/payment_intents", "payments", "client", 180, 640],
  [
    "a10",
    "a8",
    "retry POST https://api.stripe.com/v1/payment_intents",
    "payments",
    "client",
    840,
    520,
    "error",
  ],
  ["a11", "a8", "INSERT payment_attempts", "postgres", "client", 1370, 18],
  ["a12", "a1", "chat.completions gpt-5-mini", "storefront", "client", 1410, 360],
  ["a13", "a1", "INSERT orders", "postgres", "client", 1780, 34],
  ["a14", "a1", "publish order.created", "storefront", "producer", 1818, 9],
];

// a 16-hex span id from the seed's number (a1 -> 00b7ad6b71000001)
const sid = (seed: string) => `00b7ad6b71${seed.slice(1).padStart(6, "0")}`;
const spans = SEEDS.map(([span_id, parent, name, service, kind, start, dur, status]) => ({
  span_id: sid(span_id),
  parent_span_id: parent ? sid(parent) : null,
  name,
  kind,
  status: status ?? (kind === "server" ? "ok" : "unset"),
  status_message: status === "error" ? "card_declined: insufficient_funds" : null,
  service,
  scope:
    service === "postgres"
      ? "@opentelemetry/instrumentation-pg"
      : "@opentelemetry/instrumentation-http",
  ts: new Date(NOW - 12_000 + start).toISOString(),
  offset_ns: Math.round(start * MS),
  duration_ns: Math.round(dur * MS),
  attributes:
    service === "postgres"
      ? {
          "db.system": "postgresql",
          "db.statement": `${name} WHERE cart_id = $1`,
          "db.name": "shop",
        }
      : name.startsWith("POST https")
        ? {
            "http.request.method": "POST",
            "url.full": name.slice(5),
            "http.response.status_code": status ? 402 : 200,
          }
        : { "http.route": name.split(" ")[1] ?? name, "app.cart_items": 3, "app.currency": "EUR" },
  resource: {
    "service.name": service,
    "service.version": "2.14.1",
    "deployment.environment": "production",
    "host.name": `${service}-7c9f4d-x2k8p`,
    "telemetry.sdk.language": "nodejs",
  },
  events:
    status === "error"
      ? [
          {
            name: "exception",
            offset_ns: Math.round((start + dur - 2) * MS),
            attributes: {
              "exception.type": "StripeCardError",
              "exception.message": "Your card has insufficient funds.",
            },
          },
        ]
      : [],
  links: [],
  user_id: USER,
  distinct_id: "user-42",
  session_id: "ses_7b1e0c",
}));

const trace = {
  trace_id: TRACE,
  start: ago(12_000),
  duration_ms: 1840,
  span_count: spans.length,
  error_count: 3,
  services: ["storefront", "redis", "cart", "postgres", "payments"],
  spans,
  truncated: false,
  ai_requests: [
    {
      id: "req_01jbx4q7m2",
      ts: ago(10_590),
      span_id: spans[11].span_id,
      model: "gpt-5-mini",
      status: "success",
      latency_ms: 352,
    },
  ],
  crashes: [
    {
      id: "crs_01jbx4q8a1",
      ts: ago(10_700),
      level: "error",
      exception_type: "StripeCardError",
      message: "Your card has insufficient funds.",
      issue_id: "iss_2",
    },
  ],
};

export const cloudflareTraceOps: Record<string, Fixture> = {
  "otel_traces.get": {
    ...trace,
    spans: spans.map((s) =>
      s.service === "storefront"
        ? {
            ...s,
            scope: "",
            resource: {
              "service.name": s.service,
              "cloud.provider": "cloudflare",
              "cloud.platform": "cloudflare.workers",
              "ket.cf.destination": "cfd_01jbx4q7m2",
            },
          }
        : s,
    ),
  },
  "request_traces.get": workerDetail,
};

const LOGS: [number, string, string, string, Record<string, unknown>, boolean][] = [
  [
    17,
    "payments",
    "payment intent failed: card_declined (insufficient_funds)",
    "payment.failed",
    { "payment.provider": "stripe", "http.status_code": 402 },
    true,
  ],
  [13, "payments", "retrying payment intent after 402 (attempt 2/3)", "", { attempt: 2 }, true],
  [
    9,
    "storefront",
    "checkout started cart=crt_8f21 items=3 total=129.90 EUR",
    "checkout.started",
    { "cart.id": "crt_8f21", "cart.items": 3 },
    true,
  ],
  [9, "cart", "loaded cart crt_8f21 in 61ms", "", { "cart.id": "crt_8f21" }, true],
  [5, "storefront", "session verified from redis cache", "", { cache: "hit" }, true],
  [
    9,
    "orders-worker",
    "order ord_31c9 created, 3 line items",
    "order.created",
    { "order.id": "ord_31c9" },
    false,
  ],
  [
    13,
    "inventory-cron",
    "SKU sk_1182 below reorder threshold (4 < 10)",
    "",
    { sku: "sk_1182", stock: 4 },
    false,
  ],
  [9, "auth", "login succeeded via password", "auth.login", { "auth.method": "password" }, false],
  [
    21,
    "recs",
    "model server unreachable: connect ECONNREFUSED 10.0.4.17:8500",
    "",
    { "net.peer.name": "10.0.4.17" },
    false,
  ],
  [
    9,
    "search",
    'query "running shoes" returned 248 hits in 31ms',
    "",
    { "search.hits": 248 },
    false,
  ],
  [1, "storefront", "GET /health 200 2ms", "", {}, false],
  [9, "orders", "fetched order ord_2b71", "", { "order.id": "ord_2b71" }, false],
  [
    13,
    "storefront",
    "slow request: GET /api/recommendations took 920ms",
    "",
    { "http.route": "/api/recommendations" },
    false,
  ],
  [
    9,
    "payments",
    "webhook payment_intent.succeeded pi_3QX for ord_2b71",
    "stripe.webhook",
    { "stripe.event": "payment_intent.succeeded" },
    false,
  ],
  [
    5,
    "cart",
    "cache miss for cart crt_77aa, loading from postgres",
    "",
    { "cart.id": "crt_77aa" },
    false,
  ],
  [
    17,
    "orders-worker",
    "failed to send confirmation email: SMTP 451 4.7.1 try again later",
    "",
    { "smtp.code": 451 },
    false,
  ],
];
const SEV = (n: number) =>
  n >= 21
    ? "fatal"
    : n >= 17
      ? "error"
      : n >= 13
        ? "warn"
        : n >= 9
          ? "info"
          : n >= 5
            ? "debug"
            : "trace";

const logs = LOGS.map(([sev, service, body, event, attributes, inTrace], i) => ({
  ts: ago(i * 23_000 + 9_000 + (i % 3) * 137),
  severity_number: sev,
  severity: SEV(sev),
  body,
  event_name: event || null,
  service,
  trace_id: inTrace ? TRACE : null,
  span_id: inTrace ? spans[Math.min(i * 2 + 6, spans.length - 1)].span_id : null,
  scope: "pino",
  attributes,
  resource: {
    "service.name": service,
    "service.version": "2.14.1",
    "deployment.environment": "production",
  },
  user_id: inTrace ? USER : null,
  distinct_id: inTrace ? "user-42" : null,
}));

const METRICS = [
  [
    "http.server.request.duration",
    "histogram",
    "s",
    "delta",
    48,
    ["http.route", "http.request.method", "http.response.status_code"],
  ],
  ["http.server.active_requests", "sum", "{request}", "cumulative", 6, ["http.route"]],
  [
    "db.client.connection.count",
    "gauge",
    "{connection}",
    null,
    4,
    ["db.client.connection.state", "db.client.connection.pool.name"],
  ],
  ["process.cpu.utilization", "gauge", "1", null, 5, ["process.cpu.state"]],
  ["orders.created", "sum", "{order}", "delta", 3, ["channel"]],
  ["payments.failed", "sum", "{payment}", "delta", 4, ["payment.provider", "decline_code"]],
] as const;

const names = {
  metrics: METRICS.map(([name, kind, unit, temporality, series, keys]) => ({
    name,
    kind,
    unit,
    temporality,
    monotonic: kind === "sum",
    services: ["storefront", "payments", "orders"],
    series,
    last_seen: ago(30_000),
    attribute_keys: keys,
  })),
};

// p95 request duration per route, hourly over the last day: a smooth daily shape with a payments incident
const HOURS = 24;
const series = (
  [
    ["/api/checkout", 0.42],
    ["/api/products", 0.08],
    ["/api/cart", 0.13],
    ["/api/search", 0.21],
  ] as const
).map(([route, base], s) => {
  const data = Array.from({ length: HOURS }, (_, h) => {
    const ts = new Date(NOW - (HOURS - h) * 3_600_000);
    ts.setUTCMinutes(0, 0, 0);
    const daily = 1 + 0.35 * Math.sin(((h + s) / HOURS) * Math.PI * 2);
    const spike = s === 0 && (h === 17 || h === 18) ? 2.6 : 1;
    const value = Number((base * daily * spike).toFixed(3));
    return { bucket: ts.toISOString(), ts: ts.getTime() / 1000, value };
  });
  return {
    series: 0,
    label: route,
    event: "http.server.request.duration",
    math: "avg",
    breakdown: route,
    total: Number((data.reduce((a, b) => a + b.value, 0) / data.length).toFixed(3)),
    data,
  };
});

const metricResult = {
  kind: "trends",
  interval: "hour",
  timezone: "UTC",
  series,
  formula: null,
  compare: null,
  meta: { cached: false, computed_at: ago(0), took_ms: 41 },
};

const metricInsight = {
  id: "ins_otel1",
  project_id: "prj_app",
  name: "Request duration by route",
  description: null,
  query: {
    kind: "otel_metric",
    name: "http.server.request.duration",
    aggregation: "avg",
    group_by: "http.route",
    range: "24h",
    viz: { type: "line" },
  },
  view_name: null,
  icon: null,
  created_by: "mem_1",
  created_at: ago(86_400_000 * 3),
  updated_at: ago(3_600_000 * 2),
};

const MIN_SEV: Record<string, number> = {
  trace: 1,
  debug: 5,
  info: 9,
  warn: 13,
  error: 17,
  fatal: 21,
};
const listTraces = (input: Record<string, unknown>) => ({
  traces: traces.filter(
    (t) =>
      (!input.service || t.root_service === input.service) && (!input.errors || t.error_count > 0),
  ),
  next: null,
  histogram: HISTOGRAM,
  services: [...new Set(traces.map((t) => t.root_service))].sort(),
});
const searchLogs = (input: Record<string, unknown>) => ({
  logs: logs.filter(
    (l) =>
      (!input.trace_id || l.trace_id === input.trace_id) &&
      (!input.service || l.service === input.service) &&
      l.severity_number >= (MIN_SEV[String(input.severity)] ?? 0),
  ),
  next: null,
});

// federated sources (21 §4.5): Ket's own tables, a Tempo and a Loki integration and a peer Ket
const status = (name: string, type: string, kind: string, items: number, over = {}) => ({
  name,
  type,
  kind,
  status: "ok",
  error: null,
  partial: false,
  took_ms: 40 + items * 3,
  items,
  ...over,
});
const obsSources = {
  sources: [
    ["local", "local", "ket", ["traces", "logs", "metrics"]],
    ["tempo", "integration", "tempo", ["traces"]],
    ["loki", "integration", "loki", ["logs"]],
    ["edge-eu", "peer", "ket", ["traces", "logs", "metrics"]],
  ].map(([name, type, kind, signals], i) => ({
    name,
    type,
    kind,
    signals,
    status: "ok",
    error: null,
    integration_id: type === "integration" ? `int_01jc7${i}k2m4q8w` : null,
    importable: type === "integration",
  })),
  max_sources: 8,
};
// payments runs on its own Tempo; the cart service is a peer install's
const fedSource = (service: string) =>
  service === "payments" ? "tempo" : service === "cart" ? "edge-eu" : "local";
const fedTrace = {
  ...trace,
  spans: spans.map((s) => ({ ...s, source: fedSource(s.service) })),
  sources: [
    status("local", "local", "ket", spans.filter((s) => fedSource(s.service) === "local").length),
    status("tempo", "integration", "tempo", 3),
    status("edge-eu", "peer", "ket", 1),
  ],
};
const TRACE_SOURCES = ["local", "local", "tempo", "local", "edge-eu", "tempo"];
const LOG_SOURCES = ["local", "loki", "local", "edge-eu"];
const obsQuery = (partial: boolean) => (input: Record<string, unknown>) => {
  const sources = [
    status("local", "local", "ket", 9),
    status("tempo", "integration", "tempo", 4),
    status("loki", "integration", "loki", 3),
    partial
      ? status("edge-eu", "peer", "ket", 0, {
          status: "timeout",
          error: "no answer within 10000 ms",
        })
      : status("edge-eu", "peer", "ket", 2),
  ];
  const source = (list: string[], i: number) => {
    const s = list[i % list.length];
    return partial && s === "edge-eu" ? "local" : s;
  };
  const result =
    input.shape === "trace_search"
      ? {
          traces: traces.map((t, i) => ({
            trace_id: t.trace_id,
            root_service: t.root_service,
            root_name: t.root_name,
            start_ms: Date.parse(t.start),
            duration_ms: t.duration_ms,
            span_count: t.span_count,
            error_count: t.error_count,
            source: source(TRACE_SOURCES, i),
          })),
        }
      : {
          logs: logs.map((l, i) => ({
            ...l,
            time_ns: Date.parse(l.ts) * 1_000_000,
            source: source(LOG_SOURCES, i),
          })),
        };
  return { shape: input.shape, result, sources, partial, cached: false };
};
const fedOps: Record<string, Fixture> = {
  "obs.sources": obsSources,
  "obs.query": obsQuery(false),
  "otel_traces.get": fedTrace,
};

export const otelOps: Record<string, Fixture> = {
  "otel_traces.list": listTraces,
  "otel_traces.get": trace,
  "otel_logs.search": searchLogs,
  "otel_metrics.names": names,
  "otel_metrics.query": metricResult,
  "insights.get": metricInsight,
};

// the query APIs page (21 §5.3, #403): settings, a client's snippets, a minted read key
const OBS_BASE = "https://ket.acme.dev/obs/v1/e/env_01jh8k2m4n6p8q0r2s4t6v8w0x";
const obsSnippets = (input: Record<string, unknown>) => {
  const client = String(input.client);
  const tempo = {
    title: "Tempo data source",
    filename: "ket-tempo.yaml",
    language: "yaml",
    content: `apiVersion: 1
datasources:
  - name: Ket traces (production)
    type: tempo
    access: proxy
    url: ${OBS_BASE}/tempo
    jsonData:
      httpHeaderName1: Authorization
    secureJsonData:
      httpHeaderValue1: Bearer $KET_OBS_KEY
`,
  };
  const jaeger = {
    title: "Jaeger data source",
    filename: "ket-jaeger.yaml",
    language: "yaml",
    content: `apiVersion: 1
datasources:
  - name: Ket Jaeger (production)
    type: jaeger
    access: proxy
    url: ${OBS_BASE}/jaeger
    jsonData:
      httpHeaderName1: Authorization
    secureJsonData:
      httpHeaderValue1: Bearer $KET_OBS_KEY
`,
  };
  const curl = {
    title: "TraceQL search",
    filename: "search.sh",
    language: "shell",
    content: `curl -G -H "Authorization: Bearer $KET_OBS_KEY" "${OBS_BASE}/tempo/api/search" \\
  --data-urlencode 'q={ status = error } | count() > 1'
`,
  };
  const prometheus = {
    title: "Prometheus scrape config",
    filename: "prometheus.yml",
    language: "yaml",
    content: `scrape_configs:
  - job_name: ket-product-production
    scheme: https
    metrics_path: /obs/v1/e/env_production/metrics
    authorization:
      credentials: $KET_OBS_KEY
    static_configs:
      - targets: ["ket.acme.dev"]
`,
  };
  const snippets =
    client === "grafana" ? [tempo, jaeger] : client === "prometheus" ? [prometheus] : [curl];
  return { client, snippets };
};
export const obsOps: Record<string, Fixture> = {
  "obs_api.settings_get": {
    env_id: "env_01jh8k2m4n6p8q0r2s4t6v8w0x",
    base_path: "/obs/v1/e/env_01jh8k2m4n6p8q0r2s4t6v8w0x",
    tempo: true,
    jaeger: true,
    metrics: true,
    product_series: 20000,
    max_range_days: 30,
    max_traces: 5000,
    max_series: 500,
    max_points: 11000,
    timeout_s: 30,
    concurrency: 4,
    rate_per_minute: 60,
  },
  "obs_api.connect_snippet": obsSnippets,
  "keys.create": {
    id: "key_01jobsread",
    kind: "sat",
    name: "obs read production",
    token: "ket_sat_7Hq2Xv9LmP4rT8wK1nB6cY3dF5gJ0sQe",
    surfaces: ["obs"],
  },
};

// product metrics (#406)
const PM_SOURCES = [
  {
    key: "events",
    title: "Events",
    labels: ["event", "platform", "os", "browser", "country", "app_version", "lib"],
    property_labels: true,
    params: ["event", "property", "filters", "window_s", "buckets"],
    measures: [
      {
        key: "count",
        title: "Events",
        kind: "counter",
        unit: null,
        requires: [],
        default_window_s: null,
      },
      {
        key: "unique_users",
        title: "Unique users",
        kind: "gauge",
        unit: null,
        requires: [],
        default_window_s: null,
      },
      {
        key: "sum",
        title: "Property sum",
        kind: "counter",
        unit: null,
        requires: ["property"],
        default_window_s: null,
      },
      {
        key: "histogram",
        title: "Property distribution",
        kind: "histogram",
        unit: null,
        requires: ["property"],
        default_window_s: null,
      },
    ],
  },
  {
    key: "insight",
    title: "Saved insight",
    labels: ["series", "breakdown"],
    property_labels: false,
    params: ["insight_id"],
    measures: [
      {
        key: "value",
        title: "Latest value",
        kind: "gauge",
        unit: null,
        requires: ["insight_id"],
        default_window_s: null,
      },
    ],
  },
  {
    key: "ai",
    title: "AI gateway",
    labels: ["model", "model_alias", "provider", "status", "route", "app", "key"],
    property_labels: false,
    params: ["filters", "window_s", "buckets"],
    measures: [
      {
        key: "requests",
        title: "Requests",
        kind: "counter",
        unit: null,
        requires: [],
        default_window_s: null,
      },
      {
        key: "errors",
        title: "Errors",
        kind: "counter",
        unit: null,
        requires: [],
        default_window_s: null,
      },
      {
        key: "tokens",
        title: "Tokens",
        kind: "counter",
        unit: "tokens",
        requires: [],
        default_window_s: null,
      },
      {
        key: "cost",
        title: "Cost",
        kind: "counter",
        unit: "usd",
        requires: [],
        default_window_s: null,
      },
      {
        key: "latency",
        title: "Latency",
        kind: "histogram",
        unit: "ms",
        requires: [],
        default_window_s: null,
      },
    ],
  },
  {
    key: "flags",
    title: "Feature flags",
    labels: ["flag", "variant", "reason"],
    property_labels: false,
    params: ["filters", "window_s", "buckets"],
    measures: [
      {
        key: "evaluations",
        title: "Evaluations",
        kind: "counter",
        unit: null,
        requires: [],
        default_window_s: null,
      },
      {
        key: "exposed_users",
        title: "Exposed users",
        kind: "gauge",
        unit: null,
        requires: [],
        default_window_s: 86400,
      },
    ],
  },
  {
    key: "revenue",
    title: "Revenue",
    labels: ["provider", "currency", "product", "plan", "country"],
    property_labels: false,
    params: ["filters", "window_s", "buckets"],
    measures: [
      {
        key: "revenue",
        title: "Revenue",
        kind: "counter",
        unit: "usd",
        requires: [],
        default_window_s: null,
      },
      {
        key: "refunds",
        title: "Refunds",
        kind: "counter",
        unit: "usd",
        requires: [],
        default_window_s: null,
      },
    ],
  },
  {
    key: "requests",
    title: "Requests",
    labels: ["route", "method", "status", "key"],
    property_labels: false,
    params: ["filters", "window_s", "buckets"],
    measures: [
      {
        key: "requests",
        title: "Requests",
        kind: "counter",
        unit: null,
        requires: [],
        default_window_s: null,
      },
      {
        key: "duration",
        title: "Duration",
        kind: "histogram",
        unit: "ms",
        requires: [],
        default_window_s: null,
      },
    ],
  },
];
const pm = (o: Record<string, unknown>) => ({
  env_id: "env_production",
  params: {},
  labels: [],
  interval_s: 60,
  max_series: 1000,
  store: true,
  enabled: true,
  description: null,
  series_count: 1,
  dropped_total: 0,
  computed_at: "2026-12-09T09:59:12Z",
  reset_at: "2026-11-20T08:00:00Z",
  last_error: null,
  created_by: "mem_01jowner",
  inserted_at: "2026-11-20T08:00:00Z",
  updated_at: "2026-11-20T08:00:00Z",
  unit: null,
  ...o,
});
const PM_METRICS = [
  pm({
    id: "pdm_01jsignups",
    name: "signups",
    family: "ket_signups",
    source: "events",
    measure: "count",
    kind: "counter",
    params: { event: "signup" },
    labels: ["platform", "country"],
    max_series: 200,
    series_count: 200,
    dropped_total: 1843,
    estimate: 201,
    description: "Completed sign-ups",
  }),
  pm({
    id: "pdm_01jaicost",
    name: "ai_cost",
    family: "ket_ai_cost_usd",
    source: "ai",
    measure: "cost",
    kind: "counter",
    unit: "usd",
    labels: ["model"],
    series_count: 7,
    estimate: 1001,
  }),
  pm({
    id: "pdm_01jailat",
    name: "ai_latency",
    family: "ket_ai_latency_milliseconds",
    source: "ai",
    measure: "latency",
    kind: "histogram",
    unit: "ms",
    labels: ["provider"],
    interval_s: 30,
    series_count: 3,
    estimate: 1001,
  }),
  pm({
    id: "pdm_01jexposed",
    name: "checkout_v2_exposed",
    family: "ket_checkout_v2_exposed",
    source: "flags",
    measure: "exposed_users",
    kind: "gauge",
    labels: ["variant"],
    params: { filters: { flag: "checkout-v2" } },
    interval_s: 300,
    series_count: 2,
    estimate: 1001,
    store: false,
  }),
  pm({
    id: "pdm_01jmrr",
    name: "mrr",
    family: "ket_mrr",
    source: "insight",
    measure: "value",
    kind: "gauge",
    params: { insight_id: "ins_01jmrr" },
    interval_s: 3600,
    computed_at: "2026-12-09T09:00:03Z",
    estimate: 1,
    last_error: "insight not found",
  }),
  pm({
    id: "pdm_01jroutes",
    name: "api_duration",
    family: "ket_api_duration_milliseconds",
    source: "requests",
    measure: "duration",
    kind: "histogram",
    unit: "ms",
    labels: ["route", "status"],
    max_series: 500,
    series_count: 64,
    estimate: 501,
    enabled: false,
    computed_at: null,
  }),
];
export const pmOps: Record<string, Fixture> = {
  "product_metrics.list": { metrics: PM_METRICS, next: null },
  "product_metrics.sources": { sources: PM_SOURCES },
  "product_metrics.preview": {
    estimate: 1001,
    env_series: 2905,
    env_cap: 20000,
    series: 7,
    dropped: 0,
    values: [
      { labels: { model: "gpt-5" }, value: 184.32 },
      { labels: { model: "claude-sonnet-4-5" }, value: 121.07 },
      { labels: { model: "gemini-2.5-pro" }, value: 48.9 },
      { labels: { model: "gpt-5-mini" }, value: 12.44 },
      { labels: { model: "claude-haiku-4-5" }, value: 6.18 },
      { labels: { model: "text-embedding-3-large" }, value: 1.02 },
      { labels: { model: "llama-3.3-70b" }, value: 0.37 },
    ],
  },
  "product_metrics.values": {
    metrics: [
      {
        name: "signups",
        series: [
          ["ios", "US", 4120],
          ["android", "US", 3771],
          ["web", "US", 2950],
          ["ios", "DE", 1288],
          ["web", "GB", 1104],
          ["android", "BR", 986],
          ["__other__", "__other__", 1843],
        ].map(([platform, country, value]) => ({ labels: { platform, country }, value })),
      },
    ],
  },
  "insights.list": { insights: [], next: null },
};

const p = "/acme/app/production";
const area = "otel";
export const OTEL_SHOTS: Shot[] = [
  { area, name: "traces", route: `${p}/traces`, ops: otelOps },
  { area, name: "traces-errors", route: `${p}/traces?errors=1`, ops: otelOps },
  {
    area,
    name: "traces-empty",
    route: `${p}/traces`,
    ops: {
      ...otelOps,
      "otel_traces.list": { traces: [], next: null, histogram: [], services: [] },
    },
  },
  { area, name: "trace", route: `${p}/traces/${TRACE}`, ops: otelOps },
  {
    area,
    name: "trace-span",
    route: `${p}/traces/${TRACE}`,
    ops: otelOps,
    play: async (page) => {
      // the payments service span (tree order: a1..a8)
      await page.getByRole("treeitem").nth(7).click();
      await page.getByRole("dialog").first().waitFor();
    },
  },
  // a Worker exported its spans of the trace, and Ket kept the request that carried it (28 §14)
  {
    area,
    name: "trace-cloudflare",
    route: `${p}/traces/${TRACE}`,
    ops: { ...otelOps, ...cloudflareTraceOps },
    waitFor: "Request trace",
  },
  { area, name: "traces-federated", route: `${p}/traces`, ops: { ...otelOps, ...fedOps } },
  {
    area,
    name: "traces-federated-partial",
    route: `${p}/traces`,
    ops: { ...otelOps, ...fedOps, "obs.query": obsQuery(true) },
  },
  {
    area,
    name: "traces-sources-picker",
    route: `${p}/traces`,
    ops: { ...otelOps, ...fedOps },
    play: async (page) => {
      await page
        .getByLabel(/^Sources/)
        .first()
        .click();
      await page.getByRole("option", { name: /edge-eu/ }).waitFor();
    },
  },
  { area, name: "trace-federated", route: `${p}/traces/${TRACE}`, ops: { ...otelOps, ...fedOps } },
  {
    area,
    name: "trace-federated-span",
    route: `${p}/traces/${TRACE}`,
    ops: { ...otelOps, ...fedOps },
    play: async (page) => {
      await page.getByRole("treeitem").nth(7).click();
      await page.getByRole("dialog").first().waitFor();
    },
  },
  { area, name: "logs", route: `${p}/logs`, ops: otelOps },
  { area, name: "logs-federated", route: `${p}/logs`, ops: { ...otelOps, ...fedOps } },
  { area, name: "logs-trace", route: `${p}/logs?trace_id=${TRACE}&severity=warn`, ops: otelOps },
  {
    area,
    name: "log-drawer",
    route: `${p}/logs`,
    ops: otelOps,
    play: async (page) => {
      await page.getByText("payment intent failed").first().click();
      await page.getByRole("dialog").first().waitFor();
    },
  },
  {
    area,
    name: "logs-empty",
    route: `${p}/logs`,
    ops: { ...otelOps, "otel_logs.search": { logs: [], next: null } },
  },
  {
    area,
    name: "user-traces",
    route: `${p}/users/${USER}?tab=traces`,
    ops: { ...peopleOps, ...otelOps },
  },
  {
    area,
    name: "metric-insight",
    route: `${p}/insights/ins_otel1`,
    ops: otelOps,
    waitFor: "Request duration by route",
  },
  {
    area,
    name: "metric-insight-new",
    route: `${p}/insights/new?kind=otel_metric`,
    ops: otelOps,
  },
  {
    area,
    name: "obs-settings",
    route: `${p}/settings/observability`,
    ops: obsOps,
    waitFor: "Tempo API",
  },
  {
    area,
    name: "obs-settings-key",
    route: `${p}/settings/observability`,
    ops: obsOps,
    play: async (page) => {
      await page.getByRole("button", { name: "Create read key" }).click();
      await page.getByText("Read key, shown once").waitFor();
    },
  },
  {
    area,
    name: "obs-settings-prometheus",
    route: `${p}/settings/observability`,
    ops: obsOps,
    play: async (page) => {
      await page.getByRole("tab", { name: "Prometheus" }).click();
      await page.getByText("prometheus.yml").waitFor();
    },
  },
  {
    area,
    name: "product-metrics",
    route: `${p}/settings/product-metrics`,
    ops: pmOps,
    waitFor: "ket_signups",
  },
  {
    area,
    name: "product-metrics-empty",
    route: `${p}/settings/product-metrics`,
    ops: { ...pmOps, "product_metrics.list": { metrics: [], next: null } },
    waitFor: "No product metrics",
  },
  {
    area,
    name: "product-metrics-new",
    route: `${p}/settings/product-metrics`,
    ops: pmOps,
    play: async (page) => {
      await page.getByRole("button", { name: "New metric" }).first().click();
      const sheet = page.getByRole("dialog");
      await sheet.getByRole("textbox", { name: "Name" }).fill("ai_cost_by_model");
      await sheet.getByRole("combobox", { name: "Source" }).click();
      await page.getByRole("option", { name: "AI gateway" }).click();
      await sheet.getByRole("combobox", { name: "Measure" }).click();
      await page.getByRole("option", { name: /^Cost/ }).click();
      await sheet.getByRole("combobox", { name: "Labels" }).click();
      await page.getByRole("option", { name: "model", exact: true }).click();
      await page.keyboard.press("Escape");
      await sheet.getByRole("button", { name: "Preview" }).click();
      await sheet.getByText(/Up to 1,001 series/).waitFor();
    },
  },
  {
    area,
    name: "product-metrics-values",
    route: `${p}/settings/product-metrics`,
    ops: pmOps,
    play: async (page) => {
      await page.getByRole("button", { name: "Actions for signups" }).click();
      await page.getByRole("menuitem", { name: "Current values" }).click();
      await page.getByText("platform=ios, country=US").waitFor();
    },
  },
];
