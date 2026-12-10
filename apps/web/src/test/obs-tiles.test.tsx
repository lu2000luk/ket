// Observability tiles and dashboard templates (21 §7, #410) against a mocked API: every tile kind drawn from obs.tile
// with local and federated sources and the dashboard's params, the add-tile dialog, the params bar and "From
// template" on the dashboards list.
import { configure, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { fmtVital, groupLabel, obsTileInput, pointColumns } from "@/components/dashboards/obs-tile";
import type { OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const BASE = "/acme/app/production";
const at = "2026-12-08T10:00:00Z";
const T0 = Date.parse("2026-12-08T09:00:00Z");
const PERMS = ["insights:read", "insights:write", "analytics:read"];
const local = (items: number) => ({
  name: "local",
  type: "local",
  kind: "ket",
  status: "ok",
  error: null,
  partial: false,
  took_ms: 12,
  items,
});
const tempo = { ...local(2), name: "tempo", type: "integration", kind: "tempo" };

const TILES = [
  {
    id: "t_red",
    type: "trace_stats",
    w: 12,
    h: 3,
    title: "Checkout RED",
    // biome-ignore lint/suspicious/noTemplateCurlyInString: the dashboard param syntax
    config: { service: "${service}", breakdown: "none" },
  },
  { id: "t_list", type: "trace_list", w: 6, h: 4, config: { order: "slowest" } },
  { id: "t_vol", type: "log_volume", w: 6, h: 3, config: { breakdown: "severity" } },
  { id: "t_logs", type: "log_stream", w: 6, h: 4, config: { min_severity: 17 } },
  {
    id: "t_metric",
    type: "metric",
    w: 6,
    h: 3,
    title: "Queue depth",
    config: { name: "queue.depth", aggregation: "max" },
    viz: { mode: "value" },
  },
  { id: "t_vitals", type: "web_vitals", w: 12, h: 2, config: {} },
];

const dashboard = (tiles: unknown[], params: Record<string, string> = { service: "checkout" }) => ({
  id: "dsh_1",
  project_id: "prj_app",
  name: "Service",
  description: null,
  tiles,
  variables: { range: "24h", params },
  created_by: "mem_1",
  created_at: at,
  updated_at: at,
});

const tileOut = (i: Record<string, unknown>) => {
  const sources = [local(3), tempo];
  switch (i.type) {
    case "trace_stats":
      return {
        type: "trace_stats",
        step_s: 60,
        partial: false,
        sources,
        result: {
          breakdown: "none",
          groups: [
            {
              key: "",
              source: "local",
              sampled: false,
              points: [
                [T0, 120, 6, 40, 180, 420],
                [T0 + 60_000, 60, 0, 38, 150, 300],
              ],
            },
            {
              key: "",
              source: "tempo",
              sampled: true,
              points: [[T0, 2, 0, 800, 800, 800]],
            },
          ],
          totals: { count: 182, errors: 6, p50: 40, p95: 172.5, p99: 400, sampled: true },
        },
      };
    case "trace_list":
      return {
        type: "trace_list",
        step_s: 60,
        partial: false,
        sources,
        result: {
          traces: [
            {
              trace_id: "0af7651916cd43dd8448eb211c80319c",
              root_service: "web",
              root_name: "GET /checkout",
              start_ms: T0,
              duration_ms: 2400,
              span_count: 12,
              error_count: 1,
              source: "tempo",
            },
            {
              trace_id: "1af7651916cd43dd8448eb211c80319c",
              root_service: "api",
              root_name: "POST /cart",
              start_ms: T0,
              duration_ms: 300,
              span_count: 4,
              error_count: 0,
              source: "local",
            },
          ],
        },
      };
    case "log_volume":
      return {
        type: "log_volume",
        step_s: 60,
        partial: true,
        sources: [local(4), { ...tempo, status: "timeout", error: "deadline", items: 0 }],
        result: {
          breakdown: "severity",
          groups: [
            { key: "info", source: "local", sampled: false, points: [[T0, 40]] },
            { key: "error", source: "local", sampled: false, points: [[T0, 3]] },
          ],
        },
      };
    case "log_stream":
      return {
        type: "log_stream",
        step_s: 60,
        partial: false,
        sources: [local(1)],
        result: {
          logs: [
            {
              time_ns: T0 * 1_000_000,
              service: "payments",
              severity_number: 17,
              severity_text: "ERROR",
              body: "card declined for order 4411",
              trace_id: null,
              span_id: null,
              attributes: {},
              source: "local",
            },
          ],
        },
      };
    case "metric":
      return {
        type: "metric",
        step_s: 60,
        partial: false,
        sources: [local(1)],
        result: {
          series: [
            {
              labels: { ket_source: "local" },
              points: [
                [T0, 12],
                [T0 + 60_000, 17],
              ],
            },
          ],
        },
      };
    default:
      return {
        type: "web_vitals",
        step_s: 60,
        partial: false,
        sources: [local(9)],
        result: {
          vitals: [
            { name: "lcp", p75: 2140, count: 812, good: 640, poor: 40, rating: "good" },
            { name: "inp", p75: 240, count: 530, good: 380, poor: 30, rating: "needs_improvement" },
            { name: "cls", p75: 0.31, count: 790, good: 500, poor: 210, rating: "poor" },
            { name: "fcp", p75: null, count: 0, good: 0, poor: 0, rating: null },
            { name: "ttfb", p75: 640, count: 812, good: 700, poor: 20, rating: "good" },
          ],
        },
      };
  }
};

type Handler = (input: Record<string, unknown>) => unknown;
const apiWith = (ops: Partial<Record<OpName, Handler>>) =>
  mockApi({
    requests: signedIn(me({ orgs: [org("acme", [project("app", [env("production")], PERMS)])] })),
    ops: {
      "insights.list": () => ({ insights: [] }),
      "obs.sources": () => ({
        sources: [
          {
            name: "local",
            type: "local",
            kind: "ket",
            signals: ["traces", "logs", "metrics"],
            status: "ok",
            error: null,
            integration_id: null,
            importable: false,
          },
          {
            name: "tempo",
            type: "integration",
            kind: "tempo",
            signals: ["traces"],
            status: "ok",
            error: null,
            integration_id: "int_1",
            importable: true,
          },
        ],
        max_sources: 8,
      }),
      ...ops,
    },
  });

describe("obs tile helpers", () => {
  it("builds the obs.tile input under the dashboard's range and params", () => {
    const now = Date.parse(at);
    expect(
      obsTileInput(
        TILES[0] as never,
        {
          envId: "env_production",
          range: "24h",
          variables: { params: { service: "checkout" } },
        } as never,
        now,
      ),
    ).toEqual({
      env_id: "env_production",
      type: "trace_stats",
      // biome-ignore lint/suspicious/noTemplateCurlyInString: the dashboard param syntax
      config: { service: "${service}", breakdown: "none" },
      from_ms: now - 86_400_000,
      to_ms: now,
      params: { service: "checkout" },
    });
  });

  it("turns bucket points into chart columns and names groups by source", () => {
    const cols = pointColumns(
      [
        { label: "a", points: [[T0, 2]] },
        { label: "b", points: [[T0 + 60_000, 4]] },
      ],
      (p) => p[1],
    );
    expect(cols).toEqual({
      xs: [T0 / 1000, T0 / 1000 + 60],
      ys: [
        [2, null],
        [null, 4],
      ],
      labels: ["a", "b"],
    });
    const groups = [
      { key: "api", source: "local", sampled: false, points: [] },
      { key: "api", source: "tempo", sampled: true, points: [] },
    ];
    expect(groupLabel(groups[0], groups)).toBe("api · Ket");
    expect(groupLabel({ ...groups[1], key: "" }, groups)).toBe("tempo");
    expect(fmtVital({ name: "cls", p75: 0.314 })).toBe("0.31");
    expect(fmtVital({ name: "lcp", p75: null })).toBe("–");
  });
});

describe("observability tiles on a dashboard", () => {
  it("draws every kind from obs.tile with local and federated sources", async () => {
    const api = apiWith({
      "dashboards.get": () => dashboard(TILES),
      "obs.tile": tileOut,
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    // RED headline: 182 traces over two minutes, 3.3% errors, p95
    const red = await r.findByRole("group", { name: "Checkout RED" });
    expect(within(red).getByRole("button", { name: /Requests/ })).toBeTruthy();
    expect(within(red).getByText("173 ms")).toBeTruthy();
    expect(r.getByText("Federated sources are sampled")).toBeTruthy();
    // traces: slowest first with their source, a row links to the trace page
    const link = await r.findByRole("link", { name: /GET \/checkout/ });
    expect(link.getAttribute("href")).toBe(`${BASE}/traces/0af7651916cd43dd8448eb211c80319c`);
    expect(r.getAllByText("tempo").length).toBeGreaterThan(0);
    // logs, a timed-out source, the metric's last value and the vitals
    expect(await r.findByText("card declined for order 4411")).toBeTruthy();
    expect(r.getByText("No answer from tempo")).toBeTruthy();
    expect(await r.findByText("17")).toBeTruthy();
    expect(await r.findByText("2.14 s")).toBeTruthy();
    expect(r.getByText("0.31")).toBeTruthy();
    expect(r.getByText("Needs work")).toBeTruthy();

    const red_call = api.calls.find(
      (c) => c.name === "obs.tile" && (c.input as { type: string }).type === "trace_stats",
    );
    expect(red_call?.input).toMatchObject({
      env_id: "env_production",
      params: { service: "checkout" },
    });
  });

  it("switches the RED chart and reruns tiles when a dashboard param changes", async () => {
    const api = apiWith({
      "dashboards.get": () => dashboard([TILES[0]]),
      "obs.tile": tileOut,
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    const errors = await r.findByRole("button", { name: /Error rate/ });
    await r.user.click(errors);
    expect(errors.getAttribute("aria-pressed")).toBe("true");
    const input = r.getByRole("textbox", { name: "Service" });
    await r.user.clear(input);
    await r.user.type(input, "payments{Enter}");
    await waitFor(() =>
      expect(
        api.calls.some(
          (c) =>
            c.name === "obs.tile" &&
            (c.input as { params?: { service?: string } }).params?.service === "payments",
        ),
      ).toBe(true),
    );
    expect(await r.findByRole("button", { name: "Save as default" })).toBeTruthy();
  });

  it("adds a trace list tile with TraceQL", async () => {
    const api = apiWith({
      "dashboards.get": () => dashboard([]),
      "dashboards.add_tile": (i) => dashboard([{ id: "t1", w: 6, h: 4, ...(i.tile as object) }]),
      "obs.tile": tileOut,
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await r.user.click(await r.findByRole("button", { name: "Add tile" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Traces, logs or metrics…" }));
    const dlg = await r.findByRole("dialog");
    await r.user.click(within(dlg).getByRole("combobox", { name: "Shows" }));
    await r.user.click(await r.findByRole("option", { name: "Trace list" }));
    await r.user.click(within(dlg).getByRole("button", { name: "TraceQL" }));
    // the query language reads Ket's own data: no source to pick
    expect(within(dlg).queryByRole("combobox", { name: "Source" })).toBeNull();
    await r.user.type(within(dlg).getByRole("textbox", { name: "TraceQL" }), "{{ duration > 1s }");
    await r.user.click(within(dlg).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.add_tile")?.input).toEqual({
        project_id: "prj_app",
        id: "dsh_1",
        tile: { type: "trace_list", config: { source: "local", traceql: "{ duration > 1s }" } },
      }),
    );
  });
});

describe("dashboard templates", () => {
  it("creates a dashboard from a template with its params", async () => {
    const api = apiWith({
      "dashboards.list": () => ({ dashboards: [dashboard(TILES)], next: null }),
      "dashboards.templates": () => ({
        templates: [
          {
            key: "service_overview",
            name: "Service overview",
            description: "Rate, errors and latency of a service",
            category: "traces",
            params: [{ name: "service", label: "Service", default: "" }],
            variables: { range: "24h" },
            tiles: TILES.slice(0, 2),
          },
          {
            key: "logs_overview",
            name: "Logs overview",
            description: "Log volume by severity",
            category: "logs",
            params: [],
            variables: {},
            tiles: TILES.slice(2, 4),
          },
        ],
      }),
      "dashboards.create_from_template": () => dashboard(TILES),
      "dashboards.get": () => dashboard(TILES),
      "obs.tile": tileOut,
    });
    const r = renderRoute(`${BASE}/dashboards`, { api });
    await r.findByText("Service");
    await r.user.click(await r.findByRole("button", { name: "From template" }));
    const dlg = await r.findByRole("dialog");
    expect(await within(dlg).findByRole("radio", { name: /Logs overview/ })).toBeTruthy();
    await r.user.type(within(dlg).getByRole("textbox", { name: "Service" }), "checkout");
    await r.user.click(within(dlg).getByRole("button", { name: "Create dashboard" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.create_from_template")?.input).toEqual({
        project_id: "prj_app",
        template: "service_overview",
        params: { service: "checkout" },
      }),
    );
  });
});
