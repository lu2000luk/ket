// Screenshot fixtures of Instance settings → Railway (#575, 27 §24, area `railway`): the banner on the env overview
// and the Railway page, the connect dialog (token kinds, check result, service picker), each tab with realistic data,
// and `break-ui` worst cases (long names, 42 replicas in 4 regions with half not clustered, a throttled budget,
// refusals and warnings in the Scale preview).
import type { Page } from "@playwright/test";
import type { Fixture, Shot } from "./shots.manifest";

const AREA = "railway";
const WIDTHS = [1280, 1024, 768];
const NOW = Date.now();
const ago = (m: number) => new Date(NOW - m * 60_000).toISOString();
const AMS = "europe-west4-drams3a";
const CAL = "us-west2";
const VIR = "us-east4-eqdc4a";
const SIN = "asia-southeast1-eqsg3a";
const LONG =
  "customer-facing-storefront-api-with-an-unreasonably-long-service-name-from-a-monorepo-template";

const CONNECTION = {
  id: "int_01railway0000000000000000",
  org_id: "org_acme",
  name: "Railway",
  status: "ok",
  token_kind: "project",
  token_set: true,
  edge_sync: "errors",
  project_id: "8c1b5a0e-6f0a-4d3e-9a51-1f2b7d8e4c11",
  environment_id: "2f7e9d10-3b4c-4a8e-b6d2-77a1c0e9f512",
  services: ["svc-ket", "svc-api", "svc-pg"],
  last_check_at: ago(4),
  last_error: null,
  rate_limit: {
    limit: 10000,
    remaining: 7412,
    reset_at: ago(-38),
    throttled: false,
    paused_until: null,
  },
};

const status = (over: Record<string, unknown> = {}) => ({
  detected: true,
  mode: "auto",
  bootstrap_token: false,
  railway: {
    project_id: CONNECTION.project_id,
    project_name: "acme-shop",
    environment_id: CONNECTION.environment_id,
    environment_name: "production",
    service_id: "svc-ket",
    service_name: "ket",
    replica_id: "4b1d7e2a-90c3-4f6e-a1b2-c3d4e5f60718",
    deployment_id: "d-91a2b3c4",
    region: AMS,
    private_domain: "ket.railway.internal",
    public_domain: "ket-production.up.railway.app",
    volume_name: null,
    volume_mount_path: null,
    tracing: true,
    draining_seconds: 30,
    overlap_seconds: 45,
    healthcheck_timeout_s: 300,
  },
  strategy: {
    configured: "auto",
    effective: "railway",
    node: "ket@10.250.0.4",
    peers: ["ket@10.250.0.7", "ket@10.250.1.2"],
    reason: "RAILWAY_PRIVATE_DOMAIN is set",
  },
  adaptations: [
    { key: "http_port", detail: "Listening on PORT=8080" },
    { key: "bind", detail: "Bound to :: for private networking" },
    { key: "trusted_proxies", detail: "Railway's edge added to the trusted proxies" },
    { key: "cluster_strategy", detail: "Clustering over ket.railway.internal" },
  ],
  preflight: [],
  connection: CONNECTION,
  token_page_url: `https://railway.com/project/${CONNECTION.project_id}/settings/tokens`,
  ...over,
});

const CHECK = {
  kind: "project",
  project_id: CONNECTION.project_id,
  project_name: "acme-shop",
  environment_id: CONNECTION.environment_id,
  projects_visible: 1,
  guidance:
    "A project token sees this environment only; scaling other projects needs a workspace token.",
  workspaces: [],
  can: {
    metrics: true,
    http_logs: true,
    traces: true,
    deployments: true,
    scale: true,
    usage: false,
  },
  rate_limit: CONNECTION.rate_limit,
};

const svc = (
  service_id: string,
  name: string,
  over: Record<string, unknown> = {},
): Record<string, unknown> => ({
  service_id,
  name,
  own: false,
  tracked: false,
  deployment_status: "SUCCESS",
  region: AMS,
  replicas: 1,
  per_replica: true,
  monitor: null,
  env_id: null,
  sample_s: 30,
  http_metrics: true,
  volumes: true,
  logs: false,
  build_logs: false,
  allow_writes: false,
  measurements: [],
  ...over,
});

