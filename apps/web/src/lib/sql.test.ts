import { describe, expect, it } from "vitest";
import {
  activeDialect,
  asDialect,
  chartData,
  completionWords,
  defaultViz,
  editorDialect,
  epochMs,
  guessInterval,
  type Insight,
  monacoLanguage,
  needsRewrite,
  queryParams,
  queryVariables,
  retarget,
  type SqlResult,
  sqlInput,
  vizFits,
  vizReady,
} from "./sql";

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
      type: "bar_list",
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

  const res = (columns: [string, string][], rows: unknown[][]): SqlResult => ({
    columns: columns.map(([name, type]) => ({ name, type })),
    rows,
    sql: "",
    meta: {},
  });

  it("picks a default chart from the result's shape", () => {
    const col = (name: string, type: string) => ({ name, type });
    const S = "String";
    const N = "UInt64";
    // a time column with a text column: one line per text value
    expect(defaultViz([col("d", "Date"), col("os", S), col("n", N)])).toEqual({
      type: "line",
      x: "d",
      y: ["n"],
      split: "os",
    });
    expect(defaultViz([col("os", S), col("n", N), col("u", "Float64")])).toEqual({
      type: "bar",
      x: "os",
      y: ["n", "u"],
    });
    expect(defaultViz([col("os", S), col("country", S), col("n", N)])).toEqual({
      type: "heatmap",
      x: "country",
      split: "os",
      y: ["n"],
    });
    expect(defaultViz([col("a", N), col("b", N)], [[1, 2]])).toEqual({
      type: "number",
      y: ["a", "b"],
    });
    expect(
      defaultViz(
        [col("a", N), col("b", N)],
        [
          [1, 2],
          [3, 4],
        ],
      ),
    ).toEqual({
      type: "scatter",
      x: "a",
      y: ["b"],
    });
    expect(defaultViz([col("n", N)], [[5]])).toEqual({ type: "number", y: ["n"] });
  });

  it("sums duplicate x values and pivots a split column into series", () => {
    const r = res(
      [
        ["d", "Date"],
        ["os", "String"],
        ["n", "UInt64"],
      ],
      [
        ["2026-03-02", "ios", "4"],
        ["2026-03-01", "ios", 1],
        ["2026-03-01", "android", 2],
        ["2026-03-01", "ios", 5],
        ["2026-03-02", null, 7],
      ],
    );
    const d = chartData(r, { type: "line", x: "d", y: ["n"], split: "os" });
    expect(d.time).toBe(true);
    expect(d.dateOnly).toBe(true);
    expect(d.names).toEqual(["ios", "android", "(none)"]);
    expect(d.ys).toEqual([
      [6, 4],
      [2, null],
      [null, 7],
    ]);
    // without a split, duplicates of one x sum (uPlot needs unique x)
    expect(chartData(r, { type: "line", x: "d", y: ["n"] }).ys).toEqual([[8, 11]]);
  });

  it("keeps negatives, nulls and non-numbers apart", () => {
    const d = chartData(
      res(
        [
          ["k", "Nullable(String)"],
          ["v", "Nullable(Float64)"],
        ],
        [
          ["a", -3.5],
          [null, 2],
          ["c", null],
          ["d", "x"],
          ["e", ""],
        ],
      ),
      { type: "bar", x: "k", y: ["v"] },
    );
    expect(d.labels).toEqual(["a", "(none)", "c", "d", "e"]);
    expect(d.ys).toEqual([[-3.5, 2, null, null, null]]);
  });

  it("sorts categories and sums the rest into Other past the top N", () => {
    const r = res(
      [
        ["k", "String"],
        ["v", "UInt64"],
      ],
      [
        ["a", 1],
        ["b", 5],
        ["c", 3],
        ["d", 2],
      ],
    );
    expect(chartData(r, { type: "bar", x: "k", y: ["v"], sort: "desc" }).labels).toEqual([
      "b",
      "c",
      "d",
      "a",
    ]);
    expect(chartData(r, { type: "bar", x: "k", y: ["v"], sort: "label" }).labels).toEqual([
      "a",
      "b",
      "c",
      "d",
    ]);
    const top = chartData(r, { type: "pie", x: "k", y: ["v"], limit: 2 }, "Rest");
    expect(top.labels).toEqual(["b", "c", "Rest"]);
    expect(top.ys).toEqual([[5, 3, 3]]);
    // pies default to 12 slices
    const many = res(
      [
        ["k", "String"],
        ["v", "UInt64"],
      ],
      Array.from({ length: 30 }, (_, i) => [`k${i}`, i]),
    );
    const pie = chartData(many, { type: "pie", x: "k", y: ["v"] });
    expect(pie.labels).toHaveLength(13);
    expect(pie.ys[0].reduce<number>((a, v) => a + (v ?? 0), 0)).toBe((29 * 30) / 2);
  });

  it("caps a split at six series with the smallest summed into Other", () => {
    const rows = Array.from({ length: 9 }, (_, i) => ["x", `s${i}`, i + 1]);
    const d = chartData(
      res(
        [
          ["k", "String"],
          ["s", "String"],
          ["v", "UInt64"],
        ],
        rows,
      ),
      { type: "bar", x: "k", y: ["v"], split: "s" },
    );
    expect(d.names).toEqual(["s4", "s5", "s6", "s7", "s8", "Other"]);
    expect(d.ys.at(-1)).toEqual([1 + 2 + 3 + 4]);
    // a heatmap keeps every row
    expect(
      chartData(
        res(
          [
            ["k", "String"],
            ["s", "String"],
            ["v", "UInt64"],
          ],
          rows,
        ),
        { type: "heatmap", x: "k", y: ["v"], split: "s" },
      ).names,
    ).toHaveLength(9);
  });

  it("guesses the bucket interval from the x steps", () => {
    expect(guessInterval([0, 3600, 7200])).toBe("hour");
    expect(guessInterval([0, 86_400])).toBe("day");
    expect(guessInterval([0, 31 * 86_400])).toBe("month");
    expect(guessInterval([0])).toBe("day");
  });

  it("checks what a viz needs and retargets it to another type", () => {
    expect(vizReady({ type: "table" })).toBe(false);
    expect(vizReady({ type: "number", y: ["n"] })).toBe(true);
    expect(vizReady({ type: "heatmap", x: "a", y: ["n"] })).toBe(true);
    expect(vizReady({ type: "time_heatmap", x: "t" })).toBe(true);
    expect(vizReady({ type: "bar", x: "a", y: [] })).toBe(false);
    const cols = [
      { name: "t", type: "DateTime" },
      { name: "os", type: "String" },
      { name: "n", type: "UInt64" },
      { name: "m", type: "Float64" },
    ];
    expect(vizFits({ type: "bar", x: "os", y: ["n"], split: "gone" }, cols)).toBe(false);
    const line = { type: "line" as const, x: "t", y: ["n", "m"] };
    expect(retarget(line, "time_heatmap", cols)).toMatchObject({ x: "t", y: ["n"] });
    expect(retarget(line, "scatter", cols)).toMatchObject({ x: "n", y: ["m"] });
    expect(retarget({ type: "scatter", x: "n", y: ["m"] }, "pie", cols)).toMatchObject({
      x: "os",
      y: ["m"],
    });
    expect(retarget({ type: "bar", x: "os", y: ["n"] }, "heatmap", cols)).toMatchObject({
      x: "os",
      split: "t",
    });
  });
});

