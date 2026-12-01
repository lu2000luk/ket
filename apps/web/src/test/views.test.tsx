// The editable Overview (15 §5, owner item 3o) against a mocked API: the view's layout, the read-only fallback,
// edit mode (remove with undo, add a widget, save for me / for everyone), reset, hidden widgets, "Use as Overview".
import { configure, fireEvent, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { Tile } from "@/lib/dashboards";
import { keepHidden, newDefaultTiles, OVERVIEW_FALLBACK, resized } from "@/lib/views";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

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
    await user.click(await findByRole("menuitem", { name: "Widget" }));
    // the submenu animates in with pointer-events off in jsdom
    fireEvent.click(await findByRole("menuitem", { name: "KPI: Events" }));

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
    await user.click(await findByRole("button", { name: "More dashboard actions" }));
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
