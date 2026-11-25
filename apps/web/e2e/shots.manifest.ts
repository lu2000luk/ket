// The screenshot harness' route manifest (DESIGN.md "Process"): each entry is a route, the area it belongs to
// (the PNG folder and the `--grep @<area>` tag) and the mocked Ops it needs, keyed by Op name like @ket/api's mock
// server (a value or a function of the input). Unmocked Ops answer 501, so a missing fixture shows as an error
// state in the PNG. Area agents add their routes here.
import { PERMISSIONS } from "../src/lib/api/ops.gen";

export type Fixture = unknown | ((input: Record<string, unknown>) => unknown);

export interface Shot {
  /** the PNG name inside the area folder */
  name: string;
  area: string;
  route: string;
  ops?: Record<string, Fixture>;
  /** replaces the default signed-in member (`/me`) */
  me?: unknown;
  /** waits for this text before the screenshot (default: the page's h1) */
  waitFor?: string;
}

const env = (slug: string, kind: string) => ({
  id: `env_${slug}`,
  slug,
  name: slug[0].toUpperCase() + slug.slice(1),
  kind,
});
const perms = [...PERMISSIONS];

/** A member who can see everything: org acme (Acme Inc) → projects app, web → production, staging, dev. */
export const ME = {
  member: { id: "mem_1", email: "ada@example.com", name: "Ada Lovelace" },
  orgs: [
    {
      id: "org_acme",
      slug: "acme",
      name: "Acme Inc",
      role: "owner",
      permissions: perms,
      projects: ["app", "web"].map((p) => ({
        id: `prj_${p}`,
        slug: p,
        name: p === "app" ? "Mobile app" : "Marketing site",
        timezone: "Europe/Rome",
        role: null,
        permissions: perms,
        environments: [
          env("production", "production"),
          env("staging", "staging"),
          env("dev", "development"),
        ],
      })),
    },
  ],
  csrf_token: "csrf",
  session: { id: "mss_1", expires_at: "2099-01-01T00:00:00Z", sudo_until: null },
  features: {},
};

// --- deterministic data ------------------------------------------------------------------------------------------

/** A smooth, deterministic daily/hourly pattern (no randomness: screenshots compare across runs). */
const wave = (i: number, base: number, amp: number) =>
  Math.round(base + amp * Math.sin(i / 2.3) + (amp / 3) * Math.cos(i / 0.9));

function buckets(input: Record<string, unknown>, interval: string) {
  const from = Date.parse(
    String(input.from ?? new Date(Date.now() - 7 * 86_400_000).toISOString()),
  );
  const to = Date.parse(String(input.to ?? new Date().toISOString()));
  const step = interval === "hour" ? 3_600_000 : 86_400_000;
  const out: string[] = [];
  for (let t = Math.ceil(from / step) * step; t < to; t += step)
    out.push(new Date(t).toISOString());
  return out;
}

/** The previous-period call of a range ends at least half an hour ago (the current one ends now). */
const isPrevious = (input: Record<string, unknown>) =>
  Date.parse(String(input.to ?? new Date().toISOString())) < Date.now() - 30 * 60_000;

const EVENTS = [
  ["$pageview", 48210, 9120],
  ["$screen", 31877, 6402],
  ["signup_started", 4120, 3980],
  ["signup_completed", 2988, 2950],
  ["checkout_started", 1874, 1402],
  ["purchase", 1210, 1055],
  ["feature_flag_called", 960, 512],
  ["search_performed_with_a_very_long_event_name_from_the_legacy_tracker", 742, 401],
  ["$exception", 318, 120],
  ["share_clicked", 77, 64],
] as const;