describe("dialects (11 §3.4, §13)", () => {
  const saved = (dialect: string): Insight => ({
    id: "ins_1",
    project_id: "prj_app",
    name: "q",
    description: null,
    query: { kind: "sql", dialect, query: "SELECT 1" },
    view_name: null,
    created_by: null,
    created_at: "2026-11-01T00:00:00Z",
    updated_at: "2026-11-01T00:00:00Z",
  });

  it("reads the active backend from sql.schema, ClickHouse when an older server sends none", () => {
    expect(activeDialect({ dialect: "duckdb" })).toBe("duckdb");
    expect(activeDialect({ dialect: "oracle" })).toBe("clickhouse");
    expect(activeDialect(undefined)).toBe("clickhouse");
    expect(asDialect("doris")).toBe("doris");
    expect(asDialect("nope")).toBe("ketql");
  });

  it("runs another backend's raw SQL as KetQL and flags saved ones for a rewrite", () => {
    expect(editorDialect("clickhouse", "clickhouse")).toBe("clickhouse");
    // the server does not accept raw DuckDB/Doris yet (#194/#197)
    expect(editorDialect("duckdb", "duckdb")).toBe("ketql");
    expect(editorDialect("clickhouse", "duckdb")).toBe("ketql");
    expect(editorDialect("ketql", "doris")).toBe("ketql");
    expect(needsRewrite(saved("clickhouse"), "duckdb")).toBe(true);
    expect(needsRewrite(saved("clickhouse"), "clickhouse")).toBe(false);
    expect(needsRewrite(saved("ketql"), "doris")).toBe(false);
    expect(needsRewrite({ ...saved("clickhouse"), query: { kind: "trends" } }, "duckdb")).toBe(
      false,
    );
  });

  it("picks Monaco's language and completion words per dialect", () => {
    expect(monacoLanguage("clickhouse", "clickhouse")).toBe("sql");
    expect(monacoLanguage("ketql", "duckdb")).toBe("pgsql");
    expect(monacoLanguage("doris", "doris")).toBe("mysql");
    const ch = completionWords("ketql", "clickhouse");
    expect(ch.functions).toContain("argMax");
    expect(ch.functions).toContain("inCohort");
    expect(ch.variables).toContain("date_from");
    const duck = completionWords("duckdb", "duckdb");
    expect(duck.functions).toContain("arg_max");
    expect(duck.functions).not.toContain("argMax");
    expect(duck.functions).not.toContain("inCohort");
    expect(duck.variables).toEqual([]);
    expect(completionWords("doris", "doris").functions).toContain("window_funnel");
    expect(completionWords("doris", "doris").keywords).not.toContain("PREWHERE");
  });
});
