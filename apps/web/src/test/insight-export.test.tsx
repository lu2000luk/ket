// Insight Export (15 §6.10) against the mocked API: every format from the menu, Copy image, the options dialog
// and its remembered choices, async exports followed to their Download, and the tile submenu's input.
import { configure, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { OpName } from "@/lib/api";
import {
  defaultPrefs,
  exportInput,
  FOLLOW_MS,
  fitScale,
  follow,
  loadPrefs,
  MAX_PIXELS,
} from "@/lib/exports";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const capture = vi.hoisted(() => vi.fn(async () => new Blob(["png"], { type: "image/png" })));
vi.mock("@ket/ui/feedback", async (orig) => ({
  ...(await orig<typeof import("@ket/ui/feedback")>()),
  captureElement: capture,
}));

const member = me({
  orgs: [org("acme", [project("app", [env("production", "production")], ["insights:read"])])],
});
const BASE = "/acme/app/production";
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

type Handler = (input: Record<string, unknown>) => unknown;
function apiWith(ops: Partial<Record<OpName, Handler>> = {}) {
  return mockApi({
    requests: signedIn(member),
    ops: {
      "insights.get": () => ({
        id: "ins_9",
        project_id: "prj_app",
        name: "Signups",
        description: null,
        query: { kind: "trends", date_range: { from: "-7d" }, series: [{ event: "$pageview" }] },
        view_name: null,
        created_by: "mem_1",
        created_at: "2026-11-22T10:00:00Z",
        updated_at: "2026-11-22T10:00:00Z",
      }),
      "insights.query": () => trends,
      ...ops,
    },
  });
}

const done = (format: string) => ({
  status: "done",
  export_id: "exr_1",
  name: `Signups.${format}`,
  content_type: "text/csv",
  url: `https://ket.test/api/v1/objects/${format}`,
});
const exportsOf = (api: ReturnType<typeof apiWith>) =>
  api.calls
    .filter((c) => c.name === "insights.export")
    .map((c) => c.input as Record<string, unknown>);

let saved: { href: string; download: string }[] = [];

beforeEach(() => {
  saved = [];
  localStorage.clear();
  capture.mockClear();
  vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(function (
    this: HTMLAnchorElement,
  ) {
    saved.push({ href: this.href, download: this.download });
  });
  vi.stubGlobal(
    "ClipboardItem",
    class {
      constructor(public items: Record<string, unknown>) {}
    },
  );
});
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

async function openMenu(r: ReturnType<typeof renderRoute>) {
  await r.findByRole("table", { name: "Trends chart" });
  await r.user.click(await r.findByRole("button", { name: "Export" }));
  return r.findByRole("menu");
}

describe("insight Export menu", () => {
  it("Download CSV runs insights.export on the query as shown and downloads the link", async () => {
    const api = apiWith({ "insights.export": () => done("csv") });
    const r = renderRoute(`${BASE}/insights/ins_9`, { api });
    const menu = await openMenu(r);
    await r.user.click(within(menu).getByRole("menuitem", { name: "Download CSV" }));
    await waitFor(() => expect(saved).toHaveLength(1));
    expect(saved[0]).toEqual({
      href: "https://ket.test/api/v1/objects/csv",
      download: "Signups.csv",
    });
    const [input] = exportsOf(api);
    expect(input).toMatchObject({
      env_id: "env_production",
      format: "csv",
      title: "Signups",
      shape: "wide",
      ast: { kind: "trends", date_range: { from: "-7d" }, series: [{ event: "$pageview" }] },
    });
    expect(input.ast).not.toHaveProperty("env_id");
    expect(input).not.toHaveProperty("async");
  });

  it("XLSX runs in the background: a toast follows the export to its Download", async () => {
    let polls = 0;
    const api = apiWith({
      "insights.export": () => ({
        status: "running",
        export_id: "exr_7",
        name: "Signups.xlsx",
        content_type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
      }),
      "exports.get_adhoc": () => ({ id: "exr_7", status: polls++ ? "succeeded" : "running" }),
      "exports.download": () => ({ url: "https://ket.test/api/v1/objects/x" }),
    });
    const r = renderRoute(`${BASE}/insights/ins_9`, { api });
    const menu = await openMenu(r);
    await r.user.click(within(menu).getByRole("menuitem", { name: "Download XLSX" }));
    expect(await r.findByText("Exporting Signups.xlsx…")).toBeTruthy();
    expect(exportsOf(api)[0]).toMatchObject({
      format: "xlsx",
      async: true,
      include: { table: true, chart: true, metadata: true },
    });
    await r.user.click(await r.findByRole("button", { name: "Download" }, { timeout: 6000 }));
    await waitFor(() =>
      expect(saved).toEqual([
        { href: "https://ket.test/api/v1/objects/x", download: "Signups.xlsx" },
      ]),
    );
  });

  it("PDF is not offered while the server cannot render it", async () => {
    localStorage.setItem("ket:export", JSON.stringify({ format: "pdf" }));
    expect(loadPrefs().format).toBe("csv");
    const r = renderRoute(`${BASE}/insights/ins_9`, { api: apiWith() });
    const menu = await openMenu(r);
    expect(within(menu).queryByRole("menuitem", { name: "Download PDF" })).toBeNull();
  });

  it("Download PNG takes the chart from the screen: no Op, no audit row", async () => {
    const api = apiWith();
    const r = renderRoute(`${BASE}/insights/ins_9`, { api });
    const menu = await openMenu(r);
    await r.user.click(within(menu).getByRole("menuitem", { name: "Download PNG" }));
    await waitFor(() => expect(saved).toHaveLength(1));
    expect(saved[0].download).toBe("Signups.png");
    expect(capture).toHaveBeenCalledWith(
      expect.any(HTMLElement),
      expect.objectContaining({ scale: 2 }),
    );
    expect(exportsOf(api)).toEqual([]);
  });

  it("Copy image puts a PNG on the clipboard", async () => {
    const api = apiWith();
    const r = renderRoute(`${BASE}/insights/ins_9`, { api });
    // user-event installs its own clipboard on setup
    const write = vi.spyOn(navigator.clipboard, "write").mockResolvedValue();
    const menu = await openMenu(r);
    await r.user.click(within(menu).getByRole("menuitem", { name: "Copy image" }));
    expect(await r.findByText("Image copied")).toBeTruthy();
    const item = (
      write.mock.calls[0][0] as unknown as { items: Record<string, Promise<Blob>> }[]
    )[0];
    expect((await item.items["image/png"]).type).toBe("image/png");
  });

  it("the options dialog renders on the server in another theme and size, and remembers the choices", async () => {
    const api = apiWith({
      "insights.export": () => ({ ...done("png"), content_base64: btoa("png-bytes") }),
    });
    const r = renderRoute(`${BASE}/insights/ins_9`, { api });
    const menu = await openMenu(r);
    await r.user.click(within(menu).getByRole("menuitem", { name: /Export options/ }));
    const dialog = await r.findByRole("dialog", { name: "Export options" });
    await r.user.click(within(dialog).getByRole("button", { name: "PNG" }));
    await r.user.click(within(dialog).getByRole("button", { name: "Dark" }));
    await r.user.click(within(dialog).getByRole("button", { name: "3×" }));
    expect(within(dialog).getByTestId("export-thumbnail")).toBeTruthy();
    await r.user.click(within(dialog).getByRole("button", { name: "Export" }));
    await waitFor(() => expect(saved).toHaveLength(1));
    expect(exportsOf(api)[0]).toMatchObject({
      format: "png",
      theme: "dark",
      scale: 3,
      inline: true,
    });
    expect(capture).not.toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({ scale: 3 }),
    );
    expect(loadPrefs()).toMatchObject({ format: "png", theme: "dark", scale: 3 });

    // reopened with the `export` key: the last choices are back
    await r.user.keyboard("e");
    const again = await r.findByRole("dialog", { name: "Export options" });
    expect(within(again).getByRole("button", { name: "PNG" }).getAttribute("aria-pressed")).toBe(
      "true",
    );
    expect(within(again).getByRole("button", { name: "Dark" }).getAttribute("aria-pressed")).toBe(
      "true",
    );
  });
});

