import { fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

// uPlot needs a real canvas; the mock records what the wrapper hands it
const made: { opts: Record<string, unknown>; data: unknown[][]; destroyed: boolean }[] = [];
vi.mock("uplot", () => {
  class FakePlot {
    cursor = { idx: null as number | null };
    entry: (typeof made)[number];
    constructor(opts: Record<string, unknown>, data: unknown[][]) {
      this.entry = { opts, data, destroyed: false };
      made.push(this.entry);
    }
    destroy() {
      this.entry.destroyed = true;
    }
    valToPos(v: number) {
      return v;
    }
    setCursor() {}
    static paths = { bars: () => () => null };
    static tzDate = (d: Date) => d;
  }
  return { default: FakePlot };
});
vi.mock("uplot/dist/uPlot.min.css", () => ({}));

import { axisDateFormat, Legend, TimeSeries } from "./time-series";

beforeEach(() => {
  made.length = 0;
  // the wrapper only draws where a 2D canvas exists
  vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockReturnValue({} as never);
});
afterEach(() => vi.restoreAllMocks());

const xs = Array.from({ length: 100_000 }, (_, i) => 1_700_000_000 + i * 60);
const cols = { xs, ys: [xs.map((_, i) => i % 97)], labels: ["views"] };

describe("<TimeSeries>", () => {
  it("hands uPlot columnar data downsampled to the width budget", () => {
    render(<TimeSeries cols={cols} label="Views" />);
    const last = made[made.length - 1];
    expect(last.data).toHaveLength(2);
    expect(last.data[0].length).toBeLessThanOrEqual(
      2 * 800 * (globalThis.devicePixelRatio || 1) + 2,
    );
    expect((last.opts.series as { label?: string }[])[1].label).toBe("views");
    expect(screen.getByText("Downsampled to fit the chart width")).toBeTruthy();
  });

  it("overlays the compare period dashed and toggles series from the legend", () => {
    const short = { xs: [1, 2, 3], ys: [[1, 2, 3]], labels: ["now"] };
    const prev = { xs: [10, 20, 30], ys: [[3, 2, 1]], labels: ["before"] };
    render(<TimeSeries cols={short} compare={prev} label="C" />);
    const s = made[made.length - 1].opts.series as { dash?: number[]; show?: boolean }[];
    expect(s[2].dash).toEqual([4, 4]);
    expect(made[made.length - 1].data[2]).toEqual([3, 2, 1]);
    fireEvent.click(screen.getByRole("button", { name: "now" }));
    const after = made[made.length - 1].opts.series as { show?: boolean }[];
    expect(after[1].show).toBe(false);
    expect(screen.getByRole("button", { name: "now" }).getAttribute("aria-pressed")).toBe("false");
  });

  it("steps buckets with the keyboard and selects with Enter", () => {
    const onSelect = vi.fn();
    const short = { xs: [100, 200, 300], ys: [[1, 2, 3]], labels: ["a"] };
    render(<TimeSeries cols={short} label="K" onSelect={onSelect} />);
    const chart = screen.getByRole("application", { name: "K" });
    fireEvent.keyDown(chart, { key: "Home" });
    fireEvent.keyDown(chart, { key: "ArrowRight" });
    fireEvent.keyDown(chart, { key: "Enter" });
    expect(onSelect).toHaveBeenCalledWith(200);
  });

  it("draws a table where canvas is unavailable", () => {
    vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockReturnValue(null);
    render(<TimeSeries cols={{ xs: [1], ys: [[5]], labels: ["a"] }} label="T" time={false} />);
    expect(screen.getByRole("table", { name: "T" })).toBeTruthy();
    expect(made).toHaveLength(0);
  });

  it("ignores a half-typed timezone instead of handing it to uPlot", () => {
    const short = { xs: [100, 200], ys: [[1, 2]], labels: ["a"] };
    render(<TimeSeries cols={short} label="Z" timeZone="Europe/R" />);
    expect(made[made.length - 1].opts.tzDate).toBeUndefined();
    render(<TimeSeries cols={short} label="Z2" timeZone="Europe/Rome" />);
    expect(made[made.length - 1].opts.tzDate).toBeTypeOf("function");
  });

  it("a drag-zoom does not select a bucket, a plain click does; the crosshair is announced", () => {
    const onSelect = vi.fn();
    const short = { xs: [100, 200, 300], ys: [[1, 2, 3]], labels: ["a"] };
    render(<TimeSeries cols={short} label="D" time={false} onSelect={onSelect} />);
    const chart = screen.getByRole("application", { name: "D" });
    fireEvent.keyDown(chart, { key: "Home" });
    expect(document.querySelector("[aria-live]")?.textContent).toBe("100, a: 1");
    fireEvent.pointerDown(chart, { clientX: 10 });
    fireEvent.click(chart, { clientX: 60 });
    expect(onSelect).not.toHaveBeenCalled();
    fireEvent.pointerDown(chart, { clientX: 10 });
    fireEvent.click(chart, { clientX: 11 });
    expect(onSelect).toHaveBeenCalledWith(100);
  });

  it("a legend without toggles is a plain list and names empty labels", () => {
    render(<Legend labels={["", "pro"]} colors={["red", "blue"]} />);
    expect(screen.queryByRole("button")).toBeNull();
    expect(screen.getByText("(none)")).toBeTruthy();
  });
});

describe("chart axes (DESIGN.md Charts)", () => {
  it("formats x ticks on one row: hours, days, then months", () => {
    expect(axisDateFormat(3600)).toEqual({ hour: "numeric", minute: "2-digit" });
    expect(axisDateFormat(86_400)).toEqual({ hour: "numeric" });
    expect(axisDateFormat(7 * 86_400)).toEqual({ month: "short", day: "numeric" });
    expect(axisDateFormat(800 * 86_400)).toEqual({ month: "short", year: "numeric" });
  });

  it("draws a threshold line the y axis always includes", () => {
    const cols = { xs: [1, 2, 3], ys: [[1, 2, 3]], labels: ["a"] };
    render(<TimeSeries cols={cols} label="t" threshold={10} />);
    const o = made[made.length - 1].opts as {
      scales: { y: { range: (u: unknown, a: number, b: number) => number[] } };
      hooks: { draw?: unknown[] };
    };
    const [lo, hi] = o.scales.y.range(null, 1, 3);
    expect(lo).toBeLessThan(1);
    expect(hi).toBeGreaterThan(10);
    // the plot geometry of the annotation layer, then the line
    expect(o.hooks.draw).toHaveLength(2);
  });

  it("starts area charts at zero and lets line charts fit", () => {
    const cols = { xs: [1, 2, 3], ys: [[5000, 5500, 6000]], labels: ["a"] };
    render(<TimeSeries cols={cols} mode="area" label="area" />);
    const area = made[made.length - 1].opts.scales as {
      y?: { range: (u: unknown, a: number, b: number) => number[] };
    };
    expect(area.y?.range(null, 5000, 6000)[0]).toBe(0);
    render(<TimeSeries cols={cols} mode="line" label="line" />);
    expect((made[made.length - 1].opts.scales as { y?: unknown }).y).toBeUndefined();
  });
});
