import { describe, expect, it } from "vitest";
import {
  autoInterval,
  boundSeconds,
  decodeQuery,
  defaultQuery,
  encodeQuery,
  KINDS,
  normalize,
  problems,
  switchKind,
} from "./ast";

const NOW = Date.parse("2026-11-22T12:00:00Z");

describe("insight AST helpers", () => {
  it("every kind's defaults are the AST the server takes (or say what is missing)", () => {
    for (const k of KINDS) {
      const q = defaultQuery(k);
      expect(q.kind).toBe(k);
      // funnels start with an empty second step the member fills in
      expect(problems(q)).toEqual(
        k === "funnel" || k === "funnel_correlation" ? ["insights.problem.funnel_steps"] : [],
      );
    }
  });

  it("normalize drops empty fields and options of other kinds", () => {
    const q = normalize({
      kind: "trends",
      date_range: { from: "-7d", to: null },
      series: [{ event: "view", math: "total", label: "", filters: [] }, { event: " " }],
      breakdown: { scope: "event", prop: "" },
      filters: [{ scope: "event", prop: "plan", op: "eq", value: "" }],
      funnel: { order: "strict" },
      retention: { periods: 3 },
      formula: "",
      compare: "previous_period",
      compare_to: "-1y",
    });
    expect(q).toEqual({
      kind: "trends",
      date_range: { from: "-7d" },
      series: [{ event: "view", math: "total" }],
      filters: [{ scope: "event", prop: "plan", op: "eq", value: "" }],
      compare_to: "-1y",
    });
  });

  it("paths take no series unless they go around a funnel", () => {
    expect(
      normalize({ ...defaultQuery("paths"), series: [{ event: "a" }] }).series,
    ).toBeUndefined();
    const f = normalize({
      ...defaultQuery("paths"),
      paths: { funnel_step: 1 },
      series: [{ event: "a" }, { event: "b" }],
      funnel: { order: "ordered" },
    });
    expect(f.series).toHaveLength(2);
    expect(f.funnel).toEqual({ order: "ordered" });
  });

  it("problems lists what the server would refuse", () => {
    expect(
      problems({
        kind: "lifecycle",
        date_range: { from: "-7d" },
        series: [{ event: "a" }, { event: "b" }],
      }),
    ).toEqual(["insights.problem.lifecycle"]);
    expect(
      problems({
        kind: "trends",
        date_range: { from: "-7d" },
        series: [{ event: "a", math: "sum" }],
      }),
    ).toEqual(["insights.problem.prop"]);
    expect(problems({ kind: "trends", date_range: { from: "" }, series: [] })).toEqual([
      "insights.problem.range",
      "insights.problem.series",
    ]);
  });

  it("round-trips through the URL and falls back to defaults", () => {
    const q = defaultQuery("retention");
    expect(decodeQuery(encodeQuery(q))).toEqual(normalize(q));
    expect(decodeQuery(JSON.parse(encodeQuery(q)))).toEqual(normalize(q));
    expect(decodeQuery("{broken", "funnel")).toEqual(defaultQuery("funnel"));
    expect(decodeQuery(undefined, "nope")).toEqual(defaultQuery("trends"));
  });

  it("switching kind keeps the range, filters and events", () => {
    const q = {
      ...defaultQuery("trends"),
      filters: [{ scope: "user" as const, prop: "plan", op: "eq" as const, value: "pro" }],
    };
    const r = switchKind({ ...q, series: [{ event: "a" }, { event: "b" }] }, "lifecycle");
    expect(r).toMatchObject({
      kind: "lifecycle",
      date_range: q.date_range,
      filters: q.filters,
      series: [{ event: "a" }],
    });
    expect(switchKind(q, "paths").series).toBeUndefined();
  });

  it("auto interval fits the buckets to the chart width (08 §2.2 rule 1)", () => {
    expect(boundSeconds("-1d", NOW)).toBe(NOW / 1000 - 86_400);
    expect(autoInterval({ from: "-24h" }, 800, NOW)).toBe("hour");
    expect(autoInterval({ from: "-6h" }, 800, NOW)).toBe("minute");
    expect(autoInterval({ from: "-30d" }, 800, NOW)).toBe("hour");
    expect(autoInterval({ from: "-30d" }, 200, NOW)).toBe("day");
    expect(autoInterval({ from: "-1y" }, 200, NOW)).toBe("week");
    expect(autoInterval({ from: "2026-01-01", to: "2026-01-31" }, 20, NOW)).toBe("week");
    expect(autoInterval({ from: "garbage" }, 800, NOW)).toBe("day");
  });
});
