// The time heatmap in the app (15 §3.9, §3.10) against a mocked API: the builder's kind, its options in the AST, the
// viewer's zone at send time, and dashboard tiles (chart with the segment in `?seg.<tile>=`, stat with the summary).
import { configure, fireEvent, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { punchCard } from "@/components/charts/time-heatmap.fixtures";
import type { OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const member = me({
  orgs: [
    org("acme", [
      project(
        "app",
        [env("production", "production")],
        ["insights:read", "insights:write", "events:read"],
      ),
    ]),
  ],
});
const BASE = "/acme/app/production";
const at = "2026-11-22T10:00:00Z";

type Handler = (input: Record<string, unknown>) => unknown;
function apiWith(ops: Partial<Record<OpName, Handler>> = {}) {
  return mockApi({
    requests: signedIn(member),
    ops: {
      "events.list_definitions": () => ({ definitions: [{ name: "$pageview" }] }),
      "events.list_properties": () => ({ properties: [] }),
      "insights.query": () => punchCard,
      ...ops,
    },
  });
}
const queries = (api: ReturnType<typeof apiWith>) =>
  api.calls.filter((c) => c.name === "insights.query");

describe("time heatmap builder", () => {
  it("the kind starts on every event, weekday × hour, and draws the chart", async () => {
    const api = apiWith();
    const r = renderRoute(`${BASE}/insights/new?kind=time_heatmap`, { api });
    expect(await r.findByRole("grid", { name: "Time heatmap chart" })).toBeTruthy();
    const sent = queries(api)[0].input as Record<string, unknown>;
    expect(sent).toMatchObject({
      kind: "time_heatmap",
      series: [{ event: "$any", math: "total" }],
      time_heatmap: { axes: "weekday_hour", aggregate: "sum" },
    });
    expect(sent.interval).toBeUndefined();
    expect((await r.findByRole("combobox", { name: "Series A event" })).getAttribute("value")).toBe(
      "$any",
    );
    expect(r.getByRole("button", { name: "Bots" })).toBeTruthy();
    // `$any` is offered first, under its name
    const picker = r.getByRole("combobox", { name: "Series A event" });
    await r.user.clear(picker);
    await r.user.type(picker, "a");
    expect((await r.findAllByRole("option"))[0].textContent).toBe("Any event");
  });

  it("options edit the AST; the viewer's zone is sent, not saved in the URL", async () => {
    const api = apiWith();
    const r = renderRoute(`${BASE}/insights/new?kind=time_heatmap`, { api });
    await r.findByRole("grid", { name: "Time heatmap chart" });
    const builder = r.getByRole("complementary", { name: "Insight builder" });

    await r.user.click(within(builder).getByRole("combobox", { name: "Time zone" }));
    await r.user.click(await r.findByRole("option", { name: "Viewer" }));
    await waitFor(() =>
      expect(queries(api).at(-1)?.input).toMatchObject({
        time_heatmap: { timezone: "viewer" },
        date_range: { timezone: Intl.DateTimeFormat().resolvedOptions().timeZone },
      }),
    );
    await waitFor(() =>
      expect(
        (r.router.state.location.search as { q?: { date_range?: { timezone?: string } } }).q
          ?.date_range?.timezone,
      ).toBeUndefined(),
    );

    fireEvent.click(within(builder).getByRole("button", { name: "Add bots segment" }));
    await waitFor(() =>
      expect(queries(api).at(-1)?.input).toMatchObject({
        time_heatmap: {
          segments: [
            { key: "all", label: "All traffic" },
            { key: "bots", label: "Bots", bots: "only" },
          ],
        },
      }),
    );
    // the preset is there once
    expect(within(builder).queryByRole("button", { name: "Add bots segment" })).toBeNull();

    await r.user.click(within(builder).getByRole("switch", { name: "Totals" }));
    await waitFor(() =>
      expect(queries(api).at(-1)?.input).toMatchObject({ time_heatmap: { marginals: false } }),
    );
  });

  it("a date × hour grid over more than 92 days does not run", async () => {
    const api = apiWith();
    const q = JSON.stringify({
      kind: "time_heatmap",
      date_range: { from: "-180d" },
      series: [{ event: "$any", math: "total" }],
      time_heatmap: { axes: "date_hour" },
    });
    const r = renderRoute(`${BASE}/insights/new?kind=time_heatmap&q=${encodeURIComponent(q)}`, {
      api,
    });
    expect(await r.findByText("Date × hour covers at most 92 days.")).toBeTruthy();
    expect(queries(api)).toHaveLength(0);
  });
});

const heatInsight = {
  id: "ins_heat",
  project_id: "prj_app",
  name: "When traffic arrives",
  description: null,
  query: {
    kind: "time_heatmap",
    date_range: { from: "-28d" },
    series: [{ event: "$any", math: "total" }],
    time_heatmap: { axes: "weekday_hour" },
  },
  view_name: null,
  created_by: "mem_1",
  created_at: at,
  updated_at: at,
};
const dashboard = {
  id: "dsh_1",
  project_id: "prj_app",
  name: "Traffic",
  description: null,
  tiles: [
    { id: "t_peak", type: "stat", insight_id: "ins_heat", title: "Peak hour", w: 3, h: 1 },
    { id: "t_heat", type: "insight", insight_id: "ins_heat", w: 12, h: 3 },
  ],
  variables: { range: "30d" },
  created_by: "mem_1",
  created_at: at,
  updated_at: at,
};

describe("time heatmap tiles", () => {
  it("draws the chart, keeps the segment in the URL and shows the stat's summary", async () => {
    const api = apiWith({
      "insights.list": () => ({ insights: [heatInsight] }),
      "dashboards.get": () => dashboard,
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1?seg.t_heat=bots`, { api });
    expect(await r.findByRole("grid", { name: "Time heatmap chart" })).toBeTruthy();
    // the URL's segment is selected; the stat tile reads the first segment: its peak and summary line
    expect(r.getByRole("button", { name: "Bots" }).getAttribute("aria-pressed")).toBe("true");
    expect(r.getAllByText(/^Spread evenly across the week/).length).toBeGreaterThan(0);
    // the stat's footer (the chart's sr-only description would read "Spread evenly")
    expect((await r.findAllByText(/^Busiest on Mon between/)).length).toBe(1);
    fireEvent.click(r.getByRole("button", { name: "All traffic" }));
    await waitFor(() =>
      expect((r.router.state.location.search as Record<string, unknown>)["seg.t_heat"]).toBe("all"),
    );
    // no interval goes to the server for this kind
    expect(
      queries(api).every((c) => (c.input as { interval?: string }).interval === undefined),
    ).toBe(true);
  });

  it("a stat tile reads its own ?seg.<tile>= segment", async () => {
    const api = apiWith({
      "insights.list": () => ({ insights: [heatInsight] }),
      "dashboards.get": () => dashboard,
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1?seg.t_peak=bots`, { api });
    await r.findByRole("grid", { name: "Time heatmap chart" });
    // the chart stays on All traffic; the stat shows the Bots summary
    expect(r.getByRole("button", { name: "All traffic" }).getAttribute("aria-pressed")).toBe(
      "true",
    );
    expect(r.getAllByText(/^Spread evenly across the week/).length).toBeGreaterThan(0);
  });
});
