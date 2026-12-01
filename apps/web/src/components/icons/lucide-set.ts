// Every Lucide icon by name, for entity icons of type `icon` (owner item 3n) and the picker's Icons tab: the installed
// lucide-react's icons as data in one lazy chunk (`virtual:lucide-icons`, icon-sets.ts), so the names always match
// the version the rest of the app draws with. Renamed icons keep their old name as an alias, so a stored name keeps
// drawing after an upgrade; the picker lists only the canonical names.

import set from "virtual:lucide-icons";
import type { IconNode } from "lucide-react";

const nodes = set.nodes as Record<string, IconNode>;

/** the canonical names, alphabetical */
export const LUCIDE_NAMES: string[] = Object.keys(nodes).sort();

/** The drawing of icon `name` (canonical or alias), or undefined for an unknown name. */
export const lucideNode = (name: string): IconNode | undefined =>
  Object.hasOwn(nodes, name) ? nodes[name] : nodes[set.aliases[name] ?? ""];

export const LUCIDE_ALIASES: Readonly<Record<string, string>> = set.aliases;
