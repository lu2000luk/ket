// Screenshot fixtures of the Nodes dashboard (26 §26, #557, area `nodes`): the list with live sparklines (env and
// org-wide, empty, worst-case data), a node's tabs from mocked krm_* Ops and a `live_metrics.stream` backfill, the
// config editor (form, history, diff), profiles, and the add-node wizard. The admin "Install KRM on this node" ops
// (`SELF_OPS`) ride on the settings area's admin-nodes shot.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import type { Page } from "@playwright/test";
import type { Shot } from "./shots.manifest";

const BASE = "/acme/app/production";
const AREA = "nodes";
const WIDTHS = [1280, 768];
const NOW = Date.now();
const ago = (m: number) => new Date(NOW - m * 60_000).toISOString();
const wave = (i: number, k: number) => Math.sin(i / 7 + k) * 0.5 + Math.sin(i / 2.9 + k * 2) * 0.2;
const read = (p: string) => JSON.parse(readFileSync(join(import.meta.dirname, p), "utf8"));
const SCHEMA = read("../../../server/priv/krm/config.schema.json");
const CATALOG = read("../../../server/priv/krm/catalog.json");

const ID = "krm_01m9ep4msffxpahzbd98vjazws";
const SELF_ID = "krm_01m9ep4nself0a03g08c5dem7t";

type Row = [
  id: string,
  name: string,
  state: string,
  os: string,
  arch: string,
  labels: Record<string, string>,
];
const NODES: Row[] = [
  [ID, "web-1", "online", "linux", "x86_64", { role: "web", dc: "fra1" }],
  [
    "krm_01m9ep4msgfm7amkppfyzmj9s0",
    "web-2",
    "online",
    "linux",
    "x86_64",
    { role: "web", dc: "fra1" },
  ],
  [
    "krm_01m9ep4mtve71b071jx8sxn56x",
    "db-1",
    "degraded",
    "linux",
    "aarch64",
    { role: "db", dc: "fra1", tier: "primary" },
  ],
  ["krm_01m9ep4nq0fb0a03g08c5dem7t", "worker-1", "offline", "linux", "x86_64", { role: "worker" }],
  ["krm_01m9ep4nq0fb0a03g08c5dem8a", "build-mac", "online", "macos", "aarch64", { role: "ci" }],
  ["krm_01m9ep4nq0fb0a03g08c5dem9b", "win-agent-3", "pending", "windows", "x86_64", {}],
  [SELF_ID, "ket@ket-1", "online", "linux", "x86_64", { role: "ket" }],
];

const monitor = ([id, name, state, os, arch, labels]: Row, i: number) => ({
  id,
  env_id: "env_production",
  name,
  description: id === ID ? "Public web tier behind the fra1 load balancer." : null,
  hostname: `${name.replace("@", "-")}.eu-central.internal`,
  state,
  state_reason: state === "degraded" ? "disk /data 91% full" : null,
  state_changed_at: ago(60 * (i + 1)),
  enabled: true,
  os,
  arch,
  agent_version: state === "pending" ? null : i === 2 ? "1.1.4" : "1.2.0",
  update_available: i === 2,
  protocol: 1,
  labels,
  profile_ids: i < 2 ? ["krp_web", "krp_fra"] : ["krp_fra"],
  lock: ["transport"],
  config_version: 7,
  applied_version: i === 0 ? 7 : 6,
  clock_skew_ms: 120,
  last_seen_at: state === "offline" ? ago(42) : state === "pending" ? null : ago(0.1 + i * 0.05),
  created_at: ago(60 * 24 * (30 - i)),
  updated_at: ago(60),
  self: id === SELF_ID,
});
const MONITORS = NODES.map(monitor);

// worst case (break-ui): a long name, many labels, non-Latin text, a 3-digit version, every state at once
const WORST = [
  ...MONITORS,
  monitor(
    [
      "krm_01m9ep4nworst0a03g08c5dem7t",
      "eu-central-1a.kubernetes-node-pool-highmem-preemptible-0042",
      "degraded",
      "linux",
      "riscv64",
      {
        "app.kubernetes.io/name": "ingress-nginx-controller-very-long-value",
        team: "plattform-überwachung",
        region: "東京",
        tier: "edge",
        owner: "🚀",
      },
    ],
    3,
  ),
  monitor(["krm_01m9ep4nw0rst1a03g08c5dem7t", "x", "disabled", "freebsd", "x86_64", { a: "b" }], 4),
];

const live = (k: number) => !["offline", "pending"].includes(NODES[k]?.[2] ?? "");

// the list's backfill: one series per live node (15 min at 15 s)
const series = (rows: Row[], base: number, spread: number, invert = false) =>
  rows
    .filter((_, k) => live(k))
    .map(([id], k) => ({
      labels: { monitor: id },
      points: Array.from({ length: 60 }, (_, i) => {
        const v = Math.min(0.99, Math.max(0.01, base + k * spread + wave(i, k) * spread));
        return [NOW - (59 - i) * 15_000, Math.round((invert ? 1 - v : v) * 1000) / 1000];
      }),
    }));

