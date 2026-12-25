// Chart annotations (22 §22) against a mocked API client: markers, ranges and clusters on a chart, the cards, writing
// from the lane, the plot and the keyboard, the toggle, the list and the settings.
import { act, fireEvent, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Annotation } from "@/lib/annotations";
import type { OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const T0 = Date.parse("2026-11-20T00:00:00Z") / 1000;
const DAY = 86_400;
const DAYS = 10;

// uPlot needs a real canvas: this one draws at a fixed box (50 px axis, 900 px plot) and reports it like uPlot does
vi.mock("uplot", () => {
  class FakePlot {
    cursor = { idx: null as number | null };
    over = document.createElement("div");
    root: HTMLElement;
    height: number;
    bbox: { left: number; top: number; width: number; height: number };
    scales = { x: { min: T0, max: T0 + DAYS * DAY } };
    constructor(
      opts: { height: number; hooks: { draw?: ((u: unknown) => void)[] } },
      _data: unknown,
      el: HTMLElement,
    ) {
      this.height = opts.height;
      this.bbox = { left: 50, top: 10, width: 900, height: opts.height - 38 };
      this.over.className = "u-over";
      this.over.getBoundingClientRect = () => ({ left: 50, top: 10 }) as DOMRect;
      this.root = document.createElement("div");
      this.root.append(this.over);
      el.append(this.root);
      queueMicrotask(() => act(() => opts.hooks.draw?.forEach((f) => void f(this))));
    }
    destroy() {
      this.root.remove();
    }
    valToPos(v: number) {
      return v;
    }
    posToVal(px: number) {
      return T0 + (px / 900) * DAYS * DAY;
    }
    posToIdx(px: number) {
      return Math.round((px / 900) * DAYS);
    }
    setCursor() {}
    static paths = { bars: () => () => null, spline: () => () => null };
    static tzDate = (d: Date) => d;
  }
  return { default: FakePlot };
});
vi.mock("uplot/dist/uPlot.min.css", () => ({}));

beforeEach(() => {
  vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockReturnValue({} as never);
});
afterEach(() => vi.restoreAllMocks());

const at = (days: number) => new Date((T0 + days * DAY) * 1000).toISOString();
const ann = (id: string, over: Partial<Annotation> = {}): Annotation => ({
  id: `ann_${id}`,
  project_id: "prj_app",
  env_id: null,
  scope: "project",
  scope_id: null,
  starts_at: at(2),
  ends_at: null,
  open: false,
  text: `Note ${id}`,
  kind: "manual",
  source: "member",
  source_ref: null,
  tags: [],
  color: "chart-1",
  url: null,
  created_by: null,
  hidden: false,
  visible: true,
  grafana: [],
  created_at: at(2),
  updated_at: at(2),
  ...over,
});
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
      data: Array.from({ length: DAYS + 1 }, (_, i) => ({
        bucket: at(i),
        ts: T0 + i * DAY,
        value: i,
      })),
    },
  ],
  formula: null,
  compare: null,
  meta: { query_ms: 1, rows_read: 1, cached: true, computed_at: at(1) },
};

const BASE = "/acme/app/production";
type Handler = (input: Record<string, unknown>) => unknown;
function setup(
  list: Annotation[],
  {
    perms = ["insights:write"],
    ops = {},
  }: { perms?: string[]; ops?: Partial<Record<OpName, Handler>> } = {},
) {
  const m = me({
    orgs: [
      org("acme", [
        project(
          "app",
          [env("production", "production"), env("staging", "staging")],
          ["insights:read", ...perms],
        ),
      ]),
    ],
  });
  return mockApi({
    requests: signedIn(m),
    ops: {
      "insights.get": () => ({
        id: "ins_1",
        project_id: "prj_app",
        name: "Views",
        query: { kind: "trends", date_range: { from: "-30d" }, series: [{ event: "$pageview" }] },
        updated_at: at(1),
      }),
      "insights.query": () => trends,
      "annotations.list": () => ({ annotations: list, next: null }),
      "annotations.create": (i) => ann("new", i as Partial<Annotation>),
      "annotations.hide": (i) => ({ ...list.find((a) => a.id === i.id), hidden: true }),
      "annotations.delete": (i) => list.find((a) => a.id === i.id),
      ...ops,
    },
  });
}
const inputs = (api: ReturnType<typeof setup>, name: string) =>
  api.calls.filter((c) => c.name === name).map((c) => c.input);
const lane = () => screen.findByRole("toolbar", { name: /^Annotations of/ });
const marker = async (name: string | RegExp) => within(await lane()).findByRole("button", { name });

