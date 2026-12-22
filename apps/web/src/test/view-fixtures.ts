// Fixtures of the views (15 §5.2, #285) for Vitest and the screenshot harness: Ket's default layouts (mirroring
// `Ket.Insights.Views.Defaults`) and a `dashboards.run` answer for any widget tiles, with the groups the runner
// plans for them (`Ket.Ops.Dashboards.Runner.widget_calls/4`) and sample data in each.
import type { Tile } from "@/lib/dashboards";
import type { RunGroup, ViewKey } from "@/lib/views";

const SIZE: Record<string, [number, number]> = {
  kpi_strip: [12, 5],
  kpi: [3, 2],
  "onboarding.checklist": [12, 3],
  "events.top": [6, 4],
  "issues.top_unresolved": [6, 4],
  "releases.health": [12, 3],
  "audit.recent": [12, 4],
  "web.pages": [6, 4],
  "web.entry_exit": [6, 4],
  "web.sources": [6, 4],
  "web.devices": [6, 4],
  "web.locations": [6, 4],
  "web.vitals": [6, 4],
  "web.goals": [12, 3],
  "web.live": [12, 2],
  "ai.spend_by": [6, 4],
  "ai.spend_windows": [12, 2],
  "ai.errors_by_provider": [6, 4],
  "ai.latency": [6, 4],
  "ai.top_models": [6, 4],
  "feedback.sentiment": [6, 2],
  "feedback.recent": [6, 4],
  "experiments.running": [6, 2],
  "flags.recent_changes": [6, 2],
  "flags.stale": [6, 2],
  "revenue.movements": [12, 4],
  "ad_spend.roas": [12, 4],
  "cap.overview": [12, 2],
  "cap.countries": [6, 4],
  "uptime.monitors": [6, 4],
};

const w = (id: string, widget: string, config?: Record<string, unknown>): Tile => ({
  id,
  type: "widget",
  widget,
  ...(config ? { config } : {}),
  w: SIZE[widget][0],
  h: SIZE[widget][1],
});
const kpis = (ms: string[]) => ms.map((m) => w(m, "kpi", { metric: m }));

export const VIEW_DEFAULTS: Record<
  ViewKey,
  { name: string; shape: "page" | "band"; range: string; tiles: Tile[] }
