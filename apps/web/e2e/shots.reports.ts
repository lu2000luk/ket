// Screenshot fixtures of scheduled reports (#157): a weekly growth report with frozen runs (trends, SQL stat and
// table, funnel and text tiles, a validated AI summary), a paused one, a failed one and the public share page.
// Deterministic: values come from fixed waves, times from "now".
import { mockError } from "@ket/api/mock";
import type { Fixture, Shot } from "./shots.manifest";

const DAY = 86_400_000;
const ago = (mins: number) => new Date(Date.now() - mins * 60_000).toISOString();
const ahead = (mins: number) => new Date(Date.now() + mins * 60_000).toISOString();
const wave = (i: number, base: number, amp: number) =>
  Math.round(base + amp * Math.sin(i / 1.7) + (amp / 3) * Math.cos(i / 0.8));
const midnight = Math.floor(Date.now() / DAY) * DAY;
const weekStart = midnight - 8 * DAY;

const series = (base: number, amp: number, shift = 0) =>
  Array.from({ length: 7 }, (_, i) => {
    const ts = weekStart + i * DAY;
    return { bucket: new Date(ts).toISOString(), ts: ts / 1000, value: wave(i + shift, base, amp) };
  });
const total = (d: { value: number }[]) => d.reduce((a, p) => a + p.value, 0);

const signups = series(420, 90);
const signupsPrev = series(370, 80, 3);
const views = series(6100, 900, 1);

const TILES = [
  {
    id: "t_stat_users",
    type: "stat",
    title: "Weekly active users",
    insight_id: "ins_wau",
    insight_name: "Weekly active users",
    kind: "trends",
    w: 3,
    h: 1,
    result: {
      kind: "trends",
      interval: "day",
      timezone: "Europe/Rome",
      series: [
        { series: 0, label: "$pageview", breakdown: null, total: 18_422, data: series(2600, 300) },
      ],
      compare: [
        {
          series: 0,
          label: "$pageview",
          breakdown: null,
          total: 16_910,
          data: series(2400, 280, 2),
        },
      ],
      formula: null,
    },
  },
  {
    id: "t_stat_signups",
    type: "stat",
    title: "Signups",
    insight_id: "ins_signups",
    insight_name: "Signups",
    kind: "trends",
    w: 3,
    h: 1,
    result: {
      kind: "trends",
      interval: "day",
      timezone: "Europe/Rome",
      series: [
        {
          series: 0,
          label: "signup_completed",
          breakdown: null,
          total: total(signups),
          data: signups,
        },
      ],
      compare: [
        {
          series: 0,
          label: "signup_completed",
          breakdown: null,
          total: total(signupsPrev),
          data: signupsPrev,
        },
      ],
      formula: null,
    },
  },
  {
    id: "t_stat_orders",
    type: "stat",
    title: "Orders",
    insight_id: "ins_orders",
    insight_name: "Orders",
    kind: "sql",
    w: 3,
    h: 1,
    result: { columns: [{ name: "orders", type: "UInt64" }], rows: [[1_284]], sql: "", meta: {} },
  },
  {
    id: "t_stat_rev",
    type: "stat",
    title: "Checkout conversion",
    insight_id: "ins_funnel",
    insight_name: "Checkout funnel",
    kind: "funnel",
    w: 3,
    h: 1,
    result: {
      kind: "funnel",
      results: [
        {
          steps: [
            { step: 0, label: "checkout_started", count: 1874, conversion_rate: 1 },
            { step: 1, label: "payment_entered", count: 1402, conversion_rate: 0.748 },
            { step: 2, label: "purchase", count: 1210, conversion_rate: 0.646 },
          ],
        },
      ],
    },
  },
  {
    id: "t_trend",
    type: "insight",
    title: "Signups by day",
    insight_id: "ins_signups",
    insight_name: "Signups",
    kind: "trends",
    w: 8,
    h: 3,
    result: {
      kind: "trends",
      interval: "day",
      timezone: "Europe/Rome",
      series: [
        {
          series: 0,
          label: "signup_completed",
          breakdown: null,
          total: total(signups),
          data: signups,
        },
        {
          series: 1,
          label: "$pageview",
          breakdown: null,
          total: total(views),
          data: views.map((p) => ({ ...p, value: Math.round(p.value / 12) })),
        },
      ],
      compare: null,
      formula: null,
    },
  },
  {
    id: "t_notes",
    type: "text",
    title: "Notes",
    text: "**Launch week.** The pricing page changed on Tuesday; watch checkout conversion against last week.",
    w: 4,
    h: 3,
  },
  {
    id: "t_funnel",
    type: "insight",
    title: "Checkout funnel",
    insight_id: "ins_funnel",
    insight_name: "Checkout funnel",
    kind: "funnel",
    w: 6,
    h: 3,
    result: {
      kind: "funnel",
      results: [
        {
          steps: [
            { step: 0, label: "checkout_started", count: 1874, conversion_rate: 1 },
            { step: 1, label: "payment_entered", count: 1402, conversion_rate: 0.748 },
            { step: 2, label: "purchase", count: 1210, conversion_rate: 0.646 },
          ],
        },
      ],
    },
  },
  {
    id: "t_plans",
    type: "insight",
    title: "Revenue by plan",
    insight_id: "ins_plans",
    insight_name: "Revenue by plan",
    kind: "sql",
    w: 6,
    h: 3,
    viz: { type: "table" },
    result: {
      columns: [
        { name: "plan", type: "String" },
        { name: "customers", type: "UInt64" },
        { name: "mrr_eur", type: "Float64" },
      ],
      rows: [
        ["enterprise", 42, 38_400],
        ["team", 318, 22_260],
        ["pro", 1_204, 18_060],
        ["starter", 2_871, 8_613],
      ],
      sql: "",
      meta: {},
    },
  },
  {
    id: "t_broken",
    type: "insight",
    title: "Refunds (legacy)",
    insight_id: "ins_refunds",
    insight_name: "Refunds (legacy)",
    kind: "sql",
    w: 12,
    h: 2,
    error: { code: "invalid_input", message: "Unknown column refund_reason in table events" },
  },
];

