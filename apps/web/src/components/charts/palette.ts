// Chart colors come from the `--chart-1…--chart-10` CSS variables (08 §2.2), read with getComputedStyle once per
// theme change (canvas cannot read CSS variables); `.dark` and a personal theme's inline variables on <html> switch it.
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

export function readChartColors(tokens?: readonly string[]): string[] {
  if (typeof document === "undefined")
    return tokens ? tokens.map((_, i) => colorAt(FALLBACK, i)) : FALLBACK;
  const style = getComputedStyle(document.documentElement);
  if (tokens) return tokens.map((v, i) => style.getPropertyValue(v).trim() || colorAt(FALLBACK, i));
  return FALLBACK.map((f, i) => style.getPropertyValue(`--chart-${i + 1}`).trim() || f);
}

/**
 * Every series color, re-read when the theme class on <html> changes; `tokens` (CSS variable names) reads those
 * instead of the chart palette.
 */
export function useChartColors(tokens?: readonly string[]): string[] {
  const [colors, setColors] = useState(() => readChartColors(tokens));
  // the tokens' text, not the array: callers pass a new array each render
  const key = tokens?.join(" ");
  // biome-ignore lint/correctness/useExhaustiveDependencies: re-read only when the token names change
  useEffect(() => {
    // keep the same array when nothing changed, so charts do not rebuild
    const read = () =>
      setColors((prev) => {
        const next = readChartColors(tokens);
        return next.join() === prev.join() ? prev : next;
      });
    read();
    if (typeof MutationObserver === "undefined") return;
    const mo = new MutationObserver(read);
    mo.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["class", "style"],
    });
    return () => mo.disconnect();
  }, [key]);
  return colors;
}

export const colorAt = (colors: string[], i: number) => colors[i % colors.length];
