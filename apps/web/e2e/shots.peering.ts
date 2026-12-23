// Screenshot fixtures of Ket shares and their editor, the pairing inbox, a connected Ket and its tabs, an
// observability install with its Pull, Federation, Backfill and Forwarding tabs, and the telemetry settings (21 §16,
// #414); area `peering`.
import type { Shot } from "./shots.manifest";

const ORG = "/acme/settings/ket-shares";
const ENV = "/acme/app/production/settings";
const now = Date.now();
const ago = (min: number) => new Date(now - min * 60_000).toISOString();
const LIMITS = {
  requests_per_min: 600,
  concurrent_queries: 4,
  export_rows_per_min: 1_000_000,
  push_events_per_s: 5000,
};

const share = (id: string, name: string, over: Record<string, unknown> = {}) => ({
  id,
  org_id: "org_acme",
  name,
  description: null,
  status: "active",
  projects: "*",
  envs: ["env_production"],
  data_kinds: ["events", "users", "sessions", "insights", "flags"],
  row_filters: {},
  mode: "read",
  ops: null,
  allow_destructive: false,
  push: {},
  pii: "masked",
  sql: false,
  limits: LIMITS,
  ip_allow: [],
  expires_at: null,
  peer: {
    instance_id: "01JFZ6Y3Q4N8K2V7T5WXC9RBDA",
    name: "ket.northwind.example",
    ket_version: "1.4.0",
    pinned_at: ago(60 * 24 * 40),
    last_hello_at: ago(22),
  },
  key: {
    id: "key_1",
    display_prefix: "ket_shr_7hQ2",
    created_at: ago(60 * 24 * 40),
    rotating: false,
  },
  last_used_at: ago(3),
  revoked_at: null,
  created_at: ago(60 * 24 * 40),
  updated_at: ago(60 * 24),
  ...over,
});

const SHARES = [
  share("shr_1", "Northwind reporting", {
    row_filters: { events: 'props.region == "eu"' },
  }),
  share("shr_2", "Staging to central observability", {
    data_kinds: ["traces", "logs", "metrics"],
    peer: null,
    last_used_at: null,
    expires_at: new Date(now + 21 * 86_400_000).toISOString(),
  }),
  share("shr_3", "Flags for the kiosk fleet", {
    data_kinds: ["flags"],
    mode: "read_write",
    ops: ["flags.*"],
    push: { events: { env_id: "env_production" } },
  }),
  share("shr_4", "Agency audit", { status: "expired", expires_at: ago(60 * 24 * 3) }),
];

const ROWS = [
  ["purchase", "eu", true],
  ["page_view", "eu", true],
  ["page_view", "us", false],
  ["signup", "eu", true],
  ["purchase", "apac", false],
] as const;

const OPS = [
  ["flags.archive", "Archive a flag", "destructive", false, "allow_destructive"],
  ["flags.create", "Create a flag", "write", true, null],
  ["flags.get", "Read one flag with its rules", "read", true, null],
  ["flags.list", "List the flags of a project", "read", true, null],
  ["flags.update", "Change a flag's rules or rollout", "write", true, null],
  ["insights.query", "Answer an insight without saving it", "read", true, null],
  ["insights.run", "Run a saved insight", "read", true, null],
  ["sql.query", "Run a read-only SQL query", "read", false, "sql"],
] as const;

const preview = (input: Record<string, unknown>) => ({
  ops: OPS.map(([name, summary, risk, allowed, reason]) => ({
    name,
    summary,
    risk,
    data_kinds: [name.split(".")[0]],
    allowed,
    reason,
    fix: allowed
      ? null
      : reason === "sql"
        ? "Turn on SQL in the share"
        : "Turn on destructive Ops in the share",
  })),
  next: null,
  allowed_count: 6,
  variables: { events: { event: "string", "props.": "any", app_user_id: "string" } },
  filter_errors: {},
  sample: input.sample
    ? {
        data_kind: "events",
        checked: 50,
        passed: 31,
        rows: ROWS.map(([event, region, passes], i) => ({
          passes,
          row: { event, time: ago(i * 2), props: { region, plan: "pro" }, app_user_id: "u_18233" },
        })),
      }
    : null,
});