const FACTS = [
  ["Weekly active users", 18_422, null],
  ["Weekly active users: previous period", 16_910, null],
  ["Weekly active users: change", 8.94, "%"],
  ["Signups", total(signups), null],
  ["Signups: previous period", total(signupsPrev), null],
  [
    "Signups: change",
    Math.round(((total(signups) - total(signupsPrev)) / total(signupsPrev)) * 10_000) / 100,
    "%",
  ],
  ["Orders: orders", 1_284, null],
  ["Checkout funnel: conversion", 64.57, "%"],
  ["Checkout funnel: converted", 1_210, null],
  ["Checkout funnel: entered", 1_874, null],
].map(([label, value, unit]) => ({ tile: String(label).split(":")[0], label, value, unit }));

const windowLabel = (() => {
  const s = new Date(weekStart).toISOString().slice(0, 10);
  const e = new Date(weekStart + 6 * DAY).toISOString().slice(0, 10);
  return `week of ${s} to ${e}`;
})();

const NARRATIVE = `**Signups grew ${FACTS[5].value}% week over week** to ${new Intl.NumberFormat("en").format(total(signups))}, while weekly active users rose 8.94% to 18,422.

Checkout converted 64.57% (1,210 of 1,874). Orders reached 1,284.

Watch the legacy refunds tile: it failed to run this week.`;

const FROZEN = {
  report: {
    id: "rpt_weekly",
    name: "Weekly growth",
    description: "Monday review for the growth team",
  },
  ran_at: ago(60 * 26),
  timezone: "Europe/Rome",
  window: {
    from: new Date(weekStart).toISOString(),
    to: new Date(weekStart + 7 * DAY).toISOString(),
    interval: "day",
    label: windowLabel,
  },
  tiles: TILES,
  facts: FACTS,
};

const run = (id: string, mins: number, extra: Record<string, unknown> = {}) => ({
  id,
  report_id: "rpt_weekly",
  env_id: "env_production",
  trigger: "schedule",
  status: "delivered",
  ran_at: ago(mins),
  finished_at: ago(mins - 1),
  window_from: FROZEN.window.from,
  window_to: FROZEN.window.to,
  summary: { tiles: TILES.length, tile_errors: 1, facts: FACTS.length, window: windowLabel },
  narrative: NARRATIVE,
  narrative_status: "validated",
  deliveries: [
    { kind: "email", target: "mem_1, growth@acme.example", status: "sent" },
    { kind: "slack", target: "secret growthSlack", status: "sent" },
    { kind: "webhook", target: "whk_01hx8k2ktz", status: "sent" },
  ],
  error: null,
  shared: false,
  share_expires_at: null,
  ...extra,
});

const RUNS = [
  run("rpr_1", 60 * 26, { shared: true, share_expires_at: ahead(60 * 24 * 29) }),
  run("rpr_2", 60 * 24 * 7 + 60 * 26, { trigger: "manual" }),
  run("rpr_3", 60 * 24 * 14 + 60 * 26, {
    status: "failed",
    error: { message: "a delivery failed" },
    narrative_status: "fallback",
    deliveries: [
      { kind: "email", target: "mem_1, growth@acme.example", status: "sent" },
      {
        kind: "slack",
        target: "secret growthSlack",
        status: "failed",
        error: "secret growthSlack has no value in this environment",
      },
    ],
  }),
  run("rpr_4", 60 * 24 * 21 + 60 * 26),
];

const report = (id: string, name: string, extra: Record<string, unknown> = {}) => ({
  id,
  project_id: "prj_app",
  env_id: "env_production",
  name,
  description: null,
  source: { dashboard: "dsh_growth" },
  schedule: { cron: "0 8 * * 1" },
  params: { window: "week" },
  delivery: [
    { kind: "email", to: ["mem_1", "growth@acme.example"] },
    { kind: "slack", secret: "growthSlack" },
    { kind: "webhook", whk: "whk_01hx8k2ktz" },
  ],
  narrative: true,
  enabled: true,
  created_by: "mem_1",
  next_run_at: ahead(60 * 24 * 5 + 30),
  last_run_at: ago(60 * 26),
  last_run: RUNS[0],
  created_at: ago(60 * 24 * 60),
  updated_at: ago(60 * 24 * 3),
  ...extra,
});

