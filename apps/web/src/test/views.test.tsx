// The editable Overview (15 §5, owner item 3o) against a mocked API: the view's layout, the read-only fallback,
// edit mode (remove with undo, add a widget, save for me / for everyone), reset, hidden widgets, "Use as Overview".
import { act, configure, fireEvent, waitFor, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { pollDelay, staleRefetch, staleSince } from "@/components/dashboards/view-run";
import { kpisFromRun } from "@/components/dashboards/widgets";
import type { Tile } from "@/lib/dashboards";
import {
  bandRows,
  batches,
  groupsOf,
  keepHidden,
  newDefaultTiles,
  OVERVIEW_FALLBACK,
  type RunGroup,
  resized,
} from "@/lib/views";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";
import { runFor, VIEW_DEFAULTS, viewOf, viewOps } from "@/test/view-fixtures";

configure({ asyncUtilTimeout: 5000 });

const BASE = "/acme/app/production";
const PERMS = ["insights:read", "insights:write", "events:read", "issues:read"];
const member = (extra: string[] = []) =>
  me({
    orgs: [org("acme", [project("app", [env("production", "production")], [...PERMS, ...extra])])],
  });

const view = (over: Record<string, unknown> = {}) => ({
  view_key: "overview",
  name: "Overview",
  source: "default",
  id: null,
  tiles: OVERVIEW_FALLBACK,
  variables: { range: "7d" },
  version: 1,
  base_version: null,
  update_available: false,
  hidden_tiles: 0,
  project_customized: false,
  updated_at: null,
  ...over,
});

const ops = (over: Record<string, (input: Record<string, unknown>) => unknown> = {}) => ({
  "events.volume": () => ({
    rows: [{ event: "$pageview", count: 1200, users: 300, bucket: null }],
  }),
  "issues.list": () => ({
    issues: [{ id: "iss_1", short_id: "APP-1", title: "Boom", status: "unresolved" }],
  }),
  "dashboards.view": () => view(),
  "dashboards.widgets": () => ({
    widgets: [
      {
        key: "kpi",
        area: "overview",
        w: 3,
        h: 2,
        permissions: ["events:read", "ai:read"],
        config: {},
        available: true,
      },
      {
        key: "events.top",
        area: "events",
        w: 6,
        h: 4,
        permissions: ["events:read"],
        config: {},
        available: true,
      },
    ],
  }),
  ...over,
});

const ids = (tiles: unknown) => (tiles as Tile[]).map((t) => t.id);

describe("overview view (15 §5)", () => {
  it("draws the view's layout and leaves out widgets the member cannot read", async () => {
    const api = mockApi({ requests: signedIn(member()), ops: ops() });
    const { findByRole, queryByRole } = renderRoute(BASE, { api });
    expect(await findByRole("table", { name: "Top events" })).toBeTruthy();
    expect(await findByRole("heading", { name: "Top issues" })).toBeTruthy();
    // audit:read is org-level: the activity widget is not drawn
    expect(queryByRole("heading", { name: "Recent activity" })).toBeNull();
    expect(await findByRole("button", { name: "Customize" })).toBeTruthy();
    expect(api.calls).toContainEqual({
      kind: "op",
      name: "dashboards.view",
      input: { project_id: "prj_app", view_key: "overview", include_default: true },
    });
  });

  it("falls back to Ket's default, read-only, when the view cannot be read", async () => {
    const api = mockApi({
      requests: signedIn(member()),
      ops: ops({ "dashboards.view": undefined as never }),
    });
    const { findByRole, queryByRole } = renderRoute(BASE, { api });
    expect(await findByRole("table", { name: "Top events" })).toBeTruthy();
    expect(queryByRole("button", { name: "Customize" })).toBeNull();
  });

  it("edits: remove with undo, add a KPI, save for me", async () => {
    let saved: Record<string, unknown> | undefined;
    const api = mockApi({
      requests: signedIn(member()),
      ops: ops({
        "dashboards.view_save": (input) => {
          saved = input;
          return view({
            source: "personal",
            id: "dsh_p",
            tiles: input.tiles,
            updated_at: "2026-12-01T00:00:00Z",
          });
        },
      }),
    });
    const { findByRole, getByRole, queryByRole, user } = renderRoute(BASE, { api });
    await user.click(await findByRole("button", { name: "Customize" }));
    // not an admin: one save, for me
    expect(queryByRole("button", { name: "Save for everyone" })).toBeNull();

    await user.click(getByRole("button", { name: "Remove Top issues" }));
    expect(queryByRole("heading", { name: "Top issues" })).toBeNull();
    await user.click(await findByRole("button", { name: "Undo" }));
    expect(await findByRole("heading", { name: "Top issues" })).toBeTruthy();
    await user.click(getByRole("button", { name: "Remove Top issues" }));

    await user.click(getByRole("button", { name: /Add tile/ }));
    await user.click(await findByRole("menuitem", { name: "KPI" }));
    // the submenu animates in with pointer-events off in jsdom
    fireEvent.click(await findByRole("menuitem", { name: "Events" }));

    await user.click(getByRole("button", { name: "Save for me" }));
    await waitFor(() => expect(saved).toBeTruthy());
    expect(saved?.scope).toBe("personal");
    expect(saved).not.toHaveProperty("expected_updated_at");
    const tiles = saved?.tiles as Tile[];
    expect(ids(tiles).slice(0, 2)).toEqual(["kpis", "top_events"]);
    expect(tiles.at(-1)).toMatchObject({
      type: "widget",
      widget: "kpi",
      config: { metric: "events" },
    });
    expect(ids(tiles)).not.toContain("top_issues");
    expect(await findByRole("button", { name: "Customize" })).toBeTruthy();
    expect(await within(document.body).findByText("Personal")).toBeTruthy();
  });

  it("an admin saves for everyone, conditional on the shared layout read", async () => {
    let saved: Record<string, unknown> | undefined;
    const api = mockApi({
      requests: signedIn(member(["insights:admin"])),
      ops: ops({
        "dashboards.view": () =>
          view({ source: "project", id: "dsh_s", updated_at: "2026-11-30T00:00:00Z" }),
        "dashboards.view_save": (input) => {
          saved = input;
          return view({ source: "project", tiles: input.tiles });
        },
      }),
    });
    const { findByRole, user } = renderRoute(BASE, { api });
    await user.click(await findByRole("button", { name: "Customize" }));
    await user.click(await findByRole("button", { name: "Save for everyone" }));
    await waitFor(() =>
      expect(saved).toMatchObject({
        scope: "project",
        expected_updated_at: "2026-11-30T00:00:00Z",
      }),
    );
  });

  it("resets a personal layout, with undo", async () => {
    const calls: unknown[] = [];
    const api = mockApi({
      requests: signedIn(member()),
      ops: ops({
        "dashboards.view": () =>
          view({
            source: "personal",
            id: "dsh_p",
            tiles: OVERVIEW_FALLBACK.slice(0, 1),
            updated_at: "2026-11-30T00:00:00Z",
          }),
        "dashboards.view_reset": (input) => {
          calls.push(["reset", input]);
          return view();
        },
        "dashboards.view_save": (input) => {
          calls.push(["save", input]);
          return view({ source: "personal", tiles: input.tiles });
        },
      }),
    });
    const { findByRole, user } = renderRoute(BASE, { api });
    await user.click(await findByRole("button", { name: "More actions" }));
    await user.click(await findByRole("menuitem", { name: "Reset my layout" }));
    await waitFor(() =>
      expect(calls[0]).toEqual([
        "reset",
        { project_id: "prj_app", view_key: "overview", scope: "personal" },
      ]),
    );
    await user.click(await findByRole("button", { name: "Undo" }));
    // the server puts the removed row back whole (with the tiles this member cannot see)
    await waitFor(() =>
      expect(calls[1]).toEqual([
        "save",
        { project_id: "prj_app", view_key: "overview", scope: "personal", restore_id: "dsh_p" },
      ]),
    );
  });

  it("reviews a newer default into a personal copy when not an admin", async () => {
    let saved: Record<string, unknown> | undefined;
    const api = mockApi({
      requests: signedIn(member()),
      ops: ops({
        "dashboards.view": () =>
          view({
            source: "project",
            id: "dsh_s",
            tiles: OVERVIEW_FALLBACK.slice(0, 2),
            base_version: 1,
            version: 2,
            update_available: true,
            updated_at: "2026-11-30T00:00:00Z",
            default: { version: 2, tiles: OVERVIEW_FALLBACK.slice(1, 3), variables: {} },
          }),
        "dashboards.view_save": (input) => {
          saved = input;
          return view({ source: "personal", tiles: input.tiles });
        },
      }),
    });
    const { findByRole, user } = renderRoute(BASE, { api });
    await user.click(await findByRole("button", { name: "More actions" }));
    await user.click(await findByRole("menuitem", { name: "Review new default" }));
    const dialog = await findByRole("dialog", { name: "Review new default" });
    expect(within(dialog).getByText("Top issues")).toBeTruthy();
    expect(within(dialog).getByText("Key metrics and chart")).toBeTruthy();
    await user.click(within(dialog).getByRole("button", { name: "Add new tiles" }));
    await waitFor(() => expect(saved).toBeTruthy());
    expect(saved).toMatchObject({ scope: "personal", base_version: 2 });
    expect(saved).not.toHaveProperty("expected_updated_at");
    expect(ids(saved?.tiles)).toEqual(["kpis", "top_events", "top_issues"]);
  });
});

describe("dashboard: Use as Overview", () => {
  it("copies the dashboard into the shared Overview", async () => {
    let saved: unknown;
    const d = {
      id: "dsh_1",
      project_id: "prj_app",
      name: "Growth",
      description: null,
      tiles: [{ id: "n1", type: "text", text: "hi", w: 6, h: 2 }],
      variables: {},
      created_by: "mem_1",
      created_at: "2026-11-22T10:00:00Z",
      updated_at: "2026-11-22T10:00:00Z",
    };
    const api = mockApi({
      requests: signedIn(member(["insights:admin"])),
      ops: ops({
        "dashboards.get": () => d,
        "insights.list": () => ({ insights: [] }),
        "dashboards.view_save": (input) => {
          saved = input;
          return view({ source: "project" });
        },
      }),
    });
    const { findByRole, user } = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await user.click(await findByRole("button", { name: "More actions" }));
    await user.click(await findByRole("menuitem", { name: "Use as Overview" }));
    await waitFor(() =>
      expect(saved).toEqual({
        project_id: "prj_app",
        view_key: "overview",
        scope: "project",
        from_dashboard_id: "dsh_1",
      }),
    );
  });
});

describe("views lib", () => {
  it("resizes by the corner in grid units, clamped", () => {
    // 12 columns of 80 with 16 gaps; rows 104
    expect(resized({ w: 6, h: 3 }, 0, 0, 80, 104, 16)).toEqual({ w: 6, h: 3 });
    expect(resized({ w: 6, h: 3 }, 96, 120, 80, 104, 16)).toEqual({ w: 7, h: 4 });
    expect(resized({ w: 2, h: 1 }, -1000, -1000, 80, 104, 16)).toEqual({ w: 1, h: 1 });
    expect(resized({ w: 11, h: 7 }, 5000, 5000, 80, 104, 16)).toEqual({ w: 12, h: 8 });
  });

  it("puts the tiles an edit did not show back at their place", () => {
    const [a, b, c, d] = OVERVIEW_FALLBACK;
    // b was not shown; the edit swapped c and a
    expect(ids(keepHidden([c, a, d], [a, b, c, d], [a, c, d]))).toEqual([
      "top_issues",
      "top_events",
      "kpis",
      "activity",
    ]);
  });

  it("lists the default's tiles a layout lacks", () => {
    expect(ids(newDefaultTiles(OVERVIEW_FALLBACK.slice(0, 2), OVERVIEW_FALLBACK))).toEqual([
      "top_issues",
      "activity",
    ]);
  });
});

// ---- #285: every view and band, from `dashboards.run` ----

const AREA = [
  "insights:read",
  "insights:write",
  "ai:read",
  "releases:read",
  "issues:read",
  "feedback:read",
  "experiments:read",
  "flags:read",
];
const areaMember = (perms = AREA) =>
  me({ orgs: [org("acme", [project("app", [env("production", "production")], perms)])] });
const areaOps = (over: Record<string, (input: Record<string, unknown>) => unknown> = {}) => ({
  ...viewOps(),
  "insights.web_live": () => ({ visitors: 37, pageviews: 112 }),
  ...over,
});
const narrow = () =>
  vi.stubGlobal("matchMedia", (q: string) => ({
    matches: false,
    media: q,
    addEventListener: () => {},
    removeEventListener: () => {},
    addListener: () => {},
    removeListener: () => {},
  }));
afterEach(() => {
  vi.unstubAllGlobals();
});

describe("views from one run (15 §5.2, #285)", () => {
  it("web: every default tile from the run, editable", async () => {
    const api = mockApi({ requests: signedIn(areaMember()), ops: areaOps() });
    const { findByRole, findAllByText } = renderRoute(`${BASE}/web`, { api });
    for (const h of ["Top pages", "Sources", "Devices", "Locations", "Web vitals", "Goals", "Live"])
      expect(await findByRole("heading", { name: h })).toBeTruthy();
    expect((await findAllByText("Bounce rate")).length).toBeGreaterThan(0);
    expect(await findByRole("button", { name: "Customize" })).toBeTruthy();
    // the widget tiles go in one batch
    const runs = api.calls.filter((c) => c.name === "dashboards.run");
    expect(runs.length).toBe(1);
    expect((runs[0].input as { tile_ids: string[] }).tile_ids.sort()).toEqual(
      VIEW_DEFAULTS.web.tiles.map((x) => x.id).sort(),
    );
  });

  it("imported numbers: Cap against the previous period, countries by name, monitors worst first", async () => {
    const tiles = (
      [
        ["cap", "cap.overview", 12],
        ["countries", "cap.countries", 6],
        ["uptime", "uptime.monitors", 6],
      ] as const
    ).map(([id, widget, w]) => ({ id, type: "widget", widget, w, h: 4 }) as Tile);
    const api = mockApi({
      requests: signedIn(areaMember()),
      ops: areaOps(viewOps({ web: { source: "project", tiles } })),
    });
    const { findByRole, findByText } = renderRoute(`${BASE}/web`, { api });
    expect(await findByRole("heading", { name: "Cap challenges" })).toBeTruthy();
    expect(await findByText("94.2%")).toBeTruthy();
    // 5,171 after 4,630; more failures than before are bad news
    expect(await findByText("+11.7%")).toBeTruthy();
    expect((await findByText("+48.7%")).closest("[class*=destructive]")).toBeTruthy();
    expect(await findByText("United States")).toBeTruthy();
    const names = within((await findByText("Checkout API")).closest("ul") as HTMLElement)
      .getAllByRole("listitem")
      .map((li) => li.querySelector("[title]")?.getAttribute("title"));
    expect(names).toEqual(["Checkout API", "Website", "Webhook relay (eu-west)"]);
  });

  it("ai: leaves out the tiles it cannot draw and the ones the member cannot read", async () => {
    const api = mockApi({ requests: signedIn(areaMember()), ops: areaOps() });
    const { findByRole, findAllByText, queryByText, queryByRole } = renderRoute(`${BASE}/ai`, {
      api,
    });
    expect(await findByRole("heading", { name: "Spend by model" })).toBeTruthy();
    expect(await findByRole("heading", { name: "Provider health" })).toBeTruthy();
    expect(await findByRole("heading", { name: "Top models" })).toBeTruthy();
    expect((await findAllByText("Cache hit rate")).length).toBeGreaterThan(0);
    // ai.latency has no data source yet
    expect(queryByRole("heading", { name: /latency/i })).toBeNull();
    expect(queryByText(/p95/i)).toBeNull();
  });

  it("ai: a member without ai:read sees none of its tiles", async () => {
    const api = mockApi({
      requests: signedIn(areaMember(AREA.filter((p) => p !== "ai:read"))),
      ops: areaOps(),
    });
    const { findByRole, queryByRole } = renderRoute(`${BASE}/ai`, { api });
    expect(await findByRole("heading", { level: 1, name: "AI" })).toBeTruthy();
    expect(queryByRole("heading", { name: "Spend by model" })).toBeNull();
    expect(queryByRole("heading", { name: "Provider health" })).toBeNull();
  });

  it("ai spend: the windows and a spend table per breakdown", async () => {
    const api = mockApi({ requests: signedIn(areaMember()), ops: areaOps() });
    const { findByRole, findByText } = renderRoute(`${BASE}/ai/spend`, { api });
    for (const by of ["alias", "model", "provider", "key", "user", "app"])
      expect(await findByRole("heading", { name: `Spend by ${by}` })).toBeTruthy();
    expect(await findByText("This month")).toBeTruthy();
    expect(await findByRole("link", { name: "Explore" })).toBeTruthy();
  });

  it("revenue: KPIs and MRR movements", async () => {
    const api = mockApi({ requests: signedIn(areaMember()), ops: areaOps() });
    const { findByRole, findAllByText } = renderRoute(`${BASE}/revenue`, { api });
    expect(await findByRole("heading", { name: "MRR movements" })).toBeTruthy();
    expect((await findAllByText("ARR")).length).toBeGreaterThan(0);
    expect((await findAllByText("Customer churn")).length).toBeGreaterThan(0);
  });

  it("no Customize below md", async () => {
    narrow();
    const api = mockApi({ requests: signedIn(areaMember()), ops: areaOps() });
    const { findByRole, queryByRole } = renderRoute(`${BASE}/web`, { api });
    expect(await findByRole("heading", { name: "Top pages" })).toBeTruthy();
    expect(queryByRole("button", { name: "Customize" })).toBeNull();
  });

  it("a stale tile shows its age and the run is asked again until fresh", async () => {
    const at = new Date(Date.now() - 3 * 3600_000).toISOString();
    let n = 0;
    const base = areaOps();
    const api = mockApi({
      requests: signedIn(areaMember()),
      ops: {
        ...base,
        "dashboards.run": (input) => {
          n += 1;
          const out = base["dashboards.run"](input) as { groups: Record<string, RunGroup> };
          if (n === 1)
            for (const g of Object.values(out.groups))
              Object.assign(g, { stale: true, computed_at: at });
          return out;
        },
      },
    });
    const { findAllByText, queryAllByText } = renderRoute(`${BASE}/web`, { api });
    expect((await findAllByText("Updated 3 hours ago")).length).toBeGreaterThan(0);
    await waitFor(() => expect(queryAllByText("Updated 3 hours ago")).toEqual([]), {
      timeout: 6000,
    });
    expect(n).toBe(2);
  }, 10_000);

  it("narrowing below md mid-edit keeps the draft and the save bar, the grid stops editing", async () => {
    let wide = true;
    const listeners = new Set<() => void>();
    vi.stubGlobal("matchMedia", (q: string) => ({
      get matches() {
        return wide;
      },
      media: q,
      addEventListener: (_: string, f: () => void) => listeners.add(f),
      removeEventListener: (_: string, f: () => void) => listeners.delete(f),
      addListener: () => {},
      removeListener: () => {},
    }));
    const api = mockApi({ requests: signedIn(member()), ops: ops({}) });
    const { findByRole, getByRole, queryByRole, user } = renderRoute(BASE, { api });
    await user.click(await findByRole("button", { name: "Customize" }));
    expect(getByRole("button", { name: "Remove Top issues" })).toBeTruthy();
    act(() => {
      wide = false;
      for (const f of listeners) f();
    });
    expect(queryByRole("button", { name: "Remove Top issues" })).toBeNull();
    expect(queryByRole("button", { name: /Add tile/ })).toBeNull();
    expect(getByRole("button", { name: "Save for me" })).toBeTruthy();
  });
});

describe("bands (15 §5.2, #285)", () => {
  const flagsPage = {
    "flags.list": () => ({ flags: [], next: null }),
  };

  it("a band draws above the list; customize and save it for me", async () => {
    let saved: Record<string, unknown> | undefined;
    const api = mockApi({
      requests: signedIn(areaMember()),
      ops: areaOps({
        ...flagsPage,
        "dashboards.widgets": () => ({ widgets: [] }),
        "dashboards.view_save": (input) => {
          saved = input;
          return viewOf("flags", { source: "personal", id: "dsh_p", tiles: input.tiles });
        },
      }),
    });
    const { findByRole, getByRole, user } = renderRoute(`${BASE}/flags`, { api });
    const band = await findByRole("region", { name: "Flag activity" });
    expect(
      await within(band).findByRole("heading", { name: "Recently changed flags" }),
    ).toBeTruthy();
    expect(await within(band).findByRole("heading", { name: "Stale flags" })).toBeTruthy();
    await user.click(within(band).getByRole("button", { name: "Customize Flag activity" }));
    await user.click(within(band).getByRole("button", { name: "Remove Stale flags" }));
    await user.click(getByRole("button", { name: "Save for me" }));
    await waitFor(() => expect(saved).toBeTruthy());
    expect(saved).toMatchObject({ view_key: "flags", scope: "personal" });
    expect(ids(saved?.tiles)).toEqual(["recent"]);
    expect(await within(band).findByText("Personal")).toBeTruthy();
  });

  it("leaves out tiles it cannot draw (experiments) and has no band without insights:read", async () => {
    const api = mockApi({
      requests: signedIn(areaMember()),
      ops: areaOps({ "experiments.list": () => ({ experiments: [], next: null }) }),
    });
    const { findByRole } = renderRoute(`${BASE}/experiments`, { api });
    const band = await findByRole("region", { name: "Experiments at a glance" });
    expect(await within(band).findByRole("heading", { name: "Running experiments" })).toBeTruthy();
    // significance and guardrails need the analysis, not experiments.list
    expect(within(band).queryByText(/significant|guardrail/i)).toBeNull();

    const blind = mockApi({
      requests: signedIn(areaMember(AREA.filter((p) => !p.startsWith("insights:")))),
      ops: areaOps({ ...flagsPage }),
    });
    const r = renderRoute(`${BASE}/flags`, { api: blind });
    expect(await r.findByRole("heading", { level: 1, name: "Flags" })).toBeTruthy();
    expect(r.queryByRole("region", { name: "Flag activity" })).toBeNull();
  });

  it("below md a band shows two tiles and Show all, without Customize", async () => {
    narrow();
    const api = mockApi({
      requests: signedIn(areaMember()),
      ops: areaOps({ "feedback.list": () => ({ feedback: [], next: null }) }),
    });
    const { findByRole, user } = renderRoute(`${BASE}/feedback`, { api });
    const band = await findByRole("region", { name: "Feedback at a glance" });
    expect(within(band).queryByRole("button", { name: /Customize/ })).toBeNull();
    expect(within(band).queryByRole("heading", { name: "Sentiment" })).toBeNull();
    await user.click(within(band).getByRole("button", { name: "Show all (3)" }));
    expect(await within(band).findByRole("heading", { name: "Sentiment" })).toBeTruthy();
  });
});

describe("dashboards: shared pins and private (15 §5.7, #285)", () => {
  const d = {
    id: "dsh_1",
    project_id: "prj_app",
    name: "Growth",
    description: null,
    tiles: [{ id: "n1", type: "text", text: "hi", w: 6, h: 2 }],
    variables: {},
    created_by: "mem_1",
    created_at: "2026-11-22T10:00:00Z",
    updated_at: "2026-11-22T10:00:00Z",
  };

  it("an admin pins a dashboard for everyone", async () => {
    let update: Record<string, unknown> | undefined;
    const api = mockApi({
      requests: signedIn(member(["insights:admin"])),
      ops: ops({
        "dashboards.get": () => d,
        "insights.list": () => ({ insights: [] }),
        "dashboards.update": (input) => {
          update = input;
          return { ...d, sidebar: { pinned: true } };
        },
      }),
    });
    const { findByRole, findByText, user } = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await user.click(await findByRole("button", { name: "More actions" }));
    await user.click(await findByRole("menuitem", { name: "Pin for everyone" }));
    await waitFor(() =>
      expect(update).toEqual({ project_id: "prj_app", id: "dsh_1", sidebar: { pinned: true } }),
    );
    expect(await findByText("Pinned for everyone")).toBeTruthy();
  });

  it("no Make private on another member's shared dashboard without insights:admin", async () => {
    const api = mockApi({
      requests: signedIn(member()),
      ops: ops({
        "dashboards.get": () => ({ ...d, created_by: "mem_2" }),
        "insights.list": () => ({ insights: [] }),
      }),
    });
    const { findByRole, queryByRole, user } = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await user.click(await findByRole("button", { name: "More actions" }));
    expect(await findByRole("menuitem", { name: "Rename" })).toBeTruthy();
    expect(queryByRole("menuitem", { name: "Make private" })).toBeNull();
  });

  it("a member makes a dashboard private", async () => {
    let update: Record<string, unknown> | undefined;
    const api = mockApi({
      requests: signedIn(member()),
      ops: ops({
        "dashboards.get": () => d,
        "insights.list": () => ({ insights: [] }),
        "dashboards.update": (input) => {
          update = input;
          return { ...d, private: true };
        },
      }),
    });
    const { findByRole, queryByRole, user } = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    await user.click(await findByRole("button", { name: "More actions" }));
    expect(queryByRole("menuitem", { name: "Pin for everyone" })).toBeNull();
    await user.click(await findByRole("menuitem", { name: "Make private" }));
    await waitFor(() =>
      expect(update).toEqual({ project_id: "prj_app", id: "dsh_1", private: true }),
    );
  });

  it("the sidebar lists the dashboards pinned for everyone", async () => {
    const api = mockApi({
      requests: signedIn(member()),
      ops: ops({
        "dashboards.list": (input) => ({ dashboards: input.pinned ? [d] : [] }),
      }),
    });
    const { findByRole } = renderRoute(BASE, { api });
    expect(await findByRole("link", { name: "Growth" })).toBeTruthy();
    expect(api.calls).toContainEqual({
      kind: "op",
      name: "dashboards.list",
      input: { project_id: "prj_app", pinned: true },
    });
  });
});

describe("views run lib", () => {
  const g = (op: string, input: Record<string, unknown>): RunGroup => ({
    op,
    input,
    status: "done",
  });

  it("orders a tile's groups oldest window first and filters them", () => {
    const gs = [
      g("events.volume", { from: "2026-12-02" }),
      g("events.volume", { from: "2026-11-25" }),
      g("events.volume", { interval: "total" }),
      g("ai_spend.query", { from: "2026-12-02" }),
    ];
    expect(
      groupsOf(gs, "events.volume", (i) => i.interval !== "total").map((x) => x.input?.from),
    ).toEqual(["2026-11-25", "2026-12-02"]);
    expect(groupsOf(gs, "nope")).toEqual([]);
  });

  it("backs off handle polls and stale refetches, and finds a tile's oldest stale group", () => {
    expect([0, 1, 2, 3, 9].map(pollDelay)).toEqual([1000, 2000, 4000, 5000, 5000]);
    const run = (stale: boolean) =>
      ({ groups: { g1: { op: "x", status: "done", stale } } }) as never;
    expect(staleRefetch(run(false), 1)).toBe(false);
    expect(staleRefetch(undefined, 1)).toBe(false);
    expect([1, 2, 3, 4, 5].map((n) => staleRefetch(run(true), n))).toEqual([
      3000,
      6000,
      12000,
      24000,
      false,
    ]);
    expect(staleSince(undefined)).toBeUndefined();
    expect(
      staleSince([
        { op: "a", status: "done", stale: false, computed_at: "2026-01-01T00:00:00Z" },
        { op: "b", status: "done", stale: true, computed_at: "2026-12-02T10:00:00Z" },
        { op: "c", status: "done", stale: true, computed_at: "2026-12-02T08:00:00Z" },
      ]),
    ).toBe("2026-12-02T08:00:00Z");
  });

  it("splits tile ids into batches of 50", () => {
    const xs = Array.from({ length: 120 }, (_, i) => `t${i}`);
    expect(batches(xs).map((b) => b.length)).toEqual([50, 50, 20]);
    expect(batches([])).toEqual([]);
  });

  it("counts a band's rows in the 12-column flow", () => {
    expect(bandRows([])).toBe(0);
    expect(bandRows([{ w: 3 }, { w: 3 }, { w: 3 }, { w: 3 }])).toBe(1);
    expect(bandRows([{ w: 6 }, { w: 6 }, { w: 12 }])).toBe(2);
    expect(bandRows([{ w: 12 }, { w: 12 }, { w: 1 }])).toBe(3);
  });

  it("reads every KPI family from a run's groups", () => {
    const metrics = [
      "events",
      "ai_spend",
      "ai_cache_hit",
      "visitors",
      "crash_free_users",
      "open_issues",
      "new_issues",
      "feedback_count",
      "experiments_running",
      "mrr",
    ] as const;
    const tiles: Tile[] = [
      {
        id: "k",
        type: "widget",
        widget: "kpi_strip",
        config: { metrics: [...metrics] },
        w: 12,
        h: 5,
      },
    ];
    const out = runFor(tiles);
    const run = {
      groups: out.tiles[0].groups.map((id) => out.groups[id]),
      pending: false,
      error: null,
      refetch: () => {},
    };
    const k = Object.fromEntries(kpisFromRun([...metrics], run).map((x) => [x.id, x]));
    expect(Object.keys(k)).toEqual([...metrics]);
    for (const m of metrics) expect(k[m].value).toBeTypeOf("number");
    // this period is the later window
    expect(k.events.value).toBeGreaterThan(k.events.previous as number);
    expect(k.ai_cache_hit.value).toBeCloseTo(2380 / 5300);
    expect(k.open_issues.value).toBe(31);
    expect(k.new_issues.value).toBe(7);
    expect(k.feedback_count.value).toBe(5);
    expect(k.experiments_running.value).toBe(2);
    expect(k.visitors.value).toBe(4210);
  });
});