const usage = {
  since: ago(60 * 24 * 7),
  total: { calls: 48_210, errors: 37 },
  series: Array.from({ length: 168 }, (_, i) => {
    const calls = Math.round(260 + 140 * Math.sin((i / 24) * 2 * Math.PI) + (i % 7) * 9);
    return {
      hour: new Date(Math.floor(now / 3_600_000 - 167 + i) * 3_600_000).toISOString(),
      calls,
      errors: i % 41 === 0 ? 6 : 0,
    };
  }),
  ops: [
    { op: "peering.export", calls: 30_240, errors: 4 },
    { op: "insights.query", calls: 11_902, errors: 21 },
    { op: "flags.list", calls: 5040, errors: 0 },
    { op: "peering.hello", calls: 168, errors: 0 },
  ],
  truncated: false,
};

const wanted = {
  projects: ["app"],
  envs: ["production"],
  data_kinds: ["events", "users", "traces", "logs"],
  mode: "read_write",
  ops: null,
  push: ["events"],
  duration_s: 90 * 86_400,
};
const request = (id: string, over: Record<string, unknown> = {}) => ({
  id,
  status: "pending",
  code: "KET-7F3K-9QXT-92XB",
  requester: {
    instance_id: "01JFZ6Y3Q4N8K2V7T5WXC9RBDA",
    name: "ket.northwind.example",
    url: "https://ket.northwind.example",
    ket_version: "1.4.0",
    ip: "203.0.113.24",
  },
  requested: wanted,
  reason: null,
  share_id: null,
  expires_at: new Date(now + 9 * 60_000).toISOString(),
  decided_at: null,
  created_at: ago(1),
  ...over,
});
const other = (name: string) => ({ ...request("x").requester, name, url: `https://${name}` });
const PENDING = [
  request("prq_1"),
  request("prq_2", {
    code: "KET-3VTD-6MWC-K8HP",
    requester: other("ket.tailspin.example"),
    requested: { ...wanted, mode: "read", push: null, data_kinds: ["metrics"], duration_s: null },
    created_at: ago(4),
  }),
];
const PAST = [
  request("prq_3", { status: "claimed", share_id: "shr_1", decided_at: ago(60 * 24 * 40) }),
  request("prq_4", {
    status: "rejected",
    requester: other("ket.fabrikam.example"),
    reason: "Wrong organization, ask the retail team",
    decided_at: ago(60 * 30),
  }),
  request("prq_5", {
    status: "expired",
    requester: other("ket.contoso.example"),
    expires_at: ago(2 * 1440),
  }),
];

const orgOps = {
  "ket_shares.list": { shares: SHARES, next: null },
  "ket_shares.preview": preview,
  "ket_shares.get": {
    share: SHARES[0],
    allowed_ops: OPS.filter((o) => o[3]).map((o) => o[0]),
  },
  "ket_shares.usage": usage,
  "peering_requests.list": (i: Record<string, unknown>) => ({
    requests: i.status === "pending" ? PENDING : [...PENDING, ...PAST],
    next: null,
  }),
  "peering_requests.get": {
    request: PENDING[0],
    in_org: { projects: ["prj_app"], envs: ["env_production"], unknown: [] },
  },
  "peering_settings.get": {
    requests: "window",
    window_until: new Date(now + 24 * 60_000).toISOString(),
    window_s: 1800,
  },
};