const REPORTS = [
  report("rpt_weekly", "Weekly growth", { description: "Monday review for the growth team" }),
  report("rpt_daily", "Daily KPIs for the leadership channel", {
    source: { insights: ["ins_wau", "ins_signups", "ins_orders"] },
    schedule: { cron: "30 7 * * 1-5", timezone: "America/New_York" },
    params: { range: "24h" },
    delivery: [{ kind: "slack", secret: "leadershipSlack", channel: "C04LEADERS" }],
    narrative: false,
    next_run_at: ahead(60 * 14),
    last_run_at: ago(60 * 10),
    last_run: { ...RUNS[1], ran_at: ago(60 * 10) },
  }),
  report(
    "rpt_monthly",
    "Monthly revenue review with a very long name that keeps going past the column",
    {
      source: { dashboard: "dsh_revenue" },
      schedule: { cron: "0 9 1 * *" },
      params: { window: "month" },
      delivery: [{ kind: "email", to: ["finance@acme.example", "cfo@acme.example", "mem_2"] }],
      last_run: { ...RUNS[2], ran_at: ago(60 * 24 * 24) },
      last_run_at: ago(60 * 24 * 24),
      next_run_at: ahead(60 * 24 * 6),
    },
  ),
  report("rpt_paused", "Holiday traffic", {
    enabled: false,
    schedule: { cron: "0 18 * * *" },
    params: { range: "7d" },
    delivery: [],
    last_run: null,
    last_run_at: null,
  }),
];

const DASHBOARDS = {
  dashboards: [
    {
      id: "dsh_growth",
      project_id: "prj_app",
      name: "Growth",
      description: null,
      tiles: [],
      variables: {},
      created_by: "mem_1",
      created_at: ago(9000),
      updated_at: ago(900),
    },
    {
      id: "dsh_revenue",
      project_id: "prj_app",
      name: "Revenue",
      description: null,
      tiles: [],
      variables: {},
      created_by: "mem_1",
      created_at: ago(9000),
      updated_at: ago(900),
    },
  ],
  next: null,
};

const insight = (id: string, name: string, kind: string) => ({
  id,
  project_id: "prj_app",
  name,
  description: null,
  query: { kind },
  view_name: null,
  created_by: "mem_1",
  created_at: ago(9000),
  updated_at: ago(900),
});
const INSIGHTS = {
  insights: [
    insight("ins_wau", "Weekly active users", "trends"),
    insight("ins_signups", "Signups", "trends"),
    insight("ins_orders", "Orders", "sql"),
  ],
};

export const reportsOps: Record<string, Fixture> = {
  "reports.list": { reports: REPORTS, next: null },
  "reports.get": (input: Record<string, unknown>) =>
    REPORTS.find((r) => r.id === input.id) ?? REPORTS[0],
  "report_runs.list": { runs: RUNS, next: null },
  "report_runs.get": (input: Record<string, unknown>) => ({
    ...(RUNS.find((r) => r.id === input.run_id) ?? RUNS[0]),
    frozen: FROZEN,
  }),
  "report_runs.view": () => ({
    run: {
      id: "rpr_1",
      status: "delivered",
      ran_at: RUNS[0].ran_at,
      narrative: NARRATIVE,
      narrative_status: "validated",
    },
    frozen: FROZEN,
  }),
  "dashboards.list": DASHBOARDS,
  "insights.list": INSIGHTS,
};

const BASE = "/acme/app/production";
export const reportShots: Shot[] = [
  { area: "reports", name: "list", route: `${BASE}/reports`, ops: reportsOps },
  {
    area: "reports",
    name: "list-empty",
    route: `${BASE}/reports`,
    ops: { ...reportsOps, "reports.list": { reports: [], next: null } },
  },
  {
    area: "reports",
    name: "editor",
    route: `${BASE}/reports?new=1`,
    waitFor: "Freeze a dashboard or insights on a schedule and send the numbers.",
    ops: reportsOps,
  },
  { area: "reports", name: "report", route: `${BASE}/reports/rpt_weekly`, ops: reportsOps },
  {
    area: "reports",
    name: "report-no-runs",
    route: `${BASE}/reports/rpt_paused`,
    ops: { ...reportsOps, "report_runs.list": { runs: [], next: null } },
  },
  { area: "reports", name: "run", route: `${BASE}/reports/rpt_weekly/runs/rpr_1`, ops: reportsOps },
  {
    area: "reports",
    name: "run-failed",
    route: `${BASE}/reports/rpt_weekly/runs/rpr_3`,
    ops: reportsOps,
  },
  {
    area: "reports",
    name: "public",
    route: "/s/report/env_production/kQ2x8f0sharetoken",
    ops: reportsOps,
  },
  {
    area: "reports",
    name: "public-gone",
    route: "/s/report/env_production/expiredtoken000",
    waitFor: "This link is not valid",
    ops: {
      "report_runs.view": () => {
        throw mockError("not_found", "not found", { status: 404 });
      },
    },
  },
];
