// The one action registry (DESIGN.md "Keyboard"): every app-wide action with its shortcut. The global key handler
// (`components/shell/hotkeys.ts`), the command palette, the shortcut sheet, menus and tooltips all read it, so an
// action shows the same shortcut wherever it appears.
import type { MessageKey } from "@/lib/i18n";
import { NAV_ITEMS } from "@/lib/nav";

export interface Action {
  id: string;
  label: MessageKey;
  /** "Mod" is ⌘ on macOS and Ctrl elsewhere; two letters after "G" are a chord (G, then the letter) */
  keys: string[];
  /** listed, but handled by the focused widget (tables), not the global handler */
  local?: boolean;
}

export const isMac = () =>
  typeof navigator !== "undefined" && /Mac|iPhone|iPad/.test(navigator.platform);

export const ACTIONS: Action[] = [
  { id: "palette", label: "palette.title", keys: ["Mod", "K"] },
  { id: "shortcuts", label: "shortcuts.title", keys: ["?"] },
  { id: "sidebar", label: "shell.toggle_sidebar", keys: ["["] },
  { id: "rows", label: "shortcuts.rows", keys: ["J", "K"], local: true },
  { id: "run", label: "sql.run", keys: ["Mod", "Enter"], local: true },
  // bound by the script editor
  { id: "save", label: "editor.save_hint", keys: ["Mod", "S"], local: true },
  // bound by AgentProvider (components/agent/panel.tsx), which owns the panel state
  { id: "agent", label: "agent.toggle", keys: ["Mod", "J"], local: true },
  // bound by the focused row of a JSON inspector (components/ui/json-inspector.tsx)
  { id: "json:copy", label: "json.copy_value", keys: ["C"], local: true },
  { id: "json:path", label: "json.copy_path", keys: ["P"], local: true },
  // bound by the page header's Export menu (components/exports/export-menu.tsx): opens Export options
  { id: "export", label: "export.options", keys: ["E"], local: true },
  // bound by the query builder's sections and chips (components/sql/query-builder.tsx)
  { id: "builder:add", label: "qb.shortcut_add", keys: ["+"], local: true },
  { id: "builder:remove", label: "qb.shortcut_remove", keys: ["Backspace"], local: true },
  // bound by the request flamegraph (components/requests/flamegraph.tsx)
  { id: "flame:fit", label: "reqtrace.fit", keys: ["F"], local: true },
  { id: "flame:zoom", label: "reqtrace.zoom", keys: ["Z"], local: true },
  // bound by the journey canvas (components/journeys/canvas.tsx) while it has focus
  { id: "journey:palette", label: "journeys.add_node", keys: ["/"], local: true },
  { id: "journey:open", label: "journeys.open", keys: ["Enter"], local: true },
  { id: "journey:delete", label: "journeys.delete", keys: ["Delete"], local: true },
  { id: "journey:move", label: "journeys.move", keys: ["←", "↑", "→", "↓"], local: true },
  { id: "journey:copy", label: "journeys.copy", keys: ["Mod", "C"], local: true },
  { id: "journey:paste", label: "journeys.paste", keys: ["Mod", "V"], local: true },
  { id: "journey:duplicate", label: "journeys.duplicate", keys: ["Mod", "D"], local: true },
  { id: "journey:select_all", label: "journeys.select_all", keys: ["Mod", "A"], local: true },
  { id: "journey:undo", label: "journeys.undo", keys: ["Mod", "Z"], local: true },
  { id: "journey:redo", label: "journeys.redo", keys: ["Mod", "Shift", "Z"], local: true },
  { id: "journey:fit", label: "journeys.fit", keys: ["F"], local: true },
  { id: "go:/", label: "nav.overview", keys: ["G", "H"] },
  ...NAV_ITEMS.filter((i) => i.key).map((i) => ({
    id: `go:${i.to}`,
    label: i.label,
    keys: ["G", (i.key ?? "").toUpperCase()],
  })),
];

const BY_ID = new Map(ACTIONS.map((a) => [a.id, a]));

export const actionOf = (id: string): Action | undefined => BY_ID.get(id);

/** The keys to show for an action ("⌘", "K"), empty when it has none. */
export const keysOf = (id: string): string[] =>
  (BY_ID.get(id)?.keys ?? []).map((k) =>
    k === "Mod" ? (isMac() ? "⌘" : "Ctrl") : k === "Enter" ? "↵" : k,
  );

/** "⌘ K" / "G F" for tooltips, menus and the palette; undefined without a shortcut. */
export const shortcutText = (id: string): string | undefined => keysOf(id).join(" ") || undefined;

/** `aria-keyshortcuts` for a modifier or single-key action (chords have no ARIA syntax). */
export function ariaKeys(id: string): string | undefined {
  const keys = BY_ID.get(id)?.keys ?? [];
  if (keys[0] === "Mod") return `Meta+${keys[1]} Control+${keys[1]}`;
  return keys.length === 1 ? keys[0] : undefined;
}

type KeyLike = Pick<KeyboardEvent, "key" | "metaKey" | "ctrlKey" | "altKey">;

/** The action a key press triggers: a Mod combo or a single key; `chord` = a `g` was pressed just before. */
export function actionForKey(e: KeyLike, chord: boolean): Action | undefined {
  const key = e.key.toLowerCase();
  if (e.metaKey || e.ctrlKey)
    return ACTIONS.find((a) => !a.local && a.keys[0] === "Mod" && a.keys[1]?.toLowerCase() === key);
  if (e.altKey) return undefined;
  const go =
    chord &&
    ACTIONS.find(
      (a) =>
        !a.local && a.keys.length === 2 && a.keys[0] === "G" && a.keys[1]?.toLowerCase() === key,
    );
  return go || ACTIONS.find((a) => !a.local && a.keys.length === 1 && a.keys[0] === e.key);
}