const signals = (list: string[], limits: Record<string, unknown> = {}) => ({
  signals: list,
  limits,
});
const RANGE = { page_size: 5000, max_range_s: 2_592_000, retention_days: 31 };
const multi = (title: string, list: string[]) => ({
  type: "array",
  title,
  items: { type: "string", enum: list },
  default: list,
});
const KINDS = [
  {
    kind: "ket",
    title: "Ket",
    category: "observability",
    description: "Another Ket instance that shares data and Ops with this one.",
    capabilities: ["ket_peer", "otel_federated", "telemetry_sink"],
    syncs: true,
    testable: true,
    matrix: null,
    config_schema: {
      type: "object",
      properties: {
        url: { type: "string", title: "URL", description: "https://ket.example.com" },
        share_key: {
          type: "string",
          title: "Share key",
          writeOnly: true,
          description: "ket_shr_… from the other instance",
        },
        sync: { type: "array", title: "Copy data here", items: { type: "object" } },
        interval_s: { type: "integer", title: "Sync every (seconds)", default: 60 },
        dsr_forward: { type: "boolean", title: "Report erasures", default: false },
      },
      required: ["url", "share_key"],
    },
  },
  {
    kind: "grafana_cloud",
    title: "Grafana Cloud",
    category: "observability",
    description: "Traces, logs and metrics of a Grafana Cloud stack.",
    capabilities: ["otel_pull", "otel_backfill", "otel_federated", "telemetry_sink"],
    syncs: true,
    testable: true,
    matrix: {
      push: signals(["traces", "logs", "metrics"]),
      pull: signals(["traces", "logs", "metrics"], RANGE),
      federated: signals(["traces", "logs", "metrics"], { page_size: 5000 }),
      backfill: signals(["traces", "logs"], RANGE),
      export: signals(["traces", "logs", "metrics"]),
    },
    config_schema: {
      type: "object",
      properties: {
        tempo_url: { type: "string", title: "Tempo URL" },
        loki_url: { type: "string", title: "Loki URL" },
        token: { type: "string", title: "Access policy token", writeOnly: true },
        pull_signals: multi("Pulled signals", ["traces", "logs", "metrics"]),
        pull_filter: { type: "string", title: "Keep only" },
        interval_s: { type: "integer", title: "Pull every (seconds)", default: 60 },
        overlap_s: {
          type: "integer",
          title: "Overlap (seconds)",
          default: 120,
          description: "Re-read window for late data; duplicates are dropped",
        },
        services: { type: "array", title: "Only these services", items: { type: "string" } },
        exclude_services: {
          type: "array",
          title: "Skip these services",
          items: { type: "string" },
        },
        max_items_per_min: { type: "integer", title: "Items per minute", default: 60_000 },
        page_size: { type: "integer", title: "Page size" },
        federated_signals: multi("Federated signals", ["traces", "logs", "metrics"]),
      },
      required: ["tempo_url", "token"],
    },
  },
];

const install = (over: Record<string, unknown>) => ({
  org_id: "org_acme",
  project_id: "prj_app",
  env_id: "env_production",
  scope: "env",
  enabled: true,
  status: "ok",
  failures: 0,
  last_check_at: ago(4),
  last_error: null,
  credential_keys: ["token"],
  env_overrides: [],
  overridden_by: null,
  inbound: null,
  updated_at: ago(300),
  ...over,
});
const KET = install({
  id: "int_ket",
  kind: "ket",
  name: "northwind",
  provides: ["ket_peer", "otel_federated", "telemetry_sink"],
  credential_keys: ["share_key"],
  config: {
    url: "https://ket.northwind.example",
    interval_s: 60,
    sync: [
      { remote_env: "shop/production", env_id: "env_production", kinds: ["events", "users"] },
      { remote_env: "shop/staging", env_id: "env_production", continuous: false },
    ],
  },
});
const GRAFANA = install({
  id: "int_gc",
  kind: "grafana_cloud",
  name: "grafana-cloud",
  provides: ["otel_pull", "otel_backfill", "otel_federated", "telemetry_sink"],
  config: {
    tempo_url: "https://tempo-eu.example.net",
    loki_url: "https://logs-eu.example.net",
    pull_signals: ["traces", "logs"],
    pull_filter: 'severity >= 13 || service == "checkout"',
    exclude_services: ["synthetic-probe"],
  },
});

