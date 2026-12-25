// Umami, Matomo and Plausible imports in the dashboard (12 §9, roadmap #244, #245): the source pickers, the notices of
// aggregate-only sources and the backfill dialog, against a mocked API client.
import { configure, fireEvent, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { type AnalyticsSource, aggregateSource, sourceOptions } from "@/components/insights/vocab";
import { ApiError, type OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const source = (over: Partial<AnalyticsSource>): AnalyticsSource => ({
  source: "sdk",
  name: "Ket SDK",
  kind: null,
  aggregate_only: false,
  status: null,
  primary: false,
  ...over,
});
const SDK = source({});
const ALL = source({ source: "all", name: "All sources" });
const PLAUSIBLE = source({
  source: "import:plausible",
  name: "Plausible",
  kind: "plausible",
  aggregate_only: true,
});
const site = (id: string, name: string) =>
  source({ source: id, name, kind: "plausible", aggregate_only: true, status: "ok" });

const PERMS = [
  "users:read",
  "insights:read",
  "cohorts:read",
  "integrations:read",
  "integrations:write",
];
const member = me({
  orgs: [org("acme", [project("app", [env("production", "production")], PERMS)], "owner")],
});
const apiWith = (ops: Partial<Record<OpName, (i: Record<string, unknown>) => unknown>>) =>
  mockApi({ requests: signedIn(member), ops });

const BASE = "/acme/app/production";

describe("source options", () => {
  it("are empty without an import, so pickers hide", () => {
    expect(sourceOptions([SDK, ALL])).toEqual([]);
    expect(sourceOptions([])).toEqual([]);
  });

  it("name aggregate sources, and single imports only when a kind has several", () => {
    const one = [SDK, ALL, PLAUSIBLE, site("int_1", "shop")];
    expect(sourceOptions(one)).toEqual([
      { value: "sdk", label: "Ket SDK" },
      { value: "all", label: "All sources" },
      { value: "import:plausible", label: "Plausible (aggregates)" },
    ]);
    expect(sourceOptions([...one, site("int_2", "docs")]).map((o) => o.value)).toEqual([
      "sdk",
      "all",
      "import:plausible",
      "int_1",
      "int_2",
    ]);
    // a saved single import stays choosable, named, also when it is gone
    expect(sourceOptions(one, "int_1").at(-1)).toEqual({ value: "int_1", label: "shop" });
    expect(sourceOptions([], "import:umami")).toEqual([
      { value: "import:umami", label: "import:umami" },
    ]);
  });

  it("find the aggregate-only source a query counts", () => {
    const sources = [SDK, { ...PLAUSIBLE, primary: true }];
    expect(aggregateSource(sources)?.name).toBe("Plausible");
    expect(aggregateSource(sources, "sdk")).toBeUndefined();
    expect(aggregateSource([{ ...SDK, primary: true }, PLAUSIBLE])).toBeUndefined();
  });
});

describe("aggregate-only notices", () => {
  it("users: an empty list under a totals-only primary source says why", async () => {
    const api = apiWith({
      "users.list": () => ({ users: [], next: null }),
      "cohorts.list": () => ({ cohorts: [], next: null }),
      "insights.sources": () => ({ sources: [SDK, { ...PLAUSIBLE, primary: true }] }),
    });
    const r = renderRoute(`${BASE}/users`, { api });
    expect(await r.findByText("Users are not available for aggregate-only sources")).toBeTruthy();
    expect(r.getByText("Plausible imports totals only, so it brings no users.")).toBeTruthy();
  });

  it("web: totals and the tables the source has, no live visitors, vitals notice", async () => {
    const period = {
      overview: {
        visitors: 310,
        pageviews: 1200,
        sessions: 420,
        bounce_rate: 0.41,
        avg_session_duration: 95,
      },
      series: [],
      tables: { pages: [{ value: "/", visitors: 210, pageviews: 500 }] },
    };
    const api = apiWith({
      "insights.web": () => ({
        interval: "day",
        timezone: "UTC",
        ...period,
        compare: null,
        meta: { aggregate_only: true },
      }),
      "insights.release_adoption": () => ({ versions: [], buckets: [] }),
      "insights.sources": () => ({ sources: [SDK, { ...PLAUSIBLE, primary: true }] }),
    });
    const r = renderRoute(`${BASE}/web/explore`, { api });
    expect(await r.findByText("310")).toBeTruthy();
    expect(r.getAllByRole("tab")).toHaveLength(1);
    expect(
      r.getByText(
        "Live visitors, web vitals and engagement are not available for aggregate-only sources",
      ),
    ).toBeTruthy();
    expect(
      await r.findByText("Release adoption is not available for aggregate-only sources"),
    ).toBeTruthy();
    // what the source would refuse is disabled and says why
    expect((r.getByRole("textbox", { name: "Path prefix" }) as HTMLInputElement).disabled).toBe(
      true,
    );
    expect(
      r.getAllByText("Plausible imports totals only, so they cannot be filtered."),
    ).toHaveLength(3);
    expect(r.queryByText(/in the last 5 minutes/i)).toBeNull();
    expect(r.getByRole("combobox", { name: "Source" })).toBeTruthy();
  });

  it("an insight the source refuses shows the notice, not an error", async () => {
    const api = apiWith({
      "insights.query": () => {
        throw new ApiError(422, "invalid_input", "no", {
          reason: "aggregate_only",
          what: "the insight kind lifecycle",
        });
      },
      "insights.sources": () => ({ sources: [SDK, { ...PLAUSIBLE, primary: true }] }),
    });
    const r = renderRoute(`${BASE}/insights/new?kind=lifecycle`, { api });
    expect(
      await r.findByText("Lifecycle insights are not available for aggregate-only sources"),
    ).toBeTruthy();
    expect(r.queryByRole("button", { name: "Retry" })).toBeNull();
  });
});

describe("a new import", () => {
  it("goes to the environment of the page", async () => {
    const api = apiWith({
      "integrations.list": () => ({ integrations: [], next: null }),
      "integrations.kinds": () => ({
        kinds: [
          {
            kind: "umami",
            title: "Umami",
            category: "analytics",
            capabilities: ["event_source"],
            config_schema: {
              type: "object",
              required: ["website_id"],
              properties: {
                website_id: { type: "string", title: "Website id" },
                env_id: { type: "string", title: "Environment" },
              },
            },
          },
        ],
      }),
      "integrations.create": () => ({ id: "int_1", kind: "umami", name: "umami" }),
    });
    const r = renderRoute(`${BASE}/settings/integrations`, { api });
    await r.findByText("No integrations");
    await r.user.click(r.getAllByRole("button", { name: "Add integration" })[0]);
    const sheet = within(await r.findByRole("dialog"));
    await r.user.click(await sheet.findByRole("button", { name: "Umami" }));
    const lands = await sheet.findByRole("textbox", { name: "Environment" });
    expect((lands as HTMLInputElement).value).toBe("Production");
    await r.user.type(sheet.getByRole("textbox", { name: /Website id/ }), "site-1");
    await r.user.click(sheet.getByRole("button", { name: "Create" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "integrations.create")?.input).toEqual({
        org_id: "org_acme",
        project_id: "prj_app",
        env_id: "env_production",
        kind: "umami",
        name: "umami",
        config: { website_id: "site-1" },
      }),
    );
  });
});

describe("backfill of an import", () => {
  it("fills the dates from a period and starts it", async () => {
    const api = apiWith({
      "integrations.kinds": () => ({
        kinds: [
          {
            kind: "umami",
            title: "Umami",
            category: "analytics",
            capabilities: ["event_source"],
            config_schema: { type: "object", properties: {} },
            testable: true,
            syncs: true,
          },
        ],
      }),
      "integrations.get": () => ({
        id: "int_1",
        org_id: "org_acme",
        project_id: "prj_app",
        scope: "project",
        kind: "umami",
        name: "umami",
        provides: ["event_source"],
        config: {},
        enabled: true,
        status: "ok",
      }),
      "integration_runs.list": () => ({ runs: [], next: null }),
      "integrations.backfill": () => ({ id: "isr_1", kind: "backfill", status: "running" }),
    });
    const r = renderRoute(`${BASE}/settings/integrations/int_1`, { api });
    await r.user.click(await r.findByRole("button", { name: "Backfill" }));
    await r.findByRole("dialog", { name: "Import history" });
    await r.user.click(r.getByRole("button", { name: "30 days" }));
    const day = (n: number) => new Date(Date.now() - n * 86_400_000).toISOString().slice(0, 10);
    expect((r.getByLabelText("From") as HTMLInputElement).value).toBe(day(30));
    // an earlier end counts that whole day: the end is exclusive; today is left to the server
    fireEvent.change(r.getByLabelText("To"), { target: { value: day(10) } });
    await r.user.click(r.getByRole("button", { name: "Start backfill" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "integrations.backfill")?.input).toEqual({
        org_id: "org_acme",
        project_id: "prj_app",
        env_id: "env_production",
        id: "int_1",
        from: `${day(30)}T00:00:00Z`,
        to: `${day(9)}T00:00:00Z`,
      }),
    );
    await waitFor(() => expect(r.queryByRole("dialog")).toBeNull());
  });
});