describe("annotations on a chart", () => {
  it("draws moments, ranges and clusters where they are, and leaves other places' out", async () => {
    const api = setup([
      ann("a", { starts_at: at(2) }),
      ann("b", { starts_at: at(2.1), kind: "deploy", source: "auto", color: "chart-2" }),
      ann("c", { starts_at: at(5), ends_at: at(6), kind: "incident", source: "auto" }),
      ann("mine", { starts_at: at(8), scope: "insight", scope_id: "ins_1" }),
      ann("other", { starts_at: at(9), scope: "insight", scope_id: "ins_2" }),
      ann("board", { starts_at: at(9), scope: "dashboard", scope_id: "dsh_1" }),
    ]);
    renderRoute(`${BASE}/insights/ins_1`, { api });
    const both = await marker("2 annotations");
    expect(both.style.left).toBe("184.5px");
    expect((await marker("Incident: Note c")).style.left).toBe("450px");
    expect(await marker("Note: Note mine")).toBeTruthy();
    expect(within(await lane()).getAllByRole("button")).toHaveLength(3);
    // one hairline per annotation, the incident's as wide as it lasted
    const slot = document.querySelector('[data-slot="annotation-lane"]') as HTMLElement;
    const lines = [...slot.querySelectorAll<HTMLElement>("[aria-hidden] .border-s")];
    expect(lines.map((l) => l.style.width)).toEqual(["0px", "0px", "90px", "0px"]);
    expect(inputs(api, "annotations.list")[0]).toMatchObject({
      project_id: "prj_app",
      env_id: "env_production",
    });
  });

  it("a click pins the card: text, kind, where it leads; it can be hidden, not deleted", async () => {
    const api = setup([
      ann("d", {
        kind: "flag",
        source: "auto",
        text: "Flag **checkout**: 50 % <img src=x>",
        tags: ["flag:checkout"],
        grafana: [
          { integration_id: "int_1", url: "https://grafana.example.com/d/abc", deleted: false },
          { integration_id: "int_2", url: "javascript:alert(1)", deleted: false },
        ],
      }),
    ]);
    const { user } = renderRoute(`${BASE}/insights/ins_1`, { api });
    await user.click(await marker("Flag: Flag checkout: 50 % <img src=x>"));
    const card = await screen.findByRole("dialog");
    expect(within(card).getByText("checkout").tagName).toBe("STRONG");
    expect(card.querySelector("img")).toBeNull();
    expect(within(card).getByRole("link", { name: "Open flag" }).getAttribute("href")).toBe(
      `${BASE}/flags/checkout`,
    );
    expect(within(card).getAllByRole("link", { name: "Open in Grafana" })).toHaveLength(1);
    expect(within(card).queryByRole("button", { name: "Delete" })).toBeNull();
    expect(within(card).queryByRole("button", { name: "Edit annotation" })).toBeNull();
    await user.click(within(card).getByRole("button", { name: "Hide from charts" }));
    expect(inputs(api, "annotations.hide")).toEqual([{ project_id: "prj_app", id: "ann_d" }]);
    expect(await screen.findByText("Annotation hidden")).toBeTruthy();
  });

  it("a click on the lane writes a moment on this insight; Enter saves", async () => {
    const api = setup([]);
    const { user } = renderRoute(`${BASE}/insights/ins_1`, { api });
    const bar = await lane();
    fireEvent.pointerDown(bar, { button: 0, clientX: 270 });
    fireEvent.pointerUp(window, { clientX: 270 });
    const text = await screen.findByRole("textbox", { name: "Text" });
    await user.type(text, "Price change{Enter}");
    await waitFor(() => expect(inputs(api, "annotations.create")).toHaveLength(1));
    expect(inputs(api, "annotations.create")[0]).toMatchObject({
      project_id: "prj_app",
      text: "Price change",
      // the lane starts at 0 in happy-dom: 270 of 900 px is 3 of 10 days
      starts_at: at(3),
      ends_at: null,
      scope: "insight",
      scope_id: "ins_1",
      env_id: "env_production",
    });
    expect(await screen.findByText("Annotation added")).toBeTruthy();
  });

  it("times snap to the chart's days; Alt keeps the exact one", async () => {
    const api = setup([]);
    const { user } = renderRoute(`${BASE}/insights/ins_1`, { api });
    const bar = await lane();
    for (const [altKey, text] of [
      [false, "Snapped"],
      [true, "Exact"],
    ] as const) {
      // 2.5 and 5.4 of 10 days
      fireEvent.pointerDown(bar, { button: 0, clientX: 234, altKey });
      fireEvent.pointerMove(window, { clientX: 486, altKey });
      fireEvent.pointerUp(window, { clientX: 486 });
      await user.type(await screen.findByRole("textbox", { name: "Text" }), `${text}{Enter}`);
      await waitFor(() => expect(screen.queryByRole("textbox", { name: "Text" })).toBeNull());
    }
    expect(
      inputs(api, "annotations.create").map((i) => {
        const a = i as Annotation;
        return [a.text, a.starts_at, a.ends_at];
      }),
    ).toEqual([
      ["Snapped", at(3), at(5)],
      ["Exact", at(2.6), at(5.4)],
    ]);
  });

  it("asks for the kinds shown, and says when older ones are left out", async () => {
    const api = setup([], {
      ops: {
        "annotations.list": (i) => ({
          annotations: [ann("a", { kind: "incident", source: "auto" })],
          next: i.kinds ? null : "more",
        }),
      },
    });
    const { router } = renderRoute(`${BASE}/insights/ins_1`, { api });
    const hint = await within(await lane()).findByRole("link", { name: /Only the newest 1,000/ });
    expect(hint.getAttribute("href")).toBe(`${BASE}/annotations`);
    expect(inputs(api, "annotations.list")).toHaveLength(5);
    await act(() =>
      router.navigate({
        to: `${BASE}/insights/ins_1`,
        search: { annotations: "incident" },
      } as never),
    );
    await waitFor(() =>
      expect(inputs(api, "annotations.list").at(-1)).toMatchObject({ kinds: ["incident"] }),
    );
    await waitFor(() => expect(screen.queryByRole("link", { name: /Only the newest/ })).toBeNull());
  });

  it("Shift + drag on the plot writes a range; Escape while dragging drops it", async () => {
    const api = setup([]);
    const { user } = renderRoute(`${BASE}/insights/ins_1`, { api });
    await lane();
    const over = document.querySelector(".u-over") as HTMLElement;
    fireEvent.pointerDown(over, { button: 0, clientX: 230, shiftKey: true });
    fireEvent.pointerMove(window, { clientX: 500 });
    fireEvent.keyDown(window, { key: "Escape" });
    fireEvent.pointerUp(window, { clientX: 500 });
    expect(screen.queryByRole("textbox", { name: "Text" })).toBeNull();
    // without Shift the drag is the chart's own zoom
    fireEvent.pointerDown(over, { button: 0, clientX: 230 });
    fireEvent.pointerUp(window, { clientX: 500 });
    expect(screen.queryByRole("textbox", { name: "Text" })).toBeNull();
    // right to left works too
    fireEvent.pointerDown(over, { button: 0, clientX: 500, shiftKey: true });
    fireEvent.pointerMove(window, { clientX: 230 });
    fireEvent.pointerUp(window, { clientX: 230 });
    await user.type(await screen.findByRole("textbox", { name: "Text" }), "Sale{Enter}");
    await waitFor(() => expect(inputs(api, "annotations.create")).toHaveLength(1));
    expect(inputs(api, "annotations.create")[0]).toMatchObject({
      starts_at: at(2),
      ends_at: at(5),
    });
  });

  it("A writes at the end of a focused chart; a closed form keeps what was typed", async () => {
    const api = setup([]);
    const { user } = renderRoute(`${BASE}/insights/ins_1`, { api });
    await lane();
    screen.getByRole("application").focus();
    await user.keyboard("a");
    await user.type(await screen.findByRole("textbox", { name: "Text" }), "Half a thou");
    await user.keyboard("{Escape}");
    await waitFor(() => expect(screen.queryByRole("textbox", { name: "Text" })).toBeNull());
    screen.getByRole("application").focus();
    await user.keyboard("a");
    const text = await screen.findByRole("textbox", { name: "Text" });
    expect((text as HTMLTextAreaElement).value).toBe("Half a thou");
    await user.clear(text);
    await user.keyboard("{Enter}");
    expect(await screen.findByText(/has no text/)).toBeTruthy();
    expect(inputs(api, "annotations.create")).toHaveLength(0);
  });

  it("readers get the cards but no way to write", async () => {
    const api = setup([ann("a")], { perms: [] });
    renderRoute(`${BASE}/insights/ins_1`, { api });
    await marker("Note: Note a");
    fireEvent.pointerDown(await lane(), { button: 0, clientX: 270 });
    fireEvent.pointerUp(window, { clientX: 270 });
    fireEvent.keyDown(screen.getByRole("application"), { key: "a" });
    expect(screen.queryByRole("textbox", { name: "Text" })).toBeNull();
  });

  it("the toggle filters kinds in the URL and turns everything off", async () => {
    const api = setup([
      ann("a", { starts_at: at(1) }),
      ann("b", { starts_at: at(5), kind: "deploy", source: "auto" }),
    ]);
    const { user, router } = renderRoute(`${BASE}/insights/ins_1`, { api });
    await marker("Note: Note a");
    await user.click(screen.getByRole("button", { name: "Annotations" }));
    await user.click(await screen.findByRole("menuitemcheckbox", { name: "Note" }));
    await waitFor(() =>
      expect(screen.queryByRole("button", { name: "Note: Note a", hidden: true })).toBeNull(),
    );
    expect(screen.getByRole("button", { name: "Deploy: Note b", hidden: true })).toBeTruthy();
    expect((router.state.location.search as { annotations?: string }).annotations).toContain(
      "deploy",
    );
    await user.click(screen.getByRole("menuitemcheckbox", { name: "Show annotations" }));
    await waitFor(() =>
      expect((router.state.location.search as { annotations?: string }).annotations).toBe("off"),
    );
    // the lane keeps its place
    expect(within(await lane()).queryAllByRole("button", { hidden: true })).toHaveLength(0);
  });

  it("says why they did not load, and tries again", async () => {
    let fail = true;
    const api = setup([], {
      ops: {
        "annotations.list": () => {
          if (fail) throw new Error("the database is starting");
          return { annotations: [ann("a")], next: null };
        },
      },
    });
    const { user } = renderRoute(`${BASE}/insights/ins_1`, { api });
    const retry = await marker(/did not load: the database is starting/);
    fail = false;
    await user.click(retry);
    expect(await marker("Note: Note a")).toBeTruthy();
  });
});

