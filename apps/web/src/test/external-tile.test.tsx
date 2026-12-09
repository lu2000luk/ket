// External-query tiles (12 §7.2, #241) against a mocked API: a PromQL range query under the dashboard's range with
// Grafana-style variables, drawn as a chart and as a table; Loki lines; a Tempo search whose row opens the trace; the
// dialog that adds a tile on a prometheus connector.
import { configure, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { externalInput, interpolate, seriesColumns } from "@/components/dashboards/external-tile";
import type { OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const BASE = "/acme/app/production";
const at = "2026-12-08T10:00:00Z";
const PERMS = ["insights:read", "insights:write", "connectors:read"];
const PROM = {
  id: "t_prom",
  type: "external",
  w: 6,
  h: 3,
  title: "Requests by code",
  config: {
    connector: "metrics",
    op: "query_range",
    // biome-ignore lint/suspicious/noTemplateCurlyInString: Grafana's ${param} variable syntax
    query: 'sum by (code) (rate(http_requests_total{env="${env}"}[$__rate_interval]))',
  },
  viz: { mode: "line" },
};
const MATRIX = {
  result: {
    result_type: "matrix",
    truncated: false,
    series: [
      {
        labels: { code: "200" },
        points: [
          [1765188000, 12.5],
          [1765188060, 13],
          [1765188120, null],
        ],
      },
      {
        labels: { code: "500" },
        points: [
          [1765188060, 0.5],
          [1765188120, 0.75],
        ],
      },
    ],
  },
};
const dashboard = (tiles: unknown[]) => ({
  id: "dsh_1",
  project_id: "prj_app",
  name: "Ops",
  description: null,
  tiles,
  variables: { range: "24h", params: { env: "prod" } },
  created_by: "mem_1",
  created_at: at,
  updated_at: at,
});

type Handler = (input: Record<string, unknown>) => unknown;
const apiWith = (ops: Partial<Record<OpName, Handler>>) =>
  mockApi({
    requests: signedIn(me({ orgs: [org("acme", [project("app", [env("production")], PERMS)])] })),
    ops: { "insights.list": () => ({ insights: [] }), ...ops },
  });

describe("external tile helpers", () => {
  it("interpolates Grafana variables and builds the connectors.query input", () => {
    // biome-ignore lint/suspicious/noTemplateCurlyInString: Grafana's ${param} variable syntax
    const raw = "rate(x[$__rate_interval]) / $__range ${a} ${b}";
    // biome-ignore lint/suspicious/noTemplateCurlyInString: Grafana's ${param} variable syntax
    const out = "rate(x[120s]) / 3600s v ${b}";
    expect(interpolate(raw, 30, 3600, { a: "v" })).toBe(out);
    expect(interpolate("rate(x[$__interval])", 5, 3600)).toBe("rate(x[5s])");
    // biome-ignore lint/suspicious/noTemplateCurlyInString: Grafana's ${param} variable syntax
    expect(interpolate('up{job="${j}"}', 5, 3600, { j: 'a"} or vector(1) #\\' })).toBe(
      'up{job="a\\"} or vector(1) #\\\\"}',
    );
    const now = Date.parse("2026-12-08T10:00:00Z");
    const ctx = {
      envId: "env_production",
      range: "24h" as const,
      variables: { params: { env: "prod" } },
    };
    expect(externalInput(PROM.config as never, ctx as never, now)).toEqual({
      env_id: "env_production",
      id: "metrics",
      kind_op: "query_range",
      payload: {
        query: 'sum by (code) (rate(http_requests_total{env="prod"}[1384s]))',
        start: now / 1000 - 86_400,
        end: now / 1000,
        step: 346,
      },
    });
    expect(
      externalInput(
        { connector: "logs", op: "logs", query: '{a="b"}', limit: 50 },
        ctx as never,
        now,
      ).payload,
    ).toEqual({ query: '{a="b"}', start: now / 1000 - 86_400, end: now / 1000, limit: 50 });
    expect(
      externalInput({ connector: "t", op: "trace", query: " abc " }, ctx as never, now).payload,
    ).toEqual({
      id: "abc",
    });
    expect(seriesColumns(MATRIX.result.series as never, "q")).toEqual({
      xs: [1765188000, 1765188060, 1765188120],
      ys: [
        [12.5, 13, null],
        [null, 0.5, 0.75],
      ],
      labels: ["200", "500"],
    });
  });
});

describe("external tiles on a dashboard", () => {
  it("draws a PromQL range query from connectors.query, as a chart and as a table", async () => {
    const api = apiWith({
      "dashboards.get": () =>
        dashboard([PROM, { ...PROM, id: "t_tab", title: "As table", viz: { mode: "table" } }]),
      "connectors.query": () => MATRIX,
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    expect(await r.findByLabelText("Requests by code")).toBeTruthy();
    const table = await r.findByRole("table", { name: "As table" });
    expect(within(table).getByRole("columnheader", { name: "500" })).toBeTruthy();
    expect(within(table).getByText("0.75")).toBeTruthy();
    const call = api.calls.find((c) => c.name === "connectors.query");
    expect(call?.input).toMatchObject({
      env_id: "env_production",
      id: "metrics",
      kind_op: "query_range",
      payload: { query: 'sum by (code) (rate(http_requests_total{env="prod"}[1384s]))', step: 346 },
    });
  });

  it("lists Loki lines and opens a Tempo trace from a search", async () => {
    const api = apiWith({
      "dashboards.get": () =>
        dashboard([
          {
            id: "t_logs",
            type: "external",
            w: 6,
            h: 3,
            title: "Errors",
            config: { connector: "logs", op: "logs", query: '{app="checkout"}' },
          },
          {
            id: "t_tr",
            type: "external",
            w: 6,
            h: 3,
            title: "Slow",
            config: { connector: "traces", op: "search", query: "{ duration > 1s }" },
          },
        ]),
      "connectors.query": (i) =>
        i.id === "logs"
          ? {
              result: {
                result_type: "streams",
                truncated: false,
                streams: [
                  { labels: { level: "error" }, entries: [[1765188120, "payment declined"]] },
                ],
              },
            }
          : i.kind_op === "search"
            ? {
                result: {
                  traces: [
                    {
                      trace_id: "0af7651916cd43dd8448eb211c80319c",
                      root_service: "checkout",
                      root_name: "POST /checkout",
                      start: 1765188120,
                      duration_ms: 1250,
                    },
                  ],
                },
              }
            : {
                result: {
                  trace_id: "0af7651916cd43dd8448eb211c80319c",
                  start: at,
                  duration_ms: 1250,
                  span_count: 1,
                  error_count: 0,
                  services: ["checkout"],
                  spans: [
                    {
                      span_id: "s1",
                      parent_span_id: null,
                      name: "POST /checkout",
                      kind: "server",
                      status: "ok",
                      status_message: null,
                      service: "checkout",
                      scope: null,
                      ts: at,
                      offset_ns: 0,
                      duration_ns: 1_250_000_000,
                      attributes: {},
                      resource: {},
                      events: [],
                      links: [],
                      user_id: null,
                    },
                  ],
                  truncated: false,
                },
              },
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    expect(await r.findByText("payment declined")).toBeTruthy();
    await r.user.click(await r.findByRole("button", { name: /POST \/checkout/ }));
    await waitFor(() =>
      expect(
        api.calls.find(
          (c) =>
            c.name === "connectors.query" && (c.input as { kind_op?: string }).kind_op === "trace",
        )?.input,
      ).toEqual({
        env_id: "env_production",
        id: "traces",
        kind_op: "trace",
        payload: { id: "0af7651916cd43dd8448eb211c80319c" },
      }),
    );
    // the sheet is titled by the root span, the id under it, with the trace's facts
    const sheet = await r.findByRole("dialog");
    await waitFor(() => expect(within(sheet).getByText(/^1 spans?$/)).toBeTruthy());
    expect(within(sheet).getByRole("heading", { name: "POST /checkout" })).toBeTruthy();
    expect(within(sheet).getByText("0af7651916cd43dd8448eb211c80319c")).toBeTruthy();
  });

  it("adds an external tile on a prometheus connector", async () => {
    const api = apiWith({
      "dashboards.get": () => dashboard([]),
      "connectors.list": () => ({
        connectors: [
          { id: "cnn_1", name: "metrics", kind: "prometheus" },
          { id: "cnn_2", name: "warehouse", kind: "postgres" },
        ],
      }),
      "dashboards.add_tile": (i) => dashboard([{ id: "t1", w: 6, h: 3, ...(i.tile as object) }]),
      "connectors.query": () => MATRIX,
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await r.user.click(await r.findByRole("button", { name: "Add tile" }));
    await r.user.click(await r.findByRole("menuitem", { name: "External query…" }));
    const dlg = await r.findByRole("dialog");
    await r.user.click(within(dlg).getByRole("combobox", { name: "Connector" }));
    expect(r.queryByRole("option", { name: /warehouse/ })).toBeNull();
    await r.user.click(await r.findByRole("option", { name: /metrics/ }));
    await r.user.type(within(dlg).getByRole("textbox", { name: "Query" }), "up");
    await r.user.type(within(dlg).getByRole("textbox", { name: "Step" }), "1m");
    await r.user.click(within(dlg).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.add_tile")?.input).toEqual({
        project_id: "prj_app",
        id: "dsh_1",
        tile: {
          type: "external",
          config: { connector: "metrics", op: "query_range", query: "up", step: "1m" },
          viz: { mode: "line" },
        },
      }),
    );
  });
});
