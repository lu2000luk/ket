// SQL result charts (15 §4): every chart type against fixture results. Without canvas (happy-dom) the ECharts and
// uPlot charts show their values as a table, so the rows checked here are what the chart draws; the ECharts option
// builders are checked on their own below.
import { fireEvent, render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { describe, expect, it, vi } from "vitest";
import {
  type ChartTheme,
  cartesianOption,
  gaugeOption,
  niceMax,
  pieOption,
  scatterOption,
  treemapOption,
} from "@/components/charts/options";
import type { SqlResult, Viz } from "@/lib/sql";
import { ChartControls, SqlChart } from "./sql-chart";

const res = (columns: [string, string][], rows: unknown[][]): SqlResult => ({
  columns: columns.map(([name, type]) => ({ name, type })),
  rows,
  sql: "",
  meta: {},
});

const events = res(
  [
    ["event", "String"],
    ["n", "UInt64"],
    ["u", "UInt64"],
  ],
  [
    ["$pageview", "4111", 900],
    ["item_viewed", 653, 300],
    ["add_to_cart", 242, -20],
    [null, 12, 5],
  ],
);
const daily = res(
  [
    ["day", "Date"],
    ["os", "String"],
    ["n", "UInt64"],
  ],
  [
    ["2026-03-02", "ios", 4],
    ["2026-03-01", "ios", 3],
    ["2026-03-01", "android", 2],
  ],
);

const rowsOf = (table: HTMLElement) =>
  within(table)
    .getAllByRole("row")
    .slice(1)
    .map((r) =>
      within(r)
        .getAllByRole("cell")
        .map((c) => c.textContent),
    );

function draw(result: SqlResult, viz: Viz) {
  return render(<SqlChart result={result} viz={viz} label="Chart" timeZone="Europe/Rome" />);
}

describe("<SqlChart>", () => {
  it("line over a Date x: one series per split value, buckets in UTC", () => {
    draw(daily, { type: "line", x: "day", y: ["n"], split: "os" });
    const table = screen.getByRole("table", { name: "Chart" });
    expect(
      within(table)
        .getAllByRole("columnheader")
        .map((h) => h.textContent),
    ).toEqual(["", "ios", "android"]);
    // a Date is a UTC midnight: Rome would show Feb 28 for the first bucket
    expect(rowsOf(table)).toEqual([
      ["Mar 1, 2026", "3", "2"],
      ["Mar 2, 2026", "4", "–"],
    ]);
  });

  it("stacked area and categorical lines draw every series", () => {
    draw(events, { type: "area", stacked: true, x: "event", y: ["n", "u"] });
    expect(rowsOf(screen.getByRole("table"))[0]).toEqual(["$pageview", "4,111", "900"]);
  });

  it("bars: grouped, negative values and nulls", () => {
    draw(events, { type: "bar", x: "event", y: ["n", "u"] });
    expect(rowsOf(screen.getByRole("table"))).toEqual([
      ["$pageview", "4,111", "900"],
      ["item_viewed", "653", "300"],
      ["add_to_cart", "242", "-20"],
      ["(none)", "12", "5"],
    ]);
  });

  it("bar list: one bar per label with the formatted value", () => {
    draw(events, { type: "bar_list", x: "event", y: ["n"], format: "currency" });
    const items = within(screen.getByRole("figure", { name: "Chart" })).getAllByRole("listitem");
    expect(items).toHaveLength(4);
    expect(items[0].textContent).toBe("$pageview$4.11K");
  });

  it("pie, donut and treemap: top N slices sorted, the rest as Other", () => {
    for (const type of ["pie", "donut", "treemap"] as const) {
      const { unmount } = draw(events, { type, x: "event", y: ["n"], sort: "asc", limit: 2 });
      // the two largest, shown smallest first, the rest summed
      expect(rowsOf(screen.getByRole("table")).map((r) => r[0])).toEqual([
        "item_viewed",
        "$pageview",
        "Other",
      ]);
      unmount();
    }
  });

  it("scatter: numeric x/y points, grouped by a colour column", () => {
    draw(
      res(
        [
          ["a", "Float64"],
          ["b", "Float64"],
          ["g", "String"],
        ],
        [
          [1, 2, "x"],
          [3, null, "x"],
          [5, -6, "y"],
        ],
      ),
      { type: "scatter", x: "a", y: ["b"], split: "g" },
    );
    expect(rowsOf(screen.getByRole("table"))).toEqual([
      ["x", "1", "2"],
      ["y", "5", "-6"],
    ]);
  });

  it("number: the latest bucket against the one before, with its sparkline", () => {
    draw(daily, { type: "number", x: "day", y: ["n"] });
    const fig = screen.getByRole("figure", { name: "Chart" });
    expect(within(fig).getByText("4")).toBeTruthy();
    // 5 (3 + 2) → 4
    expect(fig.textContent).toContain("−20%");
  });

  it("number without time: the first value against a second column", () => {
    draw(
      res(
        [
          ["now", "UInt64"],
          ["before", "UInt64"],
        ],
        [[150, 100]],
      ),
      { type: "number", y: ["now", "before"] },
    );
    expect(screen.getByRole("figure").textContent).toContain("+50%");
  });

  it("heatmap: rows × columns with totals", () => {
    draw(
      res(
        [
          ["os", "String"],
          ["country", "String"],
          ["n", "UInt64"],
        ],
        [
          ["ios", "IT", 3],
          ["ios", "DE", 1],
          ["android", "IT", 2],
        ],
      ),
      { type: "heatmap", x: "country", split: "os", y: ["n"] },
    );
    expect(screen.getByRole("cell", { name: "ios · IT: 3" })).toBeTruthy();
    expect(screen.getByRole("cell", { name: "android · DE: –" })).toBeTruthy();
  });

  it("heatmap of one date column and a value: a weekday × week calendar", () => {
    draw(
      res(
        [
          ["day", "Date"],
          ["pageviews", "UInt64"],
        ],
        [
          ["2026-11-02", 55],
          ["2026-11-03", 97],
          ["2026-11-10", 7],
        ],
      ),
      { type: "heatmap", x: "day", y: ["pageviews"] },
    );
    // Nov 2 2026 is a Monday: the first week's Monday and Tuesday, then the next week's Tuesday
    expect(screen.getAllByRole("cell", { name: /: 55$/ })).toHaveLength(1);
    expect(screen.getAllByRole("cell", { name: /: 7$/ })).toHaveLength(1);
    expect(screen.getAllByRole("row").length).toBeGreaterThanOrEqual(7);
  });

  it("time heatmap: weekday × hour in the time zone, rows counted without a measure", () => {
    // 2026-03-02 is a Monday; 15:00 UTC is 16:00 in Rome
    draw(
      res(
        [["t", "DateTime"]],
        [["2026-03-02 15:00:00"], ["2026-03-02 15:30:00"], ["2026-03-03 01:00:00"], ["bad"]],
      ),
      { type: "time_heatmap", x: "t" },
    );
    // the SVG <TimeHeatmap> (15 §3.9); happy-dom's en-US locale gives the 12-hour cycle
    expect(
      screen.getByRole("gridcell", { name: /^Mon 4:00\sPM–5:00\sPM · 2 · 100% of Monday/ }),
    ).toBeTruthy();
    expect(screen.getByRole("gridcell", { name: /^Tue 2:00\sAM–3:00\sAM · 1 ·/ })).toBeTruthy();
    expect(screen.getAllByText("Not enough data yet").length).toBeGreaterThan(0);
  });

  it("says so when nothing is numeric", () => {
    draw(
      res(
        [
          ["k", "String"],
          ["v", "Nullable(UInt64)"],
        ],
        [["a", null]],
      ),
      { type: "bar", x: "k", y: ["v"] },
    );
    expect(screen.getByText("No numeric values to chart.")).toBeTruthy();
  });
});

const th: ChartTheme = {
  colors: ["#6366f1", "#0d9488"],
  ink: "rgb(98,98,107)",
  grid: "rgba(98,98,107,0.18)",
  tip: { bg: "#fff", fg: "#111", border: "#ddd" },
};
const fmt = String;
type Series = { type: string; stack?: string; data: unknown[]; radius?: unknown };

describe("chart options", () => {
  it("bars stack, turn horizontal and drop non-positive values on a log axis", () => {
    const o = cartesianOption(
      {
        kind: "bar",
        categories: ["a", "b"],
        series: [
          { name: "n", values: [1, -2] },
          { name: "m", values: [0, 5] },
        ],
        stacked: true,
        horizontal: true,
        format: fmt,
      },
      th,
    ) as { xAxis: { type: string }; yAxis: { type: string }; series: Series[] };
    expect(o.xAxis.type).toBe("value");
    expect(o.yAxis.type).toBe("category");
    expect(o.series.map((s) => s.stack)).toEqual(["total", "total"]);
    const log = cartesianOption(
      {
        kind: "line",
        categories: ["a", "b"],
        series: [{ name: "n", values: [1, -2] }],
        log: true,
        format: fmt,
      },
      th,
    ) as { yAxis: { type: string }; series: Series[] };
    expect(log.yAxis.type).toBe("log");
    expect(log.series[0].data).toEqual([1, null]);
  });

  it("pie leaves out non-positive slices; donut has a hole", () => {
    const o = pieOption(
      {
        slices: [
          { name: "a", value: 3 },
          { name: "b", value: -1 },
        ],
        donut: true,
        format: fmt,
      },
      th,
    ) as { series: Series[] };
    expect(o.series[0].data).toEqual([{ name: "a", value: 3 }]);
    expect(o.series[0].radius).toEqual(["48%", "72%"]);
  });

  it("scatter: one series per group, log drops non-positive y", () => {
    const o = scatterOption(
      {
        groups: [
          { name: "x", points: [[1, 2]] },
          { name: "y", points: [[1, -1]] },
        ],
        xName: "a",
        yName: "b",
        log: true,
        format: fmt,
        formatX: fmt,
      },
      th,
    ) as { series: Series[] };
    expect(o.series.map((s) => s.data)).toEqual([[[1, 2]], []]);
  });

  it("treemap keeps positive nodes; gauge rounds its range up", () => {
    const tm = treemapOption(
      {
        nodes: [
          { name: "a", value: 2 },
          { name: "b", value: 0 },
        ],
        format: fmt,
        label: "x",
      },
      th,
    ) as { series: Series[] };
    expect(tm.series[0].data).toEqual([{ name: "a", value: 2 }]);
    expect(niceMax(4111)).toBe(5000);
    expect(niceMax(0)).toBe(1);
    const g = gaugeOption({ value: 42, name: "n", format: fmt }, th) as {
      series: { max: number; data: unknown[] }[];
    };
    expect(g.series[0].max).toBe(50);
  });
});

function Harness({ onChange }: { onChange: (v: Viz) => void }) {
  const [viz, setViz] = useState<Viz>({ type: "bar_list", x: "event", y: ["n"] });
  return (
    <>
      <ChartControls
        result={events}
        viz={viz}
        onChange={(v) => {
          setViz(v);
          onChange(v);
        }}
      />
      <SqlChart result={events} viz={viz} label="Chart" />
    </>
  );
}

describe("<ChartControls>", () => {
  it("switches the type, keeping the columns, and stacks bars", async () => {
    const user = userEvent.setup();
    const onChange = vi.fn();
    render(<Harness onChange={onChange} />);
    await user.click(screen.getByRole("combobox", { name: "Chart" }));
    await user.click(await screen.findByRole("option", { name: "Bar" }));
    expect(onChange).toHaveBeenLastCalledWith({ type: "bar", x: "event", y: ["n"] });
    fireEvent.click(screen.getByRole("button", { name: "Stacked" }));
    expect(onChange).toHaveBeenLastCalledWith({ type: "bar", x: "event", y: ["n"], stacked: true });
    fireEvent.click(screen.getByRole("button", { name: "Horizontal" }));
    expect(onChange.mock.lastCall?.[0]).toMatchObject({ horizontal: true, stacked: true });
  });

  it("sets the value format and top N from Options", async () => {
    const user = userEvent.setup();
    const onChange = vi.fn();
    render(<Harness onChange={onChange} />);
    await user.click(screen.getByRole("button", { name: "Options" }));
    await user.type(await screen.findByRole("spinbutton", { name: "Top N" }), "2");
    expect(onChange.mock.lastCall?.[0]).toMatchObject({ limit: 2 });
    expect(
      within(screen.getByRole("figure", { name: "Chart" })).getAllByRole("listitem"),
    ).toHaveLength(3);
  });
});
