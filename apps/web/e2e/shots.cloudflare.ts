// Screenshot fixtures of Settings → Integrations → Cloudflare (#588, 28 §8, §9, §12, area `cloudflare`): the connect
// dialog in both modes and on every step, each tab with realistic data, the empty states that lead there, and
// `break-ui` worst cases (63-character names, dozens of Workers in two accounts, a failing connection, refused jobs).
import type { Page } from "@playwright/test";
import type { Fixture, Shot } from "./shots.manifest";
import { cloudflareOps, REQ_CF_NOLOG } from "./shots.requests";

const AREA = "cloudflare";
const WIDTHS = [1280, 1024, 768];
const NOW = Date.now();
const ago = (m: number) => new Date(NOW - m * 60_000).toISOString();
const BASE = "/acme/app/production";
const PAGE = `${BASE}/settings/integrations/cloudflare`;
const ACC = "9a7806061c88ada191ed06f989cc3dac";
const ACC2 = "0f3b1c6e2d4a4f5b8c7d6e5f4a3b2c1d";
const LONG = "customer-facing-storefront-api-worker-from-the-monorepo-template";

const PERMISSION = {
  analytics: "Account · Account Analytics · Read",
  zoneLogs: "Zone · Logs · Edit",
};

const destination = (signal: "traces" | "logs", over: Record<string, unknown> = {}) => ({
  id: `cfd_01${signal}000000000000000000`,
  env_id: "env_production",
  account_id: ACC,
  name: `ket-production-${signal}`,
  signal,
  mode: "api",
  integration_id: "int_01cloudflare",
  endpoint: `https://ket.example.com/otlp/v1/${signal}`,
  key_id: "key_1",
  key_prefix: "ket_sk_4fQ2x",
  key_live: true,
  verified_at: ago(5200),
  last_delivery_at: ago(1),
  last_error: null,
  sample_ratio: 1,
  items_per_min: 200_000,
  items_per_min_default: true,
  silence_after_s: 1800,
  silence_after_s_default: true,
  service_map: {},
  delivery: { state: "ok", reason: null, checklist: [] },
  cloudflare: { last_complete: ago(1), workers: ["shop-api", "shop-cron", "image-resizer"] },
  counters: {
    requests: 48_210,
    items: signal === "traces" ? 1_284_402 : 402_118,
    bytes: signal === "traces" ? 612_000_000 : 188_000_000,
    rejected: 0,
    deduped: 212,
    sampled: 0,
    limited: 0,
  },
  created_at: ago(5200),
  updated_at: ago(5200),
  ...over,
});

const PASTED = [
  destination("traces", {
    id: "cfd_01pastetraces",
    mode: "paste",
    integration_id: null,
    cloudflare: { workers: [] },
    verified_at: null,
    last_delivery_at: null,
    delivery: { state: "waiting", reason: null, checklist: [] },
    counters: { items: 0, bytes: 0 },
  }),
  destination("logs", {
    id: "cfd_01pastelogs",
    mode: "paste",
    integration_id: null,
    cloudflare: { workers: [] },
    verified_at: ago(1),
    last_delivery_at: null,
    delivery: { state: "waiting", reason: null, checklist: [] },
    counters: { items: 0, bytes: 0 },
  }),
];

const TOML = `[observability]
enabled = true

[observability.traces]
enabled = true
destinations = ["ket-production-traces"]
head_sampling_rate = 1
persist = false

[observability.logs]
enabled = true
destinations = ["ket-production-logs"]
head_sampling_rate = 1
invocation_logs = true
persist = false
`;
const JSONC = `{
  "observability": {
    "enabled": true,
    "traces": { "enabled": true, "destinations": ["ket-production-traces"], "persist": false },
    "logs": { "enabled": true, "destinations": ["ket-production-logs"], "persist": false }
  }
}
`;
const DIFF = ` [observability]
 enabled = true
+
+[observability.traces]
+enabled = true
+destinations = ["ket-production-traces"]
+persist = false
+
 [observability.logs]
 enabled = true
-destinations = []
+destinations = ["ket-production-logs"]
`;