const run = (id: string, kind: string, min: number, over: Record<string, unknown> = {}) => ({
  id,
  integration_id: "int_gc",
  kind,
  status: "ok",
  started_at: ago(min),
  finished_at: ago(min - 0.05),
  stats: { read: 1840, written: 1212, deduped: 96, filtered: 532, rejected: 0 },
  error: null,
  ...over,
});
const runsOf = (i: Record<string, unknown>) => {
  const all = [
    run("run_1", "sync", 1),
    run("run_2", "sync", 2, { stats: { read: 1764, written: 1180, deduped: 90, filtered: 494 } }),
    run("run_3", "sync", 3, {
      status: "failed",
      stats: {},
      error: "Loki answered 429: too many outstanding requests. The next run continues.",
    }),
    run("run_4", "backfill", 12, {
      status: "running",
      finished_at: null,
      stats: { read: 412_000, written: 398_210, deduped: 13_790, windows: 41 },
    }),
    run("run_5", "backfill", 60 * 26, {
      stats: { read: 2_410_000, written: 2_402_118, deduped: 7882, windows: 220 },
    }),
  ];
  return { runs: i.kind ? all.filter((r) => r.kind === i.kind) : all, next: null };
};

const PEER = {
  integration_id: "int_ket",
  instance_id: "01JFZ6Y3Q4N8K2V7T5WXC9RBDA",
  name: "ket.northwind.example",
  ket_version: "1.4.0",
  peering_protocol: 1,
  api_version: "2026-11",
  analytics_backend: "clickhouse",
  share: {
    data_kinds: ["events", "users", "traces", "logs", "flags", "insights"],
    filtered_kinds: ["events"],
    mode: "read_write",
    push: ["events", "traces"],
    pii: "raw",
    sql: true,
    expires_at: null,
  },
  limits: LIMITS,
  environments: [
    { id: "env_r1", slug: "production", project_slug: "shop" },
    { id: "env_r2", slug: "staging", project_slug: "shop" },
  ],
  kinds_unsupported: [],
  seen_instance_id: null,
  pinned_at: ago(60 * 24 * 40),
  last_handshake_at: ago(22),
  schemas_at: ago(22),
  error_code: null,
  error: null,
};
const peerOps = OPS.filter((o) => o[3]).map(([name, summary, risk]) => ({
  name,
  summary,
  description: `${summary}. Rules are read in order and the first that matches decides.`,
  risk,
  input_schema: {
    type: "object",
    properties: {
      project_id: { type: "string", description: "Project id (`prj_...`)" },
      key: { type: "string", description: "flag key" },
      enabled: { type: "boolean" },
      tags: { type: "array", items: { type: "string" } },
    },
    required: ["project_id", "key"],
  },
}));

