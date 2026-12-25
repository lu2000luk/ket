// Screenshot fixtures of the integration screens (12 §2.6, roadmap #230): the org and project lists, the kinds
// catalog and a create form, and install details with health runs and an env override. The kinds are the ones Ket
// ships (the six notification channels) with their real schemas.
import type { Shot } from "./shots.manifest";

const ago = (min: number) => new Date(Date.now() - min * 60_000).toISOString();
const ORG = "org_acme";
const APP = "prj_app";

const url = (title: string, secret = true) => ({
  type: "string",
  format: "uri",
  maxLength: 2048,
  title,
  ...(secret ? { writeOnly: true } : {}),
});
const channel = (
  kind: string,
  title: string,
  description: string,
  schema: Record<string, unknown>,
  sink = false,
) => ({
  kind,
  title,
  category: "notifications",
  description,
  capabilities: sink ? ["notification_channel", "alert_sink"] : ["notification_channel"],
  config_schema: { type: "object", ...schema },
  inbound: null,
  testable: true,
  syncs: false,
  queries: false,
  docs: "docs/admin/integrations/README.md",
});

export const KINDS = [
  channel("discord", "Discord", "Messages to a Discord channel through a channel webhook.", {
    properties: {
      url: url("Webhook URL"),
      mention: {
        type: "string",
        title: "Mention",
        enum: ["here", "everyone"],
        description: "Pings the channel with every message",
      },
    },
    required: ["url"],
  }),
  channel(
    "slack",
    "Slack",
    "Messages to a Slack channel through an incoming webhook or a bot token.",
    {
      properties: {
        url: url("Incoming webhook URL"),
        token: {
          type: "string",
          title: "Bot token",
          writeOnly: true,
          maxLength: 512,
          description: "Instead of a webhook URL; uploads report files",
        },
        channel: { type: "string", title: "Channel ID", maxLength: 64, examples: ["C0123456789"] },
      },
    },
  ),
  channel(
    "msteams",
    "Microsoft Teams",
    "Adaptive Card messages through a Teams Workflows webhook.",
    {
      properties: { url: url("Workflows webhook URL") },
      required: ["url"],
    },
  ),
  channel("email", "Email", "Mail to a list of addresses through the instance's SMTP server.", {
    properties: {
      to: {
        type: "array",
        title: "Recipients",
        items: { type: "string", format: "email", maxLength: 320 },
        minItems: 1,
        maxItems: 50,
      },
    },
    required: ["to"],
  }),
  channel(
    "webhook",
    "Webhook",
    "A signed JSON POST to any HTTPS endpoint.",
    {
      properties: {
        url: url("URL", false),
        secret: {
          type: "string",
          title: "Signing secret",
          writeOnly: true,
          maxLength: 512,
          description: "Standard Webhooks; a whsec_ value or any string",
        },
      },
      required: ["url"],
    },
    true,
  ),
  channel(
    "pagerduty",
    "PagerDuty",
    "Incidents through the Events API v2, resolved when the alert resolves.",
    {
      properties: {
        routing_key: {
          type: "string",
          title: "Integration key",
          writeOnly: true,
          minLength: 8,
          maxLength: 128,
        },
        severity: {
          type: "string",
          title: "Severity",
          enum: ["critical", "error", "warning", "info"],
          description: "Overrides the alert's own severity",
        },
      },
      required: ["routing_key"],
    },
    true,
  ),
];

