// The screenshot harness' route manifest (DESIGN.md "Process"): each entry is a route, the area it belongs to
// (the PNG folder and the `--grep @<area>` tag) and the mocked Ops it needs, keyed by Op name like @ket/api's mock
// server (a value or a function of the input). Unmocked Ops answer 501, so a missing fixture shows as an error
// state in the PNG. Area agents add their routes here.
import type { Page } from "@playwright/test";
import { PERMISSIONS } from "../src/lib/api/ops.gen";
import { cssText, PRESETS, type Triple } from "../src/lib/theme-derive";
import { OVERVIEW_FALLBACK } from "../src/lib/views";
import { AGENT_CHANGE_SHOTS, AGENT_SHOTS } from "./agent-fixtures";
import { AI_OBS_SHOTS } from "./ai-obs.fixtures";
import { FLAG_SHOTS } from "./flags.fixtures";
import { liveStream, peopleOps } from "./people.fixtures";
import { AD_SPEND_SHOTS } from "./shots.ad-spend";
import { AI_CONFIG_SHOTS } from "./shots.ai-config";
import { ALERT_SHOTS } from "./shots.alerts";
import { ANNOTATION_SHOTS } from "./shots.annotations";
import { BACKUP_SHOTS } from "./shots.backups";
import { BROADCAST_SHOTS } from "./shots.broadcasts";
import { cloudflareShots } from "./shots.cloudflare";
import { CRASH_SHOTS } from "./shots.crash";
import { DOCS_SHOTS } from "./shots.docs";
import { DSR_FORM_SHOTS } from "./shots.dsr-forms";
import { EXTERNAL_SHOTS } from "./shots.external";
import { FORGE_SHOTS } from "./shots.forges";
import { GIT_SHOTS } from "./shots.git";
import { GRAFANA_JSON_SHOTS } from "./shots.grafana-json";
import { GUARD_SHOTS } from "./shots.guards";
import { HELPER_SHOTS } from "./shots.helpers";
import { ICON_SHOTS } from "./shots.icons";
import { importShots } from "./shots.imports";
import { insightShots } from "./shots.insights";
import { INTEGRATION_SHOTS } from "./shots.integrations";
import { JOURNEY_SHOTS } from "./shots.journeys";
import { LEGAL_SHOTS } from "./shots.legal";
import { LIVE_BOARD_SHOTS } from "./shots.live-boards";
import { MARKETING_SHOTS } from "./shots.marketing";
import { menuShots } from "./shots.menus";
import { NODE_SHOTS } from "./shots.nodes";
import { OBS_TILE_SHOTS } from "./shots.obs-tiles";
import { OBSERVABILITY_SHOTS } from "./shots.observability";
import { OTEL_SHOTS } from "./shots.otel";
import { PEERING_SHOTS } from "./shots.peering";
import { railwayShots } from "./shots.railway";
import { reportShots } from "./shots.reports";
import { REQUEST_SHOTS } from "./shots.requests";
import { SCRIPT_SHOTS } from "./shots.scripts";
import { SETTINGS_SHOTS, SETTINGS_SHOTS_2, SETTINGS_SHOTS_3 } from "./shots.settings";
import { shareShots } from "./shots.shares";
import { ssoShots } from "./shots.sso";
import { UI_KIT_SHOTS } from "./shots.ui-kit";
import { viewShots } from "./shots.views";
import { WIDGET_SHOTS } from "./shots.widgets";

export type Fixture = unknown | ((input: Record<string, unknown>) => unknown);

/** storage for a light and a dark personal theme, as lib/theme.ts setTriple writes it */
const themes = (light: Triple, dark: Triple): Record<string, string> => ({
  "ket:theme:light": JSON.stringify(light),
  "ket:theme:light:css": cssText(light),
  "ket:theme:dark": JSON.stringify(dark),
  "ket:theme:dark:css": cssText(dark),
});