> = {
  overview: {
    name: "Overview",
    shape: "page",
    range: "7d",
    tiles: [
      w("kpis", "kpi_strip", { metrics: ["events", "ai_requests", "ai_spend"] }),
      w("top_events", "events.top", { limit: 10 }),
      w("top_issues", "issues.top_unresolved", { limit: 5 }),
      { ...w("activity", "audit.recent", { limit: 6 }), h: 3 },
    ],
  },
  web: {
    name: "Web analytics",
    shape: "page",
    range: "7d",
    tiles: [
      w("kpis", "kpi_strip", {
        metrics: ["visitors", "pageviews", "sessions", "bounce_rate", "session_duration"],
      }),
      w("live", "web.live"),
      w("pages", "web.pages", { limit: 10 }),
      w("entry", "web.entry_exit", { by: "entry", limit: 10 }),
      w("sources", "web.sources", { by: "referrers", limit: 10 }),
      w("devices", "web.devices", { by: "device", limit: 10 }),
      w("locations", "web.locations", { by: "country", limit: 10 }),
      w("vitals", "web.vitals"),
      w("cap", "cap.overview"),
      w("goals", "web.goals", { limit: 10 }),
    ],
  },
  ai: {
    name: "AI",
    shape: "page",
    range: "7d",
    tiles: [
      w("kpis", "kpi_strip", {
        metrics: [
          "ai_spend",
          "ai_requests",
          "ai_tokens",
          "ai_cache_hit",
          "ai_latency_p95",
          "ai_error_rate",
        ],
      }),
      w("spend_by_model", "ai.spend_by", { by: "model", limit: 10 }),
      w("errors", "ai.errors_by_provider", { limit: 10 }),
      w("latency", "ai.latency"),
      w("top_models", "ai.top_models", { limit: 10 }),
    ],
  },
  ai_spend: {
    name: "AI spend",
    shape: "page",
    range: "30d",
    tiles: [
      w("windows", "ai.spend_windows"),
      ...["alias", "model", "provider", "key", "user", "app"].map((by) =>
        w(`by_${by}`, "ai.spend_by", { by, limit: 10 }),
      ),
    ],
  },
  revenue: {
    name: "Revenue",
    shape: "page",
    range: "90d",
    tiles: [
      w("kpis", "kpi_strip", { metrics: ["mrr", "arr", "churn"] }),
      w("movements", "revenue.movements", { limit: 20 }),
    ],
  },
  reliability: {
    name: "Reliability",
    shape: "band",
    range: "7d",
    tiles: kpis(["crash_free_users", "crash_free_sessions", "new_issues", "regressions"]),
  },
  releases: {
    name: "Releases",
    shape: "band",
    range: "7d",
    tiles: [w("health", "releases.health", { limit: 5 })],
  },
  feedback: {
    name: "Feedback",
    shape: "band",
    range: "30d",
    tiles: [...kpis(["feedback_count", "feedback_score"]), w("sentiment", "feedback.sentiment")],
  },
  experiments: {
    name: "Experiments",
    shape: "band",
    range: "30d",
    tiles: [
      w("running", "experiments.running", { limit: 5 }),
      ...kpis(["experiments_significant", "guardrail_breaches"]),
    ],
  },
  flags: {
    name: "Flags",
    shape: "band",
    range: "7d",
    tiles: [
      w("recent", "flags.recent_changes", { limit: 5 }),
      w("stale", "flags.stale", { limit: 5 }),
    ],
  },
};

/** A `dashboards.view` answer: Ket's default of `key`, or `over` on top. */
export const viewOf = (key: ViewKey, over: Record<string, unknown> = {}) => ({
  view_key: key,
  name: VIEW_DEFAULTS[key].name,
  shape: VIEW_DEFAULTS[key].shape,
  source: "default",
  id: null,
  tiles: VIEW_DEFAULTS[key].tiles,
  variables: { range: VIEW_DEFAULTS[key].range },
  version: 1,
  base_version: null,
  update_available: false,
  hidden_tiles: 0,
  project_customized: false,
  updated_at: null,
  ...over,
});

// ---- sample data ----

const DAY = 86_400_000;
const NOW = Date.UTC(2026, 11, 3, 0, 0, 0);
const days = (n: number, end = NOW) =>
  Array.from({ length: n }, (_, i) => new Date(end - (n - 1 - i) * DAY).toISOString());
const wave = (i: number, base: number, amp: number) =>
  Math.round(base + amp * Math.sin(i * 1.3) + (amp / 3) * Math.cos(i * 0.7));
const CUR = new Date(NOW - 7 * DAY).toISOString();
const PREV = new Date(NOW - 14 * DAY).toISOString();

