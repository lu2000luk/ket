// <TimeHeatmap> (15 §3.9) on the 15 §3 fixtures, plus the pure display model: week info, rotation, scale, summary
// phrasing, the viewer's zone at send time. happy-dom's locale is en-US: Sunday first, the 12-hour cycle.
import { fireEvent, render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { normalize, problems, withViewer } from "@/lib/insights/ast";
import {
  buildGrid,
  cellFill,
  dayOrder,
  firstDay,
  gridTable,
  hourLabel,
  level,
  peakFacts,
  summaryText,
  weekInfo,
} from "@/lib/insights/time-heatmap";
import type { InsightQuery, TimeHeatmapResult } from "@/lib/insights/types";
import { TimeHeatmap } from "./time-heatmap";
import * as F from "./time-heatmap.fixtures";

const draw = (r: TimeHeatmapResult, props: Partial<Parameters<typeof TimeHeatmap>[0]> = {}) =>
  render(<TimeHeatmap result={r} label="Time heatmap chart" {...props} />);

const grid = () => screen.getByRole("grid", { name: "Time heatmap chart" });
const width = (w: number) =>
  vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockReturnValue(w);

afterEach(() => vi.restoreAllMocks());

// the summary is visible and also the grid's sr-only description (ChartFrame)
const seen = (re: RegExp) => expect(screen.getAllByText(re).length).toBeGreaterThan(0);

describe("TimeHeatmap: the fixtures", () => {
  const S = "\\s";
  const cases: [keyof typeof F.FIXTURES, RegExp | null][] = [
    ["punchCard", new RegExp(`^Busiest on Mon between 2${S}PM and 4${S}PM`)],
    [
      "weekdayBand",
      new RegExp(`^Busiest on weekdays between 9${S}AM and 12${S}PM, in your time zone$`),
    ],
    ["weekend", new RegExp(`^Busiest on weekends around 11${S}AM`)],
    ["sparse", /^Not enough data yet$/],
    ["monthday", new RegExp(`^Busiest on day 1 between 8${S}AM and 11${S}AM`)],
    ["dateHour", new RegExp(`^Busiest on Nov 4 around 4${S}PM`)],
    ["calendar", /^Busiest on Oct 20/],
    ["bare", null],
    ["sqlHeatmap", new RegExp(`^Busiest on Mon between 2${S}PM and 4${S}PM$`)],
  ];
  it.each(cases)("%s renders its grid and summary line", (name, summary) => {
    const r = F.FIXTURES[name];
    draw(r);
    const g = grid();
    const rows = within(g).getAllByRole("row");
    if (r.axes === "calendar") {
      expect(rows).toHaveLength(7);
      // 26 ISO weeks re-bucketed into Sunday weeks: one more column
      expect(within(rows[0]).getAllByRole("gridcell")).toHaveLength(27);
    } else {
      expect(rows).toHaveLength(r.rows.length);
      expect(within(rows[0]).getAllByRole("gridcell")).toHaveLength(24);
    }
    if (summary) seen(summary);
    else expect(screen.queryByText(/^Busiest|^Not enough|^Spread/)).toBeNull();
    // the zone in the footer, except for SQL results
    if (r.meta.source === "sql") expect(screen.queryByText(/^Times in/)).toBeNull();
    else expect(screen.getByText(`Times in ${r.meta.timezone}`)).toBeTruthy();
  });

  it("names each cell with its tooltip text and starts the week on the locale's first day", () => {
    draw(F.punchCard);
    const rows = within(grid()).getAllByRole("row");
    // en-US: Sunday first
    expect(within(rows[0]).getAllByRole("gridcell")[0].getAttribute("aria-label")).toMatch(/^Sun /);
    const mon = within(rows[1]).getAllByRole("gridcell")[15];
    expect(mon.getAttribute("aria-label")).toMatch(
      /^Mon 3:00\sPM–4:00\sPM · [\d,]+ events · [\d.]+% of Monday · Europe\/Rome$/,
    );
    // hover shows the same text as a tooltip
    fireEvent.mouseEnter(mon);
    expect(screen.getByRole("tooltip").textContent).toBe(mon.getAttribute("aria-label"));
  });

  it("week_start overrides the locale", () => {
    draw({ ...F.punchCard, week_start: "monday" });
    const first = within(within(grid()).getAllByRole("row")[0]).getAllByRole("gridcell")[0];
    expect(first.getAttribute("aria-label")).toMatch(/^Mon /);
  });

  it("the segment toggle switches without a new query", () => {
    const onSegment = vi.fn();
    draw(F.punchCard, { onSegment });
    expect(screen.getByRole("button", { name: "All traffic" }).getAttribute("aria-pressed")).toBe(
      "true",
    );
    fireEvent.click(screen.getByRole("button", { name: "Bots" }));
    expect(onSegment).toHaveBeenCalledWith("bots");
    seen(/^Spread evenly across the week/);
    expect(screen.getByRole("button", { name: "Bots" }).getAttribute("aria-pressed")).toBe("true");
  });

  it("a controlled segment comes from the caller (the tile's ?seg.)", () => {
    draw(F.punchCard, { segment: "bots" });
    seen(/^Spread evenly/);
  });

  it("more than 5 segments get a select instead of the toggle", () => {
    const segs = ["a", "b", "c", "d", "e", "f"].map((key) => ({
      ...F.punchCard.segments[0],
      key,
      label: key.toUpperCase(),
    }));
    draw({ ...F.punchCard, segments: segs });
    expect(screen.getByRole("combobox", { name: "Segment" })).toBeTruthy();
    expect(screen.queryByRole("button", { name: "A" })).toBeNull();
  });

  it("one segment has no toggle", () => {
    draw(F.weekend);
    expect(screen.queryByRole("button", { name: /segment/i })).toBeNull();
    expect(screen.queryByLabelText("Segment")).toBeNull();
  });

  it("row totals and column bars follow the marginals; none without them", () => {
    const { container, unmount } = draw(F.punchCard);
    expect(container.querySelectorAll("svg[aria-hidden] rect").length).toBeGreaterThan(5 + 20);
    unmount();
    const bare = draw(F.bare);
    // only the legend's five swatches remain
    expect(bare.container.querySelectorAll("svg[aria-hidden] rect")).toHaveLength(5);
  });

  it("the legend states its range", () => {
    draw(F.sparse);
    expect(screen.getByRole("img", { name: "Color scale from 1 to 4" })).toBeTruthy();
  });

  it("view as table: rows × hours with totals", async () => {
    draw(F.sparse);
    await userEvent.setup().click(screen.getByRole("switch", { name: "View as table" }));
    const table = screen.getByRole("table", { name: "Chart data" });
    const head = within(table).getAllByRole("columnheader");
    expect(head).toHaveLength(26);
    expect(head.at(-1)?.textContent).toBe("Total");
    const mon = within(table).getByRole("row", { name: /^Monday/ });
    expect(within(mon).getAllByRole("cell").at(-1)?.textContent).toBe("3");
    expect(within(table).getByRole("row", { name: /^Total/ })).toBeTruthy();
  });
});

describe("TimeHeatmap: keyboard", () => {
  it("one tab stop; arrows, Home/End and PageUp/PageDown move focus", () => {
    draw(F.punchCard);
    const g = grid();
    const cells = () => within(g).getAllByRole("gridcell");
    const tabbable = cells().filter((c) => c.getAttribute("tabindex") === "0");
    expect(tabbable).toHaveLength(1);
    const start = tabbable[0];
    start.focus();
    fireEvent.keyDown(g, { key: "ArrowRight" });
    expect(document.activeElement?.getAttribute("aria-label")).toMatch(/^Sun 1:00\sAM/);
    fireEvent.keyDown(g, { key: "ArrowDown" });
    expect(document.activeElement?.getAttribute("aria-label")).toMatch(/^Mon 1:00\sAM/);
    fireEvent.keyDown(g, { key: "End" });
    expect(document.activeElement?.getAttribute("aria-label")).toMatch(/^Mon 11:00\sPM/);
    fireEvent.keyDown(g, { key: "Home" });
    expect(document.activeElement?.getAttribute("aria-label")).toMatch(/^Mon 12:00\sAM/);
    fireEvent.keyDown(g, { key: "PageDown" });
    expect(document.activeElement?.getAttribute("aria-label")).toMatch(/^Sat 12:00\sAM/);
    fireEvent.keyDown(g, { key: "PageUp" });
    expect(document.activeElement?.getAttribute("aria-label")).toMatch(/^Sun 12:00\sAM/);
    // the roving stop follows focus
    expect(cells().filter((c) => c.getAttribute("tabindex") === "0")).toHaveLength(1);
    expect(screen.getByRole("tooltip")).toBeTruthy();
    fireEvent.keyDown(g, { key: "Escape" });
    expect(screen.queryByRole("tooltip")).toBeNull();
  });

  it("the summary describes the grid", () => {
    draw(F.weekend);
    const id = grid().getAttribute("aria-describedby") ?? "";
    expect(document.getElementById(id)?.textContent).toMatch(/^Busiest on weekends/);
  });
});

describe("TimeHeatmap: narrow tiles", () => {
  it("below 480 px hours become rows once cells would drop under 10 px; below 300 px the marginals hide", () => {
    width(470);
    const wide = draw(F.punchCard);
    expect(within(grid()).getAllByRole("row")).toHaveLength(7);
    wide.unmount();
    width(360);
    const { container, unmount } = draw(F.punchCard);
    expect(within(grid()).getAllByRole("row")).toHaveLength(24);
    expect(container.querySelectorAll("svg[aria-hidden] rect").length).toBeGreaterThan(5);
    unmount();
    width(260);
    const tiny = draw(F.punchCard);
    expect(tiny.container.querySelectorAll("svg[aria-hidden] rect")).toHaveLength(5);
  });

  it("date × hour stays dates by hours", () => {
    width(400);
    draw(F.dateHour);
    expect(within(grid()).getAllByRole("row")).toHaveLength(14);
  });
});

describe("time heatmap model", () => {
  it("week info: the locale's first day and weekend, Monday as the fallback", () => {
    expect(weekInfo("en-US").firstDay).toBe(7);
    expect(weekInfo("it-IT")).toEqual({ firstDay: 1, weekend: [6, 7] });
    expect(weekInfo("not a locale!")).toEqual({ firstDay: 1, weekend: [6, 7] });
    expect(firstDay("saturday", "it-IT")).toBe(6);
    expect(firstDay("locale", "it-IT")).toBe(1);
    expect(dayOrder(7)).toEqual([7, 1, 2, 3, 4, 5, 6]);
  });

  it("hour labels follow the hour cycle", () => {
    expect(hourLabel(16, "h23")).toBe("16");
    expect(hourLabel(0, "h23")).toBe("0");
    expect(hourLabel(16, "h12")).toMatch(/^4\sPM$/);
  });

  it("colour levels per scale, empty cells muted", () => {
    expect(level(0, 10)).toBe(0);
    expect(level(25, 100, "sqrt")).toBe(0.5);
    expect(level(25, 100, "linear")).toBe(0.25);
    expect(level(100, 100, "log")).toBe(1);
    expect(cellFill(0, 10)).toBe("var(--muted)");
    expect(cellFill(10, 10)).toBe("color-mix(in oklab, var(--chart-1) 100%, var(--muted))");
    expect(cellFill(1, 1e9, "linear")).toMatch(/ 22%/);
  });

  it("calendar weeks re-bucket into the display week; the table reads weeks × weekdays", () => {
    const mon = buildGrid(F.calendar, F.calendar.segments[0], { first: 1, cycle: "h23" });
    expect(mon.cols).toHaveLength(26);
    expect(mon.rows[0].key).toBe(1);
    const sun = buildGrid(F.calendar, F.calendar.segments[0], { first: 7, cycle: "h23" });
    expect(sun.cols).toHaveLength(27);
    expect(sun.total).toBe(mon.total);
    const sum = (g: typeof mon) => g.values.flat().reduce((a, v) => a + v, 0);
    expect(sum(sun)).toBe(sum(mon));
    const tb = gridTable(mon);
    expect(tb.columns.slice(1, 3)).toEqual(["Mon", "Tue"]);
    expect(tb.rows).toHaveLength(27);
  });

  it("summary suffix: the viewer's zone, another zone, or nothing", () => {
    const s = F.punchCard.segments[0].summary;
    const o = { cycle: "h23" as const };
    expect(summaryText(F.punchCard, s, { ...o, viewerZone: "Europe/Rome" })).toBe(
      "Busiest on Mon between 14 and 16",
    );
    expect(summaryText(F.punchCard, s, { ...o, viewerZone: "Asia/Tokyo" })).toBe(
      "Busiest on Mon between 14 and 16, Europe/Rome time",
    );
    expect(summaryText(F.weekdayBand, F.weekdayBand.segments[0].summary, o)).toBe(
      "Busiest on weekdays between 9 and 12, in your time zone",
    );
    // a band of two hours reads "around" the peak
    expect(summaryText(F.punchCard, { kind: "peak", row: 3, col: 9, band: [9, 10] }, o)).toBe(
      "Busiest on Wed around 9",
    );
    expect(summaryText(F.bare, null, o)).toBeNull();
  });

  it("peak facts of a client-bucketed grid: sparse, then the busy run (wrapping midnight)", () => {
    const g = Array.from({ length: 7 }, () => Array<number>(24).fill(0));
    g[0][9] = 3;
    expect(peakFacts(g, [1, 2, 3, 4, 5, 6, 7])).toEqual({ kind: "sparse" });
    g[2][23] = 40;
    g[2][0] = 35;
    g[2][22] = 10;
    g[4][9] = 2;
    g[5][9] = 2;
    g[6][9] = 2;
    expect(peakFacts(g, [1, 2, 3, 4, 5, 6, 7])).toMatchObject({
      kind: "peak",
      row: 3,
      col: 23,
      band: [23, 0],
    });
  });
});

describe("time heatmap AST", () => {
  const q: InsightQuery = {
    kind: "time_heatmap",
    date_range: { from: "-28d" },
    series: [{ event: "$any", math: "total" }],
    interval: "day",
    time_heatmap: { axes: "weekday_hour", timezone: "viewer" },
  };

  it("drops the interval, keeps its options; other kinds drop them", () => {
    const n = normalize(q);
    expect(n.interval).toBeUndefined();
    expect(n.time_heatmap).toEqual(q.time_heatmap);
    expect(normalize({ ...q, kind: "trends" }).time_heatmap).toBeUndefined();
  });

  it("the viewer's zone and a non-Sat/Sun weekend are added at send time only", () => {
    expect(withViewer(q, "Asia/Kolkata", [6, 7]).date_range.timezone).toBe("Asia/Kolkata");
    expect(withViewer(q, "Asia/Kolkata", [5, 6]).time_heatmap?.weekend).toEqual([5, 6]);
    expect(withViewer(q, "Asia/Kolkata", [6, 7]).time_heatmap?.weekend).toBeUndefined();
    const project = { ...q, time_heatmap: { timezone: "project" } };
    expect(withViewer(project, "Asia/Kolkata", [6, 7]).date_range.timezone).toBeUndefined();
  });

  it("what the server would refuse", () => {
    expect(problems(q)).toEqual([]);
    expect(problems({ ...q, series: [{ event: "$any", math: "dau" }] })).toContain(
      "th.problem.math",
    );
    expect(problems({ ...q, series: [{ event: "a" }, { event: "b" }] })).toContain(
      "th.problem.series",
    );
    expect(
      problems({
        ...q,
        date_range: { from: "-120d" },
        time_heatmap: { axes: "date_hour" },
      }),
    ).toContain("th.problem.range_92");
  });
});