export interface Shot {
  /** the PNG name inside the area folder */
  name: string;
  area: string;
  route: string;
  ops?: Record<string, Fixture>;
  /** non-Op session routes by "METHOD /path" below /api/v1 (e.g. "GET /me/sessions") */
  requests?: Record<string, unknown>;
  /** replaces the default signed-in member (`/me`); null answers 401 (signed out: login) */
  me?: unknown;
  /** fields merged into the `/instance` answer (e.g. `auth_methods`) */
  instance?: Record<string, unknown>;
  /** waits for this text before the screenshot (default: the page's h1) */
  waitFor?: string;
  /** localStorage entries set before the app loads (sidebar pins, rail, collapsed sections) */
  storage?: Record<string, string>;
  /** the body of an SSE route (`text/event-stream`, e.g. the live tail), keyed by path suffix */
  sse?: Record<string, string>;
  /** the page sees its SSE streams as still open after the body ends (no reconnect state; e.g. a live board) */
  sseOpen?: boolean;
  /** then clicks the button with this name and shoots the dialog it opens */
  click?: string;
  /** the item of the menu that `click` opened, which opens the dialog */
  item?: string;
  /** then, inside that dialog: click a control by role and name, or fill a textbox by its label */
  steps?: ({ click: string; role?: "button" | "switch" } | { fill: string; value: string })[];
  /** steps after the page settled, before the shot: open a menu, hover for a tooltip, toggle a picker */
  play?: (page: Page) => Promise<void>;
  /** buttons (accessible names) clicked in order once the page is loaded: open a chip, a menu */
  clicks?: string[];
  /** only these viewport widths (default: every width of the harness) */
  widths?: number[];
  /** the page holds sandboxed preview frames: settle on the page's own requests instead of Chromium's networkidle */
  frames?: boolean;
}

const env = (slug: string, kind: string) => ({
  id: `env_${slug}`,
  slug,
  name: slug[0].toUpperCase() + slug.slice(1),
  kind,
});
// an owner also holds the special permissions (Ket.Authz @specials) that no Op declares, e.g. pii:read
const perms = [...PERMISSIONS, "pii:read", "insights:admin"];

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

/** `dashboards.view` of the Overview (15 §5, owner item 3o) */
const overviewView = (over: Record<string, unknown> = {}) => ({
  view_key: "overview",
  name: "Overview",
  source: "default",
  id: null,
  tiles: OVERVIEW_FALLBACK,
  variables: { range: "7d" },
  version: 1,
  base_version: null,
  update_available: false,
  hidden_tiles: 0,
  project_customized: false,
  updated_at: null,
  ...over,
});

