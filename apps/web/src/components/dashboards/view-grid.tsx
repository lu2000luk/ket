// A view's tile grid (15 §5.4, owner item 3o): the dashboard grid of 12 columns, and its edit mode. Editing, each
// tile's content is inert under a small toolbar: a drag handle (drag onto another tile, or focus it and press
// Left/Right), a menu (size, move, edit text, remove) and a resize corner that snaps to twelfths and rows.
import { GripVertical, Pencil, Trash2 } from "lucide-react";
import {
  type CSSProperties,
  Fragment,
  type PointerEvent,
  type RefObject,
  useEffect,
  useRef,
} from "react";
import {
  DashboardTile,
  GAP_PX,
  moveActions,
  ROW_PX,
  sizeAction,
  type TileActions,
  type TileContext,
  tileSpan,
} from "@/components/dashboards/tile";
import { WIDGET_NAMES } from "@/components/dashboards/widgets";
import { insightHref } from "@/components/insights/area";
import { type ActionList, ActionMenu, ContextMenu } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { useReorder } from "@/components/widgets/reorder";
import { move, SIZES, type Size, type Tile } from "@/lib/dashboards";
import { t } from "@/lib/i18n";
import type { SavedInsight } from "@/lib/insights/types";
import { cn } from "@/lib/utils";
import { resized } from "@/lib/views";

const READ_ONLY: TileActions = {
  canWrite: false,
  first: true,
  last: true,
  onResize: () => {},
  onMove: () => {},
  onRemove: () => {},
  onEditText: () => {},
};

/** A tile's name for labels: its title, its insight's name or its widget's. */
export const tileName = (tile: Tile, ins?: SavedInsight) =>
  tile.title ||
  ins?.name ||
  (tile.widget && WIDGET_NAMES[tile.widget] ? t(WIDGET_NAMES[tile.widget]) : t("dash.tile"));

export function ViewGrid({
  tiles,
  ctx,
  insights,
  insightsLoading,
  base,
  editing,
  onChange,
  onRemove,
  onEditText,
}: {
  tiles: Tile[];
  ctx: TileContext;
  insights: Map<string, SavedInsight>;
  insightsLoading: boolean;
  base: string;
  editing: boolean;
  onChange: (tiles: Tile[]) => void;
  onRemove: (tile: Tile) => void;
  onEditText: (tile: Tile) => void;
}) {
  const reorder = useReorder(tiles, onChange, "x");
  const grid = useRef<HTMLElement>(null);
  // entering edit mode moves focus to the first tile's handle (the Customize button it replaced is gone)
  useEffect(() => {
    if (editing) grid.current?.querySelector<HTMLElement>("[data-reorder-handle]")?.focus();
  }, [editing]);

  return (
    <section
      ref={grid}
      aria-label={t("dash.tiles")}
      data-reorder=""
      className="grid grid-cols-12 lg:auto-rows-(--row)"
      style={{ "--row": `${ROW_PX}px`, gap: `${GAP_PX}px` } as CSSProperties}
    >
      {tiles.map((tile, i) => {
        const ins = tile.insight_id ? insights.get(tile.insight_id) : undefined;
        const body = (
          <DashboardTile
            tile={tile}
            insight={ins}
            insightsLoading={insightsLoading}
            href={ins ? insightHref(base, ins) : undefined}
            ctx={ctx}
            actions={READ_ONLY}
            fill={editing}
          />
        );
        if (!editing) return <Fragment key={tile.id}>{body}</Fragment>;
        const place = tileSpan(tile);
        const name = tileName(tile, ins);
        const setSize = (w: number, h: number) =>
          onChange(tiles.map((x) => (x.id === tile.id ? { ...x, w, h } : x)));
        const menu = editActions(tile, i === 0, i === tiles.length - 1, {
          size: (s) =>
            tile.widget === "kpi" || tile.type === "stat"
              ? setSize(SIZES[s].w, Math.min(SIZES[s].h, 2))
              : setSize(SIZES[s].w, SIZES[s].h),
          move: (by) => onChange(move(tiles, i, by)),
          editText: () => onEditText(tile),
          remove: () => onRemove(tile),
        });
        return (
          <ContextMenu
            key={tile.id}
            actions={menu}
            {...reorder.item(i)}
            data-tile-edit={tile.id}
            className={cn(
              "group/tile relative min-w-0 rounded-xl outline-1 outline-border outline-dashed outline-offset-4",
              "data-dragging:opacity-50 data-over:outline-2 data-over:outline-brand",
              place.className,
            )}
            style={place.style}
          >
            <div inert className="h-full">
              {body}
            </div>
            <div className="absolute end-2 top-2 z-10 flex items-center gap-0.5 rounded-lg border bg-popover p-0.5">
              <Button
                variant="ghost"
                size="icon-xs"
                aria-label={t("views.move_tile", { name })}
                className="cursor-grab active:cursor-grabbing"
                {...reorder.handle(i)}
              >
                <GripVertical aria-hidden />
              </Button>
              <ActionMenu actions={menu} size="icon-xs" label={t("dash.tile_actions", { name })} />
              <Button
                variant="ghost"
                size="icon-xs"
                aria-label={t("views.remove_tile", { name })}
                onClick={() => onRemove(tile)}
              >
                <Trash2 aria-hidden />
              </Button>
            </div>
            <ResizeCorner tile={tile} grid={grid} onSize={setSize} />
          </ContextMenu>
        );
      })}
      {editing && reorder.status}
    </section>
  );
}

