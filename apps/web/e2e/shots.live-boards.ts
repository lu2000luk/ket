// Screenshot fixtures of live boards (26 §16, #558, area `live-boards`): the Fleet board live, its tiles drawn from a
// mocked `live_metrics.stream` backfill (node metrics, top processes) and from obs.tile (node status, a rate tile),
// the $monitor picker, the Live control, and the add-tile dialog for node tiles.
import type { Page } from "@playwright/test";
import { insightsOps } from "./shots.insights";
import type { Shot } from "./shots.manifest";

const BASE = "/acme/app/production";
const NOW = Date.now();
const ago = (m: number) => new Date(NOW - m * 60_000).toISOString();
const wave = (i: number, k: number) => Math.sin(i / 7 + k) * 0.5 + Math.sin(i / 2.9 + k * 2) * 0.2;

const MONITORS = [
  ["krm_01m9ep4msffxpahzbd98vjazws", "web-1", "online"],
  ["krm_01m9ep4msgfm7amkppfyzmj9s0", "web-2", "online"],
  ["krm_01m9ep4mtve71b071jx8sxn56x", "db-1", "degraded"],
  ["krm_01m9ep4nq0fb0a03g08c5dem7t", "worker-1", "offline"],
] as const;
const LIVE = MONITORS.filter(([, , s]) => s !== "offline");

const monitorRow = ([id, name, state]: (typeof MONITORS)[number], i: number) => ({
  id,
  name,
  state,
  state_reason: state === "degraded" ? "disk 91% full" : null,
  last_seen_at: state === "offline" ? ago(42) : ago(0.1 + i * 0.05),
  hostname: `${name}.eu-central.internal`,
  os: "linux",
  arch: i === 2 ? "aarch64" : "x86_64",
  agent_version: "1.2.0",
  update_available: false,
  labels: { role: name.replace(/-\d+$/, "") },
  self: false,
});

// 15 min at 5 s: the stream's backfill of one metric per live node
const backfill = (base: number, spread: number) =>
  LIVE.map(([id], k) => ({
    labels: { monitor: id },
    points: Array.from({ length: 180 }, (_, i) => [
      NOW - (179 - i) * 5000,
      Math.max(0, Math.round((base + k * spread + wave(i, k) * spread) * 1000) / 1000),
    ]),
  }));

const PROCESSES = [
  ["postgres", 0.62, 3.1e9],
  ["beam.smp", 0.41, 1.4e9],
  ["node", 0.18, 6.2e8],
  ["nginx", 0.07, 4.1e7],
  ["containerd", 0.04, 9.8e7],
  ["redis-server", 0.03, 2.6e8],
  ["systemd-journald", 0.02, 6.1e7],
  ["krm", 0.01, 2.2e7],
] as const;
const proc = (k: 1 | 2) =>
  PROCESSES.map(([name, cpu, mem], i) => ({
    labels: {
      monitor: LIVE[i % LIVE.length][0],
      "process.pid": String(1200 + i * 37),
      "process.name": name,
    },
    points: [[NOW, k === 1 ? cpu : mem]],
  }));

const frame = (id: string, series: unknown) =>
  `event: backfill\ndata: ${JSON.stringify({ id, step_s: 5, series })}\n\n`;

// the tiles' subscription ids are their positions (lib/live.ts liveSubs)
const stream = `retry: 3600000\n\n${[
  frame("t1", backfill(1.2, 0.6)),
  frame("t2", backfill(0.48, 0.12)),
  frame("t3", backfill(0.55, 0.1)),
  frame("t5c", proc(1)),
  frame("t5m", proc(2)),
].join("")}`;

const m = (title: string, name: string, aggregation: string, w = 6) => ({
  type: "metric",
  w,
  h: 3,
  title,
  config: {
    signal: "krm",
    name,
    aggregation,
    by: ["monitor"],
    // biome-ignore lint/suspicious/noTemplateCurlyInString: the dashboard param syntax
    matchers: [["monitor", "=~", "${monitor}"]],
  },
});

const tiles = [
  // biome-ignore lint/suspicious/noTemplateCurlyInString: the dashboard param syntax
  { type: "node_status", w: 12, h: 2, title: "Nodes", config: { monitor: "${monitor}" } },
  m("Load (1 min)", "system.cpu.load_average.1m", "avg"),
  m("Memory used", "system.memory.utilization", "avg"),
  m("Fullest disk", "system.filesystem.utilization", "max"),
  m("Network", "system.network.io", "rate"),
  { type: "top_processes", w: 12, h: 3, title: "Top processes", config: { by: "cpu", limit: 8 } },
].map((x, i) => ({ id: `t_${i}`, ...x }));

