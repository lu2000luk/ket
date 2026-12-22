// Screenshot fixtures of the Grafana JSON import and export (26 §19, #560, area `grafana-json`): the import dialog
// (source, preview, too many tiles, an unreadable file), the export dialog, and an imported dashboard with a value
// grid, several queries in one chart, an unsupported panel and a note.
import type { Page } from "@playwright/test";
import { insightsOps } from "./shots.insights";
import type { Shot } from "./shots.manifest";

const BASE = "/acme/app/production";
const NOW = Date.now();
const ago = (m: number) => new Date(NOW - m * 60_000).toISOString();
const wave = (i: number, k: number) => Math.sin(i / 9 + k) * 0.5 + Math.sin(i / 3.1 + k * 2) * 0.2;

const TILES = [
  { id: "g1", type: "text", w: 12, h: 1, text: "## Overview" },
  {
    id: "g2",
    type: "metric",
    w: 6,
    h: 2,
    title: "CPU busy",
    config: { promql: "avg by (instance) (node_cpu_busy)", legend: "{{instance}}" },
    viz: {
      mode: "value",
      unit: "percentunit",
      thresholds: [
        { value: null, color: "green" },
        { value: 0.6, color: "orange" },
        { value: 0.85, color: "red" },
      ],
    },
  },
  {
    id: "g3",
    type: "metric",
    w: 6,
    h: 2,
    title: "Uptime of $node",
    config: { promql: "time() - node_boot_time_seconds" },
    viz: { mode: "value", unit: "s" },
  },
  {
    id: "g4",
    type: "metric",
    w: 6,
    h: 3,
    title: "Network of $node",
    config: {
      queries: [
        { lang: "promql", query: "rate(node_network_receive_bytes_total[5m])", legend: "in" },
        { lang: "promql", query: "rate(node_network_transmit_bytes_total[5m])", legend: "out" },
      ],
    },
    viz: { mode: "area", unit: "Bps", thresholds: [{ value: 9e6, color: "red" }] },
  },
  {
    id: "g5",
    type: "unsupported",
    w: 6,
    h: 3,
    title: "Memory forecast",
    config: {
      reason: "Ket's PromQL has no holt_winters()",
      construct: "holt_winters",
      language: "promql",
      query:
        'holt_winters(node_memory_MemAvailable_bytes{instance=~"$node"}[30m], 0.3, 0.3) / node_memory_MemTotal_bytes{instance=~"$node"}',
      tile: "metric",
    },
  },
];
const dash = {
  id: "dsh_node",
  project_id: "prj_app",
  name: "Node Exporter Full",
  description: null,
  tiles: TILES,
  variables: {
    range: "24h",
    params: { node: "web-1", job: "node" },
    param_sources: {
      node: {
        kind: "prom_label",
        label: "instance",
        query: 'node_uname_info{job="$job"}',
        multi: true,
        title: "Host",
      },
      job: { kind: "options", options: ["node", "node-staging"], title: "Job" },
    },
  },
  created_by: "mem_1",
  created_at: ago(4_000),
  updated_at: ago(3),
};

function obsTile(input: Record<string, unknown>) {
  const to = Number(input.to_ms);
  const q = JSON.stringify(input.config);
  const line = (name: string, base: number, k: number, by: number) => ({
    labels: { instance: name },
    legend: name,
    points: Array.from({ length: 96 }, (_, i) => [
      to - (96 - i) * 900_000,
      Math.max(0, base + wave(i, k) * by),
    ]),
  });
  const series = q.includes("busy")
    ? [line("web-1", 0.34, 1, 0.1), line("web-2", 0.68, 2, 0.05), line("db-1", 0.91, 3, 0.03)]
    : q.includes("boot")
      ? [line("web-1", 1_990_000, 0, 0)]
      : [line("in", 6.2e6, 1, 4e6), line("out", 2.8e6, 2, 1.6e6)];
  return {
    type: "metric",
    step_s: 900,
    partial: false,
    sources: [],
    result: { series },
  };
}

