// Screenshots of the analytics imports (12 §9, roadmap #244 #245): Umami, Matomo and Plausible installs with runs,
// the backfill dialog, the source pickers and what an aggregate-only source shows instead of an empty chart.
import { mockError } from "@ket/api/mock";
import type { Page } from "@playwright/test";
import { peopleOps } from "./people.fixtures";
import { insightsOps } from "./shots.insights";
import { install, run } from "./shots.integrations";
import type { Fixture, Shot } from "./shots.manifest";

const ago = (min: number) => new Date(Date.now() - min * 60_000).toISOString();
const int = (title: string, description?: string, d?: number) => ({
  type: "integer",
  title,
  minimum: 0,
  maximum: 86_400,
  default: d,
  description,
});
const secret = (title: string, description?: string) => ({
  type: "string",
  title,
  writeOnly: true,
  description,
});
const text = (title: string, description?: string, examples?: string[]) => ({
  type: "string",
  title,
  description,
  examples,
});

const kind = (
  id: string,
  title: string,
  description: string,
  required: string[],
  properties: Record<string, unknown>,
) => ({
  kind: id,
  title,
  category: "analytics",
  description,
  capabilities: ["event_source"],
  config_schema: { type: "object", required, properties },
  inbound: null,
  testable: true,
  syncs: true,
  queries: false,
  docs: "docs/guides/ket-as-non-collector.md",
});

const KINDS = [
  kind(
    "umami",
    "Umami",
    "Imports Umami page views, custom events and identified visitors every minute, and history.",
    ["website_id"],
    {
      host: text("Umami URL", undefined, ["https://umami.example.com"]),
      website_id: text("Website id"),
      api_key: secret("API key", "Umami Cloud, or a self-hosted key (`umami_...`)"),
      username: secret("User name", "Self-hosted; a view-only user is enough"),
      password: secret("Password"),
      poll_interval_s: int("Poll every (seconds)", undefined, 60),
      overlap_s: int(
        "Read again (seconds)",
        "How far each poll goes back before the last one, for late events",
        300,
      ),
    },
  ),
  kind(
    "matomo",
    "Matomo",
    "Imports Matomo visits every minute with page views, events, goals and orders, and history.",
    ["url", "site_id", "token_auth"],
    {
      url: text("Matomo URL", undefined, ["https://example.matomo.cloud"]),
      site_id: text("Site id"),
      token_auth: secret("Auth token", "Of a user with view access to the site"),
      event_name: text("Event names", "{category}, {action} and {name} of the Matomo event"),
      aggregate_interval_s: int("Totals every (seconds)", "Only while the Visits Log is off", 900),
    },
  ),
  kind(
    "plausible",
    "Plausible",
    "Imports Plausible's hourly and daily numbers every 15 minutes: web analytics and trends, no users.",
    ["site_id", "api_key"],
    {
      host: text("Plausible URL", undefined, ["https://plausible.example.com"]),
      site_id: text("Site", "The domain as Plausible shows it", ["example.com"]),
      api_key: secret("Stats API key"),
      hourly_breakdowns: {
        type: "boolean",
        title: "Breakdowns by hour",
        default: true,
        description: "Off: breakdowns by day only, half the requests",
      },
      requests_per_hour: int(
        "Requests per hour",
        "Of this API key; Plausible Cloud allows 600 per team",
        540,
      ),
    },
  ),
];

const imported = (id: string, k: string, name: string, o: Record<string, unknown> = {}) =>
  install({
    id,
    project_id: "prj_app",
    env_id: "env_production",
    scope: "environment",
    kind: k,
    name,
    provides: ["event_source"],
    status: "ok",
    ...o,
  });

