// Screenshot fixtures of the insights area (insights list, builder, dashboards, SQL editor): a project with saved
// trends, funnel, retention and SQL insights and a growth dashboard. Deterministic (no randomness).
import * as HEAT from "../src/components/charts/time-heatmap.fixtures";
import type { Fixture, Shot } from "./shots.manifest";

const DAY = 86_400;
const now = () => Math.floor(Date.now() / 1000 / DAY) * DAY;
const ago = (mins: number) => new Date(Date.now() - mins * 60_000).toISOString();
const wave = (i: number, base: number, amp: number) =>
  Math.round(base + amp * Math.sin(i / 2.3) + (amp / 3) * Math.cos(i / 0.9));

const meta = {
  query_ms: 184,
  rows_read: 4_812_000,
  cached: true,
  computed_at: ago(3),
};

function points(days: number, base: number, amp: number, shift = 0) {
  const end = now();
  return Array.from({ length: days }, (_, i) => {
    const ts = end - (days - 1 - i) * DAY;
    return { bucket: new Date(ts * 1000).toISOString(), ts, value: wave(i + shift, base, amp) };
  });
}

const rangeDays = (input: Record<string, unknown>) => {
  const from = String((input.date_range as { from?: string } | undefined)?.from ?? "-30d");
  const m = /^-(\d+)([hd])$/.exec(from);
  if (!m) return 30;
  return m[2] === "h" ? 1 : Math.min(Number(m[1]), 90);
};

// a breakdown by country: 14 values, so pies and donuts show 12 slices and "Other"
const SHARE_COUNTRIES = [
  "US",
  "DE",
  "IT",
  "GB",
  "FR",
  "IN",
  "BR",
  "ES",
  "NL",
  "CA",
  "PL",
  "SE",
  "JP",
  "AU",
];

function breakdownTrends(input: Record<string, unknown>) {
  const days = rangeDays(input);
  const event = (input.series as { event?: string }[] | undefined)?.[0]?.event ?? "$pageview";
  return {
    kind: "trends",
    interval: "day",
    timezone: "Europe/Rome",
    series: SHARE_COUNTRIES.map((c, k) => {
      const data = points(days, Math.round(2400 / (k + 1.4)), 40, k);
      return {
        series: 0,
        label: event,
        event,
        math: "total",
        breakdown: c,
        total: data.reduce((a, p) => a + p.value, 0),
        data,
      };
    }),
    formula: null,
    compare: null,
    meta,
  };
}

function trends(input: Record<string, unknown>) {
  if (input.breakdown) return breakdownTrends(input);
  const days = rangeDays(input);
  const series = (input.series as { event?: string }[] | undefined) ?? [{ event: "$pageview" }];
  const base: Record<string, number> = { $pageview: 6200, signup_completed: 420, purchase: 118 };
  const mk = (s: { event?: string }, k: number, prev: boolean) => {
    const b = base[s.event ?? "$pageview"] ?? 300;
    const data = points(days, b * (prev ? 0.86 : 1), b / 5, k * 3);
    return {
      series: k,
      label: s.event ?? "$pageview",
      event: s.event ?? "$pageview",
      math: "total",
      breakdown: null,
      total: data.reduce((a, p) => a + p.value, 0),
      data,
    };
  };
  return {
    kind: "trends",
    interval: "day",
    timezone: "Europe/Rome",
    series: series.map((s, k) => mk(s, k, false)),
    formula: null,
    compare: input.compare ? series.map((s, k) => mk(s, k, true)) : null,
    meta,
  };
}

const funnelSteps = [
  ["$pageview", "Visited pricing", 18_420],
  ["signup_started", "Started signup", 6_311],
  ["signup_completed", "Completed signup", 4_207],
  ["purchase", "Purchased", 1_163],
] as const;

function funnel() {
  const first = funnelSteps[0][2];
  return {
    kind: "funnel",
    order: "ordered",
    viz: "steps",
    window: { value: 14, unit: "day" },
    timezone: "Europe/Rome",
    results: [
      {
        breakdown: null,
        steps: funnelSteps.map(([event, label, count], step) => ({
          step,
          event,
          label,
          count,
          conversion_rate: count / first,
          step_conversion_rate: step === 0 ? 1 : count / funnelSteps[step - 1][2],
          drop_off: step === 0 ? 0 : funnelSteps[step - 1][2] - count,
          avg_time_to_convert: step === 0 ? null : 3600 * step * 5,
          median_time_to_convert: step === 0 ? null : 3600 * step * 3,
        })),
      },
    ],
    meta,
  };
}