const frame = (id: string, s: unknown) =>
  `event: backfill\ndata: ${JSON.stringify({ id, step_s: 15, series: s })}\n\n`;
const stream = (frames: string[]) => `retry: 3600000\n\n${frames.join("")}`;

const LIST_SSE = {
  "/live/metrics": stream([
    frame("cpu", series(NODES, 0.22, 0.09, true)),
    frame("mem", series(NODES, 0.48, 0.08)),
    frame("disk", series(NODES, 0.41, 0.11)),
  ]),
};

// one node's charts: series by a label
const by = (label: string, values: [string, number, number][], n = 60) =>
  values.map(([v, base, spread], k) => ({
    labels: { monitor: ID, [label]: v },
    points: Array.from({ length: n }, (_, i) => [
      NOW - (n - 1 - i) * 15_000,
      Math.round(Math.max(0, base + wave(i, k) * spread) * 1000) / 1000,
    ]),
  }));

const NODE_SSE = {
  "/live/metrics": stream([
    frame(
      "cpu",
      by("state", [
        ["user", 0.24, 0.08],
        ["system", 0.07, 0.02],
        ["iowait", 0.03, 0.02],
        ["steal", 0.01, 0.005],
      ]),
    ),
    frame(
      "cores",
      by(
        "cpu",
        Array.from({ length: 8 }, (_, i): [string, number, number] => [
          `cpu${i}`,
          0.2 + i * 0.06,
          0.1,
        ]),
      ),
    ),
    frame(
      "load1",
      by("x", [["", 1.6, 0.6]]).map((s) => ({ ...s, labels: { monitor: ID } })),
    ),
    frame(
      "load5",
      by("x", [["", 1.3, 0.3]]).map((s) => ({ ...s, labels: { monitor: ID } })),
    ),
    frame(
      "load15",
      by("x", [["", 1.1, 0.15]]).map((s) => ({ ...s, labels: { monitor: ID } })),
    ),
    frame(
      "memory",
      by("state", [
        ["used", 9.8e9, 6e8],
        ["buffered", 4.2e8, 2e7],
        ["cached", 3.1e9, 1e8],
        ["free", 2.6e9, 5e8],
      ]),
    ),
    frame(
      "swap",
      by("x", [["", 0.04, 0.01]]).map((s) => ({ ...s, labels: { monitor: ID } })),
    ),
    frame(
      "fs",
      by("mountpoint", [
        ["/", 0.38, 0.003],
        ["/data", 0.71, 0.01],
        ["/boot", 0.22, 0],
      ]),
    ),
    frame(
      "temp",
      by("sensor", [
        ["coretemp/package", 58, 6],
        ["nvme0/composite", 41, 2],
      ]),
    ),
  ]),
};

const KET_SSE = {
  "/live/metrics": stream([
    frame(
      "sched",
      by("x", [["", 0.31, 0.12]]).map((s) => ({ ...s, labels: { monitor: SELF_ID } })),
    ),
    frame(
      "runq",
      by("type", [
        ["cpu", 2, 1.5],
        ["io", 0.4, 0.3],
      ]),
    ),
    frame(
      "beam_mem",
      by("type", [
        ["processes", 4.1e8, 3e7],
        ["binary", 2.2e8, 4e7],
        ["ets", 1.3e8, 5e6],
        ["code", 6.4e7, 0],
      ]),
    ),
    frame(
      "procs",
      by("x", [["", 18_400, 900]]).map((s) => ({ ...s, labels: { monitor: SELF_ID } })),
    ),
    frame(
      "mq",
      by("process", [
        ["Ket.Ingest.WAL", 120, 80],
        ["Ket.Live.Registry", 12, 8],
      ]),
    ),
    frame(
      "db",
      by("x", [["", 14, 4]]).map((s) => ({ ...s, labels: { monitor: SELF_ID } })),
    ),
    frame(
      "oban",
      by("queue", [
        ["default", 1.2, 1],
        ["analytics", 4.5, 3],
        ["mailers", 0.3, 0.2],
      ]),
    ),
  ]),
};

const NETWORK = {
  metric: "system.network.io",
  aggregation: "rate",
  step_s: 15,
  segments: [],
  truncated: false,
  series: [
    ["eth0", "receive", 2.4e6],
    ["eth0", "transmit", 1.1e6],
  ].map(([iface, dir, base], k) => ({
    monitor_id: ID,
    monitor: "web-1",
    labels: { interface: iface, direction: dir },
    points: Array.from({ length: 60 }, (_, i) => [
      NOW - (59 - i) * 15_000,
      Math.round((base as number) * (1 + wave(i, k) * 0.4)),
    ]),
  })),
};

