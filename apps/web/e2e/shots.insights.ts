// Screenshot fixtures of the insights area (insights list, builder, dashboards, SQL editor): a project with saved
// trends, funnel, retention and SQL insights and a growth dashboard. Deterministic (no randomness).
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

function trends(input: Record<string, unknown>) {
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
  ins_funnel: ["Pricing → purchase funnel", "Where visitors drop off on the way to paying", 1440],
  ins_retention: ["Week-1 retention", "Users who come back after signing up", 4300],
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

function query(input: Record<string, unknown>) {
  if (input.kind === "funnel") return funnel();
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

const BASE = "/acme/app/production";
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
    name: "saved-trends",
    route: `${BASE}/insights/ins_signups`,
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
];