const QUERIES: Record<string, Record<string, unknown>> = {
  ins_dau: {
    kind: "trends",
    series: [{ event: "$pageview", math: "dau" }],
    date_range: { from: "-30d" },
    viz: { type: "area" },
  },
  ins_signups: {
    kind: "trends",
    series: [{ event: "signup_completed" }, { event: "purchase" }],
    date_range: { from: "-30d" },
    viz: { type: "bar" },
  },
  ...Object.fromEntries(
    (["pie", "donut", "treemap", "bar_list", "gauge"] as const).map((type) => [
      `ins_share_${type}`,
      {
        kind: "trends",
        series: [{ event: "$pageview" }],
        date_range: { from: "-30d" },
        breakdown: { type: "event", prop: "$geoip_country_code" },
        viz:
          type === "gauge"
            ? {
                type,
                target: 60_000,
                bands: [
                  { to: 20_000, tone: "bad" },
                  { to: 45_000, tone: "warn" },
                  { to: 100_000, tone: "good" },
                ],
              }
            : { type },
      },
    ]),
  ),
  ins_funnel: {
    kind: "funnel",
    series: funnelSteps.map(([event, label]) => ({ event, label })),
    date_range: { from: "-30d" },
  },
  ins_retention: {
    kind: "retention",
    series: [{ event: "signup_completed" }, { event: "$pageview" }],
    date_range: { from: "-90d" },
  },
  ins_heat: {
    kind: "time_heatmap",
    series: [{ event: "$any", math: "total" }],
    date_range: { from: "-28d" },
    time_heatmap: {
      axes: "weekday_hour",
      segments: [
        { key: "all", label: "All traffic" },
        { key: "bots", label: "Bots", bots: "only" },
      ],
    },
  },
  ins_cal: {
    kind: "time_heatmap",
    series: [{ event: "signup_completed", math: "total" }],
    date_range: { from: "-180d" },
    time_heatmap: { axes: "calendar" },
  },
  ins_plans: {
    kind: "sql",
    dialect: "ketql",
    query:
      "SELECT user.properties.plan AS plan, count() AS purchases\nFROM events\nWHERE event = 'purchase' AND timestamp >= {date_from}\nGROUP BY plan\nORDER BY purchases DESC",
    viz: { type: "bar", x: "plan", y: ["purchases"] },
  },
  ins_revenue: {
    kind: "sql",
    dialect: "ketql",
    query: "SELECT sum(properties.amount) AS revenue FROM events WHERE event = 'purchase'",
    viz: { type: "table" },
  },
};

const NAMES: Record<string, [string, string | null, number]> = {
  ins_dau: ["Daily active users", "Unique users with a pageview per day", 42],
  ins_signups: ["Signups and purchases", null, 180],
  ins_share_pie: ["Pageviews by country", null, 300],
  ins_share_donut: ["Pageviews by country (donut)", null, 310],
  ins_share_treemap: ["Pageviews by country (treemap)", null, 320],
  ins_share_bar_list: ["Top countries", null, 330],
  ins_share_gauge: ["Pageviews vs target", null, 340],
  ins_funnel: ["Pricing → purchase funnel", "Where visitors drop off on the way to paying", 1440],
  ins_retention: ["Week-1 retention", "Users who come back after signing up", 4300],
  ins_heat: ["When traffic arrives", null, 300],
  ins_cal: ["Signups per day", null, 700],
  ins_plans: ["Purchases by plan", "KetQL over the events view", 9000],
  ins_revenue: ["Revenue (30 days)", null, 20_000],
};

export const insightRows = Object.entries(QUERIES).map(([id, query]) => ({
  id,
  project_id: "prj_app",
  name: NAMES[id][0],
  description: NAMES[id][1],
  query,
  view_name: id === "ins_plans" ? "purchases_by_plan" : null,
  created_by: "mem_1",
  created_at: ago(NAMES[id][2] + 600),
  updated_at: ago(NAMES[id][2]),
}));
const insight = (id: string) => insightRows.find((i) => i.id === id);

const HEAT_BY_AXES: Record<string, unknown> = {
  weekday_hour: HEAT.punchCard,
  monthday_hour: HEAT.monthday,
  date_hour: HEAT.dateHour,
  calendar: HEAT.calendar,
};

function query(input: Record<string, unknown>) {
  if (input.kind === "funnel") return funnel();
  if (input.kind === "time_heatmap")
    return HEAT_BY_AXES[String((input.time_heatmap as { axes?: string })?.axes)] ?? HEAT.punchCard;
  return trends(input);
}

function run(input: Record<string, unknown>) {
  if (input.id === "ins_plans")
    return {
      columns: [
        { name: "plan", type: "String" },
        { name: "purchases", type: "UInt64" },
      ],
      rows: [
        ["pro", 612],
        ["team", 344],
        ["starter", 151],
        ["enterprise", 56],
      ],
      sql: "SELECT …",
      meta: { query_ms: 38, rows_read: 1_163, cached: false },
    };
  return {
    columns: [{ name: "revenue", type: "Float64" }],
    rows: [[48_210.5]],
    sql: "SELECT …",
    meta: { query_ms: 22, rows_read: 1_163, cached: true },
  };
}