describe("exportInput", () => {
  it("SQL sources keep params and variables; presets set the size", () => {
    const p = { ...defaultPrefs("en-US"), size: "slide" as const };
    expect(p.paper).toBe("letter");
    expect(defaultPrefs("it-IT").paper).toBe("a4");
    const input = exportInput(
      {
        envId: "env_1",
        source: { insight_id: "ins_1" },
        title: "Plans",
        variables: { date_from: "2026-11-01T00:00:00Z" },
        params: { plan: "pro" },
        viz: {},
      },
      p,
      "png",
    );
    expect(input).toMatchObject({
      env_id: "env_1",
      insight_id: "ins_1",
      variables: { date_from: "2026-11-01T00:00:00Z" },
      params: { plan: "pro" },
      width: 1920,
      height: 1080,
      scale: 2,
    });
    expect(input).not.toHaveProperty("viz");
    expect(input).not.toHaveProperty("include");
  });
});

describe("limits", () => {
  it("fitScale keeps a PNG within the canvas limit", () => {
    expect(fitScale(960, 540, 2)).toBe(2);
    const s = fitScale(4096, 4096, 3);
    expect(4096 * s * 4096 * s).toBeLessThanOrEqual(MAX_PIXELS + 1);
    expect(s).toBeLessThan(3);
  });

  it("follow stops polling after FOLLOW_MS", async () => {
    vi.useFakeTimers();
    try {
      let polls = 0;
      const api = mockApi({
        requests: signedIn(member),
        ops: {
          "exports.get_adhoc": () => {
            polls++;
            return { id: "exr_1", status: "running" };
          },
        },
      });
      const run = follow(api, "env_1", "exr_1", "Signups.xlsx");
      await vi.advanceTimersByTimeAsync(FOLLOW_MS + 10_000);
      await run;
      const n = polls;
      await vi.advanceTimersByTimeAsync(60_000);
      expect(polls).toBe(n);
      expect(n).toBeGreaterThan(1);
    } finally {
      vi.useRealTimers();
    }
  });
});
