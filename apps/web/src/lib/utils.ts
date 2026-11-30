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
 * Floating layers grow out of their trigger (DESIGN.md "Motion"): Base UI sets `--transform-origin` from the side and
 * align (down-right opens from the top-left corner, up-left from the bottom-right), scale .96 + fade in 140 ms
 * ease-out, out faster (100 ms). Menus, selects, popovers and pickers share it.
 */
export const popupMotion =
  "origin-(--transform-origin) transition-[scale,opacity] duration-(--duration-menu) ease-out data-starting-style:scale-96 data-starting-style:opacity-0 data-ending-style:scale-96 data-ending-style:opacity-0 data-ending-style:duration-(--duration-exit)";