const SERVICES = [
  svc("svc-ket", "ket", {
    own: true,
    tracked: true,
    replicas: 3,
    env_id: "env_production",
    monitor: "ket",
    logs: true,
  }),
  svc("svc-api", "storefront-api", {
    tracked: true,
    env_id: "env_production",
    replicas: 2,
    region: CAL,
    allow_writes: true,
    monitor: "storefront-api",
  }),
  svc("svc-pg", "Postgres", {
    tracked: true,
    env_id: "env_production",
    monitor: "Postgres",
    sample_s: 60,
  }),
  svc("svc-redis", "Redis", { deployment_status: "SLEEPING" }),
  svc("svc-worker", "image-worker", { deployment_status: "CRASHED", region: VIR }),
];
const SERVICES_WORST = [
  ...SERVICES,
  svc("svc-long", LONG, {
    tracked: true,
    env_id: "env_staging",
    replicas: 12,
    per_replica: false,
    region: SIN,
  }),
  svc("svc-build", "release-builder", {
    deployment_status: "BUILDING",
    replicas: null,
    region: null,
  }),
];

const STREAMS = (throttled = false) => ({
  throttled,
  budget: { limit: 10000, remaining: throttled ? 112 : 7412, share: 0.5 },
  streams: [
    ["instances", 1, 30, 1, 0, null],
    ["ket_metrics", 2, 60, 1, 2, null],
    ["service_metrics", 3, 60, throttled ? 4 : 1, 3, null],
    ["volumes", 4, 300, throttled ? 4 : 1, 1, null],
    ["http", 5, 60, throttled ? 8 : 1, 4, throttled ? "rate limited (429)" : null],
    ["usage", 6, 3600, 1, 1, null],
    ["logs", 7, 30, throttled ? 8 : 1, 6, null],
  ].map(([name, priority, every_s, stretch, calls, error]) => ({
    name,
    priority,
    every_s,
    stretch,
    effective_s: (every_s as number) * (stretch as number),
    calls,
    error,
    last_run_at: ago(throttled ? 9 : 1),
  })),
  services: [
    { service_id: "svc-ket", name: "ket", watermark: ago(1), backfill: null },
    {
      service_id: "svc-api",
      name: "storefront-api",
      watermark: ago(2),
      backfill: {
        days: 7,
        from: ago(7 * 1440),
        to: ago(0),
        done_until: ago(3 * 1440),
        progress: 0.57,
      },
    },
    { service_id: "svc-pg", name: "Postgres", watermark: ago(throttled ? 46 : 1), backfill: null },
    ...(throttled
      ? [
          {
            service_id: "svc-long",
            name: LONG,
            watermark: null,
            backfill: {
              days: 30,
              from: ago(30 * 1440),
              to: ago(0),
              done_until: ago(29 * 1440),
              progress: 0.03,
            },
          },
        ]
      : []),
  ],
});

const DEPLOYMENTS = {
  deployments: [
    [
      "ket",
      "svc-ket",
      "SUCCESS",
      "9f2c1e4",
      "Railway: region roles and scale preview",
      "ada",
      35,
      3,
    ],
    [
      "storefront-api",
      "svc-api",
      "SUCCESS",
      "b81aa02",
      "checkout: retry idempotent payment calls",
      "grace",
      180,
      2,
    ],
    [
      "image-worker",
      "svc-worker",
      "CRASHED",
      "51d0c3e",
      "worker: bump sharp to 0.34",
      "linus",
      300,
      1,
    ],
    ["ket", "svc-ket", "REMOVED", "7a3e99b", "Nodes: replica sparklines", "ada", 1440, 3],
  ].map(([service, service_id, st, sha, msg, author, m, n], i) => ({
    id: `dep-${i}`,
    service,
    service_id,
    status: st,
    commit_sha: `${sha}d0c3e51aa0291f`,
    commit_message: msg,
    author,
    created_at: ago(m as number),
    instances: Array.from({ length: n as number }, () => ({})),
  })),
};

