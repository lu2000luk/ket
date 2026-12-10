// Screenshot fixtures of the ops alerts screens (12 §4.4, roadmap #232): /alerts rules, the rule sheet with its
// preview, incidents with filters and an open incident, the settings tab, and /admin/alerts with the instance rules.
import type { Shot } from "./shots.manifest";

const ago = (min: number) => new Date(Date.now() - min * 60_000).toISOString();
const ORG = "org_acme";
const APP = "prj_app";
const ENV = "env_production";

const route = (integration: string, extra: Record<string, unknown> = {}) => ({
  integration,
  min_severity: "warning",
  notify_resolved: null,
  quiet_hours: null,
  ...extra,
});

const rule = (id: string, r: Record<string, unknown>) => ({
  id,
  org_id: ORG,
  project_id: APP,
  env_id: ENV,
  scope: "env",
  kind: "threshold",
  aggregation: null,
  op: ">",
  window_s: 300,
  for_s: 0,
  resolve_after: 2,
  no_data: "keep",
  filters: {},
  group_by: [],
  severity: "warning",
  routes: [],
  repeat_interval_s: 14_400,
  enabled: true,
  muted_until: null,
  seeded: false,
  created_by: "mem_1",
  inserted_at: ago(60 * 24 * 9),
  updated_at: ago(60 * 5),
  ...r,
});

const RULES = [
  rule("alr_checkout", {
    name: "Checkout script errors",
    metric: "script.error_rate",
    aggregation: "ratio",
    threshold: 5,
    filters: { script: "checkout-*" },
    group_by: ["script"],
    severity: "critical",
    routes: [route("ops-pagerduty", { min_severity: "critical" }), route("ops-slack")],
  }),
  rule("alr_latency", {
    name: "Slow checkout hooks",
    metric: "script.duration",
    aggregation: "p95",
    threshold: 800,
    window_s: 900,
    for_s: 300,
    filters: { hook: "checkout.*" },
    routes: [route("ops-slack")],
  }),
  rule("alr_ai", {
    name: "AI provider errors",
    metric: "ai.error_rate",
    aggregation: "ratio",
    threshold: 10,
    group_by: ["provider"],
    severity: "error",
    muted_until: ago(-90),
  }),
  rule("alr_spend", {
    name: "AI spend spike",
    metric: "ai.spend",
    aggregation: "sum",
    threshold: 50,
    window_s: 3600,
    severity: "info",
    enabled: false,
  }),
  rule("alr_ingest", {
    name: "Ingest warnings",
    metric: "ingest.warnings",
    aggregation: "sum",
    threshold: 100,
    group_by: ["code"],
    scope: "project",
    env_id: null,
  }),
  rule("alr_node_disk", {
    name: "Node disk almost full",
    metric: "krm.metric",
    aggregation: "max",
    threshold: 0.9,
    for_s: 600,
    no_data: "alert",
    filters: { metric: "system.filesystem.utilization", role: "db" },
    group_by: ["monitor", "mountpoint"],
    severity: "critical",
    routes: [route("ops-pagerduty", { min_severity: "critical" })],
  }),
  rule("alr_offline", {
    name: "Monitor offline",
    metric: "krm.offline",
    aggregation: "count",
    threshold: 0,
    for_s: 120,
    resolve_after: 1,
    group_by: ["monitor"],
    severity: "error",
    routes: [route("ops-slack")],
  }),
  rule("alr_prom", {
    name: "API error ratio (Prometheus)",
    metric: "connector_query",
    aggregation: "last",
    threshold: 0.05,
    for_s: 300,
    filters: {
      connector: "metrics",
      query:
        'sum by (job) (rate(http_requests_total{code=~"5.."}[5m])) / sum by (job) (rate(http_requests_total[5m]))',
    },
    severity: "error",
    routes: [route("ops-slack")],
  }),
  rule("alr_quarantine", {
    name: "Script quarantined",
    kind: "event",
    metric: "script.quarantined",
    op: null,
    threshold: null,
    severity: "error",
    routes: [route("ops-ntfy")],
  }),
];