const GUIDE = {
  destinations: ["traces", "logs"].map((s) => ({
    id: null,
    name: `ket-production-${s}`,
    type: s === "logs" ? "Logs" : "Traces",
    signal: s,
    endpoint: `https://ket.example.com/otlp/v1/${s}`,
    header_name: "Authorization",
    header_value: "Bearer ket_sk_…",
  })),
  wrangler_toml: TOML,
  wrangler_jsonc: JSONC,
  dashboard_url: "https://dash.cloudflare.com/?to=/:account/observability/destinations",
  token_url: "https://dash.cloudflare.com/profile/api-tokens",
  docs_url: "https://developers.cloudflare.com/workers/observability/exporting-opentelemetry-data/",
  pricing_url: "https://developers.cloudflare.com/observability/pricing/",
  notes: ["Deploy the worker after the change. The first data can take several minutes to arrive."],
};

const INSTALL = {
  id: "int_01cloudflare",
  org_id: "org_acme",
  kind: "cloudflare",
  name: "cloudflare",
  scope: "org",
  enabled: true,
  status: "ok",
  config: { account_ids: [ACC], traffic_zones: ["zone-acme"], budget_share: 0.3 },
};
const CONNECTION = {
  id: INSTALL.id,
  org_id: "org_acme",
  env_id: "env_production",
  name: "cloudflare",
  status: "ok",
  enabled: true,
  token_kind: "account",
  token_set: true,
  account_ids: [ACC],
  failures: 0,
  last_check_at: ago(3),
  last_error: null,
  rate_limit: { remaining: 1142, reset_at: ago(-4), paused_until: null },
};
const CHECK = {
  kind: "account",
  accounts: [{ id: ACC, name: "Acme Inc" }],
  zones: [
    { id: "zone-acme", name: "acme.example", account_id: ACC },
    { id: "zone-shop", name: "shop.example", account_id: ACC },
    { id: "zone-cdn", name: "static.shop.example", account_id: ACC },
  ],
  can: {
    destinations_read: true,
    destinations_write: null,
    scripts_read: true,
    scripts_write: null,
    analytics_read: false,
    logpush_read: true,
    logpush_write: null,
    zone_logpush_read: false,
    zone_logpush_write: false,
  },
  missing: [
    { feature: "analytics_read", permission: PERMISSION.analytics },
    { feature: "zone_logpush_read", permission: PERMISSION.zoneLogs },
  ],
  not_checked: [],
  expires_at: ago(-60 * 24 * 40),
  truncated: false,
};

const signal = (on: boolean, s: string) => ({
  enabled: on,
  destinations: on ? [`ket-production-${s}`] : [],
  other_destinations: [],
  head_sampling_rate: on ? 1 : null,
  persist: false,
});
const worker = (script: string, state = "exporting", over: Record<string, unknown> = {}) => ({
  account_id: ACC,
  script,
  state,
  managed: state === "exporting",
  traces: signal(state === "exporting", "traces"),
  logs: signal(state === "exporting", "logs"),
  deployed_at: ago(620),
  deployed_from: "wrangler",
  removed_at: null,
  diff_toml: null,
  diff_jsonc: null,
  ...over,
});
const WORKERS = [
  worker("shop-api"),
  worker("shop-cron"),
  worker("image-resizer"),
  worker("checkout-webhooks", "removed", {
    removed_at: ago(48),
    deployed_at: ago(48),
    diff_toml: DIFF,
    diff_jsonc: DIFF,
  }),
  worker("auth-gateway", "off", {
    logs: { ...signal(true, "logs"), destinations: [], other_destinations: ["honeycomb"] },
  }),
  worker("landing-pages", "off"),
  worker("ab-router", "off", { traces: { ...signal(true, "x"), destinations: [] } }),
  worker("legacy-redirects", "gone", { deployed_at: ago(90_000) }),
  worker("geo-lookup", "off"),
  worker("feed-builder", "off"),
];

