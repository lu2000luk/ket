// The icon picker's pure parts (owner item 3n): per-member recents and skin tone (this browser, every storage access
// in try/catch: blocked storage keeps them for the page only), emoji search, the grid rows and keyboard moves.
import type { IconSpec } from "./entity-icon";

/** One emoji of the vendored set: [emoji, label, tags (space separated), five skin-tone variants?] */
export type EmojiRow = [string, string, string, string[]?];
/** The vendored set by group, in emojibase order. */
export type EmojiData = [group: string, emoji: EmojiRow[]][];

const memory = new Map<string, string>();
function read(key: string): string | null {
  try {
    return localStorage.getItem(key);
  } catch {
    return memory.get(key) ?? null;
  }
}
function write(key: string, value: string) {
  try {
    localStorage.setItem(key, value);
  } catch {
    memory.set(key, value);
  }
}

const RECENT_MAX = 24;
const recentKey = (member: string) => `ket:icons:recent:${member}`;
const isSpec = (v: unknown): v is IconSpec =>
  typeof v === "object" &&
  v !== null &&
  ["emoji", "icon", "image"].includes((v as IconSpec).type) &&
  typeof (v as IconSpec).value === "string";

/** The member's recent icons, newest first. */
export function readRecent(member: string): IconSpec[] {
  try {
    const v: unknown = JSON.parse(read(recentKey(member)) ?? "[]");
    return Array.isArray(v) ? v.filter(isSpec) : [];
  } catch {
    return [];
  }
}

/** Puts `icon` first in the member's recents (one entry per type and value; a re-colored icon replaces its entry). */
export function rememberIcon(member: string, icon: IconSpec): IconSpec[] {
  const next = [
    icon,
    ...readRecent(member).filter((r) => r.type !== icon.type || r.value !== icon.value),
  ].slice(0, RECENT_MAX);
  write(recentKey(member), JSON.stringify(next));
  return next;
}

const toneKey = (member: string) => `ket:icons:tone:${member}`;
/** 0 = the default yellow, 1–5 = light to dark. */
export function readTone(member: string): number {
  const n = Number(read(toneKey(member)));
  return Number.isInteger(n) && n >= 0 && n <= 5 ? n : 0;
}
export function writeTone(member: string, tone: number) {
  write(toneKey(member), String(tone));
}

/** The emoji in skin tone `tone` (the base one when it has no variants or the tone is 0). */
export const withTone = (e: EmojiRow, tone: number): string =>
  (tone > 0 && e[3]?.[tone - 1]) || e[0];

/**
 * Emoji whose label or tags contain every word of `query` (any order): an exact label first, then labels that start
 * with the query, then labels that contain it, then tag matches; data order within each.
 */
export function searchEmoji(data: EmojiData, query: string): EmojiRow[] {
  const q = query.trim().toLowerCase();
  const words = q.split(/\s+/).filter(Boolean);
  if (words.length === 0) return [];
  const ranked: [number, EmojiRow][] = [];
  for (const [, list] of data)
    for (const e of list) {
      const label = e[1].toLowerCase();
      const hay = `${label} ${e[2]}`.toLowerCase();
      if (!words.every((w) => hay.includes(w)) && e[0] !== query.trim()) continue;
      const rank = label === q ? 0 : label.startsWith(q) ? 1 : label.includes(q) ? 2 : 3;
      ranked.push([rank, e]);
    }
  return ranked.sort((a, b) => a[0] - b[0]).map(([, e]) => e);
}

/** Lucide names containing every word of `query` (words split on spaces or dashes). */
export function searchIcons(names: readonly string[], query: string): string[] {
  const words = query
    .toLowerCase()
    .split(/[\s-]+/)
    .filter(Boolean);
  return words.length === 0 ? [...names] : names.filter((n) => words.every((w) => n.includes(w)));
}

export interface Section<C> {
  id: string;
  label: string;
  cells: C[];
}

export type GridRow<C> =
  | { kind: "head"; section: number; label: string }
  | { kind: "cells"; section: number; start: number; cells: C[] };

/** The virtual list's rows: each section's heading, then its cells `cols` per row; `start` indexes the flat list. */
export function gridRows<C>(sections: readonly Section<C>[], cols: number): GridRow<C>[] {
  const rows: GridRow<C>[] = [];
  let start = 0;
  sections.forEach((s, section) => {
    if (s.cells.length === 0) return;
    if (s.label) rows.push({ kind: "head", section, label: s.label });
    for (let i = 0; i < s.cells.length; i += cols) {
      const cells = s.cells.slice(i, i + cols);
      rows.push({ kind: "cells", section, start: start + i, cells });
    }
    start += s.cells.length;
  });
  return rows;
}

/**
 * The cell an arrow key moves to in a grid of sections (each section starts a new row): Left/Right step through the
 * flat list, Up/Down keep the column, clamped to the shorter row; Home/End go to the first/last cell. -1 = no move.
 */
export function moveIn(
  rows: readonly GridRow<unknown>[],
  active: number,
  key: string,
  total: number,
): number {
  if (total === 0) return -1;
  if (active < 0) return key === "ArrowDown" || key === "ArrowRight" || key === "Home" ? 0 : -1;
  if (key === "Home") return 0;
  if (key === "End") return total - 1;
  if (key === "ArrowLeft") return Math.max(0, active - 1);
  if (key === "ArrowRight") return Math.min(total - 1, active + 1);
  if (key !== "ArrowUp" && key !== "ArrowDown") return -1;
  const cellRows = rows.filter((r) => r.kind === "cells") as Extract<
    GridRow<unknown>,
    { kind: "cells" }
  >[];
  const at = cellRows.findIndex((r) => active >= r.start && active < r.start + r.cells.length);
  const next = cellRows[at + (key === "ArrowDown" ? 1 : -1)];
  if (!next) return key === "ArrowUp" ? -1 : active;
  const col = active - cellRows[at].start;
  return next.start + Math.min(col, next.cells.length - 1);
}
