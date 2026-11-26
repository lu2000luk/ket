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
