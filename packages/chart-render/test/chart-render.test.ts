import { describe, expect, it } from "vitest";
import { chartTheme, insightOption, sqlOption } from "../src/chart.ts";
import { formats } from "../src/format.ts";
import { formatCell, sqlTable, table, toLong } from "../src/table.ts";
import { DEFAULT_DARK, DEFAULT_LIGHT } from "../src/theme.ts";
import * as fx from "./fixtures.ts";

const D1 = 1_767_225_600;

describe("table", () => {
  it("trends: a time column and one number column per series, gaps as null", () => {
    const t = table(fx.trends);
    expect(t.columns.map((c) => [c.name, c.type])).toEqual([
      ["Time", "time"],
      ["pageview · Chrome", "number"],
      ["pageview · =cmd", "number"],
    ]);
    expect(t.rows).toEqual([
      [D1, 1, 1],
      [D1 + 86_400, 2, null],
      [D1 + 2 * 86_400, 3, 2],
    ]);
  });

  it("funnel steps keep ratios and seconds raw", () => {
    const t = table(fx.funnel);
    expect(t.columns.map((c) => c.type)).toEqual([
      "text",
      "text",
      "number",
      "ratio",
      "ratio",
      "number",
      "duration",
    ]);
    expect(t.rows[1]).toEqual(["2. purchase", "", 4, 0.4, 0.4, 6, 90]);
    expect(table(fx.funnelTtc).rows).toEqual([
      [0, 60, 1],
      [60, 120, 3],
    ]);
  });

  it("retention is the cohort grid, missing periods null", () => {
    const t = table(fx.retention);
    expect(t.columns.map((c) => c.name)).toEqual([
      "Cohort",
      "Users",
      "Period 0",
      "Period 1",
      "Period 2",
    ]);
    expect(t.rows[1]).toEqual([D1 + 86_400, 9, 100, 70, null]);
  });

  it("every kind gives a rectangular table", () => {
    for (const [name, r] of Object.entries(fx.ALL)) {
      const t = table(r);
      expect(t.columns.length, name).toBeGreaterThan(0);
      for (const row of t.rows) expect(row.length, name).toBe(t.columns.length);
    }
  });

  it("time heatmaps are long with named weekdays and hours, zeros included", () => {
    const t = table(fx.timeHeatmap, { locale: "en-US" });
    expect(t.rows).toHaveLength(7 * 24);
    expect(t.rows[16]).toEqual(["Mon", "16:00", 9]);
    expect(t.rows[0]).toEqual(["Mon", "00:00", 0]);
  });

  it("SQL: typed raw columns, or the chart's series with a viz", () => {
    const raw = sqlTable(fx.sql);
    expect(raw.columns.map((c) => c.type)).toEqual(["time", "text", "number"]);
    expect(raw.rows[0]).toEqual([D1, "Chrome", 5]);
    const charted = sqlTable(fx.sql, { type: "line", x: "day", y: ["n"], split: "browser" });
    expect(charted.columns.map((c) => c.name)).toEqual(["day", "Chrome", "=HYPERLINK()"]);
    expect(charted.rows).toEqual([
      [D1, 5, 2],
      [D1 + 86_400, 7, null],
    ]);
  });

  it("long shape: one row per bucket and series", () => {
    const t = toLong(table(fx.trends));
    expect(t.columns.map((c) => c.name)).toEqual(["Time", "Series", "Value"]);
    expect(t.rows.slice(0, 2)).toEqual([
      [D1, "pageview · Chrome", 1],
      [D1, "pageview · =cmd", 1],
    ]);
  });

  it("formatCell formats by column type", () => {
    const f = formats("en-US");
    expect(formatCell({ name: "", type: "ratio" }, 0.4, f)).toBe("40%");
    expect(formatCell({ name: "", type: "duration" }, 90, f)).toBe("1m 30s");
    expect(formatCell({ name: "", type: "time", interval: "day" }, D1, f, "UTC")).toBe(
      "Jan 1, 2026",
    );
    expect(formatCell({ name: "", type: "number" }, null, f)).toBe("–");
  });
});

describe("options", () => {
  const th = chartTheme(DEFAULT_LIGHT);

  it("chartTheme derives hex chart colours for light and dark", () => {
    expect(th.colors).toHaveLength(10);
    for (const c of th.colors) expect(c).toMatch(/^#[0-9a-f]{6}$/);
    expect(chartTheme(DEFAULT_DARK).background).not.toBe(th.background);
  });

  it("draws every kind, nothing for the table viz", () => {
    for (const [name, r] of Object.entries(fx.ALL)) {
      const o = insightOption(r, null, th, { timeZone: "UTC", locale: "en-US" });
      expect(o, name).not.toBeNull();
      expect(JSON.stringify(o), name).toContain('"series"');
    }
    expect(insightOption(fx.trends, { type: "table" }, th)).toBeNull();
  });

  it("trends: the previous period dashed, every viz", () => {
    const o = insightOption(fx.trends, { type: "line" }, th, {
      timeZone: "UTC",
      locale: "en-US",
    }) as {
      series: { name: string; lineStyle?: { type?: unknown } }[];
      xAxis: { data: string[] };
    };
    expect(o.series.map((s) => s.name)).toContain("pageview · Chrome (previous)");
    expect(o.series.at(-1)?.lineStyle?.type).toEqual([4, 4]);
    expect(o.xAxis.data[0]).toBe("Jan 1, 2026");
    for (const type of [
      "area",
      "bar",
      "stacked",
      "number",
      "pie",
      "donut",
      "treemap",
      "gauge",
      "bar_list",
    ])
      expect(insightOption(fx.trends, { type }, th), type).not.toBeNull();
  });

  it("SQL vizzes", () => {
    for (const type of [
      "line",
      "area",
      "bar",
      "bar_list",
      "pie",
      "donut",
      "number",
      "gauge",
      "heatmap",
      "treemap",
    ]) {
      const o = sqlOption(
        fx.sql,
        { type: type as "line", x: "day", y: ["n"], split: "browser" },
        th,
      );
      expect(o, type).not.toBeNull();
    }
    expect(sqlOption(fx.sql, { type: "table" }, th)).toBeNull();
  });
});
