// Screenshot fixtures of the observability dashboard tiles and dashboard templates (21 §7, area `obs-tiles`): a
// service dashboard with every tile kind answered by `obs.tile` from Ket and a federated Tempo, its params bar, the
// add-tile dialog in filter and PromQL mode, and "From template" on the dashboards list.
import type { Page } from "@playwright/test";
import { dashboardRows, insightsOps } from "./shots.insights";
import type { Shot } from "./shots.manifest";

const BASE = "/acme/app/production";
const ago = (m: number) => new Date(Date.now() - m * 60_000).toISOString();

// deterministic noise so every run draws the same curves
const wave = (i: number, k: number) => Math.sin(i / 5 + k) * 0.5 + Math.sin(i / 2.3 + k * 2) * 0.2;

function buckets(input: Record<string, unknown>) {
  const from = Number(input.from_ms);
  const to = Number(input.to_ms);
  const step = Math.max(60, Math.round((to - from) / 1000 / 96 / 60) * 60);
  const xs: number[] = [];
  for (let x = from - (from % (step * 1000)); x < to; x += step * 1000) xs.push(x);
  return { xs, step };
}

const status = (name: string, kind: string, items: number, extra: object = {}) => ({
  name,
  type: name === "local" ? "local" : "integration",
  kind,
  status: "ok",
  error: null,
  partial: false,
  took_ms: name === "local" ? 18 : 142,
  items,
  ...extra,
});

const SERVICES = ["checkout", "payments", "cart"];

function traceStats(input: Record<string, unknown>) {
  const { xs, step } = buckets(input);
  const config = (input.config ?? {}) as Record<string, string>;
  const keys = config.breakdown === "service" ? SERVICES : [""];
  const groups = keys.flatMap((key, k) => [
    {
      key,
      source: "local",
      sampled: false,
      points: xs.map((x, i) => {
        const n = Math.round((step / 60) * (38 - k * 9) * (1 + wave(i, k)));
        const err = Math.round(n * (0.006 + (i > 60 && i < 66 ? 0.05 : 0)));
        const p50 = 42 + k * 8 + wave(i, k) * 6;
        return [x, n, err, p50, p50 * 3.6, p50 * 7.9];
      }),
    },
    {
      key,
      source: "tempo",
      sampled: true,
      points: xs
        .filter((_, i) => i % 3 === 0)
        .map((x, i) => [x, 4 + (i % 3), i % 11 === 0 ? 1 : 0, 61, 230, 610]),
    },
  ]);
  const count = groups.reduce((a, g) => a + g.points.reduce((b, p) => b + p[1], 0), 0);
  const errors = groups.reduce((a, g) => a + g.points.reduce((b, p) => b + p[2], 0), 0);
  return {
    type: "trace_stats",
    step_s: step,
    partial: false,
    sources: [status("local", "ket", 4120), status("tempo", "tempo", 412)],
    result: {
      breakdown: config.breakdown ?? "none",
      groups,
      totals: { count, errors, p50: 46, p95: 168, p99: 381, sampled: true },
    },
  };
}

const ROUTES = [
  ["checkout", "POST /checkout"],
  ["payments", "POST /payments/charge"],
  ["cart", "GET /cart"],
  ["checkout", "GET /checkout/confirm"],
  ["payments", "POST /payments/refund"],
  ["web", "GET /pricing"],
  ["cart", "PATCH /cart/items"],
  ["checkout", "POST /checkout/address"],
];
const hex = (i: number) =>
  `${(0x4bf92f35 + i * 7919).toString(16)}77ce93bd${i}a8f2c41e0b6d5`.slice(0, 32);

function traceList(input: Record<string, unknown>) {
  const to = Number(input.to_ms);
  const traces = ROUTES.map(([service, name], i) => ({
    trace_id: hex(i),
    root_service: service,
    root_name: name,
    start_ms: to - (i * 17 + 3) * 60_000,
    duration_ms: Math.round(4820 / (1 + i * 0.55)),
    span_count: 38 - i * 3,
    error_count: i === 0 || i === 4 ? 2 : 0,
    source: i % 3 === 1 ? "tempo" : "local",
  }));
  return {
    type: "trace_list",
    step_s: 60,
    partial: false,
    sources: [status("local", "ket", 5), status("tempo", "tempo", 3)],
    result: { traces },
  };
}

const LOGS = [
  [17, "payments", "card declined: insufficient_funds for order ord_41188"],
  [13, "checkout", "retrying inventory reservation (attempt 2 of 3)"],
  [17, "payments", "stripe webhook signature mismatch, event evt_3QF dropped"],
  [21, "cart", "redis connection lost: ECONNRESET 10.0.4.12:6379"],
  [13, "checkout", "address validation slow: 2.4 s from geocoder"],
  [17, "checkout", "order ord_41172 stuck in pending for 15 min"],
  [13, "payments", "3DS challenge timed out for customer cus_8812"],
  [17, "cart", "price mismatch for sku_2291: 19.00 != 21.00"],
];
const SEV_TEXT: Record<number, string> = { 13: "WARN", 17: "ERROR", 21: "FATAL" };