const STATUS = {
  ...MONITORS[0],
  collectors: {
    cpu: { state: "ok" },
    memory: { state: "ok" },
    disk: { state: "slow", reason: "2.1 s for 14 mounts" },
    network: { state: "ok" },
    temperature: { state: "ok" },
    fds: {
      state: "permission_denied",
      reason: "no access to /proc/*/fd",
      grant: "CAP_DAC_READ_SEARCH",
    },
    uptime: { state: "ok" },
    self: { state: "ok" },
  },
  available: ["cpu", "memory", "disk", "network", "uptime", "temperature", "fds", "self"],
  buffer: { bytes: 0, oldest_age_s: 0, dropping: false },
  inventory: {
    cpus: 8,
    mounts: ["/", "/boot", "/data", "/var/lib/docker", "/run/user/1000", "/snap/core20/2318"],
    interfaces: ["lo", "eth0", "eth1", "docker0", "veth3a9c2f1"],
    sensors: ["coretemp/package", "nvme0/composite"],
    gpus: [{ id: "0", name: "NVIDIA L4" }],
  },
  overrides_report: { applied: ["labels.rack"], ignored: [] },
  last_seq: 18_420,
};

const SELF_STATUS = { ...STATUS, ...MONITORS[6], inventory: { cpus: 4, mounts: ["/"] } };

const PROFILES = [
  {
    id: "krp_web",
    env_id: "env_production",
    name: "linux-web",
    description: "Web tier: faster CPU and network, nginx process watch",
    config: {
      collectors: { cpu: { interval: "5s" }, network: { interval: "5s" } },
      labels: { role: "web" },
    },
    position: 0,
    monitor_ids: [ID, NODES[1][0]],
    created_at: ago(60 * 24 * 20),
    updated_at: ago(60 * 5),
  },
  {
    id: "krp_fra",
    env_id: "env_production",
    name: "fra1",
    description: "Frankfurt datacenter labels and retention",
    config: { labels: { dc: "fra1" }, retention: { raw: "14d" } },
    position: 1,
    monitor_ids: MONITORS.map((m) => m.id),
    created_at: ago(60 * 24 * 40),
    updated_at: ago(60 * 24 * 2),
  },
  {
    id: "krp_quiet",
    env_id: "env_production",
    name: "quiet-batch-hosts-with-a-rather-long-profile-name",
    description: null,
    config: { flush_interval: "60s", collectors: { temperature: { enabled: false } } },
    position: 2,
    monitor_ids: [],
    created_at: ago(60 * 24 * 3),
    updated_at: ago(60 * 24 * 3),
  },
];

const version = (n: number, summary: string | null, m: number, extra = {}) => ({
  id: `krv_${n}`,
  version: n,
  sha256: "9f2c".repeat(16),
  summary,
  author: "mem_1",
  created_at: ago(m),
  acked_at: ago(m - 0.2),
  ack_ok: true,
  ack_error: null,
  ...extra,
});
const VERSIONS = [
  version(7, "Faster CPU sampling on web nodes", 50),
  version(6, "Lock transport against krm.toml", 60 * 26),
  version(5, null, 60 * 24 * 3, {
    ack_ok: false,
    ack_error: "collectors.disk.filters.mounts: bad regex /data(",
  }),
  version(4, "Profile fra1 added", 60 * 24 * 6),
  version(3, "Retention 14d", 60 * 24 * 9),
];

const CONFIG = {
  monitor_id: ID,
  version: VERSIONS[0],
  applied_version: 7,
  config_error: null,
  lock: ["transport"],
  config: {
    flush_interval: "10s",
    compression: "zstd",
    max_series: 50_000,
    labels: { role: "web", dc: "fra1", rack: "r12" },
    collectors: {
      cpu: { enabled: true, interval: "5s", per_core: true },
      disk: { interval: "30s", filters: { mounts: { exclude: ["/snap/*", "/run/*"] } } },
      network: { interval: "5s", filters: { interfaces: { exclude: ["/^veth/", "lo"] } } },
    },
    retention: { raw: "14d" },
  },
  effective: {},
  sources: {
    flush_interval: "env",
    compression: "default",
    max_series: "default",
    "labels.role": "profile:krp_web",
    "labels.dc": "profile:krp_fra",
    "labels.rack": "local",
    "collectors.cpu.interval": "profile:krp_web",
    "collectors.network.interval": "profile:krp_web",
    "collectors.disk.interval": "monitor",
    "collectors.disk.filters": "monitor",
    "collectors.network.filters": "monitor",
    "retention.raw": "profile:krp_fra",
  },
  local: {
    applied: ["labels.rack"],
    ignored: [
      { key: "transport.endpoint", reason: "locked" },
      { key: "collectors.gpu", reason: "invalid", error: "unknown key" },
    ],
  },
  local_overrides: { labels: { rack: "r12" }, transport: { endpoint: "https://10.0.0.4" } },
};