const job = (dataset: string, over: Record<string, unknown> = {}) => ({
  id: `cfl_01${dataset}`,
  env_id: "env_production",
  name: `ket-production-${dataset}`,
  dataset,
  scope: "zone",
  scope_id: "zone-shop",
  scope_name: "shop.example",
  mode: "api",
  integration_id: INSTALL.id,
  cloudflare_job_id: "90211",
  endpoint: `https://ket.example.com/logpush/v1/${dataset}`,
  key_prefix: "ket_sk_9dK1p",
  key_live: true,
  enabled: true,
  fields: [
    "RayID",
    "EdgeStartTimestamp",
    "EdgeResponseStatus",
    "ClientRequestURI",
    "WorkerScriptName",
  ],
  filter: null,
  sample_rate: 1,
  edge_mode: "errors",
  annotate: [],
  verified_at: ago(4000),
  last_delivery_at: ago(2),
  last_error: null,
  silence_after_s: null,
  cloudflare: { last_complete: ago(2), last_error: null, error: null, checked_at: ago(3) },
  delivery: { state: "ok", reason: null },
  counters: { requests: 9120, items: 2_402_118, bytes: 1_940_000_000 },
  updated_at: ago(4000),
  ...over,
});
const JOBS = [
  job("http_requests", {
    filter: {
      where: { key: "CacheCacheStatus", operator: "notin", value: ["hit", "stale", "updating"] },
    },
  }),
  job("firewall_events", { counters: { items: 18_402, bytes: 22_000_000 } }),
  job("workers_trace_events", {
    scope: "account",
    scope_id: ACC,
    scope_name: "Acme Inc",
    counters: { items: 822_400, bytes: 640_000_000 },
  }),
  job("audit_logs_v2", {
    scope: "account",
    scope_id: ACC,
    scope_name: "Acme Inc",
    annotate: ["workers", "waf", "dns"],
    last_delivery_at: ago(700),
    counters: { items: 214, bytes: 380_000 },
  }),
  job("nel_reports", {
    delivery: {
      state: "failing",
      reason: "Cloudflare could not deliver: HTTP 401. The key of this job was revoked.",
    },
    cloudflare: { last_complete: ago(600), last_error: "HTTP 401 Unauthorized" },
    last_delivery_at: ago(600),
    counters: { items: 5120, bytes: 4_100_000 },
  }),
];

const tracked = (script: string, over: Record<string, unknown> = {}) => ({
  account_id: ACC,
  env_id: "env_production",
  script,
  state: "up",
  present: true,
  monitor: script,
  monitor_id: `mon_${script}`,
  error_ratio: 0.004,
  error_ratio_limit: 0.05,
  last_seen_at: ago(2),
  backfill: { days: 7, progress: 1 },
  crons: [],
  ...over,
});
const stream = (name: string, every_s: number, over: Record<string, unknown> = {}) => ({
  name,
  every_s,
  stretch: 1,
  queries: 1,
  last_run_at: ago(3),
  error: null,
  ...over,
});
const STREAMS = {
  budget: { limit: 300, share: 0.3, planned: 12.4 },
  paused_until: null,
  throttled: false,
  queues_error: null,
  backfill_error: null,
  streams: [
    stream("workers", 300, { queries: 2 }),
    stream("scripts", 900),
    stream("zones", 300),
    stream("security", 300),
    stream("crons", 300),
    stream("queues", 300, { error: "The token lacks Account · Queues · Read" }),
    stream("usage", 3600),
  ],
  workers: [
    tracked("shop-api"),
    tracked("shop-cron", { state: "degraded", error_ratio: 0.121 }),
    tracked("image-resizer", { backfill: { days: 14, progress: 0.42 } }),
  ],
  zones: [],
};
const USAGE = {
  accounts: [
    {
      account_id: ACC,
      month: "2026-12",
      requests: 48_210_442,
      cpu_ms: 412_000_000,
      observability_bytes: 84_000_000_000,
      estimate: { base: 5, requests: 11.46, cpu: 7.64, observability: 3.2, total: 27.3 },
      read_at: ago(30),
    },
  ],
  approximate: false,
  pricing: { currency: "USD", plan: "Workers Paid", read_on: "2026-12-10", source: [] },
};
const CRONS = [
  {
    account_id: ACC,
    script: "shop-cron",
    cron: "*/5 * * * *",
    status: "ok",
    last_run_at: ago(3),
    missed: [],
  },
  {
    account_id: ACC,
    script: "shop-cron",
    cron: "0 3 * * *",
    status: "missed",
    last_run_at: ago(2900),
    missed: [ago(1400)],
  },
];
const ZONES = [...CHECK.zones, { id: "zone-docs", name: "docs.acme.example", account_id: ACC }];

