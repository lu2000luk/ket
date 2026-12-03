// Insight pages against a mocked API client (owner ruling): builder → insights.query, async handles, cache info,
// saved insights CRUD, save as cohort, every kind's result, web analytics and revenue.
import { configure, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { ApiError, type OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

// the builder debounces edits (300 ms) and polls handles: give async queries room on a loaded machine
configure({ asyncUtilTimeout: 5000 });

const PERMS = [
  "insights:read",
  "insights:write",
  "cohorts:read",
  "cohorts:write",
  "events:read",
  "users:read",
  "sql:read",
  "config:read",
];
const member = me({
  orgs: [
    org("acme", [
      project("app", [env("production", "production"), env("staging", "staging")], PERMS),
    ]),
  ],
});
const BASE = "/acme/app/production";

type Handler = (input: Record<string, unknown>) => unknown;
function apiWith(ops: Partial<Record<OpName, Handler>> = {}, m = member) {
  return mockApi({
    requests: signedIn(m),
    ops: {
      "events.list_definitions": () => ({
        definitions: [{ name: "$pageview" }, { name: "signup" }],
      }),
      "events.list_properties": () => ({ properties: [{ key: "$os" }, { key: "plan" }] }),
      "cohorts.list": () => ({ cohorts: [{ id: "coh_1", name: "Power users" }], next: null }),
      "groups.list_types": () => ({ group_types: [] }),
      ...ops,
    },
  });
}

const meta = { query_ms: 42, rows_read: 1200, cached: true, computed_at: "2026-11-22T10:00:00Z" };
const trends = {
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
      total: 30,
      data: [
        { bucket: "2026-11-20T00:00:00Z", ts: 1_795_132_800, value: 10 },
        { bucket: "2026-11-21T00:00:00Z", ts: 1_795_219_200, value: 20 },
      ],
    },
  ],
  formula: null,
  compare: null,
  meta,
};
const queries = (api: ReturnType<typeof apiWith>) =>
  api.calls.filter((c) => c.name === "insights.query");