const row = (key: Record<string, string>, metrics: Record<string, number>, labels = {}) => ({
  monitor_id: ID,
  monitor: "web-1",
  key,
  labels: { ...key, ...labels },
  ts: ago(0.2),
  metrics,
});

const PROCESSES = (
  [
    ["postgres", 811, "postgres", 0.62, 3.1e9, 42, 310, 86_400 * 12],
    ["beam.smp", 1204, "ket", 0.41, 1.4e9, 96, 1840, 86_400 * 2],
    ["node", 2231, "www-data", 0.18, 6.2e8, 11, 64, 3600 * 5],
    ["nginx: worker process", 2240, "www-data", 0.07, 4.1e7, 1, 1024, 86_400 * 12],
    ["containerd", 640, "root", 0.04, 9.8e7, 18, 210, 86_400 * 30],
    ["redis-server *:6379", 903, "redis", 0.03, 2.6e8, 6, 48, 86_400 * 30],
    ["systemd-journald", 312, "root", 0.02, 6.1e7, 1, 90, 86_400 * 30],
    ["krm", 4410, "krm", 0.01, 2.2e7, 9, 24, 86_400 * 2],
  ] as const
).map(([name, pid, user, cpu, mem, threads, fds, up]) =>
  row(
    { "process.name": name, "process.pid": String(pid), "process.owner": user },
    {
      "process.cpu.utilization": cpu,
      "process.memory.usage": mem,
      "process.thread.count": threads,
      "process.open_file_descriptor.count": fds,
      "process.uptime": up,
    },
  ),
);

const CONTAINERS = (
  [
    ["ket-api", "ghcr.io/ket/ket:1.20.0", 0.33, 1.2e9, 4e9, 0],
    ["postgres", "postgres:17.12", 0.21, 2.8e9, 8e9, 0],
    ["clickhouse", "clickhouse/clickhouse-server:25.8.33.6", 0.48, 5.1e9, 1.2e10, 1],
    [
      "nginx-ingress-controller-7d9f8b6c5-x2k4p",
      "registry.k8s.io/ingress-nginx/controller:v1.11.2",
      0.05,
      1.8e8,
      5e8,
      3,
    ],
  ] as const
).map(([name, image, cpu, mem, limit, restarts]) =>
  row(
    {
      "container.id": name.slice(0, 12),
      "container.name": name,
      "container.image.name": image,
      "container.runtime": "docker",
    },
    {
      "container.cpu.utilization": cpu,
      "container.memory.usage": mem,
      "container.memory.limit": limit,
      "container.restarts": restarts,
    },
  ),
);

const RUNTIMES = [
  row(
    { runtime: "node", "process.pid": "2231", "service.name": "storefront" },
    {
      "v8js.memory.heap.used": 1.8e8,
      "nodejs.eventloop.delay.p99": 0.012,
    },
  ),
  row(
    { runtime: "jvm", "process.pid": "5120", "service.name": "billing" },
    { "jvm.memory.used": 7.4e8 },
  ),
];

const DETECTED = [
  {
    monitor_id: ID,
    monitor: "web-1",
    runtime: { runtime: "node", "process.pid": "2231", exe: "/usr/bin/node", version: "24.22.3" },
  },
  {
    monitor_id: ID,
    monitor: "web-1",
    runtime: {
      runtime: "python",
      "process.pid": "3310",
      exe: "/opt/venv/bin/python3.13",
      version: "3.13.1",
    },
  },
  {
    monitor_id: ID,
    monitor: "web-1",
    runtime: {
      runtime: "beam",
      "process.pid": "1204",
      exe: "/opt/ket/erts-16.0/bin/beam.smp",
      version: "29.1.2",
    },
  },
];

const CHECKS = (
  [
    ["api", "http", "https://api.example.com/healthz", 1, 0.084, 200, 61],
    ["postgres", "tcp", "127.0.0.1:5432", 1, 0.002, null, null],
    ["legacy-admin", "http", "https://admin.legacy.example.com/status", 0, 10, 503, 4],
    ["dns", "dns", "example.com", 1, 0.011, null, null],
  ] as const
).map(([check, kind, target, up, dur, code, tls]) =>
  row(
    { check },
    {
      "krm.check.up": up,
      "krm.check.duration": dur,
      ...(code == null ? {} : { "krm.check.status_code": code }),
      ...(tls == null ? {} : { "krm.check.tls.days_left": tls }),
    },
    { kind, target },
  ),
);