const replica = (i: number, region: string, state: string, self = false) => ({
  replica_id: `${(0x4b1d7e2a + i * 7919).toString(16)}-90c3-4f6e-a1b2-${String(i).padStart(12, "0")}`,
  hostname: `ket-${region.split("-")[0]}-${i}`,
  node: `ket@10.250.${Math.floor(i / 8)}.${(i % 8) + 4}`,
  region,
  roles:
    region === AMS ? ["edge", "api", "query", "ai", "scripts", "jobs", "state"] : ["edge", "api"],
  state,
  railway_status: state === "not_clustered" && i % 3 === 0 ? "CRASHED" : "RUNNING",
  via: state === "clustered" ? ["railway"] : [],
  address: `10.250.${Math.floor(i / 8)}.${(i % 8) + 4}:9100`,
  self,
  error: state === "not_clustered" ? "nxdomain: ket.railway.internal" : null,
  deployment_id: "d-91a2b3c4",
  first_seen_at: NOW - i * 60_000,
});
const REPLICAS = [
  replica(0, AMS, "clustered", true),
  replica(1, AMS, "clustered"),
  replica(2, CAL, "joining"),
];
const REPLICAS_WORST = Array.from({ length: 42 }, (_, i) =>
  replica(
    i,
    [AMS, CAL, VIR, SIN][i % 4],
    i === 0 ? "clustered" : i % 2 ? "not_clustered" : "clustered",
    i === 0,
  ),
);
const replicaList = (items: unknown[]) => ({
  items,
  strategy: "railway",
  strategy_note: "DNS AAAA of ket.railway.internal",
  polled_at: NOW - 12_000,
});

const ROLES = {
  primary_region: AMS,
  primary_region_source: "setting",
  region_roles: { [CAL]: "edge,api", [SIN]: "edge" },
  this_node: {
    node: "ket@10.250.0.4",
    region: AMS,
    roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"],
    source: "region",
  },
  placement: [
    {
      region: AMS,
      nodes: 2,
      primary: true,
      mapped: false,
      roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"],
    },
    { region: CAL, nodes: 1, primary: false, mapped: true, roles: ["edge", "api"] },
    { region: SIN, nodes: 0, primary: false, mapped: true, roles: ["edge"] },
  ],
  presets: [
    {
      id: "edge",
      roles: "edge,api",
      regions: [CAL, SIN],
      description: "Edge and API outside the primary region",
    },
  ],
  warnings: [
    {
      region: SIN,
      roles: ["edge"],
      message: "No replica runs here: the mapping applies when one starts.",
    },
  ],
  nodes: [
    {
      node: "ket@10.250.0.4",
      replica_id: REPLICAS[0].replica_id,
      region: AMS,
      roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"],
      expected_roles: null,
      restart_needed: false,
      roles_source: "region",
      self: true,
    },
    {
      node: "ket@10.250.0.5",
      replica_id: REPLICAS[1].replica_id,
      region: AMS,
      roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"],
      expected_roles: null,
      restart_needed: false,
      roles_source: "default",
      self: false,
    },
    {
      node: "ket@10.250.0.6",
      replica_id: REPLICAS[2].replica_id,
      region: CAL,
      roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"],
      expected_roles: ["edge", "api"],
      restart_needed: true,
      roles_source: "default",
      self: false,
    },
  ],
};