describe("insight builder (08 §2.5)", () => {
  it("runs the AST as an async insights.query and shows the result with its cache info", async () => {
    const api = apiWith({ "insights.query": () => trends });
    const { findByRole, findByText } = renderRoute(`${BASE}/insights/new?kind=trends`, { api });
    // no canvas in happy-dom: the chart falls back to its table
    const table = await findByRole("table", { name: "Trends chart" });
    expect(within(table).getByText("20")).toBeTruthy();
    expect(await findByText("Cached")).toBeTruthy();
    expect(await findByText("1,200 rows read")).toBeTruthy();
    expect(queries(api)[0].input).toMatchObject({
      env_id: "env_production",
      kind: "trends",
      date_range: { from: "-30d" },
      interval: "day",
      series: [{ event: "$pageview", math: "total" }],
      async: true,
      wait_ms: 2000,
    });
  });

  it("edits re-run the query and the builder state mirrors into the URL", async () => {
    const api = apiWith({ "insights.query": () => trends });
    const { findByRole, router, user } = renderRoute(`${BASE}/insights/new?kind=trends`, { api });
    await findByRole("table", { name: "Trends chart" });
    const event = await findByRole("combobox", { name: "Series A event" });
    await user.clear(event);
    await user.type(event, "signup");
    await waitFor(() =>
      expect(queries(api).at(-1)?.input).toMatchObject({ series: [{ event: "signup" }] }),
    );
    await waitFor(() =>
      expect((router.state.location.search as { q?: { series?: unknown } }).q?.series).toEqual([
        { event: "signup", math: "total" },
      ]),
    );
  });

  it("an incomplete funnel says what is missing and does not run", async () => {
    const api = apiWith();
    const { findByText } = renderRoute(`${BASE}/insights/new?kind=funnel`, { api });
    expect(await findByText("A funnel needs at least two steps with events.")).toBeTruthy();
    expect(queries(api)).toHaveLength(0);
  });

  it("polls a long query's handle with progress, and cancel kills it", async () => {
    let cancelled: unknown;
    const api = apiWith({
      "insights.query": () => ({ status: "running", query_id: "qry_1" }),
      "insights.query_result": () => ({
        query_id: "qry_1",
        status: "running",
        progress: { read_rows: 5000, fraction: 0.5, elapsed_ms: 2500 },
      }),
      "insights.query_cancel": (input) => {
        cancelled = input;
        return { query_id: "qry_1", status: "cancelled" };
      },
    });
    const { findByRole, findByText, user } = renderRoute(`${BASE}/insights/new?kind=trends`, {
      api,
    });
    expect(await findByText(/5,000 rows read · 50%/)).toBeTruthy();
    await user.click(await findByRole("button", { name: "Cancel" }));
    await waitFor(() => expect(cancelled).toEqual({ env_id: "env_production", query_id: "qry_1" }));
    expect(await findByText("Query cancelled")).toBeTruthy();
  });

  it("a finished handle shows its result", async () => {
    const api = apiWith({
      "insights.query": () => ({ status: "running", query_id: "qry_2" }),
      "insights.query_result": () => ({ query_id: "qry_2", status: "done", result: trends }),
    });
    const { findByRole } = renderRoute(`${BASE}/insights/new?kind=trends`, { api });
    expect(await findByRole("table", { name: "Trends chart" })).toBeTruthy();
  });

  it("lists the server's validation errors", async () => {
    const api = apiWith({
      "insights.query": () => {
        throw new ApiError(400, "invalid_input", "invalid insight query", {
          errors: [{ path: "/series/0/math", message: "bad math" }],
        });
      },
    });
    const { findByText } = renderRoute(`${BASE}/insights/new?kind=trends`, { api });
    expect(await findByText("/series/0/math: bad math")).toBeTruthy();
  });

  it("refresh re-runs once without the cache", async () => {
    const api = apiWith({ "insights.query": () => trends });
    const { findByRole, user } = renderRoute(`${BASE}/insights/new?kind=trends`, { api });
    await findByRole("table", { name: "Trends chart" });
    await user.click(await findByRole("button", { name: "Refresh" }));
    await waitFor(() => expect(queries(api).at(-1)?.input).toMatchObject({ refresh: true }));
  });

  it("saves a new insight with its chart type and opens it", async () => {
    let created: Record<string, unknown> | undefined;
    const api = apiWith({
      "insights.query": () => trends,
      "insights.create": (input) => {
        created = input;
        return {
          id: "ins_1",
          name: input.name,
          query: input.query,
          description: null,
          updated_at: "x",
        };
      },
      "insights.get": () => ({
        id: "ins_1",
        project_id: "prj_app",
        name: "Views",
        description: null,
        query: {
          kind: "trends",
          date_range: { from: "-30d" },
          series: [{ event: "$pageview" }],
          viz: { type: "bar" },
        },
        view_name: null,
        created_by: "mem_1",
        created_at: "2026-11-22T10:00:00Z",
        updated_at: "2026-11-22T10:00:00Z",
      }),
    });
    const { findByRole, router, user } = renderRoute(`${BASE}/insights/new?kind=trends`, { api });
    await findByRole("table", { name: "Trends chart" });
    await user.click(await findByRole("button", { name: "Save" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByLabelText("Name"), "Views");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(router.state.location.pathname).toBe(`${BASE}/insights/ins_1`));
    expect(created).toMatchObject({
      project_id: "prj_app",
      name: "Views",
      query: { kind: "trends" },
    });
    expect(await findByRole("heading", { name: "Views" })).toBeTruthy();
  });

  it("viewers without insights:write get no save button", async () => {
    const viewer = me({
      orgs: [org("acme", [project("app", [env("production", "production")], ["insights:read"])])],
    });
    const api = apiWith({ "insights.query": () => trends }, viewer);
    const { findByRole, queryByRole } = renderRoute(`${BASE}/insights/new?kind=trends`, { api });
    await findByRole("table", { name: "Trends chart" });
    expect(queryByRole("button", { name: "Save" })).toBeNull();
  });
});

const saved =
  (query: Record<string, unknown>, name = "Saved") =>
  () => ({
    id: "ins_9",
    project_id: "prj_app",
    name,
    description: "about it",
    query,
    view_name: null,
    created_by: "mem_1",
    created_at: "2026-11-22T10:00:00Z",
    updated_at: "2026-11-22T10:00:00Z",
  });

describe("saved insights", () => {
  it("lists, filters and deletes after a confirm", async () => {
    let deleted: unknown;
    const api = apiWith({
      // the server's q (search reaches insights past the loaded pages)
      "insights.list": (i) => ({
        insights: [
          saved(
            { kind: "trends", date_range: { from: "-7d" }, series: [{ event: "a" }] },
            "Signups",
          )(),
          { ...saved({ kind: "sql", query: "SELECT 1" }, "Raw")(), id: "ins_2" },
        ].filter((x) => !i.q || x.name.toLowerCase().includes(String(i.q))),
        next: null,
      }),
      "insights.delete": (input) => {
        deleted = input;
        return {};
      },
    });
    const { findByRole, user, queryByRole } = renderRoute(`${BASE}/insights`, { api });
    const table = await findByRole("table", { name: "Insights" });
    expect(
      (await within(table).findByRole("link", { name: /^Signups/ })).getAttribute("href"),
    ).toBe(`${BASE}/insights/ins_9`);
    // a SQL insight opens in the SQL editor
    expect(within(table).getByRole("link", { name: /^Raw/ }).getAttribute("href")).toBe(
      `${BASE}/sql?insight=ins_2`,
    );
    await user.type(await findByRole("searchbox", { name: "Search" }), "raw");
    await waitFor(() => expect(queryByRole("link", { name: /^Signups/ })).toBeNull());
    await user.click(await findByRole("button", { name: "Actions for Raw" }));
    await user.click(await findByRole("menuitem", { name: "Delete insight" }));
    await user.click(
      within(await findByRole("alertdialog")).getByRole("button", { name: "Delete insight" }),
    );
    await waitFor(() => expect(deleted).toEqual({ project_id: "prj_app", id: "ins_2" }));
  });

  it("updates a saved insight", async () => {
    let updated: Record<string, unknown> | undefined;
    const api = apiWith({
      "insights.get": saved({
        kind: "trends",
        date_range: { from: "-7d" },
        series: [{ event: "a" }],
      }),
      "insights.query": () => trends,
      "insights.update": (input) => {
        updated = input;
        return saved(input.query as Record<string, unknown>)();
      },
    });
    const { findByRole, user } = renderRoute(`${BASE}/insights/ins_9`, { api });
    await findByRole("heading", { name: "Saved" });
    await user.click(await findByRole("button", { name: "Save" }));
    await user.click(within(await findByRole("dialog")).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(updated).toMatchObject({
        project_id: "prj_app",
        id: "ins_9",
        name: "Saved",
        query: { kind: "trends" },
      }),
    );
  });

  it("a SQL insight opens in the SQL editor", async () => {
    const api = apiWith({
      "insights.get": saved({ kind: "sql", dialect: "ketql", query: "SELECT event FROM events" }),
    });
    const { router } = renderRoute(`${BASE}/insights/ins_9`, { api });
    await waitFor(() => expect(router.state.location.pathname).toBe(`${BASE}/sql`));
    expect(router.state.location.search).toEqual({ insight: "ins_9" });
  });
});

describe("each kind's result", () => {
  const range = { from: "-7d" };
  it("funnel steps, and a step becomes a cohort", async () => {
    let cohort: Record<string, unknown> | undefined;
    const api = apiWith({
      "insights.get": saved({
        kind: "funnel",
        date_range: range,
        series: [{ event: "a" }, { event: "b" }],
      }),
      "insights.query": () => ({
        kind: "funnel",
        order: "ordered",
        viz: null,
        window: { value: 14, unit: "day" },
        timezone: "UTC",
        results: [
          {
            breakdown: null,
            steps: [
              {
                step: 0,
                event: "a",
                label: "a",
                count: 100,
                conversion_rate: 1,
                step_conversion_rate: 1,
                drop_off: 0,
                avg_time_to_convert: null,
                median_time_to_convert: null,
              },
              {
                step: 1,
                event: "b",
                label: "b",
                count: 25,
                conversion_rate: 0.25,
                step_conversion_rate: 0.25,
                drop_off: 75,
                avg_time_to_convert: 60,
                median_time_to_convert: 30,
              },
            ],
          },
        ],
        compare: null,
        meta,
      }),
      "cohorts.create_from_insight": (input) => {
        cohort = input;
        return { id: "coh_2" };
      },
    });
    const { findByText, findByRole, user } = renderRoute(`${BASE}/insights/ins_9`, { api });
    expect(await findByText("25% overall conversion · 25 users completed")).toBeTruthy();
    await user.click(await findByRole("button", { name: /Step 2 b\s*: 25 users, 25%/ }));
    const dialog = await findByRole("dialog", { name: "Save as cohort" });
    await user.click(within(dialog).getByRole("button", { name: "Create cohort" }));
    await waitFor(() =>
      expect(cohort).toMatchObject({
        env_id: "env_production",
        name: "Users who reached step 2",
        query: { kind: "funnel" },
        select: { step: 2, dropoff: false },
      }),
    );
  });

  it("retention grid with the average row", async () => {
    const api = apiWith({
      "insights.get": saved({
        kind: "retention",
        date_range: range,
        interval: "day",
        series: [{ event: "a" }],
      }),
      "insights.query": () => ({
        kind: "retention",
        interval: "day",
        timezone: "UTC",
        retention_type: "first_time",
        periods: 2,
        cumulative: false,
        brackets: null,
        start_event: "a",
        return_event: "a",
        cohorts: [
          {
            cohort: "x",
            ts: 1_795_132_800,
            size: 10,
            breakdown: null,
            data: [
              { period: 0, from: 0, to: 0, users: 10, pct: 100, incomplete: false },
              { period: 1, from: 1, to: 1, users: 4, pct: 40, incomplete: true },
            ],
          },
          {
            cohort: "y",
            ts: 1_795_219_200,
            size: 5,
            breakdown: null,
            data: [
              { period: 0, from: 0, to: 0, users: 5, pct: 100, incomplete: true },
              { period: 1, from: 1, to: 1, users: null, pct: null, incomplete: false },
            ],
          },
        ],
        average: {
          data: [
            { period: 0, users: 15, size: 15, pct: 100, weighted_pct: 100 },
            { period: 1, users: 4, size: 10, pct: 40, weighted_pct: 40 },
          ],
        },
        breakdowns: null,
        meta,
      }),
    });
    const { findByRole } = renderRoute(`${BASE}/insights/ins_9`, { api });
    const grid = await findByRole("table", { name: "Retention chart" });
    expect(within(grid).getByRole("rowheader", { name: "Average" })).toBeTruthy();
    expect(within(grid).getAllByText("40%").length).toBeGreaterThan(0);
  });

  it("stickiness, lifecycle and paths render their charts", async () => {
    const cases: [Record<string, unknown>, Record<string, unknown>, string][] = [
      [
        { kind: "stickiness", date_range: range, interval: "day", series: [{ event: "a" }] },
        {
          kind: "stickiness",
          interval: "day",
          timezone: "UTC",
          intervals: 2,
          series: [
            {
              series: 0,
              label: "a",
              event: "a",
              breakdown: null,
              total: 7,
              data: [
                { intervals: 1, users: 5 },
                { intervals: 2, users: 2 },
              ],
            },
          ],
          compare: null,
          meta,
        },
        "a: 7",
      ],
      [
        { kind: "lifecycle", date_range: range, interval: "day", series: [{ event: "a" }] },
        {
          kind: "lifecycle",
          interval: "day",
          timezone: "UTC",
          series: [
            {
              series: 0,
              label: "a",
              event: "a",
              breakdown: null,
              data: [
                {
                  bucket: "x",
                  ts: 1_795_132_800,
                  new: 3,
                  returning: 1,
                  resurrecting: 0,
                  dormant: -2,
                  incomplete: false,
                },
              ],
            },
          ],
          compare: null,
          meta,
        },
        "New: 3; Returning: 1; Resurrecting: 0; Dormant: -2",
      ],
      [
        { kind: "paths", date_range: range, paths: { steps: 3 } },
        {
          kind: "paths",
          timezone: "UTC",
          steps: 3,
          nodes: [
            { level: 1, node: { type: "page", name: "/" }, count: 9, drop_off: 2, continued: 7 },
          ],
          edges: [
            {
              level: 1,
              source: { type: "page", name: "/" },
              target: { type: "event", name: "buy" },
              count: 7,
            },
          ],
          meta,
        },
        "1 nodes, 1 transitions",
      ],
    ];
    for (const [query, result, summary] of cases) {
      const api = apiWith({ "insights.get": saved(query), "insights.query": () => result });
      const { findByText, unmount } = renderRoute(`${BASE}/insights/ins_9`, { api });
      expect(await findByText(summary)).toBeTruthy();
      unmount();
    }
  });

  it("correlation rows can be excluded", async () => {
    const api = apiWith({
      "insights.get": saved({
        kind: "funnel_correlation",
        date_range: range,
        series: [{ event: "a" }, { event: "b" }],
        correlation: { type: "events" },
      }),
      "insights.query": () => ({
        kind: "funnel_correlation",
        correlation_type: "events",
        converted: 40,
        dropped: 60,
        results: [
          {
            event: "coupon",
            converted: 30,
            dropped: 5,
            odds_ratio: 9.1,
            p_value: 0.0001,
            correlation: "success",
            breakdown: null,
          },
        ],
        breakdowns: null,
        meta,
      }),
    });
    const { findByRole, user } = renderRoute(`${BASE}/insights/ins_9`, { api });
    await user.click(await findByRole("button", { name: "Exclude coupon" }));
    await waitFor(() =>
      expect(queries(api).at(-1)?.input).toMatchObject({
        correlation: { exclude_events: ["coupon"] },
      }),
    );
  });
});

describe("web analytics and revenue", () => {
  it("web shows the overview, previous period and top tables", async () => {
    const period = {
      overview: {
        visitors: 310,
        pageviews: 1200,
        sessions: 420,
        bounce_rate: 0.41,
        avg_session_duration: 95,
      },
      series: [{ ts: 1_795_132_800, visitors: 40, pageviews: 100, sessions: 50 }],
      tables: { pages: [{ value: "/", visitors: 210, pageviews: 500 }], referrers: [] },
      vitals: { samples: 0 },
      engagement: {
        pageleaves: 0,
        avg_scroll_pct: null,
        deep_scroll_rate: null,
        avg_time_on_page: null,
      },
    };
    const api = apiWith({
      "insights.web": () => ({
        kind: "web",
        interval: "day",
        timezone: "UTC",
        ...period,
        compare: { ...period, overview: { ...period.overview, visitors: 155 } },
        meta,
      }),
      "insights.web_live": () => ({
        visitors: 3,
        pageviews: 7,
        minutes: 5,
        pages: [{ value: "/pricing" }],
      }),
      "insights.release_adoption": () => ({
        kind: "release_adoption",
        versions: [],
        buckets: [],
        meta: {},
      }),
    });
    const { findByText, findByRole } = renderRoute(`${BASE}/web/explore`, { api });
    expect(await findByText("310")).toBeTruthy();
    expect(await findByText(/Previous: 155 \(▲ 100%\)/)).toBeTruthy();
    expect(await findByText("7 pageviews · top /pricing")).toBeTruthy();
    expect(within(await findByRole("table", { name: "Page" })).getByText("210")).toBeTruthy();
    expect(api.calls.find((c) => c.name === "insights.web")?.input).toMatchObject({
      env_id: "env_production",
      date_range: { from: "-7d" },
      compare: "previous_period",
      bots: "exclude",
    });
  });

  it("revenue shows MRR in the reporting currency", async () => {
    const point = {
      bucket: "x",
      ts: 1_795_132_800,
      mrr: 120_000_000,
      arr: 1_440_000_000,
      customers: 38,
      arpa: 3_157_000,
      customer_churn_rate: 0.026,
      new: 15_000_000,
      expansion: 0,
      reactivation: 0,
      contraction: 0,
      churned: -4_000_000,
    };
    const api = apiWith({
      "revenue_settings.get": () => ({ reporting_currency: "EUR" }),
      "revenue.query": () => ({
        metric: "dashboard",
        interval: "month",
        mrr: { series: [{ breakdown: null, data: [point] }] },
        revenue: { series: [] },
        trial_conversion: { series: [] },
        meta,
      }),
    });
    const { findAllByText, findByText } = renderRoute(`${BASE}/revenue/explore`, { api });
    expect((await findAllByText("€120.00")).length).toBeGreaterThan(0);
    expect(await findByText(/in EUR/)).toBeTruthy();
  });
});