function logStream(input: Record<string, unknown>) {
  const to = Number(input.to_ms);
  return {
    type: "log_stream",
    step_s: 60,
    partial: false,
    sources: [status("local", "ket", LOGS.length)],
    result: {
      logs: LOGS.map(([sev, service, body], i) => ({
        time_ns: (to - (i * 4 + 1) * 60_000) * 1_000_000,
        service,
        severity_number: sev,
        severity_text: SEV_TEXT[sev as number],
        body,
        trace_id: null,
        span_id: null,
        attributes: {},
        source: "local",
      })),
    },
  };
}

function logVolume(input: Record<string, unknown>) {
  const { xs, step } = buckets(input);
  const levels: [string, number][] = [
    ["info", 220],
    ["debug", 90],
    ["warn", 14],
    ["error", 4],
  ];
  return {
    type: "log_volume",
    step_s: step,
    partial: false,
    sources: [status("local", "ket", 48_210)],
    result: {
      breakdown: "severity",
      groups: levels.map(([key, base], k) => ({
        key,
        source: "local",
        sampled: false,
        points: xs.map((x, i) => [
          x,
          Math.round(
            (step / 60) * base * (1 + wave(i, k)) + (key === "error" && i > 60 && i < 66 ? 30 : 0),
          ),
        ]),
      })),
    },
  };
}

function metric(input: Record<string, unknown>) {
  const { xs, step } = buckets(input);
  const config = (input.config ?? {}) as Record<string, string>;
  const series = config.promql
    ? ["checkout", "payments"].map((s, k) => ({
        labels: { service_name: s },
        points: xs.map((x, i) => [
          x,
          Math.round((0.12 + k * 0.05 + wave(i, k) * 0.04) * 1000) / 1000,
        ]),
      }))
    : [
        {
          labels: { ket_source: "local" },
          points: xs.map((x, i) => [x, Math.max(0, Math.round(24 + wave(i, 1) * 30))]),
        },
      ];
  return {
    type: "metric",
    step_s: step,
    partial: false,
    sources: [status("local", "ket", series.length)],
    result: { series },
  };
}

const webVitals = {
  type: "web_vitals",
  step_s: 60,
  partial: false,
  sources: [status("local", "ket", 3)],
  result: {
    vitals: [
      { name: "lcp", p75: 2140, count: 18_120, good: 14_210, poor: 1_090, rating: "good" },
      { name: "inp", p75: 248, count: 11_408, good: 7_900, poor: 860, rating: "needs_improvement" },
      { name: "cls", p75: 0.04, count: 17_900, good: 16_800, poor: 310, rating: "good" },
      { name: "fcp", p75: 1_310, count: 18_120, good: 15_300, poor: 610, rating: "good" },
      { name: "ttfb", p75: 1_960, count: 18_120, good: 9_100, poor: 4_200, rating: "poor" },
    ],
  },
};

const obsTile = (input: Record<string, unknown>) => {
  switch (input.type) {
    case "trace_stats":
      return traceStats(input);
    case "trace_list":
      return traceList(input);
    case "log_stream":
      return logStream(input);
    case "log_volume":
      return logVolume(input);
    case "metric":
      return metric(input);
    default:
      return webVitals;
  }
};

const tiles = [
  {
    id: "t_red",
    type: "trace_stats",
    w: 12,
    h: 3,
    title: "Requests, errors, latency",
    // biome-ignore lint/suspicious/noTemplateCurlyInString: the dashboard param syntax
    config: { service: "${service}" },
  },
  {
    id: "t_slow",
    type: "trace_list",
    w: 6,
    h: 4,
    title: "Slowest traces",
    config: { order: "slowest", limit: 8 },
  },
  {
    id: "t_errors",
    type: "log_stream",
    w: 6,
    h: 4,
    title: "Warnings and errors",
    config: { min_severity: 13, limit: 50 },
  },
  {
    id: "t_by_service",
    type: "trace_stats",
    w: 6,
    h: 3,
    title: "Requests by service",
    config: { breakdown: "service" },
  },
  {
    id: "t_volume",
    type: "log_volume",
    w: 6,
    h: 3,
    title: "Log volume",
    config: { breakdown: "severity" },
  },
  {
    id: "t_queue",
    type: "metric",
    w: 6,
    h: 3,
    title: "Job queue depth",
    config: { name: "ket.jobs.queue_depth", aggregation: "max" },
  },
  {
    id: "t_promql",
    type: "metric",
    w: 6,
    h: 3,
    title: "p95 latency (s)",
    config: {
      promql:
        "histogram_quantile(0.95, sum by (le, service_name) (rate(http_server_request_duration_seconds_bucket[5m])))",
    },
  },
  { id: "t_vitals", type: "web_vitals", w: 12, h: 2, title: "Web vitals", config: {} },
];