const list = (input: Record<string, unknown>, rows: ReturnType<typeof worker>[]) => ({
  workers: rows.filter(
    (w) =>
      (!input.state || w.state === input.state) && (!input.q || w.script.includes(String(input.q))),
  ),
  next: null,
});
const enable = (i: Record<string, unknown>) => ({
  workers: (i.scripts as string[]).map((script, n) => ({
    account_id: ACC,
    script,
    ok: i.dry_run === true || n !== 1,
    changed: true,
    error:
      i.dry_run === true || n !== 1
        ? null
        : "Cloudflare refused the change: this Worker is managed by Terraform. Change it there.",
    diff_toml: DIFF,
    diff_jsonc: DIFF,
    wrangler_toml: TOML,
    wrangler_jsonc: JSONC,
  })),
});

const connected = (over: Record<string, Fixture> = {}): Record<string, Fixture> => ({
  "integrations.list": { integrations: [INSTALL], next: null },
  "cloudflare.status": {
    connection: CONNECTION,
    destinations: [destination("traces"), destination("logs")],
    logpush_jobs: JOBS,
    workers: WORKERS.filter((w) => w.state === "exporting" || w.state === "removed"),
  },
  "cloudflare_destinations.guide": GUIDE,
  "cloudflare_destinations.list": (i: Record<string, unknown>) => ({
    destinations: [
      destination("traces"),
      destination("logs", {
        last_delivery_at: ago(95),
        delivery: {
          state: "silent",
          reason: "Nothing for 95 minutes",
          checklist: [
            "Does the Worker get requests? Without traffic nothing is sent.",
            "Is ket-production-logs still in the Worker's Wrangler config? A deploy without it removes the export.",
          ],
        },
      }),
      ...(i.integration
        ? []
        : [destination("logs", { id: "cfd_01tail", name: "ket-tail", mode: "tail" })]),
    ],
    unmanaged: i.integration
      ? [
          {
            account_id: ACC,
            name: "ket-staging-traces",
            signal: "traces",
            enabled: true,
            workers: ["shop-api-staging"],
          },
        ]
      : null,
    unmanaged_truncated: false,
    next: null,
  }),
  "cloudflare_workers.list": (i: Record<string, unknown>) => list(i, WORKERS),
  "cloudflare_workers.enable": enable,
  "cloudflare_metrics.streams": STREAMS,
  "cloudflare_usage.get": USAGE,
  "cloudflare_crons.list": { crons: CRONS, next: null },
  "cloudflare_zones.list": { zones: ZONES, truncated: false, next: null },
  "cloudflare_zones.tracing": {
    zone_id: "zone-shop",
    zone: "shop.example",
    enabled: true,
    forward_context: true,
    propagation_policy: "reject",
    sampling_ratio: 0.1,
    persist: false,
    changed_by_ket: true,
  },
  "cloudflare_logpush.list": (i: Record<string, unknown>) => ({
    jobs: JOBS,
    unmanaged: i.integration
      ? [
          {
            cloudflare_job_id: "77120",
            dataset: "dns_logs",
            name: "dns to ket",
            destination: "https://ket.example.com/logpush",
            enabled: true,
            scope: "zone",
            scope_id: "zone-acme",
            scope_name: "acme.example",
            supported: true,
          },
        ]
      : null,
    next: null,
  }),
  "cloudflare_logpush.guide": {
    notes: [
      "Account jobs need Logpush, part of the Workers Paid plan. Zone jobs need an Enterprise zone.",
    ],
    dashboard_url: "https://dash.cloudflare.com/?to=/:account/logs",
    fields: [],
    scopes: ["zone", "account"],
  },
  "cloudflare_logpush.create": {
    job: job("http_requests", { mode: "paste" }),
    destination_conf:
      "https://ket.example.com/logpush/v1/http_requests?header_Authorization=Bearer%20ket_sk_9dK1pQ7rT2vX5zB8nM4wC6yH3jL0aF",
    curl: `curl -X POST "https://api.cloudflare.com/client/v4/zones/$ZONE_ID/logpush/jobs" \\
  -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \\
  -H "Content-Type: application/json" \\
  -d '{"name":"ket-production-http_requests","dataset":"http_requests","enabled":true}'`,
    request_body: {},
  },
  ...over,
});

