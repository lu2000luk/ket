// Screenshot fixtures of the Prometheus, Loki and Tempo connector kinds (12 §7.2, roadmap #241): a dashboard with
// external-query tiles (a PromQL range query, an instant query, Loki lines, a Tempo search), the trace a search row
// opens, the add-tile dialog, and a prometheus connector's page.
import type { Page } from "@playwright/test";
import type { Shot } from "./shots.manifest";

const AREA = "observability";
const BASE = "/acme/app/production";
const now = Math.floor(Date.now() / 1000);
const at = new Date(Date.now() - 3 * 86_400_000).toISOString();

// a 24h day curve with a deterministic wobble, one point every 5 minutes
const curve = (base: number, amp: number, phase: number) =>
  Array.from({ length: 288 }, (_, i) => {
    const t = now - (287 - i) * 300;
    const day = Math.sin((i / 288) * 2 * Math.PI + phase);
    const wobble = Math.sin(i * 0.23 + phase) * 0.05 + Math.sin(i * 0.071) * 0.04;
    return [t, Math.max(0, +(base + amp * day + base * wobble).toFixed(3))];
  });

const RANGE = {
  result_type: "matrix",
  truncated: false,
  warnings: [],
  series: [
    { labels: { code: "200" }, points: curve(420, 180, 0) },
    { labels: { code: "404" }, points: curve(36, 12, 0.4) },
    { labels: { code: "500" }, points: curve(6, 4, 1.1) },
  ],
};
const INSTANT = {
  result_type: "vector",
  truncated: false,
  warnings: [],
  series: [
    ["checkout", 0.184],
    ["payments", 0.122],
    ["search", 0.067],
    ["auth", 0.041],
    ["notifications", 0.012],
  ].map(([job, v]) => ({ labels: { job }, points: [[now, v]] })),
};
const LINES = [
  ["error", "payment declined: card_expired (customer cus_8KQ2)"],
  ["warn", "slow upstream: stripe.charges.create took 2.41s"],
  ["error", "retrying charge 3/3 after 502 from payments-api"],
  ["info", "order ord_77D1 confirmed, 3 items, total 128.40 EUR"],
  ["error", "inventory lock timeout for sku BK-2210"],
  ["warn", "cart cart_19 exceeded 50 lines, truncating preview"],
  ["info", "webhook delivered to https://hooks.example.com/orders (200)"],
  ["error", "payment declined: insufficient_funds (customer cus_2PL9)"],
];
const STREAMS = {
  result_type: "streams",
  truncated: false,
  streams: ["error", "warn", "info"].map((level) => ({
    labels: { app: "checkout", level },
    entries: LINES.map(([l, line], i) => [now - i * 47 - 12, line, l] as const)
      .filter(([, , l]) => l === level)
      .map(([t, line]) => [t, line]),
  })),
};
const TRACE_ID = "0af7651916cd43dd8448eb211c80319c";
const TRACES = {
  traces: [
    [TRACE_ID, "checkout", "POST /checkout", 2_840],
    ["4bf92f3577b34da6a3ce929d0e0e4736", "payments", "charge", 1_910],
    ["7d2c1a0e9b884f1e8c3b5a6d4e2f1a09", "search", "GET /search", 1_420],
    ["e1c4b9f07a3d4c2b9e8f7a6b5c4d3e2f", "checkout", "POST /cart/items", 1_130],
  ].map(([trace_id, root_service, root_name, duration_ms], i) => ({
    trace_id,
    root_service,
    root_name,
    start: now - i * 380 - 90,
    duration_ms,
  })),
};
const span = (
  id: string,
  parent: string | null,
  name: string,
  service: string,
  offsetMs: number,
  durMs: number,
  extra: Record<string, unknown> = {},
) => ({
  span_id: id,
  parent_span_id: parent,
  name,
  kind: parent ? "client" : "server",
  status: "unset",
  status_message: null,
  service,
  scope: "ket-sdk",
  ts: new Date((now - 90) * 1000 + offsetMs).toISOString(),
  offset_ns: offsetMs * 1_000_000,
  duration_ns: durMs * 1_000_000,
  attributes: {},
  resource: { "service.name": service },
  events: [],
  links: [],
  user_id: null,
  distinct_id: null,
  session_id: null,
  ...extra,
});
const SPANS = [
  span("b7ad6b7169203331", null, "POST /checkout", "checkout", 0, 2_840, {
    kind: "server",
    attributes: { "http.method": "POST", "http.status_code": 502 },
    status: "error",
    status_message: "upstream failed",
  }),
  span("00f067aa0ba902b7", "b7ad6b7169203331", "SELECT cart", "checkout", 12, 38, {
    attributes: { "db.system": "postgresql" },
  }),
  span("53995c3f42cd8ad8", "b7ad6b7169203331", "reserve inventory", "inventory", 60, 410),
  span("a1b2c3d4e5f60718", "b7ad6b7169203331", "charge", "payments", 480, 2_310, {
    status: "error",
    status_message: "502 from payments-api",
  }),
  span("1122334455667788", "a1b2c3d4e5f60718", "stripe.charges.create", "payments", 520, 2_240),
  span("99aabbccddeeff00", "b7ad6b7169203331", "publish order.failed", "checkout", 2_800, 30, {
    kind: "producer",
  }),
];
const TRACE = {
  trace_id: TRACE_ID,
  start: new Date((now - 90) * 1000).toISOString(),
  duration_ms: 2_840,
  span_count: SPANS.length,
  error_count: 2,
  services: ["checkout", "inventory", "payments"],
  spans: SPANS,
  truncated: false,
  ai_requests: null,
  crashes: null,
};