const volume = (prev: boolean) => ({
  rows: days(7, prev ? NOW - 7 * DAY : NOW).map((bucket, i) => ({
    event: "$pageview",
    bucket,
    count: wave(i, prev ? 5200 : 6100, 1400),
    users: wave(i, 900, 200),
  })),
});
const spend = (prev: boolean, group?: string) => {
  const groups: Record<string, string[]> = {
    model: ["claude-sonnet-5-5", "gpt-6-mini", "gemini-3-flash", "llama-5-70b"],
    alias: ["chat-fast", "summarize", "support-bot", "embeddings"],
    provider: ["ant", "oai", "ggl"],
    key: ["key_web_frontend", "key_ios_app", "key_batch_jobs"],
    user: ["usr_7h2k", "usr_93ka", "usr_1xq0", "usr_44pp"],
    app: ["web", "ios", "android"],
  };
  const gs = group ? groups[group] : [null];
  return {
    period: "day",
    timezone: "Europe/Rome",
    rows: days(7, prev ? NOW - 7 * DAY : NOW).flatMap((window_start, i) =>
      gs.map((g, k) => ({
        window_start,
        group: g,
        requests: wave(i + k, (prev ? 820 : 760) / (k + 1), 120 / (k + 1)),
        tokens: wave(i + k, 410_000 / (k + 1), 60_000),
        cost_micros: wave(i + k, (prev ? 3_900_000 : 4_600_000) / (k + 1), 400_000 / (k + 1)),
      })),
    ),
  };
};
const web = {
  kind: "web",
  interval: "day",
  timezone: "Europe/Rome",
  overview: {
    visitors: 4_210,
    pageviews: 18_930,
    sessions: 6_120,
    bounce_rate: 0.412,
    avg_session_duration: 143,
    goals: [
      { name: "Signed up", visitors: 4210, conversions: 318, conversion_rate: 0.0755 },
      { name: "Started checkout", visitors: 4210, conversions: 162, conversion_rate: 0.0385 },
      { name: "Read the pricing page", visitors: 4210, conversions: 940, conversion_rate: 0.223 },
    ],
  },
  series: days(7).map((d, i) => ({
    ts: Math.floor(Date.parse(d) / 1000),
    visitors: wave(i, 600, 120),
    pageviews: wave(i, 2700, 500),
    sessions: wave(i, 870, 160),
  })),
  compare: {
    overview: {
      visitors: 3_880,
      pageviews: 17_200,
      sessions: 5_640,
      bounce_rate: 0.437,
      avg_session_duration: 131,
    },
    series: days(7, NOW - 7 * DAY).map((d, i) => ({
      ts: Math.floor(Date.parse(d) / 1000),
      visitors: wave(i + 2, 550, 100),
      pageviews: wave(i + 2, 2450, 400),
      sessions: wave(i + 2, 800, 140),
    })),
  },
  tables: {
    pages: [
      ["/", 2310],
      ["/pricing", 1204],
      ["/docs/getting-started", 880],
      ["/blog/shipping-feature-flags-without-a-vendor-lock-in", 512],
      ["/changelog", 301],
    ].map(([value, visitors]) => ({ value, visitors, pageviews: (visitors as number) * 3 })),
    entry_pages: [
      { value: "/", visitors: 1980 },
      { value: "/pricing", visitors: 610 },
    ],
    exit_pages: [
      { value: "/docs/getting-started", visitors: 720 },
      { value: "/", visitors: 640 },
    ],
    referrers: [
      { value: "", visitors: 1720 },
      { value: "google.com", visitors: 1310 },
      { value: "news.ycombinator.com", visitors: 640 },
      { value: "github.com", visitors: 288 },
    ],
    channel_types: [
      { value: "Direct", visitors: 1720 },
      { value: "Organic search", visitors: 1400 },
    ],
    utm_sources: [{ value: "newsletter", visitors: 210 }],
    device_types: [
      { value: "Desktop", visitors: 2900 },
      { value: "Mobile", visitors: 1180 },
      { value: "Tablet", visitors: 130 },
    ],
    browsers: [{ value: "Chrome", visitors: 2500 }],
    os: [{ value: "macOS", visitors: 1700 }],
    countries: [
      { value: "Italy", visitors: 1300 },
      { value: "United States", visitors: 1100 },
      { value: "Germany", visitors: 620 },
      { value: "India", visitors: 410 },
    ],
    regions: [{ value: "Lombardy", visitors: 600 }],
    cities: [{ value: "Milan", visitors: 520 }],
  },
  vitals: {
    samples: 2310,
    lcp: { p75: 2140, rating: "good" },
    inp: { p75: 240, rating: "needs_improvement" },
    cls: { p75: 0.04, rating: "good" },
    fcp: { p75: 1320, rating: "good" },
    ttfb: { p75: 980, rating: "poor" },
  },
};
const revenue = (metric: string) => ({
  metric,
  interval: "week",
  series: [
    {
      breakdown: null,
      data: days(13, NOW).map((d, i) => ({
        ts: Math.floor(Date.parse(d) / 1000),
        mrr: 41_200_000_000 + i * 620_000_000,
        arr: (41_200_000_000 + i * 620_000_000) * 12,
        customer_churn_rate: 0.021 + (i % 3) * 0.002,
        new: 1_400_000_000 + (i % 4) * 90_000_000,
        expansion: 520_000_000,
        reactivation: 80_000_000,
        contraction: -210_000_000,
        churned: -690_000_000,
      })),
    },
  ],
  meta: {},
});
const ago = (mins: number) => new Date(Date.now() - mins * 60_000).toISOString();
const issue = (id: string, substatus: string) => ({
  id,
  short_id: id.toUpperCase(),
  title: "TypeError: Cannot read properties of undefined",
  status: "unresolved",
  substatus,
  times_seen: 40,
});