const tiles = [
  { id: "t_dau_n", type: "stat", insight_id: "ins_dau", title: "Daily active users", w: 3, h: 1 },
  { id: "t_sig_n", type: "stat", insight_id: "ins_signups", title: "Signups", w: 3, h: 1 },
  { id: "t_conv", type: "stat", insight_id: "ins_funnel", title: "Pricing → purchase", w: 3, h: 1 },
  { id: "t_rev", type: "stat", insight_id: "ins_revenue", title: "Revenue (EUR)", w: 3, h: 1 },
  { id: "t_dau", type: "insight", insight_id: "ins_dau", w: 8, h: 3 },
  {
    id: "t_note",
    type: "text",
    title: "How to read this",
    text: "Numbers follow the **time range** at the top.\n\n- DAU counts users with at least one pageview\n- Conversion is pricing → purchase within 14 days\n- Revenue is gross, before refunds",
    w: 4,
    h: 3,
  },
  { id: "t_funnel", type: "insight", insight_id: "ins_funnel", w: 6, h: 3 },
  { id: "t_plans", type: "insight", insight_id: "ins_plans", w: 6, h: 3 },
  { id: "t_sig", type: "insight", insight_id: "ins_signups", w: 12, h: 3 },
];

const shareTiles: typeof tiles = [
  { id: "t_pie", type: "insight", insight_id: "ins_share_pie", w: 4, h: 3 },
  { id: "t_donut", type: "insight", insight_id: "ins_share_donut", w: 4, h: 3 },
  { id: "t_gauge", type: "insight", insight_id: "ins_share_gauge", w: 4, h: 3 },
  { id: "t_treemap", type: "insight", insight_id: "ins_share_treemap", w: 6, h: 3 },
  { id: "t_bar_list", type: "insight", insight_id: "ins_share_bar_list", w: 6, h: 3 },
];

const heatTiles: typeof tiles = [
  { id: "t_peak", type: "stat", insight_id: "ins_heat", title: "Busiest hour", w: 3, h: 1 },
  { id: "t_dau_n", type: "stat", insight_id: "ins_dau", title: "Daily active users", w: 3, h: 1 },
  { id: "t_heat", type: "insight", insight_id: "ins_heat", w: 8, h: 3 },
  { id: "t_heat_narrow", type: "insight", insight_id: "ins_heat", title: "Narrow", w: 4, h: 3 },
  { id: "t_cal", type: "insight", insight_id: "ins_cal", w: 12, h: 3 },
];

export const dashboardRows = [
  {
    id: "dsh_growth",
    project_id: "prj_app",
    name: "Growth review",
    description: "The weekly numbers: activity, conversion and revenue",
    tiles,
    variables: { range: "30d", interval: "day" },
    created_by: "mem_1",
    created_at: ago(30_000),
    updated_at: ago(55),
  },
  {
    id: "dsh_onboarding",
    project_id: "prj_app",
    name: "Onboarding",
    description: null,
    tiles: tiles.slice(0, 3),
    variables: { range: "7d" },
    created_by: "mem_1",
    created_at: ago(90_000),
    updated_at: ago(2_900),
  },
  {
    id: "dsh_empty",
    project_id: "prj_app",
    name: "Release 4.2 launch — a very long dashboard name to see how the title wraps",
    description: null,
    tiles: [],
    variables: {},
    created_by: "mem_1",
    created_at: ago(200),
    updated_at: ago(200),
  },
  {
    id: "dsh_shares",
    project_id: "prj_app",
    name: "Traffic mix",
    description: null,
    tiles: shareTiles,
    variables: { range: "30d" },
    created_by: "mem_1",
    created_at: ago(9_000),
    updated_at: ago(120),
  },
  {
    id: "dsh_traffic",
    project_id: "prj_app",
    name: "Traffic",
    description: null,
    tiles: heatTiles,
    variables: { range: "30d" },
    created_by: "mem_1",
    created_at: ago(30_000),
    updated_at: ago(30),
  },
];

const vocab: Record<string, Fixture> = {
  "events.list_definitions": {
    definitions: funnelSteps.map(([name]) => ({ name })),
    next: null,
  },
  "events.list_properties": { properties: [{ key: "$os" }, { key: "plan" }], next: null },
  "cohorts.list": { cohorts: [{ id: "coh_1", name: "Power users" }], next: null },
  "groups.list_types": { group_types: [] },
  "insights.cache_stats": { nodes: [] },
};

export const insightsOps: Record<string, Fixture> = {
  ...vocab,
  "insights.list": (input: Record<string, unknown>) => ({
    insights: input.kind ? insightRows.filter((i) => i.query.kind === input.kind) : insightRows,
  }),
  "insights.get": (input: Record<string, unknown>) => insight(String(input.id)),
  "insights.query": query,
  "insights.run": run,
  "dashboards.list": { dashboards: dashboardRows, next: null },
  "dashboards.get": (input: Record<string, unknown>) =>
    dashboardRows.find((d) => d.id === input.id),
};