export const overviewOps: Record<string, Fixture> = {
  "events.volume": (input: Record<string, unknown>) => {
    if (input.interval === "total")
      return {
        rows: EVENTS.map(([event, count, users]) => ({ event, count, users, bucket: null })),
      };
    const prev = isPrevious(input);
    return {
      rows: buckets(input, String(input.interval)).map((bucket, i) => ({
        event: "$pageview",
        bucket,
        count: wave(i, prev ? 5200 : 6100, 1400),
        users: wave(i, 900, 200),
      })),
    };
  },
  "ai_spend.query": (input: Record<string, unknown>) => {
    const prev = isPrevious(input);
    return {
      period: input.period,
      timezone: "Europe/Rome",
      rows: buckets(input, String(input.period)).map((window_start, i) => ({
        window_start,
        requests: wave(i, prev ? 820 : 760, 180),
        tokens: wave(i, 410_000, 90_000),
        cost_micros: wave(i, prev ? 3_900_000 : 4_600_000, 900_000),
        group: null,
      })),
    };
  },
  "issues.list": {
    issues: [
      [
        "iss_1",
        "APP-142",
        "TypeError: Cannot read properties of undefined (reading 'items')",
        "escalating",
        1932,
      ],
      ["iss_2", "APP-139", "NetworkError when attempting to fetch resource", "regressed", 812],
      ["iss_3", "APP-101", "ANR in MainActivity.onResume", "ongoing", 233],
      ["iss_4", "APP-150", "SIGSEGV in libgfx.so at 0x7f3a", "new", 12],
    ].map(([id, short_id, title, substatus, times_seen], k) => ({
      id,
      short_id,
      title,
      status: "unresolved",
      substatus,
      level: "error",
      times_seen,
      last_seen_at: new Date(Date.now() - (k + 1) * 47 * 60_000).toISOString(),
    })),
    next: null,
  },
  "audit.list": {
    entries: [
      ["flags.toggle", "member", "checkout-v2", 12],
      ["scripts.deploy", "member", "scr_welcome_email", 64],
      ["ai_budgets.update", "agent", "bud_team", 190],
      ["keys.create", "member", "key_ios", 1440],
      ["environments.update", "system", "env_staging", 4300],
    ].map(([op, actor_kind, resource_id, mins], i) => ({
      id: `aud_${i}`,
      op,
      actor_kind,
      actor_id: "mem_1",
      resource_id,
      at: new Date(Date.now() - (mins as number) * 60_000).toISOString(),
    })),
    next: null,
  },
};

const empty = (key: string) => ({ [key]: [], next: null });

// --- analytics backend (11 §13, #205) ------------------------------------------------------------------------------

const CAPS = {
  clickhouse: {
    cluster: false,
    native_ttl: true,
    insert_dedup: "token",
    rollups: "mv",
    uniq_state: "sketch",
    delete_predicate: "any",
    update: "mutation",
    physical_purge: "mask",
    fold: "native",
    canon: "udf",
    editor_isolation: "db_users",
    server_export: ["s3", "azure", "url", "file"],
    sample: "sample_clause",
    async_query: true,
  },
  duckdb: {
    cluster: false,
    native_ttl: false,
    insert_dedup: "token_table",
    rollups: "writer",
    uniq_state: "exploded",
    delete_predicate: "any",
    update: "sync",
    physical_purge: "rewrite",
    fold: "native",
    canon: "macro",
    editor_isolation: "parse_tree",
    server_export: ["file"],
    sample: "hash_predicate",
    async_query: true,
  },
  doris: {
    cluster: true,
    native_ttl: "partial",
    insert_dedup: "label",
    rollups: "writer",
    uniq_state: "hll",
    delete_predicate: "key_only",
    update: "sync",
    physical_purge: "compaction",
    fold: "udaf",
    canon: "join",
    editor_isolation: "db_users",
    server_export: ["s3"],
    sample: "hash_predicate",
    async_query: true,
  },
};
const analyticsInfo = (backend: keyof typeof CAPS, over: Record<string, unknown> = {}) => ({
  backend,
  backends: ["clickhouse", "duckdb", "doris"],
  version: { clickhouse: "25.8.33.6", duckdb: "v1.4.2", doris: "3.0.8" }[backend],
  database: "ket",
  configured: true,
  running: true,
  reachable: true,
  dialects: ["ketql", backend],
  capabilities: CAPS[backend],
  freeze: { available: false, frozen: false, since: null, by: null },
  janitor: null,
  backup: null,
  ...over,
});
const adminHealth = {
  node: {
    name: "ket@10.0.0.4",
    version: "0.1.0",
    roles: ["edge", "api", "jobs"],
    admin_port: 9090,
  },
  cluster: { nodes: ["ket@10.0.0.4"], roles: { api: ["ket@10.0.0.4"] } },
  ready: true,
  checks: { app_db: "ok", clickhouse: "ok", wal: "ok", batchers: "ok" },
  details: {},
  queues: [],
};
const adminSettingsOps = (info: unknown) => ({
  "instance.analytics_info": info,
  "admin.config": {
    config: {
      analytics_db: "duckdb",
      http_port: 8080,
      app_db_url: "postgres://ket:[REDACTED]@db/ket",
    },
    env_vars: ["KET_ANALYTICS_DB", "KET_HTTP_PORT", "KET_APP_DB_URL"],
  },
  "vault.status": { backend: "keyring", active_kid: "k1", kids: [{ kid: "k1", values: 12 }] },
  "plugins.list": { enabled: false, plugins: [] },
});
const sqlSchema = (dialect: string) => ({
  dialect,
  views: [
    {
      name: "events",
      columns: [
        { name: "uuid", type: "UUID" },
        { name: "event", type: "VARCHAR" },
        { name: "timestamp", type: "TIMESTAMP WITH TIME ZONE" },
        { name: "properties", type: "JSON" },
      ],
    },
    { name: "users", columns: [{ name: "user_id", type: "VARCHAR" }] },
  ],
  properties: [{ scope: "event", key: "plan", type: "String" }],
  group_types: [],
  cohorts: [],
});
const oldInsight = {
  id: "ins_old",
  project_id: "prj_app",
  name: "Weekly uniques (ClickHouse era)",
  description: "Saved before the move to DuckDB",
  query: {
    kind: "sql",
    dialect: "clickhouse",
    query:
      "SELECT toStartOfWeek(timestamp) AS w, uniq(user_id) AS users\nFROM events\nGROUP BY w\nORDER BY w",
    viz: { type: "table" },
  },
  view_name: null,
  created_by: "mem_1",
  created_at: "2026-10-01T00:00:00Z",
  updated_at: "2026-10-01T00:00:00Z",
};
const sqlOps = (dialect: string) => ({
  "sql.schema": sqlSchema(dialect),
  "sql.history": { runs: [], next: null },
  "insights.list": {
    insights: [
      oldInsight,
      {
        ...oldInsight,
        id: "ins_new",
        name: "Signups by plan",
        description: null,
        query: { ...oldInsight.query, dialect: "ketql" },
      },
    ],
  },
  "insights.get": oldInsight,
});

