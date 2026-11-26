// Dashboards against a mocked API client (owner ruling): the list (create, open), the tile grid (each tile type,
// add, remove with undo, refresh all) and the dashboard variables (range in the URL, saved as the default).
import { configure, fireEvent, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpName } from "@/lib/api";
import { move, sizeOf, sqlVariables, withVariables } from "@/lib/dashboards";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const member = me({
  orgs: [
    org("acme", [
      project("app", [env("production", "production")], ["insights:read", "insights:write"]),
    ]),
  ],
});
const BASE = "/acme/app/production";
const at = "2026-11-22T10:00:00Z";

const insight = (id: string, name: string, query: Record<string, unknown>) => ({
  id,
  project_id: "prj_app",
  name,
  description: null,
  query,
  view_name: null,
  created_by: "mem_1",
  created_at: at,
  updated_at: at,
});
const INSIGHTS = [
  insight("ins_dau", "Daily users", { kind: "trends", series: [{ event: "$pageview" }] }),
  insight("ins_plans", "By plan", {
    kind: "sql",
    dialect: "ketql",
    query: "SELECT plan, count() AS n FROM events GROUP BY plan",
    viz: { type: "table" },
  }),
];
const trends = (input: Record<string, unknown>) => ({
  kind: "trends",
  interval: "day",
  timezone: "UTC",
  series: [
    {
      series: 0,
      label: "$pageview",
      event: "$pageview",
      math: "total",
      breakdown: null,
      total: 300,
      data: [
        { bucket: "2026-11-21T00:00:00Z", ts: 1, value: 100 },
        { bucket: "2026-11-22T00:00:00Z", ts: 2, value: 200 },
      ],
    },
  ],
  formula: null,
  compare: input.compare
    ? [{ series: 0, label: "$pageview", breakdown: null, total: 150, data: [] }]
    : null,
  meta: { query_ms: 5, rows_read: 10, cached: false, computed_at: at },
});

const dashboard = (tiles: unknown[], variables: Record<string, unknown> = { range: "30d" }) => ({
  id: "dsh_1",
  project_id: "prj_app",
  name: "Growth",
  description: "The weekly numbers",
  tiles,
  variables,
  created_by: "mem_1",
  created_at: at,
  updated_at: at,
});
const TILES = [
  { id: "t_stat", type: "stat", insight_id: "ins_dau", title: "DAU", w: 3, h: 1 },
  { id: "t_sql", type: "insight", insight_id: "ins_plans", w: 6, h: 3 },
  { id: "t_text", type: "text", title: "Notes", text: "Read **this** first", w: 3, h: 2 },
];

type Handler = (input: Record<string, unknown>) => unknown;
function apiWith(ops: Partial<Record<OpName, Handler>> = {}) {
  return mockApi({
    requests: signedIn(member),
    ops: {
      "insights.list": () => ({ insights: INSIGHTS }),
      "insights.query": trends,
      "insights.run": () => ({
        columns: [
          { name: "plan", type: "String" },
          { name: "n", type: "UInt64" },
        ],
        rows: [
          ["pro", 12],
          ["team", 7],
        ],
        sql: "",
        meta: {},
      }),
      ...ops,
    },
  });
}

describe("dashboards list", () => {
  it("lists dashboards and creates one, then opens it", async () => {
    const api = apiWith({
      "dashboards.list": () => ({ dashboards: [dashboard(TILES)], next: null }),
      "dashboards.create": (input) => ({ ...dashboard([]), id: "dsh_new", name: input.name }),
      "dashboards.get": () => ({ ...dashboard([]), id: "dsh_new", name: "Launch" }),
    });
    const r = renderRoute(`${BASE}/dashboards`, { api });
    const table = await r.findByRole("table", { name: "Dashboards" });
    expect((await within(table).findByRole("link", { name: /^Growth/ })).getAttribute("href")).toBe(
      `${BASE}/dashboards/dsh_1`,
    );
    expect(within(table).getByText("3")).toBeTruthy();
    await r.user.click(r.getAllByRole("button", { name: "New dashboard" })[0]);
    const dlg = await r.findByRole("dialog");
    await r.user.type(within(dlg).getByRole("textbox", { name: "Name" }), "Launch");
    await r.user.click(within(dlg).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(r.router.state.location.pathname).toBe(`${BASE}/dashboards/dsh_new`),
    );
    expect(api.calls.find((c) => c.name === "dashboards.create")?.input).toEqual({
      project_id: "prj_app",
      name: "Launch",
    });
  });

  it("explains an empty project", async () => {
    const api = apiWith({ "dashboards.list": () => ({ dashboards: [], next: null }) });
    const r = renderRoute(`${BASE}/dashboards`, { api });
    expect(await r.findByText("No dashboards yet")).toBeTruthy();
  });
});