const DIAGNOSIS = {
  strategy: "railway",
  strategy_note: "DNS AAAA of ket.railway.internal",
  connected: false,
  polled_at: NOW - 5_000,
  api_error: null,
  checks: [
    { check: "dns", status: "ok", detail: "ket.railway.internal resolves to 3 addresses" },
    {
      check: "dist_port",
      status: "error",
      detail: "10.250.0.6:9100 refused the connection; KET_DIST_PORT is 9100 on this node",
    },
    {
      check: "cookie",
      status: "ok",
      detail: "RELEASE_COOKIE matches on every replica that answered",
    },
    {
      check: "private_network",
      status: "warn",
      detail: "The replica in us-west2 started before private networking was ready",
    },
    {
      check: "backends",
      status: "info",
      detail: "Postgres and ClickHouse reachable from this node",
    },
  ],
  peers: [
    { node: "ket@10.250.0.6", address: "10.250.0.6:9100", via: ["railway"], error: "econnrefused" },
  ],
  replicas: [
    {
      id: REPLICAS[0].replica_id,
      node: "ket@10.250.0.4",
      region: AMS,
      status: "RUNNING",
      clustered: true,
      dns_logs: [],
      flow_logs: [],
    },
    {
      id: REPLICAS[2].replica_id,
      node: "ket@10.250.0.6",
      region: CAL,
      status: "RUNNING",
      clustered: false,
      logs_error: null,
      dns_logs: [
        { ts: ago(1), query: "ket.railway.internal", type: "AAAA", answer: ["fd12::4", "fd12::5"] },
      ],
      flow_logs: [{ ts: ago(1), src: "fd12::6", dst: "fd12::4", port: 9100, action: "reset" }],
    },
  ],
};

const SCALE = (over: Record<string, unknown> = {}) => ({
  service_id: "svc-ket",
  service_name: "ket",
  environment_id: CONNECTION.environment_id,
  own: true,
  plan: "pro",
  max_replicas: 50,
  layout: { [AMS]: 2, [CAL]: 1 },
  running: { [AMS]: 2, [CAL]: 1 },
  regions: [
    { name: AMS, location: "Amsterdam, Netherlands", country: "NL" },
    { name: CAL, location: "California, USA", country: "US" },
    { name: VIR, location: "Virginia, USA", country: "US" },
    { name: SIN, location: "Singapore", country: "SG" },
  ],
  replicas: REPLICAS.map((r) => ({
    id: r.replica_id,
    node: r.node,
    region: r.region,
    status: r.railway_status,
    clustered: r.state === "clustered",
  })),
  deployment: { id: "d-91a2b3c4", status: "SUCCESS", created_at: ago(35) },
  settings: {
    draining_seconds: 10,
    overlap_seconds: 45,
    sleeping: false,
    volume: false,
    config_as_code: null,
  },
  in_flight: null,
  ...over,
});

const change = (
  id: string,
  state: string,
  before: Record<string, number>,
  after: Record<string, number>,
  m: number,
  over: Record<string, unknown> = {},
) => ({
  id,
  state,
  before,
  after,
  path: "update",
  actor: "ada@example.com",
  reason: null,
  service_id: "svc-ket",
  started_at: ago(m),
  inserted_at: ago(m),
  finished_at: state === "done" ? ago(m - 3) : null,
  status: {},
  warnings: [],
  ...over,
});
const CHANGES = {
  items: [
    change("rsc_04", "done", { [AMS]: 2 }, { [AMS]: 2, [CAL]: 1 }, 35, {
      reason: "Latency for US shoppers",
    }),
    change("rsc_03", "rolled_back", { [AMS]: 2 }, { [AMS]: 4 }, 600),
    change("rsc_02", "failed", { [AMS]: 1 }, { [AMS]: 2, [SIN]: 2 }, 1440, {
      error: "Railway refused the region: plan limit",
    }),
    change("rsc_01", "done", { [AMS]: 1 }, { [AMS]: 2 }, 4320, {
      actor: "autoscale:business-hours",
    }),
  ],
};
const IN_FLIGHT = change(
  "rsc_05",
  "waiting",
  { [AMS]: 2, [CAL]: 1 },
  { [AMS]: 3, [CAL]: 2, [VIR]: 1 },
  2,
  {
    status: {
      running: { [AMS]: 3, [CAL]: 1 },
      clustered: { [AMS]: 3 },
      deployment_status: "DEPLOYING",
    },
  },
);