const LOGS = [
  ["info", "config v7 applied (3 keys changed)"],
  ["warn", "collector disk took 2.1s (interval 30s)"],
  ["info", "connected to https://ket.example.com (protocol 1)"],
  ["error", "fds: open /proc/2231/fd: permission denied"],
  ["info", "buffer flushed: 14 batches, 0 dropped"],
  ["debug", "hello: machine id unchanged"],
].map(([severity, body], i) => ({
  ts: ago(i * 7 + 0.3),
  severity_number: { debug: 5, info: 9, warn: 13, error: 17 }[severity],
  severity,
  body,
  event_name: null,
  service: "krm",
  trace_id: null,
  span_id: null,
  scope: "krm",
  attributes: {},
  resource: { "service.name": "krm", "ket.krm.monitor": "web-1" },
  user_id: null,
  distinct_id: null,
}));

const TOKENS = [
  {
    id: "key_01m9eq0a1",
    name: "web-1",
    display_prefix: "ket_krm_7Hq2",
    scopes: ["ingest", "logs", "config", "otlp"],
    ip_allow: [],
    expires_at: null,
    last_used_at: ago(0.1),
    last_used_ip: "10.0.4.11",
    created_at: ago(60 * 24 * 12),
  },
  {
    id: "key_01m9eq0a0",
    name: "web-1 (rotated)",
    display_prefix: "ket_krm_Xb91",
    scopes: ["ingest", "logs", "config", "otlp"],
    ip_allow: [],
    expires_at: new Date(NOW + 20 * 3_600_000).toISOString(),
    last_used_at: ago(60 * 4),
    last_used_ip: "10.0.4.11",
    created_at: ago(60 * 24 * 90),
  },
];

const COMMANDS = {
  commands: [
    ...["x86_64", "aarch64"].map((arch) => ({
      method: "service",
      os: "linux",
      arch,
      command: `curl -fsSL https://ket.example.com/krm/install.sh | sudo sh -s -- \\\n  --url https://ket.example.com --name web-9 --arch ${arch} --token ket_krm_9fJ2kLq0Wx7Zb3Nc`,
    })),
    {
      method: "service",
      os: "macos",
      arch: "aarch64",
      command:
        "curl -fsSL https://ket.example.com/krm/install.sh | sudo sh -s -- --url https://ket.example.com --name web-9 --token ket_krm_9fJ2kLq0Wx7Zb3Nc",
    },
    {
      method: "service",
      os: "windows",
      arch: "x86_64",
      command:
        "iwr https://ket.example.com/krm/install.ps1 -UseBasicParsing | iex; Install-Krm -Url https://ket.example.com -Name web-9 -Token ket_krm_9fJ2kLq0Wx7Zb3Nc",
    },
    {
      method: "docker",
      os: "linux",
      arch: null,
      command:
        "docker run -d --name krm --pid host --net host -v /:/host:ro \\\n  -e KRM_URL=https://ket.example.com -e KRM_NAME=web-9 -e KRM_TOKEN=ket_krm_9fJ2kLq0Wx7Zb3Nc ghcr.io/ket/krm:1.2.0",
    },
    {
      method: "helm",
      os: "linux",
      arch: null,
      command:
        "helm upgrade --install krm oci://ghcr.io/ket/charts/krm \\\n  --set url=https://ket.example.com --set token=ket_krm_9fJ2kLq0Wx7Zb3Nc",
    },
  ],
  token: "ket_krm_9fJ2kLq0Wx7Zb3Nc",
  token_key: TOKENS[0],
};

const ENROLL = [
  {
    id: "key_01m9eq1e1",
    name: "web fleet",
    display_prefix: "ket_krm_e1Pq",
    name_pattern: "web-*",
    profile_ids: ["krp_web", "krp_fra"],
    labels: { role: "web" },
    max_uses: 50,
    uses: 12,
    expires_at: new Date(NOW + 30 * 86_400_000).toISOString(),
    last_used_at: ago(60 * 3),
    created_at: ago(60 * 24 * 14),
  },
];

const statusOf = (input: Record<string, unknown>) =>
  input.monitor === SELF_ID
    ? SELF_STATUS
    : { ...STATUS, ...(MONITORS.find((m) => m.id === input.monitor) ?? {}) };