const INSTALLS = [
  imported("int_10umami", "umami", "marketing-site", {
    config: {
      host: "https://umami.acme.dev",
      website_id: "b59e9c65-ae32-47f1-8400-119fcf4861c4",
      poll_interval_s: 60,
    },
    credential_keys: ["username", "password"],
  }),
  imported("int_11matomo", "matomo", "shop", {
    config: { url: "https://matomo.acme.dev", site_id: "3" },
    credential_keys: ["token_auth"],
    status: "degraded",
    last_error:
      "Matomo's Visits Log is off for this site, so Ket imports totals: web analytics and trends work, users do not. Turn on the Visits Log in Matomo's privacy settings to import visits again.",
  }),
  imported("int_12plausible", "plausible", "docs-site", {
    config: { site_id: "docs.acme.dev", requests_per_hour: 540 },
    credential_keys: ["api_key"],
  }),
];

const poll = (n: number, stats: Record<string, unknown>, o: Record<string, unknown> = {}) =>
  run({
    id: `isr_p${n}`,
    integration_id: "int_10umami",
    kind: "sync",
    status: "ok",
    stats,
    started_at: ago(n),
    finished_at: ago(n - 0.03),
    ...o,
  });

const RUNS = [
  poll(
    2,
    { read: 48_210, written: 48_102, seen: 48_210, windows: 12, without_properties: 214 },
    { id: "isr_bf", kind: "backfill", status: "running", finished_at: null, created_by: "mem_1" },
  ),
  poll(3, { read: 21, written: 21, seen: 96 }),
  poll(4, { read: 17, written: 17, seen: 88 }),
  poll(5, { rate_limited: 1 }),
  poll(6, {}, { status: "error", error: "Umami answered HTTP 502: Bad Gateway" }),
];

const detail: Record<string, Fixture> = {
  "integrations.kinds": { kinds: KINDS },
  "integrations.list": { integrations: INSTALLS, next: null },
  "integrations.get": (i: Record<string, unknown>) =>
    INSTALLS.find((x) => x.id === i.id) ?? INSTALLS[0],
  "integration_runs.list": (i: Record<string, unknown>) => ({
    runs: i.id === "int_10umami" ? RUNS : [],
    next: null,
  }),
};

const source = (
  id: string,
  name: string,
  k: string | null,
  aggregate_only = false,
  primary = false,
) => ({
  source: id,
  name,
  kind: k,
  aggregate_only,
  status: id.startsWith("int_") ? "ok" : null,
  primary,
});
const sources = (primary: string) => ({
  sources: [
    source("sdk", "Ket SDK", null),
    source("all", "All sources", null),
    source("import:umami", "Umami", "umami"),
    source("int_10umami", "marketing-site", "umami"),
    source("import:plausible", "Plausible", "plausible", true),
    source("int_12plausible", "docs-site", "plausible", true),
    source("int_13plausible", "home-page", "plausible", true),
  ].map((s) => ({ ...s, primary: s.source === primary })),
});

const day0 = Math.floor(Date.now() / 86_400_000) * 86_400 - 6 * 86_400;
const top = (rows: [string, number][]) =>
  rows.map(([value, n]) => ({
    value,
    visitors: n,
    sessions: Math.round(n * 1.2),
    bounce_rate: 0.38 + (n % 7) / 40,
  }));
const overview = (k: number) => ({
  visitors: Math.round(18_420 * k),
  pageviews: Math.round(61_377 * k),
  sessions: Math.round(23_904 * k),
  bounce_rate: 0.412,
  avg_session_duration: 128,
});
const series = (k: number) =>
  Array.from({ length: 7 }, (_, i) => ({
    ts: day0 + i * 86_400,
    visitors: Math.round((2300 + 420 * Math.sin(i * 1.4)) * k),
    pageviews: Math.round((7900 + 1500 * Math.sin(i * 1.4)) * k),
    sessions: Math.round((3000 + 600 * Math.sin(i * 1.4)) * k),
  }));