const PREVIEW = (input: Record<string, unknown>) => ({
  ok: true,
  path: "update",
  service_id: "svc-ket",
  before: { [AMS]: 2, [CAL]: 1 },
  after: input.layout,
  total: 4,
  max_replicas: 50,
  set_draining: false,
  diff: [{ region: VIR, before: 0, after: 1, delta: 1 }],
  refusals: [],
  warnings: [
    {
      check: "draining",
      region: null,
      message: "Draining is 10 s: in-flight requests may be cut when replicas stop.",
    },
    {
      check: "far_region",
      region: VIR,
      message: "Far from the primary region: queries run against the app DB in Amsterdam.",
    },
  ],
  placement: [
    { region: AMS, replicas: 2, roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"] },
    { region: CAL, replicas: 1, roles: ["edge", "api"] },
    { region: VIR, replicas: 1, roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"] },
  ],
  cost: {
    approximate: true,
    basis: "last 7 days",
    delta_usd: 18.62,
    month_usd: 74.48,
    per_replica_usd: 18.62,
  },
});

const RULES = {
  items: [
    {
      name: "cpu-high",
      kind: "metric",
      enabled: true,
      metric: {
        metric: "railway.cpu_usage",
        agg: "avg",
        combine: "avg",
        labels: {},
        monitor_id: null,
      },
      scale_out_above: 0.75,
      scale_in_below: 0.25,
      for_s: 300,
      min: 1,
      max: 6,
      step: 1,
      cooldown_s: 600,
      regions: [],
      last_evaluation: { decision: "hold", value: 0.41 },
      last_action_at: ago(190),
    },
    {
      name: "business-hours",
      kind: "schedule",
      enabled: true,
      schedule: {
        timezone: "Europe/Rome",
        default: 1,
        windows: [
          { days: [1, 2, 3, 4, 5], from: "08:00", to: "20:00", replicas: 3 },
          { days: [6, 7], from: "10:00", to: "18:00", replicas: 2 },
        ],
      },
      min: 1,
      max: 3,
      cooldown_s: 300,
      regions: [AMS],
      last_evaluation: { decision: "schedule" },
      last_action_at: ago(4320),
    },
    {
      name: "queue-depth-storefront-checkout-latency-guard",
      kind: "metric",
      enabled: false,
      metric: {
        metric: "ket.oban.queue_depth",
        agg: "max",
        combine: "sum",
        labels: {},
        monitor_id: null,
      },
      scale_out_above: 5000,
      scale_in_below: 50,
      for_s: 600,
      min: 2,
      max: 64,
      step: 4,
      cooldown_s: 1800,
      regions: [AMS, CAL, VIR, SIN],
      last_evaluation: { decision: "refused" },
      last_action_at: null,
    },
  ],
};

const EVALUATION = {
  name: "cpu-high",
  actions: 2,
  layout: { [AMS]: 2, [CAL]: 1 },
  final: { [AMS]: 3, [CAL]: 2 },
  last_action_at: ago(20),
  steps: Array.from({ length: 60 }, (_, i) => {
    const value = 0.5 + Math.sin(i / 6) * 0.35;
    const decision =
      i === 22 || i === 41 ? "scale_out" : i === 30 ? "cooldown" : i < 3 ? "no_data" : "hold";
    return {
      at: ago(60 - i),
      value: i < 3 ? null : Number(value.toFixed(2)),
      decision,
      acted: decision === "scale_out",
      layout:
        decision === "scale_out" ? (i < 30 ? { [AMS]: 3, [CAL]: 1 } : { [AMS]: 3, [CAL]: 2 }) : {},
    };
  }),
};

const USAGE = {
  projects: [
    {
      project: "acme-shop",
      project_id: CONNECTION.project_id,
      period_start: ago(9 * 1440),
      read_at: ago(12),
      current_usd: 41.37,
      estimated_usd: 132.9,
      measurements: [
        ["CPU_USAGE", "vCPU·min", 51234, 164000, 23.1, 74.2],
        ["MEMORY_USAGE_GB", "GB·min", 289100, 925000, 13.4, 42.9],
        ["NETWORK_TX_GB", "GB", 41.2, 132, 2.06, 6.6],
        ["DISK_USAGE_GB", "GB·min", 640000, 2050000, 2.81, 9.2],
      ].map(([measurement, unit, current, estimated, current_usd, estimated_usd]) => ({
        measurement,
        unit,
        current,
        estimated,
        current_usd,
        estimated_usd,
      })),
      services: [
        { service: "storefront-api", service_id: "svc-api", current_usd: 18.2 },
        { service: "ket", service_id: "svc-ket", current_usd: 14.05 },
        { service: "Postgres", service_id: "svc-pg", current_usd: 9.12 },
      ],
    },
  ],
};

const SETTINGS_CHECK = {
  service: "ket",
  service_id: "svc-ket",
  replicas: 3,
  config_as_code: false,
  checks: [
    {
      key: "healthcheck_path",
      field: "healthcheckPath",
      current: "/healthz",
      recommended: "/healthz",
      ok: true,
      applicable: true,
    },
    {
      key: "draining_seconds",
      field: "drainingSeconds",
      current: 10,
      recommended: 30,
      ok: false,
      applicable: true,
    },
    {
      key: "overlap_seconds",
      field: "overlapSeconds",
      current: 45,
      recommended: 45,
      ok: true,
      applicable: true,
    },
    {
      key: "restart_policy",
      field: "restartPolicyType",
      current: "NEVER",
      recommended: "ON_FAILURE",
      ok: false,
      applicable: true,
    },
    {
      key: "sleep",
      field: "sleepApplication",
      current: false,
      recommended: false,
      ok: true,
      applicable: true,
    },
    {
      key: "tracing",
      field: "tracing",
      current: true,
      recommended: true,
      ok: true,
      applicable: true,
    },
    {
      key: "volume",
      field: "volume",
      current: null,
      recommended: null,
      ok: true,
      applicable: false,
    },
  ],
};

const ops = (over: Record<string, Fixture> = {}): Record<string, Fixture> => ({
  "railway.status": status(),
  "integrations.get": {
    id: CONNECTION.id,
    kind: "railway",
    name: "Railway",
    config: { edge_sync: "errors", budget_share: 0.5, railql: true },
  },
  "railway_usage.get": USAGE,
  "railway_settings.check": SETTINGS_CHECK,
  "railway_scale.get": SCALE(),
  "railway_scale.changes": CHANGES,
  "railway_scale.preview": PREVIEW,
  "railway_oauth.get": {
    configured: true,
    client_id: "rw_oauth_9a8b7c6d",
    scopes: ["project:viewer", "project:member"],
    redirect_uri: "https://ket.acme.dev/oauth/railway/callback",
    updated_at: ago(2880),
  },
  "railway_services.list": { reachable: true, services: SERVICES },
  "railway_metrics.streams": STREAMS(),
  "railway_deployments.list": DEPLOYMENTS,
  "railway_replicas.list": replicaList(REPLICAS),
  "railway_roles.get": ROLES,
  "railway_cluster.diagnose": DIAGNOSIS,
  "railway_autoscale.list": RULES,
  "railway_autoscale.evaluate": EVALUATION,
  "railway.token_check": CHECK,
  ...over,
});

const WORST = {
  "railway.status": status({
    railway: {
      ...status().railway,
      project_name: `${LONG}-project`,
      service_name: LONG,
      environment_name: "pr-4821-preview-of-the-checkout-redesign",
    },
    connection: {
      ...CONNECTION,
      status: "degraded",
      last_error: "Railway API answered 429 for 14 minutes; streams stretched ×8",
      rate_limit: {
        limit: 1000,
        remaining: 3,
        reset_at: ago(-52),
        throttled: true,
        paused_until: ago(-6),
      },
    },
    preflight: [
      {
        check: "volume",
        level: "warn",
        message: "A volume is attached: Ket runs one replica of this service.",
      },
    ],
  }),
  "railway_services.list": { reachable: false, services: SERVICES_WORST },
  "railway_metrics.streams": STREAMS(true),
  "railway_replicas.list": replicaList(REPLICAS_WORST),
  "railway_scale.get": SCALE({
    layout: { [AMS]: 11, [CAL]: 11, [VIR]: 10, [SIN]: 10 },
    running: { [AMS]: 11, [CAL]: 9, [VIR]: 10, [SIN]: 7 },
    in_flight: IN_FLIGHT,
    settings: {
      draining_seconds: 10,
      overlap_seconds: 0,
      sleeping: true,
      volume: true,
      config_as_code: "railway.json",
    },
  }),
};

const shot = (name: string, route: string, extra: Partial<Shot> = {}): Shot => ({
  area: AREA,
  name,
  route,
  widths: WIDTHS,
  ...extra,
  ops: { ...ops(), ...(extra.ops as Record<string, Fixture> | undefined) },
});

const connectDialog = (check: boolean) => async (page: Page) => {
  await page.locator("[data-slot=railway-banner]").getByRole("button", { name: "Connect" }).click();
  const dlg = page.getByRole("dialog");
  await dlg.waitFor();
  if (!check) return;
  await dlg.getByLabel("API token").fill("rw_proj_7Hc2…demo-token-value");
  await dlg.getByRole("button", { name: "Check token" }).click();
  await dlg.getByText("Scale Ket's service").waitFor();
};

/** `overview` is the manifest's env overview fixture (a function so this file does not import the manifest's values). */
export function railwayShots(overview: Record<string, Fixture>): Shot[] {
  const unconnected = { "railway.status": status({ connection: null }) };
  return [
    shot("banner-home", "/acme/app/production", {
      ops: { ...overview, ...unconnected },
      waitFor: "Running on Railway",
    }),
    shot("banner", "/admin/railway", { ops: unconnected, waitFor: "Running on Railway" }),
    shot("connect", "/admin/railway", {
      ops: unconnected,
      waitFor: "Running on Railway",
      play: connectDialog(false),
    }),
    shot("connect-check", "/admin/railway", {
      ops: unconnected,
      waitFor: "Running on Railway",
      play: connectDialog(true),
    }),
    shot("not-railway", "/admin/railway", {
      ops: { "railway.status": status({ detected: false, connection: null, railway: null }) },
      waitFor: "Ket is not running on Railway",
    }),
    shot("overview", "/admin/railway", { waitFor: "Usage" }),
    shot("overview-worst", "/admin/railway", { ops: WORST, waitFor: "Usage" }),
    shot("services", "/admin/railway/services", { waitFor: "storefront-api" }),
    shot("services-worst", "/admin/railway/services", { ops: WORST, waitFor: "release-builder" }),
    shot("service-settings", "/admin/railway/services", {
      waitFor: "storefront-api",
      play: async (page) => {
        await page.getByRole("button", { name: "storefront-api settings" }).click();
        await page.getByRole("menuitem", { name: "Settings" }).click();
        await page.getByRole("dialog").waitFor();
      },
    }),
    shot("cluster", "/admin/railway/cluster", { waitFor: "ket@10.250.0.6" }),
    shot("cluster-worst", "/admin/railway/cluster", { ops: WORST, waitFor: "Region roles" }),
    shot("cluster-diagnose", "/admin/railway/cluster", {
      waitFor: "ket@10.250.0.6",
      clicks: ["Diagnose"],
    }),
    shot("scale", "/admin/railway/scale", { waitFor: "Amsterdam, Netherlands" }),
    shot("scale-preview", "/admin/railway/scale", {
      waitFor: "Amsterdam, Netherlands",
      play: async (page) => {
        await page.getByRole("button", { name: "One more in Virginia" }).click();
        await page.getByRole("button", { name: "Preview", exact: true }).click();
        await page.getByText("Far from the primary region", { exact: false }).waitFor();
      },
    }),
    shot("scale-worst", "/admin/railway/scale", { ops: WORST, waitFor: "Joined the cluster" }),
    shot("autoscale", "/admin/railway/autoscale", { waitFor: "business-hours" }),
    shot("autoscale-rule", "/admin/railway/autoscale", {
      waitFor: "business-hours",
      click: "New rule",
    }),
    shot("autoscale-dry-run", "/admin/railway/autoscale", {
      waitFor: "business-hours",
      play: async (page) => {
        await page.getByRole("button", { name: "Edit cpu-high" }).click();
        await page.getByRole("menuitem", { name: "Dry run" }).click();
        await page.getByText("Ends at").waitFor();
      },
    }),
  ];
}
