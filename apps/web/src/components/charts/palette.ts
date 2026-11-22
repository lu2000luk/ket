// Chart colors come from the `--chart-1…--chart-10` CSS variables (08 §2.2), read with getComputedStyle once per
// theme change (canvas cannot read CSS variables); `.dark` on <html> is the theme switch.
import { useEffect, useState } from "react";

const FALLBACK = [
  "#ea580c",
  "#0d9488",
  "#164e63",
  "#fbbf24",
  "#f59e0b",
  "#7c3aed",
  "#db2777",
  "#4d7c0f",
  "#0369a1",
  "#78716c",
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
    mo.observe(document.documentElement, { attributes: true, attributeFilter: ["class"] });
    return () => mo.disconnect();
  }, []);
  return colors;
}

export const colorAt = (colors: string[], i: number) => colors[i % colors.length];
