// Every Lucide icon by name, for entity icons of type `icon` (owner item 3n). One lazy chunk: the module files of the
// installed lucide-react, so the names always match the version the rest of the app draws with. Renamed icons keep
// their old name as an alias file, so a stored name keeps drawing after an upgrade; the picker lists only the
// canonical names (the files that carry `__iconData`).
import type { LucideIcon } from "lucide-react";

interface IconModule {
  default: LucideIcon;
  __iconData?: { name: string };
}

const modules = import.meta.glob<IconModule>("/node_modules/lucide-react/dist/esm/icons/*.mjs", {
  eager: true,
});

export const LUCIDE = new Map<string, LucideIcon>();
/** the canonical names, alphabetical */
export const LUCIDE_NAMES: string[] = [];
for (const [path, mod] of Object.entries(modules)) {
  const name = path.slice(path.lastIndexOf("/") + 1, -".mjs".length);
  LUCIDE.set(name, mod.default);
  if (mod.__iconData) LUCIDE_NAMES.push(name);
}
LUCIDE_NAMES.sort();