const INSTANCE_RULES = [
  rule("alr_wal", {
    project_id: null,
    env_id: null,
    scope: "org",
    seeded: true,
    created_by: "ket",
    name: "WAL filling up",
    metric: "ingest.wal_fill",
    aggregation: "max",
    threshold: 0.8,
    group_by: ["node"],
    severity: "critical",
  }),
  rule("alr_disk", {
    project_id: null,
    env_id: null,
    scope: "org",
    seeded: true,
    created_by: "ket",
    name: "Disk almost full",
    metric: "disk.free_ratio",
    aggregation: "min",
    op: "<",
    threshold: 0.1,
    group_by: ["node"],
    severity: "critical",
  }),
  rule("alr_backlog", {
    project_id: null,
    env_id: null,
    scope: "org",
    seeded: true,
    created_by: "ket",
    name: "Job backlog",
    metric: "jobs.backlog",
    aggregation: "max",
    threshold: 5000,
    group_by: ["queue"],
    routes: [route("ops-matrix")],
  }),
  rule("alr_failing", {
    project_id: null,
    env_id: null,
    scope: "org",
    name: "Failing integrations",
    metric: "integration.failing",
    aggregation: "max",
    threshold: 0,
    severity: "error",
  }),
];

const metric = (key: string, title: string, source: string, m: Record<string, unknown> = {}) => ({
  key,
  title,
  description: "",
  kind: "threshold",
  source,
  scope: "env",
  unit: "count",
  aggregations: ["max"],
  default: "max",
  filters: [],
  group_by: [],
  recovery: null,
  ...m,
});
const SCRIPT_KEYS = ["script", "hook", "hook_class", "runtime"];

const METRICS = [
  metric("script.duration", "Script duration", "analytics", {
    description: "Wall time of script invocations",
    unit: "ms",
    aggregations: ["avg", "p50", "p95", "p99", "max"],
    default: "p95",
    filters: SCRIPT_KEYS,
    group_by: SCRIPT_KEYS,
  }),
  metric("script.error_rate", "Script error rate", "analytics", {
    description: "Share of failed invocations",
    unit: "%",
    aggregations: ["ratio"],
    default: "ratio",
    filters: SCRIPT_KEYS,
    group_by: SCRIPT_KEYS,
  }),
  metric("ai.error_rate", "AI error rate", "analytics", {
    unit: "%",
    aggregations: ["ratio"],
    default: "ratio",
    filters: ["provider", "model", "alias"],
    group_by: ["provider", "model", "alias"],
  }),
  metric("ai.spend", "AI spend", "analytics", {
    unit: "USD",
    aggregations: ["sum"],
    default: "sum",
    filters: ["provider", "model", "alias", "key"],
    group_by: ["provider", "model", "alias", "key"],
  }),
  metric("ingest.warnings", "Ingest warnings", "analytics", {
    aggregations: ["sum"],
    default: "sum",
    filters: ["code", "event"],
    group_by: ["code", "event"],
  }),
  metric("ingest.wal_fill", "WAL fill", "node", {
    scope: "instance",
    unit: "ratio",
    group_by: ["node"],
  }),
  metric("disk.free_ratio", "Free disk", "node", {
    scope: "instance",
    unit: "ratio",
    aggregations: ["min"],
    default: "min",
    group_by: ["node"],
  }),
  metric("jobs.backlog", "Job backlog", "oban", { scope: "instance", group_by: ["queue"] }),
  metric("integration.failing", "Failing integrations", "integrations", { scope: "any" }),
  metric("krm.metric", "Node metric", "krm", {
    description:
      "Any metric a resource monitor sends (filter metric, required; any series label filters and groups)",
    unit: "",
    aggregations: ["avg", "min", "max", "p95", "last", "sum", "increase", "rate"],
    default: "avg",
    filters: ["metric", "monitor", "profile"],
    group_by: ["monitor"],
    any_label: true,
  }),
  metric("krm.offline", "Monitor offline", "krm", {
    description: "Resource monitors that stopped reporting",
    aggregations: ["count"],
    default: "count",
    filters: ["monitor", "profile"],
    group_by: ["monitor"],
    any_label: true,
  }),
  metric("krm.check", "Health check down", "krm", {
    description: "Health checks run from the nodes that are down: how many, or their share (0..1)",
    aggregations: ["count", "ratio"],
    default: "count",
    filters: ["check", "kind", "monitor", "profile"],
    group_by: ["check", "kind", "monitor"],
    any_label: true,
  }),
  metric("connector_query", "Prometheus query", "connector", {
    description: "A PromQL instant query on a prometheus connector: one value per series",
    unit: "",
    aggregations: ["last"],
    default: "last",
    filters: ["connector", "query"],
  }),
  metric("script.quarantined", "Script quarantined", "events", {
    kind: "event",
    aggregations: [],
    default: null,
    recovery: "script.unquarantined",
  }),
];