const WEB = {
  kind: "web",
  interval: "day",
  timezone: "UTC",
  overview: overview(1),
  series: series(1),
  tables: {
    pages: [
      ["/", 9120],
      ["/pricing", 4310],
      ["/docs/getting-started/install-on-kubernetes-with-an-external-database", 1204],
      ["/blog/2026-recap", 877],
    ].map(([value, n]) => ({ value, visitors: n, pageviews: Math.round(Number(n) * 1.6) })),
    entry_pages: top([
      ["/", 8010],
      ["/pricing", 1320],
    ]),
    exit_pages: top([
      ["/pricing", 5230],
      ["/", 4110],
    ]),
    referrers: top([
      ["Google", 6120],
      ["", 5880],
      ["Hacker News", 1204],
    ]),
    channel_types: top([
      ["Organic Search", 7010],
      ["Direct", 5880],
    ]),
    device_types: top([
      ["desktop", 11_200],
      ["mobile", 6900],
    ]),
    browsers: top([
      ["Chrome", 9900],
      ["Safari", 5300],
    ]),
    os: top([
      ["macOS", 7100],
      ["Windows", 4900],
    ]),
    countries: top([
      ["US", 6100],
      ["DE", 2200],
      ["JP", 1100],
    ]),
  },
  compare: { overview: overview(0.88), series: series(0.88), tables: {} },
  meta: { aggregate_only: true, source: "import:plausible", unavailable: ["vitals", "engagement"] },
};

const refused = () => {
  throw mockError(
    "invalid_input",
    "the insight kind funnel is not available for aggregate-only sources (Plausible); pick a source with events, for example Ket's SDK",
    { status: 422, details: { reason: "aggregate_only", what: "the insight kind funnel" } },
  );
};

const AREA = "imports";
const WIDTHS = [1280, 768];
const BASE = "/acme/app/production";
const plausible = { "insights.sources": sources("import:plausible") };

// a function: shots.manifest.ts and the fixtures import each other
export const importShots = (): Shot[] =>
  [
    { name: "umami", route: `${BASE}/settings/integrations/int_10umami`, ops: detail },
    {
      name: "umami-backfill",
      route: `${BASE}/settings/integrations/int_10umami`,
      ops: detail,
      click: "Backfill",
    },
    { name: "matomo-degraded", route: `${BASE}/settings/integrations/int_11matomo`, ops: detail },
    { name: "list", route: `${BASE}/settings/integrations`, ops: detail },
    {
      name: "plausible-create",
      route: `${BASE}/settings/integrations`,
      ops: detail,
      click: "Add integration",
      steps: [{ click: "Plausible" }],
    },
    {
      name: "primary-source",
      route: `${BASE}/settings/ingest`,
      ops: {
        "insights.sources": sources("import:plausible"),
        "ingest.get_settings": {
          store_ip: "none",
          bot_policy: "tag",
          primary_source: "import:plausible",
          strict_schema: false,
        },
        "ingest.list_warnings": { warnings: [] },
      },
      play: async (page: Page) => {
        await page.getByRole("combobox", { name: "Primary analytics source" }).click();
        await page.waitForTimeout(300);
      },
    },
    {
      name: "web-plausible",
      route: `${BASE}/web/explore`,
      ops: {
        ...plausible,
        "insights.web": WEB,
        "insights.release_adoption": { versions: [], buckets: [] },
      },
    },
    {
      name: "trend",
      route: `${BASE}/insights/new?kind=trends`,
      ops: { ...insightsOps, ...plausible },
    },
    {
      name: "funnel-refused",
      route: `${BASE}/insights/ins_funnel`,
      ops: { ...insightsOps, ...plausible, "insights.query": refused, "insights.run": refused },
    },
    {
      name: "users",
      route: `${BASE}/users`,
      ops: { ...peopleOps, ...plausible, "users.list": { users: [], next: null } },
    },
    {
      name: "cohorts",
      route: `${BASE}/cohorts`,
      ops: { ...peopleOps, ...plausible, "cohorts.list": { cohorts: [], next: null } },
    },
  ].map((s) => ({ area: AREA, widths: WIDTHS, ...s }) as Shot);