const sqlOps: Record<string, Fixture> = {
  ...insightsOps,
  "sql.schema": {
    views: [
      {
        name: "events",
        columns: [
          { name: "event", type: "LowCardinality(String)" },
          { name: "timestamp", type: "DateTime64(3)" },
          { name: "user_id", type: "String" },
          { name: "properties", type: "JSON" },
        ],
      },
      {
        name: "sessions",
        columns: [
          { name: "session_id", type: "String" },
          { name: "duration_s", type: "UInt32" },
        ],
      },
      { name: "users", columns: [{ name: "user_id", type: "String" }] },
    ],
    properties: [
      { scope: "event", key: "amount", type: "Float64" },
      { scope: "user", key: "plan", type: "String" },
    ],
  },
  "sql.history": {
    runs: [
      ["SELECT event, count() FROM events GROUP BY event", "ok", 812, 41],
      ["SELECT * FROM sessions WHERE duration_s > 600", "ok", 120, 18],
      ["SELECT plan FROM users WHERE", "error", null, 5],
    ].map(([query, status, rows, ms], i) => ({
      id: `sqh_${i}`,
      query,
      dialect: "ketql",
      status,
      error_code: status === "error" ? "invalid_input" : null,
      duration_ms: ms,
      rows,
      ran_at: ago(10 + i * 70),
    })),
    next: null,
  },
};

const empty = {
  ...vocab,
  "insights.list": { insights: [] },
  "dashboards.list": { dashboards: [], next: null },
};

/** `me` with `pii:read` everywhere (the SQL editor needs it; it is a role permission, not an Op's). */
function withPii(me: unknown) {
  const m = structuredClone(me) as {
    orgs: { permissions: string[]; projects: { permissions: string[] }[] }[];
  };
  for (const o of m.orgs) {
    o.permissions.push("pii:read");
    for (const p of o.projects) p.permissions.push("pii:read");
  }
  return m;
}

// SQL result charts (15 §4): one fixture result per chart type, the viz restored from the editor draft
const col = (name: string, type: string) => ({ name, type });
const sqlResult = (columns: { name: string; type: string }[], rows: unknown[][]) => ({
  columns,
  rows,
  sql: "SELECT …",
  meta: { query_id: "q1", query_ms: 22, rows_read: 5460, bytes_read: 180_403 },
});
const EVENTS = [
  ["$pageview", 4111, 1890],
  ["item_viewed", 653, 412],
  ["add_to_cart", 242, 198],
  ["signup_completed", 200, 200],
  ["checkout_started", 152, 140],
  ["purchase_completed", 102, 97],
];
const byEvent = sqlResult(
  [col("event", "String"), col("n", "UInt64"), col("users", "UInt64")],
  EVENTS,
);
const OS = ["ios", "android", "web"];
const daily = sqlResult(
  [col("day", "Date"), col("os", "String"), col("n", "UInt64")],
  Array.from({ length: 14 }, (_, d) =>
    OS.map((os, k) => [
      new Date((now() - (13 - d) * DAY) * 1000).toISOString().slice(0, 10),
      os,
      wave(d + k * 3, 400 - k * 110, 60 - k * 15),
    ]),
  ).flat(),
);
const COUNTRIES = ["IT", "DE", "FR", "US", "GB", "ES"];
const grid = sqlResult(
  [col("os", "String"), col("country", "String"), col("n", "UInt64")],
  OS.flatMap((os, k) =>
    COUNTRIES.map((c, i) => [os, c, Math.abs(wave(i * 2 + k, 120 - k * 30, 70))]),
  ),
);
const sizes = sqlResult(
  [
    col("sessions", "Float64"),
    col("revenue", "Float64"),
    col("plan", "String"),
    col("users", "UInt64"),
  ],
  Array.from({ length: 60 }, (_, i) => [
    20 + ((i * 37) % 180),
    Math.round((20 + ((i * 37) % 180)) * (1.4 + (i % 3) * 0.6) + wave(i, 0, 40)),
    ["free", "pro", "team"][i % 3],
    10 + ((i * 13) % 90),
  ]),
);
const stamps = sqlResult(
  [col("timestamp", "DateTime"), col("n", "UInt64")],
  Array.from({ length: 7 * 24 }, (_, i) => {
    const day = Math.floor(i / 24);
    const hour = i % 24;
    const busy = hour >= 8 && hour <= 20 ? 1 : 0.15;
    const weekend = day >= 5 ? 0.5 : 1;
    return [
      new Date(Date.UTC(2026, 2, 2 + day, hour)).toISOString().slice(0, 19).replace("T", " "),
      Math.round((40 + wave(i, 30, 25)) * busy * weekend),
    ];
  }),
);
const single = sqlResult([col("revenue", "Float64"), col("target", "Float64")], [[8420, 10000]]);
const CHARTS: [string, unknown, Record<string, unknown>][] = [
  ["line", daily, { type: "line", x: "day", y: ["n"], split: "os" }],
  ["area-stacked", daily, { type: "area", x: "day", y: ["n"], split: "os", stacked: true }],
  ["bar", byEvent, { type: "bar", x: "event", y: ["n", "users"] }],
  ["bar-stacked", daily, { type: "bar", x: "day", y: ["n"], split: "os", stacked: true }],
  ["bar-horizontal", byEvent, { type: "bar", x: "event", y: ["n", "users"], horizontal: true }],
  ["bar-list", byEvent, { type: "bar_list", x: "event", y: ["n"] }],
  ["pie", byEvent, { type: "pie", x: "event", y: ["n"] }],
  ["donut", byEvent, { type: "donut", x: "event", y: ["n"] }],
  [
    "scatter",
    sizes,
    { type: "scatter", x: "sessions", y: ["revenue"], split: "plan", size: "users" },
  ],
  ["number", daily, { type: "number", x: "day", y: ["n"] }],
  ["gauge", single, { type: "gauge", y: ["revenue"], max: 10000, format: "currency" }],
  ["heatmap", grid, { type: "heatmap", x: "country", split: "os", y: ["n"] }],
  ["time-heatmap", stamps, { type: "time_heatmap", x: "timestamp", y: ["n"] }],
  ["treemap", grid, { type: "treemap", x: "country", split: "os", y: ["n"] }],
];