describe("a dashboard", () => {
  it("draws every tile under the dashboard's variables", async () => {
    const api = apiWith({ "dashboards.get": () => dashboard(TILES) });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    expect(await r.findByRole("heading", { name: "Growth" })).toBeTruthy();
    // the stat: the series total, its delta against the previous period
    expect(await r.findByText("300")).toBeTruthy();
    expect(await r.findByText("+100%")).toBeTruthy();
    // the SQL tile: its result table
    expect(await r.findByRole("cell", { name: "pro" })).toBeTruthy();
    // the text tile: markdown
    expect((await r.findByText("this")).tagName).toBe("STRONG");
    const q = api.calls.find((c) => c.name === "insights.query")?.input as Record<string, unknown>;
    expect(q.date_range).toEqual({ from: "-30d" });
    expect(q.compare).toBe("previous_period");
    const run = api.calls.find((c) => c.name === "insights.run")?.input as Record<string, unknown>;
    expect(run.id).toBe("ins_plans");
    expect(Object.keys(run.variables as object).sort()).toEqual([
      "date_from",
      "date_to",
      "interval",
    ]);
  });

  it("adds an insight as a number and removes a tile with undo", async () => {
    let tiles: unknown[] = [TILES[2]];
    const api = apiWith({
      "dashboards.get": () => dashboard(tiles),
      "dashboards.add_tile": (input) => {
        const t = { id: `t_${tiles.length}`, w: 3, h: 1, ...(input.tile as object) };
        tiles = [...tiles, t];
        return dashboard(tiles);
      },
      "dashboards.remove_tile": (input) => {
        tiles = tiles.filter((t) => (t as { id: string }).id !== input.tile_id);
        return dashboard(tiles);
      },
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await r.user.click(await r.findByRole("button", { name: "Add tile" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Insight…" }));
    const dlg = await r.findByRole("dialog");
    await r.user.click(await within(dlg).findByRole("radio", { name: /Daily users/ }));
    await r.user.click(within(dlg).getByRole("button", { name: "Number" }));
    await r.user.click(within(dlg).getByRole("button", { name: "Add" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.add_tile")?.input).toEqual({
        project_id: "prj_app",
        id: "dsh_1",
        tile: { type: "stat", insight_id: "ins_dau" },
      }),
    );
    await r.user.click(await r.findByRole("button", { name: "Actions for Notes" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Remove tile" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.remove_tile")?.input).toEqual({
        project_id: "prj_app",
        id: "dsh_1",
        tile_id: "t_text",
      }),
    );
    await r.user.click(await r.findByRole("button", { name: "Undo" }));
    await waitFor(() =>
      expect(api.calls.filter((c) => c.name === "dashboards.add_tile").at(-1)?.input).toMatchObject(
        {
          tile: { id: "t_text", type: "text" },
          index: 0,
        },
      ),
    );
  });

  it("edits a text tile from a fresh read, conditional on its updated_at", async () => {
    let reads = 0;
    const later = "2026-11-22T11:00:00Z";
    const api = apiWith({
      // the second read sees a tile another member added after the page loaded
      "dashboards.get": () =>
        ++reads === 1
          ? dashboard([TILES[2]])
          : { ...dashboard([TILES[2], TILES[0]]), updated_at: later },
      "dashboards.update": (input) => dashboard(input.tiles as never),
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await r.user.click(await r.findByRole("button", { name: "Actions for Notes" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Edit text" }));
    const dlg = await r.findByRole("dialog");
    const text = within(dlg).getByRole("textbox", { name: "Text" });
    await r.user.clear(text);
    await r.user.type(text, "Changed");
    await r.user.click(within(dlg).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.update")?.input).toMatchObject({
        expected_updated_at: later,
        tiles: [{ id: "t_text", text: "Changed" }, { id: "t_stat" }],
      }),
    );
  });

  it("refreshes every tile and saves the range as the default", async () => {
    const api = apiWith({
      "dashboards.get": () => dashboard([TILES[1]]),
      "dashboards.variables_update": (input) => dashboard([TILES[1]], input.variables as never),
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await r.findByRole("cell", { name: "pro" });
    const runs = () => api.calls.filter((c) => c.name === "insights.run").length;
    const before = runs();
    await r.user.click(r.getByRole("button", { name: "Refresh all tiles" }));
    await waitFor(() => expect(runs()).toBeGreaterThan(before));
    await r.user.click(r.getByRole("button", { name: /^Time range Last 30 days/ }));
    await r.user.click(await r.findByRole("menuitemradio", { name: "Last 7 days" }));
    await waitFor(() => expect(r.router.state.location.search).toMatchObject({ range: "7d" }));
    await r.user.click(await r.findByRole("button", { name: "Save as default" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.variables_update")?.input).toEqual({
        project_id: "prj_app",
        id: "dsh_1",
        variables: { range: "7d" },
      }),
    );
  });

  it("drops a custom date_from/date_to when saving a range", async () => {
    const vars = { range: "30d", date_from: "2026-01-01", date_to: "2026-01-31" };
    const api = apiWith({
      "dashboards.get": () => dashboard([TILES[2]], vars),
      "dashboards.variables_update": (input) => dashboard([TILES[2]], input.variables as never),
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await r.user.click(await r.findByRole("button", { name: /^Time range Last 30 days/ }));
    await r.user.click(await r.findByRole("menuitemradio", { name: "Last 7 days" }));
    await r.user.click(await r.findByRole("button", { name: "Save as default" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.variables_update")?.input).toEqual({
        project_id: "prj_app",
        id: "dsh_1",
        variables: { range: "7d" },
      }),
    );
  });
});

describe("dashboard filters", () => {
  it("adds the dashboard's filters to every tile and saves them", async () => {
    const api = apiWith({
      "dashboards.get": () => dashboard([TILES[0], TILES[1]]),
      "dashboards.variables_update": (input) => dashboard([TILES[0]], input.variables as never),
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await r.findByRole("cell", { name: "pro" });
    await r.user.click(r.getByRole("button", { name: "Filters" }));
    await r.user.click(await r.findByRole("button", { name: "Add filter" }));
    fireEvent.change(r.getByRole("combobox", { name: "Property" }), { target: { value: "plan" } });
    fireEvent.change(r.getByRole("textbox", { name: "Value" }), { target: { value: "pro" } });
    const f = { scope: "event", prop: "plan", op: "eq", value: "pro" };
    await waitFor(() => {
      const q = api.calls.filter((c) => c.name === "insights.query").at(-1)?.input;
      expect((q as { filters?: unknown[] }).filters).toEqual([f]);
    });
    await waitFor(() => {
      const run = api.calls.filter((c) => c.name === "insights.run").at(-1)?.input;
      expect((run as { variables: { filters?: unknown[] } }).variables.filters).toEqual([f]);
    });
    await r.user.keyboard("{Escape}");
    await r.user.click(await r.findByRole("button", { name: "Save as default" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.variables_update")?.input).toMatchObject({
        variables: { range: "30d", filters: [f] },
      }),
    );
  });
});

describe("dashboard helpers", () => {
  it("moves tiles, names sizes and builds variables", () => {
    expect(move(["a", "b", "c"], 0, 1)).toEqual(["b", "a", "c"]);
    expect(move(["a", "b"], 1, 1)).toEqual(["a", "b"]);
    expect([3, 6, 8, 12].map((w) => sizeOf({ w }))).toEqual(["s", "m", "l", "full"]);
    const v = sqlVariables("7d", {}, Date.parse("2026-11-22T00:00:00Z"));
    expect(v.interval).toBeTruthy();
    expect(Date.parse(v.date_to) - Date.parse(v.date_from)).toBe(7 * 86_400_000);
    expect(withVariables({ kind: "paths" } as never, "30d", "day")).toEqual({
      kind: "paths",
      date_range: { from: "-30d" },
    });
  });
});
