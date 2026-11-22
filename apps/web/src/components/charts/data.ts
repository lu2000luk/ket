// Chart data contract (08 §2.2): columnar `[xs, ys1, ys2…]` (uPlot's input), epoch-second x values, `null` = gap.
// The client budget is 2 × width (device px) points per series: longer series are downsampled here with
// largest-triangle-three-buckets plus each bucket's min/max (spikes survive), then capped at 50k per series.
import { t } from "@/lib/i18n";

export interface Columns {
  xs: number[];
  ys: (number | null)[][];
  labels: string[];
}

export const MAX_POINTS = 50_000;

interface Pt {
  ts: number;
  value: number | null;
}

/** Series of `{ts, value}` points (any order, any gaps) → aligned columns over the union of their timestamps. */
export function toColumns(series: { label: string; data: Pt[] }[]): Columns {
  const xs = [...new Set(series.flatMap((s) => s.data.map((p) => p.ts)))].sort((a, b) => a - b);
  const at = new Map(xs.map((x, i) => [x, i]));
  const ys = series.map((s) => {
    const col: (number | null)[] = new Array(xs.length).fill(null);
    for (const p of s.data) col[at.get(p.ts) as number] = p.value;
    return col;
  });
  return { xs, ys, labels: series.map((s) => s.label) };
}

/**
 * Indices LTTB keeps of one series (`threshold` ≥ 3), plus every bucket's min and max and the edges of null gaps,
 * always including the first and last index.
 */
export function lttbIndices(xs: number[], ys: (number | null)[], threshold: number): number[] {
  const n = xs.length;
  if (threshold >= n || threshold < 3) return xs.map((_, i) => i);
  const keep = new Set<number>([0, n - 1]);
  const every = (n - 2) / (threshold - 2);
  let a = 0;
  for (let b = 0; b < threshold - 2; b++) {
    const start = Math.floor(b * every) + 1;
    const end = Math.min(Math.floor((b + 1) * every) + 1, n - 1);
    // the next bucket's average is the third triangle point
    const nStart = end;
    const nEnd = Math.min(Math.floor((b + 2) * every) + 1, n);
    let avgX = 0;
    let avgY = 0;
    let cnt = 0;
    for (let i = nStart; i < nEnd; i++) {
      const y = ys[i];
      if (y === null) continue;
      avgX += xs[i];
      avgY += y;
      cnt++;
    }
    if (cnt) {
      avgX /= cnt;
      avgY /= cnt;
    } else {
      avgX = xs[n - 1];
      avgY = ys[a] ?? 0;
    }
    const ax = xs[a];
    const ay = ys[a] ?? 0;
    let best = -1;
    let bestArea = -1;
    let lo = -1;
    let hi = -1;
    for (let i = start; i < end; i++) {
      const y = ys[i];
      if (y === null) {
        // keep where a gap starts and ends so the line breaks there
        if (ys[i - 1] !== null) keep.add(i);
        if (i + 1 < n && ys[i + 1] !== null) keep.add(i);
        continue;
      }
      const area = Math.abs((ax - avgX) * (y - ay) - (ax - xs[i]) * (avgY - ay));
      if (area > bestArea) {
        bestArea = area;
        best = i;
      }
      if (lo < 0 || y < (ys[lo] as number)) lo = i;
      if (hi < 0 || y > (ys[hi] as number)) hi = i;
    }
    if (best >= 0) {
      keep.add(best);
      a = best;
    }
    if (lo >= 0) keep.add(lo);
    if (hi >= 0) keep.add(hi);
  }
  return [...keep].sort((x, y) => x - y);
}

/** The points budget for a chart `widthPx` CSS px wide on this screen (08 §2.2: 2 × width × dpr, ≤ 50k). */
export function pointsBudget(widthPx: number, dpr = globalThis.devicePixelRatio || 1) {
  return Math.min(MAX_POINTS, Math.max(16, Math.round(2 * widthPx * dpr)));
}

/** `cols` within `budget` points per series; `sampled` says whether anything was dropped. */
export function downsample(cols: Columns, budget: number): { cols: Columns; sampled: boolean } {
  if (cols.xs.length <= budget) return { cols, sampled: false };
  // LTTB per series keeps 1 + 2 extremes per bucket: aim for a third of the budget, then union across series
  const target = Math.max(3, Math.floor(budget / 3));
  const keep = new Set<number>();
  for (const ys of cols.ys) for (const i of lttbIndices(cols.xs, ys, target)) keep.add(i);
  let idx = [...keep].sort((a, b) => a - b);
  // many series can push the union over the cap: thin it evenly, keeping the ends
  if (idx.length > MAX_POINTS) {
    const step = idx.length / MAX_POINTS;
    idx = Array.from({ length: MAX_POINTS }, (_, i) => idx[Math.floor(i * step)]);
    idx[idx.length - 1] = cols.xs.length - 1;
  }
  return {
    cols: {
      xs: idx.map((i) => cols.xs[i]),
      ys: cols.ys.map((ys) => idx.map((i) => ys[i])),
      labels: cols.labels,
    },
    sampled: true,
  };
}

/** Running sums per x for stacked charts: series k is the sum of series 0..k (nulls count 0). */
export function stack(ys: (number | null)[][]): number[][] {
  const out: number[][] = [];
  ys.forEach((col, k) => {
    out.push(col.map((v, i) => (v ?? 0) + (k ? out[k - 1][i] : 0)));
  });
  return out;
}

/** Plain-text summary for screen readers (08 §2.11): per series total, min, max and the last value. */
export function summarize(cols: Columns, fmt: (n: number) => string, max = 5): string {
  const parts = cols.ys.slice(0, max).map((ys, k) => {
    const v = ys.filter((y): y is number => y !== null);
    const label = cols.labels[k];
    if (!v.length) return t("chart.summary_empty", { label });
    let [sum, lo, hi] = [0, v[0], v[0]];
    for (const y of v) {
      sum += y;
      if (y < lo) lo = y;
      if (y > hi) hi = y;
    }
    return t("chart.summary_series", {
      label,
      total: fmt(sum),
      min: fmt(lo),
      max: fmt(hi),
      last: fmt(v[v.length - 1]),
    });
  });
  if (cols.ys.length > max) parts.push(t("chart.summary_more", { n: cols.ys.length - max }));
  return parts.join("; ");
}
