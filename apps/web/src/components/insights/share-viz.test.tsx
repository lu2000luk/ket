// Share and target vizzes of trends insights (15 §4): trends-with-breakdown fixtures drawn as pie, donut, treemap,
// gauge and bar list in the builder's result view and on a tile, with "View as table" and the 12-slice "Other"
// rule. Without canvas (happy-dom) the ECharts vizzes show their values as a table, so those rows are what the chart
// draws; the gauge option is checked on its own.
import { render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it } from "vitest";
import { type ChartTheme, gaugeOption } from "@/components/charts/options";
import { AstResult } from "@/components/dashboards/tile";
import type { TrendSeries, TrendsResult } from "@/lib/insights/types";
import { ResultView } from "./result-view";
import { shareChart, trendShares } from "./share-viz";

const series = (label: string, breakdown: string | null, total: number, k = 0): TrendSeries => ({
  series: k,
  label,
  event: label,
  math: "total",
  breakdown,
  total,
  data: [
    { bucket: "2026-11-01T00:00:00Z", ts: 1_793_491_200, value: total / 2 },
    { bucket: "2026-11-02T00:00:00Z", ts: 1_793_577_600, value: total / 2 },
  ] as TrendSeries["data"],
});

const trends = (s: TrendSeries[]): TrendsResult =>
  ({
    kind: "trends",
    interval: "day",
    timezone: "UTC",
    series: s,
    formula: null,
    compare: null,
    meta: {},
  }) as unknown as TrendsResult;

// 14 countries: the pie keeps the 12 largest and sums the rest into "Other"
const COUNTRIES = [
  "IT",
  "DE",
  "FR",
  "US",
  "GB",
  "ES",
  "NL",
  "SE",
  "PL",
  "BR",
  "IN",
  "JP",
  "CA",
  "AU",
];
const byCountry = trends(COUNTRIES.map((c, i) => series("$pageview", c, 1400 - i * 100, 0)));

const rowsOf = (table: HTMLElement) =>
  within(table)
    .getAllByRole("row")
    .slice(1)
    .map((r) =>
      within(r)
        .getAllByRole("cell")
        .map((c) => c.textContent),
    );