const fleet = (live: boolean) => ({
  id: "dsh_fleet",
  project_id: "prj_app",
  name: "Fleet",
  description: null,
  tiles,
  variables: {
    range: "1h",
    params: { monitor: "" },
    param_sources: { monitor: { kind: "krm_monitor", multi: true, title: "Node" } },
  },
  live,
  live_step: 5,
  live_window_s: 900,
  created_by: "mem_1",
  created_at: ago(4_000),
  updated_at: ago(12),
});

// the tiles that do not stream: node status, the rate tile, and every tile when the board is not live
function obsTile(input: Record<string, unknown>) {
  const from = Number(input.from_ms);
  const to = Number(input.to_ms);
  const base = { step_s: 60, partial: false, sources: [] };
  if (input.type === "node_status")
    return { ...base, type: "node_status", result: { monitors: MONITORS.map(monitorRow) } };
  if (input.type === "top_processes")
    return {
      ...base,
      type: "top_processes",
      result: {
        processes: PROCESSES.map(([name, cpu, memory], i) => ({
          monitor: LIVE[i % LIVE.length][0],
          pid: String(1200 + i * 37),
          name,
          cpu,
          memory,
        })),
      },
    };
  const n = Math.min(120, Math.floor((to - from) / 60_000));
  const name = (input.config as { name?: string }).name ?? "";
  const scale = name.includes("network") ? 2.4e6 : name.includes("load") ? 1.2 : 0.5;
  return {
    ...base,
    type: "metric",
    result: {
      series: LIVE.map(([id], k) => ({
        labels: { monitor: id },
        points: Array.from({ length: n }, (_, i) => [
          to - (n - i) * 60_000,
          Math.round(scale * (1 + k * 0.3 + wave(i, k) * 0.4) * 1000) / 1000,
        ]),
      })),
    },
  };
}

const ops = (live: boolean) => ({
  ...insightsOps,
  "dashboards.get": fleet(live),
  "dashboards.list": { dashboards: [fleet(live)], next: null },
  "dashboards.variable_values": {
    values: MONITORS.map(([value, label, state]) => ({ value, label, state })),
  },
  "obs.tile": obsTile,
  "obs.sources": { sources: [], max_sources: 8 },
});

const route = `${BASE}/dashboards/dsh_fleet`;
const sse = { "/live/metrics": stream };

const addNodeTile = (kind: string) => async (page: Page) => {
  await page.getByRole("button", { name: "Add tile" }).click();
  await page.getByRole("menuitem", { name: "Traces, logs or metrics…" }).click();
  const dlg = page.getByRole("dialog");
  await dlg.waitFor();
  await dlg.getByRole("combobox", { name: "Shows" }).click();
  await page.getByRole("option", { name: kind }).click();
  if (kind === "Metric") {
    await dlg.getByRole("combobox", { name: "Data" }).click();
    await page.getByRole("option", { name: "Nodes" }).click();
  }
};

export const LIVE_BOARD_SHOTS: Shot[] = [
  {
    area: "live-boards",
    name: "fleet-live",
    route,
    ops: ops(true),
    sse,
    sseOpen: true,
    waitFor: "beam.smp",
  },
  { area: "live-boards", name: "fleet", route, ops: ops(false), waitFor: "postgres" },
  {
    area: "live-boards",
    name: "live-control",
    route,
    ops: ops(true),
    sse,
    sseOpen: true,
    waitFor: "beam.smp",
    play: async (page) => {
      await page.getByRole("button", { name: "Live", exact: true }).click();
      await page.getByRole("switch", { name: "Live" }).waitFor();
    },
  },
  {
    area: "live-boards",
    name: "monitor-picker",
    route,
    ops: ops(false),
    waitFor: "postgres",
    play: async (page) => {
      await page.getByRole("combobox", { name: "Node" }).click();
      await page.getByRole("option", { name: /db-1/ }).waitFor();
    },
  },
  {
    area: "live-boards",
    name: "add-node-metric",
    route,
    ops: ops(false),
    waitFor: "postgres",
    play: addNodeTile("Metric"),
  },
  {
    area: "live-boards",
    name: "add-top-processes",
    route,
    ops: ops(false),
    waitFor: "postgres",
    play: addNodeTile("Top processes"),
  },
];