// the kinds of #242 and #247, with the settings their forms show
const text = (title: string, description?: string, extra: Record<string, unknown> = {}) => ({
  type: "string",
  title,
  ...(description ? { description } : {}),
  ...extra,
});
const SECRET = { writeOnly: true };
const FORWARD = {
  type: "boolean",
  title: "Notify through the default alert routes",
  default: false,
};
KINDS.push(
  {
    ...channel(
      "cap",
      "Cap",
      "Challenge statistics from a share link or API key, token checks in scripts, security notices as incidents.",
      {
        properties: {
          share_link: text("Share links", "One per site key, separated by commas", {
            ...SECRET,
            "x-open": true,
          }),
          url: {
            ...url("Cap server URL", false),
            description: "Needed with an API key; default: the share link's server",
            examples: ["https://cap.example.com"],
          },
          api_key: text("API key", "Read-only is enough", SECRET),
          site_keys: {
            type: "array",
            title: "Site keys",
            description:
              "Only these are imported with the API key and accepted in token checks; default: all",
            items: { type: "string" },
          },
          secret: text(
            "Site key secret",
            "For token checks. Several keys: <site key>=<secret>, separated by commas",
            SECRET,
          ),
          poll_interval_s: {
            type: "integer",
            title: "Poll every (seconds)",
            minimum: 60,
            maximum: 86_400,
            default: 300,
          },
          backfill: text("History at the first import", undefined, {
            enum: ["last91days", "alltime", "none"],
            default: "last91days",
          }),
          forward: FORWARD,
        },
      },
    ),
    category: "analytics",
    capabilities: ["event_source", "alert_source", "token_verification"],
    syncs: true,
  },
  {
    ...channel(
      "uptime_kuma",
      "Uptime Kuma",
      "Monitor alerts in as incidents, a status page's history on dashboards, Ket's health out to a push monitor.",
      {
        properties: {
          push_url: {
            ...url("Push URL"),
            description: "From a Kuma monitor of type Push: Ket reports its health there",
          },
          url: { ...url("Uptime Kuma URL", false), description: "Needed for a status page" },
          status_page: text(
            "Status page slug",
            "A published status page: its monitors' history is imported",
          ),
          severity: text("Severity", undefined, {
            enum: ["critical", "error", "warning", "info"],
            default: "critical",
          }),
          forward: FORWARD,
        },
      },
    ),
    category: "status",
    capabilities: ["alert_source", "event_source", "status_target"],
    syncs: true,
  },
  {
    ...channel(
      "alertmanager_receiver",
      "Alertmanager receiver",
      "Prometheus Alertmanager notifications in as incidents.",
      { properties: { forward: FORWARD } },
    ),
    category: "observability",
    capabilities: ["alert_source"],
  },
);

export const install = (o: Record<string, unknown>): Record<string, unknown> => ({
  org_id: ORG,
  project_id: null,
  env_id: null,
  scope: "org",
  provides: ["notification_channel"],
  config: {},
  credential_keys: [],
  enabled: true,
  status: "ok",
  failures: 0,
  last_check_at: ago(4),
  last_error: null,
  overridden_by: null,
  env_overrides: [],
  inbound: null,
  last_run: null,
  created_by: "mem_1",
  inserted_at: ago(60 * 24 * 30),
  updated_at: ago(60 * 24 * 2),
  ...o,
});

const ORG_INSTALLS = [
  install({
    id: "int_01pager",
    kind: "pagerduty",
    name: "ops-pager",
    provides: ["notification_channel", "alert_sink"],
    config: { severity: "critical" },
    credential_keys: ["routing_key"],
  }),
  install({
    id: "int_01slack",
    kind: "slack",
    name: "eng-alerts",
    config: { channel: "C04ENGALERTS" },
    credential_keys: ["token"],
  }),
  install({
    id: "int_01hook",
    kind: "webhook",
    name: "incident-bridge",
    provides: ["notification_channel", "alert_sink"],
    config: { url: "https://hooks.internal.example.com/ket/incidents" },
    credential_keys: ["secret"],
    status: "failing",
    failures: 4,
    last_error: "HTTP 503",
  }),
  install({
    id: "int_01mail",
    kind: "email",
    name: "weekly-digest-recipients-for-the-leadership-team",
    config: { to: ["leadership@example.com", "cfo@example.com"] },
    status: "unknown",
    last_check_at: null,
  }),
  install({
    id: "int_01discord",
    kind: "discord",
    name: "community",
    credential_keys: ["url"],
    enabled: false,
    status: "unknown",
  }),
];

const PROJECT_INSTALLS = [
  ...ORG_INSTALLS.slice(0, 2).map((i) =>
    i.name === "eng-alerts" ? { ...i, overridden_by: "int_02slack" } : i,
  ),
  install({
    id: "int_02slack",
    project_id: APP,
    scope: "project",
    kind: "slack",
    name: "eng-alerts",
    config: { channel: "C05APPALERTS" },
    credential_keys: ["url"],
    env_overrides: [
      {
        env_id: "env_staging",
        config: { channel: "C05APPSTAGING" },
        credential_keys: [],
        disabled: false,
        updated_at: ago(60 * 5),
      },
    ],
  }),
  install({
    id: "int_02teams",
    project_id: APP,
    env_id: "env_staging",
    scope: "environment",
    kind: "msteams",
    name: "qa-teams",
    credential_keys: ["url"],
    status: "ok",
  }),
];

const CONNECTORS = [
  ["cnn_01orders", "orders_db", "postgres", "The shop's order database (read replica)"],
  ["cnn_01cache", "session_cache", "redis", null],
  ["cnn_01crm", "crm_api", "http", "HubSpot through the internal proxy"],
].map(([id, name, kind, description]) => ({
  id,
  name,
  kind,
  description,
  project_id: APP,
  environments: [],
  created_at: ago(60 * 24 * 90),
  updated_at: ago(60 * 24 * 3),
}));

