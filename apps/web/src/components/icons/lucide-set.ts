// Every Lucide icon by name, for entity icons of type `icon` (owner item 3n), for the picker's Icons tab. The module
// files of the installed lucide-react, so the names always match the version the rest of the app draws with, split
// into parts by first letter (`./lucide/*.ts`) that `lucide-glyph` loads one at a time. Renamed icons keep their old
// name as an alias file, so a stored name keeps drawing after an upgrade; the picker lists only the canonical names
// (the files that carry `__iconData`).
import type { LucideIcon } from "lucide-react";

export interface IconModule {
  default: LucideIcon;
  __iconData?: { name: string };
}

const parts = import.meta.glob<Record<string, IconModule>>("./lucide/*.ts", {
  eager: true,
  import: "default",
});

export const LUCIDE = new Map<string, LucideIcon>();
/** the canonical names, alphabetical */
export const LUCIDE_NAMES: string[] = [];
for (const part of Object.values(parts))
  for (const [path, mod] of Object.entries(part)) {
    const name = path.slice(path.lastIndexOf("/") + 1, -".mjs".length);
    LUCIDE.set(name, mod.default);
    if (mod.__iconData) LUCIDE_NAMES.push(name);
  }
LUCIDE_NAMES.sort();