const ops = (monitors = MONITORS) => ({
  "krm_monitors.list": (input: Record<string, unknown>) => ({
    monitors: monitors.filter(
      (m) => !input.profile_id || (m.profile_ids ?? []).includes(String(input.profile_id)),
    ),
    next: null,
  }),
  "krm_monitors.status": statusOf,
  "krm_monitors.get": statusOf,
  "krm_monitors.tokens": { tokens: TOKENS },
  "krm_monitors.install_commands": COMMANDS,
  "krm_monitors.create": (input: Record<string, unknown>) => ({
    ...monitor([`krm_new`, String(input.name), "pending", "linux", "x86_64", {}], 5),
  }),
  "krm_enrollment.list": { keys: ENROLL },
  "krm_profiles.list": { profiles: PROFILES },
  "krm_config.get": CONFIG,
  "krm_config.schema": { schema: SCHEMA, defaults: {}, version: 1 },
  "krm_config.versions": { versions: VERSIONS, next: null },
  "krm_config.diff": {
    from: VERSIONS[1],
    to: VERSIONS[0],
    changes: [
      { path: "collectors.cpu.interval", op: "changed", from: "10s", to: "5s" },
      { path: "collectors.network.interval", op: "added", from: null, to: "5s" },
      { path: "collectors.temperature.enabled", op: "removed", from: false, to: null },
    ],
  },
  "krm_metrics.catalog": CATALOG,
  "krm_metrics.query": NETWORK,
  "krm_metrics.processes": { rows: PROCESSES, truncated: false },
  "krm_metrics.containers": { rows: CONTAINERS, truncated: false },
  "krm_metrics.runtimes": { rows: RUNTIMES, truncated: false },
  "krm_metrics.checks": { rows: CHECKS, truncated: false },
  "krm_metrics.latest": (input: Record<string, unknown>) => {
    const v: Record<string, number> = {
      "hw.gpu.utilization": 0.73,
      "hw.gpu.memory.usage": 1.71e10,
      "hw.gpu.memory.limit": 2.4e10,
      "hw.gpu.temperature": 66,
      "hw.gpu.power": 61,
    };
    const value = v[String(input.metric)];
    return {
      points:
        value == null
          ? []
          : [
              {
                metric: input.metric,
                monitor_id: ID,
                monitor: "web-1",
                labels: { "hw.id": "0", "hw.name": "NVIDIA L4" },
                ts: NOW,
                value,
              },
            ],
    };
  },
  "krm_runtimes.detected": { runtimes: DETECTED },
  "otel_logs.search": { logs: LOGS, next: null },
});

/** The admin page's "Install KRM on this node" (admin › Nodes). */
export const SELF_OPS = {
  "krm_self.get": {
    enabled: true,
    env_id: null,
    effective_env_id: "env_production",
    node_overrides: { "ket@ket-2": false },
    public_downloads: false,
    nodes: [
      {
        node: "ket@ket-1",
        hostname: "ket-1",
        enabled: true,
        state: "running",
        reason: null,
        monitor_id: SELF_ID,
        monitor: "ket@ket-1",
        env_id: "env_production",
        os_pid: 4410,
        restarts: 0,
        supervisor: "muontrap",
        binary: "/opt/ket/bin/krm",
        socket: "/run/ket/krm.sock",
        reported_at: ago(0.1),
      },
      {
        node: "ket@ket-2",
        hostname: "ket-2",
        enabled: false,
        state: "off",
        reason: null,
        monitor_id: null,
        monitor: null,
        env_id: null,
        os_pid: null,
        restarts: 0,
        supervisor: "muontrap",
        binary: "/opt/ket/bin/krm",
        socket: null,
        reported_at: null,
      },
      {
        node: "ket@ket-3",
        hostname: "ket-3",
        enabled: true,
        state: "backoff",
        reason: "exited with 1 (krm: cannot open /proc/stat)",
        monitor_id: "krm_01m9ep4nself0a03g08c5dem8u",
        monitor: "ket@ket-3",
        env_id: "env_production",
        os_pid: null,
        restarts: 3,
        supervisor: "muontrap",
        binary: "/opt/ket/bin/krm",
        socket: "/run/ket/krm.sock",
        reported_at: ago(4),
      },
    ],
  },
  "krm_instance_settings.get": {
    public_downloads: false,
    self_env_id: null,
    krm_bin: "/opt/ket/bin/krm",
    krm_socket: "/run/ket/krm.sock",
  },
};

// ---- Railway (27 §15, #572): Ket's service with three replicas in two regions, Postgres, a retired replica hidden ----

const RW_ALL = ["edge", "api", "query", "ai", "scripts", "jobs", "state"];
const REGIONS = ["europe-west4-drams3a", "us-west2", "us-east4-eqdc4a", "asia-southeast1-eqsg3a"];
const rwMonitor = (
  id: string,
  name: string,
  svc: [id: string, name: string],
  ref: Record<string, unknown>,
  extra: Record<string, unknown> = {},
) => ({
  ...monitor([id, name, "online", "", "", {}], 0),
  os: null,
  arch: null,
  agent_version: null,
  update_available: false,
  hostname: null,
  profile_ids: [],
  description: null,
  last_seen_at: ago(0.5),
  platform: "railway",
  group_key: `railway:${svc[0]}`,
  platform_ref: { service_id: svc[0], service: svc[1], ...ref },
  ...extra,
});
const KET_SVC: [string, string] = ["5c1f0e2a-ket", "ket"];
const PG_SVC: [string, string] = ["8d2e1f3b-pg", "Postgres"];
const rid = (i: number) =>
  `${(0x0f1e2d3c + i * 7919).toString(16).padStart(8, "0")}-4b5a-4968-8776-6554433221${String(i).padStart(2, "0")}`;