describe("/annotations", () => {
  const rows = [
    ann("a", { text: "Launched" }),
    ann("b", { text: "Deployed 1.2", kind: "deploy", source: "auto" }),
    ann("c", { text: "From Grafana", kind: "grafana", source: "grafana" }),
  ];

  it("filters by kind and opens the range a row marks", async () => {
    const api = setup(rows);
    const { user, router } = renderRoute(`${BASE}/annotations?kind=deploy&hidden=true`, { api });
    await screen.findByText("Launched");
    expect(inputs(api, "annotations.list")[0]).toMatchObject({
      kinds: ["deploy"],
      include_hidden: true,
      env_id: "env_production",
    });
    await user.click(screen.getByText("Launched"));
    await waitFor(() => expect(router.state.location.pathname).toBe(`${BASE}/insights/new`));
    expect(
      (router.state.location.search as { q?: { date_range?: unknown } }).q?.date_range,
    ).toMatchObject({ from: "2026-11-15" });
  });

  it("deletes only what is Ket's to delete, after asking", async () => {
    const api = setup(rows);
    const { user } = renderRoute(`${BASE}/annotations`, { api });
    await screen.findByText("Launched");
    await user.click(screen.getByRole("checkbox", { name: "Select all annotations" }));
    await user.click(
      within(screen.getByRole("region", { name: "Selected annotations" })).getByRole("button", {
        name: "Delete",
      }),
    );
    const ask = await screen.findByRole("alertdialog");
    expect(within(ask).getByText(/2 of the selected ones stay/)).toBeTruthy();
    expect(inputs(api, "annotations.delete")).toHaveLength(0);
    await user.click(within(ask).getByRole("button", { name: "Delete" }));
    await waitFor(() =>
      expect(inputs(api, "annotations.delete")).toEqual([{ project_id: "prj_app", id: "ann_a" }]),
    );
  });
});

