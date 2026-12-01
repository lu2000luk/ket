// Views (15 §5, owner item 3o): a built-in page (the Overview) drawn from a dashboard layout. `dashboards.view`
// returns the layout the member sees: their own, the project's shared one, or Ket's default.

import type { Dashboard, Tile } from "@/lib/dashboards";

export type ViewSource = "personal" | "project" | "default";

export interface DashboardView {
  view_key: string;
  name: string;
  source: ViewSource;
  id: string | null;
  tiles: Tile[];
  variables: Dashboard["variables"];
  version: number;
  base_version: number | null;
  update_available: boolean;
  hidden_tiles: number;
  project_customized: boolean;
  updated_at: string | null;
  default?: { version: number; tiles: Tile[]; variables: Dashboard["variables"] };
}

export interface WidgetEntry {
  key: string;
  area: string;
  w: number;
  h: number;
  permissions: string[];
  config: Record<string, unknown>;
  available: boolean;
}

/**
 * Ket's default Overview (mirrors `Ket.Insights.Views.Defaults` "overview"): drawn read-only when the view cannot
 * be read (a member without `insights:read`, a server error), so the Overview never goes blank.
 */
export const OVERVIEW_FALLBACK: Tile[] = [
  {
    id: "kpis",
    type: "widget",
    widget: "kpi_strip",
    config: { metrics: ["events", "ai_requests", "ai_spend"] },
    w: 12,
    h: 5,
  },
  { id: "top_events", type: "widget", widget: "events.top", config: { limit: 10 }, w: 6, h: 4 },
  {
    id: "top_issues",
    type: "widget",
    widget: "issues.top_unresolved",
    config: { limit: 5 },
    w: 6,
    h: 4,
  },
  { id: "activity", type: "widget", widget: "audit.recent", config: { limit: 6 }, w: 12, h: 3 },
];

/** The default's tiles the layout lacks (by id), for "Add new default tiles". */
export const newDefaultTiles = (tiles: Tile[], def: Tile[]): Tile[] => {
  const have = new Set(tiles.map((t) => t.id));
  return def.filter((t) => !have.has(t.id));
};

/**
 * `next` (an edit of the tiles `shown`) with the other tiles of `draft` put back at their old index, so an edit
 * never drops a tile it did not show.
 */
export function keepHidden(next: Tile[], draft: Tile[], shown: Tile[]): Tile[] {
  const seen = new Set(shown.map((t) => t.id));
  const out = [...next];
  draft.forEach((t, i) => {
    if (!seen.has(t.id)) out.splice(Math.min(i, out.length), 0, t);
  });
  return out;
}

/** A tile id that is not taken yet (the server would generate one too; the draft needs it for keys and moves). */
export function newTileId(taken: Tile[]): string {
  const ids = new Set(taken.map((t) => t.id));
  for (;;) {
    const id = `t${Math.random().toString(16).slice(2, 10)}`;
    if (!ids.has(id)) return id;
  }
}

/** Width and height (grid units) of a tile dragged by its resize corner by `dx`/`dy` px. */
export function resized(
  start: { w: number; h: number },
  dx: number,
  dy: number,
  colPx: number,
  rowPx: number,
  gapPx: number,
): { w: number; h: number } {
  const clamp = (n: number, max: number) => Math.max(1, Math.min(max, n));
  const startW = start.w * colPx + (start.w - 1) * gapPx;
  const startH = start.h * rowPx + (start.h - 1) * gapPx;
  return {
    w: clamp(Math.round((startW + dx + gapPx) / (colPx + gapPx)), 12),
    h: clamp(Math.round((startH + dy + gapPx) / (rowPx + gapPx)), 8),
  };
}