const KET_REPLICAS = [
  { host: "7f3c2a1b9e0d", region: REGIONS[0], node: "ket@10.250.0.4", state: "clustered" },
  { host: "c41d7e0a5b62", region: REGIONS[0], node: "ket@10.250.0.5", state: "clustered" },
  { host: "e9a03b6f1c84", region: REGIONS[1], node: "ket@10.250.1.9", state: "joining" },
];
const rwKet = (n: number, worst = false) =>
  Array.from({ length: n }, (_, i) => {
    const r = KET_REPLICAS[i] ?? {
      host: `r${i}`,
      region: REGIONS[i % 4],
      node: `ket@fd12:${(i * 37).toString(16)}::${i}`,
      state: i % 2 ? "not_clustered" : "clustered",
    };
    const adopted = worst ? i % 2 === 0 : true;
    return rwMonitor(
      `krm_01m9rw0ket${String(i).padStart(3, "0")}a03g08c5d`,
      adopted ? `ket@${r.host}` : `rw.ket.${rid(i).slice(0, 8)}`,
      KET_SVC,
      {
        kind: "replica",
        replica_id: rid(i),
        region: r.region,
        status: r.state === "joining" ? "INITIALIZING" : i === 5 ? "CRASHED" : "RUNNING",
        deployment_id: "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d",
        first_seen_ms: NOW - (r.state === "joining" ? 20_000 : 3 * 3_600_000),
        ...(adopted && { node: r.node, roles: i < 2 ? RW_ALL : ["edge", "api", "ai", "scripts"] }),
      },
      {
        self: adopted,
        state: r.state === "joining" ? "pending" : i === 5 ? "degraded" : "online",
      },
    );
  });
const rwReplicaItems = (n: number, worst = false) =>
  rwKet(n, worst).map((m, i) => {
    const ref = m.platform_ref as Record<string, unknown>;
    const r = KET_REPLICAS[i];
    const state = r?.state ?? (i % 2 ? "not_clustered" : "clustered");
    const node = (ref.node as string | undefined) ?? null;
    return {
      node: state === "clustered" || r ? (node ?? `ket@10.250.2.${i}`) : node,
      address: node?.split("@")[1] ?? null,
      hostname: r?.host ?? null,
      replica_id: ref.replica_id,
      region: ref.region,
      deployment_id: ref.deployment_id,
      roles: (ref.roles as string[] | undefined) ?? [],
      state,
      self: i === 0,
      via: state === "clustered" ? [] : ["railway"],
      first_seen_at: ref.first_seen_ms,
      error: state === "not_clustered" ? "connect timeout (epmd unreachable on :4369)" : null,
      monitor_id: m.id,
      monitor_name: m.name,
      railway_status: ref.status,
    };
  });
const rwMonitors = (n: number, worst = false) => [
  ...MONITORS.slice(0, worst ? 3 : 2),
  rwMonitor(
    "krm_01m9rw0ketsvc0a03g08c5d",
    worst ? "rw.ket-production-eu-primary-cluster-with-a-long-name" : "rw.ket",
    worst
      ? [KET_SVC[0], "ket-production-eu-primary-cluster-with-a-very-long-service-name"]
      : KET_SVC,
    {
      kind: "service",
    },
  ),
  ...rwKet(n, worst),
  rwMonitor("krm_01m9rw0pgsvc00a03g08c5d", "rw.postgres", PG_SVC, { kind: "service" }),
  rwMonitor("krm_01m9rw0pgrep00a03g08c5d", "rw.postgres.3b9f0c1e", PG_SVC, {
    kind: "replica",
    replica_id: "3b9f0c1e-77aa-4c1d-9e0f-1a2b3c4d5e6f",
    region: REGIONS[0],
    status: "RUNNING",
    deployment_id: "1c2d3e4f-5a6b-4c7d-8e9f-0a1b2c3d4e5f",
    first_seen_ms: NOW - 9 * 86_400_000,
  }),
];
const rwSeries = (ids: string[], base: number, spread: number) =>
  ids.map((id, k) => ({
    labels: { monitor: id },
    points: Array.from({ length: 60 }, (_, i) => [
      NOW - (59 - i) * 15_000,
      Math.round(Math.max(0.01, base + wave(i, k) * spread) * 1000) / 1000,
    ]),
  }));