// what the mocked Ket has made so far: every shot of the dialog starts over (themes and widths share the process)
let pasted = false;
let linked = false;
let managed = false;

/** Nothing at Cloudflare yet; making destinations or connecting works. */
const fresh = (over: Record<string, Fixture> = {}): Record<string, Fixture> => {
  const all = connected();
  return {
    ...all,
    "integrations.list": () => ({ integrations: linked ? [INSTALL] : [], next: null }),
    "cloudflare_destinations.list": () => ({
      destinations: pasted
        ? PASTED
        : managed
          ? [
              destination("traces"),
              destination("logs", {
                verified_at: null,
                last_delivery_at: null,
                delivery: { state: "waiting" },
              }),
            ]
          : [],
      unmanaged: [],
      next: null,
    }),
    "cloudflare_destinations.create": (i: Record<string, unknown>) => {
      if (i.integration) managed = true;
      else pasted = true;
      return {
        destinations: PASTED.map((d) => ({
          ...d,
          header: `Bearer ket_sk_${d.signal === "logs" ? "9dK1p" : "4fQ2x"}Q7rT2vX5zB8nM4wC6yH3jL0aF1sD`,
        })),
      };
    },
    "cloudflare.token_check": CHECK,
    "cloudflare.connect": () => {
      linked = true;
      return { connection: CONNECTION, check: CHECK };
    },
    "cloudflare.status": {
      connection: CONNECTION,
      destinations: [],
      logpush_jobs: [],
      workers: [],
    },
    "cloudflare_metrics.streams": { ...STREAMS, workers: [tracked("landing-pages")] },
    "cloudflare_logpush.list": { jobs: JOBS.slice(1, 2), unmanaged: null, next: null },
    ...over,
  };
};