const rule = (id: string, position: number, name: string, over: Record<string, unknown> = {}) => ({
  id,
  position,
  name,
  enabled: true,
  signals: ["traces", "logs"],
  filter: null,
  sample_pct: 100,
  keep_errors: true,
  include_pulled: false,
  pii: { mode: "env_policy" },
  attributes: [],
  batch: {},
  destination: { id: "int_gc", name: "grafana-cloud", kind: "grafana_cloud", status: "on" },
  last_error: null,
  last_error_at: null,
  ...over,
});
const item = (signal: string, name: string, over: Record<string, unknown> = {}) => ({
  signal,
  service: "checkout",
  name,
  time: ago(3),
  rule: "Checkout errors",
  dropped_by: null,
  before: {
    name,
    attributes: {
      "http.url": "https://shop.example/pay?card=4111",
      "http.status": 502,
      plan: "pro",
    },
  },
  after: { name, attributes: { "http.status": 502, plan: "pro", team: "payments" } },
  merged_into: null,
  ...over,
});
const forwardOps = {
  "forward_rules.list": {
    rules: [
      rule("fwd_1", 1, "Checkout errors", {
        filter: 'service == "checkout" && severity >= 17',
        attributes: [
          { op: "drop", keys: ["http.url"] },
          { op: "set", key: "team", value: "payments" },
        ],
      }),
      rule("fwd_2", 2, "A tenth of the rest", { sample_pct: 10 }),
      rule("fwd_3", 3, "Metrics", {
        signals: ["metrics"],
        enabled: false,
        last_error: "401 from the destination: the token has no metrics:write scope",
        last_error_at: ago(9),
      }),
    ],
    next: null,
  },
  "forward_rules.stats": {
    matched: 184_220,
    sampled_out: 162_400,
    sent: 21_820,
    dropped: 0,
    points: Array.from({ length: 24 }, (_, i) => ({
      at: ago((23 - i) * 60),
      sent: Math.round(900 + 420 * Math.sin(i / 3)),
      dropped: 0,
    })),
  },
  "forward_rules.preview": {
    items: [
      item("traces", "POST /pay"),
      item("logs", "card declined: issuer timeout"),
      item("traces", "GET /cart", { rule: null, dropped_by: "filter", after: null }),
      item("logs", "cache hit", { service: "web", rule: null, dropped_by: "filter", after: null }),
      item("traces", "POST /pay/confirm", { rule: null, dropped_by: "sample", after: null }),
    ],
    matched: 38,
    sampled_out: 4,
    sent: 34,
    unmatched: 62,
    estimate: [
      { signal: "traces", received_per_s: 42.1, items_per_s: 3.2, bytes_per_s: 4120 },
      { signal: "logs", received_per_s: 118.4, items_per_s: 6.9, bytes_per_s: 7990 },
    ],
  },
};

const envOps = {
  ...forwardOps,
  "integrations.kinds": { kinds: KINDS },
  "integrations.list": { integrations: [KET, GRAFANA], next: null },
  "integrations.get": (i: Record<string, unknown>) => (i.id === "int_ket" ? KET : GRAFANA),
  "integration_runs.list": runsOf,
  "connectors.list": { connectors: [], next: null },
  "ket_peers.pairings": {
    pairings: [
      {
        id: "prg_1",
        status: "pending",
        code: "KET-3VTD-6MWC-K8HP",
        name: "tailspin",
        remote: { url: "https://ket.tailspin.example", name: "ket.tailspin.example" },
        requested: { ...wanted, push: null },
        integration_id: null,
        error: null,
        expires_at: new Date(now + 9 * 60_000).toISOString(),
        created_at: ago(2),
      },
    ],
    next: null,
  },
  "ket_peers.ops": (i: Record<string, unknown>) => ({
    peer: PEER,
    ops: i.q ? peerOps.filter((o) => o.name.includes(String(i.q))) : peerOps,
    next: null,
  }),
  "ket_peers.op": { result: { id: "flg_1", key: "new-checkout", enabled: true, rollout: 35 } },
  "ket_peers.sql": {
    columns: [
      { name: "event", type: "String" },
      { name: "n", type: "UInt64" },
    ],
    rows: [
      ["page_view", 184_220],
      ["add_to_cart", 21_904],
      ["purchase", 5120],
      ["signup", 1744],
    ],
    meta: { query_ms: 31, truncated: false },
  },
  "obs.push_guide": {
    collector:
      "receivers:\n  otlp:\n    protocols:\n      http:\nexporters:\n  otlphttp/ket:\n    endpoint: https://ket.example.com/otlp\n    headers:\n      authorization: Bearer <KET_SECRET_KEY>\n  otlphttp/grafana_cloud:\n    endpoint: https://otlp-gateway-eu.example.net/otlp\nservice:\n  pipelines:\n    traces:\n      receivers: [otlp]\n      exporters: [otlphttp/ket, otlphttp/grafana_cloud]\n",
    alloy: 'otelcol.receiver.otlp "default" {\n  http {}\n}\n',
    env: { OTEL_EXPORTER_OTLP_ENDPOINT: "https://ket.example.com/otlp" },
    notes: ["The access policy needs metrics:write, logs:write and traces:write."],
    token: null,
  },
  "obs.query": {
    shape: "trace_search",
    result: {
      traces: ["GET /cart", "POST /pay", "GET /items", "POST /login"].map((root_name, i) => ({
        trace_id: `5b8efff79803810${i}`,
        root_service: i % 2 ? "checkout" : "web",
        root_name,
        start_ms: now - i * 41_000,
        duration_ms: 120 + i * 31,
        span_count: 9,
        error_count: 0,
      })),
    },
    sources: [
      {
        name: "grafana-cloud",
        type: "integration",
        kind: "grafana_cloud",
        status: "ok",
        error: null,
        partial: false,
        took_ms: 184,
        items: 4,
      },
    ],
    partial: false,
    cached: false,
  },
  "otel_settings.get": {
    env_id: "env_production",
    endpoint: "/otlp",
    enabled: true,
    accept_publishable_keys: true,
    store: "forward_only",
    warnings: [
      "received metrics are neither stored nor forwarded: no enabled forward rule of an integration that is on takes them. Add one (forward_rules.create) or set store: all",
    ],
    max_items: 10_000,
    max_attributes: 128,
    max_attribute_value_bytes: 4096,
    max_log_body_bytes: 65_536,
    max_span_events: 128,
    max_span_links: 128,
    max_series_per_metric: 10_000,
    federation_cache_s: 30,
    max_forward_rules: 32,
    max_forward_destinations: 20,
  },
  "tracing_settings.get": {
    env_id: "env_production",
    enabled: true,
    sample: 0.1,
    propagate_origins: ["self", "https://api.example.com"],
    browser: {
      page_load: true,
      fetch: true,
      xhr: true,
      routes: true,
      vitals: true,
      interactions: false,
      long_tasks: false,
      resources: false,
    },
    mobile: { app_start: true, screens: true, http: true, frames: true },
    event_trace_ids: true,
  },
};