/** A tile's actions while editing (its "…" and its context menu). */
function editActions(
  tile: Tile,
  first: boolean,
  last: boolean,
  on: {
    size: (s: Size) => void;
    move: (by: -1 | 1) => void;
    editText: () => void;
    remove: () => void;
  },
): ActionList {
  return [
    tile.type === "text" && {
      id: "edit",
      label: t("dash.edit_text"),
      icon: <Pencil aria-hidden />,
      onSelect: on.editText,
    },
    sizeAction(tile, on.size),
    "separator",
    ...moveActions(first, last, on.move),
    {
      id: "remove",
      label: t("dash.remove_tile"),
      icon: <Trash2 aria-hidden />,
      destructive: true,
      confirm: "undo",
      onSelect: on.remove,
    },
  ];
}

/** The bottom-right corner: drag to resize in grid units (pointer only; the menu's sizes are the keyboard path). */
function ResizeCorner({
  tile,
  grid,
  onSize,
}: {
  tile: Tile;
  grid: RefObject<HTMLElement | null>;
  onSize: (w: number, h: number) => void;
}) {
  const start = useRef<{ x: number; y: number; w: number; h: number; col: number } | null>(null);
  const down = (e: PointerEvent<HTMLSpanElement>) => {
    const width = grid.current?.clientWidth ?? 0;
    if (!width) return;
    e.preventDefault();
    e.currentTarget.setPointerCapture(e.pointerId);
    start.current = {
      x: e.clientX,
      y: e.clientY,
      w: tile.w,
      h: tile.h,
      col: (width - 11 * GAP_PX) / 12,
    };
  };
  const moveTo = (e: PointerEvent<HTMLSpanElement>) => {
    const s = start.current;
    if (!s) return;
    const next = resized(s, e.clientX - s.x, e.clientY - s.y, s.col, ROW_PX, GAP_PX);
    if (next.w !== tile.w || next.h !== tile.h) onSize(next.w, next.h);
  };
  return (
    <span
      aria-hidden
      data-resize-corner=""
      className="absolute -end-1 -bottom-1 z-10 hidden size-4 cursor-se-resize touch-none rounded-sm border bg-popover lg:block"
      onPointerDown={down}
      onPointerMove={moveTo}
      onPointerUp={() => {
        start.current = null;
      }}
      onPointerCancel={() => {
        start.current = null;
      }}
    />
  );
}