const daily = (values: number[]) =>
  days(values.length).map((d, i) => [Date.parse(d), values[i]] as [number, number]);
const one = (
  metric: string,
  value: number,
  points: [number, number][] = [],
  labels: Record<string, string> = {},
) => ({ metric, unit: "count", labels, value, points });

/** `imported_metrics.query`: Cap statistics and Uptime Kuma checks. */
function imported(input: Record<string, unknown>) {
  const m = (input.metrics as string[])[0];
  const now = input.interval != null;
  const byCountry = { US: 1840, DE: 1310, IT: 902, IN: 611, BR: 388, NL: 120 };
  const series =
    m === "cap.country"
      ? Object.entries(byCountry).map(([country, n]) => one("cap.country", n, [], { country }))
      : m === "uptime.up"
        ? [
            one("uptime.up", 0.9994, [], { monitor: "8" }),
            one("uptime.up", 0.9712, [], { monitor: "7" }),
            one("uptime.up", 1, [], { monitor: "12" }),
            one("uptime.ping", 84, daily([70, 82, 79, 140, 90, 71, 66]), { monitor: "7" }),
            one("uptime.ping", 31, daily([30, 33, 29, 31, 30, 34, 31]), { monitor: "8" }),
          ]
        : [
            one("cap.challenges", now ? 5171 : 4630, daily([690, 720, 655, 801, 1120, 602, 583])),
            one(
              "cap.solve_rate",
              now ? 0.942 : 0.961,
              daily([0.96, 0.96, 0.95, 0.94, 0.87, 0.95, 0.96]),
            ),
            one(
              "cap.failed_ratio",
              now ? 0.058 : 0.039,
              daily([0.04, 0.04, 0.05, 0.06, 0.13, 0.05, 0.04]),
            ),
            one("cap.avg_latency", now ? 812 : 804, daily([790, 801, 822, 840, 830, 798, 803])),
          ];
  return {
    from: CUR,
    to: new Date(NOW).toISOString(),
    series,
    names: { monitor: { "7": "Checkout API", "8": "Website", "12": "Webhook relay (eu-west)" } },
    truncated: false,
  };
}

