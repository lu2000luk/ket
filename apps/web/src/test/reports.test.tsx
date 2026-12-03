// Scheduled reports (#157) against a mocked API client: the schedule/window helpers, the list (run now, optimistic
// pause), the editor sheet (create from insights), a frozen run (summary, tiles, deliveries, share link) and the
// public share page (frozen tiles; an invalid link).
import { configure, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { ApiError, type OpName } from "@/lib/api";
import { describeCron, fromCron, toCron, windowLabel, windowRange } from "@/lib/reports";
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
const at = "2026-11-23T08:00:00Z";

const run = (extra: Record<string, unknown> = {}) => ({
  id: "rpr_1",
  report_id: "rpt_1",
  env_id: "env_production",
  trigger: "schedule",
  status: "delivered",
  ran_at: at,
  finished_at: at,
  window_from: "2026-11-15T23:00:00Z",
  window_to: "2026-11-22T23:00:00Z",
  summary: { tiles: 2, tile_errors: 1, facts: 1, window: "week of 2026-11-16 to 2026-11-22" },
  narrative: "Orders reached **1,284**.",
  narrative_status: "validated",
  deliveries: [
    { kind: "email", target: "team@acme.test", status: "sent" },
    {
      kind: "slack",
      target: "secret opsSlack",
      status: "failed",
      error: "slack: channel_not_found",
    },
  ],
  error: null,
  shared: false,
  share_expires_at: null,
  ...extra,
});

const report = (extra: Record<string, unknown> = {}) => ({
  id: "rpt_1",
  project_id: "prj_app",
  env_id: "env_production",
  name: "Weekly growth",
  description: null,
  source: { dashboard: "dsh_1" },
  schedule: { cron: "0 8 * * 1" },
  params: { window: "week" },
  delivery: [{ kind: "email", to: ["team@acme.test"] }],
  narrative: true,
  enabled: true,
  created_by: "mem_1",
  next_run_at: "2099-01-05T07:00:00Z",
  last_run_at: at,
  last_run: run(),
  created_at: at,
  updated_at: at,
  ...extra,
});

const FROZEN = {
  report: { id: "rpt_1", name: "Weekly growth", description: null },
  ran_at: at,
  timezone: "Europe/Rome",
  window: {
    from: "2026-11-15T23:00:00Z",
    to: "2026-11-22T23:00:00Z",
    interval: "day",
    label: "week",
  },
  tiles: [
    {
      id: "t1",
      type: "stat",
      title: "Orders",
      kind: "sql",
      w: 3,
      h: 1,
      result: { columns: [{ name: "orders", type: "UInt64" }], rows: [[1284]], sql: "", meta: {} },
    },
    {
      id: "t2",
      type: "insight",
      title: "Refunds",
      kind: "sql",
      w: 12,
      h: 2,
      error: { code: "invalid_input", message: "Unknown column refund_reason" },
    },
  ],
  facts: [{ tile: "Orders", label: "Orders: orders", value: 1284, unit: null }],
};

type Handler = (input: Record<string, unknown>) => unknown;
function apiWith(ops: Partial<Record<OpName, Handler>> = {}) {
  return mockApi({
    requests: signedIn(member),
    ops: {
      "reports.list": () => ({ reports: [report()], next: null }),
      "dashboards.list": () => ({
        dashboards: [{ id: "dsh_1", name: "Growth", tiles: [], variables: {} }],
        next: null,
      }),
      "insights.list": () => ({
        insights: [{ id: "ins_1", name: "Signups", query: { kind: "trends" } }],
      }),
      ...ops,
    },
  });
}

describe("report helpers", () => {
  it("maps schedule presets to cron and back, and labels them", () => {
    for (const cron of ["15 8 * * *", "30 7 * * 1-5", "0 8 * * 1", "0 9 1 * *"])
      expect(toCron(fromCron(cron))).toBe(cron);
    expect(fromCron("0 8 * * 0")).toMatchObject({ freq: "weekly", day: 7 });
    expect(toCron({ freq: "weekly", day: 7, time: "08:00", cron: "" })).toBe("0 8 * * 0");
    expect(fromCron("*/5 * * * *").freq).toBe("custom");
    expect(describeCron("0 8 * * 1")).toBe("Every Monday at 08:00");
    expect(describeCron("*/5 * * * *")).toBe("Cron */5 * * * *");
    expect(windowLabel({ window: "week" })).toBe("Previous week");
    expect(windowLabel({})).toBe("Dashboard range");
    expect(windowRange("2026-11-15T23:00:00Z", "2026-11-22T23:00:00Z", "Europe/Rome")).toMatch(
      /Nov 16\s*–\s*22, 2026/,
    );
    expect(windowRange(null, null)).toBeNull();
  });
});

describe("reports list", () => {
  it("lists reports, runs one now and pauses one optimistically", async () => {
    let enabled = true;
    const api = apiWith({
      "reports.list": () => ({ reports: [report({ enabled })], next: null }),
      "reports.run_now": () => run({ status: "running", trigger: "manual" }),
      "reports.update": (input) => {
        enabled = input.enabled as boolean;
        return report({ enabled });
      },
    });
    const r = renderRoute(`${BASE}/reports`, { api });
    const table = await r.findByRole("table", { name: "Reports" });
    expect(await within(table).findByText("Every Monday at 08:00")).toBeTruthy();
    expect(await within(table).findByText("Dashboard · Growth")).toBeTruthy();
    await r.user.click(within(table).getByRole("button", { name: "Actions for Weekly growth" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Run now" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "reports.run_now")?.input).toEqual({
        env_id: "env_production",
        id: "rpt_1",
      }),
    );
    await r.user.click(within(table).getByRole("button", { name: "Actions for Weekly growth" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Pause" }));
    expect(await within(table).findByText("Paused")).toBeTruthy();
    expect(api.calls.find((c) => c.name === "reports.update")?.input).toEqual({
      env_id: "env_production",
      id: "rpt_1",
      enabled: false,
    });
  });

  it("creates a report of insights from the sheet", async () => {
    const api = apiWith({
      "reports.create": (input) => report({ id: "rpt_new", name: input.name }),
      "reports.get": () => report({ id: "rpt_new" }),
      "report_runs.list": () => ({ runs: [], next: null }),
    });
    const r = renderRoute(`${BASE}/reports?new=1`, { api });
    const sheet = await r.findByRole("dialog");
    await r.user.click(within(sheet).getByRole("button", { name: "Create report" }));
    expect(await within(sheet).findByText("Give the report a name")).toBeTruthy();
    await r.user.type(within(sheet).getByRole("textbox", { name: "Name" }), "KPIs");
    await r.user.click(within(sheet).getByRole("button", { name: "Insights" }));
    await r.user.click(await within(sheet).findByRole("checkbox"));
    await r.user.click(within(sheet).getByRole("button", { name: "Create report" }));
    await waitFor(() => expect(api.calls.some((c) => c.name === "reports.create")).toBe(true));
    expect(api.calls.find((c) => c.name === "reports.create")?.input).toEqual({
      env_id: "env_production",
      name: "KPIs",
      source: { insights: ["ins_1"] },
      schedule: { cron: "0 8 * * 1" },
      params: { window: "week" },
      delivery: [],
      narrative: false,
      attachments: { inline_charts: true, xlsx: false, csv: false },
      enabled: true,
    });
    await waitFor(() => expect(r.router.state.location.pathname).toBe(`${BASE}/reports/rpt_new`));
  });
});

describe("a frozen run", () => {
  it("shows the checked summary, the frozen tiles, deliveries, and creates a share link", async () => {
    const api = apiWith({
      "report_runs.get": () => ({ ...run(), frozen: FROZEN }),
      "report_runs.share": () => ({
        token: "tok",
        path: "/s/report/env_production/tok",
        url: "",
        expires_at: "2099-01-01T00:00:00Z",
      }),
    });
    const r = renderRoute(`${BASE}/reports/rpt_1/runs/rpr_1`, { api });
    expect(await r.findByRole("heading", { name: "Weekly growth", level: 1 })).toBeTruthy();
    expect(r.getByText("Numbers checked")).toBeTruthy();
    expect((await r.findByText("1,284", { selector: "strong" })).tagName).toBe("STRONG");
    expect(r.getByText("This tile failed")).toBeTruthy();
    expect(r.getByText("slack: channel_not_found")).toBeTruthy();
    expect(
      within(r.getByRole("table", { name: "Fact sheet" })).getByText("Orders: orders"),
    ).toBeTruthy();
    // frozen: nothing re-queried
    expect(api.calls.some((c) => c.name === "insights.query" || c.name === "insights.run")).toBe(
      false,
    );

    await r.user.click(r.getByRole("button", { name: "Export" }));
    expect(await r.findByRole("menuitem", { name: "Export CSV" })).toBeTruthy();
    await r.user.keyboard("{Escape}");

    await r.user.click(r.getByRole("button", { name: "Share" }));
    const dlg = await r.findByRole("dialog");
    await r.user.click(within(dlg).getByRole("button", { name: "Create link" }));
    const link = (await within(dlg).findByRole("textbox", { name: "Link" })) as HTMLInputElement;
    expect(link.value).toMatch(/\/s\/report\/env_production\/tok$/);
    expect(api.calls.find((c) => c.name === "report_runs.share")?.input).toEqual({
      env_id: "env_production",
      id: "rpt_1",
      run_id: "rpr_1",
      days: 30,
    });
  });
});

describe("the public share page", () => {
  it("renders the frozen run without the app shell", async () => {
    const api = apiWith({
      "report_runs.view": () => ({
        run: {
          id: "rpr_1",
          status: "delivered",
          ran_at: at,
          narrative: null,
          narrative_status: null,
        },
        frozen: FROZEN,
      }),
    });
    const r = renderRoute("/s/report/env_production/tok", { api });
    expect(await r.findByRole("heading", { name: "Weekly growth", level: 1 })).toBeTruthy();
    expect(r.getByText("Read-only snapshot")).toBeTruthy();
    expect(r.queryByRole("navigation", { name: /breadcrumb/i })).toBeNull();
    expect(api.calls.find((c) => c.name === "report_runs.view")?.input).toEqual({
      env_id: "env_production",
      token: "tok",
    });
  });

  it("explains an invalid link", async () => {
    const api = apiWith({
      "report_runs.view": () => {
        throw new ApiError(404, "not_found", "not found");
      },
    });
    const r = renderRoute("/s/report/env_production/gone", { api });
    expect(await r.findByText("This link is not valid")).toBeTruthy();
  });
});