export const run = (o: Record<string, unknown>) => ({
  integration_id: "int_01hook",
  env_id: null,
  params: null,
  stats: {},
  error: null,
  created_by: "system",
  ...o,
});

const HOOK_RUNS = [
  ...[4, 9, 14, 19].map((m, n) =>
    run({
      id: `isr_h${n}`,
      kind: "health",
      status: "error",
      error: "HTTP 503",
      started_at: ago(m),
      finished_at: ago(m - 0.01),
    }),
  ),
  run({
    id: "isr_t1",
    kind: "test",
    status: "ok",
    stats: { sent: true },
    created_by: "mem_1",
    started_at: ago(60 * 26),
    finished_at: ago(60 * 26 - 0.02),
  }),
];

const ops = (installs: Record<string, unknown>[]) => ({
  "integrations.kinds": { kinds: KINDS },
  "integrations.list": { integrations: installs, next: null },
  "integrations.get": (input: Record<string, unknown>) =>
    installs.find((i) => i.id === input.id) ?? installs[0],
  "integration_runs.list": (input: Record<string, unknown>) => ({
    runs: input.id === "int_01hook" ? HOOK_RUNS : [],
    next: null,
  }),
});

const GRAFANA = install({
  id: "int_02grafana",
  project_id: APP,
  scope: "project",
  kind: "grafana",
  name: "grafana",
  provides: ["alert_source", "annotation_sink", "dashboard_sink"],
  config: { url: "https://grafana.acme.dev", folder: "Ket", drift_policy: "overwrite" },
  credential_keys: ["token"],
});

const inbound = (scheme: string) => ({
  whk_id: "whk_01status",
  url: "/i/v1/hooks/whk_01status",
  scheme,
  signature_header: null,
  timestamp_header: null,
  previous_expires_at: null,
  deliveries: [
    { status: "received", reason: null, ip: "10.0.4.12", body_bytes: 812, inserted_at: ago(12) },
    { status: "received", reason: null, ip: "10.0.4.12", body_bytes: 790, inserted_at: ago(16) },
  ],
});

const TOOLS = [
  install({
    id: "int_03cap",
    project_id: APP,
    scope: "project",
    kind: "cap",
    name: "cap",
    provides: ["event_source", "alert_source", "token_verification"],
    config: { url: "https://cap.acme.dev", poll_interval_s: 300, backfill: "last91days" },
    credential_keys: ["secret", "share_link"],
    inbound: inbound("cap"),
  }),
  install({
    id: "int_03kuma",
    project_id: APP,
    env_id: "env_staging",
    scope: "environment",
    kind: "uptime_kuma",
    name: "status",
    provides: ["alert_source", "event_source", "status_target"],
    config: { url: "https://status.acme.dev", status_page: "main", severity: "critical" },
    credential_keys: ["push_url"],
    status: "degraded",
    last_error: "the last import is 412 s old (limit 180 s)",
    inbound: inbound("basic"),
  }),
];

const gfd = (key: string, title: string, o: Record<string, unknown> = {}) => ({
  id: `gfd_${key}`,
  integration_id: "int_02grafana",
  env_id: "env_staging",
  key,
  title: `Ket · ${title}`,
  uid: `ket-3f2a9c1d0e-${key}`,
  folder_uid: "ket",
  url: `/d/ket-3f2a9c1d0e-${key}`,
  state: "synced",
  policy: "overwrite",
  last_pushed_version: 4,
  grafana_version: 4,
  last_pushed_at: ago(42),
  checked_at: ago(11),
  drift: null,
  last_error: null,
  created_by: "member:mem_1",
  inserted_at: ago(60 * 24 * 3),
  updated_at: ago(11),
  ...o,
});

const GRAFANA_DASHBOARDS = [
  gfd("ai", "AI gateway"),
  gfd("containers", "Containers"),
  gfd("fleet", "Nodes: fleet"),
  gfd("logs", "Logs", { state: "detached", policy: "keep_theirs", grafana_version: 6 }),
  gfd("node", "Nodes: node", {
    state: "drifted",
    policy: "copy",
    uid: "ket-3f2a9c1d0e-node-ket",
    last_pushed_version: 1,
    grafana_version: 1,
    drift: {
      detected_at: ago(70),
      resolution: "copied",
      pushed_version: 4,
      grafana_version: 5,
      original_uid: "ket-3f2a9c1d0e-node",
      changes: [
        { path: "refresh", ket: "10s", grafana: "1m" },
        { path: "panels.3.gridPos.w", ket: 12, grafana: 24 },
        { path: "panels.3.title", ket: "Memory", grafana: "Memory (prod hosts)" },
      ],
    },
  }),
  gfd("requests", "Requests and traces", { state: "error", last_error: "HTTP 403: Access denied" }),
  gfd("runtime-jvm", "JVM"),
];

