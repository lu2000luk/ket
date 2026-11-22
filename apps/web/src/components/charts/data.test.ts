import { describe, expect, it } from "vitest";
import { clip } from "./bars";
import {
  downsample,
  lttbIndices,
  MAX_POINTS,
  pointsBudget,
  stack,
  summarize,
  toColumns,
} from "./data";
import { fmtDuration, safeTimeZone } from "./format";

const wave = (n: number) => {
  const xs = Array.from({ length: n }, (_, i) => i);
  const ys = xs.map((i) => Math.sin(i / 50) * 100);
  return { xs, ys };
};

describe("chart data contract (08 §2.2)", () => {
  it("aligns series on the union of their timestamps, gaps as null", () => {
    const c = toColumns([
      {
        label: "a",
        data: [
          { ts: 2, value: 5 },
          { ts: 1, value: 3 },
        ],
      },
      { label: "b", data: [{ ts: 3, value: 7 }] },
    ]);
    expect(c).toEqual({
      xs: [1, 2, 3],
      ys: [
        [3, 5, null],
        [null, null, 7],
      ],
      labels: ["a", "b"],
    });
  });

  it("LTTB keeps the ends and spikes within the threshold", () => {
    const { xs, ys } = wave(10_000);
    ys[4321] = 10_000;
    ys[7777] = -10_000;
    const idx = lttbIndices(xs, ys, 300);
    expect(idx[0]).toBe(0);
    expect(idx[idx.length - 1]).toBe(9999);
    expect(idx).toContain(4321);
    expect(idx).toContain(7777);
    expect(idx.length).toBeLessThanOrEqual(3 * 300);
    expect([...idx].sort((a, b) => a - b)).toEqual(idx);
  });

  it("keeps where null gaps start and end", () => {
    const xs = Array.from({ length: 1000 }, (_, i) => i);
    const ys: (number | null)[] = xs.map((i) => (i >= 400 && i < 600 ? null : i));
    const idx = lttbIndices(xs, ys, 50);
    expect(idx).toContain(400);
    expect(idx).toContain(599);
  });

  it("downsamples 1M points to the width budget and keeps the extremes", () => {
    const n = 1_000_000;
    const xs = Array.from({ length: n }, (_, i) => i);
    const ys = xs.map((i) => (i === 123_456 ? 1e9 : i % 1000));
    const budget = pointsBudget(800, 2);
    expect(budget).toBe(3200);
    const { cols, sampled } = downsample({ xs, ys: [ys], labels: ["a"] }, budget);
    expect(sampled).toBe(true);
    expect(cols.xs.length).toBeLessThanOrEqual(budget + 2);
    expect(Math.max(...(cols.ys[0] as number[]))).toBe(1e9);
    expect(cols.xs[0]).toBe(0);
    expect(cols.xs[cols.xs.length - 1]).toBe(n - 1);
  });

  it("passes short series through and caps the budget at 50k", () => {
    const c = { xs: [1, 2], ys: [[1, 2]], labels: ["a"] };
    expect(downsample(c, 100)).toEqual({ cols: c, sampled: false });
    expect(pointsBudget(1e6, 3)).toBe(MAX_POINTS);
  });

  it("stacks running sums and summarizes for screen readers", () => {
    expect(
      stack([
        [1, null],
        [2, 3],
      ]),
    ).toEqual([
      [1, 0],
      [3, 3],
    ]);
    const s = summarize(
      {
        xs: [1, 2],
        ys: [
          [1, 4],
          [null, null],
        ],
        labels: ["a", "b"],
      },
      String,
    );
    expect(s).toBe("a: total 5, min 1, max 4, last 4; b: no data");
  });
});

describe("formats", () => {
  it("rounds durations before splitting them", () => {
    expect(fmtDuration(119.6)).toBe("2m 0s");
    expect(fmtDuration(3599.6)).toBe("1h 0m");
    expect(fmtDuration(45.2)).toBe("45s");
  });
  it("accepts only timezones Intl knows", () => {
    expect(safeTimeZone("Europe/Rome")).toBe("Europe/Rome");
    expect(safeTimeZone("Europe/R")).toBeUndefined();
    expect(safeTimeZone(null)).toBeUndefined();
  });
  it("clips axis labels by character, keeping short ones", () => {
    expect(clip("pricing", 10)).toBe("pricing");
    expect(clip("東京都渋谷区の店舗", 5)).toBe("東京都渋…");
    expect(clip("abcdef", 1)).toBe("ab…");
  });
});
