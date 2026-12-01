// Action tiles and the SQL tile chart editor against a mocked API client: the tile's form runs the script job
// (dashboards.run_action) after a confirmation, shows the result or the error with a link to the invocation, checks
// required fields, is disabled without jobs:write; the editor adds an action tile; "Edit chart" saves the insight's viz.
import { configure, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { actionArgs } from "@/components/dashboards/action-tile";
import type { OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const runner = (perms: string[], kind: "production" | "development" = "production") =>
  me({ orgs: [org("acme", [project("app", [env("production", kind)], perms)])] });
const WRITER = ["insights:read", "insights:write", "jobs:write", "scripts:read"];
const BASE = "/acme/app/production";
const at = "2026-11-22T10:00:00Z";

const ACTION = {
  id: "t_act",
  type: "action",
  w: 3,
  h: 2,
  action: {
    script: "billing",
    job: "refund",
    label: "Refund now",
    params: [
      { name: "order", label: "Order", type: "text", required: true },
      { name: "amount", type: "number", default: 10 },
      { name: "notify", label: "Notify", type: "boolean" },
    ],
  },
};
const SQL_INSIGHT = {
  id: "ins_plans",
  project_id: "prj_app",
  name: "By plan",
  description: null,
  query: { kind: "sql", dialect: "ketql", query: "SELECT plan, n FROM t", viz: { type: "table" } },
  view_name: null,
  created_by: "mem_1",
  created_at: at,
  updated_at: at,
};
const dashboard = (tiles: unknown[]) => ({
  id: "dsh_1",
  project_id: "prj_app",
  name: "Ops",
  description: null,
  tiles,
  variables: { range: "30d" },
  created_by: "mem_1",
  created_at: at,
  updated_at: at,
});

type Handler = (input: Record<string, unknown>) => unknown;
function apiWith(perms: string[], ops: Partial<Record<OpName, Handler>>, kind?: "development") {
  return mockApi({
    requests: signedIn(runner(perms, kind)),
    ops: {
      "insights.list": () => ({ insights: [SQL_INSIGHT] }),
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

describe("action tiles", () => {
  it("runs the job with the form's values after a confirmation and shows the result", async () => {
    const api = apiWith(WRITER, {
      "dashboards.get": () => dashboard([ACTION]),
      "dashboards.run_action": (i) => ({
        status: "ok",
        script: "billing",
        job: "refund",
        args: i.params,
        result: { refunded: 10 },
        error: null,
        inv_id: "inv_1",
      }),
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await r.user.type(await r.findByRole("textbox", { name: /Order/ }), "o1");
    await r.user.click(r.getByRole("checkbox", { name: "Notify" }));
    await r.user.click(r.getByRole("button", { name: "Refund now" }));
    // a production environment asks first
    const dlg = await r.findByRole("alertdialog");
    expect(api.calls.some((c) => c.name === "dashboards.run_action")).toBe(false);
    await r.user.click(within(dlg).getByRole("button", { name: "Refund now" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.run_action")?.input).toEqual({
        env_id: "env_production",
        id: "dsh_1",
        tile_id: "t_act",
        params: { order: "o1", amount: "10", notify: true },
      }),
    );
    expect(await r.findByText("Done")).toBeTruthy();
    expect(r.getAllByText(/refunded/).length).toBeGreaterThan(0);
    expect(r.getByRole("link", { name: "View invocation" }).getAttribute("href")).toBe(
      `${BASE}/scripts/billing/invocations?inv=inv_1`,
    );
  });

  it("checks required fields, runs without asking where the env does not, and shows a failure", async () => {
    const api = apiWith(
      WRITER,
      {
        "dashboards.get": () => dashboard([ACTION]),
        "dashboards.run_action": () => ({
          status: "error",
          script: "billing",
          job: "refund",
          args: {},
          result: null,
          error: "timeout",
          inv_id: "inv_2",
        }),
      },
      "development",
    );
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await r.user.click(await r.findByRole("button", { name: "Refund now" }));
    expect(await r.findByText("Order is required.")).toBeTruthy();
    expect(api.calls.some((c) => c.name === "dashboards.run_action")).toBe(false);
    await r.user.type(r.getByRole("textbox", { name: /Order/ }), "o2");
    await r.user.click(r.getByRole("button", { name: "Refund now" }));
    expect(await r.findByText("The job failed: timeout")).toBeTruthy();
    expect(r.queryByRole("alertdialog")).toBeNull();
  });

  it("is disabled without jobs:write", async () => {
    const api = apiWith(["insights:read"], { "dashboards.get": () => dashboard([ACTION]) });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    const button = await r.findByRole("button", { name: "Refund now" });
    expect((button as HTMLButtonElement).disabled).toBe(true);
  });

  it("adds an action tile with a job, a label and a form field", async () => {
    const api = apiWith(WRITER, {
      "dashboards.get": () => dashboard([]),
      "script_handlers.list": () => ({
        version: 1,
        hooks: [
          { hook: "jobs.run:refund", handlers: [{ script: "billing" }] },
          { hook: "crash.report", handlers: [{ script: "triage" }] },
        ],
      }),
      "dashboards.add_tile": (i) => dashboard([{ id: "t1", w: 3, h: 2, ...(i.tile as object) }]),
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await r.user.click(await r.findByRole("button", { name: "Add tile" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Action…" }));
    const dlg = await r.findByRole("dialog");
    await r.user.click(within(dlg).getByRole("combobox", { name: "Job" }));
    await r.user.click(await r.findByRole("option", { name: "billing · refund" }));
    await r.user.type(within(dlg).getByRole("textbox", { name: "Button label" }), "Refund");
    await r.user.click(within(dlg).getByRole("button", { name: "Add field" }));
    await r.user.type(within(dlg).getByRole("textbox", { name: "Field 1 name" }), "order");
    await r.user.click(within(dlg).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.add_tile")?.input).toEqual({
        project_id: "prj_app",
        id: "dsh_1",
        tile: {
          type: "action",
          action: {
            script: "billing",
            job: "refund",
            label: "Refund",
            icon: "play",
            style: "default",
            params: [{ name: "order", type: "text" }],
          },
        },
      }),
    );
  });
});

describe("SQL tile chart", () => {
  it("edits the chart type and saves it into the insight's viz", async () => {
    const api = apiWith(WRITER, {
      "dashboards.get": () =>
        dashboard([{ id: "t_sql", type: "insight", insight_id: "ins_plans", w: 6, h: 3 }]),
      "insights.update": (i) => ({ ...SQL_INSIGHT, query: i.query }),
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await r.user.click(await r.findByRole("button", { name: "Actions for tile" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Edit chart…" }));
    const dlg = await r.findByRole("dialog");
    const save = within(dlg).getByRole("button", { name: "Save" }) as HTMLButtonElement;
    expect(save.disabled).toBe(true);
    await r.user.click(await within(dlg).findByRole("combobox", { name: "Chart" }));
    await r.user.click(await r.findByRole("option", { name: "Pie" }));
    expect(within(dlg).getByText("Unsaved chart")).toBeTruthy();
    await r.user.click(save);
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "insights.update")?.input).toMatchObject({
        project_id: "prj_app",
        id: "ins_plans",
        query: { kind: "sql", query: "SELECT plan, n FROM t", viz: { type: "pie", x: "plan" } },
      }),
    );
  });
});

describe("actionArgs", () => {
  it("leaves blanks to the server's defaults, parses JSON and keeps booleans", () => {
    const params = [
      { name: "a", type: "text" as const, required: true },
      { name: "b", type: "number" as const },
      { name: "c", type: "json" as const },
      { name: "d", type: "boolean" as const },
    ];
    expect(actionArgs(params, { a: "x", b: "", c: '{"k":1}', d: false })).toEqual({
      args: { a: "x", c: { k: 1 }, d: false },
    });
    expect(actionArgs(params, { a: " " })).toEqual({ error: "a is required." });
    expect(actionArgs(params, { a: "x", c: "{" })).toEqual({ error: "c is not valid JSON." });
  });
});