export const overviewOps: Record<string, Fixture> = {
  "dashboards.view": overviewView(),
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

const personalTiles = [
  {
    id: "kpis",
    type: "widget",
    widget: "kpi_strip",
    config: { metrics: ["events", "ai_spend"] },
    w: 8,
    h: 5,
  },
  { id: "k1", type: "widget", widget: "kpi", config: { metric: "ai_requests" }, w: 4, h: 2 },
  {
    id: "n1",
    type: "text",
    title: "This week",
    text: "Checkout v2 rolls out to **50 %** on Thursday. Watch `purchase` and the APP-142 crash rate.",
    w: 4,
    h: 3,
  },
  {
    id: "top_issues",
    type: "widget",
    widget: "issues.top_unresolved",
    config: { limit: 5 },
    w: 7,
    h: 4,
  },
  { id: "top_events", type: "widget", widget: "events.top", config: { limit: 8 }, w: 5, h: 4 },
];
const viewOps = {
  ...overviewOps,
  "dashboards.view": overviewView({
    source: "personal",
    id: "dsh_p",
    tiles: personalTiles,
    base_version: 1,
    project_customized: true,
    hidden_tiles: 1,
    updated_at: "2026-11-30T10:00:00Z",
  }),
  "insights.list": { insights: [], next: null },
  "dashboards.widgets": {
    widgets: [
      ["kpi_strip", 12, 4],
      ["kpi", 3, 2],
      ["events.top", 6, 4],
      ["issues.top_unresolved", 6, 4],
      ["audit.recent", 12, 4],
    ].map(([key, w, h]) => ({
      key,
      area: "overview",
      w,
      h,
      permissions: [],
      config: {},
      available: true,
    })),
  },
};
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
  "instance_settings.get": {
    restart_allowed: false,
    settings: [
      {
        key: "workerd_procs",
        env_var: "KET_WORKERD_PROCS",
        type: "integer",
        min: 1,
        unit: null,
        value: 4,
        default: 1,
        source: "instance",
        restart: true,
      },
      {
        key: "scripts_allow_http",
        env_var: "KET_SCRIPTS_ALLOW_HTTP",
        type: "bool",
        value: true,
        default: false,
        source: "env",
        restart: false,
      },
      ...(
        [
          ["session_ttl_days", 14, 7, 1, 365, "days"],
          ["upload_max_mb", 200, 200, 1, 2048, "MB"],
          ["webhook_delivery_retention_days", 30, 30, 1, 365, "days"],
          ["job_history_retention_days", 30, 90, 1, 365, "days"],
        ] as const
      ).map(([key, dflt, value, min, max, unit]) => ({
        key,
        env_var: `KET_${key.toUpperCase()}`,
        type: "integer",
        min,
        max,
        unit,
        value,
        default: dflt,
        source: value === dflt ? "default" : "instance",
        restart: false,
      })),
    ],
  },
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

const PAGE_SHOTS: Shot[] = [
  // owner item 3o: the editable Overview (a personal layout, edit mode, the add-tile menu, widgets on a dashboard)
  { area: "views", name: "overview-default", route: "/acme/app/production", ops: overviewOps },
  { area: "views", name: "overview-personal", route: "/acme/app/production", ops: viewOps },
  {
    area: "views",
    name: "overview-edit",
    route: "/acme/app/production",
    ops: viewOps,
    clicks: ["Customize"],
    widths: [1280, 768],
  },
  {
    area: "views",
    name: "overview-edit-add",
    route: "/acme/app/production",
    ops: viewOps,
    clicks: ["Customize", "Add tile"],
    widths: [1280],
    play: async (page) => {
      await page.getByRole("menuitem", { name: "KPI", exact: true }).hover();
      await page.getByRole("menuitem", { name: "Events", exact: true }).waitFor();
    },
  },
  {
    area: "views",
    name: "dashboard-widgets",
    route: "/acme/app/production/dashboards/dsh_w",
    ops: {
      ...viewOps,
      "dashboards.get": {
        id: "dsh_w",
        project_id: "prj_app",
        name: "Overview (copy)",
        description: null,
        tiles: personalTiles,
        variables: { range: "7d" },
        created_by: "mem_1",
        created_at: "2026-11-30T10:00:00Z",
        updated_at: "2026-11-30T10:00:00Z",
      },
    },
    widths: [1280],
  },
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
  {
    // pins, a sub-page (a tab of Repository) in a section that starts collapsed (it opens for the current page)
    area: "shell",
    name: "sidebar-pins-subpage",
    route: "/acme/app/production/deploy-requests",
    storage: {
      "ket:nav:pins:mem_1:prj_app": JSON.stringify([
        { path: "/flags", label: "Flags" },
        { path: "/insights/ins_1", label: "Weekly signups by plan and country" },
      ]),
      "ket:nav:sections:mem_1": JSON.stringify({ analytics: false }),
    },
    ops: {
      "deploy_requests.list": {
        deploy_requests: [
          {
            id: "dpr_1",
            env_id: "env_production",
            status: "pending",
            source: "push",
            branch: "env/production",
            commit: "9f2c1e07a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6",
            created_by: "mem_2",
            changes: [{ slug: "welcome-email" }, { slug: "nightly-digest" }],
            message: "Send the welcome email with the plan the user picked",
            created_at: new Date(Date.now() - 42 * 60_000).toISOString(),
          },
          {
            id: "dpr_2",
            env_id: "env_production",
            status: "pending",
            source: "dashboard",
            branch: "env/production",
            commit: "1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b",
            created_by: "mem_1",
            changes: [{ slug: "stripe-revenue" }],
            message: "",
            created_at: new Date(Date.now() - 5 * 3_600_000).toISOString(),
          },
        ],
        next: null,
      },
    },
  },
  {
    area: "shell",
    name: "sidebar-rail",
    route: "/acme/app/production/flags",
    storage: { "ket:panel:sidebar": "rail" },
    ops: { "flags.list": { flags: [], next: null } },
  },
  {
    // personal themes (DESIGN.md "Color" -> "Derivation"): tinted backgrounds with their own accents
    area: "shell",
    name: "overview-paper-midnight",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: themes(PRESETS.paper, PRESETS.midnight),
  },
  {
    // the contrast input at 80
    area: "shell",
    name: "overview-high-contrast",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: themes(PRESETS["light-contrast"], PRESETS["dark-contrast"]),
  },
  { area: "shell", name: "org", route: "/acme" },
  {
    // generated glass avatars (DESIGN.md "Avatars and entity icons")
    area: "shell",
    name: "org-members",
    route: "/acme/settings/members",
    ops: {
      "members.list": {
        members: [
          {
            id: "mem_1",
            email: "ada@example.com",
            name: "Ada Lovelace",
            role: "owner",
            grants: [],
            disabled: false,
            created_at: "2026-01-04T10:00:00Z",
          },
          {
            id: "mem_2",
            email: "grace@example.com",
            name: "Grace Hopper",
            role: "admin",
            grants: [],
            disabled: false,
            created_at: "2026-03-12T10:00:00Z",
          },
          {
            id: "mem_3",
            email: "linus@example.com",
            name: null,
            role: "member",
            grants: [],
            disabled: true,
            created_at: "2026-06-01T10:00:00Z",
          },
        ],
      },
    },
  },
  { area: "shell", name: "account-profile", route: "/account/profile" },
  { area: "shell", name: "account-appearance", route: "/account/appearance" },
  {
    // a personal theme that is no preset: teal on a warm light background, amber on a green-tinted dark one
    area: "shell",
    name: "account-appearance-custom",
    route: "/account/appearance",
    storage: themes(
      { background: [0.97, 0.012, 80], accent: [0.55, 0.12, 190], contrast: 45 },
      { background: [0.22, 0.02, 150], accent: [0.75, 0.16, 70], contrast: 20 },
    ),
  },
  { area: "shell", name: "not-found", route: "/acme/nope", waitFor: "Page not found" },
  ...peopleShots(),
  ...FLAG_SHOTS,
  ...AGENT_CHANGE_SHOTS,
  { area: "gallery", name: "components", route: "/spike/gallery" },
  ...insightShots(ME),
  ...SCRIPT_SHOTS,
  ...EXTERNAL_SHOTS,
  ...CRASH_SHOTS,
  ...AI_CONFIG_SHOTS,
  ...AI_OBS_SHOTS.map((s) => ({ area: "ai-obs", ...s })),
  ...SETTINGS_SHOTS,
  ...BACKUP_SHOTS,
  ...SETTINGS_SHOTS_2,
  ...SETTINGS_SHOTS_3,
  ...ssoShots(ME),
  ...INTEGRATION_SHOTS,
  ...importShots(),
  ...ALERT_SHOTS,
  ...WIDGET_SHOTS,
  ...DSR_FORM_SHOTS,
  ...UI_KIT_SHOTS,
  ...AD_SPEND_SHOTS,
  ...ANNOTATION_SHOTS,
  ...viewShots([...CRASH_SHOTS, ...FLAG_SHOTS]),
  ...shareShots,
  ...reportShots,
  ...AGENT_SHOTS,
  ...HELPER_SHOTS,
  ...GUARD_SHOTS,
  ...GIT_SHOTS,
  ...FORGE_SHOTS,
  ...ICON_SHOTS,
  ...PEERING_SHOTS,
  ...OTEL_SHOTS,
  ...REQUEST_SHOTS,
  ...MARKETING_SHOTS,
  ...JOURNEY_SHOTS,
  ...BROADCAST_SHOTS,
  ...OBSERVABILITY_SHOTS,
  ...OBS_TILE_SHOTS,
  ...LIVE_BOARD_SHOTS,
  ...LEGAL_SHOTS,
  ...GRAFANA_JSON_SHOTS,
  ...NODE_SHOTS,
  ...DOCS_SHOTS,
  ...cloudflareShots,
  ...railwayShots(overviewOps),
  // DESIGN.md "Opinionated forms": rare fields closed as chips, then one opened
  ...[
    ["new-flag", ["New flag"]],
    ["new-flag-description", ["New flag", "Add Description"]],
    ["new-flag-permanent", ["New flag", "Add Permanent (never stale)"]],
  ].map(([name, click]) => ({
    area: "forms",
    name: name as string,
    route: "/acme/app/production/flags",
    ops: { "flags.list": { flags: [], next: null } },
    clicks: click as string[],
  })),
  {
    area: "forms",
    name: "new-environment",
    route: "/acme/app/production/settings/environments",
    ops: { "environments.list": { environments: [], next: null } },
    clicks: ["Create environment"],
  },
  // --- interaction states (DESIGN.md "Product philosophy" 3): open layers grow from their trigger ----------------
  {
    area: "interact",
    name: "menu-open",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: { "ket:panel:sidebar": "open" },
    play: async (page) => {
      await page.getByRole("button", { name: "Create new" }).click();
      await page.getByRole("menu").waitFor();
    },
  },
  {
    area: "interact",
    name: "switcher-open",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: { "ket:panel:sidebar": "open" },
    play: async (page) => {
      await page.getByRole("button", { name: /^Project: / }).click();
      await page.getByRole("dialog").waitFor();
    },
  },
  {
    area: "interact",
    name: "submenu-open",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: { "ket:panel:sidebar": "open" },
    play: async (page) => {
      await page.getByRole("button", { name: /^Account menu/ }).click();
      await page.getByRole("menuitem", { name: "Presets" }).hover();
      await page.getByRole("menuitemradio", { name: "Midnight" }).waitFor();
    },
  },
  {
    area: "interact",
    name: "tooltip",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: { "ket:panel:sidebar": "open" },
    play: async (page) => {
      await page.getByRole("button", { name: "Collapse sidebar" }).hover();
      await page.locator("[data-slot=tooltip-popup]").waitFor();
    },
  },
  {
    area: "interact",
    name: "sidebar-edge-hover",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: { "ket:panel:sidebar": "open" },
    play: async (page) => {
      const edge = page.getByRole("separator", { name: "Resize sidebar" });
      const box = await edge.boundingBox();
      if (box) await page.mouse.move(box.x + box.width / 2, box.y + 160);
      await page.locator("[data-slot=tooltip-popup]").waitFor();
    },
  },
  {
    area: "interact",
    name: "autocomplete-open",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: { "ket:panel:sidebar": "open" },
    play: async (page) => {
      await page.keyboard.press("Control+K");
      await page.getByText("Run an Op…").click();
      await page.getByRole("combobox", { name: "Op" }).fill("flags.");
      await page.locator("[data-slot=autocomplete-popup]").waitFor();
    },
  },
  ...(["before", "after", "reopened"] as const).map(
    (step): Shot => ({
      area: "interact",
      name: `picker-${step}`,
      route: "/acme/app/production/webhooks",
      waitFor: "Add endpoint",
      ops: {
        "webhooks.list": empty("endpoints"),
        "incoming_webhooks.list": empty("endpoints"),
        "webhooks.event_types": {
          event_types: [
            ["flag.created", "A flag was created."],
            ["flag.updated", "A flag changed."],
            ["flag.deleted", "A flag was deleted."],
            ["script.deployed", "A script version went live."],
            ["issue.created", "A new crash issue."],
            [
              "issue.regressed",
              "A resolved issue came back: a new event matched its fingerprint after it was resolved, so it reopened and its alert rules ran again with the regression flag set.",
            ],
          ].map(([type, description]) => ({ type, description, subscribable: true })),
        },
      },
      play: async (page) => {
        await page.getByRole("button", { name: "Add endpoint" }).click();
        const picker = page.getByRole("combobox", { name: "Events" });
        await picker.click();
        if (step === "before") return;
        // toggle two rows low in the list: they keep their place while the picker is open
        await page.getByRole("option", { name: /script\.deployed/ }).click();
        await page.getByRole("option", { name: /issue\.regressed/ }).click();
        if (step === "after") return;
        await page.keyboard.press("Escape");
        await page.getByRole("listbox").waitFor({ state: "detached" });
        await picker.click();
        await page.getByRole("listbox").waitFor();
      },
    }),
  ),
  ...ANALYTICS_SHOTS,
];

export const SHOTS: Shot[] = [...PAGE_SHOTS, ...menuShots(PAGE_SHOTS)];

/** The people and data area (OXU-327): users, user detail tabs, events, registry, cohorts, groups, User Store. */
function peopleShots(): Shot[] {
  const p = "/acme/app/production";
  const area = "people";
  const ops = peopleOps;
  const u = `${p}/users/usr_01jada`;
  return [
    { area, name: "users", route: `${p}/users`, ops },
    {
      area,
      name: "users-empty",
      route: `${p}/users`,
      ops: { ...ops, "users.list": { users: [], next: null } },
    },
    { area, name: "user-overview", route: u, ops },
    { area, name: "user-events", route: `${u}?tab=events`, ops },
    { area, name: "user-identities", route: `${u}?tab=identities`, ops },
    { area, name: "user-kv", route: `${u}?tab=kv`, ops },
    { area, name: "user-computed", route: `${u}?tab=computed`, ops },
    { area, name: "user-behavior", route: `${u}?tab=behavior`, ops },
    { area, name: "user-flags", route: `${u}?tab=flags`, ops },
    { area, name: "user-ai", route: `${u}?tab=ai`, ops },
    {
      area,
      name: "user-ai-unstored",
      route: `${u}?tab=ai`,
      ops: {
        ...ops,
        "ai_conversations.list": {
          conversations: [
            {
              id: "cnv_01",
              external_id: null,
              turns: 6,
              messages: null,
              stored: false,
              identified_by: "history",
              usage: { tokens: 18_400, cost_micros: 88_000 },
              model_override: null,
              first_seen_at: new Date(Date.now() - 90 * 60_000).toISOString(),
              last_seen_at: new Date(Date.now() - 4 * 60_000).toISOString(),
              ended_at: null,
            },
          ],
          next: null,
          source: "requests",
        },
      },
    },
    { area, name: "user-feedback", route: `${u}?tab=feedback`, ops },
    { area, name: "user-crashes", route: `${u}?tab=crashes`, ops },
    { area, name: "user-privacy", route: `${u}?tab=privacy`, ops },
    { area, name: "explore", route: `${p}/events/explore`, ops },
    {
      area,
      name: "explore-event",
      route: `${p}/events/explore`,
      ops,
      play: async (page) => {
        await page
          .getByRole("button", { name: /Details of/ })
          .first()
          .click();
        await page.getByText("User OS").waitFor();
      },
    },
    {
      area,
      name: "users-peek",
      route: `${p}/users`,
      ops,
      play: async (page) => {
        await page.getByRole("row").nth(1).getByRole("cell").nth(1).click();
        await page.getByRole("dialog").waitFor();
      },
    },
    {
      area,
      name: "live",
      route: `${p}/events/live`,
      ops,
      sse: { "/events/tail": liveStream },
      waitFor: "checkout_completed",
    },
    { area, name: "definitions", route: `${p}/events/definitions`, ops },
    { area, name: "definition", route: `${p}/events/definitions/checkout_completed`, ops },
    { area, name: "properties", route: `${p}/properties`, ops },
    { area, name: "warnings", route: `${p}/events/warnings`, ops },
    { area, name: "cohorts", route: `${p}/cohorts`, ops },
    { area, name: "cohort", route: `${p}/cohorts/coh_pro`, ops },
    { area, name: "groups", route: `${p}/groups`, ops },
    { area, name: "group", route: `${p}/groups/company/acme`, ops },
    { area, name: "user-store", route: `${p}/user-store?user=usr_01jada`, ops },
  ];
}
