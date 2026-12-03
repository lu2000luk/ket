// Chart data contract (08 §2.2): the columnar helpers live in @ket/chart-render (the server render shapes the same
// tables); the screen-reader summary stays here (it needs the i18n catalogue).
import type { Columns } from "@ket/chart-render/data";
import { t } from "@/lib/i18n";

export * from "@ket/chart-render/data";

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