const BASE = "/acme/app/production";
export const sqlChartShots = (me: unknown): Shot[] =>
  CHARTS.map(([name, result, viz]) => ({
    area: "insights",
    name: `sql-chart-${name}`,
    route: `${BASE}/sql`,
    ops: { ...sqlOps, "sql.query": result },
    me: withPii(me),
    widths: [1280],
    storage: {
      "ket:sql:draft:env_production": JSON.stringify({ query: "SELECT …", dialect: "ketql", viz }),
    },
    play: async (page) => {
      await page.getByRole("button", { name: /^Run/ }).first().click();
      await page.getByRole("tab", { name: "Chart" }).click();
      // the result panel grows after the run: room for all of it in the shot
      await page.setViewportSize({ width: 1280, height: 1800 });
      await page.waitForTimeout(800);
    },
  }));

// inline query help (15 §8.1): an Optimize proposal as a diff, and an explanation by line ranges
const ASSIST_QUERY = [
  "SELECT *",
  "FROM (SELECT * FROM events)",
  "WHERE event = 'signup'",
  "  AND timestamp >= now() - INTERVAL 7 DAY",
].join("\n");
const assistAnswer = (over: Record<string, unknown>) => ({
  task: "optimize",
  target: "editor",
  status: "ok",
  query: [
    "SELECT timestamp, user_id",
    "FROM events",
    "WHERE timestamp >= now() - INTERVAL 7 DAY",
    "  AND event = 'signup'",
  ].join("\n"),
  dialect: "ketql",
  state: null,
  sql: "SELECT …",
  summary: "Filters on timestamp first and reads two columns instead of every column.",
  explanation: [],
  confidence: 0.86,
  validated: true,
  repaired: false,
  errors: [],
  estimate: { rows: 81920, marks: 10, parts: 2 },
  baseline_estimate: { rows: 9_000_000, marks: 1100, parts: 12 },
  escalation: null,
  handoff: null,
  cost_micros: 310,
  ...over,
});
export const sqlAssistShots = (me: unknown): Shot[] =>
  (
    [
      ["sql-assist-optimize", "Optimize", assistAnswer({})],
      [
        "sql-assist-explain",
        "Explain",
        assistAnswer({
          task: "explain",
          query: null,
          estimate: null,
          baseline_estimate: null,
          summary: "Recent signups, every column.",
          explanation: [
            {
              from_line: 1,
              to_line: 2,
              text: "Reads every column of every event through a subquery.",
            },
            { from_line: 3, to_line: 4, text: "Keeps signups from the last 7 days." },
          ],
        }),
      ],
    ] as const
  ).map(([name, item, answer]) => ({
    area: "insights",
    name,
    route: `${BASE}/sql`,
    ops: { ...sqlOps, "sql.assist": answer },
    me: withPii(me),
    storage: {
      "ket:sql:draft:env_production": JSON.stringify({ query: ASSIST_QUERY, dialect: "ketql" }),
    },
    play: async (page) => {
      await page.getByRole("button", { name: "Assist" }).click();
      await page.getByRole("menuitem", { name: item }).click();
      await page.getByRole("button", { name: "Dismiss" }).waitFor();
    },
  }));