describe("share vizzes of trends", () => {
  it("totals each series · breakdown value, the formula's when there is one", () => {
    const r = trends([series("a", "x", 10), series("a", "", 4), series("b", null, 2, 1)]);
    expect(trendShares(r).map((s) => [s.series, s.breakdown, s.value])).toEqual([
      ["a", "x", 10],
      ["a", "(none)", 4],
      ["b", null, 2],
    ]);
    // without a total (math the server cannot sum, e.g. unique users) the points are never summed
    const noTotal = trends([{ ...series("a", null, 6), math: "unique_users", total: null }]);
    expect(trendShares(noTotal)).toEqual([]);
    // a single bucket is its own value
    const one = series("a", null, 6);
    const single = trends([{ ...one, total: null, data: one.data.slice(0, 1) }]);
    expect(trendShares(single)[0].value).toBe(3);
  });

  it("shows a not-available state for a measure without totals", () => {
    const r = trends([{ ...series("a", "IT", 6), math: "unique_users", total: null }]);
    render(<ResultView result={r} viz={{ type: "pie" }} />);
    expect(screen.getByText("Not available for this measure")).toBeTruthy();
  });

  it("labels the server's $other and $none and folds $other into the Other slice", () => {
    const r = trends([
      ...COUNTRIES.map((c, i) => series("$pageview", c, 1400 - i * 100)),
      series("$pageview", "$none", 50),
      series("$pageview", "$other", 5000),
    ]);
    expect(
      trendShares(r)
        .slice(-2)
        .map((s) => s.breakdown),
    ).toEqual(["(none)", "Other"]);
    render(<ResultView result={r} viz={{ type: "pie" }} />);
    const rows = rowsOf(screen.getByRole("table"));
    expect(rows).toHaveLength(13);
    const others = rows.filter((x) => x[0] === "Other");
    expect(others.map((x) => x[1])).toEqual(["5,350"]);
    expect(rows[12][0]).toBe("Other");
  });

  it("pie: 12 slices largest first and the rest as Other", () => {
    render(<ResultView result={byCountry} viz={{ type: "pie" }} />);
    const rows = rowsOf(screen.getByRole("table"));
    expect(rows).toHaveLength(13);
    expect(rows[0][0]).toBe("IT");
    expect(rows[12][0]).toBe("Other");
    // the two smallest (CA 200, AU 100) sum into Other
    expect(rows[12][1]).toBe("300");
  });

  it("donut honours a custom top N", () => {
    render(<ResultView result={byCountry} viz={{ type: "donut", limit: 3 }} />);
    expect(rowsOf(screen.getByRole("table")).map((r) => r[0])).toEqual(["IT", "DE", "FR", "Other"]);
  });

  it("bar list draws every value", () => {
    render(<ResultView result={byCountry} viz={{ type: "bar_list" }} />);
    expect(screen.getByText("AU")).toBeTruthy();
  });

  it("treemap nests breakdown values under their series when there are several", () => {
    const r = trends([series("a", "x", 10), series("a", "y", 5), series("b", "x", 3, 1)]);
    const c = shareChart(r, { type: "treemap" });
    expect(c.viz.split).toBeDefined();
    expect(c.result.rows).toEqual([
      ["a", "x", 10],
      ["a", "y", 5],
      ["b", "x", 3],
    ]);
    // one series: flat
    expect(shareChart(byCountry, { type: "treemap" }).viz.split).toBeUndefined();
  });

  it("gauge draws the first total against the target and bands", () => {
    const c = shareChart(byCountry, {
      type: "gauge",
      target: 2000,
      bands: [{ to: 1000, tone: "bad" }],
    });
    expect(c.result.rows).toEqual([["IT", 1400]]);
    expect(c.viz.y).toEqual(["IT"]);
    expect(c.viz).toMatchObject({
      type: "gauge",
      target: 2000,
      bands: [{ to: 1000, tone: "bad" }],
    });
  });

  it("View as table lists totals and shares", async () => {
    const user = userEvent.setup();
    const r = trends([series("a", "x", 30), series("a", "y", 10)]);
    render(<ResultView result={r} viz={{ type: "pie" }} />);
    await user.click(screen.getByRole("switch", { name: "View as table" }));
    const rows = rowsOf(screen.getByRole("table"));
    expect(rows.map((x) => x[0])).toEqual(["x", "y"]);
    expect(rows[0][2]).toMatch(/75/);
  });

  it("draws on a tile, and the tile's View as table shows the totals", () => {
    const r = trends([series("a", "x", 30), series("a", "y", 10)]);
    const props = { result: r, stat: false, label: "Tile", height: 300, timeZone: "UTC" };
    const { unmount } = render(<AstResult {...props} viz={{ type: "donut" }} />);
    expect(rowsOf(screen.getByRole("table"))).toHaveLength(2);
    unmount();
    render(<AstResult {...props} viz={{ type: "donut" }} asTable />);
    expect(screen.getByRole("columnheader", { name: "Share" })).toBeTruthy();
  });
});

describe("gaugeOption target and bands", () => {
  const th: ChartTheme = {
    colors: ["rgb(1,1,1)"],
    ink: "rgb(2,2,2)",
    grid: "rgba(0,0,0,0.18)",
    tip: { bg: "#fff", fg: "#000", border: "#ccc" },
    tones: { good: "rgb(0,200,0)", warn: "rgb(200,150,0)", bad: "rgb(200,0,0)" },
  };
  type G = {
    series: {
      max: number;
      progress: { itemStyle: { color: string } };
      axisLine: { lineStyle: { color: [number, string][] } };
      data: { value: number }[];
    }[];
  };
  const fmt = (n: number) => String(n);

  it("rounds the range up to the target, colours the value's band and ticks the target", () => {
    const g = gaugeOption(
      {
        value: 420,
        name: "n",
        target: 800,
        bands: [
          { to: 900, tone: "good" },
          { to: 500, tone: "bad" },
          { to: Number.NaN, tone: "warn" },
        ],
        format: fmt,
      },
      th,
    ) as unknown as G;
    expect(g.series[0].max).toBe(1000);
    expect(g.series[0].progress.itemStyle.color).toBe("rgb(200,0,0)");
    expect(g.series[0].axisLine.lineStyle.color.map((s) => s[0])).toEqual([0.5, 0.9, 1]);
    expect(g.series).toHaveLength(2);
    expect(g.series[1].data[0].value).toBe(800);
    // a band ending at the max: no zero-length grey stop after it
    const full = gaugeOption(
      { value: 5, name: "n", max: 10, bands: [{ to: 10, tone: "good" }], format: fmt },
      th,
    ) as unknown as G;
    expect(full.series[0].axisLine.lineStyle.color.map((s) => s[0])).toEqual([1]);
  });

  it("without bands or target: one series in the first colour", () => {
    const g = gaugeOption({ value: 42, name: "n", format: fmt }, th) as unknown as G;
    expect(g.series).toHaveLength(1);
    expect(g.series[0].progress.itemStyle.color).toBe("rgb(1,1,1)");
  });
});