const service = {
  id: "dsh_service",
  project_id: "prj_app",
  name: "Service overview",
  description: null,
  tiles,
  variables: { range: "24h", params: { service: "checkout" } },
  created_by: "mem_1",
  created_at: ago(4_000),
  updated_at: ago(12),
};

const TEMPLATES = [
  [
    "service_overview",
    "Service overview",
    "Rate, errors and latency of one service, its slowest traces and error logs",
    "traces",
    [["service", "Service"]],
    6,
  ],
  [
    "web_performance",
    "Web performance",
    "Core Web Vitals and the slowest page loads",
    "web",
    [["page", "Page path"]],
    4,
  ],
  [
    "mobile_performance",
    "Mobile performance",
    "App start, screen load and network latency of the mobile apps",
    "mobile",
    [["service", "App service"]],
    5,
  ],
  [
    "logs_overview",
    "Logs overview",
    "Log volume by severity and service, with the latest errors",
    "logs",
    [["service", "Service"]],
    4,
  ],
  [
    "ket_request_traces",
    "Ket request traces",
    "Ket's own API: request rate, slow requests and script spans",
    "traces",
    [],
    5,
  ],
  [
    "ai_latency_cost",
    "AI latency and cost",
    "Model latency, token spend and failed generations",
    "ai",
    [],
    6,
  ],
  [
    "collector_forwarding",
    "Collector forwarding",
    "Items forwarded to each destination, lag and drops",
    "collector",
    [],
    3,
  ],
].map(([key, name, description, category, params, n]) => ({
  key,
  name,
  description,
  category,
  params: (params as string[][]).map(([p, label]) => ({ name: p, label, default: "" })),
  variables: { range: "24h" },
  tiles: tiles.slice(0, n as number),
}));

const sources = {
  sources: [
    {
      name: "local",
      type: "local",
      kind: "ket",
      signals: ["traces", "logs", "metrics"],
      status: "ok",
      error: null,
      integration_id: null,
      importable: false,
    },
    {
      name: "tempo",
      type: "integration",
      kind: "tempo",
      signals: ["traces"],
      status: "ok",
      error: null,
      integration_id: "int_tempo",
      importable: true,
    },
    {
      name: "loki",
      type: "integration",
      kind: "loki",
      signals: ["logs"],
      status: "ok",
      error: null,
      integration_id: "int_loki",
      importable: true,
    },
  ],
  max_sources: 8,
};

const ops = {
  ...insightsOps,
  "dashboards.list": { dashboards: [service, ...dashboardRows], next: null },
  "dashboards.get": (input: Record<string, unknown>) =>
    [service, ...dashboardRows].find((d) => d.id === input.id),
  "dashboards.templates": { templates: TEMPLATES },
  "obs.tile": obsTile,
  "obs.sources": sources,
};

const openAdd = (promql?: boolean) => async (page: Page) => {
  await page.getByRole("button", { name: "Add tile" }).click();
  await page.getByRole("menuitem", { name: "Traces, logs or metrics…" }).click();
  const dlg = page.getByRole("dialog");
  await dlg.waitFor();
  if (promql) {
    await dlg.getByRole("combobox", { name: "Shows" }).click();
    await page.getByRole("option", { name: "Metric" }).click();
    await dlg.getByRole("button", { name: "Query", exact: true }).click();
    await dlg.getByRole("textbox", { name: "PromQL" }).fill(
      // biome-ignore lint/suspicious/noTemplateCurlyInString: the dashboard param syntax
      'sum by (service_name) (rate(http_server_request_duration_seconds_count{service_name="${service}"}[5m]))',
    );
  }
};

export const OBS_TILE_SHOTS: Shot[] = [
  {
    area: "obs-tiles",
    name: "dashboard",
    route: `${BASE}/dashboards/dsh_service`,
    ops,
    waitFor: "Slowest traces",
  },
  {
    area: "obs-tiles",
    name: "add-tile",
    route: `${BASE}/dashboards/dsh_service`,
    ops,
    waitFor: "Slowest traces",
    play: openAdd(),
  },
  {
    area: "obs-tiles",
    name: "add-tile-promql",
    route: `${BASE}/dashboards/dsh_service`,
    ops,
    waitFor: "Slowest traces",
    play: openAdd(true),
  },
  {
    area: "obs-tiles",
    name: "templates",
    route: `${BASE}/dashboards`,
    ops,
    click: "From template",
  },
];