describe("/settings/annotations", () => {
  const kinds = Object.fromEntries(
    [
      "deploy",
      "release",
      "flag",
      "experiment",
      "incident",
      "broadcast",
      "script_deploy",
      "ai_routing",
      "infra",
    ].map((k) => [
      k,
      { enabled: k !== "ai_routing", envs: null, applies_to: null, default: k !== "flag" },
    ]),
  );

  it("turns a kind on, drops an override and changes the retention", async () => {
    const api = setup([], {
      perms: ["insights:write", "insights:admin"],
      ops: {
        "annotations.settings_get": () => ({ kinds, retention_days: 730 }),
        "annotations.settings_update": () => ({ kinds, retention_days: 730 }),
      },
    });
    const { user } = renderRoute(`${BASE}/settings/annotations`, { api });
    await user.click(await screen.findByRole("switch", { name: "Show AI routing annotations" }));
    await waitFor(() =>
      expect(inputs(api, "annotations.settings_update").at(-1)).toEqual({
        project_id: "prj_app",
        kinds: { ai_routing: { enabled: true } },
      }),
    );
    const days = screen.getByRole("spinbutton", { name: "Days" });
    await user.clear(days);
    await user.type(days, "90");
    await user.click(screen.getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(inputs(api, "annotations.settings_update").at(-1)).toEqual({
        project_id: "prj_app",
        retention_days: 90,
      }),
    );
  });

  it("is read-only without insights:admin", async () => {
    const api = setup([], {
      ops: { "annotations.settings_get": () => ({ kinds, retention_days: 730 }) },
    });
    renderRoute(`${BASE}/settings/annotations`, { api });
    const s = await screen.findByRole("switch", { name: "Show Deploy annotations" });
    expect(s.hasAttribute("disabled") || s.getAttribute("aria-disabled") === "true").toBe(true);
  });
});