/** The sample result of one planned call. */
function result(op: string, input: Record<string, unknown>): unknown {
  switch (op) {
    case "events.volume":
      if (input.interval === "total")
        return {
          rows: [
            ["$pageview", 18_930, 4_210],
            ["signup", 318, 318],
            ["purchase", 162, 140],
          ].map(([event, count, users]) => ({ event, count, users, bucket: null })),
        };
      return volume(input.from === PREV);
    case "ai_spend.query":
      return spend(input.from === PREV, input.group_by as string | undefined);
    case "ai_spend.cache":
      return {
        rows: [
          {
            group: null,
            requests: input.from === PREV ? 5000 : 5300,
            cache_hits: input.from === PREV ? 1900 : 2380,
          },
        ],
      };
    case "ai_spend.current":
      return {
        timezone: "Europe/Rome",
        windows: {
          hour: { cost_micros: 410_000, requests: 92 },
          day: { cost_micros: 4_600_000, requests: 760 },
          week: { cost_micros: 29_300_000, requests: 5_410 },
          month: { cost_micros: 118_400_000, requests: 21_900 },
        },
      };
    case "ai_status.get":
      return {
        status: "degraded",
        providers: [
          {
            provider_id: "prv_1",
            slug: "ant",
            status: "operational",
            targets: [{ uptime_last_30d: 99.97, requests_last_30d: 18_400 }],
          },
          {
            provider_id: "prv_2",
            slug: "oai",
            status: "degraded",
            targets: [{ uptime_last_30d: 98.2, requests_last_30d: 9_100 }],
          },
          {
            provider_id: "prv_3",
            slug: "ggl",
            status: "operational",
            targets: [{ uptime_last_30d: 99.9, requests_last_30d: 2_300 }],
          },
        ],
      };
    case "insights.web":
      return web;
    case "insights.web_live":
      return {
        visitors: 37,
        pageviews: 112,
        minutes: 5,
        pages: [{ value: "/pricing", visitors: 9 }],
      };
    case "release_health.get":
      return {
        from: "2026-11-26",
        to: "2026-12-03",
        approximate: false,
        releases: [
          ["4.12.0", 0.61, 0.9964, 0.9981],
          ["4.11.2", 0.27, 0.9921, 0.9958],
          ["4.11.1", 0.09, 0.9802, 0.9893],
        ].map(([release, adoption, u, s]) => ({
          release,
          adoption,
          crash_free_users: u,
          crash_free_sessions: s,
          users: Math.round((adoption as number) * 10_000),
          crashed_users: Math.round((adoption as number) * 10_000 * (1 - (u as number))),
          sessions: Math.round((adoption as number) * 40_000),
          crashed_sessions: Math.round((adoption as number) * 40_000 * (1 - (s as number))),
        })),
      };
    case "issues.list":
      if (input.sort === "priority")
        return {
          issues: [issue("app-142", "escalating"), issue("app-139", "regressed")],
          next: null,
        };
      return {
        issues: Array.from(
          { length: input.substatus === "new" ? 7 : input.substatus ? 2 : 31 },
          (_, i) => issue(`app-${200 + i}`, String(input.substatus ?? "ongoing")),
        ),
        next: null,
      };
    case "audit.list":
      return {
        entries: [
          {
            id: "aud_1",
            op: "flags.toggle",
            actor_kind: "member",
            resource_id: "checkout-v2",
            at: ago(12),
          },
          {
            id: "aud_2",
            op: "scripts.deploy",
            actor_kind: "member",
            resource_id: "scr_welcome",
            at: ago(64),
          },
        ],
        next: null,
      };
    case "feedback.list":
      return {
        feedback: [
          ["fbk_1", "The new checkout is so much faster, thanks!", "positive", 5, 5],
          ["fbk_2", "Search results ignore my filters on mobile", "negative", 2, 5],
          ["fbk_3", "Would love a dark mode for the reports", "neutral", 4, 5],
          ["fbk_4", "Export to CSV timed out twice today", "negative", 1, 5],
          ["fbk_5", "Love the onboarding emails", "positive", 5, 5],
        ].map(([id, message, label, rating, scale], i) => ({
          id,
          message,
          kind: "feedback",
          status: "new",
          rating,
          rating_scale: scale,
          sentiment: {
            value: label,
            label: String(label).replace(/^./, (c) => c.toUpperCase()),
            score: 0,
          },
          inserted_at: ago(30 + i * 95),
        })),
        next: null,
      };
    case "experiments.list":
      return {
        experiments: [
          {
            id: "exp_1",
            key: "checkout-copy",
            name: "Checkout button copy",
            started_at: ago(60 * 24 * 6),
          },
          {
            id: "exp_2",
            key: "pricing-annual",
            name: "Annual plan first on pricing",
            started_at: ago(60 * 26),
          },
        ],
        next: null,
      };
    case "flags.list":
      return {
        flags: [
          { key: "checkout-v2", name: "Checkout v2", enabled: true, updated_at: ago(12) },
          { key: "new-search", name: "New search", enabled: false, updated_at: ago(60 * 5) },
          { key: "dark-reports", name: "Dark reports", enabled: true, updated_at: ago(60 * 30) },
        ],
        next: null,
      };
    case "flags.stale_report":
      return {
        flags: [
          { key: "holiday-banner-2025", last_change_at: ago(60 * 24 * 120), exposures_30d: 0 },
          { key: "legacy-onboarding", last_change_at: ago(60 * 24 * 64), exposures_30d: 12 },
        ],
      };
    case "imported_metrics.query":
      return imported(input);
    case "revenue.query":
      return revenue(String(input.metric));
    default:
      return {};
  }
}