// worst case: long names, two accounts, a failing connection, hundreds of thousands of everything
const WORST = connected({
  "integrations.list": {
    integrations: [
      {
        ...INSTALL,
        name: "cloudflare-production-account-of-the-european-subsidiary",
        config: { account_ids: [ACC, ACC2], traffic_zones: [] },
      },
      { ...INSTALL, id: "int_2", name: "c" },
    ],
    next: null,
  },
  "cloudflare.status": {
    connection: {
      ...CONNECTION,
      status: "failing",
      failures: 214,
      account_ids: [ACC, ACC2],
      last_error:
        "Cloudflare refused the token (HTTP 403, code 9109): it was rolled or its IP filter no longer allows this server's address 203.0.113.250. Replace the token, or add the address to its filter at Cloudflare.",
      rate_limit: { remaining: 0, reset_at: ago(-4), paused_until: ago(-4) },
    },
    destinations: [
      destination("traces", { name: `${LONG.slice(0, 55)}-traces` }),
      destination("logs", { name: `${LONG.slice(0, 55)}-logs`, delivery: { state: "failing" } }),
    ],
    logpush_jobs: [job("zero_trust_network_sessions", { scope_name: `${LONG}.example` })],
    workers: Array.from({ length: 30 }, (_, i) => ({
      account_id: i % 2 ? ACC : ACC2,
      script: `${LONG.slice(0, 58)}-${i}`,
      state: i % 5 ? "exporting" : "removed",
    })),
  },
  "cloudflare_destinations.list": (i: Record<string, unknown>) => ({
    destinations: [
      destination("traces", {
        name: `${LONG.slice(0, 55)}-traces`,
        delivery: {
          state: "failing",
          reason:
            "Cloudflare could not deliver for 3 hours: HTTP 503 from https://ket.example.com/otlp/v1/traces",
          checklist: [
            "Can Cloudflare reach Ket from the internet over https? Open the endpoint in a browser: it must answer 401.",
          ],
        },
        cloudflare: {
          last_complete: ago(190),
          problem: "HTTP 503",
          workers: Array.from({ length: 60 }, (_, n) => `${LONG.slice(0, 58)}-${n}`),
        },
        counters: {
          items: 98_412_884_402,
          bytes: 9.4e13,
          rejected: 128_330,
          limited: 88_120_004,
          sampled: 4_402_118_201,
        },
      }),
      destination("logs", { name: "x", delivery: { state: "export_removed" } }),
    ],
    unmanaged: i.integration
      ? [{ account_id: ACC2, name: `${LONG}`, signal: "logs", enabled: false, workers: [] }]
      : null,
    next: null,
  }),
  "cloudflare_workers.list": (i: Record<string, unknown>) =>
    list(
      i,
      Array.from({ length: 40 }, (_, n) =>
        worker(
          n ? `${LONG.slice(0, 58)}-${n}` : "x",
          (["exporting", "removed", "off", "gone"] as const)[n % 4],
          n % 2 ? { account_id: ACC2 } : {},
        ),
      ),
    ),
  "cloudflare_metrics.streams": {
    ...STREAMS,
    budget: { limit: 300, share: 0.3, planned: 412.7 },
    throttled: true,
    paused_until: ago(-3),
    queues_error:
      "Queues were not read: the token lacks Account · Queues · Read. Add it at Cloudflare.",
    workers: Array.from({ length: 24 }, (_, n) =>
      tracked(`${LONG.slice(0, 58)}-${n}`, {
        state: n % 3 ? "up" : "down",
        error_ratio: n % 3 ? null : 1,
        last_seen_at: null,
      }),
    ),
  },
  "cloudflare_usage.get": {
    ...USAGE,
    accounts: [
      {
        ...USAGE.accounts[0],
        requests: 98_412_884_402,
        cpu_ms: 912_000_000_000,
        observability_bytes: 9.4e13,
        estimate: { total: 48_211.42 },
      },
    ],
  },
  "cloudflare_logpush.list": {
    jobs: [
      job("zero_trust_network_sessions", { scope_name: `${LONG}.example`, enabled: false }),
      job("email_security_post_delivery_events", {
        scope_name: null,
        scope_id: ACC,
        delivery: { state: "silent", reason: "Nothing for 3 days" },
        counters: { items: 98_412_884_402, bytes: 9.4e13 },
      }),
    ],
    unmanaged: null,
    next: null,
  },
  "cloudflare_zones.list": {
    zones: Array.from({ length: 30 }, (_, n) => ({
      id: `z${n}`,
      name: n ? `${LONG}-${n}.example` : "a.co",
      account_id: ACC,
    })),
    truncated: true,
    next: null,
  },
});

