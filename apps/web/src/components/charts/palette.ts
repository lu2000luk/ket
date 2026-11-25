// Chart colors come from the `--chart-1…--chart-10` CSS variables (08 §2.2), read with getComputedStyle once per
// theme change (canvas cannot read CSS variables); `.dark`, `data-base` and `data-accent` on <html> switch it.
import { useEffect, useState } from "react";

// the tokens' values (styles.css `--chart-*`): the same order in light and dark, every mark ≥ 3:1 on the content
// background
const FALLBACK = [
  "#6366f1",
  "#0d9488",
  "#d97706",
  "#db2777",
  "#16a34a",
  "#0891b2",
  "#ea580c",
  "#9333ea",
  "#65a30d",
  "#64748b",
];

export function readChartColors(): string[] {
  if (typeof document === "undefined") return FALLBACK;
  const style = getComputedStyle(document.documentElement);
  return FALLBACK.map((f, i) => style.getPropertyValue(`--chart-${i + 1}`).trim() || f);
}

/** Every series color, re-read when the theme class on <html> changes. */
export function useChartColors(): string[] {
  const [colors, setColors] = useState(readChartColors);
  useEffect(() => {
    if (typeof MutationObserver === "undefined") return;
    const mo = new MutationObserver(() => setColors(readChartColors()));
    mo.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["class", "data-base", "data-accent"],
    });
    return () => mo.disconnect();
  }, []);
  return colors;
}

export const colorAt = (colors: string[], i: number) => colors[i % colors.length];