const PREVIEW = {
  metric: "script.error_rate",
  aggregation: "ratio",
  groups: [
    { labels: { script: "checkout-v2" }, value: 8.3, condition: true, state: "firing" },
    { labels: { script: "checkout-v3" }, value: 1.2, condition: false, state: "ok" },
  ],
  series: Array.from({ length: 13 }, (_, k) => ({
    at: ago((12 - k) * 5),
    groups: [
      {
        labels: { script: "checkout-v2" },
        value: [1, 1.4, 0.9, 1.2, 2, 1.8, 2.4, 3.1, 4.2, 5.5, 6.9, 7.4, 8.3][k],
      },
      {
        labels: { script: "checkout-v3" },
        value: [0.4, 0.6, 0.5, 0.9, 0.7, 1.1, 0.8, 1, 1.3, 0.9, 1.1, 1.4, 1.2][k],
      },
    ],
  })),
};

const KRM = {
  metrics: [
    "krm.check.up",
    "system.cpu.utilization",
    "system.filesystem.utilization",
    "system.memory.utilization",
    "system.network.io",
  ],
  labels: [
    { key: "monitor", values: ["db-1", "db-2", "web-1", "web-2", "web-3"] },
    { key: "host.name", values: ["db-1.internal", "db-2.internal", "web-1.internal"] },
    { key: "mountpoint", values: ["/", "/boot", "/var/lib/postgresql"] },
    { key: "role", values: ["db", "web"] },
  ],
};

const KRM_PREVIEW = {
  metric: "krm.metric",
  aggregation: "max",
  groups: [
    {
      labels: { monitor: "db-1", mountpoint: "/var/lib/postgresql" },
      value: 0.93,
      condition: true,
      state: "pending",
    },
    {
      labels: { monitor: "db-2", mountpoint: "/var/lib/postgresql" },
      value: 0.71,
      condition: false,
      state: "ok",
    },
    { labels: { monitor: "db-1", mountpoint: "/" }, value: 0.42, condition: false, state: "ok" },
  ],
  series: Array.from({ length: 13 }, (_, k) => ({
    at: ago((12 - k) * 5),
    groups: [
      {
        labels: { monitor: "db-1", mountpoint: "/var/lib/postgresql" },
        value: [0.84, 0.85, 0.85, 0.86, 0.87, 0.87, 0.88, 0.89, 0.9, 0.9, 0.91, 0.92, 0.93][k],
      },
      {
        labels: { monitor: "db-2", mountpoint: "/var/lib/postgresql" },
        value: [0.66, 0.66, 0.67, 0.67, 0.68, 0.68, 0.69, 0.69, 0.7, 0.7, 0.7, 0.71, 0.71][k],
      },
      {
        labels: { monitor: "db-1", mountpoint: "/" },
        value: [0.41, 0.41, 0.41, 0.42, 0.42, 0.42, 0.42, 0.42, 0.42, 0.42, 0.42, 0.42, 0.42][k],
      },
    ],
  })),
};

