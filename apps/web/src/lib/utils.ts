import { type ClassValue, clsx } from "clsx";
import { extendTailwindMerge } from "tailwind-merge";

// the type scale of styles.css (`--text-*`): without it twMerge reads `text-micro` as a color and drops it next to
// `text-muted-foreground`
const twMerge = extendTailwindMerge({
  extend: { theme: { text: ["title", "section", "body", "meta", "micro", "kpi", "mono"] } },
});

export function cn(...inputs: ClassValue[]): string {
  return twMerge(clsx(inputs));
}

/**
 * Floating layers spring out of their trigger (DESIGN.md "Motion"): Base UI sets `--transform-origin` from the side
 * and align (down-right opens from the top-left corner, up-left from the bottom-right) or from the pointer (context
 * menus); they close in 100 ms, and open and close at once from the keyboard (`data-instant`).
 */
export const popupMotion =
  "origin-(--transform-origin) transition-[scale,opacity] spring-bouncy data-starting-style:scale-90 data-starting-style:opacity-0 data-ending-style:scale-96 data-ending-style:opacity-0 data-ending-style:duration-(--duration-exit) data-ending-style:ease-out data-instant:transition-none";

/** A table cell that stays while the others scroll under it: they fade out instead of being cut. Give it a background. */
export const pinnedCell =
  "sticky before:pointer-events-none before:absolute before:inset-y-0 before:-start-3 before:w-3 before:bg-inherit before:mask-l-from-0% rtl:before:mask-l-from-100% rtl:before:mask-r-from-0%";

/**
 * An icon, badge or chip that appears in place of nothing or of another one (a check after a copy, a filter chip)
 * pops in on its first frame. The element must be new (another component or `key`) for it to run.
 */
export const popIn =
  "transition-[scale,opacity] spring-bouncy starting:scale-50 starting:opacity-0";

let probe: CanvasRenderingContext2D | null | undefined;
/** Any CSS colour (oklch, color-mix…) as rgb()/rgba(), read back from a 1px canvas; unchanged without canvas. */
export function toRgb(color: string): string {
  if (probe === undefined) {
    try {
      const c = document.createElement("canvas");
      c.width = 1;
      c.height = 1;
      probe = c.getContext("2d", { willReadFrequently: true });
    } catch {
      probe = null;
    }
  }
  if (!probe || !color) return color;
  probe.clearRect(0, 0, 1, 1);
  probe.fillStyle = "#000";
  probe.fillStyle = color;
  probe.fillRect(0, 0, 1, 1);
  const [r, g, b, a] = probe.getImageData(0, 0, 1, 1).data;
  return a === 255 ? `rgb(${r},${g},${b})` : `rgba(${r},${g},${b},${(a / 255).toFixed(3)})`;
}
