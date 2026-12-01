// A view's tile grid (15 §5.4, owner item 3o): the dashboard grid of 12 columns, and its edit mode. Editing, each
// tile's content is inert under a small toolbar: a drag handle (drag onto another tile, or focus it and press
// Left/Right), a menu (size, move, edit text, remove) and a resize corner that snaps to twelfths and rows.
import { Ellipsis, GripVertical, Trash2 } from "lucide-react";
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
  ROW_PX,
  type TileActions,
  type TileContext,
  tileSpan,
} from "@/components/dashboards/tile";
import { WIDGET_NAMES } from "@/components/dashboards/widgets";
import { insightHref } from "@/components/insights/area";
import { Button } from "@/components/ui/button";
import {
  Menu,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuPopup,
  MenuRadioGroup,
  MenuRadioItem,
  MenuSeparator,
  MenuTrigger,
} from "@/components/ui/menu";
import { useReorder } from "@/components/widgets/reorder";
import { move, SIZES, type Size, sizeOf, type Tile } from "@/lib/dashboards";
import { type MessageKey, t } from "@/lib/i18n";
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
        return (
          <div
            key={tile.id}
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
              <EditMenu
                tile={tile}
                name={name}
                first={i === 0}
                last={i === tiles.length - 1}
                onSize={(s) =>
                  tile.widget === "kpi" || tile.type === "stat"
                    ? setSize(SIZES[s].w, Math.min(SIZES[s].h, 2))
                    : setSize(SIZES[s].w, SIZES[s].h)
                }
                onMove={(by) => onChange(move(tiles, i, by))}
                onEditText={() => onEditText(tile)}
              />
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
          </div>
        );
      })}
      {editing && reorder.status}
    </section>
  );
}

function EditMenu({
  tile,
  name,
  first,
  last,
  onSize,
  onMove,
  onEditText,
}: {
  tile: Tile;
  name: string;
  first: boolean;
  last: boolean;
  onSize: (s: Size) => void;
  onMove: (by: -1 | 1) => void;
  onEditText: () => void;
}) {
  return (
    <Menu>
      <MenuTrigger
        render={
          <Button variant="ghost" size="icon-xs" aria-label={t("dash.tile_actions", { name })} />
        }
      >
        <Ellipsis aria-hidden />
      </MenuTrigger>
      <MenuPopup align="end" className="min-w-48">
        {tile.type === "text" && (
          <>
            <MenuItem onClick={onEditText}>{t("dash.edit_text")}</MenuItem>
            <MenuSeparator />
          </>
        )}
        <MenuGroup>
          <MenuGroupLabel>{t("dash.size")}</MenuGroupLabel>
          <MenuRadioGroup value={sizeOf(tile)} onValueChange={(v: string) => onSize(v as Size)}>
            {(Object.keys(SIZES) as Size[]).map((s) => (
              <MenuRadioItem key={s} value={s}>
                {t(`dash.size_${s}` as MessageKey)}
              </MenuRadioItem>
            ))}
          </MenuRadioGroup>
        </MenuGroup>
        <MenuSeparator />
        <MenuItem disabled={first} onClick={() => onMove(-1)}>
          {t("dash.move_earlier")}
        </MenuItem>
        <MenuItem disabled={last} onClick={() => onMove(1)}>
          {t("dash.move_later")}
        </MenuItem>
      </MenuPopup>
    </Menu>
  );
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