export const insightShots = (me: unknown): Shot[] => [
  { area: "insights", name: "list", route: `${BASE}/insights`, ops: insightsOps },
  { area: "insights", name: "list-empty", route: `${BASE}/insights`, ops: empty },
  {
    area: "insights",
    name: "builder-trends",
    route: `${BASE}/insights/new?kind=trends`,
    ops: insightsOps,
  },
  {
    area: "insights",
    name: "saved-funnel",
    route: `${BASE}/insights/ins_funnel`,
    ops: insightsOps,
  },
  {
    area: "insights",
    name: "builder-time-heatmap",
    route: `${BASE}/insights/new?kind=time_heatmap`,
    ops: insightsOps,
  },
  {
    area: "insights",
    name: "saved-time-heatmap",
    route: `${BASE}/insights/ins_heat`,
    ops: insightsOps,
    play: async (page) => {
      // the tooltip of a busy cell (Monday afternoon)
      const cell = page.getByRole("gridcell", { name: /^Mon (3:00\sPM|15:00)/ });
      await cell.hover();
      await page.waitForTimeout(200);
    },
  },
  {
    area: "insights",
    name: "dashboard-time-heatmap",
    route: `${BASE}/dashboards/dsh_traffic`,
    ops: insightsOps,
  },
  {
    area: "insights",
    name: "saved-trends",
    route: `${BASE}/insights/ins_signups`,
    ops: insightsOps,
  },
  ...(["pie", "donut", "treemap", "bar_list", "gauge"] as const).map((type) => ({
    area: "insights",
    name: `share-${type}`,
    route: `${BASE}/insights/ins_share_${type}`,
    ops: insightsOps,
  })),
  {
    area: "insights",
    name: "dashboard-shares",
    route: `${BASE}/dashboards/dsh_shares`,
    ops: insightsOps,
  },
  { area: "insights", name: "dashboards", route: `${BASE}/dashboards`, ops: insightsOps },
  { area: "insights", name: "dashboards-empty", route: `${BASE}/dashboards`, ops: empty },
  {
    area: "insights",
    name: "dashboard",
    route: `${BASE}/dashboards/dsh_growth`,
    ops: insightsOps,
  },
  {
    area: "export",
    name: "dashboard-menu",
    route: `${BASE}/dashboards/dsh_growth`,
    ops: insightsOps,
    clicks: ["More dashboard actions"],
    widths: [1280],
  },
  {
    area: "export",
    name: "dashboard-export-toast",
    route: `${BASE}/dashboards/dsh_growth`,
    ops: {
      ...insightsOps,
      "dashboards.export": {
        status: "running",
        export_id: "exr_1",
        name: "Growth.xlsx",
        content_type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        tiles: 6,
        hidden: [],
      },
      "exports.get_adhoc": { id: "exr_1", status: "succeeded" },
      "exports.download": { url: "https://ket.example.com/api/v1/objects/x" },
    },
    clicks: ["More dashboard actions"],
    widths: [1280],
    play: async (page) => {
      await page.getByRole("menuitem", { name: "Export XLSX" }).click();
      await page.getByText("Export ready").waitFor();
    },
  },
  {
    area: "insights",
    name: "dashboard-empty",
    route: `${BASE}/dashboards/dsh_empty`,
    ops: insightsOps,
  },
  { area: "insights", name: "sql", route: `${BASE}/sql`, ops: sqlOps, me: withPii(me) },
  {
    area: "insights",
    name: "sql-saved",
    route: `${BASE}/sql?insight=ins_plans`,
    ops: sqlOps,
    me: withPii(me),
  },
  ...sqlChartShots(me),
  ...sqlAssistShots(me),
  ...builderShots(me),
  ...exportShots(me),
  ...sqlHelperShots(me),
];