const incident = (id: string, i: Record<string, unknown>) => ({
  id,
  org_id: ORG,
  project_id: APP,
  env_id: ENV,
  source: "ket_rule",
  rule_id: "alr_checkout",
  integration_id: null,
  dedup_key: `${id}-key`,
  state: "firing",
  severity: "warning",
  labels: {},
  value: null,
  flapping: false,
  acked_at: null,
  acked_by: null,
  started_at: ago(12),
  firing_at: ago(12),
  resolved_at: null,
  last_eval_at: ago(1),
  last_notified_at: ago(12),
  summary: null,
  ...i,
});

const INCIDENTS = [
  incident("inc_checkout", {
    title: "Checkout script errors · script=checkout-v2",
    summary: "ratio script.error_rate = 8.3 % (> 5) over 5 min",
    severity: "critical",
    labels: { script: "checkout-v2" },
    value: 8.3,
  }),
  incident("inc_latency", {
    title: "Slow checkout hooks",
    summary: "p95 script.duration = 1,240 ms (> 800) over 15 min",
    rule_id: "alr_latency",
    value: 1240,
    acked_at: ago(4),
    acked_by: "mem_1",
    started_at: ago(48),
  }),
  incident("inc_ai", {
    title: "AI provider errors · provider=openai",
    summary: "ratio ai.error_rate = 14 % (> 10) over 5 min",
    rule_id: "alr_ai",
    severity: "error",
    labels: { provider: "openai" },
    flapping: true,
    started_at: ago(95),
  }),
  incident("inc_grafana", {
    title: "HighRequestLatency api-gateway",
    summary: "p99 latency above 2 s for 10 minutes",
    source: "grafana",
    rule_id: null,
    state: "pending",
    started_at: ago(3),
  }),
  incident("inc_crash", {
    title: "TypeError: Cannot read properties of undefined (reading 'total')",
    summary: "New issue in checkout-web 4.12.0",
    source: "crash_rule",
    rule_id: null,
    severity: "error",
    state: "resolved",
    started_at: ago(60 * 7),
    resolved_at: ago(60 * 5),
  }),
];

const DELIVERIES = [
  {
    id: "ald_1",
    integration: "ops-pagerduty",
    transition: "firing",
    status: "sent",
    attempts: 1,
    error: null,
    sent_at: ago(12),
    inserted_at: ago(12),
  },
  {
    id: "ald_2",
    integration: "ops-slack",
    transition: "firing",
    status: "failed",
    attempts: 3,
    error: "HTTP 429 (retry after 30 s)",
    sent_at: null,
    inserted_at: ago(12),
  },
  {
    id: "ald_3",
    integration: "ops-ntfy",
    transition: "repeat",
    status: "suppressed",
    attempts: 0,
    error: null,
    sent_at: null,
    inserted_at: ago(2),
  },
];

const install = (name: string, kind: string) => ({ id: `int_${name}`, name, kind, status: "ok" });
const CHANNELS = [
  install("ops-pagerduty", "pagerduty"),
  install("ops-slack", "slack"),
  install("ops-ntfy", "ntfy"),
  install("ops-matrix", "matrix"),
  install("oncall-telegram", "telegram"),
];

const SETTINGS = {
  scope: "env",
  default_routes: [route("ops-slack"), route("oncall-telegram", { min_severity: "critical" })],
  quiet_hours: {
    from: "22:00",
    to: "07:00",
    tz: "Europe/Rome",
    days: ["mon", "tue", "wed", "thu", "fri"],
    mode: "defer",
    except_severity: ["critical"],
  },
  updated_at: ago(60 * 30),
};