const grafanaOps = {
  ...ops([GRAFANA]),
  "grafana_dashboards.list": { dashboards: GRAFANA_DASHBOARDS, next: null },
  "grafana_dashboards.preview": {
    dashboards: [
      ...GRAFANA_DASHBOARDS.map((d) => ({
        key: d.key,
        title: d.title,
        uid: d.uid,
        exists: true,
        state: d.state,
      })),
      ...[
        ["gpus", "GPUs"],
        ["scripts", "Scripts"],
      ].map(([key, title]) => ({
        key,
        title: `Ket · ${title}`,
        uid: `ket-3f2a9c1d0e-${key}`,
        exists: false,
        state: null,
      })),
    ],
    product_metrics: [
      ["script_duration", "ket_script_duration_milliseconds"],
      ["script_errors", "ket_script_errors"],
      ["script_invocations", "ket_script_invocations"],
    ].map(([name, family]) => ({ name, family, exists: false, estimate: 201 })),
    env_series: 1206,
    env_cap: 20000,
  },
};

const AREA = "integrations";
const WIDTHS = [1280, 768];

export const INTEGRATION_SHOTS: Shot[] = [
  {
    name: "org-list",
    area: AREA,
    route: "/acme/settings/integrations",
    ops: ops(ORG_INSTALLS),
    widths: WIDTHS,
  },
  {
    name: "org-empty",
    area: AREA,
    route: "/acme/settings/integrations",
    ops: ops([]),
    widths: WIDTHS,
  },
  {
    name: "catalog",
    area: AREA,
    route: "/acme/settings/integrations",
    ops: ops(ORG_INSTALLS),
    click: "Add integration",
    widths: WIDTHS,
  },
  {
    name: "create-form",
    area: AREA,
    route: "/acme/settings/integrations",
    ops: ops(ORG_INSTALLS),
    click: "Add integration",
    steps: [{ click: "PagerDuty" }],
    widths: WIDTHS,
  },
  {
    name: "org-detail-failing",
    area: AREA,
    route: "/acme/settings/integrations/int_01hook",
    ops: ops(ORG_INSTALLS),
    widths: WIDTHS,
  },
  {
    name: "project-list",
    area: AREA,
    route: "/acme/app/staging/settings/integrations",
    ops: { ...ops(PROJECT_INSTALLS), "connectors.list": { connectors: CONNECTORS, next: null } },
    widths: WIDTHS,
  },
  {
    name: "project-detail-override",
    area: AREA,
    route: "/acme/app/staging/settings/integrations/int_02slack",
    ops: ops(PROJECT_INSTALLS),
    widths: WIDTHS,
  },
  {
    name: "project-org-install",
    area: AREA,
    route: "/acme/app/staging/settings/integrations/int_01pager",
    ops: ops(PROJECT_INSTALLS),
    widths: WIDTHS,
  },
  {
    name: "cap-create",
    area: AREA,
    route: "/acme/app/staging/settings/integrations",
    ops: { ...ops(TOOLS), "connectors.list": { connectors: [], next: null } },
    click: "Add integration",
    steps: [{ click: "Cap" }],
    widths: WIDTHS,
  },
  {
    name: "cap-detail",
    area: AREA,
    route: "/acme/app/staging/settings/integrations/int_03cap",
    ops: ops(TOOLS),
    widths: WIDTHS,
  },
  {
    name: "kuma-detail",
    area: AREA,
    route: "/acme/app/staging/settings/integrations/int_03kuma",
    ops: ops(TOOLS),
    widths: WIDTHS,
  },
  {
    name: "grafana-dashboards",
    area: AREA,
    route: "/acme/app/staging/settings/integrations/int_02grafana",
    ops: grafanaOps,
    waitFor: "Grafana dashboards",
    widths: WIDTHS,
  },
  {
    name: "grafana-generate",
    area: AREA,
    route: "/acme/app/staging/settings/integrations/int_02grafana",
    ops: grafanaOps,
    click: "Generate dashboards",
    widths: WIDTHS,
  },
  {
    name: "grafana-drift",
    area: AREA,
    route: "/acme/app/staging/settings/integrations/int_02grafana",
    ops: grafanaOps,
    click: "Actions for Ket · Nodes: node",
    item: "Changes",
    widths: WIDTHS,
  },
];