const tile = (
  id: string,
  w: number,
  h: number,
  title: string,
  config: Record<string, unknown>,
  mode = "line",
) => ({
  id,
  type: "external",
  w,
  h,
  title,
  config,
  viz: { mode },
});
const DASHBOARD = {
  id: "dsh_obs",
  project_id: "prj_app",
  name: "Service health",
  description: null,
  icon: null,
  tiles: [
    tile("t_req", 8, 3, "Requests by status", {
      connector: "metrics",
      op: "query_range",
      query: "sum by (code) (rate(http_requests_total[$__rate_interval]))",
    }),
    tile("t_err", 4, 3, "Error ratio by job", {
      connector: "metrics",
      op: "query",
      query: "sum by (job) (rate(errors_total[5m])) / sum by (job) (rate(requests_total[5m]))",
    }),
    tile("t_logs", 6, 3, "Checkout logs", {
      connector: "logs",
      op: "logs",
      query: '{app="checkout"} |~ "error|warn"',
      limit: 100,
    }),
    tile("t_slow", 6, 3, "Slowest traces", {
      connector: "traces",
      op: "search",
      query: "{ duration > 1s }",
      limit: 20,
    }),
  ],
  variables: { range: "24h" },
  created_by: "mem_1",
  created_at: at,
  updated_at: at,
};
const CONNECTORS = [
  ["cnn_metrics", "metrics", "prometheus"],
  ["cnn_logs", "logs", "loki"],
  ["cnn_traces", "traces", "tempo"],
  ["cnn_orders", "orders_db", "postgres"],
].map(([id, name, kind]) => ({ id, name, kind, description: null, updated_at: at }));

const ops = {
  "dashboards.get": DASHBOARD,
  "dashboards.list": { dashboards: [DASHBOARD], next: null },
  "insights.list": { insights: [], next: null },
  "connectors.list": { connectors: CONNECTORS, next: null },
  "connectors.query": (i: Record<string, unknown>) => {
    if (i.kind_op === "trace") return { result: TRACE };
    if (i.id === "logs") return { result: STREAMS };
    if (i.id === "traces") return { result: TRACES };
    return { result: i.kind_op === "query" ? INSTANT : RANGE };
  },
};

const WIDTHS = [1280, 768];
const P95 =
  "histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket[$__rate_interval])))";

export const OBSERVABILITY_SHOTS: Shot[] = [
  {
    area: AREA,
    name: "dashboard",
    route: `${BASE}/dashboards/dsh_obs`,
    ops,
    waitFor: "payment declined: card_expired (customer cus_8KQ2)",
    widths: WIDTHS,
  },
  {
    area: AREA,
    name: "trace",
    route: `${BASE}/dashboards/dsh_obs`,
    ops,
    waitFor: "Slowest traces",
    widths: WIDTHS,
    play: async (page: Page) => {
      await page
        .getByRole("button", { name: /POST \/checkout/ })
        .first()
        .click();
      await page.getByText("stripe.charges.create").first().waitFor();
    },
  },
  {
    area: AREA,
    name: "add-tile",
    route: `${BASE}/dashboards/dsh_obs`,
    ops,
    waitFor: "Slowest traces",
    widths: WIDTHS,
    play: async (page: Page) => {
      await page.getByRole("button", { name: "Add tile" }).click();
      await page.getByRole("menuitem", { name: "External query…" }).click();
      const dlg = page.getByRole("dialog");
      await dlg.getByRole("combobox", { name: "Connector" }).click();
      await page.getByRole("option", { name: /metrics/ }).click();
      await dlg.getByRole("textbox", { name: "Query" }).fill(P95);
      await dlg.getByRole("textbox", { name: /Title/ }).fill("p95 latency");
    },
  },
  {
    area: AREA,
    name: "connector",
    route: `${BASE}/connectors/cnn_metrics`,
    ops: {
      "connectors.get": {
        id: "cnn_metrics",
        name: "metrics",
        kind: "prometheus",
        description: "Grafana Cloud Metrics",
        environments: [
          {
            env_id: "env_production",
            status: "ok",
            breaker: "closed",
            mode: "read_only",
            pool_size: 1,
            max_concurrency: 4,
            private_network: false,
            has_credentials: true,
            username: null,
            fingerprint: "a1b2c3",
            last_tested_at: at,
            last_latency_ms: 42,
            version: 2,
            settings: { base_url: "https://mimir.example.com/prometheus", tenant: "team-a" },
          },
        ],
        updated_at: at,
      },
    },
    widths: WIDTHS,
  },
];