const shot = (name: string, route: string, over: Partial<Shot> = {}): Shot => ({
  name,
  area: "peering",
  route,
  ops: route.startsWith(ORG) ? orgOps : envOps,
  ...over,
});
const ket = `${ENV}/integrations/int_ket`;
const gc = `${ENV}/integrations/int_gc`;

export const PEERING_SHOTS: Shot[] = [
  shot("shares", ORG),
  shot("shares-empty", ORG, { ops: { ...orgOps, "ket_shares.list": { shares: [], next: null } } }),
  shot("share-editor", ORG, {
    play: async (page) => {
      await page.getByRole("button", { name: "New share" }).click();
      const sheet = page.getByRole("dialog");
      await sheet.getByLabel("Name").fill("Northwind reporting");
      await sheet.getByRole("button", { name: "Add Events filter" }).click();
      await sheet.locator(".monaco-editor").first().click();
      await page.keyboard.insertText('props.region == "eu"');
      await sheet.getByRole("button", { name: "Test filter" }).click();
      await sheet.getByText("31 of the newest 50 rows pass").waitFor();
    },
  }),
  shot("share-ops", ORG, {
    play: async (page) => {
      await page.getByRole("button", { name: "New share" }).click();
      const pick = page.getByRole("dialog").getByRole("button", { name: "Pick", exact: true });
      await pick.click();
      await page.getByText("sql.query").scrollIntoViewIfNeeded();
    },
  }),
  shot("share", `${ORG}/shr_1`),
  shot("requests", `${ORG}/requests`),
  shot("approve", `${ORG}/requests`, {
    play: async (page) => {
      await page.getByRole("button", { name: "Review" }).first().click();
      const sheet = page.getByRole("dialog");
      await sheet.getByLabel("End of the code").fill("92XB");
      await sheet.getByRole("button", { name: "Logs" }).click();
      await sheet.getByRole("button", { name: "Write" }).click();
    },
  }),
  shot("integrations-waiting", `${ENV}/integrations`),
  shot("connect", `${ENV}/integrations`, {
    play: async (page) => {
      await page.getByRole("button", { name: "Add integration" }).click();
      const sheet = page.getByRole("dialog");
      await sheet.getByRole("button", { name: "Ket", exact: true }).click();
      await sheet.getByRole("button", { name: "Ask for access" }).click();
      await sheet.getByLabel("Address of the other Ket").fill("https://ket.tailspin.example");
    },
  }),
  shot("connect-code", `${ENV}/integrations`, {
    ops: {
      ...envOps,
      "ket_peers.pair": (envOps["ket_peers.pairings"] as { pairings: unknown[] }).pairings[0],
      "ket_peers.pair_status": (envOps["ket_peers.pairings"] as { pairings: unknown[] })
        .pairings[0],
    },
    play: async (page) => {
      await page.getByRole("button", { name: "Add integration" }).click();
      const sheet = page.getByRole("dialog");
      await sheet.getByRole("button", { name: "Ket", exact: true }).click();
      await sheet.getByRole("button", { name: "Ask for access" }).click();
      await sheet.getByLabel("Address of the other Ket").fill("https://ket.tailspin.example");
      await sheet.getByRole("button", { name: "Send request" }).click();
      await sheet.getByText("K8HP").waitFor();
    },
  }),
  shot("create-matrix", `${ENV}/integrations`, {
    play: async (page) => {
      await page.getByRole("button", { name: "Add integration" }).click();
      await page.getByRole("dialog").getByRole("button", { name: "Grafana Cloud" }).click();
      await page.getByRole("table", { name: "What it can do" }).waitFor();
    },
  }),
  shot("peer", ket),
  shot("peer-identity", ket, {
    ops: {
      ...envOps,
      "ket_peers.ops": {
        peer: {
          ...PEER,
          seen_instance_id: "01JGB2M8D5S0E7H3Q9PXA4KCVN",
          error_code: "peer_identity_changed",
          error: "Another instance answered",
        },
        ops: [],
        next: null,
      },
    },
  }),
  shot("peer-ops", `${ket}?tab=ops`),
  shot("peer-try", `${ket}?tab=ops`, {
    play: async (page) => {
      await page.getByRole("button", { name: "flags.get", exact: true }).click();
      const sheet = page.getByRole("dialog");
      await sheet.getByLabel("project_id").fill("prj_01h455vb4pex5vsknk084sn02q");
      await sheet.getByLabel("key", { exact: true }).fill("new-checkout");
      await sheet.getByRole("button", { name: "Run" }).click();
      await sheet.getByText("rollout").first().waitFor();
    },
  }),
  shot("peer-sync", `${ket}?tab=sync`),
  shot("peer-push", `${ket}?tab=forwarding`),
  shot("peer-queries", `${ket}?tab=queries`, {
    play: async (page) => {
      await page.getByRole("button", { name: "Run" }).click();
      await page.getByText("add_to_cart").waitFor();
    },
  }),
  shot("obs-install", gc),
  shot("obs-pull", `${gc}?tab=pull`),
  shot("obs-federation", `${gc}?tab=federation`, {
    play: async (page) => {
      await page.getByRole("button", { name: "Run" }).click();
      await page.getByText("POST /pay").waitFor();
    },
  }),
  shot("obs-backfill", `${gc}?tab=backfill`, {
    play: async (page) => {
      await page.getByRole("button", { name: "Backfill" }).last().click();
      await page.getByRole("dialog").waitFor();
    },
  }),
  shot("forwarding", `${gc}?tab=forwarding`),
  shot("forward-rule", `${gc}?tab=forwarding`, {
    play: async (page) => {
      await page.getByRole("button", { name: "Actions for Checkout errors" }).click();
      await page.getByRole("menuitem", { name: "Edit rule" }).click();
      await page.getByText("Merged").or(page.getByText("card declined")).first().waitFor();
    },
  }),
  shot("receiver", `${ENV}/observability?tab=receiver`),
  shot("sdk-tracing", `${ENV}/observability?tab=tracing`),
];