const KPI_CALLS: Record<string, [string, Record<string, unknown>][]> = {
  events: [
    ["events.volume", { interval: "day", from: CUR }],
    ["events.volume", { interval: "day", from: PREV }],
  ],
  ai: [
    ["ai_spend.query", { from: CUR }],
    ["ai_spend.query", { from: PREV }],
  ],
  ai_cache_hit: [
    ["ai_spend.cache", { from: CUR }],
    ["ai_spend.cache", { from: PREV }],
  ],
  web: [["insights.web", { sections: ["overview", "series"], compare: "previous_period" }]],
  crash: [["release_health.get", {}]],
  open_issues: [["issues.list", { status: "unresolved", limit: 100 }]],
  new_issues: [["issues.list", { status: "unresolved", limit: 100, substatus: "new" }]],
  regressions: [["issues.list", { status: "unresolved", limit: 100, substatus: "regressed" }]],
  feedback: [["feedback.list", { since: CUR, limit: 100 }]],
  experiments: [["experiments.list", { status: "running", limit: 100 }]],
};
const kpiCalls = (m: string) =>
  m === "events"
    ? KPI_CALLS.events
    : m === "ai_cache_hit"
      ? KPI_CALLS.ai_cache_hit
      : m.startsWith("ai_")
        ? KPI_CALLS.ai
        : [
              "active_users",
              "visitors",
              "pageviews",
              "sessions",
              "bounce_rate",
              "session_duration",
            ].includes(m)
          ? KPI_CALLS.web
          : m.startsWith("crash_free")
            ? KPI_CALLS.crash
            : (KPI_CALLS[m] ??
              (m.startsWith("feedback_")
                ? KPI_CALLS.feedback
                : m.startsWith("experiments_") || m === "guardrail_breaches"
                  ? KPI_CALLS.experiments
                  : ["mrr", "arr", "churn"].includes(m)
                    ? [["revenue.query", { metric: m }] as [string, Record<string, unknown>]]
                    : []));