// The Builder tab on /sql (15 §7.7): the default state, a busier one with a nested group, a chip editor open, and a
// query that does not fit
const perDay = sqlResult(
  [col("day", "DateTime"), col("count", "UInt64")],
  Array.from({ length: 7 }, (_, d) => [
    new Date((now() - (6 - d) * DAY) * 1000).toISOString().slice(0, 10),
    wave(d, 900, 160),
  ]),
);
const byCountry = sqlResult(
  [col("country", "String"), col("count", "UInt64"), col("Buyers", "UInt64")],
  COUNTRIES.map((c, i) => [c, 1200 - i * 170, 410 - i * 55]),
);
const builderOps = (result: unknown): Record<string, Fixture> => ({
  ...sqlOps,
  "sql.schema": {
    ...(sqlOps["sql.schema"] as object),
    cohorts: [{ id: "coh_01jdcpowerusers0000000000", name: "Power users" }],
  },
  "sql.build": (input: Record<string, unknown>) => ({
    query: "SELECT toStartOfDay(events.timestamp) AS day, count() AS count\nFROM events\nLIMIT 100",
    state: input.state,
    sql: "SELECT …",
    params: {},
    referenced_views: ["events"],
    relations: [
      {
        id: "events.user",
        name: "user",
        label: "their user",
        kind: "sugar",
        to: "users",
        key: null,
      },
      {
        id: "events.session",
        name: "session",
        label: "their session",
        kind: "sugar",
        to: "sessions",
        key: null,
      },
    ],
  }),
  "sql.estimate": { rows: 1200, marks: 4, parts: 2 },
  "sql.query": result,
  "sql.unbuild": {
    fits: false,
    state: null,
    reasons: [{ message: "Uses a window function", line: 1, column: 15, position: 14 }],
  },
});
const draft = (builder: unknown) => ({
  "ket:sql:draft:env_production": JSON.stringify({
    query: "",
    dialect: "ketql",
    mode: "builder",
    builder,
  }),
});
const busy = {
  source: "events",
  joins: [{ relation: "events.user" }],
  filters: {
    all: [
      { ref: "events.timestamp", op: "in_last", value: { n: 30, unit: "day" } },
      { ref: "events.event", op: "eq", value: "purchase" },
      {
        any: [
          { ref: "user", op: "in_cohort", value: "coh_01jdcpowerusers0000000000" },
          { ref: "user.properties.plan", op: "in", value: ["pro", "team"] },
        ],
      },
    ],
  },
  summarize: {
    measures: [{ fn: "count" }, { fn: "uniq", ref: "events.user_id", as: "Buyers" }],
    group_by: [{ ref: "user.properties.country" }],
    having: [{ ref: "Buyers", op: "gt", value: 10 }],
  },
  sort: [{ ref: "Buyers", dir: "desc" }],
  limit: 100,
};
const fresh = {
  source: "events",
  filters: { all: [{ ref: "events.timestamp", op: "in_last", value: { n: 7, unit: "day" } }] },
  summarize: { measures: [{ fn: "count" }], bucket: { ref: "events.timestamp", unit: "day" } },
  sort: [{ ref: "day", dir: "asc" }],
  limit: 100,
};
const builderShots = (me: unknown): Shot[] => [
  {
    area: "insights",
    name: "sql-builder",
    route: `${BASE}/sql`,
    ops: builderOps(perDay),
    me: withPii(me),
    storage: draft(fresh),
    play: async (page) => {
      await page.getByText("Preview: 7 rows").waitFor({ state: "attached" });
      await page.waitForTimeout(600);
    },
  },
  {
    area: "insights",
    name: "sql-builder-busy",
    route: `${BASE}/sql`,
    ops: builderOps(byCountry),
    me: withPii(me),
    storage: draft(busy),
    play: async (page) => {
      await page.getByText("Preview: 6 rows").waitFor({ state: "attached" });
      await page.waitForTimeout(600);
    },
  },
  {
    area: "insights",
    name: "sql-builder-chip",
    route: `${BASE}/sql`,
    ops: builderOps(byCountry),
    me: withPii(me),
    storage: draft(busy),
    widths: [1280],
    play: async (page) => {
      await page
        .getByRole("button", { name: "user.plan is one of pro, team", exact: true })
        .click();
      await page.waitForTimeout(400);
    },
  },
  {
    area: "insights",
    name: "sql-builder-not-fit",
    route: `${BASE}/sql`,
    ops: builderOps(byCountry),
    me: withPii(me),
    widths: [1280],
    storage: {
      "ket:sql:draft:env_production": JSON.stringify({
        query: "SELECT event, row_number() OVER (ORDER BY timestamp) AS n\nFROM events",
        dialect: "ketql",
      }),
    },
    play: async (page) => {
      await page.getByRole("tab", { name: "Builder", exact: true }).click();
      await page.getByText("This query can't be shown in the builder").waitFor();
    },
  },
];

/** The Export menu, its options dialog per format and the tile submenu (15 §6.10). */
const exportShots = (me: unknown): Shot[] => {
  const options = (format?: string) => async (page: import("@playwright/test").Page) => {
    await page.getByRole("button", { name: "Export", exact: true }).first().click();
    await page.getByRole("menuitem", { name: /Export options/ }).click();
    const dialog = page.getByRole("dialog");
    if (format) await dialog.getByRole("button", { name: format, exact: true }).click();
    await page.waitForTimeout(300);
  };
  const shot = (name: string, route: string, play: Shot["play"], extra: Partial<Shot> = {}) => ({
    area: "export",
    name,
    route,
    ops: insightsOps,
    widths: [1280, 768],
    play,
    ...extra,
  });
  return [
    shot("menu", `${BASE}/insights/ins_signups`, async (page) => {
      await page.getByRole("button", { name: "Export", exact: true }).first().click();
      await page.getByRole("menu").waitFor();
    }),
    shot("dialog-csv", `${BASE}/insights/ins_signups`, options("CSV")),
    shot("dialog-png", `${BASE}/insights/ins_signups`, options("PNG")),
    shot("dialog-pdf", `${BASE}/insights/ins_signups`, options("PDF")),
    shot("dialog-xlsx", `${BASE}/insights/ins_funnel`, options("XLSX")),
    shot("tile-submenu", `${BASE}/dashboards/dsh_growth`, async (page) => {
      await page
        .getByRole("button", { name: /^Actions for/ })
        .first()
        .click();
      await page.getByRole("menuitem", { name: "Export" }).hover();
      await page.waitForTimeout(400);
    }),
    shot(
      "sql",
      `${BASE}/sql?insight=ins_plans`,
      async (page) => {
        await page.getByRole("button", { name: "Export", exact: true }).first().click();
        await page.getByRole("menu").waitFor();
      },
      { ops: sqlOps, me: withPii(me) },
    ),
  ];
};