const panel = (key: string, title: string, over: Record<string, unknown> = {}) => ({
  key,
  section: null,
  panel_type: "timeseries",
  title,
  status: "ok",
  notes: [],
  construct: null,
  tile: { id: key, type: "metric", config: { promql: `node_${key}` } },
  ...over,
});
const PREVIEW = [
  panel("g1", "Quick overview", { panel_type: "row" }),
  panel("g2", "CPU busy", { panel_type: "stat" }),
  panel("g3", "Pressure", {
    panel_type: "bargauge",
    status: "approximate",
    notes: ["drawn as values, not as bars", "its value mappings are not applied"],
  }),
  panel("g4", "Uptime", { panel_type: "stat" }),
  panel("g5", "CPU, memory, disk", { panel_type: "row" }),
  panel("g6", "CPU by mode"),
  panel("g7", "Memory forecast", {
    status: "unsupported",
    construct: "holt_winters",
    notes: ["Ket's PromQL has no holt_winters()"],
  }),
  panel("g8", "Disk layout", {
    panel_type: "nodeGraph",
    status: "text",
    notes: ["Ket has no nodeGraph chart"],
  }),
  panel("g9", "Logs", { panel_type: "row" }),
  panel("g10", "System log", { panel_type: "logs" }),
];
const preview = (tiles: unknown[]) => ({
  name: "Node Exporter Full",
  datasources: [
    {
      key: "DS_PROMETHEUS",
      name: "Prometheus",
      type: "prometheus",
      panels: 6,
      mapping: "prometheus",
    },
    { key: "DS_LOKI", name: "Loki", type: "loki", panels: 1, mapping: "loki" },
    { key: "influx-eu", name: "InfluxDB", type: "influxdb", panels: 1, mapping: "skip" },
  ],
  tiles,
  variables: {},
  warnings: [
    "Its annotation queries are not imported: deploys and incidents are shown on every chart",
  ],
  max_tiles: 50,
});

const ops = {
  ...insightsOps,
  "dashboards.get": dash,
  "dashboards.list": { dashboards: [dash], next: null },
  "dashboards.variable_values": {
    values: ["db-1", "web-1", "web-2"].map((v) => ({ value: v, label: v, state: null })),
  },
  "dashboards.import_grafana_preview": preview(PREVIEW),
  "dashboards.export_grafana": {
    filename: "node-exporter-full.json",
    dashboard: {
      __inputs: [
        {
          name: "DS_KET_PROMETHEUS",
          label: "Ket Prometheus",
          type: "datasource",
          pluginId: "prometheus",
        },
      ],
      title: "Node Exporter Full",
      schemaVersion: 39,
      time: { from: "now-24h", to: "now" },
      panels: [
        {
          id: 2,
          type: "stat",
          title: "CPU busy",
          gridPos: { x: 0, y: 1, w: 12, h: 5 },
          fieldConfig: { defaults: { unit: "percentunit" } },
          targets: [{ refId: "A", expr: "avg by (instance) (node_cpu_busy)" }],
        },
      ],
    },
    notes: [
      { tile_id: "t_9", title: "Restart worker", note: "action tiles have no Grafana panel" },
      { tile_id: "t_12", title: "Funnel", note: "drawn as a table" },
    ],
  },
  "obs.tile": obsTile,
  "obs.sources": { sources: [], max_sources: 8 },
};

const openImport = async (page: Page) => {
  await page.getByRole("button", { name: "Import Grafana dashboard" }).click();
  await page.getByRole("dialog").waitFor();
};
const upload = (body: string) => async (page: Page) => {
  await openImport(page);
  await page
    .getByTestId("grafana-file")
    .setInputFiles({ name: "node.json", mimeType: "application/json", buffer: Buffer.from(body) });
  await page.getByText(body === "{}" ? "Quick overview" : "is not valid JSON").waitFor();
};

const list = `${BASE}/dashboards`;
const area = "grafana-json";
const waitFor = "Node Exporter Full";
export const GRAFANA_JSON_SHOTS: Shot[] = [
  { area, name: "import-source", route: list, ops, waitFor, play: openImport },
  { area, name: "import-bad-file", route: list, ops, waitFor, play: upload("<html>") },
  { area, name: "import-preview", route: list, ops, waitFor, play: upload("{}") },
  {
    area,
    name: "import-too-many",
    route: list,
    ops: {
      ...ops,
      "dashboards.import_grafana_preview": preview([
        ...PREVIEW,
        ...Array.from({ length: 58 }, (_, i) => panel(`h${i}`, `Interface ${i}`)),
      ]),
    },
    waitFor,
    play: upload("{}"),
  },
  {
    area,
    name: "export",
    route: list,
    ops,
    waitFor,
    play: async (page) => {
      await page.getByRole("button", { name: "Actions for Node Exporter Full" }).click();
      await page.getByRole("menuitem", { name: "Export to Grafana JSON…" }).click();
      await page.getByText("DS_KET_PROMETHEUS").waitFor();
    },
  },
  { area, name: "dashboard", route: `${list}/dsh_node`, ops, waitFor: "holt_winters()" },
  {
    area,
    name: "edit-queries",
    route: `${list}/dsh_node`,
    ops,
    waitFor: "holt_winters()",
    play: async (page) => {
      await page.getByRole("button", { name: "Actions for Network of $node" }).click();
      await page.getByRole("menuitem", { name: "Edit tile…" }).click();
      await page.getByRole("dialog").waitFor();
    },
  },
  {
    area,
    name: "empty",
    route: list,
    ops: { ...ops, "dashboards.list": { dashboards: [], next: null } },
    waitFor: "Import Grafana dashboard",
  },
];