/** The calls the runner plans for one widget tile (the inputs only as far as the dashboard reads them). */
function callsOf(tile: Tile): [string, Record<string, unknown>][] {
  const c = tile.config ?? {};
  switch (tile.widget) {
    case "kpi_strip":
      return ((c.metrics as string[]) ?? []).flatMap(kpiCalls);
    case "kpi":
      return kpiCalls(String(c.metric));
    case "events.top":
      return [["events.volume", { interval: "total" }]];
    case "issues.top_unresolved":
      return [["issues.list", { status: "unresolved", sort: "priority", limit: c.limit ?? 5 }]];
    case "audit.recent":
      return [["audit.list", {}]];
    case "releases.health":
      return [["release_health.get", { limit: c.limit ?? 10 }]];
    case "web.live":
      return [["insights.web_live", {}]];
    case "ai.spend_by":
      return [["ai_spend.query", { from: CUR, group_by: c.by }]];
    case "ai.top_models":
      return [["ai_spend.query", { from: CUR, group_by: "model" }]];
    case "ai.latency":
      return [["ai_spend.query", { from: CUR }]];
    case "ai.spend_windows":
      return [["ai_spend.current", {}]];
    case "ai.errors_by_provider":
      return [["ai_status.get", {}]];
    case "feedback.sentiment":
      return KPI_CALLS.feedback;
    case "feedback.recent":
      return [["feedback.list", { limit: c.limit ?? 5 }]];
    case "experiments.running":
      return [["experiments.list", { status: "running", limit: c.limit ?? 5 }]];
    case "flags.recent_changes":
      return [["flags.list", { limit: 100 }]];
    case "flags.stale":
      return [["flags.stale_report", { status: "stale" }]];
    case "cap.overview":
      return [
        ["imported_metrics.query", { metrics: ["cap.challenges"], interval: "day" }],
        ["imported_metrics.query", { metrics: ["cap.challenges"] }],
      ];
    case "cap.countries":
      return [["imported_metrics.query", { metrics: ["cap.country"], group_by: ["country"] }]];
    case "uptime.monitors":
      return [["imported_metrics.query", { metrics: ["uptime.up"], interval: "day" }]];
    case "revenue.movements":
      return [["revenue.query", { metric: "mrr" }]];
    default:
      return tile.widget?.startsWith("web.") ? KPI_CALLS.web : [];
  }
}

/** A `dashboards.run` answer for `tiles` (only `ids` when given): every call once, done. */
export function runFor(tiles: Tile[], ids?: string[], over: Partial<RunGroup> = {}) {
  const groups: Record<string, RunGroup> = {};
  const byKey = new Map<string, string>();
  const shown = tiles.filter((x) => x.type === "widget" && (!ids || ids.includes(x.id)));
  const out = shown.map((tile) => {
    const gids = callsOf(tile).map(([op, input]) => {
      const key = JSON.stringify([op, op === "insights.web" ? {} : input]);
      let gid = byKey.get(key);
      if (!gid) {
        gid = `g${byKey.size + 1}`;
        byKey.set(key, gid);
        groups[gid] = { op, input, status: "done", result: result(op, input), ...over };
      }
      return gid;
    });
    return { id: tile.id, groups: [...new Set(gids)] };
  });
  return { id: null, view_key: null, variables: {}, tiles: out, groups, hidden_tiles: 0 };
}

const AREA_OF: Record<string, string> = {
  kpi_strip: "overview",
  kpi: "overview",
  "onboarding.checklist": "overview",
  "events.top": "events",
  "issues.top_unresolved": "issues",
  "releases.health": "releases",
  "audit.recent": "activity",
};

/** A `dashboards.widgets` answer: the whole catalog, every widget available. */
export const catalog = () => ({
  widgets: Object.entries(SIZE).map(([key, [w, h]]) => ({
    key,
    area: AREA_OF[key] ?? key.split(".")[0],
    w,
    h,
    permissions: [],
    config: {},
    available: true,
  })),
});

/** `dashboards.view`, `dashboards.run` and `dashboards.widgets` mocks for every view, Ket's defaults unless `layouts` say otherwise. */
export function viewOps(layouts: Partial<Record<ViewKey, Record<string, unknown>>> = {}) {
  const viewFor = (key: ViewKey) => viewOf(key, layouts[key] ?? {});
  return {
    "dashboards.view": (input: Record<string, unknown>) => viewFor(input.view_key as ViewKey),
    "dashboards.run": (input: Record<string, unknown>) => {
      const v = viewFor(input.id as ViewKey) as { tiles: Tile[] };
      return { ...runFor(v.tiles, input.tile_ids as string[] | undefined), view_key: input.id };
    },
    "dashboards.widgets": catalog,
  };
}