const open = (page: Page) =>
  page.getByRole("button", { name: "Connect Cloudflare", exact: true }).first().click();
const go = async (
  page: Page,
  name: string | RegExp,
  role: "button" | "checkbox" | "radio" = "button",
) => page.getByRole("dialog").getByRole(role, { name }).first().click();

const paste = (wire: boolean) => async (page: Page) => {
  await open(page);
  await go(page, /Copy and paste/, "radio");
  await go(page, "Next");
  await page.getByText("Destination Name").first().waitFor();
  if (wire) {
    await go(page, "Next");
    await page.getByText("wrangler.jsonc").waitFor();
  }
  await page.waitForTimeout(400);
};

type ApiStop =
  | "token"
  | "check"
  | "destinations"
  | "pick"
  | "preview"
  | "results"
  | "logpush"
  | "metrics"
  | "finish";
const apiTo = (stop: ApiStop) => async (page: Page) => {
  const settle = () => page.waitForTimeout(400);
  await open(page);
  if (stop === "token") return settle();
  await page.getByRole("dialog").getByLabel("API token").last().fill("cf-token-1234567890");
  await go(page, "Check token");
  await page.getByText("Account token").waitFor();
  if (stop === "check") return settle();
  await go(page, /^Connect$/);
  await page.getByRole("button", { name: "Create destinations" }).waitFor();
  if (stop === "destinations") return settle();
  await go(page, "Create destinations");
  await go(page, "auth-gateway", "checkbox");
  await go(page, "landing-pages", "checkbox");
  if (stop === "pick") return settle();
  await go(page, "Preview changes");
  await page.getByRole("button", { name: /^Turn on for/ }).waitFor();
  if (stop === "preview") return settle();
  await go(page, /^Turn on for/);
  await page.getByText(/Commit these lines/).waitFor();
  if (stop === "results") return settle();
  await go(page, "Next");
  await go(page, /HTTP requests/, "checkbox");
  await go(page, /Workers trace events/, "checkbox");
  await page.getByRole("dialog").getByRole("combobox", { name: "Zones" }).click();
  await page.getByRole("option", { name: "shop.example", exact: true }).click();
  await page.getByRole("option", { name: "acme.example", exact: true }).click();
  await page.keyboard.press("Escape");
  if (stop === "logpush") return settle();
  await go(page, "Skip");
  await page.getByRole("button", { name: "Track metrics" }).waitFor();
  if (stop === "metrics") return settle();
  await go(page, "Skip");
  await page.getByText(/The first data can take/).waitFor();
  return settle();
};

const shot = (name: string, route: string, over: Partial<Shot> = {}): Shot => ({
  name,
  area: AREA,
  route,
  widths: WIDTHS,
  ops: connected(),
  ...over,
});
const dialog = (name: string, steps: (page: Page) => Promise<void>): Shot =>
  shot(name, PAGE, {
    ops: fresh(),
    play: async (page) => {
      pasted = linked = managed = false;
      await page.reload();
      await page.getByText("No Workers send data here").waitFor();
      await steps(page);
    },
    widths: [1280, 768],
  });
const row = (table: string, name: string) => async (page: Page) => {
  await page.getByRole("table", { name: table }).getByText(name, { exact: true }).first().click();
  await page.getByRole("dialog").waitFor();
  await page.waitForTimeout(400);
};

/** requests through Cloudflare, nothing connected */
const unconnected = {
  ...cloudflareOps,
  "cloudflare_destinations.list": { destinations: [], next: null },
  "cloudflare_logpush.list": { jobs: [], next: null },
};

