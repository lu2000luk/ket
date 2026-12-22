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

/**
 * An icon, badge or chip that appears in place of nothing or of another one (a check after a copy, a filter chip)
 * pops in on its first frame. The element must be new (another component or `key`) for it to run.
 */
export const popIn =
  "transition-[scale,opacity] spring-bouncy starting:scale-50 starting:opacity-0";
