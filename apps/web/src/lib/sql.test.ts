import { describe, expect, it } from "vitest";
import { chartData, defaultViz, epochMs, queryParams, queryVariables, sqlInput } from "./sql";

describe("sql helpers", () => {
  it("finds typed params once, in order, and ignores untyped variables", () => {
    expect(
      queryParams("SELECT {plan:String}, {n: UInt32} WHERE x = {plan:String} AND t >= {date_from}"),
    ).toEqual([
      { name: "plan", type: "String" },
      { name: "n", type: "UInt32" },
    ]);
    expect(queryVariables("WHERE t >= {date_from} AND t < {date_to} GROUP BY {interval}")).toEqual([
      "date_from",
      "date_to",
      "interval",
    ]);
  });

  it("builds the Op input without empty params or variables", () => {
    expect(
      sqlInput("env_1", {
        query: "SELECT {plan:String}, {n:UInt8}",
        dialect: "ketql",
        params: { plan: "pro", n: "", stale: "x" },
        variables: { date_from: "", interval: "day" },
      }),
    ).toEqual({
      env_id: "env_1",
      query: "SELECT {plan:String}, {n:UInt8}",
      dialect: "ketql",
      params: { plan: "pro" },
      variables: { interval: "day" },
    });
    expect(
      sqlInput("env_1", { query: "SELECT 1", dialect: "clickhouse", params: {}, variables: {} }),
    ).toEqual({
      env_id: "env_1",
      query: "SELECT 1",
      dialect: "clickhouse",
    });
  });

  it("picks a default chart and builds columnar data", () => {
    const columns = [
      { name: "day", type: "Date" },
      { name: "n", type: "UInt64" },
      { name: "u", type: "Nullable(Float64)" },
    ];
    expect(defaultViz(columns)).toEqual({ type: "line", x: "day", y: ["n", "u"] });
    expect(
      defaultViz([
        { name: "os", type: "String" },
        { name: "n", type: "UInt64" },
      ]),
    ).toEqual({
      type: "bar",
      x: "os",
      y: ["n"],
    });
    expect(defaultViz([{ name: "os", type: "String" }])).toBeNull();
    const d = chartData(
      {
        columns,
        rows: [
          ["2026-03-01", 3, null],
          ["2026-03-02", "4", 1.5],
        ],
        sql: "",
        meta: {},
      },
      { type: "line", x: "day", y: ["n", "u"] },
    );
    expect(d.xs).toEqual([Date.UTC(2026, 2, 1) / 1000, Date.UTC(2026, 2, 2) / 1000]);
    expect(d.ys).toEqual([
      [3, 4],
      [null, 1.5],
    ]);
  });

  it("sorts a time x ascending and drops unparseable times", () => {
    const d = chartData(
      {
        columns: [
          { name: "d", type: "Date" },
          { name: "n", type: "UInt64" },
        ],
        rows: [
          ["2026-03-02", 9],
          ["garbage", 5],
          ["2026-03-01", 2],
        ],
        sql: "",
        meta: {},
      },
      { type: "line", x: "d", y: ["n"] },
    );
    expect(d.time).toBe(true);
    expect(d.xs).toEqual([Date.UTC(2026, 2, 1) / 1000, Date.UTC(2026, 2, 2) / 1000]);
    expect(d.ys).toEqual([[2, 9]]);
    expect(d.labels).toEqual(["2026-03-01", "2026-03-02"]);
  });

  it("reads ClickHouse times as UTC unless zoned", () => {
    expect(epochMs("2026-03-01 10:00:00.000")).toBe(Date.UTC(2026, 2, 1, 10));
    expect(epochMs("2026-03-01T10:00:00+01:00")).toBe(Date.UTC(2026, 2, 1, 9));
  });
});