export const cloudflareShots: Shot[] = [
  shot("empty", PAGE, { ops: fresh(), waitFor: "No Workers send data here" }),
  dialog("connect-paste", paste(false)),
  dialog("connect-wire", paste(true)),
  dialog("connect-token", apiTo("token")),
  dialog("connect-check", apiTo("check")),
  dialog("connect-destinations", apiTo("destinations")),
  dialog("connect-workers", apiTo("pick")),
  dialog("connect-preview", apiTo("preview")),
  dialog("connect-results", apiTo("results")),
  dialog("connect-logpush", apiTo("logpush")),
  dialog("connect-metrics", apiTo("metrics")),
  dialog("connect-finish", apiTo("finish")),
  shot("overview", PAGE, { waitFor: "Created by Ket" }),
  shot("overview-worst", PAGE, { ops: WORST, waitFor: "Created by Ket" }),
  shot("destination", PAGE, {
    waitFor: "Created by Ket",
    play: row("Destinations", "ket-production-logs"),
    widths: [1280, 768],
  }),
  shot("destination-worst", PAGE, {
    ops: WORST,
    waitFor: "Created by Ket",
    play: row("Destinations", `${LONG.slice(0, 55)}-traces`),
    widths: [1280, 768],
  }),
  shot("workers", `${PAGE}/workers`, { waitFor: "image-resizer" }),
  shot("workers-worst", `${PAGE}/workers`, { ops: WORST, waitFor: "Removed by a deploy" }),
  shot("worker", `${PAGE}/workers`, {
    waitFor: "image-resizer",
    play: row("Workers", "checkout-webhooks"),
    widths: [1280, 768],
  }),
  shot("logpush", `${PAGE}/logpush`, { waitFor: "HTTP requests" }),
  shot("logpush-worst", `${PAGE}/logpush`, { ops: WORST, waitFor: "Paused" }),
  shot("logpush-job", `${PAGE}/logpush`, {
    waitFor: "HTTP requests",
    play: row("Logpush jobs", "HTTP requests"),
    widths: [1280, 768],
  }),
  shot("logpush-new", `${PAGE}/logpush`, {
    waitFor: "HTTP requests",
    click: "New job",
    widths: [1280, 768],
  }),
  shot("logpush-paste", `${PAGE}/logpush`, {
    ops: connected({
      "integrations.list": { integrations: [], next: null },
      "cloudflare_logpush.list": { jobs: [], next: null },
    }),
    waitFor: "No Logpush jobs",
    play: async (page) => {
      await page.getByRole("button", { name: "New job" }).first().click();
      await page.getByRole("textbox", { name: "Zone ID" }).fill("023e105f4ecef8ad9ca31a8372d0c353");
      await page.getByRole("button", { name: "Create job" }).click();
      await page.getByText("Create it with curl").waitFor();
      await page.waitForTimeout(400);
    },
    widths: [1280, 768],
  }),
  shot("metrics", `${PAGE}/metrics`, { waitFor: "Tracked Workers" }),
  shot("metrics-worst", `${PAGE}/metrics`, { ops: WORST, waitFor: "Tracked Workers" }),
  shot("zones", `${PAGE}/zones`, { waitFor: "shop.example" }),
  shot("zones-worst", `${PAGE}/zones`, { ops: WORST, waitFor: "a.co" }),
  shot("zone-tracing", `${PAGE}/zones`, {
    waitFor: "shop.example",
    play: async (page) => {
      await page.getByText("shop.example", { exact: true }).first().click();
      await page.getByText("Trace requests at the edge").waitFor();
      await page.waitForTimeout(400);
    },
    widths: [1280, 768],
  }),
  shot("traces-empty", `${BASE}/traces`, {
    ops: { "otel_traces.list": { traces: [], next: null } },
    widths: [1280, 768],
  }),
  shot("logs-empty", `${BASE}/logs`, {
    ops: { "otel_logs.search": { logs: [], next: null } },
    widths: [1280, 768],
  }),
  shot("requests-banner", `${BASE}/requests`, { ops: unconnected }),
  shot("request-connect", `${BASE}/requests/${REQ_CF_NOLOG}`, {
    ops: unconnected,
    widths: [1280, 768],
  }),
];