// raw SQL needs pii:read, which no Op checks (so it is not in PERMISSIONS)
const sqlMe = {
  ...ME,
  orgs: ME.orgs.map((o) => ({
    ...o,
    projects: o.projects.map((pr) => ({ ...pr, permissions: [...pr.permissions, "pii:read"] })),
  })),
};

export const ANALYTICS_SHOTS: Shot[] = [
  {
    area: "analytics",
    name: "health-clickhouse",
    route: "/admin/health",
    ops: { "admin.health": adminHealth, "instance.analytics_info": analyticsInfo("clickhouse") },
  },
  {
    area: "analytics",
    name: "settings-duckdb",
    route: "/admin/settings",
    ops: adminSettingsOps(
      analyticsInfo("duckdb", {
        janitor: { last_run_at: "2026-11-25T03:00:00Z", deleted: 18234 },
        backup: { last_run_at: "2026-11-25T02:00:00Z", status: "succeeded" },
      }),
    ),
  },
  {
    area: "analytics",
    name: "settings-doris-frozen",
    route: "/admin/settings",
    ops: adminSettingsOps(
      analyticsInfo("doris", {
        reachable: false,
        version: null,
        freeze: {
          available: true,
          frozen: true,
          since: "2026-11-25T09:30:00Z",
          by: "ada@example.com",
        },
      }),
    ),
  },
  {
    area: "analytics",
    name: "sql-duckdb",
    route: "/acme/app/production/sql",
    ops: sqlOps("duckdb"),
    me: sqlMe,
    waitFor: "Column types are DuckDB types.",
  },
  {
    area: "analytics",
    name: "sql-needs-rewrite",
    route: "/acme/app/production/sql?insight=ins_old",
    ops: sqlOps("duckdb"),
    me: sqlMe,
    waitFor: "Rewrite needed",
  },
];

export const SHOTS: Shot[] = [
  { area: "shell", name: "overview", route: "/acme/app/production", ops: overviewOps },
  {
    area: "shell",
    name: "overview-ai-spend",
    route: "/acme/app/staging?metric=ai_spend&range=30d",
    ops: overviewOps,
  },
  {
    area: "shell",
    name: "overview-empty",
    route: "/acme/web/dev",
    ops: {
      "events.volume": { rows: [] },
      "ai_spend.query": { rows: [] },
      "issues.list": empty("issues"),
      "audit.list": empty("entries"),
    },
  },
  {
    area: "shell",
    name: "overview-error",
    route: "/acme/app/production",
    ops: { "issues.list": empty("issues"), "audit.list": empty("entries") },
  },
  { area: "shell", name: "org", route: "/acme" },
  { area: "shell", name: "account-profile", route: "/account/profile" },
  { area: "shell", name: "account-appearance", route: "/account/appearance" },
  { area: "shell", name: "not-found", route: "/acme/nope", waitFor: "Page not found" },
  {
    area: "flags",
    name: "list",
    route: "/acme/app/production/flags",
    ops: {
      "flags.list": {
        flags: [
          { key: "checkout-v2", name: "Checkout v2", enabled: true, value_type: "boolean" },
          { key: "new-onboarding", name: "New onboarding", enabled: false, value_type: "boolean" },
          { key: "pricing-page-experiment", name: null, enabled: true, value_type: "string" },
        ],
        next: null,
      },
    },
  },
  { area: "gallery", name: "components", route: "/spike/gallery" },
  ...ANALYTICS_SHOTS,
];