const rwSse = (monitors: { id: string; platform?: string }[]) => {
  const ids = monitors.filter((m) => m.platform === "railway").map((m) => m.id);
  return {
    "/live/metrics": stream([
      frame("cpu", series(NODES.slice(0, 3), 0.22, 0.09, true)),
      frame("mem", series(NODES.slice(0, 3), 0.48, 0.08)),
      frame("disk", series(NODES.slice(0, 3), 0.41, 0.11)),
      frame("rw_cpu", rwSeries(ids, 0.9, 0.4)),
      frame(
        "rw_cpu_limit",
        rwSeries(ids, 8, 0).map((s) => ({ ...s, points: s.points.map(([t]) => [t, 8]) })),
      ),
      frame("rw_mem", rwSeries(ids, 2.6e9, 4e8)),
      frame(
        "rw_mem_limit",
        rwSeries(ids, 8e9, 0).map((s) => ({ ...s, points: s.points.map(([t]) => [t, 8e9]) })),
      ),
    ]),
  };
};
const RW_LIST = rwMonitors(3);
// break-ui: 42 replicas of Ket in 4 regions, half of them not in the cluster, a very long service name
const RW_WORST = rwMonitors(42, true);
const rwOps = (monitors: typeof RW_LIST, items: unknown[]) => ({
  ...ops(monitors as typeof MONITORS),
  "railway_replicas.list": {
    strategy: "railway",
    strategy_note: null,
    polled_at: NOW,
    items,
    next: null,
  },
});

const node = (tab: string) => `${BASE}/nodes/${ID}${tab}`;
const shot = (name: string, route: string, extra: Partial<Shot> = {}): Shot => ({
  area: AREA,
  name,
  route,
  ops: ops(),
  widths: WIDTHS,
  ...extra,
});
const clickText = (text: string) => async (page: Page) => {
  await page.getByText(text, { exact: true }).first().click();
};

export const NODE_SHOTS: Shot[] = [
  shot("list", `${BASE}/nodes`, { sse: LIST_SSE, waitFor: "build-mac" }),
  shot("list-org", `${BASE}/nodes?all=1`, { sse: LIST_SSE, waitFor: "build-mac" }),
  shot("list-worst", `${BASE}/nodes`, { ops: ops(WORST), sse: LIST_SSE, waitFor: "build-mac" }),
  shot("list-empty", `${BASE}/nodes`, { ops: ops([]), waitFor: "No nodes yet" }),
  shot("list-railway", `${BASE}/nodes`, {
    ops: rwOps(RW_LIST, rwReplicaItems(3)),
    sse: rwSse(RW_LIST),
    waitFor: "rw.postgres.3b9f0c1e",
  }),
  shot("list-railway-worst", `${BASE}/nodes`, {
    ops: rwOps(RW_WORST, rwReplicaItems(42, true)),
    sse: rwSse(RW_WORST),
    waitFor: "rw.postgres.3b9f0c1e",
  }),
  shot("overview", node(""), { sse: NODE_SSE, waitFor: "CPU per core" }),
  shot("processes", node("/processes"), { waitFor: "beam.smp" }),
  shot("containers", node("/containers"), { waitFor: "clickhouse" }),
  shot("gpus", node("/gpus"), { waitFor: "NVIDIA L4" }),
  shot("runtimes", node("/runtimes"), { waitFor: "storefront" }),
  shot("checks", node("/checks"), { waitFor: "legacy-admin" }),
  shot("logs", node("/logs"), { waitFor: "buffer flushed: 14 batches, 0 dropped" }),
  shot("ket", `${BASE}/nodes/${SELF_ID}/ket`, { sse: KET_SSE, waitFor: "Scheduler utilization" }),
  shot("config", node("/config"), { waitFor: "Ignored krm.toml overrides" }),
  shot("config-collectors", node("/config"), {
    waitFor: "Ignored krm.toml overrides",
    play: async (page) => {
      await page.getByRole("button", { name: /^Disk/ }).click();
      await page.getByRole("button", { name: /^Network/ }).click();
      await page.getByText("Keeps 4 of 6:").waitFor();
    },
  }),
  shot("config-history", node("/config"), {
    waitFor: "Ignored krm.toml overrides",
    click: "History",
  }),
  shot("config-diff", node("/config"), { waitFor: "Ignored krm.toml overrides", click: "Diff" }),
  shot("token", node("/token"), { waitFor: "ket_krm_Xb91…" }),
  shot("profiles", `${BASE}/nodes/profiles`, { waitFor: "fra1" }),
  shot("profile-sheet", `${BASE}/nodes/profiles`, {
    waitFor: "fra1",
    play: clickText("linux-web"),
  }),
  shot("wizard", `${BASE}/nodes`, {
    sse: LIST_SSE,
    waitFor: "build-mac",
    click: "Add node",
    steps: [{ fill: "Name", value: "web-9" }],
  }),
  shot("wizard-install", `${BASE}/nodes`, {
    sse: LIST_SSE,
    waitFor: "build-mac",
    click: "Add node",
    steps: [{ fill: "Name", value: "web-9" }, { click: "Create" }],
  }),
  shot("wizard-keys", `${BASE}/nodes`, {
    sse: LIST_SSE,
    waitFor: "build-mac",
    play: async (page) => {
      await page.getByRole("button", { name: "Add node" }).first().click();
      await page.getByRole("dialog").getByRole("tab", { name: "Enrollment keys" }).click();
      await page.getByText("web fleet").waitFor();
    },
  }),
];
