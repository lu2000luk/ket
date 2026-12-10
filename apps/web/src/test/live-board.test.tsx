// Live boards (26 §16, #558) against a mocked API and a mocked stream: the subscriptions a dashboard's tiles ask for,
// bucket merges and pruning, live tiles drawn from backfill then points, node status refetched on a status change,
// $monitor as a picker of monitor names, and the Live control (dashboards.set_live).
import { act, configure, waitFor, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { liveProcesses } from "@/components/dashboards/obs-tile";
import type { OpName } from "@/lib/api";
import { liveSubs, mergeSeries } from "@/lib/live";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const BASE = "/acme/app/production";
const at = "2026-12-08T10:00:00Z";
const T0 = Date.now() - 60_000;
const PERMS = ["insights:read", "insights:write", "analytics:read"];
const WEB = "krm_01m9ep4msffxpahzbd98vjazws";
const DB = "krm_01m9ep4msgfm7amkppfyzmj9s0";

const TILES = [
  {
    id: "t_load",
    type: "metric",
    w: 6,
    h: 3,
    title: "Load",
    config: {
      signal: "krm",
      name: "system.cpu.load_average.1m",
      aggregation: "avg",
      by: ["monitor"],
      // biome-ignore lint/suspicious/noTemplateCurlyInString: the dashboard param syntax
      matchers: [["monitor", "=~", "${monitor}"]],
    },
    viz: { mode: "table" },
  },
  { id: "t_nodes", type: "node_status", w: 12, h: 2, config: {} },
  { id: "t_top", type: "top_processes", w: 6, h: 4, config: { by: "cpu", limit: 5 } },
  {
    id: "t_rate",
    type: "metric",
    w: 6,
    h: 3,
    config: { signal: "krm", name: "system.network.io", aggregation: "rate" },
  },
];

const dashboard = (live: boolean) => ({
  id: "dsh_1",
  project_id: "prj_app",
  name: "Fleet",
  description: null,
  tiles: TILES,
  variables: {
    range: "1h",
    params: { monitor: WEB },
    param_sources: { monitor: { kind: "krm_monitor", multi: true } },
  },
  live,
  live_step: 5,
  live_window_s: 900,
  created_by: "mem_1",
  created_at: at,
  updated_at: at,
});

const nodeRow = (id: string, name: string, state: string) => ({
  id,
  name,
  state,
  state_reason: null,
  last_seen_at: at,
  hostname: `${name}.internal`,
  os: "linux",
  arch: "x86_64",
  agent_version: "1.0.0",
  update_available: false,
  labels: {},
  self: false,
});

class FakeSource {
  static last: FakeSource | undefined;
  listeners: Record<string, ((e: { data: string }) => void)[]> = {};
  onopen?: () => void;
  onerror?: () => void;
  readyState = 1;
  closed = false;
  constructor(readonly url: string) {
    FakeSource.last = this;
  }
  addEventListener(type: string, fn: (e: { data: string }) => void) {
    this.listeners[type] = [...(this.listeners[type] ?? []), fn];
  }
  emit(type: string, data: unknown) {
    for (const fn of this.listeners[type] ?? []) fn({ data: JSON.stringify(data) });
  }
  close() {
    this.closed = true;
  }
}

afterEach(() => vi.unstubAllGlobals());

type Handler = (input: Record<string, unknown>) => unknown;
const apiWith = (ops: Partial<Record<OpName, Handler>>) =>
  mockApi({
    requests: signedIn(me({ orgs: [org("acme", [project("app", [env("production")], PERMS)])] })),
    ops: {
      "insights.list": () => ({ insights: [] }),
      "dashboards.variable_values": () => ({
        values: [
          { value: WEB, label: "web-1", state: "online" },
          { value: DB, label: "db-1", state: "offline" },
        ],
      }),
      "obs.tile": (i) =>
        i.type === "node_status"
          ? {
              type: "node_status",
              step_s: 60,
              partial: false,
              sources: [],
              result: {
                monitors: [nodeRow(WEB, "web-1", "online"), nodeRow(DB, "db-1", "offline")],
              },
            }
          : i.type === "top_processes"
            ? {
                type: "top_processes",
                step_s: 60,
                partial: false,
                sources: [],
                result: {
                  processes: [
                    { monitor: WEB, pid: "42", name: "postgres", cpu: 0.5, memory: 1024 },
                  ],
                },
              }
            : {
                type: "metric",
                step_s: 60,
                partial: false,
                sources: [],
                result: { series: [{ labels: { monitor: WEB }, points: [[T0, 3.5]] }] },
              },
      ...ops,
    },
  });

describe("live board helpers", () => {
  it("asks for one subscription per streamable tile with params filled", () => {
    const { subs, byTile } = liveSubs(TILES as never, { monitor: `${WEB}|${DB}` });
    expect(subs).toEqual([
      {
        id: "t0",
        source: "krm",
        metric: "system.cpu.load_average.1m",
        agg: "avg",
        by: ["monitor"],
        matchers: [["monitor", "=~", `${WEB}|${DB}`]],
      },
      {
        id: "t2c",
        source: "krm",
        metric: "process.cpu.utilization",
        agg: "last",
        by: ["monitor", "process.pid", "process.name"],
      },
      {
        id: "t2m",
        source: "krm",
        metric: "process.memory.usage",
        agg: "last",
        by: ["monitor", "process.pid", "process.name"],
      },
    ]);
    // node status refetches on status events; rate does not stream
    expect(byTile).toEqual({ t_load: ["t0"], t_top: ["t2c", "t2m"] });
    // an empty param drops its matcher; OTel tiles stream only Ket's own data and not PromQL
    const otel = liveSubs(
      [
        { id: "a", type: "metric", config: { name: "q.depth", aggregation: "max" } },
        { id: "b", type: "metric", config: { name: "q.depth", source: "prometheus" } },
        { id: "c", type: "metric", config: { promql: "up" } },
      ] as never,
      {},
    );
    expect(otel.subs).toEqual([{ id: "t0", source: "otel", metric: "q.depth", agg: "max" }]);
    expect(liveSubs([TILES[0]] as never, { monitor: "" }).subs[0].matchers).toBeUndefined();
  });

  it("replaces points of the same timestamp and drops those past the window", () => {
    const into = [
      {
        labels: { monitor: WEB },
        points: [
          [1000, 1],
          [2000, 2],
        ] as [number, number][],
      },
    ];
    expect(
      mergeSeries(
        into,
        [
          {
            labels: { monitor: WEB },
            points: [
              [2000, 5],
              [3000, 6],
            ],
          },
          { labels: { monitor: DB }, points: [[3000, 9]] },
        ],
        1500,
      ),
    ).toEqual([
      {
        labels: { monitor: WEB },
        points: [
          [2000, 5],
          [3000, 6],
        ],
      },
      { labels: { monitor: DB }, points: [[3000, 9]] },
    ]);
  });

  it("builds top processes from the CPU and memory streams", () => {
    const p = (pid: string, name: string) => ({
      monitor: WEB,
      "process.pid": pid,
      "process.name": name,
    });
    const rows = liveProcesses(
      [
        [
          {
            labels: p("1", "nginx"),
            points: [
              [1, 0.1],
              [2, 0.2],
            ],
          },
          { labels: p("2", "postgres"), points: [[2, 0.7]] },
        ],
        [{ labels: p("1", "nginx"), points: [[2, 2048]] }],
      ],
      { by: "cpu", limit: 5 },
    );
    expect(rows).toEqual([
      { monitor: WEB, pid: "2", name: "postgres", cpu: 0.7, memory: null },
      { monitor: WEB, pid: "1", name: "nginx", cpu: 0.2, memory: 2048 },
    ]);
  });
});

describe("a live dashboard", () => {
  it("draws streamed tiles from backfill then points, and refetches node status on a status change", async () => {
    vi.stubGlobal("EventSource", FakeSource);
    const api = apiWith({ "dashboards.get": () => dashboard(true) });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await waitFor(() => expect(FakeSource.last).toBeTruthy());
    const url = new URL(FakeSource.last?.url ?? "", "http://x");
    expect(url.pathname).toBe("/api/v1/environments/env_production/live/metrics");
    expect(url.searchParams.get("step_s")).toBe("5");
    expect(url.searchParams.get("status")).toBe("true");
    expect(
      JSON.parse(url.searchParams.get("subs") ?? "[]").map((s: { id: string }) => s.id),
    ).toEqual(["t0", "t2c", "t2m"]);

    act(() => {
      FakeSource.last?.onopen?.();
      FakeSource.last?.emit("backfill", {
        id: "t0",
        step_s: 5,
        series: [{ labels: { monitor: WEB }, points: [[T0, 1.25]] }],
      });
      FakeSource.last?.emit("backfill", {
        id: "t2c",
        step_s: 5,
        series: [
          {
            labels: { monitor: WEB, "process.pid": "7", "process.name": "beam.smp" },
            points: [[T0, 0.42]],
          },
        ],
      });
      FakeSource.last?.emit("backfill", { id: "t2m", step_s: 5, series: [] });
    });
    // the monitor id reads as its name
    const load = await r.findByRole("table", { name: "Load" });
    expect(within(load).getByText("web-1")).toBeTruthy();
    expect(within(load).getByText("1.25")).toBeTruthy();
    expect(await r.findByText("beam.smp")).toBeTruthy();

    act(() =>
      FakeSource.last?.emit("points", {
        tiles: [{ id: "t0", series: [{ labels: { monitor: WEB }, points: [[T0 + 5000, 2.5]] }] }],
      }),
    );
    expect(await within(load).findByText("2.5")).toBeTruthy();
    // streamed tiles never ask obs.tile; node status and the rate tile do
    const types = () =>
      api.calls.filter((c) => c.name === "obs.tile").map((c) => (c.input as { type: string }).type);
    expect(types()).not.toContain("top_processes");
    expect(types().filter((x) => x === "metric")).toHaveLength(1);
    // the rate tile reads the live window (15 min), not the dashboard's hour: one x-range per board
    const rate = api.calls.find(
      (c) => c.name === "obs.tile" && (c.input as { type: string }).type === "metric",
    )?.input as { from_ms: number; to_ms: number };
    expect(rate.to_ms - rate.from_ms).toBe(900_000);
    await r.findByRole("list", { name: "Node status" });
    const before = types().filter((x) => x === "node_status").length;
    act(() =>
      FakeSource.last?.emit("status", {
        monitor_id: DB,
        name: "db-1",
        from: "online",
        to: "offline",
        reason: null,
      }),
    );
    await waitFor(() => expect(types().filter((x) => x === "node_status").length).toBe(before + 1));
    expect(r.getByText("Live")).toBeTruthy();
  });

  it("turns live mode on through dashboards.set_live and pickers read monitor names", async () => {
    vi.stubGlobal("EventSource", FakeSource);
    FakeSource.last = undefined;
    const api = apiWith({
      "dashboards.get": () => dashboard(false),
      "dashboards.set_live": (i) => ({ ...dashboard(true), live_step: i.live_step }),
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    // not live: tiles read obs.tile, no stream
    expect(await r.findByText("postgres")).toBeTruthy();
    expect(FakeSource.last).toBeUndefined();
    // the $monitor picker and the node series show monitor names
    expect((await r.findAllByText("web-1")).length).toBeGreaterThan(1);

    await r.user.click(r.getByRole("button", { name: "Live" }));
    await r.user.click(await r.findByRole("switch", { name: "Live" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.set_live")?.input).toMatchObject({
        project_id: "prj_app",
        id: "dsh_1",
        live: true,
        live_step: 5,
        live_window_s: 900,
      }),
    );
    await waitFor(() => expect(FakeSource.last).toBeTruthy());
  });
});