// the agent helper on /sql (15 §8.2): the side panel open on a run whose workspace_propose card is a diff against
// the editor (SQL tab) or row changes against the builder (Builder tab)
const helperRun = (id: string, title: string) => ({
  id,
  env_id: "env_production",
  member_id: "mem_1",
  status: "awaiting_approval",
  mode: "ask",
  plan_first: false,
  model_mode: "smart",
  model_alias: "ket.agent.smart",
  title,
  last_seq: 4,
  turns: 1,
  tool_calls: 1,
  input_tokens: 4200,
  output_tokens: 160,
  cache_read_tokens: 0,
  cost_micros: 9_800,
  budget_micros: 2_000_000,
  shared: false,
  pending: null,
  error: null,
  inserted_at: "2026-12-02T10:00:00Z",
  updated_at: "2026-12-02T10:01:00Z",
  completed_at: null,
});
const helperEvents = (prompt: string, input: Record<string, unknown>) => {
  const at = Date.parse("2026-12-02T10:00:00Z");
  const card = {
    proposal_id: "wsp_1",
    call_id: "c1",
    kind: "workspace",
    op: "workspace.propose",
    input,
    risk: "read",
    policy: "card",
    dry_run: null,
    undo: "none",
    status: "pending",
  };
  return [
    { seq: 1, at, type: "msg.user", payload: { text: prompt } },
    {
      seq: 2,
      at: at + 4000,
      type: "tool.start",
      payload: { call_id: "c1", tool: "workspace_propose", input, turn: 1, risk: "read" },
    },
    { seq: 3, at: at + 4100, type: "proposal.created", payload: { proposal: card, turn: 1 } },
    { seq: 4, at: at + 4200, type: "run.status", payload: { status: "awaiting_approval" } },
  ];
};
const helperOps = (run: ReturnType<typeof helperRun>, events: unknown[]) => ({
  "agent.settings_get": {
    smart: { alias: "ket.agent.smart", source: "default", effort: "medium", available: true },
    fast: { alias: "ket.agent.fast", source: "default", effort: "low", available: true },
    small: { alias: "ket.agent.small", source: "default", effort: "low", available: true },
  },
  "agent.runs_get": run,
  "agent.events_list": (i: Record<string, unknown>) => ({
    run,
    events: Number(i.after_seq ?? 0) > 0 ? [] : events,
    last_seq: 4,
  }),
});
const sqlHelperShots = (me: unknown): Shot[] => [
  {
    area: "insights",
    name: "sql-helper-editor",
    route: `${BASE}/sql`,
    ops: {
      ...sqlOps,
      ...helperOps(
        helperRun("agr_sqlh", "Signups, two columns"),
        helperEvents("Only the columns I need, and filter on time first", {
          text: [
            "SELECT timestamp, user_id",
            "FROM events",
            "WHERE timestamp >= now() - INTERVAL 7 DAY",
            "  AND event = 'signup'",
          ].join("\n"),
          dialect: "ketql",
          summary: "Reads two columns and filters on timestamp first",
        }),
      ),
    },
    me: withPii(me),
    widths: [1280, 768],
    storage: {
      "ket:agent:open": "1",
      "ket:agent:run:env_production": "agr_sqlh",
      "ket:sql:draft:env_production": JSON.stringify({ query: ASSIST_QUERY, dialect: "ketql" }),
    },
    waitFor: "Accept into editor",
  },
  {
    area: "insights",
    name: "sql-helper-builder",
    route: `${BASE}/sql`,
    ops: {
      ...builderOps(perDay),
      ...helperOps(
        helperRun("agr_sqlb", "Purchases by country"),
        helperEvents("Only purchases, by the user's country", {
          state: { ...busy, filters: { all: busy.filters.all.slice(0, 2) } },
          query: "SELECT …",
          summary: "Purchases in the last 30 days per country",
        }),
      ),
    },
    me: withPii(me),
    widths: [1280],
    storage: {
      "ket:agent:open": "1",
      "ket:agent:run:env_production": "agr_sqlb",
      ...draft(fresh),
    },
    waitFor: "Accept into builder",
  },
];