const ops = (rules: unknown[], filtered = INCIDENTS) => ({
  "alert_rules.list": { rules, next: null },
  "alert_rules.metrics": (input: Record<string, unknown>) => ({
    metrics: METRICS,
    ...(input.krm ? { krm: KRM } : {}),
  }),
  "alert_rules.get": (input: Record<string, unknown>) =>
    (rules as { id?: string }[]).find((r) => r.id === input.id) ?? rules[0],
  "alert_rules.test": (input: Record<string, unknown>) =>
    input.id === "alr_node_disk" || input.metric === "krm.metric" ? KRM_PREVIEW : PREVIEW,
  "alert_incidents.list": (input: Record<string, unknown>) => ({
    incidents: filtered.filter((i) => !input.state || i.state === input.state),
    next: null,
  }),
  "alert_incidents.get": (input: Record<string, unknown>) => ({
    ...(INCIDENTS.find((i) => i.id === input.id) ?? INCIDENTS[0]),
    deliveries: DELIVERIES,
  }),
  "alert_settings.get": SETTINGS,
  "integrations.list": { integrations: CHANNELS, next: null },
  "connectors.list": {
    connectors: [
      { id: "cnn_metrics", name: "metrics", kind: "prometheus", description: null },
      { id: "cnn_orders", name: "orders_db", kind: "postgres", description: null },
    ],
    next: null,
  },
});

const AREA = "alerts";
const WIDTHS = [1280, 768];
const BASE = "/acme/app/production/alerts";

export const ALERT_SHOTS: Shot[] = [
  { name: "rules", area: AREA, route: BASE, ops: ops(RULES), widths: WIDTHS },
  { name: "rules-empty", area: AREA, route: BASE, ops: ops([]), widths: WIDTHS },
  {
    name: "rule-sheet",
    area: AREA,
    route: BASE,
    ops: ops(RULES),
    click: "Edit Checkout script errors",
    steps: [{ click: "Preview" }],
    widths: WIDTHS,
  },
  {
    name: "rule-sheet-prometheus",
    area: AREA,
    route: BASE,
    ops: ops(RULES),
    click: "Edit API error ratio (Prometheus)",
    widths: WIDTHS,
  },
  { name: "new-rule", area: AREA, route: BASE, ops: ops(RULES), click: "New rule", widths: WIDTHS },
  {
    // "Create alert" on a node chart (#557): the new rule filled in from the URL
    name: "new-rule-from-node",
    area: AREA,
    route: `${BASE}?new=krm.metric&f.metric=system.cpu.utilization&f.monitor=web-1&name=web-1%20CPU`,
    ops: ops(RULES),
    waitFor: "New rule",
    widths: WIDTHS,
  },
  {
    name: "krm-rule-sheet",
    area: AREA,
    route: BASE,
    ops: ops(RULES),
    click: "Edit Node disk almost full",
    steps: [{ click: "Preview" }],
    widths: WIDTHS,
  },
  {
    name: "incidents",
    area: AREA,
    route: `${BASE}?tab=incidents`,
    ops: ops(RULES),
    widths: WIDTHS,
  },
  {
    name: "incidents-firing",
    area: AREA,
    route: `${BASE}?tab=incidents&state=firing`,
    ops: ops(RULES),
    widths: WIDTHS,
  },
  {
    name: "incident",
    area: AREA,
    route: `${BASE}?tab=incidents&incident=inc_checkout`,
    ops: ops(RULES),
    waitFor: "ops-pagerduty",
    widths: WIDTHS,
  },
  { name: "settings", area: AREA, route: `${BASE}?tab=settings`, ops: ops(RULES), widths: WIDTHS },
  {
    name: "admin",
    area: AREA,
    route: "/admin/alerts",
    ops: ops(INSTANCE_RULES),
    widths: WIDTHS,
  },
];
